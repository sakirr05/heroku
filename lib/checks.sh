#!/usr/bin/env bash
#
# lib/checks.sh - the individual health checks that `doctor` runs.
#
# Contract for every check function:
#
#   * print one or more human-readable detail lines on stdout
#   * return 0 for PASS, 1 for WARN, 2 for FAIL
#   * never read /var/lib/heroky/break.state
#   * never hang: anything touching the network or a service gets a timeout
#
# That last rule is not theoretical. While working on the DNS fault, a bare
# `getent hosts example.com` against a black-hole resolver hung for minutes.
# A health checker that hangs is worse than no health checker, because
# monitoring stops reporting at exactly the moment you need it.
#

[ -n "${HEROKY_CHECKS_SOURCED:-}" ] && return 0
HEROKY_CHECKS_SOURCED=1

# ------------------------------------------------------------- thresholds

DISK_WARN="${DISK_WARN:-80}"
DISK_FAIL="${DISK_FAIL:-90}"
INODE_WARN="${INODE_WARN:-80}"
INODE_FAIL="${INODE_FAIL:-90}"
MEM_AVAIL_WARN="${MEM_AVAIL_WARN:-20}"
MEM_AVAIL_FAIL="${MEM_AVAIL_FAIL:-10}"
# 0.7x cores warns, 1.5x fails. Deliberately below 1.0 for the warning:
# a load equal to the core count is a machine with no headroom left,
# and N busy loops on N cores converge on exactly N - so a "> cores"
# threshold never fires for the most common saturation case.
LOAD_WARN_FACTOR="${LOAD_WARN_FACTOR:-0.7}"
LOAD_FAIL_FACTOR="${LOAD_FAIL_FACTOR:-1.5}"
RESTART_WARN="${RESTART_WARN:-3}"
HTTP_TIMEOUT="${HTTP_TIMEOUT:-3}"
DNS_TIMEOUT="${DNS_TIMEOUT:-3}"
PHANTOM_WARN_MB="${PHANTOM_WARN_MB:-256}"
FIVEXX_WARN="${FIVEXX_WARN:-5}"
FIVEXX_FAIL="${FIVEXX_FAIL:-25}"

# port:expected-process. Checking the owner matters: a squatter that
# holds the port keeps nginx from binding, and a check that only asks
# "is anything listening?" reports everything is fine.
EXPECTED_PORTS="${EXPECTED_PORTS:-80:nginx}"
EXPECTED_MOUNTS="${EXPECTED_MOUNTS:-/srv}"
NGINX_ACCESS_LOG="${NGINX_ACCESS_LOG:-/var/log/nginx/access.log}"

# Pseudo-filesystems are excluded from the disk checks with df's own -x
# flags: they live in RAM or are read-only images, so "100% full" is normal
# and reporting it would train people to ignore the check.

# --------------------------------------------------------------- utilities

# Compare two decimals without bc, which is not installed by default.
# Returns 0 when $1 > $2.
gt() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a > b) }'; }

worst() { [ "$1" -gt "$2" ] && echo "$1" || echo "$2"; }

# ----------------------------------------------------------------- checks

# cpu-hog
check_load() {
    local cores load1 warn fail
    cores="$(nproc)"
    load1="$(awk '{print $1}' /proc/loadavg)"
    warn="$(awk -v c="$cores" -v f="$LOAD_WARN_FACTOR" 'BEGIN{print c*f}')"
    fail="$(awk -v c="$cores" -v f="$LOAD_FAIL_FACTOR" 'BEGIN{print c*f}')"

    printf '1-minute load %s across %s cores (warn >%s, fail >%s)\n' \
        "$load1" "$cores" "$warn" "$fail"

    if gt "$load1" "$fail"; then return 2; fi
    if gt "$load1" "$warn"; then return 1; fi
    return 0
}

