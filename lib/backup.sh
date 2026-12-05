#!/usr/bin/env bash
#
# lib/backup.sh - back the platform up, and ship it off this machine.
#
# What is worth backing up, and what is not:
#
#   back up   the bare git repos (every release can be rebuilt from them),
#             the env files (config vars - irreplaceable), the shared
#             directories (runtime data), and a pg_dump per database.
#
#   skip      the release directories. They are derived: a venv or a
#             node_modules can be rebuilt from the repo, and they are by far
#             the biggest thing on disk. Backing up build output is paying
#             to store something you can regenerate.
#
# A backup that lives on the machine it is backing up is not a backup, so
# every run rsyncs to lab2 and the retention policy is enforced at both ends.
#

[ -n "${HEROKY_BACKUP_SOURCED:-}" ] && return 0
HEROKY_BACKUP_SOURCED=1

# Site-specific settings live in a config file rather than in the script, so
# the backup target can change without editing code. lab1 has no DNS entry
# for lab2 - the libvirt network resolves nothing for us - so this normally
# holds an address.
# shellcheck source=/dev/null
[ -r /etc/heroky/backup.conf ] && . /etc/heroky/backup.conf

BACKUP_HOST="${BACKUP_HOST:-lab2}"
BACKUP_USER="${BACKUP_USER:-backup}"
BACKUP_REMOTE_DIR="${BACKUP_REMOTE_DIR:-/srv/backups}"
BACKUP_KEEP="${BACKUP_KEEP:-5}"
BACKUP_SSH_KEY="${BACKUP_SSH_KEY:-/root/.ssh/id_ed25519}"

