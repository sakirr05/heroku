#!/usr/bin/env bash
#
# sync.sh - copy this repo to a lab VM and link its entrypoints into PATH.
#
# The platform lives at /opt/heroky on the server; bin/heroky, bin/break and
# bin/doctor are symlinked into /usr/local/bin so they work as plain commands.
# Day 48 replaces this with a real pacman package.
#
# Usage: ./provision/sync.sh [vm]        (default: lab1)
#
set -euo pipefail

VM="${1:-lab1}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="${DEST:-/opt/heroky}"

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }

log "syncing $REPO_ROOT -> $VM:$DEST"
# SC2029: $DEST is meant to expand here, on the client, so the remote shell
# receives a literal path.
# shellcheck disable=SC2029
ssh "$VM" "sudo install -d -o \$(id -u) -g \$(id -g) -m 755 $DEST"

rsync -a --delete \
    --exclude '.git' \
    --exclude 'node_modules' \
    --exclude '*.qcow2' \
    --exclude '.heroky-lab-secrets' \
    "$REPO_ROOT/" "$VM:$DEST/"

# shellcheck disable=SC2029
ssh "$VM" "sudo chmod +x $DEST/bin/* $DEST/provision/*.sh 2>/dev/null || true
           for f in heroky break doctor; do
               [ -f $DEST/bin/\$f ] && sudo ln -sfn $DEST/bin/\$f /usr/local/bin/\$f
           done
           true"

log "synced. entrypoints: $(ssh "$VM" 'ls /usr/local/bin 2>/dev/null | tr "\n" " "')"
