#!/usr/bin/env bash
# e2e_repos.sh - E2E tests for dsr repos command
#
# Tests repos subcommands using real repos.yaml fixtures.
#
# Run: ./scripts/tests/e2e_repos.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
DSR_CMD="${DSR_TEST_COMMAND_FILE:-$PROJECT_ROOT/dsr}"

# Source the test harness
source "$PROJECT_ROOT/tests/helpers/test_harness.bash"

# Test counters
TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0
TESTS_SKIPPED=0

# Colors
RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[0;33m'
NC=$'\033[0m'

pass() { ((TESTS_PASSED++)); echo "${GREEN}PASS${NC}: $1"; }
fail() { ((TESTS_FAILED++)); echo "${RED}FAIL${NC}: $1"; }
skip() { ((TESTS_SKIPPED++)); echo "${YELLOW}SKIP${NC}: $1"; }

# ============================================================================
# Dependency Check
# ============================================================================
HAS_YQ=false
if command -v yq &>/dev/null; then
    HAS_YQ=true
fi

# ============================================================================
# Helper: Create test repos fixtures
# ============================================================================

seed_repos_fixtures() {
    mkdir -p "$DSR_CONFIG_DIR"

    # Create repos.yaml with test tools
    cat > "$DSR_CONFIG_DIR/repos.yaml" << 'YAML'
schema_version: "1.0.0"

tools:
  test-tool:
    repo: testuser/test-tool
    local_path: /data/projects/test-tool
    language: go
    build_cmd: go build -o test-tool ./cmd/test-tool
    binary_name: test-tool
    targets:
      - linux/amd64
      - darwin/arm64
    workflow: .github/workflows/release.yml

  another-tool:
    repo: testuser/another-tool
    local_path: /data/projects/another-tool
    language: rust
    build_cmd: cargo build --release
    binary_name: another-tool
    targets:
      - linux/amd64
YAML
}

seed_empty_repos() {
    mkdir -p "$DSR_CONFIG_DIR"
    cat > "$DSR_CONFIG_DIR/repos.yaml" << 'YAML'
schema_version: "1.0.0"
tools: {}
YAML
}

seed_malformed_repos() {
    mkdir -p "$DSR_CONFIG_DIR"
    cat > "$DSR_CONFIG_DIR/repos.yaml" << 'YAML'
schema_version: "1.0.0"
tools:
  bad-tool:
    - this
    - is
    - not
    - valid
YAML
}

# ============================================================================
# Tests: Help (always works)
# ============================================================================

test_repos_help() {
    ((TESTS_RUN++))
    harness_setup

    exec_run "$DSR_CMD" repos --help

    if exec_stdout_contains "USAGE:" && exec_stdout_contains "repos"; then
        pass "repos --help shows usage information"
    else
        fail "repos --help should show usage"
        echo "stdout: $(exec_stdout)"
    fi

    harness_teardown
}

test_repos_list_help() {
    ((TESTS_RUN++))
    harness_setup

    exec_run "$DSR_CMD" repos list --help

    if [[ "$(exec_status)" -eq 0 ]] && exec_stdout_contains "dsr repos list" && exec_stdout_contains "--format"; then
        pass "repos list --help shows output"
    else
        fail "repos list --help should show output"
        echo "stdout: $(exec_stdout | head -5)"
    fi

    harness_teardown
}

# ============================================================================
# Tests: repos list
# ============================================================================

test_repos_list_empty() {
    ((TESTS_RUN++))
    harness_setup
    seed_empty_repos

    exec_run "$DSR_CMD" repos list
    local status
    status=$(exec_status)

    # Should succeed even with empty repos
    if [[ "$status" -eq 0 ]]; then
        pass "repos list succeeds with empty repos"
    else
        fail "repos list should succeed with empty repos (exit: $status)"
        echo "stderr: $(exec_stderr)"
    fi

    harness_teardown
}

test_repos_list_shows_tools() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for repos list with tools"
        return 0
    fi

    harness_setup
    seed_repos_fixtures

    exec_run "$DSR_CMD" repos list

    if exec_stdout_contains "test-tool" || exec_stderr_contains "test-tool"; then
        pass "repos list shows configured tools"
    else
        fail "repos list should show configured tools"
        echo "stdout: $(exec_stdout | head -10)"
        echo "stderr: $(exec_stderr | head -10)"
    fi

    harness_teardown
}

test_repos_list_json_valid() {
    ((TESTS_RUN++))
    harness_setup
    seed_repos_fixtures

    exec_run "$DSR_CMD" --json repos list
    local output
    output=$(exec_stdout)

    if echo "$output" | jq . >/dev/null 2>&1; then
        pass "repos list --json produces valid JSON"
    else
        fail "repos list --json should produce valid JSON"
        echo "output: $output"
    fi

    harness_teardown
}

# ============================================================================
# Tests: repos info
# ============================================================================

test_repos_info_shows_details() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for repos info"
        return 0
    fi

    harness_setup
    seed_repos_fixtures

    exec_run "$DSR_CMD" repos info test-tool

    # Should show tool details
    if exec_stdout_contains "test-tool" || exec_stderr_contains "test-tool"; then
        pass "repos info shows tool details"
    else
        fail "repos info should show tool details"
        echo "stdout: $(exec_stdout | head -10)"
    fi

    harness_teardown
}

test_repos_info_json_valid() {
    ((TESTS_RUN++))
    harness_setup
    seed_repos_fixtures

    exec_run "$DSR_CMD" --json repos info test-tool
    local output
    output=$(exec_stdout)

    if echo "$output" | jq . >/dev/null 2>&1; then
        pass "repos info --json produces valid JSON"
    else
        fail "repos info --json should produce valid JSON"
        echo "output: $output"
    fi

    harness_teardown
}

test_repos_info_missing_tool() {
    ((TESTS_RUN++))
    harness_setup
    seed_repos_fixtures

    exec_run "$DSR_CMD" repos info nonexistent-tool
    local status
    status=$(exec_status)

    # Should fail for nonexistent tool
    if [[ "$status" -ne 0 ]]; then
        pass "repos info fails for nonexistent tool"
    else
        fail "repos info should fail for nonexistent tool"
    fi

    harness_teardown
}

# ============================================================================
# Tests: repos validate
# ============================================================================

test_repos_validate_valid_config() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for repos validate"
        return 0
    fi

    harness_setup
    seed_repos_fixtures

    exec_run "$DSR_CMD" repos validate
    local status
    status=$(exec_status)

    if [[ "$status" -eq 0 ]]; then
        pass "repos validate succeeds for valid config"
    else
        fail "repos validate should succeed for valid config (exit: $status)"
        echo "stderr: $(exec_stderr | head -10)"
    fi

    harness_teardown
}

test_repos_validate_json_valid() {
    ((TESTS_RUN++))
    harness_setup
    seed_repos_fixtures

    exec_run "$DSR_CMD" --json repos validate
    local output
    output=$(exec_stdout)

    if echo "$output" | jq . >/dev/null 2>&1; then
        pass "repos validate --json produces valid JSON"
    else
        fail "repos validate --json should produce valid JSON"
        echo "output: $output"
    fi

    harness_teardown
}

# ============================================================================
# Tests: discover filters and list formats
# ============================================================================

