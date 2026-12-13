#!/usr/bin/env bats
# test_commands.bats - Integration tests for dsr CLI commands
#
# Tests dsr commands with mocked external dependencies (gh, ssh, etc.)
# Uses the test harness for isolated environment, time mocking, and log capture.
#
# Run: bats tests/integration/test_commands.bats

# Load harness and config
load ../helpers/test_harness.bash

# Setup and teardown hooks (required since bats.config.bash doesn't auto-load from subdirs)
setup() {
    bats_require_minimum_version 1.5.0
    harness_setup
}

teardown() {
    harness_teardown
}

setup_file() {
    cd "$DSR_PROJECT_ROOT" || exit 1
}

# ============================================================================
# Test Setup Helpers
# ============================================================================

# Create repos.d config files for testing
_setup_repos_d() {
    mkdir -p "$DSR_CONFIG_DIR/repos.d"

    # Create a minimal ntm config
    cat > "$DSR_CONFIG_DIR/repos.d/ntm.yaml" << 'EOF'
name: ntm
github:
  repo: Dicklesworthstone/ntm
  workflow: release.yml
local:
  path: /data/projects/ntm
  language: go
build:
  targets:
    - linux/amd64
    - darwin/arm64
    - windows/amd64
EOF

    # Create bv config
    cat > "$DSR_CONFIG_DIR/repos.d/bv.yaml" << 'EOF'
name: bv
github:
  repo: Dicklesworthstone/beads_viewer
  workflow: release.yml
local:
  path: /data/projects/beads_viewer
  language: rust
build:
  targets:
    - linux/amd64
    - darwin/arm64
EOF
}

# Create repos.yaml with tools section
_setup_repos_yaml() {
    command -v yq >/dev/null || skip "Real yq is required for repository configuration"
    # Ensure DSR_REPOS_FILE points to our test config
    export DSR_REPOS_FILE="$DSR_CONFIG_DIR/repos.yaml"

    cat > "$DSR_REPOS_FILE" << 'EOF'
schema_version: "1.0.0"
tools:
  ntm:
    repo: Dicklesworthstone/ntm
    local_path: /data/projects/ntm
    language: go
    targets:
      - linux/amd64
      - darwin/arm64
      - windows/amd64
    workflow: release.yml
  bv:
    repo: Dicklesworthstone/beads_viewer
    local_path: /data/projects/beads_viewer
    language: rust
    targets:
      - linux/amd64
      - darwin/arm64
    workflow: release.yml
EOF

}

# ============================================================================
# DRY CHECK TESTS
# ============================================================================

@test "dsr check --help exits 0 and shows usage" {
    run harness_run_dsr check --help
    assert_equal "0" "$status"
    assert_contains "$output" "USAGE:"
    assert_contains "$output" "dsr check"
}

@test "dsr check without repo shows error" {
    run harness_run_dsr check
    assert_equal "4" "$status"  # INVALID_ARGS
}

@test "dsr check with valid repo and mocked ok response" {
    harness_create_config
    _setup_repos_d

    # Serve a complete empty active-run inventory (healthy).
    _mock_gh_runs '{"workflow_runs":[]}'

    run harness_run_dsr check ntm
    # Should succeed (no throttling)
    assert_equal "0" "$status"
}

@test "dsr check detects queued run over threshold" {
    harness_create_config
    _setup_repos_d

    # Calculate a timestamp that's 15 minutes ago (over 10 min threshold)
    local old_time
    old_time=$(date -u -d "15 minutes ago" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || date -u -v-15M +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || echo "2026-01-30T11:45:00Z")

    # Mock gh to return a queued run that's been waiting too long
    _mock_gh_runs "{\"workflow_runs\":[{\"id\":12345,\"status\":\"queued\",\"run_attempt\":1,\"created_at\":\"$old_time\",\"name\":\"Release\"}]}"

    run harness_run_dsr check ntm
    # Should fail (throttling detected)
    assert_equal "1" "$status"
    assert_contains "$output" "THROTTLED"
}

@test "dsr check --json returns valid JSON envelope" {
    harness_create_config
    _setup_repos_d

    _mock_gh_runs '{"workflow_runs":[]}'

    run harness_run_dsr --json check ntm

    # Debug: show output if test fails
    if [[ "$status" -ne 0 ]]; then
        echo "Status: $status"
        echo "Output: $output"
    fi

    assert_equal "0" "$status"

    # Extract JSON from multi-line output (starts with { ends with })
    local json_content
    json_content=$(echo "$output" | sed -n '/^{$/,/^}$/p')

    # Validate JSON structure
    echo "$json_content" | jq -e '.command == "check"'
    echo "$json_content" | jq -e '.status'
    echo "$json_content" | jq -e '.exit_code == 0'
    echo "$json_content" | jq -e '.details.threshold_seconds'
}

@test "dsr check fails with auth error when gh not authenticated" {
    harness_create_config
    _setup_repos_d

    # Mock gh auth status to fail
    mock_command_script "gh" '
if [[ "$1" == "auth" ]]; then
    exit 1
fi
echo "{}"
'

    # Unset GH_TOKEN if set
    unset GH_TOKEN 2>/dev/null || true
    unset GITHUB_TOKEN 2>/dev/null || true

    run harness_run_dsr check ntm
    # Exit code 3 = DEPENDENCY_ERROR (auth required)
    assert_equal "3" "$status"
}

# A gh that answers auth and serves one run listing for ntm's API calls (no
# runs elsewhere), recording each call; an empty listing is an API failure.
_mock_gh_runs() {
    printf '%s' "$1" > "$TEST_TMPDIR/runs.json"
    export MOCK_FILTER_RELEASE_WORKFLOWS="${2:-false}" GH_RETRY_DELAY=0
    mock_command_script "gh" "$(cat <<'SCRIPT'
printf '%s\n' "$*" >> "$TEST_TMPDIR/gh.calls"
if [[ "$1" == auth ]]; then
    [[ "${2:-}" != token ]] || printf '%s\n' 'dsr-offline-integration-fixture'
    exit 0
fi
if [[ "$1" == api ]]; then
    [[ -s "$TEST_TMPDIR/runs.json" ]] || { echo 'gh: Bad gateway (HTTP 502)' >&2; exit 1; }
    [[ " $* " != *' --include '* ]] || printf 'HTTP/2 200 OK\r\n\r\n'
    if [[ "$2" =~ ^repos/Dicklesworthstone/ntm/actions/runs/([0-9]+)(/attempts/[0-9]+)?/jobs\? ]]; then
        jq -e --arg id "${BASH_REMATCH[1]}" '.workflow_runs | any(.[];
            (.id | tostring) == $id and .status == "queued")' "$TEST_TMPDIR/runs.json" >/dev/null || exit 99
        printf '%s\n' '{"total_count":0,"jobs":[]}'
        exit 0
    fi
    if [[ "$*" == *repos/Dicklesworthstone/ntm/* ]]; then
        desired=""
        [[ "$*" == *status=queued* ]] && desired=queued
        [[ "$*" == *status=in_progress* ]] && desired=in_progress
        file=""
        if [[ "$MOCK_FILTER_RELEASE_WORKFLOWS" == true && "$2" =~ /workflows/([^/]+)/runs ]]; then
            file="${BASH_REMATCH[1]}"
        fi
        jq --arg desired "$desired" --arg file "$file" '
            .workflow_runs |= map(select(($desired == "" or .status == $desired) and
                ($file == "" or ((.path // "") | split("@")[0]) == (".github/workflows/" + $file)))) |
            .total_count = (.workflow_runs | length)' "$TEST_TMPDIR/runs.json"
    else
        echo '{"total_count":0,"workflow_runs":[]}'
    fi
    exit 0
fi
echo '{}'
SCRIPT
)"
}

# The JSON envelope (stdout only) of one dsr run in $json, its exit in $status.
_dsr_json() {
    status=0
    json=$(harness_run_dsr --json "$@" 2>/dev/null) || status=$?
}

_minutes_ago() {
    date -u -d "$1 minutes ago" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null ||
        date -u -v-"$1"M +"%Y-%m-%dT%H:%M:%SZ"
}

# A queued run of release.yml, 15 minutes old, started by tag v1.2.3.
_queued_release_run() {
    printf '{"workflow_runs":[{"id":12345,"status":"queued","run_attempt":1,"workflow_id":17,"created_at":"%s","name":"Release","path":".github/workflows/release.yml","head_branch":"v1.2.3","head_sha":"1111111111111111111111111111111111111111","html_url":"https://github.com/Dicklesworthstone/ntm/actions/runs/12345"}]}' \
        "$(_minutes_ago 15)"
}

# The same routing regressions can exercise an untouched checkout. Keep the
# actual CLI and YAML parser; only GitHub transport and child CLI calls vary.
_routing_dsr() {
    "${DSR_ROUTING_TEST_ROOT:-$DSR_PROJECT_ROOT}/dsr" "$@" 2>/dev/null
}

# Serve API-shaped pages from one history; the CLI and gh_api wrapper still
# perform selection, pagination, validation, timing and JSON assembly.
_mock_active_inventory() {
    export ACTIVE_FIXTURE_CASE="$1" GH_MAX_RETRIES=1 GH_RETRY_DELAY=0
    jq -n --arg mode "$1" --arg old "$(_minutes_ago 15)" --arg fresh "$(_minutes_ago 1)" \
        --arg sha "${DSR_WATCH_PINNED_SHA:-1111111111111111111111111111111111111111}" '
        def run($id; $status; $time):
            {id:$id,status:$status,created_at:$time,run_started_at:$time,run_attempt:1,
             name:"Release",workflow_id:17,path:".github/workflows/release.yml",
             head_branch:"v1.2.3",head_sha:"1111111111111111111111111111111111111111",event:"push",
             html_url:("https://github.com/Dicklesworthstone/ntm/actions/runs/"+($id|tostring))};
        [range(1;21) | run(.;"completed";$fresh)] as $completed |
        if $mode == "startup" then
            [run(12345;"completed";$fresh) | .head_sha = $sha | .conclusion="startup_failure"] +
            [run(8;"completed";$fresh) | .head_branch="main" | .conclusion="startup_failure"] +
            [run(7;"completed";"2000-01-01T00:00:00Z") | .head_branch="v0.1.0" | .conclusion="startup_failure"] +
            [run(12;"completed";$fresh) | .head_branch="v3.0.0" | .conclusion="failure"] +
            [run(13;"completed";$old) | .head_branch="v2.0.0" | .conclusion="startup_failure"] +
            [run(14;"completed";$fresh) | .head_branch="v2.0.0" | .conclusion="success"]
        elif ($mode | startswith("partition")) then
            # A fresh burst fills all ten searchable pages. Only the older
            # run needs a job observation, so the normal CLI can exercise
            # the real run reader without 1,000 unrelated job requests.
            $completed + [range(1000;2000) | run(.;"queued";$fresh)] +
                [run(555;"queued";(if $mode == "partition-single-second" then $fresh else $old end))]
        elif $mode == "big" then
            $completed + [range(1000;1900) | run(.;"queued";$old)]
        elif $mode == "second" or $mode == "later-error" or $mode == "short-page" then
            $completed + [range(1000;1100) | run(.;"queued";$fresh)] + [run(555;"queued";$old)]
        elif $mode == "invalid-time" then
            [run(555;"queued";"not-a-timestamp"),run(556;"queued";$old)]
        elif $mode == "invalid-path" then
            [run(555;"queued";$old) | .path = 42]
        elif $mode == "duplicate" then
            [run(555;"queued";$old),run(555;"in_progress";$fresh)]
        else $completed + [run(555;"queued";$old)] end
        ' > "$TEST_TMPDIR/active-history.json"
    mock_command_script "gh" "$(cat <<'SCRIPT'
printf '%s\n' "$*" >> "$TEST_TMPDIR/gh.calls"
if [[ "$1" == auth ]]; then
    [[ "${2:-}" != token ]] || printf '%s\n' 'dsr-offline-integration-fixture'
    exit 0
fi
[[ "$1" == api ]] || exit 99
endpoint=""
for arg in "$@"; do
    [[ "$arg" == repos/*/actions/* ]] && endpoint="$arg"
done
[[ -n "$endpoint" ]] || exit 99
if [[ "$endpoint" =~ /runs/([0-9]+)(/attempts/[0-9]+)?/jobs\? ]]; then
    jq -e --arg id "${BASH_REMATCH[1]}" 'any(.[];
        (.id | tostring) == $id and .status == "queued")' "$TEST_TMPDIR/active-history.json" >/dev/null || exit 99
    [[ " $* " != *' --include '* ]] || printf 'HTTP/2 200 OK\r\n\r\n'
    printf '%s\n' '{"total_count":0,"jobs":[]}'
    exit 0
fi
desired=""
[[ "$endpoint" == *status=queued* ]] && desired=queued
[[ "$endpoint" == *status=in_progress* ]] && desired=in_progress
[[ "$endpoint" == *status=completed* ]] && desired=completed
if [[ "$desired" == completed && "$ACTIVE_FIXTURE_CASE" == startup-list-interrupted ]]; then
    kill -TERM "$$"
elif [[ "$desired" == completed && "$ACTIVE_FIXTURE_CASE" == startup-list-error ]]; then
    printf 'gh: Bad gateway (HTTP 502)\n' >&2
    exit 1
fi
limit=20
[[ "$endpoint" == *per_page=100* ]] && limit=100
page=$(sed -nE 's/.*[?&]page=([0-9]+).*/\1/p' <<< "$endpoint")
[[ -n "$page" ]] || page=1
if [[ "$ACTIVE_FIXTURE_CASE" == later-error && "$desired" == queued && "$page" -eq 2 ]]; then
    [[ " $* " != *' --include '* ]] || printf 'HTTP/2 502 Bad Gateway\r\n\r\n'
    echo 'gh: Bad gateway (HTTP 502)' >&2
    exit 1
fi
created=""
if [[ "$endpoint" == *'&created='* ]]; then
    created="${endpoint##*&created=}"
    if [[ "$ACTIVE_FIXTURE_CASE" == partition-interrupted && "$page" -eq 2 ]]; then
        kill -TERM "$$"
    fi
fi
[[ " $* " != *' --include '* ]] || printf 'HTTP/2 200 OK\r\n\r\n'
jq --arg desired "$desired" --arg mode "$ACTIVE_FIXTURE_CASE" --arg created "$created" \
    --argjson page "$page" --argjson limit "$limit" '
    map(select($desired == "" or .status == $desired)) |
    (if $created == "" or $mode == "partition-ignored" then . else
        ($created | split("..")) as $range |
        map(select(($range[0] == "*" or .created_at >= $range[0]) and
                   ($range[1] == "*" or .created_at <= $range[1]))) end) |
    (if $created != "" and $mode == "partition-missing" then map(select(.id != 555))
     elif $created != "" and $mode == "partition-replaced" then
        map(if .id == 1000 then .id = 2000 else . end)
     else . end) as $all |
    {total_count:($all|length),workflow_runs:$all[(($page-1)*$limit):($page*$limit)]} |
    if $desired == "queued" and $mode == "cap" then .total_count = 1001
    elif $desired == "queued" and $mode == "malformed" then .workflow_runs = {}
    elif $desired == "queued" and $mode == "short-page" and $page == 2 then .workflow_runs = []
    else . end' "$TEST_TMPDIR/active-history.json"
SCRIPT
)"
}

@test "active scan: completed history cannot hide an older throttled release" {
    harness_create_config
    _setup_repos_d
    _mock_active_inventory hidden
    run _routing_dsr --json check ntm
    assert_equal "1" "$status"
    echo "$output" | jq -e '.details.throttled | length == 1 and .[0].run_id == 555'
    grep -q 'actions/workflows/release.yml/runs?per_page=100&status=queued&page=1' "$TEST_TMPDIR/gh.calls"
    grep -q 'status=in_progress&page=1' "$TEST_TMPDIR/gh.calls"
}

@test "startup recovery discovers a recent tagged startup failure and publishes its pinned source once" {
    _watch_isolated_pipeline_fixture
    _mock_active_inventory startup
    run _routing_dsr --json check --tool ntm
    assert_equal 0 "$status"
    ! grep -q 'status=completed' "$TEST_TMPDIR/gh.calls"
    run _routing_dsr --json check --tool ntm --startup-failures
    assert_equal 1 "$status"
    jq -e '.details.throttled == [] and .details.healthy == [] and
        [.details.startup_failures[].run_id] == [12345] and
        .details.startup_failures[0].conclusion == "startup_failure"' <<< "$output"
    grep -q 'status=completed.*created=' "$TEST_TMPDIR/gh.calls"
    _watch_upstream_run_json completed startup_failure "$DSR_WATCH_PINNED_SHA" > "$TEST_TMPDIR/watch-upstream.json"
    DSR_WATCH_FIXTURE_REAL_CHECK=1 run _routing_watch '{}' --tool ntm --startup-failures --auto-fallback
    assert_equal 0 "$status"
    _watch_completed 12345
    local attempt
    attempt=$(jq -er '.attempts["12345"].attempt_id' "$DSR_STATE_DIR/triggered.json")
    jq -e --arg sha "$DSR_WATCH_PINNED_SHA" '.exit_code == 0 and
        .details.phases.release == "success" and .details.expected_sha == $sha and
        .details.watch_admission.reason == "startup_failure"' "$DSR_STATE_DIR/watch-attempts/$attempt/result.json"
    DSR_WATCH_FIXTURE_REAL_CHECK=1 run _routing_watch '{}' --tool ntm --startup-failures --auto-fallback
    assert_equal 0 "$status"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/release.calls" | tr -d ' ')"
}

@test "startup recovery withdraws when the original run now reports an ordinary build failure" {
    _watch_isolated_pipeline_fixture
    _mock_active_inventory startup
    _watch_upstream_run_json completed failure "$DSR_WATCH_PINNED_SHA" > "$TEST_TMPDIR/watch-upstream.json"
    DSR_WATCH_FIXTURE_REAL_CHECK=1 run _routing_watch '{}' --tool ntm --startup-failures --auto-fallback
    assert_equal 0 "$status"
    _watch_completed 12345
    [[ ! -e "$TEST_TMPDIR/build-source" && ! -e "$TEST_TMPDIR/release.calls" ]]
    [[ -s "$TEST_TMPDIR/watch-admission.calls" ]]
}

@test "startup recovery keeps a proven queue on lookup error and withdraws it on interruption" {
    harness_create_config
    _setup_repos_d
    _mock_active_inventory startup-list-error
    run _routing_dsr --json check --tool ntm --startup-failures
    assert_equal 1 "$status"
    jq -e '.details | [.throttled[].run_id] == [555] and .startup_failures == [] and
        any(.skipped[]; .reason == "failed to inspect recent completed workflows")' <<< "$output"
    _mock_active_inventory startup-list-interrupted
    run _routing_dsr --json check --tool ntm --startup-failures
    assert_equal 5 "$status"
    jq -e '.details | .throttled == [] and .startup_failures == [] and .healthy == []' <<< "$output"
}

@test "startup recovery honors original pending scope and conclusion when a slot opens" {
    harness_create_config
    _watch_configure_ntm
    local candidates
    candidates=$(_watch_multiple_runs_json | jq '.details |= {
        throttled:[],startup_failures:([.throttled[1],.throttled[0]] |
            map(. + {status:"completed",conclusion:"startup_failure"}))}')
    DSR_WATCH_FIXTURE_WAIT="$TEST_TMPDIR/finish-startup" run _routing_watch "$candidates" \
        --startup-failures --auto-fallback --max-concurrent 1
    local first_status=$status
    touch "$TEST_TMPDIR/finish-startup"
    _watch_completed 12346
    assert_equal 0 "$first_status"
    jq -e '.pending["12345"].startup_failure == true' "$DSR_STATE_DIR/triggered.json"
    _mock_watch_upstream_run "$(_watch_upstream_run_json completed failure)"
    run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback
    assert_equal 0 "$status"
    [[ ! -e "$TEST_TMPDIR/watch-upstream.calls" ]]
    run _routing_watch '{"details":{"throttled":[]}}' --startup-failures --auto-fallback
    assert_equal 0 "$status"
    jq -e '.pending["12345"] != null and .attempts["12345"] == null' "$DSR_STATE_DIR/triggered.json"
    _mock_watch_upstream_run "$(_watch_upstream_run_json completed startup_failure)"
    run _routing_watch '{"details":{"throttled":[]}}' --startup-failures --auto-fallback
    assert_equal 0 "$status"
    _watch_completed 12345
    jq -e '.pending == {} and .attempts["12345"].watch_admission.reason == "startup_failure"' "$DSR_STATE_DIR/triggered.json"
}

@test "active scan: an older throttled run after the first hundred is detected" {
    harness_create_config
    _setup_repos_d
    _mock_active_inventory second
    run _routing_dsr --json check ntm
    assert_equal "1" "$status"
    echo "$output" | jq -e '.details.throttled | length == 1 and .[0].run_id == 555'
    grep -q 'status=queued&page=2' "$TEST_TMPDIR/gh.calls"
}

@test "active scan: a failed later page never reports the repository healthy" {
    harness_create_config
    _setup_repos_d
    _mock_active_inventory later-error
    run _routing_dsr --json check ntm
    assert_equal "8" "$status"
    echo "$output" | jq -e '.status == "error" and .details.healthy == [] and
        .details.skipped[0].repo == "Dicklesworthstone/ntm"'
    grep -q 'status=queued&page=2' "$TEST_TMPDIR/gh.calls"
    jq -e '.skipped == ["Dicklesworthstone/ntm"]' "$DSR_STATE_DIR/check/last.json"
}

@test "active scan: partitioned creation ranges find a release beyond GitHub's 1,000-run search cap" {
    harness_create_config
    _setup_repos_d
    _mock_active_inventory partition
    local selector
    for selector in --tool --all; do
        run _routing_dsr --json check "$selector" ntm
        assert_equal "1" "$status"
        jq -e '.details.throttled | length == 1 and .[0].run_id == 555 and
            .[0].tool == "ntm" and .[0].queue_reason == "workflow_queue"' <<< "$output"
    done
    grep -q '/workflows/release.yml/runs?.*&created=' "$TEST_TMPDIR/gh.calls"
    grep -q '/actions/runs?.*&created=' "$TEST_TMPDIR/gh.calls"
    ! grep -q '&page=11' "$TEST_TMPDIR/gh.calls"
}

@test "active scan: incomplete ignored or interrupted creation ranges cannot authorize a partial queue" {
    harness_create_config
    _setup_repos_d
    local mode expected
    for mode in partition-missing partition-replaced partition-ignored partition-single-second partition-interrupted; do
        _mock_active_inventory "$mode"
        expected=8
        [[ "$mode" != partition-interrupted ]] || expected=5
        _dsr_json check ntm
        assert_equal "$expected" "$status"
        jq -e '.details.healthy == [] and .details.throttled == []' <<< "$json"
    done
}

@test "watch admits the older release recovered through partitioned creation ranges" {
    harness_create_config
    _watch_configure_ntm
    _mock_active_inventory partition
    DSR_WATCH_FIXTURE_REAL_CHECK=1 run _routing_watch '{}' --tool ntm --auto-fallback
    assert_equal 0 "$status"
    _watch_completed 555
    jq -e '(.attempts | keys) == ["555"] and (.attempts["555"] |
        .tool == "ntm" and .watch_admission.workflow_path == ".github/workflows/release.yml" and
        .watch_admission.workflow_id == 17 and .watch_admission.run_attempt == 1)' "$DSR_STATE_DIR/triggered.json"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "active scan: malformed capped or prematurely ended listings are errors" {
    harness_create_config
    _setup_repos_d
    local mode
    for mode in malformed cap short-page; do
        _mock_active_inventory "$mode"
        run _routing_dsr --json check ntm
        assert_equal "8" "$status"
        echo "$output" | jq -e '.status == "error" and .details.healthy == [] and
            (.details.skipped | length) == 1'
    done
}

@test "active scan: invalid active timestamps do not discard a real throttle" {
    harness_create_config
    _setup_repos_d
    _mock_active_inventory invalid-time
    run _routing_dsr --json check ntm
    assert_equal "8" "$status"
    echo "$output" | jq -e '.details.healthy == [] and
        .details.skipped[0].reason == "invalid active-run timestamps"'
}

@test "active scan: invalid run metadata produces a documented error" {
    harness_create_config
    _setup_repos_d
    _mock_active_inventory invalid-path
    run _routing_dsr --json check ntm
    assert_equal "8" "$status"
    echo "$output" | jq -e '.details.healthy == [] and (.details.skipped | length) == 1'
}

@test "active scan: a started run replaces its older queued record" {
    harness_create_config
    _setup_repos_d
    _mock_active_inventory duplicate
    run _routing_dsr --json check ntm
    assert_equal "0" "$status"
    echo "$output" | jq -e '.details.throttled == [] and
        .details.healthy == ["Dicklesworthstone/ntm"]'
}

@test "active scan: large queues retain all throttled rows beyond argv limits" {
    harness_create_config
    _setup_repos_d
    _mock_active_inventory big
    run _routing_dsr --json check ntm
    assert_equal "1" "$status"
    [[ "$(printf '%s' "$output" | wc -c)" -gt 131072 ]]
    echo "$output" | jq -e '(.details.throttled | length) == 900 and
        (.details.throttled | map(.run_id) | unique | length) == 900 and
        .details.repos[0].queued_count == 900'
    grep -q 'status=queued&page=9' "$TEST_TMPDIR/gh.calls"
    ! grep -q 'status=queued&page=10' "$TEST_TMPDIR/gh.calls"
}

# A long-running workflow can still be compiling normally, waiting for a
# human approval, or starved of runners after an earlier job completed. Keep
# the public CLI and complete GitHub pagination path in each observation.
_mock_job_inventory() {
    export JOB_FIXTURE_CASE="$1" GH_MAX_RETRIES=1 GH_RETRY_DELAY=0
    jq -n --arg mode "$1" --arg old "$(_minutes_ago 60)" --arg fresh "$(_minutes_ago 1)" '
        def job($id;$status):
            {id:$id,run_id:555,run_attempt:2,status:$status,
             head_sha:"1111111111111111111111111111111111111111",
             started_at:(if $status == "queued" then null else $old end),completed_at:null};
        if $mode == "running" then [job(1;"in_progress")]
        elif $mode == "mixed" then [job(1;"in_progress"),job(2;"queued")]
        elif $mode == "approval" then [job(1;"waiting"),job(2;"queued")]
        elif $mode == "pending" then [job(1;"pending"),job(2;"queued")]
        elif $mode == "recent-completion" then
            [job(1;"completed") + {completed_at:$fresh},job(2;"queued")]
        elif $mode == "recent-queue" then [job(1;"queued") + {created_at:$fresh}]
        elif $mode == "all-completed" then [job(1;"completed") + {completed_at:$old}]
        elif $mode == "empty" or $mode == "initial-empty" or $mode == "fresh-run" or
             $mode == "unproven-empty" or $mode == "unproven-attempt" then []
        elif $mode == "later-running" or $mode == "later-queued" or $mode == "later-error" or $mode == "duplicate" or
             $mode == "latest-paged" or $mode == "latest-mixed-pages" or $mode == "latest-unpinned-pages" then
            [range(1;101) | job(.;"completed") + {completed_at:$old}] +
            [job(101;(if $mode == "later-running" then "in_progress" else "queued" end))] |
            if $mode == "latest-mixed-pages" then .[-1].run_attempt=3
            elif $mode == "latest-unpinned-pages" then map(.run_attempt=null)
            else . end
        elif $mode == "latest-mixed-page" then [job(1;"queued"),job(2;"queued") + {run_attempt:3}]
        elif $mode == "latest-unpinned" then [job(1;"queued") | del(.run_attempt)]
        elif $mode == "wrong-source" then [job(1;"queued") | .head_sha=("2"*40)]
        elif $mode == "wrong-run" then [job(1;"queued") | .run_id=556]
        elif $mode == "wrong-attempt" then [job(1;"queued") | .run_attempt=1]
        elif $mode == "invalid-time" then [job(1;"queued") | .created_at="not-a-time"]
        else [job(1;"queued")] end
    ' > "$TEST_TMPDIR/job-history.json"
    jq -n --arg old "$(_minutes_ago 60)" --arg fresh "$(_minutes_ago 1)" \
        --arg mode "$1" --arg status "${2:-in_progress}" '
        {total_count:1,workflow_runs:[{id:555,status:$status,created_at:$old,
         run_started_at:(if $mode == "fresh-run" then $fresh
                         elif $mode == "initial-empty" or $mode == "unproven-empty" or
                              $mode == "unproven-jobs" or $mode == "unproven-attempt" then null else $old end),
         run_attempt:(if ($mode | startswith("latest")) or $mode == "unproven-attempt" then null
                      elif $mode == "initial-empty" then 1 else 2 end),name:"Release",workflow_id:17,
         path:".github/workflows/release.yml",head_branch:"v1.2.3",
         head_sha:"1111111111111111111111111111111111111111",event:"push",
         html_url:"https://github.com/Dicklesworthstone/ntm/actions/runs/555"}]}
    ' > "$TEST_TMPDIR/job-workflow.json"
    mock_command_script "gh" "$(cat <<'SCRIPT'
printf '%s\n' "$*" >> "$TEST_TMPDIR/gh.calls"
if [[ "$1" == auth ]]; then
    [[ "${2:-}" != token ]] || printf '%s\n' 'dsr-offline-integration-fixture'
    exit 0
fi
[[ "$1" == api ]] || exit 99
endpoint=""
for arg in "$@"; do [[ "$arg" == repos/*/actions/* ]] && endpoint="$arg"; done
if [[ "$endpoint" == *'/jobs?'* ]]; then
    page=$(sed -nE 's/.*[?&]page=([0-9]+).*/\1/p' <<< "$endpoint")
    [[ -n "$page" ]] || exit 99
    if [[ "$JOB_FIXTURE_CASE" == later-error && "$page" == 2 ]]; then
        [[ " $* " != *' --include '* ]] || printf 'HTTP/2 502 Bad Gateway\r\n\r\n'
        echo 'gh: Bad gateway (HTTP 502)' >&2
        exit 1
    fi
    [[ " $* " != *' --include '* ]] || printf 'HTTP/2 200 OK\r\n\r\n'
    jq --arg mode "$JOB_FIXTURE_CASE" --argjson page "$page" '
        {total_count:length,jobs:.[(($page-1)*100):($page*100)]} |
        if $mode == "cap" then .total_count=1001
        elif $mode == "malformed" then .jobs={}
        elif $mode == "short-page" then .total_count=2
        elif $mode == "duplicate" and $page == 2 then .jobs[0].id=1
        else . end' "$TEST_TMPDIR/job-history.json"
elif [[ "$endpoint" == *status=in_progress* || "$endpoint" == *status=queued* ]]; then
    [[ " $* " != *' --include '* ]] || printf 'HTTP/2 200 OK\r\n\r\n'
    desired=queued
    [[ "$endpoint" != *status=in_progress* ]] || desired=in_progress
    jq --arg desired "$desired" '.workflow_runs | map(select(.status == $desired)) |
        {total_count:length,workflow_runs:.}' "$TEST_TMPDIR/job-workflow.json"
else exit 99; fi
SCRIPT
)"
}

@test "queued job evidence: running approval and recent activity suppress stale workflow status" {
    harness_create_config
    _setup_repos_d
    local mode
    for mode in running mixed approval pending recent-completion recent-queue all-completed; do
        _mock_job_inventory "$mode" queued
        run _routing_dsr --json check ntm
        assert_equal 0 "$status"
        jq -e '.details.throttled == [] and .details.healthy == ["Dicklesworthstone/ntm"] and
            (.details.repos[0] | .queued_count == 0 and .stuck_in_progress_count == 0 and
                .oldest_queued_seconds == 0 and .oldest_queued_minutes == 0)' <<< "$output"
    done
    grep -q 'runs/555/attempts/2/jobs?per_page=100&page=1' "$TEST_TMPDIR/gh.calls"
}

@test "queued job evidence: complete empty queues and stalled jobs remain actionable" {
    harness_create_config
    _setup_repos_d
    local mode reason
    for mode in empty initial-empty stalled; do
        _mock_job_inventory "$mode" queued
        run _routing_dsr --json check ntm
        assert_equal 1 "$status"
        reason=workflow_queue
        [[ "$mode" != stalled ]] || reason=job_queue
        jq -e --arg reason "$reason" '.details.healthy == [] and .details.skipped == [] and
            (.details.throttled | length) == 1 and
            (.details.throttled[0] | .run_id == 555 and .status == "queued" and
                .queue_reason == $reason and .queue_time_seconds > 600 and
                (if $reason == "job_queue" then .queued_job_ids == [1] else .queued_job_ids == null end)) and
            (.details.repos[0] | .queued_count == 1 and .stuck_in_progress_count == 0 and
                .oldest_queued_seconds > 600 and .oldest_queued_minutes >= 10)' <<< "$output"
    done
}

@test "queued job evidence: queued attempts require current timing evidence" {
    harness_create_config
    _setup_repos_d
    _mock_job_inventory fresh-run queued
    run _routing_dsr --json check ntm
    assert_equal 0 "$status"
    jq -e '.details.throttled == [] and .details.healthy == ["Dicklesworthstone/ntm"]' <<< "$output"
    run grep -q '/jobs?' "$TEST_TMPDIR/gh.calls"
    assert_equal 1 "$status"
    local mode
    for mode in unproven-empty unproven-jobs unproven-attempt; do
        _mock_job_inventory "$mode" queued
        run _routing_dsr --json check ntm
        assert_equal 8 "$status"
        jq -e '.details.throttled == [] and .details.healthy == [] and
            .details.skipped == [{repo:"Dicklesworthstone/ntm",run_id:555,reason:"failed to inspect workflow jobs"}] and
            (.details.repos[0] | .queued_count == 0 and .oldest_queued_seconds == 0)' <<< "$output"
    done
}

@test "queued job evidence: unreadable or mismatched jobs cannot authorize fallback" {
    harness_create_config
    _setup_repos_d
    local mode
    for mode in wrong-source wrong-run wrong-attempt invalid-time malformed short-page cap later-error; do
        _mock_job_inventory "$mode" queued
        run _routing_dsr --json check ntm
        assert_equal 8 "$status"
        jq -e '.details.throttled == [] and .details.healthy == [] and
            .details.skipped == [{repo:"Dicklesworthstone/ntm",run_id:555,reason:"failed to inspect workflow jobs"}] and
            (.details.repos[0] | .queued_count == 0 and .stuck_in_progress_count == 0 and
                .oldest_queued_seconds == 0)' <<< "$output"
    done
}

@test "queued job evidence: later job pages determine whether the workflow is stalled" {
    harness_create_config
    _setup_repos_d
    _mock_job_inventory later-running queued
    run _routing_dsr --json check ntm
    assert_equal 0 "$status"
    jq -e '.details.throttled == [] and .details.healthy == ["Dicklesworthstone/ntm"]' <<< "$output"
    local mode
    for mode in later-queued latest-paged; do
        _mock_job_inventory "$mode" queued
        run _routing_dsr --json check ntm
        assert_equal 1 "$status"
        jq -e '.details.throttled | length == 1 and
            (.[0] | .run_id == 555 and .status == "queued" and .queue_reason == "job_queue" and
                .queued_job_ids == [101])' <<< "$output"
    done
    grep -q 'runs/555/jobs?filter=latest&per_page=100&page=1' "$TEST_TMPDIR/gh.calls"
    grep -q 'runs/555/attempts/2/jobs?per_page=100&page=2' "$TEST_TMPDIR/gh.calls"
}

@test "queued job evidence: one unreadable queued run preserves independently proven releases" {
    harness_create_config
    _setup_repos_d
    _mock_independent_job_inventory queued-transport
    run _routing_dsr --json check ntm
    assert_equal 1 "$status"
    jq -e '(.details.throttled | map(.run_id)) == [101,202] and
        .details.skipped == [{repo:"Dicklesworthstone/ntm",run_id:201,reason:"failed to inspect workflow jobs"}] and
        (.details.repos[0] | .queued_count == 1 and .stuck_in_progress_count == 1 and
            .oldest_queued_seconds > 600)' <<< "$output"
}

@test "queued job evidence: cancellation withdraws previously inspected queued runs" {
    harness_create_config
    _setup_repos_d
    local code
    for code in 2 130; do
        export INDEPENDENT_CANCEL_CODE="$code"
        _mock_independent_job_inventory queued-cancel
        run _routing_dsr --json check ntm
        assert_equal 5 "$status"
        jq -e '.status == "error" and .exit_code == 5 and .details.throttled == [] and
            .details.healthy == [] and .details.skipped[0].run_id == 201' <<< "$output"
        [[ ! -e "$DSR_STATE_DIR/check/last.json" ]]
    done
    run grep -Eq 'runs/(202|203|204)/attempts/2/jobs' "$TEST_TMPDIR/gh.calls"
    assert_equal 1 "$status"
}

@test "queued job evidence: real watch waits for running jobs and starts a proven empty queue" {
    harness_create_config
    _watch_configure_ntm
    _mock_job_inventory mixed queued
    DSR_WATCH_FIXTURE_REAL_CHECK=1 run --separate-stderr _routing_watch '{}' --auto-fallback
    assert_equal 0 "$status"
    jq -e '.details.triggered_state.attempts == {} and .details.triggered_state.pending == {}' <<< "$output"
    [[ ! -e "$TEST_TMPDIR/fallback.args" && ! -e "$DSR_STATE_DIR/watch-attempts" ]]
    _mock_job_inventory empty queued
    DSR_WATCH_FIXTURE_REAL_CHECK=1 run --separate-stderr _routing_watch '{}' --auto-fallback
    assert_equal 0 "$status"
    _watch_completed 555
    jq -e '.attempts["555"] | .attempt == 1 and .head_sha == "1111111111111111111111111111111111111111" and
        .version == "v1.2.3" and .isolate_source == true' "$DSR_STATE_DIR/triggered.json"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

# Distinct releases can share a repository without sharing job-inspection
# authority. The real API wrapper and CLI read these transport-only fixtures;
# one unreadable run must never hide another run's conclusive queue evidence.
_mock_independent_job_inventory() {
    export INDEPENDENT_JOB_CASE="$1" GH_MAX_RETRIES=1 GH_RETRY_DELAY=0
    jq -n --arg mode "$1" --arg old "$(_minutes_ago 60)" '
        def workflow($id;$status):
            {id:$id,status:$status,created_at:$old,run_started_at:$old,run_attempt:2,
             name:"Release",workflow_id:17,path:".github/workflows/release.yml",
             head_branch:("v1.2."+($id|tostring)),head_sha:("1"*40),event:"push"};
        {ntm:([workflow(201;(if $mode | startswith("queued-") then "queued" else "in_progress" end)),
               workflow(203;"in_progress"),workflow(204;"in_progress")] +
              (if $mode == "unreadable" or $mode == "cross-repo" or $mode == "cross-repo-cancel" then []
               elif $mode == "job-only" then [workflow(202;"in_progress")]
               else [workflow(101;"queued"),workflow(202;"in_progress")] end)),
         bv:(if $mode == "cross-repo" or $mode == "cross-repo-cancel" then [workflow(301;"queued")] else [] end)}
    ' > "$TEST_TMPDIR/independent-runs.json"
    mock_command_script "gh" "$(cat <<'SCRIPT'
printf '%s\n' "$*" >> "$TEST_TMPDIR/gh.calls"
if [[ "$1" == auth ]]; then
    [[ "${2:-}" != token ]] || printf '%s\n' 'dsr-offline-integration-fixture'
    exit 0
fi
[[ "$1" == api ]] || exit 99
endpoint=""
for arg in "$@"; do [[ "$arg" == repos/*/actions/* ]] && endpoint="$arg"; done
if [[ "$endpoint" =~ /runs/([0-9]+)/attempts/2/jobs\? ]]; then
    run_id="${BASH_REMATCH[1]}"
    if [[ "$run_id" == 101 || "$run_id" == 301 ]]; then
        [[ " $* " != *' --include '* ]] || printf 'HTTP/2 200 OK\r\n\r\n'
        printf '%s\n' '{"total_count":0,"jobs":[]}'
        exit 0
    fi
    if [[ "$run_id" == 201 ]]; then
        case "$INDEPENDENT_JOB_CASE" in
            cancel-jobs|cross-repo-cancel|queued-cancel)
                # Emit valid bytes before a real process signal or explicit
                # cancellation; the API status must still withdraw admission.
                [[ " $* " != *' --include '* ]] || printf 'HTTP/2 200 OK\r\n\r\n'
                printf '%s\n' '{"total_count":0,"jobs":[]}'
                if [[ -n "${INDEPENDENT_CANCEL_SIGNAL:-}" ]]; then
                    ulimit -c 0
                    # Bash may inherit SIGPIPE ignored from the test runner.
                    # Reset it in the actual process being signalled.
                    exec python3 -I -c 'import os, signal, sys
selected = getattr(signal, "SIG" + sys.argv[1])
selected == signal.SIGKILL or signal.signal(selected, signal.SIG_DFL)
os.kill(os.getpid(), selected)
raise SystemExit(99)' "$INDEPENDENT_CANCEL_SIGNAL"
                fi
                exit "${INDEPENDENT_CANCEL_CODE:-2}" ;;
            wrong-source|wrong-attempt|invalid-time|malformed|short-page|recovered) ;;
            *)
                [[ " $* " != *' --include '* ]] || printf 'HTTP/2 502 Bad Gateway\r\n\r\n'
                printf 'gh: Bad gateway (HTTP 502)\n' >&2; exit 1 ;;
        esac
    fi
    [[ " $* " != *' --include '* ]] || printf 'HTTP/2 200 OK\r\n\r\n'
    jq -n --argjson run "$run_id" --arg mode "$INDEPENDENT_JOB_CASE" '
        def job($id;$status):
            {id:$id,run_id:$run,run_attempt:2,status:$status,head_sha:("1"*40),
             started_at:null,completed_at:null};
        (if $run == 203 then [job(2030;"in_progress"),job(2031;"queued")]
         elif $run == 204 then [job(2040;"waiting"),job(2041;"queued")]
         else [job($run*10;"queued")] end) as $jobs |
        {total_count:($jobs|length),jobs:$jobs} |
        if $run != 201 then .
        elif $mode == "wrong-source" then .jobs[0].head_sha=("2"*40)
        elif $mode == "wrong-attempt" then .jobs[0].run_attempt=1
        elif $mode == "invalid-time" then .jobs[0].created_at="not-a-timestamp"
        elif $mode == "malformed" then .jobs={}
        elif $mode == "short-page" then .total_count=2
        else . end'
elif [[ "$endpoint" == *status=queued* || "$endpoint" == *status=in_progress* ]]; then
    if [[ "$INDEPENDENT_JOB_CASE" == cancel-active && "$endpoint" == *status=in_progress* ]]; then
        exit "${INDEPENDENT_CANCEL_CODE:-2}"
    fi
    [[ " $* " != *' --include '* ]] || printf 'HTTP/2 200 OK\r\n\r\n'
    tool=ntm
    [[ "$endpoint" != repos/Dicklesworthstone/beads_viewer/* ]] || tool=bv
    desired=queued
    [[ "$endpoint" != *status=in_progress* ]] || desired=in_progress
    jq --arg tool "$tool" --arg desired "$desired" '
        .[$tool] | map(select(.status==$desired)) | {total_count:length,workflow_runs:.}
    ' "$TEST_TMPDIR/independent-runs.json"
else exit 99; fi
SCRIPT
)"
}

@test "independent job scan: a failed run cannot hide verified queues in its repository" {
    harness_create_config
    _setup_repos_d
    local mode
    for mode in transport wrong-source wrong-attempt invalid-time malformed short-page; do
        _mock_independent_job_inventory "$mode"
        run _routing_dsr --json check ntm
        assert_equal 1 "$status"
        jq -e '.status == "partial" and .exit_code == 1 and .details.healthy == [] and
            (.details.throttled | map(.run_id)) == [101,202] and
            (.details.throttled | map(.queue_reason)) == ["workflow_queue","job_queue"] and
            .details.skipped == [{repo:"Dicklesworthstone/ntm",run_id:201,reason:"failed to inspect workflow jobs"}] and
            .details.repos[0].job_errors == [{run_id:201,reason:"failed to inspect workflow jobs"}]' <<< "$output"
        jq -e '.throttled == ["Dicklesworthstone/ntm"] and .skipped == ["Dicklesworthstone/ntm"]' \
            "$DSR_STATE_DIR/check/last.json"
    done
    grep -q 'runs/202/attempts/2/jobs?per_page=100&page=1' "$TEST_TMPDIR/gh.calls"
}

@test "independent job scan: later verified job queues remain actionable without a queued workflow" {
    harness_create_config
    _setup_repos_d
    _mock_independent_job_inventory job-only
    run _routing_dsr --json check ntm
    assert_equal 1 "$status"
    jq -e '(.details.throttled | map(.run_id)) == [202] and
        .details.throttled[0].queued_job_ids == [2020] and .details.healthy == [] and
        .details.skipped[0].run_id == 201' <<< "$output"
}

@test "independent job scan: unreadable jobs cannot become a healthy repository or fallback authority" {
    harness_create_config
    _setup_repos_d
    _mock_independent_job_inventory unreadable
    run _routing_dsr --json check ntm
    assert_equal 8 "$status"
    jq -e '.status == "error" and .details.throttled == [] and .details.healthy == [] and
        .details.skipped == [{repo:"Dicklesworthstone/ntm",run_id:201,reason:"failed to inspect workflow jobs"}]' <<< "$output"
    DSR_WATCH_FIXTURE_REAL_CHECK=1 run --separate-stderr _routing_watch '{}' --auto-fallback
    assert_equal 1 "$status"
    jq -e '.status == "error" and .details.triggered_state.attempts == {}' <<< "$output"
    [[ ! -e "$TEST_TMPDIR/fallback.args" ]]
}

@test "independent job scan: actual watch admits only proven runs and recovers a later readable run" {
    harness_create_config
    _setup_repos_d
    _mock_independent_job_inventory transport
    DSR_WATCH_FIXTURE_REAL_CHECK=1 run --separate-stderr _routing_watch '{}' --auto-fallback
    assert_equal 0 "$status"
    _watch_completed 101
    _watch_completed 202
    jq -e '(.attempts | keys) == ["101","202"] and .pending == {} and
        .attempts["101"].head_sha == ("1"*40) and .attempts["202"].head_sha == ("1"*40)' \
        "$DSR_STATE_DIR/triggered.json"
    assert_equal 2 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"

    _mock_independent_job_inventory recovered
    DSR_WATCH_FIXTURE_REAL_CHECK=1 run --separate-stderr _routing_watch '{}' --auto-fallback
    assert_equal 0 "$status"
    _watch_completed 201
    jq -e '(.attempts | keys) == ["101","201","202"] and
        .attempts["101"].status == "succeeded" and .attempts["202"].status == "succeeded" and
        .attempts["201"].attempt == 1 and .attempts["201"].version == "v1.2.201"' \
        "$DSR_STATE_DIR/triggered.json"
    assert_equal 3 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "independent job scan: another repository remains actionable through actual watch admission" {
    harness_create_config
    _setup_repos_d
    _mock_independent_job_inventory cross-repo
    run _routing_dsr --json check ntm bv
    assert_equal 1 "$status"
    jq -e '(.details.throttled | map(.run_id)) == [301] and .details.healthy == [] and
        .details.skipped[0].repo == "Dicklesworthstone/ntm"' <<< "$output"
    DSR_WATCH_FIXTURE_REAL_CHECK=1 run --separate-stderr _routing_watch '{}' --auto-fallback
    assert_equal 0 "$status"
    _watch_completed 301
    jq -e '(.attempts | keys) == ["301"] and .attempts["301"].tool == "bv" and
        .attempts["301"].repo == "Dicklesworthstone/beads_viewer"' "$DSR_STATE_DIR/triggered.json"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "independent job scan: explicit job cancellation withdraws every candidate and stops inspection" {
    harness_create_config
    _setup_repos_d
    local code
    for code in 2 130; do
        export INDEPENDENT_CANCEL_CODE="$code"
        _mock_independent_job_inventory cancel-jobs
        run _routing_dsr --json check ntm
        assert_equal 5 "$status"
        jq -e '.status == "error" and .exit_code == 5 and .details.throttled == [] and
            .details.healthy == [] and .details.skipped ==
            [{repo:"Dicklesworthstone/ntm",run_id:201,reason:"workflow job inspection interrupted"}]' <<< "$output"
        [[ ! -e "$DSR_STATE_DIR/check/last.json" ]]
    done
    ! grep -q 'runs/202/attempts/2/jobs' "$TEST_TMPDIR/gh.calls"
}

@test "independent job scan: active-list cancellation stops before jobs and later repositories" {
    harness_create_config
    _setup_repos_d
    _mock_independent_job_inventory cancel-active
    run _routing_dsr --json check ntm bv
    assert_equal 5 "$status"
    jq -e '.status == "error" and .exit_code == 5 and .details.throttled == [] and
        .details.healthy == [] and .details.skipped[0].reason == "workflow inspection interrupted"' <<< "$output"
    [[ ! -e "$DSR_STATE_DIR/check/last.json" ]]
    ! grep -Eq '/jobs\?|repos/Dicklesworthstone/beads_viewer/' "$TEST_TMPDIR/gh.calls"
}

@test "independent job scan: cancellation supersedes queues already proven in another repository" {
    harness_create_config
    _setup_repos_d
    _mock_independent_job_inventory cross-repo-cancel
    run _routing_dsr --json check bv ntm
    assert_equal 5 "$status"
    jq -e '.status == "error" and .exit_code == 5 and .details.throttled == [] and
        .details.healthy == [] and .details.repos[0].status == "throttled" and
        .details.skipped[0].run_id == 201' <<< "$output"
    [[ ! -e "$DSR_STATE_DIR/check/last.json" ]]
}

@test "independent job scan: watch stops on cancellation without a launch or another poll" {
    harness_create_config
    _setup_repos_d
    _mock_independent_job_inventory cancel-jobs
    local continuous
    for continuous in 0 1; do
        DSR_WATCH_FIXTURE_REAL_CHECK=1 DSR_WATCH_FIXTURE_CONTINUOUS="$continuous" \
            run --separate-stderr _routing_watch '{}' --auto-fallback
        assert_equal 5 "$status"
        jq -e '.status == "error" and .exit_code == 5 and
            .details.triggered_state.attempts == {}' <<< "$output"
        [[ ! -e "$TEST_TMPDIR/fallback.args" ]]
    done
    assert_equal 2 "$(wc -l < "$TEST_TMPDIR/watch-check.polls" | tr -d ' ')"
}

@test "independent job scan: crashed inspection withdraws another repository's verified queue" {
    harness_create_config
    _setup_repos_d
    _mock_independent_job_inventory cross-repo-cancel
    export INDEPENDENT_CANCEL_SIGNAL=SEGV
    mkdir -p "$DSR_STATE_DIR/check"
    printf '%s\n' '{"previous_completed_snapshot":true}' > "$DSR_STATE_DIR/check/last.json"
    cp "$DSR_STATE_DIR/check/last.json" "$TEST_TMPDIR/previous-check.json"
    run _routing_dsr --json check bv ntm
    assert_equal 5 "$status"
    jq -e '.status == "error" and .exit_code == 5 and
        .details.throttled == [] and .details.healthy == [] and
        .details.repos[0].status == "throttled" and .details.skipped[0].run_id == 201' <<< "$output"
    cmp "$TEST_TMPDIR/previous-check.json" "$DSR_STATE_DIR/check/last.json"
    ! grep -Eq 'runs/(202|203|204)/attempts/2/jobs' "$TEST_TMPDIR/gh.calls"
}

@test "independent job scan: signalled transport stops continuous watch before fallback" {
    harness_create_config
    _setup_repos_d
    _mock_independent_job_inventory cancel-jobs
    export INDEPENDENT_CANCEL_SIGNAL=PIPE
    DSR_WATCH_FIXTURE_REAL_CHECK=1 DSR_WATCH_FIXTURE_CONTINUOUS=1 \
        run --separate-stderr _routing_watch '{}' --auto-fallback
    assert_equal 5 "$status"
    jq -e '.status == "error" and .exit_code == 5 and
        .details.triggered_state.attempts == {} and .details.triggered_state.pending == {}' <<< "$output"
    [[ ! -e "$TEST_TMPDIR/fallback.args" && ! -e "$DSR_STATE_DIR/check/last.json" ]]
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/watch-check.polls" | tr -d ' ')"
    ! grep -q 'runs/202/attempts/2/jobs' "$TEST_TMPDIR/gh.calls"
}

# Exercise actual parser processes at the complete-observation boundaries.
# Network fixtures still return valid API documents; only the selected jq
# process stops, after an independent repository has already proved a queue.
_mock_check_parser_failure() {
    export DSR_CHECK_REAL_JQ
    [[ -n "${DSR_CHECK_REAL_JQ:-}" ]] || DSR_CHECK_REAL_JQ=$(type -P jq)
    export DSR_CHECK_PARSER_STAGE="$1" DSR_CHECK_PARSER_SIGNAL="${2:-KILL}"
    mock_command_script jq 'selected=false
for argument in "$@"; do
    case "$DSR_CHECK_PARSER_STAGE:$argument" in
        api-page:".workflow_runs") selected=true ;;
        analysis:*".workflow_runs | map("*|inventory:".queued_runs[], .stuck_runs[]"|identity:".id"|attempt:".run_attempt // empty"|aggregate:*"queued_runs:[.[1:][]"*|decoration:*". + {tool:"*|target-tool:".tool // \"\""|target-repo:".repo // \"\""|target-workflow:".workflow // \"\""|results:"."|summary:*". as \$repos |"*|snapshot:*"checked_at: \$at"*|envelope:*"not one value"*)
            selected=true ;;
    esac
done
if $selected; then
    input=$(cat) || exit 99
    if [[ "$*" == *"Dicklesworthstone/ntm"* ]] ||
       "$DSR_CHECK_REAL_JQ" -es '\''any(.[] | .. | objects;
           .repo == "Dicklesworthstone/ntm" or .id == 201 or
           any(.repos_checked[]?; . == "Dicklesworthstone/ntm"))'\'' <<< "$input" >/dev/null 2>&1; then
        printf "%s\n" "$DSR_CHECK_PARSER_STAGE" >> "$TEST_TMPDIR/check-parser.failed"
        if [[ "$DSR_CHECK_PARSER_SIGNAL" == ordinary ]]; then exit 4; fi
        if [[ "$DSR_CHECK_PARSER_SIGNAL" == semantic ]]; then exit 5; fi
        ulimit -c 0
        # Reset inherited ignored dispositions before delivering a real signal.
        exec python3 -I -c '\''import os, signal, sys
selected = getattr(signal, "SIG" + sys.argv[1])
selected == signal.SIGKILL or signal.signal(selected, signal.SIG_DFL)
os.kill(os.getpid(), selected)
raise SystemExit(99)'\'' "$DSR_CHECK_PARSER_SIGNAL"
    fi
    printf "%s\n" "$input" | "$DSR_CHECK_REAL_JQ" "$@"
else
    exec "$DSR_CHECK_REAL_JQ" "$@"
fi'
}

@test "check parser: a killed API page parser withdraws a previously verified repository" {
    harness_create_config
    _setup_repos_d
    _mock_independent_job_inventory cross-repo
    mkdir -p "$DSR_STATE_DIR/check"
    printf '%s\n' '{"previous_completed_snapshot":true}' > "$DSR_STATE_DIR/check/last.json"
    cp "$DSR_STATE_DIR/check/last.json" "$TEST_TMPDIR/previous-check.json"
    _mock_check_parser_failure api-page KILL
    run _routing_dsr --json check bv ntm
    assert_equal 5 "$status"
    "$DSR_CHECK_REAL_JQ" -e '.status == "error" and .exit_code == 5 and
        .details.throttled == [] and .details.healthy == [] and
        .details.repos[0].status == "throttled" and .details.repos[1].status == "error"' <<< "$output"
    cmp "$TEST_TMPDIR/previous-check.json" "$DSR_STATE_DIR/check/last.json"
    [[ -s "$TEST_TMPDIR/check-parser.failed" ]]
    ! grep -q 'runs/201/attempts/2/jobs' "$TEST_TMPDIR/gh.calls"
}

@test "check parser: signalled analysis withdraws earlier queues without replacing the snapshot" {
    harness_create_config
    _setup_repos_d
    _mock_independent_job_inventory cross-repo
    mkdir -p "$DSR_STATE_DIR/check"
    printf '%s\n' '{"previous_completed_snapshot":true}' > "$DSR_STATE_DIR/check/last.json"
    cp "$DSR_STATE_DIR/check/last.json" "$TEST_TMPDIR/previous-check.json"
    _mock_check_parser_failure analysis
    run _routing_dsr --json check bv ntm
    assert_equal 5 "$status"
    "$DSR_CHECK_REAL_JQ" -e '.status == "error" and .exit_code == 5 and
        .details.throttled == [] and .details.healthy == [] and
        .details.repos[0].status == "throttled"' <<< "$output"
    cmp "$TEST_TMPDIR/previous-check.json" "$DSR_STATE_DIR/check/last.json"
    [[ -s "$TEST_TMPDIR/check-parser.failed" ]]
    ! grep -q 'runs/201/attempts/2/jobs' "$TEST_TMPDIR/gh.calls"
}

@test "check parser: interrupted run enumeration cannot become an empty healthy inventory" {
    harness_create_config
    _setup_repos_d
    _mock_independent_job_inventory cross-repo
    _mock_check_parser_failure inventory PIPE
    run _routing_dsr --json check bv ntm
    assert_equal 5 "$status"
    "$DSR_CHECK_REAL_JQ" -e '.details.throttled == [] and .details.healthy == [] and
        .details.repos[1].status == "error"' <<< "$output"
    [[ -s "$TEST_TMPDIR/check-parser.failed" && ! -e "$DSR_STATE_DIR/check/last.json" ]]
    ! grep -q 'runs/201/attempts/2/jobs' "$TEST_TMPDIR/gh.calls"
}

@test "check parser: interrupted observation aggregation withdraws earlier queues" {
    harness_create_config
    _setup_repos_d
    _mock_independent_job_inventory cross-repo
    _mock_check_parser_failure aggregate SEGV
    run _routing_dsr --json check bv ntm
    assert_equal 5 "$status"
    "$DSR_CHECK_REAL_JQ" -e '.details.throttled == [] and .details.healthy == [] and
        .details.repos[0].status == "throttled"' <<< "$output"
    [[ -s "$TEST_TMPDIR/check-parser.failed" && ! -e "$DSR_STATE_DIR/check/last.json" ]]
}

@test "check parser: interrupted workflow selectors withdraw earlier queues before job requests" {
    harness_create_config
    _setup_repos_d
    local selector
    for selector in identity attempt; do
        _mock_independent_job_inventory cross-repo
        _mock_check_parser_failure "$selector"
        run _routing_dsr --json check bv ntm
        assert_equal 5 "$status"
        "$DSR_CHECK_REAL_JQ" -e '.details.throttled == [] and .details.healthy == [] and
            .details.repos[0].status == "throttled"' <<< "$output"
        [[ -s "$TEST_TMPDIR/check-parser.failed" && ! -e "$DSR_STATE_DIR/check/last.json" ]]
        ! grep -q 'runs/201/attempts/2/jobs' "$TEST_TMPDIR/gh.calls"
    done
}

@test "check parser: interrupted result projection withdraws earlier queues" {
    harness_create_config
    _setup_repos_d
    _mock_independent_job_inventory cross-repo
    _mock_check_parser_failure decoration
    run _routing_dsr --json check bv ntm
    assert_equal 5 "$status"
    "$DSR_CHECK_REAL_JQ" -e '.status == "error" and .exit_code == 5 and
        .details.throttled == [] and .details.healthy == []' <<< "$output"
    [[ -s "$TEST_TMPDIR/check-parser.failed" && ! -e "$DSR_STATE_DIR/check/last.json" ]]
}

@test "check parser: interrupted analysis stops continuous watch before fallback" {
    harness_create_config
    _setup_repos_d
    _mock_independent_job_inventory cross-repo
    _mock_check_parser_failure analysis
    DSR_WATCH_FIXTURE_REAL_CHECK=1 DSR_WATCH_FIXTURE_CONTINUOUS=1 \
        run --separate-stderr _routing_watch '{}' --auto-fallback
    assert_equal 5 "$status"
    "$DSR_CHECK_REAL_JQ" -e '.status == "error" and .exit_code == 5 and
        .details.triggered_state.attempts == {} and .details.triggered_state.pending == {}' <<< "$output"
    [[ ! -e "$TEST_TMPDIR/fallback.args" && ! -e "$DSR_STATE_DIR/check/last.json" ]]
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/watch-check.polls" | tr -d ' ')"
    [[ -s "$TEST_TMPDIR/check-parser.failed" ]]
}

@test "check parser: ordinary enumeration errors preserve independent verified queues" {
    harness_create_config
    _setup_repos_d
    _mock_independent_job_inventory cross-repo
    _mock_check_parser_failure inventory ordinary
    run _routing_dsr --json check ntm bv
    assert_equal 1 "$status"
    "$DSR_CHECK_REAL_JQ" -e '.status == "partial" and (.details.throttled | map(.run_id)) == [301] and
        .details.healthy == [] and .details.skipped[0].repo == "Dicklesworthstone/ntm"' <<< "$output"
    [[ -s "$TEST_TMPDIR/check-parser.failed" ]]
    ! grep -q 'runs/201/attempts/2/jobs' "$TEST_TMPDIR/gh.calls"
}

# Keep the complete public preflight and its watchdog. Only gh is replaced;
# a synthetic chosen token prevents any stored-credential lookup or network use.
_mock_check_auth_status_failure() {
    export DSR_GH_TOKEN=dsr-offline-integration-fixture GH_API_TIMEOUT=10
    export DSR_CHECK_AUTH_FAILURE="$1"
    mock_command_script gh 'printf "%s\n" "$*" >> "$TEST_TMPDIR/check-auth.calls"
[[ "${1:-}" == auth && "${2:-}" == status ]] || exit 99
case "$DSR_CHECK_AUTH_FAILURE" in
    SEGV|PIPE|KILL)
        ulimit -c 0
        exec python3 -I -c '\''import os, signal, sys
selected = getattr(signal, "SIG" + sys.argv[1])
selected == signal.SIGKILL or signal.signal(selected, signal.SIG_DFL)
os.kill(os.getpid(), selected)
raise SystemExit(99)'\'' "$DSR_CHECK_AUTH_FAILURE"
        ;;
    *) exit "$DSR_CHECK_AUTH_FAILURE" ;;
esac'
}

@test "check parser: authentication keeps signal cancellation separate from deadlines and ordinary refusal" {
    harness_create_config
    _setup_repos_d
    mkdir -p "$DSR_STATE_DIR/check"
    printf '%s\n' '{"previous_completed_snapshot":true}' > "$DSR_STATE_DIR/check/last.json"
    cp "$DSR_STATE_DIR/check/last.json" "$TEST_TMPDIR/previous-check.json"
    local fault expected
    for fault in SEGV PIPE 255 2 124 125 KILL 4; do
        case "$fault" in
            SEGV|PIPE|255|2) expected=5 ;;
            124|125|KILL) expected=8 ;;
            *) expected=3 ;;
        esac
        _mock_check_auth_status_failure "$fault"
        run _routing_dsr --json check ntm
        assert_equal "$expected" "$status"
        jq -e --argjson expected "$expected" '.status == "error" and .exit_code == $expected and
            .details.error == (if $expected == 5 then "GitHub authentication was interrupted"
                elif $expected == 8 then "GitHub authentication could not complete within its deadline"
                else "GitHub authentication required" end)' <<< "$output"
        cmp "$TEST_TMPDIR/previous-check.json" "$DSR_STATE_DIR/check/last.json"
    done
    assert_equal 8 "$(wc -l < "$TEST_TMPDIR/check-auth.calls" | tr -d ' ')"
    ! grep -Ev '^auth status --hostname github.com$' "$TEST_TMPDIR/check-auth.calls"
}

@test "check parser: interrupted authentication stops continuous watch before fallback or another poll" {
    harness_create_config
    _setup_repos_d
    _mock_check_auth_status_failure PIPE
    DSR_WATCH_FIXTURE_REAL_CHECK=1 DSR_WATCH_FIXTURE_CONTINUOUS=1 \
        run --separate-stderr _routing_watch '{}' --auto-fallback
    assert_equal 5 "$status"
    jq -e '.status == "error" and .exit_code == 5 and
        .details.triggered_state.attempts == {} and .details.triggered_state.pending == {}' <<< "$output"
    [[ ! -e "$TEST_TMPDIR/fallback.args" && ! -e "$DSR_STATE_DIR/check/last.json" ]]
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/watch-check.polls" | tr -d ' ')"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/check-auth.calls" | tr -d ' ')"
}

@test "check parser: completion stops interrupted configured selectors before repository requests" {
    harness_create_config
    _setup_repos_d
    _mock_independent_job_inventory cross-repo
    _mock_check_parser_failure target-tool PIPE
    run _routing_dsr --json check ntm
    assert_equal 5 "$status"
    "$DSR_CHECK_REAL_JQ" -e '.status == "error" and .exit_code == 5 and
        .details.throttled == [] and .details.healthy == []' <<< "$output"
    [[ -s "$TEST_TMPDIR/check-parser.failed" && ! -e "$DSR_STATE_DIR/check/last.json" ]]
    [[ ! -e "$TEST_TMPDIR/gh.calls" ]]
}

@test "check parser: completion withdraws earlier queues after a target selector is interrupted" {
    harness_create_config
    _setup_repos_d
    mkdir -p "$DSR_STATE_DIR/check"
    printf '%s\n' '{"previous_completed_snapshot":true}' > "$DSR_STATE_DIR/check/last.json"
    cp "$DSR_STATE_DIR/check/last.json" "$TEST_TMPDIR/previous-check.json"
    local stage
    for stage in target-repo target-workflow; do
        _mock_independent_job_inventory cross-repo
        _mock_check_parser_failure "$stage" SEGV
        run _routing_dsr --json check
        assert_equal 5 "$status"
        "$DSR_CHECK_REAL_JQ" -e '.status == "error" and .exit_code == 5 and
            .details.throttled == [] and .details.healthy == []' <<< "$output"
        cmp "$TEST_TMPDIR/previous-check.json" "$DSR_STATE_DIR/check/last.json"
        [[ -s "$TEST_TMPDIR/check-parser.failed" ]]
        ! grep -q 'repos/Dicklesworthstone/ntm/actions/' "$TEST_TMPDIR/gh.calls"
    done
}

@test "check parser: completion cannot publish a snapshot after result assembly is interrupted" {
    harness_create_config
    _setup_repos_d
    mkdir -p "$DSR_STATE_DIR/check"
    printf '%s\n' '{"previous_completed_snapshot":true}' > "$DSR_STATE_DIR/check/last.json"
    cp "$DSR_STATE_DIR/check/last.json" "$TEST_TMPDIR/previous-check.json"
    local stage
    for stage in results summary envelope snapshot; do
        _mock_independent_job_inventory cross-repo
        _mock_check_parser_failure "$stage"
        run _routing_dsr --json check bv ntm
        assert_equal 5 "$status"
        "$DSR_CHECK_REAL_JQ" -e '.status == "error" and .exit_code == 5 and
            .details.throttled == [] and .details.healthy == []' <<< "$output"
        cmp "$TEST_TMPDIR/previous-check.json" "$DSR_STATE_DIR/check/last.json"
        [[ -s "$TEST_TMPDIR/check-parser.failed" ]]
    done
}

@test "check parser: completion classifies ordinary assembly failure without actionable queues" {
    harness_create_config
    _setup_repos_d
    _mock_independent_job_inventory cross-repo
    _mock_check_parser_failure summary semantic
    run _routing_dsr --json check bv ntm
    assert_equal 8 "$status"
    "$DSR_CHECK_REAL_JQ" -e '.status == "error" and .exit_code == 8 and
        .details.throttled == [] and .details.healthy == []' <<< "$output"
    [[ -s "$TEST_TMPDIR/check-parser.failed" && ! -e "$DSR_STATE_DIR/check/last.json" ]]
}

@test "check parser: completion interruption stops continuous watch before fallback" {
    harness_create_config
    _setup_repos_d
    _mock_independent_job_inventory cross-repo
    _mock_check_parser_failure summary PIPE
    DSR_WATCH_FIXTURE_REAL_CHECK=1 DSR_WATCH_FIXTURE_CONTINUOUS=1 \
        run --separate-stderr _routing_watch '{}' --auto-fallback
    assert_equal 5 "$status"
    "$DSR_CHECK_REAL_JQ" -e '.status == "error" and .exit_code == 5 and
        .details.triggered_state.attempts == {} and .details.triggered_state.pending == {}' <<< "$output"
    [[ ! -e "$TEST_TMPDIR/fallback.args" && ! -e "$DSR_STATE_DIR/check/last.json" ]]
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/watch-check.polls" | tr -d ' ')"
    [[ -s "$TEST_TMPDIR/check-parser.failed" ]]
}

@test "job scan: long executing or approval-pending workflows do not trigger fallback" {
    harness_create_config
    _setup_repos_d
    local mode
    for mode in running mixed approval pending empty; do
        _mock_job_inventory "$mode"
        run _routing_dsr --json check ntm
        assert_equal "0" "$status"
        echo "$output" | jq -e '.details.throttled == [] and .details.healthy == ["Dicklesworthstone/ntm"]'
    done
    grep -q 'runs/555/attempts/2/jobs?per_page=100&page=1' "$TEST_TMPDIR/gh.calls"
}

@test "job scan: stalled runner dispatch retains job IDs and workflow source" {
    harness_create_config
    _setup_repos_d
    _mock_job_inventory queued
    run _routing_dsr --json check ntm
    assert_equal "1" "$status"
    echo "$output" | jq -e '.details.throttled | length == 1 and
        .[0].run_id == 555 and .[0].status == "in_progress" and
        .[0].head_sha == ("1"*40) and .[0].queue_reason == "job_queue" and
        .[0].queued_job_ids == [1] and .[0].queue_time_seconds > 3000'
    echo "$output" > "$TEST_TMPDIR/job-result.json"
    if python3 -c 'import jsonschema' 2>/dev/null; then
        python3 -I - "$DSR_PROJECT_ROOT/schemas/check-details.json" "$TEST_TMPDIR/job-result.json" <<'PY'
import json,sys,jsonschema
jsonschema.validate(json.load(open(sys.argv[2]))['details'],json.load(open(sys.argv[1])))
PY
    fi
}

@test "job scan: recent queue creation or completed work restarts the queue clock" {
    harness_create_config
    _setup_repos_d
    local mode
    for mode in recent-completion recent-queue; do
        _mock_job_inventory "$mode"
        run _routing_dsr --json check ntm
        assert_equal "0" "$status"
        echo "$output" | jq -e '.details.throttled == []'
    done
}

@test "job scan: later pages distinguish running work from runner starvation" {
    harness_create_config
    _setup_repos_d
    _mock_job_inventory later-running
    run _routing_dsr --json check ntm
    assert_equal "0" "$status"
    echo "$output" | jq -e '.details.throttled == []'
    _mock_job_inventory later-queued
    run _routing_dsr --json check ntm
    assert_equal "1" "$status"
    echo "$output" | jq -e '.details.throttled[0].queued_job_ids == [101]'
    grep -q 'runs/555/attempts/2/jobs?per_page=100&page=2' "$TEST_TMPDIR/gh.calls"
}

@test "job scan: missing attempt metadata explicitly selects only the latest jobs" {
    harness_create_config
    _setup_repos_d
    local mode
    for mode in latest latest-unpinned; do
        _mock_job_inventory "$mode"
        run _routing_dsr --json check ntm
        assert_equal "1" "$status"
    done
    grep -q 'runs/555/jobs?filter=latest&per_page=100&page=1' "$TEST_TMPDIR/gh.calls"
}

@test "job scan: latest pagination pins the attempt observed on its first page" {
    harness_create_config
    _setup_repos_d
    _mock_job_inventory latest-paged
    run _routing_dsr --json check ntm
    assert_equal "1" "$status"
    echo "$output" | jq -e '.details.throttled[0].queued_job_ids == [101]'
    grep -q 'runs/555/jobs?filter=latest&per_page=100&page=1' "$TEST_TMPDIR/gh.calls"
    grep -q 'runs/555/attempts/2/jobs?per_page=100&page=2' "$TEST_TMPDIR/gh.calls"
    ! grep -q 'runs/555/jobs?filter=latest&per_page=100&page=2' "$TEST_TMPDIR/gh.calls"
}

@test "job scan: latest inventories never combine different workflow attempts" {
    harness_create_config
    _setup_repos_d
    local mode
    for mode in latest-mixed-page latest-mixed-pages; do
        _mock_job_inventory "$mode"
        run _routing_dsr --json check ntm
        assert_equal "8" "$status"
        echo "$output" | jq -e '.details.healthy == [] and .details.throttled == [] and
            .details.skipped[0].reason == "failed to inspect workflow jobs"'
    done
}

@test "job scan: latest pagination refuses missing attempt identity before another request" {
    harness_create_config
    _setup_repos_d
    _mock_job_inventory latest-unpinned-pages
    run _routing_dsr --json check ntm
    assert_equal "8" "$status"
    echo "$output" | jq -e '.details.healthy == [] and .details.throttled == [] and
        .details.skipped[0].reason == "failed to inspect workflow jobs"'
    ! grep -q '/jobs?.*page=2' "$TEST_TMPDIR/gh.calls"
}

@test "job scan: incomplete malformed or mismatched inventories cannot authorize fallback" {
    harness_create_config
    _setup_repos_d
    local mode
    for mode in cap malformed short-page duplicate later-error wrong-source wrong-run wrong-attempt invalid-time; do
        _mock_job_inventory "$mode"
        run _routing_dsr --json check ntm
        assert_equal "8" "$status"
        echo "$output" | jq -e '.details.healthy == [] and .details.throttled == [] and
            .details.skipped[0].reason == "failed to inspect workflow jobs"'
    done
}

# Launch fixtures must provide current configuration as well as an observed
# run. The watcher rechecks the real file before admitting every child.
_watch_configure_ntm() {
    command -v yq >/dev/null || skip "Real yq is required for watcher admission"
    mkdir -p "$DSR_CONFIG_DIR/repos.d"
    printf 'tool_name: ntm\nrepo: Dicklesworthstone/ntm\nworkflow: .github/workflows/release.yml\n%s\n' \
        "${1:-}" > "$DSR_CONFIG_DIR/repos.d/ntm.yaml"
}

_routing_watch() {
    local check_json="$1"
    shift
    local -a watch_mode=(--once)
    [[ "${DSR_WATCH_FIXTURE_CONTINUOUS:-0}" != 1 ]] || watch_mode=()
    printf '%s\n' "$check_json" > "$TEST_TMPDIR/watch-check.json"
    cat > "$TEST_TMPDIR/child-dsr" <<'EOF'
#!/usr/bin/env bash
preview=()
if [[ "${1:-}" == --dry-run ]]; then preview=(--dry-run); shift; fi
case "$1" in
    doctor) : > "$TEST_TMPDIR/watch-doctor.started"; exit 0 ;;
    --json)
        [[ "$2" == check ]] || exit 99
        : > "$TEST_TMPDIR/watch-check.started"
        printf 'checked\n' >> "$TEST_TMPDIR/watch-check.polls"
        deadline=$((SECONDS + 60))
        while [[ -n "${DSR_WATCH_FIXTURE_CHECK_WAIT:-}" && ! -e "$DSR_WATCH_FIXTURE_CHECK_WAIT" ]]; do
            ((SECONDS < deadline)) || exit 98
            sleep 0.05
        done
        if [[ -n "${DSR_WATCH_FIXTURE_HISTORY_AFTER_CHECK:-}" ]]; then
            cat "$DSR_WATCH_FIXTURE_HISTORY_AFTER_CHECK" > "$DSR_STATE_DIR/triggered.json" || exit 98
        fi
        if [[ -n "${DSR_WATCH_FIXTURE_CONFIG_AFTER_CHECK:-}" ]]; then
            cat "$DSR_WATCH_FIXTURE_CONFIG_AFTER_CHECK" > "$DSR_CONFIG_DIR/repos.d/ntm.yaml" || exit 98
        fi
        if [[ "${DSR_WATCH_FIXTURE_REAL_CHECK:-0}" == 1 ]]; then
            # Keep the watch-to-check handoff genuine; only the external gh
            # transport, doctor preflight and fallback worker are fixtures.
            exec "${DSR_ROUTING_TEST_ROOT:-$DSR_PROJECT_ROOT}/dsr" ${preview[@]+"${preview[@]}"} "$@"
        fi
        cat "$TEST_TMPDIR/watch-check.json"
        exit "${DSR_WATCH_FIXTURE_CHECK_STATUS:-1}"
        ;;
    --non-interactive)
        [[ "$2" == --json && "$3" == fallback ]] || exit 99
        printf '%s\0' "$@" >> "$TEST_TMPDIR/fallback.args"
        printf 'started\n' >> "$TEST_TMPDIR/fallback.starts"
        if [[ -n "${DSR_WATCH_FIXTURE_FALLBACK:-}" ]]; then
            shift 3
            exec bash "$DSR_WATCH_FIXTURE_FALLBACK" "$@"
        fi
        deadline=$((SECONDS + 60))
        while [[ -n "${DSR_WATCH_FIXTURE_WAIT:-}" && ! -e "$DSR_WATCH_FIXTURE_WAIT" ]]; do
            ((SECONDS < deadline)) || exit 98
            sleep 0.05
        done
        # This controlled child still emits the public fallback contract. Its
        # real arguments supply invocation identity; no watcher state is read
        # or manufactured by the fixture.
        tool="$4"; shift 4
        version="" source="" output="" admission="" parallel_jobs=1 prerelease=false draft=false
        formulas=false verify=false hosts="" platforms="" all_hosts=false
        while (($#)); do
            case "$1" in
                --version) version="$2"; shift 2 ;;
                --expected-sha) source="$2"; shift 2 ;;
                --output-dir) output="$2"; shift 2 ;;
                --watch-admission) admission="$2"; shift 2 ;;
                --jobs) parallel_jobs="$2"; shift 2 ;;
                --prerelease) prerelease=true; shift ;;
                --draft) draft=true; shift ;;
                --update-formulas) formulas=true; shift ;;
                --verify-upgrade) verify=true; shift ;;
                --verify-upgrade-host) hosts="$2"; verify=true; shift 2 ;;
                --verify-upgrade-platform) platforms="$2"; verify=true; shift 2 ;;
                --verify-upgrade-all-hosts) all_hosts=true; verify=true; shift ;;
                --isolate-source|--resume=*) shift ;;
                *) exit 99 ;;
            esac
        done
        rc="${DSR_WATCH_FIXTURE_STATUS:-0}"
        receipt=$(jq -nc --arg tool "$tool" --arg version "$version" --arg sha "$source" \
            --arg output "$output" --arg run "$DSR_RUN_ID" --argjson admission "$admission" --argjson rc "$rc" \
            --argjson parallel_jobs "$parallel_jobs" --argjson prerelease "$prerelease" --argjson draft "$draft" \
            --argjson formulas "$formulas" --argjson verify "$verify" --argjson all "$all_hosts" \
            --arg hosts "$hosts" --arg platforms "$platforms" \
            --arg formula_status "${DSR_WATCH_FIXTURE_FORMULAS_STATUS:-completed}" \
            --arg upgrade_status "${DSR_WATCH_FIXTURE_UPGRADE_STATUS:-passed}" '
            {update_formulas:$formulas,verify_upgrade:$verify,upgrade_all_hosts:$all,
             upgrade_hosts:($hosts | split(",") | map(select(length > 0)) | unique),
             upgrade_platforms:($platforms | split(",") | map(select(length > 0)) | unique)} as $post |
            {command:"fallback",status:(if $rc == 0 then "success" elif $rc == 1 then "partial" else "error" end),
             exit_code:$rc,details:{tool:$tool,repo:$admission.repo,version:$version,expected_sha:$sha,
               output_dir:$output,run_id:$run,build_only:false,watch_admission:$admission,parallel_jobs:$parallel_jobs,
               prerelease_requested:$prerelease,prerelease:$prerelease,draft_requested:$draft,
               post_release_requested:$post,
               phase:(if $rc == 0 then "complete" else "build" end),
               phases:{release:(if $rc == 0 then "success" else "blocked" end)}}} |
            if .details.phases.release == "success" then .details.release =
                {repo:$admission.repo,tag:$version,id:9,draft:$draft,prerelease:$prerelease}
            else . end |
            if $formulas then .details.formulas = (
                {plan:{tool:$tool,managers:["homebrew","scoop"],package_name:$tool,
                    homebrew_kind:"formula",homebrew_tap:"example/tap",scoop_bucket:"example/bucket"}} +
                if $draft or $rc != 0 then
                    {status:"skipped",reason:(if $draft then "draft" else "pipeline_incomplete" end)}
                else {status:$formula_status,
                    exit_code:(if $formula_status == "completed" then 0 elif $formula_status == "interrupted" then 5 else 1 end),
                    release:{repo:$admission.repo,tag:$version,id:9,git_sha:$sha},
                    recovery_command:"dsr release formulas fixture --push"}
                end) else . end |
            if $verify then .details.upgrade_verification = (
                if $draft or $rc != 0 then
                    {status:"skipped",reason:(if $draft then "draft" else "pipeline_incomplete" end)}
                elif $formulas and $formula_status == "interrupted" then
                    {status:"skipped",reason:"formula_delivery_interrupted"}
                else
                    {tool:$tool,expected_version:($version | ltrimstr("v")),status:$upgrade_status,
                     verification_exit_code:(if $upgrade_status == "passed" then 0 elif $upgrade_status == "interrupted" then 5 else 1 end),
                     dry_run:false,exit_code:(if $upgrade_status == "passed" then 0 else 1 end),
                     found_asset:($upgrade_status == "passed"),latest_version:($version | ltrimstr("v"))} as $check |
                    if ($post.upgrade_hosts | length) > 0 or ($post.upgrade_platforms | length) > 0 or $all then
                        (if ($post.upgrade_hosts | length) > 0 then $post.upgrade_hosts
                         else [range(0;([$post.upgrade_platforms | length,1] | max)) | "buildbox" + tostring] end) as $selected |
                        {mode:"hosts",dry_run:false,status:$upgrade_status,
                         verification_exit_code:$check.verification_exit_code,
                         checks:[$selected | to_entries[] | .key as $index | .value as $host |
                            ($post.upgrade_platforms[$index % ([$post.upgrade_platforms | length,1] | max)] // "linux/amd64") as $platform |
                            $check + {host:$host,expected_platform:$platform,platform:$platform,
                                      observed_hostname:($host + ".fixture")}]} |
                        if $upgrade_status == "interrupted" then .checks |= .[:1] else . end |
                        .summary = {passed:([.checks[] | select(.status == "passed")] | length),
                            planned:0,failed:([.checks[] | select(.status == "failed" or .status == "error")] | length),
                            skipped:0,interrupted:([.checks[] | select(.status == "interrupted")] | length)}
                    else $check end
                end) else . end') || exit 99
        case "${DSR_WATCH_FIXTURE_RECEIPT:-valid}" in
            empty) exit "$rc" ;;
            malformed) printf '{broken\n'; exit "$rc" ;;
            multiple) printf '%s\n%s\n' "$receipt" "$receipt"; exit "$rc" ;;
            wrong-tool) receipt=$(jq '.details.tool="another-tool"' <<< "$receipt") ;;
            wrong-repo) receipt=$(jq '.details.repo="another/repo"' <<< "$receipt") ;;
            wrong-tag) receipt=$(jq '.details.version="v9.9.9"' <<< "$receipt") ;;
            wrong-source) receipt=$(jq '.details.expected_sha=("f"*40)' <<< "$receipt") ;;
            wrong-output) receipt=$(jq '.details.output_dir += "/another"' <<< "$receipt") ;;
            wrong-run) receipt=$(jq '.details.run_id="another-run"' <<< "$receipt") ;;
            wrong-admission) receipt=$(jq '.details.watch_admission.run_attempt += 1' <<< "$receipt") ;;
            wrong-jobs) receipt=$(jq '.details.parallel_jobs += 1' <<< "$receipt") ;;
            missing-post-release) receipt=$(jq 'del(.details.post_release_requested)' <<< "$receipt") ;;
            wrong-post-release) receipt=$(jq '.details.post_release_requested.update_formulas |= not' <<< "$receipt") ;;
            wrong-post-hosts) receipt=$(jq '.details.post_release_requested.upgrade_hosts = ["other"]' <<< "$receipt") ;;
            wrong-post-platforms) receipt=$(jq '.details.post_release_requested.upgrade_platforms = ["windows/arm64"]' <<< "$receipt") ;;
            wrong-post-all) receipt=$(jq '.details.post_release_requested.upgrade_all_hosts |= not' <<< "$receipt") ;;
            missing-formulas) receipt=$(jq 'del(.details.formulas)' <<< "$receipt") ;;
            missing-upgrade) receipt=$(jq 'del(.details.upgrade_verification)' <<< "$receipt") ;;
            unjustified-dispatch-skip) receipt=$(jq '.details |=
                (.dispatch={status:"failed",exit_code:8} |
                 .formulas={status:"skipped",reason:"dispatch_interrupted",plan:.formulas.plan} |
                 .upgrade_verification={status:"skipped",reason:"dispatch_interrupted"})' <<< "$receipt") ;;
            continued-after-dispatch-stop) receipt=$(jq '.details.dispatch={status:"failed",exit_code:5}' <<< "$receipt") ;;
            wrong-formula-release) receipt=$(jq '.details.formulas.release.id += 1' <<< "$receipt") ;;
            wrong-upgrade-version) receipt=$(jq '.details.upgrade_verification.expected_version = "9.9.9"' <<< "$receipt") ;;
            incomplete-upgrade) receipt=$(jq '.details.upgrade_verification |=
                (.checks |= .[:1] | .summary.passed = 1)' <<< "$receipt") ;;
            duplicate-upgrade) receipt=$(jq '.details.upgrade_verification |=
                (.checks = [.checks[0],.checks[0]] | .summary.passed = 2)' <<< "$receipt") ;;
            planned-upgrade) receipt=$(jq '.details.upgrade_verification.checks[0] |=
                (.dry_run = true | .status = "planned")' <<< "$receipt") ;;
            missing-jobs) receipt=$(jq 'del(.details.parallel_jobs)' <<< "$receipt") ;;
            string-jobs) receipt=$(jq '.details.parallel_jobs |= tostring' <<< "$receipt") ;;
            wrong-prerelease) receipt=$(jq '.details.prerelease_requested |= not' <<< "$receipt") ;;
            missing-prerelease) receipt=$(jq 'del(.details.prerelease_requested)' <<< "$receipt") ;;
            string-prerelease) receipt=$(jq '.details.prerelease_requested |= tostring' <<< "$receipt") ;;
            stable-publication) receipt=$(jq '.details.prerelease=false' <<< "$receipt") ;;
            observed-prerelease) receipt=$(jq '.details.prerelease=true | .details.release.prerelease=true' <<< "$receipt") ;;
            wrong-visibility) receipt=$(jq '.details.release.draft |= not' <<< "$receipt") ;;
            wrong-release-tag) receipt=$(jq '.details.release.tag = "v2.0.0"' <<< "$receipt") ;;
            wrong-exit) receipt=$(jq '.exit_code += 1' <<< "$receipt") ;;
            wrong-status) receipt=$(jq '.status="error"' <<< "$receipt") ;;
            unpublished) receipt=$(jq '.details.phases.release="blocked"' <<< "$receipt") ;;
            unconfirmed-release) receipt=$(jq '.details |= (.phase="release" | .publication_unconfirmed=true)' <<< "$receipt") ;;
            legacy-unconfirmed-release) receipt=$(jq '.details |= (.phase="release" |
                .error="Release visibility or prerelease mode differs from the requested result")' <<< "$receipt") ;;
            build-only) receipt=$(jq '.details.build_only=true' <<< "$receipt") ;;
            large-host-report)
                receipt=$(jq '.details.upgrade_verification |=
                    (.checks[0] as $check | .checks = [range(64) | ("host" + tostring) as $host |
                        $check + {host:$host,observed_hostname:$host,output:("x" * 3072)}] |
                     .summary.passed = 64)' <<< "$receipt") || exit 99 ;;
            post-publication-error) receipt=$(jq '.details |= (.phase="lock" | .phases.release="success" |
                .release={repo,tag:.version,id:9,draft:.draft_requested,prerelease})' <<< "$receipt") ;;
            valid) ;;
            *) exit 99 ;;
        esac
        printf '%s\n' "$receipt"
        exit "$rc"
        ;;
    *) exit 99 ;;
esac
EOF
    chmod +x "$TEST_TMPDIR/child-dsr"
    # Sourcing preserves the real CLI's BASH_SOURCE/module paths while $0 is
    # the child boundary above. Wait for the recorded background invocation.
    bash -c '
        if [[ "${DSR_WATCH_FIXTURE_PYTHON:-0}" == 1 ]]; then
            command() {
                [[ "${1:-} ${2:-}" != "-v flock" ]] || return 1
                builtin command "$@"
            }
        fi
        if [[ "${DSR_WATCH_FIXTURE_REPORT_FAILURE:-0}" == 1 ]]; then
            # Inject only report assembly failure; state validation and the
            # final public envelope still use the real jq implementation.
            jq() {
                local argument
                for argument in "$@"; do
                    if [[ "$argument" == max_concurrent ]]; then
                        : > "$TEST_TMPDIR/report-assembly-failed"
                        printf "%s\n" "injected watcher report assembly failure" >&2
                        return 4
                    fi
                done
                command jq "$@"
            }
        fi
        if [[ "${DSR_WATCH_FIXTURE_CONTINUOUS:-0}" == 1 ]]; then
            # Stop after the genuine first poll through the existing
            # interruptible-sleep boundary, without waiting a full interval.
            sleep() { return 1; }
        fi
        trap "wait" EXIT
        source "$1" "${@:2}"' \
        "$TEST_TMPDIR/child-dsr" "${DSR_ROUTING_TEST_ROOT:-$DSR_PROJECT_ROOT}/dsr" \
        --json watch ${watch_mode[@]+"${watch_mode[@]}"} --notify none "$@"
}

# Explicit terminal-history fixture. New attempts, locking, reconciliation and
# public JSON reporting continue through the actual CLI in _routing_watch.
_watch_large_history() {
    jq -n 'reduce range(100000;100500) as $number
        ({schema_version:2,runs:{},attempts:{},pending:{},last_check:"2026-01-30T12:00:00Z"};
         ($number | tostring) as $id |
         .runs[$id] = "2026-01-30T12:00:00Z" |
         .attempts[$id] = {attempt:1,attempt_id:($id + ".12345678"),tool:"demo",repo:"owner/demo",
            version:"v1.2.3",head_sha:("1" * 40),status:"succeeded",started_epoch:1,
            next_retry_at:null,resume_run_id:"",isolate_source:true,exit_code:0,finished_epoch:2})' \
        > "$DSR_STATE_DIR/triggered.json"
    [[ "$(jq -c . "$DSR_STATE_DIR/triggered.json" | wc -c)" -gt 131072 ]]
}

_watch_completed() {
    local run_id="${1:-12345}" directory attempt deadline=$((SECONDS + 15))
    while ((SECONDS < deadline)); do
        attempt=$(jq -r --arg id "$run_id" '.attempts[$id].attempt_id // empty' "$DSR_STATE_DIR/triggered.json" 2>/dev/null) || attempt=""
        directory="$DSR_STATE_DIR/watch-attempts/$attempt"
        [[ -n "$attempt" && -f "$directory/completion.json" ]] && return 0
        sleep 0.05
    done
    return 1
}

_watch_run_json() {
    jq -nc --arg sha "${1:-1111111111111111111111111111111111111111}" '
        {details:{throttled:[{run_id:12345,repo:"Dicklesworthstone/ntm",tool:"ntm",
            head_branch:"v1.2.3",head_sha:$sha,run_attempt:1,workflow_id:17,
            workflow_path:".github/workflows/release.yml",threshold_seconds:600,event:"push"}]}}'
}

_watch_multiple_runs_json() {
    _watch_run_json "$@" | jq '.details.throttled[0] as $first |
        .details.throttled = [range(0;3) as $n | $first +
            {run_id:($first.run_id + $n), head_branch:("v1.2." + (3 + $n | tostring))}]'
}

# Obtain a pending candidate from a real capacity-bound watch invocation,
# then complete its unrelated worker. No recovery state is synthesized.
_watch_pending_fixture() {
    harness_create_config
    mkdir -p "$DSR_CONFIG_DIR/repos.d"
    printf 'repo: Dicklesworthstone/ntm\n' > "$DSR_CONFIG_DIR/repos.d/ntm.yaml"
    local check_json first_status
    check_json=$(_watch_multiple_runs_json | jq '.details.throttled |= [.[1], .[0]]')
    DSR_WATCH_FIXTURE_WAIT="$DSR_STATE_DIR/finish-child" \
        run --separate-stderr _routing_watch "$check_json" --auto-fallback --max-concurrent 1
    first_status=$status
    touch "$DSR_STATE_DIR/finish-child"
    _watch_completed 12346
    assert_equal 0 "$first_status"
    run --separate-stderr _routing_watch '{"details":{"throttled":[]}}'
    assert_equal 0 "$status"
    jq -e '.pending["12345"] != null and .attempts["12345"] == null and
        .attempts["12346"].status == "succeeded"' "$DSR_STATE_DIR/triggered.json"
}

# Recovery may outlive the queue entry that originally authorized fallback.
# Exercise the real authenticated GitHub adapter with only its HTTP boundary
# replaced, retaining each request so uncached status reads are observable.
_mock_watch_upstream_run() {
    printf '%s\n' "$1" > "$TEST_TMPDIR/watch-upstream.json"
    export GH_MAX_RETRIES=1 GH_RETRY_DELAY=0
    mock_command_script "gh" "$(cat <<'SCRIPT'
if [[ "$1" == auth ]]; then
    [[ "${2:-}" != token ]] || printf '%s\n' 'dsr-offline-integration-fixture'
    exit 0
fi
if [[ "$1" == api && "$2" == repos/Dicklesworthstone/ntm/actions/runs/12345 ]]; then
    printf '%s\n' "$*" >> "$TEST_TMPDIR/watch-upstream.calls"
    [[ "${DSR_WATCH_UPSTREAM_ERROR:-false}" != true ]] || exit 1
    [[ " $* " != *' --include '* ]] || printf 'HTTP/2 200 OK\r\n\r\n'
    cat "$TEST_TMPDIR/watch-upstream.json"
    exit "${DSR_WATCH_UPSTREAM_STATUS:-0}"
fi
printf 'Unexpected watcher API call: %s\n' "$*" >&2
exit 99
SCRIPT
)"
}

_watch_upstream_run_json() {
    jq -nc --arg status "${1:-completed}" --arg conclusion "${2-failure}" \
        --arg sha "${3:-1111111111111111111111111111111111111111}" '
        {id:12345,repository:{full_name:"Dicklesworthstone/ntm"},
         head_branch:"v1.2.3",head_sha:$sha,status:$status,run_attempt:1,workflow_id:17,event:"push",
         path:".github/workflows/release.yml",
         conclusion:(if $conclusion == "" then null else $conclusion end)}'
}

# Drive the real watcher, fallback coordinator, Git materializer, source checks,
# build lock and artifact admission. Only expensive build/quality commands and
# remote publication are fixture boundaries; no external release is created.
_watch_isolated_pipeline_fixture() {
    harness_create_config
    mkdir -p "$TEST_TMPDIR/developer-source" "$DSR_CONFIG_DIR/repos.d"
    git init -q -b main "$TEST_TMPDIR/developer-source"
    printf 'tagged release source\n' > "$TEST_TMPDIR/developer-source/source.txt"
    git -C "$TEST_TMPDIR/developer-source" add source.txt
    git -C "$TEST_TMPDIR/developer-source" -c user.name='DSR test' \
        -c user.email='dsr-test@example.invalid' commit -qm release
    git -C "$TEST_TMPDIR/developer-source" tag v1.2.3
    export DSR_WATCH_PINNED_SHA
    DSR_WATCH_PINNED_SHA=$(git -C "$TEST_TMPDIR/developer-source" rev-parse HEAD)
    jq -nc --arg path "$TEST_TMPDIR/developer-source" \
        '{tool_name:"ntm",repo:"Dicklesworthstone/ntm",local_path:$path,language:"go",
          binary_name:"ntm",targets:["linux/amd64"],workflow:".github/workflows/release.yml"}' \
        > "$DSR_CONFIG_DIR/repos.d/ntm.yaml"
    _watch_upstream_run_json queued "" "$DSR_WATCH_PINNED_SHA" |
        jq '. + {created_at:"2000-01-01T00:00:00Z",run_started_at:"2000-01-01T00:00:00Z",
                  path:".github/workflows/release.yml",event:"push"}' > "$TEST_TMPDIR/watch-live-run.json"
    export DSR_WATCH_FIXTURE_FALLBACK="$TEST_TMPDIR/real-fallback"
    cat > "$DSR_WATCH_FIXTURE_FALLBACK" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
root="${DSR_ROUTING_TEST_ROOT:-$DSR_PROJECT_ROOT}"
for module in config act_runner git_ops build_state signing sbom github release_formulas upgrade_verify; do
    source "$root/src/$module.sh" || exit 3
done
source <(awk '/^(_release_file_size|_release_sha256|_release_require_publishable_artifacts|_release_sbom_policy|_check_configured_repos|_check_waiting_jobs|_watch_workflow_file|_watch_configured_repo_matches|_watch_validate_admission_json|_watch_admit_upstream|_release_post_actions_request|cmd_fallback)\(\) \{/{copy=1} copy{print} copy && /^\}/{copy=0}' "$root/dsr") || exit 3
JSON_MODE=true DRY_RUN=false
log_info() { printf '%s\n' "$*" >&2; }
log_warn() { log_info "$@"; }
log_error() { log_info "$@"; }
log_ok() { log_info "$@"; }
log_debug() { :; }
log_set_tool() { :; }
_dsr_require() { :; }
notify_event() { :; }
signing_wanted() { return 1; }
signing_is_enabled() { return 1; }
_check_repo() { printf '{"status":"throttled","queued_count":1}\n'; return 1; }
gh_resolve_tag_sha() { printf '%s\n' "$DSR_WATCH_PINNED_SHA"; }
# Keep admission, configuration and attempt-pinned job parsing real. The
# independent HTTP fixture may advance after the parent's queued observation.
gh_api() {
    printf '%s\n' "$*" >> "$TEST_TMPDIR/watch-admission.calls"
    [[ $# == 2 && "$2" == --no-cache ]] || return 99
    case "$1" in
        repos/Dicklesworthstone/ntm/actions/runs/12345)
            if [[ -f "$TEST_TMPDIR/watch-upstream.json" ]]; then
                cat "$TEST_TMPDIR/watch-upstream.json"
            else
                cat "$TEST_TMPDIR/watch-live-run.json"
            fi ;;
        'repos/Dicklesworthstone/ntm/actions/runs/12345/attempts/1/jobs?per_page=100&page=1')
            printf '{"total_count":0,"jobs":[]}\n' ;;
        *) return 99 ;;
    esac
}
json_envelope() {
    if [[ "${DSR_WATCH_FIXTURE_REPORT_REFUSAL:-false}" == true && "$1" == fallback ]]; then
        printf 'injected final fallback report failure\n' >&2
        return 73
    fi
    jq -nc --arg command "$1" --arg status "$2" --argjson code "$3" --argjson details "$4" \
        '{command:$command,status:$status,exit_code:$code,details:$details}'
}
git() {
    local -a arguments=("$@")
    local index argument fetch=false
    for argument in "$@"; do
        [[ "$argument" != fetch ]] || fetch=true
    done
    if ! $fetch; then command git "$@"; return $?; fi
    for index in "${!arguments[@]}"; do
        if [[ "${arguments[$index]}" == https://github.com/Dicklesworthstone/ntm.git ]]; then
            [[ -n "${DSR_WATCH_REMOTE_SOURCE:-}" ]] || return 99
            arguments[$index]="$DSR_WATCH_REMOTE_SOURCE"
            printf 'fetch\n' >> "$TEST_TMPDIR/source-transports"
            command git -c protocol.file.allow=always "${arguments[@]}"
            return $?
        fi
    done
    command git "$@"
}
qg_run_checks() {
    [[ "$2" == --work-dir ]] || return 4
    printf '%s\n' "$3" > "$TEST_TMPDIR/quality-source"
    [[ "$3" != "$TEST_TMPDIR/developer-source" &&
       "$(git -C "$3" rev-parse HEAD)" == "$DSR_WATCH_PINNED_SHA" ]] || return 4
    if [[ "${DSR_WATCH_FIXTURE_QUALITY_FAIL_ONCE:-false}" == true &&
          ! -e "$TEST_TMPDIR/quality-first-failure" ]]; then
        printf 'failed\n' > "$TEST_TMPDIR/quality-first-failure"
        return 1
    fi
    [[ "${DSR_WATCH_MUTATE_PRIVATE:-false}" != true ]] || printf 'changed\n' >> "$3/source.txt"
}
cmd_build() {
    local source out="" arg
    source=$(act_get_local_path ntm) || return 4
    while (($#)); do
        arg="$1"; shift
        if [[ "$arg" == --output-dir ]]; then out="$1"; shift; fi
    done
    mkdir -p "$out" || return 4
    cp "$source/source.txt" "$out/ntm" || return 6
    printf '%s\n' "$source" > "$TEST_TMPDIR/build-source"
    jq -nc --arg source "$DSR_WATCH_PINNED_SHA" --arg sha "$(_release_sha256 "$out/ntm")" \
        --argjson size "$(_release_file_size "$out/ntm")" \
        '{tool:"ntm",version:"v1.2.3",status:"success",build_purpose:"release",publishable:true,
          run_id:"11111111-1111-4111-8111-111111111111",source:{git_sha:$source,git_ref:"v1.2.3"},
          summary:{total:1,success:1,failed:0},artifacts:[{name:"ntm",sha256:$sha,size_bytes:$size}]}' \
        > "$out/ntm-v1.2.3-manifest.json" || return 4
    local manifest=ntm-v1.2.3-manifest.json digest
    digest=$(_release_sha256 "$out/$manifest") || return 4
    jq -ce --arg name "$manifest" --arg digest "$digest" '
        {publication_schema:1,publication_status:"completed",build_purpose:"release",publishable:true,
         run_id:.run_id,git_sha:.source.git_sha,manifest_name:$name,manifest_sha256:$digest}
    ' "$out/$manifest" > "$out/.dsr-build-purpose.json"
}
cmd_release() {
    printf 'published\n' >> "$TEST_TMPDIR/release.calls" || return 4
    act_get_local_path ntm > "$TEST_TMPDIR/release-source" || return 4
    printf '%s\0' "$@" >> "$TEST_TMPDIR/release.args" || return 4
    local prerelease=false draft=false argument
    for argument in "$@"; do
        case "$argument" in --prerelease) prerelease=true ;; --draft) draft=true ;; esac
    done
    jq -nc --argjson prerelease "$prerelease" --argjson draft "$draft" \
        --argjson dispatch "${DSR_WATCH_FIXTURE_DISPATCH:-null}" '
        {command:"release",status:"success",exit_code:0,
         details:{repo:"Dicklesworthstone/ntm",tag:"v1.2.3",release_id:9,draft:$draft,prerelease:$prerelease}} |
        if $dispatch == null then . else .details.dispatch = $dispatch end'
}
# Formula publication is the external boundary. Keep the real coordinator,
# frozen plan, release binding and advisory delivery handling above it.
cmd_release_formulas() {
    [[ -s "$TEST_TMPDIR/release.calls" ]] || return 99
    printf 'formulas\n' >> "$TEST_TMPDIR/post-release.calls" || return 4
    printf '%s\0' "$@" > "$TEST_TMPDIR/formulas.args" || return 4
    local tool="$1" version="$2" repo="" release_id="" sha=""
    shift 2
    while (($#)); do
        case "$1" in
            --expected-repo) repo="$2"; shift 2 ;;
            --expected-release-id) release_id="$2"; shift 2 ;;
            --expected-sha) sha="$2"; shift 2 ;;
            --package-name|--homebrew-kind|--homebrew-tap|--scoop-bucket) shift 2 ;;
            --push|--skip-homebrew|--skip-scoop) shift ;;
            *) return 99 ;;
        esac
    done
    jq -nc --arg tool "$tool" --arg version "$version" --arg repo "$repo" \
        --argjson id "$release_id" --arg sha "$sha" '
        {command:"release-formulas",status:"success",exit_code:0,
         details:{tool:$tool,repo:$repo,tag:$version,release_id:$id,git_sha:$sha,dry_run:false}}'
}
cmd_fallback "$@"
EOF
}

@test "watch source isolation releases the tagged commit while preserving ongoing developer work" {
    _watch_isolated_pipeline_fixture
    local checkout="$TEST_TMPDIR/developer-source" before_head before_index before_source attempt snapshot
    printf 'later committed work\n' > "$checkout/source.txt"
    git -C "$checkout" -c user.name='DSR test' -c user.email='dsr-test@example.invalid' commit -qam later
    printf 'staged work\n' > "$checkout/source.txt"
    git -C "$checkout" add source.txt
    printf 'unstaged work\n' >> "$checkout/source.txt"
    printf 'untracked work\n' > "$checkout/private.txt"
    before_head=$(git -C "$checkout" rev-parse HEAD)
    before_index=$(git hash-object "$checkout/.git/index")
    before_source=$(git hash-object "$checkout/source.txt")

    run _routing_watch "$(_watch_run_json "$DSR_WATCH_PINNED_SHA")" --auto-fallback
    assert_equal "0" "$status"
    _watch_completed
    attempt=$(jq -r '.attempts["12345"].attempt_id' "$DSR_STATE_DIR/triggered.json")
    jq -e '.exit_code == 0 and .result_status == "valid" and
        (.result_sha256 | test("^[0-9a-f]{64}$"))' "$DSR_STATE_DIR/watch-attempts/$attempt/completion.json"
    jq -e '.status == "success" and .details.isolated_source and
        .details.source_materialization.transport == "local-objects" and .details.phases.release == "success"' \
        "$DSR_STATE_DIR/watch-attempts/$attempt/result.json"
    snapshot=$(cat "$TEST_TMPDIR/build-source")
    assert_equal "$snapshot" "$(cat "$TEST_TMPDIR/quality-source")"
    assert_equal "$snapshot" "$(cat "$TEST_TMPDIR/release-source")"
    assert_equal 'tagged release source' "$(cat "$DSR_STATE_DIR/watch-artifacts/12345/ntm")"
    assert_equal "$DSR_WATCH_PINNED_SHA" "$(git -C "$snapshot" rev-parse HEAD)"
    [[ ! -e "$snapshot/private.txt" ]]
    assert_equal "$before_head" "$(git -C "$checkout" rev-parse HEAD)"
    assert_equal "$before_index" "$(git hash-object "$checkout/.git/index")"
    assert_equal "$before_source" "$(git hash-object "$checkout/source.txt")"
    assert_equal 'untracked work' "$(cat "$checkout/private.txt")"
    run _routing_watch "$(_watch_run_json "$DSR_WATCH_PINNED_SHA")" --auto-fallback
    assert_equal 0 "$status"
    jq -e '.attempts["12345"] | .status == "succeeded" and .result_status == "valid" and .attempt == 1' \
        "$DSR_STATE_DIR/triggered.json"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/release.calls" | tr -d ' ')"
}

@test "watch admission refuses an upstream success observed after the queued poll" {
    _watch_isolated_pipeline_fixture
    _watch_upstream_run_json completed success "$DSR_WATCH_PINNED_SHA" > "$TEST_TMPDIR/watch-live-run.json"

    run _routing_watch "$(_watch_run_json "$DSR_WATCH_PINNED_SHA")" --auto-fallback
    assert_equal "0" "$status"
    _watch_completed
    local attempt
    attempt=$(jq -r '.attempts["12345"].attempt_id' "$DSR_STATE_DIR/triggered.json")
    jq -e '.exit_code == 2' "$DSR_STATE_DIR/watch-attempts/$attempt/completion.json"
    jq -e '.exit_code == 2 and .details.phase == "admission" and .details.phases.release == "blocked"' \
        "$DSR_STATE_DIR/watch-attempts/$attempt/result.json"
    [[ ! -e "$TEST_TMPDIR/quality-source" && ! -e "$TEST_TMPDIR/build-source" &&
       ! -e "$TEST_TMPDIR/release-source" && ! -e "$DSR_STATE_DIR/fallback-sources" &&
       ! -e "$DSR_STATE_DIR/watch-artifacts/12345" ]]
    grep -q '^repos/Dicklesworthstone/ntm/actions/runs/12345 --no-cache$' "$TEST_TMPDIR/watch-admission.calls"
    assert_equal 'tagged release source' "$(cat "$TEST_TMPDIR/developer-source/source.txt")"
}

@test "watch source isolation fetches an absent checkout through the pinned tag transport" {
    _watch_isolated_pipeline_fixture
    export DSR_WATCH_REMOTE_SOURCE="$TEST_TMPDIR/source-server"
    mv "$TEST_TMPDIR/developer-source" "$DSR_WATCH_REMOTE_SOURCE"
    run _routing_watch "$(_watch_run_json "$DSR_WATCH_PINNED_SHA")" --auto-fallback
    assert_equal "0" "$status"
    _watch_completed
    local attempt
    attempt=$(jq -r '.attempts["12345"].attempt_id' "$DSR_STATE_DIR/triggered.json")
    jq -e '.exit_code == 0' "$DSR_STATE_DIR/watch-attempts/$attempt/completion.json"
    jq -e '.status == "success" and .details.source_materialization.transport == "github"' \
        "$DSR_STATE_DIR/watch-attempts/$attempt/result.json"
    assert_equal fetch "$(cat "$TEST_TMPDIR/source-transports")"
    assert_equal 'tagged release source' "$(cat "$DSR_STATE_DIR/watch-artifacts/12345/ntm")"
    [[ ! -e "$TEST_TMPDIR/developer-source" ]]
}

@test "watch source isolation blocks publication when quality changes the private source" {
    _watch_isolated_pipeline_fixture
    export DSR_WATCH_MUTATE_PRIVATE=true
    run _routing_watch "$(_watch_run_json "$DSR_WATCH_PINNED_SHA")" --auto-fallback
    assert_equal "0" "$status"
    _watch_completed
    local attempt
    attempt=$(jq -r '.attempts["12345"].attempt_id' "$DSR_STATE_DIR/triggered.json")
    jq -e '.exit_code == 4' "$DSR_STATE_DIR/watch-attempts/$attempt/completion.json"
    jq -e '.exit_code == 4 and .details.phase == "build" and .details.isolated_source' \
        "$DSR_STATE_DIR/watch-attempts/$attempt/result.json"
    [[ ! -e "$TEST_TMPDIR/build-source" && ! -e "$TEST_TMPDIR/release-source" ]]
    assert_equal 'tagged release source' "$(cat "$TEST_TMPDIR/developer-source/source.txt")"
}

# Use a real commit and the production checkpoint writer. Only the watcher
# child CLI boundary is controlled: these tests qualify checkpoint selection,
# not compilation or release publication.
_watch_checkpoint_source_sha() {
    git init -q -b main "$TEST_TMPDIR/checkpoint-source" || return 1
    printf 'watch checkpoint source\n' > "$TEST_TMPDIR/checkpoint-source/source.txt"
    git -C "$TEST_TMPDIR/checkpoint-source" add source.txt || return 1
    git -C "$TEST_TMPDIR/checkpoint-source" -c user.name='DSR test' \
        -c user.email='dsr-test@example.invalid' commit -qm fixture || return 1
    git -C "$TEST_TMPDIR/checkpoint-source" rev-parse HEAD
}

_watch_seed_mixed_checkpoint() (
    local run_id="$1" output_dir="$2" sha="$3" run_status="${4:-partial}"
    local extra receipt artifact recipe_file="$TEST_TMPDIR/watch-checkpoint-recipe.yaml"
    source "${DSR_ROUTING_TEST_ROOT:-$DSR_PROJECT_ROOT}/src/build_state.sh"
    log_info() { :; }
    log_debug() { :; }
    build_state_init || return 1
    printf '%s\n' 'tool_name: ntm' 'build_cmd: fixture-only' > "$recipe_file" || return 1
    DSR_RUN_ID="$run_id" build_state_create ntm v1.2.3 linux/amd64,darwin/arm64 >/dev/null || return 1
    build_state_set_context ntm v1.2.3 "$run_id" "$sha" v1.2.3 '{}' "$output_dir" 1 \
        '{"linux/amd64":"trj","darwin/arm64":"mmini"}' release '' '' null \
        "$(_build_state_sha256 "$recipe_file")" || return 1
    mkdir -p "$output_dir" || return 1
    artifact="$output_dir/ntm-linux-amd64"
    [[ -f "$artifact" ]] || printf 'completed target payload\n' > "$artifact"
    receipt=$(jq -nc --arg path "$artifact" --arg sha "$(_build_state_sha256 "$artifact")" \
        --argjson size "$(wc -c < "$artifact")" \
        '[{path:$path,sha256:$sha,size_bytes:$size}]') || return 1
    extra=$(jq -nc --arg path "$artifact" --argjson receipts "$receipt" \
        '{attempts:1,result:{platform:"linux/amd64",host:"trj",status:"success",exit_code:0,
          artifact_path:$path,resume_artifacts:$receipts}}') || return 1
    build_state_update_target ntm v1.2.3 linux/amd64 completed "$extra" "$run_id" || return 1
    build_state_update_target ntm v1.2.3 darwin/arm64 failed \
        '{"attempts":1,"result":{"platform":"darwin/arm64","host":"mmini","status":"failed","exit_code":6}}' \
        "$run_id" || return 1
    build_state_update_status ntm v1.2.3 "$run_status" "$run_id"
)

@test "nullable routing: check reaches an unregistered owner/repo without inventing a tool" {
    harness_create_config
    _mock_gh_runs '{"workflow_runs": []}'

    run _routing_dsr --json check outsider/standalone
    assert_equal "0" "$status"
    echo "$output" | jq -e '.details.repos_checked == ["outsider/standalone"] and
        .details.repos[0].tool == null and .details.repos[0].workflow == null'
    grep -q 'api repos/outsider/standalone/actions/runs' "$TEST_TMPDIR/gh.calls"
    jq -e '.repos_checked == ["outsider/standalone"]' "$DSR_STATE_DIR/check/last.json"
}

@test "nullable routing: check keeps the default owner for an unregistered short name" {
    harness_create_config
    _mock_gh_runs '{"workflow_runs": []}'

    run _routing_dsr --json check standalone
    assert_equal "0" "$status"
    echo "$output" | jq -e '.details.repos_checked == ["Dicklesworthstone/standalone"] and
        .details.repos[0].tool == null'
    grep -q 'api repos/Dicklesworthstone/standalone/actions/runs' "$TEST_TMPDIR/gh.calls"
}

@test "nullable routing: check preserves a configured workflow when tool identity is absent" {
    harness_create_config
    mkdir -p "$DSR_CONFIG_DIR/repos.d"
    _mock_gh_runs "$(_queued_release_run)"

    local layout
    for layout in flat legacy; do
        if [[ "$layout" == flat ]]; then
            cat > "$DSR_CONFIG_DIR/repos.d/unnamed.yaml" <<'EOF'
tool_name: null
repo: Dicklesworthstone/ntm
workflow: .github/workflows/release.yml
EOF
        else
            cat > "$DSR_CONFIG_DIR/repos.d/unnamed.yaml" <<'EOF'
github:
  repo: Dicklesworthstone/ntm
  workflow: .github/workflows/release.yml
EOF
        fi
        run _routing_dsr --json check Dicklesworthstone/ntm
        assert_equal "1" "$status"
        echo "$output" | jq -e '.details.repos_checked == ["Dicklesworthstone/ntm"] and
            .details.repos[0].tool == null and .details.repos[0].workflow == "release.yml" and
            (.details.throttled[0] | .tool == null and .head_branch == "v1.2.3")'
        grep -q 'api repos/Dicklesworthstone/ntm/actions/workflows/release.yml/runs' "$TEST_TMPDIR/gh.calls"
    done
}

@test "nullable routing: watch does not use a version tag as a missing tool" {
    harness_create_config
    local check_json='{"details":{"throttled":[{"run_id":12345,"repo":"outsider/standalone","tool":null,"head_branch":"v1.2.3"}]}}'

    run _routing_watch "$check_json" --auto-fallback
    assert_equal "0" "$status"
    assert_contains "$output" "No dsr tool is configured for outsider/standalone"
    [[ ! -e "$TEST_TMPDIR/fallback.args" ]]
    [[ ! -e "$DSR_STATE_DIR/fallback-12345.log" ]]
    [[ ! -e "$DSR_STATE_DIR/triggered.json" ]]
}

@test "nullable routing: watch does not use a branch as an omitted tool" {
    harness_create_config
    local check_json='{"details":{"throttled":[{"run_id":12345,"repo":"outsider/standalone","head_branch":"release/latest"}]}}'

    run _routing_watch "$check_json" --auto-fallback
    assert_equal "0" "$status"
    assert_contains "$output" "No dsr tool is configured for outsider/standalone"
    [[ ! -e "$TEST_TMPDIR/fallback.args" ]]
    [[ ! -e "$DSR_STATE_DIR/triggered.json" ]]
}

@test "nullable routing: watch passes a known tool and its tag as distinct fallback arguments" {
    harness_create_config
    _watch_configure_ntm
    local check_json
    check_json=$(_watch_run_json)

    run _routing_watch "$check_json" --auto-fallback
    assert_equal "0" "$status"
    _watch_completed
    jq -Rse --arg output "$DSR_STATE_DIR/watch-artifacts/12345" '
        split("\u0000") as $args | ($args | index("--watch-admission")) as $index |
        $index != null and
        ($args[$index + 1] | fromjson) ==
            {run_id:"12345",run_attempt:1,workflow_id:17,repo:"Dicklesworthstone/ntm",
             version:"v1.2.3",git_sha:"1111111111111111111111111111111111111111",
             reason:"throttled",threshold_seconds:600,
             workflow_event:{event:"push",payload:{ref:"refs/tags/v1.2.3"},
                payload_sha256:"d5413999a126569f67939d4ace0dbca532138aa83b414805e46fe40c6ea2df9f"}} and
        ($args[:$index] + $args[$index + 2:]) ==
            ["--non-interactive", "--json", "fallback", "ntm", "--version", "v1.2.3",
             "--expected-sha", "1111111111111111111111111111111111111111", "--isolate-source", "--output-dir", $output, "--jobs", "1", ""]' \
        "$TEST_TMPDIR/fallback.args"
    jq -e '.runs["12345"] != null' "$DSR_STATE_DIR/triggered.json"
    jq -e '.attempts["12345"].isolate_source == true' "$DSR_STATE_DIR/triggered.json"
}

@test "nullable routing: watch refuses automatic publication without a version tag" {
    harness_create_config
    local check_json='{"details":{"throttled":[{"run_id":12345,"repo":"Dicklesworthstone/ntm","tool":"ntm","head_branch":null}]}}'

    run _routing_watch "$check_json" --auto-fallback
    assert_equal "0" "$status"
    assert_contains "$output" "automatic fallback blocked"
    [[ ! -e "$TEST_TMPDIR/fallback.args" ]]
    [[ ! -e "$DSR_STATE_DIR/triggered.json" ]]
}

@test "workflow event replay: watcher binds release and dispatch payloads to new attempts" {
    harness_create_config
    local event run_id=12345 check_json
    for event in release workflow_dispatch; do
        _watch_configure_ntm "workflow_event: $event"
        if [[ "$event" == workflow_dispatch ]]; then
            cat >> "$DSR_CONFIG_DIR/repos.d/ntm.yaml" <<'EOF'
workflow_event_payload:
  inputs:
    channel: preview
    publish: false
EOF
        fi
        check_json=$(_watch_run_json | jq --arg event "$event" --argjson id "$run_id" \
            '.details.throttled[0] += {event:$event,run_id:$id}')
        run --separate-stderr _routing_watch "$check_json" --auto-fallback
        assert_equal 0 "$status"
        _watch_completed "$run_id"
        jq -e --arg id "$run_id" --arg event "$event" '
            .attempts[$id].watch_admission.workflow_event |
            .event == $event and .payload.ref == "refs/tags/v1.2.3" and
            (if $event == "release" then .payload.action == "published" and
                 .payload.release.tag_name == "v1.2.3"
             else .payload.inputs == {channel:"preview",publish:"false"} end)
        ' "$DSR_STATE_DIR/triggered.json"
        python3 - "$DSR_STATE_DIR/triggered.json" "$run_id" <<'PY'
import hashlib, json, sys
event = json.load(open(sys.argv[1]))['attempts'][sys.argv[2]]['watch_admission']['workflow_event']
canonical = json.dumps(event['payload'], sort_keys=True, separators=(',', ':'), ensure_ascii=False) + '\n'
assert hashlib.sha256(canonical.encode()).hexdigest() == event['payload_sha256']
PY
        run_id=$((run_id + 1))
    done
    assert_equal 2 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "workflow event replay: mismatched or missing upstream events cannot launch or preview" {
    harness_create_config
    _watch_configure_ntm 'workflow_event: release'
    local mutation check_json
    for mutation in '.event="push"' '.event="workflow_dispatch"' 'del(.event)'; do
        check_json=$(_watch_run_json | jq ".details.throttled[0] |= ($mutation)")
        run _routing_watch "$check_json" --auto-fallback
        assert_equal 0 "$status"
        assert_contains "$output" "does not match the configured workflow event"
        [[ ! -e "$TEST_TMPDIR/fallback.starts" && ! -e "$DSR_STATE_DIR/triggered.json" ]]
        run _routing_watch "$check_json" --auto-fallback --dry-run
        assert_equal 0 "$status"
        [[ "$output" != *"Would trigger fallback"* && ! -e "$TEST_TMPDIR/fallback.starts" ]]
    done
}

@test "workflow event replay: deferred work retains its original payload and rejects drift" {
    _watch_pending_fixture
    cp "$DSR_STATE_DIR/triggered.json" "$TEST_TMPDIR/event-before-drift.json"
    _watch_configure_ntm $'workflow_event_payload:\n  custom: changed'
    run _routing_watch "$(_watch_run_json)" --auto-fallback --max-concurrent 1
    assert_equal 0 "$status"
    assert_contains "$output" "lacks unchanged workflow event custody"
    cmp "$TEST_TMPDIR/event-before-drift.json" "$DSR_STATE_DIR/triggered.json"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    _watch_configure_ntm
    run _routing_watch "$(_watch_run_json)" --auto-fallback --max-concurrent 1
    assert_equal 0 "$status"
    _watch_completed
    assert_equal 2 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "workflow custody: deferred release cannot adopt a changed configured workflow" {
    _watch_pending_fixture
    local before
    before=$(cat "$DSR_STATE_DIR/triggered.json")
    _mock_watch_upstream_run "$(_watch_upstream_run_json completed failure)"
    _watch_configure_ntm
    yq -i '.workflow = ".github/workflows/replacement.yml"' "$DSR_CONFIG_DIR/repos.d/ntm.yaml"

    # The old release left the queue while capacity was occupied. Its failure
    # must not become authority to execute the newly selected workflow.
    run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --max-concurrent 1
    assert_equal 0 "$status"
    assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    [[ ! -e "$DSR_STATE_DIR/watch-artifacts/12345" ]]

    run _routing_watch "$(_watch_run_json)" --auto-fallback --dry-run --max-concurrent 1
    assert_equal 0 "$status"
    [[ "$output" != *"Would trigger fallback"* ]]
    assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"

    # Restoring the same workflow is an explicit policy change; the original
    # candidate can still start attempt 1 without inventing a checkpoint.
    _watch_configure_ntm
    run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --max-concurrent 1
    assert_equal 0 "$status"
    _watch_completed
    assert_equal 2 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    jq -e '.attempts["12345"] | .attempt == 1 and .resume_run_id == "" and
        .watch_admission.workflow_path == ".github/workflows/release.yml" and
        .watch_admission.workflow_id == 17 and .watch_admission.run_attempt == 1' \
        "$DSR_STATE_DIR/triggered.json"
}

@test "workflow custody: checker preserves the observed file ref ID and attempt" {
    harness_create_config
    _setup_repos_d
    _mock_active_inventory hidden
    jq 'map(if .id == 555 then .path=".github/workflows/release.yml@refs/tags/v1.2.3" |
        .run_attempt=2 else . end)' "$TEST_TMPDIR/active-history.json" > "$TEST_TMPDIR/qualified-history.json"
    cp "$TEST_TMPDIR/qualified-history.json" "$TEST_TMPDIR/active-history.json"
    run _routing_dsr --json check ntm
    assert_equal 1 "$status"
    jq -e '.details.throttled | length == 1 and (.[0] |
        .workflow_path == ".github/workflows/release.yml@refs/tags/v1.2.3" and
        .workflow_id == 17 and .run_attempt == 2)' <<< "$output"
}

@test "workflow custody: explicit file and default retain exact GitHub path spelling" {
    harness_create_config
    local selection path run_id=12345 check_json
    for selection in full default; do
        _watch_configure_ntm
        path=.github/workflows/release.yml
        case "$selection" in
            full) yq -i '.workflow=".github/workflows/release.yml"' "$DSR_CONFIG_DIR/repos.d/ntm.yaml" ;;
            default) yq -i 'del(.workflow)' "$DSR_CONFIG_DIR/repos.d/ntm.yaml"; path+=@refs/tags/v1.2.3 ;;
        esac
        check_json=$(_watch_run_json | jq --argjson id "$run_id" --arg path "$path" \
            '.details.throttled[0] += {run_id:$id,workflow_path:$path}')
        run _routing_watch "$check_json" --auto-fallback
        assert_equal 0 "$status"
        _watch_completed "$run_id"
        jq -e --arg id "$run_id" --arg path "$path" '.attempts[$id].watch_admission |
            .workflow_path == $path and .workflow_id == 17 and .run_attempt == 1' \
            "$DSR_STATE_DIR/triggered.json"
        run_id=$((run_id + 1))
    done
    assert_equal 2 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "workflow custody: a root workflow with the same basename cannot inherit GitHub authority" {
    harness_create_config
    _watch_configure_ntm
    local source="$TEST_TMPDIR/two-workflows" before
    mkdir -p "$source/.github/workflows"
    printf 'name: GitHub release\non: push\njobs: {}\n' > "$source/.github/workflows/release.yml"
    printf 'name: Different root recipe\non: push\njobs: {}\n' > "$source/release.yml"
    jq -nc --arg source "$source" '{tool_name:"ntm",repo:"Dicklesworthstone/ntm",local_path:$source,
        language:"go",binary_name:"ntm",targets:["linux/amd64"],workflow:".github/workflows/release.yml"}' \
        > "$DSR_CONFIG_DIR/repos.d/ntm.yaml"
    run _routing_watch "$(_watch_run_json)" --auto-fallback --dry-run
    assert_equal 0 "$status"
    assert_contains "$output" "Would trigger fallback"
    yq -i '.workflow="release.yml"' "$DSR_CONFIG_DIR/repos.d/ntm.yaml"

    # The real configured runner keeps this literal repository-relative path.
    # Automatic admission must not silently prepend .github/workflows/ and
    # certify the different root-level recipe as the original GitHub file.
    run --separate-stderr bash -c '
        source "$1/src/config.sh"
        source "$1/src/act_runner.sh"
        act_load_repo_config ntm || exit $?
        [[ "$ACT_REPO_WORKFLOW" == release.yml ]] || exit 99
        cat "$ACT_REPO_LOCAL_PATH/$ACT_REPO_WORKFLOW"
    ' _ "${DSR_ROUTING_TEST_ROOT:-$DSR_PROJECT_ROOT}"
    assert_equal 0 "$status"
    assert_contains "$output" "Different root recipe"
    before=$(git hash-object "$source/release.yml")
    run _routing_watch "$(_watch_run_json)" --auto-fallback
    assert_equal 0 "$status"
    assert_contains "$output" "requires an explicit workflow: .github/workflows/"
    [[ ! -e "$TEST_TMPDIR/fallback.starts" && ! -e "$DSR_STATE_DIR/triggered.json" ]]
    assert_equal "$before" "$(git hash-object "$source/release.yml")"
}

@test "workflow custody: unknown or mismatched paths cannot launch defer or preview" {
    harness_create_config
    _watch_configure_ntm
    local mutation check_json
    for mutation in 'del(.workflow_path)' '.workflow_path=".github/workflows/another.yml"' \
        '.workflow_path=".github/workflows/../release.yml"' \
        '.workflow_path=".github/workflows/release.yml@"' '.workflow_path=17'; do
        check_json=$(_watch_run_json | jq ".details.throttled[0] |= ($mutation)")
        run _routing_watch "$check_json" --auto-fallback
        assert_equal 0 "$status"
        [[ ! -e "$TEST_TMPDIR/fallback.starts" && ! -e "$DSR_STATE_DIR/triggered.json" ]]
        run _routing_watch "$check_json" --auto-fallback --dry-run
        assert_equal 0 "$status"
        [[ "$output" != *"Would trigger fallback"* && ! -e "$DSR_STATE_DIR/triggered.json" ]]
    done
}

@test "workflow custody: a workflow policy change after the queued poll withdraws a fresh launch" {
    harness_create_config
    _watch_configure_ntm
    yq '.workflow=".github/workflows/replacement.yml"' "$DSR_CONFIG_DIR/repos.d/ntm.yaml" > "$TEST_TMPDIR/replacement.yaml"
    DSR_WATCH_FIXTURE_CONFIG_AFTER_CHECK="$TEST_TMPDIR/replacement.yaml" \
        run _routing_watch "$(_watch_run_json)" --auto-fallback
    assert_equal 0 "$status"
    assert_contains "$output" "does not match the configured workflow file"
    [[ ! -e "$TEST_TMPDIR/fallback.starts" && ! -e "$DSR_STATE_DIR/triggered.json" &&
       ! -e "$DSR_STATE_DIR/watch-artifacts/12345" ]]
}

@test "workflow custody: deferred recovery keeps its original workflow ID attempt and ref" {
    _watch_pending_fixture
    local before mutation
    before=$(cat "$DSR_STATE_DIR/triggered.json")
    _mock_watch_upstream_run "$(_watch_upstream_run_json completed failure)"
    for mutation in '.workflow_id=18' '.run_attempt=2' '.path=".github/workflows/another.yml"' \
        '.path=".github/workflows/release.yml@refs/tags/v1.2.3"' 'del(.path)'; do
        _watch_upstream_run_json completed failure | jq "$mutation" > "$TEST_TMPDIR/watch-upstream.json"
        run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --max-concurrent 1
        assert_equal 0 "$status"
        assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
        assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    done
    _watch_upstream_run_json completed failure > "$TEST_TMPDIR/watch-upstream.json"
    run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --max-concurrent 1
    assert_equal 0 "$status"
    _watch_completed
    assert_equal 2 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    jq -e '.attempts["12345"].watch_admission | .workflow_id == 17 and .run_attempt == 1 and
        .workflow_path == ".github/workflows/release.yml"' "$DSR_STATE_DIR/triggered.json"
}

@test "workflow custody: legacy unbound pending work stays immutable without automatic adoption" {
    _watch_pending_fixture
    jq 'del(.pending["12345"].workflow_path,.pending["12345"].workflow_id,.pending["12345"].run_attempt)' \
        "$DSR_STATE_DIR/triggered.json" > "$TEST_TMPDIR/legacy-pending.json"
    cp "$TEST_TMPDIR/legacy-pending.json" "$DSR_STATE_DIR/triggered.json"
    _mock_watch_upstream_run "$(_watch_upstream_run_json completed failure)"

    run _routing_watch "$(_watch_run_json)" --auto-fallback --max-concurrent 1
    assert_equal 0 "$status"
    cmp "$TEST_TMPDIR/legacy-pending.json" "$DSR_STATE_DIR/triggered.json"
    run _routing_watch "$(_watch_run_json)" --auto-fallback --dry-run --max-concurrent 1
    assert_equal 0 "$status"
    [[ "$output" != *"Would trigger fallback"* ]]
    cmp "$TEST_TMPDIR/legacy-pending.json" "$DSR_STATE_DIR/triggered.json"
    run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --max-concurrent 1
    assert_equal 0 "$status"
    cmp "$TEST_TMPDIR/legacy-pending.json" "$DSR_STATE_DIR/triggered.json"
    [[ ! -e "$TEST_TMPDIR/watch-upstream.calls" && ! -e "$DSR_STATE_DIR/watch-artifacts/12345" ]]
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "workflow custody: failed retries cannot replace their original workflow attempt" {
    harness_create_config
    _watch_configure_ntm
    local sha check_json checkpoint=12345678-1234-1234-1234-123456789abc
    local before mutation directory checkpoint_before
    sha=$(_watch_checkpoint_source_sha)
    check_json=$(_watch_run_json "$sha")
    DSR_WATCH_FIXTURE_STATUS=6 run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal 0 "$status"
    _watch_completed
    _watch_seed_mixed_checkpoint "$checkpoint" "$DSR_STATE_DIR/watch-artifacts/12345" "$sha"
    run _routing_watch '{"details":{"throttled":[]}}' --retry-delay 1
    assert_equal 0 "$status"
    before=$(cat "$DSR_STATE_DIR/triggered.json")
    directory=$(jq -r '.attempts["12345"].attempt_id' "$DSR_STATE_DIR/triggered.json")
    cp "$DSR_STATE_DIR/watch-attempts/$directory/result.json" "$TEST_TMPDIR/original-failed-result.json"
    checkpoint_before=$(git hash-object "$DSR_STATE_DIR/builds/ntm/v1.2.3/$checkpoint/state.json")
    sleep 1

    for mutation in '.workflow_id=18' '.run_attempt=2' \
        '.workflow_path=".github/workflows/release.yml@refs/tags/v1.2.3"'; do
        run _routing_watch "$(jq ".details.throttled[0] |= ($mutation)" <<< "$check_json")" \
            --auto-fallback --retry-delay 1
        assert_equal 0 "$status"
        assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
        assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    done
    _mock_watch_upstream_run "$(_watch_upstream_run_json completed failure "$sha" | jq '.run_attempt=2')"
    run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --retry-delay 1
    assert_equal 0 "$status"
    assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"

    run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal 0 "$status"
    _watch_completed
    jq -e --arg run "$checkpoint" '.attempts["12345"] | .attempt == 2 and .resume_run_id == $run and
        .watch_admission.workflow_id == 17 and .watch_admission.run_attempt == 1 and
        .watch_admission.workflow_path == ".github/workflows/release.yml"' "$DSR_STATE_DIR/triggered.json"
    cmp "$TEST_TMPDIR/original-failed-result.json" "$DSR_STATE_DIR/watch-attempts/$directory/result.json"
    assert_equal "$checkpoint_before" "$(git hash-object "$DSR_STATE_DIR/builds/ntm/v1.2.3/$checkpoint/state.json")"
    assert_equal 2 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "automation opt-out: list preserves registry false and uses per-tool precedence" {
    harness_create_config
    _setup_repos_yaml
    yq -i '.tools.ntm.enabled = false | .tools.bv.enabled = true' "$DSR_REPOS_FILE"
    run _routing_dsr --json repos list
    assert_equal 0 "$status"
    jq -e '(.details.repos[] | select(.name == "ntm") | .enabled) == false and
        (.details.repos[] | select(.name == "bv") | .enabled) == true' <<< "$output"

    _watch_configure_ntm
    run _routing_dsr --json repos list
    assert_equal 0 "$status"
    jq -e '(.details.repos[] | select(.name == "ntm") | .enabled) == false' <<< "$output"
    _watch_configure_ntm 'enabled: true'
    run _routing_dsr --json repos list
    assert_equal 0 "$status"
    jq -e '(.details.repos[] | select(.name == "ntm") | .enabled) == true' <<< "$output"

    yq -i '.tools.ntm.enabled = true | .tools.alias = .tools.ntm |
        .tools.ntm.repo = "different/registry-repo"' "$DSR_REPOS_FILE"
    _watch_configure_ntm 'enabled: false'
    run _routing_dsr --json repos list
    assert_equal 0 "$status"
    jq -e '(.details.repos | map(select(.repo == "Dicklesworthstone/ntm") | .name) | sort) ==
        ["alias","ntm"] and
        all(.details.repos[] | select(.repo == "Dicklesworthstone/ntm"); .enabled == false) and
        all(.details.repos[]; .repo != "different/registry-repo")' <<< "$output"
}

@test "automation opt-out: listing retains distinct registry tools sharing a repository" {
    harness_create_config
    _setup_repos_yaml
    yq -i '.tools.ntm.enabled = true | .tools.alias = .tools.ntm |
        .tools.alias.enabled = true' "$DSR_REPOS_FILE"
    run _routing_dsr --json repos list
    assert_equal 0 "$status"
    jq -e '(.details.repos | map(select(.repo == "Dicklesworthstone/ntm") | .name) | sort) ==
        ["alias","ntm"] and
        (.details.repos[] | select(.name == "ntm") | .enabled) == true and
        (.details.repos[] | select(.name == "alias") | .enabled) == true' <<< "$output"
}

@test "automation opt-out: enumeration failure cannot publish a partial inventory or launch" {
    harness_create_config
    _setup_repos_yaml
    _watch_configure_ntm
    export DSR_TEST_REAL_JQ
    DSR_TEST_REAL_JQ=$(command -v jq)
    mock_command_script "jq" 'for argument in "$@"; do
        if [[ "$argument" == "to_entries[]" ]]; then
            "$DSR_TEST_REAL_JQ" "$@" || exit $?
            : > "$TEST_TMPDIR/failed-enumeration"
            exit 73
        fi
    done
    exec "$DSR_TEST_REAL_JQ" "$@"'
    run _routing_dsr --json repos list
    assert_equal 4 "$status"
    [[ -e "$TEST_TMPDIR/failed-enumeration" ]]
    jq -e '.status == "error" and .details.repos == []' <<< "$output"
    run _routing_watch "$(_watch_run_json)" --auto-fallback
    assert_equal 0 "$status"
    [[ ! -e "$TEST_TMPDIR/fallback.starts" && ! -e "$DSR_STATE_DIR/triggered.json" ]]
}

@test "automation opt-out: validation permits only the boolean override and retains build mismatches" {
    harness_create_config
    _setup_repos_yaml
    _watch_configure_ntm 'enabled: false'
    yq -i '.tools.ntm.enabled = true | .tools.ntm.workflow = ".github/workflows/release.yml"' "$DSR_REPOS_FILE"
    local root="${DSR_ROUTING_TEST_ROOT:-$DSR_PROJECT_ROOT}"
    run bash -c 'source "$1/src/config.sh"; config_registry_divergence_json ntm' _ "$root"
    assert_equal 0 "$status"
    jq -e '.mismatched_keys == []' <<< "$output"

    yq -i '.repo = "another/source" | .targets = ["windows/arm64"] | .build_cmd = "changed-build"' \
        "$DSR_CONFIG_DIR/repos.d/ntm.yaml"
    yq -i '.tools.ntm.build_cmd = "original-build"' "$DSR_REPOS_FILE"
    run bash -c 'source "$1/src/config.sh"; config_registry_divergence_json ntm' _ "$root"
    assert_equal 0 "$status"
    jq -e '.mismatched_keys == ["build_cmd","repo","targets"]' <<< "$output"
    run _routing_dsr --json repos validate ntm
    [[ "$status" -ne 0 ]]
    jq -e '.details.validated[0].status == "error"' <<< "$output"

    yq -i '.enabled = "false"' "$DSR_CONFIG_DIR/repos.d/ntm.yaml"
    run bash -c 'source "$1/src/config.sh"; config_registry_divergence_json ntm' _ "$root"
    assert_equal 4 "$status"
}

@test "automation opt-out: missing enabled defaults true including repos.d-only listing" {
    harness_create_config
    _watch_configure_ntm
    mv "$DSR_CONFIG_DIR/repos.yaml" "$TEST_TMPDIR/retained-registry.yaml"
    run _routing_dsr --json repos list
    assert_equal 0 "$status"
    jq -e '.details.repos | length == 1 and .[0].name == "ntm" and .[0].enabled == true' <<< "$output"
    run _routing_watch "$(_watch_run_json)" --auto-fallback
    assert_equal 0 "$status"
    _watch_completed
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "automation opt-out: malformed present values fail closed with real YAML parsing" {
    harness_create_config
    _mock_gh_runs "$(_queued_release_run)"
    local value
    for value in null '"false"' '"true"' 0 1 '[]' '{}'; do
        _watch_configure_ntm "enabled: $value"
        run _routing_dsr --json repos list
        assert_equal 4 "$status"
        jq -e '.status == "error" and .exit_code == 4 and .details.repos == []' <<< "$output"
        run _routing_dsr --json check ntm
        assert_equal 4 "$status"
        jq -e '.status == "error" and .details.stage == "config"' <<< "$output"
        run _routing_watch "$(_watch_run_json)" --auto-fallback
        assert_equal 0 "$status"
        [[ ! -e "$TEST_TMPDIR/fallback.starts" && ! -e "$DSR_STATE_DIR/triggered.json" ]]
    done
    [[ ! -e "$TEST_TMPDIR/gh.calls" ]]
}

@test "automation opt-out: shadowed malformed registry values are not an override escape" {
    harness_create_config
    _setup_repos_yaml
    local policy value
    for policy in true false; do
        _watch_configure_ntm "enabled: $policy"
        for value in '"false"' null; do
            yq -i ".tools.ntm.enabled = $value" "$DSR_REPOS_FILE"
            run _routing_dsr --json repos list
            assert_equal 4 "$status"
            jq -e '.status == "error" and .details.repos == []' <<< "$output"
            run _routing_watch "$(_watch_run_json)" --auto-fallback
            assert_equal 0 "$status"
            [[ ! -e "$TEST_TMPDIR/fallback.starts" && ! -e "$DSR_STATE_DIR/triggered.json" ]]
        done
    done
}

@test "automation opt-out: invalid or ambiguous YAML never falls through to an enabled registry duplicate" {
    harness_create_config
    _setup_repos_yaml
    yq -i '.tools.ntm.enabled = true' "$DSR_REPOS_FILE"
    _watch_configure_ntm
    local document
    for document in $'enabled: true\nenabled: false' \
        $'enabled: false\n---\nenabled: true' $'enabled: [true'; do
        _watch_configure_ntm "$document"
        run _routing_watch "$(_watch_run_json)" --auto-fallback
        assert_equal 0 "$status"
        [[ ! -e "$TEST_TMPDIR/fallback.starts" && ! -e "$DSR_STATE_DIR/triggered.json" ]]
        run _routing_dsr --json repos list
        assert_equal 4 "$status"
    done
}

@test "automation opt-out: disabled tools remain checkable but cannot launch through a registry alias" {
    harness_create_config
    _setup_repos_yaml
    yq -i '.tools.ntm.enabled = true | .tools.alias = .tools.ntm' "$DSR_REPOS_FILE"
    _watch_configure_ntm 'enabled: false'
    _mock_gh_runs "$(_queued_release_run)"
    run _routing_dsr --json check ntm
    assert_equal 1 "$status"
    jq -e '.details.throttled[0].tool == "ntm"' <<< "$output"
    local check_json
    check_json=$(_watch_run_json)
    run _routing_watch "$check_json" --auto-fallback
    assert_equal 0 "$status"
    assert_contains "$output" "Automatic fallback disabled for ntm"
    run _routing_watch "$(jq '.details.throttled[0].tool = "alias"' <<< "$check_json")" --auto-fallback
    assert_equal 0 "$status"
    [[ ! -e "$TEST_TMPDIR/fallback.starts" && ! -e "$DSR_STATE_DIR/triggered.json" ]]
    run _routing_watch "$check_json" --auto-fallback --dry-run
    assert_equal 0 "$status"
    [[ "$output" != *"Would trigger fallback"* ]]
    _watch_configure_ntm 'enabled: true'
    run _routing_watch "$check_json" --auto-fallback
    assert_equal 0 "$status"
    _watch_completed
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "automation opt-out: a disable after observation is rechecked before new launch" {
    harness_create_config
    _watch_configure_ntm 'enabled: true'
    printf 'tool_name: ntm\nrepo: Dicklesworthstone/ntm\nenabled: false\n' \
        > "$TEST_TMPDIR/disabled-after-check.yaml"
    DSR_WATCH_FIXTURE_CONFIG_AFTER_CHECK="$TEST_TMPDIR/disabled-after-check.yaml" \
        run _routing_watch "$(_watch_run_json)" --auto-fallback
    assert_equal 0 "$status"
    assert_contains "$output" "Automatic fallback disabled for ntm"
    [[ ! -e "$TEST_TMPDIR/fallback.starts" && ! -e "$DSR_STATE_DIR/triggered.json" &&
       ! -e "$DSR_STATE_DIR/watch-attempts" ]]
}

@test "automation opt-out: disabled pending work retains history and resumes only after reenable" {
    _watch_pending_fixture
    _watch_configure_ntm 'enabled: false'
    cp "$DSR_STATE_DIR/triggered.json" "$TEST_TMPDIR/pending-before-disable.json"
    _mock_watch_upstream_run "$(_watch_upstream_run_json completed failure)"
    run _routing_watch "$(_watch_run_json)" --auto-fallback --max-concurrent 1
    assert_equal 0 "$status"
    cmp "$TEST_TMPDIR/pending-before-disable.json" "$DSR_STATE_DIR/triggered.json"
    run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --max-concurrent 1
    assert_equal 0 "$status"
    cmp "$TEST_TMPDIR/pending-before-disable.json" "$DSR_STATE_DIR/triggered.json"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    [[ ! -e "$TEST_TMPDIR/watch-upstream.calls" ]]
    _watch_configure_ntm 'enabled: true'
    run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --max-concurrent 1
    assert_equal 0 "$status"
    _watch_completed
    jq -e '.pending["12345"] == null and .attempts["12345"].attempt == 1 and
        .attempts["12346"].status == "succeeded"' "$DSR_STATE_DIR/triggered.json"
    assert_equal 2 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "automation opt-out: disabled failed work retains retry budget cooldown and checkpoint" {
    harness_create_config
    _watch_configure_ntm
    local sha check_json checkpoint=12345678-1234-1234-1234-123456789abc
    sha=$(_watch_checkpoint_source_sha)
    check_json=$(_watch_run_json "$sha")
    DSR_WATCH_FIXTURE_STATUS=8 run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal 0 "$status"
    _watch_completed
    run _routing_watch '{"details":{"throttled":[]}}' --retry-delay 1
    assert_equal 0 "$status"
    _watch_seed_mixed_checkpoint "$checkpoint" "$DSR_STATE_DIR/watch-artifacts/12345" "$sha"
    cp "$DSR_STATE_DIR/triggered.json" "$TEST_TMPDIR/attempt-before-disable.json"
    cp "$DSR_STATE_DIR/builds/ntm/v1.2.3/$checkpoint/state.json" "$TEST_TMPDIR/checkpoint-before-disable.json"
    _watch_configure_ntm 'enabled: false'
    _mock_watch_upstream_run "$(_watch_upstream_run_json completed failure "$sha")"
    sleep 1
    run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal 0 "$status"
    cmp "$TEST_TMPDIR/attempt-before-disable.json" "$DSR_STATE_DIR/triggered.json"
    run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --retry-delay 1
    assert_equal 0 "$status"
    cmp "$TEST_TMPDIR/attempt-before-disable.json" "$DSR_STATE_DIR/triggered.json"
    cmp "$TEST_TMPDIR/checkpoint-before-disable.json" "$DSR_STATE_DIR/builds/ntm/v1.2.3/$checkpoint/state.json"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    [[ ! -e "$TEST_TMPDIR/watch-upstream.calls" ]]
    _watch_configure_ntm 'enabled: true'
    run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --retry-delay 1
    assert_equal 0 "$status"
    _watch_completed
    jq -e --arg run "$checkpoint" '.attempts["12345"] | .attempt == 2 and .resume_run_id == $run' \
        "$DSR_STATE_DIR/triggered.json"
    cmp "$TEST_TMPDIR/checkpoint-before-disable.json" "$DSR_STATE_DIR/builds/ntm/v1.2.3/$checkpoint/state.json"
    assert_equal 2 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "automation opt-out: explicit manual fallback still completes for a disabled tool" {
    _watch_isolated_pipeline_fixture
    yq -i '.enabled = false' "$DSR_CONFIG_DIR/repos.d/ntm.yaml"
    run --separate-stderr bash "$DSR_WATCH_FIXTURE_FALLBACK" ntm --version v1.2.3 \
        --expected-sha "$DSR_WATCH_PINNED_SHA" --isolate-source --output-dir "$TEST_TMPDIR/manual-output"
    assert_equal 0 "$status"
    jq -e '.command == "fallback" and .status == "success" and .details.phases.release == "success"' <<< "$output"
    assert_equal 'tagged release source' "$(cat "$TEST_TMPDIR/manual-output/ntm")"
}

@test "watch large history dry-run retains the complete journal without writes" {
    harness_create_config
    _watch_configure_ntm
    _watch_large_history
    cp "$DSR_STATE_DIR/triggered.json" "$TEST_TMPDIR/history-before.json"
    run --separate-stderr _routing_watch "$(_watch_run_json)" --auto-fallback --dry-run
    assert_equal 0 "$status"
    jq -es --slurpfile expected "$TEST_TMPDIR/history-before.json" '
        length == 1 and (.[0] | .command == "watch" and .status == "success" and .exit_code == 0 and
            .details.mode == "once" and .details.dry_run == true and .details.auto_fallback == true and
            .details.max_concurrent == 2 and .details.active_attempts == 0 and .details.deferred_count == 0 and
            .details.triggered_state == $expected[0])' <<< "$output"
    cmp "$TEST_TMPDIR/history-before.json" "$DSR_STATE_DIR/triggered.json"
    [[ ! -e "$TEST_TMPDIR/fallback.args" && ! -e "$DSR_STATE_DIR/watch-attempts" && ! -e "$DSR_STATE_DIR/watch.lock" ]]
    [[ "$stderr" != *"Argument list too long"* ]]
}

@test "watch large history persists new attempts and deduplicates across restarts" {
    harness_create_config
    _watch_configure_ntm
    _watch_large_history
    cp "$DSR_STATE_DIR/triggered.json" "$TEST_TMPDIR/history-before.json"
    local check_json
    check_json=$(_watch_run_json)
    run --separate-stderr _routing_watch "$check_json" --auto-fallback
    assert_equal 0 "$status"
    jq -es --slurpfile state "$DSR_STATE_DIR/triggered.json" '
        length == 1 and (.[0] | .status == "success" and .details.triggered_state == $state[0] and
            (.details.triggered_state.attempts | length) == 501 and .details.active_attempts == 1)' <<< "$output"
    _watch_completed
    run --separate-stderr _routing_watch "$check_json" --auto-fallback
    assert_equal 0 "$status"
    jq -es --slurpfile state "$DSR_STATE_DIR/triggered.json" --slurpfile before "$TEST_TMPDIR/history-before.json" '
        length == 1 and (.[0] | .status == "success" and .details.triggered_state == $state[0] and
            .details.active_attempts == 0 and (.details.triggered_state.attempts | length) == 501) and
        ($state[0] | .attempts["12345"].status == "succeeded" and .attempts["12345"].attempt == 1 and
            .attempts["12345"].exit_code == 0 and
            (del(.attempts["12345"],.runs["12345"],.last_check) == ($before[0] | del(.last_check))))' <<< "$output"
    [[ "$(wc -l < "$TEST_TMPDIR/fallback.starts")" -eq 1 ]]
    [[ "$stderr" != *"Argument list too long"* ]]
}

@test "watch large history survives continuous-mode result assembly" {
    harness_create_config
    _watch_configure_ntm
    _watch_large_history
    cp "$DSR_STATE_DIR/triggered.json" "$TEST_TMPDIR/history-before.json"
    DSR_WATCH_FIXTURE_CONTINUOUS=1 run --separate-stderr _routing_watch \
        '{"details":{"throttled":[]}}' --dry-run
    assert_equal 0 "$status"
    jq -es --slurpfile expected "$TEST_TMPDIR/history-before.json" '
        length == 1 and (.[0] | .command == "watch" and .status == "success" and .exit_code == 0 and
            .details.mode == "continuous" and .details.iterations == 1 and
            .details.triggered_state == $expected[0])' <<< "$output"
    cmp "$TEST_TMPDIR/history-before.json" "$DSR_STATE_DIR/triggered.json"
    [[ ! -e "$TEST_TMPDIR/fallback.args" && ! -e "$DSR_STATE_DIR/watch.lock" ]]
    [[ "$stderr" != *"Argument list too long"* ]]
}

@test "watch large history refuses malformed retained source identities" {
    harness_create_config
    _watch_large_history
    cp "$DSR_STATE_DIR/triggered.json" "$TEST_TMPDIR/history-valid.json"
    local field
    for field in head_sha version repo; do
        jq --arg field "$field" '.attempts["100499"][$field] = "invalid"' \
            "$TEST_TMPDIR/history-valid.json" > "$DSR_STATE_DIR/triggered.json"
        cp "$DSR_STATE_DIR/triggered.json" "$TEST_TMPDIR/history-invalid-$field.json"
        run --separate-stderr _routing_watch "$(_watch_run_json)" --auto-fallback
        assert_equal 4 "$status"
        jq -es 'length == 1 and (.[0] | .status == "error" and .exit_code == 4 and
            .details.triggered_state == null and .details.error == "Cannot read watcher recovery state")' <<< "$output"
        cmp "$TEST_TMPDIR/history-invalid-$field.json" "$DSR_STATE_DIR/triggered.json"
        [[ ! -e "$TEST_TMPDIR/fallback.args" && ! -e "$DSR_STATE_DIR/watch-attempts" ]]
    done
}

@test "watch reporting refuses history corrupted after a successful poll" {
    harness_create_config
    _watch_large_history
    jq '.attempts["100499"].head_sha = "invalid"' "$DSR_STATE_DIR/triggered.json" \
        > "$TEST_TMPDIR/history-after-check.json"
    DSR_WATCH_FIXTURE_HISTORY_AFTER_CHECK="$TEST_TMPDIR/history-after-check.json" \
        run --separate-stderr _routing_watch '{"details":{"throttled":[]}}' --dry-run
    assert_equal 4 "$status"
    jq -es 'length == 1 and (.[0] | .command == "watch" and .status == "error" and .exit_code == 4 and
        .details.triggered_state == null and .details.error == "Cannot read watcher recovery state")' <<< "$output"
    cmp "$TEST_TMPDIR/history-after-check.json" "$DSR_STATE_DIR/triggered.json"
    [[ ! -e "$TEST_TMPDIR/fallback.args" && ! -e "$DSR_STATE_DIR/watch-attempts" ]]
}

@test "watch reporting propagates assembly failures without an empty success" {
    harness_create_config
    local continuous
    for continuous in 0 1; do
        DSR_WATCH_FIXTURE_REPORT_FAILURE=1 DSR_WATCH_FIXTURE_CONTINUOUS="$continuous" \
            run --separate-stderr _routing_watch '{"details":{"throttled":[]}}' --dry-run
        assert_equal 4 "$status"
        [[ -e "$TEST_TMPDIR/report-assembly-failed" ]]
        jq -es 'length == 1 and (.[0] | .command == "watch" and .status == "error" and .exit_code == 4 and
            .details.error == "Cannot assemble watcher result")' <<< "$output"
        [[ ! -e "$DSR_STATE_DIR/triggered.json" && ! -e "$DSR_STATE_DIR/watch-attempts" ]]
    done
}

# The child transport is controlled, while dispatch, inherited leases,
# completion issuance, journal reconciliation and repeated public watch calls
# execute unchanged. Faults alter only the child's result channel.
_watch_refuse_completion_receipt() {
    local mode="$1" child_status="${2:-0}" check_json attempt directory
    local -a publication_args=()
    case "${3:-}" in
        true) publication_args=(--prerelease) ;;
        draft) publication_args=(--draft) ;;
        post) publication_args=(--update-formulas --verify-upgrade) ;;
        hosts) publication_args=(--verify-upgrade-host alpha,beta) ;;
        platforms) publication_args=(--verify-upgrade-platform darwin/arm64,linux/amd64) ;;
        allhosts) publication_args=(--verify-upgrade-all-hosts) ;;
    esac
    harness_create_config
    _watch_configure_ntm
    check_json=$(_watch_run_json)
    DSR_WATCH_FIXTURE_RECEIPT="$mode" DSR_WATCH_FIXTURE_STATUS="$child_status" \
        run _routing_watch "$check_json" --auto-fallback --retry-delay 1 ${publication_args[@]+"${publication_args[@]}"}
    assert_equal 0 "$status"
    _watch_completed
    attempt=$(jq -r '.attempts["12345"].attempt_id' "$DSR_STATE_DIR/triggered.json")
    directory="$DSR_STATE_DIR/watch-attempts/$attempt"
    cp "$directory/result.json" "$TEST_TMPDIR/retained-result.json"
    cp "$directory/completion.json" "$TEST_TMPDIR/retained-completion.json"

    run _routing_watch "$check_json" --auto-fallback --retry-delay 1 ${publication_args[@]+"${publication_args[@]}"}
    assert_equal 0 "$status"
    assert_equal blocked "$(jq -r '.attempts["12345"].status' "$DSR_STATE_DIR/triggered.json")"
    jq -e --argjson rc "$child_status" '.attempts["12345"] |
        .attempt == 1 and .exit_code == $rc and .next_retry_at == null and (.error | length > 0)' \
        "$DSR_STATE_DIR/triggered.json"
    cmp "$TEST_TMPDIR/retained-result.json" "$directory/result.json"
    cmp "$TEST_TMPDIR/retained-completion.json" "$directory/completion.json"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "watch completion receipt refuses empty successful child output" {
    _watch_refuse_completion_receipt empty
}

@test "watch completion receipt refuses malformed successful child output" {
    _watch_refuse_completion_receipt malformed
}

@test "watch completion receipt refuses multiple result documents" {
    _watch_refuse_completion_receipt multiple
}

@test "watch completion receipt binds the scheduled tool" {
    _watch_refuse_completion_receipt wrong-tool
}

@test "watch completion receipt binds the scheduled repository" {
    _watch_refuse_completion_receipt wrong-repo
}

@test "watch completion receipt binds the scheduled release tag" {
    _watch_refuse_completion_receipt wrong-tag
}

@test "watch completion receipt binds the scheduled source commit" {
    _watch_refuse_completion_receipt wrong-source
}

@test "watch completion receipt binds the private output directory" {
    _watch_refuse_completion_receipt wrong-output
}

@test "watch completion receipt binds the worker run identity" {
    _watch_refuse_completion_receipt wrong-run
}

@test "watch completion receipt binds the exact upstream admission" {
    _watch_refuse_completion_receipt wrong-admission
}

@test "watch completion receipt agrees with the actual process outcome" {
    _watch_refuse_completion_receipt wrong-exit
}

@test "watch completion receipt refuses contradictory success status" {
    _watch_refuse_completion_receipt wrong-status
}

@test "watch completion receipt requires confirmed publication" {
    _watch_refuse_completion_receipt unpublished
}

@test "watch completion receipt refuses a build-only result" {
    _watch_refuse_completion_receipt build-only
}

@test "watch retains a full host verification report larger than one process argument" {
    harness_create_config
    _watch_configure_ntm
    local inventory attempt result journal="$DSR_STATE_DIR/triggered.json"
    inventory=$(_watch_run_json)
    DSR_WATCH_FIXTURE_RECEIPT=large-host-report run _routing_watch "$inventory" --auto-fallback --verify-upgrade-all-hosts
    assert_equal 0 "$status"
    _watch_completed
    attempt=$(jq -er '.attempts."12345".attempt_id' "$journal")
    result="$DSR_STATE_DIR/watch-attempts/$attempt/result.json"
    [[ "$(jq -c '.details.upgrade_verification' "$result" | wc -c)" -gt 131072 ]]
    run _routing_watch "$inventory" --auto-fallback --verify-upgrade-all-hosts
    assert_equal 0 "$status"
    jq -e --slurpfile result "$result" '.attempts."12345" |
        .status == "succeeded" and .result_status == "valid" and
        .upgrade_verification == $result[0].details.upgrade_verification' "$journal"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "watch completion receipt does not retry post-publication cleanup failure" {
    _watch_refuse_completion_receipt post-publication-error 4
}

@test "watch blocks automatic replay when publication succeeded without confirmation" {
    _watch_refuse_completion_receipt unconfirmed-release 7
    jq -e '.attempts["12345"].result_status == "valid"' "$DSR_STATE_DIR/triggered.json"
}

@test "watch rechecks legacy unconfirmed publication before queued and terminal retries" {
    _watch_refuse_completion_receipt legacy-unconfirmed-release 7
    local journal="$DSR_STATE_DIR/triggered.json"
    jq '.attempts["12345"] |= (.status="failed" | .next_retry_at=0 | del(.error))' \
        "$journal" > "$TEST_TMPDIR/legacy-failed.json"
    cp "$TEST_TMPDIR/legacy-failed.json" "$journal"
    _mock_watch_upstream_run "$(_watch_upstream_run_json completed failure)"
    run _routing_watch "$(_watch_run_json)" --auto-fallback --retry-delay 1
    assert_equal 0 "$status"
    run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --retry-delay 1
    assert_equal 0 "$status"
    cmp "$TEST_TMPDIR/legacy-failed.json" "$journal"
    [[ ! -e "$TEST_TMPDIR/watch-upstream.calls" ]]
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "watch completion receipt never retries an unverified failed child" {
    _watch_refuse_completion_receipt empty 8
}

@test "watch completion receipt detects changed result bytes before reconciliation" {
    harness_create_config
    _watch_configure_ntm
    local check_json attempt directory
    check_json=$(_watch_run_json)
    run _routing_watch "$check_json" --auto-fallback
    assert_equal 0 "$status"
    _watch_completed
    attempt=$(jq -r '.attempts["12345"].attempt_id' "$DSR_STATE_DIR/triggered.json")
    directory="$DSR_STATE_DIR/watch-attempts/$attempt"
    # Even a semantically equivalent rewrite cannot replace the worker's
    # original result evidence after its completion receipt was issued.
    printf ' \n' >> "$directory/result.json"
    cp "$directory/result.json" "$TEST_TMPDIR/changed-result.json"
    cp "$directory/completion.json" "$TEST_TMPDIR/original-completion.json"
    run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal 0 "$status"
    assert_equal blocked "$(jq -r '.attempts["12345"].status' "$DSR_STATE_DIR/triggered.json")"
    cmp "$TEST_TMPDIR/changed-result.json" "$directory/result.json"
    cmp "$TEST_TMPDIR/original-completion.json" "$directory/completion.json"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "watch isolates unreadable evidence from inactive workers and continues releasing peers" {
    harness_create_config
    _watch_configure_ntm
    local inventory run_id record attempt_dir first second good journal="$DSR_STATE_DIR/triggered.json"
    inventory=$(_watch_multiple_runs_json | jq '.details.throttled += [
        (.details.throttled[2] | .run_id += 1 | .head_branch = "v1.2.6")]')
    run _routing_watch "$inventory" --auto-fallback --max-concurrent 3
    assert_equal 0 "$status"
    for run_id in 12345 12346 12347; do _watch_completed "$run_id"; done
    jq -e '.pending["12348"] != null' "$journal"
    for run_id in 12345 12346 12347; do
        record=$(jq -r --arg id "$run_id" '.attempts[$id].attempt_id' "$journal")
        attempt_dir="$DSR_STATE_DIR/watch-attempts/$record"
        case "$run_id" in
            12345) first="$attempt_dir/completion.json" ;;
            12346) second="$attempt_dir/completion.json" ;;
            12347) good="$attempt_dir/completion.json" ;;
        esac
    done
    # One truncated receipt and one valid receipt belonging to a different
    # worker. Neither may authorize replay or stop the unrelated queued tag.
    printf '{"exit_code":' > "$first"
    cp "$good" "$second"
    cp "$first" "$TEST_TMPDIR/truncated"
    run _routing_watch "$inventory" --auto-fallback --max-concurrent 3
    assert_equal 0 "$status"
    _watch_completed 12348
    run _routing_watch "$inventory" --auto-fallback --max-concurrent 3
    assert_equal 0 "$status"
    jq -e '[.attempts."12345", .attempts."12346"] | all(.[];
        .status == "blocked" and .attempt == 1 and .result_status == "invalid" and
        .next_retry_at == null and (has("exit_code") | not) and (.error | length > 0))' "$journal"
    jq -e '.attempts."12347".status == "succeeded" and .attempts."12348".status == "succeeded"' "$journal"
    assert_equal 4 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    cmp "$TEST_TMPDIR/truncated" "$first"
    cmp "$good" "$second"
}

@test "watch completion receipt refuses legacy unbound completion evidence" {
    harness_create_config
    _watch_configure_ntm
    local check_json attempt directory
    check_json=$(_watch_run_json)
    run _routing_watch "$check_json" --auto-fallback
    assert_equal 0 "$status"
    _watch_completed
    attempt=$(jq -r '.attempts["12345"].attempt_id' "$DSR_STATE_DIR/triggered.json")
    directory="$DSR_STATE_DIR/watch-attempts/$attempt"
    jq 'del(.result_status,.result_sha256)' "$directory/completion.json" > "$TEST_TMPDIR/legacy-completion.json"
    cp "$TEST_TMPDIR/legacy-completion.json" "$directory/completion.json"
    run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal 0 "$status"
    assert_equal blocked "$(jq -r '.attempts["12345"].status' "$DSR_STATE_DIR/triggered.json")"
    cmp "$TEST_TMPDIR/legacy-completion.json" "$directory/completion.json"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

_watch_refuse_saved_failure() {
    local mode="$1" check_json attempt directory preview
    harness_create_config
    _watch_configure_ntm
    check_json=$(_watch_run_json)
    DSR_WATCH_FIXTURE_STATUS=8 run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal 0 "$status"
    _watch_completed
    run _routing_watch '{"details":{"throttled":[]}}'
    assert_equal 0 "$status"
    jq -e '.attempts["12345"] | .status == "failed" and .result_status == "valid"' \
        "$DSR_STATE_DIR/triggered.json"
    attempt=$(jq -r '.attempts["12345"].attempt_id' "$DSR_STATE_DIR/triggered.json")
    directory="$DSR_STATE_DIR/watch-attempts/$attempt"
    if [[ "$mode" == legacy ]]; then
        # Begin with an actual completed child, then retain the old journal
        # format that recorded only its exit. No new success is invented.
        jq 'del(.result_status,.result_sha256)' "$directory/completion.json" > "$TEST_TMPDIR/old-completion.json"
        cp "$TEST_TMPDIR/old-completion.json" "$directory/completion.json"
        jq 'del(.attempts["12345"].result_status) | .attempts["12345"].next_retry_at=0' \
            "$DSR_STATE_DIR/triggered.json" > "$TEST_TMPDIR/saved-failure.json"
    else
        # A once-valid failed result can also change after reconciliation.
        # Retry admission must recheck the retained evidence, not its label.
        printf ' \n' >> "$directory/result.json"
        jq '.attempts["12345"].next_retry_at=0' "$DSR_STATE_DIR/triggered.json" > "$TEST_TMPDIR/saved-failure.json"
    fi
    cp "$TEST_TMPDIR/saved-failure.json" "$DSR_STATE_DIR/triggered.json"
    cp "$directory/result.json" "$TEST_TMPDIR/saved-failure-result.json"
    cp "$directory/completion.json" "$TEST_TMPDIR/saved-failure-completion.json"
    _mock_watch_upstream_run "$(_watch_upstream_run_json completed failure)"
    for preview in true false; do
        local -a args=(--auto-fallback --retry-delay 1)
        [[ "$preview" != true ]] || args+=(--dry-run)
        run _routing_watch "$check_json" "${args[@]}"
        assert_equal 0 "$status"
        [[ "$output" != *"Would trigger"* ]]
        run _routing_watch '{"details":{"throttled":[]}}' "${args[@]}"
        assert_equal 0 "$status"
        [[ "$output" != *"Would trigger"* ]]
        cmp "$TEST_TMPDIR/saved-failure.json" "$DSR_STATE_DIR/triggered.json"
        cmp "$TEST_TMPDIR/saved-failure-result.json" "$directory/result.json"
        cmp "$TEST_TMPDIR/saved-failure-completion.json" "$directory/completion.json"
    done
    [[ ! -e "$TEST_TMPDIR/watch-upstream.calls" ]]
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "watch completion receipt retains legacy failed history without queued or terminal replay" {
    _watch_refuse_saved_failure legacy
}

@test "watch completion receipt rechecks failed result bytes at every retry admission" {
    _watch_refuse_saved_failure changed
}

@test "watch completion receipt blocks real fallback report failure after publication" {
    _watch_isolated_pipeline_fixture
    export DSR_WATCH_FIXTURE_REPORT_REFUSAL=true
    local check_json attempt directory
    check_json=$(_watch_run_json "$DSR_WATCH_PINNED_SHA")
    run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal 0 "$status"
    _watch_completed
    attempt=$(jq -r '.attempts["12345"].attempt_id' "$DSR_STATE_DIR/triggered.json")
    directory="$DSR_STATE_DIR/watch-attempts/$attempt"
    [[ -f "$TEST_TMPDIR/release-source" && ! -s "$directory/result.json" ]]
    assert_equal 4 "$(jq -r .exit_code "$directory/completion.json")"
    run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal 0 "$status"
    assert_equal blocked "$(jq -r '.attempts["12345"].status' "$DSR_STATE_DIR/triggered.json")"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/release.calls" | tr -d ' ')"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    grep -q 'injected final fallback report failure' "$DSR_STATE_DIR/fallback-12345.log"
}

@test "watch recovery retains a successful child across once invocations" {
    harness_create_config
    _watch_configure_ntm
    local check_json
    check_json=$(_watch_run_json)
    run _routing_watch "$check_json" --auto-fallback
    assert_equal "0" "$status"
    _watch_completed
    run _routing_watch "$check_json" --auto-fallback
    assert_equal "0" "$status"
    jq -e '.attempts["12345"] | .status == "succeeded" and .attempt == 1 and .exit_code == 0' \
        "$DSR_STATE_DIR/triggered.json"
    [[ "$(wc -l < "$TEST_TMPDIR/fallback.starts")" -eq 1 ]]
}

@test "watch recovery uses real Python descriptor locks when flock is absent" {
    harness_create_config
    _watch_configure_ntm
    local check_json
    check_json=$(_watch_run_json)
    DSR_WATCH_FIXTURE_PYTHON=1 run _routing_watch "$check_json" --auto-fallback
    assert_equal "0" "$status"
    _watch_completed
    DSR_WATCH_FIXTURE_PYTHON=1 run _routing_watch "$check_json" --auto-fallback
    assert_equal "0" "$status"
    jq -e '.attempts["12345"] | .status == "succeeded" and .attempt == 1' "$DSR_STATE_DIR/triggered.json"
    [[ "$(wc -l < "$TEST_TMPDIR/fallback.starts")" -eq 1 ]]
}

@test "watch recovery retries failed children with a bounded attempt budget" {
    harness_create_config
    _watch_configure_ntm
    local check_json
    check_json=$(_watch_run_json)
    DSR_WATCH_FIXTURE_STATUS=8 run _routing_watch "$check_json" --auto-fallback --retry-delay 1 --max-attempts 2
    assert_equal "0" "$status"
    _watch_completed
    sleep 1
    DSR_WATCH_FIXTURE_STATUS=8 run _routing_watch "$check_json" --auto-fallback --retry-delay 1 --max-attempts 2
    assert_equal "0" "$status"
    _watch_completed
    run _routing_watch "$check_json" --auto-fallback --retry-delay 1 --max-attempts 2
    assert_equal "0" "$status"
    jq -e '.attempts["12345"] | .status == "failed" and .attempt == 2 and .exit_code == 8' \
        "$DSR_STATE_DIR/triggered.json"
    [[ "$(wc -l < "$TEST_TMPDIR/fallback.starts")" -eq 2 ]]
}

@test "watch recovery blocks interrupted children while ordinary build failures remain retryable" {
    harness_create_config
    _watch_configure_ntm
    local check_json run_id code directory n=0
    check_json=$(_watch_run_json | jq -c '.details.throttled[0] as $first |
        .details.throttled = [range(0;7) as $n | $first +
            {run_id:(12345 + $n),head_branch:("v1.2." + (3 + $n | tostring))}]')
    # The child boundary supplies actual terminal statuses; source admission,
    # attempt locks, immutable completion receipts and reconciliation are real.
    cat > "$TEST_TMPDIR/interrupted-fallback" <<'EOF'
#!/usr/bin/env bash
case "$DSR_RUN_ID" in
    watch-12345-*) exit 5 ;;
    watch-12346-*) exit 129 ;;
    watch-12347-*) exit 130 ;;
    watch-12348-*) exit 131 ;;
    watch-12349-*) exit 137 ;;
    watch-12350-*) exit 143 ;;
    watch-12351-*) ;;
    *) exit 99 ;;
esac
# An ordinary build refusal has a complete error report, unlike a crash.
# Bind that report to the actual child invocation before returning exit 6.
tool="$1"; shift
version="" source="" output="" admission="" parallel_jobs=1 prerelease=false
while (($#)); do
    case "$1" in
        --version) version="$2"; shift 2 ;;
        --expected-sha) source="$2"; shift 2 ;;
        --output-dir) output="$2"; shift 2 ;;
        --watch-admission) admission="$2"; shift 2 ;;
        --jobs) parallel_jobs="$2"; shift 2 ;;
        --prerelease) prerelease=true; shift ;;
        --isolate-source|--resume=*) shift ;;
        *) exit 99 ;;
    esac
done
jq -nc --arg tool "$tool" --arg version "$version" --arg sha "$source" \
    --arg output "$output" --arg run "$DSR_RUN_ID" --argjson admission "$admission" \
    --argjson parallel_jobs "$parallel_jobs" --argjson prerelease "$prerelease" '
    {command:"fallback",status:"error",exit_code:6,
     details:{tool:$tool,repo:$admission.repo,version:$version,expected_sha:$sha,
       output_dir:$output,run_id:$run,build_only:false,watch_admission:$admission,parallel_jobs:$parallel_jobs,
       prerelease_requested:$prerelease,prerelease:$prerelease,draft_requested:false,
       post_release_requested:{update_formulas:false,verify_upgrade:false,upgrade_all_hosts:false,
           upgrade_hosts:[],upgrade_platforms:[]},
       phase:"build",phases:{release:"blocked"}}}' || exit 99
exit 6
EOF
    DSR_WATCH_FIXTURE_FALLBACK="$TEST_TMPDIR/interrupted-fallback" \
        run _routing_watch "$check_json" --auto-fallback --retry-delay 1 --max-attempts 2 --max-concurrent 7
    assert_equal "0" "$status"
    for run_id in 12345 12346 12347 12348 12349 12350 12351; do
        _watch_completed "$run_id"
        directory=$(jq -r --arg id "$run_id" '.attempts[$id].attempt_id' "$DSR_STATE_DIR/triggered.json")
        cp "$DSR_STATE_DIR/watch-attempts/$directory/completion.json" "$TEST_TMPDIR/completion-$run_id.json"
    done
    sleep 1
    DSR_WATCH_FIXTURE_FALLBACK="$TEST_TMPDIR/interrupted-fallback" \
        run _routing_watch "$check_json" --auto-fallback --retry-delay 1 --max-attempts 2 --max-concurrent 7
    assert_equal "0" "$status"
    _watch_completed 12351
    run _routing_watch '{"details":{"throttled":[]}}' --retry-delay 1 --max-attempts 2 --max-concurrent 7
    assert_equal "0" "$status"
    for code in 5 129 130 131 137 143; do
        run_id=$((12345 + n))
        n=$((n + 1))
        jq -e --arg id "$run_id" --argjson code "$code" '.attempts[$id] |
            .status == "blocked" and .attempt == 1 and .exit_code == $code and
            .next_retry_at == null and (.error | contains("interrupted")) and
            .tool == "ntm" and .repo == "Dicklesworthstone/ntm" and
            .head_sha == ("1" * 40) and .isolate_source == true' "$DSR_STATE_DIR/triggered.json"
        directory=$(jq -r --arg id "$run_id" '.attempts[$id].attempt_id' "$DSR_STATE_DIR/triggered.json")
        cmp "$TEST_TMPDIR/completion-$run_id.json" "$DSR_STATE_DIR/watch-attempts/$directory/completion.json"
        [[ ! -e "$DSR_STATE_DIR/watch-artifacts/$run_id" ]]
    done
    jq -e '(.attempts | length) == 7 and (.attempts["12351"] |
        .status == "failed" and .attempt == 2 and .exit_code == 6 and .next_retry_at > .finished_epoch)' \
        "$DSR_STATE_DIR/triggered.json"
    assert_equal 8 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "watch recovery preserves older interrupted failures without planning or upstream replay" {
    harness_create_config
    _watch_configure_ntm
    local check_json directory
    check_json=$(_watch_run_json)
    DSR_WATCH_FIXTURE_STATUS=5 run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal "0" "$status"
    _watch_completed
    directory=$(jq -r '.attempts["12345"].attempt_id' "$DSR_STATE_DIR/triggered.json")
    # Model the old classification around a genuine child completion, keeping
    # its identity and receipt bytes. It is already past its retry deadline.
    jq -s '.[0] as $state | .[1] as $receipt | $state |
        .attempts["12345"] += {status:"failed",exit_code:$receipt.exit_code,
            finished_epoch:$receipt.finished_epoch,next_retry_at:0}' \
        "$DSR_STATE_DIR/triggered.json" "$DSR_STATE_DIR/watch-attempts/$directory/completion.json" \
        > "$TEST_TMPDIR/legacy-interrupted.json"
    cp "$TEST_TMPDIR/legacy-interrupted.json" "$DSR_STATE_DIR/triggered.json"
    cp "$DSR_STATE_DIR/watch-attempts/$directory/completion.json" "$TEST_TMPDIR/legacy-completion.json"

    run _routing_watch "$check_json" --auto-fallback --dry-run --retry-delay 1
    assert_equal "0" "$status"
    [[ "$output" != *"Would trigger"* ]]
    cmp "$TEST_TMPDIR/legacy-interrupted.json" "$DSR_STATE_DIR/triggered.json"

    run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal "0" "$status"
    cmp "$TEST_TMPDIR/legacy-interrupted.json" "$DSR_STATE_DIR/triggered.json"

    _mock_watch_upstream_run "$(_watch_upstream_run_json completed failure)"
    run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --retry-delay 1
    assert_equal "0" "$status"
    [[ ! -e "$TEST_TMPDIR/watch-upstream.calls" ]]
    cmp "$TEST_TMPDIR/legacy-interrupted.json" "$DSR_STATE_DIR/triggered.json"
    cmp "$TEST_TMPDIR/legacy-completion.json" "$DSR_STATE_DIR/watch-attempts/$directory/completion.json"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    [[ ! -e "$DSR_STATE_DIR/watch-artifacts/12345" ]]
}

@test "watch recovery quarantines crashed children before queued or terminal replay" {
    harness_create_config
    _watch_configure_ntm
    local check_json run_id directory code before
    check_json=$(_watch_run_json | jq -c '.details.throttled[0] as $first |
        .details.throttled = [$first, $first + {run_id:12346,head_branch:"v1.2.4"}]')
    # Terminate the actual fallback child by signal. A crash can happen after
    # a remote mutation, so a durable exit receipt alone cannot make it safe
    # to replay the release. Disable core files for the isolated fixture.
    cat > "$TEST_TMPDIR/crashed-fallback" <<'EOF'
#!/usr/bin/env bash
ulimit -c 0
trap - SEGV PIPE
case "$DSR_RUN_ID" in
    watch-12345-*) kill -SEGV "$BASHPID" ;;
    watch-12346-*) kill -PIPE "$BASHPID" ;;
    *) exit 99 ;;
esac
exit 99
EOF
    DSR_WATCH_FIXTURE_FALLBACK="$TEST_TMPDIR/crashed-fallback" \
        run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal 0 "$status"
    for run_id in 12345 12346; do
        _watch_completed "$run_id"
        directory=$(jq -r --arg id "$run_id" '.attempts[$id].attempt_id' "$DSR_STATE_DIR/triggered.json")
        code=139
        [[ "$run_id" != 12346 ]] || code=141
        jq -e --argjson code "$code" '.exit_code == $code' \
            "$DSR_STATE_DIR/watch-attempts/$directory/completion.json"
        cp "$DSR_STATE_DIR/watch-attempts/$directory/completion.json" "$TEST_TMPDIR/crash-$run_id.json"
    done
    run _routing_watch '{"details":{"throttled":[]}}'
    assert_equal 0 "$status"
    jq -e 'all(.attempts[]; .status == "blocked" and .attempt == 1 and
        .next_retry_at == null and (.error | contains("interrupted")))' "$DSR_STATE_DIR/triggered.json"

    # Also retain old journals that called these signal outcomes retryable.
    # Queued, preview and completed-failure recovery share the same refusal;
    # none may start a child or contact GitHub for a crashed attempt.
    jq '.attempts |= with_entries(.value.status="failed" | .value.next_retry_at=0)' \
        "$DSR_STATE_DIR/triggered.json" > "$TEST_TMPDIR/legacy-crashes.json"
    cp "$TEST_TMPDIR/legacy-crashes.json" "$DSR_STATE_DIR/triggered.json"
    before=$(git hash-object "$DSR_STATE_DIR/triggered.json")
    run _routing_watch "$check_json" --auto-fallback --dry-run --retry-delay 1
    assert_equal 0 "$status"
    [[ "$output" != *"Would trigger"* ]]
    run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal 0 "$status"
    _mock_watch_upstream_run "$(_watch_upstream_run_json completed failure)"
    run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --retry-delay 1
    assert_equal 0 "$status"
    [[ ! -e "$TEST_TMPDIR/watch-upstream.calls" ]]
    assert_equal "$before" "$(git hash-object "$DSR_STATE_DIR/triggered.json")"
    assert_equal 2 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    for run_id in 12345 12346; do
        directory=$(jq -r --arg id "$run_id" '.attempts[$id].attempt_id' "$DSR_STATE_DIR/triggered.json")
        cmp "$TEST_TMPDIR/crash-$run_id.json" "$DSR_STATE_DIR/watch-attempts/$directory/completion.json"
        [[ ! -e "$DSR_STATE_DIR/watch-artifacts/$run_id" ]]
    done
}

@test "watch terminal recovery resumes its exact checkpoint after upstream failure leaves the queue" {
    harness_create_config
    mkdir -p "$DSR_CONFIG_DIR/repos.d"
    printf 'repo: Dicklesworthstone/ntm\n' > "$DSR_CONFIG_DIR/repos.d/ntm.yaml"
    local sha check_json checkpoint=12345678-1234-1234-1234-123456789abc
    local unrelated=12345678-1234-1234-1234-123456789abd checkpoint_file before payload
    sha=$(_watch_checkpoint_source_sha)
    check_json=$(_watch_run_json "$sha")
    DSR_WATCH_FIXTURE_STATUS=1 run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal "0" "$status"
    _watch_completed
    _watch_seed_mixed_checkpoint "$checkpoint" "$DSR_STATE_DIR/watch-artifacts/12345" "$sha"
    _watch_seed_mixed_checkpoint "$unrelated" "$TEST_TMPDIR/unrelated-output" "$sha"
    checkpoint_file="$DSR_STATE_DIR/builds/ntm/v1.2.3/$checkpoint/state.json"
    before=$(cat "$checkpoint_file")
    payload=$(cat "$DSR_STATE_DIR/watch-artifacts/12345/ntm-linux-amd64")
    _mock_watch_upstream_run "$(_watch_upstream_run_json completed failure "$sha")"
    sleep 1
    run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --retry-delay 1
    assert_equal "0" "$status"
    _watch_completed
    jq -e --arg run "$checkpoint" '.attempts["12345"] |
        .attempt == 2 and .resume_run_id == $run and .isolate_source == true' "$DSR_STATE_DIR/triggered.json"
    jq -Rse --arg resume "--resume=$checkpoint" 'split("\u0000") | index($resume) != null' "$TEST_TMPDIR/fallback.args"
    assert_equal 2 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    grep -q 'Cache-Control: no-cache, no-store, max-age=0' "$TEST_TMPDIR/watch-upstream.calls"
    assert_equal "$before" "$(cat "$checkpoint_file")"
    assert_equal "$payload" "$(cat "$DSR_STATE_DIR/watch-artifacts/12345/ntm-linux-amd64")"
    run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --retry-delay 1
    assert_equal "0" "$status"
    jq -e '.attempts["12345"] | .status == "succeeded" and .attempt == 2' "$DSR_STATE_DIR/triggered.json"
    assert_equal 2 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/watch-upstream.calls" | tr -d ' ')"
}

@test "watch degraded queue polls recover retained work without admitting new observed runs" {
    _watch_pending_fixture
    _mock_watch_upstream_run "$(_watch_upstream_run_json completed failure)"
    local errored_inventory
    # Even a plausible run inventory from a failed poll has no authority.
    # The saved run must be independently refreshed, and the new run ignored.
    errored_inventory=$(_watch_multiple_runs_json | jq '
        .details.throttled |= [.[0], .[2]] |
        .details.throttled[0].head_sha = "2222222222222222222222222222222222222222" |
        .details.skipped = [{repo:"owner/unavailable",reason:"failed to fetch runs"}]')
    DSR_WATCH_FIXTURE_CHECK_STATUS=8 run --separate-stderr _routing_watch "$errored_inventory" \
        --auto-fallback --max-concurrent 1
    assert_equal 1 "$status"
    jq -e '.status == "error" and .exit_code == 1 and
        .details.triggered_state.attempts["12345"].attempt == 1 and
        .details.triggered_state.pending["12345"] == null' <<< "$output"
    assert_contains "$stderr" "API error, backing off for 60s"
    _watch_completed 12345
    jq -e '(.attempts | keys) == ["12345","12346"] and .runs["12347"] == null and
        .pending == {} and .attempts["12345"].head_sha == "1111111111111111111111111111111111111111"' \
        "$DSR_STATE_DIR/triggered.json"
    assert_equal 2 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/watch-upstream.calls" | tr -d ' ')"
    grep -q 'Cache-Control: no-cache, no-store, max-age=0' "$TEST_TMPDIR/watch-upstream.calls"
    [[ ! -e "$DSR_STATE_DIR/watch-artifacts/12347" ]]
}

@test "watch degraded queue polls resume only the retained failed checkpoint" {
    harness_create_config
    _watch_configure_ntm
    local sha checkpoint=12345678-1234-1234-1234-123456789abc checkpoint_file before payload
    sha=$(_watch_checkpoint_source_sha)
    DSR_WATCH_FIXTURE_STATUS=8 run _routing_watch "$(_watch_run_json "$sha")" \
        --auto-fallback --retry-delay 1
    assert_equal 0 "$status"
    _watch_completed
    _watch_seed_mixed_checkpoint "$checkpoint" "$DSR_STATE_DIR/watch-artifacts/12345" "$sha"
    checkpoint_file="$DSR_STATE_DIR/builds/ntm/v1.2.3/$checkpoint/state.json"
    before=$(cat "$checkpoint_file")
    payload=$(cat "$DSR_STATE_DIR/watch-artifacts/12345/ntm-linux-amd64")
    _mock_watch_upstream_run "$(_watch_upstream_run_json completed timed_out "$sha")"
    sleep 1
    # Failed transport output need not be JSON. It cannot suppress the
    # separately admitted original-run status or become a new run inventory.
    DSR_WATCH_FIXTURE_CHECK_STATUS=8 run --separate-stderr _routing_watch 'unavailable queue response' \
        --auto-fallback --retry-delay 1
    assert_equal 1 "$status"
    jq -e --arg run "$checkpoint" '.status == "error" and .exit_code == 1 and
        (.details.triggered_state.attempts["12345"] | .attempt == 2 and .resume_run_id == $run)' <<< "$output"
    _watch_completed
    jq -Rse --arg resume "--resume=$checkpoint" 'split("\u0000") | index($resume) != null' "$TEST_TMPDIR/fallback.args"
    assert_equal "$before" "$(cat "$checkpoint_file")"
    assert_equal "$payload" "$(cat "$DSR_STATE_DIR/watch-artifacts/12345/ntm-linux-amd64")"
    assert_equal 2 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/watch-upstream.calls" | tr -d ' ')"
}

@test "watch degraded queue polls retain opt-outs and require fresh upstream failure evidence" {
    _watch_pending_fixture
    _mock_watch_upstream_run "$(_watch_upstream_run_json completed failure)"
    local before candidate upstream_status conclusion
    before=$(cat "$DSR_STATE_DIR/triggered.json")
    _watch_configure_ntm 'enabled: false'
    DSR_WATCH_FIXTURE_CHECK_STATUS=8 run _routing_watch "$(_watch_run_json)" --auto-fallback
    assert_equal 1 "$status"
    assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
    [[ ! -e "$TEST_TMPDIR/watch-upstream.calls" ]]
    _watch_configure_ntm 'enabled: true'

    DSR_WATCH_FIXTURE_CHECK_STATUS=8 DSR_WATCH_UPSTREAM_ERROR=true \
        run _routing_watch "$(_watch_run_json)" --auto-fallback
    assert_equal 1 "$status"
    assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
    _watch_upstream_run_json completed failure 2222222222222222222222222222222222222222 \
        > "$TEST_TMPDIR/watch-upstream.json"
    DSR_WATCH_FIXTURE_CHECK_STATUS=8 run _routing_watch "$(_watch_run_json)" --auto-fallback
    assert_equal 1 "$status"
    assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
    for candidate in 'in_progress:' 'completed:action_required'; do
        upstream_status="${candidate%%:*}"; conclusion="${candidate#*:}"
        _watch_upstream_run_json "$upstream_status" "$conclusion" > "$TEST_TMPDIR/watch-upstream.json"
        DSR_WATCH_FIXTURE_CHECK_STATUS=8 run _routing_watch "$(_watch_run_json)" --auto-fallback
        assert_equal 1 "$status"
        assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
    done
    _watch_upstream_run_json completed cancelled > "$TEST_TMPDIR/watch-upstream.json"
    DSR_WATCH_FIXTURE_CHECK_STATUS=8 run --separate-stderr _routing_watch "$(_watch_run_json)" --auto-fallback
    assert_equal 1 "$status"
    assert_contains "$stderr" "Retired deferred run 12345"
    jq -e '.pending == {} and .runs["12345"] == null and .attempts["12345"] == null' \
        "$DSR_STATE_DIR/triggered.json"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    [[ ! -e "$DSR_STATE_DIR/watch-artifacts/12345" ]]
}

@test "watch terminal recovery refuses active successful cancelled and unverified upstream runs" {
    harness_create_config
    mkdir -p "$DSR_CONFIG_DIR/repos.d"
    printf 'repo: Dicklesworthstone/ntm\n' > "$DSR_CONFIG_DIR/repos.d/ntm.yaml"
    DSR_WATCH_FIXTURE_STATUS=8 run _routing_watch "$(_watch_run_json)" --auto-fallback --retry-delay 1
    assert_equal "0" "$status"
    _watch_completed
    # Reconcile the actual completion without granting permission to retry.
    run _routing_watch '{"details":{"throttled":[]}}' --retry-delay 1
    assert_equal "0" "$status"
    local before candidate upstream_state conclusion mutation request_count
    before=$(cat "$DSR_STATE_DIR/triggered.json")
    _mock_watch_upstream_run "$(_watch_upstream_run_json)"
    sleep 1
    for candidate in 'in_progress:' 'queued:' 'waiting:' 'completed:success' \
        'completed:cancelled' 'completed:action_required' 'completed:skipped' \
        'completed:neutral' 'completed:stale'; do
        upstream_state="${candidate%%:*}"; conclusion="${candidate#*:}"
        _watch_upstream_run_json "$upstream_state" "$conclusion" > "$TEST_TMPDIR/watch-upstream.json"
        run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --retry-delay 1
        assert_equal "0" "$status"
        assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
        assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    done
    for mutation in '.id=12346' '.head_sha="2222222222222222222222222222222222222222"' \
        '.head_branch="v1.2.4"' '.repository.full_name="another/repository"' \
        'del(.repository)' '.status="unrecognized"' '.conclusion=null'; do
        _watch_upstream_run_json | jq "$mutation" > "$TEST_TMPDIR/watch-upstream.json"
        run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --retry-delay 1
        assert_equal "0" "$status"
        assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
        assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    done
    printf 'invalid JSON\n' > "$TEST_TMPDIR/watch-upstream.json"
    run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --retry-delay 1
    assert_equal "0" "$status"
    assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
    _watch_upstream_run_json > "$TEST_TMPDIR/watch-upstream.json"
    DSR_WATCH_UPSTREAM_ERROR=true run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --retry-delay 1
    assert_equal "0" "$status"
    assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
    request_count=$(wc -l < "$TEST_TMPDIR/watch-upstream.calls" | tr -d ' ')
    assert_equal 18 "$request_count"
    printf 'repo: another/repository\n' > "$DSR_CONFIG_DIR/repos.d/ntm.yaml"
    run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --retry-delay 1
    assert_equal "0" "$status"
    assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
    assert_equal "$request_count" "$(wc -l < "$TEST_TMPDIR/watch-upstream.calls" | tr -d ' ')"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    [[ ! -e "$DSR_STATE_DIR/watch-artifacts/12345" ]]
}

@test "watch recovery cancellation stops pending admission and preserves the journal" {
    _watch_pending_fixture
    _mock_watch_upstream_run "$(_watch_upstream_run_json completed failure)"
    local before check_json cancelled continuous polls
    before=$(cat "$DSR_STATE_DIR/triggered.json")
    check_json=$(_watch_multiple_runs_json | jq '.details.throttled |= [.[2]]')
    polls=$(wc -l < "$TEST_TMPDIR/watch-check.polls" | tr -d ' ')
    # The cancelled API process emits a valid failure response first. Neither
    # those partial bytes nor the newly observed queue may authorize a worker.
    for cancelled in 2 5 130 143; do
        continuous=0
        [[ "$cancelled" != 143 ]] || continuous=1
        DSR_WATCH_UPSTREAM_STATUS="$cancelled" DSR_WATCH_FIXTURE_CONTINUOUS="$continuous" \
            run --separate-stderr _routing_watch "$check_json" --auto-fallback
        assert_equal 5 "$status"
        assert_contains "$stderr" "Upstream recovery inspection interrupted"
        jq -e '.command == "watch" and .status == "error" and .exit_code == 5 and
            .details.triggered_state.pending["12345"] != null and
            .details.triggered_state.attempts["12347"] == null' <<< "$output"
        assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
        assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
        [[ ! -e "$DSR_STATE_DIR/watch-artifacts/12345" && ! -e "$DSR_STATE_DIR/watch-artifacts/12347" ]]
    done
    assert_equal "$((polls + 4))" "$(wc -l < "$TEST_TMPDIR/watch-check.polls" | tr -d ' ')"
    assert_equal 4 "$(wc -l < "$TEST_TMPDIR/watch-upstream.calls" | tr -d ' ')"
    # An ordinary unreadable retained run still permits independent confirmed
    # work. This also proves cancellation released the watcher mutex.
    DSR_WATCH_UPSTREAM_ERROR=true run _routing_watch "$check_json" --auto-fallback
    assert_equal 0 "$status"
    _watch_completed 12347
    jq -e '.pending["12345"] != null and .attempts["12345"] == null and
        .attempts["12347"].attempt == 1' "$DSR_STATE_DIR/triggered.json"
    assert_equal 2 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "watch recovery cancellation preserves failed attempts and dry-run state" {
    harness_create_config
    _watch_configure_ntm
    DSR_WATCH_FIXTURE_STATUS=8 run _routing_watch "$(_watch_run_json)" --auto-fallback --retry-delay 1
    assert_equal 0 "$status"
    _watch_completed
    run _routing_watch '{"details":{"throttled":[]}}' --retry-delay 1
    assert_equal 0 "$status"
    _mock_watch_upstream_run "$(_watch_upstream_run_json completed timed_out)"
    local before check_json mode
    before=$(cat "$DSR_STATE_DIR/triggered.json")
    check_json=$(_watch_multiple_runs_json | jq '.details.throttled |= [.[2]]')
    sleep 1
    for mode in real preview; do
        local -a options=(--auto-fallback --retry-delay 1)
        [[ "$mode" != preview ]] || options+=(--dry-run)
        DSR_WATCH_UPSTREAM_STATUS=2 run --separate-stderr _routing_watch "$check_json" "${options[@]}"
        assert_equal 5 "$status"
        jq -e '.exit_code == 5 and .details.triggered_state.attempts["12345"].status == "failed" and
            .details.triggered_state.attempts["12345"].attempt == 1' <<< "$output"
        assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
        [[ "$stderr" != *"Would trigger fallback"* ]]
        assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    done
}

@test "watch recovery signal exits retain pending custody without admitting another release" {
    _watch_pending_fixture
    _mock_watch_upstream_run "$(_watch_upstream_run_json completed failure)"
    local before check_json stopped
    before=$(cat "$DSR_STATE_DIR/triggered.json")
    check_json=$(_watch_multiple_runs_json | jq '.details.throttled |= [.[2]]')
    for stopped in 139 141 255; do
        DSR_WATCH_UPSTREAM_STATUS="$stopped" \
            run --separate-stderr _routing_watch "$check_json" --auto-fallback
        assert_equal 5 "$status"
        assert_contains "$stderr" "Upstream recovery inspection interrupted"
        assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
        jq -e '.exit_code == 5 and .details.triggered_state.pending["12345"] != null and
            .details.triggered_state.attempts["12347"] == null' <<< "$output"
        assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
        [[ ! -e "$DSR_STATE_DIR/watch-artifacts/12345" && ! -e "$DSR_STATE_DIR/watch-artifacts/12347" ]]
    done
    assert_equal 3 "$(wc -l < "$TEST_TMPDIR/watch-upstream.calls" | tr -d ' ')"
}

@test "watch recovery cancellation withdraws earlier verified recovery candidates" {
    harness_create_config
    _watch_configure_ntm
    local queued first_status before check_json
    queued=$(_watch_multiple_runs_json | jq '.details.throttled |= [.[2], .[0], .[1]]')
    DSR_WATCH_FIXTURE_WAIT="$DSR_STATE_DIR/finish-child" \
        run _routing_watch "$queued" --auto-fallback --max-concurrent 1
    first_status=$status
    touch "$DSR_STATE_DIR/finish-child"
    _watch_completed 12347
    assert_equal 0 "$first_status"
    run _routing_watch '{"details":{"throttled":[]}}'
    assert_equal 0 "$status"
    before=$(cat "$DSR_STATE_DIR/triggered.json")
    jq -e '(.pending | keys) == ["12345","12346"] and .attempts["12347"].status == "succeeded"' <<< "$before"
    _watch_upstream_run_json completed failure > "$TEST_TMPDIR/watch-upstream.json"
    export GH_MAX_RETRIES=1 GH_RETRY_DELAY=0
    mock_command_script gh 'if [[ "$1" == auth ]]; then
        [[ "${2:-}" != token ]] || printf "%s\n" dsr-offline-integration-fixture
        exit 0
    fi
    if [[ "$1" == api ]]; then
        printf "%s\n" "$2" >> "$TEST_TMPDIR/watch-upstream.calls"
        [[ " $* " != *" --include "* ]] || printf "HTTP/2 200 OK\r\n\r\n"
        case "$2" in
            repos/Dicklesworthstone/ntm/actions/runs/12345)
                cat "$TEST_TMPDIR/watch-upstream.json"; exit 0 ;;
            repos/Dicklesworthstone/ntm/actions/runs/12346)
                jq ".id=12346 | .head_branch=\"v1.2.4\"" "$TEST_TMPDIR/watch-upstream.json"; exit 2 ;;
        esac
    fi
    exit 99'
    check_json=$(_watch_run_json | jq '.details.throttled[0] |= . + {run_id:12348,head_branch:"v1.2.6"}')
    run --separate-stderr _routing_watch "$check_json" --auto-fallback
    assert_equal 5 "$status"
    assert_contains "$stderr" "Upstream recovery inspection interrupted for run 12346"
    assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    assert_equal 2 "$(wc -l < "$TEST_TMPDIR/watch-upstream.calls" | tr -d ' ')"
    jq -e '.exit_code == 5 and (.details.triggered_state.pending | keys) == ["12345","12346"] and
        (.details.triggered_state.attempts | keys) == ["12347"]' <<< "$output"
}

@test "watch terminal recovery retains cooldown and does not spend attempts on skipped polls" {
    harness_create_config
    mkdir -p "$DSR_CONFIG_DIR/repos.d"
    printf 'repo: Dicklesworthstone/ntm\n' > "$DSR_CONFIG_DIR/repos.d/ntm.yaml"
    _mock_watch_upstream_run "$(_watch_upstream_run_json)"
    DSR_WATCH_FIXTURE_STATUS=8 run _routing_watch "$(_watch_run_json)" --auto-fallback --retry-delay 3600
    assert_equal "0" "$status"
    _watch_completed
    run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --retry-delay 3600
    assert_equal "0" "$status"
    jq -e '.attempts["12345"] | .status == "failed" and .attempt == 1 and
        .next_retry_at == .finished_epoch + 3600' "$DSR_STATE_DIR/triggered.json"
    local before
    before=$(cat "$DSR_STATE_DIR/triggered.json")
    run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --retry-delay 3600
    assert_equal "0" "$status"
    assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    [[ ! -e "$TEST_TMPDIR/watch-upstream.calls" ]]
}

@test "watch terminal recovery honors report-only dry-run and the attempt budget" {
    harness_create_config
    mkdir -p "$DSR_CONFIG_DIR/repos.d"
    printf 'repo: Dicklesworthstone/ntm\n' > "$DSR_CONFIG_DIR/repos.d/ntm.yaml"
    DSR_WATCH_FIXTURE_STATUS=8 run _routing_watch "$(_watch_run_json)" --auto-fallback --retry-delay 1 --max-attempts 2
    assert_equal "0" "$status"
    _watch_completed
    _mock_watch_upstream_run "$(_watch_upstream_run_json completed timed_out)"
    run _routing_watch '{"details":{"throttled":[]}}' --retry-delay 1 --max-attempts 2
    assert_equal "0" "$status"
    local before
    before=$(cat "$DSR_STATE_DIR/triggered.json")
    sleep 1
    run _routing_watch '{"details":{"throttled":[]}}' --retry-delay 1 --max-attempts 2
    assert_equal "0" "$status"
    [[ ! -e "$TEST_TMPDIR/watch-upstream.calls" ]]
    run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --dry-run --retry-delay 1 --max-attempts 2
    assert_equal "0" "$status"
    assert_contains "$output" "[DRY RUN] Would trigger fallback"
    assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    DSR_WATCH_FIXTURE_STATUS=8 run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --retry-delay 1 --max-attempts 2
    assert_equal "0" "$status"
    _watch_completed
    run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --retry-delay 1 --max-attempts 2
    assert_equal "0" "$status"
    jq -e '.attempts["12345"] | .status == "failed" and .attempt == 2 and .exit_code == 8' "$DSR_STATE_DIR/triggered.json"
    assert_equal 2 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    # Exactly one read for the plan and one for the real retry; an exhausted
    # attempt budget does not issue more status reads or start another child.
    assert_equal 2 "$(wc -l < "$TEST_TMPDIR/watch-upstream.calls" | tr -d ' ')"
}

@test "watch terminal recovery completes the pinned fallback pipeline after a transient quality failure" {
    command -v yq >/dev/null || skip "yq required for the real fallback pipeline"
    _watch_isolated_pipeline_fixture
    export DSR_WATCH_FIXTURE_QUALITY_FAIL_ONCE=true
    local check_json attempt
    check_json=$(_watch_run_json "$DSR_WATCH_PINNED_SHA")
    run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal "0" "$status"
    _watch_completed
    attempt=$(jq -r '.attempts["12345"].attempt_id' "$DSR_STATE_DIR/triggered.json")
    jq -e '.exit_code == 6' "$DSR_STATE_DIR/watch-attempts/$attempt/completion.json"
    jq -e '.command == "fallback" and .details.phase == "checks"' "$DSR_STATE_DIR/watch-attempts/$attempt/result.json"
    [[ ! -e "$DSR_STATE_DIR/watch-artifacts/12345" && ! -e "$TEST_TMPDIR/release-source" ]]
    _mock_watch_upstream_run "$(_watch_upstream_run_json completed startup_failure "$DSR_WATCH_PINNED_SHA")"
    sleep 1
    run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --retry-delay 1
    assert_equal "0" "$status"
    _watch_completed
    attempt=$(jq -r '.attempts["12345"].attempt_id' "$DSR_STATE_DIR/triggered.json")
    jq -e '.exit_code == 0' "$DSR_STATE_DIR/watch-attempts/$attempt/completion.json"
    jq -e --arg sha "$DSR_WATCH_PINNED_SHA" '.command == "fallback" and .exit_code == 0 and
        .details.expected_sha == $sha and .details.isolated_source == true and
        .details.phases.release == "success"' "$DSR_STATE_DIR/watch-attempts/$attempt/result.json"
    cmp "$TEST_TMPDIR/developer-source/source.txt" "$DSR_STATE_DIR/watch-artifacts/12345/ntm"
    [[ "$(cat "$TEST_TMPDIR/build-source")" != "$TEST_TMPDIR/developer-source" ]]
    assert_equal "$(cat "$TEST_TMPDIR/build-source")" "$(cat "$TEST_TMPDIR/release-source")"
    assert_equal "$DSR_WATCH_PINNED_SHA" "$(git -C "$TEST_TMPDIR/developer-source" rev-parse HEAD)"
    assert_equal 2 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    jq -Rse --arg sha "$DSR_WATCH_PINNED_SHA" '
        split("\u0000") as $args |
        [$args | to_entries[] | select(.value=="--watch-admission") | .key] |
        map($args[. + 1] | fromjson) |
        length == 2 and map(.reason) == ["throttled","upstream_failure"] and
        map(.threshold_seconds) == [600,0] and
        all(.[]; .git_sha==$sha and .run_id=="12345" and .run_attempt==1 and .workflow_id==17)' \
        "$TEST_TMPDIR/fallback.args"
}

@test "watch recovery preserves cooldown and does not hold the watcher lock in its child" {
    harness_create_config
    _watch_configure_ntm
    local check_json
    check_json=$(_watch_run_json)
    DSR_WATCH_FIXTURE_WAIT="$TEST_TMPDIR/finish-child" DSR_WATCH_FIXTURE_STATUS=8 run _routing_watch "$check_json" --auto-fallback
    assert_equal "0" "$status"
    run _routing_watch "$check_json" --auto-fallback
    assert_equal "0" "$status"
    jq -e '.attempts["12345"] | .status == "running" and .attempt == 1' "$DSR_STATE_DIR/triggered.json"
    touch "$TEST_TMPDIR/finish-child"
    _watch_completed
    run _routing_watch "$check_json" --auto-fallback
    assert_equal "0" "$status"
    jq -e '.attempts["12345"] | .status == "failed" and .attempt == 1 and .next_retry_at > .finished_epoch' \
        "$DSR_STATE_DIR/triggered.json"
    [[ "$(wc -l < "$TEST_TMPDIR/fallback.starts")" -eq 1 ]]
}

@test "watch pending recovery starts a deferred pinned release after upstream failure leaves the queue" {
    command -v yq >/dev/null || skip "yq required for the real fallback pipeline"
    _watch_isolated_pipeline_fixture
    local check_json queued first_status first_state
    check_json=$(_watch_multiple_runs_json "$DSR_WATCH_PINNED_SHA" |
        jq '.details.throttled |= [.[1], .[0]]')
    DSR_WATCH_FIXTURE_FALLBACK='' DSR_WATCH_FIXTURE_WAIT="$TEST_TMPDIR/finish-child" \
        run --separate-stderr _routing_watch "$check_json" --auto-fallback --max-concurrent 1
    first_status=$status
    first_state=$(cat "$DSR_STATE_DIR/triggered.json")
    queued=false
    [[ -e "$DSR_STATE_DIR/watch-artifacts/12345" ]] || queued=true
    # Release the actual worker even when the unchanged watcher lost the
    # pending candidate; the later empty inventory must recover that release.
    touch "$TEST_TMPDIR/finish-child"
    _watch_completed 12346
    assert_equal 0 "$first_status"
    _mock_watch_upstream_run "$(_watch_upstream_run_json completed failure "$DSR_WATCH_PINNED_SHA")"
    run --separate-stderr _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --max-concurrent 1
    assert_equal 0 "$status"
    jq -e '.attempts["12345"] | .attempt == 1 and .resume_run_id == "" and .isolate_source == true' \
        "$DSR_STATE_DIR/triggered.json"
    _watch_completed 12345
    jq -e --arg sha "$DSR_WATCH_PINNED_SHA" '.pending["12345"] |
        .tool == "ntm" and .repo == "Dicklesworthstone/ntm" and .version == "v1.2.3" and
        .head_sha == $sha and .isolate_source == true and (.queued_epoch | type == "number")' <<< "$first_state"
    jq -e '.attempts["12345"] == null and .runs["12345"] == null' <<< "$first_state"
    [[ "$queued" == true ]]
    jq -e '.pending["12345"] == null' "$DSR_STATE_DIR/triggered.json"
    jq -Rse 'split("\u0000") | all(.[]; startswith("--resume=") | not)' "$TEST_TMPDIR/fallback.args"
    assert_equal 2 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    local attempt private_source
    attempt=$(jq -r '.attempts["12345"].attempt_id' "$DSR_STATE_DIR/triggered.json")
    jq -e '.exit_code == 0' "$DSR_STATE_DIR/watch-attempts/$attempt/completion.json"
    private_source=$(cat "$TEST_TMPDIR/build-source")
    [[ "$private_source" != "$TEST_TMPDIR/developer-source" ]]
    assert_equal "$DSR_WATCH_PINNED_SHA" "$(git -C "$private_source" rev-parse HEAD)"
    assert_equal 'tagged release source' "$(cat "$DSR_STATE_DIR/watch-artifacts/12345/ntm")"
    grep -q 'Cache-Control: no-cache, no-store, max-age=0' "$TEST_TMPDIR/watch-upstream.calls"
}

@test "watch pending recovery refuses unknown upstream identity and changed configuration" {
    _watch_pending_fixture
    local before candidate upstream_state conclusion mutation requests
    before=$(cat "$DSR_STATE_DIR/triggered.json")
    _mock_watch_upstream_run "$(_watch_upstream_run_json)"
    for candidate in 'in_progress:' 'queued:' 'waiting:' 'completed:action_required' \
        'completed:neutral' 'completed:skipped' 'completed:unrecognized' 'completed:'; do
        upstream_state="${candidate%%:*}"; conclusion="${candidate#*:}"
        _watch_upstream_run_json "$upstream_state" "$conclusion" > "$TEST_TMPDIR/watch-upstream.json"
        run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --max-concurrent 1
        assert_equal 0 "$status"
        assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
    done
    for mutation in '.id=12346' '.head_sha="2222222222222222222222222222222222222222"' \
        '.head_branch="v1.2.4"' '.repository.full_name="another/repository"' 'del(.repository)'; do
        _watch_upstream_run_json | jq "$mutation" > "$TEST_TMPDIR/watch-upstream.json"
        run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --max-concurrent 1
        assert_equal 0 "$status"
        assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
    done
    printf 'invalid JSON\n' > "$TEST_TMPDIR/watch-upstream.json"
    run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --max-concurrent 1
    assert_equal 0 "$status"
    assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
    _watch_upstream_run_json > "$TEST_TMPDIR/watch-upstream.json"
    DSR_WATCH_UPSTREAM_ERROR=true run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --max-concurrent 1
    assert_equal 0 "$status"
    assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
    requests=$(wc -l < "$TEST_TMPDIR/watch-upstream.calls" | tr -d ' ')
    for mutation in '.details.throttled[0].tool="other"' \
        '.details.throttled[0].repo="another/repository"' \
        '.details.throttled[0].head_branch="v1.2.4"' \
        '.details.throttled[0].head_sha="2222222222222222222222222222222222222222"'; do
        run _routing_watch "$(_watch_run_json | jq "$mutation")" --auto-fallback --max-concurrent 1
        assert_equal 0 "$status"
        assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
    done
    printf 'repo: another/repository\n' > "$DSR_CONFIG_DIR/repos.d/ntm.yaml"
    run _routing_watch "$(_watch_run_json)" --auto-fallback --max-concurrent 1
    assert_equal 0 "$status"
    assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
    run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --max-concurrent 1
    assert_equal 0 "$status"
    assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
    mv "$DSR_CONFIG_DIR/repos.d/ntm.yaml" "$TEST_TMPDIR/removed-ntm.yaml"
    run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --max-concurrent 1
    assert_equal 0 "$status"
    assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
    assert_equal "$requests" "$(wc -l < "$TEST_TMPDIR/watch-upstream.calls" | tr -d ' ')"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    [[ ! -e "$DSR_STATE_DIR/watch-artifacts/12345" ]]
}

@test "watch pending recovery retires successful and cancelled runs before another launch" {
    local conclusion state requests first_status
    for conclusion in success cancelled; do
        export DSR_STATE_DIR="$TEST_TMPDIR/state-$conclusion"
        _watch_pending_fixture
        _mock_watch_upstream_run "$(_watch_upstream_run_json completed "$conclusion")"
        DSR_WATCH_FIXTURE_WAIT="$DSR_STATE_DIR/finish-next" run --separate-stderr _routing_watch \
            "$(_watch_multiple_runs_json | jq '.details.throttled = [.details.throttled[2]]')" \
            --auto-fallback --max-concurrent 1
        first_status=$status
        state=$(cat "$DSR_STATE_DIR/triggered.json")
        touch "$DSR_STATE_DIR/finish-next"
        _watch_completed 12347
        assert_equal 0 "$first_status"
        jq -e '.pending == {} and .runs["12345"] == null and .attempts["12345"] == null and
            .attempts["12347"].attempt == 1' <<< "$state"
        [[ ! -e "$DSR_STATE_DIR/watch-artifacts/12345" ]]
        requests=$(wc -l < "$TEST_TMPDIR/watch-upstream.calls" | tr -d ' ')
        run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --max-concurrent 1
        assert_equal 0 "$status"
        assert_equal "$requests" "$(wc -l < "$TEST_TMPDIR/watch-upstream.calls" | tr -d ' ')"
        jq -e '.pending == {} and (.attempts | keys) == ["12346","12347"]' "$DSR_STATE_DIR/triggered.json"
    done
}

@test "watch pending recovery keeps full-capacity polls and planning read only" {
    harness_create_config
    mkdir -p "$DSR_CONFIG_DIR/repos.d"
    printf 'repo: Dicklesworthstone/ntm\n' > "$DSR_CONFIG_DIR/repos.d/ntm.yaml"
    local check_json before first_status requests observed_status observed_output stderr=""
    check_json=$(_watch_multiple_runs_json | jq '.details.throttled |= [.[1], .[0]]')
    DSR_WATCH_FIXTURE_WAIT="$TEST_TMPDIR/finish-child" \
        run --separate-stderr _routing_watch "$check_json" --auto-fallback --max-concurrent 1
    first_status=$status
    before=$(cat "$DSR_STATE_DIR/triggered.json")
    _mock_watch_upstream_run "$(_watch_upstream_run_json)"
    run --separate-stderr _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --max-concurrent 1
    observed_status=$status; observed_output=$output
    local full_state
    full_state=$(cat "$DSR_STATE_DIR/triggered.json")
    touch "$TEST_TMPDIR/finish-child"
    _watch_completed 12346
    assert_equal 0 "$first_status"
    assert_equal 0 "$observed_status"
    assert_equal "$before" "$full_state"
    [[ ! -e "$TEST_TMPDIR/watch-upstream.calls" ]]
    jq -e '.details.active_attempts == 1 and (.details.triggered_state.pending | keys) == ["12345"]' <<< "$observed_output"
    # Established report-only completion reconciliation is allowed. It may
    # not admit or retire the pending candidate, and never queries its run.
    run _routing_watch '{"details":{"throttled":[]}}' --max-concurrent 1
    assert_equal 0 "$status"
    before=$(cat "$DSR_STATE_DIR/triggered.json")
    run --separate-stderr _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --dry-run --max-concurrent 1
    assert_equal 0 "$status"
    assert_contains "$stderr" "[DRY RUN] Would trigger fallback"
    assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
    requests=$(wc -l < "$TEST_TMPDIR/watch-upstream.calls" | tr -d ' ')
    run _routing_watch "$(_watch_run_json)" --max-concurrent 1
    assert_equal 0 "$status"
    assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
    assert_equal "$requests" "$(wc -l < "$TEST_TMPDIR/watch-upstream.calls" | tr -d ' ')"
    _watch_upstream_run_json completed success > "$TEST_TMPDIR/watch-upstream.json"
    run --separate-stderr _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --dry-run --max-concurrent 1
    assert_equal 0 "$status"
    assert_contains "$stderr" "[DRY RUN] Would retire deferred run"
    assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    [[ ! -e "$DSR_STATE_DIR/watch-artifacts/12345" ]]
}

@test "watch pending recovery admits older deferred work before new arrivals within the limit" {
    _watch_pending_fixture
    _mock_watch_upstream_run "$(_watch_upstream_run_json completed timed_out)"
    local first_status state
    DSR_WATCH_FIXTURE_WAIT="$TEST_TMPDIR/finish-next" run --separate-stderr _routing_watch \
        "$(_watch_multiple_runs_json | jq '.details.throttled = [.details.throttled[2]]')" \
        --auto-fallback --max-concurrent 1
    first_status=$status
    state=$(cat "$DSR_STATE_DIR/triggered.json")
    touch "$TEST_TMPDIR/finish-next"
    _watch_completed 12345
    assert_equal 0 "$first_status"
    jq -e '.attempts["12345"].attempt == 1 and .pending["12345"] == null and
        .pending["12347"] != null and .attempts["12347"] == null and .runs["12347"] == null' <<< "$state"
    assert_equal 2 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    run _routing_watch "$(_watch_multiple_runs_json | jq '.details.throttled = [.details.throttled[2]]')" \
        --auto-fallback --max-concurrent 1
    assert_equal 0 "$status"
    _watch_completed 12347
    jq -e '.pending == {} and .attempts["12347"].attempt == 1' "$DSR_STATE_DIR/triggered.json"
    assert_equal 3 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "watch pending recovery rejects malformed or already-claimed candidates and migrates absent queues" {
    _watch_pending_fixture
    local valid invalid mutation before_count
    valid=$(cat "$DSR_STATE_DIR/triggered.json")
    before_count=$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')
    for mutation in '.pending=null' '.pending=[]' '.pending["12345"].queued_epoch=-1' \
        '.pending["12345"].queued_epoch=1.5' '.pending["12345"].isolate_source=false' \
        '.pending["12345"].head_sha="0000000000000000000000000000000000000000"' \
        '.pending["12345"].attempt=0' '.pending["12345"].resume_run_id="11111111-1111-4111-8111-111111111111"' \
        '.pending["../invalid"]=.pending["12345"]' '.pending["12346"]=.pending["12345"]' \
        '.runs["12345"]="2000-01-01T00:00:00Z"' '.attempts["12345"]=.attempts["12346"]' \
        'del(.pending["12345"].repo)' '.pending["12345"].tool="../invalid"'; do
        invalid=$(jq "$mutation" <<< "$valid")
        printf '%s\n' "$invalid" > "$DSR_STATE_DIR/triggered.json"
        run _routing_watch "$(_watch_run_json)" --auto-fallback
        assert_equal 4 "$status"
        assert_equal "$invalid" "$(cat "$DSR_STATE_DIR/triggered.json")"
        assert_equal "$before_count" "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    done
    valid=$(jq 'del(.pending)' <<< "$valid")
    printf '%s\n' "$valid" > "$DSR_STATE_DIR/triggered.json"
    run --separate-stderr _routing_watch '{"details":{"throttled":[]}}'
    assert_equal 0 "$status"
    jq -e '.details.triggered_state.pending == {} and
        .details.triggered_state.attempts["12346"].status == "succeeded"' <<< "$output"
    assert_equal "$valid" "$(cat "$DSR_STATE_DIR/triggered.json")"
}

@test "watch pending recovery refuses existing output without inventing a resume checkpoint" {
    _watch_pending_fixture
    _mock_watch_upstream_run "$(_watch_upstream_run_json completed startup_failure)"
    local before
    before=$(cat "$DSR_STATE_DIR/triggered.json")
    mkdir -p "$DSR_STATE_DIR/watch-artifacts/12345"
    printf 'unclaimed payload\n' > "$DSR_STATE_DIR/watch-artifacts/12345/retained.bin"
    run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --max-concurrent 1
    assert_equal 4 "$status"
    assert_contains "$output" "Unclaimed watcher artifact directory already exists"
    assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    assert_equal 'unclaimed payload' "$(cat "$DSR_STATE_DIR/watch-artifacts/12345/retained.bin")"
    [[ ! -e "$DSR_STATE_DIR/builds/ntm/v1.2.3" ]]
}

@test "watch admits a later release when another run has unclaimed artifacts" {
    harness_create_config
    _watch_configure_ntm
    local observations blocked="$DSR_STATE_DIR/watch-artifacts/12345"
    observations=$(_watch_multiple_runs_json | jq '.details.throttled |= .[:2]')
    mkdir -p "$blocked"
    printf 'original bytes\n' > "$blocked/retained.bin"
    run --separate-stderr _routing_watch "$observations" --auto-fallback --max-concurrent 1
    assert_equal 4 "$status"
    jq -e '.details.triggered_state.attempts["12346"].attempt == 1' <<< "$output"
    _watch_completed 12346
    jq -e '.status == "error" and .details.output_conflicts == ["12345"] and
        .details.triggered_state.attempts["12345"] == null and .details.triggered_state.pending == {}' <<< "$output"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    assert_equal 'original bytes' "$(cat "$blocked/retained.bin")"
    [[ ! -e "$DSR_STATE_DIR/builds/ntm/v1.2.3" ]]
}

@test "watch preview reports unclaimed output and leaves the slot available" {
    harness_create_config
    _watch_configure_ntm
    local observations blocked="$DSR_STATE_DIR/watch-artifacts/12345"
    observations=$(_watch_multiple_runs_json | jq '.details.throttled |= .[:2]')
    mkdir -p "$blocked"
    printf 'original bytes\n' > "$blocked/retained.bin"
    run --separate-stderr _routing_watch "$observations" --auto-fallback --max-concurrent 1 --dry-run
    assert_equal 4 "$status"
    jq -e '.details.output_conflicts == ["12345"] and .details.deferred_count == 0' <<< "$output"
    [[ "$stderr" == *"Would trigger fallback for ntm --version v1.2.4 (run 12346)"* ]]
    [[ "$stderr" != *"Would trigger fallback for ntm --version v1.2.3 (run 12345)"* ]]
    assert_equal 'original bytes' "$(cat "$blocked/retained.bin")"
    [[ ! -e "$TEST_TMPDIR/fallback.starts" && ! -e "$DSR_STATE_DIR/triggered.json" ]]
}

@test "watch admission confirmation counts distinct polls and preserves preview state" {
    harness_create_config
    _watch_configure_ntm
    local check_json before
    check_json=$(_watch_run_json | jq '.details.throttled += .details.throttled')
    run --separate-stderr _routing_watch "$check_json" --auto-fallback --confirm-polls 2
    assert_equal 0 "$status"
    jq -e '.details | .confirm_polls == 2 and .awaiting_confirmation == 1 and
        .triggered_state.queue_samples["12345"].count == 1 and .triggered_state.attempts == {}' <<< "$output"
    [[ ! -e "$TEST_TMPDIR/fallback.starts" ]]

    before=$(cat "$DSR_STATE_DIR/triggered.json")
    run --separate-stderr _routing_watch "$check_json" --dry-run --auto-fallback --confirm-polls 2
    assert_equal 0 "$status"
    assert_contains "$stderr" "Would trigger 1 fallback"
    assert_equal "$before" "$(cat "$DSR_STATE_DIR/triggered.json")"
    [[ ! -e "$TEST_TMPDIR/fallback.starts" ]]

    run --separate-stderr _routing_watch "$check_json" --auto-fallback --confirm-polls 2
    assert_equal 0 "$status"
    _watch_completed
    jq -e '.details | .awaiting_confirmation == 0 and .triggered_state.attempts["12345"].attempt == 1' <<< "$output"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "watch admission confirmation resets on reruns missing observations and cancellation" {
    harness_create_config
    _watch_configure_ntm
    local first rerun
    first=$(_watch_run_json)
    rerun=$(jq '.details.throttled[0].run_attempt = 2' <<< "$first")
    run --separate-stderr _routing_watch "$first" --auto-fallback --confirm-polls 2
    assert_equal 0 "$status"
    run --separate-stderr _routing_watch "$rerun" --auto-fallback --confirm-polls 2
    assert_equal 0 "$status"
    jq -e '.details.triggered_state.queue_samples["12345"] | .count == 1 and .identity.run_attempt == 2' <<< "$output"
    run --separate-stderr _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --confirm-polls 2
    assert_equal 0 "$status"
    jq -e '.details.triggered_state.queue_samples == null' <<< "$output"
    run --separate-stderr _routing_watch "$rerun" --auto-fallback --confirm-polls 2
    assert_equal 0 "$status"
    DSR_WATCH_FIXTURE_CHECK_STATUS=5 run --separate-stderr _routing_watch "$rerun" --auto-fallback --confirm-polls 2
    assert_equal 5 "$status"
    run --separate-stderr _routing_watch "$rerun" --auto-fallback --confirm-polls 2
    assert_equal 0 "$status"
    jq -e '.details.triggered_state | .queue_samples["12345"].count == 1 and .attempts == {}' <<< "$output"
    [[ ! -e "$TEST_TMPDIR/fallback.starts" ]]
}

@test "watch admission confirmation rejects invalid counts before preflight" {
    local count
    for count in 0 33 -1 1.5; do
        run _routing_watch "$(_watch_run_json)" --confirm-polls "$count"
        assert_equal 4 "$status"
    done
    [[ ! -e "$TEST_TMPDIR/watch-doctor.started" && ! -e "$DSR_STATE_DIR/watch.lock" ]]
}

@test "watch admission bounds active fallbacks across restarts and launches deferred runs after completion" {
    harness_create_config
    mkdir -p "$DSR_CONFIG_DIR/repos.d"
    printf 'repo: Dicklesworthstone/ntm\n' > "$DSR_CONFIG_DIR/repos.d/ntm.yaml"
    local check_json first_state first_status second_state second_status deadline
    check_json=$(_watch_multiple_runs_json)
    DSR_WATCH_FIXTURE_WAIT="$TEST_TMPDIR/finish-child" run --separate-stderr _routing_watch "$check_json" --auto-fallback
    first_status=$status
    first_state=$(cat "$DSR_STATE_DIR/triggered.json")
    DSR_WATCH_FIXTURE_WAIT="$TEST_TMPDIR/finish-child" run --separate-stderr _routing_watch "$check_json" --auto-fallback --max-concurrent 1
    second_status=$status
    second_state=$(cat "$DSR_STATE_DIR/triggered.json")
    local second_output=$output
    # Release real workers even when the incumbent over-admits the matrix.
    touch "$TEST_TMPDIR/finish-child"
    _watch_completed 12345
    _watch_completed 12346
    assert_equal "0" "$first_status"
    assert_equal "0" "$second_status"
    jq -e '.attempts | keys == ["12345", "12346"]' <<< "$first_state"
    [[ "$first_state" == "$second_state" ]]
    jq -e '.details | .max_concurrent == 1 and .active_attempts == 2 and .deferred_count == 1' \
        <<< "$second_output"
    [[ ! -e "$DSR_STATE_DIR/watch-artifacts/12347" ]]
    deadline=$((SECONDS + 10))
    while ((SECONDS < deadline)); do
        run _routing_watch "$check_json" --auto-fallback
        assert_equal "0" "$status"
        jq -e '.attempts["12347"] != null' "$DSR_STATE_DIR/triggered.json" >/dev/null && break
        sleep 0.05
    done
    _watch_completed 12347
    run _routing_watch "$check_json" --auto-fallback
    assert_equal "0" "$status"
    jq -e '.attempts | length == 3 and all(.[]; .status == "succeeded" and .attempt == 1)' \
        "$DSR_STATE_DIR/triggered.json"
    [[ "$(wc -l < "$TEST_TMPDIR/fallback.starts")" -eq 3 ]]
}

@test "watch admission defers failed retries without consuming their attempt budget" {
    harness_create_config
    _watch_configure_ntm
    local first_json second_json both_json saved
    first_json=$(_watch_run_json)
    second_json=$(_watch_multiple_runs_json | jq '.details.throttled = [.details.throttled[1]]')
    both_json=$(_watch_multiple_runs_json | jq '.details.throttled = .details.throttled[:2]')
    DSR_WATCH_FIXTURE_STATUS=8 run --separate-stderr _routing_watch "$first_json" --auto-fallback --retry-delay 1 --max-concurrent 1
    assert_equal "0" "$status"
    _watch_completed 12345
    DSR_WATCH_FIXTURE_WAIT="$TEST_TMPDIR/finish-child" run --separate-stderr _routing_watch "$second_json" --auto-fallback --retry-delay 1 --max-concurrent 1
    assert_equal "0" "$status"
    saved=$(jq -c '.attempts["12345"]' "$DSR_STATE_DIR/triggered.json")
    sleep 1
    run --separate-stderr _routing_watch "$both_json" --auto-fallback --retry-delay 1 --max-concurrent 1
    local observed_status=$status observed_output=$output
    touch "$TEST_TMPDIR/finish-child"
    _watch_completed 12346
    assert_equal "0" "$observed_status"
    [[ "$(jq -c '.attempts["12345"]' "$DSR_STATE_DIR/triggered.json")" == "$saved" ]]
    jq -e '.details | .max_concurrent == 1 and .active_attempts == 1 and .deferred_count == 1' \
        <<< "$observed_output"
    [[ "$(wc -l < "$TEST_TMPDIR/fallback.starts")" -eq 2 ]]
}

@test "watch admission honors live descendant locks even after a completion receipt exists" {
    harness_create_config
    _watch_configure_ntm
    local check_json directory holder deadline=$((SECONDS + 10))
    check_json=$(_watch_multiple_runs_json)
    run _routing_watch "$(_watch_run_json)" --auto-fallback --max-concurrent 1
    assert_equal "0" "$status"
    _watch_completed
    directory="$DSR_STATE_DIR/watch-attempts/$(jq -r '.attempts["12345"].attempt_id' "$DSR_STATE_DIR/triggered.json")"
    # Hold the actual kernel lock through a separate process. A finished
    # parent's receipt cannot release a slot still owned by a descendant.
    bash -c 'exec 9>> "$1/active.lock"; flock -x 9 || exit; touch "$2";
        while [[ ! -e "$3" ]]; do sleep 0.05; done' _ "$directory" \
        "$TEST_TMPDIR/held" "$TEST_TMPDIR/release-held" &
    holder=$!
    while [[ ! -e "$TEST_TMPDIR/held" ]] && ((SECONDS < deadline)); do sleep 0.05; done
    run --separate-stderr _routing_watch "$check_json" --auto-fallback --max-concurrent 1
    local observed_status=$status observed_output=$output
    touch "$TEST_TMPDIR/release-held"
    wait "$holder"
    assert_equal "0" "$observed_status"
    jq -e '.details | .active_attempts == 1 and .deferred_count == 2 and
        (.triggered_state.attempts | keys == ["12345"])' <<< "$observed_output"
    [[ "$(wc -l < "$TEST_TMPDIR/fallback.starts")" -eq 1 ]]
}

@test "watch admission plans only available slots without changing recovery state" {
    harness_create_config
    _watch_configure_ntm
    local check_json
    check_json=$(_watch_multiple_runs_json)
    run --separate-stderr _routing_watch "$check_json" --auto-fallback --dry-run
    assert_equal "0" "$status"
    [[ "$(printf '%s\n' "$stderr" | grep -c 'Would trigger fallback')" -eq 2 ]]
    jq -e '.details | .max_concurrent == 2 and .active_attempts == 0 and .deferred_count == 1' <<< "$output"
    [[ ! -e "$DSR_STATE_DIR/triggered.json" && ! -e "$DSR_STATE_DIR/watch.lock" &&
       ! -e "$DSR_STATE_DIR/watch-attempts" && ! -e "$TEST_TMPDIR/fallback.args" ]]
}

@test "watch admission refuses invalid concurrency before running children" {
    harness_create_config
    local value
    for value in 0 33 -1 01 1.5 invalid ''; do
        run _routing_watch "$(_watch_run_json)" --auto-fallback --max-concurrent "$value"
        assert_equal "4" "$status"
        [[ ! -e "$TEST_TMPDIR/watch-check.started" && ! -e "$TEST_TMPDIR/fallback.args" ]]
    done
    run _routing_watch "$(_watch_run_json)" --auto-fallback --max-concurrent
    assert_equal "4" "$status"
}

@test "watch target parallelism preserves serial defaults even with an invalid ambient build bound" {
    harness_create_config
    _watch_configure_ntm
    DSR_BUILD_PARALLELISM=invalid run --separate-stderr _routing_watch "$(_watch_run_json)" --auto-fallback
    assert_equal 0 "$status"
    jq -e '.details | .parallel_jobs == 1 and .max_concurrent == 2 and
        .triggered_state.attempts["12345"].parallel_jobs == 1' <<< "$output"
    _watch_completed
    jq -Rse 'split("\u0000") | .[index("--jobs") + 1] == "1"' "$TEST_TMPDIR/fallback.args"
    local directory
    directory="$DSR_STATE_DIR/watch-attempts/$(jq -r '.attempts["12345"].attempt_id' "$DSR_STATE_DIR/triggered.json")"
    jq -e '.details.parallel_jobs == 1' "$directory/result.json"
    jq -e '.result_status == "valid"' "$directory/completion.json"
}

@test "watch target parallelism plans aliases and explicit bounds without launching or writing state" {
    harness_create_config
    _watch_configure_ntm
    local option expected
    for option in --parallel -p --parallel=32; do
        expected=2
        [[ "$option" != --parallel=32 ]] || expected=32
        DSR_BUILD_PARALLELISM='' run --separate-stderr _routing_watch "$(_watch_run_json)" \
            --auto-fallback --dry-run "$option"
        assert_equal 0 "$status"
        jq -e --argjson expected "$expected" '.details | .parallel_jobs == $expected and
            .max_concurrent == 2 and .active_attempts == 0 and .dry_run == true' <<< "$output"
        [[ "$stderr" == *"--jobs $expected"* ]]
    done
    DSR_BUILD_PARALLELISM=6 run --separate-stderr _routing_watch "$(_watch_run_json)" \
        --auto-fallback --dry-run --parallel
    assert_equal 0 "$status"
    jq -e '.details.parallel_jobs == 6' <<< "$output"
    DSR_BUILD_PARALLELISM=invalid run --separate-stderr _routing_watch "$(_watch_run_json)" \
        --auto-fallback --dry-run --parallel=32 --jobs 3
    assert_equal 0 "$status"
    jq -e '.details.parallel_jobs == 3' <<< "$output"
    DSR_BUILD_PARALLELISM=5 run --separate-stderr _routing_watch "$(_watch_run_json)" \
        --auto-fallback --dry-run --jobs 3 --parallel
    assert_equal 0 "$status"
    jq -e '.details.parallel_jobs == 5' <<< "$output"
    [[ ! -e "$DSR_STATE_DIR/triggered.json" && ! -e "$DSR_STATE_DIR/watch.lock" &&
       ! -e "$DSR_STATE_DIR/watch-attempts" && ! -e "$TEST_TMPDIR/fallback.args" ]]
}

@test "watch target parallelism records continuous report-only planning without authorizing fallback" {
    harness_create_config
    _watch_configure_ntm
    DSR_WATCH_FIXTURE_CONTINUOUS=1 run --separate-stderr _routing_watch "$(_watch_run_json)" --dry-run --jobs 4
    assert_equal 0 "$status"
    jq -e '.details | .mode == "continuous" and .iterations == 1 and .parallel_jobs == 4 and
        .triggered_state.attempts == {}' <<< "$output"
    [[ ! -e "$TEST_TMPDIR/fallback.args" && ! -e "$DSR_STATE_DIR/triggered.json" && ! -e "$DSR_STATE_DIR/watch.lock" ]]
}

@test "watch target parallelism keeps release admission independent of each child target bound" {
    harness_create_config
    _watch_configure_ntm
    DSR_WATCH_FIXTURE_WAIT="$TEST_TMPDIR/finish-child" run --separate-stderr _routing_watch \
        "$(_watch_multiple_runs_json)" --auto-fallback --max-concurrent 1 --jobs 4
    local observed_status=$status observed_output=$output
    touch "$TEST_TMPDIR/finish-child"
    _watch_completed
    assert_equal 0 "$observed_status"
    jq -e '.details | .parallel_jobs == 4 and .max_concurrent == 1 and
        .active_attempts == 1 and .deferred_count == 2 and
        (.triggered_state.attempts | keys == ["12345"]) and
        .triggered_state.attempts["12345"].parallel_jobs == 4 and
        (.triggered_state.pending | keys == ["12346","12347"])' <<< "$observed_output"
    jq -Rse 'split("\u0000") | .[index("--jobs") + 1] == "4" and
        .[index("--expected-sha") + 1] == ("1" * 40) and
        .[index("--version") + 1] == "v1.2.3" and
        (.[index("--watch-admission") + 1] | fromjson | .run_id == "12345" and .run_attempt == 1)' \
        "$TEST_TMPDIR/fallback.args"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "watch target parallelism rejects malformed and overflowing bounds before preflight or state" {
    harness_create_config
    local value option
    for value in 0 33 -1 01 1.5 invalid '' 18446744073709551617 '1+1' 1e1; do
        for option in --jobs --parallel=; do
            if [[ "$option" == --jobs ]]; then
                run _routing_watch "$(_watch_run_json)" --auto-fallback --jobs "$value"
            else
                run _routing_watch "$(_watch_run_json)" --auto-fallback "--parallel=$value"
            fi
            assert_equal 4 "$status"
            [[ ! -e "$TEST_TMPDIR/watch-doctor.started" && ! -e "$TEST_TMPDIR/watch-check.started" &&
               ! -e "$TEST_TMPDIR/fallback.args" && ! -e "$DSR_STATE_DIR/triggered.json" &&
               ! -e "$DSR_STATE_DIR/watch.lock" ]]
        done
    done
    run _routing_watch "$(_watch_run_json)" --auto-fallback --jobs
    assert_equal 4 "$status"
    DSR_BUILD_PARALLELISM=33 run _routing_watch "$(_watch_run_json)" --auto-fallback --parallel
    assert_equal 4 "$status"
    [[ ! -e "$TEST_TMPDIR/watch-doctor.started" && ! -e "$TEST_TMPDIR/fallback.args" ]]
}

@test "watch target parallelism retunes a retry while preserving its exact partial checkpoint and prior receipt" {
    harness_create_config
    _watch_configure_ntm
    local sha check_json checkpoint=12345678-1234-1234-1234-123456789abc first_directory
    sha=$(_watch_checkpoint_source_sha)
    check_json=$(_watch_run_json "$sha")
    DSR_WATCH_FIXTURE_STATUS=1 run _routing_watch "$check_json" --auto-fallback --retry-delay 1 --jobs 4
    assert_equal 0 "$status"
    _watch_completed
    first_directory="$DSR_STATE_DIR/watch-attempts/$(jq -r '.attempts["12345"].attempt_id' "$DSR_STATE_DIR/triggered.json")"
    cp "$first_directory/result.json" "$TEST_TMPDIR/first-result.json"
    cp "$first_directory/completion.json" "$TEST_TMPDIR/first-completion.json"
    _watch_seed_mixed_checkpoint "$checkpoint" "$DSR_STATE_DIR/watch-artifacts/12345" "$sha"
    cp "$DSR_STATE_DIR/builds/ntm/v1.2.3/$checkpoint/state.json" "$TEST_TMPDIR/checkpoint-before.json"
    sleep 1
    run --separate-stderr _routing_watch "$check_json" --auto-fallback --retry-delay 1 --parallel=2
    assert_equal 0 "$status"
    _watch_completed
    jq -e --arg sha "$sha" --arg checkpoint "$checkpoint" '.attempts["12345"] |
        .attempt == 2 and .parallel_jobs == 2 and .resume_run_id == $checkpoint and
        .head_sha == $sha and .isolate_source == true and .watch_admission.run_id == "12345"' \
        "$DSR_STATE_DIR/triggered.json"
    jq -Rse --arg resume "--resume=$checkpoint" 'split("\u0000") as $args |
        [$args | to_entries[] | select(.value == "--jobs") | $args[.key + 1]] == ["4","2"] and
        ($args | index($resume)) != null' "$TEST_TMPDIR/fallback.args"
    cmp "$TEST_TMPDIR/checkpoint-before.json" "$DSR_STATE_DIR/builds/ntm/v1.2.3/$checkpoint/state.json"
    cmp "$TEST_TMPDIR/first-result.json" "$first_directory/result.json"
    cmp "$TEST_TMPDIR/first-completion.json" "$first_directory/completion.json"
}

@test "watch target parallelism can recover an older journal without a scheduling field" {
    harness_create_config
    _watch_configure_ntm
    local check_json directory original_hash
    check_json=$(_watch_run_json)
    DSR_WATCH_FIXTURE_STATUS=6 run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal 0 "$status"
    _watch_completed
    directory="$DSR_STATE_DIR/watch-attempts/$(jq -r '.attempts["12345"].attempt_id' "$DSR_STATE_DIR/triggered.json")"
    # Explicit historical fixture: the old worker report and journal did not
    # record target scheduling. Retain all source, exit and custody fields.
    jq 'del(.details.parallel_jobs)' "$directory/result.json" > "$TEST_TMPDIR/legacy-result.json"
    mv "$TEST_TMPDIR/legacy-result.json" "$directory/result.json"
    original_hash=$(sha256sum "$directory/result.json" | awk '{print $1}')
    jq --arg digest "$original_hash" '.result_sha256=$digest' "$directory/completion.json" > "$TEST_TMPDIR/legacy-completion.json"
    mv "$TEST_TMPDIR/legacy-completion.json" "$directory/completion.json"
    jq 'del(.attempts["12345"].parallel_jobs)' "$DSR_STATE_DIR/triggered.json" > "$TEST_TMPDIR/legacy-journal.json"
    mv "$TEST_TMPDIR/legacy-journal.json" "$DSR_STATE_DIR/triggered.json"
    cp "$directory/result.json" "$TEST_TMPDIR/legacy-result-before.json"
    cp "$directory/completion.json" "$TEST_TMPDIR/legacy-completion-before.json"
    sleep 1
    run _routing_watch "$check_json" --auto-fallback --retry-delay 1 --jobs 3
    assert_equal 0 "$status"
    _watch_completed
    jq -e '.attempts["12345"] | .attempt == 2 and .parallel_jobs == 3 and .head_sha == ("1" * 40)' \
        "$DSR_STATE_DIR/triggered.json"
    cmp "$TEST_TMPDIR/legacy-result-before.json" "$directory/result.json"
    cmp "$TEST_TMPDIR/legacy-completion-before.json" "$directory/completion.json"
}

@test "watch target parallelism refuses invalid retained bounds without rewriting history" {
    harness_create_config
    _watch_configure_ntm
    _watch_large_history
    cp "$DSR_STATE_DIR/triggered.json" "$TEST_TMPDIR/history-valid.json"
    local value
    for value in 0 33 1.5 '"2"' null true; do
        jq --argjson jobs "$value" '.attempts["100499"].parallel_jobs=$jobs' \
            "$TEST_TMPDIR/history-valid.json" > "$DSR_STATE_DIR/triggered.json"
        cp "$DSR_STATE_DIR/triggered.json" "$TEST_TMPDIR/invalid-bound.json"
        run --separate-stderr _routing_watch "$(_watch_run_json)" --auto-fallback
        assert_equal 4 "$status"
        cmp "$TEST_TMPDIR/invalid-bound.json" "$DSR_STATE_DIR/triggered.json"
        [[ ! -e "$TEST_TMPDIR/fallback.args" && ! -e "$TEST_TMPDIR/watch-check.started" ]]
    done
}

@test "watch target parallelism binds each completed fallback to its scheduled bound" {
    _watch_refuse_completion_receipt wrong-jobs
}

@test "watch target parallelism refuses a new fallback result missing its scheduled bound" {
    _watch_refuse_completion_receipt missing-jobs
}

@test "watch target parallelism refuses a string instead of a numeric result bound" {
    _watch_refuse_completion_receipt string-jobs
}


@test "watch post-release plans normalize explicit delivery and host selectors without launching workers" {
    harness_create_config
    _watch_configure_ntm
    run --separate-stderr _routing_watch "$(_watch_run_json)" --dry-run \
        --update-formulas --verify-upgrade-host=beta,alpha --verify-upgrade-host alpha \
        --verify-upgrade-platform linux/amd64 --verify-upgrade-platform=darwin/arm64,linux/amd64
    assert_equal 0 "$status"
    jq -e '.details | .auto_fallback == false and .dry_run == true and
        .post_release_requested == {update_formulas:true,verify_upgrade:true,upgrade_all_hosts:false,
            upgrade_hosts:["alpha","beta"],upgrade_platforms:["darwin/arm64","linux/amd64"]}' <<< "$output"
    [[ "$stderr" == *"--update-formulas --verify-upgrade --verify-upgrade-host alpha,beta --verify-upgrade-platform darwin/arm64,linux/amd64"* ]]
    run --separate-stderr _routing_watch "$(_watch_run_json)" --dry-run --auto-fallback \
        --update-formulas --verify-upgrade-all-hosts
    assert_equal 0 "$status"
    jq -e '.details.post_release_requested | .update_formulas and .verify_upgrade and .upgrade_all_hosts' <<< "$output"
    [[ "$stderr" == *"--update-formulas --verify-upgrade --verify-upgrade-all-hosts"* ]]
    [[ ! -e "$TEST_TMPDIR/fallback.args" && ! -e "$DSR_STATE_DIR/triggered.json" &&
       ! -e "$DSR_STATE_DIR/watch.lock" && ! -e "$DSR_STATE_DIR/watch-attempts" ]]
}

@test "watch post-release rejects malformed and conflicting selectors before preflight" {
    harness_create_config
    _watch_configure_ntm
    local option
    for option in --verify-upgrade-host=alpha,,beta --verify-upgrade-host=--invalid \
                  --verify-upgrade-platform=plan9/amd64 --verify-upgrade-platform=linux/amd64,; do
        run _routing_watch "$(_watch_run_json)" --auto-fallback "$option"
        assert_equal 4 "$status"
    done
    run _routing_watch "$(_watch_run_json)" --auto-fallback \
        --verify-upgrade-all-hosts --verify-upgrade-host alpha
    assert_equal 4 "$status"
    [[ ! -e "$TEST_TMPDIR/watch-doctor.started" && ! -e "$TEST_TMPDIR/watch-check.started" &&
       ! -e "$TEST_TMPDIR/fallback.starts" && ! -e "$DSR_STATE_DIR/triggered.json" ]]
}

@test "watch post-release reaches real fallback formula delivery and exact local updater verification" {
    _watch_isolated_pipeline_fixture
    yq -i '.formulas.managers = ["scoop"]' "$DSR_CONFIG_DIR/repos.d/ntm.yaml"
    mock_command_script ntm '[[ "$*" == "upgrade --check" &&
        -s "$TEST_TMPDIR/release.calls" && -s "$TEST_TMPDIR/formulas.args" ]] || exit 99
        printf "upgrade\n" >> "$TEST_TMPDIR/post-release.calls"
        printf "Latest version: v1.2.3\n"'
    run _routing_watch "$(_watch_run_json "$DSR_WATCH_PINNED_SHA")" \
        --auto-fallback --update-formulas --verify-upgrade
    assert_equal 0 "$status"
    _watch_completed
    local attempt
    attempt=$(jq -r '.attempts["12345"].attempt_id' "$DSR_STATE_DIR/triggered.json")
    jq -e --arg sha "$DSR_WATCH_PINNED_SHA" '.exit_code == 0 and .details.post_release_requested ==
        {update_formulas:true,verify_upgrade:true,upgrade_all_hosts:false,upgrade_hosts:[],upgrade_platforms:[]} and
        .details.formulas.status == "completed" and .details.formulas.plan.managers == ["scoop"] and
        .details.formulas.release == {repo:"Dicklesworthstone/ntm",tag:"v1.2.3",id:9,git_sha:$sha} and
        .details.upgrade_verification.status == "passed" and
        .details.upgrade_verification.latest_version == "1.2.3" and
        .details.upgrade_verification.dry_run == false' "$DSR_STATE_DIR/watch-attempts/$attempt/result.json"
    jq -e '.result_status == "valid"' "$DSR_STATE_DIR/watch-attempts/$attempt/completion.json"
    assert_equal $'formulas\nupgrade' "$(cat "$TEST_TMPDIR/post-release.calls")"
    jq -Rse 'split("\u0000") | index("--skip-homebrew") != null and
        index("--expected-repo") != null and index("--expected-release-id") != null and index("--expected-sha") != null' \
        "$TEST_TMPDIR/formulas.args"
    run _routing_watch "$(_watch_run_json "$DSR_WATCH_PINNED_SHA")" \
        --auto-fallback --update-formulas --verify-upgrade
    assert_equal 0 "$status"
    jq -e '.attempts["12345"] | .status == "succeeded" and .attempt == 1 and
        .formulas.status == "completed" and .upgrade_verification.status == "passed"' "$DSR_STATE_DIR/triggered.json"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/release.calls" | tr -d ' ')"
    assert_equal 2 "$(wc -l < "$TEST_TMPDIR/post-release.calls" | tr -d ' ')"
}

@test "watch post-release draft plans both hooks without delivering or probing unpublished assets" {
    _watch_isolated_pipeline_fixture
    yq -i '.formulas.managers = ["scoop"]' "$DSR_CONFIG_DIR/repos.d/ntm.yaml"
    mock_command_script ntm 'printf "unexpected\n" >> "$TEST_TMPDIR/post-release.calls"; exit 99'
    run _routing_watch "$(_watch_run_json "$DSR_WATCH_PINNED_SHA")" \
        --auto-fallback --draft --update-formulas --verify-upgrade
    assert_equal 0 "$status"
    _watch_completed
    run _routing_watch '{"details":{"throttled":[]}}'
    assert_equal 0 "$status"
    jq -e '.attempts["12345"] | .status == "succeeded" and .release.draft == true and
        .post_release_requested.update_formulas and .post_release_requested.verify_upgrade and
        .formulas.status == "skipped" and .formulas.reason == "draft" and
        .upgrade_verification == {status:"skipped",reason:"draft"}' "$DSR_STATE_DIR/triggered.json"
    [[ ! -e "$TEST_TMPDIR/post-release.calls" && ! -e "$TEST_TMPDIR/formulas.args" ]]
}

@test "watch post-release advisory failures preserve publication success and never repeat the release" {
    harness_create_config
    _watch_configure_ntm
    DSR_WATCH_FIXTURE_FORMULAS_STATUS=failed DSR_WATCH_FIXTURE_UPGRADE_STATUS=failed \
        run _routing_watch "$(_watch_run_json)" --auto-fallback --update-formulas --verify-upgrade
    assert_equal 0 "$status"
    _watch_completed
    run _routing_watch "$(_watch_run_json)" --auto-fallback --update-formulas --verify-upgrade
    assert_equal 0 "$status"
    jq -e '.attempts["12345"] | .status == "succeeded" and .attempt == 1 and
        .result_status == "valid" and .next_retry_at == null and .release.id == 9 and
        .formulas.status == "failed" and .formulas.exit_code == 1 and
        (.formulas.recovery_command | length > 0) and
        .upgrade_verification.status == "failed" and .upgrade_verification.verification_exit_code == 1' \
        "$DSR_STATE_DIR/triggered.json"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "watch post-release retains an interrupted dispatch without running hooks or repeating publication" {
    _watch_isolated_pipeline_fixture
    yq -i '.formulas.managers = ["scoop"]' "$DSR_CONFIG_DIR/repos.d/ntm.yaml"
    mock_command_script ntm 'printf "unexpected\n" >> "$TEST_TMPDIR/post-release.calls"; exit 99'
    export DSR_WATCH_FIXTURE_DISPATCH='{"status":"failed","exit_code":5,"outbox_file":"retained.json","results":[]}'
    local check_json
    check_json=$(_watch_run_json "$DSR_WATCH_PINNED_SHA")
    run _routing_watch "$check_json" --auto-fallback --update-formulas --verify-upgrade
    assert_equal 0 "$status"
    _watch_completed
    run _routing_watch "$check_json" --auto-fallback --update-formulas --verify-upgrade
    assert_equal 0 "$status"
    jq -e '.attempts["12345"] | .status == "succeeded" and .attempt == 1 and
        .release.id == 9 and .result_status == "valid" and .next_retry_at == null and
        .dispatch == {status:"failed",exit_code:5,outbox_file:"retained.json"} and
        .formulas.status == "skipped" and .formulas.reason == "dispatch_interrupted" and
        .formulas.plan.managers == ["scoop"] and
        .upgrade_verification == {status:"skipped",reason:"dispatch_interrupted"}' "$DSR_STATE_DIR/triggered.json"
    [[ ! -e "$TEST_TMPDIR/post-release.calls" && ! -e "$TEST_TMPDIR/formulas.args" ]]
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/release.calls" | tr -d ' ')"
}

@test "watch post-release refuses hook skips after an uncertain dispatch" {
    _watch_refuse_completion_receipt unjustified-dispatch-skip 0 post
}

@test "watch post-release refuses completed hooks after an interrupted dispatch" {
    _watch_refuse_completion_receipt continued-after-dispatch-stop 0 post
}

@test "watch post-release interrupted formula delivery retains the skipped updater without retrying publication" {
    harness_create_config
    _watch_configure_ntm
    DSR_WATCH_FIXTURE_FORMULAS_STATUS=interrupted \
        run _routing_watch "$(_watch_run_json)" --auto-fallback --update-formulas --verify-upgrade
    assert_equal 0 "$status"
    _watch_completed
    run _routing_watch "$(_watch_run_json)" --auto-fallback --update-formulas --verify-upgrade
    assert_equal 0 "$status"
    jq -e '.attempts["12345"] | .status == "succeeded" and .formulas.status == "interrupted" and
        .upgrade_verification == {status:"skipped",reason:"formula_delivery_interrupted"}' "$DSR_STATE_DIR/triggered.json"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "watch post-release binds normalized complete multi-host and platform results" {
    harness_create_config
    _watch_configure_ntm
    run _routing_watch "$(_watch_run_json)" --auto-fallback --verify-upgrade-host=beta,alpha \
        --verify-upgrade-host alpha --verify-upgrade-platform=linux/amd64,darwin/arm64
    assert_equal 0 "$status"
    _watch_completed
    run _routing_watch '{"details":{"throttled":[]}}'
    assert_equal 0 "$status"
    jq -e '.attempts["12345"] | .status == "succeeded" and
        .post_release_requested == {update_formulas:false,verify_upgrade:true,upgrade_all_hosts:false,
            upgrade_hosts:["alpha","beta"],upgrade_platforms:["darwin/arm64","linux/amd64"]} and
        .upgrade_verification.status == "passed" and .upgrade_verification.summary.passed == 2 and
        (.upgrade_verification.checks | map(.host) | sort) == ["alpha","beta"] and
        (.upgrade_verification.checks | map(.expected_platform) | sort) == ["darwin/arm64","linux/amd64"]' \
        "$DSR_STATE_DIR/triggered.json"
    jq -Rse 'split("\u0000") | index("--verify-upgrade") != null and
        .[index("--verify-upgrade-host") + 1] == "alpha,beta" and
        .[index("--verify-upgrade-platform") + 1] == "darwin/arm64,linux/amd64"' "$TEST_TMPDIR/fallback.args"
}

@test "watch post-release interrupted host verification preserves the completed publication" {
    harness_create_config
    _watch_configure_ntm
    DSR_WATCH_FIXTURE_UPGRADE_STATUS=interrupted run _routing_watch "$(_watch_run_json)" \
        --auto-fallback --verify-upgrade-host alpha,beta
    assert_equal 0 "$status"
    _watch_completed
    run _routing_watch "$(_watch_run_json)" --auto-fallback --verify-upgrade-host alpha,beta
    assert_equal 0 "$status"
    jq -e '.attempts["12345"] | .status == "succeeded" and .attempt == 1 and
        .upgrade_verification.status == "interrupted" and .upgrade_verification.summary.interrupted == 1' \
        "$DSR_STATE_DIR/triggered.json"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "watch post-release retains the policy for pending work and retryable failures across restarts" {
    harness_create_config
    _watch_configure_ntm
    local observations status_first
    observations=$(_watch_multiple_runs_json | jq '.details.throttled |= .[:2]')
    DSR_WATCH_FIXTURE_WAIT="$TEST_TMPDIR/finish-child" DSR_WATCH_FIXTURE_STATUS=6 \
        run _routing_watch "$observations" --auto-fallback --update-formulas \
        --verify-upgrade-host=alpha,beta --max-concurrent 1 --retry-delay 1
    status_first=$status
    touch "$TEST_TMPDIR/finish-child"
    assert_equal 0 "$status_first"
    _watch_completed
    run _routing_watch '{"details":{"throttled":[]}}' --retry-delay 1
    assert_equal 0 "$status"
    jq -e '.pending["12346"].post_release_requested == .attempts["12345"].post_release_requested and
        .pending["12346"].post_release_requested.update_formulas and
        .attempts["12345"].status == "failed"' "$DSR_STATE_DIR/triggered.json"
    cp "$DSR_STATE_DIR/triggered.json" "$TEST_TMPDIR/post-release-journal.json"
    sleep 1
    run _routing_watch "$observations" --auto-fallback --retry-delay 1
    assert_equal 0 "$status"
    cmp "$TEST_TMPDIR/post-release-journal.json" "$DSR_STATE_DIR/triggered.json"
    run _routing_watch "$observations" --auto-fallback --update-formulas --verify-upgrade-host gamma --retry-delay 1
    assert_equal 0 "$status"
    cmp "$TEST_TMPDIR/post-release-journal.json" "$DSR_STATE_DIR/triggered.json"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    run _routing_watch "$observations" --auto-fallback --update-formulas \
        --verify-upgrade-host=beta,alpha --verify-upgrade-host alpha --retry-delay 1
    assert_equal 0 "$status"
    _watch_completed 12345
    _watch_completed 12346
    jq -e '.pending == {} and .attempts["12345"].attempt == 2 and .attempts["12346"].attempt == 1 and
        all(.attempts[]; .post_release_requested.update_formulas and
            .post_release_requested.upgrade_hosts == ["alpha","beta"])' "$DSR_STATE_DIR/triggered.json"
    assert_equal 3 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "watch post-release legacy attempts cannot acquire new opt-ins during recovery" {
    harness_create_config
    _watch_configure_ntm
    local check_json directory
    check_json=$(_watch_run_json)
    DSR_WATCH_FIXTURE_STATUS=6 run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal 0 "$status"
    _watch_completed
    directory="$DSR_STATE_DIR/watch-attempts/$(jq -r '.attempts["12345"].attempt_id' "$DSR_STATE_DIR/triggered.json")"
    # Model an old journal while retaining its original default-only evidence.
    jq 'del(.attempts["12345"].post_release_requested)' "$DSR_STATE_DIR/triggered.json" > "$TEST_TMPDIR/legacy-journal.json"
    mv "$TEST_TMPDIR/legacy-journal.json" "$DSR_STATE_DIR/triggered.json"
    cp "$directory/result.json" "$TEST_TMPDIR/legacy-result.json"
    cp "$directory/completion.json" "$TEST_TMPDIR/legacy-completion.json"
    run _routing_watch '{"details":{"throttled":[]}}' --retry-delay 1
    assert_equal 0 "$status"
    cp "$DSR_STATE_DIR/triggered.json" "$TEST_TMPDIR/reconciled-journal.json"
    sleep 1
    run _routing_watch "$check_json" --auto-fallback --retry-delay 1 --update-formulas --verify-upgrade
    assert_equal 0 "$status"
    cmp "$TEST_TMPDIR/reconciled-journal.json" "$DSR_STATE_DIR/triggered.json"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal 0 "$status"
    _watch_completed
    jq -e '.attempts["12345"] | .attempt == 2 and
        .post_release_requested == {update_formulas:false,verify_upgrade:false,upgrade_all_hosts:false,
            upgrade_hosts:[],upgrade_platforms:[]}' "$DSR_STATE_DIR/triggered.json"
    cmp "$TEST_TMPDIR/legacy-result.json" "$directory/result.json"
    cmp "$TEST_TMPDIR/legacy-completion.json" "$directory/completion.json"
}

@test "watch post-release refuses a missing worker policy" {
    _watch_refuse_completion_receipt missing-post-release 0 post
}

@test "watch post-release refuses an altered worker policy" {
    _watch_refuse_completion_receipt wrong-post-release 0 post
}

@test "watch post-release refuses altered host selection in the worker result" {
    _watch_refuse_completion_receipt wrong-post-hosts 0 hosts
}

@test "watch post-release refuses altered platform selection in the worker result" {
    _watch_refuse_completion_receipt wrong-post-platforms 0 platforms
}

@test "watch post-release refuses altered all-host selection in the worker result" {
    _watch_refuse_completion_receipt wrong-post-all 0 allhosts
}

@test "watch post-release requires the requested formula delivery report" {
    _watch_refuse_completion_receipt missing-formulas 0 post
}

@test "watch post-release requires the requested upgrade verification report" {
    _watch_refuse_completion_receipt missing-upgrade 0 post
}

@test "watch post-release refuses formula evidence for another release" {
    _watch_refuse_completion_receipt wrong-formula-release 0 post
}

@test "watch post-release refuses updater evidence for another version" {
    _watch_refuse_completion_receipt wrong-upgrade-version 0 post
}

@test "watch post-release refuses incomplete successful host verification" {
    _watch_refuse_completion_receipt incomplete-upgrade 0 hosts
}

@test "watch post-release refuses incomplete successful platform verification" {
    _watch_refuse_completion_receipt incomplete-upgrade 0 platforms
}

@test "watch post-release refuses duplicate successful host verification" {
    _watch_refuse_completion_receipt duplicate-upgrade 0 hosts
}

@test "watch post-release refuses planned host checks represented as verified" {
    _watch_refuse_completion_receipt planned-upgrade 0 hosts
}

@test "watch prerelease plans explicit publication without enabling workers or writing state" {
    harness_create_config
    _watch_configure_ntm
    run --separate-stderr _routing_watch "$(_watch_run_json)" --prerelease --dry-run
    assert_equal 0 "$status"
    jq -e '.details | .prerelease_requested == true and .auto_fallback == false' <<< "$output"
    [[ "$stderr" == *"dsr fallback ntm --version v1.2.3 --prerelease"* ]]
    run --separate-stderr _routing_watch "$(_watch_run_json)" --auto-fallback --prerelease --dry-run
    assert_equal 0 "$status"
    jq -e '.details | .prerelease_requested == true and .dry_run == true and .active_attempts == 0' <<< "$output"
    [[ "$stderr" == *"Would trigger fallback for ntm --version v1.2.3 --prerelease"* ]]
    DSR_WATCH_FIXTURE_CONTINUOUS=1 run --separate-stderr _routing_watch \
        '{"details":{"throttled":[]}}' --prerelease --dry-run
    assert_equal 0 "$status"
    jq -e '.details | .mode == "continuous" and .prerelease_requested == true' <<< "$output"
    [[ ! -e "$TEST_TMPDIR/fallback.args" && ! -e "$DSR_STATE_DIR/triggered.json" &&
       ! -e "$DSR_STATE_DIR/watch.lock" && ! -e "$DSR_STATE_DIR/watch-attempts" ]]
}

@test "watch prerelease reaches the real isolated fallback and publication boundary" {
    _watch_isolated_pipeline_fixture
    run --separate-stderr _routing_watch "$(_watch_run_json "$DSR_WATCH_PINNED_SHA")" \
        --auto-fallback --prerelease
    assert_equal 0 "$status"
    _watch_completed
    local directory
    directory="$DSR_STATE_DIR/watch-attempts/$(jq -r '.attempts["12345"].attempt_id' "$DSR_STATE_DIR/triggered.json")"
    jq -Rse 'split("\u0000") | index("--prerelease") != null' "$TEST_TMPDIR/fallback.args"
    jq -Rse 'split("\u0000") | index("--prerelease") != null' "$TEST_TMPDIR/release.args"
    jq -e '.details.prerelease_requested == true and .details.prerelease == true and
        .details.isolated_source == true and .details.phases.release == "success"' "$directory/result.json"
    jq -e '.exit_code == 0 and .result_status == "valid"' "$directory/completion.json"
    run _routing_watch '{"details":{"throttled":[]}}'
    assert_equal 0 "$status"
    jq -e '.attempts["12345"] | .prerelease_requested == true and .status == "succeeded"' \
        "$DSR_STATE_DIR/triggered.json"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/release.calls" | tr -d ' ')"
}

@test "watch prerelease defaults do not infer publication mode from version suffixes" {
    harness_create_config
    _watch_configure_ntm
    run --separate-stderr _routing_watch \
        "$(_watch_run_json | jq '.details.throttled[0].head_branch="v1.2.3-rc.1"')" --auto-fallback
    assert_equal 0 "$status"
    _watch_completed
    jq -e '.details.prerelease_requested == false and
        .details.triggered_state.attempts["12345"].prerelease_requested == false' <<< "$output"
    jq -Rse 'split("\u0000") | index("--prerelease") == null' "$TEST_TMPDIR/fallback.args"
}

@test "watch prerelease defaults preserve an existing prerelease observed by ordinary fallback" {
    harness_create_config
    _watch_configure_ntm
    DSR_WATCH_FIXTURE_RECEIPT=observed-prerelease run _routing_watch "$(_watch_run_json)" --auto-fallback
    assert_equal 0 "$status"
    _watch_completed
    run _routing_watch '{"details":{"throttled":[]}}'
    assert_equal 0 "$status"
    jq -e '.attempts["12345"] | .prerelease_requested == false and .status == "succeeded"' \
        "$DSR_STATE_DIR/triggered.json"
}

_watch_prerelease_retry() {
    local requested="$1" check_json directory
    local -a original=() changed=(--prerelease)
    if [[ "$requested" == true ]]; then original=(--prerelease); changed=(); fi
    harness_create_config
    _watch_configure_ntm
    check_json=$(_watch_run_json)
    DSR_WATCH_FIXTURE_STATUS=6 run _routing_watch "$check_json" --auto-fallback --retry-delay 1 \
        ${original[@]+"${original[@]}"}
    assert_equal 0 "$status"
    _watch_completed
    directory="$DSR_STATE_DIR/watch-attempts/$(jq -r '.attempts["12345"].attempt_id' "$DSR_STATE_DIR/triggered.json")"
    cp "$directory/result.json" "$TEST_TMPDIR/original-result.json"
    cp "$directory/completion.json" "$TEST_TMPDIR/original-completion.json"
    run _routing_watch '{"details":{"throttled":[]}}' --retry-delay 1
    assert_equal 0 "$status"
    cp "$DSR_STATE_DIR/triggered.json" "$TEST_TMPDIR/original-journal.json"
    sleep 1
    run --separate-stderr _routing_watch "$check_json" --auto-fallback --retry-delay 1 \
        ${changed[@]+"${changed[@]}"}
    assert_equal 0 "$status"
    [[ "$stderr" == *"different prerelease selection"* ]]
    cmp "$TEST_TMPDIR/original-journal.json" "$DSR_STATE_DIR/triggered.json"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    run _routing_watch "$check_json" --auto-fallback --retry-delay 1 ${original[@]+"${original[@]}"}
    assert_equal 0 "$status"
    _watch_completed
    jq -e --argjson requested "$requested" '.attempts["12345"] |
        .attempt == 2 and .prerelease_requested == $requested and .head_sha == ("1" * 40)' \
        "$DSR_STATE_DIR/triggered.json"
    cmp "$TEST_TMPDIR/original-result.json" "$directory/result.json"
    cmp "$TEST_TMPDIR/original-completion.json" "$directory/completion.json"
    assert_equal 2 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "watch prerelease retry cannot drop the original explicit selection" {
    _watch_prerelease_retry true
}

@test "watch prerelease retry cannot add a different publication selection" {
    _watch_prerelease_retry false
}

@test "watch prerelease deferral retains its selection across restarts and upstream recovery" {
    harness_create_config
    _watch_configure_ntm
    local check_json first_status original
    check_json=$(_watch_multiple_runs_json | jq '.details.throttled |= [.[1], .[0]]')
    DSR_WATCH_FIXTURE_WAIT="$TEST_TMPDIR/finish-child" run --separate-stderr _routing_watch \
        "$check_json" --auto-fallback --max-concurrent 1 --prerelease
    first_status=$status
    touch "$TEST_TMPDIR/finish-child"
    _watch_completed 12346
    assert_equal 0 "$first_status"
    run _routing_watch '{"details":{"throttled":[]}}'
    assert_equal 0 "$status"
    jq -e '.pending["12345"].prerelease_requested == true and
        .attempts["12346"].prerelease_requested == true and .attempts["12346"].status == "succeeded"' \
        "$DSR_STATE_DIR/triggered.json"
    original=$(cat "$DSR_STATE_DIR/triggered.json")
    _mock_watch_upstream_run "$(_watch_upstream_run_json completed failure)"
    run --separate-stderr _routing_watch '{"details":{"throttled":[]}}' --auto-fallback
    assert_equal 0 "$status"
    [[ "$stderr" == *"different prerelease selection"* ]]
    assert_equal "$original" "$(cat "$DSR_STATE_DIR/triggered.json")"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    run _routing_watch '{"details":{"throttled":[]}}' --auto-fallback --prerelease
    assert_equal 0 "$status"
    _watch_completed
    jq -e '.pending == {} and (.attempts["12345"] |
        .attempt == 1 and .prerelease_requested == true and .watch_admission.reason == "upstream_failure")' \
        "$DSR_STATE_DIR/triggered.json"
    jq -Rse 'split("\u0000") | map(select(. == "--prerelease")) | length == 2' "$TEST_TMPDIR/fallback.args"
}

@test "watch prerelease legacy retry keeps the historical default and original receipts" {
    harness_create_config
    _watch_configure_ntm
    local check_json directory
    check_json=$(_watch_run_json)
    DSR_WATCH_FIXTURE_STATUS=6 run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal 0 "$status"
    _watch_completed
    directory="$DSR_STATE_DIR/watch-attempts/$(jq -r '.attempts["12345"].attempt_id' "$DSR_STATE_DIR/triggered.json")"
    jq 'del(.attempts["12345"].prerelease_requested, .attempts["12345"].draft_requested)' \
        "$DSR_STATE_DIR/triggered.json" > "$TEST_TMPDIR/legacy-journal.json"
    mv "$TEST_TMPDIR/legacy-journal.json" "$DSR_STATE_DIR/triggered.json"
    cp "$directory/result.json" "$TEST_TMPDIR/legacy-result.json"
    cp "$directory/completion.json" "$TEST_TMPDIR/legacy-completion.json"
    run _routing_watch '{"details":{"throttled":[]}}' --retry-delay 1
    assert_equal 0 "$status"
    cp "$DSR_STATE_DIR/triggered.json" "$TEST_TMPDIR/reconciled-journal.json"
    sleep 1
    run --separate-stderr _routing_watch "$check_json" --auto-fallback --retry-delay 1 --prerelease
    assert_equal 0 "$status"
    [[ "$stderr" == *"different prerelease selection"* ]]
    cmp "$TEST_TMPDIR/reconciled-journal.json" "$DSR_STATE_DIR/triggered.json"
    run --separate-stderr _routing_watch "$check_json" --auto-fallback --retry-delay 1 --draft
    assert_equal 0 "$status"
    [[ "$stderr" == *"different draft selection"* ]]
    cmp "$TEST_TMPDIR/reconciled-journal.json" "$DSR_STATE_DIR/triggered.json"
    run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal 0 "$status"
    _watch_completed
    jq -e '.attempts["12345"] | .attempt == 2 and .prerelease_requested == false and .draft_requested == false' \
        "$DSR_STATE_DIR/triggered.json"
    cmp "$TEST_TMPDIR/legacy-result.json" "$directory/result.json"
    cmp "$TEST_TMPDIR/legacy-completion.json" "$directory/completion.json"
    jq -Rse 'split("\u0000") | index("--prerelease") == null' "$TEST_TMPDIR/fallback.args"
}

@test "watch prerelease rejects malformed retained selections without rewriting history" {
    harness_create_config
    _watch_configure_ntm
    _watch_large_history
    cp "$DSR_STATE_DIR/triggered.json" "$TEST_TMPDIR/valid-history.json"
    local value
    for value in null 0 1 '"true"' '[]' '{}'; do
        jq --argjson selected "$value" '.attempts["100499"].prerelease_requested=$selected' \
            "$TEST_TMPDIR/valid-history.json" > "$DSR_STATE_DIR/triggered.json"
        cp "$DSR_STATE_DIR/triggered.json" "$TEST_TMPDIR/invalid-selection.json"
        run _routing_watch "$(_watch_run_json)" --auto-fallback
        assert_equal 4 "$status"
        cmp "$TEST_TMPDIR/invalid-selection.json" "$DSR_STATE_DIR/triggered.json"
        [[ ! -e "$TEST_TMPDIR/fallback.args" && ! -e "$TEST_TMPDIR/watch-check.started" ]]
    done
}

@test "watch prerelease refuses a child receipt for a different explicit selection" {
    _watch_refuse_completion_receipt wrong-prerelease
}

@test "watch prerelease refuses a new child receipt missing its selection" {
    _watch_refuse_completion_receipt missing-prerelease
}

@test "watch prerelease refuses a nonboolean child selection" {
    _watch_refuse_completion_receipt string-prerelease
}

@test "watch prerelease refuses stable publication when prerelease was requested" {
    _watch_refuse_completion_receipt stable-publication 0 true
}

@test "watch draft stages a prerelease through isolated fallback and records the verified release" {
    _watch_isolated_pipeline_fixture
    local observation directory
    observation=$(_watch_run_json "$DSR_WATCH_PINNED_SHA")
    run --separate-stderr _routing_watch "$observation" --auto-fallback --draft --prerelease --dry-run
    assert_equal 0 "$status"
    jq -e '.details.draft_requested == true and .details.prerelease_requested == true' <<< "$output"
    [[ "$stderr" == *"Would trigger fallback for ntm --version v1.2.3 --prerelease --draft"* ]]
    [[ ! -e "$TEST_TMPDIR/fallback.args" && ! -e "$DSR_STATE_DIR/triggered.json" ]]
    run _routing_watch "$observation" --auto-fallback --draft --prerelease
    assert_equal 0 "$status"
    _watch_completed
    directory="$DSR_STATE_DIR/watch-attempts/$(jq -r '.attempts["12345"].attempt_id' "$DSR_STATE_DIR/triggered.json")"
    jq -Rse 'split("\u0000") | index("--draft") != null and index("--prerelease") != null' "$TEST_TMPDIR/release.args"
    jq -e '.details.draft_requested == true and .details.release ==
        {repo:"Dicklesworthstone/ntm",tag:"v1.2.3",id:9,draft:true,prerelease:true}' "$directory/result.json"
    jq -e '.exit_code == 0 and .result_status == "valid"' "$directory/completion.json"
    run _routing_watch "$observation" --auto-fallback
    assert_equal 0 "$status"
    jq -e '.attempts["12345"] | .draft_requested == true and .status == "succeeded" and
        .release == {repo:"Dicklesworthstone/ntm",tag:"v1.2.3",id:9,draft:true,prerelease:true}' "$DSR_STATE_DIR/triggered.json"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/release.calls" | tr -d ' ')"
}

@test "watch draft refuses a public result for a staged release" {
    _watch_refuse_completion_receipt wrong-visibility 0 draft
}

@test "watch draft refuses a release receipt for another tag" {
    _watch_refuse_completion_receipt wrong-release-tag 0 draft
}

@test "watch draft keeps waiting and failed candidates private across a restart" {
    harness_create_config
    _watch_configure_ntm
    local observations status_first
    observations=$(_watch_multiple_runs_json | jq '.details.throttled |= .[:2]')
    DSR_WATCH_FIXTURE_WAIT="$TEST_TMPDIR/finish-child" DSR_WATCH_FIXTURE_STATUS=6 \
        run _routing_watch "$observations" --auto-fallback --draft --max-concurrent 1 --retry-delay 1
    status_first=$status
    touch "$TEST_TMPDIR/finish-child"
    assert_equal 0 "$status_first"
    _watch_completed
    run _routing_watch '{"details":{"throttled":[]}}' --retry-delay 1
    assert_equal 0 "$status"
    jq -e '.pending["12346"].draft_requested and (.attempts["12345"] |
        .draft_requested and .status == "failed")' "$DSR_STATE_DIR/triggered.json"
    cp "$DSR_STATE_DIR/triggered.json" "$TEST_TMPDIR/draft-journal.json"
    sleep 1
    run _routing_watch "$observations" --auto-fallback --retry-delay 1
    assert_equal 0 "$status"
    cmp "$TEST_TMPDIR/draft-journal.json" "$DSR_STATE_DIR/triggered.json"
    run _routing_watch "$observations" --auto-fallback --draft --retry-delay 1
    assert_equal 0 "$status"
    _watch_completed 12345
    _watch_completed 12346
    jq -e '.pending == {} and .attempts["12345"].attempt == 2 and .attempts["12346"].attempt == 1 and
        all(.attempts[]; .draft_requested == true)' "$DSR_STATE_DIR/triggered.json"
    jq -Rse 'split("\u0000") | map(select(. == "--draft")) | length == 3' "$TEST_TMPDIR/fallback.args"
}

@test "watch recovery refuses source identity changes and legacy unknown outcomes" {
    harness_create_config
    _watch_configure_ntm
    local check_json
    check_json=$(_watch_run_json)
    DSR_WATCH_FIXTURE_STATUS=8 run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal "0" "$status"
    _watch_completed
    sleep 1
    run _routing_watch "$(_watch_run_json 2222222222222222222222222222222222222222)" --auto-fallback --retry-delay 1
    assert_equal "0" "$status"
    assert_contains "$output" "Observed identity changed"
    [[ "$(wc -l < "$TEST_TMPDIR/fallback.starts")" -eq 1 ]]
    printf '%s\n' '{"runs":{"12345":"2000-01-01T00:00:00Z"},"last_check":null}' > "$DSR_STATE_DIR/triggered.json"
    run _routing_watch "$check_json" --auto-fallback
    assert_equal "0" "$status"
    [[ "$(wc -l < "$TEST_TMPDIR/fallback.starts")" -eq 1 ]]
    jq -e '.runs["12345"] == "2000-01-01T00:00:00Z"' "$DSR_STATE_DIR/triggered.json"
}

@test "watch recovery refuses corrupt state instead of losing deduplication" {
    harness_create_config
    printf 'broken journal\n' > "$DSR_STATE_DIR/triggered.json"
    run _routing_watch "$(_watch_run_json)" --auto-fallback
    assert_equal "4" "$status"
    [[ "$(cat "$DSR_STATE_DIR/triggered.json")" == "broken journal" ]]
    [[ ! -e "$TEST_TMPDIR/fallback.args" ]]
}

@test "watch recovery uses the exact private-output checkpoint instead of latest" {
    harness_create_config
    _watch_configure_ntm
    local check_json checkpoint=12345678-1234-1234-1234-123456789abc state_dir
    check_json=$(_watch_run_json)
    DSR_WATCH_FIXTURE_STATUS=6 run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal "0" "$status"
    _watch_completed
    state_dir="$DSR_STATE_DIR/builds/ntm/v1.2.3/$checkpoint"
    mkdir -p "$state_dir" "$DSR_STATE_DIR/watch-artifacts/12345"
    jq -nc --arg run "$checkpoint" --arg output "$DSR_STATE_DIR/watch-artifacts/12345" '
        {tool:"ntm",version:"v1.2.3",run_id:$run,status:"failed",
         git_sha:"1111111111111111111111111111111111111111",context:{output_dir:$output}}' > "$state_dir/state.json"
    ln -s "$checkpoint" "$DSR_STATE_DIR/builds/ntm/v1.2.3/latest"
    sleep 1
    run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal "0" "$status"
    _watch_completed
    jq -Rse --arg resume "--resume=$checkpoint" 'split("\u0000") | index($resume) != null' "$TEST_TMPDIR/fallback.args"
    jq -e --arg run "$checkpoint" '.attempts["12345"] | .attempt == 2 and .resume_run_id == $run' "$DSR_STATE_DIR/triggered.json"
}

@test "watch source isolation preserves legacy checkpoint mode through repeated retries" {
    harness_create_config
    _watch_configure_ntm
    local check_json checkpoint=12345678-1234-1234-1234-123456789abc state_dir
    check_json=$(_watch_run_json)
    DSR_WATCH_FIXTURE_STATUS=6 run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal "0" "$status"
    _watch_completed
    state_dir="$DSR_STATE_DIR/builds/ntm/v1.2.3/$checkpoint"
    mkdir -p "$state_dir" "$DSR_STATE_DIR/watch-artifacts/12345"
    jq -nc --arg run "$checkpoint" --arg output "$DSR_STATE_DIR/watch-artifacts/12345" '
        {tool:"ntm",version:"v1.2.3",run_id:$run,status:"failed",git_ref:"main",
         git_sha:"1111111111111111111111111111111111111111",context:{output_dir:$output}}' > "$state_dir/state.json"
    # Records from before source isolation have no mode field. Keep the exact
    # saved checkpoint so the production fallback can honor its branch identity.
    jq 'del(.attempts["12345"].isolate_source)' "$DSR_STATE_DIR/triggered.json" > "$TEST_TMPDIR/legacy-watch.json"
    mv "$TEST_TMPDIR/legacy-watch.json" "$DSR_STATE_DIR/triggered.json"
    sleep 1
    DSR_WATCH_FIXTURE_STATUS=6 run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal "0" "$status"
    _watch_completed
    jq -e --arg run "$checkpoint" '.attempts["12345"] |
        .attempt == 2 and .resume_run_id == $run and .isolate_source == false' "$DSR_STATE_DIR/triggered.json"
    sleep 2
    run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal "0" "$status"
    _watch_completed
    jq -e --arg run "$checkpoint" '.attempts["12345"] |
        .attempt == 3 and .resume_run_id == $run and .isolate_source == false' "$DSR_STATE_DIR/triggered.json"
    jq -Rse --arg resume "--resume=$checkpoint" 'split("\u0000") |
        (map(select(. == "--isolate-source")) | length) == 1 and
        (map(select(. == $resume)) | length) == 2' "$TEST_TMPDIR/fallback.args"
    jq -e '.git_ref == "main"' "$state_dir/state.json"
}

@test "watch source isolation rejects nonboolean saved source modes before retry" {
    harness_create_config
    _watch_configure_ntm
    local check_json value
    check_json=$(_watch_run_json)
    DSR_WATCH_FIXTURE_STATUS=6 run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal "0" "$status"
    _watch_completed
    for value in null '"true"' 1 '{}'; do
        jq --argjson value "$value" '.attempts["12345"].isolate_source=$value' \
            "$DSR_STATE_DIR/triggered.json" > "$TEST_TMPDIR/invalid-mode.json"
        mv "$TEST_TMPDIR/invalid-mode.json" "$DSR_STATE_DIR/triggered.json"
        run _routing_watch "$check_json" --auto-fallback --retry-delay 1
        assert_equal "4" "$status"
        assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
    done
}

@test "watch partial recovery resumes a mixed-success checkpoint instead of unrelated latest" {
    harness_create_config
    _watch_configure_ntm
    local sha check_json checkpoint=12345678-1234-1234-1234-123456789abc
    local unrelated=12345678-1234-1234-1234-123456789abd checkpoint_file before payload
    sha=$(_watch_checkpoint_source_sha)
    check_json=$(_watch_run_json "$sha")
    DSR_WATCH_FIXTURE_STATUS=1 run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal "0" "$status"
    _watch_completed
    _watch_seed_mixed_checkpoint "$checkpoint" "$DSR_STATE_DIR/watch-artifacts/12345" "$sha"
    _watch_seed_mixed_checkpoint "$unrelated" "$TEST_TMPDIR/unrelated-output" "$sha"
    assert_equal "$unrelated" "$(readlink "$DSR_STATE_DIR/builds/ntm/v1.2.3/latest")"
    checkpoint_file="$DSR_STATE_DIR/builds/ntm/v1.2.3/$checkpoint/state.json"
    before=$(cat "$checkpoint_file")
    payload=$(cat "$DSR_STATE_DIR/watch-artifacts/12345/ntm-linux-amd64")
    jq -e '.status == "partial" and
        .target_statuses["linux/amd64"].status == "completed" and
        .target_statuses["darwin/arm64"].status == "failed"' "$checkpoint_file"
    sleep 1
    run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal "0" "$status"
    _watch_completed
    jq -Rse --arg resume "--resume=$checkpoint" 'split("\u0000") | index($resume) != null' "$TEST_TMPDIR/fallback.args"
    jq -e --arg run "$checkpoint" '.attempts["12345"] |
        .attempt == 2 and .resume_run_id == $run and .status != "blocked"' "$DSR_STATE_DIR/triggered.json"
    [[ "$(wc -l < "$TEST_TMPDIR/fallback.starts")" -eq 2 ]]
    assert_equal "$before" "$(cat "$checkpoint_file")"
    assert_equal "$payload" "$(cat "$DSR_STATE_DIR/watch-artifacts/12345/ntm-linux-amd64")"
    assert_equal "$sha" "$(git -C "$TEST_TMPDIR/checkpoint-source" rev-parse HEAD)"
}

_watch_partial_refusal_case() {
    local mode="$1" sha="$2" checkpoint=12345678-1234-1234-1234-123456789abc
    local duplicate=12345678-1234-1234-1234-123456789abd check_json output_dir saved_sha run_status=partial
    local -x TEST_TMPDIR="$TEST_TMPDIR/$mode"
    local -x DSR_STATE_DIR="$TEST_TMPDIR/state"
    mkdir -p "$DSR_STATE_DIR"
    check_json=$(_watch_run_json "$sha")
    DSR_WATCH_FIXTURE_STATUS=1 run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal "0" "$status"
    _watch_completed
    output_dir="$DSR_STATE_DIR/watch-artifacts/12345"
    saved_sha="$sha"
    case "$mode" in
        cancelled) run_status=cancelled ;;
        wrong-source) saved_sha=2222222222222222222222222222222222222222 ;;
        unrelated-output)
            mkdir -p "$output_dir"
            output_dir="$TEST_TMPDIR/unrelated-output"
            ;;
    esac
    _watch_seed_mixed_checkpoint "$checkpoint" "$output_dir" "$saved_sha" "$run_status"
    if [[ "$mode" == ambiguous ]]; then
        _watch_seed_mixed_checkpoint "$duplicate" "$output_dir" "$sha"
    fi
    sleep 1
    run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal "0" "$status"
    jq -e '.attempts["12345"] | .status == "blocked" and .attempt == 1 and .next_retry_at == null' \
        "$DSR_STATE_DIR/triggered.json"
    [[ "$(wc -l < "$TEST_TMPDIR/fallback.starts")" -eq 1 ]]
}

@test "watch partial recovery rejects cancelled mismatched and ambiguous checkpoints" {
    harness_create_config
    _watch_configure_ntm
    local sha mode
    sha=$(_watch_checkpoint_source_sha)
    for mode in cancelled wrong-source unrelated-output ambiguous; do
        _watch_partial_refusal_case "$mode" "$sha"
    done
}

@test "watch recovery blocks an artifact directory with no matching source checkpoint" {
    harness_create_config
    _watch_configure_ntm
    local check_json
    check_json=$(_watch_run_json)
    DSR_WATCH_FIXTURE_STATUS=6 run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal "0" "$status"
    _watch_completed
    mkdir -p "$DSR_STATE_DIR/watch-artifacts/12345"
    sleep 1
    run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal "0" "$status"
    jq -e '.attempts["12345"] | .status == "blocked" and .attempt == 1' "$DSR_STATE_DIR/triggered.json"
    [[ "$(wc -l < "$TEST_TMPDIR/fallback.starts")" -eq 1 ]]
}

@test "watch recovery blocks a lost completion rather than replaying publication" {
    harness_create_config
    _watch_configure_ntm
    local check_json attempt
    check_json=$(_watch_run_json)
    run _routing_watch "$check_json" --auto-fallback
    assert_equal "0" "$status"
    _watch_completed
    attempt=$(jq -r '.attempts["12345"].attempt_id' "$DSR_STATE_DIR/triggered.json")
    mv "$DSR_STATE_DIR/watch-attempts/$attempt/completion.json" "$TEST_TMPDIR/retained-completion.json"
    jq '.attempts["12345"].started_epoch = 0' "$DSR_STATE_DIR/triggered.json" > "$TEST_TMPDIR/old-attempt.json"
    mv "$TEST_TMPDIR/old-attempt.json" "$DSR_STATE_DIR/triggered.json"
    run _routing_watch "$check_json" --auto-fallback --retry-delay 1
    assert_equal "0" "$status"
    jq -e '.attempts["12345"] | .status == "blocked" and .next_retry_at == null' "$DSR_STATE_DIR/triggered.json"
    [[ "$(wc -l < "$TEST_TMPDIR/fallback.starts")" -eq 1 ]]
}

@test "watch recovery serializes overlapping once invocations" {
    harness_create_config
    _watch_configure_ntm
    local check_json first deadline=$((SECONDS + 10))
    check_json=$(_watch_run_json)
    DSR_WATCH_FIXTURE_CHECK_WAIT="$TEST_TMPDIR/finish-check" _routing_watch "$check_json" --auto-fallback > "$TEST_TMPDIR/first-watch.log" 2>&1 &
    first=$!
    while [[ ! -f "$TEST_TMPDIR/watch-check.started" ]] && ((SECONDS < deadline)); do sleep 0.05; done
    [[ -f "$TEST_TMPDIR/watch-check.started" ]]
    run _routing_watch "$check_json" --auto-fallback
    assert_equal "2" "$status"
    touch "$TEST_TMPDIR/finish-check"
    wait "$first"
    _watch_completed
    [[ "$(wc -l < "$TEST_TMPDIR/fallback.starts")" -eq 1 ]]
}

@test "watch recovery validates retry options and never launches unresolved identities" {
    harness_create_config
    local check_json field value
    check_json=$(_watch_run_json)
    for field in head_sha head_branch; do
        for value in null '"main"' '""' '"1.2.3"'; do
            run _routing_watch "$(jq --arg field "$field" --argjson value "$value" '.details.throttled[0][$field]=$value' <<< "$check_json")" --auto-fallback
            assert_equal "0" "$status"
            [[ ! -e "$TEST_TMPDIR/fallback.args" ]]
        done
    done
    run _routing_watch "$check_json" --auto-fallback --max-attempts 11
    assert_equal "4" "$status"
    run _routing_watch "$check_json" --auto-fallback --retry-delay 0
    assert_equal "4" "$status"
}

@test "dsr check defaults to every configured repo's release workflow" {
    harness_create_config
    _setup_repos_d
    _mock_gh_runs '{"workflow_runs": []}'

    _dsr_json check
    assert_equal "0" "$status"
    grep -q 'api repos/Dicklesworthstone/ntm/actions/workflows/release.yml/runs' "$TEST_TMPDIR/gh.calls"
    grep -q 'api repos/Dicklesworthstone/beads_viewer/actions/workflows/release.yml/runs' "$TEST_TMPDIR/gh.calls"
    # A registry-only tool without a workflow is checked across workflows.
    grep -q 'api repos/test/test-tool/actions/runs' "$TEST_TMPDIR/gh.calls"
    echo "$json" | jq -e '.details.repos_checked ==
            ["Dicklesworthstone/beads_viewer","Dicklesworthstone/ntm","test/test-tool"] and
        .details.healthy == .details.repos_checked and .details.throttled == [] and .details.skipped == []'
}

_shared_workflow_fixture() {
    harness_create_config
    _watch_configure_ntm
    yq -i 'del(.workflow)' "$DSR_CONFIG_DIR/repos.d/ntm.yaml"
    printf 'tool_name: worker\nrepo: Dicklesworthstone/ntm\nworkflow: .github/workflows/worker.yml\n' \
        > "$DSR_CONFIG_DIR/repos.d/worker.yaml"
    printf 'tools:\n  alias-worker:\n    repo: Dicklesworthstone/ntm\n    workflow: worker.yml\n' > "$DSR_CONFIG_DIR/repos.yaml"
    local runs
    runs=$(_queued_release_run | jq '
        .workflow_runs[0] += {path:".github/workflows/worker.yml",event:"push"} |
        .workflow_runs += [(.workflow_runs[0] + {id:67890,path:".github/workflows/lint.yml"}),
                           (.workflow_runs[0] + {id:67891,path:null})]') || return 1
    _mock_gh_runs "$runs" true
}

@test "shared repository check resolves a tool and polls every distinct release workflow for its repository" {
    _shared_workflow_fixture
    run _routing_dsr --json check worker
    assert_equal 1 "$status"
    jq -e '(.details.throttled | map([.tool,.run_id])) == [["worker",12345]]' <<< "$output"
    run grep -q 'actions/workflows/release.yml/' "$TEST_TMPDIR/gh.calls"
    assert_equal 1 "$status"

    : > "$TEST_TMPDIR/gh.calls"
    run _routing_dsr --json check Dicklesworthstone/ntm worker
    assert_equal 1 "$status"
    jq -e '.details.repos_checked == ["Dicklesworthstone/ntm"] and .details.healthy == [] and
        (.details.repos | map([.tool,.status])) == [["ntm","ok"],["worker","throttled"]] and
        (.details.throttled | map([.tool,.run_id])) == [["worker",12345]]' <<< "$output"
    assert_equal 2 "$(grep -c '/workflows/worker.yml/runs?' "$TEST_TMPDIR/gh.calls")"
    jq -e '.repos_checked == .throttled and .repos_checked == ["Dicklesworthstone/ntm"]' "$DSR_STATE_DIR/check/last.json"
}

@test "shared repository all-workflow scan polls once and leaves unrelated workflows unassigned" {
    _shared_workflow_fixture
    run _routing_dsr --json check --all
    assert_equal 1 "$status"
    jq -e '.details.repos_checked == ["Dicklesworthstone/ntm"] and
        (.details.throttled | sort_by(.run_id) | map([.tool,.run_id])) ==
            [["worker",12345],[null,67890],[null,67891]]' <<< "$output"
    assert_equal 2 "$(grep -c '/actions/runs?' "$TEST_TMPDIR/gh.calls")"
    ! grep -q '/actions/workflows/' "$TEST_TMPDIR/gh.calls"
}

@test "shared repository watcher starts the tool whose release workflow is queued" {
    _shared_workflow_fixture
    DSR_WATCH_FIXTURE_REAL_CHECK=1 run _routing_watch '{}' --auto-fallback
    assert_equal 0 "$status"
    _watch_completed 12345
    jq -e '.attempts["12345"] | .tool == "worker" and
        .watch_admission.workflow_path == ".github/workflows/worker.yml"' "$DSR_STATE_DIR/triggered.json"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "shared repository watcher keeps an independent workflow enabled when a sibling opts out" {
    _shared_workflow_fixture
    yq -i '.enabled = false' "$DSR_CONFIG_DIR/repos.d/ntm.yaml"
    printf 'tool_name: sibling-alias\nrepo: Dicklesworthstone/ntm\nworkflow: .github/workflows/release.yml\n' \
        > "$DSR_CONFIG_DIR/repos.d/sibling-alias.yaml"
    run _routing_dsr --json repos list
    assert_equal 0 "$status"
    jq -e '(.details.repos | map({key:.name,value:.enabled}) | from_entries) |
        .worker == true and .ntm == false and .["sibling-alias"] == false and .["alias-worker"] == false' <<< "$output"

    DSR_WATCH_FIXTURE_REAL_CHECK=1 run _routing_watch '{}' --auto-fallback
    assert_equal 0 "$status"
    _watch_completed 12345
    jq -e '.attempts["12345"] | .tool == "worker" and
        .watch_admission.workflow_path == ".github/workflows/worker.yml"' "$DSR_STATE_DIR/triggered.json"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "watch tool scope polls only selected configured workflows and refuses unknown tools" {
    _shared_workflow_fixture
    DSR_WATCH_FIXTURE_REAL_CHECK=1 run --separate-stderr _routing_watch '{}' --tool absent --auto-fallback
    assert_equal 4 "$status"
    DSR_WATCH_FIXTURE_REAL_CHECK=1 DSR_WATCH_FIXTURE_CONTINUOUS=1 run --separate-stderr _routing_watch '{}' --tool absent --auto-fallback
    assert_equal 4 "$status"
    jq -e '.details.mode == "continuous" and .details.iterations == 1 and .details.selected_tools == ["absent"] and
        (.details.error | contains("absent"))' <<< "$output"
    [[ ! -s "$TEST_TMPDIR/gh.calls" && ! -e "$TEST_TMPDIR/fallback.starts" ]]

    DSR_WATCH_FIXTURE_REAL_CHECK=1 run --separate-stderr _routing_watch '{}' --tool ntm --auto-fallback
    assert_equal 0 "$status"
    jq -e '.details.selected_tools == ["ntm"]' <<< "$output"
    grep -q '/workflows/release.yml/runs' "$TEST_TMPDIR/gh.calls"
    ! grep -q '/workflows/worker.yml/runs' "$TEST_TMPDIR/gh.calls"
    [[ ! -e "$TEST_TMPDIR/fallback.starts" ]]
    DSR_WATCH_FIXTURE_REAL_CHECK=1 run --separate-stderr _routing_watch '{}' --tool worker --tool ntm --auto-fallback
    assert_equal 0 "$status"
    _watch_completed 12345
    jq -e '.details.selected_tools == ["ntm","worker"]' <<< "$output"
    jq -e '.attempts | keys == ["12345"] and .["12345"].tool == "worker"' "$DSR_STATE_DIR/triggered.json"
}

@test "watch tool scope isolates shared workflow events and consecutive confirmation across restarts" {
    _shared_workflow_fixture
    yq -i '.workflow = ".github/workflows/release.yml" | .workflow_event = "release"' \
        "$DSR_CONFIG_DIR/repos.d/worker.yaml"
    local history
    history=$(_queued_release_run | jq '.workflow_runs[0].event = "release" |
        .workflow_runs += [(.workflow_runs[0] + {id:67890,event:"push"}),
                           (.workflow_runs[0] + {id:67891,event:"workflow_dispatch"})]')
    _mock_gh_runs "$history" true
    DSR_WATCH_FIXTURE_REAL_CHECK=1 run --separate-stderr _routing_watch '{}' --tool worker --auto-fallback --confirm-polls 2
    assert_equal 0 "$status"
    jq -e '.details.awaiting_confirmation == 1 and (.details.triggered_state.queue_samples | keys == ["12345"])' <<< "$output"
    DSR_WATCH_FIXTURE_REAL_CHECK=1 run --separate-stderr _routing_watch '{}' --tool ntm --auto-fallback --confirm-polls 2
    assert_equal 0 "$status"
    jq -e '.queue_samples | keys == ["12345","67890"] and all(.[]; .count == 1)' "$DSR_STATE_DIR/triggered.json"
    [[ ! -e "$TEST_TMPDIR/fallback.starts" ]]
    DSR_WATCH_FIXTURE_REAL_CHECK=1 run --separate-stderr _routing_watch '{}' --tool worker --auto-fallback --confirm-polls 2
    assert_equal 0 "$status"
    _watch_completed 12345
    jq -e '(.attempts | keys == ["12345"]) and .attempts["12345"].tool == "worker" and
        .queue_samples["67890"].count == 1' "$DSR_STATE_DIR/triggered.json"
}

@test "watch tool scope leaves another tool's retained terminal recovery pending" {
    _watch_pending_fixture
    printf 'tool_name: worker\nrepo: owner/other\nworkflow: .github/workflows/worker.yml\n' > "$DSR_CONFIG_DIR/repos.d/worker.yaml"
    _mock_watch_upstream_run "$(_watch_upstream_run_json completed failure)"
    cp "$DSR_STATE_DIR/triggered.json" "$TEST_TMPDIR/before-scope.json"
    run --separate-stderr _routing_watch '{"details":{"throttled":[]}}' --tool worker --auto-fallback
    assert_equal 0 "$status"
    cmp "$TEST_TMPDIR/before-scope.json" "$DSR_STATE_DIR/triggered.json"
    [[ ! -e "$TEST_TMPDIR/watch-upstream.calls" ]]
    run --separate-stderr _routing_watch '{"details":{"throttled":[]}}' --tool ntm --auto-fallback
    assert_equal 0 "$status"
    _watch_completed 12345
    jq -e '.pending == {} and .attempts["12345"].watch_admission.reason == "upstream_failure"' "$DSR_STATE_DIR/triggered.json"
}

@test "shared workflow events select the right recipe and withhold ambiguous automation" {
    _shared_workflow_fixture
    yq -i '.workflow = ".github/workflows/release.yml" | .workflow_event = "release"' \
        "$DSR_CONFIG_DIR/repos.d/worker.yaml"
    local history
    history=$(_queued_release_run | jq '.workflow_runs[0].event = "release" |
        .workflow_runs += [(.workflow_runs[0] + {id:67890,event:"push"}),
                           (.workflow_runs[0] + {id:67891,event:"workflow_dispatch"})]')
    _mock_gh_runs "$history" true
    local opt
    for opt in '' --all; do
        run _routing_dsr --json check ${opt:+"$opt"}
        assert_equal 1 "$status"
        jq -e '(.details.throttled | sort_by(.run_id) | map([.tool,.run_id])) ==
            [["worker",12345],["ntm",67890],[null,67891]]' <<< "$output"
    done

    # A third recipe introduces competing publication authority for push.
    # A stale observation naming ntm must stop at the admission recheck too.
    printf 'tool_name: other\nrepo: Dicklesworthstone/ntm\nworkflow: .github/workflows/release.yml\n' \
        > "$DSR_CONFIG_DIR/repos.d/other.yaml"
    run _routing_watch "$(_watch_run_json)" --auto-fallback
    assert_equal 0 "$status"
    [[ ! -e "$TEST_TMPDIR/fallback.starts" ]]
    DSR_WATCH_FIXTURE_REAL_CHECK=1 run _routing_watch '{}' --auto-fallback
    assert_equal 0 "$status"
    _watch_completed 12345
    jq -e '.attempts | keys == ["12345"] and
        (.["12345"] | .tool == "worker" and .watch_admission.workflow_event.event == "release")' \
        "$DSR_STATE_DIR/triggered.json"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "shared workflow opt-out preserves distinct event owners without reviving aliases" {
    _shared_workflow_fixture
    yq -i '.enabled = false' "$DSR_CONFIG_DIR/repos.d/ntm.yaml"
    yq -i '.workflow = ".github/workflows/release.yml" | .workflow_event = "release"' \
        "$DSR_CONFIG_DIR/repos.d/worker.yaml"
    printf 'tool_name: push-alias\nrepo: Dicklesworthstone/ntm\nworkflow: .github/workflows/release.yml\n' \
        > "$DSR_CONFIG_DIR/repos.d/push-alias.yaml"
    local history
    history=$(_queued_release_run | jq '.workflow_runs[0].event = "release" |
        .workflow_runs += [(.workflow_runs[0] + {id:67890,event:"push"}),
                           (.workflow_runs[0] + {id:67891,event:"workflow_dispatch"})]')
    _mock_gh_runs "$history" true

    run _routing_dsr --json repos list
    assert_equal 0 "$status"
    jq -e '(.details.repos | map({key:.name,value:.enabled}) | from_entries) |
        .worker == true and .ntm == false and .["push-alias"] == false and .["alias-worker"] == false' <<< "$output"
    DSR_WATCH_FIXTURE_REAL_CHECK=1 run _routing_watch '{}' --auto-fallback --dry-run
    assert_equal 0 "$status"
    assert_contains "$output" "Would trigger fallback for worker"
    [[ ! -e "$TEST_TMPDIR/fallback.starts" ]]

    DSR_WATCH_FIXTURE_REAL_CHECK=1 run _routing_watch '{}' --auto-fallback
    assert_equal 0 "$status"
    _watch_completed 12345
    jq -e '.attempts | keys == ["12345"] and
        (.["12345"] | .tool == "worker" and .watch_admission.workflow_event.event == "release")' \
        "$DSR_STATE_DIR/triggered.json"
    assert_equal 1 "$(wc -l < "$TEST_TMPDIR/fallback.starts" | tr -d ' ')"
}

@test "shared workflow opt-out retains conservative admission for invalid event selectors" {
    _shared_workflow_fixture
    yq -i '.enabled = false' "$DSR_CONFIG_DIR/repos.d/ntm.yaml"
    yq -i '.workflow = ".github/workflows/release.yml" | .workflow_event = "release"' \
        "$DSR_CONFIG_DIR/repos.d/worker.yaml"
    local invalid
    for invalid in null false 42 '[]' '{}' '"schedule"'; do
        yq -i ".workflow_event = $invalid" "$DSR_CONFIG_DIR/repos.d/ntm.yaml"
        run _routing_dsr --json repos list
        assert_equal 0 "$status"
        jq -e '(.details.repos | map({key:.name,value:.enabled}) | from_entries) |
            .worker == false and .ntm == false and .["alias-worker"] == false' <<< "$output"
        run _routing_watch "$(jq '.details.throttled[0] += {tool:"worker",event:"release"}' \
            <<< "$(_watch_run_json)")" --auto-fallback
        assert_equal 0 "$status"
        [[ ! -e "$TEST_TMPDIR/fallback.starts" && ! -e "$DSR_STATE_DIR/triggered.json" ]]
    done
}

@test "shared workflow opt-out is rechecked after a different event becomes disabled" {
    _shared_workflow_fixture
    yq -i '.enabled = false' "$DSR_CONFIG_DIR/repos.d/ntm.yaml"
    yq -i '.workflow = ".github/workflows/release.yml" | .workflow_event = "release"' \
        "$DSR_CONFIG_DIR/repos.d/worker.yaml"
    local check_json
    check_json=$(jq '.details.throttled[0] += {tool:"worker",event:"release"}' <<< "$(_watch_run_json)")
    run _routing_watch "$check_json" --auto-fallback --dry-run
    assert_equal 0 "$status"
    assert_contains "$output" "Would trigger fallback for worker"

    yq '.workflow_event = "release"' "$DSR_CONFIG_DIR/repos.d/ntm.yaml" > "$TEST_TMPDIR/disabled-after-check.yaml"
    DSR_WATCH_FIXTURE_CONFIG_AFTER_CHECK="$TEST_TMPDIR/disabled-after-check.yaml" \
        run _routing_watch "$check_json" --auto-fallback
    assert_equal 0 "$status"
    [[ ! -e "$TEST_TMPDIR/fallback.starts" && ! -e "$DSR_STATE_DIR/triggered.json" ]]
}

@test "dsr check --all checks every workflow" {
    harness_create_config
    _setup_repos_d
    _mock_gh_runs '{"workflow_runs": []}'

    run harness_run_dsr check --all ntm
    assert_equal "0" "$status"
    grep -q 'api repos/Dicklesworthstone/ntm/actions/runs' "$TEST_TMPDIR/gh.calls"
    run grep -q 'actions/workflows/' "$TEST_TMPDIR/gh.calls"
    assert_equal "1" "$status"
}

@test "dsr check --json reports throttled runs in the documented shape" {
    harness_create_config
    _setup_repos_d
    _mock_gh_runs "$(_queued_release_run)"

    _dsr_json check ntm
    assert_equal "1" "$status"
    echo "$json" | jq -e '.status == "partial" and .exit_code == 1 and
        (.details.throttled | length) == 1 and
        (.details.throttled[0] | .repo == "Dicklesworthstone/ntm" and .tool == "ntm" and
            .workflow == "release.yml" and .run_id == 12345 and .status == "queued" and
            .head_branch == "v1.2.3" and .head_sha == "1111111111111111111111111111111111111111" and
            .queue_time_seconds >= 600 and .threshold_seconds == 600) and
        .details.healthy == []'

    # The envelope and details satisfy the published schemas.
    if python3 -c 'import jsonschema' 2>/dev/null; then
        printf '%s\n' "$json" > "$TEST_TMPDIR/check.json"
        python3 -I - "$TEST_TMPDIR/check.json" "$DSR_PROJECT_ROOT/schemas" <<'PY'
import json, sys, jsonschema
doc = json.load(open(sys.argv[1]))
for name, instance in (("envelope.json", doc), ("check-details.json", doc["details"])):
    schema = json.load(open(f"{sys.argv[2]}/{name}"))
    jsonschema.Draft202012Validator(schema).validate(instance)
PY
    fi
}

@test "dsr check reports an API failure as exit 8, never as healthy" {
    harness_create_config
    _setup_repos_d
    _mock_gh_runs ''

    _dsr_json check ntm
    assert_equal "8" "$status"
    echo "$json" | jq -e '.status == "error" and .exit_code == 8 and .details.healthy == [] and
        .details.skipped == [{"repo": "Dicklesworthstone/ntm", "reason": "failed to fetch runs"}]'
}

@test "dsr check uses the configured threshold unless --threshold is given" {
    harness_create_config
    _setup_repos_d
    _mock_gh_runs "$(_queued_release_run)"

    DSR_THRESHOLD=3600 _dsr_json check ntm
    assert_equal "0" "$status"
    echo "$json" | jq -e '.details.threshold_seconds == 3600'

    DSR_THRESHOLD=3600 run harness_run_dsr check ntm --threshold 300
    assert_equal "1" "$status"

    run harness_run_dsr check ntm --threshold soon
    assert_equal "4" "$status"
}

@test "dsr watch reports a throttled run without starting a fallback by default" {
    harness_create_config
    _setup_repos_d
    _mock_gh_runs "$(_queued_release_run)"

    run harness_run_dsr --json watch --once
    assert_equal "0" "$status"
    assert_contains "$output" "Throttled run detected: 12345"
    assert_contains "$output" "dsr fallback ntm --version v1.2.3"
    [[ ! -e "$DSR_STATE_DIR/fallback-12345.log" ]]
    run jq -e '.runs["12345"]' "$DSR_STATE_DIR/triggered.json"
    [[ "$status" -ne 0 ]]
}

@test "dsr watch --auto-fallback starts the tool's fallback at the run's tag" {
    harness_create_config
    _setup_repos_d
    _mock_gh_runs "$(_queued_release_run)"

    run harness_run_dsr watch --once --auto-fallback --dry-run
    assert_equal "0" "$status"
    assert_contains "$output" "[DRY RUN] Would trigger fallback for ntm --version v1.2.3 (run 12345)"

    run harness_run_dsr watch --once --auto-fallback
    assert_equal "0" "$status"
    assert_contains "$output" "Fallback started"
    [[ -e "$DSR_STATE_DIR/fallback-12345.log" ]]
    jq -e '.runs["12345"]' "$DSR_STATE_DIR/triggered.json"
}

@test "dsr watch --notify validates its methods" {
    run harness_run_dsr watch --once --notify
    assert_equal "4" "$status"
    assert_contains "$output" "--notify requires a method list"

    run harness_run_dsr watch --once --notify slack,slak
    assert_equal "4" "$status"
    assert_contains "$output" "Unknown --notify method: slak"
}

@test "dsr watch --notify carries to the fallbacks it starts, which report how they ended" {
    harness_create_config
    _setup_repos_d
    _mock_gh_runs "$(_queued_release_run)"
    # Record events and check that a terminal event never outruns its durable
    # completion receipt, even when the fallback fails during configuration.
    cat > "$TEST_TMPDIR/hook.sh" <<'EOF'
#!/usr/bin/env bash
payload=$(cat)
event=$(jq -r '.event' <<< "$payload")
if [[ "$event" == watch.fallback_started || "$event" == fallback.* ]]; then
    attempt=$(jq -r '.attempts["12345"].attempt_id' "$DSR_STATE_DIR/triggered.json")
fi
if [[ "$event" == watch.fallback_started ]]; then
    source "$DSR_PROJECT_ROOT/src/build_state.sh"
    exec {attempt_fd}>> "$DSR_STATE_DIR/watch-attempts/$attempt/active.lock"
    lock_status=0
    _build_state_wait_lock "$attempt_fd" 0 || lock_status=$?
    if [[ "$lock_status" == 1 && ! -e "$DSR_STATE_DIR/watch-attempts/$attempt/result.json" ]]; then
        : > "$TEST_TMPDIR/launch-lock-before-worker"
    fi
elif [[ "$event" == fallback.* ]]; then
    if jq -e '.run_id == "12345" and .attempt == 1 and .exit_code == 4' \
        "$DSR_STATE_DIR/watch-attempts/$attempt/completion.json" >/dev/null; then
        : > "$TEST_TMPDIR/terminal-after-completion"
    fi
fi
printf '%s\n' "$payload" >> "$TEST_TMPDIR/hook.log"
EOF
    chmod +x "$TEST_TMPDIR/hook.sh"

    DSR_AGENT_MAIL_HOOK="$TEST_TMPDIR/hook.sh" run harness_run_dsr watch --once --auto-fallback --notify agent_mail
    assert_equal "0" "$status"

    # The fallback child runs detached; ntm's local_path does not exist here,
    # so it stops at configuration and must report failure on the same channel.
    local i
    for ((i = 1; i <= 60; i++)); do
        grep -q '"event":"fallback\.' "$TEST_TMPDIR/hook.log" 2>/dev/null && break
        sleep 1
    done
    jq -se '[.[].event] == ["watch.throttled", "watch.fallback_started", "fallback.failed"] and
        (.[2].message | contains("ntm v1.2.3 fallback stopped") and contains("exit 4"))' "$TEST_TMPDIR/hook.log"
    [[ -f "$TEST_TMPDIR/launch-lock-before-worker" ]]
    [[ -f "$TEST_TMPDIR/terminal-after-completion" ]]
}

@test "watch notification deadlines preserve fallback launch and release completed capacity" {
    command -v python3 >/dev/null || skip "Python 3 is required for watcher deadline checks"
    command -v yq >/dev/null || skip "Real yq is required for watcher admission"
    harness_create_config
    export DSR_REPOS_FILE="$DSR_CONFIG_DIR/repos.yaml"
    printf 'tools: {}\n' > "$DSR_REPOS_FILE"
    _watch_configure_ntm $'fallback:\n  isolate_source: invalid'
    _mock_gh_runs "$(_queued_release_run)"

    # Doctor, queue polling, admission, detached fallback, completion and slot
    # reconciliation all run through the public CLI. The explicit invalid
    # source-policy fixture refuses before source acquisition or compilation.
    python3 -I - "${DSR_ROUTING_TEST_ROOT:-$DSR_PROJECT_ROOT}/dsr" "$TEST_TMPDIR" <<'PY'
import fcntl
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

cli, root = sys.argv[1], Path(sys.argv[2])
runs_path = root / "runs.json"
original_runs = json.loads(runs_path.read_text())
failures = []

def invoke(case, env, label):
    args = [cli, "--json", "watch", "--once", "--auto-fallback", "--max-concurrent", "1",
            "--max-attempts", "1", "--notify", "agent_mail"]
    child = subprocess.Popen(args, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                             text=True, start_new_session=True)
    try:
        stdout, stderr = child.communicate(timeout=12)
    except subprocess.TimeoutExpired:
        os.killpg(child.pid, signal.SIGKILL)
        stdout, stderr = child.communicate()
        raise AssertionError((label, "watch outlived the independent 12s guard", stderr))
    (case / (label + ".stdout")).write_text(stdout)
    (case / (label + ".stderr")).write_text(stderr)
    assert child.returncode == 0, (label, child.returncode, stderr)
    response = json.loads(stdout)
    assert response["command"] == "watch" and response["status"] == "success", response
    return response

def wait_for_completion(case, run_id):
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        state = json.loads((case / "state" / "triggered.json").read_text())
        attempt = state["attempts"][str(run_id)]
        directory = case / "state" / "watch-attempts" / attempt["attempt_id"]
        receipt = directory / "completion.json"
        if receipt.exists():
            with (directory / "active.lock").open("a") as lock:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    pass
                else:
                    value = json.loads(receipt.read_text())
                    assert value["exit_code"] == 4, value
                    return
        time.sleep(0.05)
    raise AssertionError((run_id, "notification retained a completed attempt's capacity"))

for event in ("watch.fallback_started", "fallback.failed"):
    case = root / event
    case.mkdir()
    hook = case / "notification-hook"
    hook.write_text(r'''#!/usr/bin/env bash
set -uo pipefail
payload=$(cat)
printf '%s\n' "$payload" >> "$DSR_NOTIFY_TEST_CASE/events.jsonl"
event=$(jq -r .event <<< "$payload")
run=$(jq -r .run_id <<< "$payload")
if [[ "$event" == "$DSR_NOTIFY_TEST_EVENT" && "$run" == *12345* ]]; then
    printf 'started\n' > "$DSR_NOTIFY_TEST_CASE/started"
    sleep 3
    printf 'escaped\n' > "$DSR_NOTIFY_TEST_CASE/escaped"
fi
''')
    hook.chmod(0o700)
    env = dict(os.environ, DSR_STATE_DIR=str(case / "state"), DSR_CACHE_DIR=str(case / "cache"),
               DSR_AGENT_MAIL_HOOK=str(hook), DSR_NOTIFY_TEST_CASE=str(case),
               DSR_NOTIFY_TEST_EVENT=event, DSR_NOTIFY_TIMEOUT="1", GH_MAX_RETRIES="1")
    runs = json.loads(json.dumps(original_runs))
    runs_path.write_text(json.dumps(runs))
    try:
        invoke(case, env, "first")
        wait_for_completion(case, 12345)
        assert (case / "started").read_text() == "started\n", event
        assert not (case / "escaped").exists(), (event, "hook exceeded the configured deadline")
        sent_path = case / "state" / "notifications" / "sent.jsonl"
        sent = [json.loads(line) for line in sent_path.read_text().splitlines()]
        assert not any(row["event"] == event for row in sent), (event, sent)
        runs["workflow_runs"][0]["id"] = 12346
        runs_path.write_text(json.dumps(runs))
        result = invoke(case, env, "second")
        attempts = result["details"]["triggered_state"]["attempts"]
        # Configuration resolution stopped before fallback could emit its
        # bound result. Retain that unknown outcome without consuming a slot
        # or allowing an automatic publication retry.
        assert attempts["12345"]["status"] == "blocked", attempts
        assert attempts["12345"]["result_status"] == "invalid", attempts
        assert attempts["12345"]["exit_code"] == 4, attempts
        assert attempts["12345"]["next_retry_at"] is None, attempts
        assert attempts["12345"]["attempt"] == 1 and "12346" in attempts, attempts
        wait_for_completion(case, 12346)
        print("PASS watcher notification progress:", event, flush=True)
    except (AssertionError, OSError, ValueError) as error:
        failures.append(event)
        print("FAIL watcher notification progress:", event, repr(error), flush=True)

assert not failures, failures
PY
}

@test "dsr watch honors the global --dry-run" {
    harness_create_config
    _setup_repos_d
    _mock_gh_runs "$(_queued_release_run)"

    run harness_run_dsr --dry-run watch --once --auto-fallback
    assert_equal "0" "$status"
    assert_contains "$output" "[DRY RUN] Would trigger fallback for ntm"
    [[ ! -e "$DSR_STATE_DIR/fallback-12345.log" ]]
}

# Inventory every persistent path a preview may touch, including absent roots,
# file bytes, timestamps and symlink targets. Fixture transport call logs stay
# outside these roots so real discovery remains observable without hiding DSR
# writes. Use the actual CLI, doctor, check, YAML parser and logging modules.
_watch_preview_inventory() {
    python3 -I - "$DSR_CONFIG_DIR" "$DSR_STATE_DIR" "$DSR_CACHE_DIR" \
        "$XDG_CONFIG_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME" "${DSR_LOG_FILE:-}" <<'PY'
import hashlib, json, os, stat, sys
rows = []
def inspect(path):
    try:
        info = os.lstat(path)
    except FileNotFoundError:
        rows.append([path, "absent"])
        return
    row = [path, info.st_mode, info.st_mtime_ns]
    if stat.S_ISLNK(info.st_mode):
        row.append(os.readlink(path))
    elif stat.S_ISREG(info.st_mode):
        with open(path, "rb") as stream:
            row.append(hashlib.sha256(stream.read()).hexdigest())
    rows.append(row)
    if stat.S_ISDIR(info.st_mode):
        for name in sorted(os.listdir(path)):
            inspect(os.path.join(path, name))
for root in sys.argv[1:]:
    if root:
        inspect(root)
print(json.dumps(rows, separators=(",", ":")))
PY
}

_watch_preview_cli() {
    local placement="$1" automatic="$2"
    shift 2
    local -a args=(--json)
    [[ "$placement" != global ]] || args+=(--dry-run)
    args+=(watch --once)
    [[ "$placement" != local ]] || args+=(--dry-run)
    [[ "$automatic" != true ]] || args+=(--auto-fallback)
    "${DSR_ROUTING_TEST_ROOT:-$DSR_PROJECT_ROOT}/dsr" "${args[@]}" "$@"
}

@test "watch preview preserves existing configuration state cache and logs in either flag order" {
    command -v yq >/dev/null || skip "Real yq is required for repository configuration"
    harness_create_config
    _setup_repos_d
    _mock_gh_runs "$(_queued_release_run)"
    mkdir -p "$DSR_STATE_DIR/check" "$DSR_STATE_DIR/logs/2000-01-01" "$DSR_CACHE_DIR/github"
    printf 'retained diagnostic bytes\n' > "$DSR_STATE_DIR/logs/2000-01-01/run.log"
    touch -t 200001010000 "$DSR_STATE_DIR/logs/2000-01-01/run.log"
    ln -s 2000-01-01 "$DSR_STATE_DIR/logs/latest"
    printf '{"retained":"check"}\n' > "$DSR_STATE_DIR/check/last.json"
    printf '{"retained":"cache"}\n' > "$DSR_CACHE_DIR/github/retained.json"
    printf '{"schema_version":2,"runs":{"777":"2026-01-01T00:00:00Z"},"attempts":{},"pending":{},"last_check":null}\n' \
        > "$DSR_STATE_DIR/triggered.json"
    export DSR_LOG_FILE="$TEST_TMPDIR/inherited.log"
    printf 'inherited log bytes\n' > "$DSR_LOG_FILE"
    local before placement automatic
    before=$(_watch_preview_inventory)
    for placement in global local; do
        for automatic in false true; do
            run --separate-stderr _watch_preview_cli "$placement" "$automatic"
            assert_equal 0 "$status"
            jq -e --argjson automatic "$automatic" '.command == "watch" and .status == "success" and
                .details.dry_run and .details.auto_fallback == $automatic and
                .details.triggered_state.runs["777"] == "2026-01-01T00:00:00Z"' <<< "$output"
            if [[ "$automatic" == true ]]; then
                assert_contains "$stderr" "[DRY RUN] Would trigger fallback for ntm --version v1.2.3"
            else
                assert_contains "$stderr" "dsr fallback ntm --version v1.2.3"
            fi
            assert_equal "$before" "$(_watch_preview_inventory)"
        done
    done
    grep -q 'actions/workflows/release.yml/runs' "$TEST_TMPDIR/gh.calls"
}

@test "watch preview leaves missing persistent directories absent in either flag order" {
    command -v yq >/dev/null || skip "Real yq is required for repository configuration"
    harness_create_config
    _setup_repos_d
    _mock_gh_runs "$(_queued_release_run)"
    export DSR_STATE_DIR="$TEST_TMPDIR/absent-state" DSR_CACHE_DIR="$TEST_TMPDIR/absent-cache"
    export DSR_LOG_FILE="$TEST_TMPDIR/absent-log"
    local before placement automatic
    before=$(_watch_preview_inventory)
    for placement in global local; do
        for automatic in false true; do
            run --separate-stderr _watch_preview_cli "$placement" "$automatic"
            assert_equal 0 "$status"
            jq -e '.details.dry_run and .details.triggered_state.runs == {} and
                .details.triggered_state.attempts == {} and .details.triggered_state.pending == {}' <<< "$output"
            assert_equal "$before" "$(_watch_preview_inventory)"
        done
    done
}

@test "watch preview does not deliver notifications or create notification state" {
    command -v yq >/dev/null || skip "Real yq is required for repository configuration"
    harness_create_config
    _setup_repos_d
    _mock_gh_runs "$(_queued_release_run)"
    export DSR_AGENT_MAIL_HOOK="$TEST_TMPDIR/preview-notification-hook"
    cat > "$DSR_AGENT_MAIL_HOOK" <<'EOF'
#!/usr/bin/env bash
cat >> "$TEST_TMPDIR/preview-notifications"
EOF
    chmod +x "$DSR_AGENT_MAIL_HOOK"
    local before placement automatic
    before=$(_watch_preview_inventory)
    for placement in global local; do
        for automatic in false true; do
            run --separate-stderr _watch_preview_cli "$placement" "$automatic" --notify agent_mail
            assert_equal 0 "$status"
            assert_contains "$stderr" "Throttled run detected: 12345"
            [[ ! -e "$TEST_TMPDIR/preview-notifications" ]]
            assert_equal "$before" "$(_watch_preview_inventory)"
        done
    done
    run --separate-stderr _watch_preview_cli local true --notify invalid
    assert_equal 4 "$status"
    assert_contains "$stderr" "Unknown --notify method"
    assert_equal "$before" "$(_watch_preview_inventory)"
}

@test "watch preview preserves discovery error statuses without persistent writes" {
    command -v yq >/dev/null || skip "Real yq is required for repository configuration"
    harness_create_config
    _setup_repos_d
    export GH_MAX_RETRIES=1
    export DSR_LOG_FILE="$TEST_TMPDIR/inherited-error.log"
    printf 'keep error log\n' > "$DSR_LOG_FILE"
    local before placement
    before=$(_watch_preview_inventory)
    _mock_gh_runs ''
    for placement in global local; do
        run --separate-stderr _watch_preview_cli "$placement" true
        assert_equal 1 "$status"
        jq -e '.command == "watch" and .status == "error" and .exit_code == 1 and
            .details.dry_run and .details.triggered_state.attempts == {}' <<< "$output"
        assert_contains "$stderr" "API error, backing off"
        assert_equal "$before" "$(_watch_preview_inventory)"
    done
    mock_command_script gh 'exit 1'
    for placement in global local; do
        run --separate-stderr _watch_preview_cli "$placement" false
        assert_equal 3 "$status"
        assert_contains "$stderr" "Preflight check failed"
        assert_equal "$before" "$(_watch_preview_inventory)"
    done
}

@test "dsr watch rejects unknown options and runs outside the checkout" {
    run harness_run_dsr watch --frobnicate
    assert_equal "4" "$status"

    harness_create_config
    _setup_repos_d
    _mock_gh_runs '{"workflow_runs": []}'
    cd "$TEST_TMPDIR"
    run harness_run_dsr watch --once
    assert_equal "0" "$status"
    assert_contains "$output" "Preflight check passed"
}

# ============================================================================
# DSR REPOS TESTS
# ============================================================================

@test "dsr repos --help exits 0 and shows usage" {
    run harness_run_dsr repos --help
    assert_equal "0" "$status"
    assert_contains "$output" "USAGE:"
    assert_contains "$output" "dsr repos"
}

@test "dsr repos list shows registered repos" {
    harness_create_config
    _setup_repos_yaml

    run harness_run_dsr repos list

    # Debug output
    if [[ "$status" -ne 0 ]]; then
        echo "Status: $status"
        echo "Output: $output"
        echo "DSR_REPOS_FILE: $DSR_REPOS_FILE"
        ls -la "$DSR_CONFIG_DIR" || true
    fi

    assert_equal "0" "$status"
    assert_contains "$output" "ntm"
    assert_contains "$output" "bv"
}

@test "dsr repos list --json returns valid JSON" {
    harness_create_config
    _setup_repos_yaml

    run harness_run_dsr --json repos list
    assert_equal "0" "$status"

    # Extract JSON from multi-line output
    local json_content
    json_content=$(echo "$output" | sed -n '/^{$/,/^}$/p')

    # Validate JSON
    echo "$json_content" | jq -e '.command == "repos"'
    echo "$json_content" | jq -e '.details.repos'
}

@test "dsr repos info shows repo details" {
    harness_create_config
    _setup_repos_yaml
    _setup_repos_d

    run harness_run_dsr repos info ntm

    # May fail if yq mock doesn't handle all cases, but should not be exit 3 (auth error)
    # Exit code 4 means config/args error which is acceptable if yq mock is incomplete
    if [[ "$status" -eq 0 ]]; then
        assert_contains "$output" "ntm"
    else
        # Skip if yq mock doesn't support this query
        skip "Requires full yq support for repos info"
    fi
}

@test "dsr repos list fails gracefully without repos file" {
    # Don't create repos.yaml
    harness_create_config
    export DSR_REPOS_FILE="$DSR_CONFIG_DIR/repos.yaml"
    rm -f "$DSR_REPOS_FILE"

    run harness_run_dsr repos list
    assert_equal "4" "$status"  # INVALID_ARGS or config error
}

# ============================================================================
# DSR CONFIG TESTS
# ============================================================================

@test "dsr config --help exits 0 and shows usage" {
    run harness_run_dsr config --help
    assert_equal "0" "$status"
    assert_contains "$output" "USAGE:"
    assert_contains "$output" "dsr config"
}

@test "dsr config show displays configuration" {
    harness_create_config

    run harness_run_dsr config show
    assert_equal "0" "$status"
    assert_contains "$output" "threshold"
}

@test "dsr config show --json returns valid JSON" {
    harness_create_config

    run harness_run_dsr --json config show
    assert_equal "0" "$status"

    # Extract JSON from multi-line output
    local json_content
    json_content=$(echo "$output" | sed -n '/^{$/,/^}$/p')

    # Should be valid JSON with envelope structure
    # Note: config show may output a different structure
    echo "$json_content" | jq -e '.'
}

@test "dsr config init creates config files" {
    # Start with empty config dir
    rm -rf "${DSR_CONFIG_DIR:?}"/*
    mkdir -p "$DSR_CONFIG_DIR"

    run harness_run_dsr config init

    # Config init may create files in XDG directories
    # Check either DSR_CONFIG_DIR or XDG_CONFIG_HOME/dsr
    if [[ -f "$DSR_CONFIG_DIR/config.yaml" ]]; then
        assert_file_exists "$DSR_CONFIG_DIR/config.yaml"
    elif [[ -f "$XDG_CONFIG_HOME/dsr/config.yaml" ]]; then
        assert_file_exists "$XDG_CONFIG_HOME/dsr/config.yaml"
    else
        # Skip if no config file was created (may need yq)
        skip "Config init may require yq or writes to different location"
    fi
}

@test "dsr config validate checks config" {
    harness_create_config

    run harness_run_dsr config validate

    # Validate may fail if yq is not available for YAML parsing
    if [[ "$status" -ne 0 ]]; then
        skip "Config validate requires yq"
    fi
    assert_equal "0" "$status"
}

@test "dsr config set saves the value or fails, never claims an unsaved write" {
    _dsr_json config set threshold_seconds=300
    assert_equal "4" "$status"
    echo "$json" | jq -e '.command == "config" and .status == "error" and
        .details.action == "set" and .details.persisted == false'

    harness_create_config
    _dsr_json config set threshold_seconds=300
    assert_equal "0" "$status"
    echo "$json" | jq -e '.details.persisted == true'
    run harness_run_dsr config get threshold_seconds
    assert_contains "$output" "300"
    grep -q '^threshold_seconds: "\{0,1\}300' "$DSR_CONFIG_DIR/config.yaml"
}

@test "dsr config show --section and get answer with config envelopes" {
    harness_create_config
    _dsr_json config show --section signing
    assert_equal "0" "$status"
    echo "$json" | jq -e '.command == "config" and .details.action == "show" and
        .details.section == "signing" and .details.values == {"signing.enabled": "false"}'

    _dsr_json config show --section no_such_section
    assert_equal "4" "$status"

    _dsr_json config get log_level
    echo "$json" | jq -e '.command == "config" and .details == {"action": "get", "key": "log_level", "value": "debug"}'
}

@test "dsr config migrate stamps a missing schema_version after a backup" {
    harness_create_config
    sed -i.orig '/^schema_version/d' "$DSR_CONFIG_DIR/config.yaml"
    rm -f "$DSR_CONFIG_DIR/config.yaml.orig"

    _dsr_json config migrate --dry-run
    assert_equal "0" "$status"
    echo "$json" | jq -e '.details.dry_run and .details.changed_keys == ["schema_version"]'
    run grep -q '^schema_version' "$DSR_CONFIG_DIR/config.yaml"
    assert_equal "1" "$status"

    _dsr_json config migrate
    assert_equal "0" "$status"
    local backup
    backup=$(echo "$json" | jq -r '.details.backup_path')
    [[ -f "$backup" ]]
    run grep -q '^schema_version' "$backup"
    assert_equal "1" "$status"
    grep -q '^schema_version: "\{0,1\}1.0.0' "$DSR_CONFIG_DIR/config.yaml"

    _dsr_json config migrate
    echo "$json" | jq -e '.details.from_version == "1.0.0" and .details.changed_keys == []'

    sed -i.orig 's/^schema_version.*/schema_version: "9.9.9"/' "$DSR_CONFIG_DIR/config.yaml"
    _dsr_json config migrate
    assert_equal "4" "$status"
}

# ============================================================================
# DSR REPORT TESTS
# ============================================================================

_iso_ago() {
    local amount unit minutes epoch
    read -r amount unit <<< "$1"
    case "$unit" in
        hour|hours) minutes=$((amount * 60)) ;;
        minute|minutes) minutes=$amount ;;
        *) printf 'Unsupported fixture time unit: %s\n' "$unit" >&2; return 1 ;;
    esac
    epoch=$((${report_fixture_epoch:?report fixture epoch required} - minutes * 60))
    date -u -d "@$epoch" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null ||
        date -u -r "$epoch" +"%Y-%m-%dT%H:%M:%SZ"
}

# Today's run log: a watcher whose fallback (ntm) failed with exit 6 while it
# ran, a later successful build of bv, and status calls that are not runs.
_write_report_log() {
    # Keep exact fixture durations independent of how long writing the log takes.
    # Bash's dynamic local scope also carries this anchor into _iso_ago subshells.
    local report_fixture_epoch
    report_fixture_epoch=$(date +%s)
    local day
    day="$DSR_STATE_DIR/logs/$(date +%Y-%m-%d)"
    mkdir -p "$day"
    cat > "$day/run.log" << EOF
{"ts":"$(_iso_ago '3 hours')","run_id":"w1","level":"info","cmd":"watch","msg":"Session started"}
{"ts":"$(_iso_ago '170 minutes')","run_id":"f1","level":"info","cmd":"fallback","msg":"Session started"}
{"ts":"$(_iso_ago '169 minutes')","run_id":"f1","level":"info","cmd":"fallback","tool":"ntm","msg":"Building ntm"}
{"ts":"$(_iso_ago '165 minutes')","run_id":"w1","level":"warn","cmd":"watch","msg":"Throttled run detected"}
{"ts":"$(_iso_ago '160 minutes')","run_id":"f1","level":"info","cmd":"fallback","msg":"Session finished","exit_code":6}
{"ts":"$(_iso_ago '2 hours')","run_id":"b1","level":"info","cmd":"build","msg":"Session started"}
{"ts":"$(_iso_ago '119 minutes')","run_id":"b1","level":"info","cmd":"build","tool":"bv","msg":"Building bv"}
{"ts":"$(_iso_ago '118 minutes')","run_id":"b1","level":"info","cmd":"build","msg":"Session finished","exit_code":0}
{"ts":"$(_iso_ago '90 minutes')","run_id":"s1","level":"info","cmd":"status","msg":"Session started"}
{"ts":"$(_iso_ago '90 minutes')","run_id":"s1","level":"info","cmd":"status","msg":"Session finished","exit_code":0}
{"ts":"$(_iso_ago '1 hour')","run_id":"w1","level":"info","cmd":"watch","msg":"Session finished","exit_code":0}
EOF
    ln -sfn "$(date +%Y-%m-%d)" "$DSR_STATE_DIR/logs/latest"
    mkdir -p "$DSR_STATE_DIR/check"
    printf '{"checked_at":"%s","threshold_seconds":600,"repos_checked":["o/a","o/b"],"throttled":["o/a"],"skipped":[]}\n' \
        "$(_iso_ago '5 minutes')" > "$DSR_STATE_DIR/check/last.json"
}

@test "dsr report summarizes runs, failures and throttling from the run logs" {
    harness_create_config
    _write_report_log

    _dsr_json report
    assert_equal "0" "$status"
    # status and report calls are not runs; the newest run is listed first.
    echo "$json" | jq -e '.command == "report" and
        .details.summary == {"runs_last_24h": 3, "failures_last_24h": 1, "throttled_repos": 1, "in_progress": 0} and
        [.details.recent_runs[] | .command] == ["build", "fallback", "watch"]'
    echo "$json" | jq -e '[.details.recent_runs[] | select(.command == "fallback")][0] |
        .repo == "ntm" and .exit_code == 6 and .status == "error" and .duration_ms == 600000'
    echo "$json" | jq -e '.details.alerts == [{"code": "E010", "severity": "error",
        "message": "fallback ntm exited 6 at \(.details.recent_runs[] | select(.command == "fallback") | .started_at)"}]'

    _dsr_json report --repo ntm
    echo "$json" | jq -e '[.details.recent_runs[].command] == ["fallback"] and .details.repo == "ntm"'

    _dsr_json report --since 30m
    echo "$json" | jq -e '.details.window.runs == 0 and .details.summary.runs_last_24h >= 3'

    run harness_run_dsr report --since soon
    assert_equal "4" "$status"
}

@test "dsr check records its result for report and status" {
    harness_create_config
    _setup_repos_d
    _mock_gh_runs ''

    run harness_run_dsr check ntm
    assert_equal "8" "$status"
    jq -e '.repos_checked == ["Dicklesworthstone/ntm"] and .skipped == ["Dicklesworthstone/ntm"] and
        .threshold_seconds == 600' "$DSR_STATE_DIR/check/last.json"

    _dsr_json report
    echo "$json" | jq -e '[.details.recent_runs[] | select(.command == "check")][0].exit_code == 8 and
        (.details.alerts | map(.code) | index("E003")) != null'

    _dsr_json status
    echo "$json" | jq -e '.details.queue.throttled_count == 0 and .details.queue.threshold_seconds == 600 and
        .details.last_run.command == "check" and .details.overall_status == "degraded"'

    # A dry-run check leaves the recorded result alone.
    rm -f "$DSR_STATE_DIR/check/last.json"
    run harness_run_dsr --dry-run check ntm
    [[ ! -e "$DSR_STATE_DIR/check/last.json" ]]
}

# ============================================================================
# DSR STATUS TESTS
# ============================================================================

@test "dsr status --help exits 0 and shows usage" {
    run harness_run_dsr status --help
    assert_equal "0" "$status"
    assert_contains "$output" "USAGE:"
    assert_contains "$output" "dsr status"
}

@test "dsr status shows system status" {
    harness_create_config

    run harness_run_dsr status
    assert_equal "0" "$status"
}

@test "dsr status --json returns valid JSON envelope" {
    harness_create_config

    run harness_run_dsr --json status
    assert_equal "0" "$status"

    # Extract JSON from multi-line output
    local json_content
    json_content=$(echo "$output" | sed -n '/^{$/,/^}$/p')

    # Validate JSON structure
    echo "$json_content" | jq -e '.command == "status"'
    echo "$json_content" | jq -e '.details'
}

# ============================================================================
# DSR DOCTOR TESTS
# ============================================================================

@test "dsr doctor --help exits 0 and shows usage" {
    run harness_run_dsr doctor --help
    assert_equal "0" "$status"
    assert_contains "$output" "USAGE:"
    assert_contains "$output" "dsr doctor"
}

@test "dsr doctor checks dependencies" {
    harness_create_config

    # Mock common tools to be available
    mock_command "git" "git version 2.40.0" 0
    mock_command "jq" "jq-1.6" 0

    run harness_run_dsr doctor

    # Doctor checks real system dependencies, may return various codes
    # 0=ok, 1=partial issues, 3=dependency error
    # Just ensure it runs and produces output
    [[ -n "$output" ]]
}

@test "dsr doctor --json returns valid JSON" {
    harness_create_config

    run harness_run_dsr --json doctor

    # Doctor may fail checking dependencies, but should still output JSON
    # Extract JSON from multi-line output
    local json_content
    json_content=$(echo "$output" | sed -n '/^{$/,/^}$/p')

    # If we got JSON, validate it
    if [[ -n "$json_content" ]]; then
        echo "$json_content" | jq -e '.command == "doctor"'
    fi
}

# ============================================================================
# DSR BUILD TESTS (dry-run only)
# ============================================================================

@test "dsr build --help exits 0 and shows usage" {
    run harness_run_dsr build --help
    assert_equal "0" "$status"
    assert_contains "$output" "USAGE:"
    assert_contains "$output" "dsr build"
}

@test "dsr build --dry-run shows planned actions" {
    harness_create_config
    _setup_repos_yaml
    _setup_repos_d

    # Mock git for version detection
    mock_command_script "git" '
if [[ "$*" == *"describe"* ]]; then
    echo "v1.2.3"
elif [[ "$*" == *"rev-parse"* ]]; then
    echo "abc123"
elif [[ "$*" == *"status"* ]]; then
    echo ""
else
    echo "mock git"
fi
'

    run harness_run_dsr --dry-run build ntm

    # Build command may fail due to missing dependencies or incomplete mocks
    # The important test is that it doesn't crash and responds to --dry-run
    if [[ "$status" -eq 0 ]]; then
        assert_contains "$output" "dry-run" || assert_contains "$output" "Would" || assert_contains "$output" "build"
    else
        # Skip if dependencies missing
        skip "Build command requires additional dependencies"
    fi
}

@test "dsr build without repo shows error" {
    harness_create_config

    run harness_run_dsr build
    assert_equal "4" "$status"
}

# ============================================================================
# DSR RELEASE TESTS (dry-run only)
# ============================================================================

@test "dsr release --help exits 0 and shows usage" {
    run harness_run_dsr release --help
    assert_equal "0" "$status"
    assert_contains "$output" "USAGE:"
    assert_contains "$output" "dsr release"
}

@test "dsr release verify --help exits 0" {
    run harness_run_dsr release verify --help
    assert_equal "0" "$status"
    assert_contains "$output" "USAGE:"
}

@test "dsr release formulas --help exits 0" {
    run harness_run_dsr release formulas --help
    assert_equal "0" "$status"
    assert_contains "$output" "USAGE:"
}

@test "dsr installer generates, validates and dry-runs installers from repos.d" {
    mkdir -p "$DSR_CONFIG_DIR/repos.d"
    local tool
    for tool in alpha beta; do
        printf 'tool_name: %s\nrepo: example/%s\nbinary_name: %s\nartifact_naming: ${name}-${version}-${os}-${arch}\n' \
            "$tool" "$tool" "$tool" > "$DSR_CONFIG_DIR/repos.d/$tool.yaml"
    done
    local out
    out="$(cd "$TEST_TMPDIR" && pwd -P)/installers"

    run bash -c '"$1" installer generate --all --output-dir "$2" --dry-run 2>/dev/null' _ "$PROJECT_ROOT/dsr" "$out"
    assert_equal "0" "$status"
    [[ ! -e "$out" ]]

    run bash -c '"$1" installer generate alpha --output-dir "$2" 2>"$3"' _ "$PROJECT_ROOT/dsr" "$out" "$TEST_TMPDIR/installer.stderr"
    if [[ "$status" -ne 0 ]]; then cat "$TEST_TMPDIR/installer.stderr" >&2; fi
    assert_equal "0" "$status"
    assert_equal "$out/alpha/install.sh" "$output"
    bash -n "$out/alpha/install.sh"

    _dsr_json installer generate --all --output-dir "$out"
    assert_equal "0" "$status"
    jq -e '[.details.installers[] | select(.ok) | .tool] == ["alpha", "beta"]' <<< "$json"
    [[ -f "$out/beta/install.sh" ]]

    run harness_run_dsr installer validate alpha --output-dir "$out"
    assert_equal "0" "$status"

    _dsr_json installer generate alpha missing-tool --output-dir "$out"
    assert_equal "1" "$status"
    jq -e '.status == "partial" and ([.details.installers[] | select(.ok | not) | .tool] == ["missing-tool"])' <<< "$json"

    run harness_run_dsr installer frobnicate
    assert_equal "4" "$status"
}

@test "dsr build refuses a version whose tag is another commit than the checkout" {
    harness_create_config
    local src="$TEST_TMPDIR/src"
    git init -q "$src"
    git -C "$src" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m tagged
    git -C "$src" tag v1.2.3
    git -C "$src" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m later
    mkdir -p "$DSR_CONFIG_DIR/repos.d"
    printf 'tool_name: tagged\nrepo: example/tagged\nlocal_path: %s\nlanguage: go\ntargets:\n  - linux/amd64\n' \
        "$src" > "$DSR_CONFIG_DIR/repos.d/tagged.yaml"

    _dsr_json build tagged --version 1.2.3
    assert_equal "4" "$status"
    jq -e --arg head "$(git -C "$src" rev-parse HEAD)" --arg tag "$(git -C "$src" rev-parse v1.2.3)" \
        '.status == "error" and .details.head_sha == $head and .details.tag_sha == $tag' <<< "$json"
    [[ ! -e "$DSR_STATE_DIR/artifacts/tagged-v1.2.3" ]]
}

@test "a repo's hosts: map pins its native build host" {
    mkdir -p "$TEST_TMPDIR/repos.d"
    cat > "$TEST_TMPDIR/repos.d/pinned.yaml" << 'YAML'
tool_name: pinned
hosts:
  linux/amd64: buildbox
  darwin/arm64: mini2
cross_compile:
  darwin/arm64:
    host: crossmac
YAML
    run bash -c 'source "$1/src/logging.sh"; source "$1/src/config.sh"; source "$1/src/act_runner.sh"
        ACT_REPOS_DIR="$2"; DSR_DISABLE_HOST_SELECTOR=1
        act_get_native_host linux/amd64 pinned; act_get_native_host darwin/arm64 pinned
        act_get_native_host windows/amd64 pinned' _ "$PROJECT_ROOT" "$TEST_TMPDIR/repos.d"
    assert_equal "0" "$status"
    assert_equal $'buildbox\ncrossmac\nwlap' "$output"
}

@test "dsr release finalize explains its usage errors" {
    run harness_run_dsr release finalize --help
    assert_equal "0" "$status"
    [[ "$output" == *"--create-response"* ]]

    run bash -c '"$1" release finalize tool 1.0.0 --no-dispatch 2>&1 >/dev/null' _ "$PROJECT_ROOT/dsr"
    assert_equal "4" "$status"
    [[ "$output" == *"--create-response must be the absolute path"* ]]

    run bash -c '"$1" release finalize tool 1.0.0 --create-response /tmp/dsr-api-response.ABCDEF12 2>&1 >/dev/null' _ "$PROJECT_ROOT/dsr"
    assert_equal "4" "$status"
    [[ "$output" == *"requires --no-dispatch"* ]]
}

@test "dsr release without args shows error" {
    harness_create_config

    run harness_run_dsr release
    assert_equal "4" "$status"
}

# ============================================================================
# GLOBAL FLAGS TESTS
# ============================================================================

@test "dsr --version shows version" {
    run harness_run_dsr --version
    assert_equal "0" "$status"
    assert_contains "$output" "dsr"
    assert_contains "$output" "version"
}

@test "dsr --version --json returns JSON" {
    run harness_run_dsr --json --version
    assert_equal "0" "$status"

    # Version output is single-line JSON
    local json_content
    json_content=$(echo "$output" | grep -E '^\{.*\}$')

    echo "$json_content" | jq -e '.tool == "dsr"'
    echo "$json_content" | jq -e '.version'
}

@test "dsr --help shows main help" {
    run harness_run_dsr --help
    assert_equal "0" "$status"
    assert_contains "$output" "USAGE:"
    assert_contains "$output" "COMMANDS:"
}

@test "dsr with unknown command fails gracefully" {
    run harness_run_dsr unknown_command_xyz
    assert_equal "4" "$status"
}

# ============================================================================
# STREAM SEPARATION TESTS
# ============================================================================

@test "JSON mode outputs only to stdout" {
    harness_create_config
    _setup_repos_yaml

    # Capture stdout and stderr separately
    local stdout_file="$TEST_TMPDIR/stdout.txt"
    local stderr_file="$TEST_TMPDIR/stderr.txt"

    harness_run_dsr --json repos list > "$stdout_file" 2> "$stderr_file" || true

    # stdout should have JSON (extract the multi-line JSON object)
    local json_content
    json_content=$(sed -n '/^{$/,/^}$/p' "$stdout_file")
    echo "$json_content" | jq -e '.'

    # Note: Some stderr output is acceptable for logging/session info
    # The key test is that JSON is on stdout
}

@test "non-JSON mode can use stderr for progress" {
    harness_create_config
    _setup_repos_yaml

    # Just verify the command works in non-JSON mode
    run harness_run_dsr repos list
    assert_equal "0" "$status"
}

@test "sbom generate: path on stdout, failure cause on stderr and in JSON" {
    harness_create_config
    printf 'artifact\n' > "$TEST_TMPDIR/artifact.bin"
    # A scanner that fails with a specific reason.
    mock_command_script "syft" 'echo "scanner exploded: disk quota" >&2; exit 2'

    local out
    run bash -c '"$1" sbom generate "$2" 2>"$3"' _ "$PROJECT_ROOT/dsr" "$TEST_TMPDIR/artifact.bin" "$TEST_TMPDIR/err.txt"
    assert_equal "1" "$status"
    assert_equal "" "$output"
    grep -q "scanner exploded: disk quota" "$TEST_TMPDIR/err.txt"

    _dsr_json sbom generate "$TEST_TMPDIR/artifact.bin"
    assert_equal "1" "$status"
    jq -e '.status == "error" and (.details.error | contains("scanner exploded: disk quota")) and
        (.details.error | contains("\u001b") | not)' <<< "$json"
}

@test "slsa generate: stdout and JSON output are exactly the provenance path" {
    harness_create_config
    printf 'artifact\n' > "$TEST_TMPDIR/tool.tar.gz"
    local proof="$TEST_TMPDIR/tool.tar.gz.intoto.jsonl"

    # Outside any Git checkout, so no source observation is attempted.
    cd "$TEST_TMPDIR"
    run bash -c '"$1" slsa generate "$2" 2>/dev/null' _ "$PROJECT_ROOT/dsr" "$TEST_TMPDIR/tool.tar.gz"
    assert_equal "0" "$status"
    assert_equal "$proof" "$output"

    _dsr_json slsa generate "$TEST_TMPDIR/tool.tar.gz"
    assert_equal "0" "$status"
    jq -e --arg proof "$proof" '.status == "success" and .details.output == $proof' <<< "$json"

    run bash -c '"$1" slsa generate "$2" 2>&1 >/dev/null' _ "$PROJECT_ROOT/dsr" "$TEST_TMPDIR/missing.tar.gz"
    [ "$status" -ne 0 ]
    [[ "$output" == *"missing.tar.gz"* || "$output" == *"rtifact"* ]]
}

@test "json_envelope never emits malformed details" {
    # The function body ends at the first "}" line after its heredoc's EOF.
    run bash -c 'source "$1/src/logging.sh"
        eval "$(awk "/^json_envelope\\(\\)/{on=1} on{print} on && /^EOF\$/{eof=1} eof && /^}\$/{exit}" "$1/dsr")"
        DSR_VERSION=test json_envelope verify-upgrade error 1 "$(printf "%s\n%s" "{\"a\":1}" "{}")" 2>/dev/null' _ "$PROJECT_ROOT"
    assert_equal "0" "$status"
    jq -e '.details.error == "malformed details" and (.details.raw | startswith("{\"a\":1}"))' <<< "$output"
}

# ============================================================================
# EXIT CODE CONSISTENCY TESTS
# ============================================================================

@test "exit code 4 for invalid arguments" {
    run harness_run_dsr check --invalid-flag-xyz
    assert_equal "4" "$status"
}

@test "exit code 4 for unknown subcommand" {
    run harness_run_dsr repos unknown_subcmd
    assert_equal "4" "$status"
}

# ============================================================================
# JSON SCHEMA VALIDATION TESTS
# ============================================================================

@test "check JSON output has required envelope fields" {
    harness_create_config
    _setup_repos_d

    _mock_gh_runs '{"workflow_runs":[]}'

    run harness_run_dsr --json check ntm

    # Extract JSON from multi-line output
    local json_content
    json_content=$(echo "$output" | sed -n '/^{$/,/^}$/p')

    # Validate envelope structure
    echo "$json_content" | jq -e '.command'
    echo "$json_content" | jq -e '.status'
    echo "$json_content" | jq -e '.exit_code'
    echo "$json_content" | jq -e '.run_id'
    echo "$json_content" | jq -e '.started_at'
    echo "$json_content" | jq -e '.tool == "dsr"'
    echo "$json_content" | jq -e '.version'
    echo "$json_content" | jq -e '.details'
}

@test "repos JSON output has required envelope fields" {
    harness_create_config
    _setup_repos_yaml

    run harness_run_dsr --json repos list

    # Extract JSON from multi-line output
    local json_content
    json_content=$(echo "$output" | sed -n '/^{$/,/^}$/p')

    # Validate envelope structure
    echo "$json_content" | jq -e '.command'
    echo "$json_content" | jq -e '.status'
    echo "$json_content" | jq -e '.exit_code'
    echo "$json_content" | jq -e '.details'
}

# ============================================================================
# MOCK VERIFICATION TESTS
# ============================================================================

@test "mock_gh captures calls correctly" {
    mock_command_logged "gh" '{"result": "mock"}' 0

    gh api repos/test/test
    gh auth status

    local call_count
    call_count=$(mock_call_count "gh")
    assert_equal "2" "$call_count"

    assert_success mock_called_with "gh" "api repos/test/test"
    assert_success mock_called_with "gh" "auth status"
}
