#!/usr/bin/env bash
# Exercise the generated installer, not copies of its verification functions.
# Real tar archives and SHA256; only remote transports/minisign failure are fixtures.
set -uo pipefail
case "$#:${1:-}" in
    0:|1:--portable-bash-only|1:--static-go-only|1:--static-go-routing-only|1:--strict-contracts-only|1:--credential-routing-only|1:--cache-identity-only|1:--executable-targets-only|1:--github-size-only) ;;
    *) printf 'Usage: %s [--portable-bash-only|--static-go-only|--static-go-routing-only|--strict-contracts-only|--credential-routing-only|--cache-identity-only|--executable-targets-only|--github-size-only]\n' "$0" >&2; exit 4 ;;
esac
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ROOT="${DSR_TEST_ROOT:-$ROOT}"
# Real cross-compiled payloads through the public generated installer. Host
# discovery is explicitly adapted; foreign binaries are inspected, not claimed
# to run on this host. Every archive has a real checksum and Minisign signature.
test_executable_targets() (
    local dependency
    for dependency in python3 bash jq yq go minisign od tar; do
        command -v "$dependency" >/dev/null 2>&1 || {
            printf 'SKIP: executable target regression requires %s\n' "$dependency"
            return 77
        }
    done
    go version >/dev/null 2>&1 || { printf 'SKIP: a genuine Go compiler is required\n'; return 77; }
    python3 -I - "$ROOT" <<'DSR_EXECUTABLE_TARGETS_PY'
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile

root = Path(sys.argv[1])
work = Path(tempfile.mkdtemp(prefix='dsr-installer-targets-')).resolve()
print('Executable target evidence retained at: ' + str(work), flush=True)
env = {k: v for k, v in os.environ.items() if k not in ('BASH_ENV', 'ENV') and not k.startswith('BASH_FUNC_')}
env.update(DSR_CONFIG_DIR=str(work / 'config'), DSR_INSTALLER_DIR=str(work / 'generated'),
           DSR_GH_TOKEN='', GITHUB_TOKEN='', GH_TOKEN='', NO_COLOR='1')
for name in ('config/repos.d', 'compiled', 'archives', 'results', 'tools'):
    (work / name).mkdir(parents=True)
passed = failed = sequence = 0
platforms = ['linux/amd64', 'linux/arm64', 'linux/386', 'linux/armv7',
             'darwin/amd64', 'darwin/arm64', 'windows/amd64', 'windows/arm64',
             'windows/386', 'freebsd/amd64']


def check(label, condition):
    global passed, failed
    if condition:
        passed += 1
        print('PASS: ' + label, flush=True)
    else:
        failed += 1
        print('FAIL: ' + label, flush=True)


def run(args, *, environment=None, timeout=60):
    return subprocess.run(args, cwd=work, env=environment or env, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, timeout=timeout)


def require(args, **kwargs):
    result = run(args, **kwargs)
    if result.returncode:
        raise RuntimeError('Command failed: ' + repr(args) + '\n' + result.stderr.decode(errors='replace'))
    return result


require(['minisign', '-G', '-W', '-p', str(work / 'public.key'), '-s', str(work / 'secret.key')])
public = (work / 'public.key').read_text().splitlines()[1]
config = dict(tool_name='demo', repo='example/demo', binary_name='demo', language='go',
              workspace_binaries=['demo', 'worker'], targets=platforms, archive_format='tar.gz',
              artifact_naming='${name}-${version}-${os}-${arch}', minisign_pubkey=public)
(work / 'config/repos.d/demo.yaml').write_text(json.dumps(config) + '\n')
module = env.get('DSR_INSTALL_GEN_MODULE', str(root / 'src/install_gen.sh'))
generated = require(['bash', '-c', 'source "$1"; install_gen_create demo --config-dir "$2"',
                     '_', module, str(work / 'config')])
installer = Path(generated.stdout.decode().strip())
require(['bash', '-n', str(installer)])
(work / 'main.go').write_text('package main\nfunc main() { println("native-target-fixture") }\n')
compiled = {}
for target in platforms:
    operating_system, architecture = target.split('/')
    compiler = env | dict(GOENV='off', GOFLAGS='', GOWORK='off', GOTOOLCHAIN='local',
                          GOOS=operating_system, GOARCH='arm' if architecture == 'armv7' else architecture,
                          GOARM='7', CGO_ENABLED='0', GOTELEMETRY='off', GOMAXPROCS='2')
    output = work / 'compiled' / target.replace('/', '-')
    result = require(['go', 'build', '-trimpath', '-o', str(output), str(work / 'main.go')], environment=compiler)
    (work / 'results' / (target.replace('/', '-') + '-compiler.log')).write_bytes(result.stdout + result.stderr)
    compiled[target] = output.read_bytes()
print('Compiled genuine ELF, Mach-O and PE payloads for all ten supported platforms', flush=True)

real_uname = shutil.which('uname')
(work / 'tools/uname').write_text('''#!/usr/bin/env bash
case "${1:-}" in
    -s) printf '%s\\n' "$DSR_TARGET_OS" ;;
    -m) printf '%s\\n' "$DSR_TARGET_ARCH" ;;
    *) exec "$DSR_REAL_UNAME" "$@" ;;
esac
''')
(work / 'tools/uname').chmod(0o755)
os_names = dict(linux='Linux', darwin='Darwin', windows='MINGW64_NT', freebsd='FreeBSD')
arch_names = dict(amd64='x86_64', arm64='aarch64', **{'386': 'i686'}, armv7='armv7l')


def selection_environment(target):
    operating_system, architecture = target.split('/')
    return env | dict(PATH=str(work / 'tools') + os.pathsep + env['PATH'],
                      DSR_TARGET_OS=os_names[operating_system], DSR_TARGET_ARCH=arch_names[architecture],
                      DSR_REAL_UNAME=real_uname)


def member_names(target):
    return ['demo.exe', 'worker.exe'] if target.startswith('windows/') else ['demo', 'worker']


def snapshot(directory):
    return {p.name: (p.read_bytes(), stat.S_IMODE(p.stat().st_mode), p.stat().st_ino)
            for p in directory.iterdir() if p.is_file()}


def package(target, payloads, label):
    archive = work / 'archives' / (label + '.tar.gz')
    with tarfile.open(archive, 'w:gz') as stream:
        for name, data in zip(member_names(target), payloads):
            entry = tarfile.TarInfo(name)
            entry.size, entry.mode = len(data), 0o755
            stream.addfile(entry, io.BytesIO(data))
    asset = 'demo-1.2.3-' + target.replace('/', '-') + '.tar.gz'
    Path(str(archive) + '.sha256').write_text(hashlib.sha256(archive.read_bytes()).hexdigest() + '  ' + asset + '\n')
    require(['minisign', '-S', '-s', str(work / 'secret.key'), '-m', str(archive),
             '-x', str(archive) + '.minisig', '-t', 'installer target regression'])
    return archive


def exercise(label, target, payloads, accepted, *, script=None, online=False):
    global sequence
    sequence += 1
    case = work / ('case-' + str(sequence))
    prefix = case / 'bin'
    prefix.mkdir(parents=True)
    for name in member_names(target) + ['unrelated']:
        (prefix / name).write_bytes(('prior-' + name + '\n').encode())
        (prefix / name).chmod(0o751)
    before = snapshot(prefix)
    archive = package(target, payloads, str(sequence))
    arguments = ['bash', str(script or installer), '--dir', str(prefix), '--cache-dir', str(case / 'cache'),
                 '--yes', '--no-skills', '--json', '--non-interactive']
    if target.startswith('linux/'):
        arguments += ['--libc', 'gnu']
    selected_env = selection_environment(target) | dict(DSR_TARGET_ARCHIVE=str(archive),
                                                        DSR_TARGET_HOOKS=str(case / 'hooks'))
    if online:
        arguments += ['--allow-source-build', '--source-if-stale', '0']
    else:
        arguments += ['--version', 'v1.2.3', '--offline', str(archive), '--require-signatures']
    result = run(arguments, environment=selected_env, timeout=30)
    (case / 'stdout').write_bytes(result.stdout)
    (case / 'stderr').write_bytes(result.stderr)
    try:
        receipt = json.loads(result.stdout)
    except (ValueError, UnicodeDecodeError):
        receipt = {}
    if accepted:
        correct = (result.returncode == 0 and receipt.get('status') == 'success' and
                   all((prefix / name).read_bytes() == data for name, data in zip(member_names(target), payloads)) and
                   (prefix / 'unrelated').read_bytes() == before['unrelated'][0])
        check(label, correct)
    else:
        correct = (result.returncode == 7 and receipt.get('status') == 'error' and snapshot(prefix) == before and
                   b'Executable format or architecture' in result.stderr)
        check(label + ' refuses before replacing any member', correct)
    return case, result


for target in platforms:
    exercise('matching ' + target + ' signed family installs', target, [compiled[target]] * 2, True)
    if target.endswith('/amd64'):
        wrong = target.split('/')[0] + '/arm64'
        if wrong not in compiled:
            wrong = 'linux/arm64'
    else:
        wrong = target.split('/')[0] + '/amd64'
    exercise('foreign CPU for ' + target, target, [compiled[target], compiled[wrong]], False)

for target, foreign in [('linux/amd64', 'windows/amd64'), ('darwin/arm64', 'linux/arm64'),
                        ('windows/amd64', 'darwin/amd64'), ('freebsd/amd64', 'windows/amd64')]:
    exercise('foreign format ' + foreign + ' for ' + target, target, [compiled[target], compiled[foreign]], False)

for label, target, data in [
    ('truncated ELF header', 'linux/amd64', compiled['linux/amd64'][:40]),
    ('truncated Mach-O header', 'darwin/arm64', compiled['darwin/arm64'][:20]),
    ('truncated DOS/PE header', 'windows/amd64', compiled['windows/amd64'][:60]),
    ('unrecognized payload', 'linux/amd64', b'this is not an executable\n'),
    ('empty interpreter token', 'linux/amd64', b'#! /   \nprintf bad\n'),
]:
    exercise(label, target, [compiled[target], data], False)

for label, target, offset, value in [
    ('ELF object is not an executable', 'linux/amd64', 16, struct.pack('<H', 1)),
    ('ELF class must match machine', 'linux/amd64', 4, b'\x01'),
    ('Linux cannot use explicit FreeBSD OSABI', 'linux/amd64', 7, b'\x09'),
]:
    changed = bytearray(compiled[target])
    changed[offset:offset + len(value)] = value
    exercise(label, target, [compiled[target], bytes(changed)], False)

pe = compiled['windows/amd64']
pe_offset = struct.unpack_from('<I', pe, 60)[0]
for label, offset, value in [
    ('PE DLL is not a program', pe_offset + 22, struct.pack('<H', struct.unpack_from('<H', pe, pe_offset + 22)[0] | 0x2000)),
    ('PE32 optional header cannot label AMD64', pe_offset + 24, struct.pack('<H', 0x10b)),
    ('EFI subsystem is not a Windows application', pe_offset + 24 + 68, struct.pack('<H', 10)),
]:
    changed = bytearray(pe)
    changed[offset:offset + len(value)] = value
    exercise(label, 'windows/amd64', [pe, bytes(changed)], False)


def fat64_or_32(wide=False, only_arm=False):
    selected = ['darwin/arm64'] if only_arm else ['darwin/amd64', 'darwin/arm64']
    rows = []
    body = bytearray(4096)
    for target in selected:
        data = compiled[target]
        offset = len(body)
        cpu, subtype = struct.unpack_from('<II', data, 4)
        rows.append(struct.pack('>IIQQII', cpu, subtype, offset, len(data), 12, 0) if wide else
                    struct.pack('>IIIII', cpu, subtype, offset, len(data), 12))
        body.extend(data)
        body.extend(bytes((-len(body)) % 4096))
    table = struct.pack('>II', 0xcafebabf if wide else 0xcafebabe, len(rows)) + b''.join(rows)
    body[:len(table)] = table
    return bytes(body)


for wide in (False, True):
    universal = fat64_or_32(wide)
    for target in ('darwin/amd64', 'darwin/arm64'):
        exercise(('fat64' if wide else 'fat32') + ' selects ' + target, target, [universal] * 2, True)
exercise('fat container lacks selected CPU', 'darwin/amd64', [fat64_or_32(only_arm=True)] * 2, False)
bad_fat = bytearray(fat64_or_32(True))
struct.pack_into('>Q', bad_fat, 16, 1 << 63)
exercise('fat64 overflowing slice offset', 'darwin/amd64', [bytes(bad_fat)] * 2, False)
bad_fat = bytearray(fat64_or_32())
first_offset = struct.unpack_from('>I', bad_fat, 16)[0]
struct.pack_into('>I', bad_fat, 36, first_offset)
exercise('overlapping fat slices', 'darwin/amd64', [bytes(bad_fat)] * 2, False)
bad_macho = bytearray(compiled['darwin/amd64'])
bad_macho[:32] = struct.pack('>8I', *struct.unpack_from('<8I', bad_macho))
exercise('big-endian modern Mach-O CPU', 'darwin/amd64', [bytes(bad_macho)] * 2, False)
launcher = b'#!/bin/sh\nprintf "portable-launcher\\n"\n'
exercise('explicit shebang launchers remain supported', 'linux/amd64', [launcher] * 2, True)
exercise('MSYS shebang launcher compatibility remains explicit', 'windows/amd64', [launcher] * 2, True)

# Upstream acquisition and freshness are deliberate adapters. Actual signature,
# archive, member selection and destination operations stay in the generated CLI.
marker = '# Emit one machine-readable result on every failure, including preflight.\n'
text = installer.read_text()
if text.count(marker) != 1:
    raise RuntimeError('Cannot locate generated entry point')
hooks = r'''
_get_latest_version() { printf 'v1.2.3\n'; }
_fetch_release_asset() {
    case "$1" in
        *.tar.gz) cp "$DSR_TARGET_ARCHIVE" "$2" ;;
        *.tar.gz.sha256) cp "$DSR_TARGET_ARCHIVE.sha256" "$2" ;;
        *.tar.gz.minisig) cp "$DSR_TARGET_ARCHIVE.minisig" "$2" ;;
        *) return 1 ;;
    esac
}
install_source_freshness() { printf 'freshness\n' >> "$DSR_TARGET_HOOKS"; return 1; }
install_source_build() { printf 'source\n' >> "$DSR_TARGET_HOOKS"; return 1; }
'''
adapted = work / 'acquisition-adapter.sh'
adapted.write_text(text.replace(marker, hooks + '\n' + marker))
case, result = exercise('wrong CPU cannot trigger stale source fallback', 'linux/amd64',
                        [compiled['linux/amd64'], compiled['linux/arm64']], False, script=adapted, online=True)
check('foreign payload stops before freshness or source callbacks', not (case / 'hooks').exists())

# The same transaction is used for source receipts. Feed it already-compiled
# foreign bytes to prove its final staging gate is independent of extraction.
shared = work / 'shared-activation'
shared.mkdir()
for name in ('demo', 'worker'):
    (shared / name).write_bytes(('prior-' + name).encode())
before = snapshot(shared)
activation = work / 'shared-activation.sh'
activation.write_text(text.split(marker)[0] + r'''
_select_install_family linux/amd64 || exit $?
_INSTALL_DIR="$1"; _TEMP_DIR="$2"; _AUTO_YES=true; _NON_INTERACTIVE=true
_INSTALL_PATHS=("$3" "$4")
_install_binaries
''')
result = run(['bash', str(activation), str(shared), str(work),
              str(work / 'compiled/linux-amd64'), str(work / 'compiled/linux-arm64')], timeout=30)
check('shared source/release staging rejects foreign companion before any replacement',
      result.returncode == 7 and snapshot(shared) == before)

print('Executable target admission: %s passed, %s failed' % (passed, failed), flush=True)
raise SystemExit(0 if failed == 0 else 1)
DSR_EXECUTABLE_TARGETS_PY
)

