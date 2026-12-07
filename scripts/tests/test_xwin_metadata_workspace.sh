#!/usr/bin/env bash
# Genuine Cargo metadata and host compilation for the xwin release selector.
# Windows-filtered metadata is checked; this test does not link Windows output.
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
for dependency in cargo rustc jq python3 rg; do
    command -v "$dependency" >/dev/null 2>&1 || {
        printf 'SKIP: xwin workspace selection requires %s\n' "$dependency"
        exit 0
    }
done
# shellcheck source=../../src/xwin_source.sh
source "${XWIN_TEST_ROOT:-$ROOT}/src/xwin_source.sh"
# shellcheck source=../../src/xwin_build.sh
source "${XWIN_TEST_ROOT:-$ROOT}/src/xwin_build.sh"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/dsr-xwin-workspace.XXXXXXXX") || exit 1
printf 'Fixtures: %s\n' "$WORK"
printf 'BOUNDARY: genuine Windows-filtered Cargo metadata and Linux compilation; no Windows linkage proof\n'
mkdir -p "$WORK/project/src" "$WORK/project/helper/src" "$WORK/project/worker/src" "$WORK/cargo" || exit 1
export CARGO_HOME="$WORK/cargo" CARGO_NET_OFFLINE=true
export RUSTUP_AUTO_INSTALL=0 RCH_DISABLED=1 RCH_CARGO_WRAPPER_BYPASS=1
PASS=0 FAIL=0 STATUS=0
check() {
    local label="$1"; shift
    if "$@"; then PASS=$((PASS + 1)); printf 'PASS: %s\n' "$label"
    else FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$label" >&2; fi
}
equal() { [[ "$1" == "$2" ]]; }
select_bins() {
    local name="$1" primary="$2" package="$3" binaries="$4" version="${5:-1.2.3}"
    STATUS=0
    xwin_source_metadata "$WORK/metadata.json" "$WORK/project" "$primary" "$package" \
        "$WORK/$name.graph.json" "$version" '' "$binaries" \
        > "$WORK/$name.selection.json" 2> "$WORK/$name.log" || STATUS=$?
}
reject_bins() {
    local name="$1" diagnostic="$2"; shift 2
    select_bins "$name" "$@"
    check "$name refuses the inadmissible selection" equal "$STATUS" 7
    check "$name preserves the selection diagnostic" rg -q -- "$diagnostic" "$WORK/$name.log"
    check "$name emits no admitted graph or receipt" test ! -s "$WORK/$name.selection.json"
    check "$name creates no canonical graph" test ! -e "$WORK/$name.graph.json"
}
cat > "$WORK/project/Cargo.toml" <<'TOML'
[package]
name = "family-package"
version = "1.2.3"
edition = "2021"
[workspace]
members = ["helper", "worker"]
default-members = ["."]
resolver = "2"
[[bin]]
name = "xwin-family"
path = "src/main.rs"
[[bin]]
name = "xwin-local"
path = "src/local.rs"
TOML
printf 'fn main() { println!("primary-package"); }\n' > "$WORK/project/src/main.rs"
printf 'fn main() { println!("local-package"); }\n' > "$WORK/project/src/local.rs"
cat > "$WORK/project/helper/Cargo.toml" <<'TOML'
[package]
name = "helper-package"
version = "1.2.3"
edition = "2021"
[features]
default = ["publish"]
publish = []
[[bin]]
name = "xwin-helper"
path = "src/main.rs"
required-features = ["publish"]
TOML
printf 'fn main() { println!("helper-package"); }\n' > "$WORK/project/helper/src/main.rs"
cat > "$WORK/project/worker/Cargo.toml" <<'TOML'
[package]
name = "worker-package"
version = "1.2.3"
edition = "2021"
[lib]
name = "worker_plugin"
crate-type = ["rlib", "cdylib"]
[features]
hidden = []
extra = []
"naïve.1" = []
[[bin]]
name = "xwin-worker"
path = "src/main.rs"
[[bin]]
name = "xwin-hidden"
path = "src/hidden.rs"
required-features = ["hidden"]
TOML
printf 'fn main() { println!("worker-package"); }\n' > "$WORK/project/worker/src/main.rs"
printf 'pub extern "C" fn plugin_value() -> u32 { 7 }\n' > "$WORK/project/worker/src/lib.rs"
printf 'fn main() { println!("hidden-package"); }\n' > "$WORK/project/worker/src/hidden.rs"
cargo generate-lockfile --offline --manifest-path "$WORK/project/Cargo.toml" > "$WORK/lock.log" 2>&1 || exit 1
cargo metadata --locked --offline --format-version 1 --filter-platform aarch64-pc-windows-msvc \
    --manifest-path "$WORK/project/Cargo.toml" > "$WORK/metadata.json" 2> "$WORK/metadata.log" || exit 1
