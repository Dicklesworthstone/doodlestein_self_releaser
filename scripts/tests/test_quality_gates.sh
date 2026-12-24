#!/usr/bin/env bash
# test_quality_gates.sh - Unit tests for quality_gates.sh module
#
# Tests:
# - qg_get_checks: Parse checks from repos.yaml
# - _qg_run_single_check: Execute single check, capture output
# - qg_run_checks: Run all checks with options (--dry-run, --skip-checks)
#
# Run: ./scripts/tests/test_quality_gates.sh
# Use --lifecycle-only for real command deadlines and descendant cleanup.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

# Source test harness and module under test
source "$PROJECT_ROOT/tests/helpers/test_harness.bash"
source "$PROJECT_ROOT/src/quality_gates.sh"

# Test state
TESTS_RUN=0
TESTS_PASSED=0
TESTS_SKIPPED=0
TESTS_FAILED=0

# Colors
RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[0;33m'
NC=$'\033[0m'

pass() { ((TESTS_PASSED++)); echo "${GREEN}PASS${NC}: $1"; }
fail() { ((TESTS_FAILED++)); echo "${RED}FAIL${NC}: $1"; }
skip() { ((TESTS_SKIPPED++)); echo "${YELLOW}SKIP${NC}: $1"; }

# ============================================================================
# Setup / Teardown
# ============================================================================

setup_test_env() {
    TEST_TMPDIR=$(mktemp -d)
    export DSR_CONFIG_DIR="$TEST_TMPDIR/config"
    export DSR_REPOS_FILE="$DSR_CONFIG_DIR/repos.yaml"
    export DSR_QUALITY_LOG_DIR="$TEST_TMPDIR/quality-logs"
    mkdir -p "$DSR_CONFIG_DIR"
}

teardown_test_env() {
    if [[ -n "${TEST_TMPDIR:-}" && -d "$TEST_TMPDIR" ]]; then
        if [[ "${DSR_TEST_KEEP_TMP:-0}" == "1" ]]; then
            echo "Retained test fixture: $TEST_TMPDIR" >&2
        else
            rm -rf "$TEST_TMPDIR"
        fi
    fi
}

create_repos_yaml() {
    local content="$1"
    echo "$content" > "$DSR_REPOS_FILE"
}

run_single_check() {
    _qg_run_single_check "$1" "$2" "$3" "$TEST_TMPDIR/check.log"
}

# ============================================================================
# Tests: qg_get_checks
# ============================================================================

test_get_checks_with_yq() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    create_repos_yaml 'tools:
  test-tool:
    checks:
      - "cargo test"
      - "cargo clippy"
'
    local checks
    checks=$(qg_get_checks "test-tool" 2>/dev/null)
    local count
    count=$(echo "$checks" | jq 'length')

    if [[ "$count" -eq 2 ]]; then
        pass "qg_get_checks returns configured checks"
    else
        fail "qg_get_checks: expected 2 checks, got $count"
    fi
    teardown_test_env
}

test_get_checks_required_inventory() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    create_repos_yaml 'tools:
  test-tool:
    checks:
      - "ordinary"
    required_checks:
      - "required-one"
      - "required-two"
'
    local all required ordinary
    all=$(qg_get_checks test-tool)
    required=$(qg_get_checks test-tool required)
    ordinary=$(qg_get_checks test-tool ordinary)
    if jq -e '. == ["required-one", "required-two", "ordinary"]' \
           <<< "$all" >/dev/null && \
       jq -e '. == ["required-one", "required-two"]' \
           <<< "$required" >/dev/null && \
       jq -e '. == ["ordinary"]' <<< "$ordinary" >/dev/null; then
        pass "qg_get_checks preserves required and ordinary inventories"
    else
        fail "qg_get_checks did not preserve required inventory"
    fi
    teardown_test_env
}

test_get_checks_empty_array() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    create_repos_yaml 'tools:
  test-tool:
    checks: []
'
    local checks
    checks=$(qg_get_checks "test-tool" 2>/dev/null)
    local count
    count=$(echo "$checks" | jq 'length')

    if [[ "$count" -eq 0 ]]; then
        pass "qg_get_checks returns empty array for empty checks"
    else
        fail "qg_get_checks: expected 0 checks, got $count"
    fi
    teardown_test_env
}

test_get_checks_missing_section() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    create_repos_yaml 'tools:
  test-tool:
    repo: foo/bar
'
    local checks
    checks=$(qg_get_checks "test-tool" 2>/dev/null)
    local count
    count=$(echo "$checks" | jq 'length')

    if [[ "$count" -eq 0 ]]; then
        pass "qg_get_checks returns empty array when checks section missing"
    else
        fail "qg_get_checks: expected 0 checks for missing section, got $count"
    fi
    teardown_test_env
}

test_get_checks_unknown_tool() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    create_repos_yaml 'tools:
  known-tool:
    checks:
      - "echo test"
'
    local checks exit_code=0
    checks=$(qg_get_checks "unknown-tool" 2>/dev/null) || exit_code=$?

    if [[ "$exit_code" -eq 4 && -z "$checks" ]]; then
        pass "qg_get_checks fails closed for an unknown tool"
    else
        fail "qg_get_checks: expected rc=4 and no receipt, got rc=$exit_code checks=$checks"
    fi
    teardown_test_env
}

test_get_checks_missing_file() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    # Don't create the file
    [[ ! -e "$DSR_REPOS_FILE" ]] || {
        fail "test fixture unexpectedly created repos.yaml"
        teardown_test_env
        return
    }

    local checks exit_code=0
    checks=$(qg_get_checks "test-tool" 2>/dev/null) || exit_code=$?

    if [[ "$exit_code" -eq 4 && -z "$checks" ]]; then
        pass "qg_get_checks fails closed when the repos file is missing"
    else
        fail "qg_get_checks: expected rc=4 and no receipt, got rc=$exit_code checks=$checks"
    fi
    teardown_test_env
}

test_get_checks_multiple_checks() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    create_repos_yaml 'tools:
  test-tool:
    checks:
      - "cargo test"
      - "cargo clippy --all-targets -- -D warnings"
      - "cargo fmt --check"
      - "cargo doc --no-deps"
'
    local checks
    checks=$(qg_get_checks "test-tool" 2>/dev/null)
    local count
    count=$(echo "$checks" | jq 'length')

    if [[ "$count" -eq 4 ]]; then
        pass "qg_get_checks returns all 4 configured checks"
    else
        fail "qg_get_checks: expected 4 checks, got $count"
    fi
    teardown_test_env
}

# ============================================================================
# Tests: _qg_run_single_check
# ============================================================================

test_run_single_check_success() {
    ((TESTS_RUN++))
    setup_test_env

    local result
    result=$(run_single_check "echo hello" "" "false" 2>/dev/null)

    local passed exit_code
    passed=$(echo "$result" | jq -r '.passed')
    exit_code=$(echo "$result" | jq -r '.exit_code')

    if [[ "$passed" == "true" && "$exit_code" == "0" ]]; then
        pass "_qg_run_single_check captures successful command"
    else
        fail "_qg_run_single_check: passed=$passed, exit_code=$exit_code"
    fi
    teardown_test_env
}

test_run_single_check_failure() {
    ((TESTS_RUN++))
    setup_test_env

    local result
    result=$(run_single_check "false" "" "false" 2>/dev/null)

    local passed exit_code
    passed=$(echo "$result" | jq -r '.passed')
    exit_code=$(echo "$result" | jq -r '.exit_code')

    if [[ "$passed" == "false" && "$exit_code" != "0" ]]; then
        pass "_qg_run_single_check captures failed command"
    else
        fail "_qg_run_single_check: expected failure, got passed=$passed"
    fi
    teardown_test_env
}

test_run_single_check_output_captured() {
    ((TESTS_RUN++))
    setup_test_env

    local result
    result=$(run_single_check "echo test_output_123" "" "false" 2>/dev/null)

    local output
    output=$(echo "$result" | jq -r '.output_preview')

    if [[ "$output" == *"test_output_123"* ]]; then
        pass "_qg_run_single_check captures command output"
    else
        fail "_qg_run_single_check: output not captured, got: $output"
    fi
    teardown_test_env
}

test_run_single_check_duration() {
    ((TESTS_RUN++))
    setup_test_env

    local result
    result=$(run_single_check "sleep 0.1" "" "false" 2>/dev/null)

    local duration_ms
    duration_ms=$(echo "$result" | jq -r '.duration_ms')

    if [[ "$duration_ms" -ge 50 ]]; then
        pass "_qg_run_single_check measures duration (${duration_ms}ms)"
    else
        fail "_qg_run_single_check: duration too short: ${duration_ms}ms"
    fi
    teardown_test_env
}

test_run_single_check_backward_epoch() {
    ((TESTS_RUN++))
    setup_test_env
    if (
        _get_ms_timestamp() {
            if [[ -f "$TEST_TMPDIR/epoch-called" ]]; then
                printf '9000\n'
            else
                touch "$TEST_TMPDIR/epoch-called"
                printf '10000\n'
            fi
        }
        result=$(run_single_check "sleep 0.1; exit 7" "" "false" 2>/dev/null)
        jq -e '.passed == false and .exit_code == 7 and
            (.duration_ms | type == "number") and .duration_ms >= 80' \
            <<< "$result" >/dev/null
    ); then
        pass "quality check survives backward epoch and preserves failure"
    else
        fail "quality check backward epoch or command exit regression"
    fi
    teardown_test_env
}


test_run_single_check_dry_run() {
    ((TESTS_RUN++))
    setup_test_env

    local result
    result=$(run_single_check "false" "" "true" 2>/dev/null)

    local passed executed status output
    passed=$(echo "$result" | jq -r '.passed')
    executed=$(echo "$result" | jq -r '.executed')
    status=$(echo "$result" | jq -r '.status')
    output=$(echo "$result" | jq -r '.output_preview')

    if [[ "$passed" == "false" && "$executed" == "false" && \
          "$status" == "planned" && "$output" == *"dry-run"* ]]; then
        pass "_qg_run_single_check records dry-run as planned and not executed"
    else
        fail "_qg_run_single_check dry-run: passed=$passed, output=$output"
    fi
    teardown_test_env
}

test_run_single_check_work_dir() {
    ((TESTS_RUN++))
    setup_test_env

    local work_dir="$TEST_TMPDIR/work"
    mkdir -p "$work_dir"

    local result
    result=$(run_single_check "pwd" "$work_dir" "false" 2>/dev/null)

    local output
    output=$(echo "$result" | jq -r '.output_preview')

    if [[ "$output" == *"$work_dir"* ]]; then
        pass "_qg_run_single_check runs in work directory"
    else
        fail "_qg_run_single_check work_dir: expected $work_dir, got $output"
    fi
    teardown_test_env
}

