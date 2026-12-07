#!/usr/bin/env bash
# Exercise real selector config parsing, filesystem slots and routing. Only the
# internal health provider is isolated: these tests must not contact SSH hosts.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=src/host_selector.sh
source "${DSR_SELECTOR_MODULE:-$ROOT/src/host_selector.sh}"
command -v jq >/dev/null || { echo 'SKIP: jq is required'; exit 0; }
work=$(mktemp -d "${TMPDIR:-/tmp}/dsr-scheduling.XXXXXXXX") || exit 1
if [[ "${DSR_TEST_KEEP_TMP:-0}" == 1 ]]; then
    trap 'printf "Retained test fixture: %s\n" "$work" >&2' EXIT
else
    trap 'rm -rf -- "$work"' EXIT
fi
export DSR_CONFIG_DIR="$work/config" DSR_STATE_DIR="$work/state"
unset DSR_SELECTOR_STATE_DIR
export DSR_HOSTS_FILE="$DSR_CONFIG_DIR/hosts.yaml"
mkdir -p "$DSR_CONFIG_DIR" || exit 1
# JSON is a YAML subset, so the actual config reader needs no yq for this input.
cat > "$DSR_HOSTS_FILE" <<'JSON'
{"hosts":{
  "alpha":{"platform":"linux/amd64","connection":"local","concurrency":1},
  "beta":{"platform":"darwin/arm64","connection":"ssh","concurrency":1},
  "gamma":{"platform":"linux/amd64","connection":"ssh","concurrency":1},
  "delta":{"platform":"linux/arm64","connection":"ssh","concurrency":1},
  "disabled":{"platform":"linux/amd64","connection":"local","concurrency":100,"enabled":false},
  "paused":{"platform":"linux/amd64","connection":"local","concurrency":0},
  "unknown-platform":{"connection":"local","concurrency":100}
}}
JSON
cp "$DSR_HOSTS_FILE" "$work/original.json"
HEALTH='["gamma","alpha","beta","disabled","paused","removed","unknown-platform"]'
HEALTH_STATUS=0
host_health_get_healthy_hosts() {
    local capability="" json=false
    while (($#)); do
        case "$1" in
            --json) json=true; shift ;;
            --for-capability)
                [[ $# -ge 2 && "$2" == rust ]] || return 4
                capability="$2"; shift 2 ;;
            --for-platform)
                [[ $# -ge 2 ]] || return 4
                case "$2" in linux/amd64|linux/arm64|darwin/arm64|windows/amd64) ;; *) return 4 ;; esac
                shift 2 ;;
            *) return 4 ;;
        esac
    done
    "$json" || return 4
    if [[ "$capability" == rust ]]; then
        printf '%s\n' '["gamma"]'
    else
        printf '%s\n' "$HEALTH"
    fi
    return "$HEALTH_STATUS"
}
passed=0 failed=0
expect() {
    local label="$1" expected_status="$2" expected="$3" actual status=0
    shift 3
    actual=$("$@" 2>"$work/error") || status=$?
    if [[ "$status" == "$expected_status" && "$actual" == "$expected" ]]; then
        passed=$((passed + 1)); printf 'ok %s - %s\n' "$passed" "$label"
    else
        failed=$((failed + 1))
        printf 'FAIL %s: expected exit %s [%s], got %s [%s]\n' \
            "$label" "$expected_status" "$expected" "$status" "$actual" >&2
        cat "$work/error" >&2
    fi
}
projection() {
    local json
    json=$("${@:2}") || return $?
    jq -ces --arg filter "$1" 'if length == 1 then .[0] else error("multiple results") end' \
        <<< "$json" | jq -c "$1"
}
# Reproduce the original scoring bug independently of config dependencies.
full_local_case() (
    selector_get_candidates() {
        printf '%s\n' '[{"hostname":"alpha","score":120,"available":0},{"hostname":"gamma","score":110,"available":1}]'
    }
    selector_choose_host --target linux/amd64
)
expect 'full local does not hide free remote' 0 gamma full_local_case
expect 'configured limit parsed' 0 1 selector_get_limit alpha
expect 'disabled host has no capacity' 0 0 selector_get_limit disabled
expect 'explicit zero is retained' 0 0 selector_get_limit paused
expect 'synthetic act host uses default' 0 2 selector_get_limit act-local

