#!/usr/bin/env bash
# Public generator -> standalone installer -> genuine executable families.
# Archive verification, selection, staging, rollback and compilation are real;
# only GitHub release transport and a one-shot filesystem failure are fixtures.
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
# Run the identical public integration against a retained baseline checkout.
ROOT="${DSR_TEST_ROOT:-$ROOT}"
MODE="${1:-}"
[[ $# -eq 0 || ( $# -eq 1 && ( "$MODE" == --go-bun-source-only || "$MODE" == --go-ldflags-only || "$MODE" == --cargo-features-only ||
    "$MODE" == --rust-toolchain-only ) ) ]] || {
    printf 'Usage: %s [--go-bun-source-only|--go-ldflags-only|--cargo-features-only|--rust-toolchain-only]\n' "$0" >&2
    exit 4
}
# Source cases intentionally use Git's local URL rewrite with no GitHub login.
export DSR_GH_TOKEN='' GITHUB_TOKEN='' GH_TOKEN=''
gh() { return 1; }
export -f gh
dependencies=(bash python3 git jq yq tar gzip ps)
if [[ "$MODE" == --go-bun-source-only || "$MODE" == --go-ldflags-only ]]; then dependencies+=(go)
else dependencies+=(rustc cargo); fi
for dependency in "${dependencies[@]}"; do
    command -v "$dependency" >/dev/null 2>&1 || {
        printf 'SKIP: generated workspace installer requires %s\n' "$dependency"
        exit 0
    }
done
case "$(uname -s)/$(uname -m)" in
    Linux/x86_64|Linux/amd64) PLATFORM=linux/amd64; TRIPLE=x86_64-unknown-linux-gnu ;;
    Linux/aarch64|Linux/arm64) PLATFORM=linux/arm64; TRIPLE=aarch64-unknown-linux-gnu ;;
    Darwin/x86_64) PLATFORM=darwin/amd64; TRIPLE=x86_64-apple-darwin ;;
    Darwin/arm64) PLATFORM=darwin/arm64; TRIPLE=aarch64-apple-darwin ;;
    *) printf 'SKIP: no native Rust fixture for this platform\n'; exit 0 ;;
esac
WORK=$(mktemp -d "${TMPDIR:-/tmp}/dsr-workspace-installer.XXXXXXXX") || exit 1
printf 'Evidence: %s\n' "$WORK"
python3 - "$ROOT" "$WORK" "$PLATFORM" "$TRIPLE" "$MODE" <<'PY'
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import signal
import shlex
import stat
import subprocess
import sys
import tarfile
import time
import zipfile

root, work = map(Path, sys.argv[1:3])
platform, triple = sys.argv[3:5]
source_families_only = sys.argv[5] == "--go-bun-source-only"
go_ldflags_only = sys.argv[5] == "--go-ldflags-only"
cargo_features_only = sys.argv[5] == "--cargo-features-only"
rust_toolchain_only = sys.argv[5] == "--rust-toolchain-only"
names = ["nativefamily", "family-helper", "family-agent"]
passed = failed = sequence = 0
env = os.environ.copy()
env.update(DSR_CONFIG_DIR=str(work / "config"), DSR_STATE_DIR=str(work / "state"),
           DSR_CACHE_DIR=str(work / "dsr-cache"), CARGO_HOME=str(work / "cargo-home"),
           GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=str(work / "gitconfig"),
           NO_COLOR="1", CARGO_NET_OFFLINE="true")
for directory in ["config/repos.d", "state", "cargo-home", "payloads", "archives", "transports"]:
    (work / directory).mkdir(parents=True)


def check(label, condition):
    global passed, failed
    if condition:
        passed += 1
        print("PASS: " + label, flush=True)
    else:
        failed += 1
        print("FAIL: " + label, flush=True)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def command(label, args, selected_env=None, timeout=90):
    global sequence
    sequence += 1
    result = subprocess.run([str(arg) for arg in args], env=selected_env or env,
                            cwd=work, capture_output=True, timeout=timeout)
    prefix = work / f"{sequence:03d}-{label}"
    prefix.with_suffix(".out").write_bytes(result.stdout)
    prefix.with_suffix(".log").write_bytes(result.stderr)
    return result


def required(label, args, **kwargs):
    result = command(label, args, **kwargs)
    if result.returncode:
        raise RuntimeError(f"{label} failed ({result.returncode}): {result.stderr.decode(errors='replace')}")
    return result


def document(label, result, success):
    # json.loads rejects logs or a second document on stdout.
    try:
        value = json.loads(result.stdout)
    except (ValueError, UnicodeDecodeError):
        value = {}
    check(label + " emits one JSON object", isinstance(value, dict) and bool(value))
    check(label + " reports matching status", value.get("status") == ("success" if success else "error"))
    return value


def snapshot(directory, inodes=False):
    result = {}
    if not directory.exists():
        return result
    for path in sorted(directory.rglob("*")):
        info = path.lstat()
        entry = [stat.S_IFMT(info.st_mode), stat.S_IMODE(info.st_mode)]
        if path.is_symlink():
            entry.append(os.readlink(path))
        elif path.is_file():
            entry.append(digest(path))
        if inodes:
            entry.append(info.st_ino)
        result[str(path.relative_to(directory))] = entry
    return result


def archive(label, version, members=None, unsafe=None):
    path = work / "archives" / f"{label}.tar.gz"
    entries = members if members is not None else [(name, name) for name in names]
    with tarfile.open(path, "w:gz") as tar:
        for member, payload in entries:
            tar.add(work / "payloads" / version / payload, arcname=member, recursive=False)
        if unsafe:
            member = tarfile.TarInfo(unsafe)
            member.size = 7
            member.mode = 0o755
            tar.addfile(member, io.BytesIO(b"unsafe\n"))
    asset = f"nativefamily-{version}-{triple}.tar.gz"
    Path(str(path) + ".sha256").write_text(f"{digest(path)}  {asset}\n")
    return path


def config(override=None, family=None):
    value = {"tool_name": "nativefamily", "repo": "example/nativefamily",
             "binary_name": names[0], "language": "rust", "targets": [platform],
             "target_triples": {platform: triple},
             "artifact_naming": "${name}-${version}-${target_triple}.${ext}",
             "archive_format": {"linux": "tar.gz", "darwin": "tar.gz"},
             "workspace_binaries": names if family is None else family}
    if override is not None:
        value["workspace_binaries_by_target"] = {platform: override}
    # JSON is YAML and preserves exact scalar/list types for the real parser.
    (work / "config/repos.d/nativefamily.yaml").write_text(json.dumps(value) + "\n")


def generate(label):
    destination = work / ("generated-" + label)
    result = command("generate-" + label,
                     ["bash", root / "dsr", "--json", "installer", "generate", "nativefamily",
                      "--output-dir", destination])
    check(label + " public generator succeeds", result.returncode == 0)
    value = document(label + " generator", result, result.returncode == 0)
    check(label + " generator envelope names public command", value.get("command") == "installer"
          and value.get("exit_code") == result.returncode)
    script = destination / "nativefamily/install.sh"
    check(label + " generated standalone script exists", script.is_file())
    if not script.is_file():
        raise RuntimeError(result.stderr.decode(errors="replace"))
    required("syntax-" + label, ["bash", "-n", script])
    return script


def install(label, script, destination, version="1.2.3", payload=None,
            cache=None, extra=(), selected_env=None, success=True, expected_status=None):
    args = ["bash", script, "--dir", destination,
            "--cache-dir", cache or work / "cache", "--non-interactive", "--json", "--no-skills"]
    if version is not None:
        args.extend(["--version", "v" + version])
    if payload is not None:
        args.extend(["--offline", payload])
    result = command(label, [*args, *extra], selected_env=selected_env, timeout=120)
    check(label + " exit status", (result.returncode == 0) == success)
    if expected_status is not None:
        check(label + " exact failure status", result.returncode == expected_status)
    value = document(label, result, success)
    if (result.returncode == 0) != success:
        print(result.stderr.decode(errors="replace"), file=sys.stderr)
    return value


def family(label, destination, version, expected=names, receipt=None):
    for name in expected:
        path = destination / name
        check(label + " installs executable " + name, path.is_file() and os.access(path, os.X_OK))
        if path.is_file() and os.access(path, os.X_OK):
            result = command(label + "-version-" + name, [path, "--version"])
            check(label + " executes selected " + name,
                  result.returncode == 0 and result.stdout.decode().strip() == f"{name} {version}")
    if receipt is None:
        return
    binaries = receipt.get("binaries", [])
    check(label + " reports exact executable family",
          isinstance(binaries, list) and [entry.get("name") for entry in binaries] == list(expected))
    check(label + " retains primary path", receipt.get("path") == str(destination / names[0]))
    for name in expected:
        matches = [entry for entry in binaries if isinstance(entry, dict) and entry.get("name") == name]
        path = destination / name
        check(label + " receipt binds installed bytes of " + name,
              len(matches) == 1 and path.is_file() and matches[0].get("path") == str(path)
              and matches[0].get("sha256") == digest(path)
              and matches[0].get("size_bytes") == path.stat().st_size)


