#!/usr/bin/env bash
# test_git_ops.sh - Tests for git_ops.sh module
#
# Tests git plumbing operations for reproducible builds.
# Uses a temporary git repository for isolated testing.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_DIR="$(cd "$SCRIPT_DIR/../../src" && pwd)"

# Source the module under test
# shellcheck source=../../src/logging.sh
source "$SRC_DIR/logging.sh"
# shellcheck source=../../src/git_ops.sh
source "$SRC_DIR/git_ops.sh"

# Actual Git object transfer and private working trees; no network, compiler,
# source deletion, or mutable checkout bytes stand in for the selected pins.
test_materialized_submodules() {
  python3 - "$SRC_DIR" "${DSR_TEST_GIT_OPS_MODULE:-$SRC_DIR/git_ops.sh}" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

modules, module = map(Path, sys.argv[1:])
work = Path(tempfile.mkdtemp(prefix='dsr-isolated-submodules-'))
print('Retained isolated submodule evidence: ' + str(work), flush=True)
checks = failures = 0

def check(label, valid):
    global checks, failures
    checks += 1
    failures += not valid
    print(('PASS: ' if valid else 'FAIL: ') + label, flush=True)

def git(root, *args):
    return subprocess.check_output(['git', '-c', 'user.name=DSR Fixture',
        '-c', 'user.email=fixture@example.invalid', '-c', 'commit.gpgsign=false',
        '-c', 'core.hooksPath=/dev/null', '-C', str(root), *args], stderr=subprocess.PIPE).decode().strip()

def repository(path, text):
    path.mkdir(parents=True)
    git(path, 'init', '-q', '-b', 'main')
    (path / 'source.txt').write_text(text + '\n')
    (path / '.gitignore').write_text('target/\n')
    git(path, 'add', '.')
    git(path, 'commit', '-qm', 'initial')
    return git(path, 'rev-parse', 'HEAD')

def link(parent, name, pin):
    with (parent / '.gitmodules').open('a') as stream:
        stream.write('[submodule "' + name + '"]\n\tpath = ' + name +
                     '\n\turl = https://must-not-fetch.invalid/' + name + '.git\n')
    git(parent, 'add', '.gitmodules')
    git(parent, 'update-index', '--add', '--cacheinfo', '160000,' + pin + ',' + name)
    git(parent, 'commit', '-qm', 'pin child')
    return git(parent, 'rev-parse', 'HEAD')

def fixture(label, absorbed=False):
    root = work / label / 'developer'
    repository(root, 'root release')
    child = root / 'vendor/library'
    repository(child, 'library release')
    leaf = child / 'nested/leaf'
    leaf_sha = repository(leaf, 'leaf release')
    child_sha = link(child, 'nested/leaf', leaf_sha)
    sha = link(root, 'vendor/library', child_sha)
    git(root, 'tag', '-a', 'v1.2.3', '-m', 'release')
    if absorbed:
        git(root, 'submodule', 'absorbgitdirs')
    return root, sha, child, child_sha, leaf, leaf_sha

def capture(root):
    result = {}
    for path in sorted(root.rglob('*')):
        if path.is_symlink():
            result[str(path.relative_to(root))] = ('link', os.readlink(path))
        elif path.is_file():
            info = path.stat()
            result[str(path.relative_to(root))] = (info.st_mode, info.st_size,
                hashlib.sha256(path.read_bytes()).hexdigest())
    return result

def call(root, label, *args):
    result = subprocess.run(['bash', '-c', 'source "$1/logging.sh"; source "$2"; shift 2; "$@"',
        '_', str(modules), str(module), *map(str, args)], text=True, capture_output=True, timeout=30)
    (root.parent / (label + '.stdout')).write_text(result.stdout)
    (root.parent / (label + '.stderr')).write_text(result.stderr)
    (root.parent / (label + '.exit')).write_text(str(result.returncode) + '\n')
    return result

def transport(root, private, sha, child_sha, leaf_sha, materialized):
    config = root.parent / 'config'
    (config / 'repos.d').mkdir(parents=True)
    stages = root.parent / 'stages'
    stages.mkdir()
    (config / 'hosts.yaml').write_text(json.dumps({'hosts': {'fixture': {
        'platform': 'linux/amd64', 'connection': 'local', 'enabled': True,
        'build_root': str(stages), 'capabilities': []}}}))
    (config / 'repos.d/tool.yaml').write_text(json.dumps(dict(repo='owner/tool',
        local_path=str(root), language='go', binary_name='tool', targets=['linux/amd64'],
        hosts={'linux/amd64': 'fixture'}, act_job_map={'linux/amd64': None})))
    identity = dict(git_sha=sha, submodules=materialized['submodules'], dependencies=[])
    env = dict(os.environ, ACT_CONFIG_DIR=str(config), DSR_CONFIG_DIR=str(config),
        ACT_REPOS_DIR=str(config / 'repos.d'), DSR_HOSTS_FILE=str(config / 'hosts.yaml'),
        DSR_STATE_DIR=str(root.parent / 'state'), DSR_DISABLE_HOST_SELECTOR='1',
        _ACT_ISOLATED_SOURCE_TOOL='tool', _ACT_ISOLATED_SOURCE_PATHS=json.dumps({str(root): str(private)}),
        _ACT_ISOLATED_SOURCE_IDENTITY=json.dumps(identity))
    program = '''source "$1/logging.sh"; source "$1/config.sh"; source "$1/act_runner.sh"; source "$2"
shift 2
# Machine capacity is a controlled boundary; source selection, rsync, Git
# context import, and final source-sync receipt admission are production code.
host_health_is_ready() { return 0; }
_act_native_writable_paths_ready() { return 0; }
"$@"
'''
    def run(label, *args):
        result = subprocess.run(['bash', '-c', program, '_', str(modules), str(module), *args],
            env=env, text=True, capture_output=True, timeout=45)
        (root.parent / (label + '.stdout')).write_text(result.stdout)
        (root.parent / (label + '.stderr')).write_text(result.stderr)
        return result
    result = run('ordinary-sync', 'act_sync_sources', 'tool', '--stage-ordinary')
    check('ordinary staging transports real nested child repositories', result.returncode == 0)
    if result.returncode:
        return
    receipt = json.loads(result.stdout)
    stage = Path(receipt['source_roots']['fixture'])
    expected = {'source/vendor/library': child_sha, 'source/vendor/library/nested/leaf': leaf_sha}
    check('source-sync receipt binds each child context separately from sibling dependencies',
          receipt.get('sibling_git_contexts') == {} and
          {name: context['git_sha'] for name, context in receipt.get('submodule_git_contexts', {}).items()} == expected)
    check('native synchronization retains the original path-independent graph for every target receipt',
          receipt.get('source_materialization') == identity and
          receipt['hosts'][0].get('source_materialization') == identity)
    check('native staged root and children retain exact pinned Git identities and clean source bytes',
          git(stage, 'rev-parse', 'HEAD') == sha and not git(stage, 'status', '--porcelain') and
          git(stage / 'vendor/library', 'rev-parse', 'HEAD') == child_sha and
          git(stage / 'vendor/library/nested/leaf', 'rev-parse', 'HEAD') == leaf_sha and
          (stage / 'vendor/library/nested/leaf/source.txt').read_text() == 'leaf release\n')
    tasks = json.dumps([dict(platform='linux/amd64', method='native')])
    result = run('admit-sync', '_act_validate_source_sync_receipt', json.dumps(receipt), tasks)
    check('actual native admission accepts the complete recursive transport receipt', result.returncode == 0)
    for mode in ('changed-pin', 'missing-child', 'escaped-child', 'wrong-root', 'changed-identity', 'missing-identity'):
        damaged = json.loads(json.dumps(receipt))
        if mode == 'changed-pin':
            damaged['hosts'][0]['submodule_git_contexts']['source/vendor/library']['git_sha'] = 'f' * 40
        elif mode == 'missing-child':
            damaged['hosts'][0]['submodule_git_contexts'].pop('source/vendor/library')
        elif mode == 'wrong-root':
            damaged['hosts'][0]['submodule_git_contexts']['source/vendor/library']['source_root'] = str(stage.parent / 'other')
        elif mode == 'changed-identity':
            for document in (damaged, damaged['hosts'][0]):
                document['source_materialization']['submodules'][0]['git_sha'] = 'f' * 40
        elif mode == 'missing-identity':
            damaged['hosts'][0].pop('source_materialization')
        else:
            for document in (damaged, damaged['hosts'][0]):
                document['submodule_git_contexts']['source/../outside'] = document['submodule_git_contexts'].pop('source/vendor/library')
        check(mode + ': actual native admission refuses altered child context evidence',
              run('admit-' + mode, '_act_validate_source_sync_receipt', json.dumps(damaged), tasks).returncode != 0)

for layout in ('self-contained', 'absorbed'):
    root, sha, child, child_sha, leaf, leaf_sha = fixture(layout, layout == 'absorbed')
    for source in (root, child, leaf):
        (source / 'source.txt').write_text('later committed work\n')
        git(source, 'add', 'source.txt')
        git(source, 'commit', '-qm', 'later work')
        (source / 'source.txt').write_text('staged developer work\n')
        git(source, 'add', 'source.txt')
        (source / 'source.txt').write_text('unstaged developer work\n')
        (source / 'private.txt').write_text('untracked developer work\n')
        git(source, 'config', 'credential.helper', '!must-not-copy-credentials')
    before = capture(root)
    private = root.parent / 'private'
    result = call(root, 'materialize', 'git_ops_materialize_source', root, sha, private, 'v1.2.3', 'owner/tool')
    check(layout + ': pinned root and nested children materialize from Git objects', result.returncode == 0)
    check(layout + ': every original object, ref, index, configuration and working byte remains unchanged', capture(root) == before)
    if result.returncode != 0:
        continue
    receipt = json.loads(result.stdout)
    check(layout + ': receipt records both parent-selected child commits',
          {(row['path'], row['git_sha']) for row in receipt.get('submodules', [])} ==
          {('vendor/library', child_sha), ('vendor/library/nested/leaf', leaf_sha)})
    for relative, pin, content in (('', sha, 'root release\n'), ('vendor/library', child_sha, 'library release\n'),
                                   ('vendor/library/nested/leaf', leaf_sha, 'leaf release\n')):
        selected = private / relative
        check(layout + ': independent pinned checkout ' + (relative or 'root'),
              (selected / '.git').is_dir() and not (selected / '.git').is_symlink()
              and git(selected, 'rev-parse', 'HEAD') == pin
              and (selected / 'source.txt').read_text() == content
              and not (selected / 'private.txt').exists()
              and 'must-not-copy-credentials' not in (selected / '.git/config').read_text())
    for name, selected, pin in (('plain', private / 'vendor/library/nested/leaf', leaf_sha),
                                ('recursive', private, sha)):
        check(layout + ': exported verification works in a fresh Bash child for ' + name + ' source',
              call(root, 'verify-exported-' + name, 'bash', '-c',
                   'set -uo pipefail; git_ops_verify_materialized_source "$@"',
                   '_', selected, pin).returncode == 0)
    if layout == 'absorbed':
        transport(root, private, sha, child_sha, leaf_sha, receipt)
    root.rename(root.parent / 'developer-unavailable')
    check(layout + ': recursive verification remains usable without the developer checkout',
          call(root, 'verify-independent', 'git_ops_verify_materialized_source', private, sha, 'v1.2.3').returncode == 0)
    original = private / 'vendor/library/nested/leaf/source.txt'
    info = original.stat()
    original.write_text('evil release\n')
    os.utime(original, ns=(info.st_atime_ns, info.st_mtime_ns))
    git(private, 'config', 'submodule.vendor/library.ignore', 'all')
    git(private / 'vendor/library', 'config', 'submodule.nested/leaf.ignore', 'all')
    git(private / 'vendor/library/nested/leaf', 'update-index', '--assume-unchanged', 'source.txt')
    check(layout + ': recursive boundary refuses hidden child byte drift despite ignored parent status',
          call(root, 'verify-tampered', 'git_ops_verify_materialized_source', private, sha, 'v1.2.3').returncode == 4)

for mode in ('missing-child', 'external-admin', 'alternates', 'linked-objects', 'wrong-object-type'):
    root, sha, child, child_sha, leaf, leaf_sha = fixture(mode)
    if mode == 'missing-child':
        leaf.rename(root.parent / 'missing-leaf')
    elif mode == 'external-admin':
        outside = root.parent / 'outside.git'
        (leaf / '.git').rename(outside)
        (leaf / '.git').write_text('gitdir: ' + str(outside) + '\n')
    elif mode == 'alternates':
        (leaf / '.git/objects/info/alternates').write_text(str(child / '.git/objects') + '\n')
    elif mode == 'linked-objects':
        outside = root.parent / 'objects'
        (leaf / '.git/objects').rename(outside)
        (leaf / '.git/objects').symlink_to(outside, target_is_directory=True)
    else:
        oid = git(child, 'rev-parse', 'HEAD:source.txt')
        git(root, 'update-index', '--cacheinfo', '160000,' + oid + ',vendor/library')
        git(root, 'commit', '-qm', 'invalid child type')
        sha = git(root, 'rev-parse', 'HEAD')
    before = capture(root)
    result = call(root, mode, 'git_ops_materialize_source', root, sha, root.parent / 'private')
    check(mode + ': refuses unusable child custody without changing the source',
          result.returncode == 4 and capture(root) == before)

root, sha, child, child_sha, leaf, leaf_sha = fixture('child-identity')
private = root.parent / 'private'
result = call(root, 'materialize', 'git_ops_materialize_source', root, sha, private)
if result.returncode == 0:
    selected = private / 'vendor/library/nested/leaf'
    git(selected, 'commit', '--allow-empty', '-qm', 'same bytes but another commit')
    git(private, 'config', 'submodule.vendor/library.ignore', 'all')
    git(private / 'vendor/library', 'config', 'submodule.nested/leaf.ignore', 'all')
    check('child HEAD cannot change even when its tree and visible parent status are unchanged',
          call(root, 'verify-head', 'git_ops_verify_materialized_source', private, sha).returncode == 4)
else:
    check('child identity fixture materializes', False)

print('Isolated submodules: checks=%d failures=%d' % (checks, failures), flush=True)
sys.exit(bool(failures))
PY
}

