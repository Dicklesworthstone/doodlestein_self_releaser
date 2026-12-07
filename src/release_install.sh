#!/usr/bin/env bash
# Install explicitly selected executables and runtime data from signed bytes.
# One managed current symlink activates a complete generation; no payload runs.
_RELEASE_INSTALL_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=src/platforms.sh
source "$_RELEASE_INSTALL_DIR/platforms.sh" || { return 3 2>/dev/null || exit 3; }

_release_install_execute() {
    command -v python3 >/dev/null || return 3
    exec python3 - "$_RELEASE_INSTALL_DIR" "$(dsr_platform_pattern)" "$@" <<'PY'
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import signal
import stat
import struct
import subprocess
import sys
import tempfile

PLATFORM_PATTERN = sys.argv.pop(2)


class Failure(Exception):
    def __init__(self, message, code=7):
        super().__init__(message)
        self.code = code


def need(condition, message, code=7):
    if not condition:
        raise Failure(message, code)


def canonical(value):
    return (json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=True) + "\n").encode()


def pairs(items):
    result = {}
    for key, value in items:
        need(key not in result, "duplicate JSON key: " + key, 4)
        result[key] = value
    return result


def plain(value, kind=None):
    value = str(value)
    need(value.startswith("/") and value != "/" and
         all(p not in ("", ".", "..") for p in value[1:].split("/")) and
         not any(ord(c) < 32 or ord(c) == 127 or c == "\\" for c in value), "noncanonical absolute path", 4)
    path = Path(value)
    for ancestor in [*reversed(path.parents), path]:
        need(not ancestor.is_symlink(), "symlink in selected path: " + str(ancestor))
        if ancestor != path and ancestor.exists():
            need(ancestor.is_dir(), "non-directory path component")
    if kind:
        need(path.is_file() if kind == "file" else path.is_dir(), "missing " + kind + ": " + value)
    return path


def digest(path):
    plain(path, "file")
    h = hashlib.sha256()
    with path.open("rb") as f:
        before = os.fstat(f.fileno())
        for block in iter(lambda: f.read(1048576), b""):
            h.update(block)
        after = os.fstat(f.fileno())
    need((before.st_ino, before.st_size, before.st_mtime_ns, before.st_ctime_ns) ==
         (after.st_ino, after.st_size, after.st_mtime_ns, after.st_ctime_ns), "file changed during hashing")
    return h.hexdigest()


def load(path, limit=67108864):
    plain(path, "file")
    need(path.stat().st_size <= limit, "JSON input exceeds size limit", 4)
    with path.open(encoding="utf-8") as f:
        return json.load(f, object_pairs_hook=pairs,
                         parse_constant=lambda s: (_ for _ in ()).throw(Failure("non-finite JSON number", 4)))


def write(path, value):
    with path.open("xb") as f:
        f.write(canonical(value))
        f.flush()
        os.fsync(f.fileno())


def copy_pinned(source, dest, expected, mode=0o400):
    plain(source, "file")
    h = hashlib.sha256()
    fd = os.open(source, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(fd, "rb") as incoming, dest.open("xb") as outgoing:
        before = os.fstat(incoming.fileno())
        need(stat.S_ISREG(before.st_mode), "source is not a regular file")
        for block in iter(lambda: incoming.read(1048576), b""):
            outgoing.write(block)
            h.update(block)
        after = os.fstat(incoming.fileno())
        need((before.st_ino, before.st_size, before.st_mtime_ns, before.st_ctime_ns) ==
             (after.st_ino, after.st_size, after.st_mtime_ns, after.st_ctime_ns), "source changed during copy")
        outgoing.flush()
        os.fsync(outgoing.fileno())
    need(h.hexdigest() == expected, "copied bytes differ from authenticated selection")
    dest.chmod(mode)


def name(value):
    return isinstance(value, str) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._+-]{0,127}", value) is not None and ".." not in value


def member(value):
    return isinstance(value, str) and len(value) <= 1024 and all(name(p) for p in value.split("/"))


def elf_interpreter(executable):
    # Read only the running interpreter's bounded ELF headers. Do not execute
    # ldd, scan unrelated installed loaders, or inspect a downloaded payload.
    with open(executable, "rb") as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode):
            return None
        ident = stream.read(16)
        if len(ident) != 16 or ident[:4] != b"\x7fELF" or ident[4] not in (1, 2) or ident[5] not in (1, 2):
            return None
        endian = "<" if ident[5] == 1 else ">"
        header_format = endian + ("HHIIIIIHHHHHH" if ident[4] == 1 else "HHIQQQIHHHHHH")
        header = struct.unpack(header_format, stream.read(struct.calcsize(header_format)))
        offset, width, count = header[4], header[8], header[9]
        program_format = endian + ("IIIIIIII" if ident[4] == 1 else "IIQQQQQQ")
        if width != struct.calcsize(program_format) or not 0 < count <= 256 or offset + width * count > info.st_size:
            return None
        selected = None
        for index in range(count):
            stream.seek(offset + index * width)
            entry = struct.unpack(program_format, stream.read(width))
            if entry[0] != 3:  # PT_INTERP
                continue
            if selected is not None:
                return None
            start, size = (entry[1], entry[4]) if ident[4] == 1 else (entry[2], entry[5])
            if not 2 <= size <= 4096 or start + size > info.st_size:
                return None
            stream.seek(start)
            value = stream.read(size)
            if len(value) != size or not value.endswith(b"\0") or b"\0" in value[:-1]:
                return None
            selected = value[:-1].decode("utf-8")
            if not selected.startswith("/") or any(ord(c) < 32 or ord(c) == 127 for c in selected):
                return None
        after = os.fstat(stream.fileno())
        if (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns) != (
                after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns, after.st_ctime_ns):
            return None
        return selected


