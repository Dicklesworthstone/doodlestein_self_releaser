#!/usr/bin/env bash
# Real offline Cargo builds through the native launcher and scheduler. Both
# libc variants execute locally; compiler, staging, collection and state are
# production code. The fixture has no registry or network dependencies.
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
for dependency in bash cargo rustc git jq yq python3 tar gzip; do
    command -v "$dependency" >/dev/null 2>&1 || {
        printf 'SKIP: native variant integration requires %s\n' "$dependency"
        exit 0
    }
done
[[ $(uname -s) == Linux ]] || { printf 'SKIP: GNU/musl native fixtures require Linux\n'; exit 0; }
case "$(uname -m)" in
    x86_64|amd64) PLATFORM=linux/amd64; TRIPLE_ARCH=x86_64 ;;
    aarch64|arm64) PLATFORM=linux/arm64; TRIPLE_ARCH=aarch64 ;;
    *) printf 'SKIP: no runnable GNU/musl fixture for this architecture\n'; exit 0 ;;
esac
GNU_TRIPLE="$TRIPLE_ARCH-unknown-linux-gnu"
MUSL_TRIPLE="$TRIPLE_ARCH-unknown-linux-musl"
for triple in "$GNU_TRIPLE" "$MUSL_TRIPLE"; do
    stdlib=$(rustc --print target-libdir --target "$triple") || exit 3
    if [[ ! -d "$stdlib" ]] || ! compgen -G "$stdlib/libstd-*.rlib" >/dev/null; then
        printf 'SKIP: native variant integration needs real Rust std for %s\n' "$triple"
        exit 0
    fi
done

WORK=$(mktemp -d "${TMPDIR:-/tmp}/dsr-native-variants.XXXXXXXX") || exit 1
printf 'Fixtures: %s\n' "$WORK"
mkdir -p "$WORK/config/repos.d" "$WORK/source/src" "$WORK/state" "$WORK/ambient-cargo" || exit 1
export DSR_CONFIG_DIR="$WORK/config" DSR_CACHE_DIR="$WORK/cache" DSR_STATE_DIR="$WORK/state"
export DSR_REPOS_FILE="$WORK/config/repos.yaml" DSR_HOSTS_FILE="$WORK/config/hosts.yaml"
export ACT_CONFIG_DIR="$WORK/config" ACT_REPOS_DIR="$WORK/config/repos.d" NO_COLOR=1
export DSR_DISABLE_HOST_SELECTOR=1 RCH_DISABLED=1 RCH_CARGO_WRAPPER_BYPASS=1
# This dependency-free fixture seeds the production private cache from an
# empty Cargo home, without copying an unrelated developer registry.
export CARGO_HOME="$WORK/ambient-cargo"
# shellcheck source=../../src/logging.sh
source "$ROOT/src/logging.sh"
# shellcheck source=../../src/config.sh
source "$ROOT/src/config.sh"
# shellcheck source=../../src/build_state.sh
source "$ROOT/src/build_state.sh"
# shellcheck source=../../src/act_runner.sh
source "$ROOT/src/act_runner.sh"
# shellcheck source=../../src/artifact_naming.sh
source "$ROOT/src/artifact_naming.sh"
# shellcheck source=../../src/host_selector.sh
source "$ROOT/src/host_selector.sh"
# Direct native calls use the same real admission checks as the CLI loader.
# shellcheck source=../../src/host_health.sh
source "$ROOT/src/host_health.sh"

PASS=0 FAIL=0 STATUS=0
check() {
    local label="$1"; shift
    if "$@"; then
        PASS=$((PASS + 1)); printf 'PASS: %s\n' "$label"
    else
        FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$label" >&2
    fi
}
run_code() {
    local label="$1" expected="$2" prefix="$3"; shift 3
    STATUS=0
    "$@" > "$prefix.out" 2> "$prefix.log" || STATUS=$?
    check "$label (exit $STATUS)" test "$STATUS" -eq "$expected"
    if [[ "$STATUS" != "$expected" ]]; then cat "$prefix.log" >&2; fi
    # Native stdout includes the actual Cargo diagnostic stream, followed by
    # one compact production receipt. Keep both rather than mocking transport.
    grep '^{.*}$' "$prefix.out" | tail -1 > "$prefix.json"
}
event_count() {
    local target="$1"
    awk -v target="$target" '$0 == target {n++} END {print n+0}' "$WORK/build-events"
}
check_binary() {
    local label="$1" receipt="$2" triple="$3" marker="$4" artifact
    check "$label receipt records the selected target" jq -e --arg target "$triple" \
        '.status == "success" and .method == "native" and .target_triple == $target' "$receipt"
    artifact=$(jq -r '.artifact_path // empty' "$receipt")
    check "$label collected executable exists" test -x "$artifact"
    if [[ -x "$artifact" ]]; then
        check "$label executable has the correct compiled libc" test "$("$artifact")" = "nativevariants $marker"
    fi
}

cat > "$WORK/source/Cargo.toml" <<'TOML'
[package]
name = "nativevariants"
version = "1.2.3"
edition = "2021"
TOML
cat > "$WORK/source/src/main.rs" <<'RUST'
fn main() {
    println!("nativevariants {}", if cfg!(target_env = "musl") { "musl" } else { "gnu" });
}
RUST
printf 'Native variant fixture license\nRedistribution of these test binaries is permitted.\n' > "$WORK/source/LICENSE"
cat > "$WORK/source/build.rs" <<'RUST'
use std::{env, fs::OpenOptions, io::Write, path::Path};
fn main() {
    let target = env::var("TARGET").unwrap();
    assert_eq!(env::var("DSR_TARGET_TRIPLE").unwrap(), target);
    let mut events = OpenOptions::new().create(true).append(true)
        .open(env::var("DSR_NATIVE_EVENTS").unwrap()).unwrap();
    writeln!(events, "{target}").unwrap();
    if target.ends_with("-musl") && Path::new(&env::var("DSR_NATIVE_FAIL_MUSL").unwrap()).exists() {
        panic!("deliberate real musl build-script failure for resume");
    }
}
RUST
cargo generate-lockfile --offline --manifest-path "$WORK/source/Cargo.toml" || exit 1
git -C "$WORK/source" init -q -b main || exit 1
git -C "$WORK/source" add Cargo.toml Cargo.lock src/main.rs build.rs LICENSE || exit 1
git -C "$WORK/source" -c user.name=Fixture -c user.email=fixture@example.invalid \
    commit -qm 'real native variant crate' || exit 1
cat > "$DSR_HOSTS_FILE" <<YAML
schema_version: "1.0.0"
hosts:
  localnative:
    platform: $PLATFORM
    connection: local
    concurrency: 2
platform_mapping:
  "$PLATFORM": localnative
YAML
cat > "$ACT_REPOS_DIR/nativevariants.yaml" <<YAML
tool_name: nativevariants
repo: example/nativevariants
local_path: $WORK/source
language: rust
binary_name: nativevariants
build_cmd: cargo build --release --locked --offline
linux_glibc_floor: native
targets: ["$PLATFORM"]
act_job_map:
  "$PLATFORM": null
target_triples:
  "$PLATFORM": ["$GNU_TRIPLE", "$MUSL_TRIPLE"]
artifact_naming: '\${name}-\${version}-\${target_triple}'
install_script_compat: '\${name}-\${target_triple}'
archive_format:
  linux: tar.gz
include_files: [LICENSE]
env:
  PATH: "$PATH"
  CARGO_TARGET_DIR: "$WORK/shared-cargo-target"
  DSR_NATIVE_EVENTS: "$WORK/build-events"
  DSR_NATIVE_FAIL_MUSL: "$WORK/fail-musl"
YAML
: > "$WORK/build-events"

# Verify real host-slot custody where the execution environment permits it.
# Some hosted PID namespaces cannot attest a process start time. That narrow
# infrastructure boundary may be disabled, explicitly reported, without
# replacing any native compiler, worker, staging or state implementation.
capacity_status=0
(
    # The scheduler reserves in a background worker, whose BASHPID may be
    # hidden even when the top-level shell happens to have a visible PID.
    selector_acquire_slot localnative fixture-probe || exit $?
    selector_release_slot localnative fixture-probe
) > "$WORK/capacity.out" 2> "$WORK/capacity.log" &
capacity_pid=$!
wait "$capacity_pid" || capacity_status=$?
if [[ $capacity_status -eq 0 ]]; then
    printf 'Capacity: genuine local host reservation enabled\n'