def source_language_families():
    # Genuine public generation, pinned Git checkout, native compilers, receipt
    # validation and installation. Only GitHub transport is redirected locally;
    # the compiler wrappers record argv and always execute the real programs.
    selected = [names[0], names[1], "compiler.log"]
    tools = work / "source-tools"
    tools.mkdir()
    calls = work / "source-calls"
    release_calls = work / "release-calls"
    native_env = env | {
        "HOME": str(work / "source-home"),
        "GOCACHE": env.get("DSR_TEST_GO_CACHE", str(work / "go-cache")),
        "GOPATH": str(work / "go-home"), "GOPROXY": "off", "GOSUMDB": "off",
        "GOMAXPROCS": "2", "BUN_INSTALL_CACHE_DIR": str(work / "bun-cache"),
        "FAMILY_COMPILER_CALLS": str(calls), "FAMILY_RELEASE_CALLS": str(release_calls),
        "FAMILY_RELEASE_MODE": "unavailable",
    }
    Path(native_env["HOME"]).mkdir()
    for compiler in ["go", "bun"]:
        real = shutil.which(compiler)
        if real:
            wrapper = tools / compiler
            wrapper.write_text("#!/usr/bin/env bash\nset -uo pipefail\n"
                               f"printf '%s\\n' \"{compiler} $*\" >> \"$FAMILY_COMPILER_CALLS\"\n"
                               f"exec {shlex.quote(real)} \"$@\"\n")
            wrapper.chmod(0o755)
    curl = tools / "curl"
    curl.write_text("""#!/usr/bin/env python3
import json, os, pathlib, sys
args = iter(sys.argv[1:])
url = destination = write_out = ''
for arg in args:
    if arg in ('-o', '--output'):
        destination = next(args, '')
    elif arg in ('-w', '--write-out'):
        write_out = next(args, '')
    elif arg == '--config':
        if next(args, '') == '-':
            for line in sys.stdin:
                if line.startswith('url = '):
                    url = json.loads(line[6:])
    elif arg.startswith('https://'):
        url = arg
with open(os.environ['FAMILY_RELEASE_CALLS'], 'a') as out:
    out.write(url + '\\n')
if not destination or not url.startswith('https://github.com/example/nativefamily-go/releases/download/v1.2.5/'):
    sys.exit(23)
output = pathlib.Path(destination)
code = 404
output.write_bytes(b'')
if os.environ['FAMILY_RELEASE_MODE'] == 'bad-checksum':
    if url.endswith('.tar.gz.sha256'):
        output.write_text('0' * 64 + '  ' + url.rsplit('/', 1)[1][:-7] + '\\n')
        code = 200
    elif url.endswith('.tar.gz'):
        output.write_bytes(pathlib.Path(os.environ['FAMILY_RELEASE_ARCHIVE']).read_bytes())
        code = 200
if '%{http_code}' in write_out:
    print(str(code) + '\\n', end='')
elif code != 200:
    sys.exit(22)
""")
    curl.chmod(0o755)
    native_env["PATH"] = str(tools) + os.pathsep + env["PATH"]
    source_modes = ["go", "bun"]
    for language in source_modes:
        if not (tools / language).is_file():
            print(f"SKIP: genuine {language} source-family integration requires {language}", flush=True)
            continue
        upstream = work / (language + "-upstream")
        project = upstream / "project"
        project.mkdir(parents=True)
        repository = "example/nativefamily-" + language
        if language == "go":
            (project / "go.mod").write_text("module example.invalid/family\n\ngo 1.20\n")
            entries = ["entry/main", "cmd/" + names[1], "cmd/compiler.log"]
            for name, entry in zip(selected, entries):
                directory = project / entry
                directory.mkdir(parents=True)
                (directory / "main.go").write_text(
                    f'package main\nimport "syscall"\nfunc main() {{ syscall.Write(1, []byte("{name} 1.2.5\\n")) }}\n')
            source_entry = entries[0]
        else:
            (project / "src").mkdir()
            (project / "dependency").mkdir()
            (project / "dependency/package.json").write_text(
                '{"name":"fixture-dependency","version":"1.0.0","main":"index.js"}\n')
            (project / "dependency/index.js").write_text('export const version = "1.2.5";\n')
            entries = ["src/primary.ts", "src/helper.ts", "src/metadata.ts"]
            for name, entry in zip(selected, entries):
                (project / entry).write_text(
                    f'import {{ version }} from "fixture-dependency";\nconsole.log("{name} " + version);\n')
            (project / "src/wrong.ts").write_text('console.log("wrong-primary");\n')
            package = {"name": "nativefamily", "version": "1.2.5",
                       "dependencies": {"fixture-dependency": "file:./dependency"},
                       "bin": {name: "./" + entry for name, entry in zip(selected, entries)}}
            package["bin"][names[0]] = "./src/wrong.ts"
            (project / "package.json").write_text(json.dumps(package) + "\n")
            (project / ".gitignore").write_text("node_modules/\n")
            required("bun-real-lockfile", [tools / "bun", "install", "--lockfile-only", "--ignore-scripts",
                                          "--cwd", project], selected_env=native_env)
            check("Bun producer creates its actual committed dependency lock",
                  (project / "bun.lock").is_file() or (project / "bun.lockb").is_file())
            source_entry = entries[0]
        required(language + "-init", ["git", "init", "-q", "-b", "main", upstream])
        required(language + "-author", ["git", "-C", upstream, "config", "user.name", "DSR integration"])
        required(language + "-email", ["git", "-C", upstream, "config", "user.email", "test@example.invalid"])
        required(language + "-add", ["git", "-C", upstream, "add", "project"])
        required(language + "-commit", ["git", "-C", upstream, "commit", "-qm", "real source executable family"])
        required(language + "-tag", ["git", "-C", upstream, "tag", "v1.2.5"])
        pin = required(language + "-pin", ["git", "-C", upstream, "rev-parse", "HEAD"]).stdout.decode().strip()
        required(language + "-transport", ["git", "config", "--file", env["GIT_CONFIG_GLOBAL"],
                 "url." + upstream.as_uri() + ".insteadOf", "https://github.com/" + repository + ".git"])

        def configure(label, members=selected, override=None, language_name=language):
            config(family=members, override=override)
            path = work / "config/repos.d/nativefamily.yaml"
            value = json.loads(path.read_text())
            value.update(repo=repository, language=language_name,
                         source_subdir="project", source_entry=source_entry)
            path.write_text(json.dumps(value) + "\n")
            return generate(language + "-" + label)

        script = configure("family")
        destination = work / (language + "-installed")
        before = calls.read_bytes() if calls.exists() else b""
        compile_env = native_env | ({"GOOS": "windows", "GOARCH": "arm64", "GOFLAGS": "-buildmode=archive"}
                                    if language == "go" else {})
        receipt = install(language + "-real-family", script, destination, version="1.2.5",
                          extra=["--from-source", "--source-timeout", "90"], selected_env=compile_env)
        family(language + " source family", destination, "1.2.5", expected=selected, receipt=receipt)
        source_receipt = receipt.get("source", {})
        check(language + " receipt binds the complete family to its selected source tag",
              receipt.get("method") == "source" and receipt.get("signed_release") is False
              and source_receipt.get("source_commit") == pin
              and source_receipt.get("repository") == repository
              and source_receipt.get("requested_ref") == "refs/tags/v1.2.5"
              and [item.get("name") for item in source_receipt.get("binaries", [])] == selected
              and all("path" not in item for item in source_receipt.get("binaries", [])))
        check(language + " executable compiler.log cannot overwrite compiler identity",
              isinstance(source_receipt.get("compiler"), str)
              and (source_receipt["compiler"].startswith("go version ") if language == "go"
                   else source_receipt["compiler"].strip() == required("bun-version", [tools / "bun", "--version"],
                                                                    selected_env=native_env).stdout.decode().strip()))
        invoked = (calls.read_bytes() if calls.exists() else b"")[len(before):].decode().splitlines()
        check(language + " compiles each selected entry exactly once",
              sum(line.startswith(language + " build ") for line in invoked) == len(selected))
        if language == "bun":
            check("Bun installs frozen dependencies once for the complete family",
                  sum(line == "bun install --frozen-lockfile" for line in invoked) == 1)
        check(language + " source installation releases its transaction lock",
              not (destination / ".dsr-install.lock").exists())
        if any(not (destination / name).is_file() for name in selected):
            continue

        # A selected platform subset must not build globally configured roles
        # that do not exist in this source tree. The TypeScript language alias
        # uses the genuine Bun compiler and the same source receipt contract.
        subset_script = configure("target-subset", members=selected + ["unavailable-role"],
                                  override=[names[0]], language_name="typescript" if language == "bun" else language)
        subset = work / (language + "-subset")
        subset_receipt = install(language + "-target-subset", subset_script, subset, version="1.2.5",
                                 extra=["--from-source", "--source-timeout", "90"], selected_env=native_env)
        family(language + " target subset", subset, "1.2.5", expected=[names[0]], receipt=subset_receipt)
        check(language + " target subset never installs an excluded companion",
              sorted(path.name for path in subset.iterdir()) == [names[0]] if subset.exists() else False)

        missing = configure("missing", members=[names[0], names[1], "unavailable-role"])
        prior = snapshot(destination, inodes=True)
        before = calls.read_bytes()
        install(language + "-missing-provider", missing, destination, version="1.2.5",
                extra=["--from-source", "--yes", "--source-timeout", "90"],
                selected_env=native_env, success=False)
        check(language + " resolves the entire family before invoking a compiler or dependency installer",
              calls.read_bytes() == before)
        check(language + " missing provider preserves the installed family and inodes",
              snapshot(destination, inodes=True) == prior)

        # Even a link that stays inside the checkout cannot provide a declared
        # role. Reject every entry before dependency scripts or compilers run.
        if language == "go":
            (project / "cmd/linked-role").symlink_to("../entry/main", target_is_directory=True)
        else:
            (project / "src/linked.ts").symlink_to("primary.ts")
            package["bin"]["linked-role"] = "./src/linked.ts"
            (project / "package.json").write_text(json.dumps(package) + "\n")
        required(language + "-link-add", ["git", "-C", upstream, "add", "project"])
        required(language + "-link-commit", ["git", "-C", upstream, "commit", "-qm", "unsafe companion link"])
        link_pin = required(language + "-link-pin", ["git", "-C", upstream, "rev-parse", "HEAD"]).stdout.decode().strip()
        linked_script = configure("linked", members=[names[0], "linked-role"])
        before = calls.read_bytes()
        install(language + "-linked-provider", linked_script, destination, version=None,
                extra=["--from-source", "--source-ref", link_pin, "--yes", "--source-timeout", "90"],
                selected_env=native_env, success=False)
        check(language + " linked companion is refused before compiler or dependency execution",
              calls.read_bytes() == before)
        check(language + " linked companion cannot replace an installed role",
              snapshot(destination, inodes=True) == prior)

        # Source admission failure occurs even when an earlier member is valid.
        if language == "go":
            broken = project / entries[1] / "main.go"
            broken.write_text('package library\nconst Value = 1\n')
        else:
            package["bin"] = "./src/primary.ts"
            (project / "package.json").write_text(json.dumps(package) + "\n")
        required(language + "-invalid-add", ["git", "-C", upstream, "add", "project"])
        required(language + "-invalid-commit", ["git", "-C", upstream, "commit", "-qm", "invalid companion provider"])
        bad_pin = required(language + "-invalid-pin", ["git", "-C", upstream, "rev-parse", "HEAD"]).stdout.decode().strip()
        before = calls.read_bytes()
        install(language + "-invalid-provider", script, destination, version=None,
                extra=["--from-source", "--source-ref", bad_pin, "--yes", "--source-timeout", "90"],
                selected_env=native_env, success=False)
        invoked = calls.read_bytes()[len(before):].decode().splitlines()
        check(language + " invalid companion blocks every build and dependency install",
              not any(line.startswith((language + " build ", language + " install ")) for line in invoked))
        check(language + " invalid companion leaves the existing installation unchanged",
              snapshot(destination, inodes=True) == prior)

        # A genuine later compiler failure must never activate an earlier
        # successfully built family member or emit a success source receipt.
        if language == "go":
            broken.write_text('package main\nfunc main() { undefinedFunction() }\n')
        else:
            package["bin"] = {name: "./" + entry for name, entry in zip(selected, entries)}
            package["bin"][names[0]] = "./src/wrong.ts"
            (project / "package.json").write_text(json.dumps(package) + "\n")
            (project / entries[1]).write_text('const = ;\n')
        required(language + "-failure-add", ["git", "-C", upstream, "add", "project"])
        required(language + "-failure-commit", ["git", "-C", upstream, "commit", "-qm", "later real compiler failure"])
        failed_pin = required(language + "-failure-pin", ["git", "-C", upstream, "rev-parse", "HEAD"]).stdout.decode().strip()
        before = calls.read_bytes()
        failure_receipt = install(language + "-compiler-failure", script, destination, version=None,
                                  extra=["--from-source", "--source-ref", failed_pin, "--yes", "--source-timeout", "90"],
                                  selected_env=native_env, success=False)
        invoked = calls.read_bytes()[len(before):].decode().splitlines()
        check(language + " failure exercised both the first and the failing companion compiler",
              sum(line.startswith(language + " build ") for line in invoked) == 2)
        check(language + " compiler failure preserves all installed bytes and modes",
              snapshot(destination, inodes=True) == prior)
        check(language + " compiler failure does not attest partial family success",
              "source" not in failure_receipt and failure_receipt.get("status") == "error")

        if language == "go":
            # HEAD is now broken: acquisition fallback must still build every
            # member from the explicitly requested, immutable release tag.
            fallback = work / "go-fallback-installed"
            fallback_receipt = install("go-unavailable-release-fallback", script, fallback, version="1.2.5",
                                       extra=["--allow-source-build", "--source-timeout", "90"], selected_env=native_env)
            family("Go fallback pinned family", fallback, "1.2.5", expected=selected, receipt=fallback_receipt)
            check("Go fallback pins the requested tag even after HEAD becomes unbuildable",
                  fallback_receipt.get("source", {}).get("source_commit") == pin)
            archive_path = work / "go-family-release.tar.gz"
            with tarfile.open(archive_path, "w:gz") as tar:
                for name in selected:
                    tar.add(destination / name, arcname=name, recursive=False)
            bad_env = native_env | {"FAMILY_RELEASE_MODE": "bad-checksum",
                                   "FAMILY_RELEASE_ARCHIVE": str(archive_path)}
            before = calls.read_bytes()
            install("go-corrupt-release-cannot-fall-back", script, destination, version="1.2.5",
                    extra=["--allow-source-build", "--yes", "--source-timeout", "90"], selected_env=bad_env, success=False)
            check("bad release checksum reaches the integrity gate",
                  b"Checksum mismatch" in
                  (work / f"{sequence:03d}-go-corrupt-release-cannot-fall-back.log").read_bytes())
            check("bad release checksum cannot start a source family build", calls.read_bytes() == before)
            check("bad release checksum preserves the complete installation", snapshot(destination, inodes=True) == prior)