# A worker interrupted inside `IFS= read` executes its signal/EXIT cleanup
# with that temporary IFS still active. Release must authenticate the actual
# owner independently of the caller's splitting rules, without orphaning its
# capacity lease. Exercise acquire/release, not just the process-stat helper.
inherited_ifs_lease() (
    local delimiter="$1" label="$2" DSR_STATE_DIR="$work/ifs-$2"
    selector_acquire_slot gamma held >/dev/null 2>&1 || return $?
    [[ -f "$_SELECTOR_LOCKS_DIR/gamma/held.lock" ]] || return 1
    IFS="$delimiter" selector_release_slot gamma held >/dev/null 2>&1 || return $?
    [[ ! -e "$_SELECTOR_LOCKS_DIR/gamma/held.lock" ]] || return 1
    IFS="$delimiter" selector_acquire_slot gamma reacquired >/dev/null 2>&1 || return $?
    IFS="$delimiter" selector_release_slot gamma reacquired >/dev/null 2>&1 || return $?
    [[ ! -e "$_SELECTOR_LOCKS_DIR/gamma/reacquired.lock" ]] || return 1
    printf '%s\n' "$label"
)
expect 'empty caller IFS cannot strand an owned host slot' 0 empty inherited_ifs_lease '' empty
expect 'non-whitespace caller IFS permits real slot acquisition and release' 0 colon inherited_ifs_lease : colon

expect 'choose configured local with capacity' 0 alpha selector_choose_host --target linux/amd64
expect 'capability passed through health provider' 0 gamma selector_choose_host --target linux/amd64 --capability rust
expect 'explicit preference with capacity' 0 gamma selector_choose_host --target linux/amd64 --prefer gamma
expect 'disabled preference cannot override policy' 0 alpha selector_choose_host --target linux/amd64 --prefer disabled
expect 'paused preference cannot override policy' 0 alpha selector_choose_host --target linux/amd64 --prefer paused
expect 'target OS filtering' 0 beta selector_choose_host --target darwin/arm64
expect 'ineligible target returns no host' 1 '' selector_choose_host --target windows/amd64
expect 'stale health entries excluded' 0 '["alpha","gamma"]' projection 'map(.hostname)' selector_get_candidates --target linux/amd64
selector_init || exit 1
selector_acquire_slot alpha held >/dev/null 2>&1 || exit 1
expect 'real saturated local routes to remote' 0 gamma selector_choose_host --target linux/amd64
expect 'full preferred host routes to free host' 0 gamma selector_choose_host --target linux/amd64 --prefer alpha
expect 'selection rationale matches actual decision' 0 '["gamma","highest score with capacity"]' \
    projection '[.selected,.reason]' selector_choose_host --target linux/amd64 --json
selector_acquire_slot gamma held >/dev/null 2>&1 || exit 1
expect 'all full retains wait-compatible host' 0 '["alpha","best available (at capacity)"]' \
    projection '[.selected,.reason]' selector_choose_host --target linux/amd64 --json
selector_release_slot gamma held >/dev/null 2>&1 || exit 1
HEALTH='["gamma","delta","gamma"]'
expect 'deduplication and deterministic tie break' 0 '["delta","gamma"]' projection 'map(.hostname)' selector_get_candidates
HEALTH='["delta","gamma"]'
expect 'tie independent of health ordering' 0 delta selector_choose_host

# A healthy machine with the same OS is not automatically a cross compiler.
# Retain the unfiltered ordering controls above, then prove target eligibility
# independently of local-host bonuses, spare capacity and preferences.
HEALTH='["alpha","gamma","delta"]'
expect 'ARM64 target selects the actual ARM64 host over local x64' 0 delta selector_choose_host --target linux/arm64
expect 'target inventory excludes opposite architectures' 0 '["delta"]' \
    projection 'map(.hostname)' selector_get_candidates --target linux/arm64
expect 'x64 target excludes healthy ARM64 hosts' 0 '["alpha","gamma"]' \
    projection 'map(.hostname)' selector_get_candidates --target linux/amd64
expect 'preference cannot authorize an implicit cross build' 0 delta selector_choose_host --target linux/arm64 --prefer alpha
expect 'toolchain capability does not establish target architecture' 1 '' selector_choose_host --target linux/arm64 --capability rust
selector_acquire_slot delta occupied >/dev/null 2>&1 || exit 1
expect 'full matching host waits instead of spilling to a different architecture' 0 '["delta","best available (at capacity)"]' \
    projection '[.selected,.reason]' selector_choose_host --target linux/arm64 --json
selector_release_slot delta occupied >/dev/null 2>&1 || exit 1
HEALTH='["alpha","gamma"]'
expect 'an OS match without an architecture match cannot schedule' 1 '' selector_choose_host --target linux/arm64