# mem-hog
check_memory() {
    local total avail pct
    total="$(awk '/^MemTotal:/{print $2}' /proc/meminfo)"
    avail="$(awk '/^MemAvailable:/{print $2}' /proc/meminfo)"
    pct=$((avail * 100 / total))

    printf '%s%% of memory available (%s MiB of %s MiB)\n' \
        "$pct" "$((avail / 1024))" "$((total / 1024))"

    [ "$pct" -lt "$MEM_AVAIL_FAIL" ] && return 2
    [ "$pct" -lt "$MEM_AVAIL_WARN" ] && return 1
    return 0
}

# disk-full
check_disk() {
    local rc=0 fs used mount
    while read -r fs used mount; do
        used="${used%\%}"
        printf '%-28s %3s%% used   %s\n' "$mount" "$used" "$fs"
        if [ "$used" -ge "$DISK_FAIL" ]; then rc="$(worst 2 "$rc")"
        elif [ "$used" -ge "$DISK_WARN" ]; then rc="$(worst 1 "$rc")"; fi
    done < <(df --output=source,pcent,target -x tmpfs -x devtmpfs \
                 -x squashfs -x overlay -x efivarfs 2>/dev/null | tail -n +2)
    return "$rc"
}

# inodes-full
check_inodes() {
    local rc=0 fs used mount
    while read -r fs used mount; do
        used="${used%\%}"
        [ "$used" = "-" ] && continue
        printf '%-28s %3s%% of inodes used\n' "$mount" "$used"
        if [ "$used" -ge "$INODE_FAIL" ]; then rc="$(worst 2 "$rc")"
        elif [ "$used" -ge "$INODE_WARN" ]; then rc="$(worst 1 "$rc")"; fi
    done < <(df --output=source,ipcent,target -x tmpfs -x devtmpfs \
                 -x squashfs -x overlay -x efivarfs 2>/dev/null | tail -n +2)
    return "$rc"
}

# fstab-missing. The dangerous one: a mount point that silently became a
# plain directory still accepts writes, onto the wrong filesystem.
check_mounts() {
    local rc=0 m
    for m in $EXPECTED_MOUNTS; do
        if findmnt -n "$m" >/dev/null 2>&1; then
            printf '%s is a mount point (%s)\n' "$m" \
                "$(findmnt -no SOURCE --first-only "$m")"
        else
            if [ -d "$m" ]; then
                printf '%s EXISTS BUT IS NOT MOUNTED - writes land on %s\n' \
                    "$m" "$(df --output=source "$m" | tail -1)"
            else
                printf '%s is missing entirely\n' "$m"
            fi
            rc=2
        fi
    done
    return "$rc"
}

# crashloop, mem-hog: anything systemd has given up on.
check_failed_units() {
    local failed count
    failed="$(systemctl list-units --state=failed --no-legend --plain 2>/dev/null \
              | awk '{print $1}')"
    count="$(printf '%s' "$failed" | grep -c . || true)"

    if [ "$count" -eq 0 ]; then
        echo "no failed units"
        return 0
    fi
    printf '%s failed unit(s):\n' "$count"
    while IFS= read -r unit; do
        [ -n "$unit" ] && printf '  %s\n' "$unit"
    done <<< "$failed"
    return 2
}

