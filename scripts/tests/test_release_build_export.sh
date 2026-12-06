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
assert 'help uses the release export envelope' jq -e '.command=="release-export-build" and (.details.help|contains("--manifest"))' "$WORK/result.json"
run_code 'dry export verifies actual producer bytes' 0 export_cli "$zip" --dry-run
assert 'dry export leaves the destination absent' test ! -e "$zip"
assert 'dry run emits a pinned one-job import plan' jq -e '
    .command=="release-export-build" and .details.dry_run and
    .details.plan.required_targets==["linux/amd64"] and .details.plan.builds[0].driver=="import"' "$WORK/result.json"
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