test_run_single_check_json_structure() {
    ((TESTS_RUN++))
    setup_test_env

    local result
    result=$(run_single_check "echo test" "" "false" 2>/dev/null)

    local has_command has_exit_code has_duration has_passed has_output has_log has_sha
    local log_path expected_sha actual_sha
    has_command=$(echo "$result" | jq 'has("command")')
    has_exit_code=$(echo "$result" | jq 'has("exit_code")')
    has_duration=$(echo "$result" | jq 'has("duration_ms")')
    has_passed=$(echo "$result" | jq 'has("passed")')
    has_output=$(echo "$result" | jq 'has("output_preview")')
    has_log=$(echo "$result" | jq 'has("log_path")')
    has_sha=$(echo "$result" | jq 'has("log_sha256")')
    log_path=$(echo "$result" | jq -r '.log_path')
    expected_sha=$(echo "$result" | jq -r '.log_sha256')
    actual_sha=$(_qg_sha256 "$log_path")

    if [[ "$has_command" == "true" && "$has_exit_code" == "true" && \
          "$has_duration" == "true" && "$has_passed" == "true" && \
          "$has_output" == "true" && "$has_log" == "true" && "$has_sha" == "true" && \
          -f "$log_path" && "$actual_sha" == "$expected_sha" ]]; then
        pass "_qg_run_single_check returns a complete hash-bound log receipt"
    else
        fail "_qg_run_single_check JSON: missing fields"
    fi
    teardown_test_env
}

test_run_single_check_requires_log_path() {
    ((TESTS_RUN++))
    setup_test_env

    local result exit_code=0
    result=$(_qg_run_single_check "true" "" "false" 2>/dev/null) || exit_code=$?

    if [[ "$exit_code" -eq 4 && -z "$result" ]]; then
        pass "_qg_run_single_check rejects execution without a durable log path"
    else
        fail "_qg_run_single_check accepted a missing log path: exit=$exit_code result=$result"
    fi
    teardown_test_env
}

test_run_single_check_nonzero_exit() {
    ((TESTS_RUN++))
    setup_test_env

    local result
    result=$(run_single_check "exit 42" "" "false" 2>/dev/null)

    local exit_code
    exit_code=$(echo "$result" | jq -r '.exit_code')

    if [[ "$exit_code" == "42" ]]; then
        pass "_qg_run_single_check captures specific exit code"
    else
        fail "_qg_run_single_check: expected exit 42, got $exit_code"
    fi
    teardown_test_env
}

# ============================================================================
# Tests: qg_run_checks
# ============================================================================

test_run_checks_no_tool_name() {
    ((TESTS_RUN++))
    setup_test_env

    if ! qg_run_checks 2>/dev/null; then
        pass "qg_run_checks fails without tool name"
    else
        fail "qg_run_checks should fail without tool name"
    fi
    teardown_test_env
}

test_run_checks_help_flag() {
    ((TESTS_RUN++))
    setup_test_env

    local output
    output=$(qg_run_checks --help 2>/dev/null)

    if [[ "$output" == *"Usage"* ]]; then
        pass "qg_run_checks --help shows usage"
    else
        fail "qg_run_checks --help: no usage text"
    fi
    teardown_test_env
}

test_run_checks_unknown_option() {
    ((TESTS_RUN++))
    setup_test_env

    if ! qg_run_checks --unknown-flag test-tool 2>/dev/null; then
        pass "qg_run_checks rejects unknown option"
    else
        fail "qg_run_checks should reject unknown option"
    fi
    teardown_test_env
}

test_run_checks_skip_checks() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    create_repos_yaml 'tools:
  test-tool:
    checks:
      - "false"
'
    local result
    result=$(qg_run_checks test-tool --skip-checks 2>/dev/null)

    local skipped
    skipped=$(echo "$result" | jq -r '.skipped')

    if [[ "$skipped" == "true" ]]; then
        pass "qg_run_checks --skip-checks skips execution"
    else
        fail "qg_run_checks --skip-checks: skipped=$skipped"
    fi
    teardown_test_env
}

test_run_checks_skip_unregistered_tool() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    # Tools configured only in repos.d (xf, frankentui) have no repos.yaml
    # entry and so no required set: --skip-checks must still skip.
    setup_test_env
    create_repos_yaml 'tools:
  other-tool:
    required_checks:
      - "false"
'
    local result exit_code=0 missing_result missing_exit=0 bad_exit=0
    result=$(qg_run_checks test-tool --skip-checks 2>/dev/null) || exit_code=$?
    missing_result=$(DSR_REPOS_FILE="$TEST_TMPDIR/absent.yaml" \
        qg_run_checks test-tool --skip-checks 2>/dev/null) || missing_exit=$?
    create_repos_yaml 'tools: [unterminated'
    qg_run_checks test-tool --skip-checks >/dev/null 2>&1 || bad_exit=$?
    if [[ "$exit_code" -eq 0 && "$missing_exit" -eq 0 && "$bad_exit" -eq 4 ]] &&
        jq -e '.skipped == true and .status == "skipped"' <<< "$result" >/dev/null &&
        jq -e '.skipped == true' <<< "$missing_result" >/dev/null; then
        pass "--skip-checks skips unregistered tools and fails closed on unreadable YAML"
    else
        fail "--skip-checks unregistered: exit=$exit_code missing=$missing_exit malformed=$bad_exit result=$result"
    fi

    # A registry of the wrong shape cannot prove the tool has no required
    # checks, so it must not read as "unregistered".
    ((TESTS_RUN++))
    local shape shape_exit shapes_ok=true comment_exit=0
    for shape in $'---\ntools: {}\n---\ntools:\n  test-tool:\n    required_checks: ["false"]' \
                 $'tools:\n  - name: test-tool\n    required_checks: ["false"]' \
                 'just a scalar' $'- test-tool\n- other'; do
        create_repos_yaml "$shape"
        shape_exit=0
        qg_run_checks test-tool --skip-checks >/dev/null 2>&1 || shape_exit=$?
        [[ "$shape_exit" -eq 4 ]] || { shapes_ok=false; echo "shape exit=$shape_exit: $shape" >&2; }
    done
    create_repos_yaml '# registry not populated yet'
    qg_run_checks test-tool --skip-checks >/dev/null 2>&1 || comment_exit=$?
    if $shapes_ok && [[ "$comment_exit" -eq 0 ]]; then
        pass "--skip-checks fails closed on a wrong-shape registry; a comment-only one skips"
    else
        fail "--skip-checks wrong-shape registry: shapes_ok=$shapes_ok comment-only exit=$comment_exit"
    fi
    teardown_test_env
}

test_run_checks_skip_cannot_bypass_required() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    create_repos_yaml 'tools:
  test-tool:
    checks:
      - "false"
    required_checks:
      - "test -n \"$DSR_QUALITY_RUN_DIR\""
'
    local result exit_code=0
    result=$(qg_run_checks test-tool --skip-checks 2>/dev/null) || exit_code=$?
    if [[ "$exit_code" -eq 0 ]] && jq -e '
        .skipped == false and .status == "passed" and
        .total == 1 and .executed == 1 and .passed == 1 and
        .checks[0].command == "test -n \"$DSR_QUALITY_RUN_DIR\""
    ' <<< "$result" >/dev/null; then
        pass "--skip-checks executes the required inventory with a durable run directory"
    else
        fail "--skip-checks bypassed or failed required inventory: exit=$exit_code result=$result"
    fi
    teardown_test_env
}

test_run_checks_required_failure_is_not_skippable() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    create_repos_yaml 'tools:
  test-tool:
    checks:
      - "true"
    required_checks:
      - "false"
'
    local result exit_code=0
    result=$(qg_run_checks test-tool --skip-checks 2>/dev/null) || exit_code=$?
    if [[ "$exit_code" -eq 1 ]] && jq -e '
        .skipped == false and .status == "failed" and
        .total == 1 and .failed == 1
    ' <<< "$result" >/dev/null; then
        pass "required check failure remains fatal under --skip-checks"
    else
        fail "required check failure was bypassed: exit=$exit_code result=$result"
    fi
    teardown_test_env
}

test_run_checks_dry_run() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    create_repos_yaml 'tools:
  test-tool:
    checks:
      - "false"
'
    local result exit_code=0
    result=$(qg_run_checks test-tool --dry-run 2>/dev/null) || exit_code=$?

    local dry_run status passed planned executed
    dry_run=$(echo "$result" | jq -r '.dry_run')
    status=$(echo "$result" | jq -r '.status')
    passed=$(echo "$result" | jq -r '.passed')
    planned=$(echo "$result" | jq -r '.planned')
    executed=$(echo "$result" | jq -r '.checks[0].executed')

    if [[ "$exit_code" -eq 2 && "$dry_run" == "true" && "$status" == "planned" && \
          "$passed" == "0" && "$planned" == "1" && "$executed" == "false" ]]; then
        pass "qg_run_checks --dry-run is planned-only and cannot pass the gate"
    else
        fail "qg_run_checks --dry-run: exit=$exit_code status=$status dry_run=$dry_run passed=$passed planned=$planned executed=$executed"
    fi
    teardown_test_env
}

test_run_checks_no_checks_configured() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    create_repos_yaml 'tools:
  test-tool:
    repo: foo/bar
'
    local result exit_code=0
    result=$(qg_run_checks test-tool 2>/dev/null) || exit_code=$?

    local status total
    status=$(echo "$result" | jq -r '.status')
    total=$(echo "$result" | jq -r '.total')

    if [[ "$exit_code" -eq 4 && "$status" == "config-error" && "$total" == "0" ]]; then
        pass "qg_run_checks rejects a vacuous zero-check gate"
    else
        fail "qg_run_checks: expected config error for zero checks, got exit=$exit_code status=$status total=$total"
    fi
    teardown_test_env
}

test_run_checks_all_pass() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    create_repos_yaml 'tools:
  test-tool:
    checks:
      - "true"
      - "echo ok"
'
    local result exit_code=0
    result=$(qg_run_checks test-tool 2>/dev/null) || exit_code=$?

    local passed failed total
    passed=$(echo "$result" | jq -r '.passed')
    failed=$(echo "$result" | jq -r '.failed')
    total=$(echo "$result" | jq -r '.total')

    if [[ "$passed" == "2" && "$failed" == "0" && "$total" == "2" && "$exit_code" -eq 0 ]]; then
        pass "qg_run_checks reports all checks passed"
    else
        fail "qg_run_checks: passed=$passed, failed=$failed, exit=$exit_code"
    fi
    teardown_test_env
}

test_run_checks_isolates_control_stream_from_check_stdin() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    create_repos_yaml 'tools:
  test-tool:
    checks:
      - "IFS= read -r ignored || true"
      - "echo ran_after_stdin_consumer"
