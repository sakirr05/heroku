#!/usr/bin/env bash
#
# restore-drill.sh - destroy the apps, then rebuild them from the off-host
# backup, and time it.
#
# A backup you have never restored is a hope, not a backup. This drill is
# deliberately harsh:
#
#   * every app is destroyed - users, directories, databases, bare repos
#   * lab1's LOCAL copy of the backups is deleted too, so the restore has
#     to pull from lab2. Restoring from a local copy would prove nothing
#     about the off-host leg, which is the leg that matters when the
#     machine is the thing that failed.
#
# Run on lab1: sudo tests/restore-drill.sh
#
set -euo pipefail

HEROKY_LIB="${HEROKY_LIB:-/opt/heroky}"
# shellcheck source=lib/common.sh
. "$HEROKY_LIB/lib/common.sh"
# shellcheck source=lib/apps.sh
. "$HEROKY_LIB/lib/apps.sh"
# shellcheck source=lib/db.sh
. "$HEROKY_LIB/lib/db.sh"
# shellcheck source=lib/backup.sh
. "$HEROKY_LIB/lib/backup.sh"

require_lab_host
require_root

APPS=(demo-api demo-web)

# A single definition of "is this app serving?", used by every check in this
# script. The first version had the wait loop and the final verification
# written separately, and they disagreed: the loop reported both apps up and
# the verification immediately after reported one down, because nginx was
# still swapping workers after its reload. Retrying here, in one place,
# removes both the duplication and the flake.
app_code() {
    curl -s -o /dev/null -m 5 -H "Host: $1.lab" \
         -w '%{http_code}' http://127.0.0.1/ 2>/dev/null || echo 000
}

app_is_serving() {
    local code
    code="$(app_code "$1")"
    case "$code" in 2* | 3*) return 0 ;; *) return 1 ;; esac
}

serving_count() {
    local app n=0
    for app in "${APPS[@]}"; do
        app_is_serving "$app" && n=$((n + 1))
    done
    echo "$n"
}

wait_until_serving() {
    local want="${#APPS[@]}"
    for _ in $(seq 1 "${1:-40}"); do
        [ "$(serving_count)" -eq "$want" ] && return 0
        sleep 1
    done
    return 1
}

echo "# Restore drill on $(cat /proc/sys/kernel/hostname), $(date -Is)"
echo

# ------------------------------------------------------- 1. before state

echo "## Before"
echo
for app in "${APPS[@]}"; do
    printf '    %-12s HTTP %s\n' "$app" "$(app_code "$app")"
done
rows="$(runuser -u postgres -- psql -XqAt -d demo-api \
        -c 'SELECT count(*) FROM visits' 2>/dev/null || echo '?')"
echo "    demo-api database: $rows row(s) in visits"
latest="$(find "$HEROKY_BACKUPS" -maxdepth 1 -mindepth 1 -type d -printf '%f\n' | sort -r | head -1)"
echo "    newest backup: $latest"
echo

# -------------------------------------------------- 2. destroy everything

echo "## Simulating total loss"
echo
for app in "${APPS[@]}"; do
    HEROKY_YES=1 app_destroy "$app" >/dev/null 2>&1 || true
    db_destroy "$app" >/dev/null 2>&1 || true
    printf '    destroyed %s (user, directories, database, repo)\n' "$app"
done

# And the local backups, so the restore must come from lab2.
rm -rf "${HEROKY_BACKUPS:?}"/*
echo "    deleted lab1's local backup copies"
echo
echo "    verifying the loss is real:"
for app in "${APPS[@]}"; do
    printf '    %-12s HTTP %s\n' "$app" "$(app_code "$app")"
done
printf '    %s apps remain in /srv/apps\n' \
    "$(find "$HEROKY_APPS" -maxdepth 1 -mindepth 1 -type d 2>/dev/null | wc -l)"
echo

# ------------------------------------------------------------ 3. restore

echo "## Restore (timed)"
echo

START="$(date +%s)"

echo "### Pulling the backup back from $BACKUP_HOST"
rsync -az --partial \
    -e "ssh -i $BACKUP_SSH_KEY -o BatchMode=yes -o StrictHostKeyChecking=accept-new" \
    "$BACKUP_USER@$BACKUP_HOST:$BACKUP_REMOTE_DIR/" "$HEROKY_BACKUPS/"

stamp="$(find "$HEROKY_BACKUPS" -maxdepth 1 -mindepth 1 -type d -printf '%f\n' | sort -r | head -1)"
[ -n "$stamp" ] || die "nothing came back from $BACKUP_HOST"
echo "    recovered backup $stamp from $BACKUP_HOST"
echo

echo "### Restoring"
backup_restore "$stamp" 2>&1 | sed 's/^/    /'
echo

# Wait until both apps actually answer, and stop the clock there.
#
# `systemctl reload nginx` returns as soon as systemd has signalled the
# master process; nginx replaces its workers asynchronously. The first
# version of this drill curled immediately after the restore and recorded a
# 404, which looked like a failed restore but was really a race in the test.
#
# Measuring "time until it serves traffic" is also the number that matters:
# nobody cares that a script finished if the site is still down.
echo "### Waiting until both apps serve traffic"
wait_until_serving 40 || true
echo "    $(serving_count) of ${#APPS[@]} apps answering"

END="$(date +%s)"
ELAPSED=$((END - START))
echo

# ------------------------------------------------------------- 4. verify

echo "## After"
echo
# Give a reload still in flight a few seconds before declaring failure.
wait_until_serving 15 || true

# Sample each app ONCE and report that sample. The earlier version called
# serving_count() for the verdict and then app_code() again for the display,
# which meant the summary and the per-app lines were two different
# measurements taken moments apart - and they contradicted each other.
codes=()
for app in "${APPS[@]}"; do
    codes+=("$(app_code "$app")")
done

ok_count=0
for i in "${!APPS[@]}"; do
    printf '    %-12s HTTP %s\n' "${APPS[$i]}" "${codes[$i]}"
    case "${codes[$i]}" in 2* | 3*) ok_count=$((ok_count + 1)) ;; esac
done

rows_after="$(runuser -u postgres -- psql -XqAt -d demo-api \
              -c 'SELECT count(*) FROM visits' 2>/dev/null || echo '?')"
echo "    demo-api database: $rows_after row(s) in visits (was $rows)"

echo "    config vars recovered:"
grep -c . "$HEROKY_APPS/demo-api/env" 2>/dev/null | sed 's/^/        /' || true
echo

echo "## Result"
echo
printf '    apps serving again: %s of %s\n' "$ok_count" "${#APPS[@]}"
printf '    database rows:      %s restored (was %s before the loss)\n' "$rows_after" "$rows"
printf '    **time to restore:  %s seconds** (pull, restore, rebuild, until serving)\n' "$ELAPSED"
echo
if [ "$ok_count" -eq "${#APPS[@]}" ] && [ "$rows_after" = "$rows" ]; then
    echo "    Both apps and the database came back intact."
else
    echo "    INCOMPLETE - investigate before trusting these backups."
fi
