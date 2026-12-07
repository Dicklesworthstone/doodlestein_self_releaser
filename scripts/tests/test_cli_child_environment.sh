#!/usr/bin/env bash
# The dsr CLI must not hand its module functions to the processes it executes.
# macOS limits arguments plus environment to 1 MiB (ARG_MAX). `dsr build` used
# to export about 450 module functions (~0.9-1 MB), which left little room for
# any child: jq with a JSON plan, ssh with a build program, the local build
# shell and the compiler and linker under it. The explicit Zig validator of
# GH #37 was the first child to fail with E2BIG on a Mac controller.
#
# 1. A real `dsr --json --dry-run build` (plan only: no build, staging, upload
#    or network) for a tagged Rust fixture runs with a jq probe first on PATH.
#    The probe records the environment of every jq exec. Started from a clean
#    environment, no child may receive any exported Bash function: the CLI
#    exports none, so any byte here is a module that lost its guard.
# 2. Control: functions the caller exports still reach those children (dsr
#    leaves its caller's environment alone) and are the only ones they
#    receive; the probe measures them, so a silent probe cannot pass check 1.
# 3. Every module with export statements, sourced together the way the CLI
#    loads them, exports no function; sourced as a library, the same modules
#    still export every function their export statements name, for callers'
#    fresh Bash children.
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
# Size of each of the control's two caller-exported functions. Together they
# exceed the room the old exports left on macOS (dsr itself failed E2BIG
# there); each stays under Linux's 128 KiB limit on a single argument or
# environment string (no caller can pass a longer one to any program).
CONTROL_BYTES=102400
for tool in git jq yq python3; do
    if ! command -v "$tool" >/dev/null; then
        printf 'SKIP: %s is required for the CLI child-environment checks\n' "$tool"
        exit 0
    fi
done
WORK=$(mktemp -d "${TMPDIR:-/tmp}/dsr-cli-child-env.XXXXXXXX") || exit 1
printf 'CLI child-environment evidence retained in %s\n' "$WORK" >&2
checks=0 failures=0
check() {
    local label="$1"
    shift
    checks=$((checks + 1))
    if "$@"; then
        printf 'ok %s - %s\n' "$checks" "$label"
    else
        printf 'not ok %s - %s\n' "$checks" "$label"
        failures=$((failures + 1))
    fi
}

# --- fixture: the public explicit-floor configuration of GH #37 -------------
mkdir -p "$WORK/source/src" "$WORK/config/repos.d" "$WORK/home" "$WORK/probe" || exit 1
printf '[package]\nname="example"\nversion="1.0.0"\nedition="2021"\n' > "$WORK/source/Cargo.toml"
printf 'version = 3\n[[package]]\nname="example"\nversion="1.0.0"\n' > "$WORK/source/Cargo.lock"
printf 'fn main() {}\n' > "$WORK/source/src/main.rs"
git init -q "$WORK/source" && git -C "$WORK/source" add . &&
    git -C "$WORK/source" -c user.name='DSR Fixture' -c user.email=dsr-fixture@example.invalid \
        -c commit.gpgsign=false commit -qm fixture && git -C "$WORK/source" tag v1.0.0 || exit 1
jq -cn --arg source "$WORK/source" '{tool_name:"example",repo:"owner/example",language:"rust",
    targets:["linux/amd64"],target_triples:{"linux/amd64":"x86_64-unknown-linux-gnu"},
    linux_glibc_floor:"2.28",build_cmd:"cargo zigbuild --target x86_64-unknown-linux-gnu.2.28",
    local_path:$source}' | yq -P > "$WORK/config/repos.d/example.yaml" || exit 1
printf 'tools: {}\n' > "$WORK/config/repos.yaml"
printf 'schema_version: "1.0.0"\n' > "$WORK/config/config.yaml"

