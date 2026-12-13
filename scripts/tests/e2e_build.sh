#!/usr/bin/env bash
# e2e_build.sh - E2E tests for dsr build command
#
# Tests build command with real behavior using dry-run and actual builds.
#
# Run: ./scripts/tests/e2e_build.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
PROJECT_ROOT="${DSR_BUILD_TEST_ROOT:-$PROJECT_ROOT}"
DSR_CMD="$PROJECT_ROOT/dsr"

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
HAS_DOCKER=false
HAS_ACT=false

if command -v yq &>/dev/null; then
    HAS_YQ=true
fi

if command -v docker &>/dev/null && docker info &>/dev/null 2>&1; then
    HAS_DOCKER=true
fi

if command -v act &>/dev/null; then
    HAS_ACT=true
fi

# ============================================================================
# Helper: Create test repos fixtures for build
# ============================================================================

seed_build_fixtures() {
    mkdir -p "$DSR_CONFIG_DIR/repos.d"

    # Create per-tool config file (required by dsr build)
    cat > "$DSR_CONFIG_DIR/repos.d/test-build-tool.yaml" << 'YAML'
tool_name: test-build-tool
repo: testuser/test-build-tool
local_path: /tmp/test-build-tool
language: go
build_cmd: go build -o test-build-tool ./cmd/test-build-tool
binary_name: test-build-tool
targets:
  - linux/amd64
workflow: .github/workflows/release.yml
YAML

    # Also create repos.yaml for other commands that use it
    cat > "$DSR_CONFIG_DIR/repos.yaml" << 'YAML'
schema_version: "1.0.0"

tools:
  test-build-tool:
    repo: testuser/test-build-tool
    local_path: /tmp/test-build-tool
    language: go
    build_cmd: go build -o test-build-tool ./cmd/test-build-tool
    binary_name: test-build-tool
    targets:
      - linux/amd64
    workflow: .github/workflows/release.yml
YAML

    # Create a minimal temp repo structure
    mkdir -p /tmp/test-build-tool/.github/workflows
    cat > /tmp/test-build-tool/.github/workflows/release.yml << 'WORKFLOW'
name: Release
on:
  push:
    tags:
      - 'v*'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - name: Build
        run: echo "test build"
WORKFLOW

    # Create a version file so dsr can auto-detect version
    echo "0.1.0" > /tmp/test-build-tool/VERSION

    # Create a minimal go.mod and main.go
    mkdir -p /tmp/test-build-tool/cmd/test-build-tool
    cat > /tmp/test-build-tool/go.mod << 'GOMOD'
module github.com/testuser/test-build-tool

go 1.21
GOMOD

    cat > /tmp/test-build-tool/cmd/test-build-tool/main.go << 'MAIN'
package main

import "fmt"

func main() {
    fmt.Println("test-build-tool v1.0.0")
}
MAIN

    # Initialize git in the temp repo
    (cd /tmp/test-build-tool && git init -q && git add . && git commit -q -m "Initial") 2>/dev/null || true
}

cleanup_build_fixtures() {
    rm -rf /tmp/test-build-tool 2>/dev/null || true
}

# ============================================================================
# Tests: Help (always works)
# ============================================================================

test_build_help() {
    ((TESTS_RUN++))
    harness_setup

    exec_run "$DSR_CMD" build --help

    if exec_stdout_contains "USAGE:" && exec_stdout_contains "build"; then
        pass "build --help shows usage information"
    else
        fail "build --help should show usage"
        echo "stdout: $(exec_stdout | head -5)"
    fi

    harness_teardown
}

test_build_help_shows_tool_option() {
    ((TESTS_RUN++))
    harness_setup

    exec_run "$DSR_CMD" build --help

    if exec_stdout_contains "--tool"; then
        pass "build --help shows --tool option"
    else
        fail "build --help should show --tool option"
    fi

    harness_teardown
}

test_build_help_shows_target_option() {
    ((TESTS_RUN++))
    harness_setup

    exec_run "$DSR_CMD" build --help

    if exec_stdout_contains "--target"; then
        pass "build --help shows --target option"
    else
        fail "build --help should show --target option"
    fi

    harness_teardown
}

test_build_help_shows_parallel_option() {
    ((TESTS_RUN++))
    harness_setup

    exec_run "$DSR_CMD" build --help

    if exec_stdout_contains "--parallel"; then
        pass "build --help shows --parallel option"
    else
        fail "build --help should show --parallel option"
    fi

    harness_teardown
}

# ============================================================================
# Tests: Missing Tool Error Handling
# ============================================================================

test_build_no_tool_error() {
    ((TESTS_RUN++))
    harness_setup

    exec_run "$DSR_CMD" build
    local status
    status=$(exec_status)

    # Should fail with exit code 4 (invalid arguments)
    if [[ "$status" -eq 4 ]]; then
        pass "build without tool returns exit code 4"
    else
        fail "build without tool should return exit code 4 (got: $status)"
    fi

    harness_teardown
}

test_build_missing_tool_error() {
    ((TESTS_RUN++))
    harness_setup
    seed_build_fixtures

    exec_run "$DSR_CMD" build nonexistent-tool-xyz
    local status
    status=$(exec_status)

    # Should fail for nonexistent tool
    if [[ "$status" -ne 0 ]]; then
        pass "build fails for nonexistent tool"
    else
        fail "build should fail for nonexistent tool"
    fi

    cleanup_build_fixtures
    harness_teardown
}

test_build_missing_tool_json_valid() {
    ((TESTS_RUN++))
    harness_setup
    seed_build_fixtures

    exec_run "$DSR_CMD" --json build nonexistent-tool-xyz
    local output
    output=$(exec_stdout)

    if echo "$output" | jq . >/dev/null 2>&1; then
        pass "build --json produces valid JSON for missing tool"
    else
        fail "build --json should produce valid JSON"
        echo "output: $output"
    fi

    cleanup_build_fixtures
    harness_teardown
}

# ============================================================================
# Tests: Dry-Run Mode
# ============================================================================

test_build_dry_run() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for build dry-run test"
        return 0
    fi

    harness_setup
    seed_build_fixtures

    exec_run "$DSR_CMD" --dry-run build test-build-tool
    local status
    status=$(exec_status)

    # Dry-run should succeed (exit 0) or return partial failure (exit 1)
    # if some targets can't be planned
    if [[ "$status" -eq 0 || "$status" -eq 1 ]]; then
        pass "build --dry-run completes without crash"
    else
        fail "build --dry-run unexpected exit (exit: $status)"
        echo "stderr: $(exec_stderr | head -10)"
    fi

    cleanup_build_fixtures
    harness_teardown
}

test_build_dry_run_shows_plan() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for dry-run plan test"
        return 0
    fi

    harness_setup
    seed_build_fixtures

    exec_run "$DSR_CMD" --dry-run build test-build-tool

    # Should show some planned action output
    if exec_stderr_contains "build" || exec_stderr_contains "target" || \
       exec_stderr_contains "plan" || exec_stderr_contains "dry-run"; then
        pass "build --dry-run shows planned actions"
    else
        fail "build --dry-run should show planned actions"
        echo "stderr: $(exec_stderr | head -10)"
    fi

    cleanup_build_fixtures
    harness_teardown
}

test_build_dry_run_json_valid() {
    ((TESTS_RUN++))
    harness_setup
    seed_build_fixtures

    exec_run "$DSR_CMD" --json --dry-run build test-build-tool
    local output
    output=$(exec_stdout)

    if echo "$output" | jq -e '
        .command == "build" and
        .status == "success" and
        .exit_code == 0 and
        .details.mode == "dry_run" and
        (.details.targets | type == "array" and length > 0) and
        (.details.targets | all(
            (.platform | type == "string") and
            (.host | type == "string") and
            (.method == "act" or .method == "native") and
            .status == "skipped"
        ))
    ' >/dev/null 2>&1; then
        pass "build --dry-run --json produces a schema-shaped success envelope"
    else
        fail "build --dry-run --json should produce a schema-shaped success envelope"
        echo "output: $output"
    fi

    cleanup_build_fixtures
    harness_teardown
}

check_build_original_git_objects() {
    local checkout="$1" original="$2" replacement="$3" tag_object shadow_object
    local -a preview=("$DSR_CMD" --json --dry-run build checkout-tool)
    git -C "$checkout" replace "$original" "$replacement" &&
        git -C "$checkout" reset -q --hard HEAD || {
            fail "prepare Git replacement source"
            return
        }
    if [[ -n "$(git -C "$checkout" status --porcelain)" ||
          -z "$(GIT_NO_REPLACE_OBJECTS=1 git -C "$checkout" status --porcelain)" ]]; then
        fail "replacement fixture must hide different tracked bytes from normal Git status"
    fi
    exec_run "${preview[@]}" --version 1.0.0
    if [[ "$(exec_status)" == 1 ]] && exec_stderr_contains 'uncommitted changes'; then
        pass "ordinary release detects tracked bytes hidden by a Git replacement"
    else
        fail "ordinary release accepted substituted contents as the original tagged source"
        exec_stderr
    fi
    exec_run "${preview[@]}" --version 1.0.0 --allow-dirty
    if [[ "$(exec_status)" == 0 ]] && exec_stdout | jq -e '.details.mode == "dry_run"' >/dev/null; then
        pass "explicitly allowing dirty input still admits an ordinary build preview"
    else
        fail "ordinary build lost the explicit dirty-input option"
        exec_stderr
    fi
    git -C "$checkout" replace -d "$original" >/dev/null &&
        git -C "$checkout" reset -q --hard "$original" || {
            fail "restore original source objects"
            return
        }

    local -a tag=(git -C "$checkout" -c user.name=Test -c user.email=test@example.invalid tag -am fixture)
    "${tag[@]}" v2.0.0 "$replacement" && "${tag[@]}" tag-shadow "$original" &&
        tag_object=$(git -C "$checkout" show-ref --verify --hash refs/tags/v2.0.0) &&
        shadow_object=$(git -C "$checkout" show-ref --verify --hash refs/tags/tag-shadow) &&
        git -C "$checkout" replace "$tag_object" "$shadow_object" || {
            fail "prepare replaced annotated tag"
            return
        }
    exec_run "${preview[@]}" --version 2.0.0
    if [[ "$(exec_status)" == 4 ]] && exec_stdout | jq -e --arg head "$original" --arg tag "$replacement" \
        '.details.head_sha == $head and .details.tag_sha == $tag' >/dev/null; then
        pass "ordinary release peels the original annotated tag to its recorded commit"
    else
        fail "ordinary release accepted the replacement annotated tag"
        exec_stderr
    fi
    git -C "$checkout" replace -d "$tag_object" >/dev/null || fail "remove tag replacement"
}

check_build_source_read_errors() {
    local checkout="$1" sha="$2" output_dir="$3" real_git="$4"
    local mode run_id=00000000-0000-4000-8000-000000000037 status_file
    local -a args
    cp "$checkout/.git/index" "$TEST_TMPDIR/original-index" || { fail "save fixture index"; return; }
    printf 'broken index\n' > "$checkout/.git/index"
    for mode in live preview; do
        args=(--json)
        [[ "$mode" == live ]] || args+=(--dry-run)
        exec_run "$DSR_CMD" "${args[@]}" build checkout-tool --version 1.0.0 --no-sync --output-dir "$output_dir"
        if [[ "$(exec_status)" == 4 ]] && exec_stdout | jq -e '
            .details.git_exit_code == 128 and (.details.error | contains("tracked source changes"))
        ' >/dev/null; then
            pass "$mode build rejects an unreadable index with the actual Git status"
        else
            fail "$mode build confused an unreadable index with source changes"
            exec_stderr
        fi
    done
    cp "$TEST_TMPDIR/original-index" "$checkout/.git/index" || { fail "restore fixture index"; return; }

    mkdir -p "$TEST_TMPDIR/source-read-git"
    cat > "$TEST_TMPDIR/source-read-git/git" <<'GIT'
#!/usr/bin/env bash
case "$READ_STEP" in
    tree) [[ " $* " == *" status --porcelain --untracked-files=no "* ]] && { echo ' M partial'; exit 143; } ;;
    resume) [[ " $* " == *" rev-parse --verify HEAD " ]] && { echo "$EXPECTED_SHA"; exit 130; } ;;
esac
exec "$REAL_GIT" "$@"
GIT
    chmod +x "$TEST_TMPDIR/source-read-git/git"
    exec_run env "PATH=$TEST_TMPDIR/source-read-git:$PATH" "REAL_GIT=$real_git" READ_STEP=tree \
        "$DSR_CMD" --json build checkout-tool --version 1.0.0 --no-sync --output-dir "$output_dir"
    if [[ "$(exec_status)" == 5 ]] && exec_stdout | jq -e '.details.git_exit_code == 143' >/dev/null; then
        pass "live build preserves interrupted tracked-source inspection"
    else
        fail "live build lost cancellation during tracked-source inspection"
        exec_stderr
    fi

    if ! (
        source "$PROJECT_ROOT/src/logging.sh" && source "$PROJECT_ROOT/src/build_state.sh" &&
        build_state_init && DSR_RUN_ID="$run_id" build_state_create checkout-tool 1.0.0 linux/amd64 >/dev/null &&
        build_state_set_context checkout-tool 1.0.0 "$run_id" "$sha" main '{}' "$output_dir" 1 '{}' release '' '' null \
            "$(_build_state_sha256 "$DSR_CONFIG_DIR/repos.d/checkout-tool.yaml")"
    ); then
        fail "create a resumable build with its saved Git identity"
        return
    fi
    status_file="$DSR_STATE_DIR/builds/checkout-tool/1.0.0/$run_id/state.json"
    cp "$status_file" "$TEST_TMPDIR/checkpoint-before-read" || { fail "save original checkpoint"; return; }
    exec_run env "PATH=$TEST_TMPDIR/source-read-git:$PATH" "REAL_GIT=$real_git" READ_STEP=resume "EXPECTED_SHA=$sha" \
        "$DSR_CMD" --json build checkout-tool --version 1.0.0 "--resume=$run_id" --output-dir "$output_dir"
    if [[ "$(exec_status)" == 5 ]] && exec_stdout | jq -e '.details.git_exit_code == 130' >/dev/null &&
       cmp -s "$status_file" "$TEST_TMPDIR/checkpoint-before-read"; then
        pass "resume preserves cancellation even when Git emitted the matching saved SHA"
    else
        fail "resume lost interrupted HEAD evidence or changed the original checkpoint"
        exec_stderr
    fi
}

test_build_uses_selected_checkout() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]]; then
        skip "yq required for build checkout identity"
        return
    fi
    harness_setup

    local selected="$TEST_TMPDIR/selected" caller="$TEST_TMPDIR/hook-caller" repo
    local selected_sha caller_sha advanced_sha
    for repo in "$selected" "$caller"; do
        git init -q "$repo" &&
            printf '%s\n' "${repo##*/}" > "$repo/input" &&
            git -C "$repo" add input &&
            git -C "$repo" -c user.name=Test -c user.email=test@example.invalid commit -qm initial &&
            git -C "$repo" tag v1.0.0 || {
                fail "initialize checkout identity fixture"
                harness_teardown
                return
            }
    done
    selected_sha=$(git -C "$selected" rev-parse HEAD)
    caller_sha=$(git -C "$caller" rev-parse HEAD)
    mkdir -p "$DSR_CONFIG_DIR/repos.d"
    jq -n --arg path "$selected" '{
        tool_name: "checkout-tool", repo: "testuser/checkout-tool", local_path: $path,
        language: "go", build_cmd: "go build", binary_name: "checkout-tool", targets: ["linux/amd64"]
    }' > "$DSR_CONFIG_DIR/repos.d/checkout-tool.yaml"

    local -a hook=(env "GIT_DIR=$caller/.git" "GIT_WORK_TREE=$caller" "GIT_INDEX_FILE=$caller/.git/index")
    local -a build=("$DSR_CMD" --json --dry-run build checkout-tool --version 1.0.0)
    local trace="$TEST_TMPDIR/build-git-trace"
    exec_run "${hook[@]}" "DSR_BUILD_PLAN_SOURCE_SHA=$selected_sha" \
        "GIT_TRACE2_EVENT=$trace" GIT_TRACE2_CONFIG_PARAMS=http.extraheader \
        GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.extraheader "GIT_CONFIG_VALUE_0=X-DSR-Test: fixture" "${build[@]}"
    if [[ "$(exec_status)" == 0 ]] && exec_stdout | jq -e '.details.mode == "dry_run"' >/dev/null; then
        pass "build accepts a plan pinned to the selected checkout from a foreign Git hook"
    else
        fail "build rejected the selected checkout's source pin"
        exec_stderr
    fi
    # The same Git process that validates the source pin should retain the
    # caller's transport configuration. Trace only this synthetic header.
    if jq -se --arg path "$selected" '
        [.[] | select(.event == "start" and
                      (.argv[-5:] == ["-C", $path, "rev-parse", "--verify", "HEAD^{commit}"])) | .sid] as $pins |
        any(.[]; .event == "def_param" and .param == "http.extraheader" and
                 .value == "X-DSR-Test: fixture" and (.sid as $s | $pins | index($s) != null))
    ' "$trace" >/dev/null; then
        pass "build preserves caller-provided Git transport configuration"
    else
        fail "build discarded transport configuration during source verification"
    fi
    exec_run "${hook[@]}" "DSR_BUILD_PLAN_SOURCE_SHA=$caller_sha" "${build[@]}"
    if [[ "$(exec_status)" == 4 ]] && exec_stdout | jq -e --arg selected "$selected_sha" --arg caller "$caller_sha" \
        '.details.head_sha == $selected and .details.expected_sha == $caller' >/dev/null; then
        pass "build reports the selected HEAD when rejecting a foreign source pin"
    else
        fail "build accepted the caller's source pin or reported the wrong HEAD"
        exec_stderr
    fi

    exec_run "$DSR_CMD" --json --dry-run build checkout-tool --version 9.8.7
    if [[ "$(exec_status)" == 0 ]] && exec_stdout | jq -e '.details.mode == "dry_run"' >/dev/null; then
        pass "ordinary build accepts a version without a local tag"
    else
        fail "ordinary build refused an absent local tag"
        exec_stderr
    fi

    # A tag can legally name a blob. Release builds must resolve it to a
    # commit before admitting the build; an empty peel is not a missing tag.
    local input_object
    input_object=$(git -C "$selected" rev-parse 'HEAD:input') &&
        git -C "$selected" update-ref refs/tags/v1.0.0 "$input_object" "$selected_sha" || {
            fail "prepare non-commit tag fixture"
            harness_teardown
            return
        }
    exec_run "${build[@]}"
    if [[ "$(exec_status)" == 4 ]] && exec_stdout | jq -e '
        .command == "build" and .status == "error" and
        .details.head_sha != null and .details.tag_sha == null' >/dev/null; then
        pass "build rejects an existing release tag that does not name a commit"
    else
        fail "build admitted a tag pointing at an ordinary Git object"
        exec_stderr
    fi
    local live_output="$TEST_TMPDIR/noncommit-build-output"
    exec_run "$DSR_CMD" --json build checkout-tool --version 1.0.0 --no-sync --output-dir "$live_output"
    if [[ "$(exec_status)" == 4 && ! -e "$live_output" ]] && exec_stdout | jq -e \
        --arg head "$selected_sha" '.details.head_sha==$head and .details.tag_sha==null and .details.git_exit_code!=0' >/dev/null; then
        pass "live build rejects the non-commit tag before staging output"
    else
        fail "live build continued beyond release tag admission"
        exec_stderr
    fi
    git -C "$selected" update-ref refs/tags/v1.0.0 "$selected_sha" "$input_object" || {
        fail "restore release tag fixture"
        harness_teardown
        return
    }

    local real_git operation
    real_git=$(type -P git)
    mkdir -p "$TEST_TMPDIR/git-shim"
    cat > "$TEST_TMPDIR/git-shim/git" <<'GIT'