# Exercise the actual native route and build-matrix consumers with real
# configuration parsing. Only the health inventory is a controlled boundary;
# no SSH or compiler is needed to prove which worker would receive the task.
native_route() (
    local scenario="$1" route_root="$work/route-$1"
    mkdir -p "$route_root/config/repos.d" "$route_root/source" || return 1
    export DSR_CONFIG_DIR="$route_root/config" DSR_HOSTS_FILE="$route_root/config/hosts.yaml"
    export DSR_STATE_DIR="$route_root/state" DSR_CACHE_DIR="$route_root/cache"
    export ACT_CONFIG_DIR="$route_root/config"
    _SELECTOR_STATE_DIR="" _SELECTOR_LOCKS_DIR=""
    # shellcheck source=/dev/null
    source "$ROOT/src/config.sh" || return $?
    # shellcheck source=/dev/null
    source "${DSR_ROUTING_MODULE:-$ROOT/src/act_runner.sh}" || return $?
    cat > "$DSR_HOSTS_FILE" <<'JSON'
{"hosts":{
  "trj":{"platform":"linux/amd64","connection":"local","concurrency":4},
  "armbox":{"platform":"linux/arm64","connection":"ssh","concurrency":1}
}}
JSON
    jq -nc --arg path "$route_root/source" '{tool_name:"route",repo:"example/route",
        local_path:$path,language:"go",binary_name:"route",build_cmd:"custom-builder",
        targets:["linux/amd64","linux/arm64"],
        act_job_map:{"linux/amd64":null,"linux/arm64":null}}' \
        > "$ACT_REPOS_DIR/route.yaml" || return 1
    HEALTH='["trj","armbox"]'
    case "$scenario" in
        strategy|matrix) ;;
        no-match|no-match-matrix) HEALTH='["trj"]' ;;
        no-health) HEALTH='[]' ;;
        selector-disabled) export DSR_DISABLE_HOST_SELECTOR=1 ;;
        native-default) HEALTH='[]'; act_get_native_host linux/amd64 route; return $? ;;
        mapped-cross)
            HEALTH='["trj"]'
            jq '. + {platform_mapping:{"linux/arm64":"trj"}}' "$DSR_HOSTS_FILE" > "$route_root/hosts.json" || return 1
            cp "$route_root/hosts.json" "$DSR_HOSTS_FILE" || return 1
            ;;
        pinned-cross|legacy-pin)
            local key=cross_compile
            [[ "$scenario" != legacy-pin ]] || key=hosts
            jq --arg key "$key" '.[$key] =
                (if $key == "hosts" then {"linux/arm64":"trj"}
                 else {"linux/arm64":{host:"trj"}} end)' \
                "$ACT_REPOS_DIR/route.yaml" > "$route_root/repo.json" || return 1
            cp "$route_root/repo.json" "$ACT_REPOS_DIR/route.yaml" || return 1
            ;;
        *) return 4 ;;
    esac
    local result status=0
    if [[ "$scenario" == *matrix ]]; then
        result=$(act_build_matrix route) || status=$?
        [[ $status -eq 0 ]] || return "$status"
        jq -c 'map([.platform,.host])' <<< "$result"
    else
        result=$(act_get_build_strategy route linux/arm64) || status=$?
        [[ $status -eq 0 ]] || return "$status"
        jq -c '[.platform,.method,.host]' <<< "$result"
    fi
)
if command -v yq >/dev/null; then
    expect 'native build strategy receives the matching ARM64 worker' 0 '["linux/arm64","native","armbox"]' native_route strategy
    expect 'complete native matrix assigns each physical architecture' 0 '[["linux/amd64","trj"],["linux/arm64","armbox"]]' native_route matrix
    expect 'selector refusal cannot fall through to an x64 legacy alias' 1 '' native_route no-match
    expect 'missing health cannot invent a cross build on the legacy host' 1 '' native_route no-health
    expect 'disabled selector does not imply cross compilation' 1 '' native_route selector-disabled
    expect 'a missing architecture fails the whole build matrix' 1 '' native_route no-match-matrix
    expect 'matching native legacy default remains available' 0 trj native_route native-default
    expect 'explicit platform mapping retains intentional cross builds' 0 '["linux/arm64","native","trj"]' native_route mapped-cross
    expect 'per-repository cross host retains intentional cross builds' 0 '["linux/arm64","native","trj"]' native_route pinned-cross
    expect 'legacy per-repository host pin retains intentional cross builds' 0 '["linux/arm64","native","trj"]' native_route legacy-pin
else
    printf 'SKIP: yq is required for integrated native route controls\n' >&2
fi

HEALTH_STATUS=8
expect 'health failure is not a successful inventory' 8 '' selector_get_candidates
expect 'health failure propagates through selection' 8 '' selector_choose_host
HEALTH_STATUS=0
for bad in 'null' '{}' '[42]' '["../escape"]' '["alpha\n"]' '[] []' ''; do
    HEALTH="$bad"
    expect "malformed health: $bad" 4 '' selector_choose_host
 done
