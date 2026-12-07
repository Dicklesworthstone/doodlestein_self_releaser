#!/usr/bin/env bash
# Export from ordinary build output, then consume the resulting plan through
# the public coordinator. Build directories can contain private unlisted files.
DSR_BUNDLE_FIXTURES_ONLY=true source "$(dirname "${BASH_SOURCE[0]}")/test_release_bundle.sh"
make_fixture "$WORK/builds"
producer="$WORK/builds/linux"
zip="$WORK/linux.zip"
printf 'private build log\n' > "$producer/artifacts/build.log"
export_cli() {
    "$ROOT/dsr" --json release export-build --id linux --repo owner/tool \
        --manifest "$producer/manifest.json" --artifacts "$producer/artifacts" --output "$1" "${@:2}"
}
run_code 'public export help supports JSON' 0 "$ROOT/dsr" release export-build --help --json
assert 'help uses the release export envelope' jq -e '.command=="release-export-build" and (.details.help|contains("--detached-manifest"))' "$WORK/result.json"
run_code 'dry export verifies actual producer bytes' 0 export_cli "$zip" --dry-run
assert 'dry export leaves the destination absent' test ! -e "$zip"
assert 'dry run emits a pinned one-job import plan' jq -e '
    .command=="release-export-build" and .details.dry_run and
    .details.plan.required_targets==["linux/amd64"] and .details.plan.builds[0].driver=="import" and
    (.details.plan|has("required_variants")|not)' "$WORK/result.json"
jq '.details.plan' "$WORK/result.json" > "$WORK/plan.json"
run_code 'export publishes a release shard' 0 export_cli "$zip"
assert 'written ZIP and manifest match the preview pins' jq -e --arg archive "$(_slsa_sha256 "$zip")" \
    --arg manifest "$(_slsa_sha256 "$producer/manifest.json")" \
    '.builds[0]|.archive_sha256==$archive and .manifest_sha256==$manifest' "$WORK/plan.json"
assert 'archive contains only manifest-selected files' python3 -I -c '
import sys,zipfile
with zipfile.ZipFile(sys.argv[1]) as z:
    assert sorted(z.namelist())==["artifacts/tool-1.2.3-linux","artifacts/tool-linux","build-manifest.json"]
' "$zip"
ln "$zip" "$WORK/first.zip" || exit 1
touch "$producer/artifacts/tool-linux"
run_code 'repeat export succeeds after a producer mtime change' 0 export_cli "$zip"
assert 'identical export retains its original inode' test "$zip" -ef "$WORK/first.zip"
run_code 'public multi-host coordinator imports the emitted plan' 0 "$ROOT/dsr" --json release build-plan \
    --plan "$WORK/plan.json" --output-dir "$WORK/consumer"
assert 'receiver retained the original manifest bytes' cmp -s "$producer/manifest.json" "$WORK/consumer/completed/linux/build-manifest.json"
assert 'imported binary is executable' test -x "$WORK/consumer/completed/linux/artifacts/tool-linux"
assert 'receiver retained identical payload bytes' cmp -s "$producer/artifacts/tool-linux" "$WORK/consumer/completed/linux/artifacts/tool-linux"

# Generate an import plan from an existing upload's immutable identifiers.
actions_export() {
    "$ROOT/dsr" --json release export-build --id linux --repo owner/tool --manifest "$producer/manifest.json" \
        --artifacts "$producer/artifacts" "$@"
}
actions_selection=(--github-run-id 91 --github-artifact-id 57 --github-artifact-sha256 "$(_slsa_sha256 "$zip")")
chmod 644 "$producer/artifacts/tool-1.2.3-linux" || exit 1
run_code 'emit a GitHub Actions import plan for a completed producer' 0 actions_export "${actions_selection[@]}"
assert 'Actions plan preserves the verified manifest, source and payload contracts' jq -e \
    --slurpfile local "$WORK/plan.json" --arg pin "$(_slsa_sha256 "$zip")" '
    .details.plan==($local[0]|.builds[0] |= (del(.archive) + {github_artifact:{run_id:91,artifact_id:57},executable_assets:["tool-linux"]})) and
    .details.plan.builds[0].archive_sha256==$pin and (.details|has("size_bytes")|not)' "$WORK/result.json"
