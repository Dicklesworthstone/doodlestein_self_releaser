#!/usr/bin/env bash
# Exercise the installed signing and publishing CLIs with real Minisign keys.
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
command -v minisign >/dev/null || { echo 'SKIP: minisign required for signed receipt handoff'; exit 0; }
work=$(mktemp -d) || exit 1
trap 'rm -rf -- "$work"' EXIT
work=$(cd "$work" && pwd -P) || exit 1
export HOME="$work/home" DSR_STATE_DIR="$work/state" DSR_CONFIG_DIR="$work/config"
signer="$work/signer"; publisher="$work/publisher"
mkdir -p "$signer/input" "$publisher" "$HOME" "$work/bin" || exit 1
printf '#!/bin/sh\necho unexpected >> "%s"\nexit 99\n' "$work/network" > "$work/bin/gh"
chmod +x "$work/bin/gh" || exit 1
export PATH="$work/bin:$PATH"
digest() { local d; d=$(shasum -a 256 < "$1") || return 1; printf '%s\n' "${d%% *}"; }
run() {
    local expected=$1 code=0; shift
    "$@" > "$work/result.json" 2> "$work/error" || code=$?
    if [[ "$code" != "$expected" ]] || ! jq -es --argjson code "$expected" \
        'length==1 and .[0].command=="release-finalize" and .[0].exit_code==$code and .[0].details.exit_code==$code' \
        "$work/result.json" >/dev/null; then
        cat "$work/error" "$work/result.json" >&2; return 1
    fi
}
minisign -G -W -s "$signer/secret" -p "$work/key.pub" >/dev/null || exit 1
sha=$(printf '1%.0s' {1..40})
printf 'payload\n' > "$signer/input/demo"
jq -nc --arg sha "$sha" --arg pin "$(digest "$signer/input/demo")" \
    '{schema_version:"1.0.0",status:"success",tool:"demo",version:"v1.0.0",run_id:"test-signed-receipt",
      built_at:"2026-01-01T00:00:00Z",source:{git_sha:$sha,git_ref:"refs/tags/v1.0.0",dependencies:[]},
      summary:{total:1,success:1,failed:0},artifacts:[{name:"demo",target:"linux/amd64",
      sha256:$pin,size_bytes:8,archive_format:"binary"}]}' > "$signer/build.json" || exit 1
jq -nc --arg sha "$sha" --arg path "$signer" --arg pin "$(digest "$signer/build.json")" \
    '{schema_version:1,repo:"owner/demo",tag:"v1.0.0",source_sha:$sha,tool:"demo",required_targets:["linux/amd64"],
      builds:[{id:"linux",targets:["linux/amd64"],manifest:($path+"/build.json"),manifest_sha256:$pin,
        artifacts_dir:($path+"/input")}]}' > "$signer/set.json" || exit 1
cli=("$ROOT/dsr" --json release finalize)
run 0 "${cli[@]}" --build-set "$signer/set.json" --bundle-dir "$signer/bundle" \
    --prepare-signatures-only --integrity-dir "$signer/proofs" --public-key "$work/key.pub" --secret-key "$signer/secret" \
    --require-provenance --provenance-builder test:signer || exit 1
jq -e '.details.status=="prepared" and .details.provenance_documents.signature.size>0' "$work/result.json" >/dev/null || exit 1
cp "$work/result.json" "$publisher/receipt.json" || exit 1
pin=$(digest "$publisher/receipt.json") || exit 1
export_args=(--prepared-receipt "$publisher/receipt.json" --receipt-sha256 "$pin"
    --build-manifest "$signer/bundle/release/build-manifest.json" --artifacts "$signer/bundle/release/artifacts"
    --integrity-dir "$signer/proofs" --public-key "$work/key.pub")
