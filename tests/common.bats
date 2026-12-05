#!/usr/bin/env bats
#
# Tests for lib/common.sh and lib/checks.sh.
#
# These run anywhere - no root, no VM - so CI can run them. Anything that
# needs to change the system lives in tests/scoreboard.sh instead, which runs
# on the lab server.

setup() {
    REPO="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
    export HEROKY_LIB="$REPO"
    export NO_COLOR=1
    # shellcheck source=lib/common.sh
    source "$REPO/lib/common.sh"
    # shellcheck source=lib/checks.sh
    source "$REPO/lib/checks.sh"
    TMP="$BATS_TEST_TMPDIR"
}

# -------------------------------------------------------- validate_app_name

@test "validate_app_name accepts lowercase letters, digits and dashes" {
    run validate_app_name demo-api2
    [ "$status" -eq 0 ]
}

@test "validate_app_name rejects uppercase" {
    run validate_app_name DemoApi
    [ "$status" -ne 0 ]
    [[ "$output" == *"may only contain"* ]]
}

@test "validate_app_name rejects path traversal" {
    run validate_app_name ../etc
    [ "$status" -ne 0 ]
}

@test "validate_app_name rejects an empty name" {
    run validate_app_name ""
    [ "$status" -ne 0 ]
    [[ "$output" == *"cannot be empty"* ]]
}

@test "validate_app_name rejects a leading or trailing dash" {
    run validate_app_name -demo
    [ "$status" -ne 0 ]
    run validate_app_name demo-
    [ "$status" -ne 0 ]
}

@test "validate_app_name rejects names over 32 characters" {
    run validate_app_name "$(printf 'a%.0s' $(seq 1 33))"
    [ "$status" -ne 0 ]
    [[ "$output" == *"too long"* ]]
}

# ---------------------------------------------------------------- app_port

@test "app_port is deterministic for the same name" {
    a="$(app_port demo)"
    b="$(app_port demo)"
    [ "$a" = "$b" ]
}

@test "app_port stays inside the allocated range" {
    port="$(app_port some-app)"
    [ "$port" -ge "$HEROKY_PORT_BASE" ]
    [ "$port" -lt "$((HEROKY_PORT_BASE + 1000))" ]
}

@test "app_port differs between apps" {
    [ "$(app_port alpha)" != "$(app_port beta)" ]
}

# ------------------------------------------------------- idempotency helpers

@test "ensure_line adds a line once and reports no change on a repeat" {
    file="$TMP/conf"
    run ensure_line "$file" "PermitRootLogin no"
    [ "$status" -eq 0 ]
    run ensure_line "$file" "PermitRootLogin no"
    [ "$status" -eq 1 ]
    [ "$(grep -c 'PermitRootLogin no' "$file")" -eq 1 ]
}

@test "ensure_dir creates a directory and fixes its mode" {
    dir="$TMP/a/b/c"
    run ensure_dir "$dir" 700
    [ "$status" -eq 0 ]
    [ -d "$dir" ]
    [ "$(stat -c '%a' "$dir")" = "700" ]

    run ensure_dir "$dir" 700
    [ "$status" -eq 1 ]

    chmod 777 "$dir"
    run ensure_dir "$dir" 700
    [ "$status" -eq 0 ]
    [ "$(stat -c '%a' "$dir")" = "700" ]
}

@test "ensure_file writes contents, sets the mode, and is idempotent" {
    target="$TMP/env"
    owner="$(id -un):$(id -gn)"

    # Not `run bash -c ...`: that starts a fresh shell where the sourced
    # library function does not exist. Call it directly and capture the
    # status, since a return of 1 means "nothing to change" rather than
    # an error.
    rc=0
    printf 'KEY=value\n' | ensure_file "$target" 600 "$owner" || rc=$?
    [ "$rc" -eq 0 ]
    [ "$(cat "$target")" = "KEY=value" ]
    [ "$(stat -c '%a' "$target")" = "600" ]

    rc=0
    printf 'KEY=value\n' | ensure_file "$target" 600 "$owner" || rc=$?
    [ "$rc" -eq 1 ]
}

@test "ensure_file rewrites when the contents change" {
    target="$TMP/env2"
    owner="$(id -un):$(id -gn)"
    printf 'A=1\n' | ensure_file "$target" 600 "$owner" || true
    printf 'A=2\n' | ensure_file "$target" 600 "$owner" || true
    [ "$(cat "$target")" = "A=2" ]
}

@test "timestamp is 14 digits of UTC" {
    ts="$(timestamp)"
    [[ "$ts" =~ ^[0-9]{14}$ ]]
}

# ------------------------------------------------------------- check helpers

@test "gt compares decimals without bc" {
    run gt 2.5 1.0
    [ "$status" -eq 0 ]
    run gt 1.0 2.5
    [ "$status" -ne 0 ]
    run gt 4.00 4
    [ "$status" -ne 0 ]
}

@test "worst returns the higher severity" {
    [ "$(worst 0 2)" = "2" ]
    [ "$(worst 1 0)" = "1" ]
    [ "$(worst 2 1)" = "2" ]
}

# --------------------------------------------------------------- the guard

@test "heroky-break refuses to run on a host not named lab*" {
    # The machine running the tests is not a lab VM, so this must refuse.
    # If this test ever fails, the safety guard has regressed.
    run env HEROKY_LIB="$REPO" "$REPO/bin/heroky-break" disk-full
    [ "$status" -eq 3 ]
    [[ "$output" == *"refusing to run on host"* ]]
}

@test "heroky-break --list works without root and changes nothing" {
    run env HEROKY_LIB="$REPO" "$REPO/bin/heroky-break" --list
    [ "$status" -eq 0 ]
    [[ "$output" == *"disk-full"* ]]
    [[ "$output" == *"crashloop"* ]]
}

@test "heroky-break lists exactly twelve faults" {
    count="$(env HEROKY_LIB="$REPO" "$REPO/bin/heroky-break" --list | tail -n +2 | grep -c .)"
    [ "$count" -eq 12 ]
}

@test "heroky-doctor --list names every check function" {
    run env HEROKY_LIB="$REPO" "$REPO/bin/heroky-doctor" --list
    [ "$status" -eq 0 ]
    [[ "$output" == *"check_load"* ]]
    [[ "$output" == *"check_apps"* ]]
}

@test "heroky-doctor --help exits cleanly" {
    run env HEROKY_LIB="$REPO" "$REPO/bin/heroky-doctor" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"exit codes"* ]]
}

@test "every check function named in doctor actually exists" {
    # Catches a check listed in bin/heroky-doctor but never implemented,
    # which would otherwise only show up at runtime.
    # Take the LAST field: check names contain spaces ("load average"),
    # so `read -r name fn` would split the name and never see the function.
    while read -r fn; do
        [ -n "$fn" ] || continue
        declare -F "$fn" >/dev/null
    done < <(env HEROKY_LIB="$REPO" "$REPO/bin/heroky-doctor" --list | awk '{print $NF}')
}