check 'real metadata distinguishes all members from the one default member' jq -e \
    '(.workspace_members | length) == 3 and (.workspace_default_members | length) == 1' "$WORK/metadata.json"
STATUS=0
xwin_source_metadata "$WORK/metadata.json" "$WORK/project" worker_plugin worker-package \
    "$WORK/plugin-graph.json" 1.2.3 '' '["worker_plugin"]' cdylib > "$WORK/plugin-selection.json" || STATUS=$?
check 'Cargo metadata selects the cdylib provider outside default members' equal "$STATUS" 0
check 'the receipt binds the library kind, source, and owning package' \
    jq -e '.target_kind=="cdylib" and .binary_source=="worker/src/lib.rs" and .package=="worker-package"' \
    "$WORK/plugin-selection.json"

# Prove Cargo itself admits this explicit package/bin family before asking the
# selector. These are exactly the package arguments the xwin runner emits.
STATUS=0
cargo build --release --locked --offline --manifest-path "$WORK/project/Cargo.toml" \
    --target-dir "$WORK/host-target" --message-format=json \
    --bin xwin-family --bin xwin-helper --bin xwin-worker \
    --package family-package --package helper-package --package worker-package \
    > "$WORK/build.messages.jsonl" 2> "$WORK/build.log" || STATUS=$?
check 'genuine Cargo compiles the complete explicitly selected package family' equal "$STATUS" 0
for member in family helper worker; do
    case "$member" in family) expected='primary-package' ;; *) expected="$member-package" ;; esac
    check "$member executable contains its selected package implementation" equal \
        "$("$WORK/host-target/release/xwin-$member" 2>/dev/null)" "$expected"
done
check 'unselected same-package binary is not compiled' test ! -e "$WORK/host-target/release/xwin-local"

select_bins complete xwin-family '' '["xwin-family","xwin-helper","xwin-worker"]'
check 'explicit family spans non-default workspace packages' equal "$STATUS" 0
if ((STATUS != 0)); then
    cat "$WORK/complete.log" >&2
    printf '%s passed, %s failed\n' "$PASS" "$FAIL"
    exit 1
fi
check 'receipt keeps declared binary order and exact package providers' jq -e \
    '[.binaries[] | [.binary,.package]] == [["xwin-family","family-package"],["xwin-helper","helper-package"],["xwin-worker","worker-package"]]' \
    "$WORK/complete.selection.json"
check 'default-enabled required features remain attached to the selected provider' jq -e \
    '.binaries[1].features == ["default","publish"]' "$WORK/complete.selection.json"
check 'selected package identities, source files and features match real compiler messages' \
    python3 - "$WORK/complete.selection.json" "$WORK/build.messages.jsonl" "$WORK/project" <<'PY'
import json
from pathlib import Path
import sys
selection = json.loads(Path(sys.argv[1]).read_text())
messages = [json.loads(line) for line in Path(sys.argv[2]).read_text().splitlines()]
artifacts = [m for m in messages if m.get("reason") == "compiler-artifact" and m.get("executable")]
assert len(artifacts) == len(selection["binaries"])
assert [m["success"] for m in messages if m.get("reason") == "build-finished"] == [True]
for selected in selection["binaries"]:
    matches = [m for m in artifacts if m["target"]["name"] == selected["binary"]]
    assert len(matches) == 1
    actual = matches[0]
    assert actual["package_id"] == selected["package_id"]
    assert Path(actual["target"]["src_path"]) == Path(sys.argv[3]) / selected["binary_source"]
    assert sorted(actual["features"]) == selected["features"]
    assert actual["profile"]["test"] is False
PY