'
    local result exit_code=0
    result=$(qg_run_checks test-tool 2>/dev/null) || exit_code=$?

    local status passed observed executed total second_output
    status=$(echo "$result" | jq -r '.status')
    passed=$(echo "$result" | jq -r '.passed')
    observed=$(echo "$result" | jq -r '.observed')
    executed=$(echo "$result" | jq -r '.executed')
    total=$(echo "$result" | jq -r '.total')
    second_output=$(echo "$result" | jq -r '.checks[1].output_preview')

    if [[ "$exit_code" -eq 0 && "$status" == "passed" && \
          "$passed" == "2" && "$observed" == "2" && \
          "$executed" == "2" && "$total" == "2" && \
          "$second_output" == *"ran_after_stdin_consumer"* ]]; then
        pass "qg_run_checks isolates the check inventory from child stdin"
    else
        fail "qg_run_checks stdin isolation: exit=$exit_code status=$status passed=$passed observed=$observed executed=$executed total=$total"
    fi
    teardown_test_env
}

test_run_checks_some_fail() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    create_repos_yaml 'tools:
  test-tool:
    checks:
      - "true"
      - "false"
      - "echo ok"
'
    local result exit_code=0
    result=$(qg_run_checks test-tool 2>/dev/null) || exit_code=$?

    local passed failed total
    passed=$(echo "$result" | jq -r '.passed')
    failed=$(echo "$result" | jq -r '.failed')
    total=$(echo "$result" | jq -r '.total')

    if [[ "$passed" == "2" && "$failed" == "1" && "$exit_code" -ne 0 ]]; then
        pass "qg_run_checks reports partial failure"
    else
        fail "qg_run_checks partial: passed=$passed, failed=$failed, exit=$exit_code"
    fi
    teardown_test_env
}

test_run_checks_all_fail() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    create_repos_yaml 'tools:
  test-tool:
    checks:
      - "false"
      - "exit 1"
'
    local result exit_code=0
    result=$(qg_run_checks test-tool 2>/dev/null) || exit_code=$?

    local passed failed
    passed=$(echo "$result" | jq -r '.passed')
    failed=$(echo "$result" | jq -r '.failed')

    if [[ "$passed" == "0" && "$failed" == "2" && "$exit_code" -ne 0 ]]; then
        pass "qg_run_checks reports all checks failed"
    else
        fail "qg_run_checks all fail: passed=$passed, failed=$failed, exit=$exit_code"
    fi
    teardown_test_env
}

test_run_checks_json_output_structure() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    create_repos_yaml 'tools:
  test-tool:
    checks:
      - "echo test"
'
    local result
    result=$(qg_run_checks test-tool 2>/dev/null)

    local has_tool has_checks has_passed has_failed has_total has_duration
    has_tool=$(echo "$result" | jq 'has("tool")')
    has_checks=$(echo "$result" | jq 'has("checks")')
    has_passed=$(echo "$result" | jq 'has("passed")')
    has_failed=$(echo "$result" | jq 'has("failed")')
    has_total=$(echo "$result" | jq 'has("total")')
    has_duration=$(echo "$result" | jq 'has("duration_ms")')

    if [[ "$has_tool" == "true" && "$has_checks" == "true" && \
          "$has_passed" == "true" && "$has_failed" == "true" && \
          "$has_total" == "true" && "$has_duration" == "true" ]]; then
        pass "qg_run_checks returns complete JSON structure"
    else
        fail "qg_run_checks JSON: missing fields"
    fi
    teardown_test_env
}

test_run_checks_work_dir() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    local work_dir="$TEST_TMPDIR/work"
    mkdir -p "$work_dir"
    echo "marker_file_123" > "$work_dir/marker.txt"

    create_repos_yaml 'tools:
  test-tool:
    checks:
      - "cat marker.txt"
'
    local result
    result=$(qg_run_checks test-tool --work-dir "$work_dir" 2>/dev/null)

    local output
    output=$(echo "$result" | jq -r '.checks[0].output_preview')

    if [[ "$output" == *"marker_file_123"* ]]; then
        pass "qg_run_checks --work-dir runs checks in specified directory"
    else
        fail "qg_run_checks --work-dir: output=$output"
    fi
    teardown_test_env
}

test_run_checks_refuses_unavailable_work_dir() {
    ((TESTS_RUN++))
    setup_test_env
    cat > "$DSR_REPOS_FILE" <<YAML
tools:
  test-tool:
    required_checks:
      - 'printf dispatched > "$TEST_TMPDIR/dispatched"'
YAML
    printf 'not a directory\n' > "$TEST_TMPDIR/file"
    ln -s "$TEST_TMPDIR/missing" "$TEST_TMPDIR/dangling"
    local path rc failures=0 mode
    for path in "$TEST_TMPDIR/missing" "$TEST_TMPDIR/file" "$TEST_TMPDIR/dangling"; do
        for mode in actual planned required; do
            local args=(test-tool --work-dir "$path")
            [[ "$mode" != planned ]] || args+=(--dry-run)
            [[ "$mode" != required ]] || args+=(--skip-checks)
            rc=0
            qg_run_checks "${args[@]}" > "$TEST_TMPDIR/result.json" 2> "$TEST_TMPDIR/result.err" || rc=$?
            if [[ "$rc" != 4 ]] || ! jq -e '.status == "config-error" and .total == 0' \
                "$TEST_TMPDIR/result.json" >/dev/null; then
                failures=$((failures + 1))
            fi
        done
    done
    rc=0
    qg_run_checks test-tool --work-dir > "$TEST_TMPDIR/missing-arg.out" 2> "$TEST_TMPDIR/missing-arg.err" || rc=$?
    [[ "$rc" == 4 ]] || failures=$((failures + 1))
    rc=0
    _qg_run_single_check 'printf dispatched' "$TEST_TMPDIR/missing" false "$TEST_TMPDIR/check.log" \
        > "$TEST_TMPDIR/single.out" 2> "$TEST_TMPDIR/single.err" || rc=$?
    [[ "$rc" == 4 && ! -s "$TEST_TMPDIR/single.out" && ! -e "$TEST_TMPDIR/check.log" ]] || failures=$((failures + 1))
    if [[ "$failures" == 0 && ! -e "$TEST_TMPDIR/dispatched" && ! -d "$DSR_QUALITY_LOG_DIR" ]]; then
        pass "unavailable explicit work directories fail before checks or evidence creation"
    else
        fail "an unavailable work directory fell back to the caller directory ($failures cases)"
    fi
    teardown_test_env
}

test_run_checks_binds_dirty_source_bytes() {
    ((TESTS_RUN++))
    setup_test_env
    local work_dir="$TEST_TMPDIR/source" rc=0 stable_rc=0 ignored_rc=0 tracked_rc=0 untracked_rc=0
    mkdir "$work_dir"
    git -C "$work_dir" init -q
    git -C "$work_dir" symbolic-ref HEAD refs/heads/main
    printf 'baseline\n' > "$work_dir/tracked.txt"
    printf 'build/\n' > "$work_dir/.gitignore"
    git -C "$work_dir" add tracked.txt .gitignore
    git -C "$work_dir" -c user.name='DSR Test' -c user.email='dsr-test@example.invalid' \
        commit -qm baseline || rc=$?
    printf 'already dirty\n' > "$work_dir/tracked.txt"
    printf 'already untracked\n' > "$work_dir/untracked.txt"
    create_repos_yaml 'tools: {test-tool: {checks: ["true"]}}'
    qg_run_checks test-tool --work-dir "$work_dir" > "$TEST_TMPDIR/stable.json" 2> "$TEST_TMPDIR/stable.err" || stable_rc=$?

    # Normal build output remains excluded by the repository's own ignore
    # rules. This proves the content fence does not invalidate every build.
    create_repos_yaml 'tools: {test-tool: {checks: ["mkdir -p build && printf artifact > build/output"]}}'
    qg_run_checks test-tool --work-dir "$work_dir" > "$TEST_TMPDIR/ignored.json" 2> "$TEST_TMPDIR/ignored.err" || ignored_rc=$?

    git -C "$work_dir" status --porcelain --untracked-files=all > "$TEST_TMPDIR/status-before"
    create_repos_yaml 'tools: {test-tool: {checks: ["printf changed-tracked > tracked.txt"]}}'
    qg_run_checks test-tool --work-dir "$work_dir" > "$TEST_TMPDIR/tracked.json" 2> "$TEST_TMPDIR/tracked.err" || tracked_rc=$?
    git -C "$work_dir" status --porcelain --untracked-files=all > "$TEST_TMPDIR/status-tracked"
    create_repos_yaml 'tools: {test-tool: {checks: ["printf changed-untracked > untracked.txt"]}}'
    qg_run_checks test-tool --work-dir "$work_dir" > "$TEST_TMPDIR/untracked.json" 2> "$TEST_TMPDIR/untracked.err" || untracked_rc=$?
    git -C "$work_dir" status --porcelain --untracked-files=all > "$TEST_TMPDIR/status-untracked"
    if [[ "$rc" == 0 && "$stable_rc" == 0 && "$ignored_rc" == 0 && "$tracked_rc" == 1 && "$untracked_rc" == 1 ]] &&
        jq -e '.status == "passed" and .source_before == .source_after' "$TEST_TMPDIR/stable.json" >/dev/null &&
        jq -e '.status == "passed" and .source_before == .source_after' "$TEST_TMPDIR/ignored.json" >/dev/null &&
        jq -e '.status == "invalidated-moving-source" and .passed == 1 and .failed == 0 and
            .source_before != .source_after' "$TEST_TMPDIR/tracked.json" >/dev/null &&
        jq -e '.status == "invalidated-moving-source" and .passed == 1 and .failed == 0 and
            .source_before != .source_after' "$TEST_TMPDIR/untracked.json" >/dev/null &&
        cmp -s "$TEST_TMPDIR/status-before" "$TEST_TMPDIR/status-tracked" &&
        cmp -s "$TEST_TMPDIR/status-before" "$TEST_TMPDIR/status-untracked"; then
        pass "real Git source bytes invalidate changed dirty files while stationary dirt and ignored outputs remain valid"
    else
        fail "source content fence failed: fixture=$rc stable=$stable_rc ignored=$ignored_rc tracked=$tracked_rc untracked=$untracked_rc"
    fi
    teardown_test_env
}