else
    printf 'Capacity: unavailable (status %s); only reservation boundary disabled\n' "$capacity_status"
    cat "$WORK/capacity.log" >&2
    selector_acquire_slot() { return 0; }
    selector_release_slot() { return 0; }
fi

for variant in gnu musl; do
    triple="$TRIPLE_ARCH-unknown-linux-$variant"
    selected_env=$(act_get_build_env nativevariants "$PLATFORM" "$triple")
    check "$variant environment selects the requested compiler target" test \
        "$(act_get_build_env_value "$selected_env" CARGO_BUILD_TARGET)" = "$triple"
    run_code "direct native $variant build" 0 "$WORK/direct-$variant" \
        act_run_native_build nativevariants "$PLATFORM" 1.2.3 \
        11111111-1111-4111-8111-111111111111 '' '' '' localnative "$triple"
    check_binary "direct $variant" "$WORK/direct-$variant.json" "$triple" "$variant"
done
GNU_PATH=$(jq -r '.artifact_path // empty' "$WORK/direct-gnu.json")
MUSL_PATH=$(jq -r '.artifact_path // empty' "$WORK/direct-musl.json")
check 'same-run native variants have different artifact destinations' test "$GNU_PATH" != "$MUSL_PATH"
check 'same-run native variants have different log paths' test \
    "$(jq -r '.log_file' "$WORK/direct-gnu.json")" != "$(jq -r '.log_file' "$WORK/direct-musl.json")"
check 'configured Cargo target base keeps GNU and musl outputs separate' test \
    "$(jq -r '.cargo_isolation.target_dir' "$WORK/direct-gnu.json")" != \
    "$(jq -r '.cargo_isolation.target_dir' "$WORK/direct-musl.json")"
check 'both private target directories honor the configured base' jq -e --arg base "$WORK/shared-cargo-target/" \
    '.cargo_isolation.target_dir | startswith($base)' "$WORK/direct-gnu.json" "$WORK/direct-musl.json"
if [[ -x "$GNU_PATH" ]]; then
    check 'collecting musl preserves the earlier GNU executable' test "$("$GNU_PATH")" = 'nativevariants gnu'
fi

# Configuration and literal command targets must agree with the selected
# variant before any compiler invocation, so no GNU output can be relabeled.
cp "$ACT_REPOS_DIR/nativevariants.yaml" "$WORK/reviewed-config.yaml" || exit 1
EVENTS_BEFORE=$(wc -l < "$WORK/build-events")
GNU_TARGET="$GNU_TRIPLE" yq -i '.env.CARGO_BUILD_TARGET = strenv(GNU_TARGET)' "$ACT_REPOS_DIR/nativevariants.yaml" || exit 1
run_code 'conflicting configured Cargo target is refused' 4 "$WORK/conflicting-env" \
    act_run_native_build nativevariants "$PLATFORM" 1.2.3 \
    22222222-2222-4222-8222-222222222222 '' '' '' localnative "$MUSL_TRIPLE"
cp "$WORK/reviewed-config.yaml" "$ACT_REPOS_DIR/nativevariants.yaml" || exit 1
GNU_TARGET="$GNU_TRIPLE" yq -i '.build_cmd = "cargo build --release --locked --offline --target " + strenv(GNU_TARGET)' \
    "$ACT_REPOS_DIR/nativevariants.yaml" || exit 1
run_code 'conflicting literal Cargo command target is refused' 4 "$WORK/conflicting-command" \
    act_run_native_build nativevariants "$PLATFORM" 1.2.3 \
    33333333-3333-4333-8333-333333333333 '' '' '' localnative "$MUSL_TRIPLE"
cp "$WORK/reviewed-config.yaml" "$ACT_REPOS_DIR/nativevariants.yaml" || exit 1
check 'target conflicts never reach the real build script' test "$(wc -l < "$WORK/build-events")" -eq "$EVENTS_BEFORE"

run_code 'parallel native matrix builds both configured variants' 0 "$WORK/parallel" \
    act_orchestrate_build nativevariants 1.2.3 --parallel-jobs 2 \
    --output-dir "$WORK/parallel-output" -- "$PLATFORM"
check 'parallel summary counts two independent tasks' jq -e \
    '.status == "success" and .summary == {total:2,success:2,failed:0}' "$WORK/parallel.json"
check 'parallel tasks retain one platform and two explicit triples' jq -e \
    --arg platform "$PLATFORM" --arg gnu "$GNU_TRIPLE" --arg musl "$MUSL_TRIPLE" \
    '([.targets[].platform] | unique) == [$platform] and
     ([.targets[].target_triple] | sort) == ([$gnu,$musl] | sort) and
     ([.targets[].task_key] | unique | length) == 2' "$WORK/parallel.json"
for variant in gnu musl; do
    triple="$TRIPLE_ARCH-unknown-linux-$variant"
    jq --arg target "$triple" '.targets[] | select(.target_triple == $target)' \
        "$WORK/parallel.json" > "$WORK/parallel-$variant.json"
    check_binary "parallel $variant" "$WORK/parallel-$variant.json" "$triple" "$variant"
done

# A genuine failing Cargo build script affects only musl. Resume must retain
# the GNU receipt and rebuild only the failed variant with its own attempt.
: > "$WORK/fail-musl"
run_code 'one variant may fail without losing the completed variant' 1 "$WORK/failed" \
    act_orchestrate_build nativevariants 1.2.4 --parallel-jobs 2 \
    --output-dir "$WORK/resume-output" -- "$PLATFORM"
check 'failed matrix records exactly one success and one failure' jq -e \
    '.summary == {total:2,success:1,failed:1}' "$WORK/failed.json"
FAILED_RUN=$(jq -r '.run_id // empty' "$WORK/failed.json")
GNU_BEFORE=$(event_count "$GNU_TRIPLE")
MUSL_BEFORE=$(event_count "$MUSL_TRIPLE")
GNU_COMPLETED_PATH=$(jq -r --arg target "$GNU_TRIPLE" \
    '.targets[] | select(.target_triple == $target) | .artifact_path' "$WORK/failed.json")
mv "$WORK/fail-musl" "$WORK/fail-musl.disabled" || exit 1
run_code 'resume completes the failed native variant' 0 "$WORK/resumed" \
    act_orchestrate_build nativevariants 1.2.4 --parallel-jobs 2 \
    --resume-run-id "$FAILED_RUN" --output-dir "$WORK/resume-output" -- "$PLATFORM"
check 'resume succeeds for both variants' jq -e \
    '.status == "success" and .summary == {total:2,success:2,failed:0}' "$WORK/resumed.json"
check 'resume does not invoke the completed GNU compiler task again' test "$(event_count "$GNU_TRIPLE")" -eq "$GNU_BEFORE"
check 'resume invokes the failed musl compiler task exactly once' test "$(event_count "$MUSL_TRIPLE")" -eq "$((MUSL_BEFORE + 1))"
check 'resume retains the original completed GNU artifact' test "$GNU_COMPLETED_PATH" = \
    "$(jq -r --arg target "$GNU_TRIPLE" '.targets[] | select(.target_triple == $target) | .artifact_path' "$WORK/resumed.json")"
build_state_get nativevariants 1.2.4 "$FAILED_RUN" > "$WORK/resumed-state.json"
check 'checkpoint preserves distinct configured variant tasks' jq -e \
    --arg gnu "$GNU_TRIPLE" --arg musl "$MUSL_TRIPLE" \
    '(.context.build_tasks | length) == 2 and
     ([.context.build_tasks[].target_triple] | sort) == ([$gnu,$musl] | sort)' "$WORK/resumed-state.json"
for variant in gnu musl; do
    triple="$TRIPLE_ARCH-unknown-linux-$variant"
    jq --arg target "$triple" '.targets[] | select(.target_triple == $target)' \
        "$WORK/resumed.json" > "$WORK/resumed-$variant.json"
    check_binary "resumed $variant" "$WORK/resumed-$variant.json" "$triple" "$variant"
done