select_bins nondefault xwin-helper '' '["xwin-helper"]'
check 'an explicitly named singleton can select a non-default package' equal "$STATUS" 0
select_bins default-primary xwin-family '' '["xwin-family"]'
check 'legacy singleton selection still admits the unique default-member binary' equal "$STATUS" 0
select_bins restricted xwin-family family-package '["xwin-family","xwin-local"]'
check 'explicit package selection still admits its complete local family' equal "$STATUS" 0
reject_bins package-restricted 'missing or ambiguous: xwin-helper' \
    xwin-family family-package '["xwin-family","xwin-helper"]'
reject_bins missing 'missing or ambiguous: nonexistent' xwin-family '' '["xwin-family","nonexistent"]'
reject_bins inactive-feature 'requires inactive features' xwin-family '' '["xwin-family","xwin-hidden"]'
reject_bins wrong-version 'differs from the release tag' xwin-family '' '["xwin-family"]' 9.9.9

# Run the production metadata helper with genuine Cargo. These explicit
# options were formerly rejected by the CLI and absent from metadata/build.
metadata_features() {
    local label="$1" all="$2" no_default="$3"; shift 3
    local directory="$WORK/features-$label" selection status=0
    selection=$(_xwb_feature_selection "$all" "$no_default" "$@") || return $?
    mkdir -p "$directory/bin" || return 1
    ln -s "$(command -v cargo)" "$directory/bin/cargo" || return 1
    printf '%s\0' "PATH=$PATH" "HOME=$WORK" "CARGO_HOME=$CARGO_HOME" \
        "CARGO_TARGET_DIR=$directory/target" "RUSTC=$(command -v rustc)" \
        "RUSTUP_HOME=${RUSTUP_HOME:-$HOME/.rustup}" "RCH_DISABLED=1" "RCH_CARGO_WRAPPER_BYPASS=1" \
        > "$directory/environment.nul"
    printf '%s\n' "$selection" > "$directory/features.json"
    _xwb_metadata "$WORK/project" "$directory" before xwin-hidden '' 1.2.3 true 30 '' \
        '["xwin-hidden","xwin-helper"]' "$selection" aarch64-pc-windows-msvc \
        > "$directory/metadata.stdout" 2> "$directory/metadata.stderr" || status=$?
    return "$status"
}
STATUS=0
metadata_features explicit false true 'worker-package/hidden, helper-package/publish' \
    'worker-package/extra worker-package/hidden' || STATUS=$?
check 'explicit additive features admit two feature-gated workspace executables' equal "$STATUS" 0
check 'repeat/comma/space forms freeze one sorted feature set' jq -e \
    '. == {features:["helper-package/publish","worker-package/extra","worker-package/hidden"],all_features:false,no_default_features:true}' \
    "$WORK/features-explicit/features.json"
check 'genuine metadata enables requested features and disables package defaults' jq -e \
    '[.binaries[].features] == [["extra","hidden"],["publish"]]' "$WORK/features-explicit/selection-before.json"
STATUS=0
metadata_features unqualified false false 'hidden' || STATUS=$?
check 'Cargo unqualified feature selection reaches its workspace provider' equal "$STATUS" 0
STATUS=0
metadata_features all true true || STATUS=$?
check 'all-features and no-default-features retain Cargo additive semantics' equal "$STATUS" 0
check 'all-features includes the default feature and Unicode feature names' jq -e \
    '[.binaries[].features] == [["extra","hidden","naïve.1"],["default","publish"]]' \
    "$WORK/features-all/selection-before.json"
STATUS=0
metadata_features unicode false false 'worker-package/hidden,worker-package/naïve.1' || STATUS=$?
check 'Cargo Unicode and dotted feature names survive argument transport' equal "$STATUS" 0
STATUS=0
metadata_features disabled false true 'worker-package/hidden' || STATUS=$?
check 'omitting a required feature still refuses the selected family' equal "$STATUS" 7
check 'required-feature failure emits no admitted selection' test ! -s "$WORK/features-disabled/selection-before.json"
STATUS=0
metadata_features unknown false false nonexistent || STATUS=$?
check 'unknown but syntactically valid names fail through genuine Cargo resolution' equal "$STATUS" 101

