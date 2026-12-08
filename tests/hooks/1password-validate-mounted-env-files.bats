#!/usr/bin/env bats

load "../test_helper"

HOOK_SCRIPT="${PROJECT_ROOT}/hooks/1password-validate-mounted-env-files/hook.sh"

# Per-OS 1Password data directory under a given home (mirrors the primary
# paths find_1password_db searches).
_1password_data_dir() {
    local home="$1"
    case "$(uname -s)" in
        Darwin*)
            echo "${home}/Library/Group Containers/2BUA8C4S2C.com.1password/Library/Application Support/1Password/Data"
            ;;
        *)
            echo "${home}/.config/1Password"
            ;;
    esac
}

# Minimal SQLite DB at the path find_1password_db expects; query_mounts requires objects_associated.
create_minimal_1password_sqlite_fixture() {
    local fake_home="$1"
    local db_path
    db_path="$(_1password_data_dir "$fake_home")/1Password.sqlite"
    mkdir -p "$(dirname "$db_path")"
    sqlite3 "$db_path" 'CREATE TABLE objects_associated (key_name TEXT, data BLOB);'
}

# Build a canonical-input payload for one workspace root (python3 for
# JSON-safe escaping of tmpdir paths).
_canonical_for_root() {
    python3 -c "import json,sys; print(json.dumps({
        'client': 'cursor',
        'event': 'before_shell_execution',
        'type': 'command',
        'workspace_roots': [sys.argv[1]],
        'cwd': sys.argv[1],
        'command': 'echo hi',
        'raw_payload': {},
    }))" "$1"
}

canonical_empty_roots='{"client":"cursor","event":"before_shell_execution","type":"command","workspace_roots":[],"cwd":"","command":"echo hi","raw_payload":{}}'
canonical_one_root='{"client":"cursor","event":"before_shell_execution","type":"command","workspace_roots":["/tmp"],"cwd":"/tmp","command":"echo hi","raw_payload":{}}'


@test "hook outputs exactly one line" {
    run bash -c "echo '$canonical_empty_roots' | bash \"${HOOK_SCRIPT}\""
    [[ $status -eq 0 ]]
    [[ $(echo "$output" | wc -l) -eq 1 ]]
}

@test "hook output has decision and message keys" {
    run bash -c "echo '$canonical_empty_roots' | bash \"${HOOK_SCRIPT}\""
    [[ $status -eq 0 ]]
    local regex='^\{"decision":"allow","message":"","mode":"default","mount_count":0,"deny_reason":null\}$'
    [[ $output =~ $regex ]]
}

@test "deny output has non-empty message" {
    if ! command -v sqlite3 &>/dev/null; then
        skip "sqlite3 not available"
    fi

    export HOME="${BATS_TEST_TMPDIR}/home"
    mkdir -p "$HOME"
    create_minimal_1password_sqlite_fixture "$HOME"

    local ws="${BATS_TEST_TMPDIR}/workspace"
    mkdir -p "$ws/.1password"
    printf '%s\n' 'mount_paths = [".env.missing"]' > "$ws/.1password/environments.toml"

    run env HOME="$HOME" bash "$HOOK_SCRIPT" <<<"$(_canonical_for_root "$ws")"
    [[ $status -eq 1 ]]
    [[ $(printf '%s\n' "$output" | wc -l) -eq 1 ]]
    printf '%s' "$output" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d.get("decision")=="deny" and d.get("message"), d'
}

@test "hook produces no extra lines or stderr" {
    run bash -c "echo '$canonical_empty_roots' | bash \"${HOOK_SCRIPT}\" 2>&1"
    [[ $status -eq 0 ]]
    [[ $(echo "$output" | wc -l) -eq 1 ]]
    [[ $output == '{"decision":"allow","message":"","mode":"default","mount_count":0,"deny_reason":null}' ]]
}

@test "empty workspace_roots returns allow and exit 0" {
    run bash -c "echo '$canonical_empty_roots' | bash \"${HOOK_SCRIPT}\""
    [[ $status -eq 0 ]]
    [[ "$output" == '{"decision":"allow","message":"","mode":"default","mount_count":0,"deny_reason":null}' ]]
}

# ============================================================================
# 1Password database lookup tests (find_1password_db)
# ============================================================================

setup_db_lookup_tests() {
    eval "$(_extract_func find_1password_db "${HOOK_SCRIPT}")"

    export HOME="${BATS_TEST_TMPDIR}/home"
    DB_DIR="${HOME}/.config/1Password"
    mkdir -p "$DB_DIR"
}

# 1password.sqlite and 1Password.sqlite are the same file on case-insensitive
# filesystems (macOS default), so tests that need them distinct only run on Linux.
skip_if_case_insensitive_fs() {
    touch "${BATS_TEST_TMPDIR}/case_probe"
    if [[ -e "${BATS_TEST_TMPDIR}/CASE_PROBE" ]]; then
        skip "filesystem is case-insensitive"
    fi
}