# Real repositories cross only an adapted HTTPS transport boundary. The source
# reader, pinned object fetch, recursive verification and compiler stay real.
test_acquired_submodules() {
  python3 - "$SRC_DIR" "${DSR_TEST_GIT_OPS_MODULE:-$SRC_DIR/git_ops.sh}" <<'PY'
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile
import time

modules, module = map(Path, sys.argv[1:])
work = Path(tempfile.mkdtemp(prefix='dsr-acquired-submodules-'))
print('Retained acquired submodule evidence: ' + str(work), flush=True)
real_git = shutil.which('git')
checks = failures = 0

def check(label, valid):
    global checks, failures
    checks += 1
    failures += not valid
    print(('PASS: ' if valid else 'FAIL: ') + label, flush=True)

def git(root, *args):
    environment = {key: value for key, value in os.environ.items() if not key.startswith('GIT_')}
    environment.update(GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=os.devnull)
    return subprocess.check_output([real_git, '-c', 'user.name=DSR Fixture',
        '-c', 'user.email=fixture@example.invalid', '-c', 'commit.gpgsign=false',
        '-c', 'core.hooksPath=/dev/null', '-C', str(root), *args],
        env=environment, stderr=subprocess.PIPE).decode().strip()

def repository(name, files):
    root = work / 'remotes' / name
    root.mkdir(parents=True)
    git(root, 'init', '-q', '-b', 'main')
    for name, text in files.items():
        (root / name).write_text(text)
    git(root, 'add', '.')
    git(root, 'commit', '-qm', 'initial')
    return root, git(root, 'rev-parse', 'HEAD')

def pin(root, path, sha, url):
    (root / '.gitmodules').write_text('[submodule "dependency"]\npath = ' + path + '\nurl = ' + url + '\n')
    git(root, 'add', '.gitmodules')
    git(root, 'update-index', '--add', '--cacheinfo', '160000,' + sha + ',' + path)
    git(root, 'commit', '-qm', 'pin dependency')
    return git(root, 'rev-parse', 'HEAD')

leaf, leaf_sha = repository('leaf', {'value.h': '#define DSR_NUMBER 42\n'})
child, _ = repository('library', {'library.txt': 'pinned library\n'})
child_sha = pin(child, 'nested/leaf', leaf_sha, '../../support/leaf.git')
root, _ = repository('tool', {'main.c': '#include <stdio.h>\n#include "vendor/library/nested/leaf/value.h"\nint main(void) { printf("%d\\n", DSR_NUMBER); return 0; }\n'})
sha = pin(root, 'vendor/library', child_sha, '../library.git')
git(root, 'tag', '-a', 'v1.2.3', '-m', 'release')
developer = work / 'developer'
git(work, 'clone', '-q', '--no-hardlinks', str(root), str(developer))
(developer / 'main.c').write_text('staged developer work\n')
git(developer, 'add', 'main.c')
(developer / 'main.c').write_text('unstaged developer work\n')
(developer / 'private.txt').write_text('untracked developer work\n')
(developer / '.gitmodules').write_text('[submodule "wrong"]\npath = vendor/library\nurl = file:///must-not-read\n')
for remote, filename in ((leaf, 'value.h'), (child, 'library.txt')):
    (remote / filename).write_text('later branch contents\n')
    git(remote, 'add', filename)
    git(remote, 'commit', '-qm', 'later unrelated branch work')

adapter = work / 'bin'
adapter.mkdir()
(adapter / 'git').write_text('''#!/usr/bin/env python3
import json, os, signal, subprocess, sys, time
from pathlib import Path
args = sys.argv[1:]
if 'fetch' not in args:
    os.execv(os.environ['DSR_FIXTURE_GIT'], [os.environ['DSR_FIXTURE_GIT'], *args])
urls = [value for value in args if value.startswith('https://')]
if len(urls) != 1 or urls[0] not in json.loads(os.environ['DSR_FIXTURE_REMOTES']):
    sys.exit(77)
url = urls[0]
with open(os.environ['DSR_FIXTURE_LOG'], 'a') as stream:
    stream.write(json.dumps({'url': url, 'ref': args[-1],
        'isolated': os.environ.get('GIT_CONFIG_GLOBAL') == os.devnull and
            os.environ.get('GIT_CONFIG_NOSYSTEM') == '1' and
            not any(key in os.environ for key in ('GIT_DIR', 'GIT_WORK_TREE', 'GIT_CONFIG_COUNT')),
        'token_resolved': os.environ.get('GH_TOKEN') == 'fixture-only-secret'}) + '\\n')
mode = os.environ.get('DSR_FIXTURE_MODE', '')
if mode == 'failure':
    sys.exit(23)
if mode == 'git-signal':
    os.kill(os.getpid(), signal.SIGTERM)
if mode in ('timeout', 'controller-signal'):
    child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'])
    Path(os.environ['DSR_FIXTURE_PID']).write_text(str(child.pid))
    if mode == 'controller-signal':
        os.kill(os.getppid(), signal.SIGTERM)
    time.sleep(60)
mapped = json.loads(os.environ['DSR_FIXTURE_REMOTES'])[url]
args[args.index(url)] = mapped
os.execv(os.environ['DSR_FIXTURE_GIT'], [os.environ['DSR_FIXTURE_GIT'],
    '-c', 'protocol.file.allow=always', *args])
''')
(adapter / 'git').chmod(0o755)
remotes = {'https://github.com/owner/tool.git': str(root),
           'https://github.com/owner/library.git': str(child),
           'https://github.com/support/leaf.git': str(leaf)}

def capture(path):
    return {str(node.relative_to(path)): (node.stat().st_mode, hashlib.sha256(node.read_bytes()).hexdigest())
            for node in path.rglob('*') if node.is_file()}

before = capture(developer)
sequence = 0

def call(label, source=developer, revision=sha, tag='v1.2.3', repository='owner/tool', mode='', token=False, timeout='30'):
    global sequence
    sequence += 1
    case = work / ('%02d-' % sequence + label)
    case.mkdir()
    log = case / 'fetch.jsonl'
    environment = {key: value for key, value in os.environ.items()
                   if not key.startswith('GIT_') and key not in ('GH_TOKEN', 'GITHUB_TOKEN', 'DSR_GH_TOKEN')}
    environment.update(PATH=str(adapter) + os.pathsep + os.environ['PATH'],
        DSR_FIXTURE_GIT=real_git, DSR_FIXTURE_REMOTES=json.dumps(remotes), DSR_FIXTURE_LOG=str(log),
        DSR_FIXTURE_MODE=mode, DSR_FIXTURE_PID=str(case / 'descendant.pid'), DSR_SYNC_TIMEOUT=timeout,
        DSR_FIXTURE_CREDENTIAL_LOG=str(case / 'credentials.requested'),
        GIT_DIR='/must-not-use', GIT_WORK_TREE='/must-not-use', GIT_CONFIG_COUNT='1',
        GIT_CONFIG_KEY_0='core.sshCommand', GIT_CONFIG_VALUE_0='must-not-run')
    program = 'source "$1/logging.sh"; source "$2"; shift 2\n'
    if token == 'cancel':
        program += '_gh_resolve_token() { printf requested > "$DSR_FIXTURE_CREDENTIAL_LOG"; return 143; }\n'
    elif token == 'slow':
        program += '_gh_resolve_token() { printf requested > "$DSR_FIXTURE_CREDENTIAL_LOG"; sleep 60; }\n'
    elif token:
        program += '_gh_resolve_token() { printf fixture-only-secret; }\n'
    program += 'git_ops_materialize_source "$@"; status=$?; [[ -z ${GH_TOKEN+x} ]] || exit 91; exit "$status"\n'
    result = subprocess.run(['bash', '-c', program, '_', str(modules), str(module),
        str(source), revision, str(case / 'private'), tag, repository],
        env=environment, text=True, capture_output=True, timeout=40)
    (case / 'stdout').write_text(result.stdout)
    (case / 'stderr').write_text(result.stderr)
    (case / 'exit').write_text(str(result.returncode) + '\n')
    fetches = [json.loads(row) for row in log.read_text().splitlines()] if log.exists() else []
    return result, case, fetches

for label, source, tag, expected_transport, urls in (
        ('local-root', developer, 'v1.2.3', 'local-objects', ['owner/library', 'support/leaf']),
        ('missing-root', work / 'missing-source', 'v1.2.3', 'github', ['owner/tool', 'owner/library', 'support/leaf']),
        ('pinned-sibling', work / 'missing-sibling', '', 'github', ['owner/tool', 'owner/library', 'support/leaf'])):
    result, case, fetches = call(label, source=source, tag=tag, token=True)
    check(label + ': fresh private source includes pinned recursive GitHub submodules', result.returncode == 0)
    check(label + ': only canonical selected repositories cross the transport boundary',
          [row['url'] for row in fetches] == ['https://github.com/' + name + '.git' for name in urls])
    check(label + ': every request uses isolated Git configuration and the resolved credential',
          bool(fetches) and all(row['isolated'] and row['token_resolved'] for row in fetches))
    check(label + ': nested requests fetch immutable gitlink pins, independent of branch HEAD',
          [row['ref'] for row in fetches[-2:]] == [child_sha, leaf_sha])
    if result.returncode:
        print(result.stderr, file=sys.stderr)
        continue
    receipt = json.loads(result.stdout)
    private = case / 'private'
    check(label + ': receipt records the complete verified source graph',
          receipt['transport'] == expected_transport and receipt['git_sha'] == sha and receipt['git_ref'] == tag and
          {(row['path'], row['git_sha']) for row in receipt['submodules']} ==
          {('vendor/library', child_sha), ('vendor/library/nested/leaf', leaf_sha)})
    check(label + ': acquired repositories have independent storage and clean pinned worktrees',
          all((private / name / '.git').is_dir() and git(private / name, 'rev-parse', 'HEAD') == pin_sha
              and not git(private / name, 'status', '--porcelain')
              for name, pin_sha in (('', sha), ('vendor/library', child_sha), ('vendor/library/nested/leaf', leaf_sha))))
    check(label + ': selected root retains complete ancestry in independent Git storage',
          git(private, 'rev-parse', '--is-shallow-repository') == 'false' and
          git(private, 'rev-list', '--count', sha) == git(root, 'rev-list', '--count', sha))
    if not tag:
        check(label + ': explicit sibling identity fetches only its exact SHA without creating a tag',
              fetches[0]['ref'] == sha and not git(private, 'tag', '--list') and receipt['tag_object'] == '')
    check(label + ': credentials are absent from structured output and all repository configuration',
          'fixture-only-secret' not in result.stdout + result.stderr +
          ''.join(path.read_text() for path in private.rglob('config') if path.is_file()))
    compiled = subprocess.run(['cc', str(private / 'main.c'), '-o', str(case / 'built-tool')],
                              text=True, capture_output=True, timeout=20)
    check(label + ': a real native compiler consumes the pinned nested dependency',
          compiled.returncode == 0 and subprocess.check_output([str(case / 'built-tool')]) == b'42\n')
    exported = subprocess.run(['bash', '-c', 'source "$1/xwin_source.sh"; source_archive_export "$2" "$3" archive',
                              '_', str(modules), str(private), sha], capture_output=True, timeout=20)
    valid_archive = False
    if exported.returncode == 0:
        with tarfile.open(fileobj=io.BytesIO(exported.stdout), mode='r:') as archive:
            valid_archive = archive.extractfile('vendor/library/nested/leaf/value.h').read() == b'#define DSR_NUMBER 42\n'
    check(label + ': native source transport exports exact acquired recursive source bytes', valid_archive)
    offline, offline_case, offline_fetches = call(label + '-offline', source=private, tag=tag, token='cancel')
    check(label + ': complete local graph bypasses network and even a cancelled credential helper',
          offline.returncode == 0 and not offline_fetches and not (offline_case / 'credentials.requested').exists())

check('dirty developer checkout, index, objects and configuration remain byte-for-byte unchanged', capture(developer) == before)
result, _, fetches = call('identity-required', repository='')
check('missing local children cannot authorize a network request without a selected repository',
      result.returncode == 4 and not fetches and not result.stdout)
result, case, fetches = call('sibling-identity-required', source=work / 'missing-sibling', tag='', repository='')
check('missing tagless sibling without an explicit repository refuses before private storage or network',
      result.returncode == 4 and not fetches and not result.stdout and not (case / 'private').exists())
result, _, fetches = call('sibling-pin-missing', source=work / 'missing-sibling', tag='', revision='f' * 40)
check('unavailable sibling pin fails one exact-SHA request without selecting a branch or tag',
      result.returncode == 8 and not result.stdout and len(fetches) == 1 and fetches[0]['ref'] == 'f' * 40)
result, _, fetches = call('sibling-wrong-repository', source=work / 'missing-sibling', tag='', repository='owner/library')
check('configured sibling repository is the only authority for its expected pin',
      result.returncode == 8 and not result.stdout and len(fetches) == 1 and
      fetches[0]['url'] == 'https://github.com/owner/library.git' and fetches[0]['ref'] == sha)

declarations = (root / '.gitmodules').read_text()
for label, contents in (
        ('file-url', declarations.replace('../library.git', 'file:///must-not-read')),
        ('foreign-host', declarations.replace('../library.git', 'https://example.invalid/library.git')),
        ('ambiguous-path', declarations + '[submodule "duplicate"]\npath = vendor/library\nurl = ../library.git\n'),
        ('unpinned-path', declarations + '[submodule "extra"]\npath = vendor/extra\nurl = ../library.git\n'),
        ('missing-declaration', '[submodule "dependency"]\npath = vendor/library\n')):
    (root / '.gitmodules').write_text(contents)
    git(root, 'add', '.gitmodules')
    git(root, 'commit', '-qm', label)
    result, _, fetches = call(label, source=root, revision=git(root, 'rev-parse', 'HEAD'), tag='')
    check(label + ': committed declarations are rejected before child acquisition',
          result.returncode == 4 and not fetches and not result.stdout)

result, _, fetches = call('tag-mismatch', source=work / 'missing-source', revision=git(root, 'rev-parse', 'HEAD'))
check('a selected release tag must still resolve to the expected workflow commit',
      result.returncode == 4 and not result.stdout and len(fetches) == 1 and
      fetches[0]['ref'] == 'refs/tags/v1.2.3:refs/tags/v1.2.3')

for label, expected in (('failure', 8), ('git-signal', 143), ('controller-signal', 143), ('timeout', 124)):
    result, case, fetches = call(label, mode=label, timeout='2' if label == 'timeout' else '30')
    check(label + ': transfer error or cancellation stays terminal without a success receipt',
          result.returncode == expected and not result.stdout and len(fetches) == 1)
    if label in ('controller-signal', 'timeout'):
        marker = case / 'descendant.pid'
        stopped = False
        if marker.exists():
            pid = int(marker.read_text())
            for _ in range(20):
                proc = Path('/proc') / str(pid) / 'stat'
                if not proc.exists() or proc.read_text().split(') ', 1)[1].startswith('Z'):
                    stopped = True
                    break
                time.sleep(0.05)
            if not stopped:
                os.kill(pid, signal.SIGKILL)
        check(label + ': owned fetch descendants stop before the operation returns', stopped)

for mode, expected in (('cancel', 143), ('slow', 124)):
    result, case, fetches = call('credential-' + mode, token=mode, timeout='2')
    check('credential-' + mode + ': credential interruption or deadline stops before any fetch',
          result.returncode == expected and not result.stdout and not fetches and
          (case / 'credentials.requested').exists())

for mode, expected in (('failure', 8), ('git-signal', 143), ('controller-signal', 143), ('timeout', 124)):
    result, case, fetches = call('sibling-' + mode, source=work / 'missing-sibling', tag='', mode=mode,
                                timeout='2' if mode == 'timeout' else '30')
    check('sibling-' + mode + ': root acquisition stops without receipt, retries or child requests',
          result.returncode == expected and not result.stdout and len(fetches) == 1 and fetches[0]['ref'] == sha)
    if mode in ('controller-signal', 'timeout'):
        marker = case / 'descendant.pid'
        stopped = False
        if marker.exists():
            pid = int(marker.read_text())
            for _ in range(20):
                process = subprocess.run(['ps', '-o', 'stat=', '-p', str(pid)], text=True, capture_output=True)
                state = process.stdout.strip()
                if not state or state.startswith('Z'):
                    stopped = True
                    break
                time.sleep(0.05)
            if not stopped:
                os.kill(pid, signal.SIGKILL)
        check('sibling-' + mode + ': supervised root fetch leaves no running descendant', stopped)

for mode, expected in (('cancel', 143), ('slow', 124)):
    result, case, fetches = call('sibling-credential-' + mode, source=work / 'missing-sibling', tag='',
                                token=mode, timeout='2')
    check('sibling-credential-' + mode + ': root credential resolution is terminal and bounded before transfer',
          result.returncode == expected and not result.stdout and not fetches and
          (case / 'credentials.requested').exists())

git(child, 'tag', 'fixture-pin', child_sha)
for mode in ('shallow-child', 'missing-ancestor'):
    original = work / mode
    git(work, 'clone', '-q', '--no-hardlinks', str(root), str(original))
    selected_child = original / 'vendor/library'
    if mode == 'shallow-child':
        git(work, 'clone', '-q', '--depth', '1', '--branch', 'fixture-pin',
            child.as_uri(), str(selected_child))
    else:
        git(work, 'clone', '-q', '--no-hardlinks', str(child), str(selected_child))
        ancestor = git(child, 'rev-parse', child_sha + '^')
        (selected_child / '.git/objects' / ancestor[:2] / ancestor[2:]).rename(work / 'retained-ancestor-object')
    git(work, 'clone', '-q', '--no-hardlinks', str(leaf), str(selected_child / 'nested/leaf'))
    original_bytes = capture(original)
    result, _, fetches = call(mode, source=original)
    check(mode + ': incomplete local ancestry is reacquired before private child mutation',
          result.returncode == 0 and [row['ref'] for row in fetches] == [child_sha, leaf_sha] and
          capture(original) == original_bytes)

remotes['https://github.com/owner/.github.git'] = str(root)
result, _, fetches = call('dot-prefixed-repository', source=work / 'missing-source', repository='owner/.github')
check('legitimate dot-prefixed GitHub repository names are accepted for remote source identity',
      result.returncode == 0 and fetches[0]['url'] == 'https://github.com/owner/.github.git')

result, _, fetches = call('root-git-signal', source=work / 'missing-source', mode='git-signal')
check('root fetch preserves cancellation and does not proceed to child acquisition',
      result.returncode == 143 and not result.stdout and len(fetches) == 1)
result, _, _ = call('retry-after-cancellation')
check('retry into a new private directory succeeds after failed and cancelled transfers', result.returncode == 0)
check('all negative cases preserve the original dirty developer source', capture(developer) == before)
print('Acquired submodules: checks=%d failures=%d' % (checks, failures), flush=True)
sys.exit(bool(failures))
PY
}

