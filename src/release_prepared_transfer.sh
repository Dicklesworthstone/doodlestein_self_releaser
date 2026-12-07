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

_rf_transfer_archive_matches() {
    python3 -I -c 'import os, stat, sys
s = os.lstat(sys.argv[1])
sys.exit(not (stat.S_ISREG(s.st_mode) and s.st_uid == os.geteuid() and s.st_mode & 0o077 == 0))' \
        "$1" || return 2
    [[ "$(_rf_hash "$1")" == "$2" ]]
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
    [[ "$archive" != "${artifacts%/}/"* && "$archive" != "${proofs%/}/"* && "$archive" != "$receipt" &&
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
        if bundle.fp.tell() + info.st_size > 8 * 1024**3:
            raise ValueError("prepared transfer exceeds 8 GiB")
        if name in ("prepared.json", "build-manifest.json") and info.st_size > 64 * 1024**2:
            raise ValueError("prepared transfer metadata exceeds 64 MiB")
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
    if os.path.getsize(work + "/transfer.zip") > 8 * 1024**3:
        raise ValueError("prepared transfer exceeds 8 GiB")
except (OSError, ValueError, RuntimeError, zipfile.BadZipFile) as exc:
    sys.exit(str(exc))
PY
    # shellcheck source=src/packaging.sh
    source "$_RELEASE_FINALIZE_ENTRY_DIR/packaging.sh" || return 3
    packaging_validate_archive "$work/transfer.zip" zip || return $?
    archive_pin=$(_rf_hash "$work/transfer.zip") || return $?
    status=exported
    if [[ -e "$archive" || -L "$archive" ]]; then
        _rf_transfer_archive_matches "$archive" "$archive_pin" || {
            _rf_log 'Existing archive must be owner-private and match the selected release'; return 2;
        }
    elif [[ "$dry" == false ]] && ! python3 -I -c 'import os, sys; os.link(sys.argv[1], sys.argv[2])' \
            "$work/transfer.zip" "$archive" 2>/dev/null && ! _rf_transfer_archive_matches "$archive" "$archive_pin"; then
        _rf_log 'Could not publish the prepared archive at the selected destination'; return 2
    fi
    [[ "$dry" == false ]] || status=planned
    jq -nc --arg status "$status" --arg archive "$archive" --arg pin "$pin" --arg archive_pin "$archive_pin" \
        --argjson dry "$dry" --slurpfile plan "$work/plan" \
        '{kind:"dsr-release-finalization-result",stage:"prepared-export",status:$status,exit_code:0,dry_run:$dry,
          archive:$archive,archive_sha256:$archive_pin,prepared_receipt_sha256:$pin,
          repo:$plan[0].repo,tag:$plan[0].tag,expected_sha:$plan[0].expected_sha}'
)

# Extract into an owner-only stage, then run the same receipt, manifest,
# Minisign and provenance admission that precedes publication on this host.
_rf_import_prepared() (
    set -uo pipefail
    umask 077
    (($# >= 2)) || return 4
    local archive="$2" archive_pin='' pin='' public='' output='' dry="${DRY_RUN:-false}"
    local option work parent cleanup path stage archive_copy status
    shift 2
    local -A seen=()
    while (($#)); do
        option=$1
        [[ -n "$option" && -z "${seen[$option]:-}" ]] || return 4
        seen[$option]=1
        case "$option" in
            --dry-run|-n) dry=true; shift; continue ;;
            --archive-sha256|--receipt-sha256|--public-key|--inputs-dir)
                [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || return 4 ;;
            *) _rf_log "Unknown prepared import option: $option"; return 4 ;;
        esac
        case "$option" in
            --archive-sha256) archive_pin=$2 ;; --receipt-sha256) pin=$2 ;;
            --public-key) public=$2 ;; --inputs-dir) output=$2 ;;
        esac
        shift 2
    done
    [[ "$dry" =~ ^(true|false)$ && "$pin" =~ ^[0-9a-f]{64}$ && "$archive_pin" =~ ^[0-9a-f]{64}$ &&
       "$output" != / && "$output" != */ ]] || return 4
    # shellcheck source=src/release_bundle.sh
    source "$_RELEASE_FINALIZE_ENTRY_DIR/release_bundle.sh" || return 3
    # shellcheck source=src/packaging.sh
    source "$_RELEASE_FINALIZE_ENTRY_DIR/packaging.sh" || return 3
    for path in "$archive" "$output" "$public"; do _rb_path "$path" || return 4; done
    parent=$(dirname "$output") || return 4
    [[ -d "$parent" && -f "$archive" && -f "$public" && "$archive" != "$output" &&
       "$archive" != "$output/"* && "$public" != "$output" && "$public" != "$output/"* ]] || return 4
    [[ "$dry" == false ]] || parent=${TMPDIR:-/tmp}
    work=$(mktemp -d "$parent/.dsr-prepared-import.XXXXXXXX") || return 1
    printf -v cleanup 'rm -rf -- %q' "$work"
    # shellcheck disable=SC2064
    trap "$cleanup" EXIT
    trap 'exit 5' HUP INT TERM
    stage="$work/release"
    mkdir -m 700 "$stage" "$stage/artifacts" "$stage/proofs" || return 1
    archive_copy="$work/transfer.zip"
    # Bound the transport itself before copying or inspecting its directory.
    # Keep the same private bytes through archive admission and extraction.
    python3 -I - "$archive" "$archive_copy" "$archive_pin" <<'PY' || return 2
