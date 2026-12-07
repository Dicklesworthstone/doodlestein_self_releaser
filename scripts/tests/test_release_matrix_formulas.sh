#!/usr/bin/env bash
# Real matrix collection/supervision with offline release and delivery boundaries.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
DSR_BUNDLE_FIXTURES_ONLY=true source "$HERE/test_release_bundle.sh"
source "$ROOT/src/release_finalize.sh"
export DSR_CONFIG_DIR="$WORK/config"
mkdir -p "$DSR_CONFIG_DIR/repos.d"
printf 'formulas:\n  managers: [scoop]\n' > "$DSR_CONFIG_DIR/repos.d/tool.yaml"
printf 'formulas:\n  scoop_bucket: owner/bucket\n' > "$DSR_CONFIG_DIR/config.yaml"
make_fixture "$WORK/builds"
make_plan "$WORK/builds" "$WORK/plan.json"

release_finalize() {
    local manifest="" pin
    printf 'published\n' >> "$WORK/publications"
    while (($#)); do
        case "$1" in --build-manifest) manifest=$2; shift 2 ;; *) shift ;; esac
    done
    pin=$(_slsa_sha256 "$manifest") || return 1
    if [[ "$MODE" == wrong-manifest ]]; then pin="$SOURCE_SHA"; fi
    # A destination edit during publication must not redirect the frozen plan.
    printf 'formulas:\n  scoop_bucket: owner/changed\n' > "$DSR_CONFIG_DIR/config.yaml"
    jq -c --arg sha "$SOURCE_SHA" --arg pin "$pin" --arg mode "$MODE" '
      {id:2,node_id:"repo",full_name:"owner/tool"} as $r |
      {id:9,node_id:"rel",tag_name:"v1.2.3",draft:($mode=="draft"),prerelease:false} as $rel |
      {kind:"dsr-release-finalization-result",status:(if $mode=="draft" then "ready" else "published" end),exit_code:0,dry_run:false,
       verification:{kind:"dsr-sbom-remote-verification",status:"verified",repository:$r,release:$rel,tag_commit:$sha,
          verification_policy:"expected-manifest-sha256",format:"spdx",artifact_count:(.artifacts|length),
          manifest:{name:"sbom-manifest.spdx.json",asset_id:999,sha256:.artifacts[0].sha256}},
       payloads:{kind:"dsr-release-payload-publication",status:"verified",dry_run:false,repository:$r,release:($rel|.draft=true),
          tag_commit:$sha,manifest_sha256:$pin,tool:.tool,assets:(.artifacts|to_entries|map(
              {name:.value.name,id:(.key+1),size:.value.size_bytes,state:"uploaded"}))}}' "$manifest"
}

_rf_formula_cli() {
    local file="" pin="" bucket="" skip=false
    printf 'attempt\n' >> "$WORK/delivery"
    while (($#)); do
        case "$1" in
            --finalized-result) file=$2; shift 2 ;; --receipt-sha256) pin=$2; shift 2 ;;
            --scoop-bucket) bucket=$2; shift 2 ;; --skip-homebrew) skip=true; shift ;; *) shift ;;
        esac
    done
    [[ "$bucket" == owner/bucket && "$skip" == true ]] || return 4
    _formulas_finalization_selection "$file" "$pin" > "$WORK/binding.json" || return $?
    if [[ "$MODE" == timeout ]]; then
        printf '%s\n' '{"command":"release-formulas","status":"error","exit_code":5,"details":{"operation_exit_code":124}}'
        return 5
    fi
    if [[ "$MODE" == package-failure ]]; then
        printf '%s\n' '{"command":"release-formulas","status":"error","exit_code":7,"details":{"error":"asset changed"}}'
        return 7
    fi
    if [[ "$MODE" == mismatched-delivery ]]; then pin="$SOURCE_SHA"; fi
    jq -nc --arg sha "$SOURCE_SHA" --arg pin "$pin" '{command:"release-formulas",status:"success",
        exit_code:0,details:{tool:"tool",repo:"owner/tool",tag:"v1.2.3",release_id:9,git_sha:$sha,
        dry_run:false,pushed:true,finalization_receipt_sha256:$pin}}'
}

pipeline() {
    printf 'formulas:\n  scoop_bucket: owner/bucket\n' > "$DSR_CONFIG_DIR/config.yaml"
    release_finalize_build_set --build-set "$WORK/plan.json" --bundle-dir "$WORK/bundle" --update-formulas "$@"
}
MODE=published
run_code 'public CLI can preview package delivery from a matrix' 0 bash "$ROOT/dsr" --json --dry-run release finalize \
    --build-set "$WORK/plan.json" --bundle-dir "$WORK/bundle" --update-formulas
assert 'preview names only the configured downstream manager' jq -e '.details.formulas.status=="planned" and
    .details.formulas.plan.managers==["scoop"] and .details.formulas.plan.scoop_bucket=="owner/bucket"' "$WORK/result.json"