def installation_host():
    operating_system = {"Linux": "linux", "Darwin": "darwin", "FreeBSD": "freebsd"}.get(platform.system())
    architecture = {"x86_64": "amd64", "amd64": "amd64", "aarch64": "arm64", "arm64": "arm64", "i386": "386", "i686": "386",
                    "armv7": "armv7", "armv7l": "armv7", "armv7hl": "armv7"}.get(platform.machine().lower())
    target = str(operating_system) + "/" + str(architecture)
    need(re.fullmatch(PLATFORM_PATTERN, target), "unsupported installation host", 3)
    libc, evidence = None, None
    if operating_system == "linux":
        libc = "unknown"
        try:
            version = os.confstr("CS_GNU_LIBC_VERSION")
        except (AttributeError, ValueError, OSError):
            version = None
        if isinstance(version, str) and re.fullmatch(r"glibc [0-9]+(?:\.[0-9]+)+", version):
            libc, evidence = "gnu", dict(method="confstr", value=version)
        else:
            try:
                # /proc identifies this running executable even if Python was
                # launched through a virtualenv or its pathname was renamed.
                executable = "/proc/self/exe" if Path("/proc/self/exe").is_file() else sys.executable
                interpreter = elf_interpreter(executable)
            except (OSError, ValueError, struct.error, UnicodeError):
                interpreter = None
            if interpreter is not None and re.fullmatch(r"ld-musl-[A-Za-z0-9_-]+\.so\.1", Path(interpreter).name):
                libc, evidence = "musl", dict(method="elf-interpreter", value=interpreter)
    return dict(kind="dsr-install-host", target=target, libc=libc, libc_evidence=evidence, authenticated=False)


def data_directories(files):
    # This also defines the entire permitted directory namespace. Empty or
    # undeclared directories are never part of an installed generation.
    children = {}
    for item in files:
        parts = item["path"].split("/")
        for i in range(1, len(parts)):
            children.setdefault("/".join(parts[:i]), set()).add(parts[i])
    return children


def runtime_target_matches(item, asset_target, platform_target):
    return asset_target == platform_target or (asset_target == "additional" and item["path"].startswith("share/"))


def runtime_file_mode(item):
    return 0o755 if item["path"].startswith("libexec/") else 0o644


def check_compiler_matrix(selected, assets, *, contract=False):
    platform_assets = [a for a in assets.values() if a["target"] == selected["target"]]
    variants = {a.get("target_triple") for a in platform_assets}
    if not contract:
        need(all("target_triple" not in a or name(a["target_triple"]) for a in platform_assets),
             "signed payload has an invalid compiler identity", 4)
    runtime = selected.get("files", []) + selected.get("trees", [])
    if not selected["executables"] and all(
            assets.get(item["artifact"], {}).get("target") == "additional" for item in runtime):
        # Shared data needs no libc choice. The destination platform and any
        # explicitly requested variant must still belong to this release.
        need(variants, "shared data recipe platform is absent from the release matrix", 4)
        need("target_triple" not in selected or selected["target_triple"] in variants or
             (contract and None in variants), "shared data recipe compiler is absent from the release matrix", 4)
    else:
        need(len(variants) <= 1 or "target_triple" in selected,
             "contract compiler matrix requires an explicit recipe target_triple" if contract else
             "multiple or mixed signed compiler identities require recipe target_triple", 4)


def check_runtime_paths(items):
    destinations = {}
    for item in items:
        parts = item["path"].split("/")
        for i in range(1, len(parts) + 1):
            path = "/".join(parts[:i])
            kind = "leaf" if i == len(parts) else "dir"
            previous = destinations.get(path.casefold())
            need(previous is None or (kind == "dir" and previous == (path, kind)),
                 "colliding runtime file destinations: " + item["path"], 4)
            destinations[path.casefold()] = (path, kind)


def expand_data_trees(selected, extracted):
    files = list(selected.get("files", []))
    visited = 0
    for tree in selected.get("trees", []):
        archive = extracted[tree["artifact"]]
        root = plain(archive / tree["member"], "dir")
        start = len(files)
        pending = [root]
        while pending:
            with os.scandir(plain(pending.pop(), "dir")) as entries:
                for entry in entries:
                    visited += 1
                    need(visited <= 32768, "runtime trees exceed 32768 entries", 4)
                    source = Path(entry.path)
                    suffix = source.relative_to(root).as_posix()
                    destination = tree["path"] + "/" + suffix
                    archive_member = tree["member"] + "/" + suffix
                    need(member(destination) and member(archive_member), "invalid runtime tree entry: " + suffix, 4)
                    if entry.is_dir(follow_symlinks=False):
                        pending.append(source)
                    else:
                        need(entry.is_file(follow_symlinks=False), "runtime tree entry is not a regular file: " + suffix)
                        need(len(files) < 4096, "runtime selection exceeds 4096 files", 4)
                        files.append(dict(path=destination, artifact=tree["artifact"], member=archive_member))
        need(len(files) > start, "selected runtime tree contains no files: " + tree["member"], 4)
    check_runtime_paths(files)
    return sorted(files, key=lambda item: item["path"])