# Three local checkouts: Acme/alpha (rust), acme/beta (go), other/gamma (rust).
seed_discoverable_checkouts() {
    local root="$1" name
    mkdir -p "$root/alpha" "$root/beta" "$root/gamma"
    echo '[package]' > "$root/alpha/Cargo.toml"
    echo 'module beta' > "$root/beta/go.mod"
    echo '[package]' > "$root/gamma/Cargo.toml"
    for name in alpha beta gamma; do
        git -C "$root/$name" init -q
    done
    git -C "$root/alpha" remote add origin https://github.com/Acme/alpha.git
    git -C "$root/beta" remote add origin git@github.com:acme/beta
    git -C "$root/gamma" remote add origin https://github.com/other/gamma
}

test_repos_discover_filters_and_apply() {
    ((TESTS_RUN++))
    harness_setup
    harness_create_config
    local root="$TEST_TMPDIR/checkouts" problems=()
    seed_discoverable_checkouts "$root"

    exec_run "$DSR_CMD" --json repos discover --path "$root" --org acme --language rust
    exec_stdout | jq -e '[.details.discovered[].repo] == ["Acme/alpha"]' >/dev/null ||
        problems+=("--org/--language filter: $(exec_stdout | jq -c '[.details.discovered[].repo]' 2>/dev/null)")

    exec_run "$DSR_CMD" repos discover --path "$root" --frobnicate
    [[ "$(exec_status)" -eq 4 ]] || problems+=("unknown option exit $(exec_status)")

    # --apply registers each checkout with its GitHub repository.
    exec_run "$DSR_CMD" repos discover --path "$root" --org acme --apply
    exec_run "$DSR_CMD" repos list --format json
    exec_stdout | jq -e '.command == "repos" and
        ([.details.repos[] | select(.name == "alpha" or .name == "beta") | .repo] | sort) ==
            ["Acme/alpha", "acme/beta"] and ([.details.repos[].name] | index("gamma") == null)' >/dev/null ||
        problems+=("applied registry: $(exec_stdout | jq -c '[.details.repos[] | [.name, .repo]]' 2>/dev/null)")

    exec_run "$DSR_CMD" repos list --format xml
    [[ "$(exec_status)" -eq 4 ]] || problems+=("invalid --format exit $(exec_status)")

    if [[ ${#problems[@]} -eq 0 ]]; then
        pass "repos discover honors --org/--language, --apply keeps repos; list --format json is JSON"
    else
        fail "repos discover/list: ${problems[*]}"
    fi
    harness_teardown
}

# ============================================================================
# Tests: dry runs, write failures and exit codes
# ============================================================================

test_repos_add_remove_dry_run_change_nothing() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for repos add/remove"
        return 0
    fi
    harness_setup
    seed_repos_fixtures
    local before problems=()
    before=$(sha256sum < "$DSR_CONFIG_DIR/repos.yaml")

    exec_run "$DSR_CMD" --json repos add acme/new-tool --dry-run
    [[ "$(exec_status)" -eq 0 ]] || problems+=("add --dry-run exit $(exec_status)")
    exec_stdout | jq -e '.details.dry_run == true and .details.added[0].repo == "acme/new-tool"' >/dev/null 2>&1 ||
        problems+=("add plan: $(exec_stdout | jq -c '.details' 2>/dev/null)")
    exec_run "$DSR_CMD" -n repos add acme/other-tool
    [[ "$(exec_status)" -eq 0 ]] || problems+=("-n add exit $(exec_status)")
    exec_run "$DSR_CMD" repos remove test-tool --dry-run
    [[ "$(exec_status)" -eq 0 ]] || problems+=("remove --dry-run exit $(exec_status)")
    exec_run "$DSR_CMD" -n repos remove test-tool
    [[ "$(exec_status)" -eq 0 ]] || problems+=("-n remove exit $(exec_status)")
    [[ "$(sha256sum < "$DSR_CONFIG_DIR/repos.yaml")" == "$before" ]] ||
        problems+=("dry runs changed repos.yaml: $(yq -o=json -I0 '.tools | keys' "$DSR_CONFIG_DIR/repos.yaml")")

    exec_run "$DSR_CMD" repos remove test-tool --frobnicate
    [[ "$(exec_status)" -eq 4 ]] || problems+=("remove unknown option exit $(exec_status)")

    exec_run "$DSR_CMD" --json repos remove test-tool
    exec_stdout | jq -e '.details.removed == [{name: "test-tool", repo: "testuser/test-tool"}] and
        .details.dry_run == false' >/dev/null 2>&1 || problems+=("remove: $(exec_stdout | jq -c '.details' 2>/dev/null)")
    exec_run "$DSR_CMD" repos add acme/new-tool --local-path "$TEST_TMPDIR"
    [[ "$(yq -o=json -I0 '.tools | keys' "$DSR_CONFIG_DIR/repos.yaml")" == '["another-tool","new-tool"]' &&
       "$(yq '.tools.new-tool.repo' "$DSR_CONFIG_DIR/repos.yaml")" == "acme/new-tool" ]] ||
        problems+=("real add/remove: $(yq -o=json -I0 '.tools' "$DSR_CONFIG_DIR/repos.yaml")")

    if [[ ${#problems[@]} -eq 0 ]]; then
        pass "repos add/remove honor --dry-run and -n; real add/remove still write"
    else
        fail "repos add/remove dry runs: ${problems[*]}"
    fi
    harness_teardown
}

# Run the actual CLI without --quiet so startup, progress, error and completion
# messages exercise the file-logging boundary. Pin every configuration path to
# the fixture instead of inheriting a caller's explicit DSR_*_FILE override.
repos_log_alias_run() {
    local log_file="$1"
    shift
    exec_run env DSR_LOG_FILE="$log_file" DSR_LOG_LEVEL=debug NO_COLOR=1 \
        DSR_CONFIG_FILE="$DSR_CONFIG_DIR/config.yaml" \
        DSR_HOSTS_FILE="$DSR_CONFIG_DIR/hosts.yaml" \
        DSR_REPOS_FILE="$DSR_CONFIG_DIR/repos.yaml" \
        "$DSR_CMD" "$@"
}

test_repos_fresh_dry_run_log_alias_creates_nothing() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]] || ! command -v jq >/dev/null 2>&1; then
        skip "yq and jq required for repository log-alias regressions"
        return 0
    fi
    harness_setup
    local placement fresh problems=()
    local args=()
    for placement in global local short; do
        fresh="$TEST_TMPDIR/uncreated-$placement"
        case "$placement" in
            global) args=(--json --dry-run repos add acme/preview) ;;
            local) args=(--json repos add acme/preview --dry-run) ;;
            short) args=(--json -n repos add acme/preview) ;;
        esac
        exec_run env DSR_LOG_FILE="$fresh/config/repos.yaml" DSR_LOG_LEVEL=debug NO_COLOR=1 \
            DSR_CONFIG_DIR="$fresh/config" DSR_CONFIG_FILE="$fresh/config/config.yaml" \
            DSR_HOSTS_FILE="$fresh/config/hosts.yaml" DSR_REPOS_FILE="$fresh/config/repos.yaml" \
            DSR_CACHE_DIR="$fresh/cache" DSR_STATE_DIR="$fresh/state" \
            "$DSR_CMD" "${args[@]}"
        [[ "$(exec_status)" -eq 0 ]] || problems+=("$placement preview exit $(exec_status)")
        exec_stdout | jq -es 'length == 1 and .[0].status == "success" and
            .[0].details.action == "add" and .[0].details.dry_run == true and
            .[0].details.added[0].repo == "acme/preview"' >/dev/null ||
            problems+=("$placement preview JSON")
        [[ ! -e "$fresh" && ! -L "$fresh" ]] || problems+=("$placement preview created its root")
    done
    if [[ -z "${problems[*]-}" ]]; then
        pass "fresh repository previews with a registry log alias create no files or directories"
    else
        fail "fresh repository log alias: ${problems[*]}"
    fi
    harness_teardown
}