EVENTS_BEFORE=$(wc -l < "$WORK/build-events")
GNU_TARGET="$GNU_TRIPLE" MUSL_TARGET="$MUSL_TRIPLE" TARGET_PLATFORM="$PLATFORM" \
    yq -i '.target_triples[strenv(TARGET_PLATFORM)] = [strenv(MUSL_TARGET),strenv(GNU_TARGET)]' \
    "$ACT_REPOS_DIR/nativevariants.yaml" || exit 1
run_code 'resume refuses a changed primary and variant task plan' 4 "$WORK/changed-plan" \
    act_orchestrate_build nativevariants 1.2.4 --parallel-jobs 2 \
    --resume-run-id "$FAILED_RUN" --output-dir "$WORK/resume-output" -- "$PLATFORM"
check 'changed variant plan is refused before any compiler task' test "$(wc -l < "$WORK/build-events")" -eq "$EVENTS_BEFORE"
cp "$WORK/reviewed-config.yaml" "$ACT_REPOS_DIR/nativevariants.yaml" || exit 1

# Continue through the real command coordinator, native scheduler, manifest
# collector, archive packager and JSON response. Source command definitions
# without invoking CLI dispatch so the tested local capacity boundary remains
# the same one diagnosed above. There is no workflow or compiler substitute.
# shellcheck source=../../src/git_ops.sh
source "$ROOT/src/git_ops.sh"
# shellcheck source=../../src/packaging.sh
source "$ROOT/src/packaging.sh"
export SCRIPT_DIR="$ROOT"
declare -A _DSR_LOADED_MODULES=([packaging]=1 [artifact_naming]=1)
# shellcheck disable=SC1090
source <(awk '/^(_dsr_require|cmd_build)\(\) \{/{copy=1} copy{print} copy && /^\}/{copy=0}' "$ROOT/dsr") || exit 1
# The JSON envelope contains an unindented heredoc closing brace.
# shellcheck disable=SC1090
source <(awk '/^json_envelope\(\) \{/{copy=1} copy{print} copy && /^# ====/{exit}' "$ROOT/dsr") || exit 1
export JSON_MODE=true DRY_RUN=false VERBOSE=false DSR_VERSION=fixture
OUTPUT="$WORK/command-output"
STATUS=0
cmd_build nativevariants --version 1.2.5 --no-sync --jobs 2 --output-dir "$OUTPUT" \
    > "$WORK/command-build.json" 2> "$WORK/command-build.log" || STATUS=$?
check 'complete native command packages both real libc variants' test "$STATUS" -eq 0
if [[ $STATUS -ne 0 ]]; then cat "$WORK/command-build.log" >&2; fi
check 'native command emits one successful JSON envelope' jq -es \
    'length == 1 and .[0].command == "build" and .[0].status == "success" and
     .[0].details.total == 2 and .[0].details.success == 2 and .[0].details.failed == 0' "$WORK/command-build.json"
check 'command JSON preserves both variant result rows' jq -e \
    --arg platform "$PLATFORM" --arg gnu "$GNU_TRIPLE" --arg musl "$MUSL_TRIPLE" \
    '([.details.targets[].platform] | unique) == [$platform] and
     ([.details.targets[].target_triple] | sort) == ([$gnu,$musl] | sort)' "$WORK/command-build.json"
MANIFEST="$OUTPUT/nativevariants-v1.2.5-manifest.json"
check 'native command publishes a local manifest' test -f "$MANIFEST"
if [[ -f "$MANIFEST" ]]; then
    for variant in gnu musl; do
        triple="$TRIPLE_ARCH-unknown-linux-$variant"
        archive="nativevariants-1.2.5-$triple.tar.gz"
        compat="nativevariants-$triple.tar.gz"
        check "$variant package and alias retain their explicit triple" jq -e \
            --arg triple "$triple" --arg archive "$archive" --arg compat "$compat" \
            '[.artifacts[] | select(.name == $archive or .name == $compat)] |
             length == 2 and all(.[]; .target_triple == $triple and .archive_format == "tar.gz")' "$MANIFEST"
        check "$variant native archive contains the canonical binary and license" test \
            "$(tar -tzf "$OUTPUT/$archive" 2>/dev/null | sort)" = $'LICENSE\nnativevariants'
        check "$variant package preserves the configured license bytes" test \
            "$(tar -xOzf "$OUTPUT/$archive" LICENSE 2>/dev/null)" = "$(cat "$WORK/source/LICENSE")"
        if tar -xOzf "$OUTPUT/$archive" nativevariants > "$WORK/packaged-$variant"; then
            chmod +x "$WORK/packaged-$variant" || exit 1
            check "$variant packaged executable retains its libc bytes" test \
                "$("$WORK/packaged-$variant")" = "nativevariants $variant"
        else
            check "$variant packaged executable retains its libc bytes" false
        fi
        check "$variant compatibility archive keeps identical package bytes" cmp -s "$OUTPUT/$archive" "$OUTPUT/$compat"
        archive_sha=$(_act_sha256 "$OUTPUT/$archive")
        check "$variant manifest digest binds the packaged bytes" jq -e \
            --arg archive "$archive" --arg digest "$archive_sha" \
            'any(.artifacts[]; .name == $archive and .sha256 == $digest)' "$MANIFEST"
    done
fi

# A partially completed public build has already collected GNU into its
# output directory. Resume must preserve the original worker's exact byte and
# inode receipts while admitting only the newly successful musl attempt.
COMMAND_RESUME_OUTPUT="$WORK/command-resume-output"
: > "$WORK/fail-musl"
STATUS=0
cmd_build nativevariants --version 1.2.6 --no-sync --jobs 2 --output-dir "$COMMAND_RESUME_OUTPUT" \
    > "$WORK/command-partial.json" 2> "$WORK/command-partial.log" || STATUS=$?
check 'public command reports one genuine native variant failure' test "$STATUS" -eq 1
check 'public partial JSON identifies both variant tasks' jq -e \
    --arg gnu "$GNU_TRIPLE" --arg musl "$MUSL_TRIPLE" \
    '.status == "partial" and .details.total == 2 and .details.success == 1 and .details.failed == 1 and
     ([.details.targets[].target_triple] | sort) == ([$gnu,$musl] | sort)' "$WORK/command-partial.json"
build_state_get nativevariants 1.2.6 > "$WORK/command-partial-state.json" || exit 1
COMMAND_RUN=$(jq -r '.run_id' "$WORK/command-partial-state.json")
GNU_KEY="$PLATFORM@$GNU_TRIPLE"
MUSL_KEY="$PLATFORM@$MUSL_TRIPLE"
GNU_ORIGINAL_RECEIPTS=$(jq -c --arg key "$GNU_KEY" \
    '.target_statuses[$key].result.resume_artifacts' "$WORK/command-partial-state.json")
GNU_ORIGINAL_PATH=$(jq -r --arg key "$GNU_KEY" \
    '.target_statuses[$key].result.artifact_path' "$WORK/command-partial-state.json")
GNU_ORIGINAL_IDENTITY=$(_act_file_identity "$GNU_ORIGINAL_PATH") || exit 1
GNU_ORIGINAL_SHA=$(_act_sha256 "$GNU_ORIGINAL_PATH") || exit 1
GNU_BEFORE=$(event_count "$GNU_TRIPLE")
MUSL_BEFORE=$(event_count "$MUSL_TRIPLE")

STATUS=0
cmd_build nativevariants --version 1.2.6 --no-sync --jobs 2 --output-dir "$COMMAND_RESUME_OUTPUT" \
    > "$WORK/command-stale.json" 2> "$WORK/command-stale.log" || STATUS=$?
check 'fresh public build refuses output left by the partial attempt' test "$STATUS" -eq 1
check 'stale output refusal does not invoke either compiler task' test \
    "$(event_count "$GNU_TRIPLE")/$(event_count "$MUSL_TRIPLE")" = "$GNU_BEFORE/$MUSL_BEFORE"
check 'stale output refusal preserves the completed artifact inode' test \
    "$(_act_file_identity "$GNU_ORIGINAL_PATH")" = "$GNU_ORIGINAL_IDENTITY"
mv "$WORK/fail-musl" "$WORK/fail-musl-command.disabled" || exit 1
STATUS=0
cmd_build nativevariants --version 1.2.6 --no-sync --jobs 2 --resume="$COMMAND_RUN" \
    --output-dir "$COMMAND_RESUME_OUTPUT" > "$WORK/command-resumed.json" \
    2> "$WORK/command-resumed.log" || STATUS=$?
