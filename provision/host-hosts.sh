#!/usr/bin/env bash
#
# host-hosts.sh - map the lab's hostnames on the DEVELOPER's machine.
#
# The platform routes by Host header (demo-api.lab, grafana.lab), so a
# browser on the host has to resolve those names to the VM. libvirt's DNS
# serves the VMs, not the host, so the simplest correct answer is
# /etc/hosts.
#
# Idempotent: the managed block between the markers is rewritten, never
# appended to.
#
# Usage: sudo ./provision/host-hosts.sh [vm ...]
#
set -euo pipefail

VMS=("$@")
[ ${#VMS[@]} -eq 0 ] && VMS=(lab1)

HOSTS_FILE="${HOSTS_FILE:-/etc/hosts}"
BEGIN="# >>> heroky lab (managed by provision/host-hosts.sh) >>>"
END="# <<< heroky lab <<<"
# The hostnames the platform serves. Add an app here when you create one.
NAMES="${NAMES:-demo-api.lab demo-web.lab grafana.lab}"

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m!!!\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "needs root to write $HOSTS_FILE"

block="$BEGIN"
found=0
for vm in "${VMS[@]}"; do
    ip="$(virsh -q domifaddr "$vm" --source lease 2>/dev/null \
          | awk 'NR==1 { sub(/\/.*/, "", $4); print $4 }')"
    if [ -z "$ip" ]; then
        log "skipping $vm (no lease)"
        continue
    fi
    found=$((found + 1))
    log "$vm -> $ip"
    block+="
$ip $vm $vm.lab"
    # Only lab1 serves apps; lab2 is a backup target.
    if [ "$vm" = "lab1" ]; then
        # shellcheck disable=SC2086
        block+=" $NAMES"
    fi
done
block+="
$END"

[ "$found" -gt 0 ] || die "no lab VMs with addresses were found"

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

awk -v b="$BEGIN" -v e="$END" '
    $0 == b { skip = 1 }
    !skip   { print }
    $0 == e { skip = 0 }
' "$HOSTS_FILE" > "$tmp"

printf '%s\n' "$(cat "$tmp")" > "$HOSTS_FILE"
printf '\n%s\n' "$block" >> "$HOSTS_FILE"

log "updated $HOSTS_FILE"
