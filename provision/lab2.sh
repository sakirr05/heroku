#!/usr/bin/env bash
#
# provision/lab2.sh - set up the backup server.
#
# lab2 holds backups and nothing else. It runs no apps, no nginx and no
# database, which is the point: the machine that stores the backups should
# have the smallest possible attack surface and should not share a failure
# domain with the machine being backed up.
#
# Usage: sudo ./provision/lab2.sh
#
set -euo pipefail

HEROKY_LIB="${HEROKY_LIB:-/opt/heroky}"
# shellcheck source=lib/common.sh
. "$HEROKY_LIB/lib/common.sh"

require_lab_host
require_root

CHANGES=0
changed() { CHANGES=$((CHANGES + 1)); ok "$*"; }

BACKUP_USER="${BACKUP_USER:-backup}"
BACKUP_DIR="${BACKUP_DIR:-/srv/backups}"

main() {
    printf '%sprovisioning %s (backup server)%s\n\n' \
        "$C_BOLD" "$(cat /proc/sys/kernel/hostname)" "$C_RESET"

    log "packages"
    local missing=()
    for p in rsync zstd postgresql-libs; do
        pacman -Qq "$p" >/dev/null 2>&1 || missing+=("$p")
    done
    if [ ${#missing[@]} -gt 0 ]; then
        pacman -Syu --noconfirm --needed "${missing[@]}"
        changed "installed ${missing[*]}"
    else
        dim "already done: packages present"
    fi

    log "backup user"
    if ! id "$BACKUP_USER" >/dev/null 2>&1; then
        # A real shell, because rsync needs to run a command over ssh.
        # git-shell or nologin would refuse, and rsync would fail with a
        # confusing "connection closed" rather than a permission error.
        useradd --system --create-home --home-dir "/home/$BACKUP_USER" \
                --shell /bin/bash "$BACKUP_USER"
        changed "created the $BACKUP_USER user"
    else
        dim "already done: $BACKUP_USER user exists"
    fi

    if ensure_dir "$BACKUP_DIR" 700 "$BACKUP_USER" "$BACKUP_USER"; then
        changed "created $BACKUP_DIR"
    else
        dim "already done: $BACKUP_DIR"
    fi

    if ensure_dir "/home/$BACKUP_USER/.ssh" 700 "$BACKUP_USER" "$BACKUP_USER"; then
        changed "created the ssh directory for $BACKUP_USER"
    else
        dim "already done: ssh directory"
    fi

    echo
    if [ "$CHANGES" -eq 0 ]; then
        printf '%schanges: 0%s - the server already matches this script\n' \
            "$C_GREEN" "$C_RESET"
    else
        printf '%schanges: %s%s\n' "$C_YELLOW" "$CHANGES" "$C_RESET"
        echo
        info "Now authorise lab1's root key:"
        info "  ssh lab1 'sudo cat /root/.ssh/id_ed25519.pub' |"
        info "    ssh lab2 'sudo tee -a /home/$BACKUP_USER/.ssh/authorized_keys'"
    fi
}

main "$@"