# crashloop while it is still flapping, before systemd gives up.
check_restart_loops() {
    local rc=0 line
    # Every loaded service, not a hand-picked list: the first version of this
    # check only looked at app@*, nginx* and heroky*, so a crash-looping unit
    # with any other name went unnoticed.
    #
    # One `systemctl show` call for all of them, because calling it per unit
    # across ~100 units is slow enough to matter in a check that runs every
    # five minutes. The output is blank-line-separated records, so awk
    # accumulates Id and NRestarts and emits at the record boundary.
    local units=()
    mapfile -t units < <(systemctl list-units --type=service --all \
                             --no-legend --plain 2>/dev/null | awk '{print $1}')
    [ ${#units[@]} -eq 0 ] && { echo "no services loaded"; return 0; }

    while IFS= read -r line; do
        [ -n "$line" ] || continue
        printf '%s\n' "$line"
        rc="$(worst 2 "$rc")"
    done < <(systemctl show -p Id -p NRestarts "${units[@]}" 2>/dev/null \
        | awk -v t="$RESTART_WARN" '
            /^Id=/        { id = $0; sub(/^Id=/, "", id) }
            /^NRestarts=/ { n  = $0; sub(/^NRestarts=/, "", n); n += 0 }
            /^$/          { if (id != "" && n >= t)
                                printf "%s has restarted %d times\n", id, n
                            id = ""; n = 0 }
            END           { if (id != "" && n >= t)
                                printf "%s has restarted %d times\n", id, n }
        ')

    [ "$rc" -eq 0 ] && echo "no unit is restart-looping"
    return "$rc"
}

# port-taken (and anything that stops nginx binding)
check_ports() {
    local rc=0 spec port want owner
    local expected="$EXPECTED_PORTS"

    # 443 is only expected once some app has TLS switched on. Checking for it
    # unconditionally would make doctor fail on a correctly configured
    # plain-http server.
    if compgen -G "/etc/heroky/tls/*.enabled" >/dev/null 2>&1; then
        expected="$expected 443:nginx"
    fi

    for spec in $expected; do
        port="${spec%%:*}"
        want="${spec##*:}"
        [ "$want" = "$port" ] && want=""

        owner="$(ss -Hltnp "sport = :$port" 2>/dev/null \
                 | sed -n 's/.*users:((\"\([^\"]*\)\".*/\1/p' | head -1)"

        if [ -z "$owner" ]; then
            printf 'nothing is listening on port %s\n' "$port"
            rc=2
        elif [ -n "$want" ] && [ "$owner" != "$want" ]; then
            printf 'port %s is held by %s, expected %s\n' "$port" "$owner" "$want"
            rc=2
        else
            printf 'port %-5s held by %s\n' "$port" "$owner"
        fi
    done
    return "$rc"
}

# bad-perms (403), and any app-level breakage that still returns a page.
# Hits the proxy's own health endpoint on the catch-all server rather than
# "/", so the result does not change meaning the moment an app claims the
# default server or turns on an https redirect.
check_http() {
    local code
    code="$(curl -s -o /dev/null -m "$HTTP_TIMEOUT" \
            -w '%{http_code}' http://localhost/healthz 2>/dev/null || echo 000)"
    printf 'GET http://localhost/healthz -> %s\n' "$code"
    case "$code" in
        2* | 3*) return 0 ;;
        000) return 2 ;;
        4* | 5*) return 2 ;;
        *) return 1 ;;
    esac
}

# nginx-badconf: the on-disk config may be invalid while the running one is
# fine, which is a latent outage rather than a current one.
check_nginx_config() {
    command -v nginx >/dev/null 2>&1 || { echo "nginx not installed"; return 0; }
    local out
    if out="$(nginx -t 2>&1)"; then
        echo "nginx -t: config on disk is valid"
        return 0
    fi
    printf 'nginx -t FAILED (the next reload would break):\n'
    printf '  %s\n' "$(printf '%s' "$out" | grep -m1 emerg || printf '%s' "$out" | head -1)"
    return 2
}

# dns-broken
check_dns() {
    local host="${DNS_PROBE_HOST:-archlinux.org}"
    # getent goes through NSS, which is the path an application really takes.
    # timeout is mandatory here: see the header comment.
    if timeout "$DNS_TIMEOUT" getent hosts "$host" >/dev/null 2>&1; then
        printf 'resolved %s via NSS\n' "$host"
        return 0
    fi
    printf 'could not resolve %s within %ss\n' "$host" "$DNS_TIMEOUT"
    return 2
}

# net-broken, kept separate from DNS so the two never get confused
check_route() {
    local gw
    gw="$(ip -o -4 route show default 2>/dev/null | awk '{print $3; exit}')"
    if [ -z "$gw" ]; then
        echo "no default route"
        return 2
    fi
    if ping -c1 -W2 "$gw" >/dev/null 2>&1; then
        printf 'default route via %s, gateway responds\n' "$gw"
        return 0
    fi
    printf 'default route via %s but it does not respond\n' "$gw"
    return 1
}