def recipe(value, contract=None):
    fields = {"schema_version", "target", "executables"}
    need(isinstance(value, dict) and fields <= set(value) <= fields | {"target_triple", "files", "trees"} and
         type(value["schema_version"]) is int and value["schema_version"] == 1 and
         isinstance(value["target"], str) and re.fullmatch(PLATFORM_PATTERN, value["target"]) and
         not value["target"].startswith("windows/") and
         isinstance(value["executables"], list) and len(value["executables"]) <= 64, "invalid installation recipe", 4)
    if "target_triple" in value:
        need(name(value["target_triple"]), "invalid installation compiler target", 4)
    for item in value["executables"]:
        need(isinstance(item, dict) and {"name", "artifact"} <= set(item) <= {"name", "artifact", "member"} and
             name(item["name"]) and name(item["artifact"]) and
             ("member" not in item or member(item["member"])), "invalid executable selection", 4)
    need(len({e["name"].lower() for e in value["executables"]}) == len(value["executables"]), "colliding executable names", 4)
    if "files" in value:
        need(isinstance(value["files"], list) and len(value["files"]) <= 256, "invalid runtime file selections", 4)
        for item in value["files"]:
            need(isinstance(item, dict) and {"path", "artifact"} <= set(item) <= {"path", "artifact", "member"} and
                 member(item["path"]) and item["path"].startswith(("share/", "lib/", "libexec/")) and name(item["artifact"]) and
                 ("member" not in item or member(item["member"])), "invalid runtime file selection", 4)
        if value["files"]:
            value["files"].sort(key=lambda item: item["path"])
        else:
            # An explicitly empty data selection is the existing executable-
            # only recipe, including its canonical receipt and generation ID.
            del value["files"]
    if "trees" in value:
        need(isinstance(value["trees"], list) and len(value["trees"]) <= 64, "invalid runtime tree selections", 4)
        for item in value["trees"]:
            need(isinstance(item, dict) and set(item) == {"path", "artifact", "member"} and
                 member(item["path"]) and (item["path"] in ("lib", "libexec") or
                                          item["path"].startswith(("share/", "lib/", "libexec/"))) and
                 name(item["artifact"]) and member(item["member"]), "invalid runtime tree selection", 4)
        if value["trees"]:
            value["trees"].sort(key=lambda item: item["path"])
        else:
            del value["trees"]
    need(value["executables"] or value.get("files") or value.get("trees"),
         "installation recipe selects no executables or runtime files", 4)
    # Reserve each whole destination tree before consulting archive contents.
    check_runtime_paths(value.get("files", []) + value.get("trees", []))
    if contract is not None:
        # Independent output policy is checked before network acquisition. It
        # cannot authenticate bytes; the complete signed snapshot still must.
        assets = {a["name"]: a for a in contract["required_assets"]}
        check_compiler_matrix(value, assets, contract=True)
        for item in value["executables"]:
            asset = assets.get(item["artifact"])
            need(asset is not None and asset["target"] == value["target"] and
                 ((asset["archive_format"] in ("binary", "none")) == ("member" not in item)),
                 "recipe executable differs from the independent asset contract", 4)
            need("target_triple" not in value or "target_triple" not in asset or
                 value["target_triple"] == asset["target_triple"],
                 "recipe compiler differs from the independent asset contract", 4)
        for item in value.get("files", []) + value.get("trees", []):
            asset = assets.get(item["artifact"])
            need(asset is not None and runtime_target_matches(item, asset["target"], value["target"]) and
                 ((asset["archive_format"] in ("binary", "none")) == ("member" not in item)),
                 "recipe runtime file differs from the independent asset contract", 4)
            need(asset["target"] == "additional" or "target_triple" not in value or "target_triple" not in asset or
                 value["target_triple"] == asset["target_triple"],
                 "runtime file compiler differs from the independent asset contract", 4)
    value["executables"].sort(key=lambda e: e["name"])
    return value


def interrupt(signum, frame):
    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, signal.SIG_IGN)
    raise Failure("installation interrupted", 5)


for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
    signal.signal(sig, interrupt)

module = Path(sys.argv[1])
lockfd = None
activated = False


