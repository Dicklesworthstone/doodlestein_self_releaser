#!/usr/bin/env bash
# Independently produced binaries for a single compiler target, using real
# manifests, files, archives and the public release admission modules.
DSR_BUNDLE_FIXTURES_ONLY=true source "$(dirname "${BASH_SOURCE[0]}")/test_release_bundle.sh"
make_fixture "$WORK/template"
for id in client daemon worker; do
    dir="$WORK/$id"
    mkdir -p "$dir/artifacts" || exit 1
    printf 'component executable %s\n' "$id" > "$dir/artifacts/$id"
    jq --arg id "$id" --arg pin "$(_slsa_sha256 "$dir/artifacts/$id")" \
        --argjson size "$(wc -c < "$dir/artifacts/$id")" '
        .run_id=$id | .artifacts=[.artifacts[0]+{name:$id,sha256:$pin,size_bytes:$size,target_triple:"x86_64-unknown-linux-musl"}] |
        .build_environments[0]+={method:"native",host:$id,target_triple:"x86_64-unknown-linux-musl"}' \
        "$WORK/template/linux/manifest.json" > "$dir/manifest.json" || exit 1
    jq -n --arg dir "$dir" --arg id "$id" --arg pin "$(_slsa_sha256 "$dir/manifest.json")" \
        '{id:$id,targets:["linux/amd64"],variants:[{target:"linux/amd64",target_triple:"x86_64-unknown-linux-musl"}],
          asset_names:[$id],manifest:($dir+"/manifest.json"),manifest_sha256:$pin,artifacts_dir:($dir+"/artifacts")}' >> "$WORK/jobs" || exit 1
done
jq -s --arg sha "$SOURCE_SHA" '{schema_version:1,repo:"owner/tool",tool:"tool",tag:"v1.2.3",source_sha:$sha,
    required_targets:.[0].targets,required_variants:.[0].variants,
    required_assets:map(.variants[0]+{name:.id,archive_format:"binary"}),builds:.}' "$WORK/jobs" > "$WORK/set.json"
run_code 'assemble three independently built binaries on one compiler target' 0 collect "$WORK/set.json" "$WORK/out"
release="$WORK/out/release"
assert 'bundle preserves three distinct compiler observations and successes' jq -e '
    .summary=={total:3,success:3,failed:0} and (.required_variants|length)==1 and
    [.build_environments[]|(.component_id==.host)]==[true,true,true] and
    all(.artifacts[];.component_ids==[.name])' "$release/build-manifest.json"
run_code 'ordinary provenance retains each independent component' 0 _slsa_manifest_statement \
    "$release/build-manifest.json" owner/tool dsr:test
assert 'provenance binds all three subjects and component tasks' jq -e '
    (.subject|length)==3 and (.dsr_evidence.build_tasks|map(.component_id))==["client","daemon","worker"]' "$WORK/result.json"
for edit in 'del(.builds[1].asset_names)' '.builds[1].asset_names=["client"]' 'del(.required_assets)' '.builds[0].asset_names=[]' '.builds[1].id="CLIENT"'; do
    jq "$edit" "$WORK/set.json" > "$WORK/invalid.json" || exit 1
    run_code "reject incomplete or ambiguous ownership before collection ($edit)" 4 collect "$WORK/invalid.json" "$WORK/rejected"
    assert 'invalid plan creates no collection' test ! -e "$WORK/rejected"
done
jq '.builds[0].asset_names=["daemon"] | .builds[1].asset_names=["client"]' "$WORK/set.json" > "$WORK/swapped.json"
run_code 'reject valid bytes supplied by the wrong component' 7 collect "$WORK/swapped.json" "$WORK/swapped"
jq -n '{schema_version:1,artifacts:[{name:"tools.tar.gz",aliases:["latest-tools.tar.gz"],target:"linux/amd64",
        target_triple:"x86_64-unknown-linux-musl",archive_format:"tar.gz",
        members:(["client","daemon","worker"]|map({source:.,path:("bin/"+.)}))}]}' > "$WORK/recipe.json"
run_code 'package all independent binaries into a single release archive' 0 bash "$ROOT/src/release_packaging.sh" \
    --recipe "$WORK/recipe.json" --manifest "$release/build-manifest.json" --manifest-sha256 "$(_slsa_sha256 "$release/build-manifest.json")" \
    --artifacts-dir "$release/artifacts" --output-dir "$WORK/packaged" --repo owner/tool --tag v1.2.3 --sha "$SOURCE_SHA"
assert 'both archive names retain all three component owners' jq -e '
    (.artifacts|length)==2 and all(.artifacts[];.component_ids==["client","daemon","worker"] and
        .component_assets==["client","daemon","worker"])' "$WORK/packaged/release/build-manifest.json"