@test "find_1password_db finds lowercase 1password.sqlite" {
    setup_db_lookup_tests
    touch "${DB_DIR}/1password.sqlite"

    run find_1password_db unix

    [[ $status -eq 0 ]]
    [[ "$output" == "${DB_DIR}/1password.sqlite" ]]
}

@test "find_1password_db falls back to 1Password.sqlite" {
    setup_db_lookup_tests
    skip_if_case_insensitive_fs
    touch "${DB_DIR}/1Password.sqlite"

    run find_1password_db unix

    [[ $status -eq 0 ]]
    [[ "$output" == "${DB_DIR}/1Password.sqlite" ]]
}

@test "find_1password_db prefers 1password.sqlite when both exist" {
    setup_db_lookup_tests
    skip_if_case_insensitive_fs
    touch "${DB_DIR}/1Password.sqlite" "${DB_DIR}/1password.sqlite"

    run find_1password_db unix

    [[ $status -eq 0 ]]
    [[ "$output" == "${DB_DIR}/1password.sqlite" ]]
}

# ============================================================================
# TOML mount_paths parsing tests (extract_toml_array_items / parse_toml_mount_paths)
# ============================================================================

# Source the hook functions for unit testing.
# Uses awk to extract top-level function definitions (handles nested braces).
_extract_func() {
    awk "/^$1\(\)/,/^}/" "$2"
}

TOML_TMPFILE=""

setup_toml_tests() {
    source "${PROJECT_ROOT}/lib/json.sh"
    source "${PROJECT_ROOT}/lib/os.sh"
    source "${PROJECT_ROOT}/lib/paths.sh"
    source "${PROJECT_ROOT}/lib/logging.sh"

    eval "$(_extract_func normalize_toml_line "${HOOK_SCRIPT}")"
    eval "$(_extract_func extract_toml_array_items "${HOOK_SCRIPT}")"
    eval "$(_extract_func has_toml_mount_paths_field "${HOOK_SCRIPT}")"
    eval "$(_extract_func parse_toml_mount_paths "${HOOK_SCRIPT}")"

    TOML_TMPFILE=$(mktemp)
}

teardown() {
    if [[ -n "$TOML_TMPFILE" ]]; then
        rm -f "$TOML_TMPFILE"
    fi
}

