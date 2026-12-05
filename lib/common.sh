#!/usr/bin/env bash
#
# lib/common.sh - shared helpers for heroky, break and doctor.
#
# This file is sourced, never executed, so it deliberately does NOT set
# -euo pipefail: those are decisions for the top-level script to make. A
# library that changes the caller's shell options is a library that breaks
# the caller.
#

# Guard against being sourced twice (e.g. heroky sources this, then sources
# lib/apps.sh which sources it again).
[ -n "${HEROKY_COMMON_SOURCED:-}" ] && return 0
HEROKY_COMMON_SOURCED=1

# ------------------------------------------------------------------- layout

# Where the platform keeps its state on the server. Everything an app owns
# lives under HEROKY_APPS/<app>/.
HEROKY_ROOT="${HEROKY_ROOT:-/srv}"
HEROKY_APPS="${HEROKY_APPS:-$HEROKY_ROOT/apps}"
HEROKY_REPOS="${HEROKY_REPOS:-$HEROKY_ROOT/git}"
HEROKY_BACKUPS="${HEROKY_BACKUPS:-$HEROKY_ROOT/backups}"
HEROKY_LIB="${HEROKY_LIB:-/opt/heroky}"
HEROKY_RELEASES_KEEP="${HEROKY_RELEASES_KEEP:-5}"

# Ports are handed out from this base: the Nth app gets BASE+N. Real Heroku
# injects $PORT the same way, which is why apps must not hardcode a port.
HEROKY_PORT_BASE="${HEROKY_PORT_BASE:-8000}"

# ------------------------------------------------------------------ colours

# Only colourise when stdout is a terminal, and honour NO_COLOR. Piping a
# script's output into a log file should not fill it with escape codes.
# These are consumed by bin/break, bin/doctor and bin/heroky.
# shellcheck disable=SC2034
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_RESET=$'\033[0m'
    C_RED=$'\033[1;31m'
    C_GREEN=$'\033[1;32m'
    C_YELLOW=$'\033[1;33m'
    C_BLUE=$'\033[1;34m'
    C_DIM=$'\033[2m'
    C_BOLD=$'\033[1m'
else
    C_RESET='' C_RED='' C_GREEN='' C_YELLOW='' C_BLUE='' C_DIM='' C_BOLD=''
fi

# --------------------------------------------------------------- messaging

# Normal progress goes to stdout; anything the user must notice goes to
# stderr, so `heroky releases demo > list.txt` captures only the data.
log()  { printf '%s==>%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
info() { printf '    %s\n' "$*"; }
dim()  { printf '%s    %s%s\n' "$C_DIM" "$*" "$C_RESET"; }
ok()   { printf '%s  ok%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%swarn%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
err()  { printf '%s fail%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }

die() {
    err "$*"
    exit 1
}

# ------------------------------------------------------------------ guards

require_root() {
    [ "$(id -u)" -eq 0 ] || die "this needs root; re-run with sudo"
}

# The single most important function in this repo.
#
# break injects real faults: it fills disks, kills services and breaks DNS.
# Running it on a laptop would be a very bad afternoon. So every destructive
# tool calls this first, and it fails closed: an unreadable hostname is
# treated as "not a lab".
require_lab_host() {
    local host
    # /proc/sys/kernel/hostname is always there on Linux, whereas the
    # hostname(1) binary comes from inetutils and may not be installed.
    # Read the kernel's value first and fall back to the tool.
    host="$(cat /proc/sys/kernel/hostname 2>/dev/null \
            || hostname 2>/dev/null || true)"

    case "$host" in
        lab*)
            return 0
            ;;
        *)
            err "refusing to run on host '${host:-unknown}'"
            info "This tool injects real faults and only runs on lab machines"
            info "(hostname starting with 'lab'). Nothing was changed."
            exit 3
            ;;
    esac
}

confirm() {
    local prompt="${1:-Continue?}" reply
    if [ -n "${HEROKY_YES:-}" ]; then
        return 0
    fi
    printf '%s [y/N] ' "$prompt"
    read -r reply
    case "$reply" in
        [yY] | [yY][eE][sS]) return 0 ;;
        *) return 1 ;;
    esac
}