HEALTH='[]'
expect 'empty health inventory is valid' 0 '[]' selector_get_candidates
expect 'empty inventory cannot choose a host' 1 '' selector_choose_host
for bad in -1 1.5 '"2"' null true 1025; do
    jq --argjson bad "$bad" '.hosts.alpha.concurrency=$bad' "$work/original.json" > "$DSR_HOSTS_FILE"
    expect "invalid concurrency $bad rejected" 4 '' selector_get_limit alpha
    expect "invalid concurrency $bad not retried as capacity" 4 '' selector_acquire_slot alpha malformed --wait
 done
for bad in '{"hosts":[]}' '{"hosts":null}' '{"hosts":{"../escape":{}}}' \
    '{"hosts":{"alpha":{"enabled":"false"}}}' '{"hosts":{"alpha":{"platform":42}}}' \
    '{"hosts":{"alpha":{"connection":"invalid"}}}' '[]' 'null'; do
    printf '%s\n' "$bad" > "$DSR_HOSTS_FILE"
    expect "invalid config $bad" 4 '' selector_get_candidates
 done
cp "$work/original.json" "$DSR_HOSTS_FILE"
for command in selector_choose_host selector_get_candidates; do
    expect "$command missing target" 4 '' "$command" --target
    expect "$command unknown option" 4 '' "$command" --typo
    expect "$command bad target" 4 '' "$command" --target ../bad
 done
expect 'invalid preference' 4 '' selector_choose_host --prefer ../bad
for command in selector_get_limit selector_get_usage selector_acquire_slot selector_release_slot; do
    expect "$command rejects path components" 4 '' "$command" ../escape run
 done
expect 'invalid slot id' 4 '' selector_acquire_slot alpha ../escape
selector_acquire_slot act-local synthetic >/dev/null 2>&1 || exit 1
expect 'status includes configured and synthetic active hosts' 0 \
    '["act-local","alpha","beta","delta","disabled","gamma","paused","unknown-platform"]' \
    projection 'map(.hostname)' selector_queue_status --json
expect 'status uses disabled policy too' 0 '[0,true]' \
    projection '.[] | select(.hostname == "disabled") | [.limit,.at_capacity]' selector_queue_status --json

# Each case runs in an isolated Bash process. These exercise the production
# mutex, process identity and atomic publication, not a mocked concurrency API.
lease_env() {
    export DSR_STATE_DIR="$work/$1" DSR_SELECTOR_LOCK_TIMEOUT=3 DSR_SELECTOR_WAIT_TIMEOUT=2
    selector_init || return 1
    export DSR_HOSTS_FILE="$DSR_STATE_DIR/hosts.json"
    cp "$work/original.json" "$DSR_HOSTS_FILE" || return 1
    if [[ -n "${2:-}" ]]; then
        printf '%s\n' "$2" > "$_SELECTOR_STATE_DIR/lock-backend"
    fi
}
lease_cycle() {
    lease_env cycle || return 1
    local owner="$BASHPID" status=0
    selector_acquire_slot gamma owned || return 1
    jq -e --argjson pid "$owner" '.schema == 1 and .pid == $pid and .run_id == "owned"' \
        "$_SELECTOR_LOCKS_DIR/gamma/owned.lock" >/dev/null || return 1
    selector_acquire_slot gamma owned || return 1
    touch -t 200001010000 "$_SELECTOR_LOCKS_DIR/gamma/owned.lock" || return 1
    [[ "$(selector_get_usage gamma)" == 1 ]] || return 1
    selector_acquire_slot gamma other || status=$?
    [[ $status -eq 2 ]] || return 1
    selector_release_slot gamma owned || return 1
    selector_release_slot gamma owned || return 1
    [[ "$(selector_get_usage gamma)" == 0 ]]
}
expect 'owned slots are idempotent, retain old live builds, and release cleanly' 0 '' lease_cycle