printf 'private signer note\n' > "$signer/proofs/operator-note" || exit 1
run 0 "${cli[@]}" --export-prepared "$publisher/signed.zip" "${export_args[@]}" --dry-run || exit 1
[[ ! -e "$publisher/signed.zip" ]] || exit 1
transport_pin=$(jq -er .details.archive_sha256 "$work/result.json") || exit 1
run 0 "${cli[@]}" --export-prepared "$publisher/signed.zip" "${export_args[@]}" || exit 1
[[ "$(digest "$publisher/signed.zip")" == "$transport_pin" ]] || exit 1
run 0 "${cli[@]}" --export-prepared "$publisher/signed.zip" "${export_args[@]}" || exit 1
chmod 644 "$publisher/signed.zip" || exit 1
run 2 "${cli[@]}" --export-prepared "$publisher/signed.zip" "${export_args[@]}" --dry-run || exit 1
chmod 600 "$publisher/signed.zip" || exit 1
run 4 "${cli[@]}" --export-prepared "$signer/proofs/overlap.zip" --prepared-receipt "$publisher/receipt.json" \
    --receipt-sha256 "$pin" --build-manifest "$signer/bundle/release/build-manifest.json" \
    --artifacts "$signer/bundle/release/artifacts" --integrity-dir "$signer/proofs/" --public-key "$work/key.pub" || exit 1
[[ ! -e "$signer/proofs/overlap.zip" ]] || exit 1
python3 - "$publisher/signed.zip" "$publisher/receipt.json" <<'PY' || exit 1
import json, sys, zipfile
with open(sys.argv[2], "rb") as f:
    original = f.read()
receipt = json.loads(original)["details"]
expected = {"prepared.json", "build-manifest.json", "artifacts/demo"}
expected.update("proofs/" + item["name"] for item in receipt["integrity_documents"])
expected.update("proofs/" + item["name"] for item in receipt["provenance_documents"].values())
with zipfile.ZipFile(sys.argv[1]) as archive:
    assert sorted(archive.namelist()) == sorted(expected)
    assert archive.read("prepared.json") == original
    assert archive.read("artifacts/demo") == b"payload\n"
PY
printf 'another transfer' > "$publisher/conflict.zip" || exit 1
run 2 "${cli[@]}" --export-prepared "$publisher/conflict.zip" "${export_args[@]}" --dry-run || exit 1
run 2 "${cli[@]}" --export-prepared "$publisher/conflict.zip" "${export_args[@]}" || exit 1
[[ "$(cat "$publisher/conflict.zip")" == 'another transfer' ]] || exit 1
cp -R "$signer/bundle/release/artifacts" "$signer/proofs" "$publisher/" || exit 1
cp "$signer/bundle/release/build-manifest.json" "$publisher/build.json" || exit 1
# All producer-local absolute paths in the receipt now refer to missing files.
mv "$signer" "$work/disconnected" || exit 1
pin=$(digest "$publisher/receipt.json") || exit 1
import_args=(--archive-sha256 "$transport_pin" --receipt-sha256 "$pin" --public-key "$work/key.pub")
python3 -c 'import sys; open(sys.argv[1], "xb").truncate(8 * 1024**3 + 1)' "$publisher/oversize.zip" || exit 1
run 2 "${cli[@]}" --import-prepared "$publisher/oversize.zip" "${import_args[@]}" --inputs-dir "$publisher/oversize" || exit 1
[[ ! -e "$publisher/oversize" ]] || exit 1
run 0 "${cli[@]}" --import-prepared "$publisher/signed.zip" "${import_args[@]}" --inputs-dir "$publisher/received" --dry-run || exit 1
[[ ! -e "$publisher/received" ]] || exit 1
run 0 "${cli[@]}" --import-prepared "$publisher/signed.zip" "${import_args[@]}" --inputs-dir "$publisher/received" || exit 1
jq -er '.details | select(.status=="imported") | .finalize_args[]' "$work/result.json" > "$work/finalize.args" || exit 1
mapfile -t received_args < "$work/finalize.args"
run 0 "${cli[@]}" "${received_args[@]}" --dry-run || exit 1
first_inode=$(ls -id "$publisher/received" | awk '{print $1}')
run 0 "${cli[@]}" --import-prepared "$publisher/signed.zip" "${import_args[@]}" --inputs-dir "$publisher/received" || exit 1
[[ "$(ls -id "$publisher/received" | awk '{print $1}')" == "$first_inode" ]] || exit 1
chmod 777 "$publisher/received/proofs" || exit 1
run 2 "${cli[@]}" --import-prepared "$publisher/signed.zip" "${import_args[@]}" --inputs-dir "$publisher/received" || exit 1
chmod 700 "$publisher/received/proofs" || exit 1
printf changed > "$publisher/received/artifacts/demo" || exit 1
run 2 "${cli[@]}" --import-prepared "$publisher/signed.zip" "${import_args[@]}" --inputs-dir "$publisher/received" || exit 1
[[ "$(cat "$publisher/received/artifacts/demo")" == changed ]] || exit 1
cp "$publisher/signed.zip" "$publisher/extra.zip" || exit 1
python3 - "$publisher/extra.zip" <<'PY' || exit 1
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "a") as archive:
    archive.writestr("proofs/private-note", "unreviewed data")