def go_linker_families():
    # The public generator and standalone installer acquire real committed
    # source and link actual native Go executables. Only GitHub transport is
    # mapped to a local repository. Executable output proves the selected
    # variables were stamped, independently of argv and receipt metadata.
    selected = names[:2]
    upstream = work / "go-linker-upstream"
    project = upstream / "project"
    project.mkdir(parents=True)
    (project / "go.mod").write_text("module example.invalid/linker-family\n\ngo 1.20\n")
    for name, entry in zip(selected, ("primary", "helper")):
        directory = project / "entry" / entry
        directory.mkdir(parents=True)
        (directory / "main.go").write_text(
            '//go:build release\n\npackage main\nimport "syscall"\n'
            'var version = "unstamped"\nvar commit = "unknown"\nvar channel = "default"\n'
            f'func main() {{ syscall.Write(1, []byte("{name} " + version + " " + commit + " " + channel + "\\n")) }}\n')
    required("go-linker-init", ["git", "init", "-q", "-b", "main", upstream])
    required("go-linker-author", ["git", "-C", upstream, "config", "user.name", "DSR linker fixture"])
    required("go-linker-email", ["git", "-C", upstream, "config", "user.email", "linker@example.invalid"])
    required("go-linker-add", ["git", "-C", upstream, "add", "project"])
    required("go-linker-commit", ["git", "-C", upstream, "commit", "-qm", "unstamped Go executable family"])
    required("go-linker-tag", ["git", "-C", upstream, "tag", "v1.2.5"])
    required("go-linker-branch", ["git", "-C", upstream, "branch", "v9.9.9"])
    pin = required("go-linker-pin", ["git", "-C", upstream, "rev-parse", "HEAD"]).stdout.decode().strip()
    required("go-linker-transport", ["git", "config", "--file", env["GIT_CONFIG_GLOBAL"],
             "url." + upstream.as_uri() + ".insteadOf", "https://github.com/example/go-linker-family.git"])
    native_env = env | {
        "HOME": str(work / "go-linker-home"),
        "GOCACHE": env.get("DSR_TEST_GO_CACHE", str(work / "go-linker-cache")),
        "GOPATH": str(work / "go-linker-path"), "GOPROXY": "off", "GOSUMDB": "off",
        "GOMAXPROCS": "2", "CGO_ENABLED": "0", "VERSION": "v99.99.99",
        "GOFLAGS": "-ldflags=-X=main.version=ambient-incorrect",
    }
    Path(native_env["HOME"]).mkdir()
    requested = ["-s", "-w", "-X=main.version=${version}",
                 "-X=main.commit=${commit}", "-X=main.channel=source"]
    config(family=selected)
    path = work / "config/repos.d/nativefamily.yaml"
    settings = json.loads(path.read_text())
    settings.update(repo="example/go-linker-family", language="go", source_subdir="project",
                    main_package="./project/entry/primary",
                    workspace_binary_packages={selected[1]: "./project/entry/helper"},
                    source_go_tags=["release"], source_go_ldflags=requested)
    path.write_text(json.dumps(settings) + "\n")
    script = generate("go-linker-family")
    generated_snapshot = snapshot(script.parent, inodes=True)

    def verify_source(label, selector, expected_version, expected_commit, destination=None):
        destination = destination or work / label
        value = install(label, script, destination, version=None,
                        extra=["--from-source", "--source-ref", selector, "--source-timeout", "90"],
                        selected_env=native_env)
        source = value.get("source", {})
        resolved = [flag.replace("${version}", expected_version).replace("${commit}", expected_commit)
                    for flag in requested]
        check(label + " retains the requested literal linker selection",
              source.get("go_ldflags") == requested and source.get("go_tags") == ["release"])
        check(label + " binds resolved linker words to the fetched source identity",
              source.get("go_resolved_ldflags") == resolved and source.get("source_commit") == expected_commit
              and source.get("requested_ref") == selector and source.get("signed_release") is False)
        family(label, destination, f"{expected_version} {expected_commit} source",
               expected=selected, receipt=value)
        return value

    exact = verify_source("go-linker-exact-tag", "refs/tags/v1.2.5", "1.2.5", pin)
    # The admitted maximum can exceed Linux's per-argument limit when both
    # requested and resolved words share a receipt. Exercise the actual
    # generated JSON emitter without another compiler invocation.
    maximum = []
    for index in range(64):
        prefix = "-X=main.flag" + str(index) + "="
        maximum.append(prefix + "x" * (1024 - len(prefix)))
    source = exact["source"] | {"go_ldflags": maximum, "go_resolved_ldflags": maximum}
    large = work / "go-linker-maximum-receipt.json"
    large.write_text(json.dumps(source) + "\n")
    definitions = script.read_text().split("# Emit one machine-readable result on every failure, including preflight.\n")[0]
    emitter = work / "go-linker-maximum-emitter.sh"
    emitter.write_text(definitions + '\n_SOURCE_RECEIPT=$(cat "$1") || exit\n'
                       'words=$(jq -r ".go_ldflags[]" <<< "$_SOURCE_RECEIPT") || exit\n'
                       'mapfile -t flags <<< "$words"\n_isb_go_ldflags_valid "${flags[@]}" || exit\n'
                       '_JSON_MODE=true\n_json_result success "maximum legal linker receipt"\n')
    emitted = command("go-linker-maximum-receipt", ["bash", emitter, large])
    try:
        maximum_result = json.loads(emitted.stdout)
    except (ValueError, UnicodeDecodeError):
        maximum_result = {}
    check("maximum legal linker receipt survives the generated JSON emitter",
          large.stat().st_size > 131072 and emitted.returncode == 0 and maximum_result.get("source") == source)
    verify_source("go-linker-version-shaped-branch", "refs/heads/v9.9.9", "0.0.0-dev+" + pin, pin)
    (upstream / "new-head.txt").write_text("new source head must not inherit the old release label\n")
    required("go-linker-head-add", ["git", "-C", upstream, "add", "new-head.txt"])
    required("go-linker-head-commit", ["git", "-C", upstream, "commit", "-qm", "new development source"])
    newer = required("go-linker-new-pin", ["git", "-C", upstream, "rev-parse", "HEAD"]).stdout.decode().strip()
    verify_source("go-linker-newer-head", "HEAD", "0.0.0-dev+" + newer, newer)

    # Check exact tag normalization without invoking another compiler. These
    # nonnumeric names are valid refs, not a numeric v prefix to remove.
    for tag in ("version-1", "v", "releases/preview"):
        result = command("go-linker-tag-" + tag.replace("/", "-"),
                         ["bash", "-c", 'source "$1"; _isb_go_ldflags_resolve "$2" "$3" "$4"', "_",
                          root / "src/install_source.sh", "refs/tags/" + tag, pin,
                          "-X=main.version=${version}"])
        check("Go linker preserves exact nonnumeric tag " + tag,
              result.returncode == 0 and result.stdout.decode().strip() == "-X=main.version=" + tag)

    expanded = command("go-linker-expansion-bound",
                       ["bash", "-c", 'source "$1"; _isb_go_ldflags_resolve HEAD "$2" "$3"', "_",
                        root / "src/install_source.sh", pin, "-X=main.version=" + "${commit}" * 30])
    check("Go linker expansion enforces the complete word bound without partial output",
          expanded.returncode == 4 and expanded.stdout == b"")

    marker = work / "linker-code-must-not-execute"
    invalid = [
        ("empty-word", [""]),
        ("not-array", "-s"),
        ("null", None),
        ("too-many", ["-X=main.flag" + str(index) + "=value" for index in range(65)]),
        ("number", [1]),
        ("duplicate", ["-s", "-s"]),
        ("duplicate-symbol", ["-X=main.version=one", "-X=main.version=two"]),
        ("external-linker", ["-extld=sh"]),
        ("split-word", ["-X=main.version=two words"]),
        ("quoted-word", ['-X=main.version="two words"']),
        ("unknown-placeholder", ["-X=main.version=${VERSION}"]),
        ("shell-default", ["-X=main.version=${version:-fallback}"]),
        ("shell-command", ["-X=main.version=$(touch " + str(marker) + ")"]),
        ("control", ["-X=main.version=bad\n-s"]),
        ("oversized", ["-X=main.version=" + "x" * 1024]),
    ]
    for label, flags in invalid:
        path.write_text(json.dumps(settings | {"source_go_ldflags": flags}) + "\n")
        result = command("go-linker-refuse-" + label,
                         ["bash", root / "dsr", "--json", "installer", "generate", "nativefamily",
                          "--output-dir", script.parent.parent])
        check("Go linker " + label + " is refused before replacement", result.returncode == 4)
        check("Go linker " + label + " preserves generated bytes and identities",
              snapshot(script.parent, inodes=True) == generated_snapshot)
    non_go = settings | {"language": "bash", "source_go_ldflags": []}
    path.write_text(json.dumps(non_go) + "\n")
    result = command("go-linker-refuse-non-go",
                     ["bash", root / "dsr", "--json", "installer", "generate", "nativefamily",
                      "--output-dir", script.parent.parent])
    check("empty linker opt-in still requires explicit Go language", result.returncode == 4)
    path.write_text(json.dumps(settings)[:-1] + ', "source_go_ldflags": ["-w"]}\n')
    result = command("go-linker-refuse-duplicate-key",
                     ["bash", root / "dsr", "--json", "installer", "generate", "nativefamily",
                      "--output-dir", script.parent.parent])
    check("duplicate Go linker policy keys are rejected", result.returncode == 4)
    check("invalid linker policy never executes shell text", not marker.exists())

    # Public source API refusal precedes source checkout and compiler execution.
    direct = work / "go-linker-direct-refusal"
    result = command("go-linker-direct-refusal",
                     ["bash", "-c", 'source "$1"; install_source_build example/go-linker-family HEAD go nativefamily "$2" --allow-build --go-ldflag "$3"', "_",
                      root / "src/install_source.sh", direct, "-X=main.version=${unknown}"], selected_env=native_env)
    check("direct source API rejects unresolved/unsupported linker tokens before acquisition",
          result.returncode == 4 and not direct.exists())
    path.write_text(json.dumps(settings) + "\n")