if [[ "${1:-}" == --executable-targets-only ]]; then
    test_executable_targets
    exit $?
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/dsr-install-integrity.XXXXXXXX") || exit 1
# Installer output admission rejects symlink ancestors, including macOS /var.
work=$(cd "$work" && pwd -P) || exit 1
trap '[[ "${DSR_TEST_KEEP_TEMP:-0}" == 1 ]] || rm -rf -- "$work"' EXIT
passed=0 failed=0
check() {
    local label="$1"; shift
    if "$@"; then passed=$((passed + 1)); echo "ok - $label"
    else failed=$((failed + 1)); echo "not ok - $label"; fi
}
mkdir -p "$work/config/repos.d" "$work/payload" "$work/remote" "$work/transports" "$work/home"
export DSR_CONFIG_DIR="$work/config" DSR_INSTALLER_DIR="$work/generated"
export HOME="$work/home" NO_COLOR=1
cat > "$DSR_CONFIG_DIR/repos.d/demo.yaml" <<'CONFIG'
tool_name: demo
repo: example/demo
binary_name: demo
language: go
artifact_naming: ${name}-${version}-${os}-${arch}
CONFIG
# shellcheck source=../../src/install_gen.sh
source "${DSR_INSTALL_GEN_MODULE:-$ROOT/src/install_gen.sh}"
installer=$(install_gen_create demo 2> "$work/generate.log") || exit 1
check 'generated Bash parses' bash -n "$installer"
cat > "$work/payload/demo" <<'PAYLOAD'
#!/usr/bin/env bash
printf 'demo 1.2.3\n'
PAYLOAD
chmod +x "$work/payload/demo"
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) exit 3 ;; esac
asset="demo-1.2.3-$os-$arch.tar.gz"
tar -czf "$work/remote/$asset" -C "$work/payload" demo || exit 1
hash=$(sha256sum < "$work/remote/$asset" | awk '{print $1}')
export REMOTE="$work/remote" CALLS="$work/calls" ASSET="$asset"
export CURL_FAIL=0 GH_FAIL=0 LATEST_MODE=none GH_VIEW_TAG=''
export LATEST_JSON='{"id":17,"tag_name":"v1.2.3","draft":false}' LATEST_URL='https://github.com/example/demo/releases/tag/v1.2.3'
cat > "$work/transports/curl" <<'TRANSPORT'
#!/usr/bin/env bash
set -uo pipefail
url='' dest='' write_out='' config_stdin=false
while (($#)); do
    case "$1" in
        -o|--output) dest="$2"; shift 2 ;;
        --proto|--proto-redir|--connect-timeout|--max-time|--retry|--max-redirs) shift 2 ;;
        -w|--write-out) write_out="$2"; shift 2 ;;
        --config) [[ "$2" != - ]] || config_stdin=true; shift 2 ;;
        https:*) url="$1"; shift ;;
        *) shift ;;
    esac
done
if $config_stdin; then
    while IFS= read -r line; do
        if [[ "$line" == 'url = "'*'"' ]]; then
            url="${line#'url = "'}"; url="${url%'"'}"
            url="${url//\\\"/\"}"; url="${url//\\\\/\\}"
        fi
    done
fi
printf 'curl %s\n' "$url" >> "$CALLS"
response() {
    local code="$1" body="${2:-}" location="${3:-}"
    if [[ -n "$dest" ]]; then printf '%s' "$body" > "$dest" || return 23
    else printf '%s' "$body" || return 23; fi
    if [[ "$write_out" == *http_code* ]]; then printf '%s\n%s' "$code" "$location"
    elif [[ "$write_out" == *url_effective* ]]; then printf '%s' "${location:-$url}"
    elif [[ "$code" != 200 ]]; then return 22; fi
}
[[ "$CURL_FAIL" == 0 ]] || { response 503; exit $?; }
if [[ "$url" == https://api.github.com/* ]]; then
    [[ "$LATEST_MODE" == api ]] || { response 404; exit $?; }
    response 200 "$LATEST_JSON"; exit $?
fi
if [[ "$url" == https://github.com/example/demo/releases/latest ]]; then
    [[ "$LATEST_MODE" == redirect || "$LATEST_MODE" == api ]] || { response 404; exit $?; }
    response 302 '' "$LATEST_URL"; exit $?
fi
if [[ "$url" == "$LATEST_URL" ]]; then
    response 200; exit $?
fi
name="${url##*/}"
[[ -f "$REMOTE/$name" ]] || { response 404; exit $?; }
cp "$REMOTE/$name" "$dest" || exit 23
[[ "$write_out" != *http_code* ]] || printf '200\n'
TRANSPORT
cat > "$work/transports/gh" <<'TRANSPORT'
#!/usr/bin/env bash
set -uo pipefail
operation="${1:-} ${2:-}"
repo='' hostname='' asset='' dest='' endpoint="${!#}" include=false
while (($#)); do
    case "$1" in
        --repo) repo="$2"; shift 2 ;;
        --hostname) hostname="$2"; shift 2 ;;
        --pattern) asset="$2"; shift 2 ;;
        --output) dest="$2"; shift 2 ;;
        --include) include=true; shift ;;
        *) shift ;;
    esac
done
if [[ "$operation" == 'auth token' ]]; then
    if [[ -n "${CREDENTIAL_CALLS:-}" ]]; then
        printf 'auth\t%s\t%s\n' "${GH_HOST:-github.com}" "$hostname" >> "$CREDENTIAL_CALLS"
    fi
    [[ "$hostname" == github.com && "${GH_AUTH_FAIL:-0}" == 0 ]] || exit 1
    printf '%s\n' "${GH_STORED_TOKEN-installer-fixture-stored}"
    exit 0