check 'public resume completes the existing native matrix and output' test "$STATUS" -eq 0
if [[ $STATUS -ne 0 ]]; then cat "$WORK/command-resumed.log" >&2; fi
check 'public resume reports both variants successful' jq -e \
    '.status == "success" and .details.total == 2 and .details.success == 2 and .details.failed == 0' \
    "$WORK/command-resumed.json"
check 'public resume leaves GNU compiler invocation count unchanged' test "$(event_count "$GNU_TRIPLE")" -eq "$GNU_BEFORE"
check 'public resume invokes only one additional musl compilation' test "$(event_count "$MUSL_TRIPLE")" -eq "$((MUSL_BEFORE + 1))"
build_state_get nativevariants 1.2.6 "$COMMAND_RUN" > "$WORK/command-resumed-state.json" || exit 1
check 'public resume retains the exact GNU byte and inode receipts' test "$GNU_ORIGINAL_RECEIPTS" = \
    "$(jq -c --arg key "$GNU_KEY" '.target_statuses[$key].result.resume_artifacts' "$WORK/command-resumed-state.json")"
check 'public resume retains the exact original GNU artifact path' test "$GNU_ORIGINAL_PATH" = \
    "$(jq -r --arg key "$GNU_KEY" '.target_statuses[$key].result.artifact_path' "$WORK/command-resumed-state.json")"
check 'public resume preserves actual GNU inode and bytes' test \
    "$(_act_file_identity "$GNU_ORIGINAL_PATH")/$(_act_sha256 "$GNU_ORIGINAL_PATH")" = "$GNU_ORIGINAL_IDENTITY/$GNU_ORIGINAL_SHA"
check 'public resume finalizes the original run only after packaging' jq -e \
    --arg run "$COMMAND_RUN" --arg gnu "$GNU_KEY" --arg musl "$MUSL_KEY" \
    '.run_id == $run and .status == "completed" and
     .target_statuses[$gnu].attempts == 1 and .target_statuses[$musl].attempts == 2' "$WORK/command-resumed-state.json"
COMMAND_RESUME_MANIFEST="$COMMAND_RESUME_OUTPUT/nativevariants-v1.2.6-manifest.json"
check 'public resume emits its final manifest' test -f "$COMMAND_RESUME_MANIFEST"
if [[ -f "$COMMAND_RESUME_MANIFEST" ]]; then
    for variant in gnu musl; do
        triple="$TRIPLE_ARCH-unknown-linux-$variant"
        archive="nativevariants-1.2.6-$triple.tar.gz"
        compat="nativevariants-$triple.tar.gz"
        check "resumed $variant has both manifest archive aliases" jq -e \
            --arg triple "$triple" --arg archive "$archive" --arg compat "$compat" \
            '[.artifacts[] | select(.name == $archive or .name == $compat)] |
             length == 2 and all(.[]; .target_triple == $triple)' "$COMMAND_RESUME_MANIFEST"
        check "resumed $variant archive preserves canonical members" test \
            "$(tar -tzf "$COMMAND_RESUME_OUTPUT/$archive" | sort)" = $'LICENSE\nnativevariants'
        check "resumed $variant archive preserves license bytes" test \
            "$(tar -xOzf "$COMMAND_RESUME_OUTPUT/$archive" LICENSE)" = "$(cat "$WORK/source/LICENSE")"
        tar -xOzf "$COMMAND_RESUME_OUTPUT/$archive" nativevariants > "$WORK/command-resumed-$variant" || exit 1
        chmod +x "$WORK/command-resumed-$variant" || exit 1
        check "resumed $variant archive contains the correct executable" test \
            "$("$WORK/command-resumed-$variant")" = "nativevariants $variant"
        check "resumed $variant compatibility alias retains exact archive bytes" \
            cmp -s "$COMMAND_RESUME_OUTPUT/$archive" "$COMMAND_RESUME_OUTPUT/$compat"
    done
fi

# Retry a previously successful direct musl lane with a real compiler failure.
# Existing collected bytes remain evidence, but a failed fresh attempt must
# not claim them as a new artifact or report stale success.
: > "$WORK/fail-musl"
MUSL_ORIGINAL_IDENTITY=$(_act_file_identity "$MUSL_PATH") || exit 1
MUSL_ORIGINAL_SHA=$(_act_sha256 "$MUSL_PATH") || exit 1
run_code 'failed fresh native attempt refuses its prior successful output' 6 "$WORK/direct-stale" \
    act_run_native_build nativevariants "$PLATFORM" 1.2.3 \
    11111111-1111-4111-8111-111111111111 '' '' '' localnative "$MUSL_TRIPLE"
check 'failed fresh attempt returns no publishable artifact path' jq -e \
    '.status == "failed" and .artifact_path == "" and .artifact_paths == []' "$WORK/direct-stale.json"
check 'failed fresh attempt leaves earlier musl evidence unchanged' test \
    "$(_act_file_identity "$MUSL_PATH")/$(_act_sha256 "$MUSL_PATH")" = "$MUSL_ORIGINAL_IDENTITY/$MUSL_ORIGINAL_SHA"
mv "$WORK/fail-musl" "$WORK/fail-musl-stale.disabled" || exit 1

# Generic legacy names still need one archive for every configured variant.
# The primary owns shared names; the nonprimary needs an unambiguous triple
# name rather than being left as an unpackaged raw executable.
yq -i '.artifact_naming = "${name}-${version}-${os}-${arch}" |
       .install_script_compat = "${name}-${os}-${arch}"' "$ACT_REPOS_DIR/nativevariants.yaml" || exit 1
GENERIC_OUTPUT="$WORK/generic-output"
STATUS=0
cmd_build nativevariants --version 1.2.7 --no-sync --jobs 2 --output-dir "$GENERIC_OUTPUT" \
    > "$WORK/generic-build.json" 2> "$WORK/generic-build.log" || STATUS=$?
check 'generic naming packages the complete native variant matrix' test "$STATUS" -eq 0
if [[ $STATUS -ne 0 ]]; then cat "$WORK/generic-build.log" >&2; fi
GENERIC_MANIFEST="$GENERIC_OUTPUT/nativevariants-v1.2.7-manifest.json"
GENERIC_PRIMARY="nativevariants-1.2.7-${PLATFORM//\//-}.tar.gz"
GENERIC_COMPAT="nativevariants-${PLATFORM//\//-}.tar.gz"
check 'generic naming emits its complete variant manifest' test -f "$GENERIC_MANIFEST"
if [[ -f "$GENERIC_MANIFEST" ]]; then
    check 'generic naming retains a real archive for each libc variant' jq -e \
        --arg gnu "$GNU_TRIPLE" --arg musl "$MUSL_TRIPLE" \
        '([.artifacts[] | select(.archive_format == "tar.gz") | .target_triple] | unique | sort) ==
         ([$gnu,$musl] | sort)' "$GENERIC_MANIFEST"
    GNU_GENERIC_SHA=$(_act_sha256 "$GENERIC_OUTPUT/$GENERIC_PRIMARY") || exit 1
    check 'shared generic compatibility alias belongs to GNU with identical bytes' jq -e \
        --arg alias "$GENERIC_COMPAT" --arg gnu "$GNU_TRIPLE" --arg digest "$GNU_GENERIC_SHA" \
        '[.artifacts[] | select(.name == $alias)] |
         length == 1 and .[0].target_triple == $gnu and .[0].sha256 == $digest' "$GENERIC_MANIFEST"
    check 'shared generic alias contains the primary archive bytes' cmp -s \
        "$GENERIC_OUTPUT/$GENERIC_PRIMARY" "$GENERIC_OUTPUT/$GENERIC_COMPAT"
    MUSL_GENERIC_NAME=$(jq -r --arg musl "$MUSL_TRIPLE" \
        '[.artifacts[] | select(.target_triple == $musl and .archive_format == "tar.gz")][0].name // empty' "$GENERIC_MANIFEST")
    check 'nonprimary generic archive has a deterministic full target triple name' test \
        "$MUSL_GENERIC_NAME" = "nativevariants-1.2.7-${PLATFORM//\//-}-$MUSL_TRIPLE.tar.gz"
    if [[ -n "$MUSL_GENERIC_NAME" && -f "$GENERIC_OUTPUT/$MUSL_GENERIC_NAME" ]]; then
        check 'generic musl archive contains canonical binary and license members' test \
            "$(tar -tzf "$GENERIC_OUTPUT/$MUSL_GENERIC_NAME" | sort)" = $'LICENSE\nnativevariants'
        tar -xOzf "$GENERIC_OUTPUT/$MUSL_GENERIC_NAME" nativevariants > "$WORK/generic-musl" || exit 1
        chmod +x "$WORK/generic-musl" || exit 1
        check 'generic musl archive owns actual musl executable bytes' test "$("$WORK/generic-musl")" = 'nativevariants musl'
    fi
