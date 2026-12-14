#!/usr/bin/env bash
# Execute reviewed native/xwin jobs before pinning their successful manifests.
# The existing release-bundle validator remains the only artifact admission path.
_RELEASE_BUILDS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=src/guardrails.sh
source "$_RELEASE_BUILDS_DIR/guardrails.sh" || { return 3 2>/dev/null || exit 3; }
# shellcheck source=src/platforms.sh
source "$_RELEASE_BUILDS_DIR/platforms.sh" || { return 3 2>/dev/null || exit 3; }

_rbuild_execute() {
    set -uo pipefail
    command -v python3 >/dev/null || return 3
    # The shell may hold DRY_RUN without exporting it. The interpreter must
    # receive the same value that justified bypassing the execution refusal.
    exec env DRY_RUN="${DRY_RUN:-false}" RCH_REQUIRE_REMOTE="${RCH_REQUIRE_REMOTE:-}" \
        DSR_PLATFORM_PATTERN="$(dsr_platform_pattern)" \
        python3 - "$_RELEASE_BUILDS_DIR" "$@" <<'PY'
import argparse
import datetime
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
import time
import uuid

# State is private, cooperating-writer recovery storage, not authenticated
# provenance. Never signal a PID loaded from disk or adopt an unbound success.
class Failure(Exception):
    def __init__(self, message, code=7):
        super().__init__(message)
        self.code = code

def require(ok, message, code=7):
    if not ok:
        raise Failure(message, code)

def canonical(value):
    return (json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=True) + "\n").encode()

def pairs(items):
    obj = {}
    for key, value in items:
        require(key not in obj, "duplicate JSON key: " + key, 4)
        obj[key] = value
    return obj

def path(value):
    require(isinstance(value, str) and value.startswith("/") and value != "/" and
            not any(ord(c) < 32 or ord(c) == 127 or c == "\\" for c in value) and
            all(p not in ("", ".", "..") for p in value[1:].split("/")), "noncanonical absolute path", 4)
    return Path(value)

def archive_input(value, plan_dir, label):
    if isinstance(value, str) and "/" not in value:
        require(plan_dir is not None and value not in ("", ".", ".."),
                f"portable {label} must name a file beside its plan", 4)
        value = str(plan_dir / value)
    return str(path(value))

def plain(p, kind=None):
    p = path(str(p))
    current = Path("/")
    for part in p.parts[1:]:
        current /= part
        require(not current.is_symlink(), "symlink in selected path: " + str(current))
        if current != p and current.exists():
            require(current.is_dir(), "non-directory path component")
    if kind:
        require(p.exists(), "missing input: " + str(p))
        mode = p.stat().st_mode
        require(stat.S_ISREG(mode) if kind == "file" else stat.S_ISDIR(mode), "unexpected file type: " + str(p))
    return p

def digest(p):
    plain(p, "file")
    h = hashlib.sha256()
    with open(p, "rb") as f:
        before = os.fstat(f.fileno())
        for block in iter(lambda: f.read(1024 * 1024), b""):
            h.update(block)
        after = os.fstat(f.fileno())
    require((before.st_size, before.st_mtime_ns, before.st_ctime_ns) ==
            (after.st_size, after.st_mtime_ns, after.st_ctime_ns), "input changed while hashing")
    return h.hexdigest()

def load(p):
    plain(p, "file")
    with open(p, encoding="utf-8") as f:
        return json.load(f, object_pairs_hook=pairs)

def write(p, value, replace=False):
    plain(p.parent, "dir")
    plain(p)
    fd, temporary = tempfile.mkstemp(prefix=".write-", dir=p.parent)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(canonical(value))
            f.flush()
            os.fsync(f.fileno())
        if replace:
            os.replace(temporary, p)
        else:
            os.link(temporary, p)
        fd = os.open(p.parent, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)