test_repos_log_alias_preserves_read_preview_and_error() {
    ((TESTS_RUN++))
    local alias_kind="$1"
    if [[ "$HAS_YQ" != true ]] || ! command -v jq >/dev/null 2>&1; then
        skip "yq and jq required for repository log-alias regressions"
        return 0
    fi
    harness_setup
    seed_repos_fixtures
    local registry="$DSR_CONFIG_DIR/repos.yaml" original="$TEST_TMPDIR/original.yaml"
    local log_file="$registry" operation expected problems=() args=()
    cp "$registry" "$original" || { fail "copy registry fixture"; harness_teardown; return; }
    if [[ "$alias_kind" == hardlink ]]; then
        log_file="$TEST_TMPDIR/registry-log-alias"
        ln "$registry" "$log_file" || { fail "create registry hardlink"; harness_teardown; return; }
    fi
    for operation in list info add-preview remove-preview bad-option missing-repo; do
        expected=0
        case "$operation" in
            list) args=(repos list --format plain) ;;
            info) args=(repos info test-tool) ;;
            add-preview) args=(--json repos add acme/new-tool --dry-run) ;;
            remove-preview) args=(--json -n repos remove test-tool) ;;
            bad-option) args=(repos remove test-tool --frobnicate); expected=4 ;;
            missing-repo) args=(--json repos remove absent-tool); expected=4 ;;
        esac
        repos_log_alias_run "$log_file" "${args[@]}"
        [[ "$(exec_status)" -eq "$expected" ]] || problems+=("$operation exit $(exec_status)")
        cmp -s "$original" "$registry" || problems+=("$operation changed registry bytes")
        cmp -s "$original" "$log_file" || problems+=("$operation changed aliased bytes")
        case "$operation" in
            list)
                exec_stdout_contains 'test-tool: testuser/test-tool' || problems+=("list lost registered tool")
                ;;
            add-preview|remove-preview)
                exec_stdout | jq -es 'length == 1 and .[0].status == "success" and
                    .[0].details.dry_run == true' >/dev/null || problems+=("$operation JSON")
                ;;
            missing-repo)
                exec_stdout | jq -es 'length == 1 and .[0].status == "error" and
                    .[0].details.errors[0].message == "repo not found"' >/dev/null ||
                    problems+=("missing-repo JSON")
                ;;
        esac
    done
    [[ ! -e "$DSR_STATE_DIR/logs" ]] || problems+=("read/preview/error created a log directory")
    if [[ -z "${problems[*]-}" ]]; then
        pass "$alias_kind registry log alias is unchanged by reads, previews and errors"
    else
        fail "$alias_kind registry log alias: ${problems[*]}"
    fi
    harness_teardown
}

test_repos_log_alias_preserves_real_mutations() {
    ((TESTS_RUN++))
    local alias_kind="$1"
    if [[ "$HAS_YQ" != true ]] || ! command -v jq >/dev/null 2>&1; then
        skip "yq and jq required for repository log-alias regressions"
        return 0
    fi
    harness_setup
    seed_repos_fixtures
    local registry="$DSR_CONFIG_DIR/repos.yaml" original="$TEST_TMPDIR/original.yaml"
    local original_json checkout_path log_file="$registry" problems=()
    cp "$registry" "$original" || { fail "copy registry fixture"; harness_teardown; return; }
    original_json=$(yq -o=json '.' "$original") || { fail "parse registry fixture"; harness_teardown; return; }
    checkout_path=$(cd "$TEST_TMPDIR" && pwd -P) || { fail "resolve checkout fixture"; harness_teardown; return; }
    if [[ "$alias_kind" == hardlink ]]; then
        log_file="$TEST_TMPDIR/registry-log-alias"
        ln "$registry" "$log_file" || { fail "create registry hardlink"; harness_teardown; return; }
    fi
    repos_log_alias_run "$log_file" repos add acme/new-tool --language go --local-path "$checkout_path"
    [[ "$(exec_status)" -eq 0 ]] || problems+=("add exit $(exec_status)")
    yq -o=json '.' "$registry" | jq -es --argjson original "$original_json" --arg path "$checkout_path" '
        length == 1 and .[0] == ($original | .tools["new-tool"] = {
            repo: "acme/new-tool", language: "go", local_path: $path,
            targets: ["linux/amd64", "darwin/arm64", "windows/amd64"]})' >/dev/null ||
        problems+=("add corrupted registry or changed another entry")
    if [[ "$alias_kind" == hardlink ]]; then
        cmp -s "$original" "$log_file" || problems+=("add changed original hardlink bytes")
    fi
    repos_log_alias_run "$log_file" --json repos remove new-tool
    [[ "$(exec_status)" -eq 0 ]] || problems+=("remove exit $(exec_status)")
    exec_stdout | jq -es 'length == 1 and .[0].status == "success" and
        .[0].details.dry_run == false and
        .[0].details.removed == [{name: "new-tool", repo: "acme/new-tool"}]' >/dev/null ||
        problems+=("remove JSON")
    yq -o=json '.' "$registry" | jq -es --argjson original "$original_json" \
        'length == 1 and .[0] == $original' >/dev/null || problems+=("remove did not restore expected registry")
    if [[ "$alias_kind" == hardlink ]]; then
        cmp -s "$original" "$log_file" || problems+=("remove changed original hardlink bytes")
    fi
    if [[ -z "${problems[*]-}" ]]; then
        pass "$alias_kind registry log alias leaves real add/remove results complete and parseable"
    else
        fail "$alias_kind registry mutation log alias: ${problems[*]}"
    fi
    harness_teardown
}

test_repos_log_alias_preserves_per_repo_configuration() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]] || ! command -v jq >/dev/null 2>&1; then
        skip "yq and jq required for repository log-alias regressions"
        return 0
    fi
    harness_setup
    seed_repos_fixtures
    local log_file="$DSR_CONFIG_DIR/repos.d/test-tool.yaml" original="$TEST_TMPDIR/tool-original.yaml"
    local operation expected problems=() args=()
    mkdir -p "$DSR_CONFIG_DIR/repos.d" || { fail "create repos.d fixture"; harness_teardown; return; }
    cat > "$log_file" <<'YAML'
tool_name: test-tool
repo: testuser/test-tool
local_path: /data/projects/test-tool
language: go
build_cmd: go build -o test-tool ./cmd/test-tool
targets:
  - linux/amd64
  - darwin/arm64