fi
# Model gh's own host and token precedence, independently of the installer.
host="${GH_HOST:-github.com}"
[[ "$repo" != */*/* ]] || host="${repo%%/*}"
[[ -z "$hostname" ]] || host="$hostname"
token="${GH_TOKEN:-${GITHUB_TOKEN:-${GH_STORED_TOKEN-installer-fixture-stored}}}"
if [[ -n "${CREDENTIAL_CALLS:-}" ]]; then
    printf '%s\t%s\t%s\t%s\t%s\n' "$operation" "$host" "$repo" "$token" "$asset" >> "$CREDENTIAL_CALLS"
fi
if [[ "${GH_VERIFY_CONTEXT:-0}" == 1 ]]; then
    [[ "$host" == github.com && "$token" == "$GH_EXPECTED_TOKEN" ]] || exit 1
    [[ "$operation" == api\ * || "$repo" == "$GH_EXPECTED_REPO" || "$repo" == "github.com/$GH_EXPECTED_REPO" ]] || exit 1
fi
if [[ "$operation" == api\ * ]]; then
    base=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
    if $include; then printf 'HTTP/2.0 200 OK\r\nContent-Type: application/json\r\n\r\n'; fi
    case "$endpoint" in
        'repos/example/demo/commits?per_page=1') printf '[{"sha":"%s"}]\n' "$head" ;;
        repos/example/demo/commits/tags%2Fv1.2.3) printf '{"sha":"%s"}\n' "$base" ;;
        "repos/example/demo/compare/$base...$head?per_page=1")
            printf '{"base_commit":{"sha":"%s"},"merge_base_commit":{"sha":"%s"},"status":"ahead","ahead_by":1,"behind_by":0,"total_commits":1,"commits":[{"sha":"%s"}]}\n' "$base" "$base" "$head" ;;
        *) exit 1 ;;
    esac
    exit 0
fi
if [[ "$operation" == 'release view' ]]; then
    printf 'gh view\n' >> "$CALLS"
    [[ "$GH_FAIL" == 0 && -n "$GH_VIEW_TAG" ]] || exit 1
    printf '%s\n' "$GH_VIEW_TAG"; exit 0
fi
printf 'gh %s\n' "$asset" >> "$CALLS"
[[ "$GH_FAIL" == 0 && -n "$asset" && -n "$dest" && -f "$REMOTE/$asset" ]] || exit 1
if [[ "${GH_SIZE_MODE:-}" == cancel ]]; then exit 2; fi
if [[ "${GH_SIZE_MODE:-}" == overflow-hang ]]; then
    # The real supervisor must stop both the writer and its resistant child
    # when the bounded reader closes, without waiting for the request deadline.
    trap '' HUP INT TERM PIPE
    sleep 60 &
    printf '%s %s\n' "$$" "$!" > "$CALLS.writer"
    if [[ "$dest" == - ]]; then head -c 65 /dev/zero
    else head -c 65 /dev/zero > "$dest"; fi
    wait
    exit 0
fi
if [[ "$dest" == - ]]; then cat "$REMOTE/$asset"
else cp "$REMOTE/$asset" "$dest"; fi
TRANSPORT
chmod +x "$work/transports/curl" "$work/transports/gh"
export PATH="$work/transports:$PATH"
case_id=0 status=0 case_dir=''
VERSION_ARGS=(--version v1.2.3)
run_install() {
    case_id=$((case_id + 1)); case_dir="$work/case-$case_id"
    mkdir -p "$case_dir"
    status=0
    "${INSTALL_BASH:-bash}" "$installer" "${VERSION_ARGS[@]}" --dir "${INSTALL_DIR:-$case_dir/bin}" \
        --cache-dir "$case_dir/cache" --non-interactive --json --no-skills "$@" \
        > "$case_dir/out" 2> "$case_dir/err" || status=$?
}
# `curl | bash` on stock macOS runs Bash 3.2. DSR_TEST_LEGACY_BASH names a
# pre-4 bash on hosts whose /bin/bash is modern; without one these cases skip.
legacy_bash="${DSR_TEST_LEGACY_BASH:-/bin/bash}"
if [[ -x "$legacy_bash" ]] && "$legacy_bash" -c '((BASH_VERSINFO[0] < 4))' 2>/dev/null; then
    legacy_version=$("$legacy_bash" -c 'printf %s "$BASH_VERSION"')
else
    legacy_bash='' legacy_version=''
fi
success() { [[ $status -eq 0 && -x "$case_dir/bin/demo" ]] && jq -es 'length == 1 and .[0].status == "success"' "$case_dir/out" >/dev/null; }
blocked() { [[ $status -ne 0 && ! -e "$case_dir/bin/demo" && ! -e "$case_dir/cache/demo/example/demo/v1.2.3/$os-$arch/tar.gz/$asset/payload" ]]; }
set_manifest() { printf '%s\n' "$1" > "$REMOTE/checksums.sha256"; }

# Keep local registration, signed HTTP payload and offline cache on the public
# installer path. Only uname/ldd and GitHub transport are fixture adapters.
test_portable_bash_release() (
    local tree="$work/portable-bash" mode cached saved before key
    local -x DSR_CONFIG_DIR="$tree/config" REMOTE="$tree/remote" CALLS="$tree/calls"
    local -x DSR_REPOS_FILE="$tree/config/repos.yaml" DSR_INSTALLER_DIR="$tree/generated"
    local -x INSTALL_DIR="$tree/bin" MOCK_LIBC=musl MOCK_ARCH=x86_64 MOCK_OS=Linux
    local -a VERSION_ARGS=(--version v1.7.1) key_args=()
    local work="$tree" installer="$tree/generated/ru/install.sh" status=0 case_id=0 case_dir='' failed=0 passed=0
    command -v minisign >/dev/null || { echo 'Portable Bash cases require minisign'; return 77; }
    mkdir -p "$DSR_CONFIG_DIR/repos.d" "$REMOTE" "$tree/host" "$INSTALL_DIR" || return 1
    if [[ "$(minisign -h 2>&1)" == *SLH-DSA* ]]; then key_args=(-E); fi
    minisign -G ${key_args[@]+"${key_args[@]}"} -W -p "$tree/test.pub" -s "$tree/test.key" >/dev/null || return 1
    key=$(tail -1 "$tree/test.pub") || return 1
    cat > "$DSR_CONFIG_DIR/repos.d/ru.yaml" <<'YAML'
tool_name: ru
repo: Dicklesworthstone/repo_updater
binary_name: ru
language: bash
archive_format: binary
artifact_naming: ${binary}
targets: [linux/amd64]
YAML
    printf 'minisign_pubkey: %s\n' "$key" >> "$DSR_CONFIG_DIR/repos.d/ru.yaml"
    local uname_real
    uname_real=$(command -v uname) || return 1
    export uname_real
    cat > "$tree/host/uname" <<'SH'
#!/bin/sh
case "$1" in -s) echo "$MOCK_OS" ;; -m) echo "$MOCK_ARCH" ;; *) exec "$uname_real" "$@" ;; esac
SH
    cat > "$tree/host/ldd" <<'SH'
#!/bin/sh
printf 'ldd %s\n' "$MOCK_LIBC" >> "$CALLS"
case "$MOCK_LIBC" in musl) echo 'musl libc' >&2 ;; *) echo unavailable >&2 ;; esac
exit 1
SH
    printf '#!/bin/sh\nexit 1\n' > "$tree/host/getconf"
    printf '#!/bin/sh\nprintf "git %%s\\n" "$*" >> "$CALLS"\nexit 1\n' > "$tree/host/git"
    chmod 755 "$tree/host/"* || return 1
    export PATH="$tree/host:$PATH"
    if [[ -n "${DSR_TEST_RU_RELEASE:-}" ]]; then
        cp "$DSR_TEST_RU_RELEASE" "$REMOTE/ru" && cp "$DSR_TEST_RU_RELEASE.sha256" "$REMOTE/ru.sha256" || return 1
        check 'real v1.7.1 script matches its published checksum' test "$(sha256sum < "$REMOTE/ru" | awk '{print $1}')" = \
            "$(cat "$REMOTE/ru.sha256")"
    else
        printf '#!/usr/bin/env bash\nprintf "ru 1.7.1\\n"\n' > "$REMOTE/ru"
        sha256sum < "$REMOTE/ru" | awk '{print $1}' > "$REMOTE/ru.sha256"
    fi
    minisign -S -s "$tree/test.key" -m "$REMOTE/ru" -x "$REMOTE/ru.minisig" || return 1
    bash "$ROOT/dsr" --json installer generate ru --output-dir "$tree/generated" > "$tree/generate.json" || return 1
    check 'public generator emits the portable Bash installer' jq -e '.status == "success"' "$tree/generate.json"
    : > "$CALLS"
    run_install --cache-dir "$tree/cache" --allow-source-build --yes
    check 'musl installs the signed release bytes with source consent enabled' cmp -s "$REMOTE/ru" "$INSTALL_DIR/ru"
    check 'release acquisition succeeded without source fallback' jq -e '.status == "success" and .method != "source"' "$case_dir/out"
    check 'release-first installation skipped the source checkout' test "$(grep -c '^git ' "$CALLS" || true)" -eq 0
    cached="$tree/cache/ru/Dicklesworthstone/repo_updater/v1.7.1/linux-amd64-portable-bash/none/ru/payload"
    check 'portable cache holds the authenticated bytes' cmp -s "$cached" "$REMOTE/ru"
    saved=$(sha256sum "$INSTALL_DIR/ru") || return 1
    before=$(wc -l < "$CALLS")
    MOCK_LIBC=unknown run_install --offline --require-signatures --cache-dir "$tree/cache" --yes
    check 'unknown libc replays the signed cached release' test "$status" -eq 0
    check 'portable replay performs no transport or libc probe' test "$before" -eq "$(wc -l < "$CALLS")"
    run_install --libc musl --cache-dir "$tree/cache" --yes
    check 'explicit musl selection still requires a compatible declared target' test "$status" -eq 4
    run_install --libc gnu --cache-dir "$tree/cache" --yes
    check 'the portable command cannot acquire the implicit GNU target' test "$status" -eq 4
    MOCK_ARCH=aarch64 run_install --cache-dir "$tree/cache" --yes
    check 'the portable route honors the configured target list' test "$status" -eq 4
    MOCK_OS=Darwin run_install --cache-dir "$tree/cache" --yes
    check 'the raw release cannot bypass an excluded operating system' test "$status" -eq 4
    MOCK_OS=MINGW64_NT run_install --cache-dir "$tree/cache" --yes
    check 'excluded Windows cannot inherit an implicit compiler target' test "$status" -eq 4
    printf 'Junk cached bytes\n' >> "$cached"
    run_install --offline --cache-dir "$tree/cache" --yes
    check 'offline replay rejects changed payload bytes' test "$status" -ne 0
    check 'offline failure preserves the prior executable' test "$saved" = "$(sha256sum "$INSTALL_DIR/ru")"

    for mode in syntax other-interpreter executable null-byte checksum signature; do
        case "$mode" in
            syntax) printf '#!/bin/bash\nif true; then\n' > "$REMOTE/ru" ;;
            other-interpreter) printf '#!/bin/sh\nexit 0\n' > "$REMOTE/ru" ;;
            executable) cp "$uname_real" "$REMOTE/ru" || return 1 ;;
            null-byte) printf '#!/bin/bash\n# comment\000\n' > "$REMOTE/ru" ;;
            checksum|signature) printf '#!/bin/bash\nexit 0\n' > "$REMOTE/ru" ;;
        esac
        sha256sum < "$REMOTE/ru" | awk '{print $1}' > "$REMOTE/ru.sha256"
        minisign -S -s "$tree/test.key" -m "$REMOTE/ru" -x "$REMOTE/ru.minisig" || return 1
        if [[ "$mode" == checksum ]]; then printf '\n' >> "$REMOTE/ru"; fi
        if [[ "$mode" == signature ]]; then printf 'invalid\n' > "$REMOTE/ru.minisig"; fi
        run_install --allow-source-build --yes
        case "$mode" in
            checksum|signature) check "$mode refuses installation" test "$status" -eq 1 ;;
            *) check "$mode refuses installation" test "$status" -eq 7 ;;
        esac
        check "$mode preserves the installed release" test "$saved" = "$(sha256sum "$INSTALL_DIR/ru")"
    done
    cp "$DSR_CONFIG_DIR/repos.d/ru.yaml" "$tree/raw-config.yaml" || return 1
    for mode in triple family; do
        cp "$tree/raw-config.yaml" "$DSR_CONFIG_DIR/repos.d/ru.yaml" || return 1
        case "$mode" in
            triple) printf 'target_triples: {linux/amd64: x86_64-unknown-linux-gnu}\n' ;;
            family) printf 'workspace_binaries_by_target: {linux/amd64: [ru, helper]}\n' ;;
        esac >> "$DSR_CONFIG_DIR/repos.d/ru.yaml"
        bash "$ROOT/dsr" --json installer generate ru --output-dir "$tree/generated-$mode" \
            > "$tree/generate-$mode.json" || return 1
        installer="$tree/generated-$mode/ru/install.sh"
        run_install --cache-dir "$tree/cache" --yes
        check "$mode keeps native routing and cannot borrow the portable cache" test "$status" -eq 4
    done
    printf 'Portable Bash release: %s passed, %s failed\n' "$passed" "$failed"
    ((failed == 0))
)
if [[ "${1:-}" == --portable-bash-only ]]; then test_portable_bash_release; exit $?; fi
if (($# == 0)) && command -v minisign >/dev/null; then test_portable_bash_release || exit 1; fi

# Public generator and generated CLI, with real payloads/checksums and an
# external gh response fixture. Transport size limits must hold identically
# for the preferred CLI and the fallback after anonymous curl unavailability.
test_installer_github_size() {
    local dependency
    for dependency in python3 jq yq ps; do
        command -v "$dependency" >/dev/null 2>&1 || {
            printf 'SKIP: GitHub asset-size regression requires %s\n' "$dependency"
            return 3
        }
    done
    local size_root="$work/github-size" installer="$installer" mode size entry label code
    local old_remote="$REMOTE" count before elapsed case_dir='' status=0
    local -x CURL_FAIL=1 GH_FAIL=0 GH_SIZE_MODE='' DSR_INSTALLER_GH_TIMEOUT=10
    local -x REMOTE="$size_root/remote" CALLS="$size_root/calls" TMPDIR="$size_root/tmp"
    local -a options=()
    mkdir -p "$REMOTE" "$TMPDIR" || return 1
    cp "$old_remote/$asset" "$REMOTE/$asset" || return 1
    code=0
    bash "$ROOT/dsr" --json installer generate demo --output-dir "$size_root/generated" \
        > "$size_root/generation.json" 2> "$size_root/generation.log" || code=$?
    check 'bounded download regression uses the public installer generator' test "$code" -eq 0
    installer="$size_root/generated/demo/install.sh"
    [[ -f "$installer" ]] || return 1
    check 'public generator reports its result truthfully' jq -es \
        'length == 1 and .[0].status == "success" and .[0].exit_code == 0' "$size_root/generation.json"
    check 'publicly generated bounded installer parses' bash -n "$installer"

    for mode in preferred fallback; do
        options=()
        [[ "$mode" != preferred ]] || options=(--prefer-gh)
        for size in 8388607 8388608 8388609; do
            python3 - "$REMOTE/$asset.sha256" "$hash" "$asset" "$size" <<'BOUNDED_MANIFEST'
from pathlib import Path
import sys
path, digest, asset, size = sys.argv[1:]
record = (digest + '  ' + asset + '\n').encode()
Path(path).write_bytes(record + b'#' + b'x' * (int(size) - len(record) - 2) + b'\n')
BOUNDED_MANIFEST
            if ((size > 8388608)); then
                mkdir -p "$work/case-$((case_id + 1))/bin" || return 1
                printf 'previous installation\n' > "$work/case-$((case_id + 1))/bin/demo"
            fi
            : > "$CALLS"
            run_install ${options[@]+"${options[@]}"} --allow-source-build --yes
            if ((size <= 8388608)); then
                check "$mode gh admits an exact valid $size-byte checksum manifest" success
                check "$mode gh installs the checksum-verified payload unchanged" \
                    cmp -s "$case_dir/bin/demo" "$work/payload/demo"
            else
                check "$mode gh rejects an oversized checksum as terminal integrity failure" test "$status" -eq 7
                check "$mode gh refuses before replacing the previous installation" \
                    grep -qx 'previous installation' "$case_dir/bin/demo"
                check "$mode gh reports one failure without a source-build receipt" jq -es \
                    'length == 1 and .[0].status == "error" and (.[0] | has("source") | not)' "$case_dir/out"
                check "$mode gh does not publish oversized evidence into cache" \
                    test ! -e "$case_dir/cache/demo/example/demo/v1.2.3/$os-$arch/tar.gz/$asset/payload"
                if [[ "$mode" == preferred ]]; then
                    check 'preferred gh overlimit never retries anonymous acquisition' \
                        test "$(grep -c '^curl ' "$CALLS" || true)" -eq 0
                fi
            fi
        done
    done

    # Exercise small bounds without multi-gigabyte primary fixtures. This is
    # the actual generated fetcher, including its real CLI watchdog/reader.
    printf '012345678901234567890123456789012' > "$REMOTE/bounded.bin"
    for size in 31 32 33; do
        head -c "$size" /dev/zero > "$REMOTE/bounded.bin" || return 1
        code=0
        bash -c 'source "$1" --help >/dev/null; _VERSION=v1.2.3; _PREFER_GH=true;
            _fetch_release_asset bounded.bin "$2" 32 true' \
            bash "$installer" "$size_root/bytes-$size" > "$size_root/bytes-$size.out" \
            2> "$size_root/bytes-$size.err" || code=$?
        if ((size <= 32)); then
            check "gh primary accepts $size bytes at a 32-byte limit" test "$code" -eq 0
            check "gh primary retains all $size admitted bytes" cmp -s "$REMOTE/bounded.bin" "$size_root/bytes-$size"
        else
            check 'gh primary rejects one byte beyond its limit' test "$code" -eq 7
            check 'gh primary retains at most the one-byte overflow probe' \
                test "$(wc -c < "$size_root/bytes-$size" | tr -d '[:space:]')" -eq 33
        fi
    done

    GH_SIZE_MODE=overflow-hang
    : > "$CALLS"
    before=$SECONDS code=0
    timeout 15 bash -c 'source "$1" --help >/dev/null; _VERSION=v1.2.3; _PREFER_GH=true;
        _fetch_release_asset bounded.bin "$2" 32 true' \
        bash "$installer" "$size_root/overflow" > "$size_root/overflow.out" \
        2> "$size_root/overflow.err" || code=$?
    elapsed=$((SECONDS - before))
    check 'overflowing TERM-resistant CLI is rejected without waiting for its deadline' \
        test "$code" -eq 7 -a "$elapsed" -lt 8
    check 'overflowing CLI cannot write beyond the one-byte probe' \
        test "$(wc -c < "$size_root/overflow" | tr -d '[:space:]')" -eq 33
    if [[ -s "$CALLS.writer" ]]; then
        read -r entry label < "$CALLS.writer"
        for count in "$entry" "$label"; do
            # An adopted zombie is no longer executing or retaining the pipe.
            check "oversized CLI process $count is stopped" bash -c \
                'state=$(ps -o stat= -p "$1" 2>/dev/null) || exit 0; [[ -z "$state" || "$state" == *Z* ]]' \
                bash "$count"
        done
    else
        check 'oversized CLI actually started the resistant process fixture' false
    fi
    check 'bounded request removes its private supervision state' \
        test -z "$(find "$TMPDIR" -mindepth 1 -maxdepth 1 -name 'dsr-gh.*' -print)"

    GH_SIZE_MODE=cancel code=0
    bash -c 'source "$1" --help >/dev/null; _VERSION=v1.2.3; _PREFER_GH=true;
        _fetch_release_asset bounded.bin "$2" 32 true' \
        bash "$installer" "$size_root/cancel" > "$size_root/cancel.out" \
        2> "$size_root/cancel.err" || code=$?
    check 'bounded CLI cancellation retains public exit 5' test "$code" -eq 5

    GH_SIZE_MODE=''
    for label in bv cass ntm; do
        code=0
        bash -c 'source "$1" --help >/dev/null; _VERSION=v1.2.3; _PREFER_GH=true;
            _fetch_release_asset bounded.bin "$2" 32 true' \
            bash "$ROOT/installers/$label/install.sh" "$size_root/shipped-$label" \
            > "$size_root/shipped-$label.out" 2> "$size_root/shipped-$label.err" || code=$?
        check "$label shipped installer enforces the same gh byte limit" test "$code" -eq 7
    done
}

if [[ "${1:-}" == --github-size-only ]]; then
    test_installer_github_size || exit 1
    printf 'Installer GitHub asset limits: %s passed, %s failed\n' "$passed" "$failed"
    [[ $failed -eq 0 ]]
    exit $?
fi

# Two installers may use the same tool/version/platform labels while selecting
# different repositories or literal release names. Exercise the complete public
# generated scripts with distinct real archives and one shared download cache.
test_installer_cache_identity() {
    local identity_root="$work/cache-identity" identity_config="$DSR_CONFIG_DIR/repos.d/cache-demo.yaml"
    local shared_cache="$work/cache-identity/cache" label configured_repo pattern generated
    local first_installer second_installer renamed_installer identity_case identity_status
    local -a selector=(--version v1.2.3)
    local identity_asset="cache-demo-1.2.3-$os-$arch.tar.gz" renamed_asset="cache-demo-1.2.3-$os-$arch.tar.gz.sha256"
    local REMOTE CALLS CURL_FAIL=0 GH_FAIL=1
    export REMOTE CALLS CURL_FAIL GH_FAIL
    mkdir -p "$identity_root" || return 1
    for label in first second renamed; do
        mkdir -p "$identity_root/$label/payload" || return 1
        printf '#!/bin/sh\nprintf "%%s\\n" "%s repository bytes"\n' "$label" > "$identity_root/$label/payload/demo"
        chmod 755 "$identity_root/$label/payload/demo" || return 1
        configured_repo=example/cache-first
        pattern='${name}-${version}-${os}-${arch}'
        [[ "$label" == first ]] || configured_repo=example/cache-second
        if [[ "$label" == renamed ]]; then
            # A valid literal payload name can look like another payload's
            # checksum sidecar. Their cached namespaces must remain disjoint.
            pattern='${name}-${version}-${os}-${arch}.${ext}.sha256'
            generated="$renamed_asset"
        else
            generated="$identity_asset"
        fi
        tar -czf "$identity_root/$label/$generated" -C "$identity_root/$label/payload" demo || return 1
        printf '%s  %s\n' "$(sha256sum < "$identity_root/$label/$generated" | awk '{print $1}')" "$generated" \
            > "$identity_root/$label/$generated.sha256"
        cat > "$identity_config" <<CONFIG
tool_name: cache-demo
repo: $configured_repo
binary_name: demo
language: rust
artifact_naming: $pattern
CONFIG
        generated=$(_IG_OUTPUT_DIR="$identity_root/generated-$label" install_gen_create cache-demo \
            --config-dir "$DSR_CONFIG_DIR" 2> "$identity_root/$label/generation.log") || return 1
        case "$label" in
            first) first_installer="$generated" ;;
            second) second_installer="$generated" ;;
            renamed) renamed_installer="$generated" ;;
        esac
    done
    cache_identity_install() {
        local label="$1" selected="$2" origin="$3"; shift 3
        identity_case="$identity_root/$label"
        mkdir -p "$identity_case" || return 1
        REMOTE="$identity_root/$origin" CALLS="$identity_case/calls"
        : > "$CALLS"
        identity_status=0
        bash "$selected" "${selector[@]}" --dir "$identity_case/bin" --cache-dir "$shared_cache" \
            --non-interactive --json --no-skills "$@" > "$identity_case/out" 2> "$identity_case/err" || identity_status=$?
    }
    cache_identity_success() {
        [[ "$identity_status" == 0 ]] &&
            jq -es 'length == 1 and .[0].status == "success"' "$identity_case/out" >/dev/null &&
            cmp -s "$identity_root/$1/payload/demo" "$identity_case/bin/demo"
    }
    cache_identity_refused() {
        [[ "$identity_status" != 0 && ! -e "$identity_case/bin/demo" ]] &&
            jq -es 'length == 1 and .[0].status == "error"' "$identity_case/out" >/dev/null
    }

    cache_identity_install first-online "$first_installer" first
    check 'first repository installs and populates the shared cache' cache_identity_success first
    check 'first repository payload is acquired from its own release URL' \
        grep -qF "https://github.com/example/cache-first/releases/download/v1.2.3/$identity_asset" "$CALLS"
    cache_identity_install second-offline-missing "$second_installer" second --offline
    check 'another repository cannot install the first repository cache offline' cache_identity_refused
    check 'foreign offline cache refusal makes no network request' test ! -s "$CALLS"
    cache_identity_install second-online "$second_installer" second
    check 'same tool and version from another repository installs that repository bytes' cache_identity_success second
    check 'foreign cache cannot suppress acquisition from the selected repository' \
        grep -qF "https://github.com/example/cache-second/releases/download/v1.2.3/$identity_asset" "$CALLS"
    for label in first second; do
        if [[ "$label" == first ]]; then generated="$first_installer"; else generated="$second_installer"; fi
        cache_identity_install "$label-offline" "$generated" "$label" --offline
        check "$label repository retains its own verified offline cache" cache_identity_success "$label"
        check "$label repository offline reuse makes no network request" test ! -s "$CALLS"
    done
    cache_identity_install renamed-offline-missing "$renamed_installer" renamed --offline
    check 'a different exact asset cannot reuse the previous asset cache offline' cache_identity_refused
    check 'unavailable exact asset makes no offline network request' test ! -s "$CALLS"
    cache_identity_install renamed-online "$renamed_installer" renamed
    check 'new exact asset name on the same repository is acquired and installed' cache_identity_success renamed
    check 'prior asset cache cannot suppress acquisition of the selected literal asset' \
        grep -qF "https://github.com/example/cache-second/releases/download/v1.2.3/$renamed_asset" "$CALLS"
    cache_identity_install renamed-offline "$renamed_installer" renamed --offline
    check 'renamed exact asset retains verified offline reuse' cache_identity_success renamed
    check 'renamed exact asset offline reuse makes no network request' test ! -s "$CALLS"
    cache_identity_install second-offline-after-rename "$second_installer" second --offline
    check 'sidecar-shaped payload name cannot overwrite the prior asset evidence' cache_identity_success second
    check 'previous literal asset reuse remains offline' test ! -s "$CALLS"

    selector=(--release-tag 1.2.3)
    cache_identity_install numeric-absent "$first_installer" second --offline
    check 'numeric tag misses the prefixed cache on the same repository' cache_identity_refused
    check 'numeric cache miss remains offline' test ! -s "$CALLS"
    # Serve distinct, checksummed bytes under otherwise identical asset names.
    cache_identity_install numeric-online "$first_installer" second
    check 'explicit numeric tag installs its distinct executable' cache_identity_success second
    check 'numeric tag selects its literal download URL' grep -qF \
        "https://github.com/example/cache-first/releases/download/1.2.3/$identity_asset" "$CALLS"
    cache_identity_install numeric-offline "$first_installer" second --offline
    check 'numeric tag reinstalls from its own cache' cache_identity_success second
    check 'cached numeric tag is reported literally' jq -e '.version == "1.2.3"' "$identity_case/out"
    check 'numeric reinstall performs no network request' test ! -s "$CALLS"
    selector=(--version 1.2.3)
    cache_identity_install shorthand-offline "$first_installer" first --offline
    check 'numeric version shorthand still selects prefixed bytes' cache_identity_success first
    check 'shorthand reports the prefixed tag' jq -e '.version == "v1.2.3"' "$identity_case/out"
    cache_identity_install conflicting-selectors "$first_installer" first --release-tag 1.2.3
    check 'conflicting release selectors stop before acquisition' test "$identity_status" -eq 4
    check 'conflicting selectors cannot request another release' test ! -s "$CALLS"
}

if [[ "${1:-}" == --cache-identity-only ]]; then
    test_installer_cache_identity || exit 1
    printf 'Installer cache identity: %s passed, %s failed\n' "$passed" "$failed"
    [[ $failed -eq 0 ]]
    exit $?
fi

# The generated entry point must use one account for discovery, payloads,
# checksums, signatures and freshness. Only the CLI/HTTP boundary is fake;
# archives, hashes, cache decisions and installed bytes are real.
test_installer_credential_routing() {
    local payload="$work/payload/demo" work="$work/credential-routing"
    local case_id=0 status=0 case_dir='' selected expected before label
    local CALLS="$work/calls" CREDENTIAL_CALLS="$work/credentials"
    local DSR_GH_TOKEN='' GITHUB_TOKEN='' GH_TOKEN='' GH_HOST=enterprise.example
    local GH_REPO=enterprise.example/other/project GH_STORED_TOKEN=stored-fixture-token
    local GH_VERIFY_CONTEXT=1 GH_EXPECTED_TOKEN='' GH_EXPECTED_REPO=example/demo GH_AUTH_FAIL=0
    local CURL_FAIL=1 GH_FAIL=0 GH_VIEW_TAG=v1.2.3 LATEST_MODE=none
    local VERSION_ARGS=(--version v1.2.3)
    export CALLS CREDENTIAL_CALLS DSR_GH_TOKEN GITHUB_TOKEN GH_TOKEN GH_HOST GH_REPO
    export GH_STORED_TOKEN GH_VERIFY_CONTEXT GH_EXPECTED_TOKEN GH_EXPECTED_REPO GH_AUTH_FAIL
    export CURL_FAIL GH_FAIL GH_VIEW_TAG LATEST_MODE
    mkdir -p "$work" || return 1
    printf '%s  %s\n' "$hash" "$asset" > "$REMOTE/$asset.sha256"
    for selected in dsr github gh stored; do
        DSR_GH_TOKEN='' GITHUB_TOKEN='' GH_TOKEN=''
        case "$selected" in
            dsr) DSR_GH_TOKEN=dsr-fixture-token GITHUB_TOKEN=ci-fixture-token GH_TOKEN=cli-fixture-token; expected=$DSR_GH_TOKEN ;;
            github) GITHUB_TOKEN=ci-fixture-token GH_TOKEN=cli-fixture-token; expected=$GITHUB_TOKEN ;;
            gh) GH_TOKEN=cli-fixture-token; expected=$GH_TOKEN ;;
            stored) expected=$GH_STORED_TOKEN ;;
        esac
        GH_EXPECTED_TOKEN="$expected"
        : > "$CALLS"; : > "$CREDENTIAL_CALLS"
        run_install --prefer-gh
        check "$selected credential installs a checksum-verified release on github.com" success
        check "$selected credential preserves the exact release executable" cmp -s "$payload" "$case_dir/bin/demo"
        check "$selected credential routes both archive and sidecar to the explicit public repository" \
            test "$(awk -F '\t' -v token="$expected" -v asset="$asset" '
                $1=="release download" && $2=="github.com" && $3=="github.com/example/demo" && $4==token &&
                ($5==asset || $5==asset ".sha256") {count++} END {print count+0}' "$CREDENTIAL_CALLS")" -eq 2
        if [[ "$selected" == stored ]]; then
            check 'stored credentials are read only from github.com' \
                test "$(awk -F '\t' '$1=="auth" && $2=="github.com" && $3=="github.com" {count++} END {print count+0}' "$CREDENTIAL_CALLS")" -eq 2
        else
            check "$selected explicit credential never probes another stored account" \
                test "$(grep -c '^auth' "$CREDENTIAL_CALLS" || true)" -eq 0
        fi
    done
    DSR_GH_TOKEN=dsr-fixture-token GITHUB_TOKEN=ci-fixture-token GH_TOKEN=cli-fixture-token
    GH_EXPECTED_TOKEN=$DSR_GH_TOKEN
    : > "$CALLS"; : > "$CREDENTIAL_CALLS"
    run_install
    check 'default curl failure falls back to the selected authenticated account' success
    check 'default mode still attempts anonymous curl first' \
        test "$(head -n 1 "$CALLS")" = "curl https://github.com/example/demo/releases/download/v1.2.3/$asset"

    VERSION_ARGS=()
    : > "$CALLS"; : > "$CREDENTIAL_CALLS"
    run_install --prefer-gh --allow-source-build --source-if-stale 1
    check 'latest discovery and freshness share the selected release account' success
    check 'private freshness reaches a validated release decision without compiling' \
        jq -es 'length == 1 and (.[0] | .freshness.status == "fresh" and .freshness.commits_behind == 1 and (has("source") | not))' "$case_dir/out"
    check 'latest release lookup is explicitly scoped to public GitHub' \
        grep -q $'^release view\tgithub.com\tgithub.com/example/demo\tdsr-fixture-token\t' "$CREDENTIAL_CALLS"
    check 'all three freshness requests use the selected account and public host' \
        test "$(awk -F '\t' '$1 ~ /^api / && $2=="github.com" && $4=="dsr-fixture-token" {count++} END {print count+0}' "$CREDENTIAL_CALLS")" -eq 3
    : > "$CREDENTIAL_CALLS"
    status=0
    bash -c 'source "$1"; install_source_freshness example/demo v1.2.3 1 "$2" --prefer-gh' \
        bash "$ROOT/src/install_source.sh" "$work/standalone-freshness" \
        > "$work/standalone.json" 2> "$work/standalone.err" || status=$?
    check 'standalone source module resolves freshness with the same credentials' \
        test "$status" -eq 0
    check 'standalone source module produces verified freshness metadata' \
        jq -es 'length == 1 and .[0].status == "fresh" and .[0].commits_behind == 1' "$work/standalone.json"

    VERSION_ARGS=(--version v1.2.3)
    DSR_GH_TOKEN=invalid-fixture-token GH_EXPECTED_TOKEN=cli-fixture-token GH_HOST=github.com
    : > "$CREDENTIAL_CALLS"
    run_install --prefer-gh
    check 'invalid explicit DSR token cannot silently install through another account' blocked
    check 'invalid explicit token never looks up a stored account' test "$(grep -c '^auth' "$CREDENTIAL_CALLS" || true)" -eq 0
    DSR_GH_TOKEN='' GITHUB_TOKEN=invalid-ci-fixture-token
    run_install --prefer-gh
    check 'invalid explicit CI token cannot silently use GH_TOKEN' blocked
    DSR_GH_TOKEN=dsr-fixture-token GITHUB_TOKEN=ci-fixture-token GH_EXPECTED_TOKEN=$DSR_GH_TOKEN GH_HOST=enterprise.example
    CURL_FAIL=0 GH_FAIL=1
    : > "$CALLS"
    run_install --prefer-gh
    check 'preferred authenticated transport failure retains anonymous public curl fallback' success
    GH_FAIL=0
    : > "$CREDENTIAL_CALLS"
    run_install
    check 'public default install succeeds without credential lookup' success
    check 'successful anonymous downloads never inspect or use credentials' test ! -s "$CREDENTIAL_CALLS"

    CURL_FAIL=1
    printf '%064d  %s\n' 0 "$asset" > "$REMOTE/$asset.sha256"
    : > "$CALLS"; : > "$CREDENTIAL_CALLS"
    run_install --prefer-gh
    check 'authenticated response with a wrong digest never installs or enters cache' blocked
    check 'failed checksum cannot trigger another transport or account' test "$(wc -l < "$CREDENTIAL_CALLS")" -eq 2
    printf '%s  %s\n' "$hash" "$asset" > "$REMOTE/$asset.sha256"
    mkdir -p "$work/verifier" || return 1
    cat > "$work/verifier/minisign" <<'SIGNER'
#!/usr/bin/env bash
printf 'minisign\n' >> "$CALLS"
exit 1
SIGNER
    chmod +x "$work/verifier/minisign" || return 1
    local PATH="$work/verifier:$PATH"
    export PATH
    printf 'invalid signature\n' > "$REMOTE/$asset.minisig"
    case_id=$((case_id + 1)); case_dir="$work/case-$case_id"
    mkdir -p "$case_dir" || return 1
    status=0
    : > "$CALLS"; : > "$CREDENTIAL_CALLS"
    bash -c 'source "$1" --help >/dev/null
        MINISIGN_PUBKEY=RWTRzlfQB0VAo0r4gvzjiptFkA9w/VNamRJSxtMaclvkt88+QlEMjQmw
        main --version v1.2.3 --dir "$2/bin" --cache-dir "$2/cache" --prefer-gh --require-signatures --non-interactive --json --no-skills' \
        bash "$installer" "$case_dir" > "$case_dir/out" 2> "$case_dir/err" || status=$?
    check 'authenticated signature sidecar uses the same account and repository' \
        grep -qF $'release download\tgithub.com\tgithub.com/example/demo\tdsr-fixture-token\t'"$asset.minisig" "$CREDENTIAL_CALLS"
    check 'authenticated signature reaches verification after valid checksum' grep -q '^minisign$' "$CALLS"
    check 'invalid authenticated signature blocks installation and cache publication' blocked
    check 'failed signature never retries another transport or account' test "$(wc -l < "$CREDENTIAL_CALLS")" -eq 3
    mv "$REMOTE/$asset.minisig" "$work/invalid-signature" || return 1

    before="$DSR_GH_TOKEN|$GITHUB_TOKEN|$GH_TOKEN|$GH_HOST|$GH_REPO"
    status=0
    bash -c 'source "$1" --help >/dev/null; set -x
        _installer_run_gh release view --repo github.com/example/demo --json tagName --jq .tagName || exit $?
        traced=$-; set +x
        [[ "$traced" == *x* ]] || exit 1
        printf "%s\n" "$DSR_GH_TOKEN|$GITHUB_TOKEN|$GH_TOKEN|$GH_HOST|$GH_REPO"' \
        bash "$installer" > "$work/parent.out" 2> "$work/parent.trace" || status=$?
    check 'authenticated helper preserves caller environment and tracing state' \
        test "$status:$(tail -n 1 "$work/parent.out")" = "0:$before"
    check 'tracing does not expose the selected token' \
        bash -c '! grep -Eq "(dsr|ci|cli|stored)-fixture-token" "$1"' bash "$work/parent.trace"

    # Check every published script's actual transport, retaining its configured
    # repository identity rather than replacing it with the fixture owner.
    for label in bv cass ntm; do
        GH_EXPECTED_REPO=$(sed -n "s/^REPO='\([^']*\)'/\1/p" "$ROOT/installers/$label/install.sh")
        status=0
        bash -c 'source "$1" --help >/dev/null; _VERSION=v1.2.3; _PREFER_GH=true; _fetch_release_asset "$2" "$3"' \
            bash "$ROOT/installers/$label/install.sh" "$asset" "$work/$label.tar.gz" \
            > "$work/$label.out" 2> "$work/$label.err" || status=$?
        check "$label published installer pins its repository and selected credentials" test "$status" -eq 0
        check "$label published installer retrieves exact release bytes" cmp -s "$REMOTE/$asset" "$work/$label.tar.gz"
    done
    GH_EXPECTED_REPO=example/demo
    DSR_GH_TOKEN='' GITHUB_TOKEN='' GH_TOKEN='' GH_STORED_TOKEN='' GH_AUTH_FAIL=1
    : > "$CREDENTIAL_CALLS"
    run_install --prefer-gh
    check 'missing public credentials fail without installing a private release' blocked
    check 'failed stored lookup never invokes authenticated release operations' \
        test "$(grep -c '^release ' "$CREDENTIAL_CALLS" || true)" -eq 0
    CURL_FAIL=0
    run_install --prefer-gh
    check 'missing stored credentials still allow anonymous public downloads' success
    mv "$REMOTE/$asset.sha256" "$work/verified-sidecar" || return 1
}

if [[ "${1:-}" == --credential-routing-only ]]; then
    test_installer_credential_routing || exit 1
    printf 'Installer credentials: %s passed, %s failed\n' "$passed" "$failed"
    [[ $failed -eq 0 ]]
    exit $?
fi

# Bounded routing coverage uses the executable protocol fixture above. The
# separate compiler fixture below proves the genuine static Go installation;
# these cases only establish which build strategy may declare that policy.
test_static_go_routing() {
    [[ "$os" == linux ]] || { printf 'note: Go routing cases require a Linux host\n'; return 0; }
    local routing_root="$work/go-routing" routing_config="$DSR_CONFIG_DIR/repos.d/go-routing.yaml"
    local routing_asset="go-routing-1.2.3-linux-$arch.tar.gz" routing_installer
    local label mutation routing_case routing_status
    local CALLS="$work/go-routing/calls" CURL_FAIL=0 GH_FAIL=0
    export CALLS CURL_FAIL GH_FAIL
    mkdir -p "$routing_root/detection" || return 1
    tar -czf "$REMOTE/$routing_asset" -C "$work/payload" demo || return 1
    printf '%s  %s\n' "$(sha256sum < "$REMOTE/$routing_asset" | awk '{print $1}')" "$routing_asset" \
        > "$REMOTE/$routing_asset.sha256"
    cat > "$routing_root/detection/ldd" <<'SH'
#!/usr/bin/env bash
printf 'musl libc\nVersion 1.2.5\n' >&2
exit 1
SH
    chmod +x "$routing_root/detection/ldd" || return 1
    local PATH="$routing_root/detection:$PATH"
    export PATH
    jq -n --arg platform "linux/$arch" '{
        tool_name:"go-routing", repo:"example/go-routing", binary_name:"demo", language:"go",
        targets:[$platform], build_cmd:"go build -o demo .", env:{CGO_ENABLED:"0"},
        act_job_map:{($platform):null}, artifact_naming:"${name}-${version}-${os}-${arch}"
    }' > "$routing_root/base.json" || return 1
    for label in native-null native-absent native-empty other-platform-act act act-native-hint; do
        case "$label" in
            native-null) mutation='.' ;;
            native-absent) mutation='del(.act_job_map)' ;;
            native-empty) mutation='.act_job_map[$platform]=""' ;;
            other-platform-act) mutation='.act_job_map["darwin/arm64"]="build-macos"' ;;
            act) mutation='.act_job_map[$platform]="build-linux"' ;;
            act-native-hint) mutation='.act_job_map[$platform]="build-linux" | .cross_compile={($platform):{method:"native"}}' ;;
        esac
        jq --arg platform "linux/$arch" "$mutation" "$routing_root/base.json" > "$routing_config" || return 1
        routing_installer=$(install_gen_create go-routing 2>> "$routing_root/generate.log") || return 1
        routing_case="$routing_root/$label"
        mkdir -p "$routing_case" || return 1
        : > "$CALLS"
        routing_status=0
        bash "$routing_installer" --version v1.2.3 --dir "$routing_case/bin" \
            --cache-dir "$routing_case/cache" --non-interactive --json --no-skills \
            > "$routing_case/out" 2> "$routing_case/err" || routing_status=$?
        case "$label" in
            act*)
                check "$label cannot declare libc independence from native CGO settings" test "$routing_status" -eq 4
                check "$label refuses before any release transport or installation" \
                    bash -c '[[ ! -s "$1" && ! -e "$2" ]]' _ "$CALLS" "$routing_case/bin/demo"
                ;;
            *)
                check "$label selects the configured portable routing path on musl" test "$routing_status" -eq 0
                check "$label installs only the checksum-verified protocol fixture" \
                    cmp -s "$work/payload/demo" "$routing_case/bin/demo"
                check "$label uses the portable cache namespace" cmp -s "$REMOTE/$routing_asset" \
                    "$routing_case/cache/go-routing/example/go-routing/v1.2.3/linux-$arch-cgo-disabled/tar.gz/$routing_asset/payload"
                ;;
        esac
    done
}

if [[ "${1:-}" == --static-go-routing-only ]]; then
    test_static_go_routing || exit 1
    printf 'Static Go routing: %s passed, %s failed\n' "$passed" "$failed"
    [[ $failed -eq 0 ]]
    exit $?
fi

# Compile a genuine no-CGO executable and install its real archive through
# the generated public entry point. Only host-libc discovery and release
# transport are substituted; hashes, signatures, cache and writes are real.
test_static_go_installers() {
    if [[ "$os" != linux ]]; then
        printf 'note: static Go installer cases require a Linux host\n'
        [[ "${1:-}" != required ]]; return
    fi
    local dependency
    for dependency in go readelf yq jq minisign; do
        if ! command -v "$dependency" >/dev/null; then
            printf 'note: static Go installer cases require %s\n' "$dependency"
            [[ "${1:-}" != required ]]; return
        fi
    done
    local static_root="$work/static-go" static_config="$DSR_CONFIG_DIR/repos.d/portable-go.yaml"
    local static_installer static_asset="portable-go-1.2.3-linux-$arch.tar.gz" static_hash
    local static_cache static_case=0 static_case_dir static_status=0 mutation label
    local static_key static_before
    local CALLS="$work/static-go/calls" CURL_FAIL=0 GH_FAIL=0 MOCK_GO_LIBC=musl
    export CALLS CURL_FAIL GH_FAIL MOCK_GO_LIBC
    mkdir -p "$static_root/payload" "$static_root/detection" || return 1
    cat > "$static_root/main.go" <<'GO'
package main
import "fmt"
func main() { fmt.Println("static-go-release-v1") }
GO
    CGO_ENABLED=0 GOOS=linux GOARCH="$arch" GOFLAGS='' GOENV=off GOWORK=off \
        GOTOOLCHAIN=local GOPROXY=off GOSUMDB=off \
        GOCACHE="${DSR_TEST_GO_CACHE:-/tmp/dsr-test-go-cache}" \
        go build -trimpath -o "$static_root/payload/demo" "$static_root/main.go" \
        > "$static_root/build.out" 2> "$static_root/build.err" || {
            cat "$static_root/build.err" >&2; return 1;
        }
    readelf -lW "$static_root/payload/demo" > "$static_root/program-headers" || return 1
    readelf -dW "$static_root/payload/demo" > "$static_root/dynamic-section" || return 1
    check 'real Go fixture has no ELF interpreter' bash -c '! grep -q INTERP "$1"' _ "$static_root/program-headers"
    check 'real Go fixture has no shared-library dependencies' bash -c '! grep -q NEEDED "$1"' _ "$static_root/dynamic-section"
    check 'real Go fixture executes' test "$("$static_root/payload/demo")" = static-go-release-v1
    static_hash=$(sha256sum < "$static_root/payload/demo"); static_hash="${static_hash%% *}"
    tar -czf "$REMOTE/$static_asset" -C "$static_root/payload" demo || return 1
    printf '%s  %s\n' "$(sha256sum < "$REMOTE/$static_asset" | awk '{print $1}')" "$static_asset" \
        > "$REMOTE/$static_asset.sha256"
    cp "$REMOTE/$static_asset.sha256" "$static_root/good.sha256" || return 1
    jq -n --arg platform "linux/$arch" '{
        tool_name:"portable-go", repo:"example/portable-go", binary_name:"demo", language:"go",
        targets:[$platform], build_cmd:"go build -trimpath -o demo .", env:{CGO_ENABLED:"0"},
        act_job_map:{($platform):null},
        artifact_naming:"${name}-${version}-${os}-${arch}", archive_format:"tar.gz"
    }' > "$static_root/config.json" || return 1
    cat > "$static_root/detection/ldd" <<'SH'
#!/usr/bin/env bash
printf 'libc ldd\n' >> "$CALLS"
case "$MOCK_GO_LIBC" in
    musl) printf 'musl libc\nVersion 1.2.5\n' >&2; exit 1 ;;
    gnu) printf 'ldd (GNU libc) 2.36\n' ;;
    *) printf 'unknown libc\n' >&2; exit 1 ;;
esac
SH
    cat > "$static_root/detection/getconf" <<'SH'
#!/usr/bin/env bash
printf 'libc getconf\n' >> "$CALLS"
exit 1
SH
    cat > "$static_root/detection/go" <<'SH'
#!/usr/bin/env bash
printf 'unexpected compiler invocation\n' >> "$CALLS"
exit 99
SH
    chmod +x "$static_root/detection/ldd" "$static_root/detection/getconf" "$static_root/detection/go" || return 1
    local PATH="$static_root/detection:$PATH"
    export PATH
    static_generate() {
        jq --arg platform "linux/$arch" --arg asset "$static_asset" --arg key "${static_key:-}" \
            "$1" "$static_root/config.json" > "$static_config" || return 1
        static_installer=$(install_gen_create portable-go 2>> "$static_root/generate.log")
    }
    static_install() {
        static_case=$((static_case + 1)); static_case_dir="$static_root/case-$static_case"
        mkdir -p "$static_case_dir" || return 1
        : > "$CALLS"
        static_status=0
        bash "$static_installer" --version v1.2.3 --dir "$static_case_dir/bin" \
            --cache-dir "$static_cache" --non-interactive --json --no-skills "$@" \
            > "$static_case_dir/out" 2> "$static_case_dir/err" || static_status=$?
    }
    static_success() {
        [[ "$static_status" == 0 && -x "$static_case_dir/bin/demo" ]] &&
            cmp -s "$static_root/payload/demo" "$static_case_dir/bin/demo" &&
            [[ $("$static_case_dir/bin/demo") == static-go-release-v1 ]] &&
            jq -es --arg sha "$static_hash" 'length == 1 and .[0].status == "success" and
                .[0].binaries[0].sha256 == $sha' "$static_case_dir/out" >/dev/null
    }
    static_blocked() {
        [[ "$static_status" == "$1" && ! -e "$static_case_dir/bin/demo" ]] &&
            jq -es 'length == 1 and .[0].status == "error"' "$static_case_dir/out" >/dev/null
    }
    static_generate '.' || return 1
    static_cache="$static_root/cache"
    static_install
    check 'CGO-disabled Go release installs on a musl host' static_success
    check 'static Go selection needs no libc probe or compiler' bash -c '! grep -q "^libc \|compiler" "$1"' _ "$CALLS"
    check 'static Go archive uses a cache separate from generic GNU artifacts' \
        cmp -s "$REMOTE/$static_asset" "$static_cache/portable-go/example/portable-go/v1.2.3/linux-$arch-cgo-disabled/tar.gz/$static_asset/payload"
    for MOCK_GO_LIBC in gnu unknown musl; do
        static_install --offline
        check "verified static Go cache installs with $MOCK_GO_LIBC libc" static_success
        check "offline static Go install with $MOCK_GO_LIBC libc starts no transport or compiler" test ! -s "$CALLS"
    done
    # A pre-policy platform cache may contain a different, libc-dependent
    # build. Its valid checksum is not evidence that it used CGO_ENABLED=0.
    static_cache="$static_root/legacy-cache"
    mkdir -p "$static_cache/portable-go/v1.2.3" || return 1
    tar -czf "$static_cache/portable-go/v1.2.3/linux-$arch.tar.gz" -C "$work/payload" demo || return 1
    static_before=$(sha256sum < "$static_cache/portable-go/v1.2.3/linux-$arch.tar.gz"); static_before="${static_before%% *}"
    printf '%s  %s\n' "$static_before" "$static_asset" > "$static_cache/portable-go/v1.2.3/linux-$arch.tar.gz.sha256"
    static_install
    check 'musl install acquires the configured Go release instead of adopting an old generic cache' static_success
    check 'legacy cache selection cannot suppress release acquisition' grep -q "$static_asset" "$CALLS"
    printf 'corruption\n' >> "$static_cache/portable-go/example/portable-go/v1.2.3/linux-$arch-cgo-disabled/tar.gz/$static_asset/payload"
    static_install --offline
    check 'corrupted portable Go cache still fails integrity verification' static_blocked 1
    check 'corrupted offline Go cache starts no fallback transport' test ! -s "$CALLS"
    static_cache="$static_root/bad-checksum-cache"
    printf '%064d  %s\n' 0 "$static_asset" > "$REMOTE/$static_asset.sha256"
    static_install
    check 'portable Go selection never bypasses checksum verification' static_blocked 1
    cp "$static_root/good.sha256" "$REMOTE/$static_asset.sha256" || return 1

    minisign -G -W -p "$static_root/key.pub" -s "$static_root/key.secret" >/dev/null 2>&1 || return 1
    minisign -S -s "$static_root/key.secret" -m "$REMOTE/$static_asset" \
        -x "$REMOTE/$static_asset.minisig" >/dev/null 2>&1 || return 1
    static_key=$(tail -n 1 "$static_root/key.pub")
    static_generate '.minisign_pubkey=$key' || return 1
    static_cache="$static_root/signed-cache"
    static_install --require-signatures
    check 'static Go release installs with a genuine minisign signature' static_success
    printf 'invalid signature\n' > "$REMOTE/$static_asset.minisig"
    static_cache="$static_root/bad-signature-cache"
    static_install --require-signatures
    check 'portable Go selection refuses a corrupt signature' static_blocked 1

    static_generate '.env.CGO_ENABLED="1" | .cross_compile={($platform):{env:{CGO_ENABLED:"0"}}}' || return 1
    static_cache="$static_root/platform-zero-cache"
    static_install
    check 'platform CGO=0 overrides the global CGO=1 for installer selection' static_success
    static_generate '.env.CGO_ENABLED=0' || return 1
    static_cache="$static_root/numeric-zero-cache"
    static_install
    check 'numeric zero retains the build environment CGO=0 meaning' static_success

    for label in enabled missing expression target-enabled target-null inline shared-flags act act-native-hint explicit-gnu strict; do
        case "$label" in
            enabled) mutation='.env.CGO_ENABLED="1"' ;;
            missing) mutation='del(.env.CGO_ENABLED)' ;;
            expression) mutation='.env.CGO_ENABLED="${DISABLE_CGO}"' ;;
            target-enabled) mutation='.cross_compile={($platform):{env:{CGO_ENABLED:"1"}}}' ;;
            target-null) mutation='.cross_compile={($platform):{env:{CGO_ENABLED:null}}}' ;;
            inline) mutation='.build_cmd="CGO_ENABLED=1 go build -o demo ."' ;;
            shared-flags) mutation='.env.GOFLAGS="-linkshared"' ;;
            act) mutation='.act_job_map={($platform):"build-release"}' ;;
            act-native-hint) mutation='.act_job_map={($platform):"build-release"} | .cross_compile={($platform):{method:"native"}}' ;;
            explicit-gnu) mutation='.target_triples={($platform):((if $platform=="linux/amd64" then "x86_64" else "aarch64" end)+"-unknown-linux-gnu")}' ;;
            strict) mutation='.release_contract={checksum_sidecar:"sha256",exact_primary_assets:{($platform):$asset}}' ;;
        esac
        static_generate "$mutation" || return 1
        static_cache="$static_root/refused-$label-cache"
        static_install
        check "$label does not infer a libc-independent Go release" static_blocked 4
        check "$label refusal precedes release acquisition" bash -c '! grep -q "^curl \|^gh " "$1"' _ "$CALLS"
    done
    static_generate '.' || return 1
    static_cache="$static_root/explicit-libc-cache"
    static_install --libc musl
    check 'explicit --libc remains exact for a generic CGO-disabled Go release' static_blocked 4
}

if [[ "${1:-}" == --static-go-only ]]; then
    test_static_go_installers required || exit 1
    printf 'Static Go installer: %s passed, %s failed\n' "$passed" "$failed"
    [[ $failed -eq 0 ]]
    exit $?
fi

# Exact contracts can give GNU/musl unrelated names and different formats.
# Exercise the emitted installer, real archive/raw bytes and checksum/cache
# paths. DSR_TEST_STRICT_RELEASE_DIR optionally supplies the genuine compiled
# outputs of test_native_source_sync.sh --strict-variants-only; otherwise these
# are executable protocol fixtures, not claimed compiler or ABI evidence.
test_strict_contract_installers() {
    local os arch
    os=$(uname -s | tr '[:upper:]' '[:lower:]') || return 1
    if [[ "$os" != linux ]] || ! command -v yq >/dev/null || ! command -v jq >/dev/null; then
        printf 'note: strict contract installer cases require Linux, yq and jq\n'
        [[ -z "${DSR_TEST_STRICT_RELEASE_DIR:-}" ]] || return 1
        return 0
    fi
    local strict_root="$work/strict-contract" strict_config="$DSR_CONFIG_DIR/repos.d/strict-demo.yaml"
    local cpu strict_installer libc expected cache_base before generation_status label mutation
    local strict_case=0 strict_status=0 strict_case_dir strict_cache="$work/strict-contract/cache"
    case "$(uname -m)" in
        x86_64|amd64) arch=amd64; cpu=x86_64 ;;
        aarch64|arm64) arch=arm64; cpu=aarch64 ;;
        *)
            printf 'note: strict contract installer fixture requires amd64 or arm64\n'
            [[ -z "${DSR_TEST_STRICT_RELEASE_DIR:-}" ]] || return 1
            return 0 ;;
    esac
    mkdir -p "$strict_root/gnu" "$strict_root/musl" || return 1
    if [[ -n "${DSR_TEST_STRICT_RELEASE_DIR:-}" ]]; then
        cp "$DSR_TEST_STRICT_RELEASE_DIR/syncfixture-standard.tar.gz" "$REMOTE/Full.tar.gz" || return 1
        cp "$DSR_TEST_STRICT_RELEASE_DIR/syncfixture-static" "$REMOTE/Lite" || return 1
        tar -xzf "$REMOTE/Full.tar.gz" -C "$strict_root/gnu" syncfixture || return 1
        cp "$REMOTE/Lite" "$strict_root/musl/syncfixture" || return 1
        printf 'strict installer payloads: retained genuine GNU/musl release at %s\n' "$DSR_TEST_STRICT_RELEASE_DIR"
    else
        for libc in gnu musl; do
            printf '#!/usr/bin/env bash\nprintf "strict %s\\n"\n' "$libc" > "$strict_root/$libc/syncfixture"
            chmod +x "$strict_root/$libc/syncfixture" || return 1
        done
        tar -czf "$REMOTE/Full.tar.gz" -C "$strict_root/gnu" syncfixture || return 1
        cp "$strict_root/musl/syncfixture" "$REMOTE/Lite" || return 1
        printf 'strict installer payloads: executable protocol fixtures\n'
    fi
    for expected in Full.tar.gz Lite; do
        printf '%s  %s\n' "$(sha256sum < "$REMOTE/$expected" | awk '{print $1}')" "$expected" > "$REMOTE/$expected.sha256"
    done
    jq -n --arg platform "linux/$arch" --arg cpu "$cpu" '{
        tool_name:"strict-demo",repo:"example/strict-demo",binary_name:"syncfixture",language:"rust",
        targets:[$platform],target_triples:{($platform):[($cpu+"-unknown-linux-gnu"),($cpu+"-unknown-linux-musl")]},
        artifact_naming:"not-published-${name}-${target_triple}.${ext}",archive_format:"tar.gz",linux_libc_fallback:"musl",
        release_contract:{checksum_sidecar:"sha256",exact_primary_assets:{
            ($platform+"@"+$cpu+"-unknown-linux-gnu"):"Full.tar.gz",
            ($platform+"@"+$cpu+"-unknown-linux-musl"):"Lite"}}}
    ' > "$strict_config" || return 1
    cp "$strict_config" "$strict_root/original.json" || return 1
    strict_installer=$(install_gen_create strict-demo 2>> "$work/generate.log") || return 1
    check 'exact contract installer parses' bash -n "$strict_installer"
    strict_install() {
        strict_case=$((strict_case + 1)); strict_case_dir="$strict_root/case-$strict_case"
        mkdir -p "$strict_case_dir" || return 1
        strict_status=0
        bash "$strict_installer" --version v1.2.3 --dir "$strict_case_dir/bin" \
            --cache-dir "$strict_cache" --non-interactive --json --no-skills "$@" \
            > "$strict_case_dir/out" 2> "$strict_case_dir/err" || strict_status=$?
    }
    : > "$CALLS"
    for libc in gnu musl; do
        strict_install --libc "$libc"
        check "strict $libc installs its exact archive/raw payload" test "$strict_status" -eq 0 -a -x "$strict_case_dir/bin/syncfixture"
        check "strict $libc preserves the actual executable bytes" cmp -s "$strict_root/$libc/syncfixture" "$strict_case_dir/bin/syncfixture"
        if [[ "$strict_status" -eq 0 ]]; then
            check "strict $libc executable runs with the source payload result" test \
                "$("$strict_case_dir/bin/syncfixture")" = "$("$strict_root/$libc/syncfixture")"
        fi
        check "strict $libc receipt names the canonical binary and actual hash" jq -es \
            --arg hash "$(sha256sum < "$strict_root/$libc/syncfixture" | awk '{print $1}')" '
            length==1 and .[0].status=="success" and .[0].binaries[0].name=="syncfixture" and
            .[0].binaries[0].sha256==$hash' "$strict_case_dir/out"
    done
    check 'strict downloads use only exact names and their sidecars' \
        test "$(sed -E 's#^curl .*/##; s/^gh //' "$CALLS" | LC_ALL=C sort -u)" = \
        $'Full.tar.gz\nFull.tar.gz.sha256\nLite\nLite.sha256'
    cache_base="$strict_cache/strict-demo/example/strict-demo/v1.2.3/linux-$arch-$cpu-unknown-linux"
    check 'GNU cache stores the real exact-name archive' cmp -s "$REMOTE/Full.tar.gz" "$cache_base-gnu/tar.gz/Full.tar.gz/payload"
    check 'musl cache stores raw bytes in its own target and format' cmp -s "$REMOTE/Lite" "$cache_base-musl/none/Lite/payload"
    before=$(wc -l < "$CALLS")
    for libc in gnu musl; do
        strict_install --libc "$libc" --offline
        check "strict $libc reinstalls from its own verified offline cache" test "$strict_status" -eq 0
        check "offline $libc retains its exact executable bytes" cmp -s "$strict_root/$libc/syncfixture" "$strict_case_dir/bin/syncfixture"
    done
    check 'strict offline cache makes no transport calls' test "$(wc -l < "$CALLS")" -eq "$before"
    local shared_cache="$strict_cache" gnu_only
    strict_cache="$strict_root/gnu-only-cache"
    gnu_only="$strict_cache/strict-demo/example/strict-demo/v1.2.3/linux-$arch-$cpu-unknown-linux-gnu/tar.gz/Full.tar.gz/payload"
    mkdir -p "${gnu_only%/*}" || return 1
    cp "$cache_base-gnu/tar.gz/Full.tar.gz/payload" "$gnu_only" || return 1
    cp "$cache_base-gnu/tar.gz/Full.tar.gz/payload.sha256" "$gnu_only.sha256" || return 1
    strict_install --libc musl --offline
    check 'an explicit musl request cannot borrow a verified GNU cache entry' test "$strict_status" -ne 0 -a ! -e "$strict_case_dir/bin/syncfixture"
    check 'missing offline variant makes no transport request' test "$(wc -l < "$CALLS")" -eq "$before"
    strict_cache="$shared_cache"

    # Automatic GNU-to-musl fallback is explicitly configured. Only the host
    # libc detector is fixed here; all acquisition/integrity/install code runs.
    strict_auto_install() {
        strict_case=$((strict_case + 1)); strict_case_dir="$strict_root/case-$strict_case"
        mkdir -p "$strict_case_dir" || return 1
        strict_status=0
        bash -c 'source "$1" --help >/dev/null 2>&1; _detect_linux_libc() { echo gnu; }
            main --version v1.2.3 --dir "$2/bin" --cache-dir "$2/cache" --non-interactive --json --no-skills' \
            bash "$strict_installer" "$strict_case_dir" > "$strict_case_dir/out" 2> "$strict_case_dir/err" || strict_status=$?
    }
    cp "$REMOTE/Full.tar.gz.sha256" "$strict_root/good.sha256" || return 1
    printf '%064d  Full.tar.gz\n' 0 > "$REMOTE/Full.tar.gz.sha256"
    : > "$CALLS"
    strict_auto_install
    check 'strict checksum failure blocks installation despite available fallback' test "$strict_status" -ne 0 -a ! -e "$strict_case_dir/bin/syncfixture"
    check 'strict integrity failure never requests the other variant' test "$(grep -c Lite "$CALLS" || true)" -eq 0
    check 'strict integrity failure publishes no reusable cache payload' test ! -e "$strict_case_dir/cache/strict-demo/example/strict-demo/v1.2.3/linux-$arch-$cpu-unknown-linux-gnu/tar.gz/Full.tar.gz/payload"
    cp "$strict_root/good.sha256" "$REMOTE/Full.tar.gz.sha256" || return 1

    jq '.minisign_pubkey="RWTRzlfQB0VAo0r4gvzjiptFkA9w/VNamRJSxtMaclvkt88+QlEMjQmw"' \
        "$strict_root/original.json" > "$strict_config" || return 1
    strict_installer=$(install_gen_create strict-demo 2>> "$work/generate.log") || return 1
    printf 'invalid signature\n' > "$REMOTE/Full.tar.gz.minisig"
    cat > "$work/transports/minisign" <<'STRICT_SIGNER'
#!/usr/bin/env bash
printf 'minisign\n' >> "$CALLS"
exit 1
STRICT_SIGNER
    chmod +x "$work/transports/minisign" || return 1
    : > "$CALLS"
    strict_auto_install
    check 'strict signature failure is terminal after a valid checksum' test "$strict_status" -ne 0 -a ! -e "$strict_case_dir/bin/syncfixture"
    check 'strict signature uses the exact contract asset name' grep -q '/Full.tar.gz.minisig$' "$CALLS"
    check 'strict signature reaches the configured verifier' grep -q '^minisign$' "$CALLS"
    check 'strict signature failure never requests the other variant' test "$(grep -c Lite "$CALLS" || true)" -eq 0
    cp "$strict_root/original.json" "$strict_config" || return 1
    strict_installer=$(install_gen_create strict-demo 2>> "$work/generate.log") || return 1
    mv "$REMOTE/Full.tar.gz" "$strict_root/unavailable.tar.gz" || return 1
    strict_auto_install
    check 'strict acquisition fallback changes from GNU archive to raw musl format' test "$strict_status" -eq 0
    check 'strict fallback installs exactly the musl executable' cmp -s "$strict_root/musl/syncfixture" "$strict_case_dir/bin/syncfixture"
    check 'strict fallback cache retains the selected raw musl bytes' cmp -s "$REMOTE/Lite" \
        "$strict_case_dir/cache/strict-demo/example/strict-demo/v1.2.3/linux-$arch-$cpu-unknown-linux-musl/none/Lite/payload"
    mv "$strict_root/unavailable.tar.gz" "$REMOTE/Full.tar.gz" || return 1

    # Generation failures leave the previous usable script intact.
    cp "$strict_installer" "$strict_root/installer.saved" || return 1
    while IFS=$'\t' read -r label mutation; do
        jq "$mutation" "$strict_root/original.json" > "$strict_config" || return 1
        generation_status=0
        install_gen_create strict-demo > "$strict_root/refused.out" 2> "$strict_root/refused.err" || generation_status=$?
        check "strict generator refuses $label" test "$generation_status" -eq 4
        check "$label preserves the previously generated installer" cmp -s "$strict_root/installer.saved" "$strict_installer"
    done <<'STRICT_INVALID'
missing variant primary	.release_contract.exact_primary_assets |= with_entries(select(.key | endswith("musl") | not))
duplicate exact primary	.release_contract.exact_primary_assets |= with_entries(.value="Lite")
unsafe exact primary	.release_contract.exact_primary_assets |= with_entries(.value="../Lite")
raw multi-binary family	.workspace_binaries=["syncfixture","worker"]
conflicting archive format	.archive_format="zip"
fixed target conflicting with variants	.env.CARGO_BUILD_TARGET="x86_64-unknown-linux-gnu"
STRICT_INVALID
    cp "$strict_root/original.json" "$strict_config" || return 1
    jq --arg platform "linux/$arch" '.tool_name="strict-single" | .repo="example/strict-single" |
        del(.target_triples) | .release_contract.exact_primary_assets={($platform):"Full.tar.gz"}' \
        "$strict_root/original.json" > "$DSR_CONFIG_DIR/repos.d/strict-single.yaml" || return 1
    local single_config="$DSR_CONFIG_DIR/repos.d/strict-single.yaml" single_installer
    single_installer=$(install_gen_create strict-single 2>> "$work/generate.log") || return 1
    check 'singleton exact contract uses the standard native compiler default' bash -c \
        'source "$1" --help >/dev/null; _TARGET_TRIPLE="$2"; [[ $(_contract_asset_plan "$3") == $'\''Full.tar.gz\ttar.gz'\'' ]]' \
        bash "$single_installer" "$cpu-unknown-linux-gnu" "linux/$arch"
    jq --arg triple "$cpu-unknown-linux-musl" '.env.CARGO_BUILD_TARGET=$triple' "$single_config" > "$strict_root/single-override.json" || return 1
    cp "$strict_root/single-override.json" "$single_config" || return 1
    generation_status=0
    install_gen_create strict-single > "$strict_root/refused.out" 2> "$strict_root/refused.err" || generation_status=$?
    check 'undeclared singleton compiler override refuses instead of guessing an ABI' test "$generation_status" -eq 4
    jq --arg platform "linux/$arch" --arg triple "$cpu-unknown-linux-musl" '.target_triples={($platform):$triple}' \
        "$strict_root/single-override.json" > "$single_config" || return 1
    single_installer=$(install_gen_create strict-single 2>> "$work/generate.log") || return 1
    check 'explicit singleton triple agrees with its configured compiler override' bash -c \
        'source "$1" --help >/dev/null; _TARGET_TRIPLE="$2"; [[ $(_contract_asset_plan "$3") == $'\''Full.tar.gz\ttar.gz'\'' ]]' \
        bash "$single_installer" "$cpu-unknown-linux-musl" "linux/$arch"
    check 'strict installer refuses an unconfigured platform without a guessed name' bash -c \
        'source "$1" --help >/dev/null; _TARGET_TRIPLE=aarch64-apple-darwin; status=0;
         value=$(_contract_asset_plan darwin/arm64 2>/dev/null) || status=$?; [[ $status == 4 && -z $value ]]' bash "$strict_installer"

    # Dependency absence must not turn a quoted YAML or JSON strict contract
    # into an ordinary inferred-name installer. This PATH has real grep and
    # dirname but deliberately no YAML/JSON parser.
    mkdir -p "$strict_root/no-parser" || return 1
    local utility parser_case
    for utility in dirname grep; do
        ln -s "$(command -v "$utility")" "$strict_root/no-parser/$utility" || return 1
    done
    printf '%s\n' 'tool_name: strict-demo' 'repo: example/strict-demo' \
        '"release_contract": {checksum_sidecar: sha256}' > "$strict_root/quoted.yaml"
    for parser_case in "$strict_root/quoted.yaml" "$strict_root/original.json"; do
        generation_status=0
        PATH="$strict_root/no-parser" /bin/bash -c 'source "$3/src/logging.sh"; source "$1"; _install_gen_contract_model "$2"' \
            bash "${DSR_INSTALL_GEN_MODULE:-$ROOT/src/install_gen.sh}" "$parser_case" "$ROOT" \
            > "$strict_root/no-parser.out" 2> "$strict_root/no-parser.err" || generation_status=$?
        check "parser absence refuses strict ${parser_case##*/} configuration" test "$generation_status" -eq 3
        check 'strict parser failure emits no ordinary fallback model' test ! -s "$strict_root/no-parser.out"
    done
}

