#!/usr/bin/env bash
# Private worker for the build-plan admission process group.
set -euo pipefail
module=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=src/packaging.sh
source "$module/packaging.sh"
verify_only=false
if [[ "${1:-}" == --verify-export ]]; then verify_only=true; shift; fi
stage=$1
manifest_pin=$2
manifest_source=''
mode_selection=''
umask 077

# Snapshot the selected transport once. Only private, verified bytes are opened
# by either ZIP parser. The coordinator owns the timeout for this entire worker.
if ! "$verify_only"; then
archive_pin=$3
shift 3
if [[ "${1:-}" == --mode-selection ]]; then mode_selection=$2; shift 2; fi
if [[ "${1:-}" == --manifest ]]; then manifest_source=$2; shift 2; fi
python3 -I - "$stage" "$archive_pin" "$manifest_source" "$manifest_pin" "$@" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import sys

stage, pin, manifest_source, manifest_pin, kind, *source = sys.argv[1:]
limit = 8 * 1024**3


def copy_pinned(stream, size, destination, expected, maximum):
    if not 0 < size <= maximum:
        raise ValueError(destination + " exceeds the transfer size limit or is empty")
    digest = hashlib.sha256()
    remaining = size
    with (Path(stage) / destination).open("xb") as dest:
        while remaining:
            chunk = stream.read(min(remaining, 1024 * 1024))
            if not chunk:
                raise ValueError("incomplete archive transfer")
            dest.write(chunk)
            digest.update(chunk)
            remaining -= len(chunk)
        if stream.read(1) or digest.hexdigest() != expected:
            raise ValueError(destination + " size or SHA-256 differs from the plan")


def copy_local(filename, destination, expected, maximum):
    fd = os.open(filename, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode):
            raise ValueError("expected a regular file for " + destination)
        copy_pinned(stream, info.st_size, destination, expected, maximum)


def gh_read(endpoint, consume):
    env = dict(os.environ, GH_PROMPT_DISABLED="1")
    env.pop("GH_DEBUG", None)
    with subprocess.Popen(["gh", "api", "--hostname", "github.com", "--method", "GET", endpoint],
                          stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, env=env) as proc:
        try:
            result = consume(proc.stdout)
        finally:
            proc.stdout.close()
            if sys.exc_info()[0] is not None:
                proc.kill()
        if proc.wait() != 0:
            raise ValueError("GitHub artifact API request failed")
        return result


def metadata(stream):
    raw = stream.read(1024 * 1024 + 1)
    if len(raw) > 1024 * 1024:
        raise ValueError("GitHub artifact metadata exceeds 1 MiB")
    return json.loads(raw)


def github(repo, source_sha, run_id, artifact_id):
    # Only access API routes constructed from the validated plan. No name-based
    # lookup and no URL from the metadata can redirect credentialed gh commands.
    endpoint = "repos/" + repo + "/actions/artifacts/" + artifact_id
    artifact = gh_read(endpoint, metadata)
    run = artifact["workflow_run"]
    if (type(artifact["id"]) is not int or artifact["id"] != int(artifact_id)
            or type(run["id"]) is not int or run["id"] != int(run_id)
            or type(run["repository_id"]) is not int or run["repository_id"] <= 0
            or type(run["head_repository_id"]) is not int or run["head_repository_id"] != run["repository_id"]
            or run["head_sha"] != source_sha or artifact["expired"] is not False
            or artifact["digest"] != "sha256:" + pin):
        raise ValueError("GitHub artifact does not match the pinned run, repository, source and digest")
    size = artifact["size_in_bytes"]
    if type(size) is not int or not 0 < size <= limit:
        raise ValueError("invalid GitHub artifact size")
    gh_read(endpoint + "/zip", lambda stream: copy_pinned(stream, size, "transport.zip", pin, limit))


try:
    if manifest_source:
        copy_local(manifest_source, "build-manifest.json", manifest_pin, 64 * 1024**2)
    if kind == "github":
        github(*source)
    elif kind == "local":
        copy_local(source[0], "transport.zip", pin, limit)
    else:
        raise ValueError("unknown archive transport")
except (OSError, ValueError, TypeError, KeyError) as exc:
    sys.exit(str(exc))
PY
fi

