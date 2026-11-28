#!/usr/bin/env bash
# Genuine Go cross-compiled payloads and Git tags, with explicit native-state
# envelopes. No network, release writes, SSH or source/receipt validator mocks.
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P) || exit 1
command -v python3 >/dev/null && command -v go >/dev/null && command -v git >/dev/null && command -v jq >/dev/null || {
    printf 'SKIP: native recovery integration requires Python 3, Go, Git and jq\n' >&2
    exit 77
}
python3 -I - "$ROOT" <<'PY'
import copy
import datetime
import hashlib
import gzip
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import uuid
import zipfile

root = Path(sys.argv[1])
module = Path(os.environ.get('DSR_NATIVE_RECOVERY_TEST_MODULE', str(root / 'src/release_recover_native.sh')))
source_inputs_only = os.environ.get('DSR_RECOVERY_SOURCE_INPUTS_ONLY') == '1'
public_cli_only = os.environ.get('DSR_RECOVERY_PUBLIC_CLI_ONLY') == '1'
work = Path(tempfile.mkdtemp(prefix='dsr-native-recovery-')).resolve(strict=True)
print('Evidence directory: ' + str(work), flush=True)
source, assets, states = work / 'source', work / 'artifacts', work / 'states'
for directory in (source, assets, states):
    directory.mkdir()
passed = failed = 0


def check(label, condition):
    global passed, failed
    if condition:
        passed += 1
        print('PASS ' + label, flush=True)
    else:
        failed += 1
        print('FAIL ' + label, file=sys.stderr, flush=True)


def run(command, **kwargs):
    return subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True, **kwargs).stdout


def git(*arguments):
    return run(['git', '-C', str(source), *arguments]).decode().strip()


def encoded(value):
    return (json.dumps(value, sort_keys=True, separators=(',', ':')) + '\n').encode()


def sha(data):
    return hashlib.sha256(data).hexdigest()


git('init', '-q', '-b', 'main')
git('config', 'user.name', 'DSR recovery test')
git('config', 'user.email', 'recovery@example.invalid')
git('config', 'commit.gpgsign', 'false')
git('remote', 'add', 'origin', 'https://github.com/owner/demo.git')
(source / 'main.go').write_text('package main\nimport("fmt";"runtime")\nfunc main(){fmt.Println(runtime.GOOS+"/"+runtime.GOARCH)}\n')
git('add', 'main.go')
git('commit', '-qm', 'genuine cross-compiled recovery fixture')
commit = git('rev-parse', 'HEAD')
git('tag', 'v1.2.3')
platforms = ['linux/amd64', 'linux/arm64', 'darwin/amd64', 'darwin/arm64',
             'windows/amd64', 'windows/arm64', 'windows/386']
native_platform = '/'.join(run(['go', 'env', 'GOHOSTOS', 'GOHOSTARCH']).decode().split())
assert native_platform in platforms, 'No runnable fixture for host: ' + native_platform
if public_cli_only:
    platforms = [native_platform]
elif source_inputs_only:
    platforms = [native_platform, next(p for p in platforms if p != native_platform)]


def native_output(release_root, release_manifest):
    artifacts = [a for a in release_manifest['artifacts']
                 if a['target'] == native_platform and a['archive_format'] == 'binary']
    assert len(artifacts) == 1, 'Expected one raw executable for ' + native_platform
    return run([str(release_root / 'artifacts' / artifacts[0]['name'])]).decode().strip()


state = dict(tool='demo', version='1.2.3', run_id=str(uuid.uuid4()), status='failed',
             git_sha=commit, git_ref='refs/tags/v1.2.3', targets=platforms, target_statuses={},
             context=dict(build_purpose='release', publishable=True, build_tasks=[],
                          target_hosts={p: 'cross-host' for p in platforms}))
environment = os.environ.copy()
environment.update(CGO_ENABLED='0', GOENV='off', GOTOOLCHAIN='local', GOPROXY='off',
                   GOSUMDB='off', GO111MODULE='off',
                   GOCACHE=os.environ.get('DSR_RECOVERY_TEST_GOCACHE', str(work / 'go-cache')))
built_workers = {}
for platform in (platforms if (public_cli_only or source_inputs_only) else [*platforms, 'linux/armv7', 'freebsd/amd64']):
    operating_system, architecture = platform.split('/')
    directory = assets / platform.replace('/', '-')
    directory.mkdir()
    binary = directory / ('demo.exe' if operating_system == 'windows' else 'demo')
    env = dict(environment, GOOS=operating_system, GOARCH='arm' if architecture == 'armv7' else architecture)
    if architecture == 'armv7':
        env['GOARM'] = '7'
    print('Compiling genuine Go payload: ' + platform, flush=True)
    run(['go', 'build', '-trimpath', '-o', str(binary), str(source / 'main.go')], env=env, timeout=180)
    binary.chmod(0o600 if operating_system == 'windows' else 0o700)
    info = binary.stat()
    receipt = dict(path=str(binary), sha256=sha(binary.read_bytes()), size_bytes=info.st_size,
                   identity='gnu:%d:%d' % (info.st_dev, info.st_ino))
    task = dict(key=platform, platform=platform, target_triple='', method='native')
    result = dict(tool='demo', platform=platform, host='cross-host', task_key=platform, target_triple=None,
        status='success', exit_code=0, method='native', build_purpose='release', publishable=True,
        artifact_path=str(binary), artifact_paths=[str(binary)], additional_artifacts=[], resume_artifacts=[receipt],
        build_influence_env={'GOOS': operating_system, 'GOARCH': env['GOARCH']}, cargo_isolation=None)
    if architecture == 'armv7':
        result['build_influence_env']['GOARM'] = '7'
    saved = dict(status='completed', host='cross-host', result=result,
                 updated_at=datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'))
    built_workers[platform] = dict(task=task, saved=saved)
    if platform in platforms:
        state['context']['build_tasks'].append(task)
        state['target_statuses'][platform] = saved

counter = 0


def invoke(value=None, arguments=None, raw=None, output=None, expected_hash=None, module_override=None, env=None):
    global counter
    counter += 1
    selected_state = states / ('state-%d.json' % counter)
    data = encoded(state if value is None else value) if raw is None else raw
    selected_state.write_bytes(data)
    output = work / ('recovered-%d' % counter) if output is None else output
    command = ['bash', str(module_override or module), '--state', str(selected_state), '--state-sha256', expected_hash or sha(data),
               '--source-repo', str(source), '--repo', 'owner/demo', '--tag', 'v1.2.3', '--sha', commit,
               '--artifacts-root', str(assets), '--output-dir', str(output)]
    command += arguments or []
    result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60, env=env)
    (work / ('run-%d.stdout' % counter)).write_bytes(result.stdout)
    (work / ('run-%d.stderr' % counter)).write_bytes(result.stderr)
    try:
        response = json.loads(result.stdout)
    except (ValueError, UnicodeError):
        response = {}
    return result.returncode, response, output, selected_state


def snapshot_tree(directory):
    snapshot = {}
    for item in [directory, *sorted(directory.rglob('*'))]:
        info = item.lstat()
        snapshot[str(item.relative_to(directory))] = (
            info.st_dev, info.st_ino, info.st_mode, info.st_nlink, info.st_size,
            info.st_mtime_ns, info.st_ctime_ns,
            sha(item.read_bytes()) if item.is_file() and not item.is_symlink() else None)
    return snapshot