jq -e '.details.plan' "$WORK/result.json" > "$WORK/actions-exported.json" || exit 1
run_code 'the coordinator accepts the emitted Actions plan before fetching it' 0 "$ROOT/dsr" --json release build-plan \
    --plan "$WORK/actions-exported.json" --output-dir "$WORK/actions-preview" --dry-run
# Hosted uploads can flatten executable bits. The producer list selects the
# complete mode policy even if a transfer records the opposite for both files.
python3 -I - "$producer" "$WORK/modes.zip" <<'PYZIP' || exit 1
from pathlib import Path
import sys
import zipfile
producer = Path(sys.argv[1])
with zipfile.ZipFile(sys.argv[2], "w") as out:
    out.write(producer / "manifest.json", "build-manifest.json")
    for name, mode in (("tool-linux", 0o644), ("tool-1.2.3-linux", 0o755)):
        member = zipfile.ZipInfo(name)
        member.create_system = 3
        member.external_attr = mode << 16
        out.writestr(member, (producer / "artifacts" / name).read_bytes())
PYZIP
jq --arg file "$WORK/modes.zip" --arg pin "$(_slsa_sha256 "$WORK/modes.zip")" \
    '.builds[0] |= (del(.github_artifact) + {archive:$file, archive_sha256:$pin})' \
    "$WORK/actions-exported.json" > "$WORK/modes-plan.json" || exit 1
modes_run() { "$ROOT/dsr" --json release build-plan --plan "$1" --output-dir "$2"; }
run_code 'modes survive a transport with inverted Unix permissions' 0 modes_run "$WORK/modes-plan.json" "$WORK/modes-run"
assert 'collector restores permission on the selected executable' test -x "$WORK/modes-run/bundle/release/artifacts/tool-linux"
assert 'collector clears permission on selected data' test ! -x "$WORK/modes-run/bundle/release/artifacts/tool-1.2.3-linux"
cp "$WORK/modes-run/state.json" "$WORK/observed-state" || exit 1
jq 'del(.jobs.linux.complete.executable_assets)' "$WORK/observed-state" > "$WORK/modes-run/state.json" || exit 1
run_code 'retained state cannot silently drop the selected modes' 2 modes_run "$WORK/modes-plan.json" "$WORK/modes-run"
cp "$WORK/observed-state" "$WORK/modes-run/state.json" || exit 1
for name in completed/linux bundle/inputs/linux bundle/release; do
    chmod 755 "$WORK/modes-run/$name/artifacts/tool-1.2.3-linux" || exit 1
    run_code "changed mode blocks reuse of $name" 7 modes_run "$WORK/modes-plan.json" "$WORK/modes-run"
    chmod 644 "$WORK/modes-run/$name/artifacts/tool-1.2.3-linux" || exit 1
done
for selection in '["tool-linux","Tool-Linux"]' '["another"]' '[]'; do
    jq --argjson modes "$selection" '.builds[0].executable_assets=$modes' "$WORK/modes-plan.json" > "$WORK/mode-selection.json" || exit 1
    case "$selection" in
        *Tool-Linux*) rc=4; kind=duplicate ;; *another*) rc=1; kind=unknown ;; *) rc=0; kind=none ;;
    esac
    run_code "admit only exact manifest mode names ($kind)" "$rc" modes_run "$WORK/mode-selection.json" "$WORK/mode-$kind"
done
assert 'an explicitly empty selection clears all execute bits' test ! -x "$WORK/mode-none/bundle/release/artifacts/tool-linux"
chmod 755 "$producer/artifacts/tool-1.2.3-linux" || exit 1
run_code 'mixing a local destination with Actions selection is refused' 4 actions_export \
    "${actions_selection[@]}" --output "$WORK/conflict.zip"
run_code 'incomplete Actions selection is refused' 4 actions_export --github-run-id 91 --github-artifact-id 57
run_code 'IDs that lose precision in JSON are refused' 4 actions_export --github-run-id 9007199254740992 \
    --github-artifact-id 57 --github-artifact-sha256 "$(_slsa_sha256 "$zip")"