def observe_file(p, optional=False, contents=False, limit=None):
    """Hash one held regular file; never follow a terminal receipt or log link."""
    plain(p)
    if optional and not p.exists():
        return None, None
    before = p.lstat()
    require(stat.S_ISREG(before.st_mode) and before.st_nlink == 1,
            "driver evidence is not a single regular file: " + str(p))
    require(limit is None or before.st_size <= limit, "driver evidence exceeds its size bound")
    identity = lambda s: (s.st_dev, s.st_ino, s.st_mode, s.st_nlink, s.st_size, s.st_mtime_ns, s.st_ctime_ns)
    fd = os.open(p, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    digest_value, data, size = hashlib.sha256(), bytearray(), 0
    with os.fdopen(fd, "rb") as stream:
        require(identity(os.fstat(stream.fileno())) == identity(before), "driver evidence replaced before reading")
        for block in iter(lambda: stream.read(1048576), b""):
            size += len(block)
            require(limit is None or size <= limit, "driver evidence grew beyond its size bound")
            digest_value.update(block)
            if contents:
                data.extend(block)
        require(identity(os.fstat(stream.fileno())) == identity(before) == identity(p.lstat()),
                "driver evidence changed while reading")
    return {"path": str(p), "sha256": digest_value.hexdigest(), "size_bytes": size}, bytes(data)

def file_observation(p, optional=False):
    return observe_file(p, optional=optional)[0]

def matches(value, pattern):
    return isinstance(value, str) and re.fullmatch(pattern, value) is not None

def name(value):
    return matches(value, r"[A-Za-z0-9][A-Za-z0-9._+-]*") and ".." not in value

def cargo_feature(value):
    # Same Cargo Unicode XID/name rules used by the pinned runner. A plan
    # provides separate names, so commas/spaces are only CLI list separators.
    def component(part):
        return bool(part) and (part[0].isidentifier() or part[0] in "0123456789") and all(
            c in "-+." or ("x" + c).isidentifier() for c in part[1:])
    return isinstance(value, str) and len(value.split("/")) <= 2 and all(
        component(part) for part in value.split("/"))

def sha(value):
    return matches(value, r"[0-9a-f]{64}")

def integer(value, low, high):
    return type(value) is int and low <= value <= high

def targets(value):
    require(isinstance(value, list) and value, "targets must be a nonempty array", 4)
    for target in value:
        require(matches(target, os.environ["DSR_PLATFORM_PATTERN"]),
                "unsupported build target: " + repr(target) + "; select a supported os/arch target", 4)
    require(len(set(value)) == len(value), "duplicate build targets", 4)
    return sorted(value)

def variants(value, matrix):
    require(isinstance(value, list) and 1 <= len(value) <= 256,
            "expected 1..256 compiler variants", 4)
    for item in value:
        require(isinstance(item, dict) and set(item) == {"target", "target_triple"} and
                isinstance(item["target"], str) and item["target"] in matrix and
                name(item["target_triple"]) and len(item["target_triple"]) <= 128,
                "invalid compiler variant", 4)
    identities = {(v["target"], v["target_triple"]) for v in value}
    require(len(identities) == len(value) and sorted({v["target"] for v in value}) == matrix,
            "compiler variants must uniquely cover their routing platforms", 4)
    return sorted(value, key=lambda v: (v["target"], v["target_triple"]))

def asset_contract(value, matrix):
    require(isinstance(value, list) and 1 <= len(value) <= 256, "expected 1..256 required assets", 4)
    for asset in value:
        require(isinstance(asset, dict) and set(asset) - {"target_triple"} == {"name", "target", "archive_format"} and
                name(asset["name"]) and len(asset["name"]) <= 128 and
                (asset["target"] in matrix or asset["target"] == "additional") and
                asset["archive_format"] in ("tar.gz", "tar.xz", "zip", "binary", "none"), "invalid required asset", 4)
        if asset["target"] == "additional":
            require("target_triple" not in asset, "shared required assets cannot select a compiler target", 4)
        elif "target_triple" in asset:
            require(name(asset["target_triple"]) and len(asset["target_triple"]) <= 128,
                    "invalid required asset compiler target", 4)
    require(len({a["name"].casefold() for a in value}) == len(value) and
            sorted({a["target"] for a in value if a["target"] != "additional"}) == matrix,
            "required assets must uniquely cover every target", 4)
    return sorted(value, key=lambda a: a["name"])

XWIN_TARGETS = {"windows/amd64": "x86_64-pc-windows-msvc", "windows/arm64": "aarch64-pc-windows-msvc"}

def xwin_target(job):
    return XWIN_TARGETS[job["targets"][0]]

def xwin_names(job):
    if "library" in job:
        return [job["library"]]
    return job["binaries"] if "binaries" in job else [job["binary"]]

def xwin_assets(job):
    suffix = ".dll" if "library" in job else ".exe"
    return sorted([{"name": job.get("asset_name", item + "-" + xwin_target(job) + suffix),
                    "target": job["targets"][0], "archive_format": "binary"} for item in xwin_names(job)],
                  key=lambda a: a["name"])

def validate(value, plan_dir=None):
    required = {"schema_version", "repo", "tool", "tag", "source_sha", "required_targets", "builds"}
    require(isinstance(value, dict) and required <= set(value) <= required | {"required_assets", "required_variants"} and type(value["schema_version"]) is int and
            value["schema_version"] == 1, "invalid build-plan schema", 4)
    require(name(value["tool"]) and matches(value["repo"], r"[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9][A-Za-z0-9_.-]*") and
            ".." not in value["repo"] and matches(value["tag"], r"v[0-9]+\.[0-9]+\.[0-9]+(?:[+-][A-Za-z0-9.+-]+)?") and
            matches(value["source_sha"], r"[0-9a-f]{40}") and value["source_sha"] != "0" * 40, "invalid release identity", 4)
    value["required_targets"] = targets(value["required_targets"])
    explicit_variants = "required_variants" in value
    if explicit_variants:
        value["required_variants"] = variants(value["required_variants"], value["required_targets"])
    if "required_assets" in value:
        value["required_assets"] = asset_contract(value["required_assets"], value["required_targets"])
        if explicit_variants:
            require(all({"target": a["target"], "target_triple": a["target_triple"]} in value["required_variants"]
                        for a in value["required_assets"] if "target_triple" in a),
                    "required asset compiler is outside the selected variant matrix", 4)
    require(isinstance(value["builds"], list) and 1 <= len(value["builds"]) <= 32, "expected 1..32 build jobs", 4)
    named = any(isinstance(job, dict) and "asset_names" in job for job in value["builds"])
    assets_by_name = {a["name"]: a for a in value.get("required_assets", [])}
    owners = []
    ids, matrix, compiler_matrix = [], [], []
    for job in value["builds"]:
        require(isinstance(job, dict) and {"id", "driver", "targets"} <= set(job) and name(job["id"]), "invalid job identity", 4)
        base = {"id", "driver", "targets", "timeout"}
        job["targets"] = targets(job["targets"])
        if explicit_variants:
            require("variants" in job, "every job needs variants in an explicit compiler matrix", 4)
            job["variants"] = variants(job["variants"], job["targets"])
            compiler_matrix += job["variants"]
            base.add("variants")
        else:
            require("variants" not in job, "job variants require required_variants", 4)
        if named:
            names = job.get("asset_names")
            require(isinstance(names, list) and 0 < len(names) <= 256 and
                    all(isinstance(n, str) and n in assets_by_name for n in names),
                    "every component must select names from required_assets", 4)
            job_assets = [assets_by_name[n] for n in names]
            require(sorted({a["target"] for a in job_assets if a["target"] != "additional"}) == job["targets"] and
                    all({"target": a["target"], "target_triple": a["target_triple"]} in job["variants"]
                        for a in job_assets if explicit_variants and "target_triple" in a),
                    "component assets disagree with job targets or compiler selection", 4)
            job["asset_names"] = sorted(names)
            owners.extend(names)
            base.add("asset_names")
        kind = job["driver"]
        if kind == "dsr":
            require({"config_dir", "config_files"} <= set(job) and set(job) <= base | {"config_dir", "config_files", "jobs", "resume"}, "invalid native job", 4)
            path(job["config_dir"])
            files = job["config_files"]
            require(isinstance(files, dict) and 3 <= len(files) <= 64 and
                    {"config.yaml", "repos.yaml", "hosts.yaml"} <= set(files), "pin config.yaml, repos.yaml and hosts.yaml", 4)
            for filename, pin in files.items():
                require(matches(filename, r"(?:config\.yaml|repos\.yaml|hosts\.yaml|repos\.d/[A-Za-z0-9][A-Za-z0-9_-]*\.yaml)") and sha(pin), "invalid configuration pin", 4)
            job.setdefault("jobs", 1)
            require(integer(job["jobs"], 1, 32), "invalid native target concurrency", 4)
            require(type(job.get("resume", False)) is bool, "native resume must be boolean", 4)
        elif kind == "xwin":
            require({"project", "toolchain_manifest", "toolchain_sha256"} <= set(job) and
                    set(job) <= base | {"project", "toolchain_manifest", "toolchain_sha256", "binary", "binaries", "library", "package", "asset_name", "siblings", "cargo_cache", "cache_dir", "offline", "features", "all_features", "no_default_features", "profile"} and
                    len(set(job) & {"binary", "binaries", "library"}) == 1, "select xwin binary, binaries or library", 4)
            path(job["project"]); path(job["toolchain_manifest"])
            binaries = xwin_names(job)
            if "library" in job:
                require(matches(job["library"], r"[A-Za-z][A-Za-z0-9_]{0,127}"), "invalid Rust cdylib target name", 4)
            require(sha(job["toolchain_sha256"]) and isinstance(binaries, list) and 1 <= len(binaries) <= 32 and
                    all(matches(b, r"[A-Za-z0-9][A-Za-z0-9_-]{0,127}") for b in binaries) and
                    len({b.casefold() for b in binaries}) == len(binaries), "invalid toolchain pin or binary set", 4)
            if "binaries" in job:
                job["binaries"] = sorted(binaries)
            require(job["targets"] in (["windows/amd64"], ["windows/arm64"]),
                    "xwin requires exactly one Windows AMD64 or ARM64 target", 4)
            if explicit_variants:
                expected_variant = [{"target": job["targets"][0], "target_triple": xwin_target(job)}]
                require(job["variants"] == expected_variant,
                        "pinned xwin requires its exact MSVC variant", 4)
            for key in ("cargo_cache", "cache_dir"):
                if key in job:
                    path(job[key])
            if "package" in job:
                require(matches(job["package"], r"[A-Za-z0-9][A-Za-z0-9_-]*"), "invalid package", 4)
            if "profile" in job:
                require(matches(job["profile"], r"[A-Za-z0-9_][A-Za-z0-9_-]*"), "invalid Cargo profile", 4)
                if job["profile"] == "release":
                    del job["profile"]  # Preserve the identity of existing default-profile plans.
            if "features" in job:
                require(isinstance(job["features"], list) and all(cargo_feature(f) for f in job["features"]),
                        "features must be an array of Cargo feature names", 4)
                job["features"] = sorted(set(job["features"]))
                if not job["features"]:
                    del job["features"]
            for key in ("all_features", "no_default_features"):
                if key in job:
                    require(type(job[key]) is bool, key + " must be boolean", 4)
                    if not job[key]:
                        del job[key]
            if "asset_name" in job:
                suffix = ".dll" if "library" in job else ".exe"
                require(len(binaries) == 1 and name(job["asset_name"]) and job["asset_name"].endswith(suffix),
                        "asset_name must match the single selected output kind", 4)
            if "required_assets" in value:
                expected_assets = ([assets_by_name[n] for n in job["asset_names"]] if named else
                                   [a for a in value["required_assets"] if a["target"] == job["targets"][0]])
                if explicit_variants and sum(v["target"] == job["targets"][0] for v in value["required_variants"]) > 1:
                    require(all("target_triple" in a for a in expected_assets),
                            "required assets on a shared xwin platform must identify their compiler", 4)
                    expected_assets = [a for a in expected_assets if a["target_triple"] == xwin_target(job)]
                require([{k: a[k] for k in ("name", "target", "archive_format")} for a in expected_assets] == xwin_assets(job) and
                        all(a.get("target_triple", xwin_target(job)) == xwin_target(job) for a in expected_assets),
                        "required assets disagree with the xwin executable selection", 4)
            if "siblings" in job:
                sibling = job["siblings"]
                require(isinstance(sibling, dict) and set(sibling) == {"path", "sha256"} and sha(sibling["sha256"]), "invalid sibling-plan pin", 4)
                path(sibling["path"])
            job.setdefault("offline", False)
            require(type(job["offline"]) is bool, "offline must be boolean", 4)
        elif kind == "import":
            fields = set(job) - (base - {"timeout"})
            require(sha(job.get("manifest_sha256")), "import requires a manifest SHA-256", 4)
            if fields == {"manifest", "manifest_sha256", "artifacts_dir"}:
                path(job["manifest"]); path(job["artifacts_dir"])
            else:
                require(sha(job.get("archive_sha256")), "archive import requires a transport SHA-256", 4)
                if "executable_assets" in fields:
                    modes = job["executable_assets"]
                    require(isinstance(modes, list) and all(name(n) for n in modes) and
                            len({n.casefold() for n in modes}) == len(modes),
                            "executable_assets must list distinct release asset names", 4)
                    job["executable_assets"] = sorted(modes)
                    fields.remove("executable_assets")
                if "manifest" in fields:
                    job["manifest"] = archive_input(job["manifest"], plan_dir, "manifest")
                    fields.remove("manifest")
                if fields == {"archive", "archive_sha256", "manifest_sha256"}:
                    job["archive"] = archive_input(job["archive"], plan_dir, "archive")
                else:
                    source = job.get("github_artifact")
                    require(fields == {"github_artifact", "archive_sha256", "manifest_sha256"} and
                            isinstance(source, dict) and set(source) == {"run_id", "artifact_id"} and
                            all(integer(v, 1, 2**53 - 1) for v in source.values()),
                            "select one GitHub Actions run ID and artifact ID", 4)
        else:
            raise Failure("unknown build driver", 4)
        if kind != "import":
            job.setdefault("timeout", 3600)
            require(integer(job["timeout"], 1, 86400), "timeout must be 1..86400 seconds", 4)
        job["targets"] = targets(job["targets"])
        ids.append(job["id"].casefold()); matrix += job["targets"]
    require(len(set(ids)) == len(ids), "duplicate build job identity", 4)
    if named:
        require(sorted(owners) == sorted(assets_by_name), "assign each required asset to exactly one job", 4)
        matrix = sorted(set(matrix))
        compiler_matrix = [{"target": t, "target_triple": v} for t, v in
                           sorted({(v["target"], v["target_triple"]) for v in compiler_matrix})]
    if explicit_variants:
        require(sorted(compiler_matrix, key=lambda v: (v["target"], v["target_triple"])) == value["required_variants"],
                "jobs must partition the entire required compiler matrix", 4)
    else:
        require(sorted(matrix) == value["required_targets"], "jobs must partition the entire required target matrix", 4)
    # Xwin's exact executable inventory cannot supply a shared data payload.
    # Refuse an impossible selection before starting any compiler work.
    if any(a["target"] == "additional" for a in value.get("required_assets", [])):
        require(any(j["driver"] in ("dsr", "import") for j in value["builds"]),
                "shared required assets need a DSR or imported producer", 4)
    value["builds"].sort(key=lambda j: j["id"])
    return value

def read_plans(primary, additions):
    require(len(additions) < 32, "expected at most 32 build plans", 4)
    primary = path(primary)
    plan = validate(load(primary), primary.parent)
    if not additions:
        return plan
    for filename in additions:
        filename = path(filename)
        part = validate(load(filename), filename.parent)
        for field in ("repo", "tool", "tag", "source_sha"):
            require(part[field] == plan[field], "build plans disagree on " + field, 4)
        for field in ("required_assets", "required_variants"):
            require((field in part) == (field in plan),
                    "all build plans must agree on whether to declare " + field, 4)
        plan["builds"].extend(part["builds"])
        plan["required_targets"] = sorted(set(plan["required_targets"]) | set(part["required_targets"]))
        if "required_variants" in plan:
            for variant in part["required_variants"]:
                if variant not in plan["required_variants"]:
                    plan["required_variants"].append(variant)
        if "required_assets" in plan:
            plan["required_assets"].extend(part["required_assets"])
        # Enforce the same cross-job matrix, naming and size limits as a
        # hand-written plan. No work may start before every input is admitted.
        validate(plan)
    return plan

module = Path(sys.argv[1])
options = sys.argv[2:]
public_cli = options[:1] == ["_cli"] and len(options) >= 3
json_mode = public_cli and options[1] == "true"
if public_cli:
    cli_version = options[2]
    options = options[3:]
started_at = datetime.datetime.now(datetime.timezone.utc)
started = time.monotonic()

def emit(receipt):
    if json_mode:
        code = receipt["exit_code"]
        receipt = dict(command="release-build-plan", tool="dsr", version=cli_version,
                       status="success" if code == 0 else "partial" if receipt["status"] == "incomplete" else "error",
                       exit_code=code, details=receipt, run_id=str(uuid.uuid4()),
                       started_at=started_at.strftime("%Y-%m-%dT%H:%M:%SZ"),
                       duration_ms=int((time.monotonic() - started) * 1000))
    sys.stdout.buffer.write(canonical(receipt))

active = {}
interrupted = None
lockfd = None
lock_identity = None
state_hash = None

def stop(signum, frame):
    global interrupted
    if interrupted is None:
        interrupted = signum

for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
    signal.signal(sig, stop)

def kill_group(proc, sig):
    if isinstance(proc, DriverSupervisor) and proc.poll() is not None:
        return
    try:
        os.killpg(proc.pid, sig)
    except ProcessLookupError:
        pass

def run_admission(command, output, error=None):
    # Import/verification can block on storage just as compilation can block
    # on a host. Own the entire helper group and keep the coordinator lock in
    # its descendants; never signal a PID restored from persistent state.
    require(not interrupted, "build-plan execution interrupted", 5)
    proc = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=output,
                            stderr=error, start_new_session=True, pass_fds=(lockfd,))
    deadline = time.monotonic() + args.admission_timeout
    try:
        while proc.poll() is None:
            require(not interrupted, "build-plan execution interrupted during admission", 5)
            require(time.monotonic() < deadline, "artifact admission timed out", 5)
            time.sleep(0.05)
        require(not interrupted, "build-plan execution interrupted during admission", 5)
        return proc.returncode
    finally:
        # Even a successful helper must not leave group descendants holding
        # output files or the lock. Give interrupted shells a cleanup window.
        if proc.poll() is None:
            kill_group(proc, signal.SIGTERM)
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                pass
        kill_group(proc, signal.SIGKILL)
        proc.wait()

