#!/usr/bin/env bash
# Private worker for the build-plan admission process group.
set -euo pipefail
module=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=src/packaging.sh
source "$module/packaging.sh"
stage=$1
manifest_pin=$2
archive_pin=$3
shift 3
umask 077

# Snapshot the selected transport once. Only private, verified bytes are opened
# by either ZIP parser. The coordinator owns the timeout for this entire worker.
python3 -I - "$stage" "$archive_pin" "$@" <<'PY'
import hashlib
import os
from pathlib import Path
import stat
import sys

stage, pin, source = sys.argv[1:]
limit = 8 * 1024**3


def copy_pinned(stream, size):
    if not 0 < size <= limit:
        raise ValueError("compressed archive exceeds the transport size limit")
    digest = hashlib.sha256()
    remaining = size
    with (Path(stage) / "transport.zip").open("xb") as dest:
        while remaining:
            chunk = stream.read(min(remaining, 1024 * 1024))
            if not chunk:
                raise ValueError("incomplete archive transfer")
            dest.write(chunk)
            digest.update(chunk)
            remaining -= len(chunk)
        if stream.read(1) or digest.hexdigest() != pin:
            raise ValueError("compressed archive size or SHA-256 differs from the plan")


try:
    fd = os.open(source, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode):
            raise ValueError("expected a regular archive")
        copy_pinned(stream, info.st_size)
except (OSError, ValueError) as exc:
    sys.exit(str(exc))
PY

# Reuse the common ZIP central-directory, path, file-type, and expansion limits.
packaging_list_members "$stage/transport.zip" zip >/dev/null
python3 -I - "$stage" "$manifest_pin" <<'PY'
import hashlib
import json
from pathlib import Path
import shutil
import sys
import zipfile

stage = Path(sys.argv[1])


def unique(items):
    result = {}
    for key, value in items:
        if key in result:
            raise ValueError("duplicate manifest key")
        result[key] = value
    return result


def unpack(archive):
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
        inventory["artifacts/" + name] = size
    members = set(archive.namelist())
    members.discard("artifacts/")
    if members != set(inventory) | {"build-manifest.json"}:
        raise ValueError("ZIP contents differ from the manifest inventory")
    (stage / "build-manifest.json").write_bytes(raw)
    (stage / "artifacts").mkdir(mode=0o700)
    for member, size in inventory.items():
        info = archive.getinfo(member)
        if info.is_dir() or info.file_size != size:
            raise ValueError("ZIP member size differs from manifest")
        target = stage / member
        with archive.open(info) as payload, target.open("xb") as dest:
            shutil.copyfileobj(payload, dest, 1024 * 1024)
        if info.create_system == 3 and (info.external_attr >> 16) & 0o111:
            target.chmod(0o700)


try:
    with zipfile.ZipFile(stage / "transport.zip") as archive:
        unpack(archive)
except (OSError, ValueError, TypeError, KeyError, RuntimeError, zipfile.BadZipFile) as exc:
    sys.exit(str(exc))
PY
