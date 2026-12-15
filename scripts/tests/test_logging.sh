#!/usr/bin/env bash
# test_logging.sh - Tests for src/logging.sh
#
# Run: ./scripts/tests/test_logging.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

# Test counters
TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0

# Colors
RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
NC=$'\033[0m'

pass() { ((TESTS_PASSED++)); echo "${GREEN}PASS${NC}: $1"; }
fail() { ((TESTS_FAILED++)); echo "${RED}FAIL${NC}: $1"; }

# Setup test environment
TEMP_DIR=$(mktemp -d)
export DSR_STATE_DIR="$TEMP_DIR/state"
export DSR_LOG_FILE="$TEMP_DIR/test.log"
export DSR_RUN_ID="test-run-12345"
export DSR_LOG_LEVEL="debug"

# Source the logging module
source "$PROJECT_ROOT/src/logging.sh"

# Test: log_init creates directories
test_log_init() {
    ((TESTS_RUN++))
    log_init
    if [[ -d "$DSR_STATE_DIR/logs" ]]; then
        pass "log_init creates log directory"
    else
        fail "log_init should create log directory"
    fi
}

# Test: log_info writes to file
test_log_info_writes_file() {
    ((TESTS_RUN++))
    : > "$DSR_LOG_FILE"  # Clear log file
    log_info "Test message" 2>/dev/null
    if grep -q '"Test message"' "$DSR_LOG_FILE"; then
        pass "log_info writes to file"
    else
        fail "log_info should write to file"
    fi
}

# Test: log_error writes to file
test_log_error_writes_file() {
    ((TESTS_RUN++))
    : > "$DSR_LOG_FILE"
    log_error "Error message" 2>/dev/null
    if grep -q '"level":"error"' "$DSR_LOG_FILE"; then
        pass "log_error sets level to error"
    else
        fail "log_error should set level to error"
    fi
}

# Test: log contains run_id
test_log_contains_run_id() {
    ((TESTS_RUN++))
    : > "$DSR_LOG_FILE"
    log_info "Check run_id" 2>/dev/null
    if grep -q '"run_id":"test-run-12345"' "$DSR_LOG_FILE"; then
        pass "log contains run_id"
    else
        fail "log should contain run_id"
    fi
}

# Test: log contains timestamp
test_log_contains_timestamp() {
    ((TESTS_RUN++))
    : > "$DSR_LOG_FILE"
    log_info "Check timestamp" 2>/dev/null
    if grep -qE '"ts":"[0-9]{4}-[0-9]{2}-[0-9]{2}T' "$DSR_LOG_FILE"; then
        pass "log contains ISO8601 timestamp"
    else
        fail "log should contain ISO8601 timestamp"
    fi
}

# Test: extra JSON fields
test_log_extra_fields() {
    ((TESTS_RUN++))
    : > "$DSR_LOG_FILE"
    log_info "With extra" '"custom_key":"custom_value"' 2>/dev/null
    if grep -q '"custom_key":"custom_value"' "$DSR_LOG_FILE"; then
        pass "log accepts extra JSON fields"
    else
        fail "log should accept extra JSON fields"
    fi
}

# Test: log_set_command sets context
test_log_set_command() {
    ((TESTS_RUN++))
    : > "$DSR_LOG_FILE"
    log_set_command "build"
    log_info "Command context" 2>/dev/null
    if grep -q '"cmd":"build"' "$DSR_LOG_FILE"; then
        pass "log_set_command sets cmd field"
    else
        fail "log_set_command should set cmd field"
    fi
}

# Test: log_set_tool sets context
test_log_set_tool() {
    ((TESTS_RUN++))
    : > "$DSR_LOG_FILE"
    log_set_tool "ntm"
    log_info "Tool context" 2>/dev/null
    if grep -q '"tool":"ntm"' "$DSR_LOG_FILE"; then
        pass "log_set_tool sets tool field"
    else
        fail "log_set_tool should set tool field"
    fi
}

# Test: quiet mode suppresses info
test_quiet_mode() {
    ((TESTS_RUN++))
    : > "$DSR_LOG_FILE"
    LOG_LEVEL="error"
    log_info "Should not appear" 2>/dev/null
    # shellcheck disable=SC2034  # LOG_LEVEL is used by sourced logging.sh
    LOG_LEVEL="debug"  # Reset
    if ! grep -q "Should not appear" "$DSR_LOG_FILE"; then
        pass "quiet mode suppresses info"
    else
        fail "quiet mode should suppress info"
    fi
}

# Test: JSON escaping
test_json_escape() {
    ((TESTS_RUN++))
    : > "$DSR_LOG_FILE"
    log_info 'Message with "quotes" and \backslash' 2>/dev/null
    if jq . "$DSR_LOG_FILE" >/dev/null 2>&1; then
        pass "log output is valid JSON"
    else
        fail "log output should be valid JSON"
    fi
}

# Test: log_get_run_id returns correct value
test_log_get_run_id() {
    ((TESTS_RUN++))
    local run_id
    run_id=$(log_get_run_id)
    if [[ "$run_id" == "test-run-12345" ]]; then
        pass "log_get_run_id returns correct value"
    else
        fail "log_get_run_id should return test-run-12345, got: $run_id"
    fi
}

# Test: log_timed captures duration
test_log_timed() {
    ((TESTS_RUN++))
    : > "$DSR_LOG_FILE"
    log_timed sleep 0.1 2>/dev/null
    if grep -qE '"duration_ms":[0-9]+' "$DSR_LOG_FILE"; then
        pass "log_timed captures duration_ms"
    else
        fail "log_timed should capture duration_ms"
    fi
}