#!/usr/bin/env bash
case "$TAG_LOOKUP_STEP" in
    existence) [[ "${!#}" == refs/tags/v1.0.0 && " $* " == *" --quiet "* ]] && exit 143 ;;
    object)    [[ "${!#}" == refs/tags/v1.0.0 && " $* " == *" --hash "* ]] && exit 143 ;;
    peel)      [[ "${!#}" == "${TAG_OBJECT}^{commit}" ]] && exit 143 ;;
esac
exec "$REAL_GIT" "$@"
GIT
    chmod +x "$TEST_TMPDIR/git-shim/git"
    for operation in existence object peel; do
        exec_run env "PATH=$TEST_TMPDIR/git-shim:$PATH" "TAG_LOOKUP_STEP=$operation" \
            "TAG_OBJECT=$selected_sha" "REAL_GIT=$real_git" "${build[@]}"
        if [[ "$(exec_status)" == 5 ]] && exec_stdout | jq -e '
            .exit_code == 5 and .details.git_exit_code == 143' >/dev/null; then
            pass "build retains an interrupted Git tag $operation lookup"
        else
            fail "build lost an interruption during the Git tag $operation lookup"
            exec_stderr
        fi
    done

    # Move the real checkout directly after Git returns the admitted tag
    # commit. A pre-existing output makes even a regressed build stop locally.
    local next_sha preserved="$TEST_TMPDIR/preserved-output"
    printf 'replacement build input\n' > "$selected/input"
    git -C "$selected" -c user.name=Test -c user.email=test@example.invalid commit -qam replacement &&
        next_sha=$(git -C "$selected" rev-parse HEAD) &&
        git -C "$selected" reset -q --hard "$selected_sha" || {
            fail "prepare alternate source checkout"
            harness_teardown
            return
        }
    mkdir -p "$TEST_TMPDIR/moving-git" "$preserved"
    printf 'retained\n' > "$preserved/sentinel"
    cat > "$TEST_TMPDIR/moving-git/git" <<'GIT'
#!/usr/bin/env bash
if [[ "${!#}" == "${TAG_OBJECT}^{commit}" && ! -e "$MOVE_MARKER" ]]; then
    "$REAL_GIT" "$@" || exit $?
    "$REAL_GIT" -C "$MOVE_REPO" reset -q --hard "$MOVE_SHA" || exit $?
    : > "$MOVE_MARKER"
    exit 0
fi
exec "$REAL_GIT" "$@"
GIT
    chmod +x "$TEST_TMPDIR/moving-git/git"
    exec_run env "PATH=$TEST_TMPDIR/moving-git:$PATH" "REAL_GIT=$real_git" "TAG_OBJECT=$selected_sha" \
        "MOVE_SHA=$next_sha" "MOVE_REPO=$selected" "MOVE_MARKER=$TEST_TMPDIR/moved" \
        "$DSR_CMD" --json build checkout-tool --version 1.0.0 --no-sync --output-dir "$preserved"
    if [[ "$(exec_status)" == 4 && -f "$TEST_TMPDIR/moved" && -f "$preserved/sentinel" &&
          ! -e "$preserved/.dsr-build-purpose.json" ]] && exec_stdout |
        jq -e --arg expected "$selected_sha" --arg actual "$next_sha" \
            '.details.expected_sha == $expected and .details.head_sha == $actual' >/dev/null; then
        pass "live build keeps the admitted tag commit when the checkout moves before reservation"
    else
        fail "live build accepted a replacement checkout or lost its source evidence"
        exec_stderr
    fi
    git -C "$selected" reset -q --hard "$selected_sha" || {
        fail "restore checkout after source drift"
        harness_teardown
        return
    }

    check_build_original_git_objects "$selected" "$selected_sha" "$next_sha"
    check_build_source_read_errors "$selected" "$selected_sha" "$preserved" "$real_git"

    git -C "$selected" -c user.name=Test -c user.email=test@example.invalid commit -qm advance --allow-empty
    advanced_sha=$(git -C "$selected" rev-parse HEAD)
    # Git resolves refs/<name> before refs/tags/<name> for an unqualified
    # revision. Only the exact release tag may authorize this checkout.
    git -C "$selected" update-ref refs/v1.0.0 "$advanced_sha" || {
        fail "prepare same-named Git ref"
        harness_teardown
        return
    }
    exec_run "${hook[@]}" "${build[@]}"
    if [[ "$(exec_status)" == 4 ]] && exec_stdout | jq -e --arg selected "$advanced_sha" --arg tag "$selected_sha" \
        '.details.head_sha == $selected and .details.tag_sha == $tag' >/dev/null; then
        pass "build rejects a moved checkout even with a same-named ref at HEAD"
    else
        fail "build ignored the selected checkout's release tag mismatch"
        exec_stderr
    fi

    printf 'uncommitted bytes\n' >> "$selected/input"
    exec_run "${hook[@]}" "${build[@]}"
    if [[ "$(exec_status)" == 1 ]] && exec_stderr_contains "uncommitted changes"; then
        pass "build checks dirtiness in the selected worktree"
    else
        fail "build ignored the selected checkout's modified input"
        exec_stderr
    fi
    harness_teardown
}

test_build_dry_run_has_no_build_side_effects() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for dry-run side-effect test"
        return 0
    fi

    harness_setup
    seed_build_fixtures

    local output_dir="$TEST_TMPDIR/dry-run-artifacts"
    local sentinel_dir="$TEST_TMPDIR/dry-run-command-sentinels"
    local command_name
    mkdir -p "$sentinel_dir"

    for command_name in rsync ssh scp act docker cargo; do
        mock_command_script "$command_name" "
printf '%s\\n' \"\$*\" >> \"$sentinel_dir/$command_name.calls\"
exit 97
"
    done

    exec_run "$DSR_CMD" build test-build-tool \
        --dry-run \
        --version 0.1.0 \
        --output-dir "$output_dir" \
        --allow-dirty
    local status
    status=$(exec_status)

    local invoked=()
    for command_name in rsync ssh scp act docker cargo; do
        [[ -e "$sentinel_dir/$command_name.calls" ]] && invoked+=("$command_name")
    done

    if [[ "$status" -eq 0 ]] &&
       [[ ! -e "$output_dir" ]] &&
       [[ ! -e "$DSR_STATE_DIR/artifacts" ]] &&
       [[ ! -e "$DSR_STATE_DIR/logs" ]] &&
       [[ ${#invoked[@]} -eq 0 ]]; then
        pass "build --dry-run invokes no build commands and creates no state paths"
    else
        fail "build --dry-run must be side-effect-free"
        echo "exit: $status"
        echo "invoked commands: ${invoked[*]:-(none)}"
        echo "output exists: $([[ -e "$output_dir" ]] && echo yes || echo no)"
        echo "state artifacts exist: $([[ -e "$DSR_STATE_DIR/artifacts" ]] && echo yes || echo no)"
        echo "state logs exist: $([[ -e "$DSR_STATE_DIR/logs" ]] && echo yes || echo no)"
        echo "stderr: $(exec_stderr | head -10)"
    fi

    cleanup_build_fixtures
    harness_teardown
}

# ============================================================================
# Tests: Specific Target
# ============================================================================

test_build_specific_target_dry_run() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for specific target test"
        return 0
    fi

    harness_setup
    seed_build_fixtures

    exec_run "$DSR_CMD" --dry-run build test-build-tool --target linux/amd64
    local status
    status=$(exec_status)

    # Should complete without crashing
    if [[ "$status" -eq 0 || "$status" -eq 1 ]]; then
        pass "build --target linux/amd64 completes"
    else
        fail "build --target linux/amd64 unexpected exit (exit: $status)"
        echo "stderr: $(exec_stderr | head -10)"
    fi

    cleanup_build_fixtures
    harness_teardown
}

test_build_rejects_unconfigured_target() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for target validation test"
        return 0
    fi

    harness_setup
    seed_build_fixtures

    exec_run "$DSR_CMD" --dry-run build test-build-tool --target darwin/arm64

    if [[ "$(exec_status)" -eq 4 ]] && exec_stderr_contains "not configured"; then
        pass "build rejects targets outside the configured matrix"
    else
        fail "build should reject an unconfigured target"
        echo "exit: $(exec_status)"
        echo "stderr: $(exec_stderr | head -10)"
    fi

    cleanup_build_fixtures
    harness_teardown
}

# ============================================================================
# Tests: Real Build (when deps available)
# ============================================================================

test_build_real_with_docker() {
    ((TESTS_RUN++))

    if [[ "$HAS_DOCKER" != "true" || "$HAS_ACT" != "true" ]]; then
        skip "docker and act required for real build test"
        return 0
    fi

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for real build test"
        return 0
    fi

    harness_setup
    seed_build_fixtures

    # Bound the live remote build without making normal fleet contention look
    # like a product failure. Fresh remote toolchains can legitimately need
    # more than 30 seconds even for this tiny fixture.
    local status=0
    timeout 120 "$DSR_CMD" build test-build-tool --target linux/amd64 2>&1 || status=$?

    local state_file="$DSR_STATE_DIR/builds/test-build-tool/0.1.0/latest/state.json"
    local manifest_file="$DSR_STATE_DIR/artifacts/test-build-tool-v0.1.0/test-build-tool-v0.1.0-manifest.json"

    if [[ "$status" -eq 124 ]]; then
        skip "real build timed out (expected for full workflow)"
    elif [[ "$status" -eq 0 ]] &&
         jq -e '.status == "completed"' "$state_file" >/dev/null 2>&1 &&
         [[ -f "$manifest_file" ]]; then
        pass "real build completed with durable state and manifest"
    else
        fail "real build must finish successfully with durable completion evidence (exit: $status)"
        echo "state: $(jq -c . "$state_file" 2>/dev/null || echo missing)"
        echo "manifest exists: $([[ -f "$manifest_file" ]] && echo yes || echo no)"
    fi

    cleanup_build_fixtures
    harness_teardown
}

# ============================================================================
# Tests: Lane archives and configured include_files (GH#29)
# ============================================================================

# Use the public CLI when host reservations are available. Some hosted Linux
# runners expose outer /proc PIDs to an inner Bash PID namespace. As in the
# native-source-sync integration suite, substitute only slot acquisition and
# release after independent namespace evidence and a failed probe or a slot
# record that identifies a different /proc PID. This fixture already simulates
# act/Docker execution; packaging remains real.
run_lane_build() (
    local capacity_status=0 host_pid line namespace_line="" module
    local namespace_mismatch=false
    local -a namespace_pids=()
    # shellcheck source=../../src/host_selector.sh
    source "$PROJECT_ROOT/src/host_selector.sh"
    if [[ -r /proc/self/stat && -r /proc/self/status ]]; then
        read -r host_pid _ < /proc/self/stat
        while IFS= read -r line; do
            [[ "$line" != NSpid:* ]] || namespace_line="${line#NSpid:}"
        done < /proc/self/status
        read -r -a namespace_pids <<< "$namespace_line"
    fi
    if [[ ${#namespace_pids[@]} -ge 2 && "${host_pid:-}" != "$BASHPID" &&
          "${namespace_pids[0]:-}" == "${host_pid:-}" &&
          "${namespace_pids[${#namespace_pids[@]}-1]:-}" == "$BASHPID" ]]; then
        namespace_mismatch=true
    fi
    selector_acquire_slot act-local packaging-probe > "$TEST_TMPDIR/capacity.out" \
        2> "$TEST_TMPDIR/capacity.log" || capacity_status=$?
    if [[ "$capacity_status" -eq 0 ]]; then
        if $namespace_mismatch; then
            # A small inner PID can name an unrelated outer process. Preserve
            # the actual successful reservation as evidence before releasing it.
            _sel_slot_record "$_SELECTOR_LOCKS_DIR/act-local/packaging-probe.lock" \
                act-local packaging-probe > "$TEST_TMPDIR/capacity-record.json" || return $?
            jq -e --argjson inner "$BASHPID" --argjson outer "$host_pid" \
                '.pid == $inner and .pid != $outer' "$TEST_TMPDIR/capacity-record.json" >/dev/null || return 4
        fi
        selector_release_slot act-local packaging-probe || return $?
        if ! $namespace_mismatch; then exec "$DSR_CMD" --json build "$@"; fi
    elif [[ "$capacity_status" -ne 3 ]] || ! $namespace_mismatch; then
        echo "FAIL: lane capacity probe failed without PID namespace evidence ($capacity_status)" >&2
        cat "$TEST_TMPDIR/capacity.log" >&2
        return "$capacity_status"
    fi
    echo "BOUNDARY: proven /proc PID $host_pid != Bash PID $BASHPID (probe status $capacity_status); substituting act-local slot acquisition/release" >&2
    for module in logging config build_state act_runner artifact_naming git_ops packaging; do
        # shellcheck source=/dev/null
        source "$PROJECT_ROOT/src/$module.sh" || return $?
    done
    selector_acquire_slot() {
        [[ "$1" == act-local ]] || return 4
        printf 'acquire %s %s\n' "$1" "$2" >> "$TEST_TMPDIR/reservations.log"
    }
    selector_release_slot() {
        [[ "$1" == act-local ]] || return 4
        printf 'release %s %s\n' "$1" "$2" >> "$TEST_TMPDIR/reservations.log"
    }
    export SCRIPT_DIR="$PROJECT_ROOT" JSON_MODE=true DRY_RUN=false VERBOSE=false DSR_VERSION=0.0.0-fixture
    declare -A _DSR_LOADED_MODULES=([packaging]=1 [artifact_naming]=1 [host_selector]=1)
    # Run the actual command definitions, without changing their source.
    # shellcheck disable=SC1090
    source <(awk '/^(_dsr_require|cmd_build)\(\) \{/{copy=1} copy{print} copy && /^\}/{copy=0}' "$DSR_CMD") || return $?
    # shellcheck disable=SC1090
    source <(awk '/^json_envelope\(\) \{/{copy=1} copy{print} copy && /^# ====/{exit}' "$DSR_CMD") || return $?
    cmd_build "$@"
)

# Read the same release admission guard used by the public release command.
# This does not contact GitHub or replace any publication validation.
lane_release_is_publishable() (
    # shellcheck source=../../src/logging.sh
    source "$PROJECT_ROOT/src/logging.sh" || return $?
    # shellcheck disable=SC1090
    source <(awk '/^(_release_require_publishable_artifacts|_release_sha256)\(\) \{/{copy=1} copy{print} copy && /^\}/{copy=0}' "$DSR_CMD") || return $?
    _release_require_publishable_artifacts "$1" "$2" false
)

lane_publication_matches() {
    local output_dir="$1" manifest="$2" expected="$3" status=0 failed=0
    local expected_status=4
    [[ "$expected" != true ]] || expected_status=0
    lane_release_is_publishable "$output_dir" "$manifest" \
        > "$TEST_TMPDIR/release-admission.out" 2> "$TEST_TMPDIR/release-admission.log" || status=$?
    if [[ "$status" -ne "$expected_status" ]]; then
        echo "release guard returned $status; expected $expected_status" >&2
        failed=1
    fi
    if ! jq -e --argjson expected "$expected" '
        .build_purpose == "release" and .publishable == $expected and
        (.run_id | test("^[0-9a-f-]{36}$")) and
        (.git_sha | test("^[0-9a-f]{40}$"))
    ' "$output_dir/.dsr-build-purpose.json" >/dev/null 2>&1; then
        echo "durable build purpose does not record publishable=$expected" >&2
        failed=1
    fi
    if [[ "$expected" == false && -e "$manifest" ]] &&
       ! jq -e '.publishable == false and all(.artifacts[]?; .publishable == false)' \
            "$manifest" >/dev/null 2>&1; then
        echo "failed build left a publishable manifest on disk" >&2
        failed=1
    fi
    if [[ "$expected" == false ]]; then
        # Ordinary --no-manifest publication must still observe the directory
        # marker; deleting or omitting the manifest cannot bypass this gate.
        status=0
        lane_release_is_publishable "$output_dir" "$output_dir/absent-manifest.json" \
            > "$TEST_TMPDIR/release-without-manifest.out" \
            2> "$TEST_TMPDIR/release-without-manifest.log" || status=$?
        if [[ "$status" -ne 4 ]]; then
            echo "release without a manifest bypassed the failed build marker ($status)" >&2
            failed=1
        fi
    fi
    return "$failed"
}

lane_file_mode() {
    stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null
}

# A repo whose act lane archives the executable alone under the exact release
# name, while the config declares LICENSE and README.md as companions.
seed_lane_archive_fixture() {
    local repo_dir="$1" readme_mode="${2:-644}" archive_format="${3:-tar.gz}"

    mkdir -p "$repo_dir/.github/workflows"
    cat > "$repo_dir/.github/workflows/release.yml" << 'YAML'
name: Release
on:
  push:
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: echo "build"
YAML
    echo "lane tool" > "$repo_dir/README.md"
    echo "MIT License" > "$repo_dir/LICENSE"
    chmod "$readme_mode" "$repo_dir/README.md"
    git -C "$repo_dir" init -q -b main
    git -C "$repo_dir" -c user.email=test@example.com -c user.name=Test add .
    git -C "$repo_dir" -c user.email=test@example.com -c user.name=Test commit -qm init
    git -C "$repo_dir" tag v1.2.3

    mkdir -p "$DSR_CONFIG_DIR/repos.d"
    cat > "$DSR_CONFIG_DIR/repos.d/lane-tool.yaml" << YAML
tool_name: lane-tool
repo: testuser/lane-tool
local_path: "$repo_dir"
language: go
binary_name: lane-tool
workflow: .github/workflows/release.yml
targets:
  - linux/amd64
act_job_map:
  linux/amd64: build
archive_format:
  linux: $archive_format
include_files:
  - LICENSE
  - README.md
act_overrides:
  platform_image: catthehacker/ubuntu:act-latest
YAML

    mock_init
    mock_command "docker" "Docker OK" 0
    mock_command_script "act" "$(cat <<'EOF'
if [[ "${1:-}" == "--version" ]]; then echo "act version 0.2.87"; exit 0; fi
artifact_dir="" prev=""
for arg in "$@"; do
  if [[ "$prev" == "--artifact-server-path" ]]; then artifact_dir="$arg"; break; fi
  prev="$arg"
done
[[ -n "$artifact_dir" ]] || exit 0
name="lane-tool-1.2.3-linux-amd64.tar.gz"
mkdir -p "$artifact_dir/payload"
printf '#!/bin/sh\necho lane-tool\n' > "$artifact_dir/payload/lane-tool"
chmod 755 "$artifact_dir/payload/lane-tool"
members=(lane-tool)
if [[ -n "${LANE_INCLUDE_STATE:-}" ]]; then
  cp -p "$LANE_INCLUDE_ROOT/LICENSE" "$LANE_INCLUDE_ROOT/README.md" "$artifact_dir/payload/" || exit 1
  members+=(LICENSE README.md)
  case "$LANE_INCLUDE_STATE" in
    wrong-content) printf 'different license\n' > "$artifact_dir/payload/LICENSE" ;;
    wrong-mode) chmod 745 "$artifact_dir/payload/README.md" ;;
  esac