def save_state():
    global state_hash
    identity = plain(root / "lock", "file").stat()
    require((identity.st_dev, identity.st_ino) == lock_identity and load(root / "plan.json") == plan,
            "coordinator lock or frozen plan changed", 2)
    require(digest(root / "state.json") == state_hash, "build state changed outside coordinator", 2)
    write(root / "state.json", state, replace=True)
    state_hash = digest(root / "state.json")

def require_xwin_toolchain(job, attempt):
    manifest = attempt / "toolchain.json"
    require(digest(manifest) == job["toolchain_sha256"], "toolchain plan changed")
    value = load(manifest)
    require(isinstance(value, dict) and value.get("target") == xwin_target(job),
            "xwin toolchain target differs from the selected platform")
    require(digest(manifest) == job["toolchain_sha256"], "toolchain plan changed while reading")

def require_xwin_inventory(job, manifest, pin):
    require(digest(manifest) == pin, "xwin manifest identity changed")
    value = load(manifest)
    require(isinstance(value, dict) and isinstance(value.get("artifacts"), list) and
            all(isinstance(a, dict) and isinstance(a.get("name"), str) for a in value["artifacts"]),
            "invalid xwin artifact inventory")
    actual = sorted([{k: a.get(k) for k in ("name", "target", "archive_format")} for a in value["artifacts"]],
                    key=lambda a: a["name"])
    require(actual == xwin_assets(job), "xwin output omits or changes selected assets")
    require(all(a.get("target_triple") == xwin_target(job) for a in value["artifacts"]),
            "xwin artifact target triple differs from the build plan")
    environments = value.get("build_environments", [])
    require(isinstance(environments, list) and len(environments) == 1 and isinstance(environments[0], dict),
            "xwin manifest must retain one selected build environment")
    environment = environments[0]
    toolchain = environment.get("toolchain")
    require(environment.get("target") == job["targets"][0] and environment.get("target_triple") == xwin_target(job) and
            environment.get("method") == "pinned-cargo-xwin" and isinstance(toolchain, dict) and
            toolchain.get("target") == xwin_target(job) and isinstance(toolchain.get("inputs"), dict) and
            toolchain["inputs"].get("target") == xwin_target(job),
            "xwin producer platform or toolchain target differs from the build plan")
    # Check the profile selector in the producer's hash-bound command. The
    # original pinned xwin driver always recorded argv with --release here.
    argv = environment.get("command")
    selector = ["--profile", job["profile"]] if "profile" in job else ["--release"]
    prefix = ["xwin", "build", *selector, "--locked"]
    require(isinstance(argv, list) and all(isinstance(arg, str) for arg in argv) and
            argv[1:1 + len(prefix)] == prefix and Path(argv[0]).name == "cargo-xwin" and
            not any(arg in ("--release", "-r", "--profile") or arg.startswith("--profile=")
                    for arg in argv[1 + len(prefix):]),
            "xwin build command does not attest the selected Cargo profile")
    has_selection = "feature_selection" in environment
    if "library" in job:
        selected = environment.get("cargo_metadata")
        require(isinstance(selected, dict) and selected.get("target_kind") == "cdylib" and
                selected.get("binary") == job["library"] and
                ("package" not in job or selected.get("package") == job["package"]) and
                argv.count("--lib") == 1 and "--bin" not in argv,
                "xwin build does not attest the selected Rust cdylib", 7)
    if has_selection or job.get("features") or job.get("all_features") or job.get("no_default_features"):
        expected = {"features": job.get("features", []), "all_features": job.get("all_features", False),
                    "no_default_features": job.get("no_default_features", False)}
        observed = environment.get("feature_selection")
        require(isinstance(observed, dict) and
                all(type(observed.get(key)) is bool for key in ("all_features", "no_default_features")) and
                observed == expected,
                "xwin manifest does not attest the selected Cargo features")

def helper(operation, entry, destination, directory):
    # The source and program are fixed; untrusted JSON/paths are arguments, not
    # interpolated shell. Keep the asset selection in a private file.
    plain(directory, "dir")
    job = next(j for j in plan["builds"] if j["id"] == entry["id"])
    if job["driver"] == "xwin":
        manifest = destination / "build-manifest.json" if operation == "_rb_verify_shard" else Path(entry["manifest"])
        require_xwin_inventory(job, manifest, entry["manifest_sha256"])
    command = 'source "$1/release_bundle.sh" || exit 3; _rb_require || exit $?; entry=$(<"$3") || exit 1; '
    if operation == "_rb_import":
        command += '"$2" "$entry" "$4" "$5" "$6"'
        args = [str(root / "plan.json"), str(destination), str(directory)]
    elif operation in ("_rb_shard_manifest", "_rb_verify_shard"):
        command += '"$2" "$4" "$entry" "$5" "$6"'
        args = ([entry["manifest"], str(root / "plan.json"), str(directory / "candidate-proof.json")]
                if operation == "_rb_shard_manifest" else [str(destination), str(root / "plan.json"), str(directory)])
    else:
        raise Failure("unknown artifact admission operation", 4)
    # A complete per-asset mode selection can exceed a process argument.
    with tempfile.NamedTemporaryFile(dir=directory) as selection, open(directory / "admission.log", "ab") as log:
        selection.write(canonical(entry))
        selection.flush()
        code = run_admission(["bash", "-c", command, "_", str(module), operation, selection.name] + args, log, log)
    require(code == 0, "manifest/payload admission failed; see " + str(directory / "admission.log"), 7)

def selected(job, manifest, artifacts, pin=None):
    entry = {"id": job["id"], "targets": job["targets"], "manifest": str(manifest),
             "manifest_sha256": pin or digest(manifest), "artifacts_dir": str(artifacts)}
    if "variants" in job:
        entry["variants"] = job["variants"]
    if "asset_names" in job:
        entry["asset_names"] = job["asset_names"]
    if "executable_assets" in job:
        entry["executable_assets"] = job["executable_assets"]
    return entry

def copy_pin(source, target, pin):
    require(digest(source) == pin, "configured build input hash mismatch: " + str(source))
    target.parent.mkdir(parents=True, exist_ok=True)
    plain(target.parent, "dir")
    require(not target.exists() and not target.is_symlink(), "input snapshot already exists", 2)
    with open(source, "rb") as incoming, open(target, "xb") as outgoing:
        shutil.copyfileobj(incoming, outgoing, 1024 * 1024)
    require(digest(target) == pin and digest(source) == pin, "build input changed while snapshotting")
    target.chmod(0o400)