# Epoch corrections must not change elapsed time or the command's exit code.
test_log_timed_backward_epoch() {
    ((TESTS_RUN++))
    local evidence status=0
    evidence=$(mktemp -d "$TEMP_DIR/backward-clock.XXXXXXXX") || return 1
    (
        export DSR_LOG_FILE="$evidence/log.jsonl"
        LOG_FILE="$DSR_LOG_FILE"
        _get_ms_timestamp() {
            if [[ -f "$evidence/epoch-called" ]]; then
                printf '9000\n'
            else
                touch "$evidence/epoch-called"
                printf '10000\n'
            fi
        }
        log_timed bash -c 'sleep 0.1; exit 7' 2>/dev/null || status=$?
        [[ "$status" == 7 ]] || exit 1
        jq -es '[.[] | select(.msg == "Failed: bash")][-1] |
            .exit_code == 7 and (.duration_ms | type == "number") and
            .duration_ms >= 80' "$DSR_LOG_FILE" >/dev/null
    )
    if [[ $? == 0 ]]; then
        pass "log_timed survives backward epoch and preserves failure exit"
    else
        fail "log_timed backward epoch or command exit regression"
    fi
}


# ============================================================================
# XDG Layout Tests (bd-1jt.5.10 criteria)
# ============================================================================

# Test: log_init creates date-based directory
test_log_init_creates_date_dir() {
    ((TESTS_RUN++))
    # Reset log file to force date-based init
    unset DSR_LOG_FILE
    LOG_FILE=""
    local expected_date
    expected_date=$(date +%Y-%m-%d)
    log_init
    if [[ -d "$DSR_STATE_DIR/logs/$expected_date" ]]; then
        pass "log_init creates date-based directory"
    else
        fail "log_init should create $DSR_STATE_DIR/logs/$expected_date"
    fi
}

# Test: log_init creates builds subdirectory
test_log_init_creates_builds_dir() {
    ((TESTS_RUN++))
    unset DSR_LOG_FILE
    LOG_FILE=""
    local expected_date
    expected_date=$(date +%Y-%m-%d)
    log_init
    if [[ -d "$DSR_STATE_DIR/logs/$expected_date/builds" ]]; then
        pass "log_init creates builds subdirectory"
    else
        fail "log_init should create builds subdirectory"
    fi
}

# Test: log_init creates latest symlink
test_log_init_creates_latest_symlink() {
    ((TESTS_RUN++))
    unset DSR_LOG_FILE
    LOG_FILE=""
    local expected_date
    expected_date=$(date +%Y-%m-%d)
    log_init
    if [[ -L "$DSR_STATE_DIR/logs/latest" ]]; then
        local target
        target=$(readlink "$DSR_STATE_DIR/logs/latest")
        if [[ "$target" == "$expected_date" ]]; then
            pass "log_init creates latest symlink"
        else
            fail "latest symlink should point to $expected_date, got $target"
        fi
    else
        fail "log_init should create logs/latest symlink"
    fi
}

# Test: log file is created under date directory
test_log_file_under_date_dir() {
    ((TESTS_RUN++))
    unset DSR_LOG_FILE
    LOG_FILE=""
    local expected_date
    expected_date=$(date +%Y-%m-%d)
    log_init
    if [[ "$LOG_FILE" == "$DSR_STATE_DIR/logs/$expected_date/run.log" ]]; then
        pass "log file is under date directory"
    else
        fail "LOG_FILE should be under date dir, got: $LOG_FILE"
    fi
}

test_exported_log_helpers_safe_under_set_u_child_shell() {
    ((TESTS_RUN++))
    local child_out="" child_rc=0
    child_out=$(LOG_LEVEL=info bash -u -c 'log_debug "suppressed"; log_info "child-info-ok"' 2>&1) || child_rc=$?
    if [[ "$child_rc" -eq 0 && "$child_out" == *"[INFO] child-info-ok"* && "$child_out" != *"suppressed"* ]]; then
        pass "exported log helpers work safely in child set -u shells"
    else
        fail "exported log helpers failed in child set -u shell (rc=$child_rc, out=$child_out)"
    fi
}

# Cleanup
cleanup() {
    if [[ "${DSR_TEST_KEEP_TMP:-0}" == 1 ]]; then
        printf 'Retained test fixture: %s\n' "$TEMP_DIR" >&2
        return
    fi
    rm -rf "$TEMP_DIR"
}
trap cleanup EXIT

# Run all tests
echo "Running logging module tests..."
echo ""

test_log_init
test_log_info_writes_file
test_log_error_writes_file
test_log_contains_run_id
test_log_contains_timestamp
test_log_extra_fields
test_log_set_command
test_log_set_tool
test_quiet_mode
test_json_escape
test_log_get_run_id
test_log_timed
test_log_timed_backward_epoch
test_exported_log_helpers_safe_under_set_u_child_shell

echo ""
echo "XDG Layout Tests:"
test_log_init_creates_date_dir
test_log_init_creates_builds_dir
test_log_init_creates_latest_symlink
test_log_file_under_date_dir

echo ""
echo "=========================================="
echo "Tests run: $TESTS_RUN"
echo "Passed:    $TESTS_PASSED"
echo "Failed:    $TESTS_FAILED"
echo "=========================================="

[[ $TESTS_FAILED -eq 0 ]] && exit 0 || exit 1