test_run_checks_binds_git_normalized_bytes() {
    ((TESTS_RUN++))
    setup_test_env
    local work_dir="$TEST_TMPDIR/source" fixture_rc=0 rc=0
    mkdir "$work_dir"
    git -C "$work_dir" init -q
    git -C "$work_dir" symbolic-ref HEAD refs/heads/main
    printf 'source.txt text eol=lf\n' > "$work_dir/.gitattributes"
    printf 'baseline\n' > "$work_dir/source.txt"
    git -C "$work_dir" add .gitattributes source.txt
    git -C "$work_dir" -c user.name='DSR Test' -c user.email='dsr-test@example.invalid' \
        commit -qm baseline || fixture_rc=$?
    printf 'already dirty\n' > "$work_dir/source.txt"
    git -C "$work_dir" diff --binary > "$TEST_TMPDIR/diff-before"
    cat > "$DSR_REPOS_FILE" <<'YAML'
tools:
  test-tool:
    checks:
      - "printf 'already dirty\\r\\n' > source.txt"
YAML
    qg_run_checks test-tool --work-dir "$work_dir" > "$TEST_TMPDIR/result.json" 2> "$TEST_TMPDIR/result.err" || rc=$?
    git -C "$work_dir" diff --binary > "$TEST_TMPDIR/diff-after"
    if [[ "$fixture_rc" == 0 && "$rc" == 1 ]] &&
        cmp -s "$TEST_TMPDIR/diff-before" "$TEST_TMPDIR/diff-after" &&
        jq -e '.status == "invalidated-moving-source" and .passed == 1 and .failed == 0 and
            .source_before != .source_after' "$TEST_TMPDIR/result.json" >/dev/null; then
        pass "raw tracked bytes detect LF-to-CRLF changes hidden by Git text normalization"
    else
        fail "Git normalization hid changed source bytes: fixture=$fixture_rc actual=$rc"
    fi
    teardown_test_env
}

# The files are hashed together, so a wrong pairing of digests with names, a
# lost entry or a file that could not be read must not go unnoticed. The
# expected value is built here one entry at a time.
test_source_snapshot_hashes_files_together() {
    ((TESTS_RUN++))
    setup_test_env
    local work_dir="$TEST_TMPDIR/source" fixture_rc=0 unreadable_rc=0 real_sha name entry path mode i
    local expected actual swapped hashers
    mkdir -p "$work_dir/deep" "$TEST_TMPDIR/bin"
    git -C "$work_dir" init -q
    git -C "$work_dir" symbolic-ref HEAD refs/heads/main
    for ((i = 0; i < 40; i++)); do printf 'file %s\n' "$i" > "$work_dir/deep/f$i.txt"; done
    for name in 'two words.txt' $'new\nline.txt' 'back\slash.txt' '-dash.txt' $'tab\there.txt' gone.txt; do
        printf '%s' "bytes of $name" > "$work_dir/$name"
    done
    printf '#!/bin/sh\n' > "$work_dir/run.sh"
    chmod +x "$work_dir/run.sh"
    ln -s 'two words.txt' "$work_dir/link"
    ln -s nowhere "$work_dir/broken"
    git -C "$work_dir" add -A
    git -C "$work_dir" -c user.name='DSR Test' -c user.email='dsr-test@example.invalid' \
        commit -qm baseline || fixture_rc=$?
    mv "$work_dir/gone.txt" "$TEST_TMPDIR/gone.txt"
    printf 'left out of the index\n' > "$work_dir/untracked one.txt"
    expected=$(
        {
            git -C "$work_dir" ls-files --stage -z | while IFS= read -r -d '' entry; do
                path="${entry#*$'\t'}" mode="${entry%% *}"
                printf 'index\0%s\0' "$entry"
                _qg_source_entry "$work_dir" "$path" "$mode" 0
            done
            git -C "$work_dir" ls-files --others --exclude-standard -z | while IFS= read -r -d '' path; do
                printf 'untracked\0%s\0' "$path"
                _qg_source_entry "$work_dir" "$path" untracked 0
            done
        } | _qg_sha256 -
    )

    # Count the hashing processes of one snapshot: a handful, never one a file.
    real_sha=$(command -v sha256sum || command -v shasum)
    printf '#!/bin/sh\necho run >> "%s"\nexec "%s" "$@"\n' "$TEST_TMPDIR/hashers" "$real_sha" \
        > "$TEST_TMPDIR/bin/${real_sha##*/}"
    chmod +x "$TEST_TMPDIR/bin/${real_sha##*/}"
    actual=$(PATH="$TEST_TMPDIR/bin:$PATH" _qg_source_snapshot "$work_dir" | cut -d'|' -f2)
    hashers=$(grep -c run "$TEST_TMPDIR/hashers")

    # The same bytes under two exchanged names are another source.
    mv "$work_dir/deep/f1.txt" "$TEST_TMPDIR/f1.txt"
    mv "$work_dir/deep/f2.txt" "$work_dir/deep/f1.txt"
    mv "$TEST_TMPDIR/f1.txt" "$work_dir/deep/f2.txt"
    swapped=$(_qg_source_snapshot "$work_dir" | cut -d'|' -f2)

    # A hasher that cannot read one file prints one line fewer and fails.
    printf '#!/bin/sh\n[ "$#" -gt 3 ] || exec "%s" "$@"\n"%s" "$@" | sed 5d\nexit 1\n' "$real_sha" "$real_sha" \
        > "$TEST_TMPDIR/bin/${real_sha##*/}"
    PATH="$TEST_TMPDIR/bin:$PATH" _qg_source_snapshot "$work_dir" > "$TEST_TMPDIR/unreadable.out" \
        2> "$TEST_TMPDIR/unreadable.err" || unreadable_rc=$?
    if [[ "$fixture_rc" == 0 && "$expected" =~ ^[0-9a-f]{64}$ && "$actual" == "$expected" &&
          "$swapped" =~ ^[0-9a-f]{64}$ && "$swapped" != "$expected" && "$hashers" -le 4 &&
          "$unreadable_rc" == 4 && ! -s "$TEST_TMPDIR/unreadable.out" ]] &&
        grep -q 'Cannot hash every source file' "$TEST_TMPDIR/unreadable.err"; then
        pass "source files hashed together give the snapshot of one at a time, in few processes, and an unread file is refused"
    else
        fail "batched source snapshot is wrong: fixture=$fixture_rc hashers=$hashers unreadable=$unreadable_rc expected=$expected actual=$actual swapped=$swapped"
    fi
    teardown_test_env
}

test_run_checks_binds_initialized_submodule_bytes() {
    ((TESTS_RUN++))
    setup_test_env
    local work_dir="$TEST_TMPDIR/source" dependency="$TEST_TMPDIR/dependency-origin"
    local fixture_rc=0 stable_rc=0 ignored_rc=0 changed_rc=0 uninitialized_rc=0
    mkdir "$work_dir" "$dependency"
    git -C "$dependency" init -q
    git -C "$dependency" symbolic-ref HEAD refs/heads/main
    printf 'baseline\n' > "$dependency/source.txt"
    printf 'build/\n' > "$dependency/.gitignore"
    git -C "$dependency" add source.txt .gitignore
    git -C "$dependency" -c user.name='DSR Test' -c user.email='dsr-test@example.invalid' \
        commit -qm baseline || fixture_rc=$?
    git -C "$work_dir" init -q
    git -C "$work_dir" symbolic-ref HEAD refs/heads/main
    git -C "$work_dir" -c protocol.file.allow=always submodule add -q "$dependency" dependency || fixture_rc=$?
    git -C "$work_dir" -c user.name='DSR Test' -c user.email='dsr-test@example.invalid' \
        commit -qm 'pinned dependency' || fixture_rc=$?
    printf 'dirty before\n' > "$work_dir/dependency/source.txt"
    create_repos_yaml 'tools: {test-tool: {checks: ["true"]}}'
    qg_run_checks test-tool --work-dir "$work_dir" > "$TEST_TMPDIR/stable.json" 2> "$TEST_TMPDIR/stable.err" || stable_rc=$?
    create_repos_yaml 'tools: {test-tool: {checks: ["mkdir -p dependency/build && printf cache > dependency/build/output"]}}'
    qg_run_checks test-tool --work-dir "$work_dir" > "$TEST_TMPDIR/ignored.json" 2> "$TEST_TMPDIR/ignored.err" || ignored_rc=$?
    git -C "$work_dir" diff --binary --submodule=short --ignore-submodules=none > "$TEST_TMPDIR/diff-before"
    create_repos_yaml 'tools: {test-tool: {checks: ["printf dirty-after > dependency/source.txt"]}}'
    qg_run_checks test-tool --work-dir "$work_dir" > "$TEST_TMPDIR/changed.json" 2> "$TEST_TMPDIR/changed.err" || changed_rc=$?
    git -C "$work_dir" diff --binary --submodule=short --ignore-submodules=none > "$TEST_TMPDIR/diff-after"

    # A missing child must not be mistaken for the parent repository by
    # Git's ancestor search, nor produce an endless recursive snapshot.
    mv "$work_dir/dependency" "$TEST_TMPDIR/retained-dependency"
    mkdir "$work_dir/dependency"
    create_repos_yaml 'tools: {test-tool: {checks: ["printf unexpected > dispatched"]}}'
    qg_run_checks test-tool --work-dir "$work_dir" > "$TEST_TMPDIR/uninitialized.json" 2> "$TEST_TMPDIR/uninitialized.err" || uninitialized_rc=$?
    if [[ "$fixture_rc" == 0 && "$stable_rc" == 0 && "$ignored_rc" == 0 && "$changed_rc" == 1 &&
          "$uninitialized_rc" == 4 && ! -e "$work_dir/dispatched" ]] &&
        jq -e '.status == "passed" and .source_before == .source_after' "$TEST_TMPDIR/stable.json" >/dev/null &&
        jq -e '.status == "passed" and .source_before == .source_after' "$TEST_TMPDIR/ignored.json" >/dev/null &&
        cmp -s "$TEST_TMPDIR/diff-before" "$TEST_TMPDIR/diff-after" &&
        jq -e '.status == "invalidated-moving-source" and .passed == 1 and .failed == 0 and
            .source_before != .source_after' "$TEST_TMPDIR/changed.json" >/dev/null &&
        grep -q 'Submodule source is not initialized' "$TEST_TMPDIR/uninitialized.err"; then
        pass "initialized submodule bytes are bound, ignored outputs stay excluded, and unavailable children are refused"
    else
        fail "submodule source fence failed: fixture=$fixture_rc stable=$stable_rc ignored=$ignored_rc changed=$changed_rc uninitialized=$uninitialized_rc"
    fi
    teardown_test_env
}

test_run_checks_duration_total() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    create_repos_yaml 'tools:
  test-tool:
    checks:
      - "sleep 0.05"
      - "sleep 0.05"
'
    local result
    result=$(qg_run_checks test-tool 2>/dev/null)

    local duration_ms
    duration_ms=$(echo "$result" | jq -r '.duration_ms')

    if [[ "$duration_ms" -ge 80 ]]; then
        pass "qg_run_checks measures total duration (${duration_ms}ms)"
    else
        fail "qg_run_checks duration: expected >= 80ms, got ${duration_ms}ms"
    fi
    teardown_test_env
}