YAML
    cp "$log_file" "$original" || { fail "copy repos.d fixture"; harness_teardown; return; }
    for operation in list add remove preview error; do
        expected=0
        case "$operation" in
            list) args=(repos list --format plain) ;;
            add) args=(repos add acme/new-tool --language go) ;;
            remove) args=(repos remove new-tool) ;;
            preview) args=(repos remove test-tool --dry-run) ;;
            error) args=(repos remove test-tool --frobnicate); expected=4 ;;
        esac
        repos_log_alias_run "$log_file" "${args[@]}"
        [[ "$(exec_status)" -eq "$expected" ]] || problems+=("$operation exit $(exec_status)")
        cmp -s "$original" "$log_file" || problems+=("$operation changed per-repo configuration")
    done
    if [[ -z "${problems[*]-}" ]]; then
        pass "repository reads, writes, previews and errors preserve an aliased repos.d file"
    else
        fail "repos.d log alias: ${problems[*]}"
    fi
    harness_teardown
}

test_repos_validate_exit_codes() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for repos validate"
        return 0
    fi
    harness_setup
    seed_repos_fixtures
    local problems=()

    exec_run "$DSR_CMD" --json repos validate --repo test-tol --skip-naming
    [[ "$(exec_status)" -eq 4 ]] || problems+=("unknown --repo exit $(exec_status)")
    exec_stdout | jq -e '.status == "error" and .details.errors[0].repo == "test-tol"' >/dev/null 2>&1 ||
        problems+=("unknown --repo envelope: $(exec_stdout | head -c 300)")
    exec_run "$DSR_CMD" repos validate --frobnicate
    [[ "$(exec_status)" -eq 4 ]] || problems+=("unknown option exit $(exec_status)")

    # A registry entry with neither repo nor local_path is an error.
    yq -i '.tools.broken-tool = {"language": "go"}' "$DSR_CONFIG_DIR/repos.yaml"
    exec_run "$DSR_CMD" --json repos validate --repo broken-tool --skip-naming
    [[ "$(exec_status)" -eq 1 ]] || problems+=("json error exit $(exec_status)")
    exec_stdout | jq -e '.status == "error" and .exit_code == 1' >/dev/null 2>&1 ||
        problems+=("json error envelope: $(exec_stdout | head -c 300)")
    exec_run "$DSR_CMD" repos validate --repo broken-tool --skip-naming
    [[ "$(exec_status)" -eq 1 ]] || problems+=("human error exit $(exec_status)")
    [[ -z "$(exec_stdout)" ]] || problems+=("human mode wrote stdout")

    if [[ ${#problems[@]} -eq 0 ]]; then
        pass "repos validate exits 1 on errors in JSON mode and 4 for an unknown --repo"
    else
        fail "repos validate exit codes: ${problems[*]}"
    fi
    harness_teardown
}

# gh stub: authenticated; test-tool resolves, another-tool fails.
make_sync_gh_stub() {
    mkdir -p "$TEST_TMPDIR/bin"
    cat > "$TEST_TMPDIR/bin/gh" << 'EOF'
#!/usr/bin/env bash
case "$1 $2" in
    "auth token") echo 'dsr-e2e-offline-token'; exit 0 ;;
    "auth status") exit 0 ;;
    "api repos/testuser/test-tool")
        printf 'HTTP/2.0 200 OK\r\nContent-Type: application/json\r\n\r\n%s\n' \
            '{"full_name":"testuser/test-tool","default_branch":"trunk"}'
        exit 0 ;;
esac
printf 'HTTP/2.0 404 Not Found\r\nContent-Type: application/json\r\n\r\n%s\n' '{"message":"Not Found"}'
exit 1
EOF
    chmod +x "$TEST_TMPDIR/bin/gh"
}

test_repos_sync_dry_run_and_partial_failure() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for repos sync"
        return 0
    fi
    harness_setup
    seed_repos_fixtures
    make_sync_gh_stub
    local before problems=()
    before=$(sha256sum < "$DSR_CONFIG_DIR/repos.yaml")

    PATH="$TEST_TMPDIR/bin:$PATH" GH_MAX_RETRIES=1 exec_run "$DSR_CMD" --json repos sync --dry-run
    [[ "$(exec_status)" -eq 1 ]] || problems+=("dry-run exit $(exec_status)")
    exec_stdout | jq -e '.status == "partial" and .details.synced == 1 and .details.failed == 1 and
        .details.dry_run == true and .details.errors[0].repo == "another-tool"' >/dev/null 2>&1 ||
        problems+=("dry-run envelope: $(exec_stdout | jq -c '{status, details}' 2>/dev/null)")
    [[ "$(sha256sum < "$DSR_CONFIG_DIR/repos.yaml")" == "$before" ]] || problems+=("--dry-run wrote repos.yaml")

    PATH="$TEST_TMPDIR/bin:$PATH" GH_MAX_RETRIES=1 exec_run "$DSR_CMD" repos sync
    [[ "$(exec_status)" -eq 1 ]] || problems+=("partial exit $(exec_status)")
    [[ "$(yq '.tools.test-tool.default_branch' "$DSR_CONFIG_DIR/repos.yaml")" == "trunk" ]] ||
        problems+=("default_branch not written")

    if [[ ${#problems[@]} -eq 0 ]]; then
        pass "repos sync honors --dry-run and exits 1 when a repository fails"
    else
        fail "repos sync: ${problems[*]}"
    fi
    harness_teardown
}

# ============================================================================
# Tests: Error Handling
# ============================================================================

test_repos_list_no_config() {
    ((TESTS_RUN++))
    harness_setup
    # Don't create any config - XDG_CONFIG_HOME exists but no dsr dir

    exec_run "$DSR_CMD" repos list
    local status
    status=$(exec_status)

    # Non-zero exit is acceptable when config is missing
    # We just verify it doesn't crash and produces some output
    if exec_stderr_contains "not found" || exec_stderr_contains "init" || exec_stderr_contains "Run:"; then
        pass "repos list shows helpful message when config missing"
    else
        fail "repos list should show helpful message when config missing"
        echo "stderr: $(exec_stderr | head -10)"
    fi

    harness_teardown
}

test_repos_build_recipe_lifecycle() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]]; then
        skip "yq required for build recipe lifecycle"
        return 0
    fi
    harness_setup
    if python3 - "$DSR_CMD" "$PROJECT_ROOT" "$TEST_TMPDIR" <<'PY'
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

command, project, work = map(Path, sys.argv[1:])
base = work / 'recipe-lifecycle'
base.mkdir()
sequence = 0

def check(label, condition):
    if not condition:
        raise AssertionError(label)
    print('  PASS: ' + label, flush=True)

def create_case(name):
    case = base / name
    (case / 'source').mkdir(parents=True)
    env = dict(os.environ, DSR_CONFIG_DIR=str(case / 'config'),
        DSR_CONFIG_FILE=str(case / 'config/config.yaml'),
        DSR_REPOS_FILE=str(case / 'config/repos.yaml'),
        DSR_HOSTS_FILE=str(case / 'config/hosts.yaml'),
        DSR_STATE_DIR=str(case / 'state'), DSR_CACHE_DIR=str(case / 'cache'),
        DSR_LOG_FILE=str(case / 'state/run.log'),
        ACT_REPOS_DIR=str(case / 'config/repos.d'), NO_COLOR='1')
    recipe = dict(tool_name='picked', repo='owner/source-repository',
        local_path=str(case / 'source'), language='go', binary_name='picked',
        build_cmd='go build -o ${binary_name} ./cmd/picked',
        workflow='.github/workflows/release.yml', targets=['linux/amd64'],
        env={'BUILD_LABEL': 'literal $(never-execute) value'})
    source = case / 'selected.yaml'
    source.write_text(json.dumps(recipe) + '\n')
    return case, env, recipe, source