# Incomplete root repositories must choose the explicitly configured transport
# before creating a private copy, including ordinary Git traversal caches.
test_incomplete_root_sources() {
  python3 - "$SRC_DIR" "${DSR_TEST_GIT_OPS_MODULE:-$SRC_DIR/git_ops.sh}" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

modules, module = map(Path, sys.argv[1:])
work = Path(tempfile.mkdtemp(prefix='dsr-root-closure-'))
print('Retained root closure evidence: ' + str(work), flush=True)
real_git = shutil.which('git')
checks = failures = 0

def check(label, valid):
    global checks, failures
    checks += 1
    failures += not valid
    print(('PASS: ' if valid else 'FAIL: ') + label, flush=True)

def git(root, *args):
    environment = {key: value for key, value in os.environ.items() if not key.startswith('GIT_')}
    environment.update(GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=os.devnull, GIT_NO_LAZY_FETCH='1')
    return subprocess.check_output([real_git, '-c', 'user.name=DSR Fixture',
        '-c', 'user.email=fixture@example.invalid', '-c', 'commit.gpgsign=false',
        '-c', 'core.hooksPath=/dev/null', '-C', str(root), *args],
        env=environment, stderr=subprocess.PIPE).decode().strip()

remote = work / 'remote'
remote.mkdir()
git(remote, 'init', '-q', '-b', 'main')
(remote / 'payload').write_text('original ancestor\n')
git(remote, 'add', 'payload')
git(remote, 'commit', '-qm', 'ancestor')
ancestor = git(remote, 'rev-parse', 'HEAD')
historical_blob = git(remote, 'rev-parse', 'HEAD:payload')
(remote / 'payload').write_text('selected release\n')
git(remote, 'add', 'payload')
git(remote, 'commit', '-qm', 'release')
sha = git(remote, 'rev-parse', 'HEAD')
blob = git(remote, 'rev-parse', 'HEAD:payload')
tree = git(remote, 'rev-parse', 'HEAD^{tree}')
git(remote, 'tag', '-a', 'v1.2.3', '-m', 'release')
(remote / 'payload').write_text('unrelated later work\n')
git(remote, 'add', 'payload')
git(remote, 'commit', '-qm', 'later')
future_blob = git(remote, 'rev-parse', 'HEAD:payload')
git(remote, 'config', 'uploadpack.allowFilter', 'true')

adapter = work / 'bin'
adapter.mkdir()
(adapter / 'git').write_text('''#!/usr/bin/env python3
import json, os, signal, sys
args = sys.argv[1:]
if 'rev-list' in args:
    with open(os.environ['DSR_CLOSURE_PROBE_LOG'], 'a') as stream:
        stream.write(json.dumps({'disabled': 'protocol.allow=never' in args and
            'core.commitGraph=false' in args and os.environ.get('GIT_NO_LAZY_FETCH') == '1' and
            os.environ.get('GIT_GRAFT_FILE') == os.devnull}) + '\\n')
    if os.environ.get('DSR_CLOSURE_SIGNAL') == '1':
        os.kill(os.getpid(), signal.SIGTERM)
if 'fetch' in args:
    urls = [value for value in args if value.startswith('https://')]
    if urls != ['https://github.com/owner/tool.git']:
        sys.exit(77)
    with open(os.environ['DSR_CLOSURE_FETCH_LOG'], 'a') as stream:
        stream.write(json.dumps({'url': urls[0], 'ref': args[-1]}) + '\\n')
    args[args.index(urls[0])] = os.environ['DSR_CLOSURE_REMOTE']
    args = ['-c', 'protocol.file.allow=always', *args]
os.execv(os.environ['DSR_CLOSURE_GIT'], [os.environ['DSR_CLOSURE_GIT'], *args])
''')
(adapter / 'git').chmod(0o755)

def capture(root):
    return {str(path.relative_to(root)): hashlib.sha256(path.read_bytes()).hexdigest()
            for path in root.rglob('*') if path.is_file()}

def fixture(mode):
    root = work / mode
    if mode == 'promisor':
        git(work, 'clone', '-q', '--filter=blob:none', '--no-checkout', remote.as_uri(), str(root))
    else:
        git(work, 'clone', '-q', '--no-hardlinks', str(remote), str(root))
    if mode == 'commit-graph':
        git(root, 'commit-graph', 'write', '--reachable')
    if mode in ('grafted-complete', 'grafted-missing-parent'):
        (root / '.git/info/grafts').write_text(sha + '\n')
    missing = {'missing-blob': blob, 'missing-tree': tree, 'missing-parent': ancestor,
               'missing-history-blob': historical_blob, 'commit-graph': ancestor,
               'grafted-missing-parent': ancestor, 'unrelated-future-blob': future_blob}.get(mode)
    if missing:
        (root / '.git/objects' / missing[:2] / missing[2:]).rename(work / (mode + '-retained-object'))
    # Local configuration can never select an acquisition authority.
    git(root, 'config', 'remote.origin.url', 'https://must-not-fetch.invalid/source')
    return root

sequence = 0
def call(root, label, repository='owner/tool', tag='', cancel=False):
    global sequence
    sequence += 1
    case = work / ('case-%02d-' % sequence + label)
    case.mkdir()
    environment = dict(os.environ, PATH=str(adapter) + os.pathsep + os.environ['PATH'],
        DSR_CLOSURE_GIT=real_git, DSR_CLOSURE_REMOTE=str(remote),
        DSR_CLOSURE_FETCH_LOG=str(case / 'fetch.jsonl'), DSR_CLOSURE_PROBE_LOG=str(case / 'probe.jsonl'),
        DSR_CLOSURE_SIGNAL='1' if cancel else '0', DSR_CLOSURE_CREDENTIAL_LOG=str(case / 'credential.requested'))
    # If a complete graph or cancelled probe accidentally enters credential
    # discovery, it fails immediately and leaves independently observed evidence.
    program = '''source "$1/logging.sh"; source "$2"; shift 2
_gh_resolve_token() { printf requested > "$DSR_CLOSURE_CREDENTIAL_LOG"; return 143; }
"$@"
'''
    if label.startswith('recover-'):
        program = 'source "$1/logging.sh"; source "$2"; shift 2; "$@"'
    before = capture(root)
    result = subprocess.run(['bash', '-c', program, '_', str(modules), str(module),
        'git_ops_materialize_source', str(root), sha, str(case / 'private'), tag, repository],
        text=True, capture_output=True, env=environment, timeout=20)
    (case / 'stdout').write_text(result.stdout)
    (case / 'stderr').write_text(result.stderr)
    rows = lambda name: [json.loads(line) for line in (case / name).read_text().splitlines()] if (case / name).exists() else []
    return result, case, rows('fetch.jsonl'), rows('probe.jsonl'), capture(root) == before

for mode in ('complete', 'grafted-complete', 'unrelated-future-blob'):
    original = fixture(mode)
    result, case, fetches, probes, unchanged = call(original, mode)
    check(mode + ': actual selected history remains offline and leaves the developer repository unchanged',
          result.returncode == 0 and not fetches and unchanged and
          not (case / 'credential.requested').exists() and
          json.loads(result.stdout)['transport'] == 'local-objects' and
          git(case / 'private', 'rev-list', '--count', sha) == '2')
    check(mode + ': object closure ignores network, lazy fetch, graft and commit-graph inputs',
          probes == [{'disabled': True}])

sources = {}
for mode in ('missing-blob', 'missing-tree', 'missing-parent', 'missing-history-blob',
             'commit-graph', 'grafted-missing-parent', 'promisor'):
    original = sources[mode] = fixture(mode)
    result, case, fetches, probes, unchanged = call(original, 'recover-' + mode)
    check(mode + ': incomplete local object closure reacquires only the configured exact commit',
          result.returncode == 0 and fetches == [{'url': 'https://github.com/owner/tool.git', 'ref': sha}] and
          unchanged and json.loads(result.stdout)['transport'] == 'github' and
          (case / 'private/payload').read_text() == 'selected release\n' and
          git(case / 'private', 'rev-list', '--count', sha) == '2' and
          git(case / 'private', 'rev-parse', '--is-shallow-repository') == 'false')
    check(mode + ': recovery is selected by the isolated closure probe before copying', probes == [{'disabled': True}])

result, case, fetches, _, unchanged = call(sources['missing-blob'], 'without-repository', repository='')
check('incomplete local root without a repository refuses before credentials, private state or network',
      result.returncode == 4 and not result.stdout and not fetches and unchanged and
      not (case / 'private').exists() and not (case / 'credential.requested').exists())
result, case, fetches, _, unchanged = call(sources['missing-tree'], 'recover-tagged', tag='v1.2.3')
check('incomplete tagged root retains the selected release tag verification and exact pin',
      result.returncode == 0 and unchanged and fetches == [{'url': 'https://github.com/owner/tool.git',
      'ref': 'refs/tags/v1.2.3:refs/tags/v1.2.3'}] and
      git(case / 'private', 'rev-parse', 'refs/tags/v1.2.3^{commit}') == sha)
result, case, fetches, probes, unchanged = call(work / 'complete', 'cancelled-probe', cancel=True)
check('closure probe cancellation returns its signal before credentials, private state or network',
      result.returncode == 143 and not result.stdout and not fetches and unchanged and
      probes == [{'disabled': True}] and not (case / 'private').exists() and
      not (case / 'credential.requested').exists())
print('Root object closure: checks=%d failures=%d' % (checks, failures), flush=True)
sys.exit(bool(failures))
PY
}