def cargo_feature_families():
    # Required-feature targets are genuine Cargo binaries in two workspace
    # packages. The real public generator, pinned checkout, compiler, family
    # transaction and receipt run end to end without fetching dependencies.
    selected = names[:2]
    upstream = work / "cargo-feature-upstream"
    (upstream / "src").mkdir(parents=True)
    (upstream / "helper/src").mkdir(parents=True)
    (upstream / "Cargo.toml").write_text(
        '[package]\nname="nativefamily"\nversion="1.2.5"\nedition="2021"\n'
        '[workspace]\nmembers=["helper"]\nresolver="2"\n'
        '[features]\ndefault=["default_mode"]\ndefault_mode=[]\ncli=[]\n'
        '__SOURCE_CARGO_NO_DEFAULT_FEATURES__=[]\n'
        '[[bin]]\nname="nativefamily"\npath="src/main.rs"\nrequired-features=["cli"]\n')
    (upstream / "helper/Cargo.toml").write_text(
        '[package]\nname="helper"\nversion="1.2.5"\nedition="2021"\n'
        '[features]\ndefault=["default_mode"]\ndefault_mode=[]\nhelper_cli=[]\n'
        '[[bin]]\nname="family-helper"\npath="src/main.rs"\nrequired-features=["helper_cli"]\n')
    for package, name in [("", selected[0]), ("helper", selected[1])]:
        (upstream / package / "src/main.rs").write_text(
            'fn main() { let mode = if cfg!(feature="default_mode") { "default" } '
            'else { "minimal" }; println!("' + name + ' 1.2.5-{}", mode); }\n')
    required("feature-git-init", ["git", "init", "-q", "-b", "main", upstream])
    required("feature-git-name", ["git", "-C", upstream, "config", "user.name", "DSR integration"])
    required("feature-git-email", ["git", "-C", upstream, "config", "user.email", "test@example.invalid"])
    required("feature-lockfile", ["cargo", "generate-lockfile", "--offline",
                                  "--manifest-path", upstream / "Cargo.toml"])
    required("feature-git-add", ["git", "-C", upstream, "add", "Cargo.toml", "Cargo.lock",
                                "src/main.rs", "helper/Cargo.toml", "helper/src/main.rs"])
    required("feature-git-commit", ["git", "-C", upstream, "commit", "-qm", "feature-gated executable family"])
    required("feature-git-tag", ["git", "-C", upstream, "tag", "v1.2.5"])
    pin = required("feature-git-pin", ["git", "-C", upstream, "rev-parse", "HEAD"]).stdout.decode().strip()
    required("feature-git-transport", ["git", "config", "--file", env["GIT_CONFIG_GLOBAL"],
             "url." + upstream.as_uri() + ".insteadOf", "https://github.com/example/nativefamily.git"])

    def configure(label, policy, members=selected):
        config(family=members)
        path = work / "config/repos.d/nativefamily.yaml"
        value = json.loads(path.read_text())
        value.update(policy)
        path.write_text(json.dumps(value) + "\n")
        return generate("cargo-features-" + label)

    destination = work / "cargo-features-installed"
    source_args = ["--from-source", "--source-timeout", "30"]
    script = configure("required-without-opt-in", {})
    install("feature-required-no-opt-in", script, destination, version="1.2.5",
            extra=source_args, success=False)
    check("required-feature family stays unavailable without explicit opt-in", not destination.exists())

    features = ["cli", "helper/helper_cli", "__SOURCE_CARGO_NO_DEFAULT_FEATURES__"]
    script = configure("explicit", {"source_features": features})
    check("legal template-marker feature remains literal data",
          "'__SOURCE_CARGO_NO_DEFAULT_FEATURES__'" in script.read_text())
    receipt = install("feature-explicit-family", script, destination, version="1.2.5", extra=source_args)
    family("feature-explicit-family", destination, "1.2.5-default", expected=selected, receipt=receipt)
    source = receipt.get("source", {})
    check("feature receipt binds exact ordered Cargo selection and default policy",
          source.get("cargo_features") == features and source.get("cargo_no_default_features") is False
          and source.get("source_commit") == pin and source.get("requested_ref") == "refs/tags/v1.2.5")

    script = configure("minimal", {"source_features": features, "source_no_default_features": True})
    receipt = install("feature-minimal-family", script, destination, version="1.2.5",
                      extra=[*source_args, "--yes"])
    family("feature-minimal-family", destination, "1.2.5-minimal", expected=selected, receipt=receipt)
    check("no-default-features receipt records the explicit policy",
          receipt.get("source", {}).get("cargo_features") == features
          and receipt.get("source", {}).get("cargo_no_default_features") is True)

    package_script = configure("selected-package", {"source_features": ["cli"],
                               "source_no_default_features": True, "source_package": "nativefamily"},
                               members=[selected[0]])
    package_destination = work / "cargo-feature-package-installed"
    receipt = install("feature-selected-package", package_script, package_destination,
                      version="1.2.5", extra=source_args)
    family("feature-selected-package", package_destination, "1.2.5-minimal",
           expected=[selected[0]], receipt=receipt)

    before = snapshot(destination, inodes=True)
    unknown = configure("unknown", {"source_features": ["does_not_exist"]})
    failure = install("feature-unknown-refused", unknown, destination, version="1.2.5",
                      extra=[*source_args, "--yes"], success=False)
    check("unknown Cargo feature cannot partially replace an installed family",
          snapshot(destination, inodes=True) == before)
    check("failed feature build cannot claim a source receipt", "source" not in failure)

    # Rejections target an existing output so malformed policy cannot replace
    # a working installer; JSON-as-YAML retains every scalar's actual type.
    published = script.read_bytes()
    output_root = script.parents[1]
    invalid = [
        ("scalar", {"source_features": "cli"}),
        ("null-list", {"source_features": None}),
        ("bool-list", {"source_features": True}),
        ("numeric-member", {"source_features": [1]}),
        ("empty-name", {"source_features": [""]}),
        ("duplicate", {"source_features": ["cli", "cli"]}),
        ("comma", {"source_features": ["cli,helper_cli"]}),
        ("space", {"source_features": ["cli helper_cli"]}),
        ("newline", {"source_features": ["cli\n"]}),
        ("option", {"source_features": ["--all-features"]}),
        ("shell", {"source_features": ["$(touch feature-policy-executed)"]}),
        ("extra-slash", {"source_features": ["helper/cli/more"]}),
        ("long-name", {"source_features": ["a" * 129]}),
        ("long-list", {"source_features": ["feature" + str(i) for i in range(65)]}),
        ("string-bool", {"source_no_default_features": "true"}),
        ("null-bool", {"source_no_default_features": None}),
        ("numeric-bool", {"source_no_default_features": 1}),
        ("go-empty-opt-in", {"language": "go", "source_features": []}),
        ("bun-false-opt-in", {"language": "bun", "source_no_default_features": False}),
    ]
    for label, policy in invalid:
        config(family=selected)
        path = work / "config/repos.d/nativefamily.yaml"
        value = json.loads(path.read_text())
        value.update(policy)
        path.write_text(json.dumps(value) + "\n")
        result = command("feature-invalid-" + label,
                         ["bash", root / "dsr", "--json", "installer", "generate", "nativefamily",
                          "--output-dir", output_root])
        check("invalid feature policy " + label + " returns configuration failure", result.returncode == 4)
        check("invalid feature policy " + label + " preserves published installer", script.read_bytes() == published)
    check("feature strings never execute shell syntax", not (work / "feature-policy-executed").exists())

    # The reusable source API validates policy before acquisition, compiler
    # dispatch or destination creation, including callers without a generator.
    marker = work / "feature-validation-calls"
    direct_env = env | {"DSR_FEATURE_VALIDATION_CALLS": str(marker)}
    program = ('source "$1" || exit; shift; '
               '_isb_checkout_source() { printf "checkout\\n" >> "$DSR_FEATURE_VALIDATION_CALLS"; return 99; }; '
               '_isb_compile() { printf "compile\\n" >> "$DSR_FEATURE_VALIDATION_CALLS"; return 99; }; '
               'install_source_build "$@"')
    direct = [
        ("missing", "rust", ["--feature"]),
        ("empty", "rust", ["--feature", ""]),
        ("newline", "rust", ["--feature", "cli\n"]),
        ("duplicate", "rust", ["--feature", "cli", "--feature", "cli"]),
        ("option", "rust", ["--feature", "--all-features"]),
        ("non-rust", "go", ["--feature", "cli"]),
        ("non-rust-defaults", "bun", ["--no-default-features"]),
        ("long", "rust", ["--feature", "a" * 129]),
        ("count", "rust", [arg for i in range(65) for arg in ("--feature", "f" + str(i))]),
    ]
    for label, language, options in direct:
        direct_destination = work / ("feature-invalid-source-" + label)
        result = command("feature-direct-invalid-" + label,
                         ["bash", "-c", program, "feature-validation", root / "src/install_source.sh",
                          "example/nativefamily", "refs/tags/v1.2.5", language, selected[0],
                          direct_destination, "--allow-build", *options], selected_env=direct_env)
        check("source API rejects invalid feature policy " + label + " before work",
              result.returncode == 4 and not direct_destination.exists() and not result.stdout
              and not marker.exists())


