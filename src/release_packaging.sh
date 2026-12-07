#!/usr/bin/env bash
# Turn a pinned producer manifest into installer-ready release payloads.
# Archive safety, extraction and payload parity use the existing packaging API;
# both input and output manifests pass the shared successful-release admission.
_RELEASE_PACKAGING_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=src/platforms.sh
source "$_RELEASE_PACKAGING_DIR/platforms.sh" || { return 3 2>/dev/null || exit 3; }

_rpackage_execute() {
    command -v python3 >/dev/null || return 3
    exec python3 - "$_RELEASE_PACKAGING_DIR" "$(dsr_platform_pattern)" "$@" <<'PY'
import argparse
import copy
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile

PLATFORM_PATTERN = sys.argv.pop(2)

class Failure(Exception):
    def __init__(self, message, code=7):
        super().__init__(message)
        self.code = code

def need(value, message, code=7):
    if not value:
        raise Failure(message, code)

def canonical(value):
    return (json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=True) + "\n").encode()

def pairs(items):
    result = {}
    for key, value in items:
        need(key not in result, "duplicate JSON key: " + key, 4)
        result[key] = value
    return result

def match(value, pattern):
    return isinstance(value, str) and re.fullmatch(pattern, value) is not None

def name(value):
    return match(value, r"[A-Za-z0-9][A-Za-z0-9._+-]{0,127}") and ".." not in value

def relative_path(value):
    return isinstance(value, str) and len(value) <= 1024 and len(value.split("/")) <= 16 and all(name(p) for p in value.split("/"))

def member_namespace(paths):
    # Implicit parent directories own names too. Compare each prefix rather
    # than just complete filenames so Lib/a and lib/b cannot split a layout
    # differently on case-sensitive and case-insensitive consumers.
    namespace = {}
    for selected_path in paths:
        need(relative_path(selected_path), "invalid archive member path", 4)
        parts = selected_path.split("/")
        for index in range(1, len(parts) + 1):
            prefix = "/".join(parts[:index])
            directory = index < len(parts)
            previous = namespace.get(prefix.lower())
            if previous is not None:
                need(previous[0] == prefix and previous[1] and directory,
                     "colliding archive member or directory: " + prefix, 4)
            namespace[prefix.lower()] = (prefix, directory)

def path(value):
    need(isinstance(value, str) and value.startswith("/") and value != "/" and
         not any(ord(c) < 32 or ord(c) == 127 or c == "\\" for c in value) and
         all(p not in ("", ".", "..") for p in value[1:].split("/")), "invalid absolute path", 4)
    p = Path(value)
    for ancestor in [*reversed(p.parents), p]:
        need(not ancestor.is_symlink(), "symlink in selected path: " + str(ancestor))
        if ancestor != p and ancestor.exists():
            need(ancestor.is_dir(), "non-directory path component")
    return p

def regular(p):
    path(str(p))
    need(p.is_file(), "missing regular file: " + str(p))
    return p

def digest(p):
    regular(p)
    h = hashlib.sha256()
    with p.open("rb") as f:
        before = os.fstat(f.fileno())
        for block in iter(lambda: f.read(1048576), b""):
            h.update(block)
        after = os.fstat(f.fileno())
    need((before.st_ino, before.st_size, before.st_mtime_ns, before.st_ctime_ns) ==
         (after.st_ino, after.st_size, after.st_mtime_ns, after.st_ctime_ns), "file changed while hashing")
    return h.hexdigest()

def load(p):
    with regular(p).open(encoding="utf-8") as f:
        return json.load(f, object_pairs_hook=pairs,
                         parse_constant=lambda s: (_ for _ in ()).throw(Failure("non-finite JSON number", 4)))

def write(p, value):
    with p.open("xb") as f:
        f.write(canonical(value))

ARCHIVES = {"tar.gz", "tar.xz", "zip"}
RAW = {"binary", "none"}

def file_format(filename):
    for suffix, fmt in ((".tar.gz", "tar.gz"), (".tgz", "tar.gz"), (".tar.xz", "tar.xz"), (".zip", "zip")):
        if filename.endswith(suffix):
            return fmt
    return "none"

