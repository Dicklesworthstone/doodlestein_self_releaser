#!/usr/bin/env bash
# Real Git/config/CLI admission and draft custody with fixture GitHub HTTP.
# Atomic-writer probes additionally inject drift at the filesystem replacement
# boundary. Actual publication must additionally have a public readback.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
python3 - "$ROOT" <<'PY'
import json
import hashlib
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile

root = Path(sys.argv[1])
os.umask(0o077)
work = Path(tempfile.mkdtemp(prefix='dsr-source-release-'))
command_file = Path(os.environ.get('DSR_TEST_COMMAND_FILE', str(root / 'dsr')))
source = command_file.read_text()
names = ['_source_release_identity', '_source_release_metadata_matches',
         '_source_release_observe', '_source_release_restore_draft',
         '_source_release_inputs_match',
         '_source_release_read_private_receipt', '_source_release_resume_receipt_matches',
         '_source_release_scan_created', '_source_release_save_receipt',
         'cmd_release_source_only', 'cmd_release', '_release_sbom_policy',
         '_release_contract_verify_remote_tag_identity',
         '_release_contract_scan_release_by_tag', '_release_contract_create_nonce',
         '_release_contract_observe_bound_draft',
         '_release_contract_confirm_or_restore_bound_draft', '_release_file_size']
names += ['_release_contract_report_interruption', 'json_envelope',
          '_dispatch_is_true', '_dispatch_load_config', '_dispatch_source_receipt',
          '_dispatch_source_custody', '_dispatch_send_all', '_dispatch_inventory',
          '_dispatch_release_binding', '_dispatch_public_guard', '_dispatch_saved_plan',
          '_release_finalize_dispatch', 'cmd_release_dispatch']
functions = work / 'functions.sh'
extracted=[]
for name in names:
    ending=r'^EOF\n\}' if name=='json_envelope' else r'^\}'
    extracted.append(re.search(r'^'+re.escape(name)+r'\(\) \{\n.*?'+ending,source,re.M|re.S).group(0))
functions.write_text('\n'.join(extracted))
print('Fixtures: ' + str(work), flush=True)
checks = 0

def assert_ok(label, value):
    global checks
    if not value:
        raise AssertionError(label)
    checks += 1
    print('PASS ' + label, flush=True)

api_source = r'''
import atexit, fnmatch, hashlib, json, os
from pathlib import Path
import sys
case=Path(os.environ['CASE']); args=sys.argv[1:]
if not args:
    # A fixture must not reintroduce the argv limit that production avoids.
    raw=sys.stdin.buffer.read(); assert raw.endswith(b'\0')
    args=[part.decode() for part in raw[:-1].split(b'\0')]
endpoint=args[0]
control=json.loads((case/'control.json').read_text())
with (case/'requests.jsonl').open('a') as f: f.write(json.dumps(args)+'\n')
release_file=case/'remote.json'
release=json.loads(release_file.read_text()) if release_file.exists() else None
method='POST' if '--post' in args else (args[args.index('--method')+1] if '--method' in args else 'GET')
patch=json.loads(args[args.index('--data')+1]) if '--data' in args else {}
phase='restored' if control.get('restore_accepted') else ('public' if release and not release['draft'] else 'draft')
stop=control.get('stop_request',{})
if (stop and fnmatch.fnmatchcase(endpoint,stop['endpoint']) and method==stop.get('method','GET') and
        (not stop.get('phase') or stop['phase']==phase) and
        ('patch_draft' not in stop or patch.get('draft') is stop['patch_draft'])):
    control['stop_seen']=control.get('stop_seen',0)+1
    (case/'control.json').write_text(json.dumps(control))
    if control['stop_seen']==stop.get('occurrence',1):
        receipts={str(path):dict(sha256=hashlib.sha256(path.read_bytes()).hexdigest(),
                                inode=path.stat().st_ino,status=json.loads(path.read_text())['status'])
                  for path in (case/'state'/'source-only').glob('*.json.*')}
        (case/'stopped-request.json').write_text(json.dumps(dict(
            request=args,count=len((case/'requests.jsonl').read_text().splitlines()),
            status=stop['status'],receipts=receipts)))
        if stop.get('output')=='complete':
            def finish():
                sys.stdout.flush();sys.stderr.flush();os._exit(stop['status'])
            atexit.register(finish)
        else:
            if stop.get('output')=='partial':print('{"incomplete":')
            sys.exit(stop['status'])
if endpoint=='repos/owner/app/releases' and '--post' in args:
    data=json.loads(args[args.index('--post')+1])
    data.update(id=9,assets=[],html_url='https://github.com/owner/app/releases/tag/'+data['tag_name'])
    if control.get('wrong_create_body'): data['body']='peer-owned body'
    if control.get('embedded_asset'): data['assets']=[{'id':1,'name':'unexpected.bin'}]
    release_file.write_text(json.dumps(data)); print(json.dumps(data))
    if control.get('dispatch_config_after_create'):
        (case/'config.yaml').write_text(json.dumps(control['dispatch_config_after_create']))
    sys.exit(1 if control.get('lost_post') else 0)
if endpoint.startswith('repos/owner/app/releases?'):
    if control.get('scan_failure'): sys.exit(88)
    if release is not None and control.get('omit_created'):
        print('[]');sys.exit(0)
    if release is not None and control.get('delay_created',0)>0:
        control['delay_created']-=1;(case/'control.json').write_text(json.dumps(control))
        print('[]');sys.exit(0)
    if release is not None and control.get('switch_scan_id'):
        calls=control.get('resume_scan_calls',0)+1
        control['resume_scan_calls']=calls;(case/'control.json').write_text(json.dumps(control))
        if calls>1:release=dict(release,id=10)
    if control.get('scan_malformed'): print('{}')
    else: print(json.dumps([release] if release is not None else []))
elif endpoint.startswith('repos/owner/app/git/ref/tags/'):
    if control.get('kill_after_retry_checkpoint'):
        receipts=(case/'state'/'source-only').glob('*.json.*')
        if any(record.get('status')=='pending' and record.get('resumed_from')
               for record in (json.loads(path.read_text()) for path in receipts)):
            import signal
            os.kill(int(os.environ['DSR_SOURCE_TEST_CONTROLLER_PID']),signal.SIGKILL)
            sys.exit(0)
    if control.get('config_moves'):
        path=case/'repos.d'/'app.yaml'; data=json.loads(path.read_text()); data['build_cmd']='cargo build --release'; path.write_text(json.dumps(data))
    if control.get('registry_appears'):
        (case/'repos.yaml').write_text(json.dumps({'tools':{'app':{'build_cmd':'cargo build --release'}}}))
    sha=(case/'sha').read_text().strip()
    if control.get('remote_tag_wrong') or (control.get('move_tag_after_publish') and release is not None and not release['draft']): sha='f'*40
    if control.get('move_tag_after_observations') and control.get('release_observations',0)>=control['move_tag_after_observations']: sha='f'*40
    print(json.dumps({'object':{'type':'tag' if control.get('annotated_remote') else 'commit','sha':'a'*40 if control.get('annotated_remote') else sha}}))
elif endpoint=='repos/owner/app/git/tags/'+'a'*40:
    print(json.dumps({'object':{'type':'commit','sha':(case/'sha').read_text().strip()}}))
elif endpoint=='repos/owner/app/releases/9' and '--method' in args:
    data=json.loads(args[args.index('--data')+1])
    if control.get('reject_publish') and data.get('draft') is False: sys.exit(87)
    release.update(data)
    if data.get('draft') is True:
        control['restore_accepted']=True;(case/'control.json').write_text(json.dumps(control))
    if control.get('body_changes_after_publish') and data.get('draft') is False: release['body']='another worker changed body'
    release_file.write_text(json.dumps(release))
    if control.get('kill_after_publish') and data.get('draft') is False:
        import signal
        os.kill(os.getppid(),signal.SIGKILL)
        sys.exit(0)
    print(json.dumps(release))
    sys.exit(1 if control.get('lost_patch') else 0)
elif endpoint=='repos/owner/app/releases/9':
    if control.get('move_tag_after_observations'):
        control['release_observations']=control.get('release_observations',0)+1
        (case/'control.json').write_text(json.dumps(control))
    if control.get('receipt_replace'):
        path=Path(control['receipt_path']);retained=path.with_name(path.name+'.retained')
        path.rename(retained)
        if control['receipt_replace']=='symlink':path.symlink_to(retained)
        else:path.write_bytes(retained.read_bytes());path.chmod(0o600)
        control['receipt_replace']=False;(case/'control.json').write_text(json.dumps(control))
    if control.get('wrong_observed_id'): release=dict(release,id=99)
    print(json.dumps(release))
elif endpoint.startswith('repos/owner/app/releases/9/assets?'):
    if 'dispatch_live_assets' in control:
        print(json.dumps(control['dispatch_live_assets']))
    else:
        print(json.dumps([{'id':1,'name':'hidden.bin'}] if control.get('hidden_asset') else []))
else:
    print('unexpected API endpoint: '+endpoint,file=sys.stderr); sys.exit(89)
'''


# Only the HTTPS transport boundary is adapted. The production dispatcher
# still owns authentication, release revalidation, request bytes, locks,
# durable sending intent and acceptance/uncertainty classification.
dispatch_curl_source = r'''#!/usr/bin/env python3
import hashlib, json, os, signal, sys
from pathlib import Path
case=Path(os.environ['CASE'])
args=sys.argv[1:]
def argument(name):
    return args[args.index(name)+1]
url=args[-1]
prefix='https://api.github.com/repos/'
if not url.startswith(prefix) or not url.endswith('/dispatches'):
    raise RuntimeError('Unexpected dispatch transport URL: '+url)
repo=url[len(prefix):-len('/dispatches')]
if argument('--request')!='POST' or argument('--retry')!='0' or argument('--max-redirs')!='0':
    raise RuntimeError('Dispatch transport changed its method/retry/redirect contract')
authorization=sys.stdin.read()
if 'Authorization: Bearer source-dispatch-fixture-token' not in authorization:
    raise RuntimeError('Missing fixture authorization on the private curl configuration')
if any('source-dispatch-fixture-token' in value for value in args):
    raise RuntimeError('Dispatch exposed authorization in argv')
body_path=argument('--data-binary')
if not body_path.startswith('@'):
    raise RuntimeError('Dispatch body must come from the real private request file')
body=Path(body_path[1:]).read_text()
request=json.loads(body)
control=json.loads((case/'control.json').read_text())
log=case/'dispatch-posts.jsonl'
previous=[json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
ordinal=sum(row['repo']==repo for row in previous)
outcomes=control.get('dispatch_outcomes',{}).get(repo,['accepted'])
if isinstance(outcomes,str):
    outcomes=[outcomes]
outcome=outcomes[min(ordinal,len(outcomes)-1)]
status,exit_code={'accepted':('204',0),'rejected':('422',0),
                  'uncertain':('000',28),'cancelled':('204',143),
                  'rate-limited':('429',0)}[outcome]
states=list((case/'state'/'dispatch').glob('*/state.json'))
if len(states)!=1:
    raise RuntimeError('POST crossed the boundary without exactly one durable outbox')
outbox=json.loads(states[0].read_text())
planned=next(row for row in outbox['plan']['requests'] if row['repo']==repo)
delivery=next(row for row in outbox['deliveries'] if row['repo']==repo)
if planned['body']!=body or delivery['history'][-1]['outcome']!='sending':
    raise RuntimeError('POST did not retain the exact body and durable sending intent')
proof=outbox['plan']['release_binding']['publication']
receipt=Path(proof['receipt'])
record=json.loads(receipt.read_text())
successes=[]
for path in (case/'state'/'source-only').glob('*.json.*'):
    value=json.loads(path.read_text())
    if value.get('status')=='success' and value.get('release_id')==9 and value.get('draft') is False:
        successes.append(str(path))
entry=dict(repo=repo,url=url,method='POST',body=body,outcome=outcome,
           outbox=str(states[0]),proof=proof,source_successes=successes,
           private_receipt=(receipt.stat().st_mode&0o777)==0o600,
           receipt_sha256=hashlib.sha256(receipt.read_bytes()).hexdigest(),
           release=json.loads((case/'remote.json').read_text()),
           api_request_count=len((case/'requests.jsonl').read_text().splitlines()))
with log.open('a') as output:
    output.write(json.dumps(entry)+'\n')
mutation=control.get('dispatch_mutation')
if mutation and not control.get('dispatch_mutated'):
    remote=json.loads((case/'remote.json').read_text())
    extra=dict(id=31,name='unexpected.bin',state='uploaded',size=1,digest='sha256:'+'a'*64)
    if mutation=='body':
        remote['body']='Another publisher replaced the reviewed creation metadata'
    elif mutation=='target':
        remote['target_commitish']='f'*40
    elif mutation=='embedded':
        remote['assets']=[extra]
    elif mutation=='inventory':
        control['dispatch_live_assets']=[extra]
    elif mutation=='tag':
        control['remote_tag_wrong']=True
    elif mutation=='receipt':
        # Semantically identical JSON with different held bytes must fail.
        with receipt.open('a') as output:
            output.write('\n')
    else:
        raise RuntimeError('Unexpected dispatch mutation: '+mutation)
    (case/'remote.json').write_text(json.dumps(remote))
    control['dispatch_mutated']=True
    (case/'control.json').write_text(json.dumps(control))
Path(argument('--output')).write_text('')
headers='HTTP/1.1 '+status+' fixture\r\n'
if status=='429':
    headers+='Retry-After: 0\r\n'
Path(argument('--dump-header')).write_text(headers+'\r\n')
sys.stdout.write(status)
sys.stdout.flush()
if outcome=='cancelled':
    # Actual child termination after complete-looking HTTP bytes must remain
    # uncertain and stop the fan-out before another destination is attempted.
    os.kill(os.getpid(),signal.SIGTERM)
sys.exit(exit_code)
'''