fi
cp "$WORK/reviewed-config.yaml" "$ACT_REPOS_DIR/nativevariants.yaml" || exit 1

# A real Cargo workspace exercises native-side packaging before cmd_build
# collects anything: the three binaries, their libc, the configured include file,
# and the variant identity must survive that extra archive boundary.
mkdir -p "$WORK/workspace-source/src/bin" "$WORK/workspace-source/helper/src" \
    "$WORK/workspace-source/worker/src" || exit 1
cat > "$WORK/workspace-source/src/main.rs" <<'RUST'
#[cfg(feature = "development")]
compile_error!("default development feature was left enabled for a release");
fn main() {
    println!("nativevariants {} {}", if cfg!(target_env = "musl") { "musl" } else { "gnu" },
             if cfg!(debug_assertions) { "wrapper" } else { "daemon" });
}
RUST
cp "$WORK/source/build.rs" "$WORK/workspace-source/build.rs" || exit 1
cp "$WORK/source/LICENSE" "$WORK/workspace-source/LICENSE" || exit 1
cat > "$WORK/workspace-source/Cargo.toml" <<'TOML'
[package]
name = "nativevariants"
version = "1.2.3"
edition = "2021"
[workspace]
members = ["helper", "worker"]
default-members = ["."]
resolver = "2"
[features]
default = ["development"]
development = []
[profile.wrapper-release]
inherits = "release"
debug-assertions = true
[profile.daemon-release]
inherits = "release"
debug-assertions = false
TOML
printf 'compile_error!("this development binary is not in the release family");\n' \
    > "$WORK/workspace-source/src/bin/dev-only.rs"
cat > "$WORK/workspace-source/helper/Cargo.toml" <<'TOML'
[package]
name = "nativehelper"
version = "1.2.3"
edition = "2021"
[features]
cli = []
[[bin]]
name = "nativehelper"
path = "src/main.rs"
required-features = ["cli"]
TOML
cat > "$WORK/workspace-source/helper/src/main.rs" <<'RUST'
fn main() {
    println!("nativehelper {} {}", if cfg!(target_env = "musl") { "musl" } else { "gnu" },
             if cfg!(debug_assertions) { "wrapper" } else { "daemon" });
}
RUST
cat > "$WORK/workspace-source/worker/Cargo.toml" <<'TOML'
[package]
name = "worker-package"
version = "1.2.3"
edition = "2021"
[features]
service = []
[[bin]]
name = "nativeworker"
path = "src/main.rs"
required-features = ["service"]
TOML
cat > "$WORK/workspace-source/worker/src/main.rs" <<'RUST'
fn main() {
    println!("nativeworker {} {}", if cfg!(target_env = "musl") { "musl" } else { "gnu" },
             if cfg!(debug_assertions) { "wrapper" } else { "daemon" });
}
RUST
mkdir -p "$WORK/workspace-source/scripts" || exit 1
for helper in cargo-rabs install-rabs; do
    printf '#!/bin/sh\nprintf "%%s\\n" "%s fixture"\n' "$helper" > "$WORK/workspace-source/scripts/$helper" || exit 1
done
cat > "$WORK/workspace-source/worker/build.rs" <<'RUST'
use std::{env, fs, path::PathBuf};
fn main() {
    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    // <profile>/build/<package>-<hash>/out; newer Cargo nests one level deeper.
    let build = out.ancestors().find(|dir| dir.ends_with("build")).unwrap();
    let profile = build.parent().unwrap();
    for name in ["cargo-rabs", "install-rabs"] {
        fs::copy(format!("../scripts/{name}"), profile.join(name)).unwrap();
    }
    fs::write(profile.join("release-layout.json"), b"{\"suite\":\"rabs\"}\n").unwrap();
}
RUST
cargo generate-lockfile --offline --manifest-path "$WORK/workspace-source/Cargo.toml" || exit 1
git -C "$WORK/workspace-source" init -q -b main || exit 1
git -C "$WORK/workspace-source" add Cargo.toml Cargo.lock src/main.rs build.rs LICENSE \
    src/bin/dev-only.rs helper/Cargo.toml helper/src/main.rs worker/Cargo.toml worker/src/main.rs \
    worker/build.rs scripts/cargo-rabs scripts/install-rabs || exit 1
git -C "$WORK/workspace-source" -c user.name=Fixture -c user.email=fixture@example.invalid \
    commit -qm 'real three-binary native workspace with a CLI-only default member' || exit 1
WORKSPACE_SOURCE="$WORK/workspace-source" MUSL_KEY="$PLATFORM@$MUSL_TRIPLE" GNU_KEY="$PLATFORM@$GNU_TRIPLE" yq \
    '.tool_name = "nativeworkspace" | .repo = "example/nativeworkspace" |
     .local_path = strenv(WORKSPACE_SOURCE) | .workspace_binaries = ["nativevariants","nativehelper","nativeworker"] |
     .workspace_binaries_by_target[strenv(MUSL_KEY)] = ["nativevariants","nativehelper"] |
     .workspace_archive_files[strenv(GNU_KEY)] = [
        {"name":"cargo-rabs","executable":true},{"name":"install-rabs","executable":true},
        {"name":"release-layout.json","executable":false}] |
     .build_profile = "daemon-release" | .workspace_binary_profiles = {"nativevariants":"wrapper-release"} |
     .env.CARGO_NET_OFFLINE = "true" | del(.build_cmd)' \
    "$WORK/reviewed-config.yaml" > "$ACT_REPOS_DIR/nativeworkspace.yaml" || exit 1
check 'generated recipe groups the wrapper and daemon family by Cargo profile' test \
    "$(act_get_build_cmd nativeworkspace "$PLATFORM")" = \
    'cargo build --locked --message-format=json-render-diagnostics --profile daemon-release --workspace --bin nativehelper --bin nativeworker && cargo build --locked --message-format=json-render-diagnostics --profile wrapper-release --workspace --bin nativevariants'
yq '.workspace_binaries_by_target = {"darwin/arm64":["nativehelper"],"windows/amd64":[],"windows/arm64":["nativeworker.exe"]} |
    .cross_compile."linux/amd64".build_cmd = "cargo build --locked --bin explicit"' \
    "$ACT_REPOS_DIR/nativeworkspace.yaml" > "$ACT_REPOS_DIR/overridefamily.yaml" || exit 1
check 'a platform family replaces the global binary list' test "$(act_get_build_cmd overridefamily darwin/arm64)" = \
    'cargo build --locked --message-format=json-render-diagnostics --profile daemon-release --workspace --bin nativehelper'
check 'an empty platform family builds the configured primary' test "$(act_get_build_cmd overridefamily windows/amd64)" = \
    'cargo build --locked --message-format=json-render-diagnostics --profile wrapper-release --workspace --bin nativevariants'
check 'Windows release names select Cargo target names without their suffix' test "$(act_get_build_cmd overridefamily windows/arm64)" = \
    'cargo build --locked --message-format=json-render-diagnostics --profile daemon-release --workspace --bin nativeworker'
check 'an explicit platform command keeps its existing selection' test "$(act_get_build_cmd overridefamily linux/amd64)" = \
    'cargo build --locked --bin explicit'
MUSL_KEY="$PLATFORM@$MUSL_TRIPLE" DSR_FIXTURE_PLATFORM="$PLATFORM" yq \
    '.workspace_binaries_by_target[strenv(DSR_FIXTURE_PLATFORM)] = ["nativeworker"] |
     .workspace_binaries_by_target[strenv(MUSL_KEY)] = []' \
    "$ACT_REPOS_DIR/nativeworkspace.yaml" > "$ACT_REPOS_DIR/emptyfamily.yaml" || exit 1