import hashlib
import os
import stat
import sys

source, dest, pin = sys.argv[1:]
try:
    fd = os.open(source, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as src, open(dest, "xb") as out:
        info = os.fstat(src.fileno())
        if not stat.S_ISREG(info.st_mode) or not 0 < info.st_size <= 8 * 1024**3:
            raise ValueError("expected a regular prepared transfer of at most 8 GiB")
        remaining = info.st_size
        digest = hashlib.sha256()
        while remaining:
            data = src.read(min(remaining, 1024 * 1024))
            if not data:
                raise ValueError("truncated prepared transfer")
            out.write(data)
            digest.update(data)
            remaining -= len(data)
        if src.read(1) or digest.hexdigest() != pin:
            raise ValueError("prepared archive differs from its selected SHA-256")
except (OSError, ValueError) as exc:
    sys.exit(str(exc))
PY
    packaging_list_members "$archive_copy" zip > /dev/null || return $?
    python3 -I - "$archive_copy" "$stage" <<'PY' || return 7
import os
import re
import shutil
import sys
import zipfile

archive, stage = sys.argv[1:]
try:
    with zipfile.ZipFile(archive) as bundle:
        for member in bundle.infolist():
            name = member.filename
            if name in ("prepared.json", "build-manifest.json"):
                if member.file_size > 64 * 1024**2:
                    raise ValueError("transfer metadata exceeds 64 MiB: " + name)
            elif not re.fullmatch(r"(artifacts|proofs)/[A-Za-z0-9][A-Za-z0-9._+-]*", name) or ".." in name:
                raise ValueError("unexpected prepared transfer member: " + name)
            # All files are copied as data. Archive permissions and paths in
            # the signer's JSON never select destinations on the publisher.
            with bundle.open(member) as src, open(os.path.join(stage, name), "xb") as dest:
                shutil.copyfileobj(src, dest, 1024 * 1024)
except (OSError, ValueError, RuntimeError, zipfile.BadZipFile) as exc:
    sys.exit(str(exc))
PY
    _rf_execute --prepared-receipt "$stage/prepared.json" --receipt-sha256 "$pin" \
        --build-manifest "$stage/build-manifest.json" --artifacts "$stage/artifacts" \
        --integrity-dir "$stage/proofs" --public-key "$public" --dry-run > "$work/plan" || return $?
    _rf_read_prepared_receipt "$stage/prepared.json" "$pin" > "$work/review" || return $?
    _rf_transfer_inventory "$work/plan" "$work/review" > "$work/inventory" || return 7
    # A cooperating import that races us may already have installed the same
    # directory. Verify every retained byte before acknowledging that retry.
    status=$(python3 -I - "$stage" "$output" "$work/inventory" "$dry" <<'PY'
import fcntl
import filecmp
import json
import os
import pathlib
import stat
import sys

stage, output = map(pathlib.Path, sys.argv[1:3])
with open(sys.argv[3]) as f:
    inventory = json.load(f)
expected = {"prepared.json", "build-manifest.json"}
for group, records in inventory.items():
    expected.update(group + "/" + record["name"] for record in records)

def inspect(root):
    if root.is_symlink() or not root.is_dir() or set(os.listdir(root)) != {"artifacts", "proofs", "prepared.json", "build-manifest.json"}:
        raise ValueError("unexpected prepared directory contents")
    def private(path):
        info = path.lstat()
        if info.st_uid != os.geteuid() or info.st_mode & 0o077:
            raise ValueError("prepared input is no longer private: " + str(path))
        return info
    private(root)
    files = {"prepared.json", "build-manifest.json"}
    for group in inventory:
        base = root / group
        if base.is_symlink() or not base.is_dir():
            raise ValueError("invalid prepared directory: " + group)
        private(base)
        files.update(group + "/" + entry for entry in os.listdir(base))
    if files != expected:
        raise ValueError("prepared files differ from the signed inventory")
    for name in files:
        info = private(root / name)
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise ValueError("invalid prepared file: " + name)

try:
    inspect(stage)
    parent_fd = os.open(output.parent, os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(parent_fd, fcntl.LOCK_EX)
        if os.path.lexists(output):
            inspect(output)
            for name in expected:
                if not filecmp.cmp(stage / name, output / name, shallow=False):
                    raise ValueError("retained prepared bytes changed: " + name)
        elif sys.argv[4] == "false":
            os.rename(stage, output)
        print("planned" if sys.argv[4] == "true" else "imported")
    finally:
        os.close(parent_fd)
except (OSError, ValueError) as exc:
    sys.exit(str(exc))
PY
    ) || return 2
    jq -nc --arg status "$status" --arg dir "$output" --arg public "$public" --arg pin "$pin" \
        --arg archive_pin "$archive_pin" --argjson dry "$dry" --slurpfile plan "$work/plan" \
        '{kind:"dsr-release-finalization-result",stage:"prepared-import",status:$status,exit_code:0,dry_run:$dry,
          inputs_dir:$dir,archive_sha256:$archive_pin,prepared_receipt_sha256:$pin,
          repo:$plan[0].repo,tag:$plan[0].tag,expected_sha:$plan[0].expected_sha,
          finalize_args:["--prepared-receipt",($dir+"/prepared.json"),"--receipt-sha256",$pin,
            "--build-manifest",($dir+"/build-manifest.json"),"--artifacts",($dir+"/artifacts"),
            "--integrity-dir",($dir+"/proofs"),"--public-key",$public,"--output-dir",($dir+".metadata")]}'
)