def setup(label, controls=None):
    case = work / label
    case.mkdir()
    repo = case / 'repo'; repo.mkdir()
    subprocess.run(['git','init','-q',str(repo)],check=True)
    subprocess.run(['git','-C',str(repo),'config','user.name','DSR fixture'],check=True)
    subprocess.run(['git','-C',str(repo),'config','user.email','dsr@example.invalid'],check=True)
    (repo/'install.sh').write_text('#!/bin/sh\nprintf source-fixture\\n\n')
    subprocess.run(['git','-C',str(repo),'add','install.sh'],check=True)
    subprocess.run(['git','-C',str(repo),'commit','-qm','source fixture'],check=True)
    subprocess.run(['git','-C',str(repo),'tag','-a','v1.2.3','-m','annotated fixture'],check=True)
    subprocess.run(['git','-C',str(repo),'remote','add','origin','https://github.com/owner/app.git'],check=True)
    sha=subprocess.check_output(['git','-C',str(repo),'rev-parse','HEAD'],text=True).strip()
    (case/'sha').write_text(sha)
    (case/'notes.md').write_text('Reviewed source-only notes.\n\nSecond paragraph.\n\n')
    config={'tool_name':'app','repo':'owner/app','local_path':str(repo),'publication_mode':'source-only'}
    (case/'repos.d').mkdir()
    (case/'repos.d'/'app.yaml').write_text(json.dumps(config))
    (case/'control.json').write_text(json.dumps(controls or {}))
    (case/'api.py').write_text(api_source)
    (case/'requests.jsonl').write_text('')
    return case, repo, config

def invoke(case, flags=None, dry=False, binary=False, json_mode=False):
    env=dict(os.environ,CASE=str(case),DSR_CONFIG_DIR=str(case),DSR_STATE_DIR=str(case/'state'),
             ROOT=str(root),FUNCTIONS=str(functions),NO_COLOR='1')
    script=r'''
set -uo pipefail
source "$ROOT/src/github.sh"
source "$ROOT/src/config.sh"
source "$ROOT/src/git_ops.sh"
source "$ROOT/src/act_runner.sh"
source "$FUNCTIONS"
log_error() { printf 'ERROR %s\n' "$*" >&2; }
log_info() { printf 'INFO %s\n' "$*" >&2; }
log_warn() { printf 'WARN %s\n' "$*" >&2; }
log_set_tool() { :; }
_dsr_require() { :; }
gh_check() { return 0; }
gh_check_token() { return 0; }
gh_api() { python3 "$CASE/api.py" < <(printf '%s\0' "$@" ); }
JSON_MODE="$3"
DSR_VERSION=fixture
DRY_RUN="$1"
command_name="$2"
shift 3
export DSR_SOURCE_TEST_CONTROLLER_PID="$BASHPID"
"$command_name" "$@"
'''
    args=['bash','-c',script,'source-release-test','true' if dry else 'false',
          'cmd_release' if binary else 'cmd_release_source_only',str(json_mode).lower(),'app','1.2.3']
    if flags is None: flags=['--notes-file',str(case/'notes.md'),'--no-dispatch']
    proc=subprocess.run(args+flags,env=env,capture_output=True,text=True,timeout=60)
    (case/'stdout.log').write_text(proc.stdout); (case/'stderr.log').write_text(proc.stderr)
    requests=[json.loads(l) for l in (case/'requests.jsonl').read_text().splitlines()]
    if proc.returncode not in (0,4,5,7):
        print(proc.stderr,flush=True)
    return proc, requests


def prepare_real_cli():
    cli = work / 'cli'
    if cli.exists():
        return cli
    (cli / 'src').mkdir(parents=True)
    shutil.copyfile(command_file, cli / 'dsr')
    for module in (root / 'src').glob('*.sh'):
        shutil.copyfile(module, cli / 'src' / module.name)
    # Keep option parsing, source admission and custody real. Only the GitHub
    # authentication and HTTP boundary are replaced with the existing fixture.
    with (cli / 'src' / 'github.sh').open('a') as handle:
        handle.write('\ngh_check() { return 0; }\ngh_check_token() { return 0; }\n'
                     'gh_api() { python3 "$CASE/api.py" < <(printf \'%s\\0\' "$@"); }\n')
    return cli


def test_removed_source_only_release():
    cli = prepare_real_cli()

    def run(case, label, arguments):
        env = dict(os.environ, CASE=str(case), DSR_CONFIG_DIR=str(case),
                   DSR_CONFIG_FILE=str(case / 'config.yaml'),
                   DSR_REPOS_FILE=str(case / 'repos.yaml'),
                   DSR_HOSTS_FILE=str(case / 'hosts.yaml'),
                   DSR_STATE_DIR=str(case / 'state'), DSR_CACHE_DIR=str(case / 'cache'),
                   DSR_LOG_FILE=str(case / 'state' / 'run.log'),
                   ACT_REPOS_DIR=str(case / 'repos.d'), NO_COLOR='1')
        proc = subprocess.run(['bash', str(cli / 'dsr'), '--json'] + arguments,
                              env=env, capture_output=True, text=True, timeout=60)
        (case / (label + '.stdout')).write_text(proc.stdout)
        (case / (label + '.stderr')).write_text(proc.stderr)
        return proc

    def release_arguments(case, dry=True):
        return (['--dry-run'] if dry else []) + [
            'release', 'source-only', 'app', '1.2.3',
            '--notes-file', str(case / 'notes.md'), '--no-dispatch']

    case, repo, config = setup('removed-source-only-cli')
    selected = case / 'selected-source.yaml'
    (case / 'repos.d' / 'app.yaml').rename(selected)
    registered = run(case, 'register', ['repos', 'add', 'owner/app', '--source-config', str(selected)])
    assert_ok('real CLI registers a source-only recipe without native defaults or registry authority',
              registered.returncode == 0 and not (case / 'repos.yaml').exists() and
              json.loads(subprocess.check_output(['yq', '-o=json', '.',
                         str(case / 'repos.d' / 'app.yaml')], text=True)) == config)
    removed = run(case, 'remove', ['repos', 'remove', 'app'])
    assert_ok('real CLI removes source-only automation with no legacy registry',
              removed.returncode == 0 and not (case / 'repos.yaml').exists())
    recipe = case / 'repos.d' / 'app.yaml'
    disabled = json.loads(subprocess.check_output(['yq', '-o=json', '.', str(recipe)], text=True))
    assert_ok('source-only removal preserves its recipe and sets boolean enabled false',
              disabled == dict(config, enabled=False))
    disabled_bytes = recipe.read_bytes()
    preview = run(case, 'preview', release_arguments(case))
    assert_ok('real CLI permits explicit source-only preview after automation removal',
              preview.returncode == 0)
    envelope = json.loads(preview.stdout)
    requests = [json.loads(line) for line in (case / 'requests.jsonl').read_text().splitlines()]
    assert_ok('removed source-only preview has a truthful result and no publication effects',
              envelope['command'] == 'release source-only' and envelope['exit_code'] == 0 and
              not any('--post' in request or '--method' in request for request in requests) and
              not (case / 'state' / 'source-only').exists() and recipe.read_bytes() == disabled_bytes)
    published = run(case, 'publish', release_arguments(case, dry=False))
    assert_ok('real CLI can explicitly publish the removed source-only recipe', published.returncode == 0)
    envelope = json.loads(published.stdout)
    receipt = json.loads(Path(envelope['details']['receipt']).read_text())
    remote = json.loads((case / 'remote.json').read_text())
    requests = [json.loads(line) for line in (case / 'requests.jsonl').read_text().splitlines()]
    assert_ok('manual publication keeps the automation opt-out and binds its exact recipe',
              recipe.read_bytes() == disabled_bytes and receipt['status'] == 'success' and
              receipt['config_sha256'] == hashlib.sha256(disabled_bytes).hexdigest() and
              receipt['git_sha'] == (case / 'sha').read_text().strip() and
              envelope['details']['draft'] is False and remote['draft'] is False and remote['assets'] == [] and
              sum('--post' in request for request in requests) == 1 and
              sum('/assets?' in request[0] for request in requests) >= 2)

    case, repo, config = setup('enabled-true-source-only-cli')
    config['enabled'] = True
    (case / 'repos.d' / 'app.yaml').write_text(json.dumps(config))
    preview = run(case, 'preview', release_arguments(case))
    assert_ok('source-only admission also accepts explicit boolean enabled true', preview.returncode == 0)

    for label, value in [('null', None), ('string', 'false'), ('number', 0), ('array', []), ('mapping', {})]:
        case, repo, config = setup('invalid-source-only-enabled-' + label)
        config['enabled'] = value
        (case / 'repos.d' / 'app.yaml').write_text(json.dumps(config))
        rejected = run(case, 'reject', release_arguments(case))
        assert_ok('source-only refuses ' + label + ' enabled metadata before GitHub requests',
                  rejected.returncode == 4 and not (case / 'requests.jsonl').read_text() and
                  not (case / 'state' / 'source-only').exists())

    for label, fields in [
        ('build-command', {'build_cmd': 'cargo build --release'}),
        ('targets', {'targets': ['linux/amd64']}),
        ('binary-contract', {'release_contract': {'exact_primary_assets': {'linux/amd64': 'app.tar.gz'}}}),
        ('inheritance', {'extends': 'binary.yaml'}),
        ('registry', {}),
        ('conflicting-dispatch', {}),
    ]:
        case, repo, config = setup('disabled-source-only-refuses-' + label)
        config.update(fields, enabled=False)
        (case / 'repos.d' / 'app.yaml').write_text(json.dumps(config))
        if label == 'registry':
            (case / 'repos.yaml').write_text(json.dumps({'tools': {'app': {
                'repo': config['repo'], 'local_path': config['local_path']}}}))
        arguments = release_arguments(case)
        if label == 'conflicting-dispatch':
            arguments.append('--dispatch')
        rejected = run(case, 'reject', arguments)
        assert_ok('disabled source-only still refuses ' + label + ' before GitHub requests',
                  rejected.returncode == 4 and not (case / 'requests.jsonl').read_text() and
                  not (case / 'state' / 'source-only').exists())