wait_file() {
    local file="$1" deadline=$((SECONDS + 8))
    while [[ ! -f "$file" ]]; do
        ((SECONDS < deadline)) || return 1
        sleep 0.05 || return 1
    done
}
lease_crash() {
    lease_env crash || return 1
    (
        selector_acquire_slot gamma crashed || exit 1
        : > "$DSR_STATE_DIR/ready"
        # The holder is bounded even if a test assertion fails.
        sleep 8
        :
    ) > "$DSR_STATE_DIR/holder.log" 2>&1 &
    local holder=$! status=0 before after
    wait_file "$DSR_STATE_DIR/ready" || return 1
    before=$(cat "$_SELECTOR_LOCKS_DIR/gamma/crashed.lock") || return 1
    selector_acquire_slot gamma crashed || status=$?
    [[ $status -eq 2 ]] || return 1
    status=0
    selector_release_slot gamma crashed || status=$?
    [[ $status -eq 2 ]] || return 1
    after=$(cat "$_SELECTOR_LOCKS_DIR/gamma/crashed.lock") || return 1
    [[ "$before" == "$after" ]] || return 1
    kill -TERM "$holder" || return 1
    wait "$holder" 2>/dev/null || true
    [[ "$(selector_get_usage gamma)" == 0 ]] || return 1
    # Status is read-only: it does not remove the stale evidence.
    [[ -f "$_SELECTOR_LOCKS_DIR/gamma/crashed.lock" ]] || return 1
    selector_acquire_slot gamma recovered || return 1
    [[ ! -e "$_SELECTOR_LOCKS_DIR/gamma/crashed.lock" ]] || return 1
    selector_release_slot gamma recovered
}
expect 'foreign ownership is protected and dead worker capacity is recovered' 0 '' lease_crash

lease_opaque() {
    lease_env opaque || return 1
    _sel_prepare_host gamma || return 1
    printf '%s\n' 'unrecognized-old-record' > "$_SELECTOR_LOCKS_DIR/gamma/unknown.lock"
    touch -t 200001010000 "$_SELECTOR_LOCKS_DIR/gamma/unknown.lock" || return 1
    [[ "$(selector_get_usage gamma)" == 1 ]] || return 1
    local status=0
    selector_acquire_slot gamma fresh || status=$?
    [[ $status -eq 2 && -s "$_SELECTOR_LOCKS_DIR/gamma/unknown.lock" ]]
}
expect 'unknown ownership never expires by timestamp' 0 '' lease_opaque

lease_identity() {
    lease_env identity || return 1
    selector_acquire_slot gamma recycled || return 1
    local path="$_SELECTOR_LOCKS_DIR/gamma/recycled.lock"
    jq '.start="proc:0"' "$path" > "$DSR_STATE_DIR/changed"
    mv "$DSR_STATE_DIR/changed" "$path" || return 1
    [[ "$(selector_get_usage gamma)" == 0 ]] || return 1
    selector_acquire_slot gamma next || return 1
    [[ ! -e "$path" ]] || return 1
    path="$_SELECTOR_LOCKS_DIR/gamma/next.lock"
    jq '.node="different-controller"' "$path" > "$DSR_STATE_DIR/changed"
    mv "$DSR_STATE_DIR/changed" "$path" || return 1
    [[ "$(selector_get_usage gamma)" == 1 ]]
}
expect 'start identity detects PID reuse while foreign-controller slots remain reserved' 0 '' lease_identity

lease_probe_failure() {
    lease_env probe || return 1
    selector_acquire_slot gamma uncertain || return 1
    _sel_process_start() { return 4; }
    [[ "$(selector_get_usage gamma)" == 1 && -f "$_SELECTOR_LOCKS_DIR/gamma/uncertain.lock" ]]
}
expect 'unavailable process probe preserves reserved capacity' 0 '' lease_probe_failure

lease_deadline() {
    lease_env deadline || return 1
    selector_acquire_slot gamma held || return 1
    local started=$SECONDS status=0
    DSR_SELECTOR_WAIT_TIMEOUT=1 selector_acquire_slot gamma waiting --wait || status=$?
    [[ $status -eq 2 && $((SECONDS - started)) -le 3 && ! -e "$_SELECTOR_LOCKS_DIR/gamma/waiting.lock" ]] || return 1
    selector_release_slot gamma held
}
expect 'capacity waits stop at a bounded deadline without creating a slot' 0 '' lease_deadline

# Long queue waits back off (capped) instead of re-running the locked usage
# scan every 100ms for hours, never overshoot their deadline, and say why they
# gave up. Attempts are counted through the production try-acquire hook.
lease_backoff() {
    lease_env backoff || return 1
    selector_acquire_slot gamma held || return 1
    local started=$SECONDS status=0 attempts
    eval "$(declare -f _sel_try_acquire | sed '1s/_sel_try_acquire/_sel_try_acquire_real/')"
    _sel_try_acquire() { printf 'x' >> "$DSR_STATE_DIR/attempts"; _sel_try_acquire_real "$@"; }
    DSR_SELECTOR_WAIT_TIMEOUT=3 DSR_SELECTOR_POLL_MAX=1 \
        selector_acquire_slot gamma waiting --wait 2> "$DSR_STATE_DIR/wait.err" || status=$?
    attempts=$(wc -c < "$DSR_STATE_DIR/attempts" | tr -d ' ')
    [[ $status -eq 2 && $((SECONDS - started)) -le 4 ]] || return 1
    # 0.1+0.2+0.4+0.8+1+1... reaches 3s in ~6 polls; 100ms polling needs ~30.
    ((attempts >= 3 && attempts <= 10)) || return 1
    grep -q 'No build slot on gamma within 3s (concurrency limit 1 reached)' "$DSR_STATE_DIR/wait.err" || return 1
    status=0
    DSR_SELECTOR_POLL_MAX=0 selector_acquire_slot gamma invalid --wait || status=$?
    [[ $status -eq 4 && ! -e "$_SELECTOR_LOCKS_DIR/gamma/invalid.lock" ]] || return 1
    selector_release_slot gamma held
}
expect 'queued waits back off, respect the deadline, and report the limit' 0 '' lease_backoff