def rust_toolchain_requirements():
    # Cargo parsing/inheritance, both compiler versions when supplied, pinned
    # checkout, actual application compilation and public installation are
    # genuine. Only official compiler distribution delivery/installation is a
    # fixture: it provisions an unmodified local Rust runtime into private homes.
    selected = names[:2]
    runtime = required("rust-runtime-version", ["rustc", "--version"]).stdout.decode().split()[1]
    if len(runtime.split(".")) != 3 or not all(part.isdigit() for part in runtime.split(".")):
        raise RuntimeError("Rust compiler compatibility cases require a released Rust runtime")
    runtime_root = Path(required("rust-runtime-root", ["rustc", "--print", "sysroot"]).stdout.decode().strip())
    runtime_bin = runtime_root / "bin"
    original_tools = {name: digest(runtime_bin / name) for name in ("rustc", "cargo")}
    upstream = work / "rust-requirement-upstream"
    (upstream / "src").mkdir(parents=True)
    unrelated = runtime.split(".")
    unrelated[1] = str(int(unrelated[1]) + 10)
    unrelated = ".".join(unrelated)
    (upstream / "Cargo.toml").write_text(
        '[package]\nname="unrelated-root"\nversion="1.2.5"\nedition="2021"\n'
        f'rust-version="{unrelated}"\n'
        '[workspace]\nmembers=["primary","helper"]\ndefault-members=["primary"]\nresolver="2"\n'
        f'[workspace.package]\nrust-version="{runtime}"\n')
    (upstream / "src/lib.rs").write_text('pub fn unrelated() {}\n')
    for package, name in zip(("primary", "helper"), selected):
        (upstream / package / "src").mkdir(parents=True)
        (upstream / package / "Cargo.toml").write_text(
            f'[package]\nname="{package}"\nversion="1.2.5"\nedition="2021"\n'
            'rust-version.workspace=true\n'
            f'[[bin]]\nname="{name}"\npath="src/main.rs"\n')
        (upstream / package / "src/main.rs").write_text(f'fn main() {{ println!("{name} 1.2.5"); }}\n')
    required("rust-requirement-init", ["git", "init", "-q", "-b", "main", upstream])
    required("rust-requirement-name", ["git", "-C", upstream, "config", "user.name", "DSR integration"])
    required("rust-requirement-email", ["git", "-C", upstream, "config", "user.email", "test@example.invalid"])
    required("rust-requirement-lock", ["cargo", "generate-lockfile", "--offline", "--manifest-path", upstream / "Cargo.toml"])
    required("rust-requirement-add", ["git", "-C", upstream, "add", "."])
    required("rust-requirement-commit", ["git", "-C", upstream, "commit", "-qm", "inherited selected MSRV"])
    pin = required("rust-requirement-pin", ["git", "-C", upstream, "rev-parse", "HEAD"]).stdout.decode().strip()
    required("rust-requirement-transport", ["git", "config", "--file", env["GIT_CONFIG_GLOBAL"],
             "url." + upstream.as_uri() + ".insteadOf", "https://github.com/example/rust-requirement.git"])
    transport = work / "rust-bootstrap-transport"
    transport.mkdir()
    requests = transport / "requests"
    executed = transport / "executed"
    initializer = transport / "rustup-init"
    initializer.write_text('''#!/usr/bin/env python3
import os, shutil, sys
from pathlib import Path
if Path(sys.argv[0]).name == "rustup":
    args = sys.argv[1:]
    if args == ["set", "auto-self-update", "disable"]:
        raise SystemExit(0)
    if len(args) >= 2 and args[0] == "toolchain" and args[1] == "install" and "--no-self-update" in args:
        raise SystemExit(0)
    if len(args) >= 2 and args[0] == "which":
        print(str(Path(os.environ["RUSTUP_HOME"]) / "toolchains/fixture/bin" / args[-1]))
        raise SystemExit(0)
    raise SystemExit(91)
source = Path(os.environ["DSR_RUST_DISTRIBUTION_ROOT"])
cargo = Path(os.environ["CARGO_HOME"])
rustup = Path(os.environ["RUSTUP_HOME"])
assert os.environ["RUSTUP_AUTO_INSTALL"] == "0"
assert os.environ["RUSTUP_DIST_SERVER"] == "https://static.rust-lang.org"
assert os.environ["RUSTUP_UPDATE_ROOT"] == "https://static.rust-lang.org/rustup"
fallback = Path(os.environ["RUSTUP_OVERRIDE_UNIX_FALLBACK_SETTINGS"])
assert fallback.is_file() and not fallback.is_symlink() and fallback.stat().st_size == 0
assert not cargo.exists() and not rustup.exists()
destination = rustup / "toolchains" / "fixture"
def copy(source, destination):
    try: os.link(source, destination)
    except OSError: shutil.copy2(source, destination)
shutil.copytree(source, destination, symlinks=True, copy_function=copy)
(cargo / "bin").mkdir(parents=True)
for name in ("rustc", "cargo"):
    entry = cargo / "bin" / name
    entry.write_text('#!/usr/bin/env bash\\nexec "$RUSTUP_HOME/toolchains/fixture/bin/' + name + '" "$@"\\n')
    entry.chmod(0o755)
manager = cargo / "bin/rustup"
shutil.copy2(Path(__file__), manager)
manager.chmod(0o755)
with open(os.environ["DSR_RUST_BOOTSTRAP_EXECUTED"], "a") as output:
    output.write(str(destination) + "\\n")
''')
    (transport / "curl").write_text('''#!/usr/bin/env python3
import hashlib, os, sys
from pathlib import Path
args = sys.argv[1:]
assert args[0] == "-q"
assert args[args.index("--proto") + 1] == "=https"
assert args[args.index("--proto-redir") + 1] == "=https"
url = next(arg for arg in args if arg.startswith("https://"))
assert url.startswith("https://static.rust-lang.org/rustup/dist/")
destination = Path(args[args.index("-o") + 1])
payload = Path(os.environ["DSR_RUST_BOOTSTRAP_INIT"]).read_bytes()
with open(os.environ["DSR_RUST_BOOTSTRAP_REQUESTS"], "a") as output: output.write(url + "\\n")
if url.endswith("/rustup-init.sha256"):
    digest = hashlib.sha256(payload).hexdigest()
    if os.environ.get("DSR_RUST_BOOTSTRAP_FAULT") == "checksum": digest = "0" * 64
    destination.write_text(digest + "  rustup-init\\n")
elif url.endswith("/rustup-init"): destination.write_bytes(payload)
else: raise SystemExit(22)
''')
    (transport / "curl").chmod(0o755)
    common_env = env | {"DSR_RUST_DISTRIBUTION_ROOT": str(runtime_root),
                        "DSR_RUST_BOOTSTRAP_INIT": str(initializer),
                        "DSR_RUST_BOOTSTRAP_REQUESTS": str(requests),
                        "DSR_RUST_BOOTSTRAP_EXECUTED": str(executed),
                        "PATH": str(transport) + os.pathsep + str(runtime_bin) + os.pathsep + env["PATH"]}
    old_bin = os.environ.get("DSR_TEST_OLD_RUST_BIN", "")
    if old_bin:
        old_bin = Path(old_bin)
        old_version = required("older-rust-version", [old_bin / "rustc", "--version"]).stdout.decode().split()[1]
        if tuple(map(int, old_version.split("."))) >= tuple(map(int, runtime.split("."))):
            raise RuntimeError("DSR_TEST_OLD_RUST_BIN must provide an older genuine released compiler")
        print(f"Genuine Rust recovery: {old_version} -> {runtime}", flush=True)
    else:
        old_bin = work / "older-rust-boundary"
        old_bin.mkdir()
        (old_bin / "rustc").write_text('#!/usr/bin/env bash\nif [[ "$1" == -vV ]]; then\n'
            f'  printf "rustc 1.40.0 (installed-version fixture)\\nhost: {triple}\\n"\n'
            f'else exec {shlex.quote(str(runtime_bin / "rustc"))} "$@"; fi\n')
        (old_bin / "cargo").write_text('#!/usr/bin/env bash\ncase "$1" in\n'
            '  --version) printf "cargo 1.40.0 (installed-version fixture)\\n" ;;\n'
            '  build) printf "installed compiler cannot satisfy selected MSRV\\n" >&2; exit 101 ;;\n'
            f'  *) exec {shlex.quote(str(runtime_bin / "cargo"))} "$@" ;;\nesac\n')
        for name in ("rustc", "cargo"): (old_bin / name).chmod(0o755)
        print("BOUNDARY FIXTURE: installed-old version; Cargo metadata and replacement compilation are genuine", flush=True)
    old_env = common_env | {"PATH": str(transport) + os.pathsep + str(old_bin) + os.pathsep + env["PATH"]}

    def configure(label, members=selected, **policy):
        config(family=members)
        path = work / "config/repos.d/nativefamily.yaml"
        value = json.loads(path.read_text())
        value["repo"] = "example/rust-requirement"
        value.update(policy)
        path.write_text(json.dumps(value) + "\n")
        return generate("rust-requirement-" + label)

    script = configure("family")
    source_args = ["--from-source", "--source-ref", pin, "--source-timeout", "30"]
    consent_args = [*source_args, "--install-toolchain"]
    destination = work / "rust-compatible-family"
    receipt = install("rust-compatible-inherited", script, destination, version=None,
                      extra=consent_args, selected_env=common_env)
    family("rust-compatible-inherited", destination, "1.2.5", expected=selected, receipt=receipt)
    check("compatible selected providers ignore the unrelated root MSRV",
          not requests.exists() and "toolchain" not in receipt.get("source", {}))
    previous = snapshot(destination, inodes=True)
    failure = install("rust-old-without-consent", script, destination, version=None,
                      extra=[*source_args, "--yes"], selected_env=old_env, success=False, expected_status=3)
    check("old compiler without provisioning consent preserves the installed family",
          snapshot(destination, inodes=True) == previous and not requests.exists() and "source" not in failure)
    receipt = install("rust-old-private-recovery", script, destination, version=None,
                      extra=[*consent_args, "--yes"], selected_env=old_env)
    recovery_log = (work / f"{sequence:03d}-rust-old-private-recovery.log").read_bytes()
    family("rust-old-private-recovery", destination, "1.2.5", expected=selected, receipt=receipt)
    check("inherited MSRV recovery records verified private compiler provenance",
          receipt.get("source", {}).get("toolchain", {}).get("method") == "isolated-bootstrap"
          and runtime in receipt.get("source", {}).get("toolchain", {}).get("version", "")
          and receipt.get("source", {}).get("source_commit") == pin and executed.is_file())
    check("compiler recovery is triggered by the inherited selected-provider MSRV",
          b"older than the selected package requirement" in recovery_log)

    single = configure("selected-package", members=[selected[0]], source_package="primary")
    before_requests = requests.read_bytes() if requests.exists() else b""
    receipt = install("rust-selected-package", single, work / "rust-selected-package", version=None,
                      extra=consent_args, selected_env=common_env)
    family("rust-selected-package", work / "rust-selected-package", "1.2.5", expected=[selected[0]], receipt=receipt)
    check("explicit source_package retains the compatible compiler",
          requests.read_bytes() == before_requests and "toolchain" not in receipt.get("source", {}))

    single = configure("default-member", members=[selected[0]])
    receipt = install("rust-default-member", single, work / "rust-default-member", version=None,
                      extra=consent_args, selected_env=common_env)
    family("rust-default-member", work / "rust-default-member", "1.2.5", expected=[selected[0]], receipt=receipt)
    check("workspace default-member selection ignores the unrelated root MSRV",
          requests.read_bytes() == before_requests and "toolchain" not in receipt.get("source", {}))

    (upstream / "rust-toolchain.toml").write_text(f'[toolchain]\nchannel="{runtime}"\n')
    required("rust-exact-pin-add", ["git", "-C", upstream, "add", "rust-toolchain.toml"])
    required("rust-exact-pin-commit", ["git", "-C", upstream, "commit", "-qm", "exact compiler pin"])
    exact_pin = required("rust-exact-pin", ["git", "-C", upstream, "rev-parse", "HEAD"]).stdout.decode().strip()
    exact_args = ["--from-source", "--source-ref", exact_pin, "--source-timeout", "30", "--install-toolchain"]
    script = configure("exact-family")
    receipt = install("rust-exact-pin-recovery", script, work / "rust-exact-family", version=None,
                      extra=exact_args, selected_env=old_env | {"RUSTUP_TOOLCHAIN": "unrelated-ambient"})
    family("rust-exact-pin-recovery", work / "rust-exact-family", "1.2.5", expected=selected, receipt=receipt)
    check("exact-pin recovery ignores an ambient Rustup override",
          receipt.get("source", {}).get("source_commit") == exact_pin
          and runtime in receipt.get("source", {}).get("toolchain", {}).get("version", ""))

    previous = snapshot(destination, inodes=True)
    before_executed = executed.read_bytes()
    failure = install("rust-bootstrap-bad-checksum", script, destination, version=None,
                      extra=[*exact_args, "--yes"], selected_env=old_env | {"DSR_RUST_BOOTSTRAP_FAULT": "checksum"},
                      success=False, expected_status=7)
    check("replacement compiler checksum failure is terminal before execution",
          executed.read_bytes() == before_executed
          and snapshot(destination, inodes=True) == previous)
    if os.environ.get("DSR_TEST_OLD_RUST_BIN"):
        old_root = Path(required("old-runtime-root", [old_bin / "rustc", "--print", "sysroot"]).stdout.decode().strip())
        failure = install("rust-bootstrap-too-old", script, destination, version=None,
                          extra=[*exact_args, "--yes"],
                          selected_env=old_env | {"DSR_RUST_DISTRIBUTION_ROOT": str(old_root)},
                          success=False, expected_status=7)
        check("downloaded compiler is rechecked against the same exact pin and MSRV",
              snapshot(destination, inodes=True) == previous and "source" not in failure)
        failure = install("rust-bootstrap-msrv-too-old", script, destination, version=None,
                          extra=[*consent_args, "--yes"],
                          selected_env=old_env | {"DSR_RUST_DISTRIBUTION_ROOT": str(old_root)},
                          success=False, expected_status=7)
        check("private compiler is rejected when its selected providers still require newer Rust",
              snapshot(destination, inodes=True) == previous and "source" not in failure)

    interrupted = work / "rust-metadata-interrupted"
    interrupted.mkdir()
    marker = interrupted / "reached"
    (interrupted / "cargo").write_text('#!/usr/bin/env bash\nif [[ "$1" == metadata ]]; then\n'
        '  [[ "$RUSTUP_AUTO_INSTALL" == 0 ]] || exit 90\n'
        f'  printf "metadata\\n" > {shlex.quote(str(marker))}\n  exit 143\n'
        f'fi\nexec {shlex.quote(str(runtime_bin / "cargo"))} "$@"\n')
    (interrupted / "cargo").chmod(0o755)
    before_requests = requests.read_bytes()
    failure = install("rust-metadata-interrupted", script, destination, version=None,
                      extra=[*consent_args, "--yes"],
                      selected_env=common_env | {"PATH": str(interrupted) + os.pathsep + common_env["PATH"]},
                      success=False, expected_status=5)
    check("interrupted metadata stops before compiler acquisition and preserves installed executables",
          marker.is_file() and requests.read_bytes() == before_requests
          and snapshot(destination, inodes=True) == previous and "source" not in failure)
    check("compiler provisioning leaves the genuine original compiler bytes unchanged",
          original_tools == {name: digest(runtime_bin / name) for name in original_tools})