run_code 'a malformed service digest is refused' 4 actions_export --github-run-id 91 \
    --github-artifact-id 57 --github-artifact-sha256 wrong
run_code 'portable mode requires a local ZIP output' 4 actions_export "${actions_selection[@]}" --portable
run_code 'detached manifest requires an Actions upload' 4 export_cli "$WORK/detached.zip" --detached-manifest
assert 'invalid export did not create a ZIP' test ! -e "$WORK/detached.zip"
run_code 'Actions producer emits a portable detached manifest' 0 actions_export "${actions_selection[@]}" --detached-manifest
assert 'only the original manifest filename crosses the producer boundary' jq -e \
    '.details.plan.builds[0].manifest=="manifest.json"' "$WORK/result.json"
cp -p "$producer/artifacts/tool-linux" "$WORK/saved-tool-linux" || exit 1
printf 'bad producer bytes\n' > "$producer/artifacts/tool-linux"
run_code 'the upload locator cannot hide corrupt local producer bytes' 7 actions_export "${actions_selection[@]}"
cp -p "$WORK/saved-tool-linux" "$producer/artifacts/tool-linux" || exit 1

# CI workflows can upload ordinary release assets alongside, or separately from,
# the reviewed producer manifest. Keep the producer's exact names and bytes.
cp "$producer/manifest.json" "$WORK/selected-manifest.json" || exit 1
python3 -I - "$WORK" "$producer" "$zip" <<'PY' || exit 1
import json
from pathlib import Path
import sys
import zipfile

work, producer, shard = map(Path, sys.argv[1:])
manifest = producer / "manifest.json"
names = [a["name"] for a in json.loads(manifest.read_bytes())["artifacts"]]
for layout in ("flat", "embedded", "mixed", "unlisted", "corrupt"):
    with zipfile.ZipFile(work / (layout + "-delivery.zip"), "w", zipfile.ZIP_DEFLATED) as archive:
        for i, name in enumerate(names):
            source = producer / "artifacts" / name
            if layout == "corrupt" and i == 0:
                archive.writestr(name, b"x" * source.stat().st_size)
            else:
                archive.write(source, "artifacts/" + name if layout == "mixed" and i == 0 else name)
        if layout in ("embedded", "mixed"):
            archive.write(manifest, "build-manifest.json")
        if layout == "unlisted":
            archive.writestr("unreviewed.txt", b"extra")
with zipfile.ZipFile(work / "zip-payload-delivery.zip", "w") as archive:
    archive.write(shard, "deliverable.zip")
PY
delivery_plan() {
    local archive="$WORK/$1-delivery.zip" manifest="$2"
    jq --arg archive "$archive" --arg digest "$(_slsa_sha256 "$archive")" --arg manifest "$manifest" '
        .builds[0] += {archive:$archive,archive_sha256:$digest} |
        if $manifest!="" then .builds[0].manifest=$manifest else . end' \
        "$WORK/plan.json" > "$WORK/$1-plan.json"
}
for layout in embedded flat; do
    manifest=''
    if [[ "$layout" == flat ]]; then manifest="selected-manifest.json"; fi
    delivery_plan "$layout" "$manifest" || exit 1
    run_code "import CI assets with the $layout layout" 0 "$ROOT/dsr" --json release build-plan \
        --plan "$WORK/$layout-plan.json" --output-dir "$WORK/$layout-run"
    assert "$layout retains the original manifest bytes" cmp -s "$producer/manifest.json" \
        "$WORK/$layout-run/completed/linux/build-manifest.json"
    assert "$layout retains executable permissions carried by the ZIP" test -x \
        "$WORK/$layout-run/completed/linux/artifacts/tool-linux"
    assert "$layout retains the selected executable bytes" cmp -s "$producer/artifacts/tool-linux" \
        "$WORK/$layout-run/completed/linux/artifacts/tool-linux"