jq '.artifacts[0].component_ids=["client"]' "$WORK/packaged/release/build-manifest.json" > "$WORK/false-owner.json"
run_code 'an archive alias cannot claim a different producer for its original members' 4 \
    _slsa_manifest_statement "$WORK/false-owner.json" owner/tool dsr:test
jq '.artifacts[0]+={component_assets:["client"],component_ids:["client"]}' "$WORK/packaged/release/build-manifest.json" > "$WORK/false-members.json"
run_code 'the full source map binds every archive alias to the same original members' 4 \
    _slsa_manifest_statement "$WORK/false-members.json" owner/tool dsr:test
assert 'archive contains the original worker' bash -c 'tar -xOzf "$1" bin/worker | cmp - "$2"' \
    _ "$WORK/packaged/release/artifacts/tools.tar.gz" "$WORK/worker/artifacts/worker"

for id in client daemon worker; do
    dir="$WORK/$id"
    run_code "export the $id component with its original manifest" 0 "$ROOT/dsr" --json release export-build \
        --repo owner/tool --id "$id" --component --manifest "$dir/manifest.json" --artifacts "$dir/artifacts" --output "$dir/build.zip" --portable
    jq -e '.details.plan' "$WORK/result.json" > "$dir/plan.json" || exit 1
    assert "$id export pins its exact producer inventory and ABI" jq -e --arg id "$id" '
        .builds[0].asset_names==[$id] and .required_assets==[{name:$id,target:"linux/amd64",
        archive_format:"binary",target_triple:"x86_64-unknown-linux-musl"}]' "$dir/plan.json"
done
plans=(--plan "$WORK/client/plan.json" --add-plan "$WORK/daemon/plan.json" --add-plan "$WORK/worker/plan.json")
run_code 'stage one owner without starting the other producers' 0 "$ROOT/dsr" --json release build-plan \
    "${plans[@]}" --output-dir "$WORK/run" --only-job client
mv "$WORK/client/build.zip" "$WORK/client/offline.zip" || exit 1
run_code 'assemble the remaining owners while the first producer is offline' 0 "$ROOT/dsr" --json release build-plan \
    "${plans[@]}" --output-dir "$WORK/run"
assert 'joined plan and completed set retain ownership and one shared compiler variant' jq -e \
    '.builds|map(.asset_names)==[["client"],["daemon"],["worker"]]' "$WORK/run/build-set.json"
assert 'joined independent ZIPs produced every owned binary' cmp "$WORK/run/bundle/release/artifacts/daemon" "$WORK/daemon/artifacts/daemon"
source "$ROOT/src/release_finalize.sh" || exit 1
verified_set=$(cat "$WORK/run/build-set.json") || exit 1
run_code 'finalizer accepts the exact imported manifest pins' 0 _rf_build_plan_selection_matches \
    "$WORK/run/plan.json" "$verified_set"
changed_set=$(jq '.builds[1].manifest_sha256=.builds[0].manifest_sha256' <<< "$verified_set") || exit 1
run_code 'finalizer rejects a different component manifest pin at handoff' 7 _rf_build_plan_selection_matches \
    "$WORK/run/plan.json" "$changed_set"
cp "$WORK/run/state.json" "$WORK/saved-state.json" || exit 1
jq 'del(.jobs.client.complete.asset_names)' "$WORK/saved-state.json" > "$WORK/run/state.json" || exit 1
run_code 'resume rejects a checkpoint stripped of the original assignment' 2 "$ROOT/dsr" --json release build-plan \
    "${plans[@]}" --output-dir "$WORK/run"
cp "$WORK/saved-state.json" "$WORK/run/state.json" || exit 1
if command -v minisign >/dev/null; then
    minisign -G -W -s "$WORK/secret" -p "$WORK/public" >/dev/null || exit 1
    run_code 'sign the complete component matrix through the public finalizer' 0 "$ROOT/dsr" --json release finalize \
        --build-plan "$WORK/client/plan.json" --add-plan "$WORK/daemon/plan.json" --add-plan "$WORK/worker/plan.json" \
        --build-dir "$WORK/run" --prepare-signatures-only --integrity-dir "$WORK/proofs" --public-key "$WORK/public" \
        --secret-key "$WORK/secret" --require-provenance --provenance-builder dsr:component-test
    assert 'the signed receipt binds component provenance' jq -e '.details.status=="prepared" and
        .details.provenance_documents.signature.size>0' "$WORK/result.json"
fi
printf 'Component build sets: %s passed, %s failed\n' "$PASS" "$FAIL"
((FAIL == 0))