backup_run() {
    local stamp dest
    stamp="$(timestamp)"
    dest="$HEROKY_BACKUPS/$stamp"

    log "backup $stamp"
    ensure_dir "$HEROKY_BACKUPS" 700 root root >/dev/null || true
    ensure_dir "$dest" 700 root root >/dev/null || true

    local apps=() app
    for dir in "$HEROKY_APPS"/*; do
        [ -d "$dir" ] || continue
        apps+=("$(basename "$dir")")
    done

    if [ ${#apps[@]} -eq 0 ]; then
        warn "no apps to back up"
    fi

    for app in "${apps[@]}"; do
        backup_app "$app" "$dest"
    done

    # A manifest, so a restore does not have to guess what is in here.
    {
        echo "# heroky backup manifest"
        echo "created=$(date -Is)"
        echo "host=$(cat /proc/sys/kernel/hostname)"
        echo "apps=${apps[*]:-none}"
        echo "heroky_commit=$(git -C "$HEROKY_LIB" rev-parse --short HEAD 2>/dev/null || echo unknown)"
    } > "$dest/MANIFEST"

    # Checksums, so a restore can tell corruption from a bad restore script.
    ( cd "$dest" && sha256sum ./* > SHA256SUMS 2>/dev/null ) || true

    local size
    size="$(du -sh "$dest" | cut -f1)"
    ok "local backup complete: $dest ($size)"

    backup_ship "$stamp"
    backup_prune_local
}

backup_app() {
    local app="$1" dest="$2"

    # tar -c creates an archive; it does NOT compress. The compression is a
    # separate step, here zstd, which is why the extension is .tar.zst.
    # zstd -3 is the sweet spot: near-gzip ratio at several times the speed.
    tar -cf - \
        -C "$HEROKY_APPS" "$app/env" "$app/shared" \
        -C "$HEROKY_REPOS" "$app.git" 2>/dev/null \
        | zstd -3 -q -o "$dest/$app.tar.zst" -f
    ok "archived $app ($(du -h "$dest/$app.tar.zst" | cut -f1))"

    # pg_dump -Fc is the custom format: compressed, and restorable
    # selectively with pg_restore. Plain SQL would need the whole file
    # replayed to get one table back.
    if command -v psql >/dev/null 2>&1 \
       && runuser -u postgres -- psql -XqAt \
              -c "SELECT 1 FROM pg_database WHERE datname = '$app'" 2>/dev/null \
              | grep -q 1; then
        runuser -u postgres -- pg_dump -Fc "$app" > "$dest/$app.dump"
        ok "dumped database $app ($(du -h "$dest/$app.dump" | cut -f1))"
    fi
}

backup_ship() {
    local stamp="$1"

    if [ ! -f "$BACKUP_SSH_KEY" ]; then
        warn "no $BACKUP_SSH_KEY; cannot ship off-host"
        return 1
    fi

    log "shipping to $BACKUP_USER@$BACKUP_HOST:$BACKUP_REMOTE_DIR"

    # -a archive (permissions, times, symlinks), -z compress in flight.
    # --partial so an interrupted transfer resumes instead of restarting.
    # BatchMode=yes so a missing host key fails fast instead of hanging a
    # timer-driven run on a prompt forever.
    if rsync -az --partial --delete-after \
            -e "ssh -i $BACKUP_SSH_KEY -o BatchMode=yes -o StrictHostKeyChecking=accept-new" \
            "$HEROKY_BACKUPS/" \
            "$BACKUP_USER@$BACKUP_HOST:$BACKUP_REMOTE_DIR/"; then
        ok "shipped $stamp to $BACKUP_HOST"
    else
        err "rsync to $BACKUP_HOST failed"
        return 1
    fi
}

# Retention: keep the last N. Without this a timer fills the disk, which is
# a genuinely common way to take a server down with its own backups.
backup_prune_local() {
    local old count
    count="$(find "$HEROKY_BACKUPS" -maxdepth 1 -mindepth 1 -type d | wc -l)"
    [ "$count" -le "$BACKUP_KEEP" ] && return 0

    while read -r old; do
        [ -n "$old" ] || continue
        rm -rf "$HEROKY_BACKUPS/${old:?}"
        info "pruned local backup $old"
    done < <(find "$HEROKY_BACKUPS" -maxdepth 1 -mindepth 1 -type d -printf '%f\n' \
             | sort -r | tail -n +$((BACKUP_KEEP + 1)))
}

backup_list() {
    printf '%-18s %-10s %s\n' BACKUP SIZE CONTENTS
    local dir
    for dir in "$HEROKY_BACKUPS"/*; do
        [ -d "$dir" ] || continue
        printf '%-18s %-10s %s\n' \
            "$(basename "$dir")" \
            "$(du -sh "$dir" | cut -f1)" \
            "$(find "$dir" -maxdepth 1 -name '*.tar.zst' -printf '%f ' 2>/dev/null)"
    done
}

# ------------------------------------------------------------------ restore

# backup_restore STAMP [APP]
#
# Restores config vars, the shared directory, the git repo and the database.
# It deliberately does NOT restore release directories: it re-deploys from
# the restored repo instead, which proves the repo backup is actually usable.
backup_restore() {
    local stamp="$1" only_app="${2:-}"
    local src="$HEROKY_BACKUPS/$stamp"

    [ -d "$src" ] || die "no such backup: $stamp (try: heroky backup:list)"
    log "restoring from $stamp"

    if [ -f "$src/SHA256SUMS" ]; then
        if ( cd "$src" && sha256sum --quiet -c SHA256SUMS 2>/dev/null ); then
            ok "checksums verified"
        else
            warn "checksum mismatch in $stamp - restoring anyway, but the data is suspect"
        fi
    fi

    local archive app
    for archive in "$src"/*.tar.zst; do
        [ -f "$archive" ] || continue
        app="$(basename "$archive" .tar.zst)"
        [ -n "$only_app" ] && [ "$app" != "$only_app" ] && continue

        log "restoring $app"

        # The app user, directories and bare repo must exist before the
        # archive can be unpacked over them.
        app_exists "$app" || app_create "$app" >/dev/null

        zstd -dq -c "$archive" | tar -xf - -C /tmp/heroky-restore-$$ --strip-components=0 2>/dev/null \
            || { mkdir -p "/tmp/heroky-restore-$$" && zstd -dq -c "$archive" | tar -xf - -C "/tmp/heroky-restore-$$"; }

        # env and shared belong under the app directory; the .git goes to
        # the repository root.
        if [ -d "/tmp/heroky-restore-$$/$app" ]; then
            cp -a "/tmp/heroky-restore-$$/$app/env" "$HEROKY_APPS/$app/env"
            chown "$app:$app" "$HEROKY_APPS/$app/env"
            chmod 600 "$HEROKY_APPS/$app/env"
            [ -d "/tmp/heroky-restore-$$/$app/shared" ] \
                && cp -a "/tmp/heroky-restore-$$/$app/shared/." "$HEROKY_APPS/$app/shared/" 2>/dev/null
            chown -R "$app:$app" "$HEROKY_APPS/$app/shared"
            ok "restored config vars and shared data for $app"
        fi

        if [ -d "/tmp/heroky-restore-$$/$app.git" ]; then
            rm -rf "$HEROKY_REPOS/$app.git"
            cp -a "/tmp/heroky-restore-$$/$app.git" "$HEROKY_REPOS/$app.git"
            chown -R git:git "$HEROKY_REPOS/$app.git"
            app_create_repo "$app"
            ok "restored the git repo for $app"
        fi

        rm -rf "/tmp/heroky-restore-$$"

        if [ -f "$src/$app.dump" ]; then
            # Use the credential from the restored env file, so the app's
            # DATABASE_URL still works after the restore.
            local url
            url="$(sed -n 's/^DATABASE_URL=//p' "$HEROKY_APPS/$app/env" 2>/dev/null || true)"
            if [ -n "$url" ]; then
                db_restore_credentials "$app" "$url" || db_create "$app" >/dev/null
            else
                db_create "$app" >/dev/null 2>&1 || true
            fi
            # --clean --if-exists so a restore onto a half-populated
            # database replaces it rather than erroring on every object.
            # if/else rather than `A && B || C`: with the latter, C also
            # runs when A succeeds but B fails, which would report a
            # failure after a perfectly good restore.
            # The dump is fed on STDIN rather than by path: pg_restore runs
            # as the postgres user, which cannot read /srv/backups (mode 700,
            # owned by root). Root opens the file and hands over the
            # descriptor, so no permissions need loosening.
            if runuser -u postgres -- pg_restore --clean --if-exists \
                   -d "$app" < "$src/$app.dump" >/dev/null 2>&1; then
                ok "restored database $app"
            else
                warn "pg_restore reported problems for $app"
            fi
        fi

        # Rebuild from the restored repo. This is the real test: if the
        # backup of the repo is unusable, the deploy fails here.
        if git --git-dir="$HEROKY_REPOS/$app.git" rev-parse main >/dev/null 2>&1; then
            app_deploy "$app" main && ok "redeployed $app from the restored repo"
        else
            warn "no main branch in the restored repo for $app"
        fi
    done

    ok "restore from $stamp complete"
}