def recipe(value):
    need(isinstance(value, dict) and set(value) == {"schema_version", "artifacts"} and
         type(value["schema_version"]) is int and value["schema_version"] == 1 and
         isinstance(value["artifacts"], list) and 1 <= len(value["artifacts"]) <= 256, "invalid packaging recipe", 4)
    outputs, sources, source_triples = [], set(), {}
    for item in value["artifacts"]:
        need(isinstance(item, dict), "invalid packaging artifact", 4)
        base = {"name", "target", "archive_format"}
        need(base <= set(item) <= base | {"source", "members", "source_file", "aliases", "source_files", "target_triple"} and
             len({"source", "members", "source_file"} & set(item)) == 1,
             "select exactly one of source, members or source_file", 4)
        need(name(item["name"]) and
             (item["target"] == "additional" or match(item["target"], PLATFORM_PATTERN)) and
             isinstance(item["archive_format"], str) and item["archive_format"] in ARCHIVES | RAW,
             "invalid packaging name, target or format", 4)
        if item["target"] == "additional":
            need("target_triple" not in item, "shared packaging assets cannot select a compiler target", 4)
        elif "target_triple" in item:
            need(name(item["target_triple"]), "invalid packaging compiler target", 4)
        item.setdefault("aliases", [])
        need(isinstance(item["aliases"], list) and all(name(n) for n in item["aliases"]), "invalid aliases", 4)
        for n in [item["name"], *item["aliases"]]:
            need(file_format(n) == (item["archive_format"] if item["archive_format"] in ARCHIVES else "none"),
                 "output suffix disagrees with format: " + n, 4)
            output = {"name": n, "target": item["target"], "archive_format": item["archive_format"]}
            if "target_triple" in item:
                output["target_triple"] = item["target_triple"]
            outputs.append(output)
        item["aliases"].sort()
        if "source_file" in item:
            need(item["target"] == "additional" and item["archive_format"] == "none" and
                 relative_path(item["source_file"]),
                 "standalone source_file requires a shared raw output and a tracked relative path", 4)
        elif "source" in item:
            need(name(item["source"]), "invalid source name", 4)
            sources.add((item["source"], item["target"]))
        else:
            need(item["archive_format"] in ARCHIVES and isinstance(item["members"], list) and
                 1 <= len(item["members"]) <= 256, "members require an archive format", 4)
            for member in item["members"]:
                need(isinstance(member, dict) and set(member) == {"source", "path"} and
                     name(member["source"]) and relative_path(member["path"]), "invalid archive member mapping", 4)
                sources.add((member["source"], item["target"]))
            item["members"].sort(key=lambda m: m["path"])
        # One producer name cannot satisfy contradictory compiler selections.
        # A repeated source with an untyped legacy output does not erase a
        # typed output's input requirement from the finalizer preview.
        if "target_triple" in item:
            for selected_source in ([item["source"]] if "source" in item else
                                    [m["source"] for m in item["members"]]):
                key = (selected_source, item["target"])
                need(key not in source_triples or source_triples[key] == item["target_triple"],
                     "conflicting compiler targets for one packaging source", 4)
                source_triples[key] = item["target_triple"]
        if "source_files" in item:
            need(item["archive_format"] in ARCHIVES and isinstance(item["source_files"], list) and
                 1 <= len(item["source_files"]) <= 256, "source_files requires a nonempty archive companion list", 4)
            for member in item["source_files"]:
                need(isinstance(member, dict) and set(member) == {"source", "path"} and
                     relative_path(member["source"]) and relative_path(member["path"]), "invalid source companion mapping", 4)
            # Producer members are never replaced by a source file, even if
            # their contents happen to match. Prebuilt includes are checked
            # against the extracted payload when its actual inventory is known.
            item["source_files"].sort(key=lambda m: m["path"])
        member_namespace([m["path"] for m in item.get("members", []) + item.get("source_files", [])])
    need(len(outputs) <= 256 and len({a["name"].lower() for a in outputs}) == len(outputs),
         "colliding or excessive output/alias names", 4)
    need(sources, "recipe must consume producer assets", 4)
    value["artifacts"].sort(key=lambda a: a["name"])
    inputs = [dict(name=n, target=t, **({"target_triple": source_triples[(n, t)]}
              if (n, t) in source_triples else {})) for n, t in sorted(sources)]
    return value, sorted(outputs, key=lambda a: a["name"]), inputs

module = Path(sys.argv[1])
child = None
lock = None