if [[ "${1:-}" == --strict-contracts-only ]]; then
    test_strict_contract_installers || exit 1
    printf 'Strict contract installer: %s passed, %s failed\n' "$passed" "$failed"
    [[ $failed -eq 0 ]]
    exit $?
fi
test_installer_github_size || exit 1
test_installer_credential_routing || exit 1
set_manifest "$hash  $asset"
run_install
check 'default install verifies release name, not temporary archive name' success
cache="$case_dir/cache"
mkdir -p "$work/real-bin" && ln -s "$work/real-bin" "$work/link-bin"
INSTALL_DIR="$work/link-bin" run_install
check 'symlinked install directory installs into its target' \
    test "$status" -eq 0 -a -x "$work/real-bin/demo" -a -L "$work/link-bin"
# With CDPATH exported, cd prints the directory it found; resolving a
# relative symlinked --dir must not capture that line into the path.
mkdir -p "$work/real-bin2" && ln -s "$work/real-bin2" "$work/link-bin2"
orig_pwd=$PWD
cd "$work" || exit 1
CDPATH=. INSTALL_DIR=link-bin2 run_install
cd "$orig_pwd" || exit 1
check 'relative symlinked --dir under CDPATH installs into its target, no junk path' \
    test "$status" -eq 0 -a -x "$work/real-bin2/demo" -a "$(find "$work" -maxdepth 1 -name 'link-bin2?*' | wc -l)" -eq 0
