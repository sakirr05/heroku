#!/usr/bin/env bash
#
# lib/apps.sh - the app lifecycle: create, configure, deploy, roll back.
#
# Layout for one app, all of it under /srv so it lives on its own disk:
#
#   /srv/git/<app>.git              bare repo, owned by the git user
#   /srv/apps/<app>/env             config vars, mode 600, owned by the app
#   /srv/apps/<app>/releases/<ts>/  one immutable release per push
#   /srv/apps/<app>/current ->      symlink to the live release
#   /srv/apps/<app>/shared/         the only writable path at runtime
#
# A release is never modified after it is built. Deploying means building a
# new one and moving a symlink; rolling back means moving the symlink back.
# That is what makes a rollback take under a second.
#

[ -n "${HEROKY_APPS_SOURCED:-}" ] && return 0
HEROKY_APPS_SOURCED=1

GIT_USER="${GIT_USER:-git}"
NGINX_SITES="${NGINX_SITES:-/etc/nginx/sites-enabled}"
TLS_DIR="${TLS_DIR:-/etc/heroky/tls}"

# ------------------------------------------------------------------- create

app_create() {
    local app="$1"
    validate_app_name "$app"

    if app_exists "$app"; then
        die "app '$app' already exists"
    fi

    local home="$HEROKY_APPS/$app"
    local port
    port="$(app_port "$app")"

    log "creating app '$app' on port $port"

    # One unprivileged system user per app. This is the whole isolation
    # story: different uid, so one app cannot read another's secrets.
    if ensure_system_user "$app" "$home"; then
        ok "created system user $app"
    else
        info "system user $app already exists"
    fi

    # 751 on the app directory: the owner has full access, and "others"
    # (which includes nginx's http user) may traverse into it to reach a
    # static document root, but may not list what is inside.
    ensure_dir "$home" 751 "$app" "$app" || true
    ensure_dir "$home/releases" 755 "$app" "$app" || true
    ensure_dir "$home/shared" 750 "$app" "$app" || true

    # Config vars. 600 means only this app's user and root can read it.
    if [ ! -f "$home/env" ]; then
        printf 'PORT=%s\nHEROKY_APP=%s\n' "$port" "$app" \
            | ensure_file "$home/env" 600 "$app:$app" || true
        ok "wrote $home/env (mode 600)"
    fi

    app_create_repo "$app"

    ok "app '$app' created. Push to it with:"
    info "git remote add lab1 $GIT_USER@lab1:$HEROKY_REPOS/$app.git"
    info "git push lab1 main"
}

app_create_repo() {
    local app="$1"
    local repo="$HEROKY_REPOS/$app.git"

    ensure_dir "$HEROKY_REPOS" 755 "$GIT_USER" "$GIT_USER" || true

    if [ ! -d "$repo" ]; then
        git init --bare --quiet "$repo"
        ok "created bare repo $repo"
    fi

    # The hook is what turns `git push` into a deploy.
    local hook="$repo/hooks/post-receive"
    sed "s|@APP@|$app|g" "$HEROKY_LIB/templates/post-receive" > "$hook"
    chmod 755 "$hook"
    chown -R "$GIT_USER:$GIT_USER" "$repo"
}

app_destroy() {
    local app="$1"
    validate_app_name "$app"
    app_exists "$app" || die "no such app: $app"

    log "destroying $app"
    systemctl disable --now "app@$app" 2>/dev/null || true
    systemctl reset-failed "app@$app" 2>/dev/null || true
    rm -f "$NGINX_SITES/$app.conf"
    nginx_reload_if_valid
    rm -rf "$HEROKY_APPS/${app:?}" "$HEROKY_REPOS/${app:?}.git"
    userdel "$app" 2>/dev/null || true
    ok "destroyed $app"
}