def helper(command, work, network=False):
    environment = os.environ.copy()
    for key in list(environment):
        if key.startswith("BASH_FUNC_") or key in ("BASH_ENV", "ENV", "TAR_OPTIONS", "GZIP", "XZ_OPT", "XZ_DEFAULTS",
            "ZIPOPT", "UNZIP", "UNZIPOPT", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN") or (
            not network and key in ("DSR_GH_TOKEN", "GH_TOKEN", "GITHUB_TOKEN")):
            environment.pop(key)
    environment.update(LC_ALL="C", TZ="UTC", COPYFILE_DISABLE="1")
    with (work / "helper.stderr").open("wb") as error:
        proc = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=error,
                                env=environment, start_new_session=True, pass_fds=(() if lockfd is None else (lockfd,)))
        try:
            output, _ = proc.communicate(timeout=getattr(args, "timeout", 30))
            need(proc.returncode == 0, "verification/archive helper failed (exit %s)" % proc.returncode,
                 proc.returncode if 0 < proc.returncode < 256 else 5)
            return output
        except subprocess.TimeoutExpired:
            raise Failure("verification/archive helper timed out", 5)
        finally:
            if proc.poll() is None:
                try:
                    os.killpg(proc.pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    pass
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            proc.wait()


def describe_contract(file, targets, work):
    response = helper(["bash", str(module / "slsa_remote.sh"), "describe-contract",
                       "--release-contract", str(file), "--targets", targets], work)
    record = json.loads(response, object_pairs_hook=pairs)
    need(isinstance(record, dict) and record.get("kind") == "dsr-slsa-release-contract" and
         record.get("authenticated") is False and isinstance(record.get("contract"), dict) and
         record.get("input_sha256") == digest(file) and
         record.get("contract_sha256") == hashlib.sha256(canonical(record["contract"])).hexdigest(),
         "invalid release contract normalization result")
    return record


def verify_generation(directory, expected):
    plain(directory, "dir")
    files = expected.get("files", [])
    namespace = {"bin", "receipt.json", "release.intoto.jsonl", "release.intoto.jsonl.minisig"}
    namespace.update(item["path"].split("/", 1)[0] for item in files)
    need({p.name for p in directory.iterdir()} == namespace,
         "generation namespace changed")
    retained_receipt = plain(directory / "receipt.json", "file")
    need(retained_receipt.stat().st_nlink == 1 and load(retained_receipt) == expected,
         "generation receipt differs from authenticated selection")
    for file, pin in (("release.intoto.jsonl", expected["statement_sha256"]),
                      ("release.intoto.jsonl.minisig", expected["signature_sha256"])):
        proof = plain(directory / file, "file")
        need(proof.stat().st_nlink == 1 and digest(proof) == pin, "retained generation proof changed")
    binaries = plain(directory / "bin", "dir")
    need({p.name for p in binaries.iterdir()} == {e["name"] for e in expected["executables"]}, "installed executable set changed")
    for item in expected["executables"]:
        file = plain(binaries / item["name"], "file")
        need(file.stat().st_nlink == 1 and digest(file) == item["sha256"] and file.stat().st_size == item["size_bytes"] and
             stat.S_IMODE(file.stat().st_mode) == 0o755, "installed executable changed: " + item["name"])
    for path, children in data_directories(files).items():
        folder = plain(directory / path, "dir")
        need(stat.S_IMODE(folder.stat().st_mode) == 0o755 and
             {p.name for p in folder.iterdir()} == children, "installed runtime directory changed: " + path)
    for item in files:
        file = plain(directory / item["path"], "file")
        observed = file.stat()
        need(observed.st_nlink == 1 and stat.S_IMODE(observed.st_mode) == runtime_file_mode(item) and
             observed.st_size == item["size_bytes"] and digest(file) == item["sha256"],
             "installed runtime file changed: " + item["path"])


def current_selection(prefix, owner):
    current = prefix / "current"
    if not current.exists() and not current.is_symlink():
        return None
    need(current.is_symlink(), "refusing unmanaged current entry", 2)
    target = os.readlink(current)
    need(re.fullmatch(r"generations/[0-9a-f]{64}", target), "current link escapes managed generations", 2)
    directory = plain(prefix / target, "dir")
    old = load(directory / "receipt.json")
    need(isinstance(old, dict) and old.get("kind") == "dsr-authenticated-install-generation" and
         old.get("repository") == owner["repository"] and old.get("target") == owner["target"], "current is not this installation", 2)
    observed = current.lstat()
    return target, observed.st_dev, observed.st_ino


def lock_installation(prefix):
    global lockfd
    path = plain(str(prefix) + ".lock")
    lockfd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    need(stat.S_ISREG(os.fstat(lockfd).st_mode), "invalid installation lock", 2)
    try:
        fcntl.flock(lockfd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        raise Failure("installation already active", 2)


def activate_generation(prefix, owner, before, desired, work):
    global activated
    held = os.fstat(lockfd)
    named = plain(str(prefix) + ".lock", "file").stat()
    need((held.st_dev, held.st_ino) == (named.st_dev, named.st_ino) and
         load(prefix / "installation.json") == owner and current_selection(prefix, owner) == before,
         "installation state changed before activation", 2)
    if before is None or before[0] != desired:
        os.symlink(desired, work / "current")
        # A handled signal after the switch must report the committed state.
        previous_mask = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTERM, signal.SIGINT, signal.SIGHUP})
        try:
            os.replace(work / "current", prefix / "current")
            activated = True
        finally:
            signal.pthread_sigmask(signal.SIG_SETMASK, previous_mask)
    need(os.readlink(prefix / "current") == desired, "installation pointer changed after activation")