done
for layout in mixed unlisted corrupt; do
    manifest="$WORK/selected-manifest.json"
    if [[ "$layout" == mixed ]]; then manifest=''; fi
    delivery_plan "$layout" "$manifest" || exit 1
    run_code "reject $layout CI delivery" 1 "$ROOT/dsr" --json release build-plan \
        --plan "$WORK/$layout-plan.json" --output-dir "$WORK/$layout-run"
    assert "$layout fails before publishing a recovery candidate" jq -e \
        '.jobs.linux.candidate==null and .jobs.linux.complete==null' "$WORK/$layout-run/state.json"
done
for invalid in .. './selected-manifest.json' 'sub/manifest.json' 'bad\manifest.json'; do
    jq --arg loc "$invalid" '.builds[0].manifest=$loc' "$WORK/flat-plan.json" > "$WORK/bad-locator.json" || exit 1
    run_code "reject unsafe portable manifest $invalid" 4 "$ROOT/dsr" --json release build-plan \
        --plan "$WORK/bad-locator.json" --output-dir "$WORK/bad-locator-run" --dry-run
done
jq --arg dir "$producer/artifacts" '.builds[0] |= (del(.archive,.archive_sha256)+{artifacts_dir:$dir})' \
    "$WORK/flat-plan.json" > "$WORK/directory-plan.json" || exit 1
run_code 'directory imports still require absolute manifest paths' 4 "$ROOT/dsr" --json release build-plan \
    --plan "$WORK/directory-plan.json" --output-dir "$WORK/directory-run" --dry-run
jq 'del(.builds[0].manifest_sha256)' "$WORK/flat-plan.json" > "$WORK/unpinned-detached.json" || exit 1
run_code 'require an independent manifest pin for a detached delivery' 4 "$ROOT/dsr" --json release build-plan \
    --plan "$WORK/unpinned-detached.json" --output-dir "$WORK/unpinned-detached-run"
mv "$WORK/selected-manifest.json" "$WORK/offline-manifest.json" || exit 1
mv "$WORK/flat-delivery.zip" "$WORK/offline-delivery.zip" || exit 1
run_code 'resume with both producer inputs offline' 0 "$ROOT/dsr" --json release build-plan \
    --plan "$WORK/flat-plan.json" --output-dir "$WORK/flat-run"
assert 'offline resume reuses the verified attempt' jq -e \
    '(.jobs.linux.attempts|length)==1' "$WORK/flat-run/state.json"
jq --arg hash "$(_slsa_sha256 "$zip")" --argjson size "$(wc -c < "$zip")" '
    .artifacts=[.artifacts[0]+{name:"deliverable.zip",archive_format:"zip",sha256:$hash,size_bytes:$size}]' \
    "$producer/manifest.json" > "$WORK/zip-manifest.json" || exit 1
delivery_plan zip-payload "$WORK/zip-manifest.json" || exit 1
jq --arg hash "$(_slsa_sha256 "$WORK/zip-manifest.json")" '.builds[0].manifest_sha256=$hash' \
    "$WORK/zip-payload-plan.json" > "$WORK/single-zip-plan.json" || exit 1
run_code 'a separately selected single ZIP remains a release asset' 0 "$ROOT/dsr" --json release build-plan \
    --plan "$WORK/single-zip-plan.json" --output-dir "$WORK/single-zip-run"
assert 'the ZIP is retained byte for byte as a deliverable' cmp -s "$zip" \
    "$WORK/single-zip-run/completed/linux/artifacts/deliverable.zip"

# actions/upload-artifact can wrap an already exported shard in its own ZIP.
python3 -I - "$WORK" "$zip" <<'PY' || exit 1
from pathlib import Path
import sys
import zipfile

work, shard = map(Path, sys.argv[1:])
def wrap(name, source, member="release shard.zip", extra=False):
    with zipfile.ZipFile(work / name, "w", zipfile.ZIP_DEFLATED) as out:
        out.write(source, member)
        if extra:
            out.writestr("unreviewed.txt", b"extra")

wrap("wrapped.zip", shard)
wrap("too-deep.zip", work / "wrapped.zip")
wrap("extra.zip", shard, extra=True)
wrap("subdirectory.zip", shard, "nested/shard.zip")
with zipfile.ZipFile(work / "unsafe-inner.zip", "w") as inner:
    inner.writestr("../escape", b"x")