test_run_checks_tool_name_in_output() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    create_repos_yaml 'tools:
  my-special-tool:
    checks:
      - "true"
'
    local result
    result=$(qg_run_checks my-special-tool 2>/dev/null)

    local tool
    tool=$(echo "$result" | jq -r '.tool')

    if [[ "$tool" == "my-special-tool" ]]; then
        pass "qg_run_checks includes tool name in output"
    else
        fail "qg_run_checks tool name: expected my-special-tool, got $tool"
    fi
    teardown_test_env
}

test_run_checks_continues_after_failure() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    create_repos_yaml 'tools:
  test-tool:
    checks:
      - "false"
      - "echo ran_second"
      - "echo ran_third"
'
    local result
    result=$(qg_run_checks test-tool 2>/dev/null) || true

    local check_count
    check_count=$(echo "$result" | jq '.checks | length')

    if [[ "$check_count" == "3" ]]; then
        pass "qg_run_checks continues running checks after failure"
    else
        fail "qg_run_checks: expected 3 checks run, got $check_count"
    fi
    teardown_test_env
}

test_run_checks_checks_array_content() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    create_repos_yaml 'tools:
  test-tool:
    checks:
      - "echo first"
      - "echo second"
'
    local result
    result=$(qg_run_checks test-tool 2>/dev/null)

    local first_cmd second_cmd
    first_cmd=$(echo "$result" | jq -r '.checks[0].command')
    second_cmd=$(echo "$result" | jq -r '.checks[1].command')

    if [[ "$first_cmd" == "echo first" && "$second_cmd" == "echo second" ]]; then
        pass "qg_run_checks records commands in checks array"
    else
        fail "qg_run_checks commands: first=$first_cmd, second=$second_cmd"
    fi
    teardown_test_env
}

test_run_checks_multiline_programs() {
    ((TESTS_RUN++))
    setup_test_env
    cat > "$DSR_REPOS_FILE" <<'YAML'
tools:
  test-tool:
    required_checks:
      - |
        value=$(cat <<'PAYLOAD'
        first
        second
        PAYLOAD
        )
        if [[ "$value" == $'first\nsecond' ]]; then
          printf 'complete-program\n'
        else
          exit 9
        fi
    checks:
      - "printf 'ordinary-check\n'"
YAML
    local rc=0 required_rc=0 plan_rc=0
    qg_run_checks test-tool > "$TEST_TMPDIR/result.json" 2> "$TEST_TMPDIR/result.err" || rc=$?
    qg_run_checks test-tool --skip-checks > "$TEST_TMPDIR/required.json" 2> "$TEST_TMPDIR/required.err" || required_rc=$?
    qg_run_checks test-tool --dry-run > "$TEST_TMPDIR/planned.json" 2> "$TEST_TMPDIR/planned.err" || plan_rc=$?
    qg_get_checks test-tool > "$TEST_TMPDIR/commands.json"
    if [[ "$rc" == 0 && "$required_rc" == 0 && "$plan_rc" == 2 ]] &&
        jq -e --slurpfile commands "$TEST_TMPDIR/commands.json" '
            .status == "passed" and .total == 2 and .executed == 2 and
            [.checks[].command] == $commands[0] and
            (.checks[0].output_preview | contains("complete-program")) and
            (.checks[1].output_preview | contains("ordinary-check"))
        ' "$TEST_TMPDIR/result.json" >/dev/null &&
        jq -e '.status == "passed" and .total == 1 and .executed == 1' "$TEST_TMPDIR/required.json" >/dev/null &&
        jq -e --slurpfile commands "$TEST_TMPDIR/commands.json" '
            .status == "planned" and .executed == 0 and .planned == 2 and
            [.checks[].command] == $commands[0]
        ' "$TEST_TMPDIR/planned.json" >/dev/null; then
        pass "multiline YAML checks execute as exact programs, including required and dry-run selections"
    else
        fail "multiline checks were split or changed: actual=$rc required=$required_rc planned=$plan_rc"
    fi
    teardown_test_env
}

test_run_checks_multiline_failure() {
    ((TESTS_RUN++))
    setup_test_env
    cat > "$DSR_REPOS_FILE" <<'YAML'
tools:
  test-tool:
    checks:
      - |
        exit 23
        printf 'must-not-run' > escaped-check
      - "printf 'later-check'"
YAML
    local rc=0
    qg_run_checks test-tool --work-dir "$TEST_TMPDIR" > "$TEST_TMPDIR/result.json" 2> "$TEST_TMPDIR/result.err" || rc=$?
    if [[ "$rc" == 1 && ! -e "$TEST_TMPDIR/escaped-check" ]] &&
        jq -e '.status == "failed" and .total == 2 and .executed == 2 and
            .failed == 1 and .passed == 1 and .checks[0].exit_code == 23 and
            (.checks[1].output_preview | contains("later-check"))' "$TEST_TMPDIR/result.json" >/dev/null; then
        pass "a failed multiline program cannot execute its remaining lines as separate checks"
    else
        fail "multiline failure lost its program boundary or exit code: $rc"
    fi
    teardown_test_env
}

test_run_checks_honors_program_errexit() {
    ((TESTS_RUN++))
    setup_test_env
    cat > "$DSR_REPOS_FILE" <<'YAML'
tools:
  test-tool:
    checks:
      - |
        set -e
        false
        printf escaped > escaped-command
      - |
        set -e
        false | true
        printf escaped > escaped-pipeline
      - |
        test -n "$DSR_QUALITY_RUN_DIR"
        if IFS= read -r unexpected; then exit 22; fi
        printf 'later-program-ran\n'
YAML
    local rc=0
    qg_run_checks test-tool --work-dir "$TEST_TMPDIR" > "$TEST_TMPDIR/result.json" 2> "$TEST_TMPDIR/result.err" || rc=$?
    if [[ "$rc" == 1 && ! -e "$TEST_TMPDIR/escaped-command" && ! -e "$TEST_TMPDIR/escaped-pipeline" ]] &&
        jq -e '.status == "failed" and .total == 3 and .executed == 3 and .failed == 2 and .passed == 1 and
            [.checks[].exit_code] == [1,1,0] and
            (.checks[2].output_preview | contains("later-program-ran"))' "$TEST_TMPDIR/result.json" >/dev/null; then
        pass "programs honor explicit errexit and pipefail while later checks retain their environment and isolated stdin"
    else
        fail "conditional status capture suppressed program errexit or changed check isolation: $rc"
    fi
    teardown_test_env
}

test_run_checks_isolates_exported_shell_options() {
    ((TESTS_RUN++))
    setup_test_env
    cat > "$DSR_REPOS_FILE" <<'YAML'
tools:
  test-tool:
    checks:
      - |
        false
        printf completed > default-program-completed
      - |
        set -e
        false
        printf escaped > opted-program-escaped
      - "printf later-program"
YAML
    local rc=0
    (
        # POSIX mode preserves errexit through command substitutions on all
        # supported Bash versions, exposing the exported-option boundary.
        set -e -o posix
        export SHELLOPTS
        local program_rc=0
        qg_run_checks test-tool --work-dir "$TEST_TMPDIR" > "$TEST_TMPDIR/result.json" 2> "$TEST_TMPDIR/result.err" || program_rc=$?
        [[ "$SHELLOPTS" == *errexit* && "$SHELLOPTS" == *posix* ]] || exit 90
        export -p | grep 'SHELLOPTS=' >/dev/null || exit 91
        exit "$program_rc"
    ) || rc=$?
    if [[ "$rc" == 1 && -f "$TEST_TMPDIR/default-program-completed" && ! -e "$TEST_TMPDIR/opted-program-escaped" ]] &&
        jq -e '.status == "failed" and .total == 3 and .executed == 3 and .passed == 2 and .failed == 1 and
            [.checks[].exit_code] == [0,1,0]' "$TEST_TMPDIR/result.json" >/dev/null; then
        pass "exported caller options do not change check defaults or disable explicit program errexit"
    else
        fail "exported shell options changed check behavior or caller state: $rc"
    fi
    teardown_test_env
}

test_run_checks_rejects_nul_program() {
    ((TESTS_RUN++))
    setup_test_env
    cat > "$DSR_REPOS_FILE" <<'YAML'
tools:
  test-tool:
    required_checks:
      - "true\0false"
YAML
    local rc=0 skip_rc=0
    qg_run_checks test-tool > "$TEST_TMPDIR/result.json" 2> "$TEST_TMPDIR/result.err" || rc=$?
    qg_run_checks test-tool --skip-checks > "$TEST_TMPDIR/required.json" 2> "$TEST_TMPDIR/required.err" || skip_rc=$?
    if [[ "$rc" == 4 && "$skip_rc" == 4 && ! -d "$DSR_QUALITY_LOG_DIR" ]]; then
        pass "NUL-containing shell programs are refused before any check executes"
    else
        fail "NUL-containing inventory was accepted: actual=$rc required=$skip_rc"
    fi
    teardown_test_env
}

test_run_checks_large_program_receipts() {
    ((TESTS_RUN++))
    setup_test_env
    # A real configured program exceeds Linux's per-argument limit. Its
    # comment is inert; the executed printf still has an observable result.
    {
        printf 'tools:\n  test-tool:\n    checks:\n      - |\n        #'
        head -c 150000 /dev/zero | tr '\0' x
        printf '\n        printf large-program-completed\n'
    } > "$DSR_REPOS_FILE"
    local rc=0 plan_rc=0 receipt
    qg_run_checks test-tool > "$TEST_TMPDIR/result.json" 2> "$TEST_TMPDIR/result.err" || rc=$?
    qg_run_checks test-tool --dry-run > "$TEST_TMPDIR/planned.json" 2> "$TEST_TMPDIR/planned.err" || plan_rc=$?
    qg_get_checks test-tool > "$TEST_TMPDIR/commands.json"
    receipt=$(jq -r '.run_dir + "/receipt.json"' "$TEST_TMPDIR/result.json")
    if [[ "$rc" == 0 && "$plan_rc" == 2 ]] &&
        jq -e --slurpfile commands "$TEST_TMPDIR/commands.json" '
            .status == "passed" and .total == 1 and .executed == 1 and
            [.checks[].command] == $commands[0] and
            (.checks[0].output_preview | contains("large-program-completed"))
        ' "$TEST_TMPDIR/result.json" >/dev/null &&
        jq -e --slurpfile commands "$TEST_TMPDIR/commands.json" '
            .status == "planned" and .executed == 0 and [.checks[].command] == $commands[0]
        ' "$TEST_TMPDIR/planned.json" >/dev/null &&
        cmp -s "$TEST_TMPDIR/result.json" "$receipt" &&
        bash "$PROJECT_ROOT/scripts/verify_quality_receipt.sh" "$receipt" > "$TEST_TMPDIR/verified.log" 2>&1; then
        pass "large check programs and aggregate receipts survive execution, planning and independent verification"
    else
        fail "large program or retained receipt failed: actual=$rc planned=$plan_rc"
    fi
    teardown_test_env
}