lease_guard() {
    lease_env guard mkdir || return 1
    mkdir "$_SELECTOR_STATE_DIR/mutexes/gamma.d" || return 1
    touch -t 200001010000 "$_SELECTOR_STATE_DIR/mutexes/gamma.d" || return 1
    local status=0 started=$SECONDS
    DSR_SELECTOR_LOCK_TIMEOUT=1 selector_acquire_slot gamma blocked || status=$?
    [[ $status -eq 2 && $((SECONDS - started)) -le 3 ]] || return 1
    [[ -d "$_SELECTOR_STATE_DIR/mutexes/gamma.d" && ! -e "$_SELECTOR_LOCKS_DIR/gamma/blocked.lock" ]]
}
expect 'old mkdir guards are not stolen and lock waits are bounded' 0 '' lease_guard

lease_mkdir_cleanup() {
    lease_env 'fallback with spaces' mkdir || return 1
    trap ':' RETURN
    local before after
    before=$(trap -p RETURN)
    selector_acquire_slot gamma fallback || return 1
    [[ ! -e "$_SELECTOR_STATE_DIR/mutexes/gamma.d" ]] || return 1
    selector_release_slot gamma fallback || return 1
    after=$(trap -p RETURN)
    [[ "$before" == "$after" && ! -e "$_SELECTOR_STATE_DIR/mutexes/gamma.d" ]]
}
expect 'mkdir backend cleans up without changing caller traps or breaking spaced paths' 0 '' lease_mkdir_cleanup

# The previous owner may release its guard between our failed mkdir and the
# filesystem inspection. Inject that boundary once, then acquire a real lock.
lease_mkdir_owner_release_race() {
    lease_env owner-release-race mkdir || return 1
    local guard="$_SELECTOR_STATE_DIR/mutexes/gamma.d"
    local attempted="$_SELECTOR_STATE_DIR/mkdir-attempted"
    mkdir() {
        if [[ "${*: -1}" == "$guard" && ! -e "$attempted" ]]; then
            : > "$attempted"
            return 1
        fi
        command mkdir "$@"
    }
    DSR_SELECTOR_LOCK_TIMEOUT=1 selector_acquire_slot gamma raced || return 1
    [[ -f "$attempted" && -f "$_SELECTOR_LOCKS_DIR/gamma/raced.lock" ]] || return 1
    [[ ! -e "$guard" ]] || return 1
    selector_release_slot gamma raced || return 1
    [[ ! -e "$_SELECTOR_LOCKS_DIR/gamma/raced.lock" && ! -e "$guard" ]]
}
expect 'mkdir retries when the previous owner releases between acquisition and inspection' 0 '' lease_mkdir_owner_release_race

lease_failed_lock() {
    lease_env failed-lock flock || return 1
    flock() { return 64; }
    local status=0
    selector_acquire_slot gamma denied || status=$?
    [[ $status -eq 4 && ! -e "$_SELECTOR_LOCKS_DIR/gamma/denied.lock" ]]
}
expect 'mutex acquisition failure cannot run the critical section' 0 '' lease_failed_lock

lease_failed_publish() {
    lease_env failed-publish mkdir || return 1
    ln() { return 1; }
    local status=0
    selector_acquire_slot gamma denied || status=$?
    [[ $status -eq 4 && ! -e "$_SELECTOR_LOCKS_DIR/gamma/denied.lock" && ! -e "$_SELECTOR_STATE_DIR/mutexes/gamma.d" ]]
}
expect 'failed atomic publication reports failure and releases the mutex' 0 '' lease_failed_publish

lease_symlink() {
    lease_env symlink || return 1
    mkdir "$DSR_STATE_DIR/outside" || return 1
    ln -s "$DSR_STATE_DIR/outside" "$_SELECTOR_LOCKS_DIR/gamma" || return 1
    local status=0
    selector_acquire_slot gamma unsafe || status=$?
    [[ $status -eq 4 && ! -e "$DSR_STATE_DIR/outside/unsafe.lock" ]]
}
expect 'host directory symlinks cannot redirect slot writes' 0 '' lease_symlink