# ------------------------------------------------- idempotency helpers
#
# Everything in provision/ must be safe to run twice. These helpers all
# follow the same shape: look first, change only what is wrong, and say
# nothing when there is nothing to do. That is what makes a second run a
# no-op, which is the whole point of the provisioning rule.

# ensure_dir PATH [MODE] [OWNER] [GROUP]
ensure_dir() {
    local path="$1" mode="${2:-}" owner="${3:-}" group="${4:-}"
    local changed=0

    if [ ! -d "$path" ]; then
        mkdir -p "$path"
        changed=1
    fi
    if [ -n "$mode" ] && [ "$(stat -c '%a' "$path")" != "$mode" ]; then
        chmod "$mode" "$path"
        changed=1
    fi
    if [ -n "$owner" ]; then
        local want="$owner:${group:-$owner}"
        if [ "$(stat -c '%U:%G' "$path")" != "$want" ]; then
            chown "$want" "$path"
            changed=1
        fi
    fi
    return $((changed == 0))
}

# ensure_line FILE LINE - append LINE unless it is already present verbatim.
ensure_line() {
    local file="$1" line="$2"
    [ -f "$file" ] || touch "$file"
    if grep -qxF "$line" "$file"; then
        return 1
    fi
    printf '%s\n' "$line" >> "$file"
    return 0
}

# ensure_file PATH MODE OWNER - create and fix up a file's metadata, taking
# its contents on stdin. Only writes when the contents differ, so timestamps
# (and anything watching them) stay stable across runs.
ensure_file() {
    local path="$1" mode="${2:-644}" owner="${3:-root:root}"
    local tmp changed=0
    tmp="$(mktemp)"
    cat > "$tmp"

    if [ ! -f "$path" ] || ! cmp -s "$tmp" "$path"; then
        install -D -m "$mode" -o "${owner%%:*}" -g "${owner##*:}" "$tmp" "$path"
        changed=1
    else
        if [ "$(stat -c '%a' "$path")" != "$mode" ]; then
            chmod "$mode" "$path"
            changed=1
        fi
        if [ "$(stat -c '%U:%G' "$path")" != "$owner" ]; then
            chown "$owner" "$path"
            changed=1
        fi
    fi
    rm -f "$tmp"
    return $((changed == 0))
}

# ensure_system_user NAME HOME - a locked-down service account, not a person.
ensure_system_user() {
    local user="$1" home="$2"
    if id "$user" >/dev/null 2>&1; then
        return 1
    fi
    # --system: a uid below the normal range, so it never shows up in a
    # login manager. No shell, because nobody should log in as an app.
    useradd --system --home-dir "$home" --shell /usr/sbin/nologin "$user"
    return 0
}

ensure_enabled() {
    local unit="$1"
    if systemctl is-enabled --quiet "$unit" 2>/dev/null; then
        return 1
    fi
    systemctl enable "$unit" >/dev/null
    return 0
}

# ---------------------------------------------------------------- utilities

# A deterministic per-app port, so the nginx config and the service unit
# always agree without needing somewhere to store the number.
app_port() {
    local app="$1" sum
    sum="$(printf '%s' "$app" | cksum | cut -d' ' -f1)"
    echo $((HEROKY_PORT_BASE + (sum % 1000)))
}

app_exists() {
    [ -d "$HEROKY_APPS/$1" ]
}

# Reject anything that would be unsafe as a username, a path component or an
# nginx server_name. Validating once here is why the rest of the code can
# interpolate "$app" freely.
validate_app_name() {
    local app="$1"
    case "$app" in
        "") die "app name cannot be empty" ;;
        *[!a-z0-9-]*) die "app name '$app' may only contain a-z, 0-9 and '-'" ;;
        -* | *-) die "app name '$app' may not start or end with '-'" ;;
    esac
    [ ${#app} -le 32 ] || die "app name '$app' is too long (max 32)"
}

timestamp() {
    date -u +%Y%m%d%H%M%S
}