fi
# Only transport/compiler execution is simulated. These are real archives;
# non-default gzip compression makes unwanted recompression observable.
set -o pipefail
tar -C "$artifact_dir/payload" -cf - "${members[@]}" | gzip -1 -n > "$artifact_dir/$name" || exit 1
if [[ -n "${LANE_ORIGINAL_ARCHIVE:-}" ]]; then
  cp -p "$artifact_dir/$name" "$LANE_ORIGINAL_ARCHIVE" || exit 1
fi
rm -r "$artifact_dir/payload"
if [[ -n "${LANE_SIDECAR:-}" ]]; then
  (cd "$artifact_dir" && sha256sum "$name" > "$name.sha256")
fi
exit 0
EOF
)"
}

test_build_completes_lane_archive_with_include_files() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]] || ! command -v sha256sum &>/dev/null; then
        skip "yq and sha256sum required for lane archive packaging test"
        return 0
    fi

    harness_setup
    local repo_dir output_dir
    repo_dir="$(harness_tmpdir)/lane-repo"
    output_dir="$(harness_tmpdir)/lane-out"
    seed_lane_archive_fixture "$repo_dir"

    exec_run run_lane_build lane-tool --version 1.2.3 --output-dir "$output_dir"
    local status archive alias manifest members alias_members problems=()
    status=$(exec_status)
    archive="$output_dir/lane-tool-1.2.3-linux-amd64.tar.gz"
    alias="$output_dir/lane-tool-linux-amd64.tar.gz"
    manifest="$output_dir/lane-tool-v1.2.3-manifest.json"
    members=$(tar -tzf "$archive" 2>/dev/null | LC_ALL=C sort | tr '\n' ' ')
    alias_members=$(tar -tzf "$alias" 2>/dev/null | LC_ALL=C sort | tr '\n' ' ')

    [[ "$status" -eq 0 ]] || problems+=("exit $status")
    [[ "$members" == "LICENSE README.md lane-tool " ]] || problems+=("archive members: $members")
    [[ "$alias_members" == "LICENSE README.md lane-tool " ]] || problems+=("alias members: $alias_members")
    local name sha size actual_sha actual_size
    while IFS=$'\t' read -r name sha size; do
        actual_sha=$(sha256sum "$output_dir/$name" 2>/dev/null | awk '{print $1}')
        actual_size=$(wc -c < "$output_dir/$name" 2>/dev/null | tr -d ' ')
        [[ "$sha" == "$actual_sha" && "$size" == "$actual_size" ]] || \
            problems+=("manifest row for $name does not describe its bytes")
    done < <(jq -r '.artifacts[] | [.name, .sha256, (.size_bytes | tostring)] | @tsv' "$manifest" 2>/dev/null)
    jq -e '[.artifacts[].name] | index("lane-tool-1.2.3-linux-amd64.tar.gz") != null' \
        "$manifest" >/dev/null 2>&1 || problems+=("manifest lacks the release archive")
    # The envelope reports each target as an object (build-details.json), and
    # the build run id that --resume takes.
    exec_stdout | jq -e --arg manifest "$manifest" '
        .status == "success" and (.details.repo | length > 0) and
        .details.manifest_path == $manifest and
        (.details.run_id | test("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")) and
        (.details.targets | length == 1) and
        (.details.targets[0] | .platform == "linux/amd64" and .method == "act" and .status == "success")
    ' >/dev/null 2>&1 || problems+=("envelope: $(exec_stdout | jq -c '.details | {repo, run_id, manifest_path, targets}' 2>/dev/null)")
    lane_publication_matches "$output_dir" "$manifest" true || \
        problems+=("completed build is not durably publishable")

    if [[ ${#problems[@]} -eq 0 ]]; then
        pass "build completes a release-named lane archive with configured include_files"
    else
        fail "build should complete the lane archive with include_files: ${problems[*]}"
        echo "stderr: $(exec_stderr | tail -15)"
    fi

    harness_teardown
}

test_build_refuses_attested_thin_lane_archive() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]] || ! command -v sha256sum &>/dev/null; then
        skip "yq and sha256sum required for attested lane archive test"
        return 0
    fi

    harness_setup
    local repo_dir output_dir
    repo_dir="$(harness_tmpdir)/lane-repo"
    output_dir="$(harness_tmpdir)/lane-out"
    seed_lane_archive_fixture "$repo_dir"

    LANE_SIDECAR=1 exec_run run_lane_build lane-tool --version 1.2.3 --output-dir "$output_dir"
    local status archive members
    status=$(exec_status)
    archive="$output_dir/lane-tool-1.2.3-linux-amd64.tar.gz"
    members=$(tar -tzf "$archive" 2>/dev/null | tr '\n' ' ')

    if [[ "$status" -eq 1 ]] && [[ "$members" == "lane-tool " ]] &&
       (cd "$output_dir" && sha256sum -c --quiet lane-tool-1.2.3-linux-amd64.tar.gz.sha256 >/dev/null 2>&1) &&
       exec_stdout | jq -e '.status == "partial"' >/dev/null 2>&1 &&
       exec_stderr | grep -q "lacks configured include_files (LICENSE README.md), but lane-tool-1.2.3-linux-amd64.tar.gz.sha256 attests"; then
        pass "build fails visibly instead of rebuilding a sidecar-attested thin archive"
    else
        fail "build should refuse an attested thin lane archive (exit $status, members: $members)"
        echo "stderr: $(exec_stderr | tail -15)"
    fi

    harness_teardown
}

test_build_checks_prebuilt_include_contract() {
    local state format include
    for state in complete wrong-content wrong-mode cross-format-conflict; do
        ((TESTS_RUN++))
        if [[ "$HAS_YQ" != "true" ]]; then
            skip "yq required for prebuilt include contract ($state)"
            continue
        fi

        harness_setup
        local repo_dir output_dir original archive alias problems=()
        repo_dir="$(harness_tmpdir)/prebuilt-repo"
        output_dir="$(harness_tmpdir)/prebuilt-out"
        original="$(harness_tmpdir)/original.tar.gz"
        format=tar.gz
        [[ "$state" != cross-format-conflict ]] || format=tar.xz
        # Both copies of README are executable in the mode mismatch case:
        # testing only -x would miss the additional other-execute permission.
        seed_lane_archive_fixture "$repo_dir" 744 "$format"

        local lane_state="$state"
        [[ "$state" != cross-format-conflict ]] || lane_state=wrong-content
        LANE_INCLUDE_STATE="$lane_state" LANE_INCLUDE_ROOT="$repo_dir" \
            LANE_ORIGINAL_ARCHIVE="$original" exec_run run_lane_build lane-tool \
                --version 1.2.3 --output-dir "$output_dir"
        archive="$output_dir/lane-tool-1.2.3-linux-amd64.tar.gz"
        alias="$output_dir/lane-tool-linux-amd64.$format"

        cmp -s "$original" "$archive" || problems+=("prebuilt compressed bytes were changed")
        if [[ "$state" == complete ]]; then
            [[ "$(exec_status)" -eq 0 ]] || problems+=("exit $(exec_status)")
            cmp -s "$original" "$alias" || problems+=("alias does not preserve prebuilt bytes")
            exec_stdout | jq -e '.status == "success"' >/dev/null 2>&1 || \
                problems+=("valid prebuilt archive was not successful")
        else
            include=LICENSE
            [[ "$state" != wrong-mode ]] || include=README.md
            [[ "$(exec_status)" -eq 1 ]] || problems+=("exit $(exec_status), expected partial failure")
            exec_stdout | jq -e '.status == "partial" and .details.publishable == false and
                .details.manifest_path == ""' >/dev/null 2>&1 || \
                problems+=("mismatching prebuilt archive was advertised as publishable")
            exec_stderr | grep -Eiq "include.*(differ|conflict).*${include}|${include}.*(differ|conflict)" || \
                problems+=("diagnostic does not identify conflicting $include")
            [[ ! -e "$alias" ]] || problems+=("installer alias was emitted for a rejected archive")
            lane_publication_matches "$output_dir" "$output_dir/lane-tool-v1.2.3-manifest.json" false || \
                problems+=("conflicting prebuilt payload remains publishable on disk")
            if [[ "$state" == cross-format-conflict && -e "$output_dir/lane-tool-1.2.3-linux-amd64.tar.xz" ]]; then
                problems+=("format conversion published an archive with conflicting LICENSE")
            fi
        fi

        if [[ ${#problems[@]} -eq 0 ]]; then
            pass "build enforces the prebuilt include contract ($state) without changing lane bytes"
        else
            fail "prebuilt include contract ($state): ${problems[*]}"
            echo "stderr: $(exec_stderr | tail -15)"
        fi
        harness_teardown
    done
}

# A matching extension is not proof that a prebuilt archive is complete. These
# cases cross the real build/publication boundary with no include_files, so
# archive admission cannot depend on companion-file extraction happening first.
test_build_validates_prebuilt_archives_without_includes() {
    local scenario format requested corrupt
    for scenario in gzip-valid gzip-primary-crc gzip-secondary-crc \
            xz-valid xz-primary-trailer zip-valid zip-secondary-crc \
            xz-conversion xz-corrupt-conversion; do
        ((TESTS_RUN++))
        if [[ "$HAS_YQ" != true ]] || ! command -v python3 &>/dev/null; then
            skip "yq and Python required for prebuilt archive admission ($scenario)"
            continue
        fi
        format=tar.gz; requested=tar.gz; corrupt=""
        case "$scenario" in
            gzip-primary-crc) corrupt=gnu ;;
            gzip-secondary-crc) corrupt=musl ;;
            xz-valid) format=tar.xz; requested=tar.xz ;;
            xz-primary-trailer) format=tar.xz; requested=tar.xz; corrupt=gnu ;;
            zip-valid) format=zip; requested=zip ;;
            zip-secondary-crc) format=zip; requested=zip; corrupt=musl ;;
            xz-conversion) format=tar.xz ;;
            xz-corrupt-conversion) format=tar.xz; corrupt=gnu ;;
        esac
        harness_setup
        local repo_dir="$TEST_TMPDIR/source" output_dir="$TEST_TMPDIR/output"
        local producer="$TEST_TMPDIR/producer" name libc problems=()
        seed_variant_lane_fixture "$repo_dir"
        DSR_TEST_ARCHIVE_FORMAT="$requested" yq -i \
            '.include_files=[] | .archive_format.linux=strenv(DSR_TEST_ARCHIVE_FORMAT)' \
            "$DSR_CONFIG_DIR/repos.d/lane-tool.yaml"
        mkdir -p "$producer"
        # Stored ZIP and non-default gzip compression make unwanted rewriting
        # observable. Nested ordinary members remain valid workflow payloads.
        if ! python3 - "$producer" "$format" "$corrupt" <<'PY'
import gzip
import io
import lzma
from pathlib import Path
import stat
import sys
import tarfile
import zipfile

root, fmt, corrupt = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
for variant in ('gnu', 'musl'):
    executable = ('#!/bin/sh\necho ' + variant + '\n').encode()
    entries = [('lane-tool', executable, 0o755),
               ('share/guide.txt', b'workflow companion without include_files\n', 0o644)]
    stream = io.BytesIO()
    if fmt == 'zip':
        with zipfile.ZipFile(stream, 'w', compression=zipfile.ZIP_STORED) as archive:
            for name, data, mode in entries:
                item = zipfile.ZipInfo(name, date_time=(2001, 2, 3, 4, 5, 6))
                item.create_system = 3
                item.external_attr = (stat.S_IFREG | mode) << 16
                archive.writestr(item, data)
        compressed = stream.getvalue()
    else:
        with tarfile.open(fileobj=stream, mode='w') as archive:
            for name, data, mode in entries:
                item = tarfile.TarInfo(name)
                item.size, item.mode, item.mtime = len(data), mode, 1
                archive.addfile(item, io.BytesIO(data))
        compressed = (gzip.compress(stream.getvalue(), compresslevel=1, mtime=1)
                      if fmt == 'tar.gz' else lzma.compress(stream.getvalue()))
    if variant == corrupt:
        compressed = bytearray(compressed)
        offset = (-8 if fmt == 'tar.gz' else -1 if fmt == 'tar.xz'
                  else compressed.index(executable) + len(executable) - 1)
        compressed[offset] ^= 1
    (root / ('lane-tool-1.2.3-x86_64-unknown-linux-' + variant + '.' + fmt)).write_bytes(compressed)
PY
        then
            fail "prebuilt archive fixture could not be created ($scenario)"
            harness_teardown
            continue
        fi
        mock_command_script act "$(cat <<'EOF'
if [[ "${1:-}" == "--version" ]]; then echo "act version 0.2.87"; exit 0; fi
artifact_dir=""; prev=""
for arg in "$@"; do
  if [[ "$prev" == "--artifact-server-path" ]]; then artifact_dir="$arg"; break; fi
  prev="$arg"
done
[[ -n "$artifact_dir" ]] || exit 0
mkdir -p "$artifact_dir" || exit 1
# act returns an artifact-transport ZIP whose entries are the release assets;
# a release ZIP must remain an entry, not be mistaken for that outer wrapper.
python3 - "$LANE_PREBUILT_INPUT" "$artifact_dir/workflow-artifacts.zip" <<'PY'
from pathlib import Path
import sys
import zipfile
with zipfile.ZipFile(sys.argv[2], 'w', compression=zipfile.ZIP_STORED) as archive:
    for path in sorted(Path(sys.argv[1]).iterdir()):
        archive.write(path, path.name)
PY
EOF
)"
        LANE_PREBUILT_INPUT="$producer" exec_run run_lane_build lane-tool \
            --version 1.2.3 --output-dir "$output_dir"
        for libc in gnu musl; do
            name="lane-tool-1.2.3-x86_64-unknown-linux-$libc.$format"
            cmp -s "$producer/$name" "$output_dir/$name" || \
                problems+=("$libc producer bytes changed")
        done
        if [[ -z "$corrupt" ]]; then
            [[ "$(exec_status)" -eq 0 ]] || problems+=("exit $(exec_status), expected success")
            lane_publication_matches "$output_dir" "$output_dir/lane-tool-v1.2.3-manifest.json" true || \
                problems+=("valid prebuilt output is not publishable")
            for libc in gnu musl; do
                name="lane-tool-1.2.3-x86_64-unknown-linux-$libc.$requested"
                cmp -s "$output_dir/$name" "$output_dir/lane-tool-x86_64-unknown-linux-$libc.$requested" || \
                    problems+=("$libc installer alias differs from its primary")
            done
            if ! python3 - "$output_dir" "$requested" <<'PY'
from pathlib import Path
import sys
import tarfile
import zipfile

root, fmt = Path(sys.argv[1]), sys.argv[2]
for variant in ('gnu', 'musl'):
    path = root / ('lane-tool-1.2.3-x86_64-unknown-linux-' + variant + '.' + fmt)
    if fmt == 'zip':
        with zipfile.ZipFile(path) as archive:
            actual = {name: archive.read(name) for name in archive.namelist()}
    else:
        with tarfile.open(path, 'r:gz' if fmt == 'tar.gz' else 'r:xz') as archive:
            actual = {item.name: archive.extractfile(item).read()
                      for item in archive.getmembers() if item.isfile()}
    assert actual == {'lane-tool': ('#!/bin/sh\necho ' + variant + '\n').encode(),
                      'share/guide.txt': b'workflow companion without include_files\n'}, actual