def run(env, *args, expected=0):
    global sequence
    sequence += 1
    proc = subprocess.run([str(command), '--json', 'repos', *map(str, args)],
        env=env, text=True, capture_output=True, timeout=20)
    (base / ('call-' + str(sequence) + '.stdout')).write_text(proc.stdout)
    (base / ('call-' + str(sequence) + '.stderr')).write_text(proc.stderr)
    check('public command status: ' + ' '.join(map(str, args)), proc.returncode == expected)
    if not proc.stdout.strip():
        return None
    result = json.loads(proc.stdout)
    check('one truthful public command result', result['exit_code'] == proc.returncode)
    return result

def read(path):
    return json.loads(subprocess.check_output(['yq', '-o=json', '.', str(path)], text=True))

for explicit in (False, True):
    case, env, _, source = create_case('rust-template-' + str(explicit))
    recipe = read(project / 'config/repos.d/_template_rust.yaml')
    recipe.update(tool_name='picked', repo='owner/source-repository', local_path=str(case / 'source'),
                  workspace_binaries=['picked','daemon','worker'], binary_name='picked')
    if explicit:
        recipe['build_cmd'] = 'cargo build --locked --package custom --bin picked'
    source.write_text(json.dumps(recipe))
    run(env, 'add', 'owner/source-repository', '--build-config', source)
    installed = case / 'config/repos.d/picked.yaml'
    check('registration preserves the selected Rust template and any explicit recipe', read(installed) == recipe)
    selected = subprocess.check_output(['bash', '-c',
        'source "$1/src/act_runner.sh" && ACT_REPOS_DIR="$2" act_get_build_cmd picked darwin/arm64',
        'bash', str(project), str(installed.parent)], env=env, text=True).strip()
    expected = recipe['build_cmd'] if explicit else (
        'cargo build --locked --message-format=json-render-diagnostics --profile release --workspace'
        ' --bin picked --bin daemon --bin worker')
    check('registered native family or explicit command is executable as selected', selected == expected)

def guard_recipe_lease(case, env):
    binary = case / 'bin'
    binary.mkdir()
    marker = case / 'recipe-lease-observed'
    shim = binary / 'mv'
    shim.write_text('#!/usr/bin/env bash\n'
        'if [[ "${@: -1}" == "$DSR_REPOS_FILE" ]]; then\n'
        '  [[ -d "$DSR_TEST_RECIPE_LEASE" && -s "$DSR_TEST_RECIPE_LEASE/owner" ]] || exit 91\n'
        '  if [[ -f "${DSR_TEST_RECIPE_LEASE%.init.lock}" ]]; then\n'
        '    DSR_CONFIG_FILE="${DSR_TEST_RECIPE_LEASE%.init.lock}" bash -c \'source "$DSR_TEST_PROJECT/src/config.sh"; config_set enabled true --persist\' '
        '> "$DSR_TEST_LEASE_MARKER.writer" 2>&1\n'
        '    [[ $? == 2 ]] || exit 92\n'
        '  fi\n'
        '  printf "held\\n" >> "$DSR_TEST_LEASE_MARKER"\n'
        'fi\n'
        'exec ' + shutil.which('mv') + ' "$@"\n')
    shim.chmod(0o755)
    env.update(PATH=str(binary) + os.pathsep + env['PATH'],
        DSR_TEST_PROJECT=str(project),
        DSR_TEST_RECIPE_LEASE=str(case / 'config/repos.d/picked.yaml.init.lock'),
        DSR_TEST_LEASE_MARKER=str(marker))
    return marker

case, env, recipe, source = create_case('import-and-remove')
preview = run(env, 'add', 'owner/source-repository', '--build-config', source, '--dry-run')
check('preview shows the exact build recipe and selected target matrix',
    preview['details']['plan']['build_config'] == recipe and
    preview['details']['plan']['build_config_action'] == 'create' and
    preview['details']['added'][0]['targets'] == recipe['targets'])
check('first-use preview creates no configuration, cache or state',
    not any((case / name).exists() for name in ('config', 'state', 'cache')))
result = run(env, 'add', 'owner/source-repository', '--build-config', source)
installed = case / 'config/repos.d/picked.yaml'
registry = case / 'config/repos.yaml'
check('import installs the whole operator-selected recipe', read(installed) == recipe)
check('registry identity and target selection agree with the build runner',
    read(registry)['tools']['picked'] == {key:recipe[key] for key in ('repo','local_path','language','targets')})
runner = subprocess.run(['bash', '-c', 'source "$1/src/act_runner.sh"; '
    'act_load_repo_config picked >/dev/null || exit $?; act_get_build_cmd picked linux/amd64',
    'fixture', str(project)], env=env, text=True, capture_output=True, timeout=20)
check('actual build runner loads the newly registered recipe and command',
    runner.returncode == 0 and runner.stdout.strip() == recipe['build_cmd'])
original_recipe, original_registry = installed.read_bytes(), registry.read_bytes()
preview = run(env, 'remove', 'picked', '--dry-run')
check('removal preview includes the retained disabled recipe without writes',
    preview['details']['plan']['build_config'] == dict(recipe, enabled=False) and
    installed.read_bytes() == original_recipe and registry.read_bytes() == original_registry)
run(env, 'remove', 'picked')
check('removal keeps all build settings and revokes automatic fallback',
    read(installed) == dict(recipe, enabled=False) and 'picked' not in read(registry)['tools'])
listed = run(env, 'list')
check('effective repository inventory preserves the opt-out',
    listed['details']['repos'][0]['name'] == 'picked' and listed['details']['repos'][0]['enabled'] is False)
gate = r'''
source "$1/src/config.sh" || exit $?
source <(awk '/^(_check_configured_repos|_watch_workflow_file|_watch_configured_repo_matches)\(\) \{/{copy=1} copy{print} copy && /^\}/{copy=0}' "$1/dsr")
log_warn() { printf '%s\n' "$*" >&2; }
log_error() { log_warn "$@"; }
_watch_configured_repo_matches picked owner/source-repository 42 .github/workflows/release.yml
'''
observed = subprocess.run(['bash', '-c', gate, 'fixture', str(project)],
    env=env, text=True, capture_output=True, timeout=20)
check('actual watcher admission refuses the removed tool before any upstream request',
    observed.returncode == 1 and 'Automatic fallback disabled' in observed.stderr)
disabled_bytes = installed.read_bytes()
recipe_backups = list(installed.parent.glob('picked.yaml.bak.*'))
lease_marker = guard_recipe_lease(case, env)
run(env, 'add', 'owner/source-repository', '--name', 'picked')
check('explicit re-registration preserves a disabled recipe byte for byte',
    installed.read_bytes() == disabled_bytes and read(installed)['enabled'] is False)
run(env, 'remove', 'picked')
check('retained recipes reject a conflicting config_set at both publications without rewrites or backups',
    lease_marker.read_text().splitlines() == ['held', 'held'] and
    installed.read_bytes() == disabled_bytes and
    list(installed.parent.glob('picked.yaml.bak.*')) == recipe_backups and
    not list((case / 'config').rglob('*.init.lock')))
