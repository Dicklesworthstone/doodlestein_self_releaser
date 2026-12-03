#!/usr/bin/env bash
# GH #18: release_contract.build_manifest_assets through the real native manifest,
# strict preflight, Minisign-signed aggregates, the production uploader and remote
# verification. The public manifest names are listed in SHA256SUMS, so inventory
# admission must accept exact manifest copies without letting them authorize
# other bytes. The fixture follows test_legacy_checksum_aggregate.sh; only
# GitHub's tag/asset transport uses file-backed fixtures; no publication.
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
for tool in python3 bash git jq yq cc tar minisign; do
    command -v "$tool" >/dev/null || { printf 'Missing required dependency: %s\n' "$tool" >&2; exit 3; }
done
python3 - "$ROOT" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tempfile

root = Path(sys.argv[1])
os.umask(0o077)
work = Path(tempfile.mkdtemp(prefix='dsr-build-manifest-assets-'))
print('Retained test workspace: ' + str(work), flush=True)
checks = 0

def check(label, value):
    global checks
    if not value:
        raise AssertionError(label)
    checks += 1
    print('PASS ' + label, flush=True)

def run(argv, **kwargs):
    return subprocess.run(list(map(str, argv)), capture_output=True, check=True, timeout=90, **kwargs)

def sha(p):
    return hashlib.sha256(p.read_bytes()).hexdigest()

def dump(p, value):
    p.write_text(json.dumps(value))

# Match the existing strict-finalization test's production-function boundary.
# No implementation is copied into this test, and the CLI is never executed.
source = (root / 'dsr').read_text()
functions = work / 'release-functions.sh'
names = re.findall(r'^(_release_[A-Za-z0-9_]+)\(\) \{', source, re.M)
functions.write_text('\n'.join(re.search(r'^' + re.escape(n) + r'\(\) \{\n.*?^\}', source, re.M | re.S).group(0) for n in names))
repo = work / 'repo'
repo.mkdir()
(repo / 'README.md').write_text('Exact tagged aggregate fixture.\n')
(repo / 'probe.c').write_text('int main(void) { return 0; }\n')
run(['minisign','-G','-W','-p',repo / 'minisign.pub','-s',work / 'signing.key'])
for args in (['init','-q'], ['config','user.name','DSR fixture'], ['config','user.email','dsr@example.invalid'],
             ['add','.'], ['commit','-qm','exact source'], ['tag','-a','v1.2.3','-m','fixture'],
             ['remote','add','origin','https://github.com/owner/app.git']):
    run(['git','-C',repo,*args])
revision = run(['git','-C',repo,'rev-parse','HEAD']).stdout.decode().strip()
arch = {'x86_64':'amd64','amd64':'amd64','aarch64':'arm64','arm64':'arm64'}.get(platform.machine().lower())
os_name = {'Linux':'linux','Darwin':'darwin'}.get(platform.system())
check('supported native compiler host', arch is not None and os_name is not None)
target = os_name + '/' + arch
built = work / 'compiler/app'
built.parent.mkdir()
run(['cc',repo / 'probe.c','-o',built])
run([built])
for directory in ('config/repos.d','cache','state','collected','publication','remote'):
    (work / directory).mkdir(parents=True)
contract = dict(checksum_sidecar='sha256', minisign_public_key_file='minisign.pub',
                exact_primary_assets={target:'app.tar.gz'},
                # A historical public name plus the generated basename.
                build_manifest_assets=['ee-v1.2.3-manifest.json','app-v1.2.3-manifest.json'],
                exact_additional_assets=['SHA256SUMS','SHA256SUMS.minisig','SHA256SUMS.txt','SHA256SUMS.txt.minisig',
                                         'checksums.txt','checksums.txt.minisig','NOTICE'])
dump(work / 'config/repos.d/app.yaml', dict(tool_name='app', repo='owner/app', local_path=str(repo), binary_name='app',
     language='c', targets=[target], workspace_additional_artifacts={target:['NOTICE']}, release_contract=contract))
env = dict(os.environ, ROOT=str(root), CASE=str(work), FUNCTIONS=str(functions), SOURCE_SHA=revision,
           TARGET=target, DSR_CONFIG_DIR=str(work / 'config'), DSR_CACHE_DIR=str(work / 'cache'),
           DSR_STATE_DIR=str(work / 'state'), SIGNING_PRIVATE_KEY=str(work / 'signing.key'),
           DSR_MINISIGN_KEY=str(work / 'signing.key'), NO_COLOR='1')
