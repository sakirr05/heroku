#!/usr/bin/env bash
#
# provision/lab1.sh - bring lab1 from a bare Arch install to a working
# platform, idempotently.
#
# Idempotent means: running this twice is safe, and the second run changes
# nothing and says so. Every step therefore looks before it writes. That is
# not tidiness - it is the difference between a script you can run on a
# live server and one you can only run once.
#
# The test is at the bottom of the output: "changes: 0" on a second run.
#
# Usage: sudo ./provision/lab1.sh
#
set -euo pipefail

HEROKY_LIB="${HEROKY_LIB:-/opt/heroky}"
# shellcheck source=lib/common.sh
. "$HEROKY_LIB/lib/common.sh"

require_lab_host
require_root

CHANGES=0
changed() {
    CHANGES=$((CHANGES + 1))
    ok "$*"
}

# Every helper in lib/common.sh returns 0 when it changed something and 1
# when there was nothing to do, so this wrapper turns that into a counter
# and a log line.
track() {
    local desc="$1"; shift
    if "$@"; then
        changed "$desc"
    else
        dim "already done: $desc"
    fi
}

GIT_USER=git
ADMIN_USER="${ADMIN_USER:-naman}"
NGINX_SITES=/etc/nginx/sites-enabled
PUBKEY_SOURCE="/home/$ADMIN_USER/.ssh/authorized_keys"

# ---------------------------------------------------------------- packages

PACKAGES=(nginx git python python-pip nodejs npm cronie zstd rsync lsof bind
          inetutils openssl nftables postgresql diffutils gettext
          prometheus prometheus-node-exporter grafana)