# Helper: assert output contains exactly the expected lines (order-independent).
assert_lines() {
    local expected=("$@")
    local actual_count
    actual_count=$(echo "$output" | wc -l | tr -d ' ')
    [[ "$actual_count" -eq ${#expected[@]} ]]
    for expected_line in "${expected[@]}"; do
        echo "$output" | grep -qxF "$expected_line"
    done
}

@test "parse_toml_mount_paths handles double-quoted items" {
    setup_toml_tests
    echo 'mount_paths = [".env", ".env.test"]' > "$TOML_TMPFILE"

    run parse_toml_mount_paths "$TOML_TMPFILE"

    [[ $status -eq 0 ]]
    assert_lines ".env" ".env.test"
}

@test "parse_toml_mount_paths handles single-quoted items" {
    setup_toml_tests
    printf "mount_paths = ['.env', '.env.test']\n" > "$TOML_TMPFILE"

    run parse_toml_mount_paths "$TOML_TMPFILE"

    [[ $status -eq 0 ]]
    assert_lines ".env" ".env.test"
}

@test "parse_toml_mount_paths handles mixed single and double quotes" {
    setup_toml_tests
    printf "mount_paths = ['.env', \".env.test\"]\n" > "$TOML_TMPFILE"

    run parse_toml_mount_paths "$TOML_TMPFILE"

    [[ $status -eq 0 ]]
    assert_lines ".env" ".env.test"
}

@test "parse_toml_mount_paths handles multi-line single-quoted items" {
    setup_toml_tests
    cat > "$TOML_TMPFILE" <<'TOML'
mount_paths = [
    '.env',
    '.env.test'
]
TOML

    run parse_toml_mount_paths "$TOML_TMPFILE"

    [[ $status -eq 0 ]]
    assert_lines ".env" ".env.test"
}

@test "parse_toml_mount_paths handles multi-line mixed quotes" {
    setup_toml_tests
    cat > "$TOML_TMPFILE" <<'TOML'
mount_paths = [
    '.env',
    ".env.test"
]
TOML

    run parse_toml_mount_paths "$TOML_TMPFILE"

    [[ $status -eq 0 ]]
    assert_lines ".env" ".env.test"
}

@test "parse_toml_mount_paths still handles empty array" {
    setup_toml_tests
    echo 'mount_paths = []' > "$TOML_TMPFILE"

    run parse_toml_mount_paths "$TOML_TMPFILE"

    [[ $status -eq 0 ]]
    [[ -z "$output" ]]
}

@test "parse_toml_mount_paths handles paths with spaces" {
    setup_toml_tests
    printf "mount_paths = ['.env file', \"other env\"]\n" > "$TOML_TMPFILE"

    run parse_toml_mount_paths "$TOML_TMPFILE"

    [[ $status -eq 0 ]]
    assert_lines ".env file" "other env"
}

@test "parse_toml_mount_paths handles single item array" {
    setup_toml_tests
    printf "mount_paths = ['.env']\n" > "$TOML_TMPFILE"

    run parse_toml_mount_paths "$TOML_TMPFILE"

    [[ $status -eq 0 ]]
    assert_lines ".env"
}

# ============================================================================
# Regression tests for `set -e` aborts on expected non-zero returns
# ============================================================================
#
# find_1password_db, query_mounts, parse_toml_mount_paths and parse_mount
# return non-zero as a normal "not found / can't parse" signal; the hook must
# handle that and decide, not abort under `set -euo pipefail`. The first three
# tests run without sqlite3 (the exact path the `deny` test above skips).

@test "fails open (allow) when no 1Password database is present" {
    # Regression: db_path=$(find_1password_db ...) returns non-zero when no
    # database exists on disk.
    local home="${BATS_TEST_TMPDIR}/home"
    mkdir -p "$home"   # intentionally no 1Password sqlite database

    local ws="${BATS_TEST_TMPDIR}/workspace"
    mkdir -p "$ws"     # no .1password/environments.toml -> default mode

    run env HOME="$home" bash "$HOOK_SCRIPT" <<<"$(_canonical_for_root "$ws")"

    [[ $status -eq 0 ]]
    [[ "$output" == '{"decision":"allow","message":"","mode":"default","mount_count":0,"deny_reason":null}' ]]
}

@test "fails open (allow) when the 1Password database cannot be queried" {
    # Regression: mount_hex_data=$(query_mounts ...) returns non-zero when
    # sqlite3 is missing or the database is invalid/unreadable. A
    # present-but-invalid db file reaches query_mounts and forces the
    # non-zero path regardless of whether sqlite3 is installed.
    local home="${BATS_TEST_TMPDIR}/home"
    local db_dir
    db_dir="$(_1password_data_dir "$home")"
    mkdir -p "$db_dir"
    printf 'not-a-valid-sqlite-database' > "${db_dir}/1Password.sqlite"

    local ws="${BATS_TEST_TMPDIR}/workspace"
    mkdir -p "$ws"

    run env HOME="$home" bash "$HOOK_SCRIPT" <<<"$(_canonical_for_root "$ws")"

    [[ $status -eq 0 ]]
    [[ "$output" == '{"decision":"allow","message":"","mode":"default","mount_count":0,"deny_reason":null}' ]]
}

@test "denies TOML-required mounts even when no 1Password database is present" {
    # Pins configured-mode deny on machines without the desktop database —
    # the behavior the guarded assignments make reachable. Before the fix the
    # hook aborted before validating, so a required-but-missing mount could
    # never block on these machines.
    local home="${BATS_TEST_TMPDIR}/home"
    mkdir -p "$home"   # intentionally no 1Password sqlite database

    local ws="${BATS_TEST_TMPDIR}/workspace"
    mkdir -p "$ws/.1password"
    printf '%s\n' 'mount_paths = [".env.missing"]' > "$ws/.1password/environments.toml"

    run env HOME="$home" bash "$HOOK_SCRIPT" <<<"$(_canonical_for_root "$ws")"

    [[ $status -eq 1 ]]
    [[ $(printf '%s\n' "$output" | wc -l) -eq 1 ]]
    printf '%s' "$output" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d.get("decision")=="deny" and d.get("message"), d'
}

# Set up a fixture DB holding one disabled mount at <ws>/.env, so a hook that
# actually validates it denies with deny_reason "file_disabled". Pass
# "with_bad_row" to insert an unparseable mount row (no mountPath) first.
_setup_disabled_mount_fixture() {
    local home="$1" ws="$2" bad_row="${3:-}"
    mkdir -p "$home" "$ws"
    create_minimal_1password_sqlite_fixture "$home"

    local db_path
    db_path="$(_1password_data_dir "$home")/1Password.sqlite"
    if [[ "$bad_row" == "with_bad_row" ]]; then
        sqlite3 "$db_path" "INSERT INTO objects_associated VALUES ('dev-environment-mount/bad', '{\"isEnabled\":false}');"
    fi
    sqlite3 "$db_path" "INSERT INTO objects_associated VALUES ('dev-environment-mount/disabled', '{\"mountPath\":\"${ws//\'/\'\'}/.env\",\"isEnabled\":false}');"
}

_assert_file_disabled_deny() {
    [[ $status -eq 1 ]]
    [[ $(printf '%s\n' "$output" | wc -l) -eq 1 ]]
    printf '%s' "$output" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d.get("decision")=="deny" and d.get("deny_reason")=="file_disabled", d'
}

@test "falls back to default mode when mount_paths is not an array" {
    # Regression: toml_mounts=$(parse_toml_mount_paths ...) returns non-zero
    # when mount_paths is present but not an array, and the old `$? -ne 0`
    # fallback after it could never run.
    if ! command -v sqlite3 &>/dev/null; then
        skip "sqlite3 not available"
    fi

    local home="${BATS_TEST_TMPDIR}/home"
    local ws="${BATS_TEST_TMPDIR}/workspace"
    _setup_disabled_mount_fixture "$home" "$ws"
    mkdir -p "$ws/.1password"
    printf '%s\n' 'mount_paths = ".env"' > "$ws/.1password/environments.toml"

    run env HOME="$home" bash "$HOOK_SCRIPT" <<<"$(_canonical_for_root "$ws")"

    _assert_file_disabled_deny
}

@test "skips unparseable mount rows in default mode" {
    # Regression: mount_info=$(parse_mount ...) returns non-zero for a row
    # with no mountPath; one bad row must not stop the other mounts being checked.
    if ! command -v sqlite3 &>/dev/null; then
        skip "sqlite3 not available"
    fi

    local home="${BATS_TEST_TMPDIR}/home"
    local ws="${BATS_TEST_TMPDIR}/workspace"
    _setup_disabled_mount_fixture "$home" "$ws" with_bad_row

    run env HOME="$home" bash "$HOOK_SCRIPT" <<<"$(_canonical_for_root "$ws")"

    _assert_file_disabled_deny
}

@test "skips unparseable mount rows in configured mode" {
    # Same as above, for the parse_mount call in the configured-mode loop.
    if ! command -v sqlite3 &>/dev/null; then
        skip "sqlite3 not available"
    fi

    local home="${BATS_TEST_TMPDIR}/home"
    local ws="${BATS_TEST_TMPDIR}/workspace"
    _setup_disabled_mount_fixture "$home" "$ws" with_bad_row
    mkdir -p "$ws/.1password"
    printf '%s\n' 'mount_paths = [".env"]' > "$ws/.1password/environments.toml"

    run env HOME="$home" bash "$HOOK_SCRIPT" <<<"$(_canonical_for_root "$ws")"

    _assert_file_disabled_deny
}

# ============================================================================
# is_project_mount: directory-boundary matching
# ============================================================================

setup_project_mount_tests() {
    source "${PROJECT_ROOT}/lib/paths.sh"
    eval "$(_extract_func is_project_mount "${HOOK_SCRIPT}")"

    mkdir -p "${BATS_TEST_TMPDIR}/dev/test" "${BATS_TEST_TMPDIR}/dev/testwebsite"
}

@test "is_project_mount does not match sibling directory sharing a name prefix" {
    setup_project_mount_tests

    run is_project_mount "${BATS_TEST_TMPDIR}/dev/testwebsite/.env" "${BATS_TEST_TMPDIR}/dev/test"

    [[ $status -eq 1 ]]
}

@test "is_project_mount matches mount inside the workspace" {
    setup_project_mount_tests

    run is_project_mount "${BATS_TEST_TMPDIR}/dev/test/.env" "${BATS_TEST_TMPDIR}/dev/test"

    [[ $status -eq 0 ]]
}

@test "is_project_mount does not match sibling directory reached through .." {
    setup_project_mount_tests

    run is_project_mount "${BATS_TEST_TMPDIR}/dev/test/../testwebsite/.env" "${BATS_TEST_TMPDIR}/dev/test"

    [[ $status -eq 1 ]]
}

@test "denies TOML-required mount with .. inside the workspace when its folder is missing" {
    local home="${BATS_TEST_TMPDIR}/home"
    mkdir -p "$home"

    # sub/../missing/.env points to <ws>/missing/.env, which is inside the workspace.
    # sub/ doesn't exist, so normalize_path can't resolve the path.
    local ws="${BATS_TEST_TMPDIR}/workspace"
    mkdir -p "$ws/.1password"
    printf '%s\n' 'mount_paths = ["sub/../missing/.env"]' > "$ws/.1password/environments.toml"

    run env HOME="$home" bash "$HOOK_SCRIPT" <<<"$(_canonical_for_root "$ws")"

    [[ $status -eq 1 ]]
    printf '%s' "$output" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d.get("decision")=="deny", d'
}
