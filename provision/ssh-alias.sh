#!/usr/bin/env bash
#
# ssh-alias.sh - write (or refresh) ~/.ssh/config entries for the lab VMs.
#
# The VMs get their addresses from libvirt's DHCP, so the address can change
# after a rebuild. This script looks the current address up and rewrites the
# block between two marker lines, which makes it idempotent: run it as often
# as you like and the file never grows.
#
# Usage: ./provision/ssh-alias.sh [vm ...]        (default: lab1 lab2)
#
set -euo pipefail

VMS=("$@")
[ ${#VMS[@]} -eq 0 ] && VMS=(lab1 lab2)

SSH_CONFIG="${SSH_CONFIG:-$HOME/.ssh/config}"
KEY="${KEY:-$HOME/.ssh/heroky_lab_ed25519}"
ADMIN_USER="${ADMIN_USER:-naman}"
BEGIN="# >>> heroky lab (managed by provision/ssh-alias.sh) >>>"
END="# <<< heroky lab <<<"

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m!!!\033[0m %s\n' "$*" >&2; exit 1; }

[ -f "$KEY" ] || die "ssh key not found: $KEY"

# Ask libvirt for the lease rather than guessing.
vm_address() {
    local vm="$1"
    sudo virsh -q domifaddr "$vm" --source lease 2>/dev/null \
        | awk 'NR==1 { sub(/\/.*/, "", $4); print $4 }'
}

block="$BEGIN"
found=0
for vm in "${VMS[@]}"; do
    if ! sudo virsh dominfo "$vm" >/dev/null 2>&1; then
        log "skipping $vm (no such domain)"
        continue
    fi
    ip="$(vm_address "$vm")"
    if [ -z "$ip" ]; then
        log "skipping $vm (no DHCP lease yet)"
        continue
    fi
    log "$vm -> $ip"
    found=$((found + 1))
    block+="
Host $vm
    HostName $ip
    User $ADMIN_USER
    IdentityFile $KEY
    IdentitiesOnly yes
    StrictHostKeyChecking accept-new
    UserKnownHostsFile ~/.ssh/known_hosts_heroky
"
done
block+="$END"

[ "$found" -gt 0 ] || die "no lab VMs with addresses were found"

mkdir -p "$(dirname "$SSH_CONFIG")"
chmod 700 "$(dirname "$SSH_CONFIG")"
touch "$SSH_CONFIG"
chmod 600 "$SSH_CONFIG"

# Replace the old managed block, if any, then append the new one.
tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
awk -v b="$BEGIN" -v e="$END" '
    $0 == b { skip = 1 }
    !skip   { print }
    $0 == e { skip = 0 }
' "$SSH_CONFIG" > "$tmp"

# Collapse any trailing blank lines, then add the block.
printf '%s\n' "$(cat "$tmp")" > "$SSH_CONFIG"
printf '\n%s\n' "$block" >> "$SSH_CONFIG"

log "updated $SSH_CONFIG"