# --- jq probe: record what each exec received, then run the real jq ---------
REAL_JQ=$(command -v jq)
printf '%s\n' '#!/usr/bin/env python3' \
    'import json, os, sys' \
    'env = os.environb' \
    'functions = [(k, v) for k, v in env.items() if k.startswith(b"BASH_FUNC_")]' \
    'record = {"env_bytes": sum(len(k) + len(v) + 2 for k, v in env.items()),' \
    '          "functions": len(functions),' \
    '          "function_bytes": sum(len(k) + len(v) + 2 for k, v in functions)}' \
    'with open(os.environ["DSR_TEST_CHILD_ENV_LOG"], "a") as log:' \
    '    log.write(json.dumps(record) + "\n")' \
    'real = os.environ["DSR_TEST_REAL_JQ"]' \
    'os.execv(real, [real] + sys.argv[1:])' > "$WORK/probe/jq" || exit 1
chmod 755 "$WORK/probe/jq" || exit 1

# Run the real CLI from a clean environment (no inherited Bash functions or
# shell-startup hooks), plus any extra NAME=VALUE pairs given.
run_build() {
    local label="$1"
    shift
    env -i PATH="$WORK/probe:$PATH" HOME="$WORK/home" TMPDIR="${TMPDIR:-/tmp}" LANG=C \
        DSR_TEST_CHILD_ENV_LOG="$WORK/$label.jsonl" DSR_TEST_REAL_JQ="$REAL_JQ" \
        DSR_CONFIG_DIR="$WORK/config" DSR_CONFIG_FILE="$WORK/config/config.yaml" \
        DSR_REPOS_FILE="$WORK/config/repos.yaml" DSR_HOSTS_FILE="$WORK/no-hosts.yaml" \
        DSR_STATE_DIR="$WORK/$label-state" DSR_CACHE_DIR="$WORK/$label-cache" "$@" \
        bash "$ROOT/dsr" --json --dry-run build example --version 1.0.0 \
        > "$WORK/$label.stdout" 2> "$WORK/$label.stderr"
}
planned() {
    "$REAL_JQ" -e '.command == "build" and .exit_code == 0 and .details.mode == "dry_run"' \
        "$WORK/$1.stdout" >/dev/null
}
probed() { [[ -s "$WORK/$1.jsonl" ]]; }
max_function_bytes() { "$REAL_JQ" -s 'map(.function_bytes) | max // 0' "$WORK/$1.jsonl"; }
max_functions() { "$REAL_JQ" -s 'map(.functions) | max // 0' "$WORK/$1.jsonl"; }
min_functions() { "$REAL_JQ" -s 'map(.functions) | min // 0' "$WORK/$1.jsonl"; }
none_exported() { (( $(max_functions "$1") == 0 && $(max_function_bytes "$1") == 0 )); }

plan_rc=0
run_build plan || plan_rc=$?
plan_reached() { [[ $plan_rc == 0 ]] && planned plan; }
check 'dry-run build of the explicit-floor fixture reaches its plan' plan_reached
check 'the probe recorded the execs of that build' probed plan
check 'children received no exported Bash functions' none_exported plan
printf '# dry-run build: %s jq execs, max %s exported function bytes, max %s environment bytes\n' \
    "$(wc -l < "$WORK/plan.jsonl")" "$(max_function_bytes plan)" \
    "$("$REAL_JQ" -s 'map(.env_bytes) | max // 0' "$WORK/plan.jsonl")"

# Two large caller-exported functions, carried by the caller's environment the
# way Bash encodes them. (Before the CLI kept its own functions private, this
# caller environment alone made dsr fail with E2BIG on macOS while it was
# still loading its modules.) Every child must receive both, and only them.
filler=$(printf '%*s' "$CONTROL_BYTES" '' | tr ' ' x)
control_rc=0
run_build control "BASH_FUNC_dsr_test_caller_function_a%%=() { : $filler; }" \
    "BASH_FUNC_dsr_test_caller_function_b%%=() { : $filler; }" || control_rc=$?
