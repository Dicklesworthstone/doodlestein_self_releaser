#!/usr/bin/env bash
# Transfer only the payload and proof records admitted by the receipt finalizer.

_rf_transfer_inventory() {
    jq -cen --slurpfile plan "$1" --slurpfile receipt "$2" '
        $plan[0] as $p | $receipt[0] as $r |
        select($p.prepared_signatures and $p.dry_run and $p.status=="planned") |
        {artifacts:$p.payload_plan.artifacts,
         proofs:($r.integrity_documents + (if $r.provenance_documents==null then []
                else [$r.provenance_documents.statement,$r.provenance_documents.signature] end))}'
}

_rf_export_prepared() (
    set -uo pipefail
    umask 077
    (($# >= 2)) || return 4
    local archive="$2" dry="${DRY_RUN:-false}" receipt='' pin='' manifest='' artifacts='' proofs='' public=''
    local option work parent cleanup snapshot archive_pin status path
    shift 2
    local -A seen=()
    while (($#)); do
        option=$1
        [[ -n "$option" && -z "${seen[$option]:-}" ]] || return 4
        seen[$option]=1
        case "$option" in
            --dry-run|-n) dry=true; shift; continue ;;
            --prepared-receipt|--receipt-sha256|--build-manifest|--artifacts|--integrity-dir|--public-key)
                [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || return 4 ;;
            *) _rf_log "Unknown prepared export option: $option"; return 4 ;;
        esac
        case "$option" in
            --prepared-receipt) receipt=$2 ;; --receipt-sha256) pin=$2 ;; --build-manifest) manifest=$2 ;;
            --artifacts) artifacts=$2 ;; --integrity-dir) proofs=$2 ;; --public-key) public=$2 ;;
        esac
        shift 2
    done
    [[ "$dry" =~ ^(true|false)$ && "$pin" =~ ^[0-9a-f]{64}$ && "$archive" == *.zip ]] || return 4
    # shellcheck source=src/release_bundle.sh
    source "$_RELEASE_FINALIZE_ENTRY_DIR/release_bundle.sh" || return 3
    for path in "$archive" "$receipt" "$manifest" "$artifacts" "$proofs" "$public"; do
        _rb_path "$path" || return 4
    done
    [[ "$archive" != "$artifacts/"* && "$archive" != "$proofs/"* && "$archive" != "$receipt" &&
       "$archive" != "$manifest" && "$archive" != "$public" ]] || return 4
    parent=$(dirname "$archive") || return 4
    [[ -d "$parent" ]] || return 4
    [[ "$dry" == false ]] || parent=${TMPDIR:-/tmp}
    work=$(mktemp -d "$parent/.dsr-prepared-export.XXXXXXXX") || return 1
    printf -v cleanup 'rm -rf -- %q' "$work"
    # shellcheck disable=SC2064
    trap "$cleanup" EXIT
    trap 'exit 5' HUP INT TERM
    snapshot=$(_rf_snapshot_manifest "$receipt" "$pin" "$work") || return $?
    _rf_execute --prepared-receipt "$snapshot" --receipt-sha256 "$pin" --build-manifest "$manifest" \
        --artifacts "$artifacts" --integrity-dir "$proofs" --public-key "$public" --dry-run > "$work/plan" || return $?
    _rf_read_prepared_receipt "$snapshot" "$pin" > "$work/review" || return $?
    _rf_transfer_inventory "$work/plan" "$work/review" > "$work/inventory" || return 7
    # Fixed member metadata gives identical bytes on retry. Verify each copy
    # while streaming it, including files replaced after plan admission.
    python3 -I - "$work" "$snapshot" "$pin" "$manifest" "$artifacts" "$proofs" <<'PY' || return 7
import hashlib
import json
import os
import re
import stat
import sys
import zipfile

work, receipt, receipt_pin, manifest, artifacts, proofs = sys.argv[1:]
with open(work + "/plan") as f:
    plan = json.load(f)
with open(work + "/inventory") as f:
    inventory = json.load(f)

def write_member(bundle, name, source, expected, size=None):
    fd = os.open(source, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or (size is not None and info.st_size != size):
            raise ValueError("invalid input: " + name)
        header = zipfile.ZipInfo(name)
        header.create_system = 3
        header.external_attr = (stat.S_IFREG | 0o600) << 16
        header.file_size = info.st_size
        digest = hashlib.sha256()
        remaining = info.st_size
        with bundle.open(header, "w") as dest:
            while remaining:
                chunk = stream.read(min(remaining, 1024 * 1024))
                if not chunk:
                    raise ValueError("truncated input: " + name)
                remaining -= len(chunk)
                digest.update(chunk)
                dest.write(chunk)
        if stream.read(1) or digest.hexdigest() != expected:
            raise ValueError("input changed: " + name)

try:
    with zipfile.ZipFile(work + "/transfer.zip", "x") as bundle:
        write_member(bundle, "prepared.json", receipt, receipt_pin)
        write_member(bundle, "build-manifest.json", manifest, plan["payload_plan"]["manifest_sha256"])
        for group, root in (("artifacts", artifacts), ("proofs", proofs)):
            seen = set()
            for record in sorted(inventory[group], key=lambda item: item["name"]):
                name = record["name"]
                if (not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._+-]*", name) or ".." in name
                        or name.casefold() in seen):
                    raise ValueError("invalid or duplicate transfer member: " + name)
                seen.add(name.casefold())
                write_member(bundle, group + "/" + name, os.path.join(root, name), record["sha256"], record["size"])
except (OSError, ValueError, RuntimeError, zipfile.BadZipFile) as exc:
    sys.exit(str(exc))
PY
    # shellcheck source=src/packaging.sh
    source "$_RELEASE_FINALIZE_ENTRY_DIR/packaging.sh" || return 3
    packaging_validate_archive "$work/transfer.zip" zip || return $?
    archive_pin=$(_rf_hash "$work/transfer.zip") || return $?
    if [[ "$dry" == true ]]; then
        status=planned
    elif python3 -I -c 'import os, sys; os.link(sys.argv[1], sys.argv[2])' "$work/transfer.zip" "$archive" 2>/dev/null; then
        status=exported
    elif [[ -f "$archive" && ! -L "$archive" && "$(_rf_hash "$archive")" == "$archive_pin" ]]; then
        status=exported
    else
        _rf_log 'Could not publish the prepared archive at the selected destination'; return 2
    fi
    jq -nc --arg status "$status" --arg archive "$archive" --arg pin "$pin" --arg archive_pin "$archive_pin" \
        --argjson dry "$dry" --slurpfile plan "$work/plan" \
        '{kind:"dsr-release-finalization-result",stage:"prepared-export",status:$status,exit_code:0,dry_run:$dry,
          archive:$archive,archive_sha256:$archive_pin,prepared_receipt_sha256:$pin,
          repo:$plan[0].repo,tag:$plan[0].tag,expected_sha:$plan[0].expected_sha}'
)