# The same canonical arguments consumed by the pinned build must cause actual
# Rust compilation to select precisely the features admitted by metadata.
FEATURE_ARGS=()
while IFS= read -r argument; do FEATURE_ARGS+=("$argument"); done < <(
    _xwb_feature_arguments "$(cat "$WORK/features-explicit/features.json")")
STATUS=0
cargo build --release --locked --offline --manifest-path "$WORK/project/Cargo.toml" \
    --target-dir "$WORK/feature-target" --message-format=json \
    --bin xwin-hidden --bin xwin-helper --package worker-package --package helper-package \
    "${FEATURE_ARGS[@]}" > "$WORK/features.messages.jsonl" 2> "$WORK/features.build.log" || STATUS=$?
check 'genuine Rust compilation succeeds for both explicitly enabled binaries' equal "$STATUS" 0
check 'compiled hidden binary runs its committed implementation' equal \
    "$("$WORK/feature-target/release/xwin-hidden" 2>/dev/null)" hidden-package
check 'metadata feature identities equal the real compiler-artifact messages' \
    python3 - "$WORK/features-explicit/selection-before.json" "$WORK/features.messages.jsonl" <<'PY'
import json
from pathlib import Path
import sys
selected = json.loads(Path(sys.argv[1]).read_text())["binaries"]
actual = [json.loads(line) for line in Path(sys.argv[2]).read_text().splitlines()]
actual = [m for m in actual if m.get("reason") == "compiler-artifact" and m.get("executable")]
assert len(actual) == len(selected) == 2
for expected in selected:
    matches = [m for m in actual if m["package_id"] == expected["package_id"] and
               m["target"]["name"] == expected["binary"]]
    assert len(matches) == 1 and sorted(matches[0]["features"]) == expected["features"]
PY
for invalid in '' ' , ' '../hidden' 'worker//hidden' 'worker/' '/hidden' 'dep:hidden' \
    'worker?/hidden' 'hidden;touch' 'hidden$(date)' $'hidden\nextra'; do
    STATUS=0
    _xwb_feature_selection false false "$invalid" > "$WORK/invalid-feature.json" \
        2> "$WORK/invalid-feature.log" || STATUS=$?
    check "invalid feature syntax refuses before launch: $(printf '%q' "$invalid")" equal "$STATUS" 4
done

# The manifest-selected Windows target must affect genuine resolution, not
# just the text of a command fixture. Separate target-only local dependencies
# make each filter produce a different admitted graph. Cargo can unify the
# features of one package across target-specific declarations, so that is not
# a sound observation of --filter-platform.
FILTER_PROJECT="$WORK/target-filter"
mkdir -p "$FILTER_PROJECT/src" || exit 1
cat > "$FILTER_PROJECT/Cargo.toml" <<'TOML'
[package]
name = "xwin-filter"
version = "1.2.3"
edition = "2021"
[target.'cfg(target_arch = "aarch64")'.dependencies]
target-input-arm64 = { path = "dependency-arm64" }
[target.'cfg(target_arch = "x86_64")'.dependencies]
target-input-amd64 = { path = "dependency-amd64" }
TOML
for FILTER_ARCH in arm64 amd64; do
    mkdir -p "$FILTER_PROJECT/dependency-$FILTER_ARCH/src" || exit 1
    cat > "$FILTER_PROJECT/dependency-$FILTER_ARCH/Cargo.toml" <<TOML
[package]
name = "target-input-$FILTER_ARCH"
version = "1.2.3"
edition = "2021"
TOML
    printf 'pub fn selected_input() {}\n' > "$FILTER_PROJECT/dependency-$FILTER_ARCH/src/lib.rs"
done
printf 'fn main() {}\n' > "$FILTER_PROJECT/src/main.rs"
cargo generate-lockfile --offline --manifest-path "$FILTER_PROJECT/Cargo.toml" \
    > "$WORK/filter-lock.log" 2>&1 || exit 1