lease_relocated_state() {
    mkdir -p "$work/relocated-real" || return 1
    ln -s "$work/relocated-real" "$work/relocated-link" || return 1
    lease_env relocated-link || return 1
    local physical
    physical=$(cd "$work/relocated-real" && pwd -P) || return 1
    [[ "$_SELECTOR_LOCKS_DIR" == "$physical/selector/locks" ]] || return 1
    selector_acquire_slot gamma relocated || return 1
    [[ -f "$physical/selector/locks/gamma/relocated.lock" ]] || return 1
    selector_release_slot gamma relocated
}
expect 'a symlinked state root is used through its physical path' 0 '' lease_relocated_state

lease_race() {
    local backend="$1"
    lease_env "race-$backend" "$backend" || return 1
    export DSR_SELECTOR_LOCK_TIMEOUT=10
    local -a pids=()
    local index pid count deadline
    for index in {1..12}; do
        (
            status=0
            selector_acquire_slot act-local "worker-$index" || status=$?
            printf '%s\n' "$status" > "$DSR_STATE_DIR/result-$index"
            if [[ $status -eq 0 ]]; then
                holder_deadline=$((SECONDS + 15))
                until [[ -e "$DSR_STATE_DIR/release" ]]; do
                    ((SECONDS < holder_deadline)) || exit 1
                    sleep 0.05 || exit 1
                done
                selector_release_slot act-local "worker-$index" || exit 1
            elif [[ $status -ne 2 ]]; then exit 1; fi
        ) > "$DSR_STATE_DIR/worker-$index.log" 2>&1 &
        pids+=("$!")
    done
    deadline=$((SECONDS + 12))
    while true; do
        count=$(find "$DSR_STATE_DIR" -name 'result-*' -type f | wc -l)
        [[ $count -eq 12 ]] && break
        if ((SECONDS >= deadline)); then
            : > "$DSR_STATE_DIR/release"
            for pid in "${pids[@]}"; do wait "$pid" || true; done
            return 1
        fi
        sleep 0.05 || return 1
    done
    count=$(grep -l '^0$' "$DSR_STATE_DIR"/result-* | wc -l)
    [[ $count -eq 2 && "$(selector_get_usage act-local)" == 2 ]] || {
        : > "$DSR_STATE_DIR/release"
        for pid in "${pids[@]}"; do wait "$pid" || true; done
        return 1
    }
    : > "$DSR_STATE_DIR/release"
    for pid in "${pids[@]}"; do wait "$pid" || return 1; done
    [[ "$(selector_get_usage act-local)" == 0 ]]
}
expect '12 competing processes respect the two-slot limit with flock' 0 '' lease_race flock
expect '12 competing processes respect the two-slot limit with mkdir' 0 '' lease_race mkdir
expect 'competing first-use processes agree on one mutex backend' 0 '' lease_race ''

lease_interrupt() {
    lease_env interrupt "$1" || return 1
    _sel_prepare_host gamma || return 1
    interrupt_self() { kill -TERM "$BASHPID"; }
    local status=0
    _sel_with_lock gamma 1 interrupt_self || status=$?
    [[ $status -eq 5 && ! -e "$_SELECTOR_STATE_DIR/mutexes/gamma.d" ]] || return 1
    selector_acquire_slot gamma after-signal || return 1
    selector_release_slot gamma after-signal
}
expect 'TERM releases flock mutex and preserves interrupt status' 0 '' lease_interrupt flock
expect 'TERM releases mkdir mutex and preserves interrupt status' 0 '' lease_interrupt mkdir

lease_wait_success() {
    lease_env wait-success || return 1
    (
        selector_acquire_slot gamma first || exit 1
        : > "$DSR_STATE_DIR/ready"
        sleep 0.3
        selector_release_slot gamma first
    ) > "$DSR_STATE_DIR/holder.log" 2>&1 &
    local holder=$!
    wait_file "$DSR_STATE_DIR/ready" || return 1
    selector_acquire_slot gamma second --wait || return 1
    wait "$holder" || return 1
    [[ "$(selector_get_usage gamma)" == 1 ]] || return 1
    selector_release_slot gamma second
}
expect 'waiting worker proceeds after the previous owner releases capacity' 0 '' lease_wait_success