if go_ldflags_only:
    go_linker_families()
    print(f"Generated Go linker families: {passed} passed, {failed} failed", flush=True)
    sys.exit(1 if failed else 0)

if source_families_only:
    source_language_families()
    print(f"Generated Go/Bun source families: {passed} passed, {failed} failed", flush=True)
    sys.exit(1 if failed else 0)

if cargo_features_only:
    cargo_feature_families()
    print(f"Generated Cargo feature families: {passed} passed, {failed} failed", flush=True)
    sys.exit(1 if failed else 0)

if rust_toolchain_only:
    rust_toolchain_requirements()
    print(f"Generated Rust compiler requirements: {passed} passed, {failed} failed", flush=True)
    sys.exit(1 if failed else 0)


# Two genuinely compiled generations make partial upgrades observable.
for version in ["1.2.3", "1.2.4"]:
    directory = work / "payloads" / version
    directory.mkdir()
    for name in names:
        source = directory / (name + ".rs")
        source.write_text(f'fn main() {{ println!("{name} {version}"); }}\n')
        required("compile-" + version + "-" + name,
                 ["rustc", "--edition=2021", "--target", triple, source, "-o", directory / name])
        result = required("prove-" + version + "-" + name, [directory / name, "--version"])
        check("genuine Rust payload executes " + name + " " + version,
              result.stdout.decode().strip() == f"{name} {version}")

v1 = archive("complete-v1", "1.2.3")
v2 = archive("complete-v2", "1.2.4")
config()
script = generate("family")
destination = work / "installed"
destination.mkdir()
unrelated = destination / "user-managed.txt"
unrelated.write_text("keep this user's unrelated file\n")
unrelated_before = snapshot(destination, inodes=True)[unrelated.name]
receipt = install("verified-family", script, destination, payload=v1)
family("verified family", destination, "1.2.3", receipt=receipt)
check("initial install preserves unrelated file inode and bytes",
      snapshot(destination, inodes=True).get(unrelated.name) == unrelated_before)

# Every unsafe/incomplete archive has a correct checksum. Refusals exercise
# family selection after real verification, rather than stopping at bad hashes.
invalid_archives = [
    ("missing-companion", archive("missing", "1.2.4", [(name, name) for name in names[:-1]])),
    ("duplicate-companion", archive("duplicate", "1.2.4",
                                   [(name, name) for name in names] + [("other/family-helper", "family-helper")])),
    ("unsafe-companion", archive("unsafe", "1.2.4", [(name, name) for name in names[:-1]],
                                unsafe="../family-agent")),
]
for label, payload in invalid_archives:
    before = snapshot(destination, inodes=True)
    install(label, script, destination, version="1.2.4", payload=payload,
            extra=["--yes"], success=False)
    check(label + " leaves every existing file and inode unchanged",
          snapshot(destination, inodes=True) == before)
check("unsafe companion cannot escape extraction", not (work / "family-agent").exists())

# Refusal must include a pre-existing companion even when the primary is new.
companion_only = work / "companion-only"
companion_only.mkdir()
shutil.copy2(work / "payloads/1.2.3/family-helper", companion_only / "family-helper")
before = snapshot(companion_only, inodes=True)
install("companion-overwrite-needs-consent", script, companion_only, version="1.2.4", payload=v2,
        success=False)
check("existing companion preflight does not partially install primary",
      snapshot(companion_only, inodes=True) == before)
linked_companion = work / "linked-companion"
linked_companion.mkdir()
shutil.copy2(work / "payloads/1.2.3/nativefamily", linked_companion / "nativefamily")
(linked_companion / "family-helper").symlink_to(work / "payloads/1.2.3/family-helper")
before = snapshot(linked_companion, inodes=True)
install("linked-companion-refusal", script, linked_companion, version="1.2.4", payload=v2,
        extra=["--yes"], success=False)
check("linked companion refusal preserves primary and link before any replacement",
      snapshot(linked_companion, inodes=True) == before)