for FILTER_ARCH in arm64 amd64; do
    case "$FILTER_ARCH" in
        arm64) FILTER_TARGET=aarch64-pc-windows-msvc ;;
        amd64) FILTER_TARGET=x86_64-pc-windows-msvc ;;
    esac
    FILTER_RUN="$WORK/filter-$FILTER_ARCH"
    mkdir -p "$FILTER_RUN/bin" || exit 1
    ln -s "$(command -v cargo)" "$FILTER_RUN/bin/cargo" || exit 1
    printf '%s\0' "PATH=$PATH" "HOME=$WORK" "CARGO_HOME=$CARGO_HOME" \
        "CARGO_TARGET_DIR=$FILTER_RUN/target" "RUSTC=$(command -v rustc)" \
        "RUSTUP_HOME=${RUSTUP_HOME:-$HOME/.rustup}" "RCH_DISABLED=1" "RCH_CARGO_WRAPPER_BYPASS=1" \
        > "$FILTER_RUN/environment.nul"
    STATUS=0
    _xwb_metadata "$FILTER_PROJECT" "$FILTER_RUN" before xwin-filter '' 1.2.3 true 30 '' \
        '["xwin-filter"]' '{"features":[],"all_features":false,"no_default_features":false}' "$FILTER_TARGET" \
        > "$FILTER_RUN/metadata.stdout" 2> "$FILTER_RUN/metadata.stderr" || STATUS=$?
    check "$FILTER_ARCH production helper admits genuine Windows-filtered Cargo metadata" equal "$STATUS" 0
    check "$FILTER_ARCH dependency-source summary binds the actual canonical graph" jq -e \
        --arg sha "$(_xwt_hash "$FILTER_RUN/metadata-before.json")" '
        .metadata_sha256==$sha and .dependency_sources.metadata_sha256==$sha' "$FILTER_RUN/selection-before.json"
    check "$FILTER_ARCH metadata resolves only its architecture dependency" jq -e --arg architecture "$FILTER_ARCH" '
        . as $metadata |
        [.resolve.nodes[].id as $id | $metadata.packages[] | select(.id==$id) | .name] | sort |
        . == (["xwin-filter",("target-input-"+$architecture)] | sort)' "$FILTER_RUN/metadata-before.raw.json"
done

# Add a second provider outside default-members using real Cargo metadata.
# Default membership must never silently break an explicitly named ambiguity.
mkdir -p "$WORK/project/shadow/src" || exit 1
cat > "$WORK/project/shadow/Cargo.toml" <<'TOML'
[package]
name = "shadow-package"
version = "1.2.3"
edition = "2021"
[[bin]]
name = "xwin-family"
path = "src/main.rs"
TOML
printf 'fn main() { println!("shadow-package"); }\n' > "$WORK/project/shadow/src/main.rs"
# Replacing this fixture manifest only changes explicit workspace membership.
cat > "$WORK/project/Cargo.toml" <<'TOML'
[package]
name = "family-package"
version = "1.2.3"
edition = "2021"
[workspace]
members = ["helper", "worker", "shadow"]
default-members = ["."]
resolver = "2"
[[bin]]
name = "xwin-family"
path = "src/main.rs"
[[bin]]
name = "xwin-local"
path = "src/local.rs"
TOML
cargo generate-lockfile --offline --manifest-path "$WORK/project/Cargo.toml" > "$WORK/shadow-lock.log" 2>&1 || exit 1
cargo metadata --locked --offline --format-version 1 --filter-platform aarch64-pc-windows-msvc \
    --manifest-path "$WORK/project/Cargo.toml" > "$WORK/metadata.json" 2> "$WORK/shadow-metadata.log" || exit 1
reject_bins ambiguous 'missing or ambiguous: xwin-family' xwin-family '' '["xwin-family"]'
select_bins disambiguated xwin-family shadow-package '["xwin-family"]'
check 'explicit package disambiguates an otherwise colliding binary' equal "$STATUS" 0
check 'disambiguated receipt names the non-default provider' jq -e \
    '.package == "shadow-package" and .binary_source == "shadow/src/main.rs"' "$WORK/disambiguated.selection.json"
STATUS=0
cargo build --release --locked --offline --manifest-path "$WORK/project/Cargo.toml" \
    --target-dir "$WORK/shadow-target" --bin xwin-family --package shadow-package \
    > "$WORK/shadow-build.log" 2>&1 || STATUS=$?
check 'genuine Cargo builds the explicitly disambiguated provider' equal "$STATUS" 0
check 'explicit package selection produces the requested provider bytes' equal \
    "$("$WORK/shadow-target/release/xwin-family" 2>/dev/null)" shadow-package
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
((FAIL == 0))