def rollback_retained(args):
    need(re.fullmatch(r"[0-9a-f]{64}", args.generation) and 1 <= args.timeout <= 86400,
         "expected a generation SHA-256 and timeout from 1 to 86400 seconds", 4)
    prefix, public = plain(args.prefix, "dir"), plain(args.public_key, "file")
    need(public.stat().st_size <= 8192, "public key exceeds size limit", 4)
    selected_inputs = {"trusted.pub": public}
    if args.recipe is not None:
        selected_inputs["recipe.json"] = plain(args.recipe, "file")
    if args.release_contract is not None:
        need(args.targets is not None, "rollback contract requires the selected target matrix", 4)
        selected_inputs["contract.json"] = plain(args.release_contract, "file")
    input_pins = {}
    for label, path in selected_inputs.items():
        need(prefix not in path.parents and path != Path(str(prefix) + ".lock") and path.stat().st_size <= 1048576,
             "rollback trust inputs must be small files outside the prefix and lock", 4)
        input_pins[label] = digest(path)
    owner = dict(schema_version=1, kind="dsr-release-install-root", repository=args.repo,
                 target=installation_host()["target"])
    os.umask(0o077)
    need(load(prefix / "installation.json") == owner, "prefix belongs to a different installation", 2)
    if not args.dry_run:
        lock_installation(prefix)
    need({p.name for p in prefix.iterdir()} == {"installation.json", "generations", "current"},
         "unmanaged or incomplete installation prefix", 2)
    before = current_selection(prefix, owner)
    need(before is not None, "rollback requires an active installation", 2)
    desired = "generations/" + args.generation
    directory = plain(prefix / desired, "dir")
    receipt_path = directory / "receipt.json"
    receipt = load(receipt_path)
    # Only an independently saved digest from a successful install authenticates
    # the member hashes in this receipt. The publisher signed archive bytes.
    need(isinstance(receipt, dict) and digest(receipt_path) == args.generation and
         hashlib.sha256(canonical(receipt)).hexdigest() == args.generation,
         "retained receipt differs from the selected generation")
    need(receipt.get("schema_version") == 1 and receipt.get("kind") == "dsr-authenticated-install-generation" and
         receipt.get("repository") == args.repo and receipt.get("target") == owner["target"],
         "selected generation belongs to a different installation", 2)
    selected = recipe(receipt["recipe"], receipt.get("release_contract"))
    need(selected["target"] == owner["target"] and
         [e["name"] for e in receipt["executables"]] == [e["name"] for e in selected["executables"]] and
         all(member(e["path"]) and e["path"].startswith(("share/", "lib/", "libexec/")) for e in receipt.get("files", [])),
         "invalid retained generation paths")
    with tempfile.TemporaryDirectory(prefix=".dsr-rollback-", dir=prefix.parent) as temporary:
        work = Path(temporary)
        for label, path in selected_inputs.items():
            copy_pinned(path, work / label, input_pins[label])
        for field, actual in (("tag", "tag"), ("sha", "source_sha"), ("builder", "builder"),
                              ("statement_sha256", "statement_sha256"), ("manifest_sha256", "build_manifest_sha256"),
                              ("invocation_id", "invocation_id")):
            value = getattr(args, field)
            need(value is None or value == receipt[actual], "generation differs from selected " + field)
        if args.recipe is not None:
            need(recipe(load(work / "recipe.json"), receipt.get("release_contract")) == selected,
                 "generation differs from selected installation recipe")
        if args.release_contract is not None:
            record = describe_contract(work / "contract.json", args.targets, work)
            need(record["contract_sha256"] == receipt.get("release_contract_sha256") and
                 record["contract"] == receipt.get("release_contract"), "generation differs from selected release contract")
        tokens = (work / "trusted.pub").read_text().splitlines()
        need(len(tokens) >= 2 and tokens[1] == receipt["public_key"], "generation used a different signing key")
        copy_pinned(directory / "release.intoto.jsonl", work / "statement", receipt["statement_sha256"])
        copy_pinned(directory / "release.intoto.jsonl.minisig", work / "signature", receipt["signature_sha256"])
        targets = load(work / "statement")["predicate"]["buildDefinition"]["externalParameters"]["targets"]
        if args.targets is not None:
            need(sorted(args.targets.split(",")) == sorted(targets), "generation differs from selected target matrix")
        policy = dict(repo=args.repo, tag=receipt["tag"], source_sha=receipt["source_sha"], builder=receipt["builder"],
                      invocation_id=receipt["invocation_id"], manifest_sha256=receipt["build_manifest_sha256"],
                      targets=sorted(targets))
        if "release_contract" in receipt:
            policy["release_contract"] = receipt["release_contract"]
        write(work / "policy", policy)
        helper(["bash", "-c", 'source "$1/slsa_remote.sh" && _slr_require local && _slr_policy "$2/statement" "$2/signature" "$2/trusted.pub" "$2/policy"',
                "_", str(module), str(work)], work)
        verify_generation(directory, receipt)
        need(all(digest(path) == input_pins[label] for label, path in selected_inputs.items()) and
             digest(receipt_path) == args.generation, "selected trust policy or generation receipt changed before activation")
        if not args.dry_run:
            activate_generation(prefix, owner, before, desired, work)
    return dict(kind="dsr-release-install", status="planned" if args.dry_run else "installed", exit_code=0,
                verification="pinned-retained-generation", authenticated=True, remote_current=False, prefix=str(prefix),
                generation=args.generation, previous_generation=before[0].split("/")[1], tag=receipt["tag"],
                source_sha=receipt["source_sha"], statement_sha256=receipt["statement_sha256"],
                bin_dir=str(prefix / "current/bin"), generation_bin_dir=str(directory / "bin"),
                dry_run=args.dry_run, activated=activated)