if [[ "${1:-}" == --root-closure-tests ]]; then
  test_incomplete_root_sources
  exit $?
fi

if [[ "${1:-}" == --acquired-source-tests ]]; then
  test_acquired_submodules
  exit $?
fi

if [[ "${1:-}" == --materialized-source-tests ]]; then
  test_materialized_submodules
  exit $?
fi

# Test state
TEMP_DIR=""
TEST_REPO=""
TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0

# Initialize logging silently
log_init 2>/dev/null || true

# ============================================================================
# Test Infrastructure
# ============================================================================

setup() {
  TEMP_DIR=$(mktemp -d)
  TEST_REPO="$TEMP_DIR/test-repo"

  # Create a test repository
  mkdir -p "$TEST_REPO"
  git -C "$TEST_REPO" init --quiet --initial-branch=main
  git -C "$TEST_REPO" config user.email "test@example.com"
  git -C "$TEST_REPO" config user.name "Test User"

  # Create initial commit
  echo "initial content" > "$TEST_REPO/file.txt"
  git -C "$TEST_REPO" add file.txt
  git -C "$TEST_REPO" commit --quiet -m "Initial commit"

  # Create a tag
  git -C "$TEST_REPO" tag v1.0.0

  # Create another commit and tag
  echo "version 1.1" >> "$TEST_REPO/file.txt"
  git -C "$TEST_REPO" add file.txt
  git -C "$TEST_REPO" commit --quiet -m "Version 1.1"
  git -C "$TEST_REPO" tag -a v1.1.0 -m "Release v1.1.0"

  # Create a branch
  git -C "$TEST_REPO" checkout -b feature-branch --quiet
  echo "feature work" >> "$TEST_REPO/file.txt"
  git -C "$TEST_REPO" add file.txt
  git -C "$TEST_REPO" commit --quiet -m "Feature work"

  # Return to main branch
  git -C "$TEST_REPO" checkout main --quiet
}