install_packages() {
    log "packages"
    local missing=()
    local p
    for p in "${PACKAGES[@]}"; do
        pacman -Qq "$p" >/dev/null 2>&1 || missing+=("$p")
    done

    if [ ${#missing[@]} -eq 0 ]; then
        dim "already done: all ${#PACKAGES[@]} packages present"
        return 0
    fi

    # -Syu, never -Sy: syncing the database without upgrading leaves a
    # partial upgrade, which on a rolling release breaks shared libraries.
    log "installing: ${missing[*]}"
    pacman -Syu --noconfirm --needed "${missing[@]}"
    changed "installed ${#missing[@]} package(s)"
}

# -------------------------------------------------------------- the git user

setup_git_user() {
    log "git user and repository root"

    if ! id "$GIT_USER" >/dev/null 2>&1; then
        # git-shell, not bash: it accepts git-receive-pack and git-upload-pack
        # and refuses an interactive login. Someone who gets hold of the
        # deploy key gets to push, not to get a shell.
        useradd --system --create-home --home-dir "$HEROKY_REPOS" \
                --shell /usr/bin/git-shell "$GIT_USER"
        changed "created the $GIT_USER user with git-shell"
    else
        # The user may already exist and be configured differently - Arch's
        # git package ships a "git daemon user" with home / and no repos.
        # Idempotent provisioning has to converge an existing user to the
        # wanted state, not just skip it.
        local cur_home cur_shell
        cur_home="$(getent passwd "$GIT_USER" | cut -d: -f6)"
        cur_shell="$(getent passwd "$GIT_USER" | cut -d: -f7)"

        if [ "$cur_home" != "$HEROKY_REPOS" ]; then
            # sshd reads ~/.ssh/authorized_keys from the home directory in
            # passwd, so a wrong home means the deploy key is never found.
            usermod --home "$HEROKY_REPOS" "$GIT_USER"
            changed "moved $GIT_USER home from $cur_home to $HEROKY_REPOS"
        else
            dim "already done: $GIT_USER home is $HEROKY_REPOS"
        fi

        if [ "$cur_shell" != /usr/bin/git-shell ]; then
            usermod --shell /usr/bin/git-shell "$GIT_USER"
            changed "set $GIT_USER shell to git-shell (was $cur_shell)"
        else
            dim "already done: $GIT_USER shell is git-shell"
        fi
    fi

    track "repository root $HEROKY_REPOS" \
        ensure_dir "$HEROKY_REPOS" 755 "$GIT_USER" "$GIT_USER"
    track "app root $HEROKY_APPS" ensure_dir "$HEROKY_APPS" 755 root root
    track "state dir /var/lib/heroky" ensure_dir /var/lib/heroky 755 root root
    track "backup dir $HEROKY_BACKUPS" ensure_dir "$HEROKY_BACKUPS" 700 root root
    track "tls dir /etc/heroky/tls" ensure_dir /etc/heroky/tls 700 root root

    # The deploy key: whoever can ssh as the admin can also push.
    if [ -f "$PUBKEY_SOURCE" ]; then
        ensure_dir "$HEROKY_REPOS/.ssh" 700 "$GIT_USER" "$GIT_USER" >/dev/null || true
        if ! cmp -s "$PUBKEY_SOURCE" "$HEROKY_REPOS/.ssh/authorized_keys"; then
            install -m 600 -o "$GIT_USER" -g "$GIT_USER" \
                "$PUBKEY_SOURCE" "$HEROKY_REPOS/.ssh/authorized_keys"
            changed "installed the deploy key for $GIT_USER"
        else
            dim "already done: deploy key installed"
        fi
    else
        warn "no $PUBKEY_SOURCE; git push will not work until a key is added"
    fi
}

# The one privileged thing the git user may do.
setup_sudoers() {
    log "sudoers rule for deploys"
    local file=/etc/sudoers.d/20-heroky-git
    # Scoped to a single subcommand. The git user cannot create users, write
    # units or reload nginx directly - it can only ask heroky to deploy.
    local rule="$GIT_USER ALL=(root) NOPASSWD: /usr/local/bin/heroky _deploy *"

    if [ -f "$file" ] && grep -qxF "$rule" "$file"; then
        dim "already done: deploy sudoers rule"
        return 0
    fi

    printf '# installed by provision/lab1.sh\n%s\n' "$rule" > "$file.tmp"
    chmod 440 "$file.tmp"
    # Never move a broken sudoers file into place: a syntax error there can
    # lock everyone out of root. visudo -c validates it first.
    if visudo -cqf "$file.tmp"; then
        mv -f "$file.tmp" "$file"
        changed "installed the deploy sudoers rule"
    else
        rm -f "$file.tmp"
        die "generated sudoers rule failed validation; nothing installed"
    fi
}

# ------------------------------------------------------------------- nginx

setup_nginx() {
    log "nginx"
    local nginx_changes_before="$CHANGES"
    track "sites-enabled directory" ensure_dir "$NGINX_SITES" 755 root root

    # Arch's nginx.conf has no include for per-site configs, so add one
    # inside the http block. Guarded by a grep, so a second run is a no-op.
    local conf=/etc/nginx/nginx.conf
    if ! grep -q "include $NGINX_SITES/\*.conf;" "$conf"; then
        cp -a "$conf" "$conf.heroky-backup"
        # Insert immediately after the line that opens the http block.
        sed -i "0,/^http {/s|^http {|http {\n    include $NGINX_SITES/*.conf;|" "$conf"
        if ! nginx -t >/dev/null 2>&1; then
            mv -f "$conf.heroky-backup" "$conf"
            die "adding the include broke nginx.conf; reverted"
        fi
        changed "added $NGINX_SITES include to nginx.conf"
    else
        dim "already done: nginx.conf includes $NGINX_SITES"
    fi

    # Claim the default server before any app block can inherit the role.
    if ! cmp -s "$HEROKY_LIB/templates/nginx-default.conf.tmpl" \
                "$NGINX_SITES/00-default.conf"; then
        install -m 644 "$HEROKY_LIB/templates/nginx-default.conf.tmpl" \
                "$NGINX_SITES/00-default.conf"
        changed "installed the catch-all default server block"
    else
        dim "already done: catch-all default server block"
    fi

    track "nginx enabled" ensure_enabled nginx.service

    if ! systemctl is-active --quiet nginx; then
        systemctl start nginx
        changed "started nginx"
    elif [ "$CHANGES" -gt "$nginx_changes_before" ]; then
        # Something in the config changed, so the running config is stale.
        # Test before reloading: nginx refuses a bad config and keeps
        # serving the old one, which hides the mistake until a restart.
        nginx -t >/dev/null 2>&1 || die "nginx config is invalid, not reloading"
        systemctl reload nginx
        changed "reloaded nginx"
    fi
}

# --------------------------------------------------------------- postgresql

PG_DATA=/var/lib/postgres/data

setup_postgres() {
    log "postgresql"

    # initdb refuses to run over an existing cluster, and running it twice
    # would destroy data, so the emptiness check is the whole idempotency
    # guard here.
    if [ ! -f "$PG_DATA/PG_VERSION" ]; then
        ensure_dir "$PG_DATA" 700 postgres postgres >/dev/null || true
        # --data-checksums costs a little CPU and detects silent corruption.
        # It can only be chosen at initdb time, never afterwards.
        runuser -u postgres -- initdb --locale=en_US.UTF-8 \
            --encoding=UTF8 --data-checksums -D "$PG_DATA" >/dev/null
        changed "initialised the postgres cluster"
    else
        dim "already done: postgres cluster initialised"
    fi

    # scram-sha-256 for TCP connections. Arch ships "trust" for loopback,
    # which would let any local user connect as any role with no password
    # and make per-app DATABASE_URLs meaningless.
    #
    # The guard and the edit MUST use the same pattern. The first version
    # tested for any loopback "trust" line but only rewrote the `all all`
    # ones, so the `replication` lines kept matching the guard forever and
    # provisioning reported a change on every run - the exact bug an
    # idempotency check is supposed to catch.
    local hba="$PG_DATA/pg_hba.conf"
    local trust_re='^host[[:space:]]+(all|replication)[[:space:]]+all[[:space:]]+(127\.0\.0\.1/32|::1/128)[[:space:]]+trust'

    if [ -f "$hba" ] && grep -qE "$trust_re" "$hba"; then
        cp -a "$hba" "$hba.heroky-backup"
        # Delimiter is '#', not '|': the pattern uses | for alternation.
        sed -i -E "s#(^host[[:space:]]+(all|replication)[[:space:]]+all[[:space:]]+(127\.0\.0\.1/32|::1/128)[[:space:]]+)trust#\1scram-sha-256#" "$hba"
        changed "switched loopback TCP auth from trust to scram-sha-256"
        systemctl is-active --quiet postgresql && systemctl reload postgresql
    else
        dim "already done: postgres TCP auth is not trust"
    fi

    track "postgresql enabled" ensure_enabled postgresql.service
    if ! systemctl is-active --quiet postgresql; then
        systemctl start postgresql
        changed "started postgresql"
    fi
}

# ------------------------------------------------------------------ firewall

setup_firewall() {
    log "firewall"

    if ! cmp -s "$HEROKY_LIB/provision/nftables.conf" /etc/nftables.conf; then
        cp -a /etc/nftables.conf /etc/nftables.conf.heroky-backup 2>/dev/null || true
        install -m 644 "$HEROKY_LIB/provision/nftables.conf" /etc/nftables.conf

        # Check the ruleset parses BEFORE committing to it. A ruleset with
        # policy drop and a typo in the ssh rule locks you out of a remote
        # machine permanently.
        if ! nft -c -f /etc/nftables.conf >/dev/null 2>&1; then
            mv -f /etc/nftables.conf.heroky-backup /etc/nftables.conf 2>/dev/null || true
            die "nftables ruleset failed its dry run; nothing loaded"
        fi
        changed "installed /etc/nftables.conf"
    else
        dim "already done: /etc/nftables.conf"
    fi

    track "nftables enabled" ensure_enabled nftables.service

    # Reload only when the running ruleset lacks our marker, so a second run
    # does not drop connections by flushing and rebuilding for no reason.
    if ! nft list ruleset 2>/dev/null | grep -q "dropped by policy"; then
        systemctl restart nftables.service
        changed "loaded the firewall ruleset"
    else
        dim "already done: firewall ruleset is live"
    fi
}

# ---------------------------------------------------------------- systemd

install_unit() {
    local src="$1" name="$2"
    if [ -f "/etc/systemd/system/$name" ] \
       && cmp -s "$src" "/etc/systemd/system/$name"; then
        dim "already done: unit $name"
        return 1
    fi
    install -m 644 "$src" "/etc/systemd/system/$name"
    changed "installed unit $name"
    return 0
}

setup_systemd() {
    log "systemd units"
    local reload=0
    install_unit "$HEROKY_LIB/templates/app@.service"        'app@.service'          && reload=1
    install_unit "$HEROKY_LIB/templates/heroky.slice"        'heroky.slice'          && reload=1
    install_unit "$HEROKY_LIB/templates/heroky-doctor.service" 'heroky-doctor.service' && reload=1
    install_unit "$HEROKY_LIB/templates/heroky-doctor.timer" 'heroky-doctor.timer'   && reload=1
    install_unit "$HEROKY_LIB/templates/heroky-backup.service" 'heroky-backup.service' && reload=1
    install_unit "$HEROKY_LIB/templates/heroky-backup.timer"  'heroky-backup.timer'   && reload=1

    if [ "$reload" -eq 1 ]; then
        systemctl daemon-reload
        changed "reloaded the systemd manager configuration"
    fi

    track "heroky-doctor.timer enabled" ensure_enabled heroky-doctor.timer
    systemctl is-active --quiet heroky-doctor.timer \
        || { systemctl start heroky-doctor.timer; changed "started the doctor timer"; }

    track "heroky-backup.timer enabled" ensure_enabled heroky-backup.timer
    systemctl is-active --quiet heroky-backup.timer \
        || { systemctl start heroky-backup.timer; changed "started the backup timer"; }

    # The key lab1 uses to reach the backup host. Generated here so a fresh
    # provision produces one; authorising it on lab2 is a separate step
    # because it needs access to the other machine.
    if [ ! -f /root/.ssh/id_ed25519 ]; then
        ensure_dir /root/.ssh 700 root root >/dev/null || true
        ssh-keygen -q -t ed25519 -N '' -C "heroky-backup@$(cat /proc/sys/kernel/hostname)" \
            -f /root/.ssh/id_ed25519
        changed "generated the backup ssh key"
    else
        dim "already done: backup ssh key"
    fi

    track "cronie enabled" ensure_enabled cronie.service
    systemctl is-active --quiet cronie \
        || { systemctl start cronie; changed "started cronie"; }

    if ! cmp -s "$HEROKY_LIB/templates/heroky-doctor.cron" /etc/cron.d/heroky-doctor; then
        install -m 644 "$HEROKY_LIB/templates/heroky-doctor.cron" /etc/cron.d/heroky-doctor
        changed "installed the doctor cron job"
    else
        dim "already done: doctor cron job"
    fi
}

# ---------------------------------------------------------------- monitoring

setup_monitoring() {
    log "monitoring"

    # Prometheus pulls metrics over HTTP, so an "exporter" is just an
    # endpoint. node_exporter is bound to loopback: nothing outside the
    # machine needs to scrape it, and the firewall does not open 9100.
    if ! cmp -s "$HEROKY_LIB/templates/prometheus.yml" /etc/prometheus/prometheus.yml; then
        ensure_dir /etc/prometheus 755 root root >/dev/null || true
        install -m 644 "$HEROKY_LIB/templates/prometheus.yml" /etc/prometheus/prometheus.yml
        changed "installed prometheus.yml"
        systemctl is-active --quiet prometheus && systemctl reload-or-restart prometheus
    else
        dim "already done: prometheus.yml"
    fi

    # Grafana provisioning: datasource and dashboards declared as files, so
    # a rebuilt server comes back configured instead of needing someone to
    # click through the UI.
    local gp=/etc/grafana/provisioning
    ensure_dir "$gp/datasources" 755 root root >/dev/null || true
    ensure_dir "$gp/dashboards" 755 root root >/dev/null || true
    ensure_dir /var/lib/grafana/dashboards 755 grafana grafana >/dev/null || true

    local f changed_grafana=0
    for f in datasource.yml:"$gp/datasources/heroky.yml" \
             dashboard-provider.yml:"$gp/dashboards/heroky.yml"; do
        local src="${f%%:*}" dst="${f##*:}"
        if ! cmp -s "$HEROKY_LIB/templates/grafana/$src" "$dst"; then
            install -m 644 "$HEROKY_LIB/templates/grafana/$src" "$dst"
            changed "installed $(basename "$dst")"
            changed_grafana=1
        else
            dim "already done: $(basename "$dst")"
        fi
    done

    if ! cmp -s "$HEROKY_LIB/templates/grafana/heroky-lab.json" \
                /var/lib/grafana/dashboards/heroky-lab.json; then
        install -m 644 -o grafana -g grafana \
            "$HEROKY_LIB/templates/grafana/heroky-lab.json" \
            /var/lib/grafana/dashboards/heroky-lab.json
        changed "installed the heroky dashboard"
        changed_grafana=1
    else
        dim "already done: heroky dashboard"
    fi

    # Grafana reachable only through nginx on grafana.lab, never on :3000.
    if ! cmp -s "$HEROKY_LIB/templates/nginx-grafana.conf" "$NGINX_SITES/grafana.conf"; then
        install -m 644 "$HEROKY_LIB/templates/nginx-grafana.conf" "$NGINX_SITES/grafana.conf"
        nginx -t >/dev/null 2>&1 && systemctl reload nginx
        changed "installed the grafana server block"
    else
        dim "already done: grafana server block"
    fi

    # Bind Grafana to loopback, so nginx is the only way in.
    ensure_dir /etc/systemd/system/grafana.service.d 755 root root >/dev/null || true
    if ! cmp -s "$HEROKY_LIB/templates/grafana-override.conf" \
                /etc/systemd/system/grafana.service.d/heroky.conf; then
        install -m 644 "$HEROKY_LIB/templates/grafana-override.conf" \
            /etc/systemd/system/grafana.service.d/heroky.conf
        systemctl daemon-reload
        changed "installed the grafana drop-in (loopback only)"
        changed_grafana=1
    else
        dim "already done: grafana drop-in"
    fi

    local unit
    for unit in prometheus prometheus-node-exporter grafana; do
        track "$unit enabled" ensure_enabled "$unit.service"
        if ! systemctl is-active --quiet "$unit"; then
            systemctl start "$unit"
            changed "started $unit"
        fi
    done

    [ "$changed_grafana" -eq 1 ] && systemctl is-active --quiet grafana \
        && systemctl restart grafana && changed "restarted grafana for new provisioning"
    true
}

# ------------------------------------------------------------- entrypoints

setup_entrypoints() {
    log "command entrypoints"
    local f
    for f in heroky heroky-break heroky-doctor; do
        if [ "$(readlink -f "/usr/local/bin/$f" 2>/dev/null || true)" \
             != "$HEROKY_LIB/bin/$f" ]; then
            ln -sfn "$HEROKY_LIB/bin/$f" "/usr/local/bin/$f"
            changed "linked /usr/local/bin/$f"
        else
            dim "already done: /usr/local/bin/$f"
        fi
    done

    # `break` is a bash reserved word, so it can never be used as a bare
    # command name. `doctor` is not reserved, so it gets a short alias.
    if [ "$(readlink -f /usr/local/bin/doctor 2>/dev/null || true)" \
         != "$HEROKY_LIB/bin/heroky-doctor" ]; then
        ln -sfn "$HEROKY_LIB/bin/heroky-doctor" /usr/local/bin/doctor
        changed "linked /usr/local/bin/doctor"
    else
        dim "already done: /usr/local/bin/doctor"
    fi
}

# --------------------------------------------------------------------- main

main() {
    printf '%sprovisioning %s%s\n\n' "$C_BOLD" "$(cat /proc/sys/kernel/hostname)" "$C_RESET"

    install_packages
    setup_git_user
    setup_sudoers
    setup_nginx
    setup_postgres
    setup_firewall
    setup_systemd
    setup_monitoring
    setup_entrypoints

    echo
    if [ "$CHANGES" -eq 0 ]; then
        printf '%schanges: 0%s - the server already matches this script\n' \
            "$C_GREEN" "$C_RESET"
    else
        printf '%schanges: %s%s\n' "$C_YELLOW" "$CHANGES" "$C_RESET"
    fi
}

main "$@"
