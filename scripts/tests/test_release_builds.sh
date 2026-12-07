#!/usr/bin/env bash
# Real subprocess scheduling, timeout/cancellation, state, hashing and bundle
# admission. Native DSR and xwin compilation are explicit driver-boundary fixtures.
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
for tool in python3 bash jq flock sha256sum; do
    command -v "$tool" >/dev/null || { printf 'SKIP requires %s\n' "$tool"; exit 0; }
done
[[ "$(uname -s)" == Linux ]] || { printf 'SKIP requires Linux\n'; exit 0; }
python3 - "${RELEASE_BUILDS_TEST_ROOT:-$ROOT}" <<'PY'
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import zipfile

root = Path(sys.argv[1])
work = Path(tempfile.mkdtemp(prefix="dsr-release-builds-test-"))
passes = 0

def check(label, condition):
    global passes
    if not condition:
        raise AssertionError(label)
    passes += 1
    print("PASS " + label, flush=True)

def encode(p, obj):
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(json.dumps(obj))

def read(p):
    return json.loads(p.read_text())

def sha(p):
    return hashlib.sha256(p.read_bytes()).hexdigest()

try:
    repo = work / "repo"
    (repo / "src").mkdir(parents=True)
    (repo / "scripts").mkdir()
    for file in ("release_builds.sh", "release_build_archive.sh", "packaging.sh", "release_bundle.sh", "slsa.sh", "platforms.sh", "guardrails.sh", "host_selector.sh"):
        shutil.copyfile(root / "src" / file, repo / "src" / file)
    # The production dispatcher has no test hooks. Execute unmodified code in
    # a temporary installation with test doubles only at its driver paths.
    (repo / "dsr").write_text(r'''#!/usr/bin/env bash
set -uo pipefail
if [[ "${RELEASE_BUILDS_TEST_HOST_SCHEDULING:-}" == 1 ]]; then
    source "$(dirname "$0")/src/host_selector.sh" || exit $?
    host=$(jq -er .host "$DSR_CONFIG_FILE") || exit 4
    gate=$(jq -er .gate "$DSR_CONFIG_FILE") || exit 4
    identity=$(jq -er .id "$DSR_CONFIG_FILE") || exit 4
    predecessor=$(jq -r '.predecessor // empty' "$DSR_CONFIG_FILE") || exit 4
    deadline=$((SECONDS + 15))
    while [[ -n "$predecessor" && ! -f "$gate/$predecessor.entered" ]]; do
        ((SECONDS < deadline)) || exit 6
        sleep .02 || exit 5
    done
    capacity=0
    selector_has_capacity "$host" || capacity=$?
    printf '%s\n' "$capacity" > "$gate/$identity.capacity"
    slot="fixture-$identity-$BASHPID"
    selector_acquire_slot "$host" "$slot" --wait || exit $?
    trap 'selector_release_slot "$host" "$slot" >/dev/null 2>&1' EXIT
    trap 'exit 5' HUP INT TERM
else
    exec python3 "$(dirname "$0")/driver.py" dsr "$@"
fi
python3 "$(dirname "$0")/driver.py" dsr "$@"
''')
    (repo / "scripts/xwin-build.sh").write_text('#!/usr/bin/env bash\nexec python3 "$(dirname "$0")/../driver.py" xwin "$@"\n')
    (repo / "driver.py").write_text(r'''
import fcntl, hashlib, json, os, signal, subprocess, sys, time
from pathlib import Path
kind, args = sys.argv[1], sys.argv[2:]
def arg(flag): return args[args.index(flag)+1]
if kind == 'dsr':
    assert args[:3] == ['--json', '--non-interactive', 'build']
    assert '--allow-dirty' not in args and '--no-sync' not in args and '--resume' not in args
    cfg = Path(os.environ['DSR_CONFIG_DIR'])
    assert os.environ['DSR_CONFIG_FILE'] == str(cfg/'config.yaml')
    assert os.environ['DSR_REPOS_FILE'] == str(cfg/'repos.yaml')
    assert os.environ['DSR_HOSTS_FILE'] == str(cfg/'hosts.yaml')
    spec = json.loads((cfg/'config.yaml').read_text())
    output = Path(arg('--output-dir'))
    targets = arg('--targets').split(',')
    tool, tag, source = arg('--tool'), arg('--version'), spec['source']
    assert os.environ['DSR_BUILD_PLAN_SOURCE_SHA'] == source
    manifest = output/(tool+'-'+tag+'-manifest.json')
else:
    spec = json.loads(Path(arg('--manifest')).read_text())
    output = Path(arg('--run-dir'))/'artifacts'
    manifest = output.parent/'release/build-manifest.json'
    targets = [{'aarch64-pc-windows-msvc':'windows/arm64', 'x86_64-pc-windows-msvc':'windows/amd64'}[spec['target']]]
    tool, tag, source = arg('--tool'), arg('--release-tag'), arg('--source-sha')
    assert arg('--release-repo') == 'owner/demo' and arg('--bin') == 'demo'
    assert arg('--package') == 'demo-package' and '--offline' in args
    if '--features' in args:
        assert arg('--features') == 'demo-package/cli,demo-package/tls'
        assert '--all-features' in args and '--no-default-features' in args
    else:
        assert '--all-features' not in args and '--no-default-features' not in args
    assert json.loads(Path(arg('--sibling-crates')).read_text()) == []
trace = Path(spec['trace'])
def event(phase):
    with trace.open('a') as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        f.write(json.dumps({'job':spec['id'], 'phase':phase, 'at':time.monotonic(), 'pid':os.getpid(),
                            'state_dir':os.environ.get('DSR_STATE_DIR'),
                            'selector_dir':os.environ.get('DSR_SELECTOR_STATE_DIR')})+'\n')
mode = Path(spec['control']).read_text().strip()
event('start')
if os.environ.get('RELEASE_BUILDS_TEST_HOST_SCHEDULING') == '1':
    gate = Path(spec['gate'])
    (gate/(spec['id']+'.entered')).write_text('ready')
    deadline = time.monotonic()+15
    while not (gate/(spec['id']+'.release')).exists() and time.monotonic()<deadline:
        time.sleep(.02)
    assert (gate/(spec['id']+'.release')).exists(), 'capacity fixture release was not delivered'
start_barrier = os.environ.get('RELEASE_BUILDS_TEST_START_BARRIER')
if start_barrier and spec['id'] in ('linux', 'darwin'):
    # Prove actual concurrent driver execution without assuming either Python
    # startup is scheduled inside the other's short artificial build delay.
    barrier = Path(start_barrier)
    (barrier/spec['id']).write_text('ready')
    deadline = time.monotonic()+10
    while time.monotonic()<deadline and not all((barrier/name).exists() for name in ('linux', 'darwin')):
        time.sleep(.01)
    assert all((barrier/name).exists() for name in ('linux', 'darwin')), 'parallel driver did not start'
if mode in ('slow', 'slow-resistant', 'slow-zero', 'leak'):
    if mode == 'slow-resistant':
        signal.signal(signal.SIGTERM, lambda signum, frame: event('term'))
    elif mode == 'slow-zero':
        signal.signal(signal.SIGTERM, lambda signum, frame: sys.exit(0))
    sleeper = subprocess.Popen(['sleep', '60'])
    Path(spec['control']+'.pid').write_text(str(sleeper.pid))
    event('descendant-ready')
    if mode == 'slow': sleeper.wait()
    elif mode != 'leak':
        while True: time.sleep(1)
time.sleep(spec.get('delay', 0.3))
if mode == 'fail':
    event('end'); sys.exit(42)
if mode in ('exit2', 'exit124'):
    event('end'); sys.exit(int(mode[4:]))
output.mkdir(parents=True)
artifacts = []
for target in targets:
    name = 'demo-'+target.replace('/', '-')+'.bin'
    if kind == 'xwin': name = arg('--asset-name') if '--asset-name' in args else arg('--bin')+'-'+spec['target']+'.exe'
    data = ('built '+target+'\n').encode()
    if mode != 'missing-payload': (output/name).write_bytes(data)
    artifacts.append({'name':name, 'target':target, 'sha256':hashlib.sha256(data).hexdigest(), 'size_bytes':len(data), 'archive_format':'binary'})
    if kind == 'xwin': artifacts[-1]['target_triple'] = spec['target']
value = {'schema_version':'1.0.0', 'tool':tool, 'version':tag, 'run_id':'12345678-1234-4123-8123-123456789abc',
         'source':{'git_sha':source, 'git_ref':'refs/tags/'+tag, 'dependencies':[]}, 'built_at':'2026-09-22T00:00:00Z',
         'status':'success', 'summary':{'total':len(targets), 'success':len(targets), 'failed':0}, 'artifacts':artifacts,
         'build_environments':[{'target':target, 'method':kind, 'retained_evidence':'x'*150000} for target in targets]}
if kind == 'xwin':
    environment = value['build_environments'][0]
    # Synthetic selector shape for coordinator tests, not an observed SDK.
    sdk_key, sdk_url = 'd'*64, 'https://example.invalid/fixture/sdk.tar.xz'
    sdk_view, sdk_cache = '/fixture-sdk/'+sdk_key, '/fixture-run/xwin'
    sdk_env = dict(XWIN_CACHE_DIR=sdk_cache, XWIN_CROSS_COMPILER='clang',
                   XWIN_MSVC_SYSROOT_DOWNLOAD_URL=sdk_url, CFLAGS='-nobuiltininc -I '+sdk_view+'/include',
                   CXXFLAGS='-nobuiltininc -I '+sdk_view+'/include', LIB=sdk_view+'/lib')
    environment.update(method='pinned-cargo-xwin', target_triple=spec['target'],
        build_influence_env=sdk_env, selected_sdk=dict(schema_version=1,kind='dsr-xwin-sdk-selection',
            manifest_sha256=sdk_key,target=spec['target'],view=sdk_view,cache_dir=sdk_cache,
            sysroot_link=sdk_cache+'/windows-msvc-sysroot',sysroot=sdk_view+'/sysroot',environment=sdk_env),
        toolchain=dict(target=spec['target'],manifest_sha256=sdk_key,inputs=dict(target=spec['target'],sysroot=dict(url=sdk_url)),
                       files=[dict(path='sysroot',type='directory',sha256='',size_bytes=0)]))
    value['build_environments'][0]['feature_selection'] = {
        'features':arg('--features').split(',') if '--features' in args else [], 'all_features':'--all-features' in args,
        'no_default_features':'--no-default-features' in args}
    selector = ['--profile',arg('--profile')] if '--profile' in args else ['--release']
    environment['command'] = ['fixture/cargo-xwin','xwin','build',*selector,'--locked','--target',spec['target']]
    if mode == 'profile-drift': environment['command'][3:5] = ['--release']
    if mode == 'profile-missing': del environment['command']
    if mode == 'profile-duplicate': environment['command'].append('--profile=dev')
    if mode == 'feature-drift': value['build_environments'][0]['feature_selection']['features'] = []
    if mode == 'feature-missing': del value['build_environments'][0]['feature_selection']
    if mode == 'feature-boolean': value['build_environments'][0]['feature_selection']['all_features'] = 1
    if mode == 'feature-reverse': value['build_environments'][0]['feature_selection']['no_default_features'] = True
    other_target = 'aarch64-pc-windows-msvc' if spec['target'] == 'x86_64-pc-windows-msvc' else 'x86_64-pc-windows-msvc'
    other_platform = 'windows/arm64' if targets == ['windows/amd64'] else 'windows/amd64'
    if mode == 'producer-platform': environment['target'] = other_platform
    if mode == 'producer-triple': environment['target_triple'] = other_target
    if mode == 'producer-toolchain': environment['toolchain']['target'] = other_target
    if mode == 'producer-toolchain-input': environment['toolchain']['inputs']['target'] = other_target
    if mode == 'producer-triple-missing': del environment['target_triple']
    if mode == 'producer-environment-missing': value['build_environments'] = []
    if mode == 'producer-artifact-target': value['artifacts'][0]['target'] = other_platform
    if mode == 'producer-artifact-triple': value['artifacts'][0]['target_triple'] = other_target
    if mode == 'producer-artifact-triple-missing': del value['artifacts'][0]['target_triple']
if mode == 'wrong-source': value['source']['git_sha'] = 'b'*40
if mode == 'bad-hash': value['artifacts'][0]['sha256'] = '0'*64
if mode == 'diagnostic': value['publishable'] = False
if mode == 'config-drift': (cfg/'config.yaml').write_text('{}')
if mode == 'extra-config': (cfg/'repos.d').mkdir(); (cfg/'repos.d/injected.yaml').write_text('{}')
manifest.parent.mkdir(parents=True, exist_ok=True)
manifest.write_text(json.dumps(value))
event('end')
if mode == 'silent': sys.exit(0)
if kind == 'dsr':
    response = {'command':'build', 'status':'success', 'exit_code':0, 'details':{'manifest':str(manifest)}}
else:
    response = {'kind':'dsr-xwin-build', 'status':'verified', 'exit_code':0, 'target':spec['target'],
                'release_manifest':{'path':str(manifest), 'sha256':hashlib.sha256(manifest.read_bytes()).hexdigest()}}
    if mode == 'receipt-target': response['target'] = other_target
    if mode == 'receipt-target-missing': del response['target']
if mode == 'wrong-receipt': response['exit_code'] = 7
if mode == 'null-details': response['details'] = None
if mode == 'array-details': response['details'] = []
print(json.dumps(response))
''')
    script = repo / "src/release_builds.sh"
    trace = work / "events.jsonl"
    controls = {}
    def native(identity, target):
        cfg = work / ("config-" + identity)
        control = work / ("control-" + identity)
        control.write_text('good')
        controls[identity] = control
        encode(cfg/'config.yaml', {'id':identity, 'source':'a'*40, 'trace':str(trace), 'control':str(control)})
        encode(cfg/'repos.yaml', {'tools':{}})
        encode(cfg/'hosts.yaml', {'hosts':{}})
        return {'id':identity, 'driver':'dsr', 'targets':[target], 'config_dir':str(cfg),
                'config_files':{p.name:sha(p) for p in cfg.iterdir()}}
    a, b = native('linux', 'linux/amd64'), native('darwin', 'darwin/arm64')
    control = work/'control-windows'; control.write_text('good'); controls['windows']=control
    toolchain, siblings = work/'toolchain.json', work/'siblings.json'
    encode(toolchain, {'id':'windows','trace':str(trace),'control':str(control),'target':'aarch64-pc-windows-msvc'})
    encode(siblings, [])
    windows = {'id':'windows', 'driver':'xwin', 'targets':['windows/arm64'], 'project':str(work/'project'),
               'toolchain_manifest':str(toolchain), 'toolchain_sha256':sha(toolchain), 'binary':'demo',
               'package':'demo-package', 'offline':True, 'asset_name':'demo-windows-arm64.exe',
               'features':['demo-package/tls','demo-package/cli','demo-package/tls'],
               'all_features':True, 'no_default_features':True, 'profile':'ship',
               'siblings':{'path':str(siblings),'sha256':sha(siblings)}}
    plan = {'schema_version':1,'repo':'owner/demo','tool':'demo','tag':'v1.2.3','source_sha':'a'*40,
            'required_targets':['linux/amd64','darwin/arm64','windows/arm64'],'builds':[a,b,windows]}
    planfile = work/'plan.json'; encode(planfile, plan)
    # Only the copied compiler entry points above execute in this installation;
    # they are Python fixtures, not native or RCH builds. Keep that fixture policy
    # explicit; the real coordinator's required-remote refusal is tested below.
    fixture_env = dict(os.environ, RCH_REQUIRE_REMOTE='0', DSR_BUILD_PLAN_SOURCE_SHA='ignored-caller-value',
                       DSR_STATE_DIR=str(work / 'caller-state'))
    fixture_env.pop('DSR_SELECTOR_STATE_DIR', None)
    fixture_env.pop('RELEASE_BUILDS_TEST_START_BARRIER', None)
    def run(output, expected=0, selected=planfile, extra=(), env=None):
        proc = subprocess.run(['bash',str(script),'--plan',str(selected),'--output-dir',str(output)] + list(extra),
                              env=fixture_env if env is None else env,
                              stdout=subprocess.PIPE,stderr=subprocess.PIPE,timeout=45)
        run.stderr = proc.stderr.decode()
        if proc.returncode != expected:
            print(proc.stderr.decode(), file=sys.stderr)
            raise AssertionError(f'expected {expected}, got {proc.returncode}: {proc.stdout.decode()}')
        value = json.loads(proc.stdout)
        check('one JSON envelope agrees with process exit', value['exit_code']==expected)
        return value

    def host_capacity_cases():
        # Exercise the production dispatcher and selector together. Only the
        # compiler driver is a fixture; slot files, process owners, host
        # limits, contention, cancellation and bundle admission are real.
        gate = work / 'capacity-gate'
        gate.mkdir()
        environment = dict(fixture_env, RELEASE_BUILDS_TEST_HOST_SCHEDULING='1')

        def job(identity, target, host='shared', predecessor=None):
            selected = native(identity, target)
            cfg = Path(selected['config_dir'])
            spec = read(cfg / 'config.yaml')
            spec.update(host=host, gate=str(gate), delay=0)
            if predecessor is not None:
                spec['predecessor'] = predecessor
            encode(cfg / 'config.yaml', spec)
            encode(cfg / 'hosts.yaml', {'hosts': {
                'shared': {'platform':'linux/amd64', 'connection':'local', 'concurrency':1},
                'independent': {'platform':'linux/arm64', 'connection':'local', 'concurrency':1}}})
            selected['config_files'] = {p.name:sha(p) for p in cfg.iterdir()}
            return selected

        def start(identity, jobs, env=environment):
            selected = work / (identity + '.json')
            encode(selected, dict(plan, builds=jobs, required_targets=[t for j in jobs for t in j['targets']]))
            output = work / identity
            process = subprocess.Popen(['bash', str(script), '--plan', str(selected), '--output-dir', str(output),
                                        '--jobs', str(len(jobs))], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            return process, output

        def wait_for(filename, processes):
            selected = gate / filename
            deadline = time.monotonic() + 15
            while not selected.exists() and time.monotonic() < deadline:
                if any(p.poll() is not None for p in processes):
                    break
                time.sleep(.02)
            if not selected.exists():
                raise AssertionError('capacity barrier not reached: ' + filename)
            return selected

        def release(identity):
            (gate / (identity + '.release')).write_text('go')

        def finish(process, expected=0):
            out, err = process.communicate(timeout=20)
            if process.returncode != expected:
                print(err.decode(), file=sys.stderr)
            check('capacity run returns its actual terminal status', process.returncode == expected)
            receipt = json.loads(out)
            check('capacity run retains truthful publication admission',
                  receipt['exit_code'] == expected and receipt['publishable'] == (expected == 0))
            return receipt

        processes = []
        try:
            first = job('capacity-first', 'linux/amd64')
            blocked = job('capacity-blocked', 'darwin/arm64', predecessor=first['id'])
            free = job('capacity-free', 'linux/arm64', host='independent', predecessor=first['id'])
            process, output = start('capacity-matrix', [first, blocked, free])
            processes.append(process)
            wait_for(first['id'] + '.entered', processes)
            observation = wait_for(blocked['id'] + '.capacity', processes)
            wait_for(free['id'] + '.entered', processes)
            check('private native job state cannot bypass a shared host limit', observation.read_text().strip() == '1')
            check('a full host delays its second job while another host executes',
                  not (gate / (blocked['id'] + '.entered')).exists() and
                  (gate / (free['id'] + '.entered')).exists())
            release(first['id'])
            wait_for(blocked['id'] + '.entered', processes)
            release(blocked['id'])
            release(free['id'])
            finish(process)
            events = [json.loads(row) for row in trace.read_text().splitlines()]
            starts = {e['job']:e for e in events if e['phase'] == 'start'}
            ends = {e['job']:e for e in events if e['phase'] == 'end'}
            check('same-host compiler intervals never overlap',
                  ends[first['id']]['at'] <= starts[blocked['id']]['at'])
            check('independent host compiler intervals do overlap',
                  starts[free['id']]['at'] < ends[first['id']]['at'])
            selected = [starts[j['id']] for j in (first, blocked, free)]
            check('jobs retain distinct private build states and one caller scheduling directory',
                  len({e['state_dir'] for e in selected}) == 3 and
                  {e['selector_dir'] for e in selected} == {str(work / 'caller-state/selector')} and
                  all(not (Path(e['state_dir']) / 'selector').exists() for e in selected))
            check('successful capacity owners leave no host reservations',
                  not list((work / 'caller-state/selector/locks').glob('*/*.lock')))

            # Distinct coordinators must share the same namespace too. Give
            # them different ordinary state roots and one explicit host pool.
            shared = work / 'explicit-host-pool'
            holder = job('plan-holder', 'linux/amd64')
            waiter = job('plan-waiter', 'linux/amd64', predecessor=holder['id'])
            one, one_output = start('capacity-plan-one', [holder], dict(environment,
                DSR_STATE_DIR=str(work / 'caller-one'), DSR_SELECTOR_STATE_DIR=str(shared)))
            processes.append(one)
            wait_for(holder['id'] + '.entered', [one])
            two, _ = start('capacity-plan-two', [waiter], dict(environment,
                DSR_STATE_DIR=str(work / 'caller-two'), DSR_SELECTOR_STATE_DIR=str(shared)))
            processes.append(two)
            check('independent plans honor an explicitly shared host pool',
                  wait_for(waiter['id'] + '.capacity', [one, two]).read_text().strip() == '1' and
                  not (gate / (waiter['id'] + '.entered')).exists())
            one.send_signal(signal.SIGINT)
            finish(one, 5)
            cancellation = read(one_output / 'attempts' / holder['id'] / '000001/driver-exit.json')
            check('Ctrl-C reaches the host owner and records its cause independently of driver shutdown',
                  cancellation.get('supervisor_signal') == signal.SIGINT and cancellation['exit_code'] == 130)
            wait_for(waiter['id'] + '.entered', [two])
            release(waiter['id'])
            finish(two)
            check('cancelled owner releases capacity without publishing a completed shard',
                  not (one_output / 'completed' / holder['id']).exists() and
                  not list((shared / 'locks').glob('*/*.lock')))
            check('explicit host pools do not create private selector directories',
                  not (work / 'caller-one/selector').exists() and not (work / 'caller-two/selector').exists())
        finally:
            for child in processes:
                if child.poll() is None:
                    child.terminate()
                    child.communicate(timeout=12)

    if os.environ.get('DSR_BUILD_HOST_CAPACITY_ONLY') == '1':
        host_capacity_cases()
        print(f'Build-plan host capacity: {passes} passed, 0 failed', flush=True)
        print('Retained fixtures: ' + str(work), flush=True)
        sys.exit(0)

    def public_cli_cases():
        public_env = dict(fixture_env, HOME=str(work / "public-home"),
                          DSR_STATE_DIR=str(work / "cli-state"), DSR_CACHE_DIR=str(work / "cli-cache"),
                          DSR_CONFIG_DIR=str(work / "cli-config"), RCH_REQUIRE_REMOTE="1")
        def cli(argv, code, status):
            proc = subprocess.run([str(root / "dsr"), *argv], env=public_env, capture_output=True, timeout=45)
            if proc.returncode != code:
                raise AssertionError((argv, proc.returncode, proc.stderr.decode(), proc.stdout.decode()))
            envelope = json.loads(proc.stdout)
            check("public CLI returns one matching " + status + " envelope",
                  envelope["command"] == "release-build-plan" and envelope["status"] == status and
                  envelope["exit_code"] == envelope["details"]["exit_code"] == code)
            return envelope["details"]

        route = ["release", "build-plan"]
        dest = work / "public-output"
        args = ["--plan", str(planfile), "--output-dir", str(dest)]
        events_before = trace.read_bytes() if trace.exists() else b""
        check("help describes the installed command", "dsr release build-plan" in
              cli(route + ["--help", "--json"], 0, "success")["help"])
        before = cli(["--dry-run", "--json", *route, *args], 0, "success")
        after = cli([*route, *args, "--dry-run", "--json"], 0, "success")
        check("global and trailing dry runs describe the same three jobs without starting work",
              before == after and len(before["plan"]["builds"]) == 3 and not before["publishable"] and
              not dest.exists() and (trace.read_bytes() if trace.exists() else b"") == events_before)
        check("required-remote refusal retains its diagnostic before starting workers",
              cli([*route, *args, "--json"], 4, "error")["reason_code"] == "RCH_REQUIRED_NATIVE_UNAVAILABLE"
              and not dest.exists())
        cli([*route, *args, "--jobs", "0", "--json"], 4, "error")

        # Use a successful driver fixture to produce an actual pinned manifest
        # and payload. From here on the public CLI uses only the import driver.
        producer = native("public-native", "linux/amd64")
        single = dict(plan, required_targets=producer["targets"], builds=[producer])
        source_plan = work / "public-source.json"
        encode(source_plan, single)
        built = run(work / "public-producer", selected=source_plan)
        shard = read(Path(built["build_set"]))["builds"][0]
        delivered = work / "public-delivery.json"
        import_plan = work / "public-import.json"
        encode(import_plan, dict(single, builds=[dict(shard, driver="import", manifest=str(delivered))]))
        args = [*route, "--plan", str(import_plan), "--output-dir", str(dest), "--json"]
        partial = cli(args, 1, "partial")
        check("missing delivery withholds the bundle", partial["failed_builds"] == [producer["id"]] and
              not partial["publishable"] and not (dest / "bundle/release").exists())
        shutil.copyfile(shard["manifest"], delivered)
        complete = cli(args, 0, "success")
        check("delivering the selected manifest resumes through local bundle admission",
              complete["publishable"] and sha(Path(complete["bundle"]["manifest"])) == complete["bundle"]["manifest_sha256"])
        check("verified imports can be reused through the installed command",
              cli(args, 0, "success")["bundle"] == complete["bundle"])

        # A receiver can stage verified deliveries while its compiler hosts are offline.
        staged_dir, mixed = work / "staged-output", work / "staged-plan.json"
        darwin_job = native("mac-builder", "darwin/arm64")
        staged_input = work / "staged-delivery.json"
        delivery = dict(shard, driver="import", manifest=str(staged_input))
        encode(mixed, dict(single, builds=[darwin_job, delivery],
                           required_targets=["darwin/arm64", "linux/amd64"]))
        stage_args = [*route, "--plan", str(mixed), "--output-dir", str(staged_dir), "--json"]
        only = ["--only-job", delivery["id"]]
        cli(stage_args + ["--only-job", "unknown"], 4, "error")
        cli(stage_args + only + only, 4, "error")
        cli(stage_args + only + ["--only-job", darwin_job["id"]], 4, "error")
        check("invalid selections and a remote-required compiler start no stage", not staged_dir.exists())
        pending = cli(stage_args + only, 1, "partial")
        check("selected import failure and deferred compiler are distinct",
              pending["failed_builds"] == [delivery["id"]] and pending["deferred_builds"] == [darwin_job["id"]])
        shutil.copyfile(shard["manifest"], staged_input)
        staged = cli(stage_args + only, 0, "success")
        checkpoint = read(staged_dir / "state.json")
        check("selected import is durable without starting the deferred compiler",
              staged["status"] == "staged" and staged["publishable"] is False and
              staged["completed_builds"] == 1 and staged["selected_builds"] == [delivery["id"]] and
              checkpoint["jobs"][darwin_job["id"]]["attempts"] == [] and
              not (staged_dir / "bundle").exists() and not (staged_dir / "build-set.json").exists())
        staged_input.unlink()
        done = run(staged_dir, selected=mixed, extra=["--only-job", darwin_job["id"]])
        check("later compiler invocation assembles the original full matrix offline",
              done["publishable"] and done["plan_sha256"] == staged["plan_sha256"] and
              done["bundle"]["targets"] == ["darwin/arm64", "linux/amd64"] and
              read(staged_dir / "state.json")["jobs"][delivery["id"]] == checkpoint["jobs"][delivery["id"]])

        # The same producer's complete shard can cross hosts in one pinned ZIP.
        archive = work / "public-native.zip"
        artifact_dir = Path(shard["artifacts_dir"])
        inventory = read(delivered)["artifacts"]

        def pack(extra=None, change_bytes=False):
            with zipfile.ZipFile(archive, "w", compression=zipfile.ZIP_DEFLATED) as output:
                output.write(delivered, "build-manifest.json")
                for asset in inventory:
                    name = asset["name"]
                    if change_bytes:
                        output.writestr("artifacts/" + name, b"X" * asset["size_bytes"])
                    else:
                        output.write(artifact_dir / name, "artifacts/" + name)
                if extra:
                    output.writestr(extra, b"unexpected")

        pack()
        portable = dict(id=producer["id"], driver="import", targets=producer["targets"],
                        archive=str(archive), archive_sha256=sha(archive), manifest_sha256=sha(delivered))
        portable_plan = work / "portable.json"
        portable_dest = work / "portable-run"
        portable_args = [*route, "--plan", str(portable_plan), "--output-dir", str(portable_dest), "--json"]
        encode(portable_plan, dict(single, builds=[portable]))
        archive.rename(work / "in-transit.zip")
        cli([*portable_args, "--dry-run"], 0, "success")
        check("operators can review an archive plan before delivery", not portable_dest.exists())
        cli(portable_args, 1, "partial")
        (work / "in-transit.zip").rename(archive)
        recovered = cli(portable_args, 0, "success")
        check("archive import resumes and verifies the original producer manifest",
              recovered["publishable"] and sha(portable_dest / "completed" / producer["id"] /
                                                "build-manifest.json") == sha(delivered))
        archive.unlink()
        check("completed portable shard can be collected offline",
              cli(portable_args, 0, "success")["bundle"] == recovered["bundle"])
        pack()
        for label, mutations in (("archive-pin", {"archive_sha256": "0"*64}),
                                 ("manifest-pin", {"manifest_sha256": "0"*64}),
                                 ("unlisted", {}), ("payload-hash", {})):
            if label == "unlisted":
                pack(extra="artifacts/unselected")
            elif label == "payload-hash":
                pack(change_bytes=True)
            invalid = dict(portable, archive_sha256=sha(archive))
            invalid.update(mutations)
            encode(portable_plan, dict(single, builds=[invalid]))
            refused = work / ("refused-" + label)
            rejected = cli([*route, "--plan", str(portable_plan), "--output-dir", str(refused), "--json"],
                           1, "partial")
            check("portable " + label + " mismatch withholds the bundle",
                  not rejected["publishable"] and not (refused / "completed" / producer["id"]).exists())

        # Replace only the gh boundary. The coordinator downloads actual ZIP
        # bytes, verifies the retained manifest/payload, and assembles a bundle.
        pack()
        # A failed atomic shard publication must not discard the pinned
        # transport. Exercise the real collector and inject only a failed mv
        # at its final publication boundary, after all byte checks have run.
        move_tools = work / "import-move-tools"
        move_tools.mkdir()
        move = move_tools / "mv"
        move.write_text("#!/usr/bin/env python3\n" +
                        "import os, subprocess, sys, time\nfrom pathlib import Path\n" +
                        "if sys.argv[-1] == os.environ.get('DSR_TEST_IMPORT_BLOCK'):\n" +
                        "    Path(os.environ['DSR_TEST_IMPORT_REACHED']).write_text('verified')\n" +
                        "    while os.environ.get('DSR_TEST_IMPORT_STALL') == '1': time.sleep(.05)\n" +
                        "    if os.environ.get('DSR_TEST_IMPORT_PUBLISH') == '1':\n" +
                        "        subprocess.run([" + repr(shutil.which("mv")) + ", *sys.argv[1:]], check=True)\n" +
                        "    sys.exit(1)\n" +
                        "os.execv(" + repr(shutil.which("mv")) + ", ['mv', *sys.argv[1:]])\n")
        move.chmod(0o755)
        recovery_dest = work / "portable-admission-recovery"
        marker = work / "portable-admission-reached"
        public_env.update(PATH=str(move_tools) + os.pathsep + public_env["PATH"],
                          DSR_TEST_IMPORT_BLOCK=str(recovery_dest / "completed" / producer["id"]),
                          DSR_TEST_IMPORT_REACHED=str(marker))
        encode(portable_plan, dict(single, builds=[portable]))
        recovery_args = [*route, "--plan", str(portable_plan), "--output-dir", str(recovery_dest), "--json"]
        cli(recovery_args, 1, "partial")
        record = read(recovery_dest / "state.json")["jobs"][producer["id"]]
        candidate = record["candidate"]
        check("failed archive admission retains the exact selected input and original attempt",
              marker.read_text() == "verified" and candidate is not None and record["complete"] is None and
              len(record["attempts"]) == 1 and Path(candidate["manifest"]).is_file() and
              sha(Path(candidate["manifest"])) == portable["manifest_sha256"])
        public_env.pop("DSR_TEST_IMPORT_BLOCK")
        archive.rename(work / "offline-portable.zip")
        inputs = Path(candidate["manifest"]).parent.parent / "inputs.json"
        original_inputs = inputs.read_bytes()
        changed_inputs = read(inputs)
        changed_inputs["job"]["archive_sha256"] = "0" * 64
        encode(inputs, changed_inputs)
        cli(recovery_args, 1, "partial")
        check("offline recovery refuses changed transfer selection without creating a new attempt",
              len(read(recovery_dest / "state.json")["jobs"][producer["id"]]["attempts"]) == 1)
        inputs.write_bytes(original_inputs)
        state_file = recovery_dest / "state.json"
        original_state = state_file.read_bytes()
        changed_state = read(state_file)
        del changed_state["jobs"][producer["id"]]["attempts"][0]["archive_import"]
        encode(state_file, changed_state)
        cli(recovery_args, 1, "partial")
        refused = read(state_file)["jobs"][producer["id"]]
        check("a lost transfer binding cannot discard the held candidate or authorize reacquisition",
              refused["candidate"] == candidate and len(refused["attempts"]) == 1 and refused["complete"] is None)
        state_file.write_bytes(original_state)
        retained_payload = Path(candidate["artifacts_dir"]) / inventory[0]["name"]
        original_payload = retained_payload.read_bytes()
        retained_payload.write_bytes(b"X" * len(original_payload))
        cli(recovery_args, 1, "partial")
        damaged = read(recovery_dest / "state.json")["jobs"][producer["id"]]
        check("offline recovery refuses changed retained bytes without reacquiring or changing the pin",
              damaged["candidate"] == candidate and damaged["complete"] is None and
              len(damaged["attempts"]) == 1 and not (recovery_dest / "completed" / producer["id"]).exists())
        retained_payload.write_bytes(original_payload)
        restored = cli(recovery_args, 0, "success")
        resumed = read(recovery_dest / "state.json")["jobs"][producer["id"]]
        check("verified archive admission resumes offline without another transfer or attempt",
              restored["publishable"] and resumed["complete"] == candidate and resumed["candidate"] is None and
              len(resumed["attempts"]) == 1 and resumed["attempts"][0]["status"] == "completed" and
              sha(recovery_dest / "completed" / producer["id"] / "build-manifest.json") == portable["manifest_sha256"])
        (work / "offline-portable.zip").rename(archive)

        # Interrupt the live coordinator after candidate selection, with the
        # real collector suspended at its final atomic rename. This must keep
        # the exact same source for an explicitly requested offline retry.
        cancelled_dest = work / "portable-cancelled-admission"
        cancel_marker = work / "portable-cancel-reached"
        public_env.update(DSR_TEST_IMPORT_BLOCK=str(cancelled_dest / "completed" / producer["id"]),
                          DSR_TEST_IMPORT_REACHED=str(cancel_marker), DSR_TEST_IMPORT_STALL="1")
        cancel_args = [*route, "--plan", str(portable_plan), "--output-dir", str(cancelled_dest), "--json"]
        proc = subprocess.Popen([str(root / "dsr"), *cancel_args], env=public_env,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            deadline = time.monotonic() + 30
            while not cancel_marker.exists() and proc.poll() is None and time.monotonic() < deadline:
                time.sleep(.03)
            check("archive cancellation reaches verified candidate publication", cancel_marker.exists())
            proc.terminate()
            stdout, stderr = proc.communicate(timeout=12)
            check("archive admission cancellation retains the public interruption result",
                  proc.returncode == 5 and json.loads(stdout)["exit_code"] == 5)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.communicate(timeout=5)
        public_env.pop("DSR_TEST_IMPORT_BLOCK")
        public_env.pop("DSR_TEST_IMPORT_STALL")
        stopped = read(cancelled_dest / "state.json")["jobs"][producer["id"]]
        check("cancelled archive admission retains a resumable pinned source",
              stopped["candidate"] is not None and stopped["complete"] is None and
              Path(stopped["candidate"]["manifest"]).is_file() and len(stopped["attempts"]) == 1)
        archive.rename(work / "cancelled-offline.zip")
        cli(cancel_args, 0, "success")
        check("explicit retry completes a cancelled import without another acquisition attempt",
              len(read(cancelled_dest / "state.json")["jobs"][producer["id"]]["attempts"]) == 1)
        (work / "cancelled-offline.zip").rename(archive)

        lost_ack_dest = work / "portable-lost-acknowledgement"
        public_env.update(DSR_TEST_IMPORT_BLOCK=str(lost_ack_dest / "completed" / producer["id"]),
                          DSR_TEST_IMPORT_REACHED=str(work / "lost-ack-reached"), DSR_TEST_IMPORT_PUBLISH="1")
        lost_ack_args = [*route, "--plan", str(portable_plan), "--output-dir", str(lost_ack_dest), "--json"]
        cli(lost_ack_args, 1, "partial")
        lost_ack = read(lost_ack_dest / "state.json")["jobs"][producer["id"]]
        transport_stage = Path(lost_ack["candidate"]["manifest"]).parent
        check("lost archive acknowledgement retains both atomic shard and selected source",
              lost_ack["complete"] is None and transport_stage.is_dir() and
              (lost_ack_dest / "completed" / producer["id"]).is_dir())
        public_env.pop("DSR_TEST_IMPORT_BLOCK")
        public_env.pop("DSR_TEST_IMPORT_PUBLISH")
        archive.rename(work / "lost-ack-offline.zip")
        cli(lost_ack_args, 0, "success")
        settled = read(lost_ack_dest / "state.json")["jobs"][producer["id"]]
        check("lost acknowledgement revalidates the shard and retires its transport after durable completion",
              settled["complete"] == lost_ack["candidate"] and settled["candidate"] is None and
              settled["attempts"][0]["status"] == "completed" and len(settled["attempts"]) == 1 and
              not transport_stage.exists())
        (work / "lost-ack-offline.zip").rename(archive)
        transport_pin = sha(archive)
        service = work / "actions-service"
        service.mkdir()
        gh = service / "gh"
        gh.write_text("""#!/usr/bin/env python3
import os, sys
from pathlib import Path
root = Path(os.environ["DSR_ACTIONS_FIXTURE"])
if sys.argv[1:6] != ["api", "--hostname", "github.com", "--method", "GET"] or len(sys.argv) != 7:
    sys.exit(2)
endpoint = sys.argv[6]
with (root / "calls").open("a") as log:
    print(endpoint, file=log)
if os.environ.get("DSR_ACTIONS_OFFLINE") == "1":
    sys.exit(8)
prefix = "repos/owner/demo/actions/artifacts/57"
files = {prefix: "metadata.json", prefix + "/zip": "delivery.zip"}
if endpoint not in files:
    sys.exit(2)
sys.stdout.buffer.write((root / files[endpoint]).read_bytes())
""")
        gh.chmod(0o755)
        shutil.copyfile(archive, service / "delivery.zip")
        executable_name = inventory[0]["name"]
        (artifact_dir / executable_name).chmod(0o755)
        exported = subprocess.run([str(root / "dsr"), "--json", "release", "export-build",
                                   "--repo", single["repo"], "--id", producer["id"], "--manifest", str(delivered),
                                   "--artifacts", str(artifact_dir), "--github-run-id", "91", "--github-artifact-id", "57",
                                   "--github-artifact-sha256", "sha256:" + transport_pin],
                                  env=public_env, capture_output=True, text=True, check=True)
        hosted_plan = json.loads(exported.stdout)["details"]["plan"]
        actions_job = hosted_plan["builds"][0]
        check("producer binds the Actions transport to its original verified manifest",
              hosted_plan["repo"] == single["repo"] and hosted_plan["source_sha"] == single["source_sha"] and
              actions_job["archive_sha256"] == transport_pin and actions_job["manifest_sha256"] == sha(delivered))
        registry = dict(id=57, expired=False, digest="sha256:" + transport_pin,
                        size_in_bytes=archive.stat().st_size,
                        workflow_run=dict(id=91, repository_id=123, head_repository_id=123, head_sha=plan["source_sha"]))
        encode(service / "metadata.json", registry)
        encode(portable_plan, hosted_plan)
        public_env.update(PATH=str(service) + os.pathsep + public_env["PATH"], DSR_ACTIONS_FIXTURE=str(service))
        def remote(output, *extra, exit_code=0, status="success"):
            return cli([*route, "--plan", str(portable_plan), "--output-dir", str(output), "--json", *extra],
                       exit_code, status)
        ci_dest = work / "actions-run"
        remote(ci_dest, "--dry-run")
        check("GitHub artifact preview performs no API requests", not (service / "calls").exists())
        hosted = remote(ci_dest)
        check("GitHub acquisition uses the pinned repository and artifact ID",
              hosted["publishable"] and (service / "calls").read_text().splitlines() ==
              ["repos/owner/demo/actions/artifacts/57", "repos/owner/demo/actions/artifacts/57/zip"])
        # Ordinary CI producers may upload just the selected binaries. Their
        # original manifest can be transferred and reviewed independently.
        sidecar = work / "reviewed-actions-manifest.json"
        shutil.copyfile(delivered, sidecar)
        transport = service / "delivery.zip"
        with zipfile.ZipFile(transport, "w", zipfile.ZIP_DEFLATED) as flat:
            for entry in inventory:
                member = zipfile.ZipInfo(entry["name"])
                member.create_system = 3
                member.external_attr = 0o644 << 16
                flat.writestr(member, (artifact_dir / entry["name"]).read_bytes())
        pin = sha(transport)
        encode(service / "metadata.json", dict(registry, size_in_bytes=transport.stat().st_size, digest="sha256:" + pin))
        exported_sidecar = subprocess.run([str(root / "dsr"), "--json", "release", "export-build",
            "--repo", single["repo"], "--id", producer["id"], "--manifest", str(sidecar),
            "--artifacts", str(artifact_dir), "--github-run-id", "91", "--github-artifact-id", "57",
            "--github-artifact-sha256", pin, "--detached-manifest"], env=public_env,
            capture_output=True, text=True, check=True)
        detached_plan = json.loads(exported_sidecar.stdout)["details"]["plan"]
        detached = detached_plan["builds"][0]
        check("exported payload-only plan names its portable pinned manifest",
              detached["manifest"] == sidecar.name and detached["manifest_sha256"] == sha(sidecar))
        encode(portable_plan, dict(single, builds=[dict(detached, manifest_sha256="0"*64)]))
        calls_before = (service / "calls").read_bytes()
        remote(work / "actions-wrong-manifest", exit_code=1, status="partial")
        check("wrong detached manifest stops before GitHub acquisition", (service / "calls").read_bytes() == calls_before)
        encode(portable_plan, detached_plan)
        detached_dest = work / "actions-detached"
        check("independent manifest admits a flat Actions delivery", remote(detached_dest)["publishable"])
        check("producer-selected executable survives hosted 0644 metadata",
              executable_name in actions_job["executable_assets"] and
              (detached_dest / "bundle" / "release" / "artifacts" / executable_name).stat().st_mode & 0o111)
        sidecar.unlink()
        public_env["DSR_ACTIONS_OFFLINE"] = "1"
        calls_before = (service / "calls").read_bytes()
        check("verified CI artifacts resume after the service and manifest go offline",
              remote(detached_dest)["publishable"] and (service / "calls").read_bytes() == calls_before)
        public_env.pop("DSR_ACTIONS_OFFLINE")
        shutil.copyfile(archive, transport)
        encode(service / "metadata.json", registry)
        encode(portable_plan, dict(single, builds=[actions_job]))
        for key, new_value in (("expired", True), ("digest", "sha256:" + "0"*64), ("id", 58),
                               ("workflow_run.id", 92), ("workflow_run.head_sha", "b"*40),
                               ("workflow_run.head_repository_id", 111)):
            changed = json.loads(json.dumps(registry))
            if key.startswith("workflow_run."):
                changed["workflow_run"][key.split(".")[1]] = new_value
            else:
                changed[key] = new_value
            encode(service / "metadata.json", changed)
            count = len((service / "calls").read_text().splitlines())
            result = remote(work / ("rejected-ci-" + key), exit_code=1, status="partial")
            check("GitHub " + key + " mismatch is rejected before download",
                  not result["publishable"] and len((service / "calls").read_text().splitlines()) == count + 1)
        encode(service / "metadata.json", registry)
        (service / "delivery.zip").write_bytes(archive.read_bytes()[:-1])
        check("truncated GitHub transfer withholds release",
              not remote(work / "truncated-ci", exit_code=1, status="partial")["publishable"])
        (service / "delivery.zip").write_bytes(archive.read_bytes())
        hosted_recovery = work / "actions-admission-recovery"
        public_env.update(DSR_TEST_IMPORT_BLOCK=str(hosted_recovery / "completed" / producer["id"]),
                          DSR_TEST_IMPORT_REACHED=str(work / "hosted-admission-reached"))
        remote(hosted_recovery, exit_code=1, status="partial")
        pending_hosted = read(hosted_recovery / "state.json")["jobs"][producer["id"]]
        check("failed hosted artifact admission retains its downloaded pinned candidate",
              pending_hosted["candidate"] is not None and
              Path(pending_hosted["candidate"]["manifest"]).is_file() and pending_hosted["complete"] is None)
        public_env.pop("DSR_TEST_IMPORT_BLOCK")
        public_env["DSR_ACTIONS_OFFLINE"] = "1"
        calls_before = (service / "calls").read_bytes()
        hosted_recovered = remote(hosted_recovery)
        check("hosted artifact admission resumes without metadata or archive requests",
              hosted_recovered["publishable"] and (service / "calls").read_bytes() == calls_before and
              len(read(hosted_recovery / "state.json")["jobs"][producer["id"]]["attempts"]) == 1)
        gh.unlink()
        calls_before = (service / "calls").read_bytes()
        check("completed GitHub artifact works offline",
              remote(ci_dest)["bundle"] == hosted["bundle"] and (service / "calls").read_bytes() == calls_before)

    if os.environ.get("DSR_TEST_PUBLIC_BUILD_PLAN_ONLY") == "1":
        public_cli_cases()
        print(f"Public build-plan CLI: {passes} passed", flush=True)
        shutil.rmtree(work)
        sys.exit(0)

    def supervisor_signal_cases():
        # The native compiler remains the explicit driver fixture above. Inject
        # real process signals at named filesystem boundaries in the unmodified
        # coordinator, avoiding a race with scheduler or filesystem speed.
        hooks = work / 'supervisor-signal-hooks'
        hooks.mkdir()
        (hooks / 'sitecustomize.py').write_text(r'''
import json
import os
import signal

original_open, original_link = os.open, os.link

def inject(point, selected):
    if (os.environ.get("DSR_TEST_SUPERVISOR_POINT") != point or
            os.fspath(selected) != os.environ.get("DSR_TEST_SUPERVISOR_PATH")):
        return
    try:
        descriptor = original_open(os.environ["DSR_TEST_SUPERVISOR_MARKER"],
                                   os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    except FileExistsError:
        return
    signals = [int(value) for value in os.environ["DSR_TEST_SUPERVISOR_SIGNALS"].split(",")]
    try:
        os.write(descriptor, json.dumps({"pid": os.getpid(), "point": point,
                 "path": os.fspath(selected), "signals": signals,
                 "blocked": sorted(int(sig) for sig in signal.pthread_sigmask(signal.SIG_BLOCK, []))}).encode())
    finally:
        os.close(descriptor)
    for selected_signal in signals:
        os.kill(os.getpid(), selected_signal)

def observe_open(selected, flags, *args, **kwargs):
    descriptor = original_open(selected, flags, *args, **kwargs)
    if flags & os.O_NOFOLLOW:
        inject("observation", selected)
    return descriptor

def publish_link(source, destination, *args, **kwargs):
    result = original_link(source, destination, *args, **kwargs)
    inject("publication", destination)
    return result

os.open, os.link = observe_open, publish_link
''')
        selected = work / 'supervisor-signal-plan.json'
        encode(selected, dict(plan, required_targets=a['targets'], builds=[a]))
        controls['linux'].write_text('good')

        def environment(folder, point, signals):
            attempt = folder / 'attempts/linux/000001'
            target = attempt / ('stdout.json' if point == 'observation' else 'driver-exit.json')
            return dict(fixture_env, PYTHONPATH=str(hooks),
                        DSR_TEST_SUPERVISOR_POINT=point, DSR_TEST_SUPERVISOR_PATH=str(target),
                        DSR_TEST_SUPERVISOR_MARKER=str(work / (folder.name + '.signal.json')),
                        DSR_TEST_SUPERVISOR_SIGNALS=','.join(str(sig) for sig in signals))

        for label, signals in (('int', [2]), ('term', [15]), ('hup', [1]), ('first-int', [2, 15])):
            folder = work / ('supervisor-' + label)
            result = run(folder, 1, selected, env=environment(folder, 'observation', signals))
            receipt_path = folder / 'attempts/linux/000001/driver-exit.json'
            receipt = read(receipt_path)
            record = read(folder / 'state.json')['jobs']['linux']
            injection = read(work / (folder.name + '.signal.json'))
            check(label + ': real signal reaches a separate supervisor before sealing',
                  injection['pid'] != os.getpid() and injection['point'] == 'observation' and
                  all(sig not in injection['blocked'] for sig in signals))
            check(label + ': cancellation retains true successful driver wait status',
                  receipt['wait_status'] == 0 and receipt['supervisor_signal'] == signals[0] and
                  receipt['exit_code'] == 128 + signals[0] and
                  record['attempts'][0]['exit_code'] == 128 + signals[0])
            check(label + ': interrupted supervision cannot become publishable',
                  not result['publishable'] and result['failed_builds'] == ['linux'] and
                  record['complete'] is None and record['candidate'] is None and
                  not (folder / 'completed/linux').exists() and not (folder / 'bundle').exists())

            if label == 'term':
                saved_receipt = receipt_path.read_bytes()
                saved_state = read(folder / 'state.json')
                before_events = trace.read_bytes()
                for invalid in (True, None, 0, 9, '15'):
                    damaged = dict(receipt, supervisor_signal=invalid,
                                   exit_code=128 + invalid if isinstance(invalid, int) else 0)
                    encode(receipt_path, damaged)
                    # Reproduce interruption before the first observation pin,
                    # so the production schema gate, not hash drift, is tested.
                    replay = json.loads(json.dumps(saved_state))
                    previous = replay['jobs']['linux']['attempts'][0]
                    previous.update(status='running', exit_code=None, completion_pending=True)
                    previous.pop('driver_exit_sha256', None)
                    encode(folder / 'state.json', replay)
                    refusal = run(folder, 1, selected)
                    refused_record = read(folder / 'state.json')['jobs']['linux']
                    check('invalid supervisor signal ' + repr(invalid) + ' cannot authorize recovery',
                          not refusal['publishable'] and refused_record['complete'] is None and
                          len(refused_record['attempts']) == 1 and trace.read_bytes() == before_events and
                          'invalid or unrelated driver exit receipt' in run.stderr)
                receipt_path.write_bytes(saved_receipt)
                encode(folder / 'state.json', saved_state)

            observed = receipt_path.read_bytes()
            completed = run(folder, selected=selected)
            check(label + ': explicit healthy retry retains cancellation and runs one fresh attempt',
                  completed['publishable'] and receipt_path.read_bytes() == observed and
                  [(item['status'], item['exit_code']) for item in
                   read(folder / 'state.json')['jobs']['linux']['attempts']] ==
                  [('failed', 128 + signals[0]), ('completed', 0)])

        folder = work / 'supervisor-post-seal'
        result = run(folder, selected=selected, env=environment(folder, 'publication', [15]))
        receipt = read(folder / 'attempts/linux/000001/driver-exit.json')
        injection = read(work / (folder.name + '.signal.json'))
        check('a signal within receipt publication is deferred until sealing finishes',
              injection['point'] == 'publication' and 15 in injection['blocked'] and
              receipt['wait_status'] == 0 and receipt['exit_code'] == 0 and
              'supervisor_signal' not in receipt and result['publishable'])
        before_events = trace.read_bytes()
        completed = run(folder, selected=selected)
        check('post-seal cancellation cannot revoke a verified receipt or force recompilation',
              completed['publishable'] and trace.read_bytes() == before_events and
              len(read(folder / 'state.json')['jobs']['linux']['attempts']) == 1)

    def supervisor_deadline_cases():
        # A hostile/incompatible PATH timeout must never sit between the real
        # driver and its already-owned supervisor. The payload processes,
        # signals, monotonic clocks, evidence files and recovery are real.
        shadow = work / 'timeout-shadow'
        shadow.mkdir()
        timeout_marker = work / 'external-timeout-called'
        timeout_program = shadow / 'timeout'
        timeout_program.write_text('#!/usr/bin/env python3\nfrom pathlib import Path\n'
                                   + 'Path(' + repr(str(timeout_marker)) + ').write_text("called")\n'
                                   + 'raise SystemExit(2)\n')
        timeout_program.chmod(0o700)
        environment = dict(fixture_env, PATH=str(shadow) + os.pathsep + fixture_env['PATH'])
        selected = work / 'owned-deadline-plan.json'
        selected_plan = dict(plan, required_targets=a['targets'], builds=[dict(a, timeout=1)])
        encode(selected, selected_plan)

        def dead(pid):
            status = Path('/proc') / str(pid) / 'stat'
            return not status.exists() or status.read_text().split(') ', 1)[1].split()[0] == 'Z'

        for mode, statuses, expired in (('exit2', (2,), False), ('exit124', (124,), False),
                                        ('slow', (-15, 143), True), ('slow-zero', (0,), True),
                                        ('slow-resistant', (-9, 137), True)):
            controls['linux'].write_text(mode)
            folder = work / ('owned-' + mode)
            started = time.monotonic()
            result = run(folder, 1, selected, env=environment)
            elapsed = time.monotonic() - started
            receipt_path = folder / 'attempts/linux/000001/driver-exit.json'
            receipt = read(receipt_path)
            record = read(folder / 'state.json')['jobs']['linux']
            check(mode + ': retains the actual driver wait status', receipt['wait_status'] in statuses)
            check(mode + ': deadline evidence agrees with the effective failure',
                  (receipt.get('deadline_exceeded') is True if expired else 'deadline_exceeded' not in receipt) and
                  receipt['exit_code'] == (124 if expired else statuses[0]) and
                  record['attempts'][0]['exit_code'] == receipt['exit_code'])
            check(mode + ': failed or overdue drivers cannot publish a bundle',
                  not result['publishable'] and record['complete'] is None and record['candidate'] is None and
                  not (folder / 'completed/linux').exists() and not (folder / 'bundle').exists())
            if expired:
                check(mode + ': compiler descendants stop before the receipt is used',
                      dead(int(Path(str(controls['linux']) + '.pid').read_text())))
            if mode == 'slow-resistant':
                check('deadline keeps the existing five-second TERM grace before KILL', elapsed >= 5.8)
            if mode == 'slow-zero':
                saved_receipt = receipt_path.read_bytes()
                saved_state = read(folder / 'state.json')
                before_events = trace.read_bytes()
                for invalid in (False, None, 0, 1, 'true'):
                    encode(receipt_path, dict(receipt, deadline_exceeded=invalid))
                    replay = json.loads(json.dumps(saved_state))
                    previous = replay['jobs']['linux']['attempts'][0]
                    previous.update(status='running', exit_code=None, completion_pending=True)
                    previous.pop('driver_exit_sha256', None)
                    encode(folder / 'state.json', replay)
                    refusal = run(folder, 1, selected, env=environment)
                    refused = read(folder / 'state.json')['jobs']['linux']
                    check('invalid deadline marker ' + repr(invalid) + ' cannot authorize recovery',
                          not refusal['publishable'] and refused['complete'] is None and
                          len(refused['attempts']) == 1 and trace.read_bytes() == before_events and
                          'invalid or unrelated driver exit receipt' in run.stderr)
                receipt_path.write_bytes(saved_receipt)
                encode(folder / 'state.json', saved_state)
                controls['linux'].write_text('good')
                completed = run(folder, selected=selected, env=environment)
                check('explicit retry retains exact deadline evidence and runs one fresh attempt',
                      completed['publishable'] and receipt_path.read_bytes() == saved_receipt and
                      [(item['status'], item['exit_code']) for item in
                       read(folder / 'state.json')['jobs']['linux']['attempts']] ==
                      [('failed', 124), ('completed', 0)])
        for label, mode, after_deadline in (('cancel-before-deadline', 'slow', False),
                                             ('cancel-during-grace', 'slow-resistant', True)):
            controls['linux'].write_text(mode)
            selected_plan['builds'][0]['timeout'] = 1 if after_deadline else 20
            encode(selected, selected_plan)
            folder = work / label
            before_events = len(trace.read_text().splitlines())
            # Use the host PATH here as well: this reproduces signal rewriting
            # by a real incompatible timeout provider, when one is installed.
            proc = subprocess.Popen(['bash', str(script), '--plan', str(selected),
                                     '--output-dir', str(folder)], env=fixture_env,
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            try:
                until = time.monotonic() + 10
                phase = 'term' if after_deadline else 'descendant-ready'
                while time.monotonic() < until:
                    events = [json.loads(row) for row in trace.read_text().splitlines()[before_events:]]
                    if any(event['phase'] == phase for event in events):
                        break
                    if proc.poll() is not None:
                        break
                    time.sleep(0.02)
                check(label + ': real driver reaches the requested cancellation boundary',
                      any(event['phase'] == phase for event in events) and proc.poll() is None)
                proc.send_signal(signal.SIGTERM)
                out, err = proc.communicate(timeout=10)
                check(label + ': public cancellation remains terminal',
                      proc.returncode == 5 and json.loads(out)['exit_code'] == 5)
            finally:
                if proc.poll() is None:
                    proc.terminate()
                    proc.communicate(timeout=10)
            receipt = read(folder / 'attempts/linux/000001/driver-exit.json')
            check(label + ': supervisor signal outranks deadline without replacing driver status',
                  receipt['supervisor_signal'] == 15 and receipt['exit_code'] == 143 and
                  receipt['wait_status'] in ((-9, 137) if after_deadline else (-15, 143)) and
                  (receipt.get('deadline_exceeded') is True if after_deadline else 'deadline_exceeded' not in receipt))
            check(label + ': no descendant survives or completed shard appears',
                  dead(int(Path(str(controls['linux']) + '.pid').read_text())) and
                  not (folder / 'completed/linux').exists() and not (folder / 'bundle').exists())
        check('release supervision never invokes the PATH timeout provider', not timeout_marker.exists())
        controls['linux'].write_text('good')

    if os.environ.get('DSR_BUILD_DEADLINE_ONLY') == '1':
        supervisor_deadline_cases()
        print(f'Owned deadline receipt tests: {passes} passed, 0 failed', flush=True)
        print('Retained fixtures: ' + str(work), flush=True)
        sys.exit(0)
    if os.environ.get('DSR_BUILD_SUPERVISOR_ONLY') == '1':
        supervisor_signal_cases()
        print(f'Supervisor signal receipt tests: {passes} passed, 0 failed', flush=True)
        print('Retained fixtures: ' + str(work), flush=True)
        sys.exit(0)
    output = work/'builds'
    result = run(output, extra=('--dry-run','--jobs','2'))
    check('planning starts no builders and creates no state', result['status']=='planned' and not output.exists() and not trace.exists())
    # The real coordinator must transfer an unexported shell planning flag to
    # its Python interpreter. This case exercises planning, never a builder.
    planning = subprocess.run(['bash', '-c',
        'unset DRY_RUN; DRY_RUN=true; export RCH_REQUIRE_REMOTE=1; '
        'source "$1" || exit $?; release_build_plan "${@:2}"',
        'unexported-dry-run', str(script), '--plan', str(planfile), '--output-dir', str(output)],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=45)
    print(planning.stderr.decode(), file=sys.stderr, end='')
    check('unexported DRY_RUN reaches the interpreter', planning.returncode == 0)
    planned = json.loads(planning.stdout)
    check('unexported DRY_RUN cannot dispatch or create coordinator state',
          planned['kind']=='dsr-release-builds' and planned['status']=='planned' and
          planned['dry_run'] and not planned['publishable'] and not output.exists() and not trace.exists())
    refused = run(output, 4, env=dict(os.environ, DRY_RUN='false', RCH_REQUIRE_REMOTE='1'))
    check('coordinator policy refusal retains the finalizer envelope before mutation',
          refused['kind']=='dsr-release-builds' and refused['reason_code']=='RCH_REQUIRED_NATIVE_UNAVAILABLE' and
          not refused['publishable'] and not output.exists() and not trace.exists())
    local_policy = subprocess.run(['bash', '-c',
        'unset RCH_REQUIRE_REMOTE DRY_RUN; RCH_REQUIRE_REMOTE=1; '
        'source "$1" || exit $?; release_build_plan "${@:2}"',
        'unexported-remote-policy', str(script), '--plan', str(planfile), '--output-dir', str(output)],
        env=fixture_env, capture_output=True, timeout=45)
    check('unexported required-remote shell policy cannot dispatch or create state',
          local_policy.returncode == 4 and
          json.loads(local_policy.stdout)['reason_code']=='RCH_REQUIRED_NATIVE_UNAVAILABLE' and
          not output.exists() and not trace.exists())
    for driver in ('dsr', 'xwin'):
        compilation_plan = dict(plan, builds=[next(job for job in plan['builds'] if job['driver'] == driver)])
        compilation_plan['required_targets'] = compilation_plan['builds'][0]['targets']
        selected = work / (driver + '-policy-plan.json')
        encode(selected, compilation_plan)
        refusal = run(output, 4, selected=selected,
                      env=dict(fixture_env, RCH_REQUIRE_REMOTE='1'))
        check(driver + '-only required-remote plan refuses before state or driver dispatch',
              refusal['reason_code']=='RCH_REQUIRED_NATIVE_UNAVAILABLE' and
              not refusal['publishable'] and not output.exists() and not trace.exists())
    controls['windows'].write_text('fail')
    barrier = work/'parallel-start'; barrier.mkdir()
    env = dict(fixture_env, DSR_CONFIG_FILE='/wrong', DSR_REPOS_FILE='/wrong', DSR_HOSTS_FILE='/wrong',
               RELEASE_BUILDS_TEST_START_BARRIER=str(barrier))
    result = run(output,1,extra=('--jobs','2'),env=env)
    check('independent successes survive a failed builder', result['completed_builds']==2 and result['failed_builds']==['windows'])
    check('incomplete matrix has no publishable bundle', not (output/'bundle').exists() and not result['publishable'])
    state = read(output/'state.json')
    check('compiler status is retained per attempt', state['jobs']['windows']['attempts'][0]['exit_code']==42)
    check('feature input ordering and duplicates normalize before a retry can observe them',
          next(j for j in read(output/'plan.json')['builds'] if j['id']=='windows')['features'] ==
          ['demo-package/cli','demo-package/tls'])
    events = [json.loads(line) for line in trace.read_text().splitlines()]
    live = maximum = 0
    for item in events:
        live += 1 if item['phase']=='start' else -1
        maximum = max(maximum, live)
    check('two workers actually overlap without exceeding bound', maximum==2)
    controls['windows'].write_text('good')
    before = len(events)
    result = run(output,extra=('--jobs','3'))
    new_events=[json.loads(line) for line in trace.read_text().splitlines()[before:]]
    check('retry executes only the failed driver', {e['job'] for e in new_events}=={'windows'})
    check('all targets reach the existing bundle collector', result['bundle']['targets']==sorted(plan['required_targets']))
    check('large producer evidence survives full execution/aggregation', Path(result['bundle']['manifest']).stat().st_size>450000)
    check('complete manifests are pinned only after successful execution', all(sha(Path(j['manifest']))==j['manifest_sha256'] for j in read(output/'build-set.json')['builds']))
    windows_environment = next(e for e in read(Path(result['bundle']['manifest']))['build_environments']
                               if e['target']=='windows/arm64')
    check('custom Cargo profile reaches the driver and retained aggregate command',
          windows_environment['command'][1:6] == ['xwin','build','--profile','ship','--locked'])
    check('selected Cargo features survive publication-manifest aggregation',
          next(e for e in read(Path(result['bundle']['manifest']))['build_environments'] if e['target']=='windows/arm64')['feature_selection'] ==
          {'features':['demo-package/cli','demo-package/tls'],'all_features':True,'no_default_features':True})
    before_trace=trace.read_bytes()
    before_hash=result['bundle']['manifest_sha256']
    # Original compiler outputs are no longer the checkpoint authority.
    original=output/'attempts/linux/000001/output'
    original.rename(original.with_name('removed-output'))
    result = run(output)
    check('completed builds are independently verified without recompilation', trace.read_bytes()==before_trace and result['bundle']['manifest_sha256']==before_hash)
    reordered=json.loads(json.dumps(plan)); reordered['builds'].reverse(); reordered['required_targets'].reverse()
    next(j for j in reordered['builds'] if j['id']=='windows')['features'].reverse()
    encode(work/'reordered.json',reordered)
    result=run(output,selected=work/'reordered.json')
    check('plan ordering does not change recovery identity', result['bundle']['manifest_sha256']==before_hash)
    changed=json.loads(json.dumps(plan)); changed['builds'][0]['timeout']=12; encode(work/'changed.json',changed)
    run(output,2,work/'changed.json')
    check('changed plans cannot reuse completed work', trace.read_bytes()==before_trace)
    for key, replacement in (('profile','dev'), ('features',['demo-package/cli']), ('all_features',False), ('no_default_features',False)):
        changed=json.loads(json.dumps(plan))
        next(j for j in changed['builds'] if j['id']=='windows')[key]=replacement
        encode(work/'changed-features.json',changed)
        run(output,2,work/'changed-features.json')
        check(key+' cannot change when reusing completed compilation',trace.read_bytes()==before_trace)
    checkpoint=output/'completed/linux/artifacts/demo-linux-amd64.bin'
    original_bytes=checkpoint.read_bytes(); checkpoint.write_bytes(b'corrupted')
    run(output,7)
    check('checkpoint corruption fails before any new builder', trace.read_bytes()==before_trace)
    checkpoint.write_bytes(original_bytes)
    # Simulate lost acknowledgement after atomic import but before state update.
    state=read(output/'state.json'); state['jobs']['linux']['candidate']=state['jobs']['linux']['complete']; state['jobs']['linux']['complete']=None
    state['jobs']['linux']['attempts'][-1].update(status='running',exit_code=None); encode(output/'state.json',state)
    run(output)
    check('interrupted import completion is reconciled without rebuilding', trace.read_bytes()==before_trace and read(output/'state.json')['jobs']['linux']['complete'] is not None)
    # Drive individual native failure gates through the real collector.
    single=dict(plan,required_targets=a['targets'],builds=[a]); encode(work/'single.json',single)
    for mode in ('wrong-source','bad-hash','diagnostic','config-drift','extra-config','silent','wrong-receipt','null-details','array-details'):
        controls['linux'].write_text(mode)
        folder=work/('reject-'+mode)
        run(folder,1,work/'single.json')
        check(mode+' never admits a completed checkpoint', not (folder/'completed/linux').exists() and not (folder/'bundle').exists())
    controls['linux'].write_text('null-details')
    mixed = dict(plan, required_targets=['linux/amd64', 'darwin/arm64'], builds=[a, b])
    encode(work/'malformed-mixed.json', mixed)
    result = run(work/'malformed-mixed', 1, work/'malformed-mixed.json', extra=('--jobs', '2'))
    check('malformed completion does not cancel an independent successful job',
          result['failed_builds']==['linux'] and result['completed_builds']==1 and
          (work/'malformed-mixed/completed/darwin/build-manifest.json').is_file())
    controls['linux'].write_text('good')
    feature_only=dict(plan,required_targets=windows['targets'],builds=[windows]); encode(work/'feature-only.json',feature_only)
    for mode in ('profile-drift','profile-missing','profile-duplicate','feature-drift','feature-missing','feature-boolean'):
        controls['windows'].write_text(mode)
        folder=work/('reject-'+mode)
        run(folder,1,work/'feature-only.json')
        check(mode+' cannot admit a manifest with different Cargo build selections',
              not (folder/'completed/windows').exists() and not (folder/'bundle').exists())
    controls['windows'].write_text('good')
    default_features=json.loads(json.dumps(feature_only))
    for key in ('features','all_features','no_default_features','profile'):
        del default_features['builds'][0][key]
    encode(work/'default-features.json',default_features)
    run(work/'default-features',selected=work/'default-features.json')
    check('omitted options match an explicitly recorded default Cargo selection',
          read(work/'default-features/completed/windows/build-manifest.json')['build_environments'][0]['feature_selection'] ==
          {'features':[],'all_features':False,'no_default_features':False})
    explicit_release=json.loads(json.dumps(default_features))
    explicit_release['builds'][0]['profile']='release'
    encode(work/'release-profile.json',explicit_release)
    before_trace=trace.read_bytes()
    run(work/'default-features',selected=work/'release-profile.json')
    check('explicit release profile reuses an omitted-profile build', trace.read_bytes()==before_trace)
    controls['windows'].write_text('feature-reverse')
    run(work/'feature-reverse',1,work/'default-features.json')
    check('default feature plan rejects a producer that explicitly disables defaults',
          not (work/'feature-reverse/completed/windows').exists() and not (work/'feature-reverse/bundle').exists())
    controls['windows'].write_text('good')
    for label, key, value in (
        ('path-profile','profile','../ship'),
        ('numeric-profile','profile',1),
        ('string-features','features','demo-package/cli'),
        ('empty-feature','features',['']),
        ('joined-features','features',['cli,tls']),
        ('path-feature','features',['../cli']),
        ('expression-feature','features',['dep:cli']),
        ('control-feature','features',['cli\ntls']),
        ('string-all','all_features','true'),
        ('numeric-default','no_default_features',1),
    ):
        invalid=json.loads(json.dumps(feature_only)); invalid['builds'][0][key]=value
        encode(work/'invalid-features.json',invalid)
        folder=work/('invalid-'+label); before_trace=trace.read_bytes()
        run(folder,4,work/'invalid-features.json')
        check(label+' fails before starting a builder or creating state', not folder.exists() and trace.read_bytes()==before_trace)
    # Both Windows platforms use the same coordinator and complete collector;
    # only the compiler protocol is substituted, just as in the ARM64 cases.
    architecture_jobs = []
    for platform, triple in (('windows/amd64','x86_64-pc-windows-msvc'), ('windows/arm64','aarch64-pc-windows-msvc')):
        identity = platform.replace('/', '-')
        controls[identity] = work/('control-'+identity)
        controls[identity].write_text('good')
        toolchain_file = work/('toolchain-'+identity+'.json')
        encode(toolchain_file, {'id':identity,'trace':str(trace),'control':str(controls[identity]),'target':triple})
        job = json.loads(json.dumps(windows))
        job.update(id=identity, targets=[platform], toolchain_manifest=str(toolchain_file), toolchain_sha256=sha(toolchain_file))
        del job['asset_name']
        architecture_jobs.append(job)
    architecture_plan = dict(plan, required_targets=['windows/amd64','windows/arm64'], builds=architecture_jobs,
        required_assets=[{'name':'demo-'+triple+'.exe','target':platform,'archive_format':'binary'} for platform, triple in
                         (('windows/amd64','x86_64-pc-windows-msvc'), ('windows/arm64','aarch64-pc-windows-msvc'))])
    architecture_file = work/'architectures.json'; encode(architecture_file, architecture_plan)
    architecture_output = work/'architectures'
    before_trace = trace.read_bytes()
    result = run(architecture_output, selected=architecture_file, extra=('--dry-run','--jobs','2'))
    check('AMD64 and ARM64 jobs partition a single Windows plan without starting compilers',
          result['plan']['required_targets']==['windows/amd64','windows/arm64'] and
          not architecture_output.exists() and trace.read_bytes()==before_trace)
    controls['windows-amd64'].write_text('fail')
    result = run(architecture_output, 1, architecture_file, extra=('--jobs','2'))
    arm_manifest = architecture_output/'completed/windows-arm64/build-manifest.json'
    arm_hash = sha(arm_manifest)
    check('one failed Windows architecture preserves the other completed architecture',
          result['failed_builds']==['windows-amd64'] and result['completed_builds']==1 and
          not (architecture_output/'bundle').exists())
    controls['windows-amd64'].write_text('good')
    before_events = len(trace.read_text().splitlines())
    result = run(architecture_output, selected=architecture_file, extra=('--jobs','2'))
    new_events = [json.loads(line) for line in trace.read_text().splitlines()[before_events:]]
    check('retry compiles only AMD64 and preserves the ARM64 checkpoint',
          {e['job'] for e in new_events}=={'windows-amd64'} and sha(arm_manifest)==arm_hash)
    aggregate = read(Path(result['bundle']['manifest']))
    check('both target-specific default asset names survive the complete collector',
          result['bundle']['targets']==['windows/amd64','windows/arm64'] and
          sorted([{k:a[k] for k in ('name','target','archive_format')} for a in aggregate['artifacts']], key=lambda a:a['name']) ==
          sorted(architecture_plan['required_assets'], key=lambda a:a['name']))
    check('aggregated platform, Rust triple, toolchain and feature evidence agree separately for both architectures',
          len(aggregate['build_environments'])==2 and all(
              e['target_triple']=={'windows/amd64':'x86_64-pc-windows-msvc','windows/arm64':'aarch64-pc-windows-msvc'}[e['target']] and
              e['toolchain']['target']==e['target_triple'] and e['feature_selection']==
              {'features':['demo-package/cli','demo-package/tls'],'all_features':True,'no_default_features':True}
              for e in aggregate['build_environments']))
    swapped = json.loads(json.dumps(architecture_plan))
    for job, selected_job in zip(swapped['builds'], reversed(architecture_jobs)):
        for key in ('targets','toolchain_manifest','toolchain_sha256'):
            job[key] = selected_job[key]
    encode(work/'swapped-architectures.json', swapped)
    before_trace = trace.read_bytes(); before_state = (architecture_output/'state.json').read_bytes()
    run(architecture_output, 2, work/'swapped-architectures.json')
    check('changing architecture ownership cannot reuse a completed plan even when the matrix still partitions correctly',
          trace.read_bytes()==before_trace and (architecture_output/'state.json').read_bytes()==before_state)

    amd64_plan = json.loads(json.dumps(architecture_plan))
    amd64_plan['builds'] = [amd64_plan['builds'][0]]
    amd64_plan['required_targets'] = ['windows/amd64']
    amd64_plan['required_assets'] = [a for a in amd64_plan['required_assets'] if a['target']=='windows/amd64']
    amd64_file = work/'amd64-only.json'; encode(amd64_file, amd64_plan)
    mismatched = json.loads(json.dumps(amd64_plan))
    for key in ('toolchain_manifest','toolchain_sha256'):
        mismatched['builds'][0][key] = architecture_jobs[1][key]
    encode(work/'mismatched-toolchain.json', mismatched)
    before_trace = trace.read_bytes(); mismatch_output = work/'mismatched-toolchain'
    run(mismatch_output, 1, work/'mismatched-toolchain.json')
    check('a correctly hashed ARM64 toolchain cannot start the selected AMD64 compiler job',
          trace.read_bytes()==before_trace and 'xwin toolchain target differs from the selected platform' in run.stderr and
          not (mismatch_output/'attempts/windows-amd64/000001/command.json').exists() and
          read(mismatch_output/'state.json')['jobs']['windows-amd64']['candidate'] is None)
    for mode, message in (
        ('producer-platform','xwin producer platform or toolchain target differs'),
        ('producer-triple','xwin producer platform or toolchain target differs'),
        ('producer-toolchain','xwin producer platform or toolchain target differs'),
        ('producer-toolchain-input','xwin producer platform or toolchain target differs'),
        ('producer-triple-missing','xwin producer platform or toolchain target differs'),
        ('producer-environment-missing','xwin manifest must retain one selected build environment'),
        ('producer-artifact-target','xwin output omits or changes selected executables'),
        ('producer-artifact-triple','xwin artifact target triple differs from the build plan'),
        ('producer-artifact-triple-missing','xwin artifact target triple differs from the build plan'),
        ('receipt-target','xwin completion receipt does not bind its manifest'),
        ('receipt-target-missing','xwin completion receipt does not bind its manifest'),
    ):
        controls['windows-amd64'].write_text(mode)
        folder = work/('reject-'+mode)
        run(folder, 1, amd64_file)
        record = read(folder/'state.json')['jobs']['windows-amd64']
        check(mode+' refuses contradictory architecture before selecting a compiler candidate',
              message in run.stderr and record['candidate'] is None and record['complete'] is None and
              not (folder/'completed/windows-amd64').exists() and not (folder/'bundle').exists())

    controls['windows-amd64'].write_text('missing-payload')
    pending = work/'amd64-pending-import'
    run(pending, 1, amd64_file)
    pending_record = read(pending/'state.json')['jobs']['windows-amd64']
    candidate = pending_record['candidate']
    check('successful AMD64 compilation retains its selected manifest when payload transfer is incomplete',
          candidate is not None and pending_record['complete'] is None and len(pending_record['attempts'])==1)
    before_trace = trace.read_bytes(); before_state = (pending/'state.json').read_bytes()
    changed_target = json.loads(json.dumps(amd64_plan))
    changed_target['required_targets'] = ['windows/arm64']
    changed_target['required_assets'] = [a for a in architecture_plan['required_assets'] if a['target']=='windows/arm64']
    for key in ('targets','toolchain_manifest','toolchain_sha256'):
        changed_target['builds'][0][key] = architecture_jobs[1][key]
    encode(work/'changed-selected-target.json', changed_target)
    run(pending, 2, work/'changed-selected-target.json')
    check('a selected AMD64 compiler candidate cannot be repinned to ARM64 during retry',
          trace.read_bytes()==before_trace and (pending/'state.json').read_bytes()==before_state)
    receipt_path = pending/'attempts/windows-amd64/000001/stdout.json'
    original_receipt = receipt_path.read_bytes()
    receipt = read(receipt_path); receipt['target'] = 'aarch64-pc-windows-msvc'; encode(receipt_path, receipt)
    run(pending, 1, amd64_file)
    recovered_record = read(pending/'state.json')['jobs']['windows-amd64']
    check('admission recovery refuses target drift in the observed completion receipt',
          'driver evidence changed after its observed exit' in run.stderr and trace.read_bytes()==before_trace and
          recovered_record['candidate']==candidate and recovered_record['complete'] is None and
          len(recovered_record['attempts'])==1)
    receipt_path.write_bytes(original_receipt)
    (Path(candidate['artifacts_dir'])/'demo-x86_64-pc-windows-msvc.exe').write_bytes(b'built windows/amd64\n')
    result = run(pending, selected=amd64_file)
    check('restoring the exact selected AMD64 payload recovers import without recompilation or changing its pin',
          trace.read_bytes()==before_trace and result['bundle']['targets']==['windows/amd64'] and
          read(pending/'state.json')['jobs']['windows-amd64']['complete']==candidate and
          len(read(pending/'state.json')['jobs']['windows-amd64']['attempts'])==1)
    controls['windows-amd64'].write_text('good')
    for label, selected_targets in (('combined',['windows/amd64','windows/arm64']), ('unsupported',['windows/386'])):
        invalid = json.loads(json.dumps(amd64_plan)); invalid['builds'][0]['targets'] = selected_targets
        invalid.pop('required_assets'); invalid['required_targets'] = selected_targets
        encode(work/'invalid-xwin-target.json', invalid)
        folder = work/('invalid-xwin-'+label); before_trace = trace.read_bytes()
        run(folder, 4, work/'invalid-xwin-target.json')
        check(label+' xwin target selection fails before state or compiler creation',
              'xwin requires exactly one Windows AMD64 or ARM64 target' in run.stderr and
              not folder.exists() and trace.read_bytes()==before_trace)
    if os.environ.get('RELEASE_BUILDS_TEST_FEATURES_ONLY') == '1' or os.environ.get('RELEASE_BUILDS_TEST_TARGETS_ONLY') == '1':
        print(f'Cargo feature/target plan/recovery/admission checks: {passes} passed, 0 failed; process lifecycle cases not selected', flush=True)
        sys.exit(0)
    # Missing reviewed file/hash fails before any child starts.
    changed=json.loads(json.dumps(single)); changed['builds'][0]['config_files']['config.yaml']='0'*64; encode(work/'badpin.json',changed)
    before_trace=trace.read_bytes(); run(work/'badpin',1,work/'badpin.json')
    check('configuration hash mismatch does not execute the native builder', trace.read_bytes()==before_trace)
    # Invalid plans fail with no state. Duplicate object keys are also refused.
    for title, mutation in (
        ('missing-target',lambda p:p['required_targets'].append('linux/arm64')),
        ('duplicate-target',lambda p:p['builds'].append(dict(p['builds'][0],id='other'))),
        ('unknown-driver',lambda p:p['builds'][0].update(driver='shell')),
        ('relative-path',lambda p:p['builds'][0].update(config_dir='relative')),
        ('unknown-option',lambda p:p['builds'][0].update(command='echo unsafe')),
        ('boolean-timeout',lambda p:p['builds'][0].update(timeout=True)),
    ):
        changed=json.loads(json.dumps(single)); mutation(changed); encode(work/'invalid.json',changed)
        folder=work/('invalid-'+title); run(folder,4,work/'invalid.json')
        check(title+' rejected before filesystem mutation',not folder.exists())
    (work/'duplicate.json').write_text(planfile.read_text()[:-1]+',"schema_version":1}')
    run(work/'duplicate',4,work/'duplicate.json')
    run(work/'options',4,extra=('--jobs','1','--jobs','2'))
    # Process deadlines and explicit CLI cancellation cover real child groups.
    controls['linux'].write_text('slow')
    slow=json.loads(json.dumps(single)); slow['builds'][0]['timeout']=1; encode(work/'slow.json',slow)
    run(work/'deadline',1,work/'slow.json')
    check('timeout status retained and success withheld',read(work/'deadline/state.json')['jobs']['linux']['attempts'][0]['exit_code']==124)
    def stopped(pid):
        p=Path('/proc')/str(pid)/'stat'
        return not p.exists() or p.read_text().split(') ',1)[1].split()[0]=='Z'
    check('timeout kills compiler descendants',stopped(int(Path(str(controls['linux'])+'.pid').read_text())))
    # A longer deadline lets the test address the CLI PID rather than its group.
    slow['builds'][0]['timeout']=20; encode(work/'slow.json',slow)
    out=open(work/'cancel.stdout','wb'); err=open(work/'cancel.stderr','wb')
    proc=subprocess.Popen(['bash',str(script),'--plan',str(work/'slow.json'),'--output-dir',str(work/'cancel')],
                          env=fixture_env,stdout=out,stderr=err)
    prior=trace.read_text().count('start')
    deadline=time.monotonic()+10
    while time.monotonic()<deadline and trace.read_text().count('start')==prior: time.sleep(.03)
    check('cancellable build reached running boundary',trace.read_text().count('start')>prior)
    run(work/'cancel',2,work/'slow.json')
    proc.send_signal(signal.SIGTERM); code=proc.wait(timeout=10); out.close();err.close()
    check('SIGTERM to CLI exits with interruption status',code==5 and read(work/'cancel.stdout')['exit_code']==5)
    check('cancellation kills compiler descendants',stopped(int(Path(str(controls['linux'])+'.pid').read_text())))
    controls['linux'].write_text('good'); run(work/'cancel',selected=work/'slow.json')
    observed = read(work/'cancel/attempts/linux/000001/driver-exit.json')
    check('observed cancellation is retained while exactly one fresh retry succeeds',
          observed['wait_status'] in (-signal.SIGTERM, 143) and observed['exit_code']==143 and
          [(r['status'],r['exit_code']) for r in read(work/'cancel/state.json')['jobs']['linux']['attempts']]==
          [('failed',143),('completed',0)] and trace.read_text().count('start')==prior+2)
    # A killed coordinator cannot perform finally cleanup. Its live driver
    # must nevertheless retain the inherited lock and prevent a second build.
    controls['linux'].write_text('slow')
    prior=trace.read_text().count('start')
    out=open(work/'crash.stdout','wb'); err=open(work/'crash.stderr','wb')
    proc=subprocess.Popen(['bash',str(script),'--plan',str(work/'slow.json'),'--output-dir',str(work/'crash')],
                          env=fixture_env,stdout=out,stderr=err)
    group=None
    try:
        deadline=time.monotonic()+10
        while time.monotonic()<deadline and trace.read_text().count('start')==prior: time.sleep(.03)
        check('crash probe reached its own native driver',trace.read_text().count('start')>prior)
        event=json.loads(trace.read_text().splitlines()[-1])
        group=os.getpgid(event['pid'])
        check('crash probe driver owns a separate process group',group!=os.getpgrp())
        proc.kill(); proc.wait(timeout=5)
        run(work/'crash',2,work/'slow.json')
        check('live driver keeps the coordinator lock after parent SIGKILL',not stopped(event['pid']))
    finally:
        if group is not None:
            try: os.killpg(group,signal.SIGTERM)
            except ProcessLookupError: pass
        if proc.poll() is None:
            proc.terminate(); proc.wait(timeout=10)
        out.close();err.close()
    deadline=time.monotonic()+10
    while time.monotonic()<deadline and not stopped(event['pid']): time.sleep(.03)
    check('crash probe driver has terminated before recovery',stopped(event['pid']))
    # The surviving supervisor owns the lock through descendant settlement
    # and durable receipt publication, beyond the direct driver's lifetime.
    released = False
    with (work/'crash/lock').open('rb') as held:
        while time.monotonic()<deadline:
            try:
                fcntl.flock(held,fcntl.LOCK_EX|fcntl.LOCK_NB)
                fcntl.flock(held,fcntl.LOCK_UN)
                released = True
                break
            except BlockingIOError:
                time.sleep(.03)
    check('crash supervisor releases custody before recovery',released)
    controls['linux'].write_text('good'); run(work/'crash',selected=work/'slow.json')
    observed = read(work/'crash/attempts/linux/000001/driver-exit.json')
    check('crash recovery retains observed signal failure and compiles exactly one fresh attempt',
          observed['wait_status'] in (-signal.SIGTERM, 143) and observed['exit_code']==143 and
          [(r['status'],r['exit_code']) for r in read(work/'crash/state.json')['jobs']['linux']['attempts']]==
          [('failed',143),('completed',0)] and trace.read_text().count('start')==prior+2)
    controls['linux'].write_text('leak'); run(work/'leak',selected=work/'single.json')
    check('successful builder cannot leave detached group children running',stopped(int(Path(str(controls['linux'])+'.pid').read_text())))
    controls['linux'].write_text('good')
    # Already built inputs can coexist with jobs that still need execution.
    imported=dict(plan,required_targets=['linux/amd64'],builds=[dict(read(output/'build-set.json')['builds'][1],driver='import')])
    # Select by ID rather than relying on the canonical plan's sorted position.
    imported['builds']=[dict(next(j for j in read(output/'build-set.json')['builds'] if j['id']=='linux'),driver='import')]
    encode(work/'import.json',imported); before_trace=trace.read_bytes(); run(work/'import',selected=work/'import.json')
    check('pre-pinned imported builds need no compiler execution',trace.read_bytes()==before_trace)
    supervisor_deadline_cases()
    supervisor_signal_cases()
    public_cli_cases()
    host_capacity_cases()
    print(f'\nRelease build-plan execution: {passes} passed, 0 failed',flush=True)
except Exception:
    print('Retained failing fixtures: '+str(work),file=sys.stderr)
    raise
else:
    shutil.rmtree(work)
PY