def test_source_only_interruptions(smoke=False):
    names=('tag','initial-scan','create-before','create-after','created-scan','inventory',
           'pre-publish-tag','publish-before','publish-after','post-read','post-inventory',
           'post-tag','restore-patch-before','restore-patch-after','restore-read',
           'resume-read','resume-tag')
    selected=os.environ.get('DSR_TEST_SOURCE_ONLY_INTERRUPTION_CASE','all')
    status_selected=os.environ.get('DSR_TEST_RELEASE_INTERRUPTION_STATUS','all')
    if (selected not in ('all',)+names or
            (selected!='all' and os.environ.get('DSR_TEST_SOURCE_ONLY_INTERRUPTION_ONLY')!='1')):
        raise AssertionError('Select a known source-only interruption case with its ONLY selector')
    statuses=(2,5,124,125,129,130,137,143,255) if status_selected=='all' else (int(status_selected),)
    if any(status not in (2,5,124,125,129,130,137,143,255) for status in statuses):
        raise AssertionError('Select a supported source-only terminal adapter status')
    chosen=('create-after','publish-after','post-inventory') if smoke else names
    if not smoke:
        # Ordinary ambiguous POST/PATCH responses still reconcile against real
        # nonce-owned metadata and retain a successful private receipt.
        for label,control in [('valid',{}),('lost-post',{'lost_post':True}),('lost-patch',{'lost_patch':True})]:
            case,_,_=setup('interruption-control-'+label,control)
            proc,requests=invoke(case,json_mode=True)
            assert_ok('source interruption '+label+' control publishes and observes success',
                      proc.returncode==0 and json.loads(proc.stdout)['status']=='success' and
                      json.loads((case/'remote.json').read_text())['draft'] is False)
    for status in (130,) if smoke else statuses:
        for name in chosen:
            if not smoke and selected not in ('all',name):continue
            label='source-stop-'+name+'-'+str(status)
            case,_,_=setup(label)
            flags=['--notes-file',str(case/'notes.md'),'--no-dispatch']
            original=None
            if name.startswith('resume-'):
                producer,_=invoke(case,flags+['--draft'],json_mode=True)
                assert_ok(label+' starts with a real retained source draft',producer.returncode==0)
                original=Path(json.loads(producer.stdout)['details']['receipt'])
                flags+=['--resume-receipt',str(original),'--publish-draft']
            rule=dict(status=status,output='partial')
            controls={}
            stage='verification'
            if name in ('tag','pre-publish-tag','post-tag','resume-tag'):
                rule['endpoint']='repos/owner/app/git/ref/tags/v1.2.3'
                if name=='pre-publish-tag':rule['occurrence']=4
                elif name=='post-tag':rule['phase']='public'
                elif name=='resume-tag':rule['occurrence']=2
            elif name in ('initial-scan','created-scan'):
                rule.update(endpoint='repos/owner/app/releases?*',occurrence=2 if name=='created-scan' else 1)
            elif name.startswith('create-'):
                stage='create'
                rule.update(endpoint='repos/owner/app/releases',method='POST',
                            output='complete' if name=='create-after' else 'partial')
            elif name in ('inventory','post-inventory'):
                rule.update(endpoint='repos/owner/app/releases/9/assets?*',
                            phase='public' if name=='post-inventory' else 'draft')
            elif name.startswith('publish-'):
                stage='publish'
                rule.update(endpoint='repos/owner/app/releases/9',method='PATCH',patch_draft=False,
                            output='complete' if name=='publish-after' else 'partial')
            elif name in ('post-read','resume-read'):
                rule.update(endpoint='repos/owner/app/releases/9',phase='public' if name=='post-read' else 'draft')
            else:
                stage='restore'
                controls['move_tag_after_publish']=True
                rule['endpoint']='repos/owner/app/releases/9'
                if name=='restore-read':rule['phase']='restored'
                else:
                    rule.update(method='PATCH',patch_draft=True,
                                output='complete' if name=='restore-patch-after' else 'partial')
            controls['stop_request']=rule
            (case/'control.json').write_text(json.dumps(controls));(case/'requests.jsonl').write_text('')
            proc,requests=invoke(case,flags,json_mode=True)
            assert_ok(label+' returns public interruption status',proc.returncode==5)
            envelope=json.loads(proc.stdout)
            assert_ok(label+' retains the original stop in one JSON error response',
                      envelope['command']=='release source-only' and envelope['status']=='error' and
                      envelope['exit_code']==5 and envelope['details']['interruption']==dict(
                          stage=stage,exit_code=status,outcome='unconfirmed'))
            marker=json.loads((case/'stopped-request.json').read_text())
            assert_ok(label+' performs no API request after the stopped operation',
                      len(requests)==marker['count'] and requests[-1]==marker['request'])
            receipts=list((case/'state'/'source-only').glob('*.json.*'))
            assert_ok(label+' preserves every held receipt inode and byte without success conversion',
                      {str(path) for path in receipts}==set(marker['receipts']) and
                      all(hashlib.sha256(Path(path).read_bytes()).hexdigest()==record['sha256'] and
                          Path(path).stat().st_ino==record['inode'] and
                          (record['status']=='pending' or Path(path)==original)
                          for path,record in marker['receipts'].items()))
            if name in ('create-after','publish-after','post-read','post-inventory','post-tag',
                        'restore-patch-before','restore-patch-after','restore-read'):
                expected_draft=name in ('create-after','restore-patch-after','restore-read')
                assert_ok(label+' leaves the exact server visibility reached before stopping',
                          json.loads((case/'remote.json').read_text())['draft'] is expected_draft)
            if name.startswith(('publish-','post-','restore-')):
                pending=[json.loads(path.read_text()) for path in receipts if path!=original]
                assert_ok(label+' retains the exact release ID before publication or recovery',
                          len(pending)==1 and pending[0]['status']=='pending' and
                          pending[0]['release_id']==9 and pending[0]['tag']=='v1.2.3' and
                          pending[0]['git_sha']==(case/'sha').read_text().strip() and
                          pending[0]['publication_requested'] is True)
            if any(record['status']=='pending' for record in marker['receipts'].values()):
                assert_ok(label+' exposes its preserved recovery receipt path',
                          any(path in proc.stderr for path,record in marker['receipts'].items()
                              if record['status']=='pending'))


resume_labels=('resume','resume-legacy','resume-draft','resume-dry-run','resume-notes',
               'resume-config','resume-registry','resume-tag','resume-mode','resume-symlink',
               'resume-hardlink','resume-outside','resume-schema','resume-nonce',
               'resume-metadata','resume-wrong-id','resume-hidden-asset','resume-lost-patch',
               'resume-scan-id','resume-parent-mode','resume-inode','resume-path-race',
               'resume-optimized-mode')

def prepare_resume(label):
    case,repo,config=setup(label,{'omit_created':True})
    initial_flags=['--notes-file',str(case/'notes.md'),'--no-dispatch']
    if label=='resume-draft':initial_flags+=['--draft']
    first,requests=invoke(case,initial_flags)
    return case,repo,config,initial_flags,first,requests



def source_dispatch_setup(label, controls=None, repos=None):
    case, repo, config = setup('dispatch-' + label, controls)
    selected = ['Dest/Two', 'dest/one', 'DEST/ONE'] if repos is None else repos
    (case / 'config.yaml').write_text(json.dumps({
        'dispatch': {'enabled': True, 'event_type': 'source|ready', 'repos': selected}}))
    (case / 'bin').mkdir()
    transport = case / 'bin' / 'curl'
    transport.write_text(dispatch_curl_source)
    transport.chmod(0o700)
    return case, repo, config


def source_dispatch_environment(case, token=True):
    env = dict(os.environ)
    for name in ('DSR_DISPATCH_ENABLED', 'DSR_DISPATCH_EVENT', 'DSR_DISPATCH_REPOS',
                 'DISPATCH_STATE_DIR', 'DSR_REPOS_FILE'):
        env.pop(name, None)
    env.update(CASE=str(case), ROOT=str(root), FUNCTIONS=str(functions),
               DSR_CONFIG_DIR=str(case), DSR_CONFIG_FILE=str(case / 'config.yaml'),
               DSR_REPOS_FILE=str(case / 'repos.yaml'), DSR_HOSTS_FILE=str(case / 'hosts.yaml'),
               DSR_STATE_DIR=str(case / 'state'), DSR_CACHE_DIR=str(case / 'cache'),
               DSR_LOG_FILE=str(case / 'state' / 'run.log'), ACT_REPOS_DIR=str(case / 'repos.d'),
               DSR_GH_TOKEN='source-dispatch-fixture-token' if token else '',
               GITHUB_TOKEN='', GH_TOKEN='', NO_COLOR='1',
               PATH=str(case / 'bin') + os.pathsep + os.environ['PATH'],
               DISPATCH_MAX_RETRIES='2', DISPATCH_RETRY_DELAY='0',
               DISPATCH_TIMEOUT='5', DISPATCH_MAX_WAIT='0', DISPATCH_PARALLELISM='1')
    return env


def source_dispatch_run(case, label, arguments, dry=False, token=True, environment=None):
    argv = ['bash', str(prepare_real_cli() / 'dsr'), '--json']
    if dry:
        argv.append('--dry-run')
    env = source_dispatch_environment(case, token)
    env.update(environment or {})
    proc = subprocess.run(argv + arguments, env=env,
                          capture_output=True, text=True, timeout=60)
    (case / (label + '.stdout')).write_text(proc.stdout)
    (case / (label + '.stderr')).write_text(proc.stderr)
    try:
        envelope = json.loads(proc.stdout)
    except ValueError:
        envelope = {}
    return proc, envelope


def source_dispatch_publish(case, label='publish', flags=None, tag=None, dry=False, environment=None):
    arguments = ['release', 'source-only', 'app']
    arguments += ['--tag', tag] if tag else ['1.2.3']
    arguments += ['--notes-file', str(case / 'notes.md')]
    arguments += ['--dispatch'] if flags is None else flags
    return source_dispatch_run(case, label, arguments, dry=dry, environment=environment)


def source_dispatch_requests(case):
    return [json.loads(line) for line in (case / 'requests.jsonl').read_text().splitlines()]