check 'an exact empty variant selects only the primary above its platform and global families' test \
    "$(act_get_build_cmd emptyfamily "$PLATFORM" "" "$MUSL_TRIPLE")" = \
    'cargo build --locked --message-format=json-render-diagnostics --profile wrapper-release --workspace --bin nativevariants'
check 'a sibling without an exact entry inherits the platform family' test \
    "$(act_get_build_cmd emptyfamily "$PLATFORM" "" "$GNU_TRIPLE")" = \
    'cargo build --locked --message-format=json-render-diagnostics --profile daemon-release --workspace --bin nativeworker'
yq '.workspace_binaries_by_target."linux/amd64@misspelled" = ["nativevariants"]' \
    "$ACT_REPOS_DIR/nativeworkspace.yaml" > "$ACT_REPOS_DIR/invalidfamily.yaml" || exit 1
status=0
act_get_build_cmd invalidfamily "$PLATFORM" "" "$GNU_TRIPLE" > /dev/null 2>&1 || status=$?
check 'an undeclared variant family fails admission' test "$status" -eq 4
PLATFORM="$PLATFORM" MUSL_TRIPLE="$MUSL_TRIPLE" yq \
    '.workspace_archive_files[strenv(PLATFORM)] = [{"name":"platform-helper","executable":true}] |
     .workspace_archive_files[strenv(PLATFORM)+"@"+strenv(MUSL_TRIPLE)] = []' \
    "$ACT_REPOS_DIR/nativeworkspace.yaml" > "$ACT_REPOS_DIR/overridefiles.yaml" || exit 1
check 'an explicit empty companion list clears the platform default' test \
    "$(_act_workspace_archive_files_json "$ACT_REPOS_DIR/overridefiles.yaml" "$PLATFORM" "$MUSL_TRIPLE")" = '[]'
PLATFORM="$PLATFORM" GNU_TRIPLE="$GNU_TRIPLE" yq -i \
    'del(.workspace_archive_files[strenv(PLATFORM)+"@"+strenv(GNU_TRIPLE)])' "$ACT_REPOS_DIR/overridefiles.yaml" || exit 1
check 'a variant without an exact companion entry keeps the platform list' test \
    "$(_act_workspace_archive_files_json "$ACT_REPOS_DIR/overridefiles.yaml" "$PLATFORM" "$GNU_TRIPLE" | jq -r '.[].name')" = platform-helper
yq -i '.workspace_archive_files."linux/amd64@misspelled" = []' "$ACT_REPOS_DIR/overridefiles.yaml" || exit 1
STATUS=0
_act_workspace_archive_files_json "$ACT_REPOS_DIR/overridefiles.yaml" "$PLATFORM" "$GNU_TRIPLE" > /dev/null 2>&1 || STATUS=$?
check 'an undeclared companion-file variant is rejected' test "$STATUS" -eq 4
# Both Cargo profiles must build with the same requested feature set. The
# real workspace above gates two executables and rejects its default feature.
yq -i '.build_features = ["nativehelper/cli","worker-package/service"] |
    .build_no_default_features = true' "$ACT_REPOS_DIR/nativeworkspace.yaml" || exit 1
feature_command=$(act_get_build_cmd nativeworkspace "$PLATFORM" "" "$GNU_TRIPLE") || exit 1
check 'each profile selects both qualified features and disables defaults' test "$feature_command" = \
    'cargo build --locked --message-format=json-render-diagnostics --profile daemon-release --workspace --no-default-features --features nativehelper/cli --features worker-package/service --bin nativehelper --bin nativeworker && cargo build --locked --message-format=json-render-diagnostics --profile wrapper-release --workspace --no-default-features --features nativehelper/cli --features worker-package/service --bin nativevariants'
for invalid in '{"build_features":"cli"}' '{"build_features":["--all-features"]}' \
    '{"build_features":["bad\nfeature"]}' '{"build_features":["worker/x/y"]}' \
    '{"build_features":null}' '{"build_no_default_features":"true"}'; do
    document=$(yq -o=json '.' "$ACT_REPOS_DIR/nativeworkspace.yaml" | jq --argjson bad "$invalid" '. + $bad') || exit 1
    STATUS=0
    act_get_build_cmd nativeworkspace "$PLATFORM" "$document" "$GNU_TRIPLE" > /dev/null 2>&1 || STATUS=$?
    check "generated Cargo recipe rejects invalid feature configuration $invalid" test "$STATUS" -eq 4
done
# Cargo unifies features over every package that one invocation selects. The
# shared crate reports whether the full tool's feature reached the front end.
ISOLATION="$WORK/isolation-source"
mkdir -p "$ISOLATION/shared/src" "$ISOLATION/front/src" "$ISOLATION/full/src" || exit 1
cp "$WORK/source/LICENSE" "$ISOLATION/LICENSE" || exit 1
cat > "$ISOLATION/Cargo.toml" <<'TOML'
[workspace]
members = ["shared", "front", "full"]
resolver = "2"
[profile.front-release]
inherits = "release"
TOML
cat > "$ISOLATION/shared/Cargo.toml" <<'TOML'
[package]
name = "shared"
version = "1.2.3"
edition = "2021"
[features]
rich = []
TOML
cat > "$ISOLATION/shared/src/lib.rs" <<'RUST'
pub fn flavor() -> &'static str {
    if cfg!(feature = "rich") { "rich" } else { "plain" }
}
RUST
for member in front full; do
    feature=
    [[ "$member" != full ]] || feature=', features = ["rich"]'
    cat > "$ISOLATION/$member/Cargo.toml" <<TOML || exit 1
[package]
name = "$member-package"
version = "1.2.3"
edition = "2021"
[[bin]]
name = "$member"
path = "src/main.rs"
[dependencies]
shared = { path = "../shared"$feature }
TOML
    printf 'fn main() { println!("%s {}", shared::flavor()); }\n' "$member" \
        > "$ISOLATION/$member/src/main.rs" || exit 1
done
cargo generate-lockfile --offline --manifest-path "$ISOLATION/Cargo.toml" || exit 1
git -C "$ISOLATION" init -q -b main || exit 1
git -C "$ISOLATION" add Cargo.toml Cargo.lock LICENSE shared front full || exit 1
git -C "$ISOLATION" -c user.name=Fixture -c user.email=fixture@example.invalid \
    commit -qm 'workspace whose members need different features of one crate' || exit 1
ISOLATION="$ISOLATION" PLATFORM="$PLATFORM" GNU_TRIPLE="$GNU_TRIPLE" yq \
    '.tool_name = "unifiedfeatures" | .repo = "example/unifiedfeatures" | .local_path = strenv(ISOLATION) |
     .binary_name = "full" | .workspace_binaries = ["front","full"] |
     .target_triples[strenv(PLATFORM)] = strenv(GNU_TRIPLE) |
     .workspace_binary_profiles = {"front":"front-release"} |
     .env.CARGO_NET_OFFLINE = "true" | del(.build_cmd)' \
    "$WORK/reviewed-config.yaml" > "$ACT_REPOS_DIR/unifiedfeatures.yaml" || exit 1
yq '.tool_name = "isolatedfeatures" | .repo = "example/isolatedfeatures" |
    .workspace_binary_packages = {"front":"front-package","full":"full-package"}' \
    "$ACT_REPOS_DIR/unifiedfeatures.yaml" > "$ACT_REPOS_DIR/isolatedfeatures.yaml" || exit 1
CARGO_PREFIX='cargo build --locked --message-format=json-render-diagnostics --profile'
check 'mapped binaries build from their own Cargo packages' test \
    "$(act_get_build_cmd isolatedfeatures "$PLATFORM" "" "$GNU_TRIPLE")" = \
    "$CARGO_PREFIX front-release -p front-package --bin front && $CARGO_PREFIX release -p full-package --bin full"
isolation_command() {
    local document
    document=$(yq -o=json '.' "$ACT_REPOS_DIR/isolatedfeatures.yaml" | jq "$1") || return 1
    act_get_build_cmd isolatedfeatures "$PLATFORM" "$document" "$GNU_TRIPLE"
}
check 'a profile without mapped binaries keeps the workspace selection' test \
    "$(isolation_command 'del(.workspace_binary_packages.full)')" = \
    "$CARGO_PREFIX front-release -p front-package --bin front && $CARGO_PREFIX release --workspace --bin full"