wrap("unsafe.zip", work / "unsafe-inner.zip")
PY
wrapped_plan() {
    jq --arg archive "$WORK/$1.zip" --arg hash "$(_slsa_sha256 "$WORK/$1.zip")" \
        '.builds[0] += {archive:$archive, archive_sha256:$hash}' "$WORK/plan.json" > "$WORK/$1-plan.json"
}
wrapped_plan wrapped || exit 1
run_code 'import an uploaded export with its outer digest and original manifest pin' 0 "$ROOT/dsr" --json release build-plan \
    --plan "$WORK/wrapped-plan.json" --output-dir "$WORK/wrapped-run"
assert 'wrapped transfer preserves the manifest' cmp -s "$producer/manifest.json" \
    "$WORK/wrapped-run/completed/linux/build-manifest.json"
assert 'wrapped executable matches the producer' cmp -s "$producer/artifacts/tool-linux" \
    "$WORK/wrapped-run/completed/linux/artifacts/tool-linux"
assert 'wrapped executable retains its mode' test -x "$WORK/wrapped-run/completed/linux/artifacts/tool-linux"
for field in archive_sha256 manifest_sha256; do
    jq --arg field "$field" '.builds[0][$field]=("f"*64)' "$WORK/wrapped-plan.json" > "$WORK/bad-pin.json" || exit 1
    run_code "wrapped imports enforce the selected $field" 1 "$ROOT/dsr" --json release build-plan \
        --plan "$WORK/bad-pin.json" --output-dir "$WORK/bad-$field"
    assert "a mismatching $field withholds the wrapped shard" test ! -e "$WORK/bad-$field/completed/linux"
done
mv "$WORK/wrapped.zip" "$WORK/offline.zip" || exit 1
run_code 'resume wrapped import after the delivery goes offline' 0 "$ROOT/dsr" --json release build-plan \
    --plan "$WORK/wrapped-plan.json" --output-dir "$WORK/wrapped-run"
for bad in too-deep extra subdirectory unsafe; do
    wrapped_plan "$bad" || exit 1
    run_code "reject unsupported or unsafe wrapper: $bad" 1 "$ROOT/dsr" --json release build-plan \
        --plan "$WORK/$bad-plan.json" --output-dir "$WORK/$bad-run"
    assert "$bad did not publish a shard" test ! -e "$WORK/$bad-run/completed/linux"
done

# Only the ZIP and the emitted plan cross the producer/receiver boundary.
mkdir -p "$WORK/shipping" "$WORK/received"
run_code 'export a relocatable build' 0 export_cli "$WORK/shipping/tool shard.zip" --portable
jq -e '.details.plan' "$WORK/result.json" > "$WORK/received/plan.json" || exit 1
assert 'portable plan contains only the archive filename' jq -e \
    '.builds[0].archive=="tool shard.zip"' "$WORK/received/plan.json"
mv "$WORK/shipping/tool shard.zip" "$WORK/received/tool shard.zip" || exit 1
run_code 'consume the unedited plan after moving its archive' 0 "$ROOT/dsr" --json release build-plan \
    --plan "$WORK/received/plan.json" --output-dir "$WORK/portable-build"
assert 'relocated payload matches the original' cmp -s "$producer/artifacts/tool-linux" \
    "$WORK/portable-build/completed/linux/artifacts/tool-linux"
jq '.builds[0].archive="../linux.zip"' "$WORK/received/plan.json" > "$WORK/received/escape.json"
run_code 'reject relative archive traversal before creating state' 4 "$ROOT/dsr" --json release build-plan \
    --plan "$WORK/received/escape.json" --output-dir "$WORK/escape"
assert 'invalid locator creates no state' test ! -e "$WORK/escape"

# Exercise the same Python descriptor locks and shasum path used by a Mac
# without GNU coreutils or util-linux, including the final bundle collector.
mkdir "$WORK/portable-bin" || exit 1
for tool in env bash python3 jq find cp mv mktemp mkdir chmod shasum awk wc cat ln rm date basename dirname sort sed stat cmp; do
    location=$(command -v "$tool") || exit 1
    ln -s "$location" "$WORK/portable-bin/$tool" || exit 1