# A deterministic real rename failure after primary commit proves rollback of
# the transaction. The wrapper delegates every successful rename to real mv.
failure_tools = work / "failure-tools"
failure_tools.mkdir()
real_mv = shutil.which("mv")
(failure_tools / "mv").write_text("""#!/usr/bin/env bash
set -uo pipefail
argv=("$@")
source_path="${argv[${#argv[@]}-2]}"
destination_path="${argv[${#argv[@]}-1]}"
if [[ "$source_path" == */new/family-helper && "$destination_path" == "$FAMILY_FAILURE_DIR/family-helper" && ! -e "$FAMILY_FAILURE_MARKER" ]]; then
    printf 'failed-companion-commit\\n' > "$FAMILY_FAILURE_MARKER"
    printf 'failed family-helper\\n' >> "$FAMILY_RENAME_LOG"
    exit 73
fi
"$FAMILY_REAL_MV" "$@" || exit $?
if [[ "$source_path" == */new/* && "$destination_path" == "$FAMILY_FAILURE_DIR/"* ]]; then
    printf 'committed %s\\n' "${destination_path##*/}" >> "$FAMILY_RENAME_LOG"
fi
""")
(failure_tools / "mv").chmod(0o755)
failure_env = env | {"PATH": str(failure_tools) + os.pathsep + env["PATH"],
                     "FAMILY_FAILURE_DIR": str(destination), "FAMILY_REAL_MV": real_mv,
                     "FAMILY_FAILURE_MARKER": str(work / "failure-fired"),
                     "FAMILY_RENAME_LOG": str(work / "rename.log")}
before = snapshot(destination)
install("rollback-after-first-commit", script, destination, version="1.2.4", payload=v2,
        extra=["--yes"], selected_env=failure_env, success=False)
renames = (work / "rename.log").read_text() if (work / "rename.log").exists() else ""
check("rollback fixture observes actual primary commit before companion failure",
      "committed nativefamily\n" in renames and "failed family-helper\n" in renames
      and renames.index("committed nativefamily\n") < renames.index("failed family-helper\n"))
check("failed family commit restores all prior bytes, modes and directory entries",
      snapshot(destination) == before)
family("rolled-back family", destination, "1.2.3")

# Send a real signal to only the public installer PID while its child is at
# the second commit. Returning from the wrapper then exercises actual rename
# and signal forwarding/rollback; there is no replacement installer engine.
signal_ready = work / "signal-probe-ready"
probe_process = subprocess.Popen([sys.executable, "-c",
    'import signal,sys,time; from pathlib import Path; '
    'signal.signal(signal.SIGTERM, lambda *args: sys.exit(42)); '
    'Path(sys.argv[1]).write_text("ready"); time.sleep(10)', str(signal_ready)], env=env)
deadline = time.monotonic() + 3
while not signal_ready.exists() and probe_process.poll() is None and time.monotonic() < deadline:
    time.sleep(0.01)
try:
    probe_process.send_signal(signal.SIGTERM)
    signal_status = probe_process.wait(timeout=3)
except (OSError, subprocess.TimeoutExpired):
    signal_status = None