teardown() {
  if [[ -n "$TEMP_DIR" && -d "$TEMP_DIR" ]]; then
    rm -rf "$TEMP_DIR"
  fi
}

assert_equals() {
  local expected="$1"
  local actual="$2"
  local msg="${3:-assertion failed}"

  if [[ "$expected" != "$actual" ]]; then
    echo "  FAIL: $msg"
    echo "    Expected: $expected"
    echo "    Actual:   $actual"
    return 1
  fi
  return 0
}

assert_true() {
  local condition="$1"
  local msg="${2:-expected true}"

  if ! eval "$condition"; then
    echo "  FAIL: $msg"
    return 1
  fi
  return 0
}

assert_false() {
  local condition="$1"
  local msg="${2:-expected false}"

  if eval "$condition"; then
    echo "  FAIL: $msg"
    return 1
  fi
  return 0
}

run_test() {
  local test_name="$1"
  local test_func="$2"

  ((TESTS_RUN++))
  echo -n "  $test_name... "

  if $test_func 2>/dev/null; then
    echo "OK"
    ((TESTS_PASSED++))
  else
    echo "FAILED"
    ((TESTS_FAILED++))
  fi
}

# ============================================================================
# Tests: Ref Resolution
# ============================================================================

test_resolve_tag() {
  local sha
  sha=$(git_ops_resolve_ref "$TEST_REPO" "v1.0.0")
  [[ -n "$sha" ]] && [[ ${#sha} -eq 40 ]]
}

test_resolve_annotated_tag() {
  local sha
  sha=$(git_ops_resolve_ref "$TEST_REPO" "v1.1.0")
  [[ -n "$sha" ]] && [[ ${#sha} -eq 40 ]]
}

test_resolve_branch() {
  local sha
  sha=$(git_ops_resolve_ref "$TEST_REPO" "feature-branch")
  [[ -n "$sha" ]] && [[ ${#sha} -eq 40 ]]
}

test_resolve_sha() {
  local head_sha short_sha resolved
  head_sha=$(git -C "$TEST_REPO" rev-parse HEAD)
  short_sha="${head_sha:0:12}"
  resolved=$(git_ops_resolve_ref "$TEST_REPO" "$short_sha")
  [[ "$resolved" == "$head_sha" ]]
}

test_resolve_invalid_ref() {
  ! git_ops_resolve_ref "$TEST_REPO" "nonexistent-ref" 2>/dev/null
}

test_version_to_tag() {
  local tag
  tag=$(git_ops_version_to_tag "1.2.3")
  assert_equals "v1.2.3" "$tag" "Should add v prefix"

  tag=$(git_ops_version_to_tag "v1.2.3")
  assert_equals "v1.2.3" "$tag" "Should not double v prefix"
}

# ============================================================================
# Tests: Dirty Tree Detection
# ============================================================================

test_clean_repo_not_dirty() {
  ! git_ops_is_dirty "$TEST_REPO"
}

test_modified_file_is_dirty() {
  echo "modified" >> "$TEST_REPO/file.txt"
  git_ops_is_dirty "$TEST_REPO"
  local result=$?
  git -C "$TEST_REPO" checkout -- file.txt 2>/dev/null  # Cleanup
  [[ $result -eq 0 ]]
}

test_staged_file_is_dirty() {
  echo "new content" >> "$TEST_REPO/file.txt"
  git -C "$TEST_REPO" add file.txt
  git_ops_is_dirty "$TEST_REPO"
  local result=$?
  git -C "$TEST_REPO" reset HEAD -- file.txt 2>/dev/null
  git -C "$TEST_REPO" checkout -- file.txt 2>/dev/null
  [[ $result -eq 0 ]]
}

test_untracked_file_detection() {
  echo "untracked" > "$TEST_REPO/untracked.txt"
  git_ops_has_untracked "$TEST_REPO"
  local result=$?
  rm -f "$TEST_REPO/untracked.txt"
  [[ $result -eq 0 ]]
}

test_commit_tree_stat_identical_not_dirty() {
  local tree commit
  tree=$(git -C "$TEST_REPO" write-tree)
  commit=$(git -C "$TEST_REPO" commit-tree "$tree" -p HEAD -m "Commit tree test")
  git -C "$TEST_REPO" update-ref HEAD "$commit"
  sleep 1
  touch "$TEST_REPO/file.txt"
  ! git_ops_is_dirty "$TEST_REPO"
}

test_read_tree_content_identical_not_dirty() {
  git -C "$TEST_REPO" read-tree HEAD
  ! git_ops_is_dirty "$TEST_REPO"
}

test_dirty_status_clean() {
  local status
  status=$(git_ops_dirty_status "$TEST_REPO")
  assert_equals "clean" "$status"
}

test_dirty_status_modified() {
  echo "modified" >> "$TEST_REPO/file.txt"
  local status
  status=$(git_ops_dirty_status "$TEST_REPO")
  git -C "$TEST_REPO" checkout -- file.txt 2>/dev/null
  assert_equals "modified" "$status"
}

test_dirty_status_untracked() {
  echo "untracked" > "$TEST_REPO/new.txt"
  local status
  status=$(git_ops_dirty_status "$TEST_REPO")
  rm -f "$TEST_REPO/new.txt"
  assert_equals "untracked" "$status"
}

test_dirty_status_both() {
  echo "modified" >> "$TEST_REPO/file.txt"
  echo "untracked" > "$TEST_REPO/new.txt"
  local status
  status=$(git_ops_dirty_status "$TEST_REPO")
  git -C "$TEST_REPO" checkout -- file.txt 2>/dev/null
  rm -f "$TEST_REPO/new.txt"
  assert_equals "modified+untracked" "$status"
}

# ============================================================================
# Tests: Tag Operations
# ============================================================================

test_tag_exists() {
  git_ops_tag_exists "$TEST_REPO" "v1.0.0"
}

test_tag_not_exists() {
  ! git_ops_tag_exists "$TEST_REPO" "v9.9.9"
}

test_tag_sha() {
  local sha
  sha=$(git_ops_tag_sha "$TEST_REPO" "v1.0.0")
  [[ -n "$sha" ]] && [[ ${#sha} -eq 40 ]]
}

test_annotated_tag_sha() {
  local sha
  sha=$(git_ops_tag_sha "$TEST_REPO" "v1.1.0")
  [[ -n "$sha" ]] && [[ ${#sha} -eq 40 ]]
}

test_tag_sha_requires_literal_ref() {
  local shadow=refs/refs/tags/missing-release status=0
  git -C "$TEST_REPO" update-ref "$shadow" HEAD || return 1
  if git_ops_tag_sha "$TEST_REPO" missing-release >/dev/null 2>&1 ||
     git_ops_tag_sha "$TEST_REPO" 'v1.0.0^{}' >/dev/null 2>&1; then
    status=1
  fi
  git -C "$TEST_REPO" update-ref -d "$shadow" || return 1
  return "$status"
}

test_list_tags() {
  local tags
  tags=$(git_ops_list_tags "$TEST_REPO")
  [[ "$tags" == *"v1.0.0"* ]] && [[ "$tags" == *"v1.1.0"* ]]
}

test_list_tags_pattern() {
  local tags
  tags=$(git_ops_list_tags "$TEST_REPO" "v1.0*")
  [[ "$tags" == *"v1.0.0"* ]] && [[ "$tags" != *"v1.1.0"* ]]
}

# ============================================================================
# Tests: Branch Operations
# ============================================================================

test_current_branch() {
  local branch
  branch=$(git_ops_current_branch "$TEST_REPO")
  [[ "$branch" == "main" ]]
}

test_head_sha() {
  local sha
  sha=$(git_ops_head_sha "$TEST_REPO")
  [[ -n "$sha" ]] && [[ ${#sha} -eq 40 ]]
}

# ============================================================================
# Tests: Build Info
# ============================================================================

test_get_build_info_tag() {
  local info
  info=$(git_ops_get_build_info "$TEST_REPO" "v1.0.0")
  echo "$info" | jq -e '.git_sha' >/dev/null
  echo "$info" | jq -e '.ref_type == "tag"' >/dev/null
}

test_get_build_info_sha() {
  local head_sha info
  head_sha=$(git -C "$TEST_REPO" rev-parse HEAD)
  info=$(git_ops_get_build_info "$TEST_REPO" "$head_sha")
  echo "$info" | jq -e '.ref_type == "commit"' >/dev/null
}

test_get_build_info_dirty_fails() {
  echo "modified" >> "$TEST_REPO/file.txt"
  local result
  git_ops_get_build_info "$TEST_REPO" "v1.0.0" 2>/dev/null
  result=$?
  git -C "$TEST_REPO" checkout -- file.txt 2>/dev/null
  [[ $result -ne 0 ]]
}

test_get_build_info_allow_dirty() {
  echo "modified" >> "$TEST_REPO/file.txt"
  local info
  info=$(git_ops_get_build_info "$TEST_REPO" "v1.0.0" "--allow-dirty")
  local result=$?
  git -C "$TEST_REPO" checkout -- file.txt 2>/dev/null
  [[ $result -eq 0 ]] && echo "$info" | jq -e '.dirty_status == "modified"' >/dev/null
}

# ============================================================================
# Tests: Validation
# ============================================================================

test_validate_for_build_success() {
  git_ops_validate_for_build "$TEST_REPO" "v1.0.0" 2>/dev/null
}

test_validate_for_build_missing_tag() {
  ! git_ops_validate_for_build "$TEST_REPO" "v9.9.9" 2>/dev/null
}

test_validate_for_build_dirty() {
  echo "modified" >> "$TEST_REPO/file.txt"
  local result
  git_ops_validate_for_build "$TEST_REPO" "v1.0.0" 2>/dev/null
  result=$?
  git -C "$TEST_REPO" checkout -- file.txt 2>/dev/null
  [[ $result -ne 0 ]]
}

test_validate_for_build_allow_dirty() {
  echo "modified" >> "$TEST_REPO/file.txt"
  git_ops_validate_for_build "$TEST_REPO" "v1.0.0" "--allow-dirty" 2>/dev/null
  local result=$?
  git -C "$TEST_REPO" checkout -- file.txt 2>/dev/null
  [[ $result -eq 0 ]]
}

# ============================================================================
# Main Test Runner
# ============================================================================

main() {
  echo "=== git_ops.sh Tests ==="
  echo ""

  setup

  echo "Ref Resolution:"
  run_test "resolve_tag" test_resolve_tag
  run_test "resolve_annotated_tag" test_resolve_annotated_tag
  run_test "resolve_branch" test_resolve_branch
  run_test "resolve_sha" test_resolve_sha
  run_test "resolve_invalid_ref" test_resolve_invalid_ref
  run_test "version_to_tag" test_version_to_tag

  echo ""
  echo "Dirty Tree Detection:"
  run_test "clean_repo_not_dirty" test_clean_repo_not_dirty
  run_test "modified_file_is_dirty" test_modified_file_is_dirty
  run_test "staged_file_is_dirty" test_staged_file_is_dirty
  run_test "untracked_file_detection" test_untracked_file_detection
  run_test "commit_tree_stat_identical_not_dirty" test_commit_tree_stat_identical_not_dirty
  run_test "read_tree_content_identical_not_dirty" test_read_tree_content_identical_not_dirty
  run_test "dirty_status_clean" test_dirty_status_clean
  run_test "dirty_status_modified" test_dirty_status_modified
  run_test "dirty_status_untracked" test_dirty_status_untracked
  run_test "dirty_status_both" test_dirty_status_both

  echo ""
  echo "Tag Operations:"
  run_test "tag_exists" test_tag_exists
  run_test "tag_not_exists" test_tag_not_exists
  run_test "tag_sha" test_tag_sha
  run_test "annotated_tag_sha" test_annotated_tag_sha
  run_test "tag_sha_requires_literal_ref" test_tag_sha_requires_literal_ref
  run_test "list_tags" test_list_tags
  run_test "list_tags_pattern" test_list_tags_pattern

  echo ""
  echo "Branch Operations:"
  run_test "current_branch" test_current_branch
  run_test "head_sha" test_head_sha

  echo ""
  echo "Build Info:"
  run_test "get_build_info_tag" test_get_build_info_tag
  run_test "get_build_info_sha" test_get_build_info_sha
  run_test "get_build_info_dirty_fails" test_get_build_info_dirty_fails
  run_test "get_build_info_allow_dirty" test_get_build_info_allow_dirty

  echo ""
  echo "Validation:"
  run_test "validate_for_build_success" test_validate_for_build_success
  run_test "validate_for_build_missing_tag" test_validate_for_build_missing_tag
  run_test "validate_for_build_dirty" test_validate_for_build_dirty
  run_test "validate_for_build_allow_dirty" test_validate_for_build_allow_dirty

  echo ""
  run_test "materialized_submodules" test_materialized_submodules
  run_test "acquired_submodules" test_acquired_submodules
  run_test "incomplete_root_sources" test_incomplete_root_sources

  teardown

  echo ""
  echo "=== Results ==="
  echo "Tests run:    $TESTS_RUN"
  echo "Tests passed: $TESTS_PASSED"
  echo "Tests failed: $TESTS_FAILED"

  if [[ $TESTS_FAILED -gt 0 ]]; then
    exit 1
  fi
  exit 0
}

main "$@"