run(env, 'add', 'owner/source-repository', '--build-config', source, expected=2)
check('selected enabled recipe cannot replace a retained opt-out',
    installed.read_bytes() == disabled_bytes and 'picked' not in read(registry)['tools'])
run(env, 'remove', 'picked')
check('recipe-only removal is supported and remains disabled', installed.read_bytes() == disabled_bytes)

for mode in ('repository', 'name', 'language', 'local-path', 'targets', 'duplicate-key', 'missing-targets', 'missing-checkout'):
    case, env, recipe, source = create_case('reject-' + mode)
    args = ['add', 'owner/source-repository', '--build-config', source]
    if mode == 'repository': args[1] = 'owner/other'
    elif mode == 'name': args += ['--name', 'other']
    elif mode == 'language': args += ['--language', 'rust']
    elif mode == 'local-path': args += ['--local-path', str(base)]
    elif mode == 'targets':
        recipe['targets'] = ['linux/made-up']; source.write_text(json.dumps(recipe))
    elif mode == 'missing-targets':
        del recipe['targets']; source.write_text(json.dumps(recipe))
    elif mode == 'missing-checkout':
        recipe['local_path'] = str(case / 'unavailable'); source.write_text(json.dumps(recipe))
    else: source.write_text('tool_name: picked\ntool_name: another\n')
    run(env, *args, expected=4)
    check(mode + ' conflict changes no repository configuration', not (case / 'config').exists())

for kind, malformed in (('string', 'not-a-mapping'), ('array', []), ('null', None), ('boolean', True)):
    case, env, recipe, source = create_case('malformed-row-' + kind)
    installed = case / 'config/repos.d/picked.yaml'
    installed.parent.mkdir(parents=True)
    installed.write_bytes(source.read_bytes())
    registry = case / 'config/repos.yaml'
    registry.write_text(json.dumps({'tools': {'picked': malformed}}))
    original_pair = installed.read_bytes(), registry.read_bytes()
    run(env, 'remove', 'picked', expected=4)
    check(kind + ' registry rows are refused before either configuration changes',
        (installed.read_bytes(), registry.read_bytes()) == original_pair and
        not list((case / 'config').rglob('*.bak.*')) and
        not list((case / 'config').rglob('*.init.lock')))

for mode in ('legacy', 'source-only'):
    case, env, recipe, source = create_case('preserve-' + mode)
    unavailable = str(case / 'not-checked-out')
    if mode == 'legacy':
        del recipe['tool_name']; del recipe['targets']
        recipe.update(name='picked', local_path=unavailable, enabled=False)
        args = ['add', 'owner/source-repository', '--name', 'picked']
    else:
        recipe = dict(language='shell', enabled=False, build_cmd='cp install.sh picked')
        args = ['add', 'owner/source-repository', '--name', 'picked', '--local-path', unavailable]
    installed = case / 'config/repos.d/picked.yaml'
    installed.parent.mkdir(parents=True)
    installed.write_text('# Retain this existing partial recipe exactly.\n' + json.dumps(recipe) + '\n')
    original = installed.read_bytes()
    result = run(env, *args)
    check(mode + ' recipe re-registration tolerates optional fields and unavailable checkouts',
        installed.read_bytes() == original and result['details']['plan']['build_config'] == recipe and
        result['details']['added'][0]['local_path'] == unavailable)

case, env, recipe, source = create_case('absent-recipe-lease')
registry = case / 'config/repos.yaml'
registry.parent.mkdir()
registry.write_text('tools: {}\n')
marker = guard_recipe_lease(case, env)
run(env, 'add', 'picked', '--local-path', case / 'source', '--language', 'go')
run(env, 'remove', 'picked')
check('registry-only changes also lease the absent recipe dependency and release it',
    marker.read_text().splitlines() == ['held', 'held'] and
    not (case / 'config/repos.d/picked.yaml').exists() and
    not list((case / 'config').rglob('*.init.lock')))

for action in ('add', 'remove'):
    case, env, recipe, source = create_case('failed-' + action)
    registry = case / 'config/repos.yaml'
    installed = case / 'config/repos.d/picked.yaml'
    registry.parent.mkdir()
    registry.write_text('# Keep comments and unrelated entries exactly on rollback.\n'
        'schema_version: "1.0.0"\ntools:\n  unrelated:\n    repo: owner/unrelated\n')
    if action == 'remove':
        run(env, 'add', 'owner/source-repository', '--build-config', source)
    original_registry = registry.read_bytes()
    original_recipe = installed.read_bytes() if installed.exists() else None
    (case / 'bin').mkdir()
    shim = case / 'bin/mv'
    shim.write_text('#!/usr/bin/env bash\n'
        'if [[ "${@: -1}" == "$DSR_REPOS_FILE" ]]; then exit 1; fi\n'
        'exec ' + shutil.which('mv') + ' "$@"\n')
    shim.chmod(0o755)
    env['PATH'] = str(case / 'bin') + os.pathsep + env['PATH']
    args = ['add', 'owner/source-repository', '--build-config', source] if action == 'add' else ['remove', 'picked']
    run(env, *args, expected=1)
    check(action + ': a failed registry publication restores the complete original pair',
        registry.read_bytes() == original_registry and
        (installed.read_bytes() if installed.exists() else None) == original_recipe)
    check(action + ': original registry backup is retained for recovery',
        any(path.read_bytes() == original_registry for path in registry.parent.glob('repos.yaml.bak.*')))
    check(action + ': a successful rollback releases both configuration locks',
        not list((case / 'config').rglob('*.init.lock')))
print('Build recipe lifecycle evidence: ' + str(base), flush=True)
PY
    then
        pass "build recipe registration, opt-out and transaction recovery"
    else
        fail "build recipe registration, opt-out and transaction recovery"
    fi
    harness_teardown
}

test_repos_source_recipe_lifecycle() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]]; then
        skip "yq required for source-only recipe lifecycle"
        return 0
    fi
    harness_setup
    if python3 - "$DSR_CMD" "$TEST_TMPDIR" <<'PY'
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

command, work = map(Path, sys.argv[1:])
base = work / 'source-recipe-lifecycle'
base.mkdir()
sequence = 0

def check(label, condition):
    if not condition:
        raise AssertionError(label)
    print('  PASS: ' + label, flush=True)

def create_case(name):
    case = base / name
    (case / 'source').mkdir(parents=True)
    # Native language discovery must not add build authority to this recipe.
    (case / 'source/go.mod').write_text('module example.invalid/source-only\n')
    env = dict(os.environ, DSR_CONFIG_DIR=str(case / 'config'),
        DSR_CONFIG_FILE=str(case / 'config/config.yaml'),
        DSR_REPOS_FILE=str(case / 'config/repos.yaml'),
        DSR_HOSTS_FILE=str(case / 'config/hosts.yaml'),
        DSR_STATE_DIR=str(case / 'state'), DSR_CACHE_DIR=str(case / 'cache'),
        DSR_LOG_FILE=str(case / 'state/run.log'),
        ACT_REPOS_DIR=str(case / 'config/repos.d'), NO_COLOR='1')
    recipe = dict(tool_name='picked', repo='owner/source-repository',
        local_path=str(case / 'source'), publication_mode='source-only')
    source = case / 'selected.yaml'
    source.write_text(json.dumps(recipe) + '\n')
    return case, env, recipe, source

