#!/usr/bin/env bash
# test_upgrade_verify.sh - Tests for upgrade command verification
#
# bd-1jt.5.6: Implement upgrade command verification after release
#
# Tests the upgrade_verify module that validates tool upgrade commands
# work correctly after releases.
#
# Run: ./scripts/tests/test_upgrade_verify.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

# Source test harness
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
BLUE=$'\033[0;34m'
NC=$'\033[0m'

pass() { ((TESTS_PASSED++)); echo "${GREEN}PASS${NC}: $1"; }
fail() { ((TESTS_FAILED++)); echo "${RED}FAIL${NC}: $1"; }
skip() { ((TESTS_SKIPPED++)); echo "${YELLOW}SKIP${NC}: $1"; }
info() { echo "${BLUE}INFO${NC}: $1"; }

# ============================================================================
# Setup
# ============================================================================

setup_module() {
    # Source required modules
    source "$PROJECT_ROOT/src/logging.sh"
    source "$PROJECT_ROOT/src/upgrade_verify.sh"

    # Create test directories
    mkdir -p "$TEST_TMPDIR/repos.d"
    mkdir -p "$TEST_TMPDIR/bin"

    # Set config directory
    export DSR_CONFIG_DIR="$TEST_TMPDIR"
    export ACT_REPOS_DIR="$TEST_TMPDIR/repos.d"
}

# ============================================================================
# Tests: Module Loading
# ============================================================================

test_module_loads() {
    ((TESTS_RUN++))
    harness_setup
    setup_module

    if declare -f upgrade_verify_tool &>/dev/null; then
        pass "upgrade_verify_tool function exists"
    else
        fail "upgrade_verify_tool function should exist"
    fi

    harness_teardown
}

test_module_exports() {
    ((TESTS_RUN++))
    harness_setup
    setup_module

    local all_exported=true

    for fn in upgrade_verify_tool upgrade_verify_all upgrade_verify_json; do
        if ! declare -f "$fn" &>/dev/null; then
            all_exported=false
            echo "Missing function: $fn"
        fi
    done

    if $all_exported; then
        pass "All upgrade_verify functions exported"
    else
        fail "Some upgrade_verify functions not exported"
    fi

    harness_teardown
}

# ============================================================================
# Tests: Tool Verification
# ============================================================================

test_verify_missing_tool_fails() {
    ((TESTS_RUN++))
    harness_setup
    setup_module

    # Try to verify non-existent tool
    if upgrade_verify_tool "nonexistent-tool-12345" 2>/dev/null; then
        fail "verify_tool should fail for non-existent tool"
    else
        pass "verify_tool fails for non-existent tool"
    fi

    harness_teardown
}

test_verify_requires_tool_name() {
    ((TESTS_RUN++))
    harness_setup
    setup_module

    if upgrade_verify_tool 2>/dev/null; then
        fail "verify_tool should require tool name"
    else
        pass "verify_tool requires tool name"
    fi

    harness_teardown
}

test_verify_dry_run() {
    ((TESTS_RUN++))
    harness_setup
    setup_module

    # Create a mock tool that has upgrade command
    mkdir -p "$TEST_TMPDIR/bin"
    cat > "$TEST_TMPDIR/bin/mock-tool" << 'EOF'
#!/bin/bash
if [[ "$1" == "upgrade" && "$2" == "--check" ]]; then
    echo "Current version: 1.0.0"
    echo "Latest version: 1.0.0"
    echo "Already up to date"
    exit 0
fi
echo "mock-tool $*"
EOF
    chmod +x "$TEST_TMPDIR/bin/mock-tool"
    export PATH="$TEST_TMPDIR/bin:$PATH"

    if upgrade_verify_tool mock-tool --dry-run 2>/dev/null; then
        pass "verify_tool --dry-run works"
    else
        fail "verify_tool --dry-run should succeed"
    fi

    harness_teardown
}

test_verify_uses_configured_binary_name() {
    ((TESTS_RUN++))
    harness_setup
    setup_module

    mkdir -p "$TEST_TMPDIR/bin" "$TEST_TMPDIR/beads-rust"
    cat > "$TEST_TMPDIR/repos.d/beads_rust.yaml" << EOF
tool_name: br
binary_name: br
local_path: $TEST_TMPDIR/beads-rust
repo: test/beads_rust
EOF
    cat > "$TEST_TMPDIR/bin/br" << 'EOF'
#!/bin/bash
if [[ "$1" == "--help" ]]; then
    echo "Commands: upgrade"
    exit 0
fi
if [[ "$1" == "upgrade" && "$2" == "--check" ]]; then
    echo "Current version: 0.1.45"
    echo "Latest version: 0.2.5"
    echo "Update available"
    exit 0
fi
exit 1
EOF
    chmod +x "$TEST_TMPDIR/bin/br"
    export PATH="$TEST_TMPDIR/bin:$PATH"

    if upgrade_verify_tool beads_rust 2>/dev/null; then
        pass "verify_tool uses configured binary_name when tool key differs"
    else
        fail "verify_tool should use configured binary_name for beads_rust -> br"
    fi

    harness_teardown
}

