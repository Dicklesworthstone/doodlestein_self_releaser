#!/usr/bin/env bash
# Execute the real build coordinator, collector, finalizer CLI and sourced APIs.
# Only native compilation and the network finalizer are boundary fixtures.
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
for tool in python3 jq flock timeout sha256sum; do
    command -v "$tool" >/dev/null || { printf 'SKIP requires %s\n' "$tool"; exit 0; }
done
[[ "$(uname -s)" == Linux ]] || { printf 'SKIP requires Linux\n'; exit 0; }
python3 - "$ROOT" <<'PY'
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

root = Path(sys.argv[1])
work = Path(tempfile.mkdtemp(prefix='dsr-build-finalize-test-'))
passed = 0

def check(label, valid):
    global passed
    assert valid, label
    passed += 1
    print('PASS '+label, flush=True)

def write(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value))

def load(path): return json.loads(path.read_text())
def sha(path): return hashlib.sha256(path.read_bytes()).hexdigest()

try:
    repo = work/'repo'
    (repo/'src').mkdir(parents=True)
    for name in ('release_builds.sh','release_bundle.sh','release_finalize.sh','slsa.sh','platforms.sh','guardrails.sh'):
        shutil.copyfile(root/'src'/name,repo/'src'/name)
    (repo/'dsr').write_text(r'''#!/usr/bin/env bash
set -uo pipefail
[[ "$1" == --json && "$2" == --non-interactive && "$3" == build ]] || exit 90
shift 3
tool='' tag='' targets='' output=''
while (($#)); do
    case "$1" in
        --tool) tool=$2 ;; --version) tag=$2 ;; --targets) targets=$2 ;; --output-dir) output=$2 ;;
        --jobs) : ;; *) exit 91 ;;
    esac
    shift 2
done
spec="$DSR_CONFIG_DIR/config.yaml"
control=$(jq -r .control "$spec")
printf '%s\n' "$targets" >> "$FIXTURE_BUILD_CALLS"
case "$(cat "$control")" in
    fail) exit 42 ;;
    slow) sleep 60 & child=$!; printf '%s\n' "$child" > "$control.pid"; wait "$child" ;;
esac
mkdir -p "$output"
name="demo-${targets//\//-}"
printf 'built %s\n' "$targets" > "$output/$name"
hash=$(sha256sum < "$output/$name"); hash=${hash%% *}
size=$(wc -c < "$output/$name")
manifest="$output/$tool-$tag-manifest.json"
jq -cn --arg tool "$tool" --arg tag "$tag" --arg target "$targets" --arg name "$name" --arg hash "$hash" --argjson size "$size" \
    '{schema_version:"1.0.0",tool:$tool,version:$tag,run_id:"12345678-1234-4123-8123-123456789abc",
      built_at:"2026-09-22T00:00:00Z",status:"success",source:{git_sha:("a"*40),git_ref:("refs/tags/"+$tag),dependencies:[]},
      summary:{total:1,success:1,failed:0},artifacts:[{name:$name,target:$target,sha256:$hash,size_bytes:$size,archive_format:"binary"}]}' > "$manifest"
jq -cn --arg manifest "$manifest" '{command:"build",status:"success",exit_code:0,details:{manifest:$manifest}}'
''')
    (repo/'src/release_finalize_core.sh').write_text(r'''#!/usr/bin/env bash
CORE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
source "$FIXTURE_PRODUCTION_FINALIZER"
source "$CORE_DIR/slsa.sh"
# Keep the real result wrapper and process supervisor. Only the network engine
# is replaced, after checking the actual complete collector output below.
_rf_execute() {
    local root=$1 manifest='' repo='' tag='' sha='' promoted=false local_only=false dir='' pin=''
    jq -cn --args '$ARGS.positional' -- "$@" >> "$FIXTURE_FINALIZE_CALLS"
    shift
    while (($#)); do
        case "$1" in
            --build-manifest) manifest=$2; shift 2 ;;
            --build-manifest-sha256) pin=$2; shift 2 ;; --integrity-dir) dir=$2; shift 2 ;;
            --prepare-signatures-only) local_only=true; shift ;;
            --repo) repo=$2; shift 2 ;; --tag) tag=$2; shift 2 ;; --sha) sha=$2; shift 2 ;;
            --promote) promoted=true; shift ;;
            *) shift ;;
        esac
    done
    [[ "$repo" == owner/demo && "$tag" == v1.2.3 && "$sha" == aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa ]] || return 99
    _slsa_manifest_statement "$manifest" "$repo" fixture:finalizer > "$FIXTURE_PROOF" || return 99
    _slsa_release_assets "$FIXTURE_PROOF" "$root" || return 99
    case "$(cat "$FIXTURE_FINALIZE_MODE")" in
        fail) printf 'publication fixture failure\n' >&2; printf '{"kind":"dsr-release-finalization-result","status":"error","exit_code":7,"error":"publication fixture failure"}\n'; return 7 ;;
        malformed) printf '{}\n'; return 0 ;;
        planned) printf '{"kind":"dsr-release-finalization-result","status":"planned","exit_code":0}\n'; return 0 ;;
        slow)
            python3 - "$FIXTURE_FINALIZE_MODE" <<'CHILD'
import os
from pathlib import Path
import signal
import sys
import time
path = Path(sys.argv[1])
for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
    signal.signal(sig, signal.SIG_IGN)
Path(str(path)+'.pid').write_text(str(os.getpid()))
deadline = time.monotonic() + 20
while not Path(str(path)+'.allow').exists():
    if time.monotonic() >= deadline:
        raise SystemExit(94)
    time.sleep(.02)
Path(str(path)+'.published').write_text('late publication')
CHILD
            ;;
    esac
    if [[ "$local_only" == true ]]; then
        jq -cn --arg pin "$pin" --arg dir "$dir" '{kind:"dsr-release-finalization-result",status:"prepared",
            stage:"signatures",exit_code:0,dry_run:false,build_manifest_sha256:$pin,integrity_dir:$dir,
            integrity_documents:[{name:"release-integrity.json"}]}'
        return
    fi
    jq -cn --argjson promoted "$promoted" '{kind:"dsr-release-finalization-result",status:(if $promoted then "published" else "ready" end),
        exit_code:0,dry_run:false,promotion_attempted:$promoted,verification:{fixture:true}}'
}
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then printf 'Original finalizer help\n'; fi
''')
    controls = {}
    builds = []
    for identity, target in (('linux','linux/amd64'),('darwin','darwin/arm64')):
        cfg=work/('config-'+identity); control=work/('mode-'+identity); control.write_text('good'); controls[identity]=control
        write(cfg/'config.yaml',{'control':str(control)})
        write(cfg/'repos.yaml',{'tools':{}}); write(cfg/'hosts.yaml',{'hosts':{}})
        builds.append({'id':identity,'driver':'dsr','targets':[target],'config_dir':str(cfg),
                       'config_files':{p.name:sha(p) for p in cfg.iterdir()}})
    plan={'schema_version':1,'repo':'owner/demo','tool':'demo','tag':'v1.2.3','source_sha':'a'*40,
          'required_targets':['linux/amd64','darwin/arm64'],'builds':builds}
    planfile=work/'build-plan.json'; write(planfile,plan)
    calls=work/'build.calls'; finalcalls=work/'finalize.calls'; mode=work/'finalize.mode'; mode.write_text('good')
    # The copied build path above is a process fixture. Keep its ambient policy
    # explicit; the production required-remote refusal is exercised below.
    env=dict(os.environ,RCH_REQUIRE_REMOTE='0',FIXTURE_BUILD_CALLS=str(calls),FIXTURE_FINALIZE_CALLS=str(finalcalls),
             FIXTURE_FINALIZE_MODE=str(mode),FIXTURE_PROOF=str(work/'proof.json'),
             FIXTURE_PRODUCTION_FINALIZER=str(root/'src/release_finalize_core.sh'))
    entry=repo/'src/release_finalize.sh'; output=work/'execution'
    def command(directory=output, selected=planfile):
        return ['bash',str(entry),'--build-plan',str(selected),'--build-dir',str(directory)]
    def run(arguments=(), expected=0, directory=output, selected=planfile, custom=None):
        proc=subprocess.run((custom or command(directory,selected))+list(arguments),env=env,
                            stdout=subprocess.PIPE,stderr=subprocess.PIPE,timeout=45)
        run.stderr = proc.stderr.decode()
        if proc.returncode!=expected:
            print(proc.stderr.decode(),file=sys.stderr)
            raise AssertionError(f'expected {expected}, got {proc.returncode}: {proc.stdout.decode()}')
        result=json.loads(proc.stdout)
        check('one finalization envelope matches exit status',result['kind']=='dsr-release-finalization-result' and result['exit_code']==expected)
        return result
    def public_cases():
        # Install the real dispatcher beside the existing driver fixtures.
        # The two external boundaries are native compilation and publication.
        cli = repo / 'public-dsr'
        shutil.copy2(root / 'dsr', cli)
        for module in (root / 'src').glob('*.sh'):
            dest = repo / 'src' / module.name
            if not dest.exists():
                dest.symlink_to(module)
        build_log, publish_log = work / 'public-build.calls', work / 'public-publish.calls'
        cli_env = dict(env, HOME=str(work/'cli-home'), DSR_STATE_DIR=str(work/'cli-state'),
                       FIXTURE_BUILD_CALLS=str(build_log), FIXTURE_FINALIZE_CALLS=str(publish_log))
        def invoke(arguments, code, status):
            result = subprocess.run([str(cli), 'release', 'finalize', *arguments, '--json'],
                                    env=cli_env, capture_output=True, timeout=90)
            if result.returncode != code:
                raise AssertionError((result.returncode, result.stderr.decode(), result.stdout.decode()))
            envelope = json.loads(result.stdout)
            check('installed finalizer returns one ' + status + ' envelope', envelope['command'] == 'release-finalize'
                  and envelope['exit_code'] == code and envelope['status'] == status
                  and envelope['details']['exit_code'] == code)
            return envelope['details']

        output = work/'public-matrix'
        args = ['--build-plan', str(planfile), '--build-dir', str(output), '--build-jobs', '2', '--create-draft']
        preview = invoke([*args, '--dry-run'], 0, 'success')
        check('public preview plans both targets without creating state or dispatching drivers',
              preview['stage'] == 'build-plan' and preview['policy_verified'] is False and
              len(preview['builds']['plan']['builds']) == 2 and
              not output.exists() and not build_log.exists() and not publish_log.exists())

        # Interrupt the public PID during final JSON formatting, after the
        # build supervisor drained. Let the real parser complete successfully.
        signal_bin = work/'signal-bin'
        signal_bin.mkdir()
        probe = signal_bin/'jq'
        probe.write_text(r'''#!/usr/bin/env bash
if [[ "$1" == -er && "$2" == .exit_code && "$3" == */dsr-finalize-result.*/envelope &&
      ! -e "$MATRIX_SIGNAL_PID.sent" ]]; then
    kill -TERM "$(cat "$MATRIX_SIGNAL_PID")" || exit 90
    : > "$MATRIX_SIGNAL_PID.sent"
fi
exec "$MATRIX_REAL_JQ" "$@"
''')
        probe.chmod(0o755)
        pid_file = work/'matrix-signal.pid'
        signal_env = dict(cli_env, PATH=str(signal_bin)+os.pathsep+cli_env['PATH'],
                          MATRIX_REAL_JQ=shutil.which('jq'), MATRIX_SIGNAL_PID=str(pid_file))
        proc = subprocess.Popen([str(cli), '--dry-run', '--json', 'release', 'finalize', *args],
                                env=signal_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        pid_file.write_text(str(proc.pid))
        stdout, stderr = proc.communicate(timeout=90)
        interrupted = json.loads(stdout)
        check('signal during public formatting emits only an interruption receipt',
              Path(str(pid_file)+'.sent').exists() and proc.returncode == 5 and
              interrupted['command'] == 'release-finalize' and interrupted['status'] == 'error' and
              interrupted['exit_code'] == interrupted['details']['exit_code'] == 5 and
              not output.exists() and not build_log.exists() and not publish_log.exists())
        invoke([*args, '--repo', 'another/repo'], 4, 'error')
        controls['linux'].write_text('good')
        controls['darwin'].write_text('fail')
        mode.write_text('good')
        partial = invoke(args, 1, 'partial')
        check('failed matrix job withholds all publication', partial['status'] == 'builds_incomplete' and
              partial['builds']['failed_builds'] == ['darwin'] and not publish_log.exists())
        controls['darwin'].write_text('good')
        ready = invoke(args, 0, 'success')
        check('retry builds only missing target and stages the complete bundle',
              ready['status'] == 'ready' and ready['bundle']['publishable'] and
              build_log.read_text().splitlines().count('linux/amd64') == 1 and
              build_log.read_text().splitlines().count('darwin/arm64') == 2 and
              ready['promotion_attempted'] is False and len(publish_log.read_text().splitlines()) == 1)
        set_args = ['--build-set', str(output/'build-set.json'), '--bundle-dir', str(output/'bundle')]
        proofs = str(work/'public-proof-output')
        local_result = invoke([*set_args, '--prepare-signatures-only', '--public-key', str(planfile),
                               '--integrity-dir', proofs], 0, 'success')
        check('public build-set preparation retains the verified bundle and its local receipt',
              local_result['status'] == 'prepared' and local_result['integrity_dir'] == proofs and
              local_result['bundle']['manifest_sha256'] == local_result['build_manifest_sha256'])
        promoted = invoke([*set_args, '--promote'], 0, 'success')
        check('explicit build-set promotion reuses the verified bundle', promoted['status'] == 'published'
              and promoted['promotion_attempted'] and len(build_log.read_text().splitlines()) == 3)

    if os.environ.get('DSR_TEST_PUBLIC_MATRIX_ONLY') == '1':
        public_cases()
        print(f'Public matrix finalization: {passed} passed', flush=True)
        shutil.rmtree(work)
        sys.exit(0)

    result=run(['--build-jobs','2','--create-draft','--dry-run'])
    check('combined dry run neither builds nor invokes publication',not output.exists() and not calls.exists() and not finalcalls.exists())
    check('dry-run policy is explicitly unverified',result['stage']=='build-plan' and result['policy_verified'] is False and not result['builds']['publishable'])
    for options in (
        ['--require-signatures'], ['--repo','owner/other'], ['--bundle-dir',str(work/'other')],
        ['--build-jobs','0'], ['--build-jobs','2','--build-jobs','3'], ['--release-name','ignored'],
        ['--state-dir',str(output/'attempts')], ['--output-dir',str(output/'completed')],
        ['--output-dir',str(output/'bundle/release/artifacts')],
        ['--create-draft','--dispatch-repos','owner/consumer'], ['--format','unknown'],
        ['--prepare-signatures-only','--public-key',str(planfile)],
        ['--prepare-signatures-only','--public-key',str(planfile),'--integrity-dir',str(work/'proofs'),'--promote'],
    ):
        run(options,4)
        check('invalid policy never starts a build or creates state',not output.exists() and not calls.exists())
    # This exercises the production entry/coordinator envelope contract only;
    # the publication driver remains an explicit fixture, not release proof.
    prior_policy = env.get('RCH_REQUIRE_REMOTE')
    prior_dry_run = env.get('DRY_RUN')
    env['RCH_REQUIRE_REMOTE'] = '1'
    env['DRY_RUN'] = 'false'
    try:
        refused = run(['--create-draft'], 4)
        print(run.stderr, file=sys.stderr, end='')
        check('finalizer preserves strict coordinator refusal instead of envelope error7',
              refused['stage']=='build' and refused['builds']['kind']=='dsr-release-builds' and
              refused['builds']['reason_code']=='RCH_REQUIRED_NATIVE_UNAVAILABLE' and
              not refused['builds']['publishable'] and not output.exists() and
              not calls.exists() and not finalcalls.exists())
    finally:
        if prior_policy is None: env.pop('RCH_REQUIRE_REMOTE')
        else: env['RCH_REQUIRE_REMOTE'] = prior_policy
        if prior_dry_run is None: env.pop('DRY_RUN')
        else: env['DRY_RUN'] = prior_dry_run
    controls['darwin'].write_text('fail')
    result=run(['--build-jobs','2','--create-draft'],1)
    check('failed build prevents all release API entry',result['status']=='builds_incomplete' and not finalcalls.exists())
    check('useful completed targets remain checkpointed',result['builds']['completed_builds']==1 and (output/'completed/linux/build-manifest.json').exists())
    check('no build-set is advertised before complete success',not (output/'build-set.json').exists())
    controls['darwin'].write_text('good')
    result=run(['--create-draft'])
    check('same CLI invocation resumes and finalizes the complete matrix',result['status']=='ready' and result['builds']['status']=='verified' and result['bundle']['status']=='verified')
    check('only failed native target was rebuilt',calls.read_text().splitlines().count('linux/amd64')==1 and calls.read_text().splitlines().count('darwin/arm64')==2)
    args=json.loads(finalcalls.read_text().splitlines()[-1])
    check('pipeline supplies exact complete aggregate identity',args[0]==str(output/'bundle/release/artifacts') and args[args.index('--build-manifest')+1]==str(output/'bundle/release/build-manifest.json') and '--upload-payloads' in args)
    check('publication receives the manifest digest verified by the collector',
          args[args.index('--build-manifest-sha256')+1]==result['bundle']['manifest_sha256'])
    check('no silent signing or promotion policy',not result['promotion_attempted'] and '--promote' not in args and '--require-signatures' not in args)
    before=calls.read_bytes(); manifest_pin=result['bundle']['manifest_sha256']
    mode.write_text('fail'); result=run(['--create-draft'],7)
    check('publication failure retains build receipt and diagnostic',result['builds']['status']=='verified' and result['error']=='publication fixture failure')
    mode.write_text('good'); result=run(['--create-draft'])
    check('publication retry does not recompile or change aggregate identity',calls.read_bytes()==before and result['bundle']['manifest_sha256']==manifest_pin)
    public=work/'public.key';public.write_text('boundary fixture')
    secret=work/'secret.key';secret.write_text('boundary fixture')
    title='Literal release; $(not-executed)'
    result=run(['--create-draft','--promote','--require-signatures','--public-key',str(public),'--secret-key',str(secret),
                '--release-name',title,'--dispatch-repos','owner/consumer'])
    args=json.loads(finalcalls.read_text().splitlines()[-1])
    check('explicit policies remain exact through the build path',result['status']=='published' and args[args.index('--release-name')+1]==title and args[args.index('--tool')+1]=='demo' and '--require-signatures' in args)
    run(['--prepared-signatures','--public-key',str(public),'--integrity-dir',str(work/'integrity')])
    args=json.loads(finalcalls.read_text().splitlines()[-1])
    check('prepared signature path never enables fresh signing', '--prepared-signatures' in args and '--require-signatures' not in args and '--secret-key' not in args)
    # Both earlier entry points remain usable with the exact completed bundle.
    old=['bash',str(entry),'--build-set',str(output/'build-set.json'),'--bundle-dir',str(output/'bundle')]
    result=run(custom=old)
    check('existing build-set result contract is unchanged','builds' not in result and result['status']=='ready')
    legacy=['bash',str(entry),str(output/'bundle/release/artifacts'),'--repo','owner/demo','--tag','v1.2.3','--sha','a'*40,
            '--upload-payloads','--build-manifest',str(output/'bundle/release/build-manifest.json')]
    result=run(custom=legacy)
    check('artifacts-first finalizer route is unchanged',result['status']=='ready' and 'builds' not in result)
    sourced=['bash','-c','source "$1"; trap ": caller trap" TERM; before=$(trap -p TERM); release_finalize_build_plan --build-plan "$2" --build-dir "$3"; rc=$?; [[ $(trap -p TERM) == "$before" ]] || exit 99; exit "$rc"','_',str(entry),str(planfile),str(output)]
    run(custom=sourced)
    check('sourced build-plan API preserves caller traps',calls.read_bytes()==before)
    # The real result wrapper rejects malformed raw engine output with exit 1;
    # the build handoff separately rejects a well-formed planned result with 7.
    for invalid, expected in (('malformed',1),('planned',7)):
        mode.write_text(invalid); result=run(expected=expected)
        check('invalid publication output cannot complete the build handoff',result['status']=='error')
    mode.write_text('good')
    # Cancellation must also reach a finalizer that starts after all builds
    # completed. The old wrapper only forwarded signals to the compiler phase.
    before_builds=calls.read_bytes()
    for selected_signal, route in ((signal.SIGTERM,command()), (signal.SIGINT,sourced)):
        selected_mode=work/('publication-cancel-'+selected_signal.name)
        selected_mode.write_text('slow')
        selected_env=dict(env,FIXTURE_FINALIZE_MODE=str(selected_mode))
        pidfile=Path(str(selected_mode)+'.pid')
        with open(str(selected_mode)+'.out','wb') as out, open(str(selected_mode)+'.err','wb') as err:
            proc=subprocess.Popen(route,env=selected_env,stdout=out,stderr=err,start_new_session=True)
            deadline=time.monotonic()+12
            while time.monotonic()<deadline and not pidfile.exists() and proc.poll() is None: time.sleep(.02)
            check('completed builds reach the running publication transport',pidfile.exists())
            proc.send_signal(selected_signal); code=proc.wait(timeout=12)
        report=load(Path(str(selected_mode)+'.out'))
        check('combined publication cancellation returns one interrupted envelope',code==5 and report['exit_code']==5)
        child=Path('/proc')/pidfile.read_text().strip()/'stat'
        check('combined cancellation stops resistant publication descendant',not child.exists() or child.read_text().split(') ',1)[1].split()[0]=='Z')
        Path(str(selected_mode)+'.allow').touch(); time.sleep(.1)
        check('combined cancellation cannot publish after returning',not Path(str(selected_mode)+'.published').exists())
        run()
        check('publication cancellation preserves completed builds for retry',calls.read_bytes()==before_builds)
    before_final=finalcalls.read_bytes()
    payload=output/'completed/linux/artifacts/demo-linux-amd64'; saved=payload.read_bytes();payload.write_bytes(b'corrupt')
    run(expected=7)
    check('corrupt completed build cannot reach publication again',finalcalls.read_bytes()==before_final)
    payload.write_bytes(saved)
    # Cancellation must traverse finalizer -> controller -> owned compiler group.
    controls['linux'].write_text('slow')
    slow=dict(plan,required_targets=['linux/amd64'],builds=[dict(builds[0],timeout=20)])
    write(work/'slow.json',slow)
    with open(work/'cancel.out','wb') as out, open(work/'cancel.err','wb') as err:
        proc=subprocess.Popen(command(work/'cancel',work/'slow.json'),env=env,stdout=out,stderr=err)
        pidfile=Path(str(controls['linux'])+'.pid'); deadline=time.monotonic()+10
        while time.monotonic()<deadline and not pidfile.exists(): time.sleep(.05)
        check('combined CLI reached running compiler',pidfile.exists())
        proc.send_signal(signal.SIGTERM); code=proc.wait(timeout=12)
    check('combined CLI cancellation returns one interrupted envelope',code==5 and load(work/'cancel.out')['exit_code']==5)
    child=Path('/proc')/pidfile.read_text().strip()/'stat'
    check('combined cancellation stops descendant compiler',not child.exists() or child.read_text().split(') ',1)[1].split()[0]=='Z')
    check('cancellation never entered finalization',finalcalls.read_bytes()==before_final)
    text=subprocess.check_output(['bash',str(entry),'--help'],env=env).decode()
    check('help exposes all supported entry points','Original finalizer help' in text and '--build-set' in text and '--build-plan' in text)
    public_cases()
    print(f'\nBuild-plan finalization: {passed} passed, 0 failed',flush=True)
except Exception:
    print('Retained failing fixtures: '+str(work),file=sys.stderr)
    raise
else:
    shutil.rmtree(work)
PY