def source_input_cases():
    # Generate the binding from the actual source bytes/Git context with the
    # production inventory helper. Only the completed-worker envelope is a
    # fixture, just as in the rest of this real-executable recovery suite.
    projection = work / 'source-projection'
    projection.mkdir()
    shutil.copytree(source, projection / 'source', ignore=shutil.ignore_patterns('.git'))
    context = json.loads(run(['bash', '-c',
        'source "$1/src/git_ops.sh" || exit; git_ops_export_build_context "$2" "$3"',
        '_', str(root), str(source), str(work / 'source-context')]))
    contexts = encoded([dict(relative_path='source', context=context)]).decode()
    inputs = json.loads(run(['bash', '-c',
        'source "$1/src/act_runner.sh" || exit; _act_ordinary_source_inputs "$2" "$3"',
        '_', str(root), str(projection), contexts]))
    bound = copy.deepcopy(state)
    bound['context']['source_sync'] = dict(staged_ordinary=True, source_inputs=inputs)
    for saved in bound['target_statuses'].values():
        saved['result']['source_sync'] = dict(status='success', source_inputs=copy.deepcopy(inputs))
    before_assets = snapshot_tree(assets)
    status, response, destination, original_state = invoke(bound)
    check('matching original source bindings admit the complete native release',
          status == 0 and response.get('source_inputs') == inputs)
    if status:
        print((work / ('run-%d.stderr' % counter)).read_text(), file=sys.stderr)
        return
    release = destination / 'release'
    manifest = json.loads((release / 'build-manifest.json').read_bytes())
    check('recovered manifest retains the original producer source-input summary',
          manifest['recovery_evidence'].get('source_inputs') == inputs)
    check('retained source binding does not claim fresh or strict source authentication',
          manifest['recovery_evidence']['source_verification'] == 'tag-identity-only' and
          response.get('strict_source_verified') is False and response.get('dependency_pins_verified') is False)
    check('bound recovery retains every original checkpoint and executable byte',
          (release / 'inputs/state.json').read_bytes() == original_state.read_bytes() == encoded(bound) and
          snapshot_tree(assets) == before_assets)
    check('bound recovered host executable still runs', native_output(release, manifest) == native_platform)
    before_output = snapshot_tree(destination)
    status, repeated, _, _ = invoke(bound, output=destination, arguments=['--resume'])
    check('bound completed resume preserves original evidence and output identities',
          status == 0 and repeated == response and snapshot_tree(destination) == before_output)
    status, planned, _, _ = invoke(bound, output=destination, arguments=['--resume', '--dry-run'])
    check('bound completed dry-run preserves evidence and reports original binding',
          status == 0 and planned.get('source_inputs') == inputs and snapshot_tree(destination) == before_output)
    status, planned, planned_path, _ = invoke(bound, arguments=['--dry-run'])
    check('fresh bound dry-run validates the complete binding without output',
          status == 0 and planned.get('source_inputs') == inputs and not planned_path.exists())
    status, legacy, legacy_path, _ = invoke(arguments=['--dry-run'])
    check('explicit legacy tag-only recovery remains distinguishable and supported',
          status == 0 and 'source_inputs' not in legacy and not legacy_path.exists())

    other = platforms[-1]
    invalid = []

    def changed(label, mutation):
        candidate = copy.deepcopy(bound)
        mutation(candidate)
        invalid.append((label, candidate))

    def receipt(candidate, target=other):
        return candidate['target_statuses'][target]['result']['source_sync']

    changed('one worker built from different selected source bytes',
            lambda s: receipt(s)['source_inputs'].update(sha256='0' * 64))
    changed('one worker drops its source receipt',
            lambda s: s['target_statuses'][other]['result'].pop('source_sync'))
    changed('one worker drops only its source binding', lambda s: receipt(s).pop('source_inputs'))
    changed('a checkpoint cannot discard worker source evidence', lambda s: s['context'].pop('source_sync'))
    changed('old staged checkpoints cannot invent missing source bindings',
            lambda s: s['context']['source_sync'].pop('source_inputs'))
    changed('an unstaged checkpoint cannot downgrade bound workers',
            lambda s: s['context']['source_sync'].update(staged_ordinary=False))
    changed('a worker cannot contradict staged source provenance',
            lambda s: receipt(s).update(staged_ordinary=False))
    changed('numeric staging flags are not booleans',
            lambda s: s['context']['source_sync'].update(staged_ordinary=1))
    changed('null worker bindings do not select legacy admission',
            lambda s: receipt(s).update(source_inputs=None))
    changed('null checkpoint bindings do not select legacy admission',
            lambda s: s['context']['source_sync'].update(source_inputs=None))
    changed('unknown source-input fields are refused',
            lambda s: receipt(s)['source_inputs'].update(unbound=True))
    changed('boolean worker schema versions cannot equal integer versions',
            lambda s: receipt(s)['source_inputs'].update(schema_version=True))
    changed('floating-point worker schema versions cannot equal integer versions',
            lambda s: receipt(s)['source_inputs'].update(schema_version=1.0))
    changed('floating-point worker byte counts cannot equal integer counts',
            lambda s: receipt(s)['source_inputs'].update(bytes=float(inputs['bytes'])))
    changed('boolean worker counts cannot equal integer counts',
            lambda s: receipt(s)['source_inputs'].update(directories=True))
    changed('checkpoint source-input types are independently validated',
            lambda s: s['context']['source_sync']['source_inputs'].update(schema_version=True))
    changed('source roots cannot escape the selected namespace',
            lambda s: receipt(s)['source_inputs'].update(roots=['../foreign', 'source']))
    changed('different worker input inventories cannot share a release',
            lambda s: receipt(s)['source_inputs'].update(files=inputs['files'] + 1))
    for label, candidate in invalid:
        for flags in ([], ['--dry-run']):
            status, value, rejected, saved_state = invoke(candidate, arguments=flags)
            check(label + (' (dry-run)' if flags else ''),
                  status == 4 and value.get('status') == 'error' and
                  'source' in value.get('error', '') and not rejected.exists() and
                  saved_state.read_bytes() == encoded(candidate))
    check('all source-binding refusals preserve original executable identities',
          snapshot_tree(assets) == before_assets)

    # Even a self-consistent edited manifest/result pair cannot erase the
    # binding selected from the original checkpoint on completed resume.
    manifest_path, result_path = release / 'build-manifest.json', release / 'result.json'
    manifest_bytes, result_bytes = manifest_path.read_bytes(), result_path.read_bytes()
    stripped = json.loads(manifest_bytes)
    stripped['recovery_evidence'].pop('source_inputs', None)
    manifest_path.write_bytes(encoded(stripped))
    stripped_result = json.loads(result_bytes)
    stripped_result.pop('source_inputs', None)
    stripped_result['manifest_sha256'] = sha(manifest_path.read_bytes())
    result_path.write_bytes(encoded(stripped_result))
    tampered = snapshot_tree(destination)
    status, value, _, _ = invoke(bound, output=destination, arguments=['--resume'])
    check('completed resume cannot erase the original source binding',
          status != 0 and value.get('status') == 'error' and snapshot_tree(destination) == tampered)
    manifest_path.write_bytes(manifest_bytes)
    result_path.write_bytes(result_bytes)