def run(env, *args, expected=0):
    global sequence
    sequence += 1
    proc = subprocess.run([str(command), '--json', 'repos', *map(str, args)],
        env=env, text=True, capture_output=True, timeout=20)
    (base / ('call-' + str(sequence) + '.stdout')).write_text(proc.stdout)
    (base / ('call-' + str(sequence) + '.stderr')).write_text(proc.stderr)
    check('public command status: ' + ' '.join(map(str, args)), proc.returncode == expected)
    if not proc.stdout.strip():
        return None
    result = json.loads(proc.stdout)
    check('one truthful public command result', result['exit_code'] == proc.returncode)
    return result

def read(path):
    return json.loads(subprocess.check_output(['yq', '-o=json', '.', str(path)], text=True))

case, env, recipe, source = create_case('import-remove-reimport')
preview = run(env, 'add', 'owner/source-repository', '--source-config', source, '--dry-run')
plan = preview['details']['plan']
check('source-only preview exposes the exact recipe and absence of registry writes',
    plan['build_config'] == recipe and plan['build_config_action'] == 'create' and
    plan['registry_entry'] is None and plan['registry_action'] == 'preserve' and
    plan['registration_mode'] == 'source-only' and
    'language' not in preview['details']['added'][0] and
    'targets' not in preview['details']['added'][0])
check('source-only first-use preview creates no configuration, cache or state',
    not any((case / name).exists() for name in ('config', 'state', 'cache')))
run(env, 'add', 'owner/source-repository', '--source-config', source)
installed, registry = case / 'config/repos.d/picked.yaml', case / 'config/repos.yaml'
check('source-only import installs exactly the recipe without a legacy registry',
    read(installed) == recipe and not registry.exists())
listed = run(env, 'list')
check('the effective repository inventory includes the imported source-only tool',
    listed['details']['repos'][0]['name'] == 'picked' and
    listed['details']['repos'][0]['repo'] == recipe['repo'])
original = installed.read_bytes()
run(env, 'remove', 'picked', '--dry-run')
check('source-only removal preview preserves every recipe byte and registry absence',
    installed.read_bytes() == original and not registry.exists())
run(env, 'remove', 'picked')
disabled = dict(recipe, enabled=False)
check('removal retains source publication settings and the explicit automation opt-out',
    read(installed) == disabled and not registry.exists())
disabled_bytes = installed.read_bytes()
backups = list(installed.parent.glob('picked.yaml.bak.*'))
run(env, 'add', 'owner/source-repository', '--source-config', source, expected=2)
check('reimport cannot replace a disabled source recipe with an enabled selection',
    installed.read_bytes() == disabled_bytes and not registry.exists())
source.write_text(json.dumps(disabled) + '\n')
reimported = run(env, 'add', 'picked', '--source-config', source)
check('matching source-only reimport preserves opt-out bytes without new backups',
    reimported['details']['plan']['build_config_action'] == 'preserve' and
    installed.read_bytes() == disabled_bytes and not registry.exists() and
    list(installed.parent.glob('picked.yaml.bak.*')) == backups)
run(env, 'add', 'picked', expected=4)
run(env, 'add', 'picked', '--build-config', source, expected=4)
check('other registration paths cannot give a source-only recipe legacy authority',
    not registry.exists() and installed.read_bytes() == disabled_bytes)

for label, fields in [
    ('native-command', {'build_cmd': 'go build'}), ('native-language', {'language': 'go'}),
    ('native-targets', {'targets': ['linux/amd64']}), ('inheritance', {'extends': 'other.yaml'}),
    ('binary-contract', {'release_contract': {}}), ('binary-name', {'binary_name': 'picked'}),
    ('null-enabled', {'enabled': None}), ('string-enabled', {'enabled': 'false'}),
    ('wrong-mode', {'publication_mode': 'binary'}), ('publisher-name', {'tool_name': 'picked.tool'}),
    ('repository-control', {'repo': 'owner/source-repository\n'}),
]:
    case, env, recipe, source = create_case('reject-' + label)
    recipe.update(fields)
    source.write_text(json.dumps(recipe))
    run(env, 'add', 'owner/source-repository', '--source-config', source, expected=4)
    check(label + ' is rejected before configuration or recovery files are created',
        not (case / 'config').exists())

for label in ('missing-name', 'missing-checkout', 'duplicate-key', 'source-symlink',
              'explicit-language', 'both-recipes', 'explicit-repository', 'explicit-path'):
    case, env, recipe, source = create_case('reject-' + label)
    args = ['add', 'owner/source-repository', '--source-config', source]
    if label == 'missing-name':
        del recipe['tool_name']; source.write_text(json.dumps(recipe))
    elif label == 'missing-checkout':
        recipe['local_path'] = str(case / 'unavailable'); source.write_text(json.dumps(recipe))
    elif label == 'duplicate-key':
        source.write_text('tool_name: picked\ntool_name: other\n')
    elif label == 'source-symlink':
        linked = case / 'linked.yaml'; linked.symlink_to(source); args[-1] = linked
    elif label == 'explicit-language': args += ['--language', 'go']
    elif label == 'both-recipes': args += ['--build-config', source]
    elif label == 'explicit-repository': args[1] = 'owner/other'
    else: args += ['--local-path', str(base)]
    run(env, *args, expected=4)
    check(label + ' leaves all configuration absent', not (case / 'config').exists())

for label, document in [
    ('selected-row', {'tools': {'picked': {'repo': 'owner/source-repository'}}}),
    ('disabled-row', {'tools': {'picked': {'enabled': False}}}),
    ('null-row', {'tools': {'picked': None}}), ('null-tools', {'tools': None}),
    ('array-tools', {'tools': []}), ('missing-tools', {}),
]:
    case, env, recipe, source = create_case('registry-' + label)
    registry = case / 'config/repos.yaml'
    registry.parent.mkdir()
    registry.write_text(json.dumps(document) + '\n')
    original = registry.read_bytes()
    run(env, 'add', 'picked', '--source-config', source, expected=4)
    check(label + ' cannot be hidden by a source-only import',
        registry.read_bytes() == original and list(registry.parent.iterdir()) == [registry])

for label in ('symlink', 'directory'):
    case, env, recipe, source = create_case('registry-' + label)
    registry = case / 'config/repos.yaml'
    registry.parent.mkdir()
    if label == 'symlink': registry.symlink_to(source)
    else: registry.mkdir()
    run(env, 'add', 'picked', '--source-config', source, expected=4)
    check(label + ' registry destinations are refused before recipe publication',
        not (case / 'config/repos.d').exists() and source.read_text() == json.dumps(recipe) + '\n')