if [[ -n "$legacy_bash" ]]; then
    INSTALL_BASH="$legacy_bash" run_install
    check "default tar.gz install works under Bash $legacy_version" success
    INSTALL_BASH="$legacy_bash" run_install --from-source
    check "source build under Bash $legacy_version refuses with a dependency error" \
        test "$status" -eq 3 -a ! -e "$case_dir/bin/demo"
    check 'legacy source-build refusal names the Bash requirement' grep -q 'Source builds need Bash 4+' "$case_dir/err"
else
    # Not "SKIP:" — run-all-tests.sh would mark the whole file skipped.
    echo 'note: no pre-4 bash (set DSR_TEST_LEGACY_BASH); legacy-installer cases not run'
fi
check 'verified cache retains checksum evidence' test -s "$cache/demo/example/demo/v1.2.3/$os-$arch/tar.gz/$asset/payload.sha256"
run_install --cache-dir "$cache" --offline
check 'verified cached archive works offline' success
before=$(wc -l < "$CALLS")
run_install --cache-dir "$cache" --offline --require-signatures
check 'required signatures cannot be bypassed through cache' test "$status" -ne 0
check 'offline signature failure never uses transports' test "$(wc -l < "$CALLS")" -eq "$before"
run_install --offline "$REMOTE/$asset"
check 'explicit archive without evidence is rejected' blocked
printf '%s  %s\n' "$hash" "$asset" > "$REMOTE/$asset.sha256"
run_install --offline "$REMOTE/$asset"
check 'explicit archive and exact checksum evidence install offline' success
check 'explicit offline path never uses transports' test "$(wc -l < "$CALLS")" -eq "$before"
mv "$REMOTE/$asset.sha256" "$work/original-sidecar"
for mode in missing empty wrong-name wrong-hash duplicate malformed; do
    case "$mode" in
        missing) mv "$REMOTE/checksums.sha256" "$work/manifest.saved" ;;
        empty) : > "$REMOTE/checksums.sha256" ;;
        wrong-name) set_manifest "$hash  not-$asset" ;;
        wrong-hash) set_manifest "$(printf '%064d' 0)  $asset" ;;
        duplicate) set_manifest "$(printf '%s  %s\n%s  %s' "$hash" "$asset" "$hash" "$asset")" ;;
        malformed) set_manifest "not-a-hash  $asset" ;;
    esac
    run_install
    check "unverified $mode response cannot install or populate cache" blocked
