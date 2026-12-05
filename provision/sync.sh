#!/usr/bin/env bash
#
# sync.sh - copy this repo to a lab VM and link its entrypoints into PATH.
#
# The platform lives at /opt/heroky on the server; bin/heroky, bin/break and
# bin/heroky-doctor are symlinked into /usr/local/bin.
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

# Install the entrypoints. Note the name: `break` is a bash reserved word, so
# a command called `break` can never be invoked as a bare word. The tool is
# installed as heroky-break instead, and `heroky break ...` dispatches to it.
# shellcheck disable=SC2029
ssh "$VM" "
    sudo chmod +x $DEST/bin/* $DEST/provision/*.sh 2>/dev/null || true
    for f in heroky heroky-break heroky-doctor; do
        [ -f $DEST/bin/\$f ] && sudo ln -sfn $DEST/bin/\$f /usr/local/bin/\$f
    done
    [ -f $DEST/bin/heroky-doctor ] && sudo ln -sfn $DEST/bin/heroky-doctor /usr/local/bin/doctor
    sudo rm -f /usr/local/bin/break
    true
"

log "synced. entrypoints: $(ssh "$VM" 'ls /usr/local/bin 2>/dev/null | tr "\n" " "')"