done
run_code 'pinned ZIP imports with Python locking and shasum' 0 env PATH="$WORK/portable-bin" \
    bash "$ROOT/src/release_builds.sh" --plan "$WORK/plan.json" --output-dir "$WORK/portable-import"
assert 'portable verification assembles the identical selected executable' cmp -s \
    "$producer/artifacts/tool-linux" "$WORK/portable-import/bundle/release/artifacts/tool-linux"
if [[ "$(uname -s)" == Darwin ]]; then
    jq '.required_targets=["windows/amd64"] | .builds=[{id:"windows", driver:"xwin", targets:.required_targets,
        project:"/absent/project",toolchain_manifest:"/absent/toolchain",toolchain_sha256:("a"*64),binary:"tool"}]' \
        "$WORK/plan.json" > "$WORK/compile.json"
    run_code 'Mac refuses compiler supervision before making state' 3 "$ROOT/dsr" --json release build-plan \
        --plan "$WORK/compile.json" --output-dir "$WORK/unsupported"
    assert 'compiler refusal leaves no state' test ! -e "$WORK/unsupported"
fi

# Two independent producers share a scheduling platform, but own different
# compiler variants. Model their receipts and run the real archive coordinator.
for abi in gnu musl; do
    dir="$WORK/$abi"
    name="tool-linux-$abi"
    triple="x86_64-unknown-linux-$abi"
    mkdir -p "$dir/artifacts"
    printf 'independent %s payload\n' "$abi" > "$dir/artifacts/$name"
    jq --arg triple "$triple" --arg name "$name" --arg abi "$abi" \
        --arg hash "$(_slsa_sha256 "$dir/artifacts/$name")" --argjson size "$(wc -c < "$dir/artifacts/$name")" '
        .run_id=$abi |
        .artifacts=[.artifacts[0]+{name:$name,target_triple:$triple,sha256:$hash,size_bytes:$size}] |
        .required_assets=[.artifacts[0]|{name,target,target_triple,archive_format}] |
        .build_environments[0] += {method:"native",target_triple:$triple} |
        if $abi=="gnu" then .required_variants=[.artifacts[0]|{target,target_triple}] else . end
    ' "$producer/manifest.json" > "$dir/manifest.json" || exit 1
    run_code "$abi producer exports its ABI" 0 "$ROOT/dsr" --json release export-build --repo owner/tool \
        --id "$abi" --manifest "$dir/manifest.json" --artifacts "$dir/artifacts" --output "$dir/build.zip"
    jq -e '.details.plan' "$WORK/result.json" > "$dir/plan.json" || exit 1
    assert "$abi job carries its compiler identity and exact asset contract" jq -e \
        --arg triple "$triple" --slurpfile producer "$dir/manifest.json" '
        .required_variants==[{target:"linux/amd64",target_triple:$triple}] and
        .builds[0].variants==.required_variants and .required_assets==$producer[0].required_assets' "$dir/plan.json"
done
jq -s '.[0]+{builds:map(.builds[]),required_variants:map(.required_variants[]),
             required_assets:map(.required_assets[])}' "$WORK/gnu/plan.json" "$WORK/musl/plan.json" > "$WORK/abis.json"
run_code 'both public exports compose into one same-platform release' 0 "$ROOT/dsr" --json release build-plan \
    --plan "$WORK/abis.json" --output-dir "$WORK/abi-consumer"
assert 'aggregate retains both verified ABI contracts and both successes' jq -e --slurpfile plan "$WORK/abis.json" '
    .summary.success==2 and .required_variants==$plan[0].required_variants and
    .required_assets==$plan[0].required_assets' "$WORK/abi-consumer/bundle/release/build-manifest.json"
for abi in gnu musl; do
    jq '.builds[0].archive="build.zip"' "$WORK/$abi/plan.json" > "$WORK/$abi/portable.json" || exit 1
done
for abi in gnu musl; do
    jq '.builds[0].manifest="manifest.json"' "$WORK/$abi/portable.json" > "$WORK/$abi/sidecar.json" || exit 1
done
run_code 'joined plans resolve matching sidecar filenames at their individual origins' 0 "$ROOT/dsr" --json release build-plan \
    --plan "$WORK/musl/sidecar.json" --add-plan "$WORK/gnu/sidecar.json" --output-dir "$WORK/sidecar-preview" --dry-run