check 'one profile selects each package of its family' test \
    "$(isolation_command 'del(.workspace_binary_profiles)')" = \
    "$CARGO_PREFIX release -p front-package -p full-package --bin front --bin full"
check 'a package that owns two binaries is selected once' test \
    "$(isolation_command 'del(.workspace_binary_profiles) | .workspace_binary_packages.front = "full-package"')" = \
    "$CARGO_PREFIX release -p full-package --bin front --bin full"
for invalid in 'del(.workspace_binary_profiles, .workspace_binary_packages.front)' \
    '.workspace_binary_packages = false' '.workspace_binary_packages = null' \
    '.workspace_binary_packages.typo = "front-package"' '.workspace_binary_packages.front = null' \
    '.workspace_binary_packages.front = "./front"' '.workspace_binary_packages.front = "front-package --all"' \
    '.workspace_binary_packages.front = "-front"' '.workspace_binary_packages.front = "front\nfull"'; do
    STATUS=0
    isolation_command "$invalid" > /dev/null 2>&1 || STATUS=$?
    check "generated Cargo recipe rejects package mapping $invalid" test "$STATUS" -eq 4
done
# The unmapped release is the control: it proves that this workspace leaks.
for recipe in unifiedfeatures:rich isolatedfeatures:plain; do
    tool=${recipe%:*}
    STATUS=0
    cmd_build "$tool" --version 1.2.3 --no-sync --output-dir "$WORK/$tool-output" \
        > "$WORK/$tool.json" 2> "$WORK/$tool.log" || STATUS=$?
    check "$tool release builds" test "$STATUS" -eq 0
    if [[ $STATUS -ne 0 ]]; then cat "$WORK/$tool.log" >&2; fi
    mkdir "$WORK/$tool-package" || exit 1
    tar -xzf "$WORK/$tool-output/$tool-1.2.3-$GNU_TRIPLE.tar.gz" -C "$WORK/$tool-package" || exit 1
    check "$tool ships a front end with ${recipe#*:} dependencies" test \
        "$("$WORK/$tool-package/front")" = "front ${recipe#*:}"
    check "$tool ships the full tool with its own feature" test "$("$WORK/$tool-package/full")" = 'full rich'
done
WORKSPACE_OUTPUT="$WORK/workspace-output"
STATUS=0
cmd_build nativeworkspace --version 1.2.8 --no-sync --jobs 2 --output-dir "$WORKSPACE_OUTPUT" \
    > "$WORK/workspace-build.json" 2> "$WORK/workspace-build.log" || STATUS=$?
check 'public build packages different executable families for the two libc variants' test "$STATUS" -eq 0
if [[ $STATUS -ne 0 ]]; then cat "$WORK/workspace-build.log" >&2; fi
WORKSPACE_MANIFEST="$WORKSPACE_OUTPUT/nativeworkspace-v1.2.8-manifest.json"
check 'workspace command retains both explicit native results' jq -e \
    --arg gnu "$GNU_TRIPLE" --arg musl "$MUSL_TRIPLE" \
    '.status == "success" and .details.total == 2 and
     ([.details.targets[].target_triple] | sort) == ([$gnu,$musl] | sort)' "$WORK/workspace-build.json"
check 'workspace produces its final manifest' test -f "$WORKSPACE_MANIFEST"
if [[ -f "$WORKSPACE_MANIFEST" ]]; then
    for variant in gnu musl; do
        triple="$TRIPLE_ARCH-unknown-linux-$variant"
        archive="nativeworkspace-1.2.8-$triple.tar.gz"
        compat="nativeworkspace-$triple.tar.gz"
        check "workspace $variant primary and compatibility retain triple identity" jq -e \
            --arg triple "$triple" --arg archive "$archive" --arg compat "$compat" \
            '[.artifacts[] | select(.name == $archive or .name == $compat)] |
             length == 2 and all(.[]; .target_triple == $triple and .archive_format == "tar.gz")' "$WORKSPACE_MANIFEST"
        expected_bins=(nativevariants nativehelper)
        [[ "$variant" != gnu ]] || expected_bins+=(nativeworker)
        companions=()
        [[ "$variant" != gnu ]] || companions=(cargo-rabs install-rabs release-layout.json)
        check "workspace $variant archive contains exactly its declared family, companions and license" test \
            "$(tar -tzf "$WORKSPACE_OUTPUT/$archive" | sort)" = "$(printf '%s\n' LICENSE "${expected_bins[@]}" "${companions[@]}" | sort)"
        for binary in "${expected_bins[@]}"; do
            tar -xOzf "$WORKSPACE_OUTPUT/$archive" "$binary" > "$WORK/workspace-$variant-$binary" || exit 1
            chmod +x "$WORK/workspace-$variant-$binary" || exit 1
            expected_profile=daemon
            [[ "$binary" != nativevariants ]] || expected_profile=wrapper
            check "workspace $variant $binary has the correct compiled libc and profile" test \
                "$("$WORK/workspace-$variant-$binary")" = "$binary $variant $expected_profile"
        done
        check "workspace $variant includes the exact configured license" test \
            "$(tar -xOzf "$WORKSPACE_OUTPUT/$archive" LICENSE)" = "$(cat "$WORK/workspace-source/LICENSE")"
        check "workspace $variant compatibility alias preserves all archive bytes" \
            cmp -s "$WORKSPACE_OUTPUT/$archive" "$WORKSPACE_OUTPUT/$compat"
    done
fi

# Typed workflow primaries use the same per-variant executable declarations.
# Exercise admission with the actual archives produced by the native workers.
PLATFORM="$PLATFORM" GNU_TRIPLE="$GNU_TRIPLE" yq \
    '.tool_name = "workflowfamily" | .repo = "example/workflowfamily" |
     .act_job_map[strenv(PLATFORM)] = "build-variants" |
     .artifact_naming = "nativeworkspace-${version}-${target_triple}" |
     .install_script_compat = "nativeworkspace-${target_triple}" |
     .workspace_additional_artifacts[strenv(PLATFORM)] =
        [{"name":"compile-proof.txt","format":"file","target_triple":strenv(GNU_TRIPLE)}]' \
    "$ACT_REPOS_DIR/nativeworkspace.yaml" > "$ACT_REPOS_DIR/workflowfamily.yaml" || exit 1
workflow_plans=$(_act_workflow_payload_plans_json workflowfamily 1.2.8) || exit 1
workflow_plan=$(jq -ce --arg platform "$PLATFORM" '.[$platform]' <<< "$workflow_plans") || exit 1
for triple in "$GNU_TRIPLE" "$MUSL_TRIPLE"; do
    check "workflow admission accepts the exact $triple archive" _act_validate_workflow_primary \
        "$WORKSPACE_OUTPUT/nativeworkspace-1.2.8-$triple.tar.gz" "$workflow_plan"
done
mkdir "$WORK/wrong-workflow-family" || exit 1
wrong_primary="$WORK/wrong-workflow-family/nativeworkspace-1.2.8-$GNU_TRIPLE.tar.gz"
cp "$WORKSPACE_OUTPUT/nativeworkspace-1.2.8-$MUSL_TRIPLE.tar.gz" "$wrong_primary" || exit 1
STATUS=0
_act_validate_workflow_primary "$wrong_primary" "$workflow_plan" > /dev/null 2>&1 || STATUS=$?
check 'workflow admission rejects the musl inventory relabeled as a GNU primary' test "$STATUS" -eq 4

# The same tagged source has two exact contracted archive names. Strict
# staging, archive admission and the final manifest must all use the family
# selected by that primary's compiler triple.
git -C "$WORK/workspace-source" tag v1.3.0 || exit 1
PLATFORM="$PLATFORM" GNU_TRIPLE="$GNU_TRIPLE" MUSL_TRIPLE="$MUSL_TRIPLE" yq \
    '.tool_name = "strictworkspace" | .repo = "example/strictworkspace" |
     .hosts[strenv(PLATFORM)] = "localnative" | del(.env.CARGO_TARGET_DIR) |
     .install_script_compat = .artifact_naming |
     .release_contract.checksum_sidecar = "sha256" |
     .release_contract.exact_primary_assets[strenv(PLATFORM) + "@" + strenv(GNU_TRIPLE)] =
         "strictworkspace-1.3.0-" + strenv(GNU_TRIPLE) + ".tar.gz" |
     .release_contract.exact_primary_assets[strenv(PLATFORM) + "@" + strenv(MUSL_TRIPLE)] =
         "strictworkspace-1.3.0-" + strenv(MUSL_TRIPLE) + ".tar.gz"' \
    "$ACT_REPOS_DIR/nativeworkspace.yaml" > "$ACT_REPOS_DIR/strictworkspace.yaml" || exit 1