# A CI upload of an exported shard may wrap that single file in a second ZIP.
# Validate each directory before opening it with ZipFile. Keep the outer
# transport unchanged for checkpoint recovery, and unwrap at most one layer.
shard="$stage/transport.zip"
single_member=$(packaging_list_members "$shard" zip | awk 'NR == 1 { member = $0 } END { if (NR == 1) print member }')
if [[ -z "$manifest_source" && "$verify_only" == false && "$single_member" == *.zip && "$single_member" != */* ]]; then
    inner=$(mktemp "$stage/.exported-shard.XXXXXXXX")
    trap 'rm -f -- "$inner"' EXIT
    python3 -I - "$shard" "$single_member" > "$inner" <<'PY'
import shutil
import sys
import zipfile

try:
    with zipfile.ZipFile(sys.argv[1]) as outer:
        entry = outer.getinfo(sys.argv[2])
        if not 0 < entry.file_size <= 8 * 1024**3:
            raise ValueError("wrapped shard exceeds the transport size limit")
        with outer.open(entry) as source:
            shutil.copyfileobj(source, sys.stdout.buffer, 1024 * 1024)
except (OSError, ValueError, RuntimeError, zipfile.BadZipFile) as exc:
    sys.exit(str(exc))
PY
    packaging_list_members "$inner" zip >/dev/null
    shard="$inner"
fi
python3 -I - "$stage" "$manifest_pin" "$verify_only" "$shard" "$manifest_source" "$mode_selection" <<'PY'
import contextlib
import hashlib
import json
from pathlib import Path
import sys
import zipfile

stage = Path(sys.argv[1])
verify_only = sys.argv[3] == "true"
detached = bool(sys.argv[5])


def unique(items):
    result = {}
    for key, value in items:
        if key in result:
            raise ValueError("duplicate manifest key")
        result[key] = value
    return result


def unpack(archive):
    if detached:
        raw = (stage / "build-manifest.json").read_bytes()
    else:
        manifest = archive.getinfo("build-manifest.json")
        if manifest.file_size > 64 * 1024**2:
            raise ValueError("manifest exceeds 64 MiB")
        raw = archive.read(manifest)
    if hashlib.sha256(raw).hexdigest() != sys.argv[2]:
        raise ValueError("archived manifest differs from the plan pin")
    entries = json.loads(raw, object_pairs_hook=unique)["artifacts"]
    if not isinstance(entries, list) or not entries:
        raise ValueError("missing artifact inventory")
    inventory = {}
    folded = set()
    for entry in entries:
        name = entry["name"]
        size = entry["size_bytes"]
        if (not isinstance(name, str) or not name or "/" in name or name.casefold() in folded
                or type(size) is not int or size < 0):
            raise ValueError("invalid or ambiguous shard artifact")
        folded.add(name.casefold())
        inventory[name] = (size, entry["sha256"])
    executable = None
    if sys.argv[6]:
        with open(sys.argv[6], encoding="utf-8") as selection:
            declared = json.load(selection, object_pairs_hook=unique)["job"]["executable_assets"]
        if not isinstance(declared, list) or any(n not in inventory for n in declared) or len(set(declared)) != len(declared):
            raise ValueError("executable assets must be distinct exact manifest members")
        executable = set(declared)
    members = set(archive.namelist())
    if detached:
        prefix = ""
    else:
        members.remove("build-manifest.json")
        prefix = "artifacts/"
        if not verify_only and members == set(inventory):
            prefix = ""
        else:
            members.discard("artifacts/")
    if members != {prefix + name for name in inventory}:
        raise ValueError("ZIP contents differ from the manifest inventory")
    if not verify_only:
        if not detached:
            (stage / "build-manifest.json").write_bytes(raw)
        (stage / "artifacts").mkdir(mode=0o700)
    for name, (size, pin) in inventory.items():
        info = archive.getinfo(prefix + name)
        if info.is_dir() or info.file_size != size:
            raise ValueError("ZIP member size differs from manifest")
        target = stage / "artifacts" / name
        digest = hashlib.sha256()
        output = contextlib.nullcontext() if verify_only else target.open("xb")
        with output as dest, archive.open(info) as payload:
            for chunk in iter(lambda: payload.read(1024 * 1024), b""):
                digest.update(chunk)
                if dest is not None:
                    dest.write(chunk)
        if digest.hexdigest() != pin:
            raise ValueError("archived payload differs from manifest: " + name)
        if not verify_only:
            archived_exec = info.create_system == 3 and (info.external_attr >> 16) & 0o111
            target.chmod(0o700 if (name in executable if executable is not None else archived_exec) else 0o600)


try:
    with zipfile.ZipFile(sys.argv[4]) as archive:
        unpack(archive)
except (OSError, ValueError, TypeError, KeyError, RuntimeError, zipfile.BadZipFile) as exc:
    sys.exit(str(exc))
PY