assert 'both detached manifest paths survive normalization' jq -e --arg base "$WORK" \
    'all(.details.plan.builds[]; .manifest==($base+"/"+.id+"/manifest.json"))' "$WORK/result.json"
run_code 'each portable plan resolves the same ZIP name in its own directory' 0 "$ROOT/dsr" --json release build-plan \
    --plan "$WORK/musl/portable.json" --add-plan "$WORK/gnu/portable.json" --output-dir "$WORK/joined"
assert 'composed plan is identical to the reviewed hand-written matrix' cmp -s \
    "$WORK/abi-consumer/plan.json" "$WORK/joined/plan.json"
run_code 'reversed input order resumes the same completed release' 0 "$ROOT/dsr" --json release build-plan \
    --plan "$WORK/gnu/plan.json" --add-plan "$WORK/musl/plan.json" --output-dir "$WORK/joined"
assert 'verified jobs each retain a single attempt' jq -e 'all(.jobs[]; (.attempts|length)==1)' "$WORK/joined/state.json"

jq '.source_sha=("b"*40)' "$WORK/gnu/plan.json" > "$WORK/other-source.json"
run_code 'mixed source commits are refused before creating output' 4 "$ROOT/dsr" --json release build-plan \
    --plan "$WORK/musl/plan.json" --add-plan "$WORK/other-source.json" --output-dir "$WORK/unbound"
jq '.builds[0].id="different-job"' "$WORK/gnu/plan.json" > "$WORK/other-job.json"
run_code 'duplicate compiler ownership is refused with distinct job IDs' 4 "$ROOT/dsr" --json release build-plan \
    --plan "$WORK/gnu/plan.json" --add-plan "$WORK/other-job.json" --output-dir "$WORK/unbound"
jq 'del(.required_assets)' "$WORK/gnu/plan.json" > "$WORK/no-asset-contract.json"
run_code 'merging cannot silently discard an asset contract' 4 "$ROOT/dsr" --json release build-plan \
    --plan "$WORK/musl/plan.json" --add-plan "$WORK/no-asset-contract.json" --output-dir "$WORK/unbound"
assert 'incompatible inputs have no execution state' test ! -e "$WORK/unbound"

jq '.required_variants[0].target_triple="aarch64-unknown-linux-gnu"' "$WORK/gnu/manifest.json" > "$WORK/wrong-abi.json"
run_code 'explicit compiler requirements cannot be replaced by inferred ones' 4 "$ROOT/dsr" --json release export-build \
    --repo owner/tool --id gnu --manifest "$WORK/wrong-abi.json" --artifacts "$WORK/gnu/artifacts" --output "$WORK/wrong.zip"
assert 'a contradictory compiler contract leaves no ZIP' test ! -e "$WORK/wrong.zip"

printf 'existing different content\n' > "$WORK/occupied.zip"
run_code 'conflicting output is refused' 2 export_cli "$WORK/occupied.zip"
assert 'conflict preserves existing output bytes' grep -Fxq 'existing different content' "$WORK/occupied.zip"
ln -s "$zip" "$WORK/link.zip"
run_code 'symlink destination is refused' 4 export_cli "$WORK/link.zip"
cp "$producer/manifest.json" "$WORK/original.json"
sed '1s/{/{"status":"failure",/' "$WORK/original.json" > "$producer/manifest.json"
run_code 'duplicate manifest keys cannot create an unimportable archive' 7 export_cli "$WORK/invalid.zip"
cp "$WORK/original.json" "$producer/manifest.json"
printf 'wrong\n' > "$producer/artifacts/tool-linux"
run_code 'damaged producer bytes fail the export' 7 export_cli "$WORK/invalid.zip"
assert 'failed exports leave no ZIP' test ! -e "$WORK/invalid.zip"
mv "$producer/artifacts/tool-linux" "$WORK/broken"
run_code 'an incomplete delivery cannot be exported' 7 export_cli "$WORK/missing.zip"
assert 'missing payload leaves the destination absent' test ! -e "$WORK/missing.zip"
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
((FAIL == 0))