assert 'dry run creates no bundle or package delivery' test ! -e "$WORK/bundle"
jq '.builds |= map(.driver="import")' "$WORK/plan.json" > "$WORK/build-plan.json"
run_code 'execution-plan preview also freezes delivery before any build' 0 bash "$ROOT/dsr" --json --dry-run release finalize \
    --build-plan "$WORK/build-plan.json" --build-dir "$WORK/compiled" --update-formulas
assert 'build-plan preview includes the package selection' jq -e '.details.stage=="build-plan" and
    .details.formulas.plan.scoop_bucket=="owner/bucket"' "$WORK/result.json"
assert 'build-plan preview creates no coordinator output' test ! -e "$WORK/compiled"
MODE=draft
run_code 'an unpublished draft never starts delivery' 1 pipeline
assert 'draft retains its publication status' jq -e '.publication_status=="ready" and
    .formulas.status=="waiting_for_publication"' "$WORK/result.json"
assert 'draft never invoked the package CLI' test ! -e "$WORK/delivery"
MODE=wrong-manifest
run_code 'mismatched build manifest prevents package delivery' 7 pipeline --promote
assert 'published release is preserved after rejection' jq -e '.publication_status=="published" and
    .status=="incomplete" and .formulas.exit_code==7' "$WORK/result.json"
assert 'mismatched release did not invoke the package CLI' test ! -e "$WORK/delivery"
MODE='package-failure'
run_code 'a package preflight failure preserves the successful publication' 7 pipeline --promote
assert 'package failure carries a bound standalone recovery command' jq -e '
    .publication_status=="published" and .formulas.status=="failed" and
    (.formulas.recovery_command|contains("--finalized-result") and contains("--receipt-sha256") and contains("--skip-homebrew"))' "$WORK/result.json"
file=$(jq -er .formulas.publication_receipt "$WORK/result.json") || exit 1
pin=$(jq -er .formulas.publication_receipt_sha256 "$WORK/result.json") || exit 1
assert 'retained retry file still matches the original pin' test "$(_slsa_sha256 "$file")" = "$pin"
assert 'original retained evidence is a successful publication' jq -e '.exit_code==0 and .status=="published"' "$file"
MODE=timeout
run_code 'matrix supervisor retains a completed publication after a package timeout' 5 pipeline --promote
assert 'matrix timeout reports the original transport status and retained recovery pin' jq -e '
    .status=="incomplete" and .publication_status=="published" and .formulas.status=="interrupted" and
    .formulas.result.operation_exit_code==124 and
    (.formulas.publication_receipt_sha256 as $pin|.formulas.recovery_command|contains($pin))' "$WORK/result.json"
# PID-directed and foreground-group signals must override even a completed
# receipt the worker emitted before it actually stopped.
cp "$WORK/result.json" "$WORK/interrupted.json" || exit 1
interrupt_waiter() {
    cat "$WORK/interrupted.json" || return 1
    kill -TERM "$signal_target" || return 1
    sleep 2
    return 5
}
for signal_target in "$BASHPID" 0; do
    run_code 'actual finalizer signal overrides an emitted package receipt' 5 _rf_result build-set 2 cat interrupt_waiter
    assert 'outer signal produces only the cancellation result' jq -e '
        .status=="error" and .error=="Release finalization interrupted" and (has("formulas")|not)' "$WORK/result.json"
done
MODE=mismatched-delivery
run_code 'unbound success from the package command is rejected' 4 pipeline --promote
assert 'unbound success has failed package status' jq -e '.formulas.status=="failed"' "$WORK/result.json"
MODE=published
run_code 'matrix automatically delivers the freshly verified payloads' 0 pipeline --promote
assert 'successful delivery includes the frozen selection and digest' jq -e '
    .status=="published" and .exit_code==0 and .formulas.status=="completed" and
    .formulas.plan.scoop_bucket=="owner/bucket" and
    .formulas.result.finalization_receipt_sha256==.formulas.publication_receipt_sha256' "$WORK/result.json"
printf 'formulas:\n  scoop_bucket: owner/bucket\n' > "$DSR_CONFIG_DIR/config.yaml"
run_code 'execution-plan imports reach the same pinned downstream delivery' 0 release_finalize_build_plan \
    --build-plan "$WORK/build-plan.json" --build-dir "$WORK/compiled" --promote --update-formulas
assert 'completed execution preserves build and delivery receipts' jq -e '
    .builds.status=="verified" and .bundle.publishable and .formulas.status=="completed" and
    .formulas.result.finalization_receipt_sha256==.formulas.publication_receipt_sha256' "$WORK/result.json"
printf '\nMatrix package delivery: %s passed, %s failed\n' "$PASS" "$FAIL"
[[ "$FAIL" == 0 ]]
