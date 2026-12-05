#!/usr/bin/env bash
#
# lib/db.sh - the Postgres add-on, i.e. `heroku addons:create
# heroku-postgresql` done by hand.
#
# One role and one database per app, and a DATABASE_URL injected into the
# app's config vars. The interesting part is not creating the database - it
# is making sure app A cannot reach app B's data, which Postgres does NOT
# give you by default.
#

[ -n "${HEROKY_DB_SOURCED:-}" ] && return 0
HEROKY_DB_SOURCED=1

PG_USER="${PG_USER:-postgres}"

psql_as_super() {
    # -X ignores ~/.psqlrc, -q quiet, -A unaligned, -t tuples only: the
    # combination makes output parseable instead of pretty.
    runuser -u "$PG_USER" -- psql -XqAt -v ON_ERROR_STOP=1 "$@"
}

db_exists() {
    [ "$(psql_as_super -c "SELECT 1 FROM pg_database WHERE datname = '$1'")" = "1" ]
}

role_exists() {
    [ "$(psql_as_super -c "SELECT 1 FROM pg_roles WHERE rolname = '$1'")" = "1" ]
}

# db_create APP
db_create() {
    local app="$1"
    validate_app_name "$app"
    app_exists "$app" || die "no such app: $app"

    systemctl is-active --quiet postgresql \
        || die "postgresql is not running (run provision/lab1.sh)"

    local pw
    pw="$(head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | cut -c1-24)"

    if role_exists "$app"; then
        info "role $app exists; rotating its password"
        psql_as_super -c "ALTER ROLE \"$app\" WITH PASSWORD '$pw'"
    else
        # NOCREATEDB NOCREATEROLE NOSUPERUSER: the app can use its own
        # database and nothing else. LOGIN because it connects over TCP.
        psql_as_super -c "CREATE ROLE \"$app\" WITH LOGIN PASSWORD '$pw' \
                          NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT"
        ok "created role $app"
    fi

    if db_exists "$app"; then
        info "database $app already exists"
    else
        # createdb rather than psql: CREATE DATABASE cannot run inside the
        # transaction block that ON_ERROR_STOP implies.
        runuser -u "$PG_USER" -- createdb -O "$app" "$app"
        ok "created database $app owned by $app"
    fi

    db_lock_down "$app"

    local url="postgresql://$app:$pw@127.0.0.1:5432/$app"
    app_config_set "$app" "DATABASE_URL=$url" >/dev/null
    ok "DATABASE_URL written to $HEROKY_APPS/$app/env (mode 600)"
    info "psql: runuser -u $app -- psql \"\$DATABASE_URL\""
}

# This is the part people miss.
#
# Postgres grants CONNECT on every new database to the PUBLIC role, which
# every role inherits. So by default app-a CAN connect to app-b's database.
# It cannot read app-b's tables, but it can connect, enumerate schemas and
# see metadata - and "they can connect but not SELECT" is not an isolation
# story worth defending.
#
# Since Postgres 15 the public SCHEMA is no longer world-writable, but
# database-level CONNECT still is, so this revoke is still required.
db_lock_down() {
    local app="$1"
    psql_as_super -c "REVOKE ALL ON DATABASE \"$app\" FROM PUBLIC"
    psql_as_super -c "GRANT CONNECT, TEMPORARY ON DATABASE \"$app\" TO \"$app\""
    psql_as_super -d "$app" -c "REVOKE ALL ON SCHEMA public FROM PUBLIC"
    psql_as_super -d "$app" -c "GRANT ALL ON SCHEMA public TO \"$app\""
    ok "revoked PUBLIC access to database $app"
}

# db_restore_credentials APP DATABASE_URL
#
# Recreate the role and database using the password that is already inside
# the restored DATABASE_URL, instead of minting a new one. Generating a
# fresh password during a restore would leave the restored config var
# pointing at a credential that no longer works - the app would come back
# up and then fail to reach its own database.
db_restore_credentials() {
    local app="$1" url="$2"
    local pw
    pw="$(printf '%s' "$url" | sed -n 's|^postgresql://[^:]*:\([^@]*\)@.*|\1|p')"
    [ -n "$pw" ] || return 1

    if role_exists "$app"; then
        psql_as_super -c "ALTER ROLE \"$app\" WITH LOGIN PASSWORD '$pw'"
    else
        psql_as_super -c "CREATE ROLE \"$app\" WITH LOGIN PASSWORD '$pw' \
                          NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT"
    fi

    db_exists "$app" || runuser -u "$PG_USER" -- createdb -O "$app" "$app"
    db_lock_down "$app" >/dev/null
    ok "restored the database role for $app with its backed-up credential"
}

db_destroy() {
    local app="$1"
    validate_app_name "$app"
    if db_exists "$app"; then
        runuser -u "$PG_USER" -- dropdb --if-exists "$app"
        ok "dropped database $app"
    fi
    if role_exists "$app"; then
        psql_as_super -c "DROP ROLE IF EXISTS \"$app\""
        ok "dropped role $app"
    fi
}

db_list() {
    printf '%-20s %-20s %s\n' DATABASE OWNER SIZE
    psql_as_super -F$'\t' -c "
        SELECT d.datname,
               pg_catalog.pg_get_userbyid(d.datdba),
               pg_size_pretty(pg_database_size(d.datname))
          FROM pg_database d
         WHERE NOT d.datistemplate AND d.datname <> 'postgres'
         ORDER BY d.datname" \
        | while IFS=$'\t' read -r name owner size; do
              printf '%-20s %-20s %s\n' "$name" "$owner" "$size"
          done
}