app_list() {
    [ -d "$HEROKY_APPS" ] || { info "no apps"; return 0; }
    printf '%-20s %-10s %-8s %-10s %s\n' APP BUILDPACK PORT STATE RELEASES
    local dir app kind state count
    for dir in "$HEROKY_APPS"/*; do
        [ -d "$dir" ] || continue
        app="$(basename "$dir")"
        kind="$(cat "$dir/current/.heroky/buildpack" 2>/dev/null || echo '-')"
        if [ -f "$dir/current/.heroky-static" ]; then
            state="static"
        else
            state="$(systemctl is-active "app@$app" 2>/dev/null || echo inactive)"
        fi
        count="$(find "$dir/releases" -maxdepth 1 -mindepth 1 -type d 2>/dev/null | wc -l)"
        printf '%-20s %-10s %-8s %-10s %s\n' \
            "$app" "$kind" "$(app_port "$app")" "$state" "$count"
    done
}

# ------------------------------------------------------------- config vars

app_config_set() {
    local app="$1"; shift
    app_exists "$app" || die "no such app: $app"
    local env_file="$HEROKY_APPS/$app/env"
    local pair key

    for pair in "$@"; do
        case "$pair" in
            *=*) ;;
            *) die "config vars must look like KEY=VALUE (got '$pair')" ;;
        esac
        key="${pair%%=*}"
        # Replace an existing key in place, otherwise append. Without the
        # delete-first step the file would collect duplicate keys and the
        # last one would silently win.
        sed -i "/^${key}=/d" "$env_file"
        printf '%s\n' "$pair" >> "$env_file"
        ok "set $key"
    done

    chmod 600 "$env_file"
    chown "$app:$app" "$env_file"
    app_restart "$app"
}

app_config_get() {
    local app="$1" key="${2:-}"
    app_exists "$app" || die "no such app: $app"
    local env_file="$HEROKY_APPS/$app/env"
    if [ -n "$key" ]; then
        sed -n "s/^${key}=//p" "$env_file"
    else
        cat "$env_file"
    fi
}

app_config_unset() {
    local app="$1" key="$2"
    app_exists "$app" || die "no such app: $app"
    sed -i "/^${key}=/d" "$HEROKY_APPS/$app/env"
    ok "unset $key"
    app_restart "$app"
}

# ------------------------------------------------------------------ deploy

# app_deploy APP [GIT_REF]
#
# Called by the post-receive hook through sudo. Builds a new release and
# makes it live, or leaves the previous release serving if the build fails.
app_deploy() {
    local app="$1" ref="${2:-HEAD}"
    validate_app_name "$app"
    app_exists "$app" || die "no such app: $app (run: heroky apps:create $app)"

    local home="$HEROKY_APPS/$app"
    local repo="$HEROKY_REPOS/$app.git"
    local ts release
    ts="$(timestamp)"
    release="$home/releases/$ts"

    log "deploying $app from $ref"

    mkdir -p "$release"
    # git archive writes a clean tree with no .git directory, so a release
    # contains the code and nothing else. Checking out in place would leave
    # repository metadata inside every release.
    git --git-dir="$repo" archive "$ref" | tar -x -C "$release"
    chown -R "$app:$app" "$release"
    chmod 755 "$release"

    # Build as the app's own user, never as root. A build runs arbitrary code
    # from the repo - setup.py, npm lifecycle scripts - and none of it has
    # any business running with privileges.
    log "building as user $app"
    if ! runuser -u "$app" -- env \
            HEROKY_LIB="$HEROKY_LIB" \
            HOME="$home" \
            PATH=/usr/local/bin:/usr/bin:/bin \
            "$HEROKY_LIB/lib/buildpack.sh" "$app" "$release"; then
        err "build failed; leaving the previous release live"
        rm -rf "$release"
        return 1
    fi

    local kind
    kind="$(cat "$release/.heroky/buildpack")"

    # Everything from here on can fail, and a release directory that never
    # went live must not survive: it would otherwise show up as a rollback
    # target that looks identical to a working release. A release exists
    # only if it was, at some point, serving traffic.
    if ! app_release_finalize "$app" "$kind" "$release"; then
        if [ "$(readlink -f "$home/current" 2>/dev/null || true)" != "$release" ]; then
            err "deploy failed before going live; discarding release $ts"
            rm -rf "$release"
        else
            # It did go live and then the service failed to start, so keep
            # it: it is what "current" points at, and rollback is the cure.
            err "release $ts is live but not healthy; roll back with:"
            info "heroky rollback $app"
        fi
        return 1
    fi

    app_prune_releases "$app"
    ok "deployed $app release $ts"
}

# Everything after a successful build: config, the atomic switch, and
# starting the thing.
# ---------------------------------------------------------------------- tls
#
# A self-signed certificate authority for the lab, and one certificate per
# app signed by it. In the lab this replaces Let's Encrypt, which needs a
# public DNS name and a reachable port 80 that a VM on a NAT network does
# not have. The nginx configuration is identical either way; only where the
# certificate comes from changes.

CA_KEY="$TLS_DIR/lab-ca.key"
CA_CRT="$TLS_DIR/lab-ca.crt"

lab_ca_ensure() {
    ensure_dir "$TLS_DIR" 700 root root >/dev/null || true

    if [ -f "$CA_CRT" ] && [ -f "$CA_KEY" ]; then
        return 1
    fi

    log "creating the lab certificate authority"
    # basicConstraints=critical,CA:TRUE is what makes this usable as an
    # authority. Without it, clients reject certificates it signs.
    openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 3650 \
        -keyout "$CA_KEY" -out "$CA_CRT" \
        -subj "/O=heroky lab/CN=heroky lab CA" \
        -addext "basicConstraints=critical,CA:TRUE" \
        -addext "keyUsage=critical,keyCertSign,cRLSign" 2>/dev/null

    chmod 600 "$CA_KEY"
    chmod 644 "$CA_CRT"
    ok "created the lab CA ($CA_CRT)"
    return 0
}

app_issue_cert() {
    local app="$1"
    local key="$TLS_DIR/$app.key"
    local crt="$TLS_DIR/$app.crt"
    local csr
    csr="$(mktemp)"

    lab_ca_ensure || true

    log "issuing a certificate for $app.lab"
    openssl req -newkey rsa:2048 -nodes -keyout "$key" -out "$csr" \
        -subj "/O=heroky lab/CN=$app.lab" 2>/dev/null

    # A modern client ignores CN entirely and reads subjectAltName, so a
    # certificate without a SAN is rejected however correct its CN looks.
    openssl x509 -req -in "$csr" -CA "$CA_CRT" -CAkey "$CA_KEY" \
        -CAcreateserial -days 825 -sha256 -out "$crt" \
        -extfile <(printf 'subjectAltName=DNS:%s.lab,DNS:%s\nbasicConstraints=CA:FALSE\nkeyUsage=digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\n' "$app" "$app") \
        2>/dev/null

    rm -f "$csr"
    chmod 600 "$key"
    chmod 644 "$crt"
    ok "issued $crt"
}

app_tls_enable() {
    local app="$1"
    app_exists "$app" || die "no such app: $app"

    app_issue_cert "$app"
    touch "$TLS_DIR/$app.enabled"

    local release="$HEROKY_APPS/$app/current"
    local kind
    kind="$(cat "$release/.heroky/buildpack" 2>/dev/null || echo proxy)"
    app_write_nginx "$app" "$kind" "$(readlink -f "$release")" || true

    if nginx_reload_if_valid; then
        ok "https enabled for $app.lab"
        info "verify from the host with:"
        info "  curl --cacert lab-ca.crt -H 'Host: $app.lab' https://lab1/"
    else
        return 1
    fi
}

app_tls_disable() {
    local app="$1"
    app_exists "$app" || die "no such app: $app"
    rm -f "$TLS_DIR/$app.enabled"
    local release="$HEROKY_APPS/$app/current"
    local kind
    kind="$(cat "$release/.heroky/buildpack" 2>/dev/null || echo proxy)"
    app_write_nginx "$app" "$kind" "$(readlink -f "$release")" || true
    nginx_reload_if_valid
    ok "https disabled for $app"
}

app_tls_enabled() {
    [ -f "$TLS_DIR/$1.enabled" ]
}

app_release_finalize() {
    local app="$1" kind="$2" release="$3"
    local home="$HEROKY_APPS/$app"
    local ts
    ts="$(basename "$release")"

    # `|| true` is required, not decorative: app_write_nginx follows the
    # library convention of returning 1 for "nothing needed changing", and
    # under `set -euo pipefail` a bare call would abort the deploy on the
    # second push of an unchanged app. This cost one failed deploy to find.
    app_write_nginx "$app" "$kind" "$release" || true

    # --- the atomic switch -------------------------------------------------
    # `ln -sfn` on an existing symlink is NOT atomic: it unlinks the old one
    # and creates a new one, so there is a window where "current" does not
    # exist. Creating a temporary symlink and renaming it over the old one is
    # a single rename(2) call, which the kernel guarantees is atomic - there
    # is no instant at which a request can see a missing "current".
    ln -sfn "$release" "$home/.current.tmp"
    mv -Tf "$home/.current.tmp" "$home/current"
    chown -h "$app:$app" "$home/current"
    ok "current -> releases/$ts"

    if [ "$kind" = "static" ]; then
        # Nothing to supervise; nginx reads the new files through the symlink.
        nginx_reload_if_valid || return 1
        return 0
    fi

    systemctl enable "app@$app" >/dev/null 2>&1 || true
    systemctl restart "app@$app"
    sleep 1
    if ! systemctl is-active --quiet "app@$app"; then
        err "app@$app failed to start; check: heroky logs $app"
        systemctl status "app@$app" --no-pager 2>&1 | head -8 || true
        return 1
    fi
    ok "app@$app is running"
    nginx_reload_if_valid || true
    return 0
}

app_write_nginx() {
    local app="$1" kind="$2" release="$3"
    ensure_dir "$NGINX_SITES" 755 || true

    local out="$NGINX_SITES/$app.conf"
    local tmp
    tmp="$(mktemp)"

    local suffix=""
    # Same server block, plus certificates and a redirect. Choosing the
    # template here means a deploy of a TLS-enabled app keeps its TLS
    # config instead of silently reverting to plain http.
    app_tls_enabled "$app" && suffix="-tls"

    if [ "$kind" = "static" ]; then
        local docroot
        docroot="$(cat "$release/.heroky/docroot")"
        # Through the symlink, not the release path, so flipping "current"
        # changes what is served without rewriting this file.
        local full="$HEROKY_APPS/$app/current"
        [ "$docroot" = "." ] || full="$full/$docroot"
        # SC2016: the single quotes are the point. envsubst takes a
        # literal list of the names it may replace; without it, every
        # $variable in the template is substituted, including nginx's own
        # $uri and $host.
        # shellcheck disable=SC2016
        APP="$app" DOCROOT="$full" \
            envsubst '${APP} ${DOCROOT}' \
            < "$HEROKY_LIB/templates/nginx-static$suffix.conf.tmpl" > "$tmp"
    else
        # shellcheck disable=SC2016
        APP="$app" PORT="$(app_port "$app")" \
            envsubst '${APP} ${PORT}' \
            < "$HEROKY_LIB/templates/nginx-proxy$suffix.conf.tmpl" > "$tmp"
    fi

    if [ -f "$out" ] && cmp -s "$tmp" "$out"; then
        rm -f "$tmp"
        return 1
    fi
    install -m 644 "$tmp" "$out"
    rm -f "$tmp"
    ok "wrote $out"
    return 0
}

# Never reload nginx without testing first: a reload with a bad config is
# refused, and on a restart it would take every site down. See INCIDENTS.md #7.
nginx_reload_if_valid() {
    if nginx -t >/dev/null 2>&1; then
        systemctl reload nginx 2>/dev/null || systemctl start nginx 2>/dev/null || true
        return 0
    fi
    err "nginx config is invalid, refusing to reload:"
    nginx -t 2>&1 | grep -m1 emerg || true
    return 1
}

# --------------------------------------------------------- releases, rollback

app_releases() {
    local app="$1"
    app_exists "$app" || die "no such app: $app"
    local home="$HEROKY_APPS/$app" current
    current="$(basename "$(readlink -f "$home/current" 2>/dev/null || echo none)")"

    printf '%-18s %-8s %s\n' RELEASE LIVE BUILT
    local dir name
    while read -r dir; do
        name="$(basename "$dir")"
        printf '%-18s %-8s %s\n' "$name" \
            "$([ "$name" = "$current" ] && echo '*' || echo '')" \
            "$(stat -c '%y' "$dir" | cut -d. -f1)"
    done < <(find "$home/releases" -maxdepth 1 -mindepth 1 -type d | sort -r)
}

app_rollback() {
    local app="$1" target="${2:-}"
    app_exists "$app" || die "no such app: $app"
    local home="$HEROKY_APPS/$app" current

    current="$(basename "$(readlink -f "$home/current")")"

    if [ -z "$target" ]; then
        # The newest release that is not the live one.
        target="$(find "$home/releases" -maxdepth 1 -mindepth 1 -type d \
                  -printf '%f\n' | sort -r | grep -v "^$current$" | head -1)"
        [ -n "$target" ] || die "no previous release to roll back to"
    fi
    [ -d "$home/releases/$target" ] || die "no such release: $target"

    log "rolling back $app: $current -> $target"

    # Exactly the same atomic rename as a deploy, in the other direction.
    # No rebuild, which is why this is fast: the old release is still on disk
    # with its venv and its build output intact.
    ln -sfn "$home/releases/$target" "$home/.current.tmp"
    mv -Tf "$home/.current.tmp" "$home/current"
    chown -h "$app:$app" "$home/current"

    if [ -f "$home/current/.heroky-static" ]; then
        nginx_reload_if_valid
    else
        systemctl restart "app@$app"
    fi
    ok "rolled back to $target"
}

# Keep the last N releases. Old ones are what make a rollback instant, but a
# venv or a build output per release adds up, so they cannot be kept forever.
app_prune_releases() {
    local app="$1"
    local home="$HEROKY_APPS/$app" current
    current="$(basename "$(readlink -f "$home/current" 2>/dev/null || true)")"

    local old
    while read -r old; do
        [ -n "$old" ] || continue
        [ "$old" = "$current" ] && continue
        rm -rf "$home/releases/$old"
        info "pruned old release $old"
    done < <(find "$home/releases" -maxdepth 1 -mindepth 1 -type d -printf '%f\n' \
             | sort -r | tail -n +$((HEROKY_RELEASES_KEEP + 1)))
}

# --------------------------------------------------------------- operations

app_restart() {
    local app="$1"
    if [ -f "$HEROKY_APPS/$app/current/.heroky-static" ]; then
        nginx_reload_if_valid
        return 0
    fi
    if systemctl is-enabled --quiet "app@$app" 2>/dev/null \
       || systemctl is-active --quiet "app@$app" 2>/dev/null; then
        systemctl restart "app@$app"
        ok "restarted app@$app"
    fi
}

app_logs() {
    local app="$1"; shift
    app_exists "$app" || die "no such app: $app"
    # journalctl is the whole of `heroku logs`: systemd already captured
    # stdout and stderr of the service, so there is no log file to manage.
    journalctl -u "app@$app" "$@"
}

app_ps() {
    local app="${1:-}"
    if [ -n "$app" ]; then
        systemctl status "app@$app" --no-pager
        return 0
    fi
    systemctl list-units 'app@*' --no-pager
}
