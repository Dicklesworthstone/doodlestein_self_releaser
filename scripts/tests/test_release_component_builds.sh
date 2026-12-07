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
for edit in 'del(.builds[1].asset_names)' '.builds[1].asset_names=["client"]' 'del(.required_assets)' '.builds[0].asset_names=[]'; do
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
    (.artifacts|length)==2 and all(.artifacts[];.component_ids==["client","daemon","worker"])' "$WORK/packaged/release/build-manifest.json"
assert 'archive contains the original worker' bash -c 'tar -xOzf "$1" bin/worker | cmp - "$2"' \
    _ "$WORK/packaged/release/artifacts/tools.tar.gz" "$WORK/worker/artifacts/worker"
printf 'Component build sets: %s passed, %s failed\n' "$PASS" "$FAIL"
((FAIL == 0))