if [[ -n "${RUSTUP_HOME:-}" ]]; then
    yq -i '.env.RUSTUP_HOME = strenv(RUSTUP_HOME)' "$ACT_REPOS_DIR/strictworkspace.yaml" || exit 1
fi
STRICT_OUTPUT="$WORK/strict-output"
STATUS=0
cmd_build strictworkspace --version 1.3.0 --jobs 2 --output-dir "$STRICT_OUTPUT" \
    > "$WORK/strict-build.json" 2> "$WORK/strict-build.log" || STATUS=$?
check 'strict release builds different families from a single pinned tag' test "$STATUS" -eq 0
if [[ $STATUS -ne 0 ]]; then cat "$WORK/strict-build.log" >&2; fi
STRICT_MANIFEST="$STRICT_OUTPUT/strictworkspace-v1.3.0-manifest.json"
check 'strict manifest admits exactly the contracted GNU and musl archives' jq -e \
    --arg gnu "$GNU_TRIPLE" --arg musl "$MUSL_TRIPLE" \
    '.publishable and .source.git_ref == "v1.3.0" and
     ([.artifacts[] | select(.archive_format=="tar.gz") |
       [.target_triple,.name]] | sort) ==
       ([$gnu,$musl] | map([., "strictworkspace-1.3.0-" + . + ".tar.gz"]) | sort)' "$STRICT_MANIFEST"
for variant in gnu musl; do
    triple="$TRIPLE_ARCH-unknown-linux-$variant"
    archive="strictworkspace-1.3.0-$triple.tar.gz"
    expected_bins=(nativehelper nativevariants)
    [[ "$variant" != gnu ]] || expected_bins+=(nativeworker cargo-rabs install-rabs release-layout.json)
    check "strict $variant inventory selects its exact family" test \
        "$(tar -tzf "$STRICT_OUTPUT/$archive" | sort)" = "$(printf '%s\n' LICENSE "${expected_bins[@]}" | sort)"
    check "strict $variant manifest authenticates the final archive" jq -e --arg name "$archive" \
        --arg digest "$(_act_sha256 "$STRICT_OUTPUT/$archive")" \
        '.artifacts | any(.name == $name and .sha256 == $digest and .publishable)' "$STRICT_MANIFEST"
    other=$GNU_TRIPLE
    [[ "$variant" != gnu ]] || other=$MUSL_TRIPLE
    STATUS=0
    _ACT_STRICT_TARGET_TRIPLE="$other" _act_validate_workspace_archive \
        "$STRICT_OUTPUT/$archive" tar.gz "$PLATFORM" "$ACT_REPOS_DIR/strictworkspace.yaml" > /dev/null 2>&1 || STATUS=$?
    check "native admission rejects $variant bytes under the sibling's family" test "$STATUS" -eq 4
done

# Both helper scripts retain their literal names and executable modes. Plain
# data remains non-executable and none of these entries is treated as ELF.
strict_gnu="$STRICT_OUTPUT/strictworkspace-1.3.0-$GNU_TRIPLE.tar.gz"
mkdir "$WORK/gnu-package" || exit 1
tar -xzf "$strict_gnu" -C "$WORK/gnu-package" || exit 1
for helper in cargo-rabs install-rabs; do
    check "strict GNU ships a runnable $helper companion" test \
        "$("$WORK/gnu-package/$helper")" = "$helper fixture"
    check "strict $helper contains the exact producer's script bytes" cmp -s \
        "$WORK/workspace-source/scripts/$helper" "$WORK/gnu-package/$helper"
done
check 'GNU data manifest has its declared content' jq -e '.suite == "rabs"' "$WORK/gnu-package/release-layout.json"
check 'GNU data manifest is non-executable' test ! -x "$WORK/gnu-package/release-layout.json"

mapfile -t strict_members < <(tar -tzf "$strict_gnu")
check_companion_rejection() {
    local label="$1" archive="$2" code=0
    _ACT_STRICT_TARGET_TRIPLE="$GNU_TRIPLE" _act_validate_workspace_archive \
        "$archive" tar.gz "$PLATFORM" "$ACT_REPOS_DIR/strictworkspace.yaml" > /dev/null 2>&1 || code=$?
    check "$label" test "$code" -eq 4
}
tar -czf "$WORK/missing-helper.tar.gz" --exclude=cargo-rabs -C "$WORK/gnu-package" "${strict_members[@]}" || exit 1
check_companion_rejection 'strict GNU admission rejects a missing script' "$WORK/missing-helper.tar.gz"
touch "$WORK/gnu-package/unexpected-data" || exit 1
tar -czf "$WORK/extra-helper.tar.gz" -C "$WORK/gnu-package" "${strict_members[@]}" unexpected-data || exit 1
check_companion_rejection 'strict GNU admission rejects undeclared data' "$WORK/extra-helper.tar.gz"
chmod +x "$WORK/gnu-package/release-layout.json" || exit 1
tar -czf "$WORK/executable-data.tar.gz" -C "$WORK/gnu-package" "${strict_members[@]}" || exit 1
check_companion_rejection 'strict GNU admission rejects executable mode on plain data' "$WORK/executable-data.tar.gz"
chmod -x "$WORK/gnu-package/release-layout.json" || exit 1
printf '#!/bin/sh\nexit 42\n' > "$WORK/gnu-package/install-rabs" || exit 1
tar -czf "$WORK/altered-script.tar.gz" -C "$WORK/gnu-package" "${strict_members[@]}" || exit 1
saved_result=$(jq -er --arg triple "$GNU_TRIPLE" '.details.targets[] | select(.target_triple == $triple) | .result_path' \
    "$WORK/strict-build.json") || exit 1
result=$(cat "$saved_result") || exit 1
staged_gnu=$(jq -er '.artifact_path' <<< "$result") || exit 1
check 'unchanged strict GNU worker result is reusable' _act_target_result_available "$result" release true
cp "$staged_gnu" "$WORK/frozen-gnu.tar.gz" || exit 1
cat "$WORK/altered-script.tar.gz" > "$staged_gnu" || exit 1
STATUS=0
_act_target_result_available "$result" release true || STATUS=$?
check 'recovery rejects changed script bytes despite complete names and correct modes' test "$STATUS" -eq 1
cat "$WORK/frozen-gnu.tar.gz" > "$staged_gnu" || exit 1
check 'restoring the original archive bytes satisfies its frozen worker receipt' _act_target_result_available "$result" release true

# Two different Cargo packages can compile the same binary successfully while
# racing for the same output filename. The generated recipe must reject it.
cp "$WORK/workspace-source/worker/src/main.rs" "$WORK/workspace-source/src/bin/nativeworker.rs" || exit 1
git -C "$WORK/workspace-source" add src/bin/nativeworker.rs || exit 1
git -C "$WORK/workspace-source" -c user.name=Fixture -c user.email=fixture@example.invalid \
    commit -qm 'introduce an ambiguous worker executable provider' || exit 1
run_code 'an ambiguous workspace binary fails collection after a successful compiler run' 6 "$WORK/ambiguous-worker" \
    act_run_native_build nativeworkspace "$PLATFORM" 1.2.9 \
    44444444-4444-4444-8444-444444444444 '' '' '' localnative "$GNU_TRIPLE"
check 'compiler provider error identifies the ambiguity' grep -Fq \
    'Cargo must report exactly one executable provider' "$WORK/ambiguous-worker.log"
check 'ambiguous Cargo products cannot enter the release inventory' jq -e \
    '.status=="failed" and .artifact_paths==[] and .collected_sha256==null' "$WORK/ambiguous-worker.json"

printf '\nNative variant integration: %s passed, %s failed\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