def public_cli_cases():
    # Use the identical independently selected checkpoint for every attempt.
    # A deliberately aliased inherited log must not write into producer state.
    checkpoint = states / 'cli.json'
    checkpoint.write_bytes(encoded(state))
    pin = sha(checkpoint.read_bytes())
    destination = work / 'public-recovery'
    env = dict(os.environ, LOG_FILE=str(checkpoint), DSR_STATE_DIR=str(work / 'cli-state'),
               DSR_CONFIG_DIR=str(work / 'cli-config'), DSR_CACHE_DIR=str(work / 'cli-cache'))
    args = ['--state', str(checkpoint), '--state-sha256', pin, '--source-repo', str(source),
            '--repo', 'owner/demo', '--tag', 'v1.2.3', '--sha', commit, '--artifacts-root',
            str(assets), '--output-dir', str(destination), '--jobs', '2']

    def call(options):
        proc = subprocess.run([str(root / 'dsr'), 'release', 'recover-native', *options],
                              env=env, capture_output=True, timeout=60)
        return proc.returncode, json.loads(proc.stdout)

    code, envelope = call(['--json', '--help'])
    check('recovery help comes from the public command', code == 0 and
          envelope['command'] == 'release-recover-native' and
          'dsr release recover-native' in envelope['details']['help'])
    code, envelope = call([*args, '--dry-run', '--json'])
    check('public plan validates all targets without creating output', code == 0 and
          envelope['details']['status'] == 'planned' and
          envelope['details']['recovered_targets'] == len(platforms) and not destination.exists())
    wrong = args.copy()
    wrong[wrong.index(pin)] = '0' * 64
    code, envelope = call([*wrong, '--json'])
    check('public recovery rejects a mismatched state pin before output', code == 7 and
          envelope['exit_code'] == envelope['details']['exit_code'] == 7 and not destination.exists())

    # Notify the exact command PID when its real recovery engine reaches the
    # Git boundary, independent of the caller's shell or process-group policy.
    route = work / 'recovery-cli-bin'
    route.mkdir()
    real_git = shutil.which('git')
    wrapper = route / 'git'
    wrapper.write_text('#!/bin/sh\nif [ "$1" = -c ] && [ "$2" = core.hooksPath=/dev/null ]; then\n'
                       '  printf "%s\\n" "$PPID" > "$RECOVERY_PID_FILE"\n'
                       '  kill -TERM "$PPID"\nfi\nexec "$RECOVERY_REAL_GIT" "$@"\n')
    wrapper.chmod(0o700)
    pid_file = work / 'recovery-cli-parent'
    stopped = subprocess.Popen([str(root / 'dsr'), '--json', 'release', 'recover-native', *args],
                               env=dict(env, PATH=str(route) + os.pathsep + env['PATH'],
                                        RECOVERY_REAL_GIT=real_git, RECOVERY_PID_FILE=str(pid_file)),
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    out, _ = stopped.communicate(timeout=60)
    check('the public PID owns recovery and reports interruption before output',
          stopped.returncode == 5 and int(pid_file.read_text()) == stopped.pid and
          json.loads(out)['details']['exit_code'] == 5 and not destination.exists())
    code, receipt = call(args)
    manifest = json.loads(Path(receipt['manifest']).read_bytes()) if code == 0 else {}
    check('public recovery produces the verified manifest and runnable host artifact', code == 0 and
          receipt['state_sha256'] == pin and receipt['manifest_sha256'] == sha(Path(receipt['manifest']).read_bytes()) and
          native_output(destination / 'release', manifest) == native_platform)
    retained = snapshot_tree(destination)
    code, envelope = call([*args, '--resume', '--json'])
    check('public resume returns the original receipt and preserves recovered files', code == 0 and
          envelope['details'] == receipt and snapshot_tree(destination) == retained and
          sha(checkpoint.read_bytes()) == pin)


if not source_inputs_only:
    public_cli_cases()
if public_cli_only:
    print('Public native recovery: %d passed, %d failed; evidence: %s' % (passed, failed, work), flush=True)
    raise SystemExit(1 if failed else 0)
source_input_cases()
if source_inputs_only:
    print('Native recovery source inputs: %d passed, %d failed; evidence: %s' % (passed, failed, work), flush=True)
    raise SystemExit(1 if failed else 0)

status, response, output, selected_state = invoke()
check('seven completed native targets recover after failed coordinator packaging', status == 0 and response.get('recovered_targets') == 7)
if status:
    print((work / ('run-%d.stderr' % counter)).read_text(), file=sys.stderr)
    raise SystemExit(1)
release = output / 'release'
manifest = json.loads((release / 'build-manifest.json').read_bytes())
check('all same-basename binaries have distinct published manifest names', len({a['name'].casefold() for a in manifest['artifacts']}) == 7)
check('every scheduling target survives manifest generation', {a['target'] for a in manifest['artifacts']} == set(platforms))
check('manifest digest matches retained bytes', response['manifest_sha256'] == sha((release / 'build-manifest.json').read_bytes()))
check('original failed build state is retained byte-for-byte', (release / 'inputs/state.json').read_bytes() == selected_state.read_bytes())
check('recovery does not rewrite original state or claim strict source verification',
      json.loads(selected_state.read_bytes())['status'] == 'failed' and response['strict_source_verified'] is False and
      manifest['recovery_evidence']['source_verification'] == 'tag-identity-only')
check('native build environments are preserved for every target',
      {e['target']: e['build_influence_env'] for e in manifest['build_environments']} ==
      {p: state['target_statuses'][p]['result']['build_influence_env'] for p in platforms})
exact = True
for artifact in manifest['artifacts']:
    original = Path(state['target_statuses'][artifact['target']]['result']['artifact_path'])
    recovered = release / 'artifacts' / artifact['name']
    exact &= recovered.read_bytes() == original.read_bytes() and recovered.stat().st_ino != original.stat().st_ino
    exact &= sha(recovered.read_bytes()) == artifact['sha256'] and recovered.stat().st_size == artifact['size_bytes']
check('all raw bytes match their own worker receipts without hardlinks', exact)
check('recovered host executable runs with the expected target', native_output(release, manifest) == native_platform)
check('source tag and checkout stay untouched', git('rev-parse', 'refs/tags/v1.2.3') == commit and not git('status', '--porcelain'))
check('build time comes from completed checkpoints, not the recovery clock',
      manifest['built_at'] == max(s['updated_at'] for s in state['target_statuses'].values()))
status, response, planned, _ = invoke(arguments=['--dry-run'])
check('dry-run validates every target without creating output', status == 0 and response.get('status') == 'planned' and
      len(response.get('artifacts', [])) == 7 and not planned.exists())


first_result = json.loads((release / 'result.json').read_bytes())
before_resume = snapshot_tree(output)
resume_baseline = os.environ.get('DSR_RECOVERY_RESUME_BASELINE')
if resume_baseline:
    status, _, _, _ = invoke(output=output, arguments=['--resume'], module_override=resume_baseline)
    check('unchanged incumbent cannot resume a complete recovery', status != 0 and
          snapshot_tree(output) == before_resume)
for retry in range(2):
    status, response, _, _ = invoke(output=output, arguments=['--resume'])
    check('complete recovery retry returns the original receipt ' + str(retry),
          status == 0 and response == first_result and snapshot_tree(output) == before_resume)
status, response, _, _ = invoke(output=output, arguments=['--resume', '--dry-run'])
check('resume dry-run authenticates the retained generation without writes',
      status == 0 and response.get('status') == 'planned' and snapshot_tree(output) == before_resume)


def refuse_resume(label, value=None, arguments=None):
    before = snapshot_tree(output)
    status, response, _, _ = invoke(value, output=output, arguments=['--resume', *(arguments or [])])
    check(label, status != 0 and response.get('status') == 'error' and snapshot_tree(output) == before)


candidate = copy.deepcopy(state)
candidate['status'] = 'partial'
refuse_resume('resume cannot bind an existing release to another selected state', candidate)
victim = release / 'artifacts/demo-linux_amd64'
original_bytes, original_mode = victim.read_bytes(), victim.stat().st_mode & 0o777
with victim.open('r+b') as stream:
    stream.seek(-1, os.SEEK_END)
    stream.write(bytes([original_bytes[-1] ^ 1]))
refuse_resume('resume refuses changed retained binary bytes without repairing them')
refuse_resume('resume dry-run also rejects corrupted retained binaries', arguments=['--dry-run'])
victim.write_bytes(original_bytes)
victim.chmod(0o600)
refuse_resume('resume refuses changed retained executable mode')
victim.chmod(original_mode)
for document_name in ('build-manifest.json', 'result.json', 'inputs/state.json'):
    selected = release / document_name
    retained = selected.read_bytes()
    selected.write_bytes(retained + b' ')
    refuse_resume('resume refuses changed retained document ' + document_name)
    selected.write_bytes(retained)
# A self-consistent but incomplete local manifest/result pair is not authority.
manifest_path, result_path = release / 'build-manifest.json', release / 'result.json'
manifest_bytes, result_bytes = manifest_path.read_bytes(), result_path.read_bytes()
subset = json.loads(manifest_bytes)
subset['artifacts'] = [a for a in subset['artifacts'] if a['target'] != 'darwin/arm64']
manifest_path.write_bytes(encoded(subset))
forged = json.loads(result_bytes)
forged['manifest_sha256'] = sha(manifest_path.read_bytes())
result_path.write_bytes(encoded(forged))
refuse_resume('resume reconstructs the full inventory instead of trusting a self-consistent subset')
manifest_path.write_bytes(manifest_bytes)
result_path.write_bytes(result_bytes)
unlisted = release / 'artifacts/unlisted'
unlisted.write_bytes(b'not selected by the worker inventory')
refuse_resume('resume rejects extra uploadable files')
unlisted.rename(work / 'retained-unlisted-resume-file')
victim.rename(work / 'retained-resume-binary')
refuse_resume('resume rejects missing retained payloads without copying a replacement')
victim.symlink_to(work / 'retained-resume-binary')
refuse_resume('resume rejects linked retained payloads')
victim.rename(work / 'retained-resume-symlink')
(work / 'retained-resume-binary').rename(victim)
before_resume = snapshot_tree(output)
status, response, _, _ = invoke(output=output, arguments=['--resume'])
check('restored complete output can be revalidated without a new manifest timestamp',
      status == 0 and response == first_result and snapshot_tree(output) == before_resume)


def refuse(label, value=None, code=None, **kwargs):
    status, response, destination, _ = invoke(value, **kwargs)
    check(label, status != 0 and (code is None or status == code) and
          response.get('exit_code') == status and response.get('status') == 'error' and not (destination / 'release').exists())


# Issue #47's exact seven-platform set uses genuine ARMv7 and FreeBSD Go
# executables. Retain the original Windows ARM64/386 tests above and below.
issue_targets = ['linux/amd64', 'linux/arm64', 'linux/armv7', 'darwin/amd64',
                 'darwin/arm64', 'windows/amd64', 'freebsd/amd64']
issue_state = copy.deepcopy(state)
issue_state['targets'] = issue_targets
issue_state['context']['build_tasks'] = [copy.deepcopy(built_workers[p]['task']) for p in issue_targets]
issue_state['context']['target_hosts'] = {p: 'cross-host' for p in issue_targets}
issue_state['target_statuses'] = {p: copy.deepcopy(built_workers[p]['saved']) for p in issue_targets}
status, response, issue_output, _ = invoke(issue_state)
check('issue 47 seven-target native inventory recovers including ARMv7 and FreeBSD',
      status == 0 and response.get('recovered_targets') == 7 and response.get('recovered_artifacts') == 7)
if status == 0:
    recovered = issue_output / 'release'
    evidence = json.loads((recovered / 'build-manifest.json').read_bytes())
    check('issue 47 manifest retains all requested platforms and exact payload digests',
          evidence['requested_targets'] == sorted(issue_targets) and
          {a['target'] for a in evidence['artifacts']} == set(issue_targets) and
          all(sha((recovered / 'artifacts' / a['name']).read_bytes()) == a['sha256'] for a in evidence['artifacts']))
    check('ARMv7 Go compiler selectors are preserved as GOARCH arm and GOARM 7',
          next(e['build_influence_env'] for e in evidence['build_environments'] if e['target'] == 'linux/armv7') ==
          {'GOOS': 'linux', 'GOARCH': 'arm', 'GOARM': '7'})
else:
    print((work / ('run-%d.stderr' % counter)).read_text(), file=sys.stderr)

for platform, triple in (('linux/armv7', 'armv7-unknown-linux-gnueabihf'),
                        ('freebsd/amd64', 'x86_64-unknown-freebsd')):
    candidate = copy.deepcopy(issue_state)
    task = next(t for t in candidate['context']['build_tasks'] if t['platform'] == platform)
    task['key'], task['target_triple'] = platform + '@' + triple, triple
    saved = candidate['target_statuses'].pop(platform)
    saved['result']['task_key'], saved['result']['target_triple'] = task['key'], triple
    candidate['target_statuses'][task['key']] = saved
    status, response, destination, _ = invoke(candidate, arguments=['--dry-run'])
    check('compiler target normalization retains ' + triple,
          status == 0 and response.get('recovered_targets') == 7 and not destination.exists())

for target, wrong_target in (('freebsd/amd64', 'linux/amd64'), ('linux/amd64', 'freebsd/amd64'),
                             ('linux/armv7', 'linux/amd64')):
    candidate = copy.deepcopy(issue_state)
    record = candidate['target_statuses'][target]['result']
    original = Path(issue_state['target_statuses'][wrong_target]['result']['artifact_path'])
    counterfeit = assets / ('wrong-platform-' + target.replace('/', '-'))
    counterfeit.write_bytes(original.read_bytes()); counterfeit.chmod(0o700)
    info = counterfeit.stat()
    record['artifact_path'], record['artifact_paths'] = str(counterfeit), [str(counterfeit)]
    record['resume_artifacts'] = [dict(path=str(counterfeit), sha256=sha(counterfeit.read_bytes()),
                                     size_bytes=info.st_size, identity='gnu:%d:%d' % (info.st_dev, info.st_ino))]
    refuse('intact ' + wrong_target + ' bytes cannot masquerade as ' + target, candidate, code=7)

for target in ('freebsd/arm64', 'freebsd/armv7', 'darwin/386', 'windows/armv7', 'linux/riscv64'):
    candidate = copy.deepcopy(issue_state)
    candidate['targets'][-1] = target
    refuse('unsupported recovery platform remains rejected: ' + target, candidate, code=4)


# This is the actual terminal worker checkpoint emitted by
# act_orchestrate_build before cmd_build's collection/packaging phase. It must
# not need a manual state edit to "failed" before recovery will accept it.
checkpoint = copy.deepcopy(state)
checkpoint['status'] = 'targets-complete'
checkpoint_baseline = os.environ.get('DSR_RECOVERY_CHECKPOINT_BASELINE')
if checkpoint_baseline:
    status, response, destination, selected_state = invoke(checkpoint, module_override=checkpoint_baseline)
    check('unchanged incumbent rejects the production targets-complete checkpoint',
          status == 2 and response.get('status') == 'error' and not destination.exists() and
          response.get('error') == 'active, pending or cancelled builds cannot be recovered')
status, response, destination, selected_state = invoke(checkpoint)
check('production targets-complete checkpoint recovers all seven native workers',
      status == 0 and response.get('recovered_targets') == 7 and response.get('recovered_artifacts') == 7)
if status == 0:
    recovered = destination / 'release'
    recovered_manifest = json.loads((recovered / 'build-manifest.json').read_bytes())
    check('recovery leaves the original targets-complete state byte-identical',
          selected_state.read_bytes() == encoded(checkpoint) == (recovered / 'inputs/state.json').read_bytes())
    check('recovery records incomplete coordinator status without claiming strict verification',
          recovered_manifest['recovery_evidence']['original_status'] == 'targets-complete' and
          response['strict_source_verified'] is False and response['dependency_pins_verified'] is False)
    check('recovered checkpoint retains complete target and raw artifact identity',
          {a['target'] for a in recovered_manifest['artifacts']} == set(platforms) and
          all((recovered / 'artifacts' / a['name']).read_bytes() ==
              Path(checkpoint['target_statuses'][a['target']]['result']['artifact_path']).read_bytes()
              for a in recovered_manifest['artifacts']))
    check('recovered checkpoint executable runs without rebuilding',
          native_output(recovered, recovered_manifest) == native_platform)
else:
    print((work / ('run-%d.stderr' % counter)).read_text(), file=sys.stderr)
status, response, destination, _ = invoke(checkpoint, arguments=['--dry-run'])
check('targets-complete dry-run validates the entire worker set without writes',
      status == 0 and response.get('status') == 'planned' and response.get('recovered_targets') == 7 and
      not destination.exists())
for worker_status in ('running', 'pending', 'failed'):
    candidate = copy.deepcopy(checkpoint)
    candidate['target_statuses']['darwin/arm64']['status'] = worker_status
    refuse('targets-complete cannot hide a ' + worker_status + ' worker', candidate, code=4)
candidate = copy.deepcopy(checkpoint)
candidate['target_statuses'].pop('darwin/arm64')
refuse('targets-complete cannot omit the Apple Silicon checkpoint', candidate, code=4)
candidate = copy.deepcopy(checkpoint)
candidate['target_statuses']['linux/amd64']['result']['resume_artifacts'][0]['sha256'] = '0' * 64
refuse('targets-complete cannot rebless a changed worker artifact', candidate, code=7)
candidate = copy.deepcopy(checkpoint)
candidate['context']['build_purpose'] = 'diagnostic-native'
refuse('targets-complete cannot promote diagnostic workers', candidate, code=4)


refuse('wrong state digest refuses before output', expected_hash='0' * 64, code=7)
for build_status in ('running', 'pending', 'cancelled'):
    candidate = copy.deepcopy(state)
    candidate['status'] = build_status
    refuse(build_status + ' runs cannot be recovered', candidate, code=2)
for field, value in [('build_purpose', 'diagnostic-native'), ('publishable', False)]:
    candidate = copy.deepcopy(state)
    candidate['context'][field] = value
    refuse('nonrelease context cannot be promoted: ' + field, candidate, code=4)
for field, value in [('status', 'failed'), ('exit_code', 6), ('publishable', False), ('method', 'act'),
                     ('task_key', 'other'), ('host', 'other'), ('target_triple', 'aarch64-unknown-linux-gnu')]:
    candidate = copy.deepcopy(state)
    candidate['target_statuses']['linux/amd64']['result'][field] = value
    refuse('invalid completed worker refuses: ' + field, candidate, code=4)
candidate = copy.deepcopy(state)
candidate['target_statuses'].pop('darwin/arm64')
refuse('omitted Apple Silicon worker cannot yield a smaller release', candidate, code=4)
candidate = copy.deepcopy(state)
candidate['context']['build_tasks'].append(copy.deepcopy(candidate['context']['build_tasks'][0]))
refuse('duplicate planned target refuses', candidate, code=4)
candidate = copy.deepcopy(state)
candidate['target_statuses']['linux/amd64']['result']['cargo_isolation'] = {'mode': 'strict-release-snapshot'}
refuse('strict builds cannot be downgraded through ordinary recovery', candidate, code=4)
for field, value in [('sha256', '0' * 64), ('size_bytes', 1), ('identity', 'gnu:0:1')]:
    candidate = copy.deepcopy(state)
    candidate['target_statuses']['linux/amd64']['result']['resume_artifacts'][0][field] = value
    refuse('changed artifact receipt refuses: ' + field, candidate, code=7)
candidate = copy.deepcopy(state)
record = candidate['target_statuses']['linux/amd64']['result']
other = state['target_statuses']['linux/arm64']['result']
record['resume_artifacts'] = copy.deepcopy(other['resume_artifacts'])
record['artifact_path'], record['artifact_paths'] = other['artifact_path'], other['artifact_paths']
refuse('one physical payload cannot be reused by two targets', candidate, code=4)
candidate = copy.deepcopy(state)
candidate['target_statuses']['linux/amd64']['result']['artifact_path'] += '-unbound'
refuse('worker inventory cannot differ from resume receipt', candidate, code=4)
refuse('duplicate JSON members refuse', raw=encoded(state)[:-2] + b',"status":"completed"}\n', code=4)
refuse('duplicate CLI options refuse', arguments=['--repo', 'elsewhere/demo'], code=4)
refuse('byte limits cannot silently omit a target', arguments=['--max-artifact-bytes', '1'], code=4)
old = (release / 'build-manifest.json').read_bytes()
status, _, _, _ = invoke(output=output)
check('existing output is never overwritten', status == 2 and old == (release / 'build-manifest.json').read_bytes())

git('remote', 'set-url', 'origin', 'https://github.com/someone/else.git')
refuse('repository substitution refuses', code=4)
git('remote', 'set-url', 'origin', 'https://github.com/owner/demo.git')
candidate = copy.deepcopy(state)
candidate['git_sha'] = '1' * 40
refuse('source commit substitution refuses', candidate, code=4)

# Archives contain genuine target executables, not synthetic header fixtures.
# Only the saved worker/state envelopes are fixtures. Admission, compression,
# hashing, filesystem custody and original Git identity checks are production.
archive_dir = assets / 'archives'
archive_dir.mkdir()
archive_number = 0
native_bytes = {p: Path(state['target_statuses'][p]['result']['artifact_path']).read_bytes() for p in platforms}


def write_archive(format_name, members):
    global archive_number
    archive_number += 1
    filename = archive_dir / ('payload-%d.' % archive_number + format_name)
    if format_name == 'zip':
        with zipfile.ZipFile(filename, 'w', compression=zipfile.ZIP_DEFLATED) as archive:
            for member, data, mode, kind in members:
                item = zipfile.ZipInfo(member)
                item.create_system = 3
                item.external_attr = (mode | {'file': 0o100000, 'directory': 0o040000, 'symlink': 0o120000}[kind]) << 16
                item.compress_type = zipfile.ZIP_DEFLATED
                archive.writestr(item, data)
    else:
        with tarfile.open(filename, 'w:gz' if format_name == 'tar.gz' else 'w:xz', format=tarfile.PAX_FORMAT) as archive:
            for member, data, mode, kind in members:
                item = tarfile.TarInfo(member)
                item.mode = mode
                item.type = {'file': tarfile.REGTYPE, 'directory': tarfile.DIRTYPE,
                             'symlink': tarfile.SYMTYPE, 'hardlink': tarfile.LNKTYPE,
                             'fifo': tarfile.FIFOTYPE}[kind]
                item.size = len(data) if kind == 'file' else 0
                if kind in ('symlink', 'hardlink'):
                    item.linkname = '../../outside'
                archive.addfile(item, io.BytesIO(data) if kind == 'file' else None)
    return filename


def bind_primary(value, platform, filename):
    record = value['target_statuses'][platform]['result']
    info = filename.stat()
    record['artifact_path'] = str(filename)
    record['artifact_paths'] = [str(filename)]
    record['resume_artifacts'] = [dict(path=str(filename), sha256=sha(filename.read_bytes()),
        size_bytes=info.st_size, identity='gnu:%d:%d' % (info.st_dev, info.st_ino))]
    return value


def members_for(platform):
    extension = '.exe' if platform.startswith('windows/') else ''
    return [('bin/demo' + extension, native_bytes[platform], 0o755, 'file'),
            ('bin/companion' + extension, native_bytes[platform], 0o755, 'file'),
            ('docs/' + 'long-' * 24 + 'guide.md', b'reviewed nested guide\n', 0o644, 'file'),
            ('LICENSE', b'', 0o644, 'file')]


# A completed worker receipt proves custody, not that its bytes are runnable.
# Clear only the ELF entry point in genuine cross-compiled outputs and bind
# fresh truthful receipts; recovery must still refuse the image, both raw and
# archived. Cover the 32-bit address field independently of the 64-bit field.
kind_controls = []
for platform in ('linux/amd64', 'linux/arm64', 'linux/armv7', 'freebsd/amd64'):
    base_state = issue_state if platform in ('linux/armv7', 'freebsd/amd64') else state
    original = Path(base_state['target_statuses'][platform]['result']['artifact_path'])
    content = bytearray(original.read_bytes())
    width = 4 if content[4] == 1 else 8
    content[24:24 + width] = b'\0' * width
    filename = assets / ('no-entry-' + platform.replace('/', '-'))
    filename.write_bytes(content)
    filename.chmod(0o700)
    kind_controls.append(('ELF without an entry point on ' + platform, platform, filename, base_state))
if native_platform.startswith('linux/') and shutil.which('cc'):
    library_source = work / 'library.c'
    library_source.write_text('int library_function(void) { return 17; }\n')
    library = assets / 'genuine-shared-library'
    run(['cc', '-shared', '-fPIC', str(library_source), '-o', str(library)], timeout=60)
    library.chmod(0o700)
    kind_controls.append(('genuine ELF shared library', native_platform, library, state))
for label, platform, filename, base_state in kind_controls:
    before = snapshot_tree(filename.parent)
    refuse(label + ' cannot become a raw recovered executable',
           bind_primary(copy.deepcopy(base_state), platform, filename), code=7)
    check(label + ' raw refusal preserves original producer custody', snapshot_tree(filename.parent) == before)
    for format_name in ('tar.gz', 'tar.xz', 'zip'):
        archive = write_archive(format_name, [('bin/demo', filename.read_bytes(), 0o755, 'file')])
        refuse(label + ' cannot become a recovered ' + format_name + ' executable',
               bind_primary(copy.deepcopy(base_state), platform, archive), code=7)


packaged = copy.deepcopy(state)
formats = {}
for platform in platforms:
    format_name = 'zip' if platform.startswith('windows/') else 'tar.xz' if platform.endswith('/arm64') else 'tar.gz'
    formats[platform] = format_name
    members = members_for(platform)
    if format_name != 'zip':
        members.insert(0, ('./', b'', 0o755, 'directory'))
    filename = write_archive(format_name, members)
    bind_primary(packaged, platform, filename)
status, response, packaged_output, _ = invoke(packaged)
check('seven workspace archives recover without recompiling', status == 0 and response.get('recovered_targets') == 7)
if status == 0:
    packaged_manifest = json.loads((packaged_output / 'release/build-manifest.json').read_bytes())
    check('every archive retains its actual compression format',
          {a['target']: a['archive_format'] for a in packaged_manifest['artifacts']} == formats)
    exact, complete, inventories = True, True, True
    for artifact in packaged_manifest['artifacts']:
        original_archive = Path(packaged['target_statuses'][artifact['target']]['result']['artifact_path'])
        copied = packaged_output / 'release/artifacts' / artifact['name']
        exact &= copied.read_bytes() == original_archive.read_bytes() and copied.stat().st_ino != original_archive.stat().st_ino
        exact &= artifact['sha256'] == sha(copied.read_bytes())
    for item in packaged_manifest['recovery_evidence']['artifacts']:
        inventory = item['archive_inventory']
        complete &= len(inventory['files']) == 4 and len(inventory['executable_members']) == 2
        inventories &= inventory['inventory_sha256'] == sha(encoded(inventory['files']))
    check('compressed bytes and worker hashes are preserved exactly without hardlinks', exact)
    check('all workspace executables and nested or empty companions are retained', complete)
    check('archive inventories carry independent member digests', inventories)
    native = next(a for a in packaged_manifest['artifacts'] if a['target'] == native_platform)
    executable = work / ('recovered-workspace-demo.exe' if native_platform.startswith('windows/')
                         else 'recovered-workspace-demo')
    if native['archive_format'] == 'zip':
        with zipfile.ZipFile(packaged_output / 'release/artifacts' / native['name']) as archive:
            executable.write_bytes(archive.read('bin/demo.exe'))
    else:
        with tarfile.open(packaged_output / 'release/artifacts' / native['name']) as archive:
            executable.write_bytes(archive.extractfile('bin/demo').read())
    executable.chmod(0o700)
    check('recovered workspace executable actually runs', run([str(executable)]).decode().strip() == native_platform)
else:
    print((work / ('run-%d.stderr' % counter)).read_text(), file=sys.stderr)
status, response, destination, _ = invoke(packaged, arguments=['--dry-run'])
check('archive dry-run performs real admission without writing output',
      status == 0 and response.get('status') == 'planned' and not destination.exists())
packaged_checkpoint = copy.deepcopy(packaged)
packaged_checkpoint['status'] = 'targets-complete'
status, response, destination, _ = invoke(packaged_checkpoint)
check('targets-complete checkpoint recovers the complete native workspace archive matrix',
      status == 0 and response.get('recovered_targets') == 7 and response.get('recovered_artifacts') == 7)

# Optional controlled comparison runs this exact new input through the
# unchanged incumbent in the same invocation, not a weakened local replica.
baseline = os.environ.get('DSR_RECOVERY_BASELINE')
if baseline:
    status, response, destination, _ = invoke(packaged, module_override=baseline)
    check('unchanged incumbent reproduces the workspace-archive recovery blocker',
          status != 0 and not destination.exists() and 'raw native recovery requires' in response.get('error', ''))

for format_name in ('tar.gz', 'tar.xz', 'zip'):
    platform = 'windows/amd64' if format_name == 'zip' else 'linux/amd64'
    for member in ('../outside', '/absolute', 'nested/../../outside', 'C:/escape', 'dir\\escape', 'dup/./entry'):
        filename = write_archive(format_name, members_for(platform) + [(member, b'escape', 0o644, 'file')])
        refuse(format_name + ' rejects unsafe member ' + member,
               bind_primary(copy.deepcopy(state), platform, filename), code=4)
    for kind in ('symlink',) if format_name == 'zip' else ('symlink', 'hardlink', 'fifo'):
        filename = write_archive(format_name, members_for(platform) + [('linked', b'outside', 0o644, kind)])
        refuse(format_name + ' rejects ' + kind, bind_primary(copy.deepcopy(state), platform, filename), code=4)
    for label, extras in (
        ('case collision', [('guide', b'1', 0o644, 'file'), ('GUIDE', b'2', 0o644, 'file')]),
        ('file-parent collision', [('guide', b'1', 0o644, 'file'), ('guide/child', b'2', 0o644, 'file')]),
        ('privileged member', [('privileged', b'1', 0o4755, 'file')]),
        ('foreign executable', [('other.exe', native_bytes['windows/arm64'], 0o755, 'file')]),
    ):
        filename = write_archive(format_name, members_for(platform) + extras)
        refuse(format_name + ' rejects ' + label, bind_primary(copy.deepcopy(state), platform, filename), code=4)
    filename = write_archive(format_name, [('only-docs', b'no executable', 0o644, 'file')])
    refuse(format_name + ' refuses archives without native executables', bind_primary(copy.deepcopy(state), platform, filename), code=4)

refuse('archive member budget refuses instead of truncating inventory', packaged,
       arguments=['--max-archive-members', '1'], code=4)
refuse('archive expansion budget refuses before any output', packaged,
       arguments=['--max-unpacked-bytes', '64'], code=4)
filename = write_archive('tar.gz', members_for('linux/amd64'))
data = bytearray(filename.read_bytes())
data[-5] ^= 1
filename.write_bytes(data)
refuse('authenticated but corrupt gzip trailer refuses', bind_primary(copy.deepcopy(state), 'linux/amd64', filename), code=4)
filename = write_archive('tar.gz', members_for('linux/amd64'))
filename.write_bytes(gzip.compress(gzip.decompress(filename.read_bytes()) + b'hidden appended data'))
refuse('data after tar end marker cannot hide from archive admission', bind_primary(copy.deepcopy(state), 'linux/amd64', filename), code=4)
filename = write_archive('tar.gz', members_for('linux/amd64'))
with tarfile.open(filename, 'w:gz', format=tarfile.PAX_FORMAT) as archive:
    item = tarfile.TarInfo('oversized-pax')
    item.pax_headers = {'comment': 'x' * 70000}
    archive.addfile(item, io.BytesIO(b''))
refuse('PAX metadata size is bounded before parser allocation', bind_primary(copy.deepcopy(state), 'linux/amd64', filename), code=4)
check('archive validation never extracted unsafe members', not (work / 'outside').exists() and not (assets / 'outside').exists())

# Each worker can have several exact primary paths plus independently frozen
# companions. Keep the complete inventory; do not split display paths at commas.
multi = copy.deepcopy(packaged)
extra_dir = assets / 'additional,with-comma'
extra_dir.mkdir()
shared = extra_dir / 'LICENSE'
shared.write_bytes(b'reviewed shared license\n')
notice = extra_dir / 'NOTICE'
notice.write_bytes(b'reviewed shared notice\n')
helper = extra_dir / 'install-helper.sh'
helper.write_bytes(b'#!/bin/sh\nexit 0\n')
helper.chmod(0o654)


def file_receipt(filename):
    info = filename.stat()
    return dict(path=str(filename), sha256=sha(filename.read_bytes()), size_bytes=info.st_size,
                identity='gnu:%d:%d' % (info.st_dev, info.st_ino))


def add_primary(value, platform, filename):
    record = value['target_statuses'][platform]['result']
    record['artifact_paths'].append(str(filename))
    record['artifact_path'] = ','.join(record['artifact_paths'])
    record['resume_artifacts'].append(file_receipt(filename))


def add_companion(value, platform, filename):
    record = value['target_statuses'][platform]['result']
    receipt = file_receipt(filename)
    record['additional_artifacts'].append(receipt)
    record['resume_artifacts'].append(copy.deepcopy(receipt))


for platform in platforms:
    add_primary(multi, platform, Path(state['target_statuses'][platform]['result']['artifact_path']))
    add_companion(multi, platform, shared)
    add_companion(multi, platform, notice)
    add_companion(multi, platform, helper)
status, response, multi_output, multi_state_path = invoke(multi)
check('multiple native outputs and complete companion inventory recover together',
      status == 0 and response.get('recovered_targets') == 7 and response.get('recovered_artifacts') == 17 and
      response.get('companion_artifacts') == 3)
if status == 0:
    multi_release = multi_output / 'release'
    multi_manifest = json.loads((multi_release / 'build-manifest.json').read_bytes())
    check('task summaries count workers rather than files', multi_manifest['summary'] == dict(total=7, success=7, failed=0) and
          len(multi_manifest['build_environments']) == 7)
    check('all fourteen primary payloads remain separately attributed',
          all(len([a for a in multi_manifest['artifacts'] if a['target'] == p]) == 2 for p in platforms))
    check('shared companions have one explicit additional row without an invented compiler target',
          {a['name'] for a in multi_manifest['artifacts'] if a['target'] == 'additional'} ==
          {'LICENSE', 'NOTICE', 'install-helper.sh'} and
          all('target_triple' not in a and a['archive_format'] == 'none' for a in multi_manifest['artifacts'] if a['target'] == 'additional'))
    check('shared custody retains every original worker reference',
          len(multi_manifest['recovery_evidence']['artifacts']) == 35 and
          {r['task_key'] for r in multi_manifest['recovery_evidence']['artifacts'] if r['name'] == 'LICENSE'} == set(platforms))
    check('companion bytes and exact executable bits survive copying',
          (multi_release / 'artifacts/NOTICE').read_bytes() == notice.read_bytes() and
          (multi_release / 'artifacts/install-helper.sh').stat().st_mode & 0o111 == helper.stat().st_mode & 0o111)
    check('complete multi-file source state is retained unchanged',
          (multi_release / 'inputs/state.json').read_bytes() == multi_state_path.read_bytes())
    check('recovered host output runs and the independent Linux archive remains attributed',
          native_output(multi_release, multi_manifest) == native_platform and
          any(a['target'] == 'linux/amd64' and a['archive_format'] == 'tar.gz' for a in multi_manifest['artifacts']))
else:
    print((work / ('run-%d.stderr' % counter)).read_text(), file=sys.stderr)
reordered = copy.deepcopy(multi)
reordered['context']['build_tasks'].reverse()
for saved in reordered['target_statuses'].values():
    record = saved['result']
    for field in ('artifact_paths', 'resume_artifacts', 'additional_artifacts'):
        record[field].reverse()
    record['artifact_path'] = ','.join(record['artifact_paths'])
status, response, reordered_output, _ = invoke(reordered)
check('worker and path ordering cannot change the published artifact identities', status == 0 and
      json.loads((reordered_output / 'release/build-manifest.json').read_bytes())['artifacts'] ==
      json.loads((multi_output / 'release/build-manifest.json').read_bytes())['artifacts'])
status, response, destination, _ = invoke(multi, arguments=['--dry-run'])
check('multi-file dry-run reports exact unique assets and every sharing task', status == 0 and not destination.exists() and
      len(response.get('artifacts', [])) == 17 and
      next((a.get('task_keys') for a in response.get('artifacts', []) if a['name'] == 'LICENSE'), []) == sorted(platforms))
multi_baseline = os.environ.get('DSR_RECOVERY_MULTI_BASELINE')
if multi_baseline:
    status, response, destination, _ = invoke(multi, module_override=multi_baseline)
    check('unchanged archive-only incumbent reproduces multi-file refusal', status == 4 and not destination.exists() and
          'exactly one primary payload receipt' in response.get('error', ''))

separate_shared = copy.deepcopy(multi)
second_dir = extra_dir / 'second'
second_dir.mkdir()
separate_license = second_dir / 'LICENSE'
separate_license.write_bytes(shared.read_bytes())
record = separate_shared['target_statuses']['linux/arm64']['result']
for field in ('resume_artifacts', 'additional_artifacts'):
    record[field] = [file_receipt(separate_license) if r['path'] == str(shared) else r for r in record[field]]
status, response, _, _ = invoke(separate_shared)
check('byte-identical independent companions deduplicate without dropping source custody',
      status == 0 and response.get('companion_artifacts') == 3)
separate_license.chmod(0o755)
refuse('equal companion bytes with conflicting executable modes refuse', separate_shared, code=4)
separate_license.chmod(0o644)
separate_license.write_bytes(b'conflicting shared license\n')
for field in ('resume_artifacts', 'additional_artifacts'):
    record[field] = [file_receipt(separate_license) if r['path'] == str(separate_license) else r for r in record[field]]
refuse('different companions cannot silently claim the same published name', separate_shared, code=4)

for field in ('artifact_paths', 'resume_artifacts', 'additional_artifacts'):
    candidate = copy.deepcopy(multi)
    record = candidate['target_statuses']['linux/amd64']['result']
    record[field].pop()
    refuse('missing inventory entry refuses: ' + field, candidate, code=4)
    candidate = copy.deepcopy(multi)
    record = candidate['target_statuses']['linux/amd64']['result']
    record[field].append(copy.deepcopy(record[field][0]))
    refuse('duplicate inventory entry refuses: ' + field, candidate, code=4)
candidate = copy.deepcopy(multi)
candidate['target_statuses']['linux/amd64']['result']['additional_artifacts'][0]['sha256'] = '0' * 64
refuse('additional descriptor must equal its separately frozen resume receipt', candidate, code=4)
candidate = copy.deepcopy(multi)
record = candidate['target_statuses']['linux/amd64']['result']
record['additional_artifacts'].append(file_receipt(Path(record['artifact_paths'][0])))
record['resume_artifacts'].append(copy.deepcopy(record['additional_artifacts'][-1]))
refuse('one asset cannot claim both primary and companion roles', candidate, code=4)
candidate = copy.deepcopy(state)
native_companion = extra_dir / 'unclassified-native'
native_companion.write_bytes(native_bytes['darwin/amd64'])
add_companion(candidate, 'linux/amd64', native_companion)
refuse('native executable cannot bypass target identity as a shared companion', candidate, code=4)
empty = extra_dir / 'EMPTY'
empty.write_bytes(b'')
candidate = copy.deepcopy(state)
add_companion(candidate, 'linux/amd64', empty)
refuse('empty standalone companions refuse rather than violate the release manifest contract', candidate, code=4)
for filename in ('SHA256SUMS', 'checksums.txt', 'demo.minisig', 'demo.sha256', 'demo.sbom.spdx.json',
                 'demo.intoto.jsonl', 'build-manifest.json', 'demo.sig'):
    companion = extra_dir / filename
    companion.write_bytes(b'old filename-bearing attestation\n')
    candidate = copy.deepcopy(state)
    add_companion(candidate, 'linux/amd64', companion)
    refuse('stale attestation cannot be copied after primary rename: ' + filename, candidate, code=4)

candidate = copy.deepcopy(state)
comma_primary = extra_dir / 'extra-tool'
comma_primary.write_bytes(native_bytes['linux/amd64'])
comma_primary.chmod(0o755)
add_primary(candidate, 'linux/amd64', comma_primary)
status, response, _, _ = invoke(candidate)
check('authoritative primary array preserves commas in parent paths', status == 0 and response.get('recovered_artifacts') == 8)

# This is a fault injector around a GENUINE Git invocation, not a substitute
# source verifier. It mutates only the private output after all bytes have been
# copied, preserving every real Git response and requiring an explicit marker.
fault_dir = work / 'fault-tools'
fault_dir.mkdir()
real_git = shutil.which('git')
fault_tool = fault_dir / 'git'
fault_tool.write_text('#!' + sys.executable + '\n' + r'''
import os
from pathlib import Path
import subprocess
import sys
result = subprocess.run([os.environ['RECOVERY_REAL_GIT'], *sys.argv[1:]])
output = Path(os.environ['RECOVERY_FAULT_OUTPUT'])
marker = Path(os.environ['RECOVERY_FAULT_MARKER'])
stages = list(output.glob('.recovery-*')) if output.exists() else []
if result.returncode == 0 and not marker.exists() and len(stages) == 1 and 'refs/tags/v1.2.3^{commit}' in sys.argv:
    stage = stages[0]
    kind = os.environ['RECOVERY_FAULT_KIND']
    if kind == 'extra':
        (stage / 'artifacts/unlisted-asset').write_bytes(b'unlisted bytes')
    elif kind == 'mode':
        next((stage / 'artifacts').iterdir()).chmod(0o600)
    elif kind == 'replacement':
        victim = next((stage / 'artifacts').iterdir())
        data = victim.read_bytes()
        victim.rename(output / 'retained-original-copy')
        victim.write_bytes(data)
    elif kind == 'bytes':
        victim = next((stage / 'artifacts').iterdir())
        with victim.open('r+b') as stream:
            stream.seek(-1, os.SEEK_END)
            value = stream.read(1)
            stream.seek(-1, os.SEEK_END)
            stream.write(bytes([value[0] ^ 1]))
    else:
        victim = stage / {'manifest': 'build-manifest.json', 'result': 'result.json', 'state': 'inputs/state.json'}[kind]
        victim.write_bytes(victim.read_bytes() + b' ')
    marker.write_text(kind)
raise SystemExit(result.returncode)
''')
fault_tool.chmod(0o755)


def inject(kind, selected_module=None):
    destination = work / ('fault-%s-%d' % (kind, counter))
    marker = work / ('fault-%s-%d.marker' % (kind, counter))
    environment = dict(os.environ, PATH=str(fault_dir) + os.pathsep + os.environ['PATH'],
        RECOVERY_REAL_GIT=real_git, RECOVERY_FAULT_OUTPUT=str(destination), RECOVERY_FAULT_MARKER=str(marker),
        RECOVERY_FAULT_KIND=kind)
    status, response, destination, _ = invoke(state, output=destination, env=environment, module_override=selected_module)
    return status, response, destination, marker


for kind in ('bytes', 'replacement', 'mode', 'extra', 'manifest', 'result', 'state'):
    status, response, destination, marker = inject(kind)
    check('staged ' + kind + ' tampering refuses before publication after genuine Git verification',
          marker.exists() and marker.read_text() == kind and status != 0 and response.get('status') == 'error' and
          not (destination / 'release').exists())
if multi_baseline:
    status, response, destination, marker = inject('bytes', multi_baseline)
    inconsistent = False
    if status == 0:
        evidence = json.loads((destination / 'release/build-manifest.json').read_bytes())
        inconsistent = any(sha((destination / 'release/artifacts' / a['name']).read_bytes()) != a['sha256']
                           for a in evidence['artifacts'])
    check('unchanged incumbent actually publishes the staged-byte counterexample',
          marker.exists() and status == 0 and inconsistent)

original = Path(state['target_statuses']['linux/amd64']['result']['artifact_path'])
backup = original.read_bytes()
with original.open('r+b') as stream:
    stream.seek(-1, os.SEEK_END)
    stream.write(bytes([backup[-1] ^ 1]))
refuse('changed payload bytes cannot be reblessed', code=7)
with original.open('wb') as stream:
    stream.write(backup)
os.link(original, work / 'hardlinked-payload')
refuse('hardlinked source custody refuses', code=7)
# Keep evidence instead of deleting fixture files.
original.rename(work / 'retained-original-hardlink')
original.write_bytes(backup)
original.chmod(0o700)
refuse('byte-identical replacement cannot satisfy the frozen inode', code=7)

print('Native recovery: %d passed, %d failed; evidence: %s' % (passed, failed, work), flush=True)
raise SystemExit(1 if failed else 0)
PY