control_measured() {
    [[ $control_rc == 0 ]] && planned control && probed control &&
        (( $(min_functions control) == 2 && $(max_functions control) == 2 &&
           $(max_function_bytes control) >= 2 * CONTROL_BYTES ))
}
check "the caller's exported functions reach the children as the only ones and are measured" control_measured

# --- modules: CLI loading versus library loading -----------------------------
mapfile -t modules < <(grep -l '^export -f' "$ROOT"/src/*.sh | sort)
# Measured in the shell, not by an exec: with every module exported as a
# library, macOS refuses to start any program from that environment (E2BIG).
# Each exported function travels as BASH_FUNC_<name>%%=<definition>, which is
# `declare -f` output plus 13 bytes, within a few bytes.
module_function_bytes() {
    local mode="$1"
    env -i PATH="$PATH" HOME="$WORK/home" TMPDIR="${TMPDIR:-/tmp}" LANG=C \
        bash --noprofile --norc -c '
        mode=$1
        shift
        if [[ "$mode" == cli ]]; then
            _DSR_CLI_PRIVATE_FUNCTIONS=true
        fi
        for module in "$@"; do
            source "$module" >/dev/null || exit 3
        done
        total=0
        while read -r _ _ name; do
            definition=$(declare -f "$name")
            total=$((total + ${#definition} + 13))
        done < <(declare -Fx)
        printf "%s\n" "$total"
    ' module-sweep "$mode" "${modules[@]}"
}
cli_bytes=$(module_function_bytes cli) || cli_bytes=''
library_bytes=$(module_function_bytes library) || library_bytes=''
printf '# %s modules with export statements: %s exported function bytes as loaded by the CLI, %s as a library\n' \
    "${#modules[@]}" "${cli_bytes:-error}" "${library_bytes:-error}"
cli_exports_none() {
    [[ ${#modules[@]} -gt 0 && "$cli_bytes" =~ ^[0-9]+$ ]] && (( cli_bytes == 0 ))
}
# Library mode is a contract with callers: every function a module names on an
# export line (up to a redirection or `||`) must reach their Bash children.
awk '/^export -f/ { for (i = 3; i <= NF && $i ~ /^[A-Za-z_][A-Za-z0-9_]*$/; i++) print $i }' \
    "${modules[@]}" | LC_ALL=C sort -u > "$WORK/listed-exports"
env -i PATH="$PATH" HOME="$WORK/home" TMPDIR="${TMPDIR:-/tmp}" LANG=C \
    bash --noprofile --norc -c '
    for module in "$@"; do
        source "$module" >/dev/null || exit 3
    done
    declare -Fx | while read -r _ _ name; do printf "%s\n" "$name"; done
' library-names "${modules[@]}" | LC_ALL=C sort -u > "$WORK/library-exports"
library_names_rc=${PIPESTATUS[0]}
missing_exports=$(LC_ALL=C comm -23 "$WORK/listed-exports" "$WORK/library-exports")
printf '# loaded as a library: %s of the %s functions named on export lines are exported\n' \
    "$(LC_ALL=C comm -12 "$WORK/listed-exports" "$WORK/library-exports" | wc -l | tr -d ' ')" \
    "$(wc -l < "$WORK/listed-exports" | tr -d ' ')"
[[ -z "$missing_exports" ]] || printf '# not exported as a library: %s\n' "${missing_exports//$'\n'/ }"
library_exports_all() {
    [[ $library_names_rc == 0 && -s "$WORK/listed-exports" && -z "$missing_exports" &&
       "$library_bytes" =~ ^[0-9]+$ ]] && (( library_bytes > 0 ))
}
check "no module loaded the CLI's way exports a function" cli_exports_none
check 'the same modules loaded as a library export every function they name for export' library_exports_all

printf '%s checks, %s failures\n' "$checks" "$failures"
((failures == 0))