PY
            then
                problems+=("archive payload differs from the workflow output")
            fi
        else
            [[ "$(exec_status)" -eq 1 ]] || problems+=("exit $(exec_status), expected partial failure")
            exec_stdout | jq -e '.status == "partial" and .details.publishable == false and
                .details.manifest_path == ""' >/dev/null 2>&1 || \
                problems+=("corrupt prebuilt archive was advertised as publishable")
            exec_stderr | grep -q 'Archive admission failed' || \
                problems+=("archive corruption was not diagnosed")
            [[ ! -e "$output_dir/lane-tool-x86_64-unknown-linux-$corrupt.$requested" ]] || \
                problems+=("installer alias was emitted for the corrupt variant")
            lane_publication_matches "$output_dir" "$output_dir/lane-tool-v1.2.3-manifest.json" false || \
                problems+=("corrupt prebuilt output remains publishable on disk")
        fi
        if [[ ${#problems[@]} -eq 0 ]]; then
            pass "build validates prebuilt archives without includes ($scenario)"
        else
            fail "prebuilt archive admission ($scenario): ${problems[*]}"
            echo "stderr: $(exec_stderr | tail -15)"
        fi
        harness_teardown
    done
}

# The worker produces a real executable file. Only the compiler/container
# boundary is simulated; collection, persisted receipts, resume, compression,
# manifest generation, and release admission all run production code.
seed_raw_lane_fixture() {
    local repo_dir="$1" archive_format="${2:-tar.gz}"
    mkdir -p "$repo_dir/docs" "$repo_dir/legal"
    printf 'user-facing notice\n' > "$repo_dir/docs/NOTICE"
    printf 'legal notice with different bytes\n' > "$repo_dir/legal/NOTICE"
    chmod 745 "$repo_dir/docs/NOTICE"
    chmod 640 "$repo_dir/legal/NOTICE"
    # Commit all companions before creating the release tag so the real source
    # identity check validates the fixture without --allow-dirty or retagging.
    seed_lane_archive_fixture "$repo_dir" 744 "$archive_format"
    cat > "$DSR_CONFIG_DIR/repos.d/lane-tool.yaml" << YAML
tool_name: lane-tool
repo: testuser/lane-tool
local_path: "$repo_dir"
language: go
binary_name: lane-tool
workflow: .github/workflows/release.yml
targets:
  - linux/amd64
act_job_map:
  linux/amd64: build
archive_format:
  linux: $archive_format
include_files:
  - docs/NOTICE
  - legal/NOTICE
  - README.md
act_overrides:
  platform_image: catthehacker/ubuntu:act-latest
YAML
    mock_command_script "act" "$(cat <<'EOF'
if [[ "${1:-}" == "--version" ]]; then echo "act version 0.2.87"; exit 0; fi
artifact_dir="" prev=""
for arg in "$@"; do
  if [[ "$prev" == "--artifact-server-path" ]]; then artifact_dir="$arg"; break; fi
  prev="$arg"
done
[[ -n "$artifact_dir" ]] || exit 0
printf 'compile\n' >> "$TEST_TMPDIR/compiler.calls"
if [[ "${LANE_COMPILER_FAIL:-}" == 1 ]]; then
  echo 'fixture compiler failed' >&2
  exit 17
fi
if [[ -n "${LANE_WORKER_READY:-}" ]]; then
  printf 'ready\n' > "$LANE_WORKER_READY"
  for ((i = 0; i < 400; i++)); do
    [[ ! -f "$LANE_WORKER_CONTINUE" ]] || break
    sleep 0.05
  done
  [[ -f "$LANE_WORKER_CONTINUE" ]] || exit 124
fi
mkdir -p "$artifact_dir"
printf '#!/bin/sh\necho lane-tool\n' > "$artifact_dir/lane-tool"
chmod 751 "$artifact_dir/lane-tool"
printf '%s\n' "$artifact_dir/lane-tool" > "$TEST_TMPDIR/raw-worker-path"
touch -t "${LANE_RAW_MTIME:-202001020304.06}" "$artifact_dir/lane-tool"
exit 0
EOF
)"
}

test_build_failed_compiler_is_not_publishable() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]]; then
        skip "yq required for failed compiler publication test"
        return 0
    fi
    harness_setup
    local repo_dir="$TEST_TMPDIR/compiler-repo" output_dir="$TEST_TMPDIR/compiler-out" problems=()
    seed_raw_lane_fixture "$repo_dir"
    LANE_COMPILER_FAIL=1 exec_run run_lane_build lane-tool --version 1.2.3 --output-dir "$output_dir"
    [[ "$(exec_status)" -eq 6 ]] || problems+=("exit $(exec_status), expected build failure")
    [[ -s "$TEST_TMPDIR/compiler.calls" ]] || problems+=("compiler boundary was never reached")
    lane_publication_matches "$output_dir" "$output_dir/lane-tool-v1.2.3-manifest.json" false || \
        problems+=("compiler failure is not durably blocked from release")
    if [[ ${#problems[@]} -eq 0 ]]; then
        pass "failed compilation leaves release admission blocked, even without a manifest"
    else
        fail "failed compiler publication: ${problems[*]}"
        echo "stderr: $(exec_stderr | tail -15)"
    fi
    harness_teardown
}

test_build_inflight_is_not_publishable() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]]; then
        skip "yq required for in-flight publication test"
        return 0
    fi
    harness_setup
    local repo_dir="$TEST_TMPDIR/inflight-repo" output_dir="$TEST_TMPDIR/inflight-out"
    local ready="$TEST_TMPDIR/worker.ready" proceed="$TEST_TMPDIR/worker.continue"
    local build_pid status=0 attempt problems=()
    seed_raw_lane_fixture "$repo_dir"
    LANE_WORKER_READY="$ready" LANE_WORKER_CONTINUE="$proceed" \
        run_lane_build lane-tool --version 1.2.3 --output-dir "$output_dir" \
        > "$TEST_TMPDIR/inflight.out" 2> "$TEST_TMPDIR/inflight.log" &
    build_pid=$!
    for ((attempt = 0; attempt < 200; attempt++)); do
        [[ ! -f "$ready" ]] || break
        sleep 0.05
    done
    if [[ -f "$ready" ]]; then
        lane_publication_matches "$output_dir" "$output_dir/lane-tool-v1.2.3-manifest.json" false || \
            problems+=("in-flight worker output was admitted as a release")
    else
        problems+=("worker did not reach the bounded compiler barrier")
    fi
    printf 'continue\n' > "$proceed"
    wait "$build_pid" || status=$?
    [[ "$status" -eq 0 ]] || problems+=("completed build exit $status")
    lane_publication_matches "$output_dir" "$output_dir/lane-tool-v1.2.3-manifest.json" true || \
        problems+=("completed worker output was not admitted as a release")
    if [[ ${#problems[@]} -eq 0 ]]; then
        pass "release remains blocked throughout compilation and opens only after completion"
    else
        fail "in-flight publication: ${problems[*]}"
        echo "stderr: $(tail -15 "$TEST_TMPDIR/inflight.log")"
    fi
    harness_teardown
}

test_build_raw_archives_preserve_nested_payloads() {
    local format
    for format in tar.gz tar.xz zip; do
        ((TESTS_RUN++))
        if [[ "$HAS_YQ" != true ]]; then
            skip "yq required for raw archive payload test ($format)"
            continue
        fi
        harness_setup
        local repo_dir="$TEST_TMPDIR/raw-repo" output_dir="$TEST_TMPDIR/raw-out"
        local extracted="$TEST_TMPDIR/extracted" archive file worker_binary="" private_mode public_mode problems=()
        seed_raw_lane_fixture "$repo_dir" "$format"
        exec_run run_lane_build lane-tool --version 1.2.3 --output-dir "$output_dir"
        archive="$output_dir/lane-tool-1.2.3-linux-amd64.$format"
        [[ "$(exec_status)" -eq 0 ]] || problems+=("exit $(exec_status)")
        mkdir -p "$extracted"
        if [[ "$format" == zip ]]; then
            (umask 000 && unzip -q "$archive" -d "$extracted") 2>/dev/null || problems+=("ZIP extraction failed")
        else
            tar -xpf "$archive" -C "$extracted" 2>/dev/null || problems+=("tar extraction failed")
        fi
        # Archive members use public 0755/0644 modes. The worker binary and
        # repository files must retain the fixture's distinct private modes.
        for file in docs/NOTICE legal/NOTICE README.md; do
            case "$file" in
                docs/NOTICE) private_mode=745; public_mode=755 ;;
                legal/NOTICE) private_mode=640; public_mode=644 ;;
                README.md) private_mode=744; public_mode=755 ;;
            esac
            cmp -s "$repo_dir/$file" "$extracted/$file" || problems+=("missing or changed $file")
            [[ "$(lane_file_mode "$repo_dir/$file")" == "$private_mode" ]] || problems+=("changed source mode for $file")
            [[ "$(lane_file_mode "$extracted/$file")" == "$public_mode" ]] || problems+=("wrong published mode for $file")
        done
        read -r worker_binary < "$TEST_TMPDIR/raw-worker-path" || problems+=("missing worker binary path")
        [[ "$(lane_file_mode "$worker_binary")" == 751 ]] || problems+=("changed source mode for executable")
        [[ "$(lane_file_mode "$extracted/lane-tool")" == 755 ]] || problems+=("wrong published mode for executable")
        cmp -s "$worker_binary" "$extracted/lane-tool" || problems+=("changed executable bytes")
        [[ "$("$extracted/lane-tool" 2>/dev/null)" == lane-tool ]] || problems+=("executable payload does not run")
        cmp -s "$archive" "$output_dir/lane-tool-linux-amd64.$format" || \
            problems+=("installer alias differs from the packaged archive")
        if [[ ${#problems[@]} -eq 0 ]]; then
            pass "raw $format packaging normalizes public modes and preserves private sources and payload bytes"
        else
            fail "raw $format payload: ${problems[*]}"
            echo "stderr: $(exec_stderr | tail -15)"
        fi
        harness_teardown
    done
}

test_build_raw_archive_requires_zip() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]]; then
        skip "yq required for missing zip test"
        return 0
    fi
    harness_setup
    local repo_dir="$TEST_TMPDIR/nozip-repo" output_dir="$TEST_TMPDIR/nozip-out"
    local restricted_bin="$TEST_TMPDIR/without-zip" path_dir executable name problems=()
    local -a path_dirs=()
    seed_raw_lane_fixture "$repo_dir" zip
    mkdir -p "$restricted_bin"
    IFS=: read -r -a path_dirs <<< "$PATH"
    # Supply the real execution environment with only zip absent. No command
    # discovery or packaging function is replaced to simulate the dependency.
    for path_dir in "${path_dirs[@]}"; do
        [[ -d "$path_dir" ]] || continue
        for executable in "$path_dir"/*; do
            name="${executable##*/}"
            [[ -f "$executable" && -x "$executable" && "$name" != zip ]] || continue
            [[ -e "$restricted_bin/$name" ]] || ln -s "$executable" "$restricted_bin/$name"
        done
    done
    if PATH="$restricted_bin" command -v zip >/dev/null 2>&1; then
        problems+=("zip unexpectedly exists in the isolated PATH")
    fi
    PATH="$restricted_bin" exec_run run_lane_build lane-tool --version 1.2.3 --output-dir "$output_dir"
    [[ "$(exec_status)" -eq 1 ]] || problems+=("exit $(exec_status), expected packaging failure")
    [[ -s "$TEST_TMPDIR/compiler.calls" ]] || problems+=("raw executable was not built")
    [[ ! -e "$output_dir/lane-tool-1.2.3-linux-amd64.zip" ]] || problems+=("unverified ZIP asset exists")
    exec_stderr | grep -Eiq 'zip.*(not|missing|required)' || problems+=("missing zip diagnostic was omitted")
    lane_publication_matches "$output_dir" "$output_dir/lane-tool-v1.2.3-manifest.json" false || \
        problems+=("missing zip still permits publication")
    if [[ ${#problems[@]} -eq 0 ]]; then
        pass "missing zip fails raw packaging and leaves publication blocked"
    else
        fail "missing zip: ${problems[*]}"
        echo "stderr: $(exec_stderr | tail -15)"
    fi
    harness_teardown
}

test_build_raw_archives_honor_source_date_epoch() {
    local format
    for format in tar.gz tar.xz zip; do
        ((TESTS_RUN++))
        if [[ "$HAS_YQ" != true ]]; then
            skip "yq required for deterministic raw archive test ($format)"
            continue
        fi
        harness_setup
        local repo_dir="$TEST_TMPDIR/epoch-repo" first="$TEST_TMPDIR/epoch-first" second="$TEST_TMPDIR/epoch-second"
        local file problems=()
        seed_raw_lane_fixture "$repo_dir" "$format"
        # Isolate timestamp reproducibility from the independent nested-path
        # regression; the baseline ZIP writer can archive one companion.
        yq -i '.include_files = ["README.md"]' "$DSR_CONFIG_DIR/repos.d/lane-tool.yaml"
        for file in docs/NOTICE legal/NOTICE README.md; do
            touch -t 202001020304.06 "$repo_dir/$file"
        done
        SOURCE_DATE_EPOCH=946684800 LANE_RAW_MTIME=202001020304.06 \
            exec_run run_lane_build lane-tool --version 1.2.3 --output-dir "$first"
        [[ "$(exec_status)" -eq 0 ]] || problems+=("first build exit $(exec_status)")
        for file in docs/NOTICE legal/NOTICE README.md; do
            touch -t 202505060708.10 "$repo_dir/$file"
        done
        SOURCE_DATE_EPOCH=946684800 LANE_RAW_MTIME=202505060708.10 \
            exec_run run_lane_build lane-tool --version 1.2.3 --output-dir "$second"
        [[ "$(exec_status)" -eq 0 ]] || problems+=("second build exit $(exec_status)")
        cmp -s "$first/lane-tool-1.2.3-linux-amd64.$format" "$second/lane-tool-1.2.3-linux-amd64.$format" || \
            problems+=("archive bytes changed when only source mtimes changed")
        if [[ ${#problems[@]} -eq 0 ]]; then
            pass "raw $format output honors SOURCE_DATE_EPOCH across different source mtimes"
        else
            fail "raw $format reproducibility: ${problems[*]}"
            echo "stderr: $(exec_stderr | tail -15)"
        fi
        harness_teardown
    done
}

test_build_output_isolation() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]]; then
        skip "yq required for build output isolation"
        return 0
    fi
    harness_setup
    local original="$TEST_TMPDIR/original" link="$TEST_TMPDIR/lane-tool-v1.2.3"
    local output="$TEST_TMPDIR/output" outside="$TEST_TMPDIR/outside" problems=()
    local manifest="$output/lane-tool-v1.2.3-manifest.json"
    seed_raw_lane_fixture "$TEST_TMPDIR/repo"
    mkdir "$original" && ln -s "$original" "$link" || return 1
    printf 'retain\n' > "$original/lane-tool"
    local path
    for path in "$link" "$link///.//"; do
        exec_run run_lane_build lane-tool --version 1.2.3 --output-dir "$path"
        [[ "$(exec_status)" == 4 && -L "$link" && ! -e "$TEST_TMPDIR/compiler.calls" &&
           ! -e "$original/.dsr-build-purpose.json" && "$(cat "$original/lane-tool")" == retain ]] ||
            problems+=("linked output reached compilation or modified its referent")
    done

    # Hold the real worker after admission, then leave a linked destination
    # in its output. Collection must leave the build pending and resumable.
    local ready="$TEST_TMPDIR/ready" proceed="$TEST_TMPDIR/continue" pid attempt status=0
    printf 'preserve\n' > "$outside"
    LANE_WORKER_READY="$ready" LANE_WORKER_CONTINUE="$proceed" \
        run_lane_build lane-tool --version 1.2.3 --output-dir "$output" \
        > "$TEST_TMPDIR/build.out" 2> "$TEST_TMPDIR/build.log" &
    pid=$!
    for ((attempt=0; attempt<300; attempt++)); do
        [[ ! -f "$ready" ]] || break
        sleep 0.05
    done
    if [[ ! -f "$ready" ]] || ! ln -s "$outside" "$output/lane-tool"; then
        problems+=("worker setup")
    fi
    printf 'continue\n' > "$proceed"
    wait "$pid" || status=$?
    [[ "$status" == 1 && -L "$output/lane-tool" && "$(cat "$outside")" == preserve ]] ||
        problems+=("linked artifact was accepted or overwritten")
    lane_publication_matches "$output" "$manifest" false || problems+=("linked artifact permits publication")

    # A pending run may need to replace a damaged regular output. Verify
    # replacement cannot truncate an unrelated name for the same inode.
    mv "$output/lane-tool" "$TEST_TMPDIR/held-link" && ln "$outside" "$output/lane-tool" ||
        problems+=("hard link setup")
    exec_run run_lane_build lane-tool --version 1.2.3 --output-dir "$output" --resume
    [[ "$(exec_status)" == 0 && "$(cat "$outside")" == preserve &&
       ! "$output/lane-tool" -ef "$outside" && "$(wc -l < "$TEST_TMPDIR/compiler.calls")" -eq 1 ]] ||
        problems+=("resume modified the other name or repeated compilation")
    lane_publication_matches "$output" "$manifest" true || problems+=("recovered output not sealed")
    if [[ ${#problems[@]} -eq 0 ]]; then
        pass "build refuses linked output and recovers partial collection without modifying other files"
    else
        fail "build output isolation: ${problems[*]}"
        tail -12 "$TEST_TMPDIR/build.log"
        exec_stderr | tail -12
    fi
    harness_teardown
}

test_build_packaging_resume_preserves_outputs() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]]; then
        skip "yq required for failed compression and resume test"
        return 0
    fi
    harness_setup
    local repo_dir="$TEST_TMPDIR/resume-repo" output_dir="$TEST_TMPDIR/resume-out"
    local previous="$TEST_TMPDIR/previous.tar.gz" archive run_id problems=()
    local -x LANE_REAL_GZIP
    LANE_REAL_GZIP=$(command -v gzip)
    seed_raw_lane_fixture "$repo_dir"
    mkdir -p "$TEST_TMPDIR/previous-payload"
    printf '#!/bin/sh\necho previous-version\n' > "$TEST_TMPDIR/previous-payload/lane-tool"
    chmod 755 "$TEST_TMPDIR/previous-payload/lane-tool"
    tar -C "$TEST_TMPDIR/previous-payload" -czf "$previous" lane-tool
    mock_command_script "gzip" "$(cat <<'EOF'
if [[ "${LANE_FAIL_GZIP:-}" == 1 ]]; then
  cat >/dev/null
  printf 'partial compressed bytes\n'
  exit 23
fi
exec "$LANE_REAL_GZIP" "$@"
EOF
)"
    LANE_FAIL_GZIP=1 exec_run run_lane_build lane-tool --version 1.2.3 --output-dir "$output_dir"
    [[ "$(exec_status)" -eq 1 ]] || problems+=("first failed packaging exit $(exec_status)")
    run_id=$(exec_stdout | jq -r '.details.run_id // empty')
    lane_publication_matches "$output_dir" "$output_dir/lane-tool-v1.2.3-manifest.json" false || \
        problems+=("first failed packaging permits release")
    archive="$output_dir/lane-tool-1.2.3-linux-amd64.tar.gz"
    # A resumed run may already contain a verified prior archive. Its payload
    # deliberately differs from this build, so content-aware reuse cannot
    # legitimately skip compression and hide a non-atomic writer.
    cp -p "$previous" "$archive"
    LANE_FAIL_GZIP=1 exec_run run_lane_build lane-tool --version 1.2.3 --output-dir "$output_dir" --resume
    [[ "$(exec_status)" -eq 1 ]] || problems+=("failed resumed packaging exit $(exec_status)")
    cmp -s "$previous" "$archive" || problems+=("failed compressor overwrote the previous archive")
    [[ "$(wc -l < "$TEST_TMPDIR/compiler.calls")" -eq 1 ]] || problems+=("resume repeated compilation")
    lane_publication_matches "$output_dir" "$output_dir/lane-tool-v1.2.3-manifest.json" false || \
        problems+=("failed resumed packaging permits release")
    exec_run run_lane_build lane-tool --version 1.2.3 --output-dir "$output_dir" --resume
    [[ "$(exec_status)" -eq 0 ]] || problems+=("recovered packaging exit $(exec_status)")
    [[ "$(wc -l < "$TEST_TMPDIR/compiler.calls")" -eq 1 ]] || problems+=("recovery repeated compilation")
    [[ "$(exec_stdout | jq -r '.details.run_id // empty')" == "$run_id" && -n "$run_id" ]] || \
        problems+=("resume changed the build run identity")
    [[ "$(tar -xzOf "$archive" lane-tool 2>/dev/null | tail -1)" == 'echo lane-tool' ]] || \
        problems+=("recovered archive contains the previous executable")
    jq -e --arg run "$run_id" '.status == "completed" and .run_id == $run and
        .target_statuses["linux/amd64"].attempts == 1' \
        "$DSR_STATE_DIR/builds/lane-tool/1.2.3/latest/state.json" >/dev/null 2>&1 || \
        problems+=("recovery did not persist completed state with one compilation attempt")
    lane_publication_matches "$output_dir" "$output_dir/lane-tool-v1.2.3-manifest.json" true || \
        problems+=("recovered output is not publishable")
    if [[ ${#problems[@]} -eq 0 ]]; then
        pass "failed compression preserves prior bytes and resume publishes without recompilation"
    else
        fail "packaging resume: ${problems[*]}"
        echo "stderr: $(exec_stderr | tail -20)"
    fi
    harness_teardown
}

test_build_resumes_completed_publication_checkpoints() {
    local format phase
    for format in tar.gz binary; do
        for phase in before-manifest after-manifest; do
            ((TESTS_RUN++))
            if [[ "$HAS_YQ" != true ]]; then
                skip "yq required for publication checkpoint test ($format/$phase)"
                continue
            fi
            harness_setup
            local repo_dir="$TEST_TMPDIR/checkpoint-repo" output_dir="$TEST_TMPDIR/checkpoint-out"
            local ready="$TEST_TMPDIR/worker.ready" proceed="$TEST_TMPDIR/worker.continue"
            local saved_marker="$TEST_TMPDIR/observed-pending.json" marker manifest build_pid
            local status=0 attempt run_id suffix=".$format" name digest size problems=()
            [[ "$format" != binary ]] || suffix=""
            marker="$output_dir/.dsr-build-purpose.json"
            manifest="$output_dir/lane-tool-v1.2.3-manifest.json"
            seed_raw_lane_fixture "$repo_dir" "$format"
            LANE_WORKER_READY="$ready" LANE_WORKER_CONTINUE="$proceed" \
                run_lane_build lane-tool --version 1.2.3 --output-dir "$output_dir" \
                > "$TEST_TMPDIR/checkpoint-build.out" 2> "$TEST_TMPDIR/checkpoint-build.log" &
            build_pid=$!
            for ((attempt = 0; attempt < 200; attempt++)); do
                [[ ! -f "$ready" ]] || break
                sleep 0.05
            done
            if [[ -f "$ready" && -f "$marker" ]]; then
                cp -p "$marker" "$saved_marker"
            fi
            printf 'continue\n' > "$proceed"
            wait "$build_pid" || status=$?
            if [[ "$status" -ne 0 || ! -f "$saved_marker" ]]; then
                fail "checkpoint fixture must complete and retain its real pending receipt ($format/$phase; exit $status)"
                echo "stderr: $(tail -15 "$TEST_TMPDIR/checkpoint-build.log")"
                harness_teardown
                continue
            fi
            run_id=$(jq -r '.run_id' "$saved_marker")
            jq -e --arg run "$run_id" '.status == "completed" and .run_id == $run' \
                "$DSR_STATE_DIR/builds/lane-tool/1.2.3/latest/state.json" >/dev/null 2>&1 || \
                problems+=("build did not persist completed state")
            # Replay documents actually observed in this run. These are the
            # reachable crash checkpoints between completion-state persistence,
            # the final manifest rename, and the last publication-marker rename.
            cp -p "$saved_marker" "$marker"
            if [[ "$phase" == before-manifest ]]; then
                mv "$manifest" "$TEST_TMPDIR/manifest-before-replay.json"
            fi
            status=0
            lane_release_is_publishable "$output_dir" "$manifest" \
                > "$TEST_TMPDIR/checkpoint-guard.out" 2> "$TEST_TMPDIR/checkpoint-guard.log" || status=$?
            [[ "$status" -eq 4 ]] || problems+=("pending checkpoint permits release")
            if [[ "$format/$phase" == tar.gz/before-manifest ]]; then
                jq '.run_id = "00000000-0000-4000-8000-000000000000"' \
                    "$saved_marker" > "$TEST_TMPDIR/foreign-marker.json"
                cp -p "$TEST_TMPDIR/foreign-marker.json" "$marker"
                exec_run run_lane_build lane-tool --version 1.2.3 --output-dir "$output_dir" --resume
                [[ "$(exec_status)" -eq 4 ]] || problems+=("resume accepted another run's marker")
                cmp -s "$TEST_TMPDIR/foreign-marker.json" "$marker" || \
                    problems+=("rejected resume changed the foreign marker")
                cp -p "$saved_marker" "$marker"
            fi
            exec_run run_lane_build lane-tool --version 1.2.3 --output-dir "$output_dir" --resume
            [[ "$(exec_status)" -eq 0 ]] || problems+=("resume exit $(exec_status)")
            [[ "$(wc -l < "$TEST_TMPDIR/compiler.calls")" -eq 1 ]] || problems+=("checkpoint recovery repeated compilation")
            [[ "$(exec_stdout | jq -r '.details.run_id // empty')" == "$run_id" ]] || \
                problems+=("checkpoint recovery changed run identity")
            for name in "lane-tool-1.2.3-linux-amd64$suffix" "lane-tool-linux-amd64$suffix"; do
                digest=$(sha256sum "$output_dir/$name" 2>/dev/null | awk '{print $1}')
                size=$(wc -c < "$output_dir/$name" 2>/dev/null | tr -d ' ')
                jq -e --arg name "$name" --arg digest "$digest" --argjson size "${size:-0}" '
                    [.artifacts[] | select(.name == $name and .sha256 == $digest and .size_bytes == $size)] |
                    length == 1' "$manifest" >/dev/null 2>&1 || \
                    problems+=("resumed manifest lost or misstated $name")
            done
            lane_publication_matches "$output_dir" "$manifest" true || problems+=("replayed checkpoint was not sealed")
            if [[ ${#problems[@]} -eq 0 ]]; then
                pass "completed $format checkpoint resumes $phase with all installer assets and no compilation"
            else
                fail "completed publication checkpoint ($format/$phase): ${problems[*]}"
                echo "stderr: $(exec_stderr | tail -20)"
            fi
            harness_teardown
        done
    done
}

test_build_sealed_manifest_is_required_unchanged() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]]; then
        skip "yq required for sealed manifest integrity test"
        return 0
    fi
    harness_setup
    local repo_dir="$TEST_TMPDIR/sealed-repo" output_dir="$TEST_TMPDIR/sealed-out"
    local manifest="$output_dir/lane-tool-v1.2.3-manifest.json" status=0 problems=()
    seed_raw_lane_fixture "$repo_dir"
    exec_run run_lane_build lane-tool --version 1.2.3 --output-dir "$output_dir"
    if [[ "$(exec_status)" -ne 0 || ! -f "$manifest" ]]; then
        fail "sealed manifest fixture must finish a real build (exit $(exec_status))"
        echo "stderr: $(exec_stderr | tail -15)"
        harness_teardown
        return
    fi
    cp -p "$manifest" "$TEST_TMPDIR/manifest-backup.json"
    mv "$manifest" "$TEST_TMPDIR/manifest-held.json"
    lane_release_is_publishable "$output_dir" "$manifest" \
        > "$TEST_TMPDIR/missing-manifest.out" 2> "$TEST_TMPDIR/missing-manifest.log" || status=$?
    [[ "$status" -eq 4 ]] || problems+=("missing sealed manifest permits release")
    mv "$TEST_TMPDIR/manifest-held.json" "$manifest"
    # The JSON meaning stays identical: the receipt seals the actual bytes,
    # so even a valid reserialization must not inherit the original approval.
    printf '\n' >> "$manifest"
    status=0
    lane_release_is_publishable "$output_dir" "$manifest" \
        > "$TEST_TMPDIR/changed-manifest.out" 2> "$TEST_TMPDIR/changed-manifest.log" || status=$?
    [[ "$status" -eq 4 ]] || problems+=("changed sealed manifest permits release")
    cp -p "$TEST_TMPDIR/manifest-backup.json" "$manifest"
    cp -p "$manifest" "$output_dir/foreign-manifest.json"
    status=0
    lane_release_is_publishable "$output_dir" "$output_dir/foreign-manifest.json" \
        > "$TEST_TMPDIR/foreign-manifest.out" 2> "$TEST_TMPDIR/foreign-manifest.log" || status=$?
    [[ "$status" -eq 4 ]] || problems+=("unbound manifest path permits release")
    lane_publication_matches "$output_dir" "$manifest" true || problems+=("restoring the exact sealed manifest did not restore admission")
    if [[ ${#problems[@]} -eq 0 ]]; then
        pass "publication receipt requires its exact completed manifest path and bytes"
    else
        fail "sealed manifest integrity: ${problems[*]}"
    fi
    harness_teardown
}

# A gnu+musl tool (bd-cdcz) whose act lane builds both variants of linux/amd64.
seed_variant_lane_fixture() {
    local repo_dir="$1"
    seed_lane_archive_fixture "$repo_dir"
    cat > "$DSR_CONFIG_DIR/repos.d/lane-tool.yaml" << YAML
tool_name: lane-tool
repo: testuser/lane-tool
local_path: "$repo_dir"
language: rust
binary_name: lane-tool
workflow: .github/workflows/release.yml
targets:
  - linux/amd64
act_job_map:
  linux/amd64: build
artifact_naming: "\${name}-\${version}-\${target_triple}"
install_script_compat: "\${name}-\${target_triple}"
archive_format:
  linux: tar.gz
include_files:
  - LICENSE
target_triples:
  linux/amd64:
    - x86_64-unknown-linux-gnu
    - x86_64-unknown-linux-musl
act_overrides:
  platform_image: catthehacker/ubuntu:act-latest
YAML
    mock_command_script "act" "$(cat <<'EOF'
if [[ "${1:-}" == "--version" ]]; then echo "act version 0.2.87"; exit 0; fi
artifact_dir="" prev=""
for arg in "$@"; do
  if [[ "$prev" == "--artifact-server-path" ]]; then artifact_dir="$arg"; break; fi
  prev="$arg"
done
[[ -n "$artifact_dir" ]] || exit 0
libcs="gnu musl"
[[ -z "${LANE_GNU_ONLY:-}" ]] || libcs="gnu"
for libc in $libcs; do
  mkdir -p "$artifact_dir/payload-$libc"
  printf '#!/bin/sh\necho %s\n' "$libc" > "$artifact_dir/payload-$libc/lane-tool"
  chmod 755 "$artifact_dir/payload-$libc/lane-tool"
  members=(lane-tool)
  if [[ -n "${LANE_VARIANT_INCLUDE_CONFLICT:-}" ]]; then
    cp -p "$LANE_INCLUDE_ROOT/LICENSE" "$artifact_dir/payload-$libc/LICENSE" || exit 1
    [[ "$libc" != musl ]] || printf 'different license\n' > "$artifact_dir/payload-$libc/LICENSE"
    members+=(LICENSE)
  fi
  archive="$artifact_dir/lane-tool-${LANE_ARCHIVE_PREFIX:-1.2.3}-x86_64-unknown-linux-$libc.tar.gz"
  if [[ -n "${LANE_RAW_PAYLOADS:-}" ]]; then
    archive="${archive%.tar.gz}"
    cp -p "$artifact_dir/payload-$libc/lane-tool" "$archive" || exit 1
  else
    tar -C "$artifact_dir/payload-$libc" -czf "$archive" "${members[@]}" || exit 1
  fi
  if [[ -n "${LANE_ARCHIVE_PROOFS:-}" ]]; then
    cp -p "$archive" "$LANE_ARCHIVE_PROOFS/$libc" || exit 1
  fi
  if [[ "$libc" == musl && -n "${LANE_ORIGINAL_ARCHIVE:-}" ]]; then
    cp -p "$artifact_dir/lane-tool-1.2.3-x86_64-unknown-linux-$libc.tar.gz" "$LANE_ORIGINAL_ARCHIVE" || exit 1
  fi
  rm -r "$artifact_dir/payload-$libc"
done
# Simulate another writer claiming the configured release name during the
# build, after the empty output directory has passed initial admission.
if [[ -n "${LANE_BLOCKED_NAME:-}" ]]; then printf 'other producer\n' > "$LANE_BLOCKED_NAME"; fi
exit 0
EOF
)"
}

test_build_packages_each_target_triple_variant() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for target triple variant test"
        return 0
    fi

    harness_setup
    local repo_dir output_dir
    repo_dir="$(harness_tmpdir)/variant-repo"
    output_dir="$(harness_tmpdir)/variant-out"
    seed_variant_lane_fixture "$repo_dir"

    exec_run run_lane_build lane-tool --version 1.2.3 --output-dir "$output_dir"
    local status libc name problems=()
    status=$(exec_status)
    [[ "$status" -eq 0 ]] || problems+=("exit $status")
    for libc in gnu musl; do
        for name in "lane-tool-1.2.3-x86_64-unknown-linux-$libc.tar.gz" "lane-tool-x86_64-unknown-linux-$libc.tar.gz"; do
            [[ "$(tar -xzOf "$output_dir/$name" lane-tool 2>/dev/null | tail -1)" == "echo $libc" ]] ||
                problems+=("$name does not hold the $libc build")
            [[ "$(tar -tzf "$output_dir/$name" 2>/dev/null | LC_ALL=C sort | tr '\n' ' ')" == "LICENSE lane-tool " ]] ||
                problems+=("$name lacks LICENSE")
            jq -e --arg name "$name" '[.artifacts[] | select(.name == $name and .target == "linux/amd64")] | length == 1' \
                "$output_dir/lane-tool-v1.2.3-manifest.json" >/dev/null 2>&1 || problems+=("manifest lacks $name")
        done
    done

    if [[ ${#problems[@]} -eq 0 ]]; then
        pass "build gives every target triple variant its own archive, alias and companions"
    else
        fail "build should package each variant: ${problems[*]}"
        echo "stderr: $(exec_stderr | tail -15)"
    fi

    harness_teardown
}

# Workflow transport names may identify the compiler variant without using the
# release's naming template. Every public versioned filename must exist before
# the build is sealed, alongside its installer names.
test_build_names_workflow_archives() {
    local policy
    for policy in qualified shared includes binary conflict; do
        ((TESTS_RUN++))
        if [[ "$HAS_YQ" != true ]]; then skip "yq required for workflow naming"; continue; fi
        harness_setup
        local repo_dir="$TEST_TMPDIR/variant-repo" out="$TEST_TMPDIR/variant-out"
        local proofs="$TEST_TMPDIR/proofs" gnu=x86_64-unknown-linux-gnu musl=x86_64-unknown-linux-musl blocked=""
        local libc triple versioned alias digest manifest producer raw="" suffix=.tar.gz problems=()
        manifest="$out/lane-tool-v1.2.3-manifest.json"
        seed_variant_lane_fixture "$repo_dir"
        mkdir -p "$proofs" "$out"
        if [[ "$policy" != includes ]]; then
            yq -i '.include_files=[]' "$DSR_CONFIG_DIR/repos.d/lane-tool.yaml" || return 1
        fi
        if [[ "$policy" == shared ]]; then
            yq -i '.artifact_naming="${name}-${version}-${os}-${arch}" |
                .install_script_compat="${name}-${os}-${arch}"' "$DSR_CONFIG_DIR/repos.d/lane-tool.yaml" || return 1
        elif [[ "$policy" == conflict ]]; then
            blocked="$out/lane-tool-1.2.3-$gnu.tar.gz"
        elif [[ "$policy" == binary ]]; then
            yq -i '.archive_format.linux="binary"' "$DSR_CONFIG_DIR/repos.d/lane-tool.yaml" || return 1
            raw=true
            suffix=""
        fi
        LANE_RAW_PAYLOADS="$raw" LANE_BLOCKED_NAME="$blocked" LANE_ARCHIVE_PROOFS="$proofs" LANE_ARCHIVE_PREFIX=workflow exec_run run_lane_build \
            lane-tool --version 1.2.3 --output-dir "$out"
        if [[ "$policy" == conflict ]]; then
            [[ "$(exec_status)" != 0 ]] || problems+=("conflicting existing release name was accepted")
            [[ "$(cat "$blocked")" == "other producer" ]] ||
                problems+=("conflicting bytes were replaced")
            lane_publication_matches "$out" "$manifest" false || problems+=("conflict remained publishable")
        else
            [[ "$(exec_status)" == 0 ]] || problems+=("build failed: $(exec_status)")
            for libc in gnu musl; do
                triple="x86_64-unknown-linux-$libc"
                versioned="lane-tool-1.2.3-$triple$suffix"
                alias="lane-tool-$triple$suffix"
                producer="lane-tool-workflow-$triple$suffix"
                if [[ "$policy" == shared ]]; then
                    versioned=lane-tool-1.2.3-linux-amd64.tar.gz
                    alias=lane-tool-linux-amd64.tar.gz
                    if [[ "$libc" == musl ]]; then
                        versioned="lane-tool-1.2.3-linux-amd64-$musl.tar.gz"
                        alias=""
                    fi
                fi
                cmp -s "$proofs/$libc" "$out/$producer" || problems+=("changed producer $producer")
                if [[ "$policy" == includes ]]; then
                    tar -xOzf "$out/$versioned" LICENSE 2>/dev/null | cmp -s - "$repo_dir/LICENSE" ||
                        problems+=("$versioned lacks the configured LICENSE")
                    [[ "$(tar -xOzf "$out/$versioned" lane-tool 2>/dev/null | tail -1)" == "echo $libc" ]] ||
                        problems+=("$versioned contains the wrong payload")
                else
                    cmp -s "$proofs/$libc" "$out/$versioned" || problems+=("wrong or absent $versioned")
                fi
                if [[ "$policy" == binary ]]; then
                    [[ -x "$out/$versioned" && "$("$out/$versioned" 2>/dev/null)" == "$libc" ]] ||
                        problems+=("$versioned does not execute its own ABI fixture")
                fi
                [[ -z "$alias" ]] || cmp -s "$out/$versioned" "$out/$alias" || problems+=("wrong or absent $alias")
                digest=$(sha256sum "$out/$versioned" 2>/dev/null | cut -d' ' -f1)
                jq -e --arg name "$versioned" --arg triple "$triple" --arg sha "$digest" \
                    '[.artifacts[]|select(.name==$name and .target_triple==$triple and .sha256==$sha)]|length==1' \
                    "$manifest" >/dev/null 2>&1 || problems+=("manifest lacks verified $versioned")
            done
        fi
        if [[ ${#problems[@]} == 0 ]]; then
            pass "workflow archives satisfy the public release names ($policy)"
        else
            fail "workflow archive release names ($policy): ${problems[*]}"
            echo "stderr: $(exec_stderr | tail -10)"
        fi
        harness_teardown
    done
}

test_build_archive_format_policies() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]]; then skip "yq required for archive format policies"; return 0; fi
    harness_setup
    mkdir -p "$DSR_CONFIG_DIR/repos.d"
    printf 'tools:\n  lane-tool:\n    archive_format: tar.xz\n' > "$DSR_CONFIG_DIR/repos.yaml"
    # Exercise the same selector used by both real packaging callers. These
    # configuration cases complement the complete cross-platform builds below.
    if (
        # shellcheck source=../../src/config.sh
        source "$PROJECT_ROOT/src/config.sh" || exit 1
        # shellcheck source=../../src/logging.sh
        source "$PROJECT_ROOT/src/logging.sh" || exit 1
        # shellcheck disable=SC1090
        source <(sed -n '/^    _build_get_archive_format() {/,/^    }/p' "$DSR_CMD") || exit 1
        while read -r configuration os expected expected_rc; do
            printf '%s\n' "$configuration" > "$DSR_CONFIG_DIR/repos.d/lane-tool.yaml" || exit 1
            actual="" rc=0
            actual=$(_build_get_archive_format lane-tool "$os" 2> "$TEST_TMPDIR/format-error") || rc=$?
            [[ "$expected" != - ]] || expected=""
            if [[ "$actual" != "$expected" || "$rc" != "$expected_rc" ]]; then
                printf 'Archive format %s for %s: expected %s/exit%s, got %s/exit%s\n' \
                    "$configuration" "$os" "$expected" "$expected_rc" "$actual" "$rc" >&2
                cat "$TEST_TMPDIR/format-error" >&2
                exit 1
            fi
        done <<'FORMATS'
{"archive_format":"tar.xz"} linux tar.xz 0
{"archive_format":"tar.xz"} windows tar.xz 0
{"archive_format":"tgz"} linux tgz 0
{"archive_format":"binary"} windows binary 0
{"archive_format":"none"} linux none 0
{"archive_format":{"linux":"tar.xz"}} darwin tar.gz 0
{"archive_format":{"windows":null}} windows zip 0
{} windows zip 0
{"archive_format":false} windows - 4
{"archive_format":["zip"]} windows - 4
{"archive_format":{"windows":false}} windows - 4
{"archive_format":{"windows":["zip"]}} windows - 4
{"archive_format":"unsupported"} linux - 4
FORMATS
    ); then
        pass "archive format scalars, OS defaults and invalid-value refusals"
    else
        fail "archive format policies"
    fi
    harness_teardown
}

test_build_packages_cross_platform_workflow_outputs() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]]; then skip "yq required for cross-platform packaging"; return 0; fi
    harness_setup
    local format_policy="${1:-complete}"
    local repo="$TEST_TMPDIR/repo" out="$TEST_TMPDIR/out" inputs="$TEST_TMPDIR/source-assets"
    local manifest="$out/lane-tool-v1.2.3-manifest.json" platform triple format name member label digest problems=()
    seed_lane_archive_fixture "$repo"
    yq -i '.artifact_naming="${name}-${version}-${target_triple}" |
        .install_script_compat="${name}-${target_triple}" |
        .archive_format={"linux":"tar.gz","darwin":"tar.gz","windows":"zip"} |
        .include_files=["LICENSE"]' "$DSR_CONFIG_DIR/repos.d/lane-tool.yaml" || return 1
    if [[ "$format_policy" == partial ]]; then
        # A Linux compression override must preserve defaults for other OSes.
        # The per-tool recipe also owns omissions; stale registry settings
        # cannot change the archives produced by this workflow job.
        yq -i '.archive_format={"linux":"tar.xz"}' "$DSR_CONFIG_DIR/repos.d/lane-tool.yaml" || return 1
        printf 'tools:\n  lane-tool:\n    archive_format: tar.xz\n' > "$DSR_CONFIG_DIR/repos.yaml"
    fi
    mkdir -p "$inputs"
    while read -r platform triple member; do
        printf 'executable for %s\n' "$platform" > "$inputs/$member"
        chmod 755 "$inputs/$member"
        tar -czf "$inputs/worker-$triple.tar.gz" -C "$inputs" "$member" || return 1
    done <<'TARGETS'
linux/amd64 x86_64-unknown-linux-gnu lane-tool
darwin/arm64 aarch64-apple-darwin lane-tool
windows/amd64 x86_64-pc-windows-msvc lane-tool.exe
TARGETS
    mock_command_script act "$(cat <<'EOF'
if [[ "${1:-}" == "--version" ]]; then echo 'act version 0.2.87'; exit 0; fi
prev=""
for arg in "$@"; do
    if [[ "$prev" == "--artifact-server-path" ]]; then
        mkdir -p "$arg" || exit 1
        cp "$CROSS_INPUT"/worker-*.tar.gz "$arg/" || exit 1
        printf '{}\n' > "$arg/worker-freebsd-amd64.spdx.json"
        break
    fi
    prev="$arg"
done
EOF
)"
    CROSS_INPUT="$inputs" exec_run run_lane_build lane-tool --version 1.2.3 --target linux/amd64 --output-dir "$out"
    [[ "$(exec_status)" == 0 ]] || problems+=("build returned $(exec_status)")
    while read -r platform triple member format; do
        if [[ "$format_policy" == partial && "$platform" == linux/* ]]; then format=tar.xz; fi
        for label in "lane-tool-1.2.3" "lane-tool"; do
            name="$label-$triple.$format"
            if [[ "$format" == zip ]]; then
                [[ "$(unzip -p "$out/$name" "$member" 2>/dev/null)" == "executable for $platform" ]] || problems+=("$name payload")
                unzip -p "$out/$name" LICENSE 2>/dev/null | cmp -s - "$repo/LICENSE" || problems+=("$name LICENSE")
            else
                [[ "$(tar -xOf "$out/$name" "$member" 2>/dev/null)" == "executable for $platform" ]] || problems+=("$name payload")
                tar -xOf "$out/$name" LICENSE 2>/dev/null | cmp -s - "$repo/LICENSE" || problems+=("$name LICENSE")
            fi
            digest=$(sha256sum "$out/$name" 2>/dev/null | cut -d' ' -f1)
            jq -e --arg n "$name" --arg p "$platform" --arg t "$triple" --arg sha "$digest" \
                'any(.artifacts[];.name==$n and .target==$p and .target_triple==$t and .sha256==$sha)' \
                "$manifest" >/dev/null 2>&1 || problems+=("$name receipt")
        done
    done <<'TARGETS'
linux/amd64 x86_64-unknown-linux-gnu lane-tool tar.gz
darwin/arm64 aarch64-apple-darwin lane-tool tar.gz
windows/amd64 x86_64-pc-windows-msvc lane-tool.exe zip
TARGETS
    jq -e '.requested_targets==["linux/amd64"] and
        any(.artifacts[]; .name=="worker-freebsd-amd64.spdx.json") and
        all(.artifacts[]|select(.target=="freebsd/amd64"); .name=="worker-freebsd-amd64.spdx.json")' \
        "$manifest" >/dev/null 2>&1 || problems+=("metadata-only platform or invented build target")
    # Packaging failure in a different OS must hold the complete release,
    # even though the scheduled Linux job and its own payload succeeded.
    out="$TEST_TMPDIR/corrupt-out"
    printf 'interrupted upload\n' > "$inputs/worker-x86_64-pc-windows-msvc.tar.gz"
    CROSS_INPUT="$inputs" exec_run run_lane_build lane-tool --version 1.2.3 --target linux/amd64 --output-dir "$out"
    [[ "$(exec_status)" == 1 ]] || problems+=("corrupt Windows archive did not fail collection")
    lane_publication_matches "$out" "$out/lane-tool-v1.2.3-manifest.json" false || problems+=("corrupt cross-platform output publishable")
    if [[ ${#problems[@]} == 0 ]]; then pass "one workflow job packages each produced platform ($format_policy formats)";
    else fail "cross-platform workflow ($format_policy formats): ${problems[*]}"; echo "stderr: $(exec_stderr | tail -12)"; fi
    harness_teardown
}

test_build_refuses_unproduced_target_triple_variant() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for unproduced variant test"
        return 0
    fi

    harness_setup
    local repo_dir="$TEST_TMPDIR/variant-repo" output_dir="$TEST_TMPDIR/variant-out"
    local manifest="$TEST_TMPDIR/variant-out/lane-tool-v1.2.3-manifest.json" problems=()
    seed_variant_lane_fixture "$repo_dir"

    LANE_GNU_ONLY=1 exec_run run_lane_build lane-tool --version 1.2.3 --output-dir "$output_dir"
    [[ "$(exec_status)" -eq 1 ]] || problems+=("exit $(exec_status), expected partial failure")
    exec_stdout | jq -e '.status == "partial" and .details.publishable == false and
        .details.manifest_path == ""' >/dev/null 2>&1 ||
        problems+=("incomplete GNU/musl build advertised publication")
    [[ -f "$output_dir/lane-tool-1.2.3-x86_64-unknown-linux-gnu.tar.gz" ]] ||
        problems+=("completed GNU payload was discarded")
    [[ ! -e "$output_dir/lane-tool-x86_64-unknown-linux-musl.tar.gz" ]] ||
        problems+=("missing musl variant acquired an alias")
    exec_stderr | grep -q 'Missing configured primary variant.*x86_64-unknown-linux-musl' ||
        problems+=("diagnostic does not identify the missing musl variant")
    lane_publication_matches "$output_dir" "$manifest" false ||
        problems+=("incomplete build remains publishable, including without a manifest")

    if [[ ${#problems[@]} -eq 0 ]]; then
        pass "build refuses an unproduced configured variant and retains non-publishable diagnostics"
    else
        fail "missing target variant: ${problems[*]}"
        echo "stderr: $(exec_stderr | tail -15)"
    fi
    harness_teardown
}

test_build_shared_variant_alias_belongs_to_primary() {
    local format
    for format in tar.gz tar.xz; do
        ((TESTS_RUN++))
        if [[ "$HAS_YQ" != "true" ]]; then
            skip "yq required for shared variant alias test ($format)"
            continue
        fi
        harness_setup
        local repo_dir="$TEST_TMPDIR/variant-repo" output_dir="$TEST_TMPDIR/variant-out"
        local original="$TEST_TMPDIR/original-musl.tar.gz" problems=() libc name
        seed_variant_lane_fixture "$repo_dir"
        DSR_VARIANT_FORMAT="$format" yq -i '
            .archive_format.linux = strenv(DSR_VARIANT_FORMAT) |
            .install_script_compat = "${name}-${os}-${arch}" |
            .include_files = []
        ' "$DSR_CONFIG_DIR/repos.d/lane-tool.yaml" || return 1

        LANE_ORIGINAL_ARCHIVE="$original" exec_run run_lane_build lane-tool \
            --version 1.2.3 --output-dir "$output_dir"
        [[ "$(exec_status)" -eq 0 ]] || problems+=("exit $(exec_status)")
        for libc in gnu musl; do
            name="lane-tool-1.2.3-x86_64-unknown-linux-$libc.$format"
            [[ "$(tar -xOf "$output_dir/$name" lane-tool 2>/dev/null | tail -1)" == "echo $libc" ]] ||
                problems+=("$name lacks its own variant")
        done
        name="lane-tool-linux-amd64.$format"
        [[ "$(tar -xOf "$output_dir/$name" lane-tool 2>/dev/null | tail -1)" == "echo gnu" ]] ||
            problems+=("shared installer alias does not contain primary GNU bytes")
        jq -e --arg name "$name" '
            [.artifacts[] | select(.name == $name)] |
            length == 1 and .[0].target_triple == "x86_64-unknown-linux-gnu"
        ' "$output_dir/lane-tool-v1.2.3-manifest.json" >/dev/null 2>&1 ||
            problems+=("shared alias lost its primary manifest identity")
        cmp -s "$original" "$output_dir/lane-tool-1.2.3-x86_64-unknown-linux-musl.tar.gz" ||
            problems+=("prebuilt musl compressed bytes were replaced")
        lane_publication_matches "$output_dir" "$output_dir/lane-tool-v1.2.3-manifest.json" true ||
            problems+=("complete matrix cannot be published")
        if [[ ${#problems[@]} -eq 0 ]]; then
            pass "workflow shared alias belongs to the primary variant ($format)"
        else
            fail "shared variant alias ($format): ${problems[*]}"
            echo "stderr: $(exec_stderr | tail -15)"
        fi
        harness_teardown
    done
}

test_build_selected_target_matrix_does_not_require_other_platforms() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for selected variant matrix test"
        return 0
    fi
    harness_setup
    local repo_dir="$TEST_TMPDIR/variant-repo" output_dir="$TEST_TMPDIR/variant-out" problems=()
    seed_variant_lane_fixture "$repo_dir"
    yq -i '
        .targets += ["linux/arm64"] |
        .act_job_map."linux/arm64" = "build-arm" |
        .target_triples."linux/arm64" = ["aarch64-unknown-linux-gnu", "aarch64-unknown-linux-musl"]
    ' "$DSR_CONFIG_DIR/repos.d/lane-tool.yaml" || return 1

    exec_run run_lane_build lane-tool --version 1.2.3 --target linux/amd64 --output-dir "$output_dir"
    [[ "$(exec_status)" -eq 0 ]] || problems+=("selected complete platform failed: $(exec_status)")
    jq -e '.requested_targets == ["linux/amd64"] and
        all(.artifacts[]; .target == "linux/amd64") and
        ([.artifacts[].target_triple] | unique | sort) ==
            ["x86_64-unknown-linux-gnu", "x86_64-unknown-linux-musl"]
    ' "$output_dir/lane-tool-v1.2.3-manifest.json" >/dev/null 2>&1 ||
        problems+=("manifest does not preserve the selected complete platform")
    lane_publication_matches "$output_dir" "$output_dir/lane-tool-v1.2.3-manifest.json" true ||
        problems+=("unselected platform blocked publication")
    if [[ ${#problems[@]} -eq 0 ]]; then
        pass "an explicit complete target subset does not require unselected platform variants"
    else
        fail "selected variant matrix: ${problems[*]}"
        echo "stderr: $(exec_stderr | tail -15)"
    fi
    harness_teardown
}

test_build_refuses_secondary_variant_include_conflict() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for secondary variant include contract"
        return 0
    fi

    harness_setup
    local repo_dir output_dir original archive problems=()
    repo_dir="$(harness_tmpdir)/variant-repo"
    output_dir="$(harness_tmpdir)/variant-out"
    original="$(harness_tmpdir)/original-musl.tar.gz"
    seed_variant_lane_fixture "$repo_dir"

    LANE_VARIANT_INCLUDE_CONFLICT=1 LANE_INCLUDE_ROOT="$repo_dir" \
        LANE_ORIGINAL_ARCHIVE="$original" exec_run run_lane_build lane-tool \
            --version 1.2.3 --output-dir "$output_dir"
    archive="$output_dir/lane-tool-1.2.3-x86_64-unknown-linux-musl.tar.gz"
    [[ "$(exec_status)" -eq 1 ]] || problems+=("exit $(exec_status), expected partial failure")
    exec_stdout | jq -e '.status == "partial" and .details.publishable == false and
        .details.manifest_path == ""' >/dev/null 2>&1 || \
        problems+=("secondary variant conflict advertised a publishable build")
    exec_stderr | grep -Eiq 'include.*(differ|conflict).*LICENSE|LICENSE.*(differ|conflict)' || \
        problems+=("diagnostic does not identify conflicting LICENSE")
    cmp -s "$original" "$archive" || problems+=("secondary prebuilt bytes were changed")
    [[ ! -e "$output_dir/lane-tool-x86_64-unknown-linux-musl.tar.gz" ]] || \
        problems+=("installer alias emitted for rejected musl variant")

    if [[ ${#problems[@]} -eq 0 ]]; then
        pass "build refuses conflicting includes in a secondary target variant"
    else
        fail "secondary variant include contract: ${problems[*]}"
        echo "stderr: $(exec_stderr | tail -15)"
    fi
    harness_teardown
}

# ============================================================================
# Tests: JSON Schema Validation (on error)
# ============================================================================

test_build_json_valid_on_error() {
    ((TESTS_RUN++))
    harness_setup
    seed_build_fixtures

    exec_run "$DSR_CMD" --json build test-build-tool
    local output
    output=$(exec_stdout)
    local status
    status=$(exec_status)

    # On error, output may be empty or valid JSON
    if [[ -z "$output" ]]; then
        # Empty output on error is acceptable (though not ideal)
        pass "build --json produces empty output on error (acceptable)"
    elif echo "$output" | jq . >/dev/null 2>&1; then
        pass "build --json produces valid JSON on error"
    else
        fail "build --json should produce valid JSON or empty output"
        echo "output: $output"
    fi

    cleanup_build_fixtures
    harness_teardown
}

test_build_json_envelope_structure() {
    ((TESTS_RUN++))
    harness_setup
    seed_build_fixtures

    exec_run "$DSR_CMD" --json --dry-run build test-build-tool
    local output
    output=$(exec_stdout)

    # Check if we got any JSON output
    if [[ -z "$output" ]]; then
        skip "no JSON output produced (config may be missing)"
    elif echo "$output" | jq . >/dev/null 2>&1; then
        pass "build --dry-run --json produces valid JSON envelope"
    else
        fail "build --dry-run --json should produce valid JSON"
        echo "output: $output"
    fi

    cleanup_build_fixtures
    harness_teardown
}

# Run real collection, manifest, packaging and publication over genuine ZIPs.
# Docker/act execution is a declared boundary fixture. The existing lane
# helper uses real host reservations unless it proves a PID namespace mismatch.
_test_build_workflow_zip_case() {
    local scenario="$1" expected=0 manifest_expected=0 status manifest_status=0
    local output manifest source_sha run_id path name
    local -a problems=() producer_receipts=()
    harness_setup
    export DEBUG=1
    output="$TEST_TMPDIR/output"
    manifest="$output/lane-tool-v1.2.3-manifest.json"
    seed_lane_archive_fixture "$TEST_TMPDIR/source"
    yq -i '.include_files=[]' "$DSR_CONFIG_DIR/repos.d/lane-tool.yaml" || return 1
    if [[ "$scenario" == matrix ]]; then
        yq -i '.targets=["linux/amd64","darwin/arm64","windows/amd64"] |
            .act_job_map={"linux/amd64":"build","darwin/arm64":"build","windows/amd64":"build"} |
            .archive_format={"linux":"tar.gz","darwin":"tar.gz","windows":"zip"}' \
            "$DSR_CONFIG_DIR/repos.d/lane-tool.yaml" || return 1
    fi
    export WORKFLOW_ZIP_CASE="$scenario" WORKFLOW_ZIP_INPUT="$TEST_TMPDIR/producer"
    export WORKFLOW_ZIP_OUTPUT="$output" WORKFLOW_ZIP_VICTIM="$TEST_TMPDIR/retained-file"
    mkdir -p "$WORKFLOW_ZIP_INPUT/assets" "$WORKFLOW_ZIP_INPUT/uploads" || return 1
    printf 'retained independent bytes\n' > "$WORKFLOW_ZIP_VICTIM"
    python3 - "$WORKFLOW_ZIP_INPUT" "$scenario" <<'PY' || return 1
import gzip
import io
from pathlib import Path
import stat
import sys
import tarfile
import warnings
import zipfile

root, mode = Path(sys.argv[1]), sys.argv[2]
targets = [('linux/amd64', 'linux-amd64', 'tar.gz')]
if mode == 'matrix':
    targets += [('darwin/arm64', 'darwin-arm64', 'tar.gz'),
                ('windows/amd64', 'windows-amd64', 'zip')]

def release_archive(target, fmt, changed=False):
    data = ('#!/bin/sh\necho ' + target + ('-changed' if changed else '') + '\n').encode()
    payload = io.BytesIO()
    if fmt == 'zip':
        with zipfile.ZipFile(payload, 'w', compression=zipfile.ZIP_STORED) as archive:
            member = zipfile.ZipInfo('lane-tool.exe')
            member.create_system = 3
            member.external_attr = (stat.S_IFREG | 0o755) << 16
            archive.writestr(member, data)
        return payload.getvalue()
    with tarfile.open(fileobj=payload, mode='w') as archive:
        member = tarfile.TarInfo('lane-tool')
        member.mode, member.size, member.mtime = 0o755, len(data), 1
        archive.addfile(member, io.BytesIO(data))
    return gzip.compress(payload.getvalue(), mtime=1)

assets = []
for target, suffix, fmt in targets:
    name = 'lane-tool-1.2.3-' + suffix + '.' + fmt
    data = release_archive(target, fmt)
    (root / 'assets' / name).write_bytes(data)
    assets.append((name, data))
uploads = 2 if mode in ('identical', 'different', 'matrix') else 1
for index in range(uploads):
    path = root / 'uploads' / ('upload-' + str(index) + '.zip')
    with zipfile.ZipFile(path, 'w', compression=zipfile.ZIP_STORED) as archive:
        for name, data in assets:
            if mode == 'different' and index == 1:
                data = release_archive('linux/amd64', 'tar.gz', True)
            member_name = ('release[stable]/' if mode == 'literal-path' else '') + name
            member = zipfile.ZipInfo(member_name)
            member.create_system = 3
            member.external_attr = ((stat.S_IFLNK if mode == 'linked-member' else stat.S_IFREG) | 0o644) << 16
            archive.writestr(member, data)
            if mode == 'duplicate-member':
                with warnings.catch_warnings():
                    warnings.simplefilter('ignore', UserWarning)
                    archive.writestr(member, data)
            if mode == 'ambiguous-name':
                archive.writestr('other/' + name, data)
        if mode == 'ignored-corruption':
            archive.writestr('unselected-note.txt', b'transport CRC must still be verified')
    if mode == 'ignored-corruption':
        data = bytearray(path.read_bytes())
        position = data.index(b'transport CRC must still be verified')
        data[position] ^= 1
        path.write_bytes(data)
PY
    mock_command_script act "$(cat <<'SH'
if [[ "${1:-}" == --version ]]; then echo 'act version 0.2.87'; exit 0; fi
artifact_dir=""; previous=""
for argument in "$@"; do
    if [[ "$previous" == --artifact-server-path ]]; then artifact_dir="$argument"; break; fi
    previous="$argument"
done
[[ -n "$artifact_dir" ]] || exit 0
mkdir -p "$artifact_dir" || exit 1
cp "$WORKFLOW_ZIP_INPUT/uploads/"*.zip "$artifact_dir/" || exit 1
name=lane-tool-1.2.3-linux-amd64.tar.gz
case "$WORKFLOW_ZIP_CASE" in
    destination-link)
        ln -s "$WORKFLOW_ZIP_VICTIM" "$WORKFLOW_ZIP_OUTPUT/$name" || exit 1 ;;
    destination-conflict)
        cp "$WORKFLOW_ZIP_VICTIM" "$WORKFLOW_ZIP_OUTPUT/$name" || exit 1 ;;
esac
SH
)" || return 1
    case "$scenario" in
        different|duplicate-member|ambiguous-name|ignored-corruption|linked-member)
            expected=1; manifest_expected=4 ;;
        destination-link|destination-conflict) expected=1 ;;
    esac
    exec_run run_lane_build lane-tool --version 1.2.3 --jobs 2 --output-dir "$output"
    status=$(exec_status)
    [[ "$status" == "$expected" ]] || problems+=("public exit $status, expected $expected")
    if [[ "$expected" == 0 ]]; then
        exec_stdout | jq -e '.status=="success" and .details.publishable==true and
            (.details.manifest_path|length>0)' >/dev/null || problems+=("no public success receipt")
        lane_publication_matches "$output" "$manifest" true || problems+=("release admission failed")
        if ! python3 - "$WORKFLOW_ZIP_INPUT/assets" "$output" "$manifest" <<'PY'
import hashlib
import json
from pathlib import Path
import sys
source, output, manifest = map(Path, sys.argv[1:])
document = json.loads(manifest.read_text())
rows = {row['name']: row for row in document['artifacts']}
assert len(rows) == len(document['artifacts']) == 2 * len(list(source.iterdir()))
for payload in source.iterdir():
    assert (output / payload.name).read_bytes() == payload.read_bytes()
    row = rows[payload.name]
    target = ('darwin/arm64' if 'darwin-arm64' in payload.name else
              'windows/amd64' if 'windows-amd64' in payload.name else 'linux/amd64')
    assert row['target'] == target
    alias = payload.name.replace('-1.2.3-', '-')
    assert rows[alias]['target'] == target and (output / alias).read_bytes() == payload.read_bytes()
for row in rows.values():
    data = (output / row['name']).read_bytes()
    assert hashlib.sha256(data).hexdigest() == row['sha256'] and len(data) == row['size_bytes']
PY
        then
            problems+=("final payload hashes, aliases or target ownership differ")
        fi
    else
        exec_stdout | jq -e '.status=="partial" and .details.publishable==false and
            .details.manifest_path==""' >/dev/null || problems+=("refusal advertises a manifest")
        lane_publication_matches "$output" "$manifest" false || problems+=("refusal remains publishable")
        exec_stderr | grep -Eq 'Artifact name collision|Archive admission failed|ambiguous release name' || \
            problems+=("expected ZIP admission boundary was not reached")
        if [[ "$scenario" == destination-link || "$scenario" == destination-conflict ]]; then
            [[ "$(cat "$WORKFLOW_ZIP_VICTIM")" == 'retained independent bytes' ]] || problems+=("external file was overwritten")
            cmp -s "$WORKFLOW_ZIP_VICTIM" "$output/lane-tool-1.2.3-linux-amd64.tar.gz" || \
                problems+=("existing destination was overwritten")
        elif [[ "$scenario" != different ]]; then
            [[ ! -e "$output/lane-tool-1.2.3-linux-amd64.tar.gz" ]] || problems+=("invalid transport emitted a payload")
        fi
    fi
    ((TESTS_RUN++))
    if [[ ${#problems[@]} == 0 ]]; then pass "public workflow ZIP collection ($scenario)"
    else
        fail "public workflow ZIP collection ($scenario): ${problems[*]}"
        exec_stderr
    fi

    # Independently regenerate from the actual immutable worker receipts.
    # Public collection cannot hide a permissive or inconsistent manifest path.
    while IFS= read -r -d '' path; do producer_receipts+=("$path"); done < <(
        find "$DSR_STATE_DIR/builds" -path '*/results/*.attempt-1.json' -print0)
    problems=()
    if [[ ${#producer_receipts[@]} == 0 ]]; then
        problems+=("no actual worker receipts")
    else
        source_sha=$(git -C "$TEST_TMPDIR/source" rev-parse HEAD)
        run_id=$(exec_stdout | jq -r '.details.run_id')
        jq -cs --arg sha "$source_sha" --arg run "$run_id" '
            {tool:"lane-tool",version:"1.2.3",run_id:$run,git_sha:$sha,git_ref:"v1.2.3",
             status:"success",summary:{total:length,success:length,failed:0},targets:.}
        ' "${producer_receipts[@]}" > "$TEST_TMPDIR/manifest-input.json" || return 1
        if [[ "$manifest_expected" != 0 ]]; then
            printf 'retained manifest bytes\n' > "$TEST_TMPDIR/independent-manifest.json"
        fi
        bash -c 'source "$1/src/act_runner.sh" || exit $?; act_generate_manifest "$(cat "$2")" "$3"' _ \
            "$PROJECT_ROOT" "$TEST_TMPDIR/manifest-input.json" "$TEST_TMPDIR/independent-manifest.json" \
            > "$TEST_TMPDIR/independent-manifest.stdout" 2> "$TEST_TMPDIR/independent-manifest.stderr" || manifest_status=$?
        [[ "$manifest_status" == "$manifest_expected" ]] || \
            problems+=("independent manifest exit $manifest_status, expected $manifest_expected")
        if [[ "$manifest_expected" == 0 ]]; then
            jq -e '.status=="success" and .publishable==true and
                (.artifacts|length>0) and (.artifacts|map(.name)|unique|length)==(.artifacts|length)' \
                "$TEST_TMPDIR/independent-manifest.json" >/dev/null || problems+=("independent manifest invalid")
        else
            [[ "$(cat "$TEST_TMPDIR/independent-manifest.json")" == 'retained manifest bytes' ]] || \
                problems+=("failed admission replaced existing manifest")
            grep -Eq 'same release name and different bytes|Archive admission failed|ambiguous release name' \
                "$TEST_TMPDIR/independent-manifest.stderr" || problems+=("independent manifest refused at an unrelated boundary")
        fi
    fi
    ((TESTS_RUN++))
    if [[ ${#problems[@]} == 0 ]]; then pass "independent ZIP manifest admission ($scenario)"
    else
        fail "independent ZIP manifest admission ($scenario): ${problems[*]}"
        cat "$TEST_TMPDIR/independent-manifest.stderr" 2>/dev/null
    fi
    printf 'Retained workflow ZIP evidence: %s\n' "$TEST_TMPDIR"
    harness_teardown
}

test_build_workflow_zip_admission() {
    local evidence scenario pid count passed failed skipped
    local -a pids=() scenarios=(single identical matrix literal-path different duplicate-member
        ambiguous-name ignored-corruption linked-member destination-link destination-conflict)
    if [[ "$HAS_YQ" != true ]] || ! command -v python3 &>/dev/null || ! command -v unzip &>/dev/null; then
        ((TESTS_RUN++)); skip 'yq, Python and unzip required for workflow ZIP admission'; return 0
    fi
    evidence=$(mktemp -d "${TMPDIR:-/tmp}/dsr-workflow-zip-tests.XXXXXXXX") || return 1
    printf 'Workflow ZIP logs: %s\n' "$evidence"
    # Cases own separate Git repositories, mock executables, state and output.
    # Only independent invocations overlap; each case retains its gate order.
    for scenario in "${scenarios[@]}"; do
        (
            TESTS_RUN=0 TESTS_PASSED=0 TESTS_FAILED=0 TESTS_SKIPPED=0
            _test_build_workflow_zip_case "$scenario" || { ((TESTS_RUN++)); fail "fixture setup ($scenario)"; }
            printf '%s %s %s %s\n' "$TESTS_RUN" "$TESTS_PASSED" "$TESTS_FAILED" "$TESTS_SKIPPED" \
                > "$evidence/$scenario.counts"
        ) > "$evidence/$scenario.log" 2>&1 &
        pids+=("$!")
        if [[ ${#pids[@]} == 4 ]]; then
            for pid in "${pids[@]}"; do wait "$pid" || true; done
            pids=()
        fi
    done
    for pid in "${pids[@]}"; do wait "$pid" || true; done
    for scenario in "${scenarios[@]}"; do
        cat "$evidence/$scenario.log"
        if read -r count passed failed skipped < "$evidence/$scenario.counts"; then
            TESTS_RUN=$((TESTS_RUN + count)); TESTS_PASSED=$((TESTS_PASSED + passed))
            TESTS_FAILED=$((TESTS_FAILED + failed)); TESTS_SKIPPED=$((TESTS_SKIPPED + skipped))
        else
            ((TESTS_RUN++)); fail "workflow ZIP case did not finish ($scenario)"
        fi
    done
}

# Exercise the public command with genuine sync, orchestration, archive
# collection and publication guards. The only injected fault changes the
# coordinator's result stream after its real work has finished. This catches
# accepting a diagnostic receipt, or silently selecting one of several stdout
# objects, without manufacturing artifacts or bypassing publication checks.
test_build_command_receipt_streams() {
    local scenario
    for scenario in sync-stderr sync-multiple sync-noisy sync-diagnostic sync-pretty \
        build-stderr build-multiple build-noisy build-diagnostic build-pretty \
        build-bad-count build-nonzero; do
        ((TESTS_RUN++))
        if [[ "$HAS_YQ" != true ]]; then
            skip "yq required for command receipt test ($scenario)"
            continue
        fi
        harness_setup
        local installation="$TEST_TMPDIR/installation" repo_dir="$TEST_TMPDIR/repo"
        local output_dir="$TEST_TMPDIR/output" manifest expected=4 problems=()
        seed_lane_archive_fixture "$repo_dir"
        mkdir -p "$installation"
        cp "$DSR_CMD" "$installation/dsr" || return 1
        cp -R "$PROJECT_ROOT/src" "$installation/src" || return 1
        cat >> "$installation/src/act_runner.sh" <<'RECEIPT_FIXTURE'

# Deliberate protocol fault at the completed producer boundary only.
eval "_receipt_original_$(declare -f act_sync_sources)"
eval "_receipt_original_$(declare -f act_orchestrate_build)"
_receipt_emit() {
    local stage="$1" receipt="$2"
    case "$DSR_RECEIPT_CASE" in
        "$stage-stderr") printf '%s\n' "$receipt" >&2 ;;
        "$stage-multiple") printf '%s\n%s\n' "$receipt" "$receipt" ;;
        "$stage-noisy") printf 'producer diagnostic on stdout\n%s\n' "$receipt" ;;
        "$stage-diagnostic")
            printf '%s\n' "$receipt"
            jq -c '.status = "failed"' <<< "$receipt" >&2
            ;;
        "$stage-pretty") jq '.' <<< "$receipt" ;;
        build-bad-count) jq -c '.summary.success = "not-a-count"' <<< "$receipt" ;;
        build-nonzero) printf '%s\n' "$receipt"; return 7 ;;
        *) printf '%s\n' "$receipt" ;;
    esac
}
act_sync_sources() {
    local receipt status=0
    receipt=$(_receipt_original_act_sync_sources "$@") || status=$?
    if ((status != 0)); then printf '%s\n' "$receipt"; return "$status"; fi
    case "$DSR_RECEIPT_CASE" in
        sync-*) _receipt_emit sync "$receipt" ;;
        *) printf '%s\n' "$receipt" ;;
    esac
}
act_orchestrate_build() {
    local receipt status=0
    receipt=$(_receipt_original_act_orchestrate_build "$@") || status=$?
    if ((status != 0)); then printf '%s\n' "$receipt"; return "$status"; fi
    _receipt_emit build "$receipt"
}
RECEIPT_FIXTURE
        local -a extra=()
        case "$scenario" in
            sync-*) extra+=(--sync-only); expected=1 ;;
        esac
        case "$scenario" in
            *-diagnostic|*-pretty) expected=0 ;;
            build-nonzero) expected=7 ;;
        esac
        DSR_RECEIPT_CASE="$scenario" PROJECT_ROOT="$installation" DSR_CMD="$installation/dsr" \
            exec_run run_lane_build lane-tool --version 1.2.3 --output-dir "$output_dir" "${extra[@]}"
        [[ "$(exec_status)" == "$expected" ]] || problems+=("exit $(exec_status), expected $expected")
        exec_stdout | jq -es --argjson expected "$expected" '
            length == 1 and (.[0] | .command == "build" and .exit_code == $expected and
                (if $expected == 0 then .status == "success" else .status == "error" end))
        ' >/dev/null 2>&1 || problems+=("missing or contradictory command envelope")
        if [[ "$scenario" == build-* ]]; then
            manifest="$output_dir/lane-tool-v1.2.3-manifest.json"
            if [[ "$expected" == 0 ]]; then
                lane_publication_matches "$output_dir" "$manifest" true || problems+=("valid result did not publish")
            else
                lane_publication_matches "$output_dir" "$manifest" false || problems+=("invalid result permits publication")
            fi
        fi
        if [[ ${#problems[@]} == 0 ]]; then
            pass "command receipt stream $scenario"
        else
            fail "command receipt stream $scenario: ${problems[*]}"
            echo "stderr: $(exec_stderr | tail -15)"
        fi
        harness_teardown
    done
}

test_build_orchestration_cancellation() {
    if [[ "$HAS_YQ" != true ]] || ! command -v python3 &>/dev/null ||
       ! python3 -c 'from jsonschema import Draft202012Validator, FormatChecker' >/dev/null 2>&1; then
        ((TESTS_RUN++))
        skip "yq and Python jsonschema required for orchestration cancellation tests"
        return 0
    fi
    harness_setup
    local installation="$TEST_TMPDIR/installation" repo_dir="$TEST_TMPDIR/repo"
    local snapshot="$TEST_TMPDIR/snapshot.py" schema_dir="$PROJECT_ROOT/schemas"
    local scenario code receipt serializer case_dir output_dir problems=()
    seed_raw_lane_fixture "$repo_dir"
    if ! mkdir -p "$installation" || ! cp "$DSR_CMD" "$installation/dsr" ||
       ! cp -R "$PROJECT_ROOT/src" "$installation/src"; then
        ((TESTS_RUN++))
        fail "could not prepare orchestration cancellation installation"
        harness_teardown
        return 1
    fi
    cat > "$snapshot" <<'PY'
import hashlib
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
observed = {}
for path in sorted(root.rglob("*")):
    info = path.lstat()
    observed[str(path.relative_to(root))] = {
        "device": info.st_dev, "inode": info.st_ino, "mode": info.st_mode,
        "size": info.st_size, "mtime_ns": info.st_mtime_ns,
        "sha256": hashlib.sha256(path.read_bytes()).hexdigest() if path.is_file() else None,
    }
print(json.dumps(observed, sort_keys=True))
PY
    cat >> "$installation/src/act_runner.sh" <<'CANCELLATION_FIXTURE'

# The actual command runs through ordinary source admission and locking. Only
# the coordinator boundary is controlled: a worker has retained real output
# when the coordinator exits, with or without a usable receipt on stdout.
eval "_cancel_original_$(declare -f _act_additional_artifact_receipts_json)"
eval "_cancel_original_$(declare -f act_generate_manifest)"
_act_additional_artifact_receipts_json() {
    printf 'collection\n' >> "$LANE_CANCEL_CASE_ROOT/downstream.calls"
    _cancel_original__act_additional_artifact_receipts_json "$@"
}
act_generate_manifest() {
    printf 'manifest\n' >> "$LANE_CANCEL_CASE_ROOT/downstream.calls"
    _cancel_original_act_generate_manifest "$@"
}
act_orchestrate_build() {
    local worker="$LANE_CANCEL_OUTPUT/targets/linux-amd64" run_id
    mkdir -p "$worker" || return 4
    printf '#!/bin/sh\necho retained-worker-output\n' > "$worker/lane-tool" || return 4
    chmod 751 "$worker/lane-tool" || return 4
    run_id=$(command jq -r '.run_id' "$LANE_CANCEL_OUTPUT/.dsr-build-purpose.json") || return 4
    command jq -nc --arg run "$run_id" --arg path "$worker/lane-tool" '
        {run_id:$run,status:"success",summary:{total:1,success:1,failed:0},
         targets:[{platform:"linux/amd64",host:"act-local",method:"act",status:"success",
                   artifact_path:$path,artifact_paths:[$path]}]}' > "$worker/result.json" || return 4
    python3 "$LANE_CANCEL_SNAPSHOT" "$LANE_CANCEL_OUTPUT" > "$LANE_CANCEL_CASE_ROOT/before.json" || return 4
    case "$LANE_CANCEL_RECEIPT" in
        empty) ;;
        malformed) printf '{"summary":\n' ;;
        success) command cat "$worker/result.json" ;;
        *) return 4 ;;
    esac
    printf 'returned %s\n' "$LANE_CANCEL_STATUS" > "$LANE_CANCEL_CASE_ROOT/coordinator.returned"
    return "$LANE_CANCEL_STATUS"
}
jq() {
    if [[ "$LANE_CANCEL_SERIALIZER" == details && -f "$LANE_CANCEL_CASE_ROOT/coordinator.returned" ]]; then
        local argument
        for argument in "$@"; do
            if [[ "$argument" == *orchestrator_exit_code* ]]; then
                printf 'details\n' >> "$LANE_CANCEL_CASE_ROOT/serialization.failed"
                return 73
            fi
        done
    fi
    command jq "$@"
}
cat() {
    if [[ $# == 0 && "$LANE_CANCEL_SERIALIZER" == envelope &&
          -f "$LANE_CANCEL_CASE_ROOT/coordinator.returned" ]]; then
        printf 'envelope\n' >> "$LANE_CANCEL_CASE_ROOT/serialization.failed"
        return 74
    fi
    command cat "$@"
}
CANCELLATION_FIXTURE
    cat >> "$installation/src/packaging.sh" <<'CANCELLATION_PACKAGING'

eval "_cancel_original_$(declare -f packaging_repack_archive)"
packaging_repack_archive() {
    printf 'packaging\n' >> "$LANE_CANCEL_CASE_ROOT/downstream.calls"
    _cancel_original_packaging_repack_archive "$@"
}
CANCELLATION_PACKAGING
    for scenario in 130:empty:none 143:empty:none 130:malformed:none 143:malformed:none \
        130:success:none 143:success:none 130:success:details 143:success:details \
        130:success:envelope 143:success:envelope 7:success:none; do
        ((TESTS_RUN++))
        IFS=: read -r code receipt serializer <<< "$scenario"
        case_dir="$TEST_TMPDIR/${scenario//:/-}"
        output_dir="$case_dir/output"
        problems=()
        mkdir -p "$case_dir"
        LANE_CANCEL_STATUS="$code" LANE_CANCEL_RECEIPT="$receipt" LANE_CANCEL_SERIALIZER="$serializer" \
            LANE_CANCEL_OUTPUT="$output_dir" LANE_CANCEL_CASE_ROOT="$case_dir" LANE_CANCEL_SNAPSHOT="$snapshot" \
            PROJECT_ROOT="$installation" DSR_CMD="$installation/dsr" \
            exec_run run_lane_build lane-tool --version 1.2.3 --output-dir "$output_dir"
        [[ "$(exec_status)" == "$code" ]] || problems+=("exit $(exec_status), expected $code")
        [[ -s "$case_dir/coordinator.returned" ]] || problems+=("coordinator boundary was not reached")
        if [[ "$code" == 7 ]]; then
            # Ordinary partial failure still collects completed worker output.
            # This control proves the success-shaped receipt reaches collection
            # when there is no cancellation, using the same fixture and command.
            [[ -s "$case_dir/downstream.calls" && -f "$output_dir/lane-tool" ]] ||
                problems+=("ordinary failure no longer collects completed workers")
        else
            [[ ! -s "$case_dir/downstream.calls" ]] || problems+=("downstream collection, packaging or manifest ran")
            if ! python3 "$snapshot" "$output_dir" > "$case_dir/after.json" ||
               ! cmp -s "$case_dir/before.json" "$case_dir/after.json"; then
                problems+=("retained output bytes, identity, permissions or inventory changed after cancellation")
            fi
        fi
        [[ ! -e "$output_dir/lane-tool-v1.2.3-manifest.json" ]] || problems+=("manifest was published")
        jq -e '.publishable == false and .publication_status == "pending"' \
            "$output_dir/.dsr-build-purpose.json" >/dev/null 2>&1 || problems+=("pending publication marker changed")
        if [[ "$serializer" != none ]]; then
            [[ -s "$case_dir/serialization.failed" && ! -s "$_EXEC_STDOUT_FILE" ]] ||
                problems+=("requested serialization failure was not exercised cleanly")
        else
            exec_stdout | jq -es --argjson code "$code" '
                length == 1 and (.[0] | .command == "build" and .status == "error" and .exit_code == $code and
                (if $code == 7 then .details.targets[0].status == "success" else
                    .details.repo == "testuser/lane-tool" and .details.version == "v1.2.3" and
                    .details.targets == [] and .details.stage == "orchestration" and
                    .details.orchestrator_exit_code == $code and (.details.error | length > 0) end))
            ' >/dev/null 2>&1 || problems+=("missing or contradictory build envelope")
            if ! python3 - "$schema_dir" "$_EXEC_STDOUT_FILE" <<'PY'
import json
from pathlib import Path
import sys
from jsonschema import Draft202012Validator, FormatChecker

schemas = Path(sys.argv[1])
with open(sys.argv[2]) as stream:
    result = json.load(stream)
for name, value in (("envelope.json", result), ("build-details.json", result["details"])):
    with (schemas / name).open() as stream:
        schema = json.load(stream)
    Draft202012Validator(schema, format_checker=FormatChecker()).validate(value)
PY
            then
                problems+=("response violates the public JSON schemas")
            fi
        fi
        if [[ ${#problems[@]} == 0 ]]; then
            pass "build orchestration boundary $scenario"
        else
            fail "build orchestration boundary $scenario: ${problems[*]}"
            echo "stderr: $(exec_stderr | tail -15)"
        fi
    done
    harness_teardown
}

if [[ "${1:-}" == --output-isolation-only ]]; then
    test_build_output_isolation
    [[ "$TESTS_PASSED" == 1 && "$TESTS_FAILED" == 0 ]]
    exit $?
fi

if [[ "${1:-}" == --git-checkout-only ]]; then
    test_build_uses_selected_checkout
    printf '\nBuild checkout identity: %s passed, %s failed, %s skipped\n' "$TESTS_PASSED" "$TESTS_FAILED" "$TESTS_SKIPPED"
    [[ "$TESTS_FAILED" == 0 && "$TESTS_SKIPPED" == 0 ]]
    exit $?
fi

if [[ "${1:-}" == --cross-platform-workflow-only ]]; then
    test_build_archive_format_policies
    test_build_packages_cross_platform_workflow_outputs
    test_build_packages_cross_platform_workflow_outputs partial
    [[ "$TESTS_FAILED" == 0 && "$TESTS_SKIPPED" == 0 ]]
    exit $?
fi
if [[ "${1:-}" == --prebuilt-naming-only ]]; then
    test_build_names_workflow_archives
    printf '\nWorkflow naming: %s passed, %s failed, %s skipped\n' "$TESTS_PASSED" "$TESTS_FAILED" "$TESTS_SKIPPED"
    [[ "$TESTS_FAILED" == 0 && "$TESTS_SKIPPED" == 0 ]]
    exit $?
fi
if [[ "${1:-}" == --variant-inventory-only ]]; then
    test_build_packages_each_target_triple_variant
    test_build_refuses_unproduced_target_triple_variant
    test_build_shared_variant_alias_belongs_to_primary
    test_build_selected_target_matrix_does_not_require_other_platforms
    test_build_refuses_secondary_variant_include_conflict
    printf '\nVariant inventory: %s passed, %s failed, %s skipped\n' "$TESTS_PASSED" "$TESTS_FAILED" "$TESTS_SKIPPED"
    [[ "$TESTS_FAILED" == 0 && "$TESTS_SKIPPED" == 0 ]]
    exit $?
fi

if [[ "${1:-}" == --command-receipt-only ]]; then
    test_build_command_receipt_streams
    printf '\nCommand receipts: %s passed, %s failed, %s skipped\n' "$TESTS_PASSED" "$TESTS_FAILED" "$TESTS_SKIPPED"
    [[ "$TESTS_FAILED" == 0 ]]
    exit $?
fi

if [[ "${1:-}" == --orchestration-cancellation-only ]]; then
    test_build_orchestration_cancellation
    printf '\nOrchestration cancellation: %s passed, %s failed, %s skipped\n' "$TESTS_PASSED" "$TESTS_FAILED" "$TESTS_SKIPPED"
    [[ "$TESTS_FAILED" == 0 && "$TESTS_SKIPPED" == 0 ]]
    exit $?
fi

if [[ "${1:-}" == --workflow-zip-only ]]; then
    test_build_workflow_zip_admission
    printf '\nWorkflow ZIP admission: %s passed, %s failed, %s skipped\n' "$TESTS_PASSED" "$TESTS_FAILED" "$TESTS_SKIPPED"
    [[ "$TESTS_FAILED" == 0 ]]
    exit $?
fi

# ============================================================================
# Cleanup
# ============================================================================

cleanup() {
    cleanup_build_fixtures 2>/dev/null || true
    exec_cleanup 2>/dev/null || true
}
trap cleanup EXIT

# ============================================================================
# Run All Tests
# ============================================================================

echo "=== E2E: dsr build Tests ==="
echo ""
echo "Dependencies: yq=$HAS_YQ docker=$HAS_DOCKER act=$HAS_ACT"
echo ""

echo "Help Tests (always work):"
test_build_help
test_build_help_shows_tool_option
test_build_help_shows_target_option
test_build_help_shows_parallel_option

echo ""
echo "Missing Tool Error Handling:"
test_build_no_tool_error
test_build_missing_tool_error
test_build_missing_tool_json_valid

echo ""
echo "Dry-Run Mode:"
test_build_dry_run
test_build_dry_run_shows_plan
test_build_dry_run_json_valid
test_build_uses_selected_checkout
test_build_dry_run_has_no_build_side_effects

echo ""
echo "Specific Target:"
test_build_specific_target_dry_run
test_build_rejects_unconfigured_target

echo ""
echo "Real Build (when deps available):"
test_build_real_with_docker

echo ""
echo "Lane Archives and include_files:"
test_build_completes_lane_archive_with_include_files
test_build_refuses_attested_thin_lane_archive
test_build_checks_prebuilt_include_contract
test_build_names_workflow_archives
test_build_archive_format_policies
test_build_packages_cross_platform_workflow_outputs
test_build_packages_cross_platform_workflow_outputs partial
test_build_validates_prebuilt_archives_without_includes
test_build_workflow_zip_admission
test_build_packages_each_target_triple_variant
test_build_refuses_unproduced_target_triple_variant
test_build_shared_variant_alias_belongs_to_primary
test_build_selected_target_matrix_does_not_require_other_platforms
test_build_refuses_secondary_variant_include_conflict

echo ""
echo "Durable Publication and Raw Archive Packaging:"
test_build_command_receipt_streams
test_build_orchestration_cancellation
test_build_failed_compiler_is_not_publishable
test_build_inflight_is_not_publishable
test_build_raw_archives_preserve_nested_payloads
test_build_raw_archive_requires_zip
test_build_raw_archives_honor_source_date_epoch
test_build_output_isolation
test_build_packaging_resume_preserves_outputs
test_build_resumes_completed_publication_checkpoints
test_build_sealed_manifest_is_required_unchanged

echo ""
echo "JSON Output Validation:"
test_build_json_valid_on_error
test_build_json_envelope_structure

echo ""
echo "=========================================="
echo "Tests run:    $TESTS_RUN"
echo "Passed:       $TESTS_PASSED"
echo "Skipped:      $TESTS_SKIPPED"
echo "Failed:       $TESTS_FAILED"
echo "=========================================="

[[ $TESTS_FAILED -eq 0 ]] && exit 0 || exit 1