script = r'''
set -uo pipefail
source "$ROOT/src/github.sh" || exit $?
source "$ROOT/src/config.sh" || exit $?
source "$ROOT/src/git_ops.sh" || exit $?
source "$ROOT/src/act_runner.sh" || exit $?
source "$ROOT/src/signing.sh" || exit $?
source "$FUNCTIONS" || exit $?
log_error() { printf 'ERROR %s\n' "$*" >&2; }
log_info() { printf 'INFO %s\n' "$*" >&2; }
log_ok() { log_info "$@"; }
log_warn() { log_info "$@"; }
# Explicit transport fixtures: all local source, byte and signature gates run.
gh_resolve_tag_sha() { [[ "$1" == owner/app && "$2" == v1.2.3 ]] && printf '%s\n' "$SOURCE_SHA"; }
gh_api() {
    [[ "$2" == --no-cache ]] || return 91
    case "$1" in
        repos/owner/app/releases/9) cat "$CASE/remote.json" ;;
        repos/owner/app/releases/9/assets\?per_page=100\&page=1) jq -c .assets "$CASE/remote.json" ;;
        *) return 91 ;;
    esac
}
gh_download_release_asset() { [[ "$1" == owner/app && ! -e "$3" ]] && cp "$CASE/remote/$2" "$3"; }
_gh_resolve_token() { printf 'fixture-token\n'; }
curl() { printf 'Unexpected upload POST\n' >&2; return 91; }
act_load_repo_config app >&2 || exit $?
contract=$(config_get_release_contract_json app) || exit $?
case "$1" in
  manifest)
    receipt=$(_act_collect_stream_exclusive "$CASE/collected/app" 700 _act_stream_local_file "$CASE/compiler/app") || exit $?
    result=$(jq -nc --arg target "$TARGET" --argjson receipt "$receipt" '
      {status:"success",exit_code:0,platform:$target,method:"native",host:"fixture",build_purpose:"release",publishable:true,
       artifact_path:$receipt.path,artifact_paths:[$receipt.path],collected_sha256:$receipt.sha256,
       collected_size_bytes:$receipt.size_bytes,collected_identity:$receipt.identity}') || exit $?
    result=$(_act_stage_contract_primary app v1.2.3 12345678-1234-4123-8123-123456789abc "$TARGET" "$result" "$contract") || exit $?
    additional=$(_act_collect_stream_exclusive "$CASE/collected/NOTICE" 600 _act_stream_local_file "$CASE/repo/README.md") || exit $?
    result=$(jq -c --argjson additional "$additional" '. + {additional_artifacts:[$additional]}' <<< "$result") || exit $?
    receipts=$(_act_result_artifact_receipts "$result") || exit $?
    result=$(jq -c --argjson receipts "$receipts" '. + {resume_artifacts:$receipts}' <<< "$result") || exit $?
    printf '%s\n' "$result" > "$CASE/target-result.json"
    orchestration=$(jq -nc --arg sha "$SOURCE_SHA" --arg target "$TARGET" --argjson result "$result" '
      {tool:"app",version:"v1.2.3",run_id:"12345678-1234-4123-8123-123456789abc",git_sha:$sha,git_ref:"v1.2.3",
       source_dependencies:[],status:"success",summary:{total:1,success:1,failed:0},targets:[$result],
       build_purpose:"release",publishable:true,requested_targets:[$target]}') || exit $?
    act_generate_manifest "$orchestration" "$CASE/publication/app-v1.2.3-manifest.json" || exit $?
    cp "$(jq -r .artifact_path <<< "$result")" "$CASE/publication/app.tar.gz" || exit $?
    cp "$CASE/collected/NOTICE" "$CASE/publication/NOTICE" || exit $?
    ;;
  resume)
    result=$(cat "$CASE/target-result.json") || exit $?
    _act_target_result_available "$result" release true || exit $?
    ;;
  remote)
    _release_contract_verify_remote_assets owner/app 9 "$(jq -c .assets "$CASE/plan.json")" true v1.2.3
    ;;
  upload)
    while IFS=$'\t' read -r name path; do
      gh_upload_asset_named 'https://uploads.github.com/repos/owner/app/releases/9/assets' \
        "$path" "$name" </dev/null || exit $?
    done < <(jq -r '.assets[] | [.name,.path] | @tsv' "$CASE/plan.json")
    ;;
  diagnostic)
    _act_contract_for_build_purpose app "$contract" "$(jq -nc --arg target "$TARGET" '[$target]')" diagnostic-native
    ;;
  *)
    _release_contract_preflight app v1.2.3 owner/app "$CASE/repo" "$CASE/publication" \
      "$CASE/publication/app-v1.2.3-manifest.json" "$contract" "$1"
    ;;
esac
'''