PY
run 2 "${cli[@]}" --import-prepared "$publisher/extra.zip" --archive-sha256 "$(digest "$publisher/extra.zip")" \
    --receipt-sha256 "$pin" --public-key "$work/key.pub" --inputs-dir "$publisher/unreviewed" || exit 1
[[ ! -e "$publisher/unreviewed" ]] || exit 1
publish=("${cli[@]}" --prepared-receipt "$publisher/receipt.json" --artifacts "$publisher/artifacts"
    --integrity-dir "$publisher/proofs" --public-key "$work/key.pub" --build-manifest "$publisher/build.json")
run 0 "${publish[@]}" --receipt-sha256 "$pin" --dry-run || exit 1
jq -e --arg pin "$pin" '.details.prepared_receipt_sha256==$pin and .details.provenance_policy.builder=="test:signer"
    and .details.prepared_signatures and .details.payload_plan.artifacts[0].name=="demo"' "$work/result.json" >/dev/null || exit 1
mkdir -p "$DSR_CONFIG_DIR/repos.d" || exit 1
printf 'repo: owner/demo\nformulas:\n  managers: [scoop]\n' > "$DSR_CONFIG_DIR/repos.d/demo.yaml" || exit 1
run 0 "${publish[@]}" --receipt-sha256 "$pin" --update-formulas --dry-run || exit 1
jq -e '.details.formulas.status=="planned" and .details.formulas.plan.tool=="demo"
    and .details.formulas.plan.managers==["scoop"]' "$work/result.json" >/dev/null || exit 1
run 4 "${publish[@]}" --dry-run || exit 1
run 4 "${publish[@]}" --receipt-sha256 "$pin" --repo owner/other || exit 1
run 2 "${publish[@]}" --receipt-sha256 "$(printf '0%.0s' {1..64})" --create-draft || exit 1
# This replacement is a valid signature from the same trusted key on identical
# provenance bytes. It is still a different proof from the reviewed receipt.
proof="$publisher/proofs/release.intoto.jsonl"
minisign -S -s "$work/disconnected/secret" -m "$proof" -x "$work/replacement" -t 'different valid signing run' >/dev/null || exit 1
minisign -Vm "$proof" -x "$work/replacement" -p "$work/key.pub" -H >/dev/null || exit 1
cp "$work/replacement" "$proof.minisig" || exit 1
run 7 "${publish[@]}" --receipt-sha256 "$pin" --create-draft || exit 1
[[ ! -e "$work/network" ]] || { echo 'Unexpected GitHub access' >&2; exit 1; }
echo 'PASS: real Minisign preparation, relocated receipt admission, drift and conflict rejection before GitHub access.'