done
set_manifest "${hash^^} *$asset"
run_install
check 'binary-mode uppercase checksum record is accepted' success
set_manifest "$hash  $asset"
CURL_FAIL=1
run_install
check 'gh fallback passes the same checksum gate' success
run_install --prefer-gh
check 'private-repo preference also fetches checksum evidence through gh' success
set_manifest "$(printf '%064d' 0)  $asset"
run_install --prefer-gh
check 'gh success never bypasses checksum mismatch' blocked
CURL_FAIL=0
set_manifest "$hash  $asset"
mv "$REMOTE/checksums.sha256" "$work/alternate-checksum-manifest"
printf '%s  %s\n' "$hash" "$asset" > "$REMOTE/SHA256SUMS"
run_install
check 'canonical SHA256SUMS-only release installs through curl' success
canonical_cache="$case_dir/cache"
before=$(wc -l < "$CALLS")
run_install --cache-dir "$canonical_cache" --offline
check 'canonical aggregate produces reusable exact offline checksum evidence' success
check 'canonical aggregate cache reuse never calls a transport' test "$(wc -l < "$CALLS")" -eq "$before"
CURL_FAIL=1
run_install --prefer-gh
check 'canonical SHA256SUMS-only release installs through authenticated gh' success
CURL_FAIL=0
for mode in wrong-name wrong-hash duplicate; do
    case "$mode" in
        wrong-name) printf '%s  not-%s\n' "$hash" "$asset" > "$REMOTE/SHA256SUMS" ;;
        wrong-hash) printf '%064d  %s\n' 0 "$asset" > "$REMOTE/SHA256SUMS" ;;
        duplicate) printf '%s  %s\n%s  %s\n' "$hash" "$asset" "$hash" "$asset" > "$REMOTE/SHA256SUMS" ;;
    esac
    run_install
    check "canonical $mode checksum evidence cannot install or populate cache" blocked