test_run_checks_retains_distinct_receipts() {
    ((TESTS_RUN++))
    setup_test_env
    create_repos_yaml 'tools: {test-tool: {checks: ["true"]}}'
    local first second rc=0
    # Keep the timestamp identical to exercise sequential calls in one shell,
    # as well as subshell workers that inherit the same Bash $$ value.
    (
        date() {
            if [[ "${1:-}" == +%Y%m%dT%H%M%S ]]; then printf '20261108T000000\n'; else command date "$@"; fi
        }
        qg_run_checks test-tool > "$TEST_TMPDIR/first.json" 2> "$TEST_TMPDIR/first.err" || exit 1
        qg_run_checks test-tool > "$TEST_TMPDIR/second.json" 2> "$TEST_TMPDIR/second.err"
    ) || rc=$?
    first=$(jq -r .run_dir "$TEST_TMPDIR/first.json")
    second=$(jq -r .run_dir "$TEST_TMPDIR/second.json")
    if [[ "$rc" == 0 && "$first" != "$second" ]] &&
        cmp -s "$TEST_TMPDIR/first.json" "$first/receipt.json" &&
        cmp -s "$TEST_TMPDIR/second.json" "$second/receipt.json"; then
        pass "same-second quality runs retain independent immutable command logs and receipts"
    else
        fail "a second quality run overwrote the first run's evidence"
    fi
    teardown_test_env
}

# ============================================================================
# Tests: Exit Codes
# ============================================================================

test_exit_code_success() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    create_repos_yaml 'tools:
  test-tool:
    checks:
      - "true"
'
    local exit_code=0
    qg_run_checks test-tool >/dev/null 2>&1 || exit_code=$?

    if [[ "$exit_code" -eq 0 ]]; then
        pass "qg_run_checks exits 0 on success"
    else
        fail "qg_run_checks exit: expected 0, got $exit_code"
    fi
    teardown_test_env
}

test_exit_code_failure() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    create_repos_yaml 'tools:
  test-tool:
    checks:
      - "false"
'
    local exit_code=0
    qg_run_checks test-tool >/dev/null 2>&1 || exit_code=$?

    if [[ "$exit_code" -eq 1 ]]; then
        pass "qg_run_checks exits 1 on check failure"
    else
        fail "qg_run_checks exit: expected 1, got $exit_code"
    fi
    teardown_test_env
}

test_exit_code_invalid_args() {
    ((TESTS_RUN++))
    setup_test_env

    local exit_code=0
    qg_run_checks --invalid-option test-tool >/dev/null 2>&1 || exit_code=$?

    if [[ "$exit_code" -eq 4 ]]; then
        pass "qg_run_checks exits 4 on invalid args"
    else
        fail "qg_run_checks exit: expected 4, got $exit_code"
    fi
    teardown_test_env
}

test_exit_code_skip_checks() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    create_repos_yaml 'tools:
  test-tool:
    checks:
      - "false"
'
    local exit_code=0
    qg_run_checks test-tool --skip-checks >/dev/null 2>&1 || exit_code=$?

    if [[ "$exit_code" -eq 0 ]]; then
        pass "qg_run_checks exits 0 when --skip-checks"
    else
        fail "qg_run_checks skip exit: expected 0, got $exit_code"
    fi
    teardown_test_env
}

# ============================================================================
# Tests: Edge Cases
# ============================================================================

test_check_with_special_chars() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    create_repos_yaml 'tools:
  test-tool:
    checks:
      - "echo \"quoted string\""
'
    local result
    result=$(qg_run_checks test-tool 2>/dev/null)

    local output
    output=$(echo "$result" | jq -r '.checks[0].output_preview')

    if [[ "$output" == *"quoted string"* ]]; then
        pass "qg_run_checks handles special characters in check"
    else
        fail "qg_run_checks special chars: output=$output"
    fi
    teardown_test_env
}

test_check_with_pipe() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    create_repos_yaml 'tools:
  test-tool:
    checks:
      - "echo hello | grep hello"
'
    local result exit_code=0
    result=$(qg_run_checks test-tool 2>/dev/null) || exit_code=$?

    local passed
    passed=$(echo "$result" | jq -r '.checks[0].passed')

    if [[ "$passed" == "true" && "$exit_code" -eq 0 ]]; then
        pass "qg_run_checks handles piped commands"
    else
        fail "qg_run_checks pipe: passed=$passed, exit=$exit_code"
    fi
    teardown_test_env
}

test_check_with_and() {
    ((TESTS_RUN++))
    if ! command -v yq &>/dev/null; then
        skip "yq not available"
        return
    fi

    setup_test_env
    create_repos_yaml 'tools:
  test-tool:
    checks:
      - "true && echo success"
'
    local result
    result=$(qg_run_checks test-tool 2>/dev/null)

    local output
    output=$(echo "$result" | jq -r '.checks[0].output_preview')

    if [[ "$output" == *"success"* ]]; then
        pass "qg_run_checks handles && in commands"
    else
        fail "qg_run_checks &&: output=$output"
    fi
    teardown_test_env
}

test_check_long_output_truncated() {
    ((TESTS_RUN++))
    setup_test_env

    # Generate long output (more than 1000 chars)
    local result
    result=$(run_single_check "yes | head -500" "" "false" 2>/dev/null)

    local output_len
    output_len=$(echo "$result" | jq -r '.output_preview | length')

    # Output should be truncated to ~1000 chars
    if [[ "$output_len" -le 1100 ]]; then
        pass "_qg_run_single_check truncates long output"
    else
        fail "_qg_run_single_check: output length $output_len exceeds limit"
    fi
    teardown_test_env
}

test_check_stderr_captured() {
    ((TESTS_RUN++))
    setup_test_env

    local result
    result=$(run_single_check "echo stderr_test >&2" "" "false" 2>/dev/null)

    local output
    output=$(echo "$result" | jq -r '.output_preview')

    if [[ "$output" == *"stderr_test"* ]]; then
        pass "_qg_run_single_check captures stderr"
    else
        fail "_qg_run_single_check stderr: output=$output"
    fi
    teardown_test_env
}

# ============================================================================
# Tests: yq Missing
# ============================================================================

test_get_checks_yq_missing() {
    ((TESTS_RUN++))

    # Skip if yq is available (we can't test missing yq scenario)
    if command -v yq &>/dev/null; then
        # Test by temporarily removing yq from PATH
        setup_test_env
        local old_path="$PATH"
        export PATH="/nonexistent"

        local checks exit_code=0
        checks=$(qg_get_checks "test-tool" 2>/dev/null) || exit_code=$?

        export PATH="$old_path"

        if [[ "$exit_code" -eq 3 && -z "$checks" ]]; then
            pass "qg_get_checks fails closed when yq is missing"
        else
            fail "qg_get_checks yq missing: exit=$exit_code, checks=$checks"
        fi
        teardown_test_env
    else
        # yq already missing, test directly
        setup_test_env
        local checks exit_code=0
        checks=$(qg_get_checks "test-tool" 2>/dev/null) || exit_code=$?

        if [[ "$exit_code" -eq 3 && -z "$checks" ]]; then
            pass "qg_get_checks fails closed when yq is missing"
        else
            fail "qg_get_checks yq missing: exit=$exit_code, checks=$checks"
        fi
        teardown_test_env
    fi
}

# ============================================================================
# Run All Tests
# ============================================================================

main() {
    echo "=== Quality Gates Module Tests ==="
    echo ""

    echo "qg_get_checks Tests:"
    test_get_checks_with_yq
    test_get_checks_required_inventory
    test_get_checks_empty_array
    test_get_checks_missing_section
    test_get_checks_unknown_tool
    test_get_checks_missing_file
    test_get_checks_multiple_checks

    echo ""
    echo "_qg_run_single_check Tests:"
    test_run_single_check_success
    test_run_single_check_failure
    test_run_single_check_output_captured
    test_run_single_check_duration
    test_run_single_check_backward_epoch
    test_run_single_check_dry_run
    test_run_single_check_work_dir
    test_run_single_check_json_structure
    test_run_single_check_requires_log_path
    test_run_single_check_nonzero_exit

    echo ""
    echo "qg_run_checks Tests:"
    test_run_checks_no_tool_name
    test_run_checks_help_flag
    test_run_checks_unknown_option
    test_run_checks_skip_checks
    test_run_checks_skip_unregistered_tool
    test_run_checks_skip_cannot_bypass_required
    test_run_checks_required_failure_is_not_skippable
    test_run_checks_dry_run
    test_run_checks_no_checks_configured
    test_run_checks_all_pass
    test_run_checks_isolates_control_stream_from_check_stdin
    test_run_checks_some_fail
    test_run_checks_all_fail
    test_run_checks_json_output_structure
    test_run_checks_work_dir
    test_run_checks_refuses_unavailable_work_dir
    test_run_checks_binds_dirty_source_bytes
    test_run_checks_binds_git_normalized_bytes
    test_source_snapshot_hashes_files_together
    test_run_checks_binds_initialized_submodule_bytes
    test_run_checks_duration_total
    test_run_checks_tool_name_in_output
    test_run_checks_continues_after_failure
    test_run_checks_checks_array_content
    test_run_checks_multiline_programs
    test_run_checks_multiline_failure
    test_run_checks_honors_program_errexit
    test_run_checks_isolates_exported_shell_options
    test_run_checks_rejects_nul_program
    test_run_checks_large_program_receipts
    test_run_checks_retains_distinct_receipts

    echo ""
    echo "Exit Code Tests:"
    test_exit_code_success
    test_exit_code_failure
    test_exit_code_invalid_args
    test_exit_code_skip_checks

    echo ""
    echo "Edge Case Tests:"
    test_check_with_special_chars
    test_check_with_pipe
    test_check_with_and
    test_check_long_output_truncated
    test_check_stderr_captured

    echo ""
    echo "yq Missing Tests:"
    test_get_checks_yq_missing

    echo ""
    echo "==========================================="
    echo "Tests run:    $TESTS_RUN"
    echo "Passed:       $TESTS_PASSED"
    echo "Skipped:      $TESTS_SKIPPED"
    echo "Failed:       $TESTS_FAILED"
    echo "==========================================="

    [[ $TESTS_FAILED -eq 0 ]] && exit 0 || exit 1
}