signal_capable = signal_ready.exists() and signal_status == 42
check("actual parent-to-child TERM capability probe succeeds", signal_capable)
if signal_capable:
    interrupted_dest = work / "interrupted-installed"
    interrupted_dest.mkdir()
    for name in names:
        shutil.copy2(work / "payloads/1.2.3" / name, interrupted_dest / name)
    (interrupted_dest / "unrelated.txt").write_text("preserve through interruption\n")
    before = snapshot(interrupted_dest)
    signal_tools = work / "signal-tools"
    signal_tools.mkdir()
    (signal_tools / "mv").write_text("""#!/usr/bin/env bash
set -uo pipefail
argv=("$@")
source_path="${argv[${#argv[@]}-2]}"
destination_path="${argv[${#argv[@]}-1]}"
if [[ "$source_path" == */new/family-helper && "$destination_path" == "$FAMILY_SIGNAL_DIR/family-helper" ]]; then
    printf 'ready\\n' > "$FAMILY_SIGNAL_READY"
    while [[ ! -e "$FAMILY_SIGNAL_RELEASE" ]]; do sleep 0.01; done
fi
"$FAMILY_REAL_MV" "$@" || exit $?
if [[ "$source_path" == */new/* && "$destination_path" == "$FAMILY_SIGNAL_DIR/"* ]]; then
    printf '%s\\n' "${destination_path##*/}" >> "$FAMILY_SIGNAL_LOG"
fi
""")
    (signal_tools / "mv").chmod(0o755)
    ready = work / "signal-commit-ready"
    release = work / "signal-commit-release"
    signal_log = work / "signal-renames.log"
    signal_env = env | {"PATH": str(signal_tools) + os.pathsep + env["PATH"],
                        "FAMILY_SIGNAL_DIR": str(interrupted_dest), "FAMILY_REAL_MV": real_mv,
                        "FAMILY_SIGNAL_READY": str(ready), "FAMILY_SIGNAL_RELEASE": str(release),
                        "FAMILY_SIGNAL_LOG": str(signal_log)}
    args = ["bash", str(script), "--version", "v1.2.4", "--dir", str(interrupted_dest),
            "--cache-dir", str(work / "signal-cache"), "--non-interactive", "--json",
            "--no-skills", "--offline", str(v2), "--yes"]
    process = subprocess.Popen(args, env=signal_env, cwd=work, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    deadline = time.monotonic() + 10
    while not ready.exists() and process.poll() is None and time.monotonic() < deadline:
        time.sleep(0.01)
    reached = ready.exists() and signal_log.exists() and signal_log.read_text() == "nativefamily\n"
    check("real interruption reaches second commit after replacing only primary", reached)
    if reached:
        process.send_signal(signal.SIGTERM)
        # Give the parent its own scheduling opportunity to forward TERM.
        time.sleep(0.1)
    release.write_text("continue real rename\n")
    out, err = process.communicate(timeout=15)
    (work / "signal-installer.out").write_bytes(out)
    (work / "signal-installer.log").write_bytes(err)
    result = subprocess.CompletedProcess(args, process.returncode, out, err)
    check("parent-only TERM makes the actual installer fail", result.returncode != 0)
    document("parent-only TERM", result, False)
    check("parent-only TERM restores every family member and unrelated file", snapshot(interrupted_dest) == before)
    family("interrupted family", interrupted_dest, "1.2.3")
else:
    print("SKIP: no parent-only installer interruption claim; actual TERM capability unavailable", flush=True)

receipt = install("full-family-upgrade", script, destination, version="1.2.4", payload=v2, extra=["--yes"])
family("full upgrade", destination, "1.2.4", receipt=receipt)
check("full upgrade preserves unrelated file inode and bytes",
      snapshot(destination, inodes=True).get(unrelated.name) == unrelated_before)

# An override is the complete selected set; an archive containing extra
# workspace members must not silently install the excluded global member.
override = [names[0], names[2]]
config(override=override)
override_script = generate("override")
override_dest = work / "override-installed"
receipt = install("platform-override", override_script, override_dest, payload=v1)
family("platform override", override_dest, "1.2.3", expected=override, receipt=receipt)
check("platform override excludes global-only companion", not (override_dest / names[1]).exists())
config(override=[])
singleton_script = generate("empty-override")
singleton_dest = work / "singleton-installed"
receipt = install("empty-override-singleton", singleton_script, singleton_dest, payload=v1)
family("empty override", singleton_dest, "1.2.3", expected=[names[0]], receipt=receipt)
check("empty override installs only primary", set(snapshot(singleton_dest)) == {names[0]})

# All online traffic is resolved at the named GitHub release boundary; cache
# writes and later offline acquisition/verification use unchanged production.
remote = work / "remote"
remote.mkdir()
asset = f"nativefamily-1.2.3-{triple}.tar.gz"
shutil.copy2(v1, remote / asset)
shutil.copy2(Path(str(v1) + ".sha256"), remote / (asset + ".sha256"))
transports = work / "transports"
(transports / "curl").write_text("""#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys
args = iter(sys.argv[1:])
destination = url = write_out = ''
for arg in args:
    if arg in ('-o', '--output'):
        destination = next(args, '')
    elif arg in ('-w', '--write-out'):
        write_out = next(args, '')
    elif arg == '--config':
        if next(args, '') == '-':
            for line in sys.stdin:
                if line.startswith('url = '):
                    url = json.loads(line[6:])
    elif arg in ('--proto', '--proto-redir', '--connect-timeout', '--max-time', '--retry', '--max-redirs'):
        next(args, '')
    elif arg.startswith('https:'):
        url = arg
with open(os.environ['FAMILY_TRANSPORT_LOG'], 'a') as log:
    log.write(url + '\\n')
prefix = 'https://github.com/example/nativefamily/releases/download/'
if not url.startswith(prefix) or not destination:
    sys.exit(23)
tag, separator, name = url[len(prefix):].partition('/')
if not separator or tag not in ('v1.2.3', 'v1.2.5') or '/' in name or not name:
    sys.exit(23)
source = Path(os.environ['FAMILY_REMOTE']) / name
code = 200 if tag == 'v1.2.3' and source.is_file() else 404
if code == 200:
    Path(destination).write_bytes(source.read_bytes())
else:
    Path(destination).write_bytes(b'')
if '%{http_code}' in write_out:
    print(str(code) + '\\n', end='')
elif code != 200:
    sys.exit(22)
""")
(transports / "gh").write_text("#!/usr/bin/env bash\nprintf 'gh unavailable\\n' >> \"$FAMILY_TRANSPORT_LOG\"\nexit 1\n")
for name in ["curl", "gh"]:
    (transports / name).chmod(0o755)
transport_log = work / "transport.log"
online_env = env | {"PATH": str(transports) + os.pathsep + env["PATH"],
                    "FAMILY_TRANSPORT_LOG": str(transport_log), "FAMILY_REMOTE": str(remote)}
cache = work / "verified-cache"
cached_dest = work / "online-installed"
receipt = install("online-cache-population", script, cached_dest, cache=cache, selected_env=online_env)
family("cache population", cached_dest, "1.2.3", receipt=receipt)
before_calls = transport_log.read_bytes() if transport_log.exists() else b""
check("online boundary fetched the real archive", asset.encode() in before_calls)
offline_dest = work / "offline-cache-installed"
receipt = install("verified-offline-cache", script, offline_dest, cache=cache,
                  extra=["--offline"], selected_env=online_env)
family("verified offline cache", offline_dest, "1.2.3", receipt=receipt)
check("verified offline cache makes no transport calls",
      (transport_log.read_bytes() if transport_log.exists() else b"") == before_calls)

# A local Git URL policy replaces only the transport. The generated source
# engine must fetch the pinned commit and compile all three real workspace
# members, including two outside Cargo's default-members.
source_tree = work / "source-repository"
source_tree.mkdir()
(source_tree / "Cargo.toml").write_text(
    '[workspace]\nresolver = "2"\nmembers = ["primary", "helper", "agent"]\ndefault-members = ["primary"]\n')
for package, name in zip(["primary", "helper", "agent"], names):
    package_dir = source_tree / package
    (package_dir / "src").mkdir(parents=True)
    (package_dir / "Cargo.toml").write_text(
        f'[package]\nname = "{name}"\nversion = "1.2.5"\nedition = "2021"\n')
    (package_dir / "src/main.rs").write_text(f'fn main() {{ println!("{name} 1.2.5"); }}\n')
required("source-init", ["git", "init", "-q", "-b", "main", source_tree])
required("source-author", ["git", "-C", source_tree, "config", "user.name", "DSR integration"])
required("source-email", ["git", "-C", source_tree, "config", "user.email", "test@example.invalid"])
required("source-lock", ["cargo", "generate-lockfile", "--offline", "--manifest-path", source_tree / "Cargo.toml"])
required("source-add", ["git", "-C", source_tree, "add", "Cargo.toml", "Cargo.lock", "primary", "helper", "agent"])
required("source-commit", ["git", "-C", source_tree, "commit", "-qm", "real executable family"])
required("source-tag", ["git", "-C", source_tree, "tag", "v1.2.5"])
pin = required("source-pin", ["git", "-C", source_tree, "rev-parse", "HEAD"]).stdout.decode().strip()
required("source-transport", ["git", "config", "--file", env["GIT_CONFIG_GLOBAL"],
                              "url." + source_tree.as_uri() + ".insteadOf", "https://github.com/example/nativefamily.git"])
probe = command("source-watchdog-capability", ["bash", "-c",
                'source "$1"; _isb_run 3 "$2" printf watchdog-probe', "_",
                root / "src/install_source.sh", work / "watchdog-probe.log"])
source_script = script
source_env = online_env
if probe.returncode != 0:
    host_pid = ""
    namespace_pids = []
    if Path("/proc/self/stat").is_file() and Path("/proc/self/status").is_file():
        host_pid = Path("/proc/self/stat").read_text().split()[0]
        namespace_pids = next((line.split()[1:] for line in Path("/proc/self/status").read_text().splitlines()
                               if line.startswith("NSpid:")), [])
    observed = command("independent-pid-namespace", ["ps", "-o", "pid=", "-p", str(os.getpid())])
    mismatch = (probe.returncode == 3 and not (work / "watchdog-probe.log").exists()
                and len(namespace_pids) >= 2 and host_pid != str(os.getpid())
                and namespace_pids[0] == host_pid and namespace_pids[-1] == str(os.getpid())
                and observed.stdout.decode().strip() != str(os.getpid()))
    check("watchdog boundary has independent host/namespace PID mismatch evidence", mismatch)
    if not mismatch:
        raise RuntimeError("source watchdog failed without independent PID namespace evidence")
    # This host exposes /proc from a different PID namespace. Run the actual
    # generated main with only its process-supervision boundary substituted;
    # this phase proves real Git/Cargo/family installation, not the watchdog.
    print("BOUNDARY FIXTURE: source watchdog unavailable; real Git/Cargo run without production supervision", flush=True)
    source_script = work / "source-watchdog-launcher.sh"
    source_script.write_text("""#!/usr/bin/env bash
set -uo pipefail
source <(awk '/^# Emit one machine-readable result on every failure/{exit} {print}' "$FAMILY_STANDALONE_INSTALLER")
_isb_run() {
    local limit="$1" log="$2"
    shift 2
    [[ "$limit" =~ ^[1-9][0-9]{0,4}$ && ! -e "$log" && ! -L "$log" ]] || return 4
    "$@" </dev/null > "$log" 2>&1
}
for arg in "$@"; do [[ "$arg" != --json ]] || _JSON_MODE=true; done
if main "$@"; then
    :
else
    status=$?
    if ! $_JSON_EMITTED; then _json_result error "Installation failed (exit $status)" "$_VERSION" ""; fi
    exit "$status"
fi
""")
    source_env = online_env | {"FAMILY_STANDALONE_INSTALLER": str(script)}
if source_script is not None:
    source_dest = work / "source-installed"
    receipt = install("generated-source-family", source_script, source_dest, version=None,
                      extra=["--from-source", "--source-ref", pin, "--source-timeout", "60"],
                      selected_env=source_env)
    family("generated source family", source_dest, "1.2.5", receipt=receipt)
    source_receipt = receipt.get("source", {})
    check("source family receipt binds the fetched commit and trust mode",
          receipt.get("method") == "source" and receipt.get("signed_release") is False
          and source_receipt.get("source_commit") == pin)
    source_binaries = source_receipt.get("binaries", [])
    check("source family retains complete provenance without temporary paths",
          [entry.get("name") for entry in source_binaries] == names
          and all(entry.get("path") in (None, str(source_dest / entry["name"])) for entry in source_binaries))
    check("source family leaves verified release cache unchanged",
          (transport_log.read_bytes() if transport_log.exists() else b"") == before_calls)
    fallback_dest = work / "source-fallback-installed"
    receipt = install("unavailable-release-source-fallback", source_script, fallback_dest, version="1.2.5",
                      extra=["--allow-source-build", "--source-timeout", "60"], selected_env=source_env)
    family("source fallback family", fallback_dest, "1.2.5", receipt=receipt)
    check("unavailable release fallback resolves its explicit release tag",
          receipt.get("method") == "source" and receipt.get("source", {}).get("source_commit") == pin
          and receipt.get("source", {}).get("requested_ref") == "refs/tags/v1.2.5")
    check("source fallback was triggered by actual release acquisition failure",
          b"/releases/download/v1.2.5/" in transport_log.read_bytes()[len(before_calls):])

# These are Windows selection-policy tests on the current filesystem, not
# native Windows execution or NTFS acceptance. Load unchanged generated
# functions, select their real Windows policy, and inspect genuine PE members.
windows_go_probe = command("windows-go-probe", ["go", "version"]) if shutil.which("go") else None
if (shutil.which("unzip") and windows_go_probe is not None and windows_go_probe.returncode == 0
        and windows_go_probe.stdout.startswith(b"go version ")):
    print("POLICY BOUNDARY: Windows archive naming/extraction and real PE bytes on this host; no native Windows claim", flush=True)
    windows_payloads = work / "payloads/windows-amd64"
    windows_payloads.mkdir()
    windows_build_env = env | dict(GOENV="off", GOFLAGS="", GOWORK="off", GOTOOLCHAIN="local",
                                   GOOS="windows", GOARCH="amd64", CGO_ENABLED="0", GOTELEMETRY="off")
    for name in names:
        source = windows_payloads / (name + ".go")
        source.write_text(f'package main\nfunc main() {{ println("{name} Windows fixture") }}\n')
        required("compile-windows-" + name, ["go", "build", "-trimpath", "-o", windows_payloads / name, source],
                 selected_env=windows_build_env)
    windows_names = [name + ".EXE" for name in names]
    config(family=windows_names)
    config_path = work / "config/repos.d/nativefamily.yaml"
    windows_config = json.loads(config_path.read_text())
    windows_config.update(binary_name=windows_names[0], targets=["windows/amd64"],
                          target_triples={"windows/amd64": "x86_64-pc-windows-msvc"},
                          archive_format={"windows": "zip"})
    config_path.write_text(json.dumps(windows_config) + "\n")
    windows_script = generate("windows-policy")
    windows_launcher = work / "windows-policy-launcher.sh"
    windows_launcher.write_text("""#!/usr/bin/env bash
set -uo pipefail
source <(awk '/^# Emit one machine-readable result on every failure/{exit} {print}' "$1")
_select_install_family windows/amd64 || exit $?
_extract_archive "$2" "$3" zip || exit $?
_select_archive_binaries "$3" || exit $?
selected_names=$(printf '%s\\n' "${_INSTALL_NAMES[@]}" | jq -Rsc 'split("\\n")[:-1]') || exit $?
selected_paths=$(printf '%s\\n' "${_INSTALL_PATHS[@]}" | jq -Rsc 'split("\\n")[:-1]') || exit $?
jq -nc --argjson names "$selected_names" --argjson paths "$selected_paths" '{names:$names, paths:$paths}'
""")

    def windows_archive(label, extra=()):
        path = work / "archives" / (label + ".zip")
        with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED) as archive_file:
            for name in names:
                archive_file.write(windows_payloads / name, "release/" + name.upper() + ".EXE")
            for member, name in extra:
                archive_file.write(windows_payloads / name, member)
        return path

    windows_zip = windows_archive("windows-uppercase")
    windows_extract = work / "windows-selected"
    result = command("windows-uppercase-members",
                     ["bash", windows_launcher, windows_script, windows_zip, windows_extract])
    check("Windows policy selects uppercase .EXE archive members", result.returncode == 0)
    try:
        selected = json.loads(result.stdout)
    except (ValueError, UnicodeDecodeError):
        selected = {}
    check("Windows policy normalizes configured .EXE suffix exactly once",
          selected.get("names") == [name + ".exe" for name in names])
    paths = selected.get("paths", [])
    for index, name in enumerate(names):
        selected_path = Path(paths[index]) if index < len(paths) else None
        check("Windows case-insensitive selection preserves actual bytes of " + name,
              selected_path is not None and selected_path.is_file()
              and selected_path.name == name.upper() + ".EXE"
              and digest(selected_path) == digest(windows_payloads / name))

    case_collision = windows_archive("windows-casefold-collision", [("RELEASE/nativefamily.exe", names[0])])
    collision_extract = work / "windows-collision-extract"
    result = command("windows-pre-extraction-collision",
                     ["bash", windows_launcher, windows_script, case_collision, collision_extract])
    check("Windows casefold path collision is refused", result.returncode != 0)
    check("Windows casefold collision refuses before creating extraction directory", not collision_extract.exists())
    check("Windows casefold refusal identifies the duplicate archive member",
          b"Duplicate archive member:" in result.stderr)

    ambiguous = windows_archive("windows-ambiguous-member", [("other/NativeFamily.exe", names[0])])
    ambiguous_extract = work / "windows-ambiguous-extract"
    result = command("windows-ambiguous-required-member",
                     ["bash", windows_launcher, windows_script, ambiguous, ambiguous_extract])
    check("Windows casefold member ambiguity across directories is refused", result.returncode != 0)
    check("Windows ambiguity refusal comes from actual member selection",
          ambiguous_extract.is_dir() and b"exactly one matching binary" in result.stderr)
else:
    print("SKIP: Windows archive-policy fixtures require unzip and genuine Go; no Windows policy claim", flush=True)

rust_toolchain_requirements()
print(f"Results: {passed} passed, {failed} failed; evidence {work}", flush=True)
sys.exit(1 if failed else 0)
PY