done
printf '%s  %s\n' "$hash" "$asset" > "$REMOTE/SHA256SUMS"
set_manifest "invalid earlier manifest"
run_install
check 'valid canonical aggregate cannot hide a malformed earlier checksum manifest' blocked
mv "$REMOTE/SHA256SUMS" "$work/canonical-checksum-manifest"
set_manifest "$hash  $asset"
printf '%s\n' "$hash" > "$REMOTE/$asset.sha256"
run_install
check 'single raw digest is supported in asset-specific sidecar' success
printf 'invalid\n' > "$REMOTE/$asset.sha256"
run_install
check 'malformed asset sidecar cannot fall through to weaker manifest' blocked
mv "$REMOTE/$asset.sha256" "$work/malformed-sidecar"
# Replace the cached archive with another valid tarball; extraction alone would succeed.
printf '#!/usr/bin/env bash\necho wrong-version\n' > "$work/payload/demo"
tar -czf "$work/changed.tar.gz" -C "$work/payload" demo
cp "$work/changed.tar.gz" "$cache/demo/example/demo/v1.2.3/$os-$arch/tar.gz/$asset/payload"
before=$(wc -l < "$CALLS")
run_install --cache-dir "$cache" --offline
check 'tampered cache is rehashed before extraction' test "$status" -ne 0
check 'tampered cached binary is not installed' test ! -e "$case_dir/bin/demo"
check 'tampered cache failure is offline' test "$(wc -l < "$CALLS")" -eq "$before"
for version in ../escape null v1/../../escape '-bad'; do
    run_install --version "$version"
    check "unsafe version rejected: $version" test "$status" -eq 4
done
run_install --version
check 'missing version argument returns invalid-arguments status' test "$status" -eq 4
# An embedded trust key must not be optional even without --require-signatures.
printf 'minisign_pubkey: RWTRzlfQB0VAo0r4gvzjiptFkA9w/VNamRJSxtMaclvkt88+QlEMjQmw\n' >> "$DSR_CONFIG_DIR/repos.d/demo.yaml"
installer=$(install_gen_create demo 2>> "$work/generate.log") || exit 1
cat > "$work/transports/minisign" <<'SIGNER'
#!/usr/bin/env bash
printf 'minisign\n' >> "$CALLS"
exit 1
SIGNER
chmod +x "$work/transports/minisign"
printf 'invalid signature\n' > "$REMOTE/$asset.minisig"
run_install
check 'configured signing key fails closed on verification failure' blocked
check 'signature verifier was reached after checksum success' grep -q '^minisign$' "$CALLS"

# Continue with an unsigned fixture; checksums remain mandatory.
cat > "$DSR_CONFIG_DIR/repos.d/demo.yaml" <<'CONFIG'
tool_name: demo
repo: example/demo
binary_name: demo
artifact_naming: ${name}-${version}-${os}-${arch}
CONFIG
installer=$(install_gen_create demo 2>> "$work/generate.log") || exit 1
VERSION_ARGS=()
LATEST_MODE=api
run_install
check 'latest release can be resolved from valid API metadata' success
LATEST_MODE=redirect
run_install
check 'API throttling recovers through the public release redirect' success
for redirect in https://github.com/other/demo/releases/tag/v1.2.3 \
    https://example.org/example/demo/releases/tag/v1.2.3 \
    https://github.com/example/demo/releases/latest \
    https://github.com/example/demo/releases/tag/../bad; do
    LATEST_URL="$redirect"
    run_install
    check "untrusted latest redirect rejected: $redirect" blocked
done
LATEST_MODE=api
LATEST_JSON='{"tag_name":null}'
run_install
check 'invalid API result is not accepted as a version' blocked
GH_VIEW_TAG=v1.2.3 CURL_FAIL=1
run_install --prefer-gh
check 'private latest release discovery works through gh' success
GH_VIEW_TAG='' CURL_FAIL=0
before=$(wc -l < "$CALLS")
run_install --offline
check 'offline latest requires an explicit version' test "$status" -eq 4
check 'offline latest makes no network request' test "$(wc -l < "$CALLS")" -eq "$before"
check 'preflight failure produces one error JSON object' jq -es 'length == 1 and .[0].status == "error"' "$case_dir/out"
VERSION_ARGS=(--version v1.2.3)

# Real upgrades, hardlinks, and write failures. Fail only the final install
# operations, not fixture construction, transport copies, or cache staging.
export REAL_CP REAL_CHMOD REAL_MV INSTALL_FAULT=''
REAL_CP=$(command -v cp); REAL_CHMOD=$(command -v chmod); REAL_MV=$(command -v mv)
cat > "$work/transports/cp" <<'FAULT'
#!/usr/bin/env bash
last="${!#}"
if [[ "$last" == *'/.demo.install.'*'/new/demo' && "$INSTALL_FAULT" == copy ]]; then
    printf partial > "$last"; exit 1
fi
exec "$REAL_CP" "$@"
FAULT
cat > "$work/transports/chmod" <<'FAULT'
#!/usr/bin/env bash
last="${!#}"
[[ "$last" != *'/.demo.install.'*'/new/demo' || "$INSTALL_FAULT" != chmod ]] || exit 1
exec "$REAL_CHMOD" "$@"
FAULT
cat > "$work/transports/mv" <<'FAULT'
#!/usr/bin/env bash
if [[ "$INSTALL_FAULT" == rename ]]; then
    for arg in "$@"; do [[ "$arg" != *'/.demo.install.'*'/new/demo' ]] || exit 1; done
fi
exec "$REAL_MV" "$@"
FAULT
chmod +x "$work/transports/cp" "$work/transports/chmod" "$work/transports/mv"
mkdir -p "$work/upgrade"
printf 'original binary\n' > "$work/old"
for fault in copy chmod rename; do
    cp "$work/old" "$work/upgrade/demo"
    INSTALL_FAULT="$fault"
    run_install --dir "$work/upgrade" --yes
    check "failed $fault returns failure" test "$status" -ne 0
    check "failed $fault preserves existing binary" cmp -s "$work/old" "$work/upgrade/demo"
    check "failed $fault emits error JSON" jq -es 'length == 1 and .[0].status == "error"' "$case_dir/out"
done
INSTALL_FAULT=''
run_install --dir "$work/upgrade" --yes
check 'successful atomic replacement returns success' test "$status" -eq 0
check 'successful replacement installs exact verified payload' cmp -s "$work/case-1/bin/demo" "$work/upgrade/demo"
mkdir -p "$work/hardlinked"
cp "$work/old" "$work/outside"
ln "$work/outside" "$work/hardlinked/demo"
run_install --dir "$work/hardlinked" --yes
check 'upgrade can replace a hardlinked destination' test "$status" -eq 0
check 'hardlink peer is not truncated or modified' cmp -s "$work/old" "$work/outside"
mkdir -p "$work/linked"
ln -s "$work/outside" "$work/linked/demo"
run_install --dir "$work/linked" --yes
check 'symlink install destination is refused' test "$status" -ne 0
check 'symlink target remains unchanged' cmp -s "$work/old" "$work/outside"

# Generate archived payloads with unsafe paths/types and duplicate binaries.
# Every archive has a correct checksum: integrity alone is not shape validation.
if command -v python3 >/dev/null; then
    python3 - "$work" <<'ARCHIVES'
import io, pathlib, sys, tarfile, zipfile
w = pathlib.Path(sys.argv[1]); payload = b'#!/bin/sh\necho demo\n'
cases = {
    'traversal': [('../escape', 'file')],
    'absolute': [(str(w / 'escaped'), 'file')],
    'symlink': [('demo', 'symlink')],
    'hardlink': [('demo', 'hardlink')],
    'fifo': [('demo', 'fifo')],
    'duplicate': [('demo', 'file'), ('demo', 'file')],
    'ambiguous': [('a/demo', 'file'), ('b/demo', 'file')],
    'normal-nested': [('./bin/demo', 'file')],
}
for name, entries in cases.items():
    with tarfile.open(w / (name + '.tar.gz'), 'w:gz') as tf:
        for path, kind in entries:
            info = tarfile.TarInfo(path); info.mode = 0o755
            if kind == 'file':
                info.size = len(payload); tf.addfile(info, io.BytesIO(payload))
            else:
                info.type = {'symlink': tarfile.SYMTYPE, 'hardlink': tarfile.LNKTYPE, 'fifo': tarfile.FIFOTYPE}[kind]
                info.linkname = str(w / 'outside'); tf.addfile(info)
with zipfile.ZipFile(w / 'normal.zip', 'w') as zf:
    zf.writestr('bin/demo', payload)
for fmt, mode in [('tar', 'w'), ('tar.xz', 'w:xz')]:
    with tarfile.open(w / ('normal.' + fmt), mode) as tf:
        info = tarfile.TarInfo('bin/demo'); info.size = len(payload); info.mode = 0o755
        tf.addfile(info, io.BytesIO(payload))
ARCHIVES
    cp "$REMOTE/$asset" "$work/release.saved"
    for shape in traversal absolute symlink hardlink fifo duplicate ambiguous; do
        cp "$work/$shape.tar.gz" "$REMOTE/$asset"
        bad_hash=$(sha256sum < "$REMOTE/$asset" | awk '{print $1}')
        set_manifest "$bad_hash  $asset"
        run_install
        check "checksum-valid $shape archive is rejected" blocked
    done
    check 'unsafe archive extraction did not escape its root' test ! -e "$work/escaped"
    cp "$work/normal-nested.tar.gz" "$REMOTE/$asset"
    set_manifest "$(sha256sum < "$REMOTE/$asset" | awk '{print $1}')  $asset"
    run_install
    check 'ordinary dot-prefixed nested archive remains supported' success
    # Exercise raw payload and zip configuration through the generated main.
    # No copied installer logic; source its harmless --help entry point first.
    for format in none exe zip tar tar.xz; do
        source_file="$work/case-1/bin/demo"
        case "$format" in zip|tar|tar.xz) source_file="$work/normal.$format" ;; esac
        remote_name="demo-1.2.3-$os-$arch"
        [[ "$format" == none ]] || remote_name+=".$format"
        digest=$(sha256sum < "$source_file" | awk '{print $1}')
        printf '%s  %s\n' "$digest" "$remote_name" > "$source_file.sha256"
        status=0
        bash -c 'source "$1" --help >/dev/null 2>&1; ARCHIVE_FORMAT_LINUX="$2"; ARCHIVE_FORMAT_DARWIN="$2";
            main --version v1.2.3 --offline "$3" --dir "$4" --no-skills --non-interactive' \
            bash "$installer" "$format" "$source_file" "$work/format-$format" > "$work/$format.out" 2> "$work/$format.err" || status=$?
        check "generated installer supports $format payload" test "$status" -eq 0
        check "$format payload is installed executable" test -x "$work/format-$format/demo"
    done
    if [[ -n "$legacy_bash" ]]; then
        # Plain tar passes no decompression flag: the empty-array path.
        status=0
        "$legacy_bash" -c 'source "$1" --help >/dev/null 2>&1; ARCHIVE_FORMAT_LINUX=tar; ARCHIVE_FORMAT_DARWIN=tar;
            main --version v1.2.3 --offline "$2" --dir "$3" --no-skills --non-interactive' \
            bash "$installer" "$work/normal.tar" "$work/legacy-tar" > "$work/legacy-tar.out" 2> "$work/legacy-tar.err" || status=$?
        check "plain tar payload installs under Bash $legacy_version" test "$status" -eq 0 -a -x "$work/legacy-tar/demo"
        cp "$work/duplicate.tar.gz" "$REMOTE/$asset"
        set_manifest "$(sha256sum < "$REMOTE/$asset" | awk '{print $1}')  $asset"
        INSTALL_BASH="$legacy_bash" run_install
        check "duplicate archive member is rejected under Bash $legacy_version" blocked
        check 'legacy duplicate rejection names the member' grep -q 'Duplicate archive member: demo' "$case_dir/err"
        # The adversarial legacy case must not feed later positive installs.
        cp "$work/normal-nested.tar.gz" "$REMOTE/$asset"
        set_manifest "$(sha256sum < "$REMOTE/$asset" | awk '{print $1}')  $asset"
    fi
else
    echo 'SKIP: python3 unavailable for adversarial archive construction'
fi
# A configured arch alias names the asset alone: the generated alias table
# once fell through to the default and resolved "x86_64\namd64".
case "$arch" in amd64) arch_alias=x86_64 ;; *) arch_alias=aarch64 ;; esac
cat > "$DSR_CONFIG_DIR/repos.d/adem.yaml" <<CONFIG
tool_name: adem
repo: example/adem
binary_name: adem
artifact_naming: \${name}-\${version}-\${os}-\${arch}
arch_aliases:
  $arch: $arch_alias
CONFIG
ainstaller=$(install_gen_create adem 2>> "$work/generate.log") || exit 1
mkdir -p "$work/apayload"
printf '#!/usr/bin/env bash\nprintf "adem 1.2.3\\n"\n' > "$work/apayload/adem"
chmod +x "$work/apayload/adem"
tar -czf "$REMOTE/adem-1.2.3-$os-$arch_alias.tar.gz" -C "$work/apayload" adem || exit 1
set_manifest "$(sha256sum < "$REMOTE/adem-1.2.3-$os-$arch_alias.tar.gz" | awk '{print $1}')  adem-1.2.3-$os-$arch_alias.tar.gz"
case_id=$((case_id + 1)); case_dir="$work/case-$case_id"; mkdir -p "$case_dir"; status=0
bash "$ainstaller" --version v1.2.3 --dir "$case_dir/bin" --cache-dir "$case_dir/cache" \
    --non-interactive --json --no-skills > "$case_dir/out" 2> "$case_dir/err" || status=$?
check 'arch alias names the downloaded asset' test "$status" -eq 0 -a -x "$case_dir/bin/adem"

# Platforms that ship gnu and musl builds (bd-cdcz): the installer selects the
# variant by --libc or by this system's C library. An unavailable explicit
# musl request must fail; a valid GNU checksum does not make it musl-compatible.
if [[ "$os" == linux ]]; then
    case "$arch" in amd64) cpu=x86_64 ;; *) cpu=aarch64 ;; esac
    cat > "$DSR_CONFIG_DIR/repos.d/vdemo.yaml" <<CONFIG
tool_name: vdemo
repo: example/vdemo
binary_name: vdemo
artifact_naming: \${name}-\${version}-\${target_triple}
target_triples:
  linux/$arch:
    - $cpu-unknown-linux-gnu
    - $cpu-unknown-linux-musl