test_quality_lifecycle() {
    command -v python3 >/dev/null || return 77
    python3 -I - "${DSR_TEST_QUALITY_GATES:-$PROJECT_ROOT/src/quality_gates.sh}" "$PROJECT_ROOT" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

module, root = map(Path, sys.argv[1:])
work = Path(tempfile.mkdtemp(prefix='dsr-quality-lifecycle-'))
print('Quality lifecycle evidence: ' + str(work), flush=True)
checks, failures = 0, []


def check(label, condition):
    global checks
    checks += 1
    print(('PASS ' if condition else 'FAIL ') + label, flush=True)
    if not condition:
        failures.append(label)


driver = work / 'driver.bash'
driver.write_text('''#!/usr/bin/env bash
set -uo pipefail
source "$1" || exit $?
action="$2"
case "$action" in
    single)
        program=$(cat "$4"; printf '.')
        _qg_run_single_check "${program%.}" "$3" false "$5"
        ;;
    aggregate) qg_run_checks example --work-dir "$3" ;;
    inventory-drift)
        # Keep the actual YAML reader. Change only the operator-owned registry
        # after it emits the old inventory, before command dispatch.
        yq() {
            command yq "$@" || return $?
            case "$*" in
                *'as $tool'*) printf '%s\\n' '{"tools":{"example":{"checks":["false"]}}}' > "$DSR_REPOS_FILE" ;;
            esac
        }
        qg_run_checks example --work-dir "$3"
        ;;
    planned) qg_run_checks example --work-dir "$3" --dry-run ;;
    invalid) qg_run_checks example --work-dir "$3" ;;
    *) exit 4 ;;
esac
''')
worker = work / 'worker.py'
worker.write_text('''import json, os, signal, subprocess, sys, time
from pathlib import Path
case = Path(os.environ['DSR_QUALITY_TEST_CASE'])
mode = sys.argv[1]
if mode in ('resistant', 'leave-child'):
    child = subprocess.Popen([sys.executable, '-c',
        'import signal,time; from pathlib import Path; '
        'signal.signal(signal.SIGTERM,signal.SIG_IGN); '
        'time.sleep(.7); print("late child output",flush=True); '
        'Path(' + repr(str(case / 'late-write')) + ').write_text("late"); time.sleep(120)'])
    (case / 'pids.json').write_text(json.dumps([os.getpid(), child.pid]))
    if mode == 'leave-child':
        print('leader complete', flush=True)
        raise SystemExit(0)
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
else:
    (case / 'pids.json').write_text(json.dumps([os.getpid()]))
print('check started', flush=True)
time.sleep(120)
''')


def alive(pid):
    result = subprocess.run(['ps', '-o', 'stat=', '-p', str(pid)],
                            capture_output=True, text=True, timeout=3)
    return bool(result.stdout.strip()) and not result.stdout.strip().startswith('Z')


def run(label, program, action='single', bound='1', outer=12, cli=False):
    case = work / label
    case.mkdir()
    source = case / 'source'
    source.mkdir()
    command_file = case / 'program.bash'
    command_file.write_text(program)
    config = case / 'repos.yaml'
    config.write_text(json.dumps({'tools': {'example': {'checks': [program, 'printf next-check']}}}))
    environment = dict(os.environ, DSR_QUALITY_TIMEOUT=bound, DSR_QUALITY_TEST_CASE=str(case),
                       DSR_QUALITY_LOG_DIR=str(case / 'logs'), DSR_CONFIG_DIR=str(case / 'config'),
                       DSR_REPOS_FILE=str(config), NO_COLOR='1')
    argv = ['bash', str(driver), str(module), action, str(source),
            str(command_file), str(case / 'check.log')]
    if cli:
        argv = ['bash', str(root / 'dsr'), '--json', 'quality', 'example',
                '--work-dir', str(source), '--check-timeout', bound]
        environment['DSR_QUALITY_TIMEOUT'] = '3600'
    started = time.monotonic()
    process = subprocess.Popen(argv, env=environment, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, text=True, start_new_session=True)
    outer_expired = False
    try:
        stdout, stderr = process.communicate(timeout=outer)
    except subprocess.TimeoutExpired:
        outer_expired = True
        os.killpg(process.pid, signal.SIGKILL)
        stdout, stderr = process.communicate(timeout=3)
    elapsed = time.monotonic() - started
    (case / 'stdout').write_text(stdout)
    (case / 'stderr').write_text(stderr)
    (case / 'status.json').write_text(json.dumps({'exit_code': process.returncode,
        'outer_expired': outer_expired, 'elapsed_seconds': elapsed, 'argv': argv}))
    try:
        receipt = json.loads(stdout)
    except (ValueError, TypeError):
        receipt = {}
    pids = json.loads((case / 'pids.json').read_text()) if (case / 'pids.json').exists() else []
    live = [pid for pid in pids if alive(pid)]
    return case, receipt, process, outer_expired, live


def retire(process):
    # Each fixture owns a new session; retain all evidence, terminate only its
    # live processes. On the fixed path the command group was already drained.
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass


for label, mode in [('deadline', 'ordinary'), ('resistant', 'resistant')]:
    case, receipt, process, expired, live = run(label, f'python3 "{worker}" {mode}')
    check(label + ' finishes within the independent 12-second guard', not expired)
    check(label + ' retains a failed check and actual deadline exit',
          process.returncode == 0 and receipt.get('passed') is False and
          receipt.get('exit_code') in (124, 137) and receipt.get('timeout_seconds') == 1)
    check(label + ' drains the command and its resistant descendants', not expired and
          bool((case / 'pids.json').exists()) and not live)
    log = case / 'check.log'
    check(label + ' hashes the complete final log', log.exists() and
          receipt.get('log_sha256') == hashlib.sha256(log.read_bytes()).hexdigest() and
          b'# exit_code: ' in log.read_bytes())
    retire(process)

case, receipt, process, expired, live = run('leader-exit', f'python3 "{worker}" leave-child')
before = (case / 'check.log').read_bytes()
time.sleep(.9)
check('successful leader cannot retain a background check writer', not expired and not live)
check('returned log hash stays stable after descendant cleanup',
      before == (case / 'check.log').read_bytes() and not (case / 'late-write').exists() and
      receipt.get('log_sha256') == hashlib.sha256(before).hexdigest())
retire(process)

case, receipt, process, expired, live = run('healthy', 'printf "healthy stdout\\n"; printf "healthy stderr\\n" >&2')
check('healthy check retains success and full output under the same deadline',
      not expired and process.returncode == 0 and receipt.get('passed') is True and
      receipt.get('exit_code') == 0 and b'healthy stdout\nhealthy stderr\n' in (case / 'check.log').read_bytes())
retire(process)

case, receipt, process, expired, live = run('aggregate', f'python3 "{worker}" ordinary', action='aggregate')
check('timed-out gate cannot pass an aggregate while later checks still run',
      not expired and process.returncode == 1 and receipt.get('status') == 'failed' and
      receipt.get('total') == 2 and receipt.get('passed') == 1 and receipt.get('failed') == 1)
check('aggregate binds the selected per-check deadline', receipt.get('timeout_seconds') == 1 and
      len(receipt.get('checks', [])) == 2 and all(r.get('timeout_seconds') == 1 for r in receipt['checks']))
if receipt.get('run_dir'):
    verified = subprocess.run(['bash', str(root / 'scripts/verify_quality_receipt.sh'),
                               str(Path(receipt['run_dir']) / 'receipt.json')],
                              capture_output=True, text=True, timeout=5)
    (case / 'verification.log').write_text(verified.stdout + verified.stderr)
    check('timed-out aggregate retains independently verifiable evidence', verified.returncode == 0)
else:
    check('timed-out aggregate retains independently verifiable evidence', False)
retire(process)

for bound in ('0', '-1', '1.5', '86401', 'invalid'):
    case, receipt, process, expired, live = run('invalid-' + bound, 'printf should-not-run', action='invalid', bound=bound)
    check('invalid deadline ' + bound + ' refuses before state or execution',
          not expired and process.returncode == 4 and not (case / 'logs').exists())
    retire(process)

case, receipt, process, expired, live = run('planned', f'python3 "{worker}" ordinary', action='planned')
check('dry run records the deadline without executing a check',
      not expired and process.returncode == 2 and receipt.get('status') == 'planned' and
      receipt.get('timeout_seconds') == 1 and not (case / 'pids.json').exists())
retire(process)

case, receipt, process, expired, live = run('registry-drift',
    '''printf '%s\\n' '{"tools":{"example":{"checks":["false"]}}}' > "$DSR_REPOS_FILE"''', action='aggregate')
check('changed external registry invalidates otherwise successful checks',
      not expired and process.returncode == 1 and receipt.get('status') == 'invalidated-config' and
      receipt.get('passed') == 2 and receipt.get('failed') == 0)
check('registry receipt retains the original and final configuration hashes',
      len(receipt.get('config_sha256', '')) == 64 and
      receipt.get('config_sha256') != receipt.get('config_sha256_after') and
      receipt.get('config_sha256_after') == hashlib.sha256((case / 'repos.yaml').read_bytes()).hexdigest())
verified = None
if receipt.get('run_dir'):
    verified = subprocess.run(['bash', str(root / 'scripts/verify_quality_receipt.sh'),
                               str(Path(receipt['run_dir']) / 'receipt.json')],
                              capture_output=True, text=True, timeout=5)
    (case / 'verification.log').write_text(verified.stdout + verified.stderr)
check('configuration invalidation preserves independently verifiable original policy',
      receipt.get('status') == 'invalidated-config' and verified is not None and verified.returncode == 0 and
      Path(receipt.get('config_snapshot_path', '/nonexistent')).is_file() and
      hashlib.sha256(Path(receipt['config_snapshot_path']).read_bytes()).hexdigest() == receipt.get('config_sha256'))
retire(process)

case, receipt, process, expired, live = run('inventory-drift',
    'printf dispatched > "$DSR_QUALITY_TEST_CASE/dispatched"', action='inventory-drift')
check('registry drift while loading checks refuses before dispatch or state',
      not expired and process.returncode == 4 and not (case / 'logs').exists() and not (case / 'dispatched').exists())
retire(process)

# CLI integration is tested only against the complete candidate, not a baseline
# module loaded into a different CLI. The baseline comparisons above use the
# exact same driver, bounds and assertions as the candidate.
if module.resolve() == (root / 'src/quality_gates.sh').resolve():
    case, envelope, process, expired, live = run('public-cli', f'python3 "{worker}" ordinary', cli=True)
    details = envelope.get('details', {})
    check('public quality command applies --check-timeout and reports failure',
          not expired and process.returncode == 1 and envelope.get('status') == 'failure' and
          details.get('timeout_seconds') == 1 and details.get('failed') == 1 and details.get('passed') == 1)
    retire(process)

print(f'Quality lifecycle: {checks - len(failures)}/{checks} passed', flush=True)
raise SystemExit(bool(failures))
PY
}