lease_independent_hosts() {
    lease_env independent mkdir || return 1
    mkdir "$_SELECTOR_STATE_DIR/mutexes/alpha.d" || return 1
    DSR_SELECTOR_LOCK_TIMEOUT=0 selector_acquire_slot gamma independent || return 1
    selector_release_slot gamma independent
}
expect 'one blocked host mutex does not block another host' 0 '' lease_independent_hosts

lease_slot_link() {
    lease_env slot-link || return 1
    _sel_prepare_host gamma || return 1
    printf 'keep\n' > "$DSR_STATE_DIR/outside"
    ln -s "$DSR_STATE_DIR/outside" "$_SELECTOR_LOCKS_DIR/gamma/redirect.lock" || return 1
    local status=0
    selector_acquire_slot gamma redirect || status=$?
    [[ $status -eq 4 && "$(cat "$DSR_STATE_DIR/outside")" == keep ]]
}
expect 'slot symlinks are rejected without touching their target' 0 '' lease_slot_link

lease_disable_during_build() {
    lease_env disable-during-build || return 1
    selector_acquire_slot gamma existing || return 1
    jq '.hosts.gamma.enabled=false' "$DSR_HOSTS_FILE" > "$DSR_STATE_DIR/new-config"
    mv "$DSR_STATE_DIR/new-config" "$DSR_HOSTS_FILE" || return 1
    local status=0 started=$SECONDS
    selector_acquire_slot gamma new --wait || status=$?
    [[ $status -eq 2 && $((SECONDS - started)) -lt 2 && "$(selector_get_usage gamma)" == 1 ]] || return 1
    selector_release_slot gamma existing
}
expect 'disabled hosts refuse new work immediately while existing owners can release' 0 '' lease_disable_during_build

lease_shared_state() (
    local mode="$1" holder="" status=0
    export DSR_HOSTS_FILE="$work/original.json" DSR_SELECTOR_STATE_DIR="$work/shared-$mode/selector"
    export DSR_STATE_DIR="$work/shared-$mode/private-one"
    mkdir -p "$work/shared-$mode" || return 1
    trap 'if [[ -n "$holder" ]]; then kill -TERM "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true; fi' EXIT
    (
        selector_acquire_slot gamma shared-owner || exit 1
        : > "$work/shared-$mode/ready"
        deadline=$((SECONDS + 10))
        until [[ -f "$work/shared-$mode/release" ]]; do
            ((SECONDS < deadline)) || exit 1
            sleep .02 || exit 1
        done
        selector_release_slot gamma shared-owner
    ) > "$work/shared-$mode/owner.log" 2>&1 &
    holder=$!
    wait_file "$work/shared-$mode/ready" || return 1
    export DSR_STATE_DIR="$work/shared-$mode/private-two"
    [[ "$(selector_get_usage gamma)" == 1 ]] || return 1
    selector_acquire_slot gamma contender || status=$?
    [[ $status -eq 2 ]] || return 1
    # Distinct hosts remain independent in the same scheduling namespace.
    selector_acquire_slot alpha independent || return 1
    selector_release_slot alpha independent || return 1
    if [[ "$mode" == crash ]]; then
        kill -KILL "$holder" || return 1
        wait "$holder" 2>/dev/null || true
        holder=""
        [[ "$(selector_get_usage gamma)" == 0 &&
           -f "$DSR_SELECTOR_STATE_DIR/locks/gamma/shared-owner.lock" ]] || return 1
        selector_acquire_slot gamma recovered || return 1
        [[ ! -e "$DSR_SELECTOR_STATE_DIR/locks/gamma/shared-owner.lock" ]] || return 1
        selector_release_slot gamma recovered || return 1
    else
        : > "$work/shared-$mode/release"
        wait "$holder" || return 1
        holder=""
    fi
    [[ "$(selector_get_usage gamma)" == 0 &&
       ! -e "$work/shared-$mode/private-one" && ! -e "$work/shared-$mode/private-two" ]]
)
expect 'independent build state shares only host leases when requested' 0 '' lease_shared_state normal
expect 'dead owner recovery works across independent build states' 0 '' lease_shared_state crash

lease_invalid_shared_state() (
    local selected="$1" status=0
    export DSR_STATE_DIR="$work/invalid-shared-state"
    export DSR_SELECTOR_STATE_DIR="$selected"
    selector_acquire_slot gamma invalid || status=$?
    [[ $status -eq 4 && ! -e "$DSR_STATE_DIR" ]]
)
for invalid in relative / "$work/trailing/" "$work/dot/." "$work/parent/.." "$work/../escape"; do
    expect 'invalid shared scheduler path refuses before private state creation' 0 '' lease_invalid_shared_state "$invalid"
done

printf 'Host scheduling: %s passed, %s failed\n' "$passed" "$failed"
[[ $failed -eq 0 ]]