CONFIG
    sed -e 's/^tool_name: vdemo/tool_name: vgnu/' -e 's#example/vdemo#example/vgnu#' \
        -e 's/^binary_name: vdemo/binary_name: vgnu/' -e '/-musl$/d' \
        "$DSR_CONFIG_DIR/repos.d/vdemo.yaml" > "$DSR_CONFIG_DIR/repos.d/vgnu.yaml"
    vinstaller=$(install_gen_create vdemo 2>> "$work/generate.log") || exit 1
    ginstaller=$(install_gen_create vgnu 2>> "$work/generate.log") || exit 1
    check 'multi-variant installer parses' bash -n "$vinstaller"
    manifest_lines=''
    for libc in gnu musl; do
        for tool in vdemo vgnu; do
            mkdir -p "$work/vpayload-$tool-$libc"
            printf '#!/usr/bin/env bash\nprintf "%s %s\\n"\n' "$tool" "$libc" > "$work/vpayload-$tool-$libc/$tool"
            chmod +x "$work/vpayload-$tool-$libc/$tool"
            vasset="$tool-1.2.3-$cpu-unknown-linux-$libc.tar.gz"
            tar -czf "$REMOTE/$vasset" -C "$work/vpayload-$tool-$libc" "$tool" || exit 1
            manifest_lines+="$(sha256sum < "$REMOTE/$vasset" | awk '{print $1}')  $vasset"$'\n'
        done
    done
    set_manifest "${manifest_lines%$'\n'}"
    # vgnu releases only its gnu build.
    rm -- "$REMOTE/vgnu-1.2.3-$cpu-unknown-linux-musl.tar.gz"
    run_variant() {
        local variant_installer="$1"; shift
        case_id=$((case_id + 1)); case_dir="$work/case-$case_id"
        mkdir -p "$case_dir"
        status=0
        bash "$variant_installer" --version v1.2.3 --dir "$case_dir/bin" --cache-dir "$case_dir/cache" \
            --non-interactive --json --no-skills "$@" > "$case_dir/out" 2> "$case_dir/err" || status=$?
    }
    installed_as() { [[ $status -eq 0 && "$("$case_dir/bin/$1" 2>/dev/null)" == "$1 $2" ]]; }
    run_variant "$vinstaller" --libc musl
    check '--libc musl installs the musl build' installed_as vdemo musl
    check 'selected target triple is reported' grep -q "Target: $cpu-unknown-linux-musl" "$case_dir/err"
    run_variant "$vinstaller" --libc gnu
    check '--libc gnu installs the gnu build' installed_as vdemo gnu
    # Observe the running system independently of the generated detector. A
    # dormant alternate loader is not evidence of which libc hosts our shell.
    # Keep an unrecognized runtime as a failing expectation, never assume GNU.
    host_libc=unrecognized
    host_libc_version=$(getconf GNU_LIBC_VERSION 2>/dev/null) || host_libc_version=''
    if [[ "$host_libc_version" == glibc\ * ]]; then
        host_libc=gnu
    else
        host_ldd_version=$(ldd --version 2>&1) || true
        case "${host_ldd_version,,}" in
            *musl*) host_libc=musl ;;
            *"gnu libc"*|*"gnu c library"*|*glibc*) host_libc=gnu ;;
        esac
    fi
    run_variant "$vinstaller"
    check "default selection follows this system's C library ($host_libc)" installed_as vdemo "$host_libc"
    run_variant "$ginstaller" --libc musl
    check 'unavailable explicit musl never installs the GNU primary' test "$status" -eq 4 -a ! -e "$case_dir/bin/vgnu"
    check 'unavailable libc variant is reported' grep -q "No musl build of vgnu is configured for linux/$arch" "$case_dir/err"
    run_variant "$vinstaller" --libc uclibc
    check 'unknown --libc value is refused' test "$status" -eq 4 -a ! -e "$case_dir/bin/vdemo"
fi

# The installer verifies against the key `dsr signing init` wrote, and a
# configured key that is not a minisign key is refused at generation (it is
# spliced into the generated script).
signing_key='RWTRzlfQB0VAo0r4gvzjiptFkA9w/VNamRJSxtMaclvkt88+QlEMjQmw'
printf 'tool_name: kdemo\nrepo: example/kdemo\nbinary_name: kdemo\nartifact_naming: ${name}-${version}-${os}-${arch}\n' \
    > "$DSR_CONFIG_DIR/repos.d/kdemo.yaml"
printf 'untrusted comment: minisign public key\n%s\n' "$signing_key" > "$DSR_CONFIG_DIR/minisign.pub"
kinstaller=$(install_gen_create kdemo 2>> "$work/generate.log")
check 'installer embeds the dsr signing public key' grep -qx "MINISIGN_PUBKEY=\"$signing_key\"" "$kinstaller"
rm -f -- "$DSR_CONFIG_DIR/minisign.pub"
printf 'minisign_pubkey: x"; touch %s/pwned; "\n' "$work" >> "$DSR_CONFIG_DIR/repos.d/kdemo.yaml"
gen_status=0
install_gen_create kdemo >/dev/null 2>> "$work/generate.log" || gen_status=$?
check 'a malformed configured key is refused, never embedded' test "$gen_status" -eq 4 -a ! -e "$work/pwned"

# `-v 1.2.3` names the v1.2.3 release. (Earlier cases rebuilt the asset.)
set_manifest "$(sha256sum < "$REMOTE/$asset" | awk '{print $1}')  $asset"
: > "$CALLS"
VERSION_ARGS=(--version 1.2.3)
run_install
check 'a bare version installs the v-tagged release' success
check 'a bare version downloads from the v-tagged release' grep -q '/download/v1.2.3/' "$CALLS"
VERSION_ARGS=(--version v1.2.3)

# --mode: safe installs the verified release only; unknown modes are refused.
run_install --mode safe
check '--mode safe installs the verified release' success
run_install --mode safe --allow-source-build
check '--mode safe refuses source builds' test "$status" -eq 4 -a ! -e "$case_dir/bin/demo"
run_install --mode turbo
check 'an unknown --mode is refused' test "$status" -eq 4

# A 32-bit Linux host (uname -m i686) selects the GNU build of linux/386.
if [[ "$os" == linux ]]; then
    mkdir -p "$work/i686"
    cat > "$work/i686/uname" <<'UNAME'
#!/usr/bin/env bash
case "${1:-}" in -m) echo i686 ;; *) echo Linux ;; esac
UNAME
    chmod +x "$work/i686/uname"
    asset386="demo-1.2.3-linux-386.tar.gz"
    tar -czf "$REMOTE/$asset386" -C "$work/payload" demo || exit 1
    set_manifest "$(sha256sum < "$REMOTE/$asset386" | awk '{print $1}')  $asset386"
    PATH="$work/i686:$PATH" run_install --libc gnu
    check 'a 32-bit Linux host installs the linux/386 build' success
    check 'the 32-bit build is the GNU target' grep -q 'Target: i686-unknown-linux-gnu' "$case_dir/err"
    set_manifest "$(sha256sum < "$REMOTE/$asset" | awk '{print $1}')  $asset"
fi

# Exercise the actual generated entry point with only uname simulated. The
# owned shell payload is never a claim that foreign machine code ran here.
mkdir -p "$work/new-platform"
cat > "$work/new-platform/uname" <<'UNAME'
#!/usr/bin/env bash
case "${1:-}" in
    -m) printf '%s\n' "$DSR_TEST_HOST_ARCH" ;;
    *) printf '%s\n' "$DSR_TEST_HOST_OS" ;;
esac
UNAME
chmod +x "$work/new-platform/uname"
for host in 'Linux:armv7l:linux/armv7:armv7-unknown-linux-gnueabihf' \
    'FreeBSD:amd64:freebsd/amd64:x86_64-unknown-freebsd'; do
    IFS=: read -r fixture_os fixture_arch fixture_target fixture_triple <<< "$host"
    fixture_libc=()
    # A simulated Linux uname on Darwin cannot probe a real Linux libc.
    [[ "$fixture_os" != Linux ]] || fixture_libc=(--libc gnu)
    platform_asset="demo-1.2.3-${fixture_target%/*}-${fixture_target#*/}.tar.gz"
    tar -czf "$REMOTE/$platform_asset" -C "$work/payload" demo || exit 1
    platform_hash=$(sha256sum < "$REMOTE/$platform_asset" | awk '{print $1}')
    set_manifest "$platform_hash  $platform_asset"
    DSR_TEST_HOST_OS="$fixture_os" DSR_TEST_HOST_ARCH="$fixture_arch" PATH="$work/new-platform:$PATH" run_install "${fixture_libc[@]}"
    check "$fixture_target installs its verified platform archive" success
    check "$fixture_target selects its compiler triple" grep -q "Target: $fixture_triple" "$case_dir/err"
    check "$fixture_target installed bytes retain their checksum" cmp -s "$work/payload/demo" "$case_dir/bin/demo"
    set_manifest "$(printf '%064d' 0)  $platform_asset"
    DSR_TEST_HOST_OS="$fixture_os" DSR_TEST_HOST_ARCH="$fixture_arch" PATH="$work/new-platform:$PATH" run_install "${fixture_libc[@]}"
    check "$fixture_target still refuses incorrect checksums" blocked
done
set_manifest "$(sha256sum < "$REMOTE/$asset" | awk '{print $1}')  $asset"
: > "$CALLS"
DSR_TEST_HOST_OS=FreeBSD DSR_TEST_HOST_ARCH=armv7l PATH="$work/new-platform:$PATH" run_install
check 'unsupported FreeBSD/ARMv7 is rejected before download' blocked
check 'unsupported pair performs no transport calls' test ! -s "$CALLS"
check 'unsupported pair is identified precisely' grep -q 'Unsupported platform: freebsd/armv7' "$case_dir/err"

# Piped (`curl | bash`): --help still prints the usage, and replacing an
# existing binary without a terminal says to use --yes instead of failing mute.
help_out=$(bash -s -- --help < "$installer" 2>&1)
check 'piped --help prints the usage' grep -q -- '--mode vibe|safe' <<< "$help_out"
if command -v setsid >/dev/null; then
    case_id=$((case_id + 1)); case_dir="$work/case-$case_id"
    mkdir -p "$case_dir/bin"
    printf 'previous\n' > "$case_dir/bin/demo"
    status=0
    setsid -w bash -s -- --version v1.2.3 --dir "$case_dir/bin" --cache-dir "$case_dir/cache" --no-skills \
        < "$installer" > "$case_dir/out" 2> "$case_dir/err" || status=$?
    check 'piped install without a terminal keeps the existing binary' \
        test "$status" -eq 1 -a "$(cat "$case_dir/bin/demo")" == previous
    check 'piped install without a terminal points at --yes' grep -qi -- 'No terminal.*re-run with --yes' "$case_dir/err"
fi

# Archive configuration must survive generation, not just runtime-variable
# overrides. Use real archives/raw payloads and the generated entry point;
# only platform detection is replaced for the Windows filename cases.
if command -v yq >/dev/null && command -v jq >/dev/null; then
    format_config="$DSR_CONFIG_DIR/repos.d/format-demo.yaml"
    format_case=0
    format_installer=''
    format_host_os=$(uname -s | tr '[:upper:]' '[:lower:]')
    case "$(uname -m)" in x86_64|amd64) format_host_arch=amd64 ;; aarch64|arm64) format_host_arch=arm64 ;; *) exit 3 ;; esac
    format_host="$format_host_os/$format_host_arch"
    for selection in "scalar:tar.xz:$format_host" "scalar:tgz:$format_host" \
        "scalar:zip:$format_host" "scalar:binary:$format_host" \
        'scalar:binary:windows/amd64' "map:binary:$format_host" \
        'map:binary:windows/amd64' "partial:zip:$format_host" \
        'scalar:tar.xz:freebsd/amd64' 'map:tar.xz:freebsd/amd64'; do
        shape="${selection%%:*}"
        rest="${selection#*:}"
        configured="${rest%%:*}"
        platform="${rest#*:}"
        format_case=$((format_case + 1))
        format_dir="$work/config-format-$format_case"
        mkdir -p "$format_dir/payload"
        printf '%s\n' 'tool_name: format-demo' 'repo: example/format-demo' \
            'binary_name: demo' 'artifact_naming: ${name}-${version}-${os}-${arch}' > "$format_config"
        case "$shape" in
            scalar) printf 'archive_format: %s\n' "$configured" >> "$format_config" ;;
            map) printf 'archive_format:\n  linux: %s\n  darwin: %s\n  windows: %s\n  freebsd: %s\n' \
                "$configured" "$configured" "$configured" "$configured" >> "$format_config" ;;
            partial) printf 'archive_format:\n  windows: %s\n' "$configured" >> "$format_config" ;;
        esac
        status=0
        format_installer=$(install_gen_create format-demo 2>> "$work/generate.log") || status=$?
        check "$selection generates a usable installer" test "$status" -eq 0
        [[ "$status" -eq 0 ]] || continue
        format="$configured"
        [[ "$shape" != partial ]] || format=tar.gz
        member=demo
        [[ "$platform" != windows/* ]] || member=demo.exe
        if [[ "$format" == binary ]]; then
            format=none
            [[ "$platform" != windows/* ]] || format=exe
        fi
        cp "$work/case-1/bin/demo" "$format_dir/payload/$member"
        name="format-demo-1.2.3-${platform%/*}-${platform#*/}"
        [[ "$format" == none ]] || name+=".$format"
        payload="$format_dir/$name"
        case "$format" in
            tar.gz|tgz) tar -czf "$payload" -C "$format_dir/payload" "$member" ;;
            tar.xz) tar -cJf "$payload" -C "$format_dir/payload" "$member" ;;
            zip) (cd "$format_dir/payload" && zip -q "$payload" "$member") ;;
            none|exe) cp "$format_dir/payload/$member" "$payload" ;;
        esac
        digest=$(sha256sum < "$payload" | awk '{print $1}')
        printf '%s  %s\n' "$digest" "$name" > "$payload.sha256"
        status=0
        TEST_INSTALL_PLATFORM="$platform" bash -c 'source "$1" --help >/dev/null 2>&1;
            _detect_platform() { printf "%s\n" "$TEST_INSTALL_PLATFORM"; }
            main --version v1.2.3 --offline "$2" --dir "$3" --cache-dir "$4" --no-skills --non-interactive --json' \
            bash "$format_installer" "$payload" "$format_dir/bin" "$format_dir/cache" \
            > "$format_dir/out" 2> "$format_dir/err" || status=$?
        check "$selection installs its configured release bytes" \
            test "$status" -eq 0 -a -x "$format_dir/bin/$member"
        check "$selection preserves the executable payload" \
            cmp -s "$format_dir/payload/$member" "$format_dir/bin/$member"
        check "$selection reports the installed filename and hash" jq -es \
            --arg member "$member" --arg digest "$(sha256sum < "$format_dir/payload/$member" | awk '{print $1}')" \
            'length == 1 and .[0].status == "success" and .[0].binaries[0].name == $member and .[0].binaries[0].sha256 == $digest' \
            "$format_dir/out"
    done

    # Invalid formats must fail before replacing a previously usable script,
    # including values that would become executable shell text if embedded.
    cp "$format_installer" "$work/format-installer.saved"
    for invalid_format in 'archive_format: [tar.gz]' 'archive_format: true' \
        'archive_format: rar' 'archive_format: {linux: [tar.gz]}' \
        'archive_format: {windows: invalid}' 'archive_format: {linuz: tar.xz}' \
        'archive_format: "$(exit 99)"'; do
        printf '%s\n' 'tool_name: format-demo' 'repo: example/format-demo' \
            'binary_name: demo' "$invalid_format" > "$format_config"
        status=0
        install_gen_create format-demo > "$work/invalid-format.out" 2> "$work/invalid-format.err" || status=$?
        check "$invalid_format is refused during generation" test "$status" -eq 4
        check 'invalid format returns no new installer path' test ! -s "$work/invalid-format.out"
        check 'invalid format preserves the prior generated installer' cmp -s \
            "$work/format-installer.saved" "$format_installer"
    done
else
    echo 'note: archive-format generation cases require yq and jq'
fi

test_installer_cache_identity || exit 1
test_strict_contract_installers || exit 1
# The strict refusal cases deliberately install a failing verifier. Retain its
# evidence outside PATH before the genuine Minisign/Go qualification below.
if [[ -f "$work/transports/minisign" ]]; then
    mv "$work/transports/minisign" "$work/failed-signature-verifier" || exit 1
fi
test_static_go_routing || exit 1
test_static_go_installers || exit 1
printf 'Generated installer integrity: %s passed, %s failed\n' "$passed" "$failed"
[[ $failed -eq 0 ]]