def run_uuid(value):
    return matches(value, r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")

def native_command(job, session, resume_id=None):
    command = ["bash", str(module.parent / "dsr"), "--json", "--non-interactive", "build", "--tool", plan["tool"],
               "--version", plan["tag"], "--targets", ",".join(job["targets"]), "--jobs", str(job["jobs"]),
               "--output-dir", str(session / "output")]
    if resume_id is not None:
        command.append("--resume=" + resume_id)
    return command

def selector_directory():
    # Capture the coordinator's scheduling namespace before a native driver
    # receives its private DSR_STATE_DIR. Other plans and ordinary builds from
    # this caller must observe the same host capacity. Resolve no filesystem
    # links here: selector_init retains its existing state-root link policy.
    selected = os.environ.get("DSR_SELECTOR_STATE_DIR")
    if selected:
        return str(path(selected))
    state_dir = os.environ.get("DSR_STATE_DIR") or str(
        Path(os.environ.get("XDG_STATE_HOME") or str(Path.home() / ".local/state")) / "dsr")
    return str(path(os.path.abspath(state_dir)) / "selector")

def xwin_command(job, attempt):
    command = ["bash", str(module.parent / "scripts/xwin-build.sh"), "--manifest", str(attempt / "toolchain.json"),
               "--project", job["project"], "--run-dir", str(attempt / "run"),
               "--release-repo", plan["repo"], "--release-tag", plan["tag"], "--source-sha", plan["source_sha"],
               "--tool", plan["tool"], "--timeout", str(job["timeout"])]
    for item in xwin_names(job):
        command += ["--lib" if "library" in job else "--bin", item]
    for key, option in (("package", "--package"), ("profile", "--profile"), ("asset_name", "--asset-name"),
                        ("cargo_cache", "--cargo-cache"), ("cache_dir", "--cache-dir")):
        if key in job:
            command += [option, job[key]]
    if job["offline"]:
        command.append("--offline")
    if job.get("features"):
        command += ["--features", ",".join(job["features"])]
    for key, option in (("all_features", "--all-features"), ("no_default_features", "--no-default-features")):
        if job.get(key, False):
            command.append(option)
    if "siblings" in job:
        command += ["--sibling-crates", str(attempt / "siblings.json")]
    return command

def native_config(job, session):
    cfg = plain(session / "config", "dir")
    for filename, pin in job["config_files"].items():
        require(digest(cfg / filename) == pin, "native configuration snapshot changed")
    actual = set()
    for directory, dirs, files in os.walk(cfg, followlinks=False):
        for filename in dirs + files:
            p = Path(directory) / filename
            plain(p, "dir" if filename in dirs else "file")
            if filename in files:
                actual.add(p.relative_to(cfg).as_posix())
    require(actual == set(job["config_files"]), "native configuration namespace changed")

def native_checkpoint(job, session):
    # This namespace was supplied by this coordinator to exactly one fresh
    # native build. Never follow 'latest', pick a newer run, or read paths from
    # a manifest. DSR itself remains responsible for validating target receipts,
    # source roots, configuration fingerprints and host bindings during resume.
    directory = plain(session / "state/builds" / plan["tool"] / plan["tag"])
    if not directory.exists():
        return None
    plain(directory, "dir")
    candidates = []
    for child in directory.iterdir():
        if child.name == "latest":
            continue
        if child.name.startswith("."):
            plain(child, "file")
            continue
        require(run_uuid(child.name), "unexpected native build namespace")
        plain(child, "dir")
        candidates.append(child / "state.json")
    if not candidates:
        return None
    require(len(candidates) == 1, "ambiguous native runs; refusing to select by recency")
    state_file = candidates[0]
    pin = digest(state_file)
    checkpoint = load(state_file)
    require(isinstance(checkpoint, dict), "native checkpoint must be an object")
    context = checkpoint.get("context")
    require(checkpoint.get("tool") == plan["tool"] and checkpoint.get("version") == plan["tag"] and
            checkpoint.get("run_id") == state_file.parent.name and checkpoint.get("targets") == job["targets"] and
            checkpoint.get("git_sha") == plan["source_sha"] and isinstance(context, dict) and
            context.get("output_dir") == str(session / "output"), "native checkpoint identity differs from the build plan")
    require(context.get("build_purpose", "release") == "release" and context.get("publishable", True) is True,
            "non-release native checkpoint cannot be resumed")
    require(checkpoint.get("status") in ("created", "running", "failed", "partial", "interrupted", "targets-complete", "completed", "cancelled"),
            "unknown native checkpoint status")
    require(digest(state_file) == pin, "native checkpoint changed while reading")
    return state_file, pin, checkpoint

def native_publication(session):
    return observe_file(session / "output/.dsr-build-purpose.json", optional=True, contents=True, limit=1048576)

def verify_native_publication(session, identity, manifest=None, pin=None):
    evidence, data = native_publication(session)
    require(evidence is not None, "native publication receipt is missing")
    marker = json.loads(data, object_pairs_hook=pairs)
    require(isinstance(marker, dict) and type(marker.get("publication_schema")) is int and
            marker["publication_schema"] == 1 and marker.get("build_purpose") == "release" and
            marker.get("git_sha") == plan["source_sha"] and run_uuid(identity) and marker.get("run_id") == identity,
            "native publication receipt differs from the selected release run")
    if manifest is None:
        require(marker.get("publication_status") == "pending" and marker.get("publishable") is False,
                "completed native run has no pending publication")
    else:
        require(marker.get("publication_status") == "completed" and marker.get("publishable") is True and
                marker.get("manifest_name") == manifest.name and marker.get("manifest_sha256") == pin,
                "native publication receipt does not seal the selected manifest")
    return evidence

def native_session(job, record, attempt):
    if not job.get("resume", False):
        return attempt, None, None
    prior = next((a for a in reversed(record["attempts"][:-1]) if "native" in a), None)
    if prior is None:
        return attempt, None, None
    origin = prior["native"]["session_attempt"]
    session = plain(attempt.parent / ("%06d" % origin), "dir")
    previous = plain(attempt.parent / ("%06d" % prior["number"]), "dir")
    require(load(previous / "inputs.json") == {"plan_sha256": plan_hash, "job": job} and
            load(previous / "command.json") == native_command(job, session, prior["native"]["resume_run_id"]),
            "retained native invocation changed")
    native_config(job, session)
    observed = native_checkpoint(job, session)
    if observed is None:
        require(prior["native"]["run_id"] is None, "previously observed native run disappeared")
        # A preflight/sync failure may occur before DSR creates any run state.
        # Retain its files, but never reuse that uncheckpointed output directory.
        return attempt, None, None
    state_file, pin, checkpoint = observed
    identity = checkpoint["run_id"]
    require(prior["native"]["run_id"] in (None, identity), "retained native run identity changed")
    require(checkpoint["status"] != "cancelled",
            "native run is terminal and cannot be resumed; retained output requires inspection")
    plain(session / "output", "dir")
    if checkpoint["status"] == "completed":
        # DSR persists completion before publishing its manifest and marker.
        # Only a failed, observed execution with the same pending receipt may
        # ask DSR to recheck its retained targets and finish publication.
        require(prior.get("supervised") is True and prior.get("driver_exit_sha256") and
                prior["native"]["run_id"] == identity and load(previous / "native-after.json") == checkpoint,
                "completed native run lacks an observed interrupted publication")
        manifest = session / "output" / (plan["tool"] + "-" + plan["tag"] + "-manifest.json")
        completion, _ = driver_completion(job, previous, session,
                                          native_command(job, session, prior["native"]["resume_run_id"]),
                                          manifest, item=prior)
        require(completion["exit_code"] != 0 and
                completion.get("native_publication") == verify_native_publication(session, identity),
                "completed native run lacks a bound pending publication")
    write(attempt / "native-before.json", checkpoint)
    require(digest(state_file) == pin, "native checkpoint changed before resume")
    print("[release-builds] Resuming " + job["id"] + " native run " + identity, file=sys.stderr)
    return session, identity, pin

def driver_binding(job, attempt, command):
    command_file, command_bytes = observe_file(attempt / "command.json", contents=True, limit=1048576)
    inputs_file, inputs_bytes = observe_file(attempt / "inputs.json", contents=True, limit=1048576)
    require(json.loads(command_bytes, object_pairs_hook=pairs) == command and
            json.loads(inputs_bytes, object_pairs_hook=pairs) == {"plan_sha256": plan_hash, "job": job},
            "driver invocation differs from its frozen selection")
    return {"plan_sha256": plan_hash, "job_id": job["id"], "attempt": int(attempt.name),
            "command": command, "command_file": command_file, "inputs_file": inputs_file}

def driver_checkpoint(job, session):
    if job["driver"] != "dsr" or not job.get("resume", False):
        return None
    observed = native_checkpoint(job, session)
    return file_observation(observed[0]) if observed is not None else None

class DriverSupervisor:
    """A live owned fork, with the same poll/wait surface as admission Popen."""
    def __init__(self, pid):
        self.pid, self.returncode = pid, None

    def collect(self, options):
        if self.returncode is None:
            pid, status = os.waitpid(self.pid, options)
            if pid:
                self.returncode = (os.WEXITSTATUS(status) if os.WIFEXITED(status)
                                   else -os.WTERMSIG(status))
        return self.returncode

    def poll(self):
        return self.collect(os.WNOHANG)

    def wait(self):
        return self.collect(0)

def start_supervisor(job, attempt, session, command, manifest, environment):
    binding = driver_binding(job, attempt, command)
    ready_read, ready_write = os.pipe()
    try:
        pid = os.fork()
    except BaseException:
        os.close(ready_read)
        os.close(ready_write)
        raise
    if pid:
        os.close(ready_write)
        try:
            ready = os.read(ready_read, 1)
        finally:
            os.close(ready_read)
        child = DriverSupervisor(pid)
        if ready != b"1":
            child.wait()
            raise Failure("driver supervisor could not establish process custody")
        return child

    child_exit = 7
    try:
        child_exit = supervise_driver(job, attempt, session, command, manifest, environment,
                                      binding, ready_read, ready_write)
    except BaseException:
        pass
    finally:
        # Even failed diagnostics (for example ENOSPC on stderr) must never
        # unwind into the forked copy of the coordinator's cleanup handlers.
        os._exit(child_exit if type(child_exit) is int and 0 <= child_exit <= 255 else 7)

def supervise_driver(job, attempt, session, command, manifest, environment, binding, ready_read, ready_write):
    # A fork shares Python objects, not ownership of the coordinator's older
    # children. Never run its finally block or signal its inherited active map.
    os.close(ready_read)
    driver = None
    cancel_at = None
    cancel_signal = None
    handled_signals = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)

    def cancel(signum, frame):
        nonlocal cancel_at, cancel_signal
        if cancel_signal is None:
            cancel_signal = signum
            cancel_at = time.monotonic()

    def owned_children(deadline):
        # /proc may be mounted from an outer PID namespace. Translate its
        # kernel-reported *unreaped direct children* into our namespace before
        # signalling; those PIDs cannot be reused until this sole waiter reaps.
        def namespace_ids(lines):
            selected = next((line.split()[1:] for line in lines if line.startswith("NSpid:")), None)
            require(selected and all(n.isdecimal() for n in selected), "cannot inspect driver child ownership")
            return [int(n) for n in selected]
        own = namespace_ids(Path("/proc/self/status").read_text(errors="replace").splitlines())
        require(own[-1] == os.getpid(), "driver supervisor PID namespace is inconsistent")
        # The per-task children file is optional in Linux kernels. PPid is
        # always available, and a subreaper's direct children remain allocated
        # until this process reaps them, including exited zombies.
        for selected in Path("/proc").iterdir():
            require(time.monotonic() < deadline and (cancel_at is None or time.monotonic() < cancel_at + 4),
                    "driver descendant inspection exceeded its cleanup budget", 5)
            if not selected.name.isdecimal():
                continue
            try:
                lines = (selected / "status").read_text(errors="replace").splitlines()
            except (FileNotFoundError, ProcessLookupError, PermissionError):
                continue
            parent = next((line.split()[1] for line in lines if line.startswith("PPid:")), None)
            if parent != str(own[0]):
                continue
            ids = namespace_ids(lines)
            require(len(ids) >= len(own), "driver child escaped PID custody")
            yield ids[len(own) - 1]

    def settle():
        if driver is None:
            return
        if driver.returncode is None:
            kill_group(driver, signal.SIGKILL)
        # Popen must reap its actual child before broad subreaper collection:
        # otherwise subprocess could lose its status and report a false zero.
        driver.wait()
        deadline = (cancel_at + 4) if cancel_at is not None else time.monotonic() + 4
        while True:
            try:
                while os.waitpid(-1, os.WNOHANG)[0]:
                    pass
            except ChildProcessError:
                return
            for selected in owned_children(deadline):
                try:
                    os.kill(selected, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            require(time.monotonic() < deadline, "driver descendants did not stop before receipt publication", 5)
            time.sleep(0.02)

    try:
        os.setsid()
        for sig in handled_signals:
            signal.signal(sig, cancel)
        # Linux is already required for execution. Adopt orphaned descendants
        # so an escaped background writer cannot keep mutating sealed evidence.
        import ctypes
        require(ctypes.CDLL(None, use_errno=True).prctl(36, 1, 0, 0, 0) == 0,
                "cannot establish driver descendant custody", 3)
        with open(attempt / "stdout.json", "xb") as out, open(attempt / "stderr.log", "xb") as err:
            os.dup2(out.fileno(), 1)
            os.dup2(err.fileno(), 2)
        try:
            os.write(ready_write, b"1")
        except BrokenPipeError:
            # Coordinator-only death does not cancel an already selected job.
            pass
        os.close(ready_write)
        ready_write = None
        # Own the deadline here, alongside cancellation and descendant custody.
        # External timeout providers can rewrite a real signal into 2 or 124,
        # making the durable receipt disagree with the driver's actual exit.
        deadline = time.monotonic() + job["timeout"]
        driver = subprocess.Popen(command,
                                  env=environment, stdin=subprocess.DEVNULL, start_new_session=True,
                                  pass_fds=(lockfd,))
        deadline_at = None
        forwarded = False
        while driver.poll() is None:
            now = time.monotonic()
            if cancel_at is None and deadline_at is None and now >= deadline:
                deadline_at = now
            if cancel_at is not None or deadline_at is not None:
                if not forwarded:
                    kill_group(driver, signal.SIGTERM)
                    forwarded = True
                if ((cancel_at is not None and now >= cancel_at + 3) or
                        (deadline_at is not None and now >= deadline_at + 5)):
                    kill_group(driver, signal.SIGKILL)
            time.sleep(0.02)
        observed_status = driver.wait()
        settle()
        require(driver_binding(job, attempt, command) == binding, "driver invocation changed during execution")
        receipt = {"schema_version": 1, "kind": "dsr-release-driver-exit", "identity": binding,
                   "wait_status": observed_status, "exit_code": observed_status if observed_status >= 0 else 128 - observed_status,
                   "stdout": file_observation(attempt / "stdout.json"),
                   "stderr": file_observation(attempt / "stderr.log"),
                   "manifest": file_observation(manifest, optional=True),
                   "native_checkpoint": driver_checkpoint(job, session)}
        if job["driver"] == "dsr":
            receipt["native_publication"] = native_publication(session)[0]
        if deadline_at is not None:
            # A driver may handle TERM and exit zero; retain that real wait
            # status without admitting an execution that exceeded its budget.
            receipt["deadline_exceeded"] = True
            receipt["exit_code"] = 124
        # The driver can finish successfully before supervision is cancelled
        # during descendant settlement or evidence observation. Keep its actual
        # wait status, but never seal that interrupted supervision as success.
        # Evidence acquisition stays interruptible. Block these signals while
        # selecting and publishing the terminal receipt, including any already
        # pending. Signals arriving after that selection are delivered after
        # sealing and cannot revoke the selected result.
        previous_mask = signal.pthread_sigmask(signal.SIG_BLOCK, handled_signals)
        try:
            if cancel_signal is None:
                pending = signal.sigpending()
                cancel_signal = next((sig for sig in handled_signals if sig in pending), None)
            if cancel_signal is not None:
                receipt["supervisor_signal"] = int(cancel_signal)
                receipt["exit_code"] = 128 + int(cancel_signal)
            write(attempt / "driver-exit.json", receipt)
        finally:
            signal.pthread_sigmask(signal.SIG_SETMASK, previous_mask)
        return receipt["exit_code"]
    except BaseException as exc:
        try:
            settle()
        except BaseException:
            pass
        print("[release-builds] Driver supervision failed: " + str(exc), file=sys.stderr, flush=True)
        return getattr(exc, "code", 7)

def driver_completion(job, attempt, session, command, manifest, retained_manifest=None, item=None):
    if item is None:
        item = state["jobs"][job["id"]]["attempts"][-1]
    evidence, data = observe_file(attempt / "driver-exit.json", contents=True, limit=1048576)
    if "driver_exit_sha256" in item:
        require(item["driver_exit_sha256"] == evidence["sha256"], "observed driver exit receipt changed")
    else:
        item["driver_exit_sha256"] = evidence["sha256"]
        save_state()
    receipt = json.loads(data, object_pairs_hook=pairs)
    require(isinstance(receipt, dict) and set(receipt) - {"supervisor_signal", "deadline_exceeded", "native_publication"} ==
            {"schema_version", "kind", "identity", "wait_status", "exit_code", "stdout", "stderr", "manifest", "native_checkpoint"} and
            ("native_publication" not in receipt or job["driver"] == "dsr") and
            ("supervisor_signal" not in receipt or
             (type(receipt["supervisor_signal"]) is int and receipt["supervisor_signal"] in (1, 2, 15))) and
            ("deadline_exceeded" not in receipt or receipt["deadline_exceeded"] is True) and
            type(receipt["schema_version"]) is int and receipt["schema_version"] == 1 and
            receipt["kind"] == "dsr-release-driver-exit" and
            receipt["identity"] == driver_binding(job, attempt, command) and
            type(receipt["wait_status"]) is int and -64 <= receipt["wait_status"] <= 255 and
            type(receipt["exit_code"]) is int and receipt["exit_code"] ==
            (128 + receipt["supervisor_signal"] if "supervisor_signal" in receipt else
             124 if "deadline_exceeded" in receipt else
             receipt["wait_status"] if receipt["wait_status"] >= 0 else 128 - receipt["wait_status"]),
            "invalid or unrelated driver exit receipt")
    observed_manifest = file_observation(manifest, optional=True)
    if observed_manifest is None and retained_manifest is not None and receipt["manifest"] is not None:
        # A previously selected, atomically imported shard retains the exact
        # manifest bytes even after original compiler outputs go offline.
        # This never substitutes for a present but changed producer manifest.
        observed_manifest = file_observation(retained_manifest)
        observed_manifest["path"] = str(manifest)
    require(receipt["stdout"] == file_observation(attempt / "stdout.json") and
            receipt["stderr"] == file_observation(attempt / "stderr.log") and
            receipt["manifest"] == observed_manifest and
            receipt["native_checkpoint"] == driver_checkpoint(job, session),
            "driver evidence changed after its observed exit")
    if job["driver"] == "dsr":
        native_config(job, session)
        if "native_publication" in receipt:
            require(receipt["native_publication"] == native_publication(session)[0],
                    "native publication receipt changed after the observed exit")
    require(file_observation(attempt / "driver-exit.json") == evidence, "driver exit receipt changed during admission")
    return receipt, evidence

def import_job(job, attempt):
    if "archive_sha256" not in job:
        accept(job, attempt, selected(job, job["manifest"], job["artifacts_dir"], job["manifest_sha256"]))
        return
    if "github_artifact" in job:
        source = job["github_artifact"]
        transport = ["github", plan["repo"], plan["source_sha"], str(source["run_id"]), str(source["artifact_id"])]
    else:
        transport = ["local", str(plain(path(job["archive"]), "file"))]
    if "manifest" in job:
        transport = ["--manifest", str(plain(path(job["manifest"]), "file")), *transport]
    if "executable_assets" in job:
        transport = ["--mode-selection", str(attempt / "inputs.json"), *transport]
    stage = attempt / "transport"
    plain(stage)
    stage.mkdir(mode=0o700)
    write(attempt / "inputs.json", {"plan_sha256": plan_hash, "job": job})
    try:
        command = ["bash", str(module / "release_build_archive.sh"), str(stage), job["manifest_sha256"],
                   job["archive_sha256"], *transport]
        with open(attempt / "admission.log", "ab") as log:
            code = run_admission(command, log, log)
        require(code == 0, "archive acquisition failed; see " + str(attempt / "admission.log"))
        # Once accept pins a candidate, its original verified transfer must
        # survive failed admission or coordinator interruption. The marker
        # identifies this attempt's private layout; it is never byte authority.
        state["jobs"][job["id"]]["attempts"][-1]["archive_import"] = True
        accept(job, attempt, selected(job, stage / "build-manifest.json", stage / "artifacts", job["manifest_sha256"]))
    finally:
        cleanup_import_transport(job, stage)

def cleanup_import_transport(job, stage):
    # Failed or interrupted admission keeps the candidate's exact source.
    # A completed shard already owns independent, reverified payload copies.
    if state["jobs"][job["id"]]["candidate"] is None and stage.exists():
        try:
            plain(stage, "dir")
            shutil.rmtree(stage)
        except (Failure, OSError) as exc:
            print("[release-builds] Could not clean private transport " + str(stage) + ": " + str(exc), file=sys.stderr)

def recover_archive_import(job, record):
    previous = record["attempts"][-1]
    require(previous.get("archive_import") is True and "archive_sha256" in job,
            "archive candidate has no retained transfer binding", 2)
    attempt = plain(root / "attempts" / job["id"] / ("%06d" % previous["number"]), "dir")
    stage = plain(attempt / "transport", "dir")
    require(load(attempt / "inputs.json") == {"plan_sha256": plan_hash, "job": job},
            "retained archive input selection changed", 2)
    entry = selected(job, stage / "build-manifest.json", stage / "artifacts", job["manifest_sha256"])
    require(record["candidate"] == entry, "archive candidate paths or manifest pin changed", 2)
    recovery = Path(tempfile.mkdtemp(prefix="admission-recovery-", dir=attempt))
    write(recovery / "selection.json", entry)
    # Reuse the complete manifest, source, target, namespace, size and payload
    # hash gates. Neither the marker nor the old archive receipt can admit a
    # changed extracted file. No GitHub request or external archive is needed.
    try:
        accept(job, attempt, entry, recovery)
    finally:
        cleanup_import_transport(job, stage)
    print("[release-builds] Recovered pinned archive import: " + job["id"], file=sys.stderr)

def start_job(job):
    record = state["jobs"][job["id"]]
    attempt = root / "attempts" / job["id"] / ("%06d" % (len(record["attempts"]) + 1))
    attempt.parent.mkdir(parents=True, exist_ok=True)
    plain(attempt)
    item = {"number": len(record["attempts"]) + 1, "status": "starting", "exit_code": None}
    record["attempts"].append(item)
    save_state()
    environment = os.environ.copy()
    try:
        attempt.mkdir(mode=0o700)
        if job["driver"] == "import":
            import_job(job, attempt)
            return
        if job["driver"] == "dsr":
            session, resume_id, resume_pin = native_session(job, record, attempt)
            if session == attempt:
                for filename, pin in job["config_files"].items():
                    copy_pin(Path(job["config_dir"]) / filename, attempt / "config" / filename, pin)
            # Freeze all config file selectors. Preserve native host credentials
            # and toolchain environment, as the ordinary DSR builder does.
            for key in list(environment):
                if key.startswith("DSR_") or key in ("DRY_RUN", "JSON_MODE"):
                    environment.pop(key)
            cfg = str(session / "config")
            environment.update(DSR_CONFIG_DIR=cfg, DSR_CONFIG_FILE=cfg + "/config.yaml",
                               DSR_REPOS_FILE=cfg + "/repos.yaml", DSR_HOSTS_FILE=cfg + "/hosts.yaml",
                               DSR_STATE_DIR=str(session / "state"), DSR_BUILD_PLAN_SOURCE_SHA=plan["source_sha"],
                               DSR_SELECTOR_STATE_DIR=selector_state_dir)
            command = native_command(job, session, resume_id)
            manifest = session / "output" / (plan["tool"] + "-" + plan["tag"] + "-manifest.json")
            artifacts = session / "output"
        else:
            copy_pin(Path(job["toolchain_manifest"]), attempt / "toolchain.json", job["toolchain_sha256"])
            require_xwin_toolchain(job, attempt)
            if "siblings" in job:
                copy_pin(Path(job["siblings"]["path"]), attempt / "siblings.json", job["siblings"]["sha256"])
            command = xwin_command(job, attempt)
            manifest, artifacts = attempt / "run/release/build-manifest.json", attempt / "run/artifacts"
        plain(Path(command[1]), "file")
        write(attempt / "command.json", command)
        write(attempt / "inputs.json", {"plan_sha256": plan_hash, "job": job})
        if job["driver"] == "dsr" and job.get("resume", False):
            item["native"] = {"session_attempt": int(session.name), "resume_run_id": resume_id, "run_id": resume_id}
            if resume_id is not None:
                native_file = session / "state/builds" / plan["tool"] / plan["tag"] / resume_id / "state.json"
                require(digest(native_file) == resume_pin, "native state changed before driver launch")
        item.update(status="running", supervised=True)
        save_state()
        # The supervisor and actual driver both retain this inherited lock.
        # Only the supervisor can durably report the driver's actual wait status.
        proc = start_supervisor(job, attempt, session if job["driver"] == "dsr" else attempt,
                                command, manifest, environment)
        active[job["id"]] = (proc, job, attempt, manifest, artifacts)
        print("[release-builds] Started " + job["id"] + "; log: " + str(attempt / "stderr.log"), file=sys.stderr)
    except (Failure, OSError, ValueError) as exc:
        item.update(status="failed", exit_code=getattr(exc, "code", 7))
        save_state()
        print("[release-builds] " + job["id"] + ": " + str(exc), file=sys.stderr)

def accept(job, attempt, entry, admission_dir=None, completion_guard=None):
    record = state["jobs"][job["id"]]
    # Only a valid selection may be pinned: an xwin output that omits or
    # changes the selected executables fails this attempt and the retry
    # compiles again, instead of re-importing the same bad bytes forever.
    if job["driver"] == "xwin":
        require_xwin_inventory(job, Path(entry["manifest"]), entry["manifest_sha256"])
    destination = root / "completed" / job["id"]
    # Validate source, purpose and exact target/asset selection BEFORE pinning
    # a candidate. A zero-exit driver with an invalid manifest is a failed
    # attempt, not an eternally recoverable import. Use the collector's actual
    # parser; payload acquisition still happens only after the durable pin.
    # This preserves candidates with valid manifests but missing payload bytes.
    helper("_rb_shard_manifest", entry, destination, admission_dir or attempt)
    if completion_guard is not None:
        completion_guard()
    # Persist the selected manifest BEFORE importing. A crash between import
    # and the completion update can only reuse that exact pinned selection.
    record["candidate"] = entry
    save_state()
    helper("_rb_import", entry, destination, admission_dir or attempt)
    if completion_guard is not None:
        completion_guard()
    record["complete"] = entry
    record["candidate"] = None
    record["attempts"][-1].update(status="completed", exit_code=0)
    record["attempts"][-1].pop("completion_pending", None)
    save_state()

def recover_native_import(job, record, completion_guard=None):
    # A persisted candidate means the coordinator observed a zero driver exit
    # and validated its completion, then selected these exact manifest bytes.
    # This is not permission to adopt a bare 'completed' native state. Retain
    # the pin on failed import; never invoke a fresh compiler to replace it.
    previous = record["attempts"][-1]
    native = previous.get("native")
    require(isinstance(native, dict) and run_uuid(native.get("run_id")),
            "candidate has no bound native run", 2)
    attempt = plain(root / "attempts" / job["id"] / ("%06d" % previous["number"]), "dir")
    session = plain(attempt.parent / ("%06d" % native["session_attempt"]), "dir")
    candidate = record["candidate"]
    require(isinstance(candidate, dict) and sha(candidate.get("manifest_sha256")), "invalid candidate pin", 2)
    manifest = session / "output" / (plan["tool"] + "-" + plan["tag"] + "-manifest.json")
    expected = selected(job, manifest, session / "output", candidate["manifest_sha256"])
    require(candidate == expected, "candidate paths or target identity changed", 2)
    require(load(attempt / "inputs.json") == {"plan_sha256": plan_hash, "job": job} and
            load(attempt / "command.json") == native_command(job, session, native["resume_run_id"]),
            "completed native invocation changed")
    native_config(job, session)
    observed = native_checkpoint(job, session)
    require(observed is not None, "completed native checkpoint disappeared")
    _, _, checkpoint = observed
    require(checkpoint["status"] == "completed" and checkpoint["run_id"] == native["run_id"] and
            load(attempt / "native-after.json") == checkpoint, "completed native checkpoint changed")
    response = load(attempt / "stdout.json")
    require(isinstance(response, dict) and response.get("command") == "build" and
            response.get("status") == "success" and type(response.get("exit_code")) is int and
            response["exit_code"] == 0 and isinstance(response.get("details"), dict) and
            response["details"].get("manifest") == str(manifest), "completed native envelope changed")
    require(digest(manifest) == candidate["manifest_sha256"], "selected native manifest changed")
    value = load(manifest)
    require(isinstance(value, dict) and value.get("run_id") == native["run_id"], "candidate native run changed")
    recovery = Path(tempfile.mkdtemp(prefix="admission-recovery-", dir=attempt))
    write(recovery / "selection.json", candidate)
    accept(job, attempt, candidate, recovery, completion_guard)
    print("[release-builds] Recovered completed native import: " + job["id"], file=sys.stderr)

def recover_compiled_import(job, record):
    # Selection happened only after a zero driver exit and completion admission.
    # Import failure is not compilation failure: never discard that selection
    # or run another compiler merely because the original payload is missing.
    previous = record["attempts"][-1]
    completion_guard = (imported_completion_guard(job, record["candidate"])
                        if previous.get("supervised") is True else None)
    if job["driver"] == "dsr" and job.get("resume", False):
        recover_native_import(job, record, completion_guard)
        return
    attempt = plain(root / "attempts" / job["id"] / ("%06d" % previous["number"]), "dir")
    candidate = record["candidate"]
    require(isinstance(candidate, dict) and sha(candidate.get("manifest_sha256")), "invalid candidate pin", 2)
    if job["driver"] == "dsr":
        artifacts = attempt / "output"
        manifest = artifacts / (plan["tool"] + "-" + plan["tag"] + "-manifest.json")
        command = native_command(job, attempt)
    else:
        artifacts = attempt / "run/artifacts"
        manifest = attempt / "run/release/build-manifest.json"
        command = xwin_command(job, attempt)
    require(candidate == selected(job, manifest, artifacts, candidate["manifest_sha256"]),
            "candidate paths or target identity changed", 2)
    require(load(attempt / "inputs.json") == {"plan_sha256": plan_hash, "job": job} and
            load(attempt / "command.json") == command, "completed compiler invocation changed")
    require(digest(manifest) == candidate["manifest_sha256"], "selected compiler manifest changed")
    response = load(attempt / "stdout.json")
    require(isinstance(response, dict) and type(response.get("exit_code")) is int and response["exit_code"] == 0,
            "completed compiler envelope changed")
    if job["driver"] == "dsr":
        native_config(job, attempt)
        require(response.get("command") == "build" and response.get("status") == "success" and
                isinstance(response.get("details"), dict) and response["details"].get("manifest") == str(manifest),
                "completed native envelope changed")
    else:
        require(response.get("kind") == "dsr-xwin-build" and response.get("status") == "verified" and
                response.get("target") == xwin_target(job) and
                response.get("release_manifest") == {"path": str(manifest), "sha256": candidate["manifest_sha256"]},
                "completed xwin envelope changed")
        require_xwin_toolchain(job, attempt)
        if "siblings" in job:
            require(digest(attempt / "siblings.json") == job["siblings"]["sha256"], "sibling plan changed")
    recovery = Path(tempfile.mkdtemp(prefix="admission-recovery-", dir=attempt))
    write(recovery / "selection.json", candidate)
    # Reuse the full collector, including exact xwin binary-set admission. A
    # successful receipt alone cannot import damaged or incomplete payloads.
    accept(job, attempt, candidate, recovery, completion_guard)
    print("[release-builds] Recovered completed compiler import: " + job["id"], file=sys.stderr)

def attempt_paths(job, attempt):
    session = attempt
    if job["driver"] == "dsr":
        native = state["jobs"][job["id"]]["attempts"][-1].get("native")
        if job.get("resume", False):
            require(isinstance(native, dict), "supervised native attempt has no session binding")
            session = plain(attempt.parent / ("%06d" % native["session_attempt"]), "dir")
        command = native_command(job, session, native["resume_run_id"] if native else None)
        artifacts = session / "output"
        manifest = artifacts / (plan["tool"] + "-" + plan["tag"] + "-manifest.json")
    else:
        command = xwin_command(job, attempt)
        manifest, artifacts = attempt / "run/release/build-manifest.json", attempt / "run/artifacts"
    return session, command, manifest, artifacts

def imported_completion_guard(job, entry, retained_manifest=None):
    previous = state["jobs"][job["id"]]["attempts"][-1]
    attempt = plain(root / "attempts" / job["id"] / ("%06d" % previous["number"]), "dir")
    session, command, manifest, _ = attempt_paths(job, attempt)
    completion, evidence = driver_completion(job, attempt, session, command, manifest, retained_manifest)
    require(completion["exit_code"] == 0 and completion["manifest"] is not None and
            completion["manifest"]["sha256"] == entry["manifest_sha256"],
            "compiler candidate differs from its observed successful exit")
    def guard():
        current, current_evidence = driver_completion(job, attempt, session, command, manifest, retained_manifest)
        require(current == completion and current_evidence == evidence,
                "driver exit receipt changed before recovered completion")
    return guard

def finish_observed_job(job, attempt, session, manifest, artifacts, completion, admission_dir=None, completion_guard=None):
    code = completion["exit_code"]
    record = state["jobs"][job["id"]]
    reopening = False
    if job["driver"] == "dsr" and job.get("resume", False):
        native = record["attempts"][-1]["native"]
        native_config(job, session)
        observed = native_checkpoint(job, session)
        if observed is not None:
            _, _, checkpoint = observed
            require(native["run_id"] in (None, checkpoint["run_id"]), "native builder switched run identity")
            native["run_id"] = checkpoint["run_id"]
            after = attempt / "native-after.json"
            if after.exists() or after.is_symlink():
                require(load(after) == checkpoint, "retained native completion observation changed")
            else:
                write(after, checkpoint)
        else:
            require(native["run_id"] is None, "native builder removed its bound checkpoint")
        if code == 0:
            native_manifest = load(manifest)
            require(observed is not None and checkpoint["status"] == "completed" and
                    isinstance(native_manifest, dict) and native_manifest.get("run_id") == native["run_id"],
                    "native success does not bind its completed run")
            if native["resume_run_id"] is not None:
                before = load(attempt / "native-before.json")
                require(isinstance(before, dict) and before.get("run_id") == native["run_id"],
                        "invalid native checkpoint observation before resume")
                reopening = before.get("status") == "completed"
    require(code == 0, "builder exited " + str(code), code)
    response = load(attempt / "stdout.json")
    require(isinstance(response, dict) and type(response.get("exit_code")) is int,
            "builder did not return a typed completion object")
    if job["driver"] == "dsr":
        require(response.get("command") == "build" and response.get("status") == "success" and response.get("exit_code") == 0 and
                isinstance(response.get("details"), dict) and response["details"].get("manifest") == str(manifest),
                "native completion envelope does not bind its manifest")
        native_config(job, session)
    else:
        require(response.get("kind") == "dsr-xwin-build" and response.get("status") == "verified" and response.get("exit_code") == 0 and
                response.get("target") == xwin_target(job) and
                response.get("release_manifest") == {"path": str(manifest), "sha256": digest(manifest)}, "xwin completion receipt does not bind its manifest")
        require_xwin_toolchain(job, attempt)
        if "siblings" in job:
            require(digest(attempt / "siblings.json") == job["siblings"]["sha256"], "sibling plan changed")
    require(completion["manifest"] is not None and
            file_observation(manifest) == completion["manifest"], "observed compiler manifest changed")
    if job["driver"] == "dsr" and (reopening or native_publication(session)[0] is not None):
        value = native_manifest if job.get("resume", False) else load(manifest)
        require(isinstance(value, dict), "invalid native release manifest")
        verify_native_publication(session, value.get("run_id"), manifest, completion["manifest"]["sha256"])
    # Never repin whatever manifest happens to be present during recovery.
    accept(job, attempt, selected(job, manifest, artifacts, completion["manifest"]["sha256"]),
           admission_dir, completion_guard)

def complete_supervised_attempt(job, attempt, recovery=False):
    record = state["jobs"][job["id"]]
    item = record["attempts"][-1]
    completion = None
    receipt = attempt / "driver-exit.json"
    if receipt.exists() or receipt.is_symlink():
        item["completion_pending"] = True
        save_state()
    try:
        session, command, manifest, artifacts = attempt_paths(job, attempt)
        completion, evidence = driver_completion(job, attempt, session, command, manifest)
        directory = Path(tempfile.mkdtemp(prefix="driver-admission-recovery-", dir=attempt)) if recovery else None
        def completion_guard():
            current, current_evidence = driver_completion(job, attempt, session, command, manifest)
            require(current == completion and current_evidence == evidence,
                    "driver exit receipt changed before completion")
        finish_observed_job(job, attempt, session, manifest, artifacts, completion, directory, completion_guard)
    except (Failure, OSError, ValueError) as exc:
        if completion is not None:
            try:
                # A genuinely invalid producer remains eligible for the old
                # retry policy. Changed observed evidence must stay selected,
                # incomplete, and unavailable to a fresh compiler fallback.
                driver_completion(job, attempt, session, command, manifest)
                item.pop("completion_pending", None)
            except (Failure, OSError, ValueError):
                pass
        item.update(status="failed", exit_code=getattr(exc, "code", 7))
        save_state()
        print("[release-builds] " + job["id"] + ": " + str(exc), file=sys.stderr)

def finish_job(item):
    proc, job, attempt, _, _ = item
    proc.wait()
    complete_supervised_attempt(job, attempt)

try:
    class Parser(argparse.ArgumentParser):
        def error(self, message):
            raise Failure(message, 4)
        def print_help(self, file=None):
            if json_mode:
                emit(dict(status="help", exit_code=0, help=self.format_help(), publishable=False))
            else:
                super().print_help(file)
    parser = Parser(prog="dsr release build-plan" if public_cli else None, allow_abbrev=not public_cli,
                    description="Run pinned DSR/xwin/import jobs, resume verified builds, and assemble a local release bundle.")
    parser.add_argument("--plan", required=True)
    parser.add_argument("--add-plan", action="append", default=[], metavar="FILE",
                        help="merge another reviewed plan for the same release (repeatable)")
    parser.add_argument("--output-dir", required=True)
    parser.add_argument("--jobs", type=int, default=1)
    parser.add_argument("--only-job", action="append", default=[], metavar="ID",
                        help="start or recover only this job in the full release plan (repeatable)")
    parser.add_argument("--admission-timeout", type=int, default=900)
    parser.add_argument("--dry-run", "-n", action="store_true")
    # argparse otherwise accepts repeated flags and silently keeps the last one.
    flags = [a.split("=", 1)[0] for a in options if a.startswith("--")]
    single_flags = [flag for flag in flags if flag not in ("--add-plan", "--only-job")]
    require(len(single_flags) == len(set(single_flags)), "repeated build-plan option", 4)
    args = parser.parse_args(options)
    require(integer(args.jobs, 1, 32), "jobs must be 1..32", 4)
    require(integer(args.admission_timeout, 1, 86400), "admission-timeout must be 1..86400 seconds", 4)
    root = path(args.output_dir)
    plain(root)
    plan = read_plans(args.plan, args.add_plan)
    jobs_by_id = {job["id"]: job for job in plan["builds"]}
    selected_ids = set(args.only_job or jobs_by_id)
    require(len(args.only_job) == len(set(args.only_job)), "duplicate --only-job selection", 4)
    require(selected_ids <= jobs_by_id.keys(), "unknown job in --only-job selection", 4)
    selected_drivers = {jobs_by_id[identity]["driver"] for identity in selected_ids}
    selector_state_dir = selector_directory() if "dsr" in selected_drivers else None
    selection = {"selected_builds": sorted(selected_ids)} if args.only_job else {}
    plan_hash = hashlib.sha256(canonical(plan)).hexdigest()
    require(os.environ.get("DRY_RUN", "false") in ("true", "false"), "invalid DRY_RUN", 4)
    if args.dry_run or os.environ.get("DRY_RUN") == "true":
        emit({"kind": "dsr-release-builds", "status": "planned", "exit_code": 0, "dry_run": True,
              "publishable": False, "plan": plan, "plan_sha256": plan_hash, "jobs": args.jobs,
              "admission_timeout": args.admission_timeout, **selection})
        sys.exit(0)
    imports_only = selected_drivers == {"import"}
    require(sys.platform.startswith("linux") or (sys.platform == "darwin" and imports_only),
            "build-plan compiler supervision requires Linux; macOS can import verified builds", 3)
    # Imported shards use inherited fcntl locks and the bundle's portable
    # hash reader. Linux compiler workers still require the native tools.
    for tool in (("bash", "jq") if imports_only else ("bash", "jq", "flock", "sha256sum")):
        require(shutil.which(tool), "missing dependency: " + tool, 3)
    if imports_only:
        require(shutil.which("sha256sum") or shutil.which("shasum"), "missing SHA-256 tooling", 3)
    # Evaluate the canonical native policy only after validating every driver.
    # Importing completed artifacts starts no compiler. Any selected compiler
    # still requires admission before the coordinator creates state.
    policy = subprocess.run(["bash", "-c",
        'source "$1/guardrails.sh" || exit $?; '
        'dsr_native_rch_policy release-build-plan "${RCH_REQUIRE_REMOTE:-}" dsr-release-builds',
        "release-build-policy", sys.argv[1]], capture_output=True)
    if policy.returncode:
        require(bool(policy.stdout), "native policy evaluation failed", policy.returncode)
        refusal = json.loads(policy.stdout, object_pairs_hook=pairs)
        if not (policy.returncode == 4 and
                refusal.get("reason_code") == "RCH_REQUIRED_NATIVE_UNAVAILABLE" and
                imports_only):
            sys.stderr.buffer.write(policy.stderr)
            emit(refusal)
            sys.exit(policy.returncode)
    plain(root.parent, "dir")
    root.mkdir(mode=0o700, exist_ok=True)
    plain(root, "dir")
    lock_path = plain(root / "lock")
    rawfd = os.open(lock_path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    require(stat.S_ISREG(os.fstat(rawfd).st_mode), "invalid coordinator lock", 2)
    lockfd = fcntl.fcntl(rawfd, fcntl.F_DUPFD, 64)
    os.close(rawfd)
    try:
        fcntl.flock(lockfd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        raise Failure("build-plan execution is already active", 2)
    lock_identity = (os.fstat(lockfd).st_dev, os.fstat(lockfd).st_ino)
    require(lock_identity ==
            (lock_path.stat().st_dev, lock_path.stat().st_ino), "lock identity changed", 2)
    if (root / "state.json").exists() or (root / "state.json").is_symlink():
        state = load(root / "state.json")
        require(isinstance(state, dict) and state.get("kind") == "dsr-release-build-state" and state.get("schema_version") == 1 and
                state.get("plan") == plan and state.get("plan_sha256") == plan_hash and
                isinstance(state.get("jobs"), dict) and set(state["jobs"]) == {j["id"] for j in plan["builds"]}, "conflicting or damaged build state", 2)
        require(load(root / "plan.json") == plan, "retained plan changed", 2)
    else:
        require({p.name for p in root.iterdir()} <= {"lock", "plan.json"}, "refusing an unrelated output directory", 2)
        state = {"schema_version": 1, "kind": "dsr-release-build-state", "run_id": str(uuid.uuid4()),
                 "plan": plan, "plan_sha256": plan_hash,
                 "jobs": {j["id"]: {"attempts": [], "complete": None, "candidate": None} for j in plan["builds"]}}
        if (root / "plan.json").exists() or (root / "plan.json").is_symlink():
            require(load(root / "plan.json") == plan, "conflicting interrupted initialization", 2)
        else:
            write(root / "plan.json", plan)
        write(root / "state.json", state)
    state_hash = digest(root / "state.json")
    for dirname in ("attempts", "completed"):
        plain(root / dirname)
        (root / dirname).mkdir(mode=0o700, exist_ok=True)
    require({p.name for p in (root / "completed").iterdir()} <= set(state["jobs"]), "unexpected completed build")
    queued = []
    for job in plan["builds"]:
        require(not interrupted, "build-plan execution interrupted", 5)
        record = state["jobs"][job["id"]]
        require(isinstance(record, dict) and set(record) == {"attempts", "complete", "candidate"} and
                isinstance(record["attempts"], list), "invalid job checkpoint", 2)
        for number, attempt in enumerate(record["attempts"], 1):
            require(isinstance(attempt, dict) and {"number", "status", "exit_code"} <= set(attempt) <=
                    {"number", "status", "exit_code", "native", "supervised", "completion_pending", "driver_exit_sha256", "archive_import"} and attempt["number"] == number and
                    attempt["status"] in ("starting", "running", "failed", "interrupted", "completed") and
                    (attempt["exit_code"] is None or integer(attempt["exit_code"], 0, 255)), "invalid attempt checkpoint", 2)
            require(("supervised" not in attempt or (attempt["supervised"] is True and job["driver"] in ("dsr", "xwin"))) and
                    ("completion_pending" not in attempt or (attempt["completion_pending"] is True and attempt.get("supervised") is True)) and
                    ("driver_exit_sha256" not in attempt or (sha(attempt["driver_exit_sha256"]) and attempt.get("supervised") is True)) and
                    ("archive_import" not in attempt or (attempt["archive_import"] is True and
                     job["driver"] == "import" and "archive_sha256" in job)),
                    "invalid driver completion binding", 2)
            if "native" in attempt:
                native = attempt["native"]
                require(job["driver"] == "dsr" and job.get("resume", False) and isinstance(native, dict) and
                        set(native) == {"session_attempt", "resume_run_id", "run_id"} and
                        integer(native["session_attempt"], 1, number) and
                        (native["run_id"] is None or run_uuid(native["run_id"])) and
                        (native["resume_run_id"] is None or (run_uuid(native["resume_run_id"]) and
                         native["resume_run_id"] == native["run_id"] and native["session_attempt"] < number)),
                        "invalid native resume binding", 2)
                owner = record["attempts"][native["session_attempt"] - 1].get("native", {})
                require(owner.get("session_attempt") == native["session_attempt"] and owner.get("resume_run_id") is None and
                        owner.get("run_id") in (None, native["run_id"]), "native session ownership changed", 2)
        # Reverify every acknowledged checkpoint before reporting completion.
        # Leave unselected unfinished jobs and their recovery evidence untouched.
        if job["id"] not in selected_ids and record["complete"] is None:
            continue
        destination = root / "completed" / job["id"]
        entry = record["complete"] or record["candidate"]
        if destination.exists() or destination.is_symlink():
            recovering_candidate = record["complete"] is None
            require(isinstance(entry, dict) and record["attempts"] and entry.get("id") == job["id"] and entry.get("targets") == job["targets"] and
                    sha(entry.get("manifest_sha256")), "unbound completed build", 2)
            if job["driver"] == "import":
                require(entry["manifest_sha256"] == job["manifest_sha256"], "completed import differs from the plan pin", 2)
            require(("variants" in entry) == ("variants" in job) and entry.get("variants") == job.get("variants"),
                    "completed build compiler selection changed", 2)
            require(("asset_names" in entry) == ("asset_names" in job) and entry.get("asset_names") == job.get("asset_names"),
                    "completed build asset ownership changed", 2)
            require(("executable_assets" in entry) == ("executable_assets" in job) and
                    entry.get("executable_assets") == job.get("executable_assets"),
                    "completed build executable selection changed", 2)
            try:
                completion_guard = (imported_completion_guard(job, entry, destination / "build-manifest.json")
                                    if record["complete"] is None and record["attempts"][-1].get("supervised") is True else None)
                with tempfile.TemporaryDirectory(prefix=".verify-", dir=root) as temporary:
                    helper("_rb_verify_shard", entry, destination, Path(temporary))
                if completion_guard is not None:
                    completion_guard()
            except (Failure, OSError, ValueError, TypeError, KeyError) as exc:
                if record["complete"] is not None:
                    raise
                record["attempts"][-1].update(status="failed", exit_code=getattr(exc, "code", 7))
                if record["attempts"][-1].get("supervised") is True:
                    record["attempts"][-1]["completion_pending"] = True
                save_state()
                print("[release-builds] " + job["id"] + ": " + str(exc), file=sys.stderr)
                continue
            record["complete"], record["candidate"] = entry, None
            record["attempts"][-1].update(status="completed", exit_code=0)
            record["attempts"][-1].pop("completion_pending", None)
            if recovering_candidate and record["attempts"][-1].get("archive_import") is True:
                # An interrupted acknowledgement can leave the atomic shard
                # in place while the source transport still occupies disk.
                # Save its verified completion before retiring that source.
                save_state()
                cleanup_import_transport(job, root / "attempts" / job["id"] /
                                         ("%06d" % record["attempts"][-1]["number"]) / "transport")
        else:
            require(record["complete"] is None, "completed build disappeared")
            if record["candidate"] is not None and (job["driver"] in ("dsr", "xwin") or
                    (job["driver"] == "import" and "archive_sha256" in job)):
                try:
                    require(record["attempts"], "import candidate has no attempt", 2)
                    if job["driver"] == "import":
                        recover_archive_import(job, record)
                    else:
                        recover_compiled_import(job, record)
                except (Failure, OSError, ValueError, TypeError, KeyError) as exc:
                    if record["attempts"]:
                        record["attempts"][-1].update(status="failed", exit_code=getattr(exc, "code", 7))
                    save_state()
                    print("[release-builds] " + job["id"] + ": " + str(exc), file=sys.stderr)
                # Both success and rejection finish this job's work for this
                # invocation. Independent queued jobs may still make progress.
                continue
            if record["attempts"]:
                previous = record["attempts"][-1]
                attempt = root / "attempts" / job["id"] / ("%06d" % previous["number"])
                receipt = attempt / "driver-exit.json"
                if previous.get("supervised") is True and (previous.get("completion_pending") is True or
                        (previous["status"] in ("running", "starting") and (receipt.exists() or receipt.is_symlink()))):
                    complete_supervised_attempt(job, attempt, recovery=True)
                    # A success observed after coordinator death is recovered
                    # in place. Corrupt observed evidence stays pinned; genuine
                    # failed commands retain the existing explicit retry policy.
                    if record["complete"] is not None or record["candidate"] is not None or previous.get("completion_pending") is True:
                        continue
                    if previous.get("driver_exit_sha256") and previous["exit_code"] == 0:
                        continue
            if record["attempts"] and record["attempts"][-1]["status"] in ("running", "starting"):
                record["attempts"][-1].update(status="interrupted", exit_code=5)
            record["candidate"] = None
            queued.append(job)
    save_state()
    # Work-conserving bounded scheduling; one failed job does not cancel useful
    # independent builds. Failed attempts are never silently overwritten.
    while queued or active:
        if interrupted:
            raise Failure("build-plan execution interrupted", 5)
        while queued and len(active) < args.jobs:
            start_job(queued.pop(0))
            if interrupted:
                break
        for identity, item in list(active.items()):
            if item[0].poll() is not None:
                active.pop(identity)
                finish_job(item)
        if active:
            time.sleep(0.05)
    save_state()
    require(not interrupted, "build-plan execution interrupted", 5)
    unfinished = [identity for identity in jobs_by_id if state["jobs"][identity]["complete"] is None]
    failed = [identity for identity in unfinished if identity in selected_ids]
    status = "incomplete" if failed else "staged" if unfinished else "verified"
    result = {"kind": "dsr-release-builds", "status": status, "exit_code": 1 if failed else 0,
              "dry_run": False, "publishable": not unfinished, "output_dir": str(root), "plan_sha256": plan_hash,
              "failed_builds": failed, "completed_builds": len(jobs_by_id) - len(unfinished),
              "admission_timeout": args.admission_timeout, **selection}
    if args.only_job:
        result["deferred_builds"] = [identity for identity in unfinished if identity not in selected_ids]
    if not unfinished:
        collection = {key: plan[key] for key in ("schema_version", "repo", "tool", "tag", "source_sha", "required_targets")}
        if "required_assets" in plan:
            collection["required_assets"] = plan["required_assets"]
        if "required_variants" in plan:
            collection["required_variants"] = plan["required_variants"]
        collection["builds"] = [selected(j, root / "completed" / j["id"] / "build-manifest.json", root / "completed" / j["id"] / "artifacts",
                                          state["jobs"][j["id"]]["complete"]["manifest_sha256"]) for j in plan["builds"]]
        if (root / "build-set.json").exists():
            require(load(root / "build-set.json") == collection, "completed build-set identity changed")
        else:
            write(root / "build-set.json", collection)
        require(digest(root / "state.json") == state_hash and load(root / "plan.json") == plan, "state changed before collection", 2)
        with tempfile.TemporaryDirectory(prefix=".collect-result-", dir=root) as temporary:
            result_path = Path(temporary) / "bundle.json"
            with open(result_path, "wb") as output:
                code = run_admission(["bash", str(module / "release_bundle.sh"), "--plan", str(root / "build-set.json"),
                                      "--output-dir", str(root / "bundle")], output)
            require(code == 0, "complete build-set failed bundle admission", code if 0 < code < 256 else 7)
            bundle = load(result_path)
        require(bundle.get("status") == "verified" and bundle.get("publishable") is True, "collector did not verify the build set")
        result.update(bundle=bundle, build_set=str(root / "build-set.json"), build_set_sha256=digest(root / "build-set.json"))
    require(not interrupted, "build-plan execution interrupted", 5)
    emit(result)
    sys.exit(result["exit_code"])
except (Failure, OSError, ValueError, TypeError, KeyError) as error:
    code = getattr(error, "code", 7)
    print("[release-builds] " + str(error), file=sys.stderr)
    emit({"kind": "dsr-release-builds", "status": "error", "exit_code": code,
          "publishable": False, "error": str(error)})
    sys.exit(code)
finally:
    # Only this invocation's owned process groups are signaled. Retain the
    # coordinator lock until all of them are dead, including timeout children.
    for item in active.values():
        # The supervisor records the cause independently of the signal used
        # to stop the compiler. Preserve the caller's first HUP/INT/TERM.
        kill_group(item[0], interrupted or signal.SIGTERM)
    if active:
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline and any(i[0].poll() is None for i in active.values()):
            time.sleep(0.05)
    for item in active.values():
        kill_group(item[0], signal.SIGKILL)
        item[0].wait()
    if lockfd is not None:
        os.close(lockfd)
PY
}

release_build_plan() ( _rbuild_execute "$@"; )

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    _rbuild_execute "$@"
fi