def invoke(mode, expected=0):
    result = subprocess.run(['bash','-c',script,'fixture',mode], env=env, capture_output=True, timeout=90)
    (work / ('last-' + mode + '.log')).write_bytes(result.stdout + result.stderr)
    if result.returncode != expected:
        print(result.stdout.decode(errors='replace') + result.stderr.decode(errors='replace'),file=sys.stderr)
    check(mode + ' returns ' + str(expected), result.returncode == expected)
    return result

invoke('manifest')
manifest_path = work / 'publication/app-v1.2.3-manifest.json'
alias = work / 'publication/ee-v1.2.3-manifest.json'
check('no public alias exists before create', not alias.exists())
plan = json.loads(invoke('create').stdout)
dump(work / 'plan.json', plan)
manifests = [a for a in plan['assets'] if a.get('kind') == 'build-manifest']
check('plan carries both contracted build-manifest names',
      sorted(a['name'] for a in manifests) == ['app-v1.2.3-manifest.json', 'ee-v1.2.3-manifest.json'])
check('build-manifest rows are bound to the frozen manifest digest and size',
      all(a['sha256'] == sha(manifest_path) and a['size_bytes'] == manifest_path.stat().st_size for a in manifests))
check('build-manifest rows sit outside the manifest artifact rows',
      not any(r['name'].endswith('-manifest.json') for r in json.loads(manifest_path.read_text())['artifacts']))
check('create wrote the alias as a byte-identical regular file',
      alias.is_file() and not alias.is_symlink() and alias.read_bytes() == manifest_path.read_bytes())
sums = (work / 'publication/SHA256SUMS').read_text()
check('SHA256SUMS lists both manifest names with the manifest digest',
      all((sha(manifest_path) + '  ' + n) in sums for n in ('app-v1.2.3-manifest.json', 'ee-v1.2.3-manifest.json')))
originals = {p.name: (p.read_bytes(), p.stat().st_ino) for p in (work / 'publication').iterdir()}
invoke('verify')
again = json.loads(invoke('create').stdout)
check('retry plans the same closed set and rewrites nothing',
      sorted(a['name'] for a in again['assets']) == sorted(a['name'] for a in plan['assets']) and
      all((p.read_bytes(), p.stat().st_ino) == originals[p.name] for p in (work / 'publication').iterdir()))
remote = dict(id=9, tag_name='v1.2.3', draft=True, prerelease=False, name='v1.2.3', body='fixture', assets=[])
for identifier, a in enumerate(plan['assets'], 100):
    shutil.copyfile(a['path'], work / 'remote' / str(identifier))
    remote['assets'].append(dict(id=identifier, name=a['name'], state='uploaded', size=a['size_bytes'],
                                 digest='sha256:' + a['sha256']))
dump(work / 'remote.json', remote)
invoke('remote')
uploads = [json.loads(line) for line in invoke('upload').stdout.splitlines()]
check('production uploader reconciles both manifest names inside the exact planned set',
      {a['name'] for a in uploads} == {a['name'] for a in plan['assets']} and
      {'app-v1.2.3-manifest.json', 'ee-v1.2.3-manifest.json'} <= {a['name'] for a in uploads})
# GitHub computes an asset digest from the stored bytes; a published alias whose
# digest differs from the frozen manifest must fail remote verification.
alias_remote = next(a for a in remote['assets'] if a['name'] == 'ee-v1.2.3-manifest.json')
original_digest = alias_remote['digest']
alias_remote['digest'] = 'sha256:' + '0' * 64
dump(work / 'remote.json', remote)
invoke('remote', 1)
alias_remote['digest'] = original_digest
dump(work / 'remote.json', remote)
invoke('remote')
# Substituted and linked local copies are refused before any upload.
good = alias.read_bytes()
alias.write_bytes(b'{"tool":"app","forged":true}\n')
r = invoke('create', 4)
check('substituted alias is refused, named and left untouched',
      b'identical to the build manifest: ee-v1.2.3-manifest.json' in r.stderr and
      alias.read_bytes() == b'{"tool":"app","forged":true}\n')
invoke('upload', 4)
alias.rename(work / 'held-substituted-alias')
alias.symlink_to(manifest_path)
r = invoke('create', 4)
check('linked alias is refused', alias.is_symlink() and b'identical to the build manifest' in r.stderr)
alias.rename(work / 'held-linked-alias')
alias.write_bytes(good)
invoke('verify')
invoke('upload')
print(f'Build manifest names: {checks} assertions passed; real native manifest, preflight, signatures and uploader, fixture GitHub transport.', flush=True)
PY