def interrupt(signum, frame):
    raise Failure("packaging interrupted", 5)

for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
    signal.signal(sig, interrupt)

def helper(module_name, function, *arguments):
    global child
    env = os.environ.copy()
    for key in list(env):
        if key.startswith("BASH_FUNC_") or key in ("BASH_ENV", "ENV", "TAR_OPTIONS", "GZIP", "XZ_OPT", "XZ_DEFAULTS", "ZIPOPT", "UNZIP", "UNZIPOPT"):
            env.pop(key)
    env.update(LC_ALL="C", TZ="UTC", COPYFILE_DISABLE="1")
    # Inherit advisory locks through the bounded helper. Arguments are never
    # interpolated into the fixed shell program or interpreted as shell text.
    command = ['bash', '-c', 'source "$1/$2.sh" || exit 3; shift 2; "$@"', '_', str(module), module_name, function]
    child = subprocess.Popen(command + [str(a) for a in arguments], env=env, stdin=subprocess.DEVNULL,
                             stdout=subprocess.PIPE, start_new_session=True, close_fds=False)
    try:
        output, _ = child.communicate(timeout=900)
        need(child.returncode == 0, "packaging/admission helper failed: " + function,
             child.returncode if 0 < child.returncode < 256 else 5)
        return output.decode("utf-8").rstrip("\n")
    except subprocess.TimeoutExpired:
        raise Failure("packaging helper timed out", 5)
    finally:
        try:
            os.killpg(child.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        child.wait()
        child = None

def admit(manifest, artifacts, work):
    proof = work / "proof.json"
    proof.write_text(helper("slsa", "_slsa_manifest_statement", manifest, args.repo, "dsr:release-packaging") + "\n")
    helper("slsa", "_slsa_release_assets", proof, artifacts)
    value = load(manifest)
    need(value["source"]["git_sha"] == args.sha and "v" + value["version"].lstrip("v") == args.tag,
         "producer identity differs from selected release", 4)
    return value

def source_contract(value):
    records = {a["name"]: a for a in value["artifacts"]}
    need(len(records) <= 256 and len({n.lower() for n in records}) == len(records), "invalid source asset namespace", 4)
    need({(a["name"], a["target"]) for a in inputs} == {(a["name"], a["target"]) for a in records.values()},
         "recipe must consume every producer asset and no unlisted asset", 4)
    variant_platforms = {}
    for record in records.values():
        variant_platforms.setdefault(record["target"], set()).add(record.get("target_triple"))
    for item in selected["artifacts"]:
        # A recipe is a selection, never evidence of compilation. Check its
        # declared compiler against every original input before copying or
        # compressing anything. Do not erase a multi-variant source matrix.
        required = item["target"] != "additional" and (
            "required_variants" in value or len(variant_platforms[item["target"]]) > 1)
        need(not required or "target_triple" in item,
             "variant packaging requires an explicit target_triple for every output", 4)
        if "target_triple" in item:
            names = [item["source"]] if "source" in item else [m["source"] for m in item["members"]]
            need(all(records[n].get("target_triple") == item["target_triple"] for n in names),
                 "packaging compiler target differs from a producer input", 4)
        if "source_file" in item:
            continue
        if "members" in item:
            need(all(records[m["source"]]["archive_format"] in RAW and file_format(m["source"]) == "none"
                     for m in item["members"]), "archives cannot be nested as raw members", 4)
        else:
            original = records[item["source"]]["archive_format"]
            need((original in RAW and item["archive_format"] in RAW) or
                 (original in ARCHIVES and item["archive_format"] in ARCHIVES), "use members to package raw files", 4)
    return records

def bits(p):
    return stat.S_IMODE(regular(p).stat().st_mode) & 0o111

def copy_payload(source, dest):
    regular(source)
    executable = bits(source)
    with source.open("rb") as incoming, dest.open("xb") as outgoing:
        shutil.copyfileobj(incoming, outgoing, 1048576)
    dest.chmod(0o644 | executable)
    need(digest(dest) == digest(source) and bits(source) == executable, "source changed during snapshot")

def git_read(repository, *arguments):
    global child
    # Local object reads only: no replacement objects, lazy network fetches,
    # ambient alternate repositories, credential helpers or attribute filters.
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env.update(GIT_NO_REPLACE_OBJECTS="1", GIT_OPTIONAL_LOCKS="0", GIT_NO_LAZY_FETCH="1",
               GIT_ALLOW_PROTOCOL="", GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull,
               GIT_TERMINAL_PROMPT="0", LC_ALL="C")
    command = ["git", "-c", "core.fsmonitor=false", "-c", "protocol.allow=never", "-C", str(repository), *arguments]
    child = subprocess.Popen(command, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, start_new_session=True, close_fds=False)
    try:
        output, _ = child.communicate(timeout=60)
        need(child.returncode == 0, "cannot read pinned companion Git source", 4)
        return output
    except subprocess.TimeoutExpired:
        raise Failure("companion Git read timed out", 5)
    finally:
        try:
            os.killpg(child.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        child.wait()
        child = None

def companion_proof(base, create=False):
    if not source_files:
        return None
    objects = base / "source/companions"
    repository = None
    if create:
        need(args.source_repo is not None, "source_files requires --source-repo for initial packaging", 4)
        need(shutil.which("git"), "source companions require Git", 3)
        repository = path(args.source_repo)
        need(git_read(repository, "rev-parse", "--show-toplevel").decode().rstrip("\n") == str(repository),
             "source-repo must be the Git worktree root", 4)
        origin = git_read(repository, "config", "--get", "remote.origin.url").decode().rstrip("\n")
        need(origin in {prefix + args.repo + suffix for prefix in
             ("https://github.com/", "git@github.com:", "ssh://git@github.com/") for suffix in ("", ".git")},
             "companion source origin differs from selected repository", 4)
        need(git_read(repository, "rev-parse", "--verify", "refs/tags/" + args.tag + "^{commit}").decode().strip() == args.sha,
             "companion source tag differs from selected commit", 4)
        objects.mkdir()
    path(str(objects))
    need(objects.is_dir(), "missing retained companion Git proof")
    cached, total = {}, 0

    def read_object(kind, oid, object_repo=None):
        nonlocal total
        key = kind + "-" + oid
        if key in cached:
            return cached[key]
        need(match(oid, r"[0-9a-f]{40}") and len(cached) < 2048, "invalid or excessive companion proof")
        file = objects / key
        if create:
            size = git_read(object_repo or repository, "cat-file", "-s", oid).strip()
            need(re.fullmatch(rb"[0-9]{1,10}", size) is not None and int(size) <= 64 * 1024 * 1024,
                 "companion Git object exceeds 64 MiB", 4)
            need(total + int(size) <= 256 * 1024 * 1024, "companion Git proof exceeds 256 MiB", 4)
            data = git_read(object_repo or repository, "cat-file", kind, oid)
            need(len(data) == int(size), "companion Git object size changed")
        else:
            size = regular(file).stat().st_size
            need(size <= 64 * 1024 * 1024 and total + size <= 256 * 1024 * 1024, "oversized retained companion proof")
            data = file.read_bytes()
            need(len(data) == size, "retained companion object changed while reading")
        total += len(data)
        header = (kind + " " + str(len(data))).encode() + b"\0"
        need(hashlib.sha1(header + data).hexdigest() == oid, "companion Git object does not match its identity")
        if create:
            with file.open("xb") as f:
                f.write(data)
        cached[key] = data
        return data

    # Keep the complete commit/tree/gitlink chain, not just producer-written
    # filename and hash claims. A gitlink selects the child's exact commit;
    # neither its mutable HEAD nor working-tree bytes supply release data.
    # Retry proves the same chain from retained objects without Git/checkouts.
    def commit_tree(oid, object_repo=None):
        commit = read_object("commit", oid, object_repo)
        first = commit.split(b"\n", 1)[0]
        need(re.fullmatch(rb"tree [0-9a-f]{40}", first) is not None, "invalid companion source commit")
        return first[5:].decode()

    root_tree = commit_tree(args.sha)
    trees = {}
    def tree(oid, object_repo=None):
        if oid not in trees:
            data = read_object("tree", oid, object_repo)
            entries, pos = {}, 0
            while pos < len(data):
                space, end = data.find(b" ", pos), data.find(b"\0", pos)
                need(pos < space < end and end + 21 <= len(data), "invalid companion source tree")
                mode, filename = data[pos:space], data[space + 1:end]
                need(re.fullmatch(rb"[0-7]{5,6}", mode) is not None and filename and b"/" not in filename and
                     filename not in (b".", b"..") and filename not in entries, "invalid or duplicate Git tree entry")
                entries[filename] = (mode.decode(), data[end + 1:end + 21].hex())
                pos = end + 21
            trees[oid] = entries
        return trees[oid]
    files, gitlinks = [], {}
    for selected_path in source_files:
        oid, selected_repo = root_tree, repository
        commits = {args.sha}
        parts = selected_path.split("/")
        for index, part in enumerate(parts):
            entry = tree(oid, selected_repo).get(part.encode())
            need(entry is not None, "companion absent from pinned source: " + selected_path, 4)
            mode, oid = entry
            if mode == "160000" and index < len(parts) - 1:
                link_path = "/".join(parts[:index + 1])
                need(oid not in commits, "cyclic companion submodule commits", 4)
                commits.add(oid)
                need(link_path not in gitlinks or gitlinks[link_path] == oid,
                     "conflicting companion submodule commit", 4)
                gitlinks[link_path] = oid
                if create:
                    selected_repo = path(str(repository / link_path))
                    need(selected_repo.is_dir() and
                         git_read(selected_repo, "rev-parse", "--show-toplevel").decode().rstrip("\n") == str(selected_repo),
                         "companion submodule must be an initialized local Git worktree: " + link_path, 4)
                oid = commit_tree(oid, selected_repo)
                continue
            need(mode in (("100644", "100755") if index == len(parts) - 1 else ("40000",)),
                 "companion path is not a regular Git file: " + selected_path, 4)
        data = read_object("blob", oid, selected_repo)
        need(data or selected_path not in standalone_files, "standalone release asset is empty: " + selected_path, 4)
        files.append(dict(source=selected_path, git_blob_sha=oid, git_mode=mode,
                          sha256=hashlib.sha256(data).hexdigest(), size_bytes=len(data)))
    need({p.name for p in objects.iterdir()} == set(cached), "retained companion object namespace changed")
    proof = dict(kind="git-commit-source-files", schema_version=1, git_sha=args.sha, files=files,
                 objects=[dict(name=k, sha256=hashlib.sha256(v).hexdigest(), size_bytes=len(v)) for k, v in sorted(cached.items())])
    if gitlinks:
        proof["gitlinks"] = [dict(path=p, git_sha=s) for p, s in sorted(gitlinks.items())]
    return proof

def member_destination(payload, selected_path, directories):
    # Only the private, already admitted payload is traversed. Cache each
    # directory inventory once, keeping a large prebuilt archive from being
    # rescanned for every requested companion. Actual path types are checked
    # again before descending; existing files are never overwritten.
    current = payload
    parts = selected_path.split("/")
    for index, part in enumerate(parts):
        if current not in directories:
            entries = {}
            for entry in current.iterdir():
                entries.setdefault(entry.name.lower(), []).append(entry)
            directories[current] = entries
        entries = directories[current]
        matches = entries.get(part.lower(), [])
        need(not matches or (len(matches) == 1 and matches[0].name == part),
             "archive path aliases an existing name: " + selected_path, 4)
        destination = current / part
        if index == len(parts) - 1:
            if not matches:
                entries[part.lower()] = [destination]
            return destination, bool(matches)
        if matches:
            need(not destination.is_symlink() and destination.is_dir(),
                 "archive parent is not a plain directory: " + selected_path, 4)
        else:
            destination.mkdir(mode=0o700)
            entries[part.lower()] = [destination]
            directories[destination] = {}
        current = destination

def materialize_source_file(base, record, dest, create):
    expected_bits = 0o111 if record["git_mode"] == "100755" else 0
    if create:
        copy_payload(base / "source/companions" / ("blob-" + record["git_blob_sha"]), dest)
        dest.chmod(0o644 | expected_bits)
    need(digest(dest) == record["sha256"] and bits(dest) == expected_bits,
         "packaged file differs from pinned Git bytes or mode: " + str(dest), 4)

def add_companions(base, item, payload, evidence, directories):
    added = []
    for member in item.get("source_files", []):
        record = evidence[member["source"]]
        dest, exists = member_destination(payload, member["path"], directories)
        need(not exists or (dest.is_file() and not dest.is_symlink()),
             "companion conflicts with producer archive: " + member["path"], 4)
        materialize_source_file(base, record, dest, not exists)
        if not exists:
            added.append(member["path"])
    return added

def materialize(base, records, work, build):
    proof = companion_proof(base)
    evidence = {f["source"]: f for f in (proof or {}).get("files", [])}
    for index, item in enumerate(selected["artifacts"]):
        dest = base / "artifacts" / item["name"]
        fmt = item["archive_format"]
        payload = work / ("payload-%d" % index)
        payload.mkdir()
        directories = {}
        if "source_file" in item:
            materialize_source_file(base, evidence[item["source_file"]], dest, build)
        elif "members" in item:
            members = []
            for member in item["members"]:
                source = base / "source/artifacts" / member["source"]
                with source.open("rb") as f:
                    magic = f.read(512)
                need(not (magic.startswith((b"\x1f\x8b", b"\xfd7zXZ\x00", b"PK\x03\x04", b"PK\x05\x06", b"PK\x07\x08")) or
                          magic[257:262] == b"ustar"), "archive bytes cannot masquerade as a raw member", 4)
                member_file, exists = member_destination(payload, member["path"], directories)
                need(not exists, "archive member destination already exists", 4)
                copy_payload(source, member_file)
                members.append(member["path"])
            members = sorted(members + add_companions(base, item, payload, evidence, directories))
            if build:
                helper("packaging", "packaging_build_archive", fmt, dest, payload, *members)
            helper("packaging", "_pkg_archive_matches_payload", dest, fmt, payload, "\n".join(members), "normalized")
        else:
            source = base / "source/artifacts" / item["source"]
            original = records[item["source"]]["archive_format"]
            added = []
            if original in ARCHIVES:
                helper("packaging", "packaging_extract_payload", source, original, payload)
                members = helper("packaging", "packaging_payload_members", source, original)
                added = add_companions(base, item, payload, evidence, directories)
                members = "\n".join(sorted(members.split("\n") + added))
                if build:
                    if added:
                        helper("packaging", "packaging_build_archive", fmt, dest, payload, *members.split("\n"))
                    else:
                        helper("packaging", "packaging_repack_archive", source, original, dest, fmt)
                # New archives publish canonical permissions. An unchanged
                # prebuilt archive retains its exact source bytes and modes.
                mode_policy = "normalized" if added or original != fmt else "exact"
                helper("packaging", "_pkg_archive_matches_payload", dest, fmt, payload, members, mode_policy)
            elif build:
                copy_payload(source, dest)
            if (original == fmt and not added) or original in RAW:
                need(digest(dest) == digest(source), "authoritative source bytes changed")
            if original in RAW:
                need(bits(dest) == bits(source), "raw executable mode changed")
        for alias in item["aliases"]:
            out = base / "artifacts" / alias
            if build:
                copy_payload(dest, out)
            need(digest(out) == digest(dest) and bits(out) == bits(dest), "alias differs from its primary")

def derived_manifest(source, base):
    result = copy.deepcopy(source)
    # Checksums and signatures for pre-packaging bytes are not proofs for the
    # new namespace. Signing/SBOM/provenance still belong to the finalizer.
    for key in ("checksums_file", "signature_file", "sbom_file"):
        result.pop(key, None)
    result["artifacts"] = [dict(a, sha256=digest(base / "artifacts" / a["name"]),
                                size_bytes=(base / "artifacts" / a["name"]).stat().st_size,
                                signed=False, signature_file="", build_purpose="release", publishable=True)
                           for a in expected_assets]
    result["required_assets"] = expected_assets
    result["packaging_evidence"] = dict(kind="manifest-bound-packaging", schema_version=1,
        source_manifest_sha256=args.manifest_sha256, recipe_sha256=recipe_hash, recipe=selected,
        source_executable_bits={a["name"]: bits(base / "source/artifacts" / a["name"]) for a in source["artifacts"]})
    if isinstance(source.get("bundle_evidence"), dict) and source["bundle_evidence"].get("asset_partitioned") is True:
        source_assets = {a["name"]: a.get("component_assets", [a["name"]]) for a in source["artifacts"]}
        result["packaging_evidence"]["component_inputs"] = source_assets
        owners = {name: c["id"] for c in source["component_builds"] for name in c["asset_names"]}
        contributions = {}
        for item in selected["artifacts"]:
            inputs = [item["source"]] if "source" in item else [m["source"] for m in item.get("members", [])]
            originals = sorted({original for name in inputs for original in source_assets[name]})
            for name in [item["name"], *item["aliases"]]:
                contributions[name] = originals
        for asset in result["artifacts"]:
            originals = contributions[asset["name"]]
            asset["component_assets"] = originals
            asset["component_ids"] = sorted({owners[name] for name in originals})
    if source_files:
        result["packaging_evidence"]["source_companions"] = companion_proof(base)
    return result

def result_for(base):
    return dict(kind="dsr-release-packaging", status="verified", exit_code=0, publishable=True,
                source_manifest_sha256=args.manifest_sha256, recipe_sha256=recipe_hash,
                manifest=str(root / "release/build-manifest.json"), manifest_sha256=digest(base / "build-manifest.json"),
                artifacts_dir=str(root / "release/artifacts"))

def verify(base, work):
    path(str(base))
    need(load(base / "recipe.json") == selected and digest(base / "source/build-manifest.json") == args.manifest_sha256,
         "packaging inputs changed", 2)
    value = admit(base / "source/build-manifest.json", base / "source/artifacts", work)
    records = source_contract(value)
    for directory, names in ((base / "artifacts", {a["name"] for a in expected_assets}),
                             (base / "source/artifacts", set(records))):
        path(str(directory))
        need({p.name for p in directory.iterdir()} == names, "packaging file namespace changed")
        for p in directory.iterdir():
            regular(p)
    with tempfile.TemporaryDirectory(prefix="verify-", dir=work) as temporary:
        materialize(base, records, Path(temporary), False)
    need(load(base / "build-manifest.json") == derived_manifest(value, base), "packaged manifest changed")
    admit(base / "build-manifest.json", base / "artifacts", work)
    need(load(base / "result.json") == result_for(base), "packaging completion receipt changed")

try:
    class Parser(argparse.ArgumentParser):
        def error(self, message):
            raise Failure(message, 4)
    parser = Parser(description="Package a pinned producer manifest; no signing or network writes.",
        epilog="Recipe artifacts may declare target_triple, inherited by every alias. "
               "Variant matrices require it on every output; all source members must match that compiler identity.",
        allow_abbrev=False)
    parser.add_argument("--recipe", required=True)
    parser.add_argument("--describe", action="store_true")
    parser.add_argument("--check-source", action="store_true",
                        help="verify companion Git closure before building; no producer or persistent output")
    for option in ("manifest", "manifest-sha256", "artifacts-dir", "output-dir", "repo", "tag", "sha", "source-repo"):
        parser.add_argument("--" + option)
    flags = [a.split("=", 1)[0] for a in sys.argv[2:] if a.startswith("--")]
    need(len(flags) == len(set(flags)), "duplicate packaging option", 4)
    args = parser.parse_args(sys.argv[2:])
    selected, expected_assets, inputs = recipe(load(path(args.recipe)))
    standalone_files = {a["source_file"] for a in selected["artifacts"] if "source_file" in a}
    source_files = sorted(standalone_files | {m["source"] for a in selected["artifacts"] for m in a.get("source_files", [])})
    need(len(source_files) <= 256, "too many distinct source companions", 4)
    recipe_hash = hashlib.sha256(canonical(selected)).hexdigest()
    if args.describe:
        need(not args.check_source and all(getattr(args, o) is None for o in ("manifest", "manifest_sha256", "artifacts_dir", "output_dir", "repo", "tag", "sha", "source_repo")),
             "describe accepts only a recipe", 4)
        print(canonical(dict(kind="dsr-release-packaging-plan", recipe=selected, recipe_sha256=recipe_hash,
                             required_assets=expected_assets, inputs=inputs, source_files=source_files)).decode(), end="")
        sys.exit(0)
    need(match(args.repo, r"[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9][A-Za-z0-9_.-]*") and ".." not in args.repo and
         match(args.tag, r"v[0-9]+\.[0-9]+\.[0-9]+(?:[+-][A-Za-z0-9.+-]+)?") and
         match(args.sha, r"[0-9a-f]{40}") and args.sha != "0" * 40,
         "invalid release identity", 4)
    if args.check_source:
        need(source_files and args.source_repo is not None and
             all(getattr(args, o) is None for o in ("manifest", "manifest_sha256", "artifacts_dir", "output_dir")),
             "check-source requires companion recipe, source-repo and release identity only", 4)
        with tempfile.TemporaryDirectory(prefix="dsr-companion-preflight-") as temporary:
            base = Path(temporary).resolve()
            (base / "source").mkdir()
            proof = companion_proof(base, create=True)
        print(canonical(dict(kind="dsr-release-packaging-source-check", status="verified", exit_code=0,
                             publishable=False, repo=args.repo, tag=args.tag, source_sha=args.sha,
                             recipe_sha256=recipe_hash, source_companions=proof)).decode(), end="")
        sys.exit(0)
    need(match(args.manifest_sha256, r"[0-9a-f]{64}"), "invalid manifest pin", 4)
    root, incoming, original = path(args.output_dir), path(args.artifacts_dir), path(args.manifest)
    if args.source_repo is not None:
        checkout = path(args.source_repo)
        need(source_files and checkout != root and checkout not in root.parents and root not in checkout.parents,
             "companion source is unused or overlaps packaging output", 4)
    need(root != incoming and incoming not in root.parents and root not in incoming.parents and root not in original.parents,
         "packaging output overlaps producer inputs", 4)
    need(root.parent.is_dir(), "output parent does not exist", 4)
    for tool in ("bash", "jq"):
        need(shutil.which(tool), "missing dependency: " + tool, 3)
    os.umask(0o077)
    root.mkdir(mode=0o700, exist_ok=True)
    lock_path = path(str(root / "lock"))
    lock = os.open(lock_path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    need(stat.S_ISREG(os.fstat(lock).st_mode), "invalid packaging lock", 2)
    os.set_inheritable(lock, True)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        raise Failure("packaging is already active", 2)
    identity = dict(recipe_sha256=recipe_hash, source_manifest_sha256=args.manifest_sha256,
                    repo=args.repo, tag=args.tag, source_sha=args.sha)
    if (root / "identity.json").exists() or (root / "identity.json").is_symlink():
        need(load(root / "identity.json") == identity, "conflicting packaging selection", 2)
    else:
        need({p.name for p in root.iterdir()} == {"lock"}, "refusing unrelated packaging output", 2)
        write(root / "identity.json", identity)
    with tempfile.TemporaryDirectory(prefix=".package-", dir=root) as temporary:
        work = Path(temporary)
        final = root / "release"
        if final.exists() or final.is_symlink():
            verify(final, work)
        else:
            need(digest(original) == args.manifest_sha256, "producer manifest pin mismatch")
            source = admit(original, incoming, work)
            records = source_contract(source)
            staged = work / "release"
            (staged / "source/artifacts").mkdir(parents=True)
            (staged / "artifacts").mkdir()
            copy_payload(original, staged / "source/build-manifest.json")
            for n in records:
                copy_payload(incoming / n, staged / "source/artifacts" / n)
            need(digest(original) == args.manifest_sha256 and digest(staged / "source/build-manifest.json") == args.manifest_sha256,
                 "producer manifest changed during snapshot")
            admit(original, incoming, work)
            companion_proof(staged, create=True)
            write(staged / "recipe.json", selected)
            with tempfile.TemporaryDirectory(prefix="build-", dir=work) as build_work:
                materialize(staged, records, Path(build_work), True)
            write(staged / "build-manifest.json", derived_manifest(source, staged))
            write(staged / "result.json", result_for(staged))
            verify(staged, work)
            need(load(root / "identity.json") == identity, "packaging selection changed", 2)
            need(not final.exists() and not final.is_symlink(), "packaging publication conflict", 2)
            staged.rename(final)
        need(load(root / "identity.json") == identity, "packaging selection changed", 2)
        print(canonical(load(final / "result.json")).decode(), end="")
except (Failure, OSError, ValueError, TypeError, KeyError) as exc:
    code = getattr(exc, "code", 7)
    print("[release-packaging] " + str(exc), file=sys.stderr)
    print(canonical(dict(kind="dsr-release-packaging", status="error", exit_code=code,
                         publishable=False, error=str(exc))).decode(), end="")
    sys.exit(code)
finally:
    if lock is not None:
        os.close(lock)
PY
}

release_package() ( _rpackage_execute "$@"; )

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    _rpackage_execute "$@"
fi