try:
    class Parser(argparse.ArgumentParser):
        def error(self, message):
            raise Failure(message, 4)
    if sys.argv[2:3] == ["rollback"]:
        parser = Parser(description="Reactivate a retained installation using a generation SHA-256 saved independently at install time.", allow_abbrev=False)
        for flag in ("prefix", "repo", "generation", "public-key"):
            parser.add_argument("--" + flag, required=True)
        for flag in ("recipe", "tag", "sha", "builder", "targets", "release-contract", "statement-sha256",
                     "manifest-sha256", "invocation-id"):
            parser.add_argument("--" + flag)
        parser.add_argument("--dry-run", action="store_true")
        parser.add_argument("--timeout", type=int, default=900)
        flags = [a.split("=", 1)[0] for a in sys.argv[3:] if a.startswith("--")]
        need(len(flags) == len(set(flags)), "duplicate rollback option", 4)
        args = parser.parse_args(sys.argv[3:])
        print(canonical(rollback_retained(args)).decode(), end="")
        sys.exit(0)
    if sys.argv[2:3] == ["describe-host"]:
        parser = Parser(description="Describe the installation platform and running Linux C library; no writes or network.", allow_abbrev=False)
        parser.parse_args(sys.argv[3:])
        print(canonical(installation_host()).decode(), end="")
        sys.exit(0)
    if sys.argv[2:3] == ["describe-recipe"]:
        parser = Parser(description="Validate and normalize an installation recipe; no authentication or writes.", allow_abbrev=False)
        parser.add_argument("--recipe", required=True)
        parser.add_argument("--release-contract")
        parser.add_argument("--targets")
        flags = [a.split("=", 1)[0] for a in sys.argv[3:] if a.startswith("--")]
        need(len(flags) == len(set(flags)), "duplicate recipe option", 4)
        args = parser.parse_args(sys.argv[3:])
        selected = recipe(load(plain(args.recipe, "file"), 1048576))
        need((args.release_contract is None) == (args.targets is None),
             "recipe contract validation requires both --release-contract and --targets", 4)
        if args.release_contract is not None:
            with tempfile.TemporaryDirectory(prefix="dsr-install-recipe-") as temporary:
                record = describe_contract(plain(args.release_contract, "file"), args.targets, Path(temporary))
                selected = recipe(selected, record["contract"])
        print(canonical(dict(kind="dsr-install-recipe", recipe=selected, authenticated=False)).decode(), end="")
        sys.exit(0)
    parser = Parser(description="Authenticate and install a complete executable set; never execute payloads.",
                    epilog="Recipe target_triple selects one signed compiler variant for every executable. "
                           "It is required when a platform has multiple or mixed compiler identities. "
                           "Generate a standalone pinned installer with: generate-installer --policy FILE --public-key FILE --output FILE",
                    allow_abbrev=False)
    origin = parser.add_mutually_exclusive_group(required=True)
    origin.add_argument("--snapshot", help="Use a complete local snapshot without network access")
    origin.add_argument("--fetch", action="store_true", help="Fetch an exact signed release into private staging before installation")
    parser.add_argument("--allow-draft", action="store_true", help="With --fetch: permit an authenticated draft release")
    for flag in ("recipe", "prefix", "repo", "tag", "sha", "builder", "targets", "public-key"):
        parser.add_argument("--" + flag, required=True)
    for flag in ("statement-sha256", "manifest-sha256", "invocation-id"):
        parser.add_argument("--" + flag)
    parser.add_argument("--release-contract", help="Independent exact asset/variant policy for the complete signed release")
    parser.add_argument("--replace", action="store_true", help="Permit switching an existing managed installation")
    parser.add_argument("--dry-run", action="store_true", help="Authenticate and extract without changing installation state")
    parser.add_argument("--timeout", type=int, default=900, help="Per verification/extraction helper timeout, 1..86400 seconds")
    parser.add_argument("--download-jobs", type=int, help="With --fetch: concurrent payload downloads, 1..32 (default: 1)")
    parser.add_argument("--download-cache", help="With --fetch: retain and resume this exact snapshot path, including during --dry-run")
    flags = [a.split("=", 1)[0] for a in sys.argv[2:] if a.startswith("--")]
    need(len(flags) == len(set(flags)), "duplicate installation option", 4)
    args = parser.parse_args(sys.argv[2:])
    need(1 <= args.timeout <= 86400, "timeout must be 1..86400", 4)
    need(not args.allow_draft or args.fetch, "--allow-draft requires --fetch", 4)
    if args.download_jobs is not None:
        need(args.fetch, "--download-jobs requires --fetch", 4)
        need(1 <= args.download_jobs <= 32, "download jobs must be 1..32", 4)
    need(args.download_cache is None or args.fetch, "--download-cache requires --fetch", 4)
    snapshot = None if args.fetch else plain(args.snapshot, "dir")
    download_cache = None if args.download_cache is None else plain(args.download_cache)
    recipe_file = plain(args.recipe, "file")
    public = plain(args.public_key, "file")
    contract_file = None if args.release_contract is None else plain(args.release_contract, "file")
    prefix = plain(args.prefix)
    plain(prefix.parent, "dir")
    input_paths = (recipe_file, public, *(() if snapshot is None else (snapshot,)),
                   *(() if contract_file is None else (contract_file,)))
    for input_path in input_paths:
        need(prefix != input_path and prefix not in input_path.parents and input_path not in prefix.parents,
             "installation prefix overlaps selected inputs", 4)
    if download_cache is not None:
        plain(download_cache.parent, "dir")
        # The fetch engine owns all three persistent names. Check the entire
        # namespace before it creates a lock or retains any downloaded bytes.
        # A cache is one exact release selection, never an input to repair.
        cache_paths = (download_cache, plain(str(download_cache) + ".partial"), plain(str(download_cache) + ".lock"))
        protected_paths = (prefix, plain(str(prefix) + ".lock"), *input_paths)
        for cache_path in cache_paths:
            for protected in protected_paths:
                need(cache_path != protected and cache_path not in protected.parents and protected not in cache_path.parents,
                     "download cache overlaps installation state or selected inputs", 4)
    selected = recipe(load(recipe_file, 1048576))
    recipe_pin = digest(recipe_file)
    key_pin = digest(public)
    contract_pin = None
    if contract_file is not None:
        need(contract_file.stat().st_size <= 1048576, "release contract exceeds size limit", 4)
        contract_pin = digest(contract_file)
    need(public.stat().st_size <= 8192, "public key exceeds size limit", 4)
    host = installation_host()
    need(selected["target"] == host["target"], "recipe target is not the installation host", 4)
    for executable in ("bash", "jq", "minisign"):
        need(shutil.which(executable), "missing dependency: " + executable, 3)
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix=".dsr-install-", dir=prefix.parent) as temporary:
        work = Path(temporary)
        copy_pinned(public, work / "trusted.pub", key_pin)
        policy = []
        for flag in ("repo", "tag", "sha", "builder", "targets", "statement-sha256", "manifest-sha256", "invocation-id"):
            value = getattr(args, flag.replace("-", "_"))
            if value is not None:
                policy += ["--" + flag, value]
        contract = None
        if contract_file is not None:
            held_contract = work / "selected-contract.json"
            copy_pinned(contract_file, held_contract, contract_pin)
            contract = describe_contract(held_contract, args.targets, work)
            selected = recipe(selected, contract["contract"])
            policy += ["--release-contract", str(held_contract)]
        fetched = None
        if args.fetch:
            snapshot = work / "snapshot" if download_cache is None else download_cache
            scheduling = [] if args.download_jobs is None else ["--jobs", str(args.download_jobs)]
            recovery = [] if download_cache is None else ["--resume"]
            output = helper(["bash", str(module / "slsa_remote.sh"), "fetch-release", "--output-dir", str(snapshot),
                             "--public-key", str(work / "trusted.pub"), *policy, *scheduling, *recovery], work, network=True)
            fetched = json.loads(output, object_pairs_hook=pairs)
            need(isinstance(fetched, dict) and fetched.get("kind") == "dsr-slsa-fetch" and
                 fetched.get("status") == "verified" and fetched.get("authenticated") is True and
                 fetched.get("snapshot") == str(snapshot) and isinstance(fetched.get("verification"), dict),
                 "invalid authenticated download handoff")
            observation = fetched["verification"]
            need(observation.get("kind") == "dsr-slsa-remote-verification" and observation.get("authenticated") is True and
                 observation.get("status") == "verified" and observation.get("tag_commit") == args.sha and
                 isinstance(observation.get("repository"), dict) and observation["repository"].get("full_name") == args.repo and
                 isinstance(observation.get("release"), dict) and observation["release"].get("tag_name") == args.tag and
                 type(observation["release"].get("draft")) is bool, "download observation differs from selected release")
            need(not observation["release"]["draft"] or args.allow_draft, "draft installation requires --allow-draft", 4)
            if contract is not None:
                need(observation.get("release_contract_sha256") == contract["contract_sha256"],
                     "download did not verify the selected content contract")
        # Reauthenticate the exact downloaded bytes, not a remote success field.
        # From here onward no helper receives GitHub credentials or uses HTTP.
        output = helper(["bash", str(module / "slsa_remote.sh"), "verify-snapshot", str(snapshot),
                         "--public-key", str(work / "trusted.pub"), *policy], work)
        verified = json.loads(output, object_pairs_hook=pairs)
        need(isinstance(verified, dict) and verified.get("kind") == "dsr-slsa-snapshot-verification" and
             verified.get("status") == "verified" and
             verified.get("authenticated") is True and verified.get("remote_current") is False and
             verified.get("snapshot") == str(snapshot), "invalid snapshot verification handoff")
        if contract is not None:
            need(isinstance(verified.get("policy"), dict) and
                 verified["policy"].get("release_contract") == contract["contract"] and
                 verified["policy"].get("release_contract_sha256") == contract["contract_sha256"],
                 "snapshot did not verify the selected content contract")
        if fetched is not None:
            need(fetched.get("snapshot_sha256") == verified["snapshot_sha256"] and
                 observation.get("statement", {}).get("sha256") == verified["statement_sha256"] and
                 observation.get("signature", {}).get("sha256") == verified["signature_sha256"] and
                 observation.get("build_manifest_sha256") == verified["build_manifest_sha256"] and
                 observation.get("invocation_id") == verified["invocation_id"], "download and local authentication disagree")
            if download_cache is not None:
                acquisition = fetched.get("acquisition")
                need(fetched.get("resumable") is True and fetched.get("checkpoint") == str(download_cache) + ".partial" and
                     isinstance(acquisition, dict) and set(acquisition) == {"reused_payloads", "downloaded_payloads"} and
                     all(type(count) is int and count >= 0 for count in acquisition.values()) and
                     sum(acquisition.values()) == len(verified["artifacts"]), "invalid resumable download handoff")
        records = {a["name"]: a for a in verified["artifacts"]}
        # The physical platform is not a compiler/ABI selection. Authenticate
        # first, then compare the recipe to the signed records themselves.
        # An alias or a filename that looks like "musl" cannot supply evidence
        # missing from the statement. All selected workspace executables must
        # come from the same explicitly selected variant.
        check_compiler_matrix(selected, records)
        for item in selected["executables"]:
            need(item["artifact"] in records and records[item["artifact"]]["target"] == selected["target"], "executable artifact is not a signed payload for this target", 4)
            if "target_triple" in selected:
                need(records[item["artifact"]].get("target_triple") == selected["target_triple"],
                     "executable artifact differs from the selected compiler variant: " + item["artifact"], 4)
            need((records[item["artifact"]]["archive_format"] in ("binary", "none")) == ("member" not in item),
                 "raw artifacts forbid member; archives require member", 4)
        runtime = selected.get("files", []) + selected.get("trees", [])
        for item in runtime:
            record = records.get(item["artifact"])
            need(record is not None and runtime_target_matches(item, record["target"], selected["target"]),
                 "runtime file has no signed payload for its destination and target: " + item["path"], 4)
            if record["target"] == "additional":
                need("target_triple" not in record, "shared runtime file has a compiler identity", 4)
            elif "target_triple" in selected:
                need(record.get("target_triple") == selected["target_triple"],
                     "runtime file artifact differs from the selected compiler variant: " + item["artifact"], 4)
            need((record["archive_format"] in ("binary", "none")) == ("member" not in item),
                 "raw runtime artifacts forbid member; archives require member", 4)
        staged = work / "generation"
        (staged / "bin").mkdir(parents=True)
        copy_pinned(snapshot / "release.intoto.jsonl", staged / "release.intoto.jsonl", verified["statement_sha256"])
        copy_pinned(snapshot / "release.intoto.jsonl.minisig", staged / "release.intoto.jsonl.minisig", verified["signature_sha256"])
        extracted = {}
        selections = selected["executables"] + runtime
        for number, artifact in enumerate(sorted({e["artifact"] for e in selections})):
            record = records[artifact]
            local = work / ("artifact-%d" % number)
            copy_pinned(snapshot / "artifacts" / artifact, local, record["sha256"])
            need(local.stat().st_size == record["size_bytes"], "authenticated artifact size changed")
            if record["archive_format"] in ("binary", "none"):
                extracted[artifact] = local
            else:
                dest = work / ("extracted-%d" % number)
                dest.mkdir()
                helper(["bash", "-c", 'source "$1/packaging.sh" || exit 3; packaging_extract_payload "$2" "$3" "$4"',
                        "_", str(module), str(local), record["archive_format"], str(dest)], work)
                extracted[artifact] = dest
        installed = []
        for item in selected["executables"]:
            source = extracted[item["artifact"]]
            if "member" in item:
                source /= item["member"]
            plain(source, "file")
            need(source.stat().st_size > 0, "empty executable member")
            pin = digest(source)
            dest = staged / "bin" / item["name"]
            copy_pinned(source, dest, pin, 0o755)
            installed.append(dict(item, sha256=pin, size_bytes=dest.stat().st_size, mode=0o755))
            if "target_triple" in selected:
                installed[-1]["target_triple"] = selected["target_triple"]
        installed_files = []
        runtime_files = expand_data_trees(selected, extracted)
        for path in sorted(data_directories(runtime_files), key=lambda p: (p.count("/"), p)):
            folder = staged / path
            folder.mkdir(mode=0o755)
            folder.chmod(0o755)
        for item in runtime_files:
            source = extracted[item["artifact"]]
            if "member" in item:
                source /= item["member"]
            plain(source, "file")
            if not item["path"].startswith("share/"):
                need(source.stat().st_size > 0, "empty runtime library or helper: " + item["path"])
            pin = digest(source)
            dest = staged / item["path"]
            mode = runtime_file_mode(item)
            copy_pinned(source, dest, pin, mode)
            record = records[item["artifact"]]
            installed_files.append(dict(item, target=record["target"], sha256=pin,
                                        size_bytes=dest.stat().st_size, mode=mode))
            if record["target"] != "additional" and "target_triple" in selected:
                installed_files[-1]["target_triple"] = selected["target_triple"]
        receipt = dict(schema_version=1, kind="dsr-authenticated-install-generation", repository=args.repo, tag=args.tag,
                       source_sha=args.sha, builder=args.builder, target=selected["target"], recipe=selected,
                       public_key=(work / "trusted.pub").read_text().splitlines()[1], remote_current=False,
                       snapshot_sha256=verified["snapshot_sha256"], statement_sha256=verified["statement_sha256"],
                       signature_sha256=verified["signature_sha256"], build_manifest_sha256=verified["build_manifest_sha256"],
                       invocation_id=verified["invocation_id"], executables=installed)
        if installed_files:
            receipt["files"] = installed_files
        if "target_triple" in selected:
            receipt["target_triple"] = selected["target_triple"]
        if contract is not None:
            receipt["release_contract"] = contract["contract"]
            receipt["release_contract_sha256"] = contract["contract_sha256"]
        identity = hashlib.sha256(canonical(receipt)).hexdigest()
        write(staged / "receipt.json", receipt)
        verify_generation(staged, receipt)
        need(digest(public) == key_pin and digest(recipe_file) == recipe_pin, "selected key or recipe changed")
        need(contract_file is None or digest(contract_file) == contract_pin, "selected release contract changed")
        result = dict(kind="dsr-release-install", status="planned" if args.dry_run else "installed", exit_code=0,
                      authenticated=True, remote_current=False, prefix=str(prefix), generation=identity,
                      bin_dir=str(prefix / "current/bin"), generation_bin_dir=str(prefix / "generations" / identity / "bin"),
                      executables=installed, snapshot_sha256=verified["snapshot_sha256"],
                      dry_run=args.dry_run)
        if installed_files:
            result["files"] = installed_files
            for directory in sorted({item["path"].split("/", 1)[0] for item in installed_files}):
                result[directory + "_dir"] = str(prefix / "current" / directory)
                result["generation_" + directory + "_dir"] = str(prefix / "generations" / identity / directory)
        if "target_triple" in selected:
            result["target_triple"] = selected["target_triple"]
        if contract is not None:
            result["release_contract_sha256"] = contract["contract_sha256"]
        if fetched is not None:
            # The observation describes the just-completed fetch, not ongoing
            # freshness. Exclude it from generation identity so offline reuse
            # and a subsequent re-download select the same installed bytes.
            result["download"] = dict(kind=fetched["kind"], snapshot_sha256=verified["snapshot_sha256"],
                                      verification=observation)
            if download_cache is not None:
                result["download"].update(cache=str(download_cache), resumable=True, acquisition=acquisition)
        if not args.dry_run:
            lock_installation(prefix)
            plain(prefix)
            prefix.mkdir(mode=0o700, exist_ok=True)
            root_identity = dict(schema_version=1, kind="dsr-release-install-root", repository=args.repo, target=selected["target"])
            marker = plain(prefix / "installation.json")
            if marker.exists():
                need(load(marker) == root_identity, "prefix belongs to a different installation", 2)
                need({p.name for p in prefix.iterdir()} <= {"installation.json", "generations", "current"}, "unmanaged installation entries", 2)
            else:
                need(not list(prefix.iterdir()), "refusing an unmanaged nonempty prefix", 2)
                write(work / "installation.json", root_identity)
                os.link(work / "installation.json", marker)
            generations = plain(prefix / "generations")
            generations.mkdir(mode=0o700, exist_ok=True)
            before = current_selection(prefix, root_identity)
            desired = "generations/" + identity
            need(before is None or before[0] == desired or args.replace, "existing installation requires --replace", 2)
            final = plain(generations / identity)
            if final.exists():
                verify_generation(final, receipt)
            else:
                staged.rename(final)
                verify_generation(final, receipt)
            need(digest(public) == key_pin and digest(recipe_file) == recipe_pin, "selected key or recipe changed before activation")
            need(contract_file is None or digest(contract_file) == contract_pin, "selected release contract changed before activation")
            activate_generation(prefix, root_identity, before, desired, work)
            result.update(activated=activated, previous_generation=None if before is None else before[0].split("/")[1])
        print(canonical(result).decode(), end="")
except (Failure, OSError, ValueError, TypeError, KeyError, IndexError) as error:
    code = getattr(error, "code", 7)
    print("[release-install] " + str(error), file=sys.stderr)
    print(canonical(dict(kind="dsr-release-install", status="error", exit_code=code, activated=activated,
                         error=str(error))).decode(), end="")
    sys.exit(code)
finally:
    if lockfd is not None:
        os.close(lockfd)
PY
}

release_install() ( _release_install_execute "$@"; )
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    if [[ "${1:-}" == generate-installer ]]; then
        shift
        exec bash "$_RELEASE_INSTALL_DIR/install_gen_release.sh" "$@"
    fi
    _release_install_execute "$@"
fi