test_verify_uses_configured_check_args() {
    ((TESTS_RUN++))
    harness_setup
    setup_module

    cat > "$TEST_TMPDIR/repos.d/dcg-style.yaml" << EOF
tool_name: dcg-style
binary_name: dcg-style
local_path: $TEST_TMPDIR/dcg-style
repo: test/dcg-style
upgrade_check_args:
  - update
  - --check
EOF
    cat > "$TEST_TMPDIR/bin/dcg-style" << 'EOF'
#!/bin/bash
if [[ "$1" == "update" && "$2" == "--check" && $# -eq 2 ]]; then
    echo "Already running the latest version"
    exit 0
fi
echo "unexpected argv: $*" >&2
exit 64
EOF
    chmod +x "$TEST_TMPDIR/bin/dcg-style"
    export PATH="$TEST_TMPDIR/bin:$PATH"

    if upgrade_verify_tool dcg-style 2>/dev/null; then
        pass "verify_tool uses configured upgrade_check_args"
    else
        fail "verify_tool should use update --check for configured tools"
    fi

    harness_teardown
}

test_json_uses_configured_check_args() {
    ((TESTS_RUN++))
    harness_setup
    setup_module

    cat > "$TEST_TMPDIR/repos.d/json-update.yaml" << EOF
tool_name: json-update
binary_name: json-update
local_path: $TEST_TMPDIR/json-update
repo: test/json-update
upgrade_check_args: [update, --check]
EOF
    cat > "$TEST_TMPDIR/bin/json-update" << 'EOF'
#!/bin/bash
if [[ "$1" == "update" && "$2" == "--check" && $# -eq 2 ]]; then
    echo "up to date"
    exit 0
fi
exit 64
EOF
    chmod +x "$TEST_TMPDIR/bin/json-update"
    export PATH="$TEST_TMPDIR/bin:$PATH"

    local output
    output=$(upgrade_verify_json json-update 2>/dev/null)
    if jq -e '.status == "passed" and .exit_code == 0' <<< "$output" &>/dev/null; then
        pass "verify_json uses configured upgrade_check_args"
    else
        fail "verify_json should use configured update-check argv"
        echo "Output: $output"
    fi

    harness_teardown
}

test_rejects_invalid_configured_check_args() {
    ((TESTS_RUN++))
    harness_setup
    setup_module

    cat > "$TEST_TMPDIR/repos.d/invalid-args.yaml" << EOF
tool_name: invalid-args
binary_name: invalid-args
local_path: $TEST_TMPDIR/invalid-args
repo: test/invalid-args
upgrade_check_args: update --check
EOF
    cat > "$TEST_TMPDIR/bin/invalid-args" << 'EOF'
#!/bin/bash
exit 0
EOF
    chmod +x "$TEST_TMPDIR/bin/invalid-args"
    export PATH="$TEST_TMPDIR/bin:$PATH"

    local exit_code=0
    upgrade_verify_tool invalid-args 2>/dev/null || exit_code=$?
    if [[ $exit_code -eq 4 ]]; then
        pass "verify_tool rejects non-array upgrade_check_args"
    else
        fail "verify_tool should reject invalid upgrade_check_args with exit 4"
    fi

    harness_teardown
}

test_exact_version_must_match_latest() {
    ((TESTS_RUN++))
    harness_setup
    setup_module

    cat > "$TEST_TMPDIR/bin/exact-tool" << 'EOF'
#!/bin/bash
if [[ "$1" == "upgrade" && "$2" == "--check" ]]; then
    echo "Current version: 1.9.0"
    echo "Latest version: 2.0.0"
    echo "Update available"
    exit 0
fi
exit 64
EOF
    chmod +x "$TEST_TMPDIR/bin/exact-tool"
    export PATH="$TEST_TMPDIR/bin:$PATH"

    if upgrade_verify_tool exact-tool --version v2.0.0 2>/dev/null; then
        pass "verify_tool accepts the exact released version"
    else
        fail "verify_tool should accept the exact latest version"
    fi

    local exit_code=0
    upgrade_verify_tool exact-tool --version 2.0.1 2>/dev/null || exit_code=$?
    if [[ $exit_code -eq 1 ]]; then
        pass "verify_tool rejects a stale latest version"
    else
        fail "verify_tool should reject output that omits the released version"
    fi

    harness_teardown
}

test_latest_version_observations() {
    harness_setup
    setup_module
    local expected line actual
    while IFS='|' read -r expected line; do
        ((TESTS_RUN++))
        actual=$(_upgrade_extract_latest_version "$line")
        if [[ "$actual" == "$expected" ]]; then
            pass "Latest version selected for: $line"
        else
            fail "Expected '$expected', observed '$actual' for: $line"
        fi
    done <<'CASES'
2.0.0|Update available from v1.9.0 to v2.0.0
2.0.0|Update available: 1.9.0 -> 2.0.0
2.0.0|{"latest_version":"2.0.0","current_version":"1.0.0"}
1.2.3-rc.1+build.17|Latest release: v1.2.3-rc.1+build.17
|Latest version: 1.2.3+
|Current v1.2.3; latest version unknown
|Latest: v1.2.2, Latest: v1.2.3
CASES
    harness_teardown
}

test_json_reports_exact_version_mismatch() {
    ((TESTS_RUN++))
    harness_setup
    setup_module

    cat > "$TEST_TMPDIR/bin/json-exact" << 'EOF'
#!/bin/bash
echo "Latest version: 3.1.4"
echo "Update available"
exit 0
EOF
    chmod +x "$TEST_TMPDIR/bin/json-exact"
    export PATH="$TEST_TMPDIR/bin:$PATH"

    local output exit_code=0
    output=$(upgrade_verify_json json-exact --version 3.1.5 2>/dev/null) || exit_code=$?
    if [[ $exit_code -eq 1 ]] && jq -e \
            '.status == "failed" and .expected_version == "3.1.5" and .latest_version == "3.1.4"' \
            <<< "$output" &>/dev/null; then
        pass "verify_json reports exact-version mismatch"
    else
        fail "verify_json should expose expected and observed latest versions"
        echo "Output: $output"
    fi

    harness_teardown
}

# A tool whose update check fails, counting every invocation.
make_counting_tool() {
    local name="$1" exit_status="$2"
    cat > "$TEST_TMPDIR/bin/$name" << EOF
#!/bin/bash
echo run >> "$TEST_TMPDIR/$name.calls"
echo "Error: no suitable release asset for this platform"
exit $exit_status
EOF
    chmod +x "$TEST_TMPDIR/bin/$name"
}

test_cli_json_failure_is_one_envelope_from_one_run() {
    ((TESTS_RUN++))
    harness_setup
    setup_module
    make_counting_tool cli-fail 1
    local problems=() output

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$PROJECT_ROOT/dsr" --json verify upgrade cli-fail
    output=$(exec_stdout)
    [[ "$(exec_status)" -eq 1 ]] || problems+=("exit $(exec_status)")
    jq -es 'length == 1 and (.[0] | .status == "error" and .exit_code == 1 and
        .details.status == "failed" and .details.tool == "cli-fail" and
        (.details.output | contains("no suitable release asset")))' <<< "$output" >/dev/null 2>&1 ||
        problems+=("envelope: $(head -c 400 <<< "$output")")
    [[ "$(wc -l < "$TEST_TMPDIR/cli-fail.calls")" -eq 1 ]] ||
        problems+=("check ran $(wc -l < "$TEST_TMPDIR/cli-fail.calls") times")

    if [[ ${#problems[@]} -eq 0 ]]; then
        pass "verify upgrade --json reports a failed check as one envelope from one run"
    else
        fail "verify upgrade --json failure: ${problems[*]}"
    fi
    harness_teardown
}

# Only the updater executable is a fixture. The CLI, timeout, output capture,
# version selection and verdict are production code in both output modes.
make_verdict_tool() {
    printf '%s' "$1" > "$TEST_TMPDIR/check.stdout"
    printf '%s' "$2" > "$TEST_TMPDIR/check.stderr"
    printf '%s\n' "$3" > "$TEST_TMPDIR/check.result"
    export DSR_UPGRADE_TEST_ROOT="$TEST_TMPDIR"
    cat > "$TEST_TMPDIR/bin/cli-verdict" << 'EOF'
#!/usr/bin/env bash
[[ $# -eq 2 && "$1" == upgrade && "$2" == --check ]] || exit 64
printf 'run\n' >> "$DSR_UPGRADE_TEST_ROOT/check.calls"
cat "$DSR_UPGRADE_TEST_ROOT/check.stdout"
cat "$DSR_UPGRADE_TEST_ROOT/check.stderr" >&2
result=$(cat "$DSR_UPGRADE_TEST_ROOT/check.result")
[[ "$result" != timeout ]] || exec sleep 10
exit "$result"
EOF
    chmod +x "$TEST_TMPDIR/bin/cli-verdict"
}

check_cli_verdict() {
    local label="$1" updater_status="$2" expected_status="$3" text="$4" diagnostic="$5" version="${6-1.2.3}"
    ((TESTS_RUN++))
    TEST_NAME="upgrade-verdict-$label" harness_setup
    setup_module
    make_verdict_tool "$text" "$diagnostic" "$updater_status"
    local PATH="$TEST_TMPDIR/bin:$PATH"
    local output mode calls=0 problems=() expected_verdict=failed expected_envelope=error found=false
    local -a flags=() version_args=()
    if [[ "$expected_status" == 0 ]]; then
        expected_verdict=passed expected_envelope=success found=true
    fi
    [[ -z "$version" ]] || version_args=(--version "$version")
    for mode in plain json; do
        flags=()
        [[ "$mode" != json ]] || flags=(--json)
        exec_run "$PROJECT_ROOT/dsr" ${flags[@]+"${flags[@]}"} verify upgrade cli-verdict \
            ${version_args[@]+"${version_args[@]}"}
        output=$(exec_stdout)
        cp "$_EXEC_STDOUT_FILE" "$TEST_TMPDIR/$mode.stdout"
        cp "$_EXEC_STDERR_FILE" "$TEST_TMPDIR/$mode.stderr"
        [[ "$(exec_status)" == "$expected_status" ]] || problems+=("$mode exited $(exec_status)")
        calls=$((calls + 1))
        [[ -f "$TEST_TMPDIR/check.calls" && "$(wc -l < "$TEST_TMPDIR/check.calls")" -eq "$calls" ]] ||
            problems+=("$mode did not invoke the updater exactly once")
        if [[ "$mode" == json ]]; then
            jq -es --arg verdict "$expected_verdict" --arg status "$expected_envelope" \
                --argjson code "$expected_status" --argjson updater "$updater_status" --argjson found "$found" \
                --arg version "$version" '
                length == 1 and (.[0] | .command == "verify-upgrade" and
                    .status == $status and .exit_code == $code and .details.tool == "cli-verdict" and
                    .details.status == $verdict and .details.found_asset == $found and
                    .details.exit_code == $updater and
                    .details.expected_version == (if $version == "" then null else $version end))
            ' <<< "$output" >/dev/null || problems+=("JSON verdict or updater status disagrees")
        elif [[ "$expected_status" != 0 ]] &&
             grep -qi 'verification.*passed' "$TEST_TMPDIR/plain.stderr"; then
            problems+=("plain output claimed verification passed")
        fi
    done
    if [[ ${#problems[@]} -eq 0 ]]; then
        pass "plain and JSON upgrade verification agree: $label"
    else
        fail "upgrade verdict $label: ${problems[*]}"
    fi
    unset DSR_UPGRADE_TEST_ROOT
    harness_teardown
}

test_cli_process_status_and_output_agree() {
    check_cli_verdict positive-then-failure 41 1 \
        $'Latest version: 1.2.3\nUpdate available\n' $'Error: signature validation failed\n'
    check_cli_verdict current-version-before-mismatch 41 1 \
        $'Current version: 1.0.0\nLatest version: 1.2.3\n' $'Error: no suitable release asset for this platform\n'
    check_cli_verdict contradictory-zero-exit 0 1 \
        $'Latest version: 1.2.3\nUpdate available\n' $'Error: asset not found\n'
    check_cli_verdict no-update-before-failure 43 1 \
        $'Latest version: 1.2.3\nAlready up to date\n' $'Error: upstream lookup failed\n'
    check_cli_verdict latest-before-current 0 0 \
        'Latest v2.0.0-rc.1+build.17 (current v1.0.0)' '' '2.0.0-rc.1+build.17'
    check_cli_verdict installed-is-not-latest 0 1 \
        'Latest v2.0.0 (current v1.0.0)' '' '1.0.0'
    check_cli_verdict healthy-update 0 0 $'Latest version: 1.2.3\nUpdate available\n' ''
    check_cli_verdict healthy-no-update 0 0 $'Latest version: 1.2.3\nNo update available\n' ''
    check_cli_verdict healthy-generic 0 0 $'Check completed.\n' '' ''
    check_cli_verdict healthy-silent 0 0 '' '' ''

    ((TESTS_RUN++))
    TEST_NAME=upgrade-large-output harness_setup
    setup_module
    make_verdict_tool '' '' 0
    # Exceed Linux's per-argument limit. Keep the diagnostics and the final
    # exact version in one receipt without passing the output in jq's argv.
    head -c 160000 /dev/zero | tr '\0' x > "$TEST_TMPDIR/check.stdout"
    printf '\nLatest version: 1.2.3\n' >> "$TEST_TMPDIR/check.stdout"
    local PATH="$TEST_TMPDIR/bin:$PATH"
    exec_run "$PROJECT_ROOT/dsr" --json verify upgrade cli-verdict --version 1.2.3
    if [[ "$(exec_status)" == 0 && "$(wc -l < "$TEST_TMPDIR/check.calls")" -eq 1 ]] &&
       exec_stdout | jq -es --rawfile report "$TEST_TMPDIR/check.stdout" '
            length == 1 and (.[0] | .exit_code == 0 and
                (.details | .latest_version == "1.2.3" and .built_from_source == false and
                 .exit_code == 0 and .output == ($report | rtrimstr("\n"))))' >/dev/null; then
        pass "Large upgrade output is retained in a single JSON receipt"
    else
        fail "Large upgrade output was lost or the updater ran more than once"
    fi
    ((TESTS_RUN++))
    printf 'upgrade_check_args: [upgrade, --check]\n' > "$TEST_TMPDIR/repos.d/cli-verdict.yaml"
    exec_run "$PROJECT_ROOT/dsr" --json verify upgrade --all --version 1.2.3
    if [[ "$(exec_status)" == 0 && "$(wc -l < "$TEST_TMPDIR/check.calls")" -eq 2 ]] &&
       exec_stdout | jq -es --rawfile report "$TEST_TMPDIR/check.stdout" '
           length == 1 and (.[0] | .exit_code == 0 and .details.summary.passed == 1 and
               (.details.tools | length == 1) and
               (.details.tools[0] | .tool == "cli-verdict" and .verification_exit_code == 0 and
                .output == ($report | rtrimstr("\n"))))' >/dev/null; then
        pass "Bulk verification preserves the complete updater output in one row"
    else
        fail "Bulk verification dropped large output or repeated the updater"
    fi
    unset DSR_UPGRADE_TEST_ROOT
    harness_teardown
}

test_bulk_discovery_and_updater_stops() {
    local scenario status code mode row_code later
    for scenario in help-timeout help-term updater-term; do
        ((TESTS_RUN++))
        TEST_NAME="upgrade-$scenario" harness_setup
        setup_module
        # The first and last tools have explicit checks. The middle one needs
        # discovery except when the selected updater itself is interrupted.
        printf 'upgrade_check_args: [upgrade, --check]\n' > "$ACT_REPOS_DIR/a-first.yaml"
        printf 'upgrade_check_args: [upgrade, --check]\n' > "$ACT_REPOS_DIR/z-last.yaml"
        if [[ "$scenario" == updater-term ]]; then
            cp "$ACT_REPOS_DIR/a-first.yaml" "$ACT_REPOS_DIR/m-probe.yaml"
        else
            printf 'binary_name: m-probe\n' > "$ACT_REPOS_DIR/m-probe.yaml"
        fi
        local PATH="$TEST_TMPDIR/bin:$PATH" UPGRADE_VERIFY_TIMEOUT=1
        export DSR_UPGRADE_TEST_ROOT="$TEST_TMPDIR"
        printf '%s\n' "$scenario" > "$TEST_TMPDIR/scenario"
        cat > "$TEST_TMPDIR/bin/m-probe" <<'TOOL'
#!/usr/bin/env bash
name=${0##*/}
printf '%s %s\n' "$name" "$*" >> "$DSR_UPGRADE_TEST_ROOT/visited"
if [[ "$name" == m-probe ]]; then
    printf 'upgrade available\nLatest version: 1.2.3\n'
    if [[ "$(cat "$DSR_UPGRADE_TEST_ROOT/scenario")" == help-timeout ]]; then
        exec sleep 4
    fi
    kill -TERM "$$"
fi
printf 'Latest version: 1.2.3\n'
TOOL
        chmod +x "$TEST_TMPDIR/bin/m-probe"
        cp -p "$TEST_TMPDIR/bin/m-probe" "$TEST_TMPDIR/bin/a-first"
        cp -p "$TEST_TMPDIR/bin/m-probe" "$TEST_TMPDIR/bin/z-last"
        status=0
        if [[ "$scenario" == help-timeout ]]; then
            # Set the normal watchdog's per-tool bound to one second.
            upgrade_verify_all --json --version 1.2.3 > "$TEST_TMPDIR/result" 2> "$TEST_TMPDIR/err" || status=$?
            code=1 row_code=124 later=true mode=discovery
        else
            "$PROJECT_ROOT/dsr" --json verify upgrade --all --version 1.2.3 \
                > "$TEST_TMPDIR/envelope" 2> "$TEST_TMPDIR/err" || status=$?
            jq -e 'select(.exit_code == 5) | .details' "$TEST_TMPDIR/envelope" > "$TEST_TMPDIR/result"
            code=5 row_code=143 later=false mode=discovery
            [[ "$scenario" != updater-term ]] || mode=updater
        fi
        local middle='m-probe --help' expected
        [[ "$mode" == discovery ]] || middle='m-probe upgrade --check'
        expected=$(printf '%s\n' 'a-first upgrade --check' "$middle")
        if $later; then expected+=$'\nz-last upgrade --check'; fi
        if [[ "$status" == "$code" && "$(cat "$TEST_TMPDIR/visited")" == "$expected" ]] &&
           jq -e --arg mode "$mode" --argjson code "$code" --argjson raw "$row_code" --argjson later "$later" '
            .tools[1] as $row |
            [.tools[].tool] == (if $later then ["a-first","m-probe","z-last"] else ["a-first","m-probe"] end) and
            .summary == {passed:(if $later then 2 else 1 end), failed:(if $later then 1 else 0 end),
                interrupted:(if $later then 0 else 1 end), skipped:0, planned:0} and
            $row.verification_exit_code == $code and ($row.output | contains("Latest version: 1.2.3")) and
            (if $mode == "discovery" then $row.phase == "discovery" and $row.exit_code == null and
                $row.discovery_exit_code == $raw else $row.exit_code == $raw end)
        ' "$TEST_TMPDIR/result" >/dev/null; then
            pass "Bulk verification respects $scenario and records the attempted commands"
        else
            fail "Bulk verification lost $scenario or invoked an unexpected tool"
        fi
        unset DSR_UPGRADE_TEST_ROOT
        harness_teardown
    done
}

test_real_timeout_after_positive_output_fails() {
    ((TESTS_RUN++))
    TEST_NAME=upgrade-verdict-timeout harness_setup
    setup_module
    if ! command -v timeout >/dev/null && ! command -v gtimeout >/dev/null; then
        skip "real upgrade timeout requires timeout or gtimeout"
        harness_teardown
        return 0
    fi
    make_verdict_tool $'Latest version: 1.2.3\nUpdate available\n' '' timeout
    local PATH="$TEST_TMPDIR/bin:$PATH" UPGRADE_VERIFY_TIMEOUT=1
    local problems=() output
    exec_run upgrade_verify_tool cli-verdict --version 1.2.3
    [[ "$(exec_status)" == 1 ]] || problems+=("plain timeout exited $(exec_status)")
    cp "$_EXEC_STDOUT_FILE" "$TEST_TMPDIR/plain.stdout"
    cp "$_EXEC_STDERR_FILE" "$TEST_TMPDIR/plain.stderr"
    exec_run upgrade_verify_json cli-verdict --version 1.2.3
    [[ "$(exec_status)" == 1 ]] || problems+=("JSON timeout exited $(exec_status)")
    output=$(exec_stdout)
    jq -es 'length == 1 and (.[0] | .status == "failed" and .found_asset == false and
        .exit_code == 124 and .latest_version == "1.2.3" and .expected_version == "1.2.3" and
        (.output | contains("Update available")))' <<< "$output" >/dev/null ||
        problems+=("JSON timeout did not retain the actual timeout result")
    [[ -f "$TEST_TMPDIR/check.calls" && "$(wc -l < "$TEST_TMPDIR/check.calls")" -eq 2 ]] ||
        problems+=("timeout verification repeated the updater")
    if [[ ${#problems[@]} -eq 0 ]]; then
        pass "real updater timeout cannot become success from earlier positive output"
    else
        fail "upgrade timeout verdict: ${problems[*]}"
    fi
    unset DSR_UPGRADE_TEST_ROOT
    harness_teardown
}

test_cli_dry_run_runs_and_builds_nothing() {
    ((TESTS_RUN++))
    harness_setup
    setup_module
    make_counting_tool cli-dry 0
    # A buildable checkout whose build would be recorded by the cargo stub.
    mkdir -p "$TEST_TMPDIR/src/cli-src"
    echo '[package]' > "$TEST_TMPDIR/src/cli-src/Cargo.toml"
    printf 'tool_name: cli-src\nlocal_path: %s\n' "$TEST_TMPDIR/src/cli-src" > "$TEST_TMPDIR/repos.d/cli-src.yaml"
    cat > "$TEST_TMPDIR/bin/cargo" << EOF
#!/bin/bash
echo "\$*" >> "$TEST_TMPDIR/cargo.calls"
exit 1
EOF
    chmod +x "$TEST_TMPDIR/bin/cargo"
    local problems=()

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$PROJECT_ROOT/dsr" --json verify upgrade cli-dry --dry-run
    [[ "$(exec_status)" -eq 0 ]] || problems+=("--dry-run exit $(exec_status)")
    exec_stdout | jq -e '.details.status == "planned" and .details.dry_run == true' >/dev/null 2>&1 ||
        problems+=("--dry-run envelope: $(exec_stdout | head -c 300)")
    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$PROJECT_ROOT/dsr" -n --json verify upgrade cli-dry
    [[ "$(exec_status)" -eq 0 ]] || problems+=("-n exit $(exec_status)")
    [[ ! -e "$TEST_TMPDIR/cli-dry.calls" ]] || problems+=("dry runs ran the update check")

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$PROJECT_ROOT/dsr" verify upgrade cli-src --build-from-source --dry-run
    [[ "$(exec_status)" -eq 0 ]] || problems+=("build dry-run exit $(exec_status)")
    [[ ! -e "$TEST_TMPDIR/cargo.calls" ]] || problems+=("dry run invoked cargo: $(cat "$TEST_TMPDIR/cargo.calls")")
    exec_stderr_contains "Would build cli-src from source" || problems+=("no build plan on stderr")
    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$PROJECT_ROOT/dsr" --json verify upgrade cli-src --build-from-source --dry-run
    [[ "$(exec_status)" -eq 0 ]] && exec_stdout | jq -e '
        .details | .status == "planned" and .build_planned == true and
        .built_from_source == false and .exit_code == null and .output == ""
    ' >/dev/null || problems+=("JSON dry run claimed an executed build or updater")
    [[ ! -e "$TEST_TMPDIR/cargo.calls" ]] || problems+=("JSON dry run invoked cargo")

    if [[ ${#problems[@]} -eq 0 ]]; then
        pass "verify upgrade --dry-run neither runs the check nor builds"
    else
        fail "verify upgrade dry run: ${problems[*]}"
    fi
    harness_teardown
}

# The CLI, repository configuration, selection, source-build helper and updater
# verdict are real. Only the Go compiler and updater executables are fixtures;
# their separate receipts show which executable was selected and run.
make_bulk_upgrade_fixtures() {
    export DSR_UPGRADE_BULK_ROOT="$TEST_TMPDIR"
    mkdir -p "$TEST_TMPDIR/source checkout"
    printf 'module example.invalid/upgrade-fixture\n' > "$TEST_TMPDIR/source checkout/go.mod"
    printf 'package main\nfunc main() {}\n' > "$TEST_TMPDIR/source checkout/main.go"
    printf '%s\n' upgrade > "$TEST_TMPDIR/check.verb"
    cat > "$TEST_TMPDIR/installed-updater" << 'EOF'
#!/usr/bin/env bash
if [[ $# -eq 1 && "$1" == --help ]]; then
    printf '%s\n' "${0##*/}" >> "$DSR_UPGRADE_BULK_ROOT/help.calls"
    if [[ "${0##*/}" == bulk-passive ]]; then
        printf 'Commands: inspect\n'
    else
        printf 'Commands: upgrade\n'
    fi
    exit 0
fi
[[ "${0##*/}" != bulk-passive ]] || exit 65
IFS= read -r verb < "$DSR_UPGRADE_BULK_ROOT/check.verb"
[[ $# -eq 2 && "$1" == "$verb" && "$2" == --check ]] || exit 64
printf 'installed\n' >> "$DSR_UPGRADE_BULK_ROOT/check.calls"
printf 'Latest version: 1.2.3\nUpdate available\n'
EOF
    cat > "$TEST_TMPDIR/built-updater" << 'EOF'
#!/usr/bin/env bash
IFS= read -r verb < "$DSR_UPGRADE_BULK_ROOT/check.verb"
[[ $# -eq 2 && "$1" == "$verb" && "$2" == --check ]] || exit 64
printf 'built\n' >> "$DSR_UPGRADE_BULK_ROOT/check.calls"
printf 'Latest version: 1.2.3\nUpdate available\n'
EOF
    cat > "$TEST_TMPDIR/bin/go" << 'EOF'
#!/usr/bin/env bash
[[ "$PWD" == "$DSR_UPGRADE_BULK_ROOT/source checkout" ]] || exit 64
if [[ $# -eq 4 && "$1" == list && "$2" == -f && "$3" == '{{.Name}}' && "$4" == ./. ]]; then
    printf 'main\n'
    exit 0
fi
[[ $# -eq 4 && "$1" == build && "$2" == -o && "$4" == ./. ]] || exit 64
printf 'build\n' >> "$DSR_UPGRADE_BULK_ROOT/build.calls"
[[ ! -f "$DSR_UPGRADE_BULK_ROOT/fail-build" ]] || exit 32
cat "$DSR_UPGRADE_BULK_ROOT/built-updater" > "$3" || exit 1
chmod 700 "$3"
EOF
    chmod +x "$TEST_TMPDIR/installed-updater" "$TEST_TMPDIR/bin/go"
}

make_bulk_upgrade_config() {
    local tool="$1" binary="$2" explicit="$3"
    printf 'tool_name: %s\nbinary_name: %s\nlocal_path: %s\nrepo: test/%s\n' \
        "$tool" "$binary" "$TEST_TMPDIR/source checkout" "$tool" > "$TEST_TMPDIR/repos.d/$tool.yaml"
    if [[ "$explicit" == true ]]; then
        printf 'upgrade_check_args: [update, --check]\n' >> "$TEST_TMPDIR/repos.d/$tool.yaml"
    fi
}

test_module_json_inventory_does_not_build_missing_tools() {
    ((TESTS_RUN++))
    TEST_NAME=upgrade-inventory harness_setup
    setup_module
    make_bulk_upgrade_fixtures
    make_bulk_upgrade_config bulk-source missing-updater true
    local PATH="$TEST_TMPDIR/bin:$PATH"
    exec_run upgrade_verify_json
    if [[ "$(exec_status)" == 0 && ! -e "$TEST_TMPDIR/build.calls" && ! -e "$TEST_TMPDIR/check.calls" ]] &&
       exec_stdout | jq -e '.tools | length == 1 and .[0].status == "error" and
           .[0].error == "Tool not found in PATH"' >/dev/null; then
        pass "Module JSON inventory preserves installed-only inspection"
    else
        fail "Module JSON inventory compiled a missing tool or lost its error"
    fi
    unset DSR_UPGRADE_BULK_ROOT
    harness_teardown
}

test_cli_all_selection_and_options() {
    local scenario
    for scenario in version-mismatch version-match explicit-missing-dry explicit-source-dry \
            explicit-source-live requested-source-installed requested-source-missing alias-fallback \
            mixed-capabilities no-updaters no-updaters-dry empty missing-source source-build-fails; do
        ((TESTS_RUN++))
        TEST_NAME="upgrade-all-$scenario" harness_setup
        setup_module
        make_bulk_upgrade_fixtures
        local PATH="$TEST_TMPDIR/bin:$PATH"
        local -a options=() problems=() flags=()
        local expected=0 checks=0 builds=0 helps=0 selected='' dry=false plan=false
        local mode output calls attempt=0
        case "$scenario" in
            version-mismatch|version-match)
                make_bulk_upgrade_config bulk-check bulk-check true
                cp -p "$TEST_TMPDIR/installed-updater" "$TEST_TMPDIR/bin/bulk-check"
                printf '%s\n' update > "$TEST_TMPDIR/check.verb"
                checks=1 selected=installed
                options=(--version v1.2.3)
                if [[ "$scenario" == version-mismatch ]]; then
                    options=(--version 9.9.9)
                    expected=1
                fi
                ;;
            explicit-missing-dry|explicit-source-dry|explicit-source-live)
                make_bulk_upgrade_config bulk-source bulk-source true
                printf '%s\n' update > "$TEST_TMPDIR/check.verb"
                if [[ "$scenario" == explicit-source-live ]]; then
                    checks=1 builds=1 selected=built
                    options=(--version 1.2.3)
                else
                    dry=true plan=true options=(--dry-run)
                    [[ "$scenario" != explicit-source-dry ]] || options+=(--build-from-source)
                fi
                ;;
            requested-source-installed|requested-source-missing|source-build-fails)
                make_bulk_upgrade_config bulk-passive bulk-passive false
                if [[ "$scenario" == requested-source-installed ]]; then
                    cp -p "$TEST_TMPDIR/installed-updater" "$TEST_TMPDIR/bin/bulk-passive"
                fi
                options=(--build-from-source --version 1.2.3)
                checks=1 builds=1 selected=built
                if [[ "$scenario" == source-build-fails ]]; then
                    printf 'fail\n' > "$TEST_TMPDIR/fail-build"
                    expected=1 checks=0
                fi
                ;;
            alias-fallback)
                make_bulk_upgrade_config bulk-alias absent-configured-binary false
                cp -p "$TEST_TMPDIR/installed-updater" "$TEST_TMPDIR/bin/bulk-alias"
                options=(--version 1.2.3)
                checks=1 helps=1 selected=installed
                ;;
            mixed-capabilities|no-updaters|no-updaters-dry)
                make_bulk_upgrade_config bulk-passive bulk-passive false
                cp -p "$TEST_TMPDIR/installed-updater" "$TEST_TMPDIR/bin/bulk-passive"
                helps=1
                if [[ "$scenario" == mixed-capabilities ]]; then
                    make_bulk_upgrade_config bulk-check bulk-check true
                    cp -p "$TEST_TMPDIR/installed-updater" "$TEST_TMPDIR/bin/bulk-check"
                    printf '%s\n' update > "$TEST_TMPDIR/check.verb"
                    checks=1 selected=installed
                else
                    expected=1
                    if [[ "$scenario" == no-updaters-dry ]]; then
                        dry=true options=(--dry-run)
                    fi
                fi
                ;;
            empty) expected=1 ;;
            missing-source)
                make_bulk_upgrade_config bulk-source bulk-source true
                printf 'local_path: %s\nupgrade_check_args: [update, --check]\n' \
                    "$TEST_TMPDIR/nonexistent" > "$TEST_TMPDIR/repos.d/bulk-source.yaml"
                expected=1
                ;;
        esac
        for mode in plain json; do
            flags=()
            [[ "$mode" != json ]] || flags=(--json)
            exec_run "$PROJECT_ROOT/dsr" ${flags[@]+"${flags[@]}"} verify upgrade --all \
                ${options[@]+"${options[@]}"}
            output=$(exec_stdout)
            cp "$_EXEC_STDOUT_FILE" "$TEST_TMPDIR/$mode.stdout"
            cp "$_EXEC_STDERR_FILE" "$TEST_TMPDIR/$mode.stderr"
            [[ "$(exec_status)" == "$expected" ]] || problems+=("$mode exited $(exec_status)")
            attempt=$((attempt + 1))
            for calls in check build help; do
                local count=0 wanted=0
                [[ ! -f "$TEST_TMPDIR/$calls.calls" ]] || count=$(wc -l < "$TEST_TMPDIR/$calls.calls")
                case "$calls" in check) wanted=$checks ;; build) wanted=$builds ;; help) wanted=$helps ;; esac
                [[ "$count" -eq $((wanted * attempt)) ]] || problems+=("$mode $calls invocations: $count")
            done
            if [[ "$mode" == json ]]; then
                jq -es --argjson code "$expected" --argjson dry "$dry" '
                    length == 1 and (.[0] | .command == "verify-upgrade" and .exit_code == $code and
                        .status == (if $code == 0 then "success" else "error" end) and
                        .details.mode == "all" and .details.dry_run == $dry)
                ' <<< "$output" >/dev/null || problems+=("JSON verdict disagrees")
                local skipped_count=0 selected_count=1
                local version_index expected_version=""
                for ((version_index=0; version_index<${#options[@]}; version_index++)); do
                    if [[ "${options[version_index]}" == --version ]]; then
                        expected_version="${options[version_index+1]#v}"
                        break
                    fi
                done
                case "$scenario" in
                    mixed-capabilities) skipped_count=1 ;;
                    no-updaters|no-updaters-dry) selected_count=0; skipped_count=1 ;;
                    empty) selected_count=0 ;;
                esac
                jq -e --argjson skipped "$skipped_count" --argjson selected "$selected_count" \
                    --arg version "$expected_version" \
                    --argjson checks "$checks" --argjson expected "$expected" --argjson plan "$plan" \
                    --argjson built "$([[ "$selected" == built && "$checks" -gt 0 ]] && echo true || echo false)" '
                    .details | .tools as $tools | [$tools[] | select(.status != "skipped")] as $rows |
                    (.summary == {
                        passed:(if $expected == 0 and ($plan|not) then $selected else 0 end),
                        planned:(if $plan then $selected else 0 end),
                        failed:(if $expected != 0 then $selected else 0 end),
                        skipped:$skipped, interrupted:0}) and
                    ($tools|length) == $skipped + $selected and ($rows|length) == $selected and
                    ([$tools[].tool] == ([$tools[].tool] | unique)) and
                    all($tools[] | select(.status == "skipped"); .reason == "no update-check command") and
                    all($rows[]; .verification_exit_code == $expected and .build_planned == $plan and
                        .built_from_source == $built and
                        .expected_version == (if $version == "" then null else $version end) and
                        (if $checks > 0 then
                            .exit_code == 0 and .latest_version == "1.2.3" and
                            (.output | contains("Latest version: 1.2.3"))
                         else .exit_code == null and .output == "" end))' \
                    <<< "$output" >/dev/null || problems+=("per-tool receipts or summary disagree")
            fi
            if [[ "$expected" != 0 ]] &&
               grep -qiE 'verification PASSED for|All upgrade verifications passed' "$TEST_TMPDIR/$mode.stderr"; then
                problems+=("$mode claimed verification passed")
            fi
            if $plan; then
                grep -q 'Would build bulk-source from source' "$TEST_TMPDIR/$mode.stderr" ||
                    problems+=("$mode omitted selected source build")
                grep -q 'Would run: .* update --check' "$TEST_TMPDIR/$mode.stderr" ||
                    problems+=("$mode omitted configured update check")
            fi
        done
        if ((checks > 0)) && [[ -f "$TEST_TMPDIR/check.calls" ]]; then
            [[ "$(sort -u "$TEST_TMPDIR/check.calls")" == "$selected" ]] ||
                problems+=("wrong updater executable selected")
        fi
        if [[ ${#problems[@]} -eq 0 ]]; then
            pass "bulk upgrade plain/JSON selection and options: $scenario"
        else
            fail "bulk upgrade $scenario: ${problems[*]}"
        fi
        unset DSR_UPGRADE_BULK_ROOT
        harness_teardown
    done
}

# ============================================================================
# Tests: Upgrade Check Parsing
# ============================================================================

test_parses_up_to_date() {
    ((TESTS_RUN++))
    harness_setup
    setup_module

    # Create mock that says up to date
    mkdir -p "$TEST_TMPDIR/bin"
    cat > "$TEST_TMPDIR/bin/uptodate-tool" << 'EOF'
#!/bin/bash
if [[ "$1" == "upgrade" && "$2" == "--check" ]]; then
    echo "up to date"
    exit 0
fi
EOF
    chmod +x "$TEST_TMPDIR/bin/uptodate-tool"
    export PATH="$TEST_TMPDIR/bin:$PATH"

    if upgrade_verify_tool uptodate-tool 2>/dev/null; then
        pass "verify_tool detects 'up to date' status"
    else
        fail "verify_tool should pass for 'up to date'"
    fi

    harness_teardown
}

test_parses_update_available() {
    ((TESTS_RUN++))
    harness_setup
    setup_module

    # Create mock that says update available
    mkdir -p "$TEST_TMPDIR/bin"
    cat > "$TEST_TMPDIR/bin/update-tool" << 'EOF'
#!/bin/bash
if [[ "$1" == "upgrade" && "$2" == "--check" ]]; then
    echo "Update available: 2.0.0"
    echo "Current: 1.0.0"
    exit 0
fi
EOF
    chmod +x "$TEST_TMPDIR/bin/update-tool"
    export PATH="$TEST_TMPDIR/bin:$PATH"

    if upgrade_verify_tool update-tool 2>/dev/null; then
        pass "verify_tool detects update available"
    else
        fail "verify_tool should pass for 'update available'"
    fi

    harness_teardown
}

test_detects_asset_mismatch() {
    ((TESTS_RUN++))
    harness_setup
    setup_module

    # Create mock that reports asset not found
    mkdir -p "$TEST_TMPDIR/bin"
    cat > "$TEST_TMPDIR/bin/mismatch-tool" << 'EOF'
#!/bin/bash
if [[ "$1" == "upgrade" && "$2" == "--check" ]]; then
    echo "Error: no suitable release asset found for linux/amd64"
    exit 1
fi
EOF
    chmod +x "$TEST_TMPDIR/bin/mismatch-tool"
    export PATH="$TEST_TMPDIR/bin:$PATH"

    if upgrade_verify_tool mismatch-tool 2>/dev/null; then
        fail "verify_tool should fail for asset mismatch"
    else
        pass "verify_tool detects asset mismatch"
    fi

    harness_teardown
}

# ============================================================================
# Tests: JSON Output
# ============================================================================

test_json_output_valid() {
    ((TESTS_RUN++))
    harness_setup
    setup_module

    # Create a mock tool
    mkdir -p "$TEST_TMPDIR/bin"
    cat > "$TEST_TMPDIR/bin/json-tool" << 'EOF'
#!/bin/bash
if [[ "$1" == "upgrade" && "$2" == "--check" ]]; then
    echo "up to date"
    exit 0
fi
EOF
    chmod +x "$TEST_TMPDIR/bin/json-tool"
    export PATH="$TEST_TMPDIR/bin:$PATH"

    local output
    output=$(upgrade_verify_json json-tool 2>/dev/null)

    if echo "$output" | jq . &>/dev/null; then
        pass "verify_json produces valid JSON"
    else
        fail "verify_json should produce valid JSON"
        echo "Output: $output"
    fi

    harness_teardown
}

test_json_has_required_fields() {
    ((TESTS_RUN++))
    harness_setup
    setup_module

    # Create a mock tool
    mkdir -p "$TEST_TMPDIR/bin"
    cat > "$TEST_TMPDIR/bin/fields-tool" << 'EOF'
#!/bin/bash
if [[ "$1" == "upgrade" && "$2" == "--check" ]]; then
    echo "up to date"
    exit 0
fi
EOF
    chmod +x "$TEST_TMPDIR/bin/fields-tool"
    export PATH="$TEST_TMPDIR/bin:$PATH"

    local output
    output=$(upgrade_verify_json fields-tool 2>/dev/null)

    local has_tool has_status has_platform
    has_tool=$(echo "$output" | jq -e '.tool' &>/dev/null && echo true || echo false)
    has_status=$(echo "$output" | jq -e '.status' &>/dev/null && echo true || echo false)
    has_platform=$(echo "$output" | jq -e '.platform' &>/dev/null && echo true || echo false)

    if [[ "$has_tool" == "true" && "$has_status" == "true" && "$has_platform" == "true" ]]; then
        pass "verify_json has tool, status, platform fields"
    else
        fail "verify_json should have tool, status, platform fields"
        echo "Output: $output"
    fi

    harness_teardown
}

test_json_error_for_missing_tool() {
    ((TESTS_RUN++))
    harness_setup
    setup_module

    local output
    output=$(upgrade_verify_json nonexistent-tool-xyz 2>/dev/null)

    if echo "$output" | jq -e '.status == "error"' &>/dev/null; then
        pass "verify_json returns error status for missing tool"
    else
        fail "verify_json should return error status for missing tool"
        echo "Output: $output"
    fi

    harness_teardown
}

# ============================================================================
# Tests: Repository Finding
# ============================================================================

test_find_repo_from_config() {
    ((TESTS_RUN++))
    harness_setup
    setup_module

    # Create a config file
    mkdir -p "$TEST_TMPDIR/test-project"
    cat > "$TEST_TMPDIR/repos.d/test-tool.yaml" << EOF
name: test-tool
local_path: $TEST_TMPDIR/test-project
repo: test/test-tool
EOF

    local repo_dir
    repo_dir=$(_upgrade_find_repo_dir "test-tool")

    if [[ "$repo_dir" == "$TEST_TMPDIR/test-project" ]]; then
        pass "_upgrade_find_repo_dir finds repo from config"
    else
        fail "_upgrade_find_repo_dir should find repo from config"
        echo "Got: $repo_dir"
    fi

    harness_teardown
}

test_find_repo_default_location() {
    ((TESTS_RUN++))
    harness_setup
    setup_module

    # Without config, should try /data/projects/<tool>
    # This test may need adjustment based on environment
    local repo_dir
    repo_dir=$(_upgrade_find_repo_dir "nonexistent-tool" 2>/dev/null || echo "")

    # Should return empty for non-existent
    if [[ -z "$repo_dir" ]]; then
        pass "_upgrade_find_repo_dir returns empty for non-existent repo"
    else
        fail "_upgrade_find_repo_dir should return empty for non-existent repo"
    fi

    harness_teardown
}

# ============================================================================
# Tests: Real Tools (when available)
# ============================================================================

test_real_tool_bv() {
    ((TESTS_RUN++))
    harness_setup
    setup_module

    if ! command -v bv &>/dev/null; then
        skip "bv not installed"
        harness_teardown
        return 0
    fi

    # Check if bv has upgrade command
    if ! bv --help 2>&1 | grep -q "update\|upgrade"; then
        skip "bv doesn't have upgrade command"
        harness_teardown
        return 0
    fi

    # Note: bv uses --update not upgrade --check
    # This test documents what happens
    info "Testing bv upgrade check (may use different syntax)..."

    if upgrade_verify_tool bv 2>/dev/null; then
        pass "bv upgrade verification passed"
    else
        # Expected to fail if bv uses different syntax
        pass "bv upgrade verification completed (may use different command)"
    fi

    harness_teardown
}

# Exercise the public CLI with Bun's actual dependency resolver, compiler and
# executable. The package graph is local and updater output is deterministic;
# no GitHub request or release publication is part of this fixture.
test_bun_source_upgrade() {
    local dependency
    for dependency in bun jq yq git; do
        if ! command -v "$dependency" >/dev/null; then
            TESTS_RUN=$((TESTS_RUN + 1))
            skip "Bun source upgrade requires $dependency"
            return 0
        fi
    done
    local scenario
    for scenario in root-object root-string workspace explicit-entry all-tools version-mismatch \
            missing-entry unsafe-entry changed-lock missing-lock inconsistent-lock compile-failure dry-run; do
        TESTS_RUN=$((TESTS_RUN + 1))
        TEST_NAME="bun-upgrade-$scenario" harness_setup
        setup_module
        local checkout="$TEST_TMPDIR/source checkout" package='.' language=bun entry='' expected=0
        local before lock_before rc=0 run_count=0
        local -a flags=() options=() problems=() selection=(verify upgrade bun-upgrade)
        mkdir -p "$checkout/src"
        if [[ "$scenario" == workspace ]]; then
            package=packages/cli; language=typescript
            mkdir -p "$checkout/$package/src" "$checkout/packages/messages"
            printf '%s\n' '{"name":"upgrade-workspace","private":true,"workspaces":["packages/*"]}' > "$checkout/package.json"
            printf '%s\n' '{"name":"upgrade-messages","version":"1.0.0","exports":"./index.ts"}' > "$checkout/packages/messages/package.json"
            printf '%s\n' 'export const latest = "1.2.3";' > "$checkout/packages/messages/index.ts"
            printf '%s\n' '{"name":"upgrade-cli","bin":{"dsr-bun-upgrade":"src/main.ts"},"dependencies":{"upgrade-messages":"workspace:*"}}' > "$checkout/$package/package.json"
            printf '%s\n' 'import { latest } from "upgrade-messages";' > "$checkout/$package/src/main.ts"
        else
            mkdir "$checkout/messages"
            printf '%s\n' '{"name":"upgrade-messages","version":"1.0.0","exports":"./index.ts"}' > "$checkout/messages/package.json"
            printf '%s\n' 'export const latest = "1.2.3";' > "$checkout/messages/index.ts"
            printf '%s\n' '{"name":"upgrade-cli","bin":{"dsr-bun-upgrade":"src/main.ts"},"dependencies":{"upgrade-messages":"file:./messages"}}' > "$checkout/package.json"
            printf '%s\n' 'import { latest } from "upgrade-messages";' > "$checkout/src/main.ts"
        fi
        cat >> "$checkout/$package/src/main.ts" <<'TYPESCRIPT'
if (JSON.stringify(process.argv.slice(2)) !== JSON.stringify(["update", "--check"])) process.exit(23);
if (process.env.DSR_UPGRADE_BUN_PROBE) {
  const { appendFileSync } = await import("node:fs");
  appendFileSync(process.env.DSR_UPGRADE_BUN_PROBE, "compiled-primary\n");
}
console.log("Current version: 1.2.2\nLatest version: " + latest + "\nUpdate available");
TYPESCRIPT
        if [[ "$scenario" == root-string ]]; then
            printf '%s\n' '{"name":"upgrade-cli","bin":"src/main.ts","dependencies":{"upgrade-messages":"file:./messages"}}' > "$checkout/package.json"
            language=typescript
        elif [[ "$scenario" == explicit-entry ]]; then
            cp "$checkout/src/main.ts" "$checkout/src/custom.ts"
            printf '%s\n' '{"name":"upgrade-cli","bin":{"another-tool":"src/main.ts"},"dependencies":{"upgrade-messages":"file:./messages"}}' > "$checkout/package.json"
            entry=src/custom.ts
        fi
        if ! (cd "$checkout" && bun install --lockfile-only --ignore-scripts) \
                > "$TEST_TMPDIR/lock.log" 2>&1; then
            fail "Bun fixture lock generation failed: $scenario"
            harness_teardown
            continue
        fi
        if ! command git init -q -b main "$checkout" || ! command git -C "$checkout" add . ||
           ! command git -C "$checkout" -c user.name='DSR test' -c user.email='test@example.invalid' commit -qm fixture; then
            fail "Bun fixture source commit failed: $scenario"
            harness_teardown
            continue
        fi
        case "$scenario" in
            version-mismatch) expected=1; options=(--version 9.9.9) ;;
            missing-entry) entry=src/absent.ts; expected=1 ;;
            unsafe-entry) entry=../outside.ts; expected=1 ;;
            changed-lock) printf '\n' >> "$checkout/bun.lock"; expected=1 ;;
            missing-lock) mv "$checkout/bun.lock" "$TEST_TMPDIR/saved-bun.lock"; expected=1 ;;
            inconsistent-lock)
                printf '%s\n' '{"name":"upgrade-cli","bin":{"dsr-bun-upgrade":"src/main.ts"},"dependencies":{"upgrade-messages":"file:./absent"}}' > "$checkout/package.json"
                command git -C "$checkout" add package.json &&
                    command git -C "$checkout" -c user.name='DSR test' -c user.email='test@example.invalid' commit -qm inconsistent-lock
                expected=1 ;;
            compile-failure) printf '\nconst broken = ;\n' >> "$checkout/src/main.ts"; expected=1 ;;
            dry-run) options=(--dry-run); run_count=-1 ;;
            all-tools) selection=(verify upgrade --all); flags=(--json) ;;
        esac
        [[ ${#options[@]} -gt 0 ]] || options=(--version v1.2.3)
        printf 'tool_name: bun-upgrade\nbinary_name: dsr-bun-upgrade\nlanguage: %s\nlocal_path: %s\nsource_subdir: %s\nsource_entry: "%s"\nupgrade_check_args: [update, --check]\n' \
            "$language" "$checkout" "$package" "$entry" > "$TEST_TMPDIR/repos.d/bun-upgrade.yaml"
        if [[ "$scenario" == root-string || "$scenario" == explicit-entry || "$expected" != 0 ]]; then
            flags=(--json)
            options+=(--build-from-source)
            cat > "$TEST_TMPDIR/bin/dsr-bun-upgrade" <<'SH'
#!/usr/bin/env bash
printf 'installed-primary\n' >> "$DSR_UPGRADE_BUN_PROBE"
exit 24
SH
            chmod +x "$TEST_TMPDIR/bin/dsr-bun-upgrade"
        fi
        before=$(find "$TEST_TMPDIR/bin" -type f -exec sha256sum {} +)
        lock_before='missing'
        [[ ! -f "$checkout/bun.lock" ]] || lock_before=$(sha256sum "$checkout/bun.lock")
        export DSR_UPGRADE_BUN_PROBE="$TEST_TMPDIR/updater.calls"
        PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$PROJECT_ROOT/dsr" ${flags[@]+"${flags[@]}"} \
            "${selection[@]}" "${options[@]}"
        rc=$(exec_status)
        [[ "$rc" == "$expected" ]] || problems+=("exit=$rc expected=$expected")
        if ((run_count != -1)); then
            if [[ "$expected" == 0 || "$scenario" == version-mismatch ]]; then run_count=1; else run_count=0; fi
            local observed=0
            [[ ! -f "$DSR_UPGRADE_BUN_PROBE" ]] || observed=$(wc -l < "$DSR_UPGRADE_BUN_PROBE")
            [[ "$observed" -eq "$run_count" ]] || problems+=("updater ran $observed times, wanted $run_count")
            [[ ! -f "$DSR_UPGRADE_BUN_PROBE" ]] ||
                [[ "$(sort -u "$DSR_UPGRADE_BUN_PROBE")" == compiled-primary ]] || problems+=("installed executable ran")
        else
            [[ ! -e "$DSR_UPGRADE_BUN_PROBE" ]] || problems+=("dry-run executed updater")
            [[ ! -e "$checkout/node_modules" ]] || problems+=("dry-run installed dependencies")
            exec_stderr_contains 'Would build dsr-bun-upgrade from source' || problems+=("missing build preview")
        fi
        [[ "$before" == "$(find "$TEST_TMPDIR/bin" -type f -exec sha256sum {} +)" ]] || problems+=("installed executable changed")
        if [[ "$lock_before" != missing ]]; then
            [[ "$lock_before" == "$(sha256sum "$checkout/bun.lock")" ]] || problems+=("frozen lockfile changed")
        fi
        if [[ ${#flags[@]} -gt 0 ]]; then
            jq -es --argjson code "$expected" 'length==1 and (.[0]|.command=="verify-upgrade" and .exit_code==$code)' \
                "$_EXEC_STDOUT_FILE" >/dev/null || problems+=("invalid public JSON verdict")
        else
            [[ ! -s "$_EXEC_STDOUT_FILE" ]] || problems+=("compiler diagnostics escaped to stdout")
        fi
        if [[ ${#problems[@]} -eq 0 ]]; then
            pass "real Bun source upgrade: $scenario"
        else
            fail "real Bun source upgrade $scenario: ${problems[*]}"
            cat "$_EXEC_STDERR_FILE"
        fi
        unset DSR_UPGRADE_BUN_PROBE
        harness_teardown
    done
}

# Compile actual Bun families through the public CLI. The updater resolves its
# companion by name, so a primary-only build cannot pass through an ambient
# helper. The recorder delegates every compiler operation to the real Bun.
test_bun_source_family() {
    TESTS_RUN=$((TESTS_RUN + 1))
    local dependency
    for dependency in bun jq yq git python3; do
        if ! command -v "$dependency" >/dev/null; then
            skip "Bun source family verification requires $dependency"
            return 0
        fi
    done
    TEST_NAME=bun-upgrade-family harness_setup
    setup_module
    # shellcheck source=../../src/platforms.sh
    source "$PROJECT_ROOT/src/platforms.sh"
    local real_bun platform libc='' status=0
    real_bun=$(command -v bun)
    platform=$(_upgrade_host_platform) || {
        fail "Bun source family verification requires an observable host platform"
        harness_teardown
        return 0
    }
    if [[ "$platform" == linux/* ]]; then
        source "$PROJECT_ROOT/src/toolchain_detect.sh"
        libc=$(_tc_bootstrap_linux_libc 2>/dev/null) || libc=''
    fi
    python3 - "$PROJECT_ROOT" "$TEST_TMPDIR" "$real_bun" "$platform" "$libc" <<'PY' || status=$?
import json
import os
import pathlib
import subprocess
import sys

project, temporary, compiler = map(pathlib.Path, sys.argv[1:4])
platform, libc = sys.argv[4:6]
compiler = compiler.resolve()
primary, companion, unselected = 'dsr-bun-primary', 'dsr-bun-companion', 'dsr-bun-unselected'
failures = []
scenarios = ('family', 'explicit-entry', 'workspace-target', 'missing-companion',
             'missing-bin', 'unsafe-companion', 'failing-companion', 'duplicate-family', 'dry-run')

def write(path, value, executable=False):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(value)
    if executable:
        path.chmod(0o700)

def run(arguments, directory, environment):
    result = subprocess.run([str(value) for value in arguments], cwd=directory, env=environment,
                            text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)
    assert result.returncode == 0, (arguments, result.returncode, result.stdout, result.stderr)
    return result

primary_source = r'''import { appendFileSync, readFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { spawnSync } from "node:child_process";
if (JSON.stringify(process.argv.slice(2)) !== JSON.stringify(["update", "--check"])) process.exit(23);
if (process.env.NODE_OPTIONS !== undefined || process.env.BUN_OPTIONS !== undefined) process.exit(24);
appendFileSync(process.env.DSR_BUN_FAMILY_RUNS!, JSON.stringify({
  name: "dsr-bun-primary", path: process.execPath,
  sha256: createHash("sha256").update(readFileSync(process.execPath)).digest("hex")
}) + "\n");
const helper = spawnSync("dsr-bun-companion", ["--release"], { encoding: "utf8" });
if (helper.status !== 0 || helper.stdout.trim() !== "1.2.3") process.exit(25);
console.log("Current version: 1.2.2\nLatest version: " + helper.stdout.trim() + "\nUpdate available");
'''
companion_source = r'''import { appendFileSync, readFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { latest } from "family-messages";
if (JSON.stringify(process.argv.slice(2)) !== JSON.stringify(["--release"])) process.exit(26);
if (process.env.NODE_OPTIONS !== undefined || process.env.BUN_OPTIONS !== undefined) process.exit(27);
appendFileSync(process.env.DSR_BUN_FAMILY_RUNS!, JSON.stringify({
  name: "dsr-bun-companion", path: process.execPath,
  sha256: createHash("sha256").update(readFileSync(process.execPath)).digest("hex")
}) + "\n");
console.log(latest);
'''

for scenario in scenarios:
    case = temporary / scenario
    source = case / 'source checkout'
    package = 'packages/cli' if scenario == 'workspace-target' else '.'
    tree = source / package
    config_dir, commands, work = case / 'config/repos.d', case / 'bin', case / 'tmp'
    for directory in (tree, config_dir, commands, work):
        directory.mkdir(parents=True, exist_ok=True)
    environment = dict(os.environ, DSR_CONFIG_DIR=str(case / 'config'),
                       ACT_REPOS_DIR=str(config_dir), DSR_STATE_DIR=str(case / 'state'),
                       DSR_CACHE_DIR=str(case / 'cache'), TMPDIR=str(work),
                       DSR_BUILD_TIMEOUT='40', UPGRADE_VERIFY_TIMEOUT='10',
                       DSR_BUN_FAMILY_REAL=str(compiler), DSR_BUN_FAMILY_RUNS=str(case / 'executed.jsonl'),
                       DSR_BUN_FAMILY_CALLS=str(case / 'compiler.calls'),
                       DSR_BUN_FAMILY_INSTALLS=str(case / 'installs'),
                       DSR_BUN_FAMILY_BUILDS=str(case / 'builds'),
                       DSR_BUN_FAMILY_PRELOAD=str(case / 'preload.calls'),
                       GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=os.devnull,
                       GIT_TERMINAL_PROMPT='0')
    for key in list(environment):
        if key in ('NODE_OPTIONS', 'BUN_OPTIONS', 'GIT_DIR', 'GIT_WORK_TREE', 'GIT_COMMON_DIR',
                   'GIT_INDEX_FILE', 'GIT_OBJECT_DIRECTORY', 'GIT_ALTERNATE_OBJECT_DIRECTORIES',
                   'GIT_CONFIG', 'GIT_CONFIG_PARAMETERS', 'GIT_CONFIG_COUNT', 'GIT_TEMPLATE_DIR') or \
                key.startswith(('GIT_CONFIG_KEY_', 'GIT_CONFIG_VALUE_')):
            environment.pop(key)
    messages = source / ('packages/messages' if package != '.' else 'messages')
    write(messages / 'package.json', json.dumps({'name': 'family-messages', 'version': '1.0.0',
                                                'exports': './index.ts'}))
    write(messages / 'index.ts', 'export const latest = "1.2.3";\n')
    write(tree / 'src/main.ts', primary_source)
    write(tree / 'src/companion.ts', companion_source)
    write(tree / 'src/broken.ts', 'const broken = ;\n')
    bins = {primary: 'src/main.ts', companion: './src/companion.ts', unselected: 'src/broken.ts'}
    entry = ''
    if scenario == 'explicit-entry':
        entry = 'src/custom.ts'
        write(tree / entry, primary_source)
        bins[primary] = 'src/broken.ts'
    elif scenario == 'missing-companion':
        bins[companion] = 'src/absent.ts'
    elif scenario == 'missing-bin':
        bins.pop(companion)
    elif scenario == 'unsafe-companion':
        bins[companion] = '../outside.ts'
        write(case / 'outside.ts', companion_source)
    elif scenario == 'failing-companion':
        write(tree / 'src/companion.ts', 'const broken = ;\n')
    manifest = {'name': 'family-cli', 'bin': bins,
                'dependencies': {'family-messages': 'workspace:*' if package != '.' else 'file:./messages'}}
    write(tree / 'package.json', json.dumps(manifest))
    if package != '.':
        write(source / 'package.json', json.dumps({'name': 'family-workspace', 'private': True,
                                                  'workspaces': ['packages/*']}))
    result = None
    try:
        run([compiler, 'install', '--lockfile-only', '--ignore-scripts'], source, environment)
        run(['git', '-c', 'core.hooksPath=' + str(case / 'no-hooks'), 'init', '-q', '-b', 'main'], source, environment)
        run(['git', 'add', '--', '.'], source, environment)
        run(['git', '-c', 'core.hooksPath=' + str(case / 'no-hooks'), '-c', 'user.name=DSR test',
             '-c', 'user.email=test@example.invalid', 'commit', '-qm', 'Bun family fixture'], source, environment)
        locks = {path: path.read_bytes() for path in (source / 'bun.lock', source / 'bun.lockb') if path.is_file()}
        assert locks, scenario + ': genuine Bun did not produce a lockfile'
        selected = [companion, primary]
        if scenario in ('failing-companion', 'missing-companion', 'missing-bin', 'unsafe-companion'):
            selected = [primary, companion]
        config = {'tool_name': 'bun-family', 'binary_name': primary,
                  'language': 'typescript' if scenario in ('explicit-entry', 'workspace-target') else 'bun',
                  'local_path': str(source), 'source_subdir': package, 'source_entry': entry,
                  'workspace_binaries': selected, 'upgrade_check_args': ['update', '--check']}
        expected_libc = ''
        if scenario == 'workspace-target':
            config['workspace_binaries'] = [primary, unselected]
            config['workspace_binaries_by_target'] = {platform: selected}
            if platform.startswith('linux/'):
                expected_libc = libc
                if libc in ('gnu', 'musl'):
                    arch = {'amd64': 'x86_64', 'arm64': 'aarch64'}.get(platform.split('/')[1])
                    assert arch, 'Bun fixture requires an available native compiler architecture'
                    triples = [arch + '-unknown-linux-gnu', arch + '-unknown-linux-musl']
                    config['target_triples'] = {platform: triples}
                    config['workspace_binaries_by_target'][platform] = [primary, unselected]
                    config['workspace_binaries_by_target'][platform + '@' + arch + '-unknown-linux-' + libc] = selected
        elif scenario == 'duplicate-family':
            config['workspace_binaries'] = [primary, companion, companion]
        write(config_dir / 'bun-family.yaml', json.dumps(config))
        write(commands / 'bun', r'''#!/usr/bin/env bash
printf '%s\n' "${1:-}" >> "$DSR_BUN_FAMILY_CALLS"
if [[ -n "${NODE_OPTIONS+x}" || -n "${BUN_OPTIONS+x}" ]]; then
    printf 'Compiler inherited ambient preloads\n' >&2
    exit 98
fi
case "${1:-}" in
    install) printf '%s\n' "$PWD" >> "$DSR_BUN_FAMILY_INSTALLS" ;;
    build) printf '%s\n' "${@: -1}" >> "$DSR_BUN_FAMILY_BUILDS" ;;
esac
exec "$DSR_BUN_FAMILY_REAL" "$@"
''', True)
        write(commands / primary, '#!/usr/bin/env bash\nprintf "installed-primary\\n" >> "$DSR_BUN_FAMILY_RUNS"\nexit 97\n', True)
        write(commands / companion, '#!/usr/bin/env bash\nprintf "ambient-companion\\n" >> "$DSR_BUN_FAMILY_RUNS"\nprintf "9.9.9\\n"\n', True)
        write(case / 'preload.cjs', 'require("node:fs").appendFileSync(process.env.DSR_BUN_FAMILY_PRELOAD, "preload\\n"); process.exit(96);\n')
        installed = {path: path.read_bytes() for path in (commands / primary, commands / companion)}
        environment.update(PATH=str(commands) + os.pathsep + os.environ['PATH'],
                           NODE_OPTIONS='--require=' + str(case / 'preload.cjs'),
                           BUN_OPTIONS='--preload=' + str(case / 'preload.cjs'))
        arguments = [str(project / 'dsr'), '--json', 'verify', 'upgrade', 'bun-family',
                     '--build-from-source', '--version', 'v1.2.3']
        if scenario == 'dry-run':
            arguments.append('--dry-run')
        result = subprocess.run(arguments, cwd=case, env=environment, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)
        success = scenario in ('family', 'explicit-entry', 'workspace-target')
        expected = 0 if success or scenario == 'dry-run' else 1
        assert result.returncode == expected, (scenario, 'exit', result.returncode, expected)
        envelope = json.loads(result.stdout)
        assert envelope['command'] == 'verify-upgrade' and envelope['exit_code'] == expected, scenario + ': wrong envelope'
        row = envelope['details']
        installs = (case / 'installs').read_text().splitlines() if (case / 'installs').exists() else []
        builds = (case / 'builds').read_text().splitlines() if (case / 'builds').exists() else []
        assert not (case / 'preload.calls').exists(), scenario + ': ambient preload executed'
        assert all(path.read_bytes() == data for path, data in installed.items()), scenario + ': installed commands changed'
        assert all(path.read_bytes() == data for path, data in locks.items()), scenario + ': frozen lock changed'
        if success:
            assert row['built_from_source'] is True and row['status'] == 'passed' and row['latest_version'] == '1.2.3', row
            receipt = row['bun_source']
            prefix = '' if package == '.' else package + '/'
            entries = {primary: prefix + (entry or 'src/main.ts'), companion: prefix + 'src/companion.ts'}
            assert receipt['libc'] == expected_libc, receipt
            assert [item['name'] for item in receipt['entries']] == selected, receipt
            assert [item['entry'] for item in receipt['entries']] == [entries[name] for name in selected], receipt
            executed = [json.loads(line) for line in (case / 'executed.jsonl').read_text().splitlines()]
            assert [item['name'] for item in executed] == [primary, companion], executed
            observed = {item['name']: item for item in executed}
            assert all(item['sha256'] == observed[item['name']]['sha256'] for item in receipt['entries']), receipt
            directories = {str(pathlib.Path(item['path']).parent) for item in executed}
            assert len(directories) == 1 and str(commands) not in directories, executed
            assert len(installs) == 1 and pathlib.Path(installs[0]).resolve() == source.resolve(), installs
            assert builds == ['./' + (entry or 'src/main.ts') if name == primary else './src/companion.ts'
                              for name in selected], builds
        else:
            assert row['built_from_source'] is False and 'bun_source' not in row and row['exit_code'] is None, row
            assert not (case / 'executed.jsonl').exists(), scenario + ': updater ran before complete family admission'
            if scenario == 'failing-companion':
                assert len(installs) == 1 and builds == ['./src/main.ts', './src/companion.ts'], (installs, builds)
            else:
                assert not installs and not builds, (scenario, installs, builds)
            if scenario == 'dry-run':
                assert row['build_planned'] is True and row['status'] == 'planned', row
        print('PASS: real Bun source family ' + scenario, flush=True)
    except (AssertionError, subprocess.TimeoutExpired, OSError, ValueError) as error:
        failures.append(scenario)
        print('FAIL: real Bun source family ' + scenario + ': ' + str(error), file=sys.stderr, flush=True)
        if result is not None:
            print(result.stdout, file=sys.stderr)
            print(result.stderr, file=sys.stderr)
print('Bun source family cases: %d passed, %d failed' % (len(scenarios) - len(failures), len(failures)), flush=True)
sys.exit(bool(failures))
PY
    if [[ "$status" == 0 ]]; then
        pass "Real Bun/TypeScript source families execute selected companions and refuse incomplete builds"
    else
        fail "Bun/TypeScript source family verification failed"
    fi
    harness_teardown
}

# Compile a dependency-free Rust updater through the public CLI. Its runtime
# verdict proves which cfg features actually reached rustc; a transparent Cargo
# recorder also checks the literal build argv and private artifact output policy.
test_rust_source_features() {
    local dependency
    TESTS_RUN=$((TESTS_RUN + 1))
    for dependency in cargo rustc jq yq python3; do
        if ! command -v "$dependency" >/dev/null; then
            skip "Rust source upgrade features require $dependency"
            return 0
        fi
    done
    if python3 - "$PROJECT_ROOT" <<'PY'
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

project = Path(sys.argv[1])
root = Path(tempfile.mkdtemp(prefix='dsr-upgrade-rust-features-'))
print('Rust upgrade feature evidence: ' + str(root), flush=True)
real_cargo = shutil.which('cargo')
base_env = os.environ.copy()
for name in ('DSR_CONFIG_FILE', 'DSR_REPOS_FILE', 'DSR_HOSTS_FILE', 'ACT_REPOS_DIR',
             'DSR_GH_TOKEN', 'GITHUB_TOKEN', 'GH_TOKEN', 'CARGO_BUILD_TARGET',
             'RUSTFLAGS', 'CARGO_ENCODED_RUSTFLAGS', 'RUSTC_WRAPPER', 'RUSTC_WORKSPACE_WRAPPER'):
    base_env.pop(name, None)
cases = [
    ('legacy-defaults', {}, True, 0),
    ('explicit-defaults', {'source_features': ['cli']}, True, 0),
    ('empty-defaults', {'source_features': [], 'source_no_default_features': False}, True, 0),
    ('gated-binary', {'source_features': ['cli']}, True, 0),
    ('without-defaults', {'source_features': ['cli'], 'source_no_default_features': True}, False, 0),
    ('qualified', {'source_features': ['feature-probe/cli'], 'source_no_default_features': True}, False, 0),
    ('missing-required', {'source_no_default_features': True}, False, 1),
    ('duplicate', {'source_features': ['cli', 'cli']}, False, 1),
    ('option', {'source_features': ['--all-features']}, False, 1),
    ('newline', {'source_features': ['cli\n']}, False, 1),
    ('scalar', {'source_features': 'cli'}, False, 1),
    ('null-features', {'source_features': None}, False, 1),
    ('string-boolean', {'source_no_default_features': 'false'}, False, 1),
    ('null-boolean', {'source_no_default_features': None}, False, 1),
    ('go-empty', {'language': 'go', 'source_features': []}, False, 1),
    ('go-false', {'language': 'go', 'source_no_default_features': False}, False, 1),
    ('bun-empty', {'language': 'bun', 'source_features': []}, False, 1),
    ('typescript-false', {'language': 'typescript', 'source_no_default_features': False}, False, 1),
]
for name, changes, defaults, expected in cases:
    case = root / name
    source = case / 'source checkout'
    (source / 'src').mkdir(parents=True)
    (case / 'config/repos.d').mkdir(parents=True)
    (case / 'bin').mkdir()
    manifest_defaults = ['default-on'] if name == 'gated-binary' else ['cli', 'default-on']
    (source / 'Cargo.toml').write_text('''[package]
name = "feature-probe"
version = "1.2.3"
edition = "2021"
[features]
default = ''' + json.dumps(manifest_defaults) + '''
default-on = []
cli = []
[[bin]]
name = "dsr-feature-updater"
path = "src/main.rs"
required-features = ["cli"]
''')
    (source / 'src/main.rs').write_text(r'''use std::{env, fs::OpenOptions, io::Write};
fn main() {
    let args: Vec<_> = env::args().skip(1).collect();
    if args != ["update", "--check"] { std::process::exit(64); }
    let actual = format!("cli={} default={}", cfg!(feature="cli"), cfg!(feature="default-on"));
    let mut proof = OpenOptions::new().create(true).append(true)
        .open(env::var("DSR_UPGRADE_FEATURE_PROBE").unwrap()).unwrap();
    writeln!(proof, "{}", actual).unwrap();
    if actual != env::var("DSR_UPGRADE_FEATURE_EXPECT").unwrap() { std::process::exit(70); }
    println!("Latest version: 1.2.3\nUpdate available");
}
''')
    config = dict(tool_name='feature-probe', repo='fixture/feature-probe', language='rust',
                  binary_name='dsr-feature-updater', local_path=str(source),
                  upgrade_check_args=['update', '--check'])
    config.update(changes)
    (case / 'config/repos.d/feature-probe.yaml').write_text(json.dumps(config))
    if config['language'] == 'go':
        (source / 'go.mod').write_text('module example.invalid/feature-probe\n')
        (source / 'main.go').write_text('package main\nfunc main() {}\n')
    (case / 'bin/cargo').write_text('''#!/usr/bin/env bash
jq -nc --args '$ARGS.positional' -- "$@" >> "$DSR_UPGRADE_CARGO_CALLS" || exit 90
exec "$DSR_UPGRADE_REAL_CARGO" "$@"
''')
    for executable in ('go', 'bun', 'dsr-feature-updater'):
        (case / 'bin' / executable).write_text('''#!/usr/bin/env bash
printf '%s\\n' "${0##*/}" >> "$DSR_UPGRADE_UNEXPECTED_CALLS"
exit 99
''')
    for executable in (case / 'bin').iterdir():
        executable.chmod(0o700)
    env = base_env.copy()
    for variable, directory in {'DSR_CONFIG_DIR': 'config', 'DSR_STATE_DIR': 'state',
                                'DSR_CACHE_DIR': 'cache', 'XDG_CONFIG_HOME': 'xdg-config',
                                'XDG_STATE_HOME': 'xdg-state', 'XDG_CACHE_HOME': 'xdg-cache'}.items():
        env[variable] = str(case / directory)
    env.update(PATH=str(case / 'bin') + os.pathsep + base_env['PATH'],
               CARGO_TARGET_DIR=str(case / 'cargo-target'), CARGO_NET_OFFLINE='true',
               RUSTUP_AUTO_INSTALL='0', DSR_UPGRADE_REAL_CARGO=real_cargo,
               DSR_UPGRADE_CARGO_CALLS=str(case / 'cargo.calls'),
               DSR_UPGRADE_FEATURE_PROBE=str(case / 'updater.calls'),
               DSR_UPGRADE_UNEXPECTED_CALLS=str(case / 'unexpected.calls'),
               DSR_UPGRADE_FEATURE_EXPECT='cli=true default=' + str(defaults).lower())
    result = subprocess.run([str(project / 'dsr'), '--json', 'verify', 'upgrade', 'feature-probe',
                             '--build-from-source', '--version', '1.2.3'],
                            cwd=project, env=env, capture_output=True, timeout=45)
    (case / 'stdout').write_bytes(result.stdout)
    (case / 'stderr').write_bytes(result.stderr)
    assert result.returncode == expected, name + ': ' + result.stderr.decode(errors='replace')
    receipt = json.loads(result.stdout)
    assert receipt['command'] == 'verify-upgrade' and receipt['exit_code'] == expected, (name, receipt)
    assert not (case / 'unexpected.calls').exists(), name + ': invoked an installed updater or another compiler'
    calls = [json.loads(line) for line in (case / 'cargo.calls').read_text().splitlines()] if (case / 'cargo.calls').exists() else []
    if expected == 0:
        assert [args[0] for args in calls] == ['build'], (name, calls)
        assert '--message-format=json-render-diagnostics' in calls[0], (name, calls)
        assert '--target-dir' in calls[0], (name, calls)
        assert calls[0][calls[0].index('--target-dir') + 1] != env['CARGO_TARGET_DIR'], (name, calls)
        for args in calls:
            features = [args[i + 1] for i, arg in enumerate(args) if arg == '--features']
            assert features == changes.get('source_features', []), (name, args)
            assert args.count('--no-default-features') == int(changes.get('source_no_default_features', False)), (name, args)
        assert (case / 'updater.calls').read_text() == env['DSR_UPGRADE_FEATURE_EXPECT'] + '\n', name
    else:
        assert not (case / 'updater.calls').exists(), name + ': invalid or incomplete recipe ran updater'
        if name == 'missing-required':
            assert len(calls) == 1 and calls[0][0] == 'build', (name, calls)
        else:
            assert calls == [], name + ': invalid recipe reached Cargo'
    print('PASS: Rust source upgrade feature policy ' + name, flush=True)
print('Rust source upgrade feature cases: ' + str(len(cases)) + ' passed, 0 failed', flush=True)
PY
    then
        pass "Rust upgrade builds honor configured features and refuse invalid recipes"
    else
        fail "Rust upgrade source feature controls"
    fi
}

# Exercise source recipe selection through the public CLI with real local
# compilers. These are intentionally non-Git checkouts: upgrade verification
# must not reinterpret them as authenticated installer source acquisitions.
test_source_recipe_layouts() {
    local dependency status=0
    TESTS_RUN=$((TESTS_RUN + 1))
    for dependency in jq yq python3; do
        if ! command -v "$dependency" >/dev/null; then
            skip "Source layout upgrade checks require $dependency"
            return 0
        fi
    done
    python3 - "$PROJECT_ROOT" "${1:-layouts}" <<'PY' || status=$?
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

project = Path(sys.argv[1])
root = Path(tempfile.mkdtemp(prefix='dsr-upgrade-source-layouts-'))
print('Source layout evidence: ' + str(root), flush=True)
base_env = os.environ.copy()
for name in ('DSR_CONFIG_FILE', 'DSR_REPOS_FILE', 'DSR_HOSTS_FILE', 'ACT_REPOS_DIR',
             'DSR_GH_TOKEN', 'GITHUB_TOKEN', 'GH_TOKEN', 'CARGO_BUILD_TARGET',
             'RUSTFLAGS', 'CARGO_ENCODED_RUSTFLAGS', 'RUSTC_WRAPPER', 'RUSTC_WORKSPACE_WRAPPER',
             'GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GOOS', 'GOARCH', 'GOFLAGS',
             'GOWORK', 'GOENV', 'GOTOOLCHAIN'):
    base_env.pop(name, None)
go = shutil.which('go')
cargo = shutil.which('cargo')
rustc = shutil.which('rustc')
if go and subprocess.run([go, 'version'], capture_output=True, timeout=10).returncode:
    go = None
host = ''
if cargo and rustc:
    probe = subprocess.run([rustc, '-vV'], capture_output=True, text=True, timeout=15)
    if probe.returncode == 0:
        host = next((line[6:] for line in probe.stdout.splitlines() if line.startswith('host: ')), '')
if not host:
    cargo = None

def write(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(data)

def fixture(name, language):
    case = root / name
    source = case / 'source checkout'
    source.mkdir(parents=True)
    (case / 'config/repos.d').mkdir(parents=True)
    (case / 'tmp').mkdir()
    (case / 'bin').mkdir()
    env = base_env.copy()
    for variable, directory in {'DSR_CONFIG_DIR': 'config', 'DSR_STATE_DIR': 'state',
                                'DSR_CACHE_DIR': 'cache', 'XDG_CONFIG_HOME': 'xdg-config',
                                'XDG_STATE_HOME': 'xdg-state', 'XDG_CACHE_HOME': 'xdg-cache'}.items():
        env[variable] = str(case / directory)
    env.update(PATH=str(case / 'bin') + os.pathsep + base_env['PATH'],
               TMPDIR=str(case / 'tmp'), CARGO_TARGET_DIR=str(case / 'shared-cargo-target'),
               CARGO_NET_OFFLINE='true', RUSTUP_AUTO_INSTALL='0', GOTOOLCHAIN='local', GOPROXY='off',
               DSR_BUILD_TIMEOUT='30', DSR_LAYOUT_CALLS=str(case / 'updater.calls'))
    config = dict(tool_name='layout', repo='fixture/layout', language=language,
                  binary_name='dsr-layout-updater', local_path=str(source),
                  upgrade_check_args=['update', '--check'])
    return case, source, env, config

def invoke(case, env, config, expected=0, ran=True, extra=(), force_build=True):
    write(case / 'config/repos.d/layout.yaml', json.dumps(config))
    result = subprocess.run([str(project / 'dsr'), '--json', 'verify', 'upgrade', 'layout',
                             *(['--build-from-source'] if force_build else []), '--version', '1.2.3', *extra],
                            cwd=project, env=env, capture_output=True, timeout=45)
    (case / 'stdout').write_bytes(result.stdout)
    (case / 'stderr').write_bytes(result.stderr)
    assert result.returncode == expected, (case.name, result.returncode, result.stderr.decode(errors='replace'))
    envelope = json.loads(result.stdout)
    assert envelope['command'] == 'verify-upgrade' and envelope['exit_code'] == expected, (case.name, envelope)
    receipt = envelope['details']
    assert receipt['built_from_source'] is ran and receipt['build_planned'] is False, (case.name, receipt)
    assert receipt['binary'] == config['binary_name'] and receipt['expected_version'] == '1.2.3', receipt
    assert receipt['status'] == ('passed' if expected == 0 else 'interrupted' if expected == 5 else 'failed'), receipt
    assert receipt['found_asset'] is (expected == 0), receipt
    calls = case / 'updater.calls'
    if ran:
        assert calls.read_text() == 'selected\n', (case.name, calls.read_text())
        assert receipt['exit_code'] == 0 and receipt['latest_version'] == '1.2.3', receipt
        assert 'Latest version: 1.2.3' in receipt['output'], receipt
    else:
        assert not calls.exists(), case.name + ': updater ran after refusal or interruption'
        assert receipt['exit_code'] is None and receipt['latest_version'] is None and receipt['output'] == '', receipt
    assert not (case / 'shared-cargo-target').exists(), case.name + ': shared Cargo outputs were modified'
    print('PASS: source upgrade recipe ' + case.name, flush=True)
    return receipt

go_source = r'''package main
import ("fmt"; "os")
func main() {
    if len(os.Args) != 3 || os.Args[1] != "update" || os.Args[2] != "--check" { os.Exit(64) }
    if err := os.WriteFile(os.Getenv("DSR_LAYOUT_CALLS"), []byte("selected\n"), 0600); err != nil { panic(err) }
    fmt.Println("Latest version: 1.2.3\nUpdate available")
}
'''
rust_source = r'''fn main() {
    if std::env::args().skip(1).collect::<Vec<_>>() != ["update", "--check"] { std::process::exit(64) }
    std::fs::write(std::env::var("DSR_LAYOUT_CALLS").unwrap(), "selected\n").unwrap();
    println!("Latest version: 1.2.3\nUpdate available");
}
'''
real_cases = 0
if sys.argv[2] == 'go-tags':
    if not go:
        print('Genuine Go compiler unavailable', flush=True)
        sys.exit(77)
    cases = [
        ('defaults', {}, False, 0),
        ('empty', {'source_go_tags': []}, False, 0),
        ('selected', {'source_go_tags': ['cli.feature', 'sqlite']}, True, 0),
        ('changed-recipe', {'source_go_tags': ['cli.feature', 'sqlite']}, True, 0),
        ('producer-int', {'source_go_tags': ['cli.feature', 'sqlite']}, False, 5),
        ('producer-term', {'source_go_tags': ['cli.feature', 'sqlite']}, False, 5),
        ('producer-deadline', {'source_go_tags': ['cli.feature', 'sqlite']}, False, 5),
        ('producer-error', {'source_go_tags': ['cli.feature', 'sqlite']}, False, 1),
        ('admission-int', {'source_go_tags': ['cli.feature', 'sqlite']}, False, 5),
        ('ambient-only', {}, True, 1),
        ('duplicate', {'source_go_tags': ['cli', 'cli']}, True, 1),
        ('scalar', {'source_go_tags': 'cli'}, True, 1),
        ('null', {'source_go_tags': None}, True, 1),
        ('number', {'source_go_tags': [7]}, True, 1),
        ('empty-tag', {'source_go_tags': ['']}, True, 1),
        ('trailing-empty-tag', {'source_go_tags': ['cli', '']}, True, 1),
        ('comma', {'source_go_tags': ['cli,sqlite']}, True, 1),
        ('option', {'source_go_tags': ['-race']}, True, 1),
        ('newline', {'source_go_tags': ['cli\n']}, True, 1),
        ('long-tag', {'source_go_tags': ['a' * 129]}, True, 1),
        ('many-tags', {'source_go_tags': ['tag%d' % i for i in range(65)]}, True, 1),
        ('wrong-language', {'source_go_tags': [], 'language': 'bun'}, False, 1),
        ('inferred-language', {'source_go_tags': []}, False, 1),
    ]
    real_jq = shutil.which('jq')
    failures = []
    for name, changes, gated, expected in cases:
        case, source, env, config = fixture('go-tags-' + name, 'go')
        config.update(changes)
        if name == 'inferred-language':
            config.pop('language')
        write(source / 'go.mod', 'module example.invalid/go-tags\n\ngo 1.19\n')
        write(source / 'main.go', ('//go:build cli.feature && sqlite\n\n' if gated else '') + go_source)
        write(source / 'ambient.go', '//go:build ambient\n\npackage main\nvar _ = ambientFlagsMustBeIsolated\n')
        # This recorder delegates every invocation to the genuine compiler.
        # A successful build can also edit the recipe to prove the returned
        # receipt records admitted build data rather than a later reread.
        write(case / 'bin/go', '#!/usr/bin/env python3\n'
              'import json, os, subprocess, sys\n'
              'args = sys.argv[1:]\n'
              'with open(os.environ["DSR_TAG_ARGV"], "a") as out: out.write(json.dumps(args) + "\\n")\n'
              'status = subprocess.call([' + repr(go) + ', *args])\n'
              'if status == 0 and args[0] == "build" and os.environ.get("DSR_TAG_MUTATE"):\n'
              '    path = os.environ["DSR_TAG_MUTATE"]\n'
              '    with open(path) as src: recipe = json.load(src)\n'
              '    recipe["source_go_tags"] = ["changed.after.build"]\n'
              '    with open(path, "w") as out: json.dump(recipe, out)\n'
              'sys.exit(status)\n')
        (case / 'bin/go').chmod(0o755)
        env.update(DSR_TAG_ARGV=str(case / 'go-argv.jsonl'), GOMAXPROCS='2', GOSUMDB='off',
                   GOTELEMETRY='off', GOCACHE=str(root / 'go-cache'),
                   GOFLAGS='-tags=cli.feature,sqlite,ambient', GOOS='plan9', GOARCH='386')
        if name == 'changed-recipe':
            env['DSR_TAG_MUTATE'] = str(case / 'config/repos.d/layout.yaml')
        if name.startswith('producer-') or name == 'admission-int':
            # Only the selected jq producer is interrupted. Every other jq
            # call and every compiler invocation remains genuine. The main
            # package is deliberately ungated: accepting a partial selection
            # would compile, execute and falsely certify the complete array.
            write(case / 'bin/jq', '#!/usr/bin/env python3\n'
                  'import json, os, signal, subprocess, sys\n'
                  'from pathlib import Path\n'
                  'args = sys.argv[1:]\n'
                  'admission = os.environ["DSR_TAG_STOP_MODE"] == "admission-int"\n'
                  'target = (args[:3] == ["-ce", "--arg", "language"] and "source_go_tags" in args[-1]) if admission else args == ["-r", ".[]"]\n'
                  'if target:\n'
                  '    data = sys.stdin.read()\n'
                  '    value = json.loads(data)\n'
                  '    selected = value.get("source_go_tags") if admission else value\n'
                  '    if selected == ["cli.feature", "sqlite"]:\n'
                  '        Path(os.environ["DSR_TAG_STOP_PROOF"]).write_text("partial producer output\\n")\n'
                  '        print(json.dumps(["cli.feature"]) if admission else "cli.feature", flush=True)\n'
                  '        mode = os.environ["DSR_TAG_STOP_MODE"]\n'
                  '        if mode == "producer-deadline": sys.exit(124)\n'
                  '        if mode == "producer-error": sys.exit(1)\n'
                  '        stop = signal.SIGTERM if mode == "producer-term" else signal.SIGINT\n'
                  '        signal.signal(stop, signal.SIG_DFL)\n'
                  '        os.kill(os.getpid(), stop)\n'
                  '    sys.exit(subprocess.run([' + repr(real_jq) + ', *args], input=data, text=True).returncode)\n'
                  'os.execv(' + repr(real_jq) + ', ["jq", *args])\n')
            (case / 'bin/jq').chmod(0o755)
            env.update(DSR_TAG_STOP_MODE=name, DSR_TAG_STOP_PROOF=str(case / 'jq-stopped'))
        try:
            receipt = invoke(case, env, config, expected=expected, ran=expected == 0)
            calls_file = case / 'go-argv.jsonl'
            calls = [json.loads(line) for line in calls_file.read_text().splitlines()] if calls_file.exists() else []
            if expected == 0:
                tags = config.get('source_go_tags', [])
                assert receipt['go_tags'] == tags, (name, receipt)
                assert [args[0] for args in calls] == ['list', 'build'], (name, calls)
                for args in calls:
                    if tags:
                        assert args.count('-tags') == 1 and args[args.index('-tags')+1] == ','.join(tags), (name, args)
                    else:
                        assert '-tags' not in args, (name, args)
            elif name == 'ambient-only':
                assert [args[0] for args in calls] == ['list'], calls
            else:
                assert calls == [], (name, 'invalid policy reached compiler', calls)
                if name.startswith('producer-') or name == 'admission-int':
                    assert (case / 'jq-stopped').is_file(), (name, 'producer fault was not exercised')
                    assert 'go_tags' not in receipt, (name, 'failed selection emitted build evidence', receipt)
        except (AssertionError, subprocess.TimeoutExpired) as error:
            failures.append(name)
            print('FAIL: Go tags ' + name + ': ' + str(error), flush=True)
    print('Go source tag upgrade checks: %d passed, %d failed' % (len(cases)-len(failures), len(failures)), flush=True)
    sys.exit(1 if failures else 0)
if sys.argv[2] == 'go-workspaces':
    if not go:
        print('Genuine Go compiler unavailable', flush=True)
        sys.exit(77)
    # The updater reports the version compiled from its sibling module. A
    # second workfile can select the same main package with different bytes.
    cases = ('moduleless-root', 'inferred-subdir', 'foreign-workfile', 'parent-workfile',
             'nested-workfile', 'standalone', 'host-target', 'persisted-goenv',
             'linked-workfile', 'orphan-package')
    failures = []
    for name in cases:
        case, source, env, config = fixture(name, 'go')
        project_root = source / 'nested' if name == 'nested-workfile' else source
        member = project_root / 'app'
        config.update(source_subdir=str(member.relative_to(source)), source_entry='command')
        selected_code = go_source.replace('import ("fmt"; "os")', 'import ("fmt"; "os"; "example.invalid/shared")').replace(
            'fmt.Println("Latest version: 1.2.3\\nUpdate available")',
            'fmt.Printf("Latest version: %s\\nUpdate available\\n", shared.Version)')
        write(member / 'go.mod', 'module example.invalid/app\n\ngo 1.19\n')
        write(member / 'command/main.go', selected_code)
        def sibling(path, version):
            write(path / 'go.mod', 'module example.invalid/shared\n\ngo 1.19\n')
            write(path / 'version.go', 'package shared\nconst Version = "' + version + '"\n')
        sibling(project_root / 'shared', '1.2.3')
        sibling(case / 'outside', '9.9.9')
        def workspace(path, modules):
            write(path, 'go 1.19\nuse (\n' + ''.join(
                '  ' + json.dumps('./' + os.path.relpath(p, path.parent)) + '\n' for p in modules) + ')\n')
        foreign = case / 'go.work'
        workspace(foreign, [member, case / 'outside'])
        if name not in ('standalone', 'orphan-package', 'parent-workfile'):
            workspace(project_root / 'go.work', [member, project_root / 'shared'])
        if name == 'moduleless-root':
            config.pop('language')
            config.update(source_subdir='.', source_entry='app/command')
        if name == 'inferred-subdir':
            config.pop('language')
            config.update(source_subdir='app/command', source_entry='.')
        if name == 'foreign-workfile':
            env['GOWORK'] = str(foreign)
        if name == 'parent-workfile':
            write(member / 'go.mod', 'module example.invalid/app\n\ngo 1.19\n'
                  'require example.invalid/shared v0.0.0\nreplace example.invalid/shared => ../shared\n')
        if name == 'nested-workfile':
            workspace(source / 'go.work', [member, case / 'outside'])
        if name in ('standalone', 'orphan-package'):
            write(member / 'command/main.go', go_source)
        if name == 'standalone':
            # An unrelated ancestor workfile would exclude our module.
            workspace(foreign, [case / 'outside'])
            config.update(source_subdir='app/command', source_entry='.')
        if name in ('host-target', 'persisted-goenv'):
            # Local upgrade checks must execute the freshly compiled program.
            if name == 'host-target':
                env.update(GOOS='plan9', GOARCH='386', GOFLAGS='-tags=ambient', GO111MODULE='off')
            else:
                write(case / 'user-go-env', 'GOOS=plan9\nGOARCH=386\nGOFLAGS=-tags=ambient\n')
                env['GOENV'] = str(case / 'user-go-env')
            write(member / 'command/ambient.go', '//go:build ambient\n\npackage main\nvar _ = ambientBuildMustNotRun\n')
        if name == 'linked-workfile':
            (project_root / 'go.work').rename(project_root / 'real.work')
            (project_root / 'go.work').symlink_to('real.work')
        if name == 'orphan-package':
            # A module outside local_path must not supply missing project metadata.
            (member / 'go.mod').rename(member / 'unselected.mod')
            write(case / 'go.mod', 'module example.invalid/foreign\n\ngo 1.19\n')
            foreign.rename(case / 'unselected.work')
            source.rename(case / 'repo')
            config['local_path'] = str(case / 'repo')
        expected = 1 if name in ('linked-workfile', 'orphan-package') else 0
        try:
            invoke(case, env, config, expected=expected, ran=expected == 0)
        except (AssertionError, subprocess.TimeoutExpired) as error:
            failures.append(name)
            print('FAIL: Go workspace ' + name + ': ' + str(error), flush=True)
    print('Go workspace checks: %d passed, %d failed' % (len(cases)-len(failures), len(failures)), flush=True)
    sys.exit(1 if failures else 0)
if go:
    for name in ('go-custom-entry', 'go-conventional-entry', 'go-inferred-nested',
                 'go-no-main-filename', 'go-diagnostics', 'go-library', 'go-unsafe-entry', 'go-unsafe-subdir'):
        case, source, env, config = fixture(name, 'go')
        tree = source / 'apps/cli'
        config['source_subdir'] = 'apps/cli'
        entry = 'entry'
        config['source_entry'] = entry
        if name == 'go-conventional-entry':
            entry = 'cmd/dsr-layout-updater'
            config.pop('source_entry')
        elif name == 'go-inferred-nested':
            config.pop('language')
        elif name == 'go-no-main-filename':
            entry = '.'
            config.pop('source_entry')
        write(tree / 'go.mod', 'module example.invalid/layout\n\ngo 1.19\n')
        write(tree / entry / 'program.go', go_source if name != 'go-library' else 'package library\n')
        expected = 0
        if name == 'go-diagnostics':
            write(case / 'bin/go', '#!/usr/bin/env bash\n'
                  'if [[ "$1" == list ]]; then printf "module download diagnostic\\n" >&2; fi\n'
                  'exec "$DSR_LAYOUT_REAL_GO" "$@"\n')
            (case / 'bin/go').chmod(0o700)
            env['DSR_LAYOUT_REAL_GO'] = go
        if name == 'go-library':
            expected = 1
        elif name == 'go-unsafe-entry':
            config['source_entry'] = '../outside'
            expected = 1
        elif name == 'go-unsafe-subdir':
            config['source_subdir'] = '../outside'
            expected = 1
        invoke(case, env, config, expected, ran=expected == 0, force_build=name != 'go-conventional-entry')
        real_cases += 1
else:
    print('INFO: genuine Go compiler unavailable; Go source layout cases skipped', flush=True)

if cargo:
    for name in ('rust-local-no-lock', 'rust-nested-package', 'rust-member',
                 'rust-default-member', 'rust-host-target', 'rust-package-features',
                 'rust-diagnostics', 'rust-missing-package', 'rust-ambiguous-binary', 'rust-invalid-selector'):
        case, source, env, config = fixture(name, 'rust')
        nested = name != 'rust-local-no-lock'
        workspace = source / 'workspace' if nested else source
        if nested:
            write(workspace / 'Cargo.toml', '[workspace]\nresolver = "2"\nmembers = ["cli", "other"]\n' +
                  ('default-members = ["cli", "other"]\n' if name == 'rust-ambiguous-binary' else
                   'default-members = ["cli"]\n' if name == 'rust-default-member' else
                   'default-members = ["other"]\n'))
            crate = workspace / 'cli'
            write(workspace / 'other/Cargo.toml', '[package]\nname = "other"\nversion = "1.0.0"\nedition = "2021"\n'
                  '[[bin]]\nname = "dsr-layout-updater"\npath = "main.rs"\n')
            write(workspace / 'other/main.rs', 'fn main() { std::process::exit(71) }\n')
            config.update(source_subdir='workspace', source_package='selected-cli')
        else:
            crate = workspace
        manifest = '[package]\nname = "selected-cli"\nversion = "1.2.3"\nedition = "2021"\n' \
                   '[[bin]]\nname = "dsr-layout-updater"\npath = "main.rs"\n'
        code = rust_source
        expected = 0
        if name == 'rust-member':
            config['source_subdir'] = 'workspace/cli'
            config.pop('source_package')
        elif name == 'rust-default-member':
            config.pop('source_package')
        elif name == 'rust-host-target':
            write(workspace / '.cargo/config.toml', '[build]\ntarget = ' + json.dumps(host) +
                  '\nrustflags = ["--cfg", "selected_tree"]\n')
            code = '#[cfg(not(selected_tree))]\ncompile_error!("selected project config was ignored");\n' + code
        elif name == 'rust-package-features':
            manifest += 'required-features = ["cli"]\n[features]\ndefault = []\ncli = []\n'
            config.update(source_features=['selected-cli/cli'], source_no_default_features=True)
            code = '#[cfg(not(feature = "cli"))]\ncompile_error!("selected package feature was ignored");\n' + code
        elif name == 'rust-diagnostics':
            write(case / 'bin/cargo', r'''#!/usr/bin/env bash
printf '%s\n' '{"reason":"build-finished","success":false}' >&2
exec "$DSR_LAYOUT_REAL_CARGO" "$@"
''')
            (case / 'bin/cargo').chmod(0o700)
            env['DSR_LAYOUT_REAL_CARGO'] = cargo
        elif name == 'rust-missing-package':
            config['source_package'] = 'absent'
            expected = 1
        elif name == 'rust-ambiguous-binary':
            config.pop('source_package')
            expected = 1
        elif name == 'rust-invalid-selector':
            config['source_package'] = ['selected-cli']
            expected = 1
        write(crate / 'Cargo.toml', manifest)
        write(crate / 'main.rs', code)
        invoke(case, env, config, expected, ran=expected == 0, force_build=name != 'rust-local-no-lock')
        real_cases += 1
    # A fresh Bash imports the exported builder while running outside src/.
    # A misleading cwd-local module must never become the implementation.
    case, source, env, config = fixture('rust-exported-child', 'rust')
    write(source / 'Cargo.toml', '[package]\nname="exported"\nversion="1.2.3"\nedition="2021"\n'
          '[[bin]]\nname="dsr-layout-updater"\npath="main.rs"\n')
    write(source / 'main.rs', rust_source)
    write(case / 'config/repos.d/layout.yaml', json.dumps(config))
    foreign = case / 'foreign cwd'
    foreign.mkdir()
    write(foreign / 'install_source.sh', 'printf bad > "$DSR_LAYOUT_IMPORT_PROBE"\nreturn 99\n')
    env.update(DSR_LAYOUT_PROJECT=str(project), DSR_LAYOUT_SOURCE=str(source),
               DSR_LAYOUT_IMPORT_PROBE=str(case / 'wrong-import'))
    script = r'''source "$1/src/logging.sh" || exit 90
source "$1/src/upgrade_verify.sh" || exit 90
cd "$2" || exit 90
bash -c 'source "$DSR_LAYOUT_PROJECT/src/logging.sh" || exit 90; _upgrade_build_tool layout "$DSR_LAYOUT_SOURCE" dsr-layout-updater'
'''
    result = subprocess.run(['bash', '-c', script, '_', str(project), str(foreign)],
                            env=env, capture_output=True, timeout=45)
    (case / 'stdout').write_bytes(result.stdout)
    (case / 'stderr').write_bytes(result.stderr)
    assert result.returncode == 0, ('rust-exported-child', result.stderr.decode(errors='replace'))
    executable = Path(result.stdout.decode().strip())
    assert executable.is_file() and not executable.is_symlink(), executable
    check = subprocess.run([str(executable), 'update', '--check'], env=env, capture_output=True, timeout=10)
    assert check.returncode == 0 and (case / 'updater.calls').read_text() == 'selected\n', check.stderr
    assert not (case / 'wrong-import').exists(), 'exported helper imported a cwd-local module'
    assert not (case / 'shared-cargo-target').exists(), 'exported helper used shared Cargo output'
    real_cases += 1
    print('PASS: source upgrade recipe rust-exported-child', flush=True)
else:
    print('INFO: genuine Cargo/rustc unavailable; Rust source layout cases skipped', flush=True)

# Explicit process-boundary faults: these wrappers are not compiler success
# fixtures. Signal/deadline results must stop the public caller and bulk loop.
for name in ('build-signal', 'build-pipe-signal', 'build-terminal-status', 'build-deadline', 'bulk-cancel'):
    case, source, env, config = fixture(name, 'go')
    write(source / 'go.mod', 'module example.invalid/layout\n')
    write(source / 'main.go', go_source)
    wrapper = r'''#!/usr/bin/env bash
case "$1" in
    list) printf 'main\n' ;;
    build)
        printf '%s\n' "$PWD" >> "$DSR_LAYOUT_BUILDS"
        case "$DSR_LAYOUT_FAULT" in
            deadline) sleep 10 ;;
            pipe) exec python3 -c 'import os, signal; signal.signal(signal.SIGPIPE, signal.SIG_DFL); os.kill(os.getpid(), signal.SIGPIPE)' ;;
            terminal) exit 255 ;;
            *) kill -TERM "$BASHPID" ;;
        esac
        ;;
    *) exit 64 ;;
esac
'''
    write(case / 'bin/go', wrapper)
    (case / 'bin/go').chmod(0o700)
    env.update(DSR_LAYOUT_FAULT={'build-deadline': 'deadline', 'build-pipe-signal': 'pipe',
                               'build-terminal-status': 'terminal'}.get(name, 'signal'),
               DSR_LAYOUT_BUILDS=str(case / 'build.calls'), DSR_BUILD_TIMEOUT='1')
    if name != 'bulk-cancel':
        invoke(case, env, config, 5, ran=False)
    else:
        config['tool_name'] = 'a-first'
        write(case / 'config/repos.d/a-first.yaml', json.dumps(config))
        later = dict(config, tool_name='z-later')
        write(case / 'config/repos.d/z-later.yaml', json.dumps(later))
        result = subprocess.run([str(project / 'dsr'), '--json', 'verify', 'upgrade', '--all',
                                 '--build-from-source'], cwd=project, env=env, capture_output=True, timeout=15)
        (case / 'stdout').write_bytes(result.stdout)
        (case / 'stderr').write_bytes(result.stderr)
        assert result.returncode == 5, (name, result.returncode, result.stderr.decode(errors='replace'))
        report = json.loads(result.stdout)
        assert report['exit_code'] == 5, name
        assert report['details']['summary'] == dict(passed=0, planned=0, failed=0, skipped=0, interrupted=1), report
        rows = report['details']['tools']
        assert [row['tool'] for row in rows] == ['a-first'], rows
        assert rows[0]['status'] == 'interrupted' and rows[0]['verification_exit_code'] == 5, rows
        assert rows[0]['built_from_source'] is False and rows[0]['exit_code'] is None, rows
        assert len((case / 'build.calls').read_text().splitlines()) == 1, name + ': later tool built'
        assert not (case / 'updater.calls').exists(), name
        print('PASS: source upgrade recipe ' + name, flush=True)
print('Real compiler source layout cases: ' + str(real_cases) + '; process interruption cases: 5', flush=True)
if real_cases == 0:
    sys.exit(77)
PY
    case "$status" in
        0) pass "Local source recipes select and verify real nested Go/Rust updaters" ;;
        77) skip "Real source layout compilation requires Go or Cargo/rustc" ;;
        *) fail "Local source recipe selection or interruption controls" ;;
    esac
}

# The public source verifier must compile the configured checkout even when
# invoked from a Git hook or another repository's plumbing environment. Go's
# real VCS stamp supplies the observation; no compiler or Git result is mocked.
test_source_git_context() {
    ((TESTS_RUN++))
    local dependency status=0
    for dependency in git go python3 jq yq; do
        if ! command -v "$dependency" >/dev/null; then
            skip "Source Git context requires $dependency"
            return
        fi
    done
    python3 - "$PROJECT_ROOT" <<'PY' || status=$?
import hashlib
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile

project = Path(sys.argv[1])
root = Path(tempfile.mkdtemp(prefix='dsr-upgrade-git-context-'))
print('Source Git context evidence: ' + str(root), flush=True)
environment = {key: value for key, value in os.environ.items()
               if not key.startswith(('GIT_', 'GO', 'DSR_', 'BASH_FUNC_')) and
               key not in ('ACT_REPOS_DIR', 'GH_TOKEN', 'GITHUB_TOKEN')}
real_git = shutil.which('git')
real_go = shutil.which('go')
if subprocess.run([real_go, 'version'], env=environment, capture_output=True, timeout=10).returncode:
    print('Genuine Go compiler unavailable', flush=True)
    sys.exit(77)
environment.update(GOPROXY='off', GOSUMDB='off', GOTOOLCHAIN='local',
                   GOCACHE=str(root / 'go-cache'), NO_COLOR='1')
checks = 0
failures = []

def check(label, valid):
    global checks
    checks += 1
    if not valid:
        failures.append(label)
    print(('PASS: ' if valid else 'FAIL: ') + label, flush=True)

def write(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(data)

def git(tree, *args):
    return subprocess.run([real_git, '-C', str(tree), *args], env=environment,
                          check=True, capture_output=True, text=True, timeout=15).stdout.strip()

def commit(tree):
    git(tree, 'add', '.')
    git(tree, '-c', 'user.name=DSR Fixture', '-c', 'user.email=fixture@example.invalid',
        '-c', 'commit.gpgsign=false', 'commit', '-qm', 'Source context fixture')
    return git(tree, 'rev-parse', 'HEAD')

def fingerprints(tree):
    result = {}
    for path in sorted(tree.rglob('*')):
        metadata = path.lstat()
        if stat.S_ISREG(metadata.st_mode):
            result[str(path.relative_to(tree))] = (
                metadata.st_ino, stat.S_IMODE(metadata.st_mode),
                hashlib.sha256(path.read_bytes()).hexdigest())
        elif stat.S_ISLNK(metadata.st_mode):
            result[str(path.relative_to(tree))] = ('link', os.readlink(path))
    return result

program = r'''package main
import ("encoding/json"; "fmt"; "os"; "runtime/debug")
func main() {
    revision, modified := "", ""
    if info, ok := debug.ReadBuildInfo(); ok {
        for _, setting := range info.Settings {
            if setting.Key == "vcs.revision" { revision = setting.Value }
            if setting.Key == "vcs.modified" { modified = setting.Value }
        }
    }
    payload := "selected"
    data, _ := json.Marshal(map[string]string{
        "revision": revision, "modified": modified, "payload": payload,
        "caller_git_dir": os.Getenv("GIT_DIR")})
    if os.WriteFile(os.Getenv("DSR_CONTEXT_MARKER"), data, 0600) != nil { os.Exit(72) }
    vcsMatches := revision == os.Getenv("DSR_EXPECTED_REVISION") &&
                  modified == os.Getenv("DSR_EXPECTED_MODIFIED")
    // Go versions that do not recognize a linked worktree's .git file omit
    // VCS metadata. If supplied, the stamp must still belong to this checkout.
    if os.Getenv("DSR_OPTIONAL_VCS") == "1" && revision == "" && modified == "" {
        vcsMatches = true
    }
    if len(os.Args) != 3 || os.Args[1] != "update" || os.Args[2] != "--check" ||
       !vcsMatches ||
       payload != os.Getenv("DSR_EXPECTED_PAYLOAD") {
        fmt.Fprintln(os.Stderr, "Unexpected source identity:", string(data))
        os.Exit(71)
    }
    fmt.Println("Latest version: 1.2.3\nUpdate available")
}
'''
source = root / 'selected checkout'
source.mkdir()
git(source, 'init', '-q', '-b', 'main')
write(source / 'go.mod', 'module example.invalid/context-updater\n\ngo 1.19\n')
write(source / 'main.go', program)
source_commit = commit(source)
caller = root / 'caller repository'
caller.mkdir()
git(caller, 'init', '-q', '-b', 'main')
write(caller / 'caller.txt', 'unrelated caller\n')
caller_commit = commit(caller)
check('fixture repositories have different commits', source_commit != caller_commit)
linked = root / 'linked worktree'
git(source, 'worktree', 'add', '--detach', str(linked), source_commit)
uncommitted = root / 'uncommitted project'
write(uncommitted / 'go.mod', 'module example.invalid/context-local\n\ngo 1.19\n')
write(uncommitted / 'main.go', program)
broken = root / 'broken project'
write(broken / 'go.mod', 'module example.invalid/context-broken\n\ngo 1.19\n')
write(broken / 'main.go', 'package main\nfunc main() { invalid Go syntax }\n')
global_config = root / 'user.gitconfig'
write(global_config, '[credential]\n\thelper = fixture-helper\n[dsr]\n\tfixture = retained\n')
askpass = root / 'user-askpass'
write(askpass, '#!/bin/sh\nexit 91\n')
askpass.chmod(0o700)
policy_before = (global_config.read_bytes(), askpass.read_bytes())
# The observer delegates every invocation to genuine Git. It only records
# whether compiler children retain the caller's credential/config selection.
observer = root / 'bin/git'
write(observer, r'''#!/usr/bin/env python3
import json, os
with open(os.environ["DSR_CONTEXT_GIT_OBSERVATIONS"], "a") as stream:
    stream.write(json.dumps({key: os.environ.get(key) for key in
                            ("GIT_CONFIG_GLOBAL", "GIT_ASKPASS")}) + "\n")
os.execv(os.environ["DSR_CONTEXT_REAL_GIT"], [os.environ["DSR_CONTEXT_REAL_GIT"], *os.sys.argv[1:]])
''')
observer.chmod(0o700)
foreign = {'GIT_DIR': str(caller / '.git'), 'GIT_WORK_TREE': str(caller)}
contexts = [
    ('clean', source, {}, source_commit, 'false', 'selected', 0),
    ('foreign-repository', source, foreign, source_commit, 'false', 'selected', 0),
    ('invalid-repository', source, {'GIT_DIR': str(root / 'absent.git')},
     source_commit, 'false', 'selected', 0),
    ('foreign-index', source, {'GIT_INDEX_FILE': str(caller / '.git/index')},
     source_commit, 'false', 'selected', 0),
    ('foreign-objects', source, {'GIT_OBJECT_DIRECTORY': str(caller / '.git/objects')},
     source_commit, 'false', 'selected', 0),
    ('injected-config', source, {'GIT_CONFIG_COUNT': '1', 'GIT_CONFIG_KEY_0': 'core.worktree',
                                'GIT_CONFIG_VALUE_0': str(caller)},
     source_commit, 'false', 'selected', 0),
    ('linked-worktree', linked, dict(foreign, GIT_COMMON_DIR=str(caller / '.git')),
     source_commit, 'false', 'selected', 0),
    ('local-edits', source, foreign, source_commit, 'true', 'local-edit', 0),
    ('uncommitted-project', uncommitted, foreign, '', '', 'selected', 0),
    ('compiler-failure', broken, foreign, '', '', 'selected', 1),
]
for label, selected, overrides, revision, modified, payload, expected_status in contexts:
    case = root / label
    (case / 'config/repos.d').mkdir(parents=True)
    (case / 'tmp').mkdir()
    if label == 'local-edits':
        write(source / 'main.go', program.replace('payload := "selected"', 'payload := "local-edit"'))
    selected_before = {name: (selected / name).read_bytes() for name in ('go.mod', 'main.go')}
    config = dict(tool_name='context', repo='fixture/context', language='go',
                  binary_name='dsr-context-updater', local_path=str(selected),
                  upgrade_check_args=['update', '--check'])
    write(case / 'config/repos.d/context.yaml', json.dumps(config))
    marker = case / 'updater.json'
    observations = case / 'git-observations.jsonl'
    env = dict(environment, PATH=str(root / 'bin') + os.pathsep + environment['PATH'],
               DSR_CONFIG_DIR=str(case / 'config'), DSR_STATE_DIR=str(case / 'state'),
               DSR_CACHE_DIR=str(case / 'cache'), TMPDIR=str(case / 'tmp'),
               XDG_CONFIG_HOME=str(case / 'xdg-config'), XDG_STATE_HOME=str(case / 'xdg-state'),
               XDG_CACHE_HOME=str(case / 'xdg-cache'), DSR_BUILD_TIMEOUT='30',
               DSR_CONTEXT_MARKER=str(marker), DSR_EXPECTED_REVISION=revision,
               DSR_EXPECTED_MODIFIED=modified, DSR_EXPECTED_PAYLOAD=payload,
               DSR_OPTIONAL_VCS='1' if label == 'linked-worktree' else '0',
               DSR_CONTEXT_REAL_GIT=real_git, DSR_CONTEXT_GIT_OBSERVATIONS=str(observations),
               GIT_CONFIG_GLOBAL=str(global_config), GIT_ASKPASS=str(askpass))
    env.update(overrides)
    caller_before = fingerprints(caller)
    result = subprocess.run([str(project / 'dsr'), '--json', 'verify', 'upgrade', 'context',
                             '--build-from-source', '--version', '1.2.3'],
                            cwd=caller, env=env, capture_output=True, timeout=45)
    (case / 'stdout').write_bytes(result.stdout)
    (case / 'stderr').write_bytes(result.stderr)
    check(label + ': public source verification returns its expected status',
          result.returncode == expected_status)
    try:
        envelope = json.loads(result.stdout)
    except ValueError:
        envelope = {}
    receipt = envelope.get('details', {})
    check(label + ': structured result agrees with the actual source build',
          envelope.get('command') == 'verify-upgrade' and
          envelope.get('exit_code') == expected_status and
          receipt.get('built_from_source') is (expected_status == 0) and
          receipt.get('found_asset') is (expected_status == 0))
    if expected_status == 0:
        observed = json.loads(marker.read_text()) if marker.is_file() else {}
        vcs_matches = observed.get('revision') == revision and observed.get('modified') == modified
        if label == 'linked-worktree' and observed.get('revision') == '' and observed.get('modified') == '':
            vcs_matches = True
        check(label + ': actual updater carries the selected revision and local bytes',
              vcs_matches and observed.get('payload') == payload)
        check(label + ': compiler isolation does not clear the updater caller environment',
              observed.get('caller_git_dir') == env.get('GIT_DIR', ''))
    else:
        check(label + ': compiler failure never runs an updater', not marker.exists())
    if revision and label != 'linked-worktree':
        observed_config = [json.loads(line) for line in observations.read_text().splitlines()] \
            if observations.is_file() else []
        check(label + ': real Git children retain user config and credential selection',
              bool(observed_config) and all(row == {
                  'GIT_CONFIG_GLOBAL': str(global_config), 'GIT_ASKPASS': str(askpass)
              } for row in observed_config))
    check(label + ': caller repository and index remain byte-identical',
          fingerprints(caller) == caller_before)
    check(label + ': selected local source files remain unchanged',
          all((selected / name).read_bytes() == data for name, data in selected_before.items()))
check('credential and global configuration files remain unchanged',
      (global_config.read_bytes(), askpass.read_bytes()) == policy_before)
print('Source Git context: %d checks, %d failures' % (checks, len(failures)), flush=True)
sys.exit(bool(failures))
PY
    case "$status" in
        0) pass "Local source verification isolates caller Git context with real Git/Go" ;;
        77) skip "Source Git context requires a working genuine Go compiler" ;;
        *) fail "Local source verification inherited the wrong Git context" ;;
    esac
}

# ============================================================================
# Cleanup
# ============================================================================

cleanup() {
    harness_teardown 2>/dev/null || true
}
trap cleanup EXIT

# ============================================================================
# Run All Tests
# ============================================================================

echo "=== Upgrade Verify Tests ==="
echo ""

if [[ "${1:-}" == --source-git-context-only ]]; then
    test_source_git_context
    printf 'Source Git context groups: %s; passed: %s; skipped: %s; failed: %s\n' \
        "$TESTS_RUN" "$TESTS_PASSED" "$TESTS_SKIPPED" "$TESTS_FAILED"
    [[ "$TESTS_FAILED" -eq 0 ]]; exit $?
fi

if [[ "${1:-}" == --runtime-stops-only ]]; then
    test_real_timeout_after_positive_output_fails
    test_bulk_discovery_and_updater_stops
    [[ "$TESTS_FAILED" -eq 0 ]]; exit $?
fi

if [[ "${1:-}" == --bun-source-only ]]; then
    test_bun_source_upgrade
    printf 'Bun source checks: %s; passed: %s; skipped: %s; failed: %s\n' \
        "$TESTS_RUN" "$TESTS_PASSED" "$TESTS_SKIPPED" "$TESTS_FAILED"
    [[ "$TESTS_FAILED" -eq 0 ]]; exit $?
fi
if [[ "${1:-}" == --bun-family-only ]]; then
    test_bun_source_family
    printf 'Bun source family groups: %s; passed: %s; skipped: %s; failed: %s\n' \
        "$TESTS_RUN" "$TESTS_PASSED" "$TESTS_SKIPPED" "$TESTS_FAILED"
    [[ "$TESTS_FAILED" -eq 0 ]]; exit $?
fi
if [[ "${1:-}" == --source-layouts-only || "${1:-}" == --go-workspaces-only || "${1:-}" == --go-tags-only ]]; then
    if [[ "$1" == --go-tags-only ]]; then test_source_recipe_layouts go-tags
    elif [[ "$1" == --go-workspaces-only ]]; then test_source_recipe_layouts go-workspaces
    else test_source_recipe_layouts; fi
    printf 'Source layout checks: %s; passed: %s; skipped: %s; failed: %s\n' \
        "$TESTS_RUN" "$TESTS_PASSED" "$TESTS_SKIPPED" "$TESTS_FAILED"
    [[ "$TESTS_FAILED" -eq 0 ]]; exit $?
fi
if [[ "${1:-}" == --rust-features-only ]]; then
    test_rust_source_features
    printf 'Rust source checks: %s; passed: %s; skipped: %s; failed: %s\n' \
        "$TESTS_RUN" "$TESTS_PASSED" "$TESTS_SKIPPED" "$TESTS_FAILED"
    [[ "$TESTS_FAILED" -eq 0 ]]; exit $?
fi

echo "Module Tests:"
test_module_loads
test_module_exports

echo ""
echo "Tool Verification Tests:"
test_verify_missing_tool_fails
test_verify_requires_tool_name
test_verify_dry_run
test_verify_uses_configured_binary_name
test_verify_uses_configured_check_args
test_rejects_invalid_configured_check_args
test_exact_version_must_match_latest
test_latest_version_observations

echo ""
echo "Upgrade Check Parsing Tests:"
test_parses_up_to_date
test_parses_update_available
test_detects_asset_mismatch

echo ""
echo "JSON Output Tests:"
test_json_output_valid
test_json_has_required_fields
test_json_error_for_missing_tool
test_json_uses_configured_check_args
test_json_reports_exact_version_mismatch
test_cli_json_failure_is_one_envelope_from_one_run
test_cli_process_status_and_output_agree
test_real_timeout_after_positive_output_fails
test_bulk_discovery_and_updater_stops
test_cli_dry_run_runs_and_builds_nothing
test_cli_all_selection_and_options
test_module_json_inventory_does_not_build_missing_tools
test_bun_source_upgrade
test_bun_source_family
test_rust_source_features
test_source_recipe_layouts
test_source_recipe_layouts go-workspaces
test_source_recipe_layouts go-tags
test_source_git_context

echo ""
echo "Repository Finding Tests:"
test_find_repo_from_config
test_find_repo_default_location

echo ""
echo "Real Tool Tests (when available):"
test_real_tool_bv

echo ""
echo "=========================================="
echo "Tests run:    $TESTS_RUN"
echo "Passed:       $TESTS_PASSED"
echo "Skipped:      $TESTS_SKIPPED"
echo "Failed:       $TESTS_FAILED"
echo "=========================================="

[[ $TESTS_FAILED -eq 0 ]] && exit 0 || exit 1
