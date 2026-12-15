#!/usr/bin/env bash
# Committed-source admission for manifest-backed Windows x64/ARM64 builds
# and the native coordinator's authenticated recursive source archives.
# Original checkouts are never changed. Native legacy archive comparison
# observes export attributes without making them source authority.

xwin_source_snapshot() {
    [[ $# == 6 ]] || return 4
    command -v python3 >/dev/null && command -v git >/dev/null || return 3
    _xws_source snapshot "$@"
}

# Args: project commit tag repo new_source_boundary receipt sibling_plan.json
# The primary lives at boundary/project; ../<relative_path> dependencies keep
# their Cargo layout without rewriting manifests or copying working-tree bytes.
xwin_source_snapshot_set() {
    [[ $# == 7 ]] || return 4
    command -v python3 >/dev/null && command -v git >/dev/null || return 3
    _xws_source snapshot-set "$@"
}

xwin_source_verify() {
    [[ $# == 2 ]] || return 4
    command -v python3 >/dev/null || return 3
    _xws_source verify "$@"
}

# Native source custody retains the archive and a controller-hashed three-column
# Git manifest. Share the same raw commit/tree/blob reader as xwin, while keeping
# native symlinks and the existing independent Unix/Windows receiving gates.
# stdout: deterministic tar bytes (archive) or oid<TAB>mode<TAB>path (manifest).
source_archive_export() {
    [[ $# == 3 && ( "$3" == archive || "$3" == manifest ) ]] || return 4
    command -v python3 >/dev/null && command -v git >/dev/null || return 3
    _xws_source native-export "$@"
}

# Inspect the legacy Git tar without writing or emitting an archive. Only a
# fully parsed stream from a successful producer may report semantic divergence
# (10); producer, inventory and parsing failures remain errors (4, or 3 when a
# prerequisite is missing). A complete stream returns 0 and keeps its old digest.
source_archive_matches_git() {
    [[ $# == 2 ]] || return 4
    command -v python3 >/dev/null && command -v git >/dev/null || return 3
    _xws_source native-archive-check "$@"
}

# Populate only the authenticated gitlink children of an already materialized
# private root. Each child receives independent objects/configuration and the
# commit selected by its parent, regardless of the developer child's HEAD.
# An explicit fourth argument selects the GitHub repository whose committed
# .gitmodules may acquire an unavailable local graph into the private root.
source_git_materialize_submodules() (
    [[ $# == 3 || $# == 4 ]] || return 4
    command -v python3 >/dev/null && command -v git >/dev/null || return 3
    local status=0 seconds="${DSR_SYNC_TIMEOUT:-1800}" module_dir
    _xws_source materialize-submodules "$@" || status=$?
    [[ "$status" == 10 && $# == 4 && -n "$4" ]] || return "$status"
    [[ "$seconds" =~ ^[1-9][0-9]{0,5}$ ]] && (( seconds <= 604800 )) || return 4
    if ! declare -F run_with_timeout >/dev/null; then
        module_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd) || return 3
        # shellcheck source=SCRIPTDIR/guardrails.sh
        source "$module_dir/guardrails.sh" || return 3
    fi
    _source_git_acquire() {
        local token="" token_status=0
        if declare -F _gh_resolve_token >/dev/null; then
            token=$(_gh_resolve_token 2>/dev/null) || token_status=$?
            case "$token_status" in 0|3) ;; *) return "$token_status" ;; esac
            [[ -z "$token" ]] || export GH_TOKEN="$token"
        fi
        _xws_source acquire-submodules "$@"
    }
    # Credential discovery and all network work share an owned deadline.
    # A complete local graph returns above without invoking a credential helper.
    run_with_timeout "$seconds" _source_git_acquire "$3" "$2" "$4"
)

# Verify committed bytes and storage for a complete private repository graph.
# Return root/child paths and pins for Git-context and Cargo-path consumers.
source_git_materialized_repositories_json() {
    [[ $# == 2 ]] || return 4
    command -v python3 >/dev/null && command -v git >/dev/null || return 3
    _xws_source materialized-repositories "$@"
}

_xws_source() {
    python3 - "$@" <<'PY'
from contextlib import contextmanager
import base64
import hashlib
import io
import json
import os
from pathlib import Path
import re
import select
import signal
import stat
import subprocess
import sys
import tarfile
import tempfile
import time

class Rejected(Exception):
    pass

class SourceAcquisitionFailure(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status

class SourceAcquisitionRequired(Exception):
    pass

def require(condition, message):
    if not condition:
        raise Rejected(message)

def canonical(value):
    return (json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=True) + "\n").encode()

def safe_name(name):
    require(isinstance(name, str) and name and not any(ord(c) < 32 or ord(c) == 127 for c in name), "unsafe source path")
    require(not any(c in name for c in "\\:") and all(p not in ("", ".", "..") and p.lower() != ".git" and not p.startswith("-") for p in name.split("/")), "unsafe source path: " + name)

def inventory(root, git_blobs=None):
    require(root.is_dir() and not root.is_symlink(), "missing or linked source snapshot")
    files = []
    node_count = 0
    for directory, dirs, names in os.walk(root, followlinks=False):
        node_count += len(dirs) + len(names)
        # Source sets add at most 33 layout roots to the shared Git-entry
        # budget. Refuse oversized physical inventories before reading bytes.
        require(node_count <= MAX_ENTRIES + 33, "source snapshot exceeds its aggregate entry limit")
        for name in dirs:
            path = Path(directory) / name
            safe_name(path.relative_to(root).as_posix())
            require(stat.S_ISDIR(path.lstat().st_mode), "linked or special source directory")
        for name in names:
            path = Path(directory) / name
            relative = path.relative_to(root).as_posix()
            safe_name(relative)
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
            with os.fdopen(fd, "rb") as stream:
                before = os.fstat(stream.fileno())
                require(stat.S_ISREG(before.st_mode), "special source file: " + relative)
                digest = hashlib.sha256()
                blob = hashlib.sha1(("blob " + str(before.st_size) + "\0").encode()) if git_blobs is not None else None
                for block in iter(lambda: stream.read(1024 * 1024), b""):
                    digest.update(block)
                    if blob is not None:
                        blob.update(block)
                after = os.fstat(stream.fileno())
                require((before.st_size, before.st_mtime_ns, before.st_ctime_ns) == (after.st_size, after.st_mtime_ns, after.st_ctime_ns), "source changed while reading")
                bits = before.st_mode & 0o111
                require(bits in (0, 0o111), "noncanonical source executable mode")
                files.append({"path": relative, "sha256": digest.hexdigest(), "size_bytes": before.st_size, "executable": bool(bits)})
                if blob is not None:
                    git_blobs[relative] = blob.hexdigest()
    return sorted(files, key=lambda item: item["path"])

def read_json(path):
    require(path.is_file() and not path.is_symlink(), "missing or linked source receipt")
    def pairs(items):
        result = {}
        for key, value in items:
            require(key not in result, "duplicate JSON key")
            result[key] = value
        return result
    with path.open() as stream:
        return json.load(stream, object_pairs_hook=pairs)

def publish(path, value):
    require(path.parent.is_dir() and not path.exists() and not path.is_symlink(), "source receipt destination already exists")
    fd, temporary = tempfile.mkstemp(prefix=".source-receipt.", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(canonical(value))
            stream.flush()
            os.fsync(stream.fileno())
        os.link(temporary, path)
    finally:
        os.unlink(temporary)

def digest_files(files):
    return hashlib.sha256(canonical(files)).hexdigest()

def sibling_name(name):
    require(isinstance(name, str) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._+-]*", name)
            and ".." not in name and name.lower() != "project", "invalid or reserved sibling name")

MAX_ENTRIES = 100000
MAX_REPOSITORIES = 256
MAX_DEPTH = 16
MAX_COMMIT_BYTES = 1024 ** 2

def charge(budget, kind, amount=1):
    budget[kind] = budget.get(kind, 0) + amount
    require(budget[kind] <= (MAX_ENTRIES if kind == "entries" else MAX_REPOSITORIES),
            "source graph exceeds its aggregate " + kind + " limit")

def plain_directory(path):
    path = Path(os.path.abspath(path))
    for node in (path, *path.parents):
        require(stat.S_ISDIR(node.lstat().st_mode), "linked or missing source repository directory")
    return path

def source_admin(project, environment, parent_admin=None):
    # A normal absorbed submodule has a small .git pointer into its parent's
    # modules directory. Admit only that static, contained store, or a child's
    # self-contained .git directory. URLs, HEAD and arbitrary gitdir pointers
    # never select release objects.
    plain_directory(project)
    marker = project / ".git"
    mode = marker.lstat().st_mode
    if stat.S_ISDIR(mode):
        admin = plain_directory(marker)
    else:
        require(parent_admin is not None and stat.S_ISREG(mode), "external Git administration is not an admitted source")
        fd = os.open(marker, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as stream:
            before = os.fstat(stream.fileno())
            raw = stream.read(4097)
            after = os.fstat(stream.fileno())
        require(len(raw) <= 4096 and (before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns, before.st_ctime_ns) ==
                (after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns, after.st_ctime_ns), "Git administration pointer changed while reading")
        match = re.fullmatch(rb"gitdir: ([^\x00-\x1f\x7f]+)\n?", raw)
        require(match is not None, "invalid submodule administration pointer")
        target = Path(os.fsdecode(match[1]))
        admin = Path(os.path.abspath(target if target.is_absolute() else project / target))
        require(admin.is_relative_to(parent_admin / "modules") and admin != parent_admin / "modules",
                "submodule administration escapes its admitted parent repository")
        admin = plain_directory(admin)
    for name in ("commondir", "objects/info/alternates", "objects/info/http-alternates"):
        require(not os.path.lexists(admin / name), "external Git object storage is not an admitted source")
    objects = plain_directory(admin / "objects")
    for directory, dirs, names in os.walk(objects, followlinks=False):
        for name in dirs:
            require(stat.S_ISDIR((Path(directory) / name).lstat().st_mode), "linked Git object storage")
        for name in names:
            require(stat.S_ISREG((Path(directory) / name).lstat().st_mode), "linked or special Git object storage")
    for name in ("config", "config.worktree"):
        config = admin / name
        if not os.path.lexists(config):
            continue
        require(stat.S_ISREG(config.lstat().st_mode), "linked Git repository configuration")
        result = subprocess.run(["git", "config", "--no-includes", "--file", str(config), "--null", "--list"],
                                env=environment, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        keys = [row.split(b"\n", 1)[0].lower() for row in result.stdout.split(b"\0") if row]
        require(not any(key.startswith((b"include.", b"includeif.")) for key in keys), "external Git configuration is not an admitted source")
    return admin

@contextmanager
def blob_reader(selection):
    process = subprocess.Popen(selection["command"] + ["cat-file", "--batch"], env=selection["environment"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    try:
        yield process
        process.stdin.close()
        require(process.wait() == 0, "Git source reader failed")
    finally:
        if process.poll() is None:
            process.terminate()
            process.wait()
        process.stdin.close()
        process.stdout.close()

class GitObjectInput:
    # One bounded, authenticated stream serves snapshots and tar export. A tar
    # member never needs a whole blob in memory or an intermediate checkout.
    def __init__(self, process, oid, kind, limit):
        require(isinstance(oid, str) and re.fullmatch(r"[0-9a-f]{40}", oid), "invalid Git object identity")
        self.process, self.oid = process, oid
        process.stdin.write((oid + "\n").encode("ascii"))
        process.stdin.flush()
        header = bytearray()
        while len(header) <= 128:
            byte = self.exact(1)
            if byte == b"\n":
                break
            header.extend(byte)
        require(len(header) <= 128 and byte == b"\n", "oversized Git object response")
        fields = header.decode("ascii").split()
        require(len(fields) == 3 and fields[:2] == [oid, kind] and fields[2].isdigit(), "missing or wrong-type pinned Git object")
        self.size = self.remaining = int(fields[2])
        require(self.size <= limit, "pinned Git object exceeds its size limit")
        self.digest = hashlib.sha1((kind + " " + str(self.size) + "\0").encode())

    def exact(self, count):
        data = bytearray()
        while len(data) < count:
            require(select.select([self.process.stdout], [], [], 30)[0], "Git source object read timed out")
            block = os.read(self.process.stdout.fileno(), count - len(data))
            require(block, "truncated Git source object")
            data.extend(block)
        return bytes(data)

    def read(self, count=-1):
        count = self.remaining if count < 0 else min(count, self.remaining)
        data = self.exact(count)
        self.digest.update(data)
        self.remaining -= len(data)
        return data

    def finish(self):
        require(self.remaining == 0 and self.exact(1) == b"\n" and self.digest.hexdigest() == self.oid,
                "Git source object hash mismatch")

def read_object(process, oid, kind, limit):
    source = GitObjectInput(process, oid, kind, limit)
    data = source.read()
    source.finish()
    return data

def copy_blob(process, oid, output, limit=1024 ** 3):
    source = GitObjectInput(process, oid, "blob", limit)
    while source.remaining:
        output.write(source.read(1024 * 1024))
    source.finish()

def resolve_links(paths, targets):
    # Resolve against the selected Git namespace, never Path.resolve() on a
    # checkout. Directory links are deliberately unsupported: each accepted
    # link becomes exactly one regular file, not an expanded subtree.
    directories = {name.rsplit("/", 1)[0] for name in paths if "/" in name}
    for name in list(directories):
        while "/" in name:
            name = name.rsplit("/", 1)[0]
            directories.add(name)
    resolved = {}
    for origin in sorted(targets):
        current, seen = origin, set()
        while current in targets:
            require(current not in seen and len(seen) < 40, "cyclic or excessive source symlink chain: " + origin)
            seen.add(current)
            target = targets[current]
            require(isinstance(target, str) and 0 < len(target.encode("utf-8")) <= 4096
                    and not target.startswith("/") and not any(c in target for c in "\\:")
                    and not any(ord(c) < 32 or ord(c) == 127 for c in target), "unsafe source symlink target: " + current)
            parts = current.split("/")[:-1]
            components = target.split("/")
            for index, component in enumerate(components):
                require(component != "", "empty source symlink path component: " + current)
                if component == "..":
                    require(parts, "source symlink escapes its repository: " + current)
                    parts.pop()
                elif component != ".":
                    safe_name(component)
                    parts.append(component)
                candidate = "/".join(parts)
                if index < len(components) - 1:
                    require(candidate == "" or candidate in directories, "source symlink traverses a non-directory: " + current)
            current = "/".join(parts)
            require(current in paths, "source symlink does not resolve to a committed file: " + origin)
        resolved[origin] = current
    return resolved

def native_links(entries, links, tracked_directories):
    # Native Unix retains links; Windows independently materializes only file
    # links. Resolve in this repository's Git namespace, before joining child
    # repositories, so even a temporary excursion into a gitlink is refused.
    # A parent-tree directory can contain only a gitlink, with no ordinary
    # file rows of its own. It is still a valid directory referent; the child
    # repository boundary itself is deliberately absent from this set.
    directories = {"", *tracked_directories}
    for origin, proof in links.items():
        target = proof["target"]
        require(re.fullmatch(r"[A-Za-z0-9_./+@~#,=()\[\]! -]+", target) is not None
                and not target.startswith("/"), "unsafe native source symlink: " + origin)
        parts = origin.split("/")[:-1]
        for component in target.split("/"):
            require("/".join(parts) in directories, "native source symlink traverses another repository or non-directory: " + origin)
            if component in ("", "."):
                continue
            if component == "..":
                require(parts, "native source symlink escapes its repository: " + origin)
                parts.pop()
            else:
                safe_name(component)
                parts.append(component)
        resolved = "/".join(parts)
        require(resolved in directories or (resolved in entries and entries[resolved][0] in ("100644", "100755")),
                "native source symlink must resolve inside its repository without chains: " + origin)
    return links

def source_links(selection, native=False):
    entries = {name: (mode, oid) for name, mode, oid in selection["entries"]}
    links = {}
    if any(mode == "120000" for mode, oid in entries.values()):
        with blob_reader(selection) as process:
            for name, (mode, oid) in entries.items():
                if mode == "120000":
                    output = io.BytesIO()
                    copy_blob(process, oid, output, limit=4096)
                    links[name] = {"target": output.getvalue().decode("utf-8"), "git_blob": oid}
    if native:
        return native_links(entries, links, selection["directories"])
    resolved = resolve_links(entries, {name: link["target"] for name, link in links.items()})
    for name, target in resolved.items():
        links[name].update(resolved_path=target, resolved_git_blob=entries[target][1])
    return links

def verify_links(files, expected, git_blobs):
    # Keep the existing file-inventory digest contract. Transformation facts
    # live on the corresponding file row and therefore enter both the whole
    # snapshot digest and each repository's independent digest in a source set.
    require(isinstance(expected, list), "invalid source file evidence")
    require(files == [{key: value for key, value in entry.items() if key != "symlink"}
                      for entry in expected], "source snapshot changed during the build")
    by_path = {entry["path"]: entry for entry in files}
    links = {}
    for entry in expected:
        if "symlink" not in entry:
            continue
        name, link = entry["path"], entry["symlink"]
        require(isinstance(link, dict) and set(link) == {"target", "git_blob", "resolved_path", "resolved_git_blob"}, "invalid source symlink evidence: " + name)
        safe_name(link["resolved_path"])
        require(isinstance(link["target"], str), "invalid source symlink target: " + name)
        raw = link["target"].encode("utf-8")
        require(hashlib.sha1(("blob " + str(len(raw)) + "\0").encode() + raw).hexdigest() == link["git_blob"], "source symlink object mismatch: " + name)
        links[name] = link
    resolved = resolve_links(by_path, {name: link["target"] for name, link in links.items()})
    for name, target in resolved.items():
        link = links[name]
        require(target == link["resolved_path"] and git_blobs[target] == link["resolved_git_blob"], "source symlink resolution changed: " + name)
        require(all(by_path[name][key] == by_path[target][key] for key in ("sha256", "size_bytes", "executable")), "materialized source symlink differs from its target: " + name)
        by_path[name]["symlink"] = link
    return files

def inspect_repository(project, commit, environment, budget, parent_admin=None, depth=0, active=None, native=False, descend=True):
    require(depth <= MAX_DEPTH, "source submodule nesting exceeds verification limit")
    active = set() if active is None else active
    require(commit not in active, "cyclic source submodule ancestry")
    charge(budget, "repositories")
    admin = source_admin(project, environment, parent_admin)
    stores = budget.setdefault("stores", set())
    require(str(admin) not in stores, "one Git administration store selected more than once")
    stores.add(str(admin))
    command = ["git", "-c", "protocol.allow=never", "-c", "core.fsmonitor=false",
               "-c", "core.hooksPath=" + os.devnull, "--git-dir=" + str(admin)]
    selection = {"project": str(project), "admin": str(admin), "command": command, "environment": environment,
                 "entries": [], "directories": [], "children": [], "commit": commit}
    active.add(commit)
    try:
        gitlinks = []
        with blob_reader(selection) as process:
            raw_commit = read_object(process, commit, "commit", MAX_COMMIT_BYTES)
            first = raw_commit.split(b"\n", 1)[0]
            require(re.fullmatch(rb"tree [0-9a-f]{40}", first), "invalid pinned Git commit tree")
            selection["tree"] = first[5:].decode("ascii")
            selection["commit_object"] = base64.b64encode(raw_commit).decode("ascii")
            pending = [("", selection["tree"])]
            while pending:
                prefix, oid = pending.pop()
                data = read_object(process, oid, "tree", 64 * 1024 ** 2)
                require(data or not prefix, "empty source subtree cannot be represented")
                offset, names, previous = 0, set(), None
                while offset < len(data):
                    end = data.find(b"\0", offset)
                    require(end > offset and end + 21 <= len(data), "malformed pinned Git tree")
                    mode, raw_name = data[offset:end].split(b" ", 1)
                    leaf = raw_name.decode("utf-8")
                    safe_name(leaf)
                    require("/" not in leaf and leaf not in names, "ambiguous pinned Git tree entry")
                    names.add(leaf)
                    order = raw_name + (b"/" if mode == b"40000" else b"")
                    require(previous is None or previous < order, "noncanonical pinned Git tree order")
                    previous = order
                    name = prefix + leaf
                    safe_name(name)
                    charge(budget, "entries")
                    child_oid = data[end + 1:end + 21].hex()
                    offset = end + 21
                    if mode == b"40000":
                        selection["directories"].append(name)
                        pending.append((name + "/", child_oid))
                    elif mode == b"160000":
                        gitlinks.append((name, child_oid))
                    else:
                        require(mode in (b"100644", b"100755", b"120000"), "unsupported pinned Git source mode")
                        selection["entries"].append((name, mode.decode("ascii"), child_oid))
        selection["entries"].sort()
        selection["links"] = source_links(selection, native)
        selection["gitlinks"] = sorted(gitlinks)
        for name, child_oid in selection["gitlinks"] if descend else []:
            child = inspect_repository(project / name, child_oid, environment, budget, admin, depth + 1, active, native)
            selection["children"].append((name, child))
        return selection
    finally:
        active.remove(commit)

def submodule_evidence(selection):
    result = []
    for name, child in selection["children"]:
        proof = {"path": name, "commit": child["commit"], "tree": child["tree"],
                 "commit_object": child["commit_object"]}
        if child["children"]:
            proof["submodules"] = submodule_evidence(child)
        result.append(proof)
    return result

def git_environment():
    environment = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    environment.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull,
                       GIT_NO_REPLACE_OBJECTS="1", GIT_NO_LAZY_FETCH="1", GIT_OPTIONAL_LOCKS="0", GIT_TERMINAL_PROMPT="0", LC_ALL="C")
    return environment

def private_repository_graph(project, commit):
    require(re.fullmatch(r"[0-9a-f]{40}", commit) is not None and commit != "0" * 40,
            "expected an explicit SHA-1 source commit")
    return inspect_repository(plain_directory(project), commit, git_environment(), {}, native=True)

def acquire_submodules(destination, commit, repository):
    require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9_.-]+", repository)
            and repository.split("/")[1] not in (".", ".."),
            "remote submodules require an explicit GitHub repository")
    budget_value = os.environ.get("DSR_SYNC_TIMEOUT", "1800")
    require(re.fullmatch(r"[1-9][0-9]{0,5}", budget_value) and int(budget_value) <= 604800,
            "DSR_SYNC_TIMEOUT must be 1..604800 seconds")
    deadline = time.monotonic() + int(budget_value)
    environment, budget = git_environment(), {}
    signals = (signal.SIGHUP, signal.SIGINT, signal.SIGTERM)
    original_handlers = {number: signal.getsignal(number) for number in signals}

    def interrupted(number, _frame):
        for caught in signals:
            signal.signal(caught, signal.SIG_IGN)
        raise SourceAcquisitionFailure(128 + number, "submodule acquisition interrupted")

    def run_git(path, *arguments, failure=4):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise SourceAcquisitionFailure(124, "submodule acquisition deadline exceeded")
        command = ["git", "-c", "protocol.allow=never", "-c", "core.hooksPath=" + os.devnull,
                   "-c", "core.fsmonitor=false", "-C", str(path), *arguments]
        process = subprocess.Popen(command, env=environment, stdin=subprocess.DEVNULL,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
        try:
            output, error = process.communicate(timeout=remaining)
        except BaseException as error:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.communicate()
            if isinstance(error, subprocess.TimeoutExpired):
                raise SourceAcquisitionFailure(124, "submodule acquisition deadline exceeded") from error
            raise
        if process.returncode:
            status = process.returncode
            if status < 0:
                status = 128 - status
            elif status not in (130, 131, 141, 143):
                status = failure
            raise SourceAcquisitionFailure(status, "submodule Git operation failed: " +
                                           error[-4096:].decode(errors="replace"))
        return output

    def declarations(selected, parent):
        links = dict(selected["gitlinks"])
        if not links:
            return {}
        modules = [row for row in selected["entries"] if row[0] == ".gitmodules"]
        require(len(modules) == 1 and modules[0][1] in ("100644", "100755"),
                "pinned submodules require a committed regular .gitmodules")
        with blob_reader(selected) as reader:
            read_object(reader, modules[0][2], "blob", MAX_COMMIT_BYTES)
        raw = run_git(selected["project"], "config", "--no-includes", "--null",
                      "--blob=" + selected["commit"] + ":.gitmodules",
                      "--get-regexp", r"^submodule\..*\.(path|url)$")
        records, paths = {}, {}
        for entry in raw.split(b"\0"):
            if not entry:
                continue
            key, value = entry.decode("utf-8").split("\n", 1)
            match = re.fullmatch(r"submodule\.([A-Za-z0-9_][A-Za-z0-9._/-]*)\.(path|url)", key)
            require(match is not None, "unsupported submodule declaration")
            name, field = match.groups()
            record = records.setdefault(name, {})
            require(field not in record, "duplicate submodule " + field)
            record[field] = value
        for record in records.values():
            require(set(record) == {"path", "url"}, "submodule requires one path and one URL")
            path, url = record["path"], record["url"]
            safe_name(path)
            require(path in links and path.lower() not in paths, "ambiguous or unpinned submodule path")
            if url.startswith("https://github.com/"):
                child_repository = url[len("https://github.com/"):]
            elif url.startswith("../../"):
                child_repository = url[6:]
            elif url.startswith("../"):
                child_repository = parent.split("/")[0] + "/" + url[3:]
            else:
                raise Rejected("submodule URL must select a GitHub HTTPS repository")
            child_repository = child_repository.removesuffix(".git")
            require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9_.-]+", child_repository)
                    and child_repository.split("/")[1] not in (".", ".."),
                    "unsafe submodule repository")
            paths[path.lower()] = (path, child_repository)
        require(len(paths) == len(links), "submodule declarations must match every pinned gitlink")
        return dict(paths.values())

    def populate(root, revision, repo, depth=0, active=frozenset()):
        require(depth <= MAX_DEPTH and revision not in active, "cyclic or excessive submodule nesting")
        selected = inspect_repository(root, revision, environment, budget, native=True, descend=False)
        repositories = declarations(selected, repo)
        require(budget["repositories"] + len(repositories) <= MAX_REPOSITORIES,
                "source graph exceeds its aggregate repositories limit")
        for name, child_revision in selected["gitlinks"]:
            require(depth < MAX_DEPTH, "source submodule nesting exceeds verification limit")
            path = root / name
            plain_directory(path)
            require(not any(path.iterdir()), "private submodule destination is not empty: " + name)
            child_repository = repositories[name]
            run_git(path, "init", "-q", "--template=")
            run_git(path, "config", "--local", "core.autocrlf", "false")
            run_git(path, "config", "--local", "core.eol", "lf")
            print("[source] Fetching pinned submodule " + name + " from " + child_repository, file=sys.stderr)
            run_git(path, "-c", "protocol.https.allow=always", "-c", "credential.helper=",
                    "-c", "credential.https://github.com.helper=!gh auth git-credential",
                    "-c", "http.userAgent=doodlestein_self_releaser (+https://github.com/Dicklesworthstone/doodlestein_self_releaser)",
                    "-c", "http.followRedirects=false", "-c", "http.sslVerify=true",
                    "-c", "fetch.fsckObjects=true", "fetch", "-q", "--no-tags",
                    "--no-write-fetch-head", "--recurse-submodules=no",
                    "https://github.com/" + child_repository + ".git", child_revision, failure=8)
            require(run_git(path, "rev-parse", "--verify", child_revision + "^{commit}").decode().strip() ==
                    child_revision, "downloaded submodule differs from its pinned commit")
            run_git(path, "update-ref", "--no-deref", "HEAD", child_revision)
            run_git(path, "read-tree", "--reset", "-u", "HEAD")
            run_git(path, "fsck", "--connectivity-only", "--no-reflogs", "--no-dangling")
            populate(path, child_revision, child_repository, depth + 1, active | {revision})
    try:
        for number in signals:
            signal.signal(number, interrupted)
        populate(plain_directory(destination), commit, repository)
        materialized_repositories(destination, commit)
    finally:
        for number, handler in original_handlers.items():
            signal.signal(number, handler)

def materialize_submodules(project, commit, destination, repository=""):
    try:
        selection = private_repository_graph(project, commit)
        def complete_history(selected):
            require(not os.path.lexists(Path(selected["admin"]) / "shallow"),
                    "local submodule ancestry is shallow")
            subprocess.run(selected["command"] + ["fsck", "--connectivity-only", "--no-reflogs",
                "--no-dangling", selected["commit"]], env=selected["environment"], check=True,
                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            for _, child in selected["children"]:
                complete_history(child)
        # Establish complete object custody before writing any private child.
        # Otherwise an incomplete local pack could leave no clean retry boundary.
        complete_history(selection)
    except (Rejected, OSError, subprocess.CalledProcessError) as error:
        if isinstance(error, subprocess.CalledProcessError) and error.returncode < 0:
            raise SourceAcquisitionFailure(128 - error.returncode, "local submodule inspection interrupted") from error
        if not repository:
            raise
        raise SourceAcquisitionRequired() from error
    destination = plain_directory(destination)
    environment = git_environment()

    def populate(selected, root):
        for name, child in selected["children"]:
            path = root / name
            if os.path.lexists(path):
                plain_directory(path)
                require(not any(path.iterdir()), "private submodule destination is not empty: " + name)
            else:
                plain_directory(path.parent)
                path.mkdir(mode=0o700)
            admin = path / ".git"
            admin.mkdir(mode=0o700)
            template = admin / "dsr-empty-template"
            template.mkdir(mode=0o700)
            command = ["git", "-c", "protocol.allow=never", "-c", "core.hooksPath=" + os.devnull,
                       "-c", "core.fsmonitor=false", "-C", str(path)]
            def git(*args):
                return subprocess.run(command + list(args), env=environment, check=True,
                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE).stdout
            git("init", "-q", "--template=" + str(template))
            git("config", "--local", "core.autocrlf", "false")
            git("config", "--local", "core.eol", "lf")
            producer = subprocess.Popen(child["command"] + ["pack-objects", "--stdout", "--revs"],
                                        env=environment, stdin=subprocess.PIPE,
                                        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            consumer = None
            try:
                consumer = subprocess.Popen(command + ["index-pack", "--stdin", "--strict"],
                                            env=environment, stdin=producer.stdout,
                                            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
                producer.stdout.close()
                producer.stdin.write((child["commit"] + "\n").encode("ascii"))
                producer.stdin.close()
                _, error = consumer.communicate(timeout=300)
                require(consumer.returncode == 0 and producer.wait(timeout=300) == 0,
                        "cannot copy pinned submodule objects: " + name + " " + error.decode(errors="replace"))
            finally:
                for process in (consumer, producer):
                    if process is not None and process.poll() is None:
                        process.terminate()
                        process.wait()
                if not producer.stdin.closed:
                    producer.stdin.close()
                if not producer.stdout.closed:
                    producer.stdout.close()
            git("update-ref", "--no-deref", "HEAD", child["commit"])
            git("read-tree", "--reset", "-u", "HEAD")
            git("fsck", "--connectivity-only", "--no-reflogs", "--no-dangling")
            populate(child, path)
    populate(selection, destination)

def materialized_repositories(project, commit):
    selection = private_repository_graph(project, commit)
    repositories = []

    def verify_selected(selected, prefix=""):
        root = Path(selected["project"])
        require(not prefix or (re.fullmatch(r"[A-Za-z0-9_./+@~#,=()\[\]! -]+", prefix) is not None
                               and ".." not in prefix),
                "private submodule path cannot be transported safely: " + prefix)
        # A private copy never depends on the developer's modules directory,
        # an absorbed pointer, shared alternates, or a mutable working index.
        plain_directory(root / ".git")
        for directory in selected["directories"]:
            plain_directory(root / directory)
        for name, mode, oid in selected["entries"]:
            path = root / name
            plain_directory(path.parent)
            before = path.lstat()
            if mode == "120000":
                require(stat.S_ISLNK(before.st_mode), "private source link changed type: " + name)
                raw = os.fsencode(os.readlink(path))
                digest = hashlib.sha1(b"blob " + str(len(raw)).encode() + b"\0" + raw).hexdigest()
            else:
                fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
                with os.fdopen(fd, "rb") as stream:
                    held = os.fstat(stream.fileno())
                    require(stat.S_ISREG(held.st_mode) and
                            (held.st_dev, held.st_ino) == (before.st_dev, before.st_ino),
                            "private source file changed type: " + name)
                    require(bool(held.st_mode & stat.S_IXUSR) == (mode == "100755"),
                            "private source executable mode changed: " + name)
                    digest = hashlib.sha1(b"blob " + str(held.st_size).encode() + b"\0")
                    for block in iter(lambda: stream.read(1024 * 1024), b""):
                        digest.update(block)
                    digest = digest.hexdigest()
            after = path.lstat()
            require((before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns, before.st_ctime_ns) ==
                    (after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns, after.st_ctime_ns),
                    "private source changed while reading: " + name)
            require(digest == oid, "private source differs from its pinned Git blob: " + name)
        repositories.append({"path": prefix, "git_sha": selected["commit"], "git_tree": selected["tree"]})
        for name, child in selected["children"]:
            verify_selected(child, prefix + ("/" if prefix else "") + name)
    verify_selected(selection)
    return repositories

def inspect_project(project, commit, tag, repo, budget):
    require(isinstance(commit, str) and re.fullmatch(r"[0-9a-f]{40}", commit) and commit != "0" * 40, "expected an explicit SHA-1 source commit")
    require(tag is None or re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+(?:[-+][A-Za-z0-9.+-]+)?", tag), "expected a version tag")
    require(isinstance(repo, str) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*", repo) and ".." not in repo, "invalid source repository")
    project = Path(project)
    require(project.is_dir() and not project.is_symlink(), "invalid project directory")
    project = project.resolve()
    environment = git_environment()
    selection = inspect_repository(project, commit, environment, budget)
    command = ["git", "-c", "protocol.allow=never", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=" + os.devnull, "-C", str(project)]
    def git(*args):
        return subprocess.run(command + list(args), env=environment, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE).stdout
    require(Path(os.fsdecode(git("rev-parse", "--show-toplevel")).strip()).resolve() == project, "project must be the Git worktree root")
    require(git("rev-parse", "--verify", "HEAD^{commit}").decode().strip() == commit, "HEAD differs from the selected source commit")
    if tag is not None:
        require(git("rev-parse", "--verify", "refs/tags/" + tag + "^{commit}").decode().strip() == commit, "local release tag differs from the selected commit")
    require(not git("status", "--porcelain=v1", "-z", "--untracked-files=normal"), "source checkout must be clean")
    origin = git("config", "--get", "remote.origin.url").decode().strip()
    require(origin in ("https://github.com/" + repo, "https://github.com/" + repo + ".git",
                       "git@github.com:" + repo, "git@github.com:" + repo + ".git",
                       "ssh://git@github.com/" + repo, "ssh://git@github.com/" + repo + ".git"), "source origin differs from the selected release repository")
    epoch = git("show", "-s", "--format=%ct", commit).decode().strip()
    require(epoch.isdigit(), "invalid source timestamp")
    required = {"Cargo.toml", "Cargo.lock"} if tag is not None else {"Cargo.toml"}
    require(required.issubset({item[0] for item in selection["entries"]}), "required Cargo manifests/lockfile must be committed")
    selection["identity"] = {"repository": "https://github.com/" + repo, "git_sha": commit,
                             "git_ref": "refs/tags/" + tag if tag is not None else commit,
                             "git_tree": selection["tree"], "git_commit_object": selection["commit_object"],
                             "source_date_epoch": int(epoch)}
    if selection["children"]:
        selection["identity"]["submodules"] = submodule_evidence(selection)
    # Admit every link before creating any destination, including all siblings.
    return selection

def native_export(project, commit, output_kind):
    require(re.fullmatch(r"[0-9a-f]{40}", commit) is not None and commit != "0" * 40,
            "expected an explicit SHA-1 source commit")
    require(output_kind in ("archive", "manifest"), "invalid native source export")
    selection = inspect_repository(plain_directory(project), commit, git_environment(), {}, native=True)
    rows = []
    def collect(selected, prefix=""):
        for name, mode, oid in selected["entries"]:
            rows.append((prefix + name, mode, oid))
        for name, child in selected["children"]:
            rows.append((prefix + name, "160000", child["commit"]))
            collect(child, prefix + name + "/")
    collect(selection)
    require(rows, "empty native source manifest")
    for name, _, _ in rows:
        require(re.fullmatch(r"[A-Za-z0-9_./+@~#,=()\[\]! -]+", name) is not None and ".." not in name,
                "native source path cannot be represented safely: " + name)
    if output_kind == "manifest":
        for name, mode, oid in sorted(rows):
            print(oid + "\t" + mode + "\t" + name)
        return
    # Staging archives have fixed metadata and contain only selected Git
    # objects. HEAD, worktree edits, export-ignore/export-subst, and submodule
    # URLs never supply the contents. Recreating this stream gives recovery
    # exactly the same controller-held digest without retaining a Git checkout.
    with tarfile.open(fileobj=sys.stdout.buffer, mode="w|", format=tarfile.PAX_FORMAT) as archive:
        directories = set()
        def directory(name):
            if not name or name in directories:
                return
            parent = name.rsplit("/", 1)[0] if "/" in name else ""
            directory(parent)
            entry = tarfile.TarInfo(name + "/")
            entry.type, entry.mode = tarfile.DIRTYPE, 0o755
            archive.addfile(entry)
            directories.add(name)
        def emit(selected, prefix=""):
            with blob_reader(selected) as process:
                for name, mode, oid in selected["entries"]:
                    path = prefix + name
                    directory(path.rsplit("/", 1)[0] if "/" in path else "")
                    entry = tarfile.TarInfo(path)
                    if mode == "120000":
                        # The link blob was already hashed during graph
                        # admission. Emit its original text, never dereference.
                        entry.type, entry.mode = tarfile.SYMTYPE, 0o777
                        entry.linkname = selected["links"][name]["target"]
                        archive.addfile(entry)
                    else:
                        source = GitObjectInput(process, oid, "blob", 1024 ** 3)
                        entry.size = source.size
                        entry.mode = 0o755 if mode == "100755" else 0o644
                        archive.addfile(entry, source)
                        source.finish()
            for name, child in selected["children"]:
                path = prefix + name
                directory(path)
                emit(child, path + "/")
        emit(selection)

def native_archive_check(project, commit):
    require(re.fullmatch(r"[0-9a-f]{40}", commit) is not None and commit != "0" * 40,
            "expected an explicit SHA-1 source commit")
    # Match the existing native Git commands, including their export metadata
    # and attribute environment. Do not impose the raw exporter's object-store
    # restrictions on a legacy archive that already represents the whole tree.
    environment = dict(os.environ, GIT_NO_REPLACE_OBJECTS="1")
    command = ["git", "-C", project]
    listing = subprocess.run(command + ["ls-tree", "-rz", "--full-tree", commit],
                             env=environment, check=True, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE).stdout
    require(listing and listing.endswith(b"\0"), "missing native Git tree inventory")
    expected = {}
    for record in listing[:-1].split(b"\0"):
        metadata, separator, raw_name = record.partition(b"\t")
        fields = metadata.split(b" ")
        require(separator and len(fields) == 3, "malformed native Git tree inventory")
        mode, kind, oid = (value.decode("ascii") for value in fields)
        name = os.fsdecode(raw_name)
        require(kind == "blob" and mode in ("100644", "100755", "120000") and
                re.fullmatch(r"[0-9a-f]{40}", oid) is not None and
                re.fullmatch(r"[A-Za-z0-9_./+@~#,=()\[\]! -]+", name) is not None and
                ".." not in name and not name.startswith("/") and name not in expected,
                "unsupported or duplicate native Git tree entry: " + name)
        expected[name] = (mode, oid)
    for name in list(expected):
        while "/" in name:
            name = name.rsplit("/", 1)[0]
            require(name not in expected or expected[name] == ("tree", None),
                    "native Git tree path conflicts with a directory")
            expected[name] = ("tree", None)

    class StrictTarInfo(tarfile.TarInfo):
        @classmethod
        def fromtarfile(cls, archive):
            try:
                return super().fromtarfile(archive)
            except tarfile.EOFHeaderError:
                archive.dsr_end_marker = True
                raise
            except tarfile.HeaderError as error:
                # TarFile.next normally tolerates a corrupt or missing later
                # header. It must never turn a failed comparison into fallback.
                raise Rejected("invalid native Git archive header: " + str(error)) from error

    class PrefixReader:
        def __init__(self, prefix, stream):
            self.prefix, self.stream = prefix, stream

        def read(self, size):
            prefix, self.prefix = self.prefix[:size], self.prefix[size:]
            return prefix + self.stream.read(size - len(prefix))

    producer = subprocess.Popen(command + ["archive", "--format=tar", commit],
                                env=environment, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE)
    try:
        prefix = producer.stdout.read(tarfile.BLOCKSIZE)
        header = tarfile.TarInfo.frombuf(prefix, "utf-8", "surrogateescape")
        if header.type == tarfile.XGLTYPE:
            # Git emits a global PAX comment even when export-ignore removes
            # every member. Strip only nonsemantic global metadata for parsing:
            # tarfile otherwise rejects that valid metadata-only empty archive.
            require(0 <= header.size <= 1024 ** 2, "invalid Git PAX metadata size")
            padded = (header.size + 511) // 512 * 512
            data = producer.stdout.read(padded)
            require(len(data) == padded, "truncated Git PAX metadata")
            payload, keys, offset = data[:header.size], set(), 0
            while offset < len(payload):
                end = payload.find(b" ", offset)
                require(end > offset and re.fullmatch(b"[1-9][0-9]*", payload[offset:end]) is not None,
                        "invalid Git PAX record length")
                length = int(payload[offset:end])
                require(length >= 5 and offset + length <= len(payload), "truncated Git PAX record")
                record = payload[end + 1:offset + length]
                key, equals, _ = record[:-1].partition(b"=")
                require(record.endswith(b"\n") and key and equals, "invalid Git PAX record")
                keys.add(key)
                offset += length
            metadata_only = {b"comment", b"mtime", b"atime", b"ctime", b"uid", b"gid", b"uname", b"gname"}
            prefix = b"" if keys <= metadata_only else prefix + data

        seen, complete = set(), True
        with tarfile.open(fileobj=PrefixReader(prefix, producer.stdout), mode="r|",
                          tarinfo=StrictTarInfo) as archive:
            while not getattr(archive, "dsr_end_marker", False):
                member = archive.next()
                if member is None:
                    break
                archive.members.clear()
                require(member.name not in seen and member.size >= 0 and not member.issparse(),
                        "duplicate or unsupported native Git archive member")
                seen.add(member.name)
                selected = expected.get(member.name)
                if member.isdir():
                    require(member.size == 0, "native Git archive directory has data")
                    matches = selected == ("tree", None)
                elif member.issym():
                    require(member.size == 0, "native Git archive link has data")
                    link = member.linkname.encode("utf-8", "surrogateescape")
                    oid = hashlib.sha1(b"blob " + str(len(link)).encode() + b"\0" + link).hexdigest()
                    matches = selected == ("120000", oid)
                elif member.isreg():
                    digest = hashlib.sha1(b"blob " + str(member.size).encode() + b"\0")
                    with archive.extractfile(member) as stream:
                        while True:
                            chunk = stream.read(1024 ** 2)
                            if not chunk:
                                break
                            digest.update(chunk)
                    matches = (selected is not None and selected[0] in ("100644", "100755") and
                               bool(member.mode & 0o111) == (selected[0] == "100755") and
                               digest.hexdigest() == selected[1])
                else:
                    raise Rejected("unsupported native Git archive member type")
                complete = complete and matches
            require(getattr(archive, "dsr_end_marker", False), "missing native Git archive terminator")
            require(archive.fileobj.read(512) == b"\0" * 512, "incomplete native Git archive terminator")
            padding = 0
            while True:
                chunk = archive.fileobj.read(1024 ** 2)
                if not chunk:
                    break
                require(not any(chunk), "unexpected data after native Git archive terminator")
                padding += len(chunk)
            require(padding % 512 == 0, "truncated native Git archive padding")
        require(producer.wait() == 0, "native Git archive producer failed")
        return 0 if complete and seen == set(expected) else 10
    finally:
        producer.stdout.close()
        if producer.poll() is None:
            producer.terminate()
            try:
                producer.wait(timeout=5)
            except subprocess.TimeoutExpired:
                producer.kill()
                producer.wait()

def write_repository(selection, root, links, prefix=""):
    root.mkdir(mode=0o700)
    # Read raw Git objects, not a working tree or git archive: attributes such
    # as export-ignore/export-subst must not silently change release inputs.
    entries = {name: (mode, oid) for name, mode, oid in selection["entries"]}
    with blob_reader(selection) as process:
        for name, file_mode, oid in selection["entries"]:
            if name in selection["links"]:
                file_mode, oid = entries[selection["links"][name]["resolved_path"]]
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            with path.open("xb") as stream:
                copy_blob(process, oid, stream)
            path.chmod(0o755 if file_mode == "100755" else 0o644)
    links.update((prefix + name, proof) for name, proof in selection["links"].items())
    for name, child in selection["children"]:
        (root / name).parent.mkdir(parents=True, exist_ok=True)
        write_repository(child, root / name, links, prefix + name + "/")

def write_snapshot(selection, root):
    links = {}
    write_repository(selection, root, links)
    files = inventory(root)
    for entry in files:
        if entry["path"] in links:
            entry["symlink"] = links[entry["path"]]
    return {"schema_version": 1, "kind": "dsr-xwin-source", **selection["identity"],
            "files": files, "snapshot_sha256": digest_files(files)}

def reconstructed_tree(files, git_blobs, children, budget):
    tree = {}
    def insert(path, mode, oid):
        safe_name(path)
        require(isinstance(oid, str) and re.fullmatch(r"[0-9a-f]{40}", oid), "invalid source object evidence")
        node = tree
        parts = path.split("/")
        for part in parts[:-1]:
            if part not in node:
                node[part] = {}
            require(isinstance(node[part], dict), "source file overlaps a repository boundary")
            node = node[part]
        require(parts[-1] not in node, "ambiguous source repository path")
        node[parts[-1]] = (mode, oid)
    for entry in files:
        if "symlink" in entry:
            insert(entry["path"], "120000", entry["symlink"]["git_blob"])
        else:
            insert(entry["path"], "100755" if entry["executable"] else "100644", git_blobs[entry["path"]])
    for child in children:
        insert(child["path"], "160000", child["commit"])
    def encode(node):
        charge(budget, "entries", len(node))
        data = bytearray()
        for name, item in sorted(node.items(), key=lambda row: row[0].encode("utf-8") + (b"/" if isinstance(row[1], dict) else b"")):
            mode, oid = ("40000", encode(item)) if isinstance(item, dict) else item
            data.extend(mode.encode("ascii") + b" " + name.encode("utf-8") + b"\0" + bytes.fromhex(oid))
        return hashlib.sha1(("tree " + str(len(data)) + "\0").encode() + data).hexdigest()
    return encode(tree)

def verify_commit(raw, commit, tree):
    require(isinstance(commit, str) and re.fullmatch(r"[0-9a-f]{40}", commit) and commit != "0" * 40
            and isinstance(tree, str) and re.fullmatch(r"[0-9a-f]{40}", tree) and tree != "0" * 40,
            "invalid source commit or tree evidence")
    require(isinstance(raw, str) and 0 < len(raw) <= 4 * ((MAX_COMMIT_BYTES + 2) // 3), "invalid source commit object evidence")
    decoded = base64.b64decode(raw, validate=True)
    require(len(decoded) <= MAX_COMMIT_BYTES and base64.b64encode(decoded).decode("ascii") == raw,
            "noncanonical source commit object evidence")
    require(hashlib.sha1(("commit " + str(len(decoded)) + "\0").encode() + decoded).hexdigest() == commit
            and decoded.split(b"\n", 1)[0] == ("tree " + tree).encode("ascii"), "source commit evidence does not authenticate its tree")

def verify_repository(root, files, expected, git_blobs, identity, budget, depth=0, active=None, child=False):
    require(depth <= MAX_DEPTH, "source submodule nesting exceeds verification limit")
    charge(budget, "repositories")
    active = set() if active is None else active
    if child:
        require(isinstance(identity, dict) and set(identity) in (
            {"path", "commit", "tree", "commit_object"},
            {"path", "commit", "tree", "commit_object", "submodules"}), "invalid submodule evidence")
        commit, tree, raw = identity["commit"], identity["tree"], identity["commit_object"]
    else:
        commit, tree, raw = identity.get("git_sha"), identity.get("git_tree"), identity.get("git_commit_object")
    # Every repository must carry its commit authority, even an ordinary
    # primary or sibling with no children. Optional proof would let a forged
    # receipt erase gitlinks and replace the root tree with materialized files
    # while retaining the operator's selected commit and tag.
    verify_commit(raw, commit, tree)
    children = identity.get("submodules", [])
    require(isinstance(children, list) and ("submodules" not in identity or 0 < len(children) <= MAX_REPOSITORIES),
            "invalid source submodule set")
    require(isinstance(commit, str) and re.fullmatch(r"[0-9a-f]{40}", commit) and commit != "0" * 40
            and commit not in active, "cyclic or invalid source submodule ancestry")
    active.add(commit)
    try:
        names = []
        for proof in children:
            require(isinstance(proof, dict), "invalid submodule evidence")
            name = proof.get("path")
            safe_name(name)
            require(not any(name == prior or name.startswith(prior + "/") or prior.startswith(name + "/") for prior in names),
                    "ambiguous source submodule boundaries")
            names.append(name)
        require(names == sorted(names), "noncanonical source submodule order")
        def own(path):
            return not any(path.startswith(name + "/") for name in names)
        selected = [entry for entry in expected if own(entry["path"])]
        direct = [entry for entry in files if own(entry["path"])]
        hashes = {path: oid for path, oid in git_blobs.items() if own(path)}
        direct = verify_links(direct, selected, hashes)
        actual_tree = reconstructed_tree(direct, hashes, children, budget)
        require(isinstance(tree, str) and re.fullmatch(r"[0-9a-f]{40}", tree) and tree != "0" * 40
                and actual_tree == tree, "materialized source tree differs from its pinned Git tree")
        result = list(direct)
        for proof in children:
            prefix = proof["path"] + "/"
            subset = [{**entry, "path": entry["path"][len(prefix):]} for entry in files if entry["path"].startswith(prefix)]
            admitted = [{**entry, "path": entry["path"][len(prefix):]} for entry in expected if entry["path"].startswith(prefix)]
            child_hashes = {path[len(prefix):]: oid for path, oid in git_blobs.items() if path.startswith(prefix)}
            plain_directory(root / proof["path"])
            verified = verify_repository(root / proof["path"], subset, admitted, child_hashes, proof, budget, depth + 1, active, True)
            result.extend({**entry, "path": prefix + entry["path"]} for entry in verified)
        if child or children:
            expected_dirs = set()
            for name in [entry["path"] for entry in files] + [proof["path"] + "/" for proof in children]:
                parts = name.split("/")[:-1]
                for index in range(1, len(parts) + 1):
                    expected_dirs.add("/".join(parts[:index]))
            actual_dirs = {str((Path(directory) / name).relative_to(root).as_posix())
                           for directory, dirs, _ in os.walk(root, followlinks=False) for name in dirs}
            # Nested empty submodules have no file row. Their directory is
            # nevertheless authenticated by the recursive gitlink proof.
            def nested_directories(proofs, prefix=""):
                for proof in proofs:
                    path = prefix + proof["path"]
                    parts = path.split("/")
                    expected_dirs.update("/".join(parts[:index]) for index in range(1, len(parts) + 1))
                    nested_directories(proof.get("submodules", []), path + "/")
            nested_directories(children)
            require(actual_dirs == expected_dirs, "source submodule directory inventory changed")
        result.sort(key=lambda entry: entry["path"])
        require(result == expected, "source repository inventory differs from its receipt")
        return result
    finally:
        active.remove(commit)

def verify(root, evidence):
    require(isinstance(evidence, dict) and evidence.get("schema_version") == 1 and evidence.get("kind") == "dsr-xwin-source", "invalid source receipt")
    expected = evidence.get("files")
    require(isinstance(expected, list) and 0 < len(expected) <= MAX_ENTRIES
            and all(isinstance(entry, dict) for entry in expected), "invalid or oversized source file evidence")
    for entry in expected:
        safe_name(entry.get("path"))
    git_blobs = {}
    files = inventory(root, git_blobs)
    require(len(files) <= MAX_ENTRIES, "oversized source file inventory")
    budget = {}
    if "primary_path" in evidence:
        require(evidence["primary_path"] == "project", "invalid primary source layout")
        dependencies = evidence.get("dependencies")
        require(isinstance(dependencies, list) and 0 < len(dependencies) <= 32, "invalid pinned sibling set")
        names = []
        for dependency in dependencies:
            name = dependency["relative_path"]
            sibling_name(name)
            names.append(name)
            require(re.fullmatch(r"[0-9a-f]{40}", dependency["git_sha"]) and dependency["git_sha"] != "0" * 40, "invalid sibling revision")
            subset = [{**entry, "path": entry["path"][len(name) + 1:]} for entry in files if entry["path"].startswith(name + "/")]
            selected = [{**entry, "path": entry["path"][len(name) + 1:]} for entry in expected if entry["path"].startswith(name + "/")]
            hashes = {path[len(name) + 1:]: digest for path, digest in git_blobs.items() if path.startswith(name + "/")}
            subset = verify_repository(root / name, subset, selected, hashes, dependency, budget)
            require(subset and digest_files(subset) == dependency["snapshot_sha256"], "sibling source inventory differs from its pin")
        require(len({name.lower() for name in names}) == len(names), "ambiguous sibling names")
        require({p.name for p in root.iterdir()} == {"project", *names}, "source-set namespace differs from plan")
        primary = [{**entry, "path": entry["path"][8:]} for entry in files if entry["path"].startswith("project/")]
        selected = [{**entry, "path": entry["path"][8:]} for entry in expected if entry["path"].startswith("project/")]
        hashes = {path[8:]: digest for path, digest in git_blobs.items() if path.startswith("project/")}
        primary = verify_repository(root / "project", primary, selected, hashes, evidence, budget)
        require(primary and digest_files(primary) == evidence.get("primary_snapshot_sha256"), "primary source inventory differs from its pin")
        # Per-repository verification above prevents a link escaping its own
        # pin even when a different admitted sibling occupies that destination.
        require(files == [{key: value for key, value in entry.items() if key != "symlink"}
                          for entry in expected], "source snapshot changed during the build")
        files = expected
    else:
        require(not evidence.get("dependencies"), "sibling evidence requires a source-set layout")
        files = verify_repository(root, files, expected, git_blobs, evidence, budget)
    require(digest_files(files) == evidence.get("snapshot_sha256"), "source inventory digest mismatch")

try:
    mode = sys.argv[1]
    if mode == "native-archive-check":
        sys.exit(native_archive_check(*sys.argv[2:]))
    if mode == "native-export":
        native_export(*sys.argv[2:])
        sys.exit(0)
    if mode == "materialize-submodules":
        materialize_submodules(*sys.argv[2:])
        sys.exit(0)
    if mode == "acquire-submodules":
        acquire_submodules(*sys.argv[2:])
        sys.exit(0)
    if mode == "materialized-repositories":
        print(json.dumps(materialized_repositories(*sys.argv[2:]), sort_keys=True, separators=(",", ":")))
        sys.exit(0)
    if mode == "verify":
        root, receipt = map(Path, sys.argv[2:])
        verify(root, read_json(receipt))
        sys.exit(0)
    require(mode in ("snapshot", "snapshot-set"), "unknown source operation")
    project, commit, tag, repo, destination, receipt = sys.argv[2:8]
    root, receipt = Path(destination), Path(receipt)
    require(root.is_absolute() and root.parent.is_dir() and not root.exists() and not root.is_symlink(), "snapshot destination must be a new absolute directory")
    require(receipt.parent.is_dir() and not receipt.exists() and not receipt.is_symlink(), "source receipt destination already exists")
    require(not receipt.resolve().is_relative_to(root.resolve()), "receipt must live outside the source snapshot")
    budget = {}
    primary = inspect_project(project, commit, tag, repo, budget)
    siblings = []
    if mode == "snapshot-set":
        plan = read_json(Path(sys.argv[8]))
        require(isinstance(plan, list) and 0 < len(plan) <= 32, "expected 1..32 pinned sibling repositories")
        names, projects = set(), {primary["project"]}
        for entry in plan:
            require(isinstance(entry, dict) and set(entry) == {"relative_path", "local_path", "revision", "repo"}, "invalid sibling descriptor")
            name = entry["relative_path"]
            sibling_name(name)
            require(name.lower() not in names, "duplicate sibling destination")
            require(isinstance(entry["local_path"], str) and Path(entry["local_path"]).is_absolute(), "sibling checkout must be absolute")
            selected = inspect_project(entry["local_path"], entry["revision"], None, entry["repo"], budget)
            require(selected["project"] not in projects, "source checkout selected more than once")
            names.add(name.lower())
            projects.add(selected["project"])
            siblings.append((name, selected))
        # All checkout identities and Git trees are admitted before creating
        # the destination. No working-tree or .cargo files are copied later.
        root.mkdir(mode=0o700)
        evidence = write_snapshot(primary, root / "project")
        evidence["primary_snapshot_sha256"] = evidence["snapshot_sha256"]
        evidence["primary_path"] = "project"
        evidence["dependencies"] = []
        files = [{**entry, "path": "project/" + entry["path"]} for entry in evidence["files"]]
        for name, selected in sorted(siblings):
            sibling = write_snapshot(selected, root / name)
            files.extend({**entry, "path": name + "/" + entry["path"]} for entry in sibling["files"])
            evidence["dependencies"].append({"relative_path": name, **selected["identity"],
                                              "snapshot_sha256": sibling["snapshot_sha256"]})
        evidence["files"] = sorted(files, key=lambda entry: entry["path"])
        evidence["snapshot_sha256"] = digest_files(evidence["files"])
    else:
        evidence = write_snapshot(primary, root)
    verify(root, evidence)
    publish(receipt, evidence)
except SourceAcquisitionRequired:
    sys.exit(10)
except SourceAcquisitionFailure as error:
    print("[xwin-source] " + str(error), file=sys.stderr)
    sys.exit(error.status)
except (Rejected, OSError, ValueError, KeyError, TypeError, RecursionError, tarfile.TarError, subprocess.SubprocessError) as error:
    print("[xwin-source] " + str(error), file=sys.stderr)
    sys.exit(7 if sys.argv[1] == "verify" else 4)
PY
}

# Validate the selected binary and complete Cargo graph. Every local/path
# package must come from the primary snapshot or an explicitly pinned sibling.
# The optional seventh argument is the verified source-set receipt (or empty),
# never a filesystem allowlist. The eighth is a JSON array of requested binary
# names; the fourth argument optionally restricts all targets to one package.
# The ninth selects a Rust cdylib instead of binary targets.
# Unlisted/absolute path escapes remain errors. All selections share one graph.
# stdout is a small selection receipt; the full canonical graph stays in a file.
# Resolved remote source bytes are bound in the selection too. The runner's
# before/after selection comparison therefore gates changed dependencies even
# when Cargo reports the same graph, versions, features and source identifiers.
xwin_source_metadata() {
    (( $# >= 6 && $# <= 9 )) || return 4
    command -v python3 >/dev/null && command -v jq >/dev/null || return 3
    local selection selected_packages dependency_sources module_dir
    module_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || return 3
    # shellcheck source=src/cargo_sources.sh
    source "$module_dir/cargo_sources.sh" || return 3
    if [[ $# -ge 7 && -n "$7" ]]; then
        local boundary
        [[ -d "$2" && ! -L "$2" ]] || return 7
        boundary=$(cd "$2/.." && pwd -P) || return 7
        xwin_source_verify "$boundary" "$7" || return $?
    fi
    selection=$(python3 - "$@" <<'PY'
import hashlib
import json
from pathlib import Path
import re
import stat
import sys

try:
    input_file, root, binary, package, output_file, version = sys.argv[1:7]
    root = Path(root).resolve()
    def require(condition, message):
        if not condition:
            raise ValueError(message)
    def pairs(items):
        obj = {}
        for key, value in items:
            require(key not in obj, "duplicate Cargo metadata key")
            obj[key] = value
        return obj
    allowed = {root: ""}
    dependencies = []
    if len(sys.argv) >= 8 and sys.argv[7]:
        with open(sys.argv[7]) as stream:
            source = json.load(stream, object_pairs_hook=pairs)
        require(source.get("primary_path") == "project" and root.name == "project", "metadata requires the admitted primary layout")
        dependencies = source["dependencies"]
        for dependency in dependencies:
            allowed[root.parent / dependency["relative_path"]] = dependency["relative_path"]
    def local_file(name, primary_only=False):
        path = Path(name)
        matches = [base for base in allowed if path.is_absolute() and path.is_relative_to(base)]
        require(len(matches) == 1, "unbound local Cargo source: " + str(name))
        base = matches[0]
        require(not primary_only or base == root, "release binary must belong to the primary repository")
        current = base
        require(current.is_dir() and not current.is_symlink(), "linked Cargo source root")
        for part in path.relative_to(base).parts:
            require(part not in (".", ".."), "noncanonical Cargo source path")
            current /= part
            require(not current.is_symlink(), "linked Cargo source path")
        require(path.is_file() and stat.S_ISREG(path.stat().st_mode), "missing local Cargo source")
        relative = path.relative_to(base).as_posix()
        return relative if base == root else "../" + allowed[base] + "/" + relative
    with open(input_file) as stream:
        graph = json.load(stream, object_pairs_hook=pairs)
    require(graph.get("version") == 1 and isinstance(graph.get("resolve"), dict), "complete Cargo metadata v1 graph required")
    require(Path(graph["workspace_root"]).resolve() == root, "workspace escapes the committed snapshot")
    packages = graph["packages"]
    require(isinstance(packages, list) and packages, "empty Cargo package graph")
    ids = [p["id"] for p in packages]
    require(all(isinstance(i, str) and i for i in ids) and len(set(ids)) == len(ids), "ambiguous Cargo package IDs")
    members = graph["workspace_members"]
    require(isinstance(members, list) and members and len(set(members)) == len(members) and set(members) <= set(ids), "invalid Cargo workspace members")
    nodes = graph["resolve"]["nodes"]
    node_ids = [n["id"] for n in nodes]
    require(nodes and len(set(node_ids)) == len(node_ids) and set(node_ids) <= set(ids), "invalid resolved Cargo nodes")
    for node in nodes:
        require(set(node["dependencies"]) <= set(node_ids), "dependency missing from Cargo graph")
        require(set(d["pkg"] for d in node.get("deps", [])) <= set(node_ids), "dependency edge missing from Cargo graph")
    for p in packages:
        if p["source"] is None:
            local_file(p["manifest_path"])
            for target in p["targets"]:
                local_file(target["src_path"])
    defaults = graph.get("workspace_default_members", [graph["resolve"].get("root")])
    require(isinstance(defaults, list) and set(defaults) <= set(members), "invalid default workspace selection")
    binaries = json.loads(sys.argv[8]) if len(sys.argv) >= 9 else [binary]
    kind = sys.argv[9] if len(sys.argv) == 10 else "bin"
    require(kind in ("bin", "cdylib") and (kind == "bin" or binaries == [binary]), "invalid Cargo target selection")
    require(isinstance(binaries, list) and 1 <= len(binaries) <= 32 and all(
        isinstance(b, str) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]{0,127}", b)
        for b in binaries) and binaries[0] == binary and
        len({b.lower() for b in binaries}) == len(binaries), "invalid or colliding binary selection")
    selections = []
    for binary_name in binaries:
        candidates = []
        for p in packages:
            if p["id"] not in members or p["source"] is not None:
                continue
            # Every release binary is explicitly named. Resolve its provider
            # across workspace members; the build runner passes those exact
            # packages to Cargo. Default members only govern implicit builds
            # and must not hide a requested provider or a name collision.
            if package and p["name"] != package:
                continue
            for target in p["targets"]:
                kinds = target["kind"]
                library = "cdylib" in target.get("crate_types", []) and ("cdylib" in kinds or "lib" in kinds)
                if target["name"] == binary_name and (library if kind == "cdylib" else "bin" in kinds):
                    candidates.append((p, target))
        require(len(candidates) == 1, "binary/package selection is missing or ambiguous: " + binary_name)
        selected, target = candidates[0]
        require(selected["version"] == version, "Cargo package version differs from the release tag: " + selected["name"])
        selected_nodes = [n for n in nodes if n["id"] == selected["id"]]
        require(len(selected_nodes) == 1, "selected package missing from dependency resolution")
        require(set(target.get("required-features", [])) <= set(selected_nodes[0]["features"]), "selected binary requires inactive features")
        selections.append({"package_id": selected["id"], "package": selected["name"], "version": selected["version"],
                           "binary": binary_name, "manifest": local_file(selected["manifest_path"], primary_only=True),
                           "binary_source": local_file(target["src_path"], primary_only=True),
                           "features": sorted(selected_nodes[0]["features"])})
        if kind == "cdylib":
            selections[-1]["target_kind"] = kind
    reachable, pending = set(), [s["package_id"] for s in selections]
    by_id = {node["id"]: node for node in nodes}
    while pending:
        identity = pending.pop()
        if identity in reachable:
            continue
        reachable.add(identity)
        pending.extend(by_id[identity]["dependencies"])
    resolved_siblings = sorted({label for base, label in allowed.items() if label and any(
        p["id"] in reachable and p["source"] is None and Path(p["manifest_path"]).is_relative_to(base)
        for p in packages)})
    # Cargo documents package-array dependencies for ALL targets; only resolve
    # is platform-filtered. Retain both and compare the same canonical graph.
    graph["packages"] = sorted(packages, key=lambda p: p["id"])
    graph["workspace_members"] = sorted(members)
    if "workspace_default_members" in graph:
        graph["workspace_default_members"] = sorted(defaults)
    graph["resolve"]["nodes"] = sorted(nodes, key=lambda n: n["id"])
    for node in nodes:
        node["dependencies"] = sorted(node["dependencies"])
        node["features"] = sorted(node["features"])
        node["deps"] = sorted(node.get("deps", []), key=lambda d: (d["name"], d["pkg"]))
    encoded = (json.dumps(graph, sort_keys=True, separators=(",", ":")) + "\n").encode()
    with open(output_file, "xb") as stream:
        stream.write(encoded)
    print(json.dumps({**selections[0], "binaries": selections,
                      "metadata_sha256": hashlib.sha256(encoded).hexdigest(),
                      "source_dependencies": [{"relative_path": d["relative_path"], "git_sha": d["git_sha"]} for d in dependencies],
                      "resolved_siblings": resolved_siblings,
                      "resolved_packages": len(nodes)}))
except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
    print("[xwin-source] " + str(error), file=sys.stderr)
    sys.exit(7)
PY
    ) || return $?
    selected_packages=$(jq -ce '[.binaries[].package_id]|unique' <<< "$selection") || return 7
    # Read the admitted canonical graph, not a second observation of mutable
    # raw metadata. Inventories stay in files (potentially larger than argv).
    # Their stable summaries omit phase-specific paths so equal sources compare
    # equally and are retained in build_environments[].cargo_metadata.
    # The committed workspace lock is the authority, not whichever bytes
    # happened to be cached before the first observation. The release runner
    # verifies this workspace snapshot before compilation and after it; that
    # is also the distinct authority for in-workspace vendored sources.
    dependency_sources=$(cargo_sources_capture "$5" "$selected_packages" \
        "$5.dependency-sources.json" "$2/Cargo.lock") || return $?
    # Embed the full inventory in the already protected canonical metadata:
    # the runner holds this file's hash across compilation. A sidecar alone
    # could be changed while the small selection receipt stayed intact.
    python3 -I - "$5" "$selection" "$dependency_sources" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile

try:
    path = Path(sys.argv[1])
    selection, summary = map(json.loads, sys.argv[2:])
    with open(str(path) + ".dependency-sources.json", "rb") as stream:
        sources = stream.read()
    if hashlib.sha256(sources).hexdigest() != summary["sha256"]:
        raise ValueError("dependency source inventory changed before metadata admission")
    with path.open("rb") as stream:
        original = stream.read()
    if hashlib.sha256(original).hexdigest() != selection["metadata_sha256"]:
        raise ValueError("canonical metadata changed before dependency admission")
    graph = json.loads(original)
    if "dsr_dependency_sources" in graph:
        raise ValueError("Cargo metadata contains reserved DSR evidence")
    graph["dsr_dependency_sources"] = json.loads(sources)
    encoded = (json.dumps(graph, sort_keys=True, separators=(",", ":")) + "\n").encode()
    fd, temporary = tempfile.mkstemp(prefix=".metadata-sources-", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(encoded)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
    selection["metadata_sha256"] = hashlib.sha256(encoded).hexdigest()
    # Bind this outer summary to the final graph already held by the runner.
    # The inventory embedded above remains unchanged, avoiding a hash cycle.
    summary["metadata_sha256"] = selection["metadata_sha256"]
    selection["dependency_sources"] = summary
    print(json.dumps(selection))
except (OSError, ValueError, KeyError, TypeError) as error:
    print("[xwin-source] " + str(error), file=sys.stderr)
    sys.exit(7)
PY
}
