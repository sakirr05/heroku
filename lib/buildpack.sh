#!/usr/bin/env bash
#
# lib/buildpack.sh - work out what kind of app this is, and build it.
#
# This is the piece that makes `git push` feel like magic. There is no magic:
# it is a pair of `if` statements looking for a file that gives the app type
# away, exactly as Heroku's buildpacks do.
#
#   requirements.txt  ->  python: venv + pip + a process under systemd
#   package.json      ->  static: npm build + nginx serves the output
#
# Everything it produces lives inside the release directory, so two releases
# of the same app never share a venv or a node_modules.
#

[ -n "${HEROKY_BUILDPACK_SOURCED:-}" ] && return 0
HEROKY_BUILDPACK_SOURCED=1

# ------------------------------------------------------------------- detect

# Print the buildpack name for a source tree, or nothing if unrecognised.
buildpack_detect() {
    local src="$1"

    if [ -f "$src/requirements.txt" ]; then
        echo python
    elif [ -f "$src/package.json" ]; then
        echo static
    fi
}

# ------------------------------------------------------------------- python

# Read the web process out of a Procfile, the way Heroku does.
# A Procfile line looks like:  web: uvicorn app:app --port $PORT
procfile_web_command() {
    local src="$1"
    [ -f "$src/Procfile" ] || return 1
    sed -n 's/^web:[[:space:]]*//p' "$src/Procfile" | head -1
}

build_python() {
    local app="$1" release="$2"
    local port
    port="$(app_port "$app")"

    log "python buildpack: creating a virtualenv"
    # --copies rather than symlinks: the venv must keep working even if the
    # system python is upgraded under it.
    python -m venv --copies "$release/venv"

    log "installing dependencies"
    # --no-cache-dir keeps pip's cache out of the release, which would
    # otherwise be copied into every future release's disk usage.
    "$release/venv/bin/pip" install --quiet --no-cache-dir --upgrade pip
    "$release/venv/bin/pip" install --quiet --no-cache-dir -r "$release/requirements.txt"

    local cmd
    if cmd="$(procfile_web_command "$release")"; then
        log "using the Procfile web command"
    else
        # Sensible default for the FastAPI/uvicorn case.
        # SC2016: $PORT must stay literal - it is resolved at start time from
        # the EnvironmentFile, not frozen in at build time.
        # shellcheck disable=SC2016
        cmd='uvicorn app:app --host 127.0.0.1 --port $PORT'
        log "no Procfile, defaulting to: $cmd"
    fi

    mkdir -p "$release/.heroky"
    # The start script is the contract between the buildpack and the systemd
    # unit: the unit runs .heroky/start and does not care what is inside it.
    #
    # 'cmd' is written unexpanded on purpose, so $PORT is resolved at start
    # time from the EnvironmentFile rather than frozen in at build time.
    cat > "$release/.heroky/start" <<START
#!/usr/bin/env bash
set -euo pipefail
cd "\$(dirname "\$0")/.."
export PATH="\$PWD/venv/bin:\$PATH"
exec $cmd
START
    chmod 755 "$release/.heroky/start"

    printf 'python\n' > "$release/.heroky/buildpack"
    printf '%s\n' "$port" > "$release/.heroky/port"
    log "python build complete (port $port)"
}

# ------------------------------------------------------------------- static

build_static() {
    local app="$1" release="$2"

    log "static buildpack: installing node dependencies"
    cd "$release"

    # npm ci is the reproducible install: it obeys the lockfile exactly and
    # fails if the lockfile and package.json disagree. It needs a lockfile,
    # so fall back to npm install when there is not one.
    if [ -f package-lock.json ]; then
        npm ci --no-audit --no-fund --silent
    else
        warn "no package-lock.json; falling back to npm install"
        npm install --no-audit --no-fund --silent
    fi

    if npm run 2>/dev/null | grep -q '^  build'; then
        log "running npm run build"
        npm run build --silent
    else
        warn "no build script; serving the source tree as-is"
    fi

    # Find the build output. Vite writes dist/, create-react-app writes
    # build/, and a hand-written site may just have index.html at the root.
    local docroot=""
    local candidate
    for candidate in dist build public .; do
        if [ -f "$release/$candidate/index.html" ]; then
            docroot="$candidate"
            break
        fi
    done
    [ -n "$docroot" ] || die "static build produced no index.html (looked in dist, build, public, .)"

    log "document root: $docroot"

    mkdir -p "$release/.heroky"
    printf 'static\n' > "$release/.heroky/buildpack"
    printf '%s\n' "$docroot" > "$release/.heroky/docroot"
    # The marker the deploy path and doctor both look for: a static app has
    # no service unit to supervise.
    touch "$release/.heroky-static"

    # node_modules is build-time only and is by far the biggest thing in the
    # release. Dropping it keeps five retained releases affordable.
    if [ "$docroot" != "." ] && [ -d "$release/node_modules" ]; then
        local size
        size="$(du -sh "$release/node_modules" 2>/dev/null | cut -f1)"
        rm -rf "$release/node_modules"
        log "removed node_modules ($size) - build output is all that is served"
    fi

    log "static build complete"
}

# -------------------------------------------------------------------- entry

# buildpack_build APP RELEASE_DIR
buildpack_build() {
    local app="$1" release="$2"
    local kind
    kind="$(buildpack_detect "$release")"

    case "$kind" in
        python) build_python "$app" "$release" ;;
        static) build_static "$app" "$release" ;;
        "")
            die "no buildpack matched. Add a requirements.txt (python) or a package.json (static)."
            ;;
    esac
}

# Allow this file to be run directly, which is how the deploy path invokes it
# as the unprivileged app user:
#   runuser -u demo-api -- /opt/heroky/lib/buildpack.sh demo-api /srv/.../release
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
    set -euo pipefail
    HEROKY_LIB="${HEROKY_LIB:-/opt/heroky}"
    # shellcheck source=lib/common.sh
    . "$HEROKY_LIB/lib/common.sh"
    buildpack_build "${1:?app name}" "${2:?release dir}"
fi