test_quality_interruption() {
    command -v python3 >/dev/null || return 77
    python3 -I - "${DSR_TEST_QUALITY_GATES:-$PROJECT_ROOT/src/quality_gates.sh}" "$PROJECT_ROOT" <<'PY'
import copy
import hashlib
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile

module, root = map(Path, sys.argv[1:])
work = Path(tempfile.mkdtemp(prefix='dsr-quality-interruption-'))
print('Quality interruption evidence: ' + str(work), flush=True)
checks, failures = 0, []
portable = work / 'without-timeout'
portable.mkdir()
# Preserve the actual host tools and remove only the optional timer providers.
for directory in os.get_exec_path():
    source = Path(directory or '.').absolute()
    if not source.is_dir():
        continue
    for executable in source.iterdir():
        target = portable / executable.name
        if executable.name not in ('timeout', 'gtimeout') and not target.exists() and \
                executable.is_file() and os.access(executable, os.X_OK):
            target.symlink_to(executable)


def check(label, condition):
    global checks
    checks += 1
    print(('PASS ' if condition else 'FAIL ') + label, flush=True)
    if not condition:
        failures.append(label)


driver = work / 'driver.bash'
driver.write_text('''#!/usr/bin/env bash
set -uo pipefail
source "$1" || exit $?
if [[ "$2" == completion-failure ]]; then
    # Keep real supervision and real signalled checks; fail only the private
    # launcher completion channel, independently of command stdout/stderr.
    run_with_timeout() {
        if [[ -f "$DSR_QUALITY_TEST_CASE/first" ]]; then
            _dsr_run_with_timeout "$@" 3>&-
        else
            _dsr_run_with_timeout "$@"
        fi
    }
fi
if [[ "$2" == encoding-failure ]]; then
    jq() {
        case "$*" in *'--argjson interrupted true'*) return 7 ;; esac
        command jq "$@"
    }
fi
qg_run_checks example --work-dir "$3"
''')


def verify(case, receipt, name='receipt', extra_document=None):
    path = case / (name + '.json')
    contents = json.dumps(receipt)
    if extra_document is not None:
        contents += '\n' + json.dumps(extra_document)
    path.write_text(contents)
    result = subprocess.run(['bash', str(root / 'scripts/verify_quality_receipt.sh'), str(path)],
                            capture_output=True, text=True, timeout=5)
    (case / (name + '-verification.log')).write_text(result.stdout + result.stderr)
    return result.returncode


def run(label, program, engine='default', bound='10', cli=False):
    case = work / label
    case.mkdir()
    source = case / 'source'
    source.mkdir()
    programs = ['printf first > "$DSR_QUALITY_TEST_CASE/first"', program,
                'printf later > "$DSR_QUALITY_TEST_CASE/later"']
    config = case / 'repos.yaml'
    config.write_text(json.dumps({'tools': {'example': {'checks': programs}}}))
    env = dict(os.environ, DSR_QUALITY_TIMEOUT=bound, DSR_QUALITY_TEST_CASE=str(case),
               DSR_QUALITY_LOG_DIR=str(case / 'logs'), DSR_CONFIG_DIR=str(case / 'config'),
               DSR_REPOS_FILE=str(config), NO_COLOR='1')
    if engine == 'portable':
        env['PATH'] = str(portable)
    argv = ['bash', str(driver), str(module), engine, str(source)]
    if cli:
        argv = ['bash', str(root / 'dsr'), '--json', 'quality', 'example',
                '--work-dir', str(source), '--check-timeout', bound]
    process = subprocess.Popen(argv, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                               text=True, start_new_session=True)
    expired = False
    try:
        stdout, stderr = process.communicate(timeout=12)
    except subprocess.TimeoutExpired:
        expired = True
        os.killpg(process.pid, signal.SIGKILL)
        stdout, stderr = process.communicate(timeout=3)
    (case / 'stdout').write_text(stdout)
    (case / 'stderr').write_text(stderr)
    (case / 'status.json').write_text(json.dumps({'exit_code': process.returncode,
        'outer_expired': expired, 'argv': argv}))
    try:
        result = json.loads(stdout)
    except ValueError:
        result = {}
    receipt = result.get('details', {}) if cli else result
    return case, receipt, result, process.returncode, expired, programs


for engine, sig, raw in [('default', 'TERM', 143), ('default', 'KILL', 137),
                         ('default', 'INT', 130), ('portable', 'TERM', 143),
                         ('portable', 'KILL', 137)]:
    label = engine + '-' + sig
    case, receipt, _, rc, expired, programs = run(label, 'kill -' + sig + ' "$$"', engine)
    inventory = receipt.get('checks', [])
    check(label + ' returns terminal interruption within the unchanged 12-second bound',
          not expired and rc == 5 and receipt.get('status') == 'interrupted')
    check(label + ' stops later hooks and preserves the complete ordered inventory',
          (case / 'first').exists() and not (case / 'later').exists() and
          [r.get('command') for r in inventory] == programs and
          [r.get('status') for r in inventory] == ['passed', 'interrupted', 'not_run'])
    check(label + ' retains the real signal code without fabricating a later execution',
          len(inventory) == 3 and inventory[1].get('exit_code') == raw and
          inventory[1].get('executed') is True and inventory[2].get('executed') is False and
          inventory[2].get('exit_code') is None and inventory[2].get('log_path') is None and
          inventory[2].get('log_sha256') is None and
          not list((case / 'logs').rglob('check-3.log')))
    check(label + ' counts executed and unexecuted checks accurately',
          all(receipt.get(k) == v for k, v in dict(total=3, observed=3, executed=2,
              passed=1, failed=0, planned=0, interrupted=1, not_run=1).items()))
    log = Path(inventory[1]['log_path']) if len(inventory) == 3 and inventory[1].get('log_path') else None
    check(label + ' final signal log and aggregate verify independently',
          log is not None and log.is_file() and
          inventory[1].get('log_sha256') == hashlib.sha256(log.read_bytes()).hexdigest() and
          ('# exit_code: ' + str(raw)).encode() in log.read_bytes() and verify(case, receipt) == 0)
    if engine == 'default' and sig == 'TERM' and len(inventory) == 3:
        for mutation in ('reordered', 'claimed-log', 'claimed-pass'):
            tampered = copy.deepcopy(receipt)
            if mutation == 'reordered':
                tampered['checks'][1], tampered['checks'][2] = tampered['checks'][2], tampered['checks'][1]
            elif mutation == 'claimed-log':
                tampered['checks'][2]['log_path'] = inventory[0].get('log_path')
            else:
                tampered['status'] = 'passed'
            check('verifier rejects ' + mutation + ' interruption evidence', verify(case, tampered, mutation) != 0)
        marker = case / 'arithmetic-was-evaluated'
        invalid_counts = [('interrupted', 'a[$(printf owned > ' + str(marker) + ')]'),
                          ('not_run', None), ('not_run', False), ('total', 1.5),
                          ('passed', -1), ('planned', 2147483648)]
        refused = []
        for index, (field, value) in enumerate(invalid_counts):
            tampered = copy.deepcopy(receipt)
            tampered[field] = value
            refused.append(verify(case, tampered, 'invalid-count-' + str(index)) == 4)
        check('verifier refuses malformed counts before Bash arithmetic or command substitution',
              all(refused) and not marker.exists())
        tampered = copy.deepcopy(receipt)
        tampered['interrupted'] = invalid_counts[0][1]
        check('a trailing valid document cannot hide a malformed count in an earlier document',
              verify(case, tampered, 'multiple-documents', receipt) == 4 and not marker.exists())

for raw in (1, 5, 124, 125, 128):
    label = 'ordinary-exit-' + str(raw)
    case, receipt, _, rc, expired, _ = run(label, 'exit ' + str(raw))
    check(label + ' remains an ordinary failure and later hooks run',
          not expired and rc == 1 and receipt.get('status') == 'failed' and
          receipt.get('passed') == 2 and receipt.get('failed') == 1 and (case / 'later').exists())
    if raw == 1:
        legacy = copy.deepcopy(receipt)
        legacy.pop('interrupted', None)
        legacy.pop('not_run', None)
        check('verifier still accepts legacy receipts without the new optional counts',
              verify(case, legacy, 'legacy') == 0)

for engine in ('default', 'portable'):
    case, receipt, _, rc, expired, _ = run(engine + '-deadline', 'sleep 120', engine, bound='1')
    inventory = receipt.get('checks', [])
    check(engine + ' real supervisor deadline still fails and executes the later hook',
          not expired and rc == 1 and receipt.get('status') == 'failed' and
          len(inventory) == 3 and inventory[1].get('exit_code') in (124, 137) and
          receipt.get('passed') == 2 and receipt.get('failed') == 1 and (case / 'later').exists() and
          verify(case, receipt) == 0)

case, receipt, _, rc, expired, _ = run('registry-drift',
    '''printf '%s\\n' '{"tools":{"example":{"checks":["false"]}}}' > "$DSR_REPOS_FILE"; kill -TERM "$$"''')
check('registry drift cannot erase a terminal interruption or start later checks',
      not expired and rc == 5 and receipt.get('status') == 'interrupted' and
      receipt.get('config_sha256') != receipt.get('config_sha256_after') and
      not (case / 'later').exists() and verify(case, receipt) == 0)

case, receipt, _, rc, expired, _ = run('encoding-failure', 'kill -TERM "$$"', 'encoding-failure')
check('receipt encoding failure preserves exit 5 and never starts the later hook',
      not expired and rc == 5 and not (case / 'later').exists() and receipt == {})

for sig in ('TERM', 'KILL'):
    case, receipt, _, rc, expired, _ = run('completion-failure-' + sig,
        'kill -' + sig + ' "$$"', 'completion-failure')
    check('completion channel failure after ' + sig + ' preserves exit 5 without invented evidence',
          not expired and rc == 5 and not (case / 'later').exists() and receipt == {})

if module.resolve() == (root / 'src/quality_gates.sh').resolve():
    case, receipt, envelope, rc, expired, _ = run('public-cli', 'kill -TERM "$$"', cli=True)
    check('public quality command retains exit 5 and an interrupted envelope',
          not expired and rc == 5 and envelope.get('status') == 'interrupted' and
          envelope.get('exit_code') == 5 and receipt.get('status') == 'interrupted' and
          not (case / 'later').exists())

print(f'Quality interruption: {checks - len(failures)}/{checks} passed', flush=True)
raise SystemExit(bool(failures))
PY
}

if [[ "${1:-}" == --interruption-only ]]; then
    test_quality_interruption
    exit $?
fi

if [[ "${1:-}" == --lifecycle-only ]]; then
    test_quality_lifecycle
    exit $?
fi

main "$@"