for present in (False, True):
    case, env, recipe, source = create_case('registry-lease-' + str(present))
    installed, registry = case / 'config/repos.d/picked.yaml', case / 'config/repos.yaml'
    if present:
        registry.parent.mkdir()
        registry.write_text('# Retain this unrelated registry exactly.\ntools:\n  unrelated:\n    repo: owner/unrelated\n')
    original = registry.read_bytes() if present else None
    original_stat = registry.stat() if present else None
    binary = case / 'bin'; binary.mkdir()
    marker = case / 'lease-observed'
    shim = binary / 'ln'
    shim.write_text('#!/usr/bin/env bash\n'
        'if [[ "${@: -1}" == "$DSR_TEST_RECIPE" ]]; then\n'
        '  [[ -s "$DSR_REPOS_FILE.init.lock/owner" ]] || exit 91\n'
        '  "$DSR_TEST_COMMAND" --json repos add competing --local-path "$DSR_TEST_SOURCE" '
        '> "$DSR_TEST_MARKER.stdout" 2> "$DSR_TEST_MARKER.stderr"\n'
        '  [[ $? == 2 ]] || exit 92\n'
        '  printf "held\\n" > "$DSR_TEST_MARKER"\n'
        'fi\nexec ' + shutil.which('ln') + ' "$@"\n')
    shim.chmod(0o755)
    env.update(PATH=str(binary) + os.pathsep + env['PATH'], DSR_TEST_COMMAND=str(command),
        DSR_TEST_RECIPE=str(installed), DSR_TEST_SOURCE=str(case / 'source'), DSR_TEST_MARKER=str(marker))
    run(env, 'add', 'picked', '--source-config', source)
    check('registry lease blocks a competing real registrar through recipe publication: ' + str(present),
        marker.read_text() == 'held\n' and
        (registry.read_bytes() if registry.exists() else None) == original and
        (not present or (registry.stat().st_ino, registry.stat().st_mode) ==
                        (original_stat.st_ino, original_stat.st_mode)) and
        not list((case / 'config').rglob('repos.yaml.bak.*')) and
        not list((case / 'config').rglob('*.init.lock')))

case, env, recipe, source = create_case('late-registry-conflict')
installed, registry = case / 'config/repos.d/picked.yaml', case / 'config/repos.yaml'
binary = case / 'bin'; binary.mkdir()
conflict = {'tools': {'picked': {'repo': 'owner/competing'}}}
injected = case / 'injected.json'; injected.write_text(json.dumps(conflict) + '\n')
shim = binary / 'ln'
shim.write_text('#!/usr/bin/env bash\n' + shutil.which('ln') + ' "$@" || exit $?\n'
    'if [[ "${@: -1}" == "$DSR_TEST_RECIPE" ]]; then\n'
    '  ' + shutil.which('cp') + ' "$DSR_TEST_INJECTED" "$DSR_REPOS_FILE" || exit $?\nfi\n')
shim.chmod(0o755)
env.update(PATH=str(binary) + os.pathsep + env['PATH'], DSR_TEST_RECIPE=str(installed),
           DSR_TEST_INJECTED=str(injected))
run(env, 'add', 'picked', '--source-config', source, expected=2)
check('registry conflict after recipe link rolls back only the newly published recipe',
    not installed.exists() and registry.read_bytes() == injected.read_bytes() and
    not list((case / 'config').rglob('*.init.lock')))

for changed in ('registry', 'recipe'):
    case, env, recipe, source = create_case('preserved-dependency-drift-' + changed)
    installed, registry = case / 'config/repos.d/picked.yaml', case / 'config/repos.yaml'
    installed.parent.mkdir(parents=True)
    installed.write_bytes(source.read_bytes())
    original = installed.read_bytes()
    binary = case / 'bin'; binary.mkdir()
    injected = case / 'injected.json'
    injected.write_text(json.dumps({'tools': {'picked': {}}} if changed == 'registry'
                                  else dict(recipe, enabled=False)) + '\n')
    shim = binary / 'mkdir'
    shim.write_text('#!/usr/bin/env bash\n' + shutil.which('mkdir') + ' "$@" || exit $?\n'
        'if [[ "${@: -1}" == "$DSR_REPOS_FILE.init.lock" ]]; then\n'
        '  ' + shutil.which('cp') + ' "$DSR_TEST_INJECTED" "$DSR_TEST_CHANGED" || exit $?\nfi\n')
    shim.chmod(0o755)
    env.update(PATH=str(binary) + os.pathsep + env['PATH'], DSR_TEST_INJECTED=str(injected),
               DSR_TEST_CHANGED=str(registry if changed == 'registry' else installed))
    run(env, 'add', 'picked', '--source-config', source, expected=2)
    check('a no-write reimport still checks its changed ' + changed + ' dependency under the leases',
        (registry if changed == 'registry' else installed).read_bytes() == injected.read_bytes() and
        (changed != 'registry' or installed.read_bytes() == original) and
        not list((case / 'config').rglob('*.bak.*')) and
        not list((case / 'config').rglob('*.init.lock')))
print('Source-only recipe lifecycle evidence: ' + str(base), flush=True)
PY
    then
        pass "source-only recipe registration, opt-out and registry dependency custody"
    else
        fail "source-only recipe registration, opt-out and registry dependency custody"
    fi
    harness_teardown
}

# ============================================================================
# Cleanup
# ============================================================================

cleanup() {
    exec_cleanup 2>/dev/null || true
}
trap cleanup EXIT

# ============================================================================
# Run All Tests
# ============================================================================

# Focused invocations keep the same assertions and subprocess deadlines as the
# complete suite, including for a paired run against an older CLI checkout.
case "${1:-}" in
    --source-recipe-only)
        test_repos_source_recipe_lifecycle
        [[ "$TESTS_FAILED" -eq 0 ]]
        exit $? ;;
    --build-recipe-only)
        test_repos_build_recipe_lifecycle
        [[ "$TESTS_FAILED" -eq 0 ]]
        exit $? ;;
    --registry-alias-only)
        test_repos_log_alias_preserves_read_preview_and_error direct
        test_repos_log_alias_preserves_read_preview_and_error hardlink
        test_repos_log_alias_preserves_real_mutations direct
        test_repos_log_alias_preserves_real_mutations hardlink
        test_repos_log_alias_preserves_per_repo_configuration
        [[ "$TESTS_FAILED" -eq 0 ]]
        exit $? ;;
esac

echo "=== E2E: dsr repos Tests ==="
echo ""

echo "Help Tests (always work):"
test_repos_help
test_repos_list_help

echo ""
echo "repos list Tests:"
test_repos_list_empty
test_repos_list_shows_tools
test_repos_list_json_valid

echo ""
echo "repos info Tests:"
test_repos_info_shows_details
test_repos_info_json_valid
test_repos_info_missing_tool

echo ""
echo "repos validate Tests:"
test_repos_validate_valid_config
test_repos_validate_json_valid

echo ""
echo "repos discover/list formats:"
test_repos_discover_filters_and_apply

echo ""
echo "Dry runs and exit codes:"
test_repos_add_remove_dry_run_change_nothing
test_repos_build_recipe_lifecycle
test_repos_source_recipe_lifecycle
test_repos_validate_exit_codes
test_repos_sync_dry_run_and_partial_failure

echo ""
echo "Configuration log aliases:"
test_repos_fresh_dry_run_log_alias_creates_nothing
test_repos_log_alias_preserves_read_preview_and_error direct
test_repos_log_alias_preserves_read_preview_and_error hardlink
test_repos_log_alias_preserves_real_mutations direct
test_repos_log_alias_preserves_real_mutations hardlink
test_repos_log_alias_preserves_per_repo_configuration

echo ""
echo "Error Handling:"
test_repos_list_no_config

echo ""
echo "=========================================="
echo "Tests run:    $TESTS_RUN"
echo "Passed:       $TESTS_PASSED"
echo "Skipped:      $TESTS_SKIPPED"
echo "Failed:       $TESTS_FAILED"
echo "=========================================="

[[ $TESTS_FAILED -eq 0 ]] && exit 0 || exit 1