# mem-hog: an OOM kill leaves no trace in the victim's own logs.
check_oom() {
    local hits last
    hits="$(journalctl -k -b --no-pager 2>/dev/null \
            | grep -ciE 'out of memory: killed process|oom-kill:' || true)"
    if [ "${hits:-0}" -eq 0 ]; then
        echo "no OOM kills since boot"
        return 0
    fi
    last="$(journalctl -k -b --no-pager 2>/dev/null \
            | grep -iE 'killed process' | tail -1 \
            | sed 's/.*Killed process/killed process/')"
    printf '%s OOM kill line(s) since boot\n' "$hits"
    [ -n "$last" ] && printf '  most recent: %s\n' "$last"
    return 2
}

# deleted-held-open: df and du disagree when a deleted file is still open.
check_phantom_space() {
    local mount="${1:-/srv}"
    findmnt -n "$mount" >/dev/null 2>&1 || { echo "$mount not mounted, skipped"; return 0; }

    local df_mb du_mb gap
    df_mb="$(df -BM --output=used "$mount" | tail -1 | tr -dc '0-9')"
    du_mb="$(du -xsm "$mount" 2>/dev/null | awk '{print $1}')"
    [ -n "$df_mb" ] && [ -n "$du_mb" ] || { echo "could not measure $mount"; return 1; }
    gap=$((df_mb - du_mb))

    printf '%s: df says %sM used, du finds %sM (gap %sM)\n' \
        "$mount" "$df_mb" "$du_mb" "$gap"
    if [ "$gap" -ge "$PHANTOM_WARN_MB" ]; then
        printf '  a deleted-but-open file is likely holding space; try: lsof +L1\n'
        return 2
    fi
    return 0
}

# General application health, from the proxy's point of view.
check_5xx_rate() {
    [ -r "$NGINX_ACCESS_LOG" ] || { echo "no readable access log, skipped"; return 0; }
    local total errors
    total="$(wc -l < "$NGINX_ACCESS_LOG")"
    errors="$(awk '$9 ~ /^5/ {n++} END {print n+0}' "$NGINX_ACCESS_LOG")"
    printf '%s of %s logged requests returned 5xx\n' "$errors" "$total"
    [ "$errors" -ge "$FIVEXX_FAIL" ] && return 2
    [ "$errors" -ge "$FIVEXX_WARN" ] && return 1
    return 0
}

# Per-app health: the unit is running and the app answers on its own port.
check_apps() {
    local rc=0 app unit port code found=0
    [ -d "$HEROKY_APPS" ] || { echo "no apps deployed"; return 0; }

    for dir in "$HEROKY_APPS"/*; do
        [ -d "$dir" ] || continue
        app="$(basename "$dir")"
        found=1
        unit="app@$app"

        if [ ! -L "$dir/current" ]; then
            printf '%-16s has no current release\n' "$app"
            rc="$(worst 2 "$rc")"
            continue
        fi

        # A static app has no service unit; it is served straight from disk.
        if [ -f "$dir/current/.heroky-static" ]; then
            code="$(curl -s -o /dev/null -m "$HTTP_TIMEOUT" \
                    -H "Host: $app.lab" -w '%{http_code}' http://localhost/ 2>/dev/null || echo 000)"
            printf '%-16s static, HTTP %s\n' "$app" "$code"
            case "$code" in 2* | 3*) ;; *) rc="$(worst 2 "$rc")" ;; esac
            continue
        fi

        if ! systemctl is-active --quiet "$unit" 2>/dev/null; then
            printf '%-16s %s is not active (%s)\n' "$app" "$unit" \
                "$(systemctl is-active "$unit" 2>/dev/null || echo unknown)"
            rc="$(worst 2 "$rc")"
            continue
        fi

        port="$(app_port "$app")"
        code="$(curl -s -o /dev/null -m "$HTTP_TIMEOUT" \
                -w '%{http_code}' "http://127.0.0.1:$port/" 2>/dev/null || echo 000)"
        printf '%-16s unit active, port %s -> HTTP %s\n' "$app" "$port" "$code"
        case "$code" in
            2* | 3*) ;;
            *) rc="$(worst 1 "$rc")" ;;
        esac
    done

    [ "$found" -eq 0 ] && echo "no apps deployed"
    return "$rc"
}