def source_dispatch_posts(case):
    log = case / 'dispatch-posts.jsonl'
    return [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []


def source_dispatch_outbox(envelope):
    path = Path(envelope['details']['dispatch']['outbox_file'])
    return path, json.loads(path.read_text())


def source_dispatch_public(case, proc, envelope, label):
    assert_ok(label + ' preserves successful source publication',
              proc.returncode == 0 and envelope.get('exit_code') == 0 and
              envelope.get('command') == 'release source-only')
    receipt = Path(envelope['details']['receipt'])
    saved = json.loads(receipt.read_text())
    remote = json.loads((case / 'remote.json').read_text())
    assert_ok(label + ' retains exact public source identity and its durable success receipt',
              saved['status'] == 'success' and saved['publication_mode'] == 'source-only' and
              saved['release_id'] == 9 and saved['draft'] is False and saved['asset_count'] == 0 and
              saved['git_sha'] == (case / 'sha').read_text().strip() and
              remote['draft'] is False and remote['id'] == 9 and remote['assets'] == [] and
              receipt.stat().st_mode & 0o777 == 0o600)
    return receipt, saved


def source_dispatch_probe(case, label, arguments):
    # Load the actual shared implementations for admission-only controls.
    # gh_api remains the same explicit GitHub fixture used by publication.
    script = r'''
set -uo pipefail
source "$ROOT/src/github.sh"
source "$ROOT/src/dispatch.sh"
source "$FUNCTIONS"
log_error() { printf 'ERROR %s\n' "$*" >&2; }
gh_api() { python3 "$CASE/api.py" < <(printf '%s\0' "$@"); }
"$@"
'''
    proc = subprocess.run(['bash', '-c', script, 'source-dispatch-probe'] + arguments,
                          env=source_dispatch_environment(case), capture_output=True,
                          text=True, timeout=60)
    (case / (label + '.stdout')).write_text(proc.stdout)
    (case / (label + '.stderr')).write_text(proc.stderr)
    return proc


def test_source_only_dispatch():
    choices = ('delivery', 'recovery', 'draft', 'tag', 'preflight',
               'transport-rejected', 'transport-uncertain', 'transport-cancelled',
               'guard-body', 'guard-target', 'guard-embedded', 'guard-inventory',
               'guard-tag', 'guard-receipt', 'guard-retry', 'offline', 'binary',
               'recipe', 'recipe-precedence', 'recipe-admission')
    selected = os.environ.get('DSR_TEST_SOURCE_ONLY_DISPATCH_CASE', 'all')
    if selected != 'all' and selected not in choices:
        raise AssertionError('Unknown source-only dispatch case: ' + selected)
    run = lambda name: selected in ('all', name)

    if run('recipe'):
        case, repo, recipe = source_dispatch_setup('recipe',
            {'dispatch_outcomes': {'dest/two': 'rejected'}})
        policy = dict(enabled=False, event_type='source-recipe|ready',
                      repos=[' Dest/Two ', 'dest/one', 'DEST/ONE'])
        recipe.update(dispatch=policy, enabled=False)
        installed = case / 'repos.d' / 'app.yaml'
        installed.write_text(json.dumps(recipe))
        selected_recipe = case / 'selected-source.yaml'
        installed.rename(selected_recipe)
        registration = ['repos', 'add', 'owner/app', '--source-config', str(selected_recipe)]
        preview, _ = source_dispatch_run(case, 'register-preview', registration, dry=True)
        assert_ok('source recipe dispatch registration previews without publishing configuration',
                  preview.returncode == 0 and not installed.exists() and
                  not (case / 'repos.yaml').exists() and not source_dispatch_posts(case))
        registered, _ = source_dispatch_run(case, 'register', registration)
        assert_ok('actual source recipe registration retains the exact typed downstream policy',
                  registered.returncode == 0 and not (case / 'repos.yaml').exists() and
                  json.loads(subprocess.check_output(['yq', '-o=json', '.', str(installed)], text=True)) == recipe)
        inspected, info = source_dispatch_run(case, 'info', ['repos', 'info', 'app'])
        validated, _ = source_dispatch_run(case, 'validate', ['repos', 'validate', 'app'])
        assert_ok('public source recipe inspection and validation admit the configured dispatch mapping',
                  inspected.returncode == 0 and validated.returncode == 0 and
                  info['details']['repos'][0]['dispatch'] == policy)
        recipe_bytes = installed.read_bytes()
        published, envelope = source_dispatch_publish(case)
        receipt, saved = source_dispatch_public(case, published, envelope, 'recipe dispatch')
        outbox, state = source_dispatch_outbox(envelope)
        report = envelope['details']['dispatch']
        assert_ok('explicit source dispatch uses recipe receivers and event over the global policy',
                  report['event'] == policy['event_type'] and report['repos'] == ['dest/one', 'dest/two'] and
                  report['status'] == 'failed' and report['exit_code'] == 1 and
                  [post['repo'] for post in source_dispatch_posts(case)] == ['dest/one', 'dest/two'])
        assert_ok('source publication fingerprints the exact registered dispatch policy',
                  installed.read_bytes() == recipe_bytes and
                  saved['config_sha256'] == hashlib.sha256(recipe_bytes).hexdigest() and
                  all(json.loads(row['body'])['event_type'] == policy['event_type']
                      for row in state['plan']['requests']))
        receipt_bytes = receipt.read_bytes()
        recipe['dispatch'] = dict(enabled=True, event_type='changed-policy', repos=['dest/changed'])
        installed.write_text(json.dumps(recipe))
        (case / 'config.yaml').write_text(json.dumps({'dispatch': recipe['dispatch']}))
        (case / 'control.json').write_text('{}')
        recovered, recovery = source_dispatch_run(case, 'recover-recipe-dispatch',
            ['release', 'dispatch', '--outbox', str(outbox)])
        posts = source_dispatch_posts(case)
        assert_ok('saved release recovery retains the original recipe selection after configuration edits',
                  recovered.returncode == 0 and recovery['details']['status'] == 'accepted' and
                  [post['repo'] for post in posts] == ['dest/one', 'dest/two', 'dest/two'] and
                  json.loads(outbox.read_text())['plan'] == state['plan'] and
                  receipt.read_bytes() == receipt_bytes)

    if run('recipe-precedence'):
        cases = [
            ('partial', {'event_type': 'recipe-event'}, None, {}, 'recipe-event', ['dest/one', 'dest/two']),
            ('null', None, None, {}, 'source|ready', ['dest/one', 'dest/two']),
            ('null-fields', {'event_type': None, 'repos': None, 'enabled': None}, None, {},
             'source|ready', ['dest/one', 'dest/two']),
            ('environment', {'event_type': 'recipe-event', 'repos': ['dest/recipe']}, None,
             {'DSR_DISPATCH_EVENT': 'environment-event', 'DSR_DISPATCH_REPOS': 'dest/environment'},
             'environment-event', ['dest/environment']),
            ('cli', {'event_type': 'recipe-event', 'repos': ['dest/recipe']},
             ['--dispatch', '--dispatch-event', 'cli-event', '--dispatch-repos', 'dest/cli'],
             {'DSR_DISPATCH_EVENT': 'environment-event', 'DSR_DISPATCH_REPOS': 'dest/environment'},
             'cli-event', ['dest/cli']),
            ('empty', {'repos': []}, None, {}, 'source|ready', []),
        ]
        for label, policy, flags, environment, event, repos in cases:
            case, repo, recipe = source_dispatch_setup('recipe-precedence-' + label)
            recipe['dispatch'] = policy
            installed = case / 'repos.d' / 'app.yaml'
            installed.write_text(json.dumps(recipe))
            before = installed.read_bytes()
            preview, envelope = source_dispatch_publish(case, flags=flags, dry=True, environment=environment)
            assert_ok(label + ' source dispatch applies the established precedence and empty-selection policy',
                      preview.returncode == 0 and envelope['details']['dispatch']['event'] == event and
                      envelope['details']['dispatch']['repos'] == repos and
                      envelope['details']['dispatch']['reason'] == ('dry_run' if repos else 'no_destinations'))
            assert_ok(label + ' policy preview preserves the recipe and creates no publication or handoff',
                      installed.read_bytes() == before and not source_dispatch_posts(case) and
                      not (case / 'state' / 'source-only').exists() and not (case / 'state' / 'dispatch').exists())
        case, repo, recipe = source_dispatch_setup('recipe-explicit-consent')
        recipe['dispatch'] = dict(enabled=True, event_type='recipe-event', repos=['dest/recipe'])
        (case / 'repos.d' / 'app.yaml').write_text(json.dumps(recipe))
        refused, _ = source_dispatch_publish(case, 'missing-consent', flags=[])
        assert_ok('configured source dispatch still requires explicit publication-time consent',
                  refused.returncode == 4 and not source_dispatch_requests(case) and not source_dispatch_posts(case))
        published, envelope = source_dispatch_publish(case, flags=['--no-dispatch'])
        source_dispatch_public(case, published, envelope, 'source recipe explicit opt-out')
        assert_ok('explicit source opt-out suppresses configured downstream work',
                  'dispatch' not in envelope['details'] and not source_dispatch_posts(case) and
                  not (case / 'state' / 'dispatch').exists())

    if run('recipe-admission'):
        for label, policy in [
            ('mapping', 'dest/one'), ('unknown-key', {'destination': 'dest/one'}),
            ('enabled', {'enabled': 'false'}), ('event', {'event_type': 'line\nbreak'}),
            ('repos', {'repos': 'dest/one'}), ('entry', {'repos': ['dest/one', None]}),
            ('destination', {'repos': ['bad/../repo']}),
        ]:
            case, repo, recipe = source_dispatch_setup('recipe-invalid-' + label)
            recipe['dispatch'] = policy
            installed = case / 'repos.d' / 'app.yaml'
            installed.write_text(json.dumps(recipe))
            selected_recipe = case / 'selected-source.yaml'
            installed.rename(selected_recipe)
            refused, _ = source_dispatch_run(case, 'invalid-import',
                ['repos', 'add', 'owner/app', '--source-config', str(selected_recipe)])
            assert_ok(label + ' source dispatch policy fails registration before configuration writes',
                      refused.returncode == 4 and not installed.exists() and not (case / 'repos.yaml').exists())
            selected_recipe.rename(installed)
            refused, _ = source_dispatch_publish(case, flags=['--no-dispatch'])
            assert_ok(label + ' invalid source recipe also refuses manual publication before API calls',
                      refused.returncode == 4 and not source_dispatch_requests(case) and
                      not source_dispatch_posts(case) and not (case / 'state' / 'source-only').exists())

    if run('delivery'):
        changed = {'dispatch': {'enabled': True, 'event_type': 'changed-after-create',
                                'repos': ['dest/moved']}}
        case, repo, _ = source_dispatch_setup('delivery',
            {'dispatch_config_after_create': changed})
        proc, envelope = source_dispatch_publish(case)
        receipt, saved = source_dispatch_public(case, proc, envelope, 'dispatch delivery')
        outbox, state = source_dispatch_outbox(envelope)
        report = envelope['details']['dispatch']
        posts = source_dispatch_posts(case)
        expected = dict(tool='app', version='1.2.3', tag='v1.2.3', repo='owner/app',
                        sha=saved['git_sha'], run_id='release-9', release_url=saved['url'],
                        publication_mode='source-only')
        assert_ok('source dispatch freezes normalized event and destinations before publication',
                  report['status'] == 'completed' and report['exit_code'] == 0 and
                  report['event'] == 'source|ready' and report['repos'] == ['dest/one', 'dest/two'] and
                  [row['repo'] for row in posts] == ['dest/one', 'dest/two'] and
                  json.loads((case / 'config.yaml').read_text()) == changed)
        assert_ok('source dispatch retains a stable release ID and explicit zero-asset publication proof',
                  state['plan']['payload'] == expected and
                  state['plan']['release_binding']['assets'] == [] and
                  state['plan']['release_binding']['publication'] == dict(
                      mode='source-only', tool='app', receipt=str(receipt),
                      receipt_sha256=hashlib.sha256(receipt.read_bytes()).hexdigest()))
        assert_ok('every real transport sees durable public success and exact private sending intent',
                  len(posts) == 2 and all(row['source_successes'] and row['private_receipt'] and
                      row['release']['draft'] is False and row['release']['assets'] == [] and
                      row['receipt_sha256'] == row['proof']['receipt_sha256'] and
                      row['outbox'] == str(outbox) for row in posts))
        for planned, posted in zip(state['plan']['requests'], posts):
            body = json.loads(posted['body'])
            assert_ok('source dispatch preserves the exact bounded payload and body hash for ' + planned['repo'],
                      posted['body'] == planned['body'] and body['event_type'] == 'source|ready' and
                      body['client_payload'] == dict(expected, source_repo='owner/app',
                                                     delivery_id=planned['delivery_id']) and
                      len(body['client_payload']) == 10 and
                      hashlib.sha256(posted['body'].encode()).hexdigest() == planned['request_sha256'])
        assert_ok('accepted source fan-out records both HTTP acknowledgements',
                  all(row['history'][-1]['outcome'] == 'accepted' and
                      row['history'][-1]['receipt']['http_status'] == '204'
                      for row in state['deliveries']))

    if run('recovery'):
        case, repo, _ = source_dispatch_setup('recovery',
            {'dispatch_outcomes': {'dest/two': 'rejected'}})
        first, first_envelope = source_dispatch_publish(case)
        original, saved = source_dispatch_public(case, first, first_envelope, 'partial dispatch')
        original_bytes = original.read_bytes()
        outbox, initial = source_dispatch_outbox(first_envelope)
        assert_ok('definitively rejected dispatch is advisory and retains the same public release',
                  first_envelope['details']['dispatch']['status'] == 'failed' and
                  first_envelope['details']['dispatch']['exit_code'] == 1 and
                  [row['history'][-1]['outcome'] for row in initial['deliveries']] == ['accepted', 'rejected'])
        (case / 'control.json').write_text('{}')
        second, second_envelope = source_dispatch_publish(case, 'resume',
            ['--dispatch', '--resume-receipt', str(original)])
        current, _ = source_dispatch_public(case, second, second_envelope, 'source receipt recovery')
        same_outbox, recovered = source_dispatch_outbox(second_envelope)
        assert_ok('public source recovery reuses the earliest ID-bound proof and accepted delivery identity',
                  same_outbox == outbox and recovered['plan'] == initial['plan'] and
                  current != original and original.read_bytes() == original_bytes and
                  json.loads(current.read_text())['resumed_from'] == str(original) and
                  [len(row['history']) for row in recovered['deliveries']] == [1, 2] and
                  all(row['history'][-1]['outcome'] == 'accepted' for row in recovered['deliveries']))
        posts = source_dispatch_posts(case)
        assert_ok('source recovery retries only the rejected destination with identical request bytes',
                  [row['repo'] for row in posts] == ['dest/one', 'dest/two', 'dest/two'] and
                  posts[1]['body'] == posts[2]['body'])
        stable_state = outbox.read_bytes()
        third, third_envelope = source_dispatch_publish(case, 'repeat-public',
            ['--dispatch', '--resume-receipt', str(current)])
        assert_ok('repeated public receipt recovery does not replay accepted deliveries or rewrite the outbox',
                  third.returncode == 0 and third_envelope['details']['dispatch']['exit_code'] == 0 and
                  outbox.read_bytes() == stable_state and source_dispatch_posts(case) == posts and
                  sum('--post' in row for row in source_dispatch_requests(case)) == 1 and
                  sum('--method' in row for row in source_dispatch_requests(case)) == 1)

    if run('draft'):
        case, repo, _ = source_dispatch_setup('draft')
        first, first_envelope = source_dispatch_publish(case, flags=['--dispatch', '--draft'])
        original = Path(first_envelope['details']['receipt'])
        original_bytes = original.read_bytes()
        assert_ok('dispatch consent never sends a private retained draft',
                  first.returncode == 0 and first_envelope['details']['dispatch']['reason'] == 'draft' and
                  first_envelope['details']['dispatch']['status'] == 'skipped' and
                  json.loads((case / 'remote.json').read_text())['draft'] is True and
                  not source_dispatch_posts(case) and not (case / 'state' / 'dispatch').exists())
        plain, plain_envelope = source_dispatch_publish(case, 'plain-resume',
            ['--dispatch', '--resume-receipt', str(original)])
        current = Path(plain_envelope['details']['receipt'])
        assert_ok('plain source draft recovery preserves private visibility and no outbox',
                  plain.returncode == 0 and plain_envelope['details']['draft'] is True and
                  not source_dispatch_posts(case) and not (case / 'state' / 'dispatch').exists())
        promoted, promoted_envelope = source_dispatch_publish(case, 'promote',
            ['--dispatch', '--resume-receipt', str(current), '--publish-draft'])
        source_dispatch_public(case, promoted, promoted_envelope, 'draft promotion dispatch')
        outbox, state = source_dispatch_outbox(promoted_envelope)
        assert_ok('promotion walks draft ancestry to stable original custody without republishing',
                  state['plan']['release_binding']['publication']['receipt'] == str(original) and
                  original.read_bytes() == original_bytes and
                  len(source_dispatch_posts(case)) == 2 and
                  sum('--post' in row for row in source_dispatch_requests(case)) == 1 and
                  sum('--method' in row for row in source_dispatch_requests(case)) == 1)

    if run('tag'):
        case, repo, _ = source_dispatch_setup('exact-tag', repos=['dest/one'])
        tag = 'crate-cli-v2.0.0+build.5'
        subprocess.run(['git', '-C', str(repo), 'tag', '-a', tag, '-m', 'exact workspace tag'], check=True)
        published, envelope = source_dispatch_publish(case, tag=tag)
        receipt, saved = source_dispatch_public(case, published, envelope, 'exact-tag dispatch')
        outbox, state = source_dispatch_outbox(envelope)
        assert_ok('source dispatch preserves the non-version tag and public URL exactly',
                  saved['tag'] == tag and saved['url'].endswith('/tag/' + tag) and
                  state['plan']['payload']['tag'] == tag and state['plan']['payload']['version'] == tag)
        before_api = source_dispatch_requests(case)
        inspected, _ = source_dispatch_run(case, 'tag-status',
            ['release', 'dispatch', '--outbox', str(outbox), '--status'], token=False)
        assert_ok('saved source plan admits an exact non-v tag during offline structural recovery',
                  inspected.returncode == 0 and source_dispatch_requests(case) == before_api)
        stable = outbox.read_bytes()
        repeated, repeated_envelope = source_dispatch_publish(case, 'tag-resume',
            ['--dispatch', '--resume-receipt', str(receipt)], tag=tag)
        assert_ok('exact-tag source retry retains accepted delivery and immutable outbox',
                  repeated.returncode == 0 and repeated_envelope['details']['dispatch']['exit_code'] == 0 and
                  outbox.read_bytes() == stable and len(source_dispatch_posts(case)) == 1)

    if run('preflight'):
        invalid = [
            ('missing-choice', []),
            ('conflicting-choice', ['--dispatch', '--no-dispatch']),
            ('repeated-choice', ['--dispatch', '--dispatch']),
            ('event-with-optout', ['--no-dispatch', '--dispatch-event', 'source-ready']),
            ('repos-with-optout', ['--no-dispatch', '--dispatch-repos', 'dest/one']),
            ('empty-destination', ['--dispatch', '--dispatch-repos', 'dest/one,']),
            ('invalid-destination', ['--dispatch', '--dispatch-repos', 'bad/../repo']),
            ('control-event', ['--dispatch', '--dispatch-event', 'source\nready']),
            ('repeated-event', ['--dispatch', '--dispatch-event', 'one', '--dispatch-event', 'two']),
        ]
        for label, flags in invalid:
            case, repo, _ = source_dispatch_setup('preflight-' + label)
            rejected, _ = source_dispatch_publish(case, flags=flags)
            assert_ok(label + ' refuses before publication, source custody or dispatch intent',
                      rejected.returncode == 4 and not source_dispatch_requests(case) and
                      not source_dispatch_posts(case) and
                      not (case / 'state' / 'source-only').exists() and
                      not (case / 'state' / 'dispatch').exists())
        case, repo, _ = source_dispatch_setup('preflight-config')
        (case / 'config.yaml').write_text(json.dumps({'dispatch': {'repos': 'dest/one'}}))
        rejected, _ = source_dispatch_publish(case)
        assert_ok('malformed global dispatch selection cannot fall through to publication',
                  rejected.returncode == 4 and not source_dispatch_requests(case) and
                  not (case / 'state' / 'source-only').exists())
        case, repo, _ = source_dispatch_setup('dry-run')
        preview, envelope = source_dispatch_publish(case, dry=True)
        assert_ok('public source dispatch dry-run freezes a plan without receipts or side effects',
                  preview.returncode == 0 and envelope['details']['dispatch']['status'] == 'planned' and
                  envelope['details']['dispatch']['reason'] == 'dry_run' and
                  not any('--post' in row or '--method' in row for row in source_dispatch_requests(case)) and
                  not source_dispatch_posts(case) and
                  not (case / 'state' / 'source-only').exists() and
                  not (case / 'state' / 'dispatch').exists())
        case, repo, _ = source_dispatch_setup('explicit-optout')
        published, envelope = source_dispatch_publish(case, flags=['--no-dispatch'])
        source_dispatch_public(case, published, envelope, 'explicit dispatch opt-out')
        assert_ok('explicit opt-out overrides enabled global dispatch without changing existing result shape',
                  'dispatch' not in envelope['details'] and not source_dispatch_posts(case) and
                  not (case / 'state' / 'dispatch').exists())
        case, repo, _ = source_dispatch_setup('no-destinations', repos=[])
        published, envelope = source_dispatch_publish(case)
        source_dispatch_public(case, published, envelope, 'empty dispatch selection')
        assert_ok('explicit dispatch with no destinations reports a truthful skipped handoff',
                  envelope['details']['dispatch']['status'] == 'skipped' and
                  envelope['details']['dispatch']['reason'] == 'no_destinations' and
                  not source_dispatch_posts(case) and not (case / 'state' / 'dispatch').exists())

    for outcome in ('rejected', 'uncertain', 'cancelled'):
        if not run('transport-' + outcome):
            continue
        case, repo, _ = source_dispatch_setup('transport-' + outcome,
            {'dispatch_outcomes': {'dest/one': outcome}})
        published, envelope = source_dispatch_publish(case)
        receipt, saved = source_dispatch_public(case, published, envelope, outcome + ' downstream transport')
        receipt_bytes = receipt.read_bytes()
        outbox, initial = source_dispatch_outbox(envelope)
        expected_exit = {'rejected': 1, 'uncertain': 8, 'cancelled': 5}[outcome]
        assert_ok(outcome + ' transport retains an advisory failure and recoverable durable history',
                  envelope['details']['dispatch']['status'] == 'failed' and
                  envelope['details']['dispatch']['exit_code'] == expected_exit and
                  initial['deliveries'][0]['history'][-1]['outcome'] ==
                      ('rejected' if outcome == 'rejected' else 'uncertain'))
        if outcome == 'cancelled':
            assert_ok('actual terminated curl after 204-looking bytes stops the current fan-out',
                      [row['repo'] for row in source_dispatch_posts(case)] == ['dest/one'] and
                      initial['deliveries'][1]['history'] == [] and
                      initial['deliveries'][0]['history'][0]['receipt']['interruption']['exit_code'] == 143)
            # Recovery still has a pending receiver. An interrupted public
            # read cannot admit its POST, even with a complete JSON response.
            for endpoint, code in [('releases/9', 2), ('releases/9/assets?*', 124),
                                   ('git/ref/tags/v1.2.3', 143)]:
                control = {'stop_request': {'endpoint': 'repos/owner/app/' + endpoint,
                                            'status': code, 'output': 'complete'}}
                (case / 'control.json').write_text(json.dumps(control))
                state_bytes = outbox.read_bytes()
                stopped, report = source_dispatch_run(case, 'guard-stop-' + str(code),
                    ['release', 'dispatch', '--outbox', str(outbox)])
                marker = json.loads((case / 'stopped-request.json').read_text())
                assert_ok(endpoint + ' interrupted before POST retains all delivery and publication evidence',
                          stopped.returncode == 5 and report['details']['exit_code'] == 5 and
                          outbox.read_bytes() == state_bytes and receipt.read_bytes() == receipt_bytes and
                          len(source_dispatch_posts(case)) == 1 and
                          len(source_dispatch_requests(case)) == marker['count'])
        (case / 'control.json').write_text('{}')
        before = source_dispatch_posts(case)
        recovered, recovered_envelope = source_dispatch_run(case, 'normal-recovery',
            ['release', 'dispatch', '--outbox', str(outbox)])
        if outcome != 'rejected':
            after = source_dispatch_posts(case)
            assert_ok(outcome + ' normal recovery never silently replays an uncertain target',
                      recovered.returncode == 8 and
                      sum(row['repo'] == 'dest/one' for row in after) ==
                      sum(row['repo'] == 'dest/one' for row in before))
            recovered, recovered_envelope = source_dispatch_run(case, 'explicit-uncertain-retry',
                ['release', 'dispatch', '--outbox', str(outbox), '--retry-uncertain'])
        final = json.loads(outbox.read_text())
        assert_ok(outcome + ' real release-dispatch recovery sends only eligible retained requests',
                  recovered.returncode == 0 and recovered_envelope['details']['status'] == 'accepted' and
                  all(row['history'][-1]['outcome'] == 'accepted' for row in final['deliveries']) and
                  [len(row['history']) for row in final['deliveries']] == [2, 1] and
                  final['plan'] == initial['plan'] and receipt.read_bytes() == receipt_bytes and
                  json.loads((case / 'remote.json').read_text())['draft'] is False)
        if outcome != 'rejected':
            assert_ok(outcome + ' explicit uncertainty retry is retained as duplicate-risk evidence',
                      final['deliveries'][0]['history'][1]['resend_uncertain'] is True)
        posts = source_dispatch_posts(case)
        assert_ok(outcome + ' recovery preserves byte-identical event payloads',
                  [row['body'] for row in posts if row['repo'] == 'dest/one'][0] ==
                  [row['body'] for row in posts if row['repo'] == 'dest/one'][1])

    for mutation in ('body', 'target', 'embedded', 'inventory', 'tag', 'receipt', 'retry'):
        if not run('guard-' + mutation):
            continue
        controls = {'dispatch_mutation': 'inventory' if mutation == 'retry' else mutation}
        if mutation == 'retry':
            controls['dispatch_outcomes'] = {'dest/one': ['rate-limited', 'accepted']}
        case, repo, _ = source_dispatch_setup('guard-' + mutation, controls)
        published, envelope = source_dispatch_publish(case)
        assert_ok(mutation + ' dispatch drift never reverses durable source publication',
                  published.returncode == 0 and envelope['details']['status'] == 'success' and
                  json.loads((case / 'remote.json').read_text())['draft'] is False and
                  not any('--data' in row and json.loads(row[row.index('--data') + 1]).get('draft') is True
                          for row in source_dispatch_requests(case)))
        outbox, state = source_dispatch_outbox(envelope)
        assert_ok(mutation + ' source custody is rechecked before another actual POST',
                  envelope['details']['dispatch']['status'] == 'failed' and
                  envelope['details']['dispatch']['exit_code'] == (4 if mutation == 'receipt' else 7) and
                  len(source_dispatch_posts(case)) == 1 and state['deliveries'][1]['history'] == [])
        assert_ok(mutation + ' outbox retains the acknowledged attempt or guarded retry result',
                  state['deliveries'][0]['history'][-1]['outcome'] ==
                      ('blocked' if mutation == 'retry' else 'accepted'))
        if mutation == 'retry':
            assert_ok('rate-limit retry revalidates the complete empty inventory before resending',
                      state['deliveries'][0]['history'][-1]['receipt']['attempts'] == 1 and
                      source_dispatch_posts(case)[0]['outcome'] == 'rate-limited')

    if run('offline'):
        case, repo, _ = source_dispatch_setup('offline',
            {'dispatch_outcomes': {'dest/one': 'rejected'}}, repos=['dest/one'])
        published, envelope = source_dispatch_publish(case)
        source_dispatch_public(case, published, envelope, 'offline recovery fixture')
        outbox, state = source_dispatch_outbox(envelope)
        proof_file = Path(state['plan']['release_binding']['publication']['receipt'])
        observed = source_dispatch_probe(case, 'held-proof-fingerprint',
            ['_source_release_read_private_receipt', str(proof_file), str(proof_file.parent), 'app',
             state['plan']['payload']['tag']])
        assert_ok('held source fingerprint comes from the genuine private receipt reader', observed.returncode == 0)
        observed = json.loads(observed.stdout)
        fingerprint = {name: observed[name] for name in ('identity', 'directory_identity', 'sha256')}
        custody_arguments = ['_dispatch_source_custody', str(proof_file), 'owner/app', '9',
                             state['plan']['payload']['tag'], state['plan']['payload']['sha'],
                             state['plan']['payload']['release_url'], 'app', json.dumps(fingerprint)]
        admitted = source_dispatch_probe(case, 'held-proof-control', custody_arguments)
        assert_ok('unchanged held source receipt establishes the real ancestry proof',
                  admitted.returncode == 0 and json.loads(admitted.stdout) ==
                      state['plan']['release_binding']['publication'])
        held = proof_file.with_name(proof_file.name + '.held')
        proof_file.rename(held)
        before = outbox.read_bytes()
        before_api, before_posts = source_dispatch_requests(case), source_dispatch_posts(case)
        status, _ = source_dispatch_run(case, 'offline-status',
            ['release', 'dispatch', '--outbox', str(outbox), '--status'], token=False)
        preview, preview_envelope = source_dispatch_run(case, 'offline-preview',
            ['release', 'dispatch', '--outbox', str(outbox)], dry=True, token=False)
        assert_ok('offline outbox inspection validates structure without its unavailable private source proof',
                  status.returncode == 1 and preview.returncode == 0 and
                  preview_envelope['details']['mode'] == 'dry_run' and outbox.read_bytes() == before and
                  source_dispatch_requests(case) == before_api and source_dispatch_posts(case) == before_posts)
        refused, refused_envelope = source_dispatch_run(case, 'missing-proof-send',
            ['release', 'dispatch', '--outbox', str(outbox)])
        assert_ok('actual retry refuses missing private source custody before HTTP or new sending intent',
                  refused.returncode == 4 and refused_envelope['details']['exit_code'] == 4 and
                  outbox.read_bytes() == before and source_dispatch_requests(case) == before_api and
                  source_dispatch_posts(case) == before_posts and held.is_file())
        proof_file.write_bytes(held.read_bytes())
        proof_file.chmod(0o600)
        replaced = source_dispatch_probe(case, 'replaced-held-proof', custody_arguments)
        assert_ok('byte-identical replacement cannot substitute for the invocation-held success receipt',
                  proof_file.stat().st_ino != held.stat().st_ino and
                  hashlib.sha256(proof_file.read_bytes()).hexdigest() == fingerprint['sha256'] and
                  replaced.returncode == 4 and source_dispatch_requests(case) == before_api and
                  source_dispatch_posts(case) == before_posts and outbox.read_bytes() == before)

    if run('binary'):
        case, repo, _ = source_dispatch_setup('binary-empty-gate')
        published, envelope = source_dispatch_publish(case, flags=['--no-dispatch'])
        receipt, saved = source_dispatch_public(case, published, envelope, 'binary refusal fixture')
        before = source_dispatch_requests(case)
        rejected = source_dispatch_probe(case, 'binary-empty-binding',
            ['_dispatch_release_binding', 'owner/app', '9', saved['tag'], saved['git_sha'], saved['url'], '[]'])
        assert_ok('ordinary binary dispatch cannot authorize an empty expected inventory',
                  rejected.returncode == 4 and source_dispatch_requests(case) == before)
        forged = dict(mode='source-only', tool='app', receipt=str(receipt),
                      receipt_sha256='a' * 64)
        rejected = source_dispatch_probe(case, 'unproven-source-binding',
            ['_dispatch_release_binding', 'owner/app', '9', saved['tag'], saved['git_sha'],
             saved['url'], '[]', json.dumps(forged)])
        assert_ok('a source-only label without exact private receipt bytes is not dispatch authority',
                  rejected.returncode == 4 and source_dispatch_requests(case) == before)
        payload = dict(tool='app', version='1.2.3', tag=saved['tag'], repo='owner/app',
                       sha=saved['git_sha'], run_id='release-9', release_url=saved['url'])
        planned = source_dispatch_probe(case, 'ordinary-binary-plan',
            ['_dp_release_plan', 'owner/app', 'dest/one', json.dumps(payload), 'source|ready', '9'])
        assert_ok('binary gate control builds its requests through the real shared planner', planned.returncode == 0)
        plan = json.loads(planned.stdout)
        plan['release_binding'] = dict(tag=saved['tag'], sha=saved['git_sha'],
                                       release_url=saved['url'], prerelease=False, assets=[])
        state = dict(schema_version=1, kind='dsr-dispatch-outbox', plan=plan,
                     deliveries=[dict(repo=row['repo'], delivery_id=row['delivery_id'], history=[])
                                 for row in plan['requests']])
        malformed = case / 'binary-empty-state.json'
        malformed.write_text(json.dumps(state))
        rejected = source_dispatch_probe(case, 'binary-empty-saved-plan', ['_dispatch_saved_plan', str(malformed)])
        assert_ok('offline saved-plan admission also retains the binary nonempty-inventory requirement',
                  rejected.returncode == 2 and source_dispatch_requests(case) == before)


if os.environ.get('DSR_TEST_SOURCE_ONLY_DISPATCH_ONLY') == '1':
    test_source_only_dispatch()
    print(json.dumps({'passed': True, 'checks': checks, 'fixtures': str(work)}), flush=True)
    raise SystemExit(0)


if os.environ.get('DSR_TEST_SOURCE_ONLY_AUTOMATION_ONLY') == '1':
    test_removed_source_only_release()
    print(json.dumps({'passed':True,'checks':checks,'fixtures':str(work)}),flush=True)
    raise SystemExit(0)

if os.environ.get('DSR_TEST_SOURCE_ONLY_INTERRUPTION_ONLY')=='1':
    test_source_only_interruptions()
    print(json.dumps({'passed':True,'checks':checks,'fixtures':str(work)}),flush=True)
    raise SystemExit(0)

test_source_only_dispatch()

# Two workers prepare independent initial HTTP-visibility failures with their
# own Git/config/state trees and unchanged command deadlines. The main thread
# runs the independent initial cases during those real waits and remains the
# sole owner of assertions and counters. Join before any recovery/environment
# mutations, including the later PYTHONOPTIMIZE probe.
with ThreadPoolExecutor(max_workers=2) as pool:
    pending_resumes={label:pool.submit(prepare_resume,label) for label in resume_labels}
    test_removed_source_only_release()
    test_source_only_interruptions(smoke=True)

    for label,control in [('publish',{}),('lost-post',{'lost_post':True}),('lost-patch',{'lost_patch':True}),('annotated-remote',{'annotated_remote':True})]:
        case,repo,config=setup(label,control); proc,requests=invoke(case)
        assert_ok(label+' terminal success',proc.returncode==0)
        remote=json.loads((case/'remote.json').read_text())
        assert_ok(label+' exact multiline notes',remote['body'].startswith((case/'notes.md').read_text()+'\n\n<!-- dsr-source-only-create:'))
        assert_ok(label+' verified publication',remote['draft'] is False and remote['assets']==[])
        receipts=list((case/'state'/'source-only').glob('*.json.*'))
        assert_ok(label+' separate source receipt',len(receipts)==1 and json.loads(receipts[0].read_text())['publication_mode']=='source-only')
        assert_ok(label+' authoritative inventory observed',sum('/assets?' in r[0] for r in requests)>=2)

    # The public input admits reviewed notes up to 1 MiB. Exercise a real file
    # whose UTF-8 bytes exceed exec's 128 KiB argument limit, including literal
    # shell syntax, CRLF and trailing newlines. Git/config/custody remain real.
    for label,control in [('large-notes',{}),('large-notes-lost-post',{'lost_post':True})]:
        case,repo,config=setup(label,control)
        notes='@literal "quoted" \\ $HOME `data`\n'+('λ'*70000)+'\r\n\n'
        (case/'notes.md').write_bytes(notes.encode())
        assert_ok(label+' fixture exceeds argument limit',len(notes.encode())>131072)
        proc,requests=invoke(case,dry=True)
        assert_ok(label+' dry run admits exact notes without mutation',proc.returncode==0
                  and not any('--post' in r or '--method' in r for r in requests)
                  and not (case/'state').exists())
        flags=['--notes-file',str(case/'notes.md'),'--no-dispatch']
        proc,requests=invoke(case,flags+['--draft'])
        assert_ok(label+' creates recoverable draft',proc.returncode==0)
        remote=json.loads((case/'remote.json').read_text())
        body=remote['body']; prefix=notes+'\n\n<!-- dsr-source-only-create:'
        assert_ok(label+' preserves exact reviewed bytes',body.startswith(prefix)
                  and re.fullmatch(r'[0-9a-f]{64} -->',body[len(prefix):]) is not None
                  and remote['draft'] is True and remote['assets']==[])
        receipts=list((case/'state'/'source-only').glob('*.json.*'))
        assert_ok(label+' retains private metadata',len(receipts)==1
                  and json.loads(receipts[0].read_text())['metadata']['body']==body
                  and receipts[0].stat().st_mode&0o777==0o600)
        original=receipts[0]; original_bytes=original.read_bytes()
        proc,requests=invoke(case,flags+['--resume-receipt',str(original),'--publish-draft'])
        remote=json.loads((case/'remote.json').read_text())
        assert_ok(label+' promotes without recreating draft or changing custody',proc.returncode==0
                  and remote['draft'] is False and remote['body']==body and original.read_bytes()==original_bytes
                  and sum('--post' in r for r in requests)==1)
        previous=len(requests)
        (case/'notes.md').write_bytes(notes.encode()+b'changed reviewed notes')
        proc,requests=invoke(case,flags+['--resume-receipt',str(original)])
        assert_ok(label+' refuses changed notes before mutation',proc.returncode==4
                  and not any('--post' in r or '--method' in r for r in requests[previous:])
                  and original.read_bytes()==original_bytes)

    case,repo,config=setup('draft'); proc,requests=invoke(case,['--notes-file',str(case/'notes.md'),'--no-dispatch','--draft','--prerelease'])
    assert_ok('requested draft stays draft',proc.returncode==0 and json.loads((case/'remote.json').read_text())['draft'] is True)
    assert_ok('requested prerelease retained',json.loads((case/'remote.json').read_text())['prerelease'] is True)
    assert_ok('requested draft has no PATCH',not any('--method' in r for r in requests))
    case,repo,config=setup('dry-run'); proc,requests=invoke(case,dry=True)
    assert_ok('dry-run admitted',proc.returncode==0)
    assert_ok('dry-run no mutation/receipt',not any('--post' in r or '--method' in r for r in requests) and not (case/'state').exists())

    case,repo,config=setup('delayed-visibility',{'delay_created':2}); proc,requests=invoke(case)
    assert_ok('delayed visibility reconciles',proc.returncode==0)
    assert_ok('delayed visibility creates once',sum('--post' in r for r in requests)==1)

    prepared_resumes={label:future.result() for label,future in pending_resumes.items()}

for label in resume_labels:
    case,repo,config,initial_flags,first,requests=prepared_resumes[label]
    assert_ok(label+' omission keeps pending draft',first.returncode==7 and json.loads((case/'remote.json').read_text())['draft'] is True and not any('--method' in r for r in requests))
    pending=next((case/'state'/'source-only').glob('*.json.*'))
    if label=='resume-legacy':
        data=json.loads(pending.read_text());data.pop('registry_sha256');data.pop('requested_draft');pending.write_text(json.dumps(data))
    before=pending.read_bytes()
    control={}
    if label=='resume-notes':(case/'notes.md').write_text('changed reviewed notes')
    if label=='resume-config':
        config['local_path']=str(repo)+'/'
        (case/'repos.d'/'app.yaml').write_text(json.dumps(config))
    if label=='resume-registry':(case/'repos.yaml').write_text(json.dumps({'tools':{}}))
    if label=='resume-tag':control['remote_tag_wrong']=True
    if label=='resume-mode':pending.chmod(0o644)
    if label=='resume-optimized-mode':
        pending.chmod(0o644);os.environ['PYTHONOPTIMIZE']='1'
    if label=='resume-parent-mode':pending.parent.chmod(0o770)
    resume_path=pending
    if label=='resume-symlink':
        resume_path=pending.with_name(pending.name+'.link');resume_path.symlink_to(pending)
    if label=='resume-hardlink':
        resume_path=pending.with_name(pending.name+'.hard');os.link(pending,resume_path)
    if label=='resume-outside':
        resume_path=case/pending.name;shutil.copyfile(pending,resume_path);resume_path.chmod(0o600)
    if label in ('resume-schema','resume-nonce','resume-metadata'):
        data=json.loads(pending.read_text())
        if label=='resume-schema':data['publication_mode']='binary'
        if label=='resume-nonce':data['metadata']['body']=data['metadata']['body'].replace('dsr-source-only-create:','invalid-nonce:')
        if label=='resume-metadata':data['metadata']['name']='peer title'
        pending.write_text(json.dumps(data));before=pending.read_bytes()
    if label=='resume-wrong-id':control['wrong_observed_id']=True
    if label=='resume-hidden-asset':control['hidden_asset']=True
    if label=='resume-lost-patch':control['lost_patch']=True
    if label=='resume-scan-id':control['switch_scan_id']=True
    if label in ('resume-inode','resume-path-race'):
        control['receipt_replace']='symlink' if label=='resume-path-race' else 'regular'
        control['receipt_path']=str(pending)
    (case/'control.json').write_text(json.dumps(control))
    flags=initial_flags+['--resume-receipt',str(resume_path)]
    proc,requests=invoke(case,flags,dry=label=='resume-dry-run')
    if label=='resume-optimized-mode':os.environ.pop('PYTHONOPTIMIZE',None)
    assert_ok(label+' never recreates',sum('--post' in r for r in requests)==1)
    assert_ok(label+' original pending bytes retained',pending.read_bytes()==before)
    if label in ('resume','resume-legacy','resume-draft','resume-dry-run','resume-lost-patch'):
        assert_ok(label+' admitted',proc.returncode==0)
        if label in ('resume-draft','resume-dry-run'):
            assert_ok(label+' no publication PATCH',not any('--method' in r for r in requests))
        else:assert_ok(label+' published same owned ID',json.loads((case/'remote.json').read_text())['id']==9 and json.loads((case/'remote.json').read_text())['draft'] is False)
        receipts=list((case/'state'/'source-only').glob('*.json.*'))
        assert_ok(label+' recovery receipt count',len(receipts)==(1 if label=='resume-dry-run' else 2))
    else:
        assert_ok(label+' refused without mutation',proc.returncode in (4,7) and not any('--method' in r for r in requests))

case,repo,config=setup('isolated-receipt-import',{'omit_created':True})
first,requests=invoke(case)
pending=next((case/'state'/'source-only').glob('*.json.*'))
(case/'json.py').write_text('raise RuntimeError("untrusted local import")\n')
reader=subprocess.run(['bash','-c','source "$1"; _source_release_read_private_receipt "$2" "$3" app v1.2.3',
                      'receipt-import-test',str(functions),str(pending),str(pending.parent)],
                      cwd=case,env=dict(os.environ,PYTHONOPTIMIZE='1'),capture_output=True,text=True,timeout=60)
assert_ok('private reader isolates local imports and optimization',reader.returncode==0 and json.loads(reader.stdout)['record']['status']=='pending')

for label,control in [('failed-scan',{'scan_failure':True}),('malformed-scan',{'scan_malformed':True}),
                      ('config-moves',{'config_moves':True}),('registry-appears',{'registry_appears':True}),
                      ('peer-post',{'wrong_create_body':True,'lost_post':True}),
                      ('hidden-asset',{'hidden_asset':True}),('embedded-asset',{'embedded_asset':True}),
                      ('wrong-id',{'wrong_observed_id':True}),('remote-tag',{'remote_tag_wrong':True}),
                      ('tag-moves',{'move_tag_after_publish':True}),
                      ('peer-body',{'body_changes_after_publish':True})]:
    case,repo,config=setup(label,control); proc,requests=invoke(case)
    assert_ok(label+' fail closed',proc.returncode in (4,7))
    if label in ('peer-post','hidden-asset','embedded-asset','wrong-id'):
        assert_ok(label+' never published',not any('--data' in r and json.loads(r[r.index('--data')+1]).get('draft') is False for r in requests))
    if label in ('peer-post','wrong-id'):
        assert_ok(label+' unproven custody not rolled back',not any('--data' in r and json.loads(r[r.index('--data')+1]).get('draft') is True for r in requests))
    if label in ('tag-moves','peer-body'):
        assert_ok(label+' owned release restored draft',json.loads((case/'remote.json').read_text())['draft'] is True)

for label in ('dirty','staged','wrong-root','wrong-origin','wrong-local-tag','replace-object','mode-absent','binary-contract','inherited-config','legacy-binary','existing-peer','binary-command'):
    case,repo,config=setup(label)
    if label=='dirty': (repo/'extra.txt').write_text('untracked')
    if label=='staged':
        (repo/'install.sh').write_text('staged change')
        subprocess.run(['git','-C',str(repo),'add','install.sh'],check=True)
    if label=='wrong-root':
        (repo/'subdir').mkdir(); config['local_path']=str(repo/'subdir')
    if label=='wrong-origin': subprocess.run(['git','-C',str(repo),'remote','set-url','origin','https://github.com/owner/peer.git'],check=True)
    if label=='wrong-local-tag':
        (repo/'install.sh').write_text('next committed source')
        subprocess.run(['git','-C',str(repo),'add','install.sh'],check=True)
        subprocess.run(['git','-C',str(repo),'commit','-qm','later change'],check=True)
    if label=='replace-object':
        old=(case/'sha').read_text().strip()
        (repo/'install.sh').write_text('replacement tree')
        subprocess.run(['git','-C',str(repo),'add','install.sh'],check=True)
        tree=subprocess.check_output(['git','-C',str(repo),'write-tree'],text=True).strip()
        replacement=subprocess.check_output(['git','-C',str(repo),'commit-tree',tree,'-m','replacement'],text=True).strip()
        subprocess.run(['git','-C',str(repo),'replace',old,replacement],check=True)
        assert_ok('replacement really disguises ordinary Git status',subprocess.check_output(['git','-C',str(repo),'status','--porcelain'],text=True)=='')
    if label=='mode-absent': config.pop('publication_mode')
    if label=='binary-contract': config['release_contract']={'exact_primary_assets':{'linux/amd64':'app.tar.gz'}}
    if label=='inherited-config': config['extends']='binary.yaml'
    if label=='legacy-binary': (case/'repos.yaml').write_text(json.dumps({'tools':{'app':{'build_cmd':'cargo build --release','release_contract':{'exact_primary_assets':{'linux/amd64':'app.tar.gz'}}}}}))
    if label=='existing-peer': (case/'remote.json').write_text(json.dumps({'id':8,'tag_name':'v1.2.3','body':'peer draft','draft':True}))
    (case/'repos.d'/'app.yaml').write_text(json.dumps(config))
    proc,requests=invoke(case,flags=[] if label=='binary-command' else None,binary=label=='binary-command')
    assert_ok(label+' refused before mutation',proc.returncode==4 and not any('--post' in r or '--method' in r for r in requests))

for index,flag in enumerate(['--artifacts','--resume','--verify-upgrade','--generate-notes','--dispatch','--dispatch-event','--dispatch-repos']):
    case,repo,config=setup('unsupported-'+str(index)); proc,requests=invoke(case,['--notes-file',str(case/'notes.md'),'--no-dispatch',flag])
    assert_ok(flag+' rejected without mutation',proc.returncode==4 and requests==[])
case,repo,config=setup('dispatch-choice-missing'); proc,requests=invoke(case,['--notes-file',str(case/'notes.md')])
assert_ok('explicit dispatch choice required',proc.returncode==4 and requests==[])

# Retained drafts are complete publications of private state. Omitting --draft
# on resume does not authorize making them public; promotion is explicit.
case,repo,config=setup('completed-draft-promotion')
flags=['--notes-file',str(case/'notes.md'),'--no-dispatch','--prerelease']
first,requests=invoke(case,flags+['--draft'])
assert_ok('completed draft creation succeeds',first.returncode==0)
original=next((case/'state'/'source-only').glob('*.json.*'))
original_bytes=original.read_bytes(); original_inode=original.stat().st_ino
saved=json.loads(original_bytes)
assert_ok('completed draft retains exact identity and private intent',saved['release_id']==9
          and saved['requested_draft'] is True and saved['publication_requested'] is False)
proc,requests=invoke(case,flags+['--resume-receipt',str(original)])
assert_ok('plain completed-draft resume stays private',proc.returncode==0
          and json.loads((case/'remote.json').read_text())['draft'] is True
          and not any('--method' in r for r in requests))
before_records=set((case/'state'/'source-only').glob('*.json.*'))
proc,requests=invoke(case,flags+['--resume-receipt',str(original),'--publish-draft'],dry=True)
assert_ok('draft promotion dry-run performs no mutation or receipt write',proc.returncode==0
          and set((case/'state'/'source-only').glob('*.json.*'))==before_records
          and not any('--method' in r for r in requests))
proc,requests=invoke(case,flags+['--resume-receipt',str(original),'--publish-draft'])
promoted=set((case/'state'/'source-only').glob('*.json.*'))-before_records
assert_ok('explicit promotion publishes the same prerelease once',proc.returncode==0
          and json.loads((case/'remote.json').read_text())['draft'] is False
          and json.loads((case/'remote.json').read_text())['prerelease'] is True
          and sum('--post' in r for r in requests)==1 and sum('--method' in r for r in requests)==1)
assert_ok('promotion preserves original draft receipt bytes and inode',original.read_bytes()==original_bytes
          and original.stat().st_ino==original_inode)
assert_ok('promotion creates a distinct success receipt',len(promoted)==1)
promoted=promoted.pop(); promoted_record=json.loads(promoted.read_text())
assert_ok('promotion receipt records explicit public authorization',promoted_record['status']=='success'
          and promoted_record['requested_draft'] is True and promoted_record['publication_requested'] is True
          and promoted_record['resumed_from']==str(original)
          and promoted_record['resumed_receipt_sha256']==hashlib.sha256(original_bytes).hexdigest())
prior_requests=len(requests); promoted_bytes=promoted.read_bytes()
proc,requests=invoke(case,flags+['--resume-receipt',str(promoted)])
assert_ok('completed public receipt resumes read-only',proc.returncode==0
          and not any('--post' in r or '--method' in r for r in requests[prior_requests:])
          and promoted.read_bytes()==promoted_bytes)

# Kill the real command process after the HTTP fixture has accepted draft=false.
# No graceful exit or fabricated successful command result can satisfy recovery.
case,repo,config=setup('publication-controller-killed',{'kill_after_publish':True})
first,requests=invoke(case)
assert_ok('controller is genuinely killed after accepted publication',first.returncode==-signal.SIGKILL
          and json.loads((case/'remote.json').read_text())['draft'] is False)
pending=next((case/'state'/'source-only').glob('*.json.*'))
pending_bytes=pending.read_bytes(); pending_inode=pending.stat().st_ino
pending_record=json.loads(pending_bytes)
assert_ok('publication crash retains an ID-bound authorized checkpoint',pending_record['status']=='pending'
          and pending_record['release_id']==9 and pending_record['git_sha']==(case/'sha').read_text().strip()
          and pending_record['tag']=='v1.2.3' and pending_record['asset_count']==0
          and pending_record['publication_requested'] is True)
assert_ok('recovery receipt path is exposed before publication',str(pending) in first.stderr)
(case/'control.json').write_text('{}')
prior_requests=len(requests)
proc,requests=invoke(case,['--notes-file',str(case/'notes.md'),'--no-dispatch','--resume-receipt',str(pending)])
assert_ok('public crash recovery succeeds without another mutation',proc.returncode==0
          and not any('--post' in r or '--method' in r for r in requests[prior_requests:]))
assert_ok('public crash recovery preserves pending custody',pending.read_bytes()==pending_bytes
          and pending.stat().st_ino==pending_inode)
recovered=[p for p in (case/'state'/'source-only').glob('*.json.*') if p!=pending]
assert_ok('public crash recovery produces linked terminal evidence',len(recovered)==1
          and json.loads(recovered[0].read_text())['status']=='success'
          and json.loads(recovered[0].read_text())['release_id']==9
          and json.loads(recovered[0].read_text())['resumed_receipt_sha256']==hashlib.sha256(pending_bytes).hexdigest())
prior_requests=len(requests); before_records=set((case/'state'/'source-only').glob('*.json.*'))
proc,requests=invoke(case,['--notes-file',str(case/'notes.md'),'--no-dispatch','--resume-receipt',str(pending)],dry=True)
assert_ok('public recovery dry-run performs no mutation or receipt write',proc.returncode==0
          and set((case/'state'/'source-only').glob('*.json.*'))==before_records
          and not any('--post' in r or '--method' in r for r in requests[prior_requests:]))
prior_requests=len(requests)
proc,requests=invoke(case,['--notes-file',str(case/'notes.md'),'--no-dispatch','--resume-receipt',str(pending),'--draft'])
assert_ok('public recovery refuses a contradictory draft request',proc.returncode in (4,7)
          and not any('--post' in r or '--method' in r for r in requests[prior_requests:]))

case,repo,config=setup('public-recovery-checkpoint-killed')
flags=['--notes-file',str(case/'notes.md'),'--no-dispatch']
first,requests=invoke(case,flags)
assert_ok('retry checkpoint starts from verified public custody',first.returncode==0)
original=next((case/'state'/'source-only').glob('*.json.*'));original_bytes=original.read_bytes()
(case/'control.json').write_text(json.dumps({'kill_after_retry_checkpoint':True}))
first,requests=invoke(case,flags+['--resume-receipt',str(original)])
pending=next(p for p in (case/'state'/'source-only').glob('*.json.*') if p!=original)
assert_ok('retry controller is killed after its first advertised checkpoint',first.returncode==-signal.SIGKILL
          and str(pending) in first.stderr and json.loads(pending.read_text())['status']=='pending')
assert_ok('first retry checkpoint already retains the held release ID',json.loads(pending.read_text())['release_id']==9
          and json.loads(pending.read_text())['git_sha']==(case/'sha').read_text().strip()
          and original.read_bytes()==original_bytes)
(case/'control.json').write_text('{}');prior_requests=len(requests)
proc,requests=invoke(case,flags+['--resume-receipt',str(pending)])
assert_ok('first retry checkpoint independently recovers without mutation',proc.returncode==0
          and not any('--post' in r or '--method' in r for r in requests[prior_requests:]))

case,repo,config=setup('rejected-draft-promotion')
flags=['--notes-file',str(case/'notes.md'),'--no-dispatch']
first,requests=invoke(case,flags+['--draft'])
assert_ok('rejected promotion starts with an owned completed draft',first.returncode==0)
original=next((case/'state'/'source-only').glob('*.json.*')); original_bytes=original.read_bytes()
(case/'control.json').write_text(json.dumps({'reject_publish':True}))
proc,requests=invoke(case,flags+['--resume-receipt',str(original),'--publish-draft'])
pending=next(p for p in (case/'state'/'source-only').glob('*.json.*') if p!=original)
assert_ok('failed promotion retains its explicit authorization',proc.returncode==7
          and json.loads((case/'remote.json').read_text())['draft'] is True
          and json.loads(pending.read_text())['status']=='pending'
          and json.loads(pending.read_text())['publication_requested'] is True)
(case/'control.json').write_text('{}')
proc,requests=invoke(case,flags+['--resume-receipt',str(pending)])
assert_ok('plain retry completes the already authorized promotion',proc.returncode==0
          and json.loads((case/'remote.json').read_text())['draft'] is False
          and sum('--post' in r for r in requests)==1 and original.read_bytes()==original_bytes)

case,repo,config=setup('legacy-public-without-id',{'omit_created':True})
first,requests=invoke(case)
pending=next((case/'state'/'source-only').glob('*.json.*')); pending_bytes=pending.read_bytes()
assert_ok('unobserved legacy checkpoint has no release ID',first.returncode==7
          and 'release_id' not in json.loads(pending_bytes))
remote=json.loads((case/'remote.json').read_text());remote['draft']=False
(case/'remote.json').write_text(json.dumps(remote));(case/'control.json').write_text('{}')
prior_requests=len(requests)
proc,requests=invoke(case,['--notes-file',str(case/'notes.md'),'--no-dispatch','--resume-receipt',str(pending)])
assert_ok('unbound pending receipt cannot adopt a public same-tag release',proc.returncode==7
          and pending.read_bytes()==pending_bytes
          and not any('--post' in r or '--method' in r for r in requests[prior_requests:]))

for label in ('changed-id','changed-body','changed-nonce','changed-notes','hidden-assets',
              'changed-saved-id','changed-saved-source','late-tag-drift'):
    case,repo,config=setup('public-resume-'+label)
    first,requests=invoke(case)
    assert_ok(label+' starts with verified public custody',first.returncode==0)
    receipt=next((case/'state'/'source-only').glob('*.json.*'))
    remote=json.loads((case/'remote.json').read_text());saved=json.loads(receipt.read_text());control={}
    if label=='changed-id':remote['id']=10
    if label=='changed-body':remote['body']='unrelated publisher metadata'
    if label=='changed-nonce':
        nonce=remote['body'].split('dsr-source-only-create:',1)[1].split(' -->',1)[0]
        remote['body']=remote['body'].replace(nonce,('0' if nonce[0]!='0' else '1')+nonce[1:])
    if label=='changed-notes':(case/'notes.md').write_text('different reviewed notes')
    if label=='hidden-assets':control['hidden_asset']=True
    if label=='changed-saved-id':saved['release_id']=10
    if label=='changed-saved-source':saved['git_sha']='f'*40
    if label=='late-tag-drift':control['move_tag_after_observations']=3
    (case/'remote.json').write_text(json.dumps(remote));receipt.write_text(json.dumps(saved))
    (case/'control.json').write_text(json.dumps(control));before=receipt.read_bytes();prior_requests=len(requests)
    proc,requests=invoke(case,['--notes-file',str(case/'notes.md'),'--no-dispatch','--resume-receipt',str(receipt)])
    assert_ok(label+' refuses without recreating or unpublishing',proc.returncode in (4,7)
              and not any('--post' in r or '--method' in r for r in requests[prior_requests:])
              and json.loads((case/'remote.json').read_text())['draft'] is False
              and receipt.read_bytes()==before)

for label,extra in [('without-receipt',['--publish-draft']),
                    ('with-draft',['--publish-draft','--draft','--resume-receipt','/missing/receipt'])]:
    case,repo,config=setup('invalid-promotion-'+label)
    proc,requests=invoke(case,['--notes-file',str(case/'notes.md'),'--no-dispatch']+extra)
    assert_ok('promotion '+label+' is rejected before GitHub reads',proc.returncode==4 and requests==[])

# Execute the unchanged embedded writer with a controlled os.replace boundary.
# Both the bytes and inode attacks occur after its pre-replace observations.
# A private file with different content must never become accepted custody.
writer_function=re.search(r'^_source_release_save_receipt\(\) \{\n.*?^\}',source,re.M|re.S).group(0)
writer_code=writer_function.split("python3 -I -c '\n",1)[1].split("\n' \"$file\"",1)[0]
writer_runner=r'''
import os,sys
code,path,fault=sys.argv[1:]
replace=os.replace
def drift(source,destination,**options):
    directory=options['src_dir_fd']
    if fault=='inode':
        replace(source,source+'.retained',src_dir_fd=directory,dst_dir_fd=directory)
        flags=os.O_WRONLY|os.O_CREAT|os.O_EXCL
    else:
        flags=os.O_WRONLY|os.O_TRUNC
    descriptor=os.open(source,flags|os.O_NOFOLLOW,0o600,dir_fd=directory)
    with os.fdopen(descriptor,'wb') as stream:
        stream.write(b'{"status":"foreign"}\n');stream.flush();os.fsync(stream.fileno())
    return replace(source,destination,**options)
if fault!='none':os.replace=drift
sys.argv=['source-only-writer',path,os.path.dirname(path),'null']
exec(compile(code,'dsr:_source_release_save_receipt','exec'))
'''
for fault in ('none','bytes','inode'):
    directory=work/('atomic-writer-'+fault);directory.mkdir()
    receipt=directory/'app-v1.2.3.json.ABCDEF12';receipt.touch(mode=0o600)
    data=b'{"publication_mode":"source-only","status":"pending"}\n'
    proc=subprocess.run([sys.executable,'-I','-c',writer_runner,writer_code,str(receipt),fault],
                        input=data,capture_output=True,timeout=30)
    if fault=='none':
        assert_ok('atomic writer returns proof for its exact durable bytes',proc.returncode==0
                  and receipt.read_bytes()==data
                  and json.loads(proc.stdout)['sha256']==hashlib.sha256(data).hexdigest())
    else:
        assert_ok('atomic writer refuses '+fault+' replacement drift',proc.returncode!=0
                  and not proc.stdout and json.loads(receipt.read_text())['status']=='foreign')

help_run=subprocess.run(['bash',str(root/'dsr'),'release','source-only','--help'],capture_output=True,text=True,timeout=60)
assert_ok('real CLI dispatch reaches source-only help',help_run.returncode==0 and 'exactly zero assets' in help_run.stdout)
reject_run=subprocess.run(['bash',str(root/'dsr'),'--json','--dry-run','release','source-only','app','1.2.3','--dispatch'],capture_output=True,text=True,timeout=60)
assert_ok('real CLI refuses dispatch without reviewed source notes',reject_run.returncode==4)
# Exercise real main/global option parsing and every production module. Only
# the copied GitHub HTTP boundary is replaced; source-only logic is unchanged.
cli=prepare_real_cli()
case,repo,config=setup('real-cli-dry-run')
env=dict(os.environ,CASE=str(case),DSR_CONFIG_DIR=str(case),DSR_STATE_DIR=str(case/'state'),NO_COLOR='1')
real_cli=subprocess.run(['bash',str(cli/'dsr'),'--json','--dry-run','release','source-only','app','1.2.3','--notes-file',str(case/'notes.md'),'--no-dispatch'],env=env,capture_output=True,text=True,timeout=60)
(case/'cli.stdout').write_text(real_cli.stdout); (case/'cli.stderr').write_text(real_cli.stderr)
assert_ok('real CLI global dry-run admission',real_cli.returncode==0)
envelope=json.loads(real_cli.stdout)
assert_ok('real CLI JSON source-only result',envelope['status']=='success' and envelope['command']=='release source-only')
requests=[json.loads(l) for l in (case/'requests.jsonl').read_text().splitlines()]
assert_ok('real CLI dry-run no API mutation/source receipt',not any('--post' in r or '--method' in r for r in requests) and not (case/'state'/'source-only').exists())
real_args=['bash',str(cli/'dsr'),'--json','release','source-only','app','1.2.3',
           '--notes-file',str(case/'notes.md'),'--no-dispatch']
real_cli=subprocess.run(real_args+['--draft'],env=env,capture_output=True,text=True,timeout=60)
assert_ok('real CLI retains a recoverable draft',real_cli.returncode==0)
envelope=json.loads(real_cli.stdout);receipt=Path(envelope['details']['receipt']);before=receipt.read_bytes()
assert_ok('real CLI JSON exposes its exact private receipt',receipt.is_file()
          and envelope['details']['draft'] is True and receipt.stat().st_mode&0o777==0o600)
real_cli=subprocess.run(real_args+['--resume-receipt',str(receipt),'--publish-draft'],
                        env=env,capture_output=True,text=True,timeout=60)
assert_ok('real CLI routes explicit source-only promotion',real_cli.returncode==0)
envelope=json.loads(real_cli.stdout)
assert_ok('real CLI promotion returns its new terminal receipt',envelope['details']['draft'] is False
          and envelope['details']['release_id']==9 and Path(envelope['details']['receipt']).is_file()
          and envelope['details']['receipt']!=str(receipt) and receipt.read_bytes()==before)
print(json.dumps({'passed':True,'checks':checks,'fixtures':str(work)}),flush=True)
PY
