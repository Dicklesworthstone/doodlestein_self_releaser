#!/usr/bin/env bash
# test_act_runner_native.sh - Unit tests for act_runner.sh native build SSH logic
#
# Usage: ./test_act_runner_native.sh [--cargo-profiles-only | --cargo-target-dirs-only | --cargo-target-dir-plans-only | --cargo-target-dir-builds-only | --go-outputs-only | --go-command-context-only | --go-paths-only | --go-chdir-only | --typed-companions-only | --typed-companion-preflight-only | --attempt-isolation-only | --large-inventory-only | --workspace-archives-only | --failure-evidence-only | --env-precedence-only | --archive-delivery-only | --zig-dispatch-only | --glibc-routing-only | --windows-launcher-transfer-only | --artifact-transfer-only | --artifact-cancellation-only | --artifact-disconnect-only]
#
# Tests native build SSH command construction with mocks.
# Covers: command construction, path handling, env vars, SCP, error handling.
# --unix-native-env-only runs the generated Unix environment at the compiler
# boundary; test_native_environment_literals.sh separately compiles real Rust.
# --artifact-verification-only isolates cancellation during receipt hashing.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SRC_DIR="$PROJECT_ROOT/src"

# Exercise actual native/source admission and the public build command with a
# real child transport that kills itself. No readiness or selection function
# is replaced, and all selected work must stop before staging or compilation.
test_native_readiness_interruption() {
    python3 -I - "$PROJECT_ROOT" <<'PY'
import json, os, pathlib, signal, subprocess, sys, tempfile

root = pathlib.Path(sys.argv[1])
work = pathlib.Path(tempfile.mkdtemp(prefix="dsr-native-readiness-interruption-"))
print("Retained native readiness interruption evidence: " + str(work), flush=True)
environment = {k: v for k, v in os.environ.items() if not k.startswith("BASH_FUNC_")}
bindir = work / "bin"
bindir.mkdir()
ssh = bindir / "ssh"
ssh.write_text(r'''#!/usr/bin/env python3
import json, os, signal, sys
with open(os.environ["DSR_READINESS_TRACE"], "a") as stream:
    stream.write(json.dumps(sys.argv[1:]) + "\n")
print("ok", flush=True)
failure = os.environ["DSR_READINESS_FAILURE"]
if failure.startswith("SIG"):
    number = getattr(signal, failure)
    signal.signal(number, signal.SIG_DFL)
    os.kill(os.getpid(), number)
sys.exit(int(failure))
''')
ssh.chmod(0o755)
driver = r'''
set -uo pipefail
source "$1/src/host_health.sh" || exit 90
source "${DSR_TEST_ACT_RUNNER:-$1/src/act_runner.sh}" || exit 91
source "$1/src/host_selector.sh" || exit 92
case "$2" in
  native) act_run_native_build tool linux/amd64 v1.0.0 readiness '' '' '' fixture ;;
  native-selection) act_run_native_build tool linux/amd64 v1.0.0 readiness ;;
  source) act_sync_sources tool -- linux/amd64 linux/arm64 ;;
  source-selection) act_sync_sources tool -- linux/amd64 linux/arm64 ;;
  resolve) act_get_native_host linux/amd64 tool ;;
  writable) _act_native_writable_paths_ready fixture go '[{"role":"source","path":"/fixture/source"}]' ;;
  repos) act_ensure_repos_ready tool v1.0.0 linux/amd64 linux/arm64 ;;
  orchestration) act_orchestrate_build tool v1.0.0 --no-source-sync-gate --parallel-jobs 1 -- linux/amd64 linux/arm64 ;;
esac
'''
checks = failures = 0
records = []

def check(label, condition):
    global checks, failures
    checks += 1
    failures += not condition
    print(("PASS: " if condition else "FAIL: ") + label, flush=True)

def run(label, operation, failure):
    case = work / label
    config, source = case / "config", case / "source"
    (config / "repos.d").mkdir(parents=True)
    source.mkdir()
    (source / "go.mod").write_text("module fixture/tool\n\ngo 1.24.0\n")
    (source / "main.go").write_text('package main\nfunc main() {}\n')
    git = ["git", "-C", str(source)]
    for args in (["init", "-q"], ["add", "go.mod", "main.go"],
                 ["-c", "user.name=DSR Test", "-c", "user.email=dsr-test@example.invalid",
                  "commit", "-qm", "readiness fixture"], ["tag", "v1.0.0"]):
        subprocess.run(git + args, env=environment, check=True, capture_output=True, timeout=10)
    host = dict(platform="linux/amd64", connection="ssh", ssh_host="fixture",
                capabilities=["go"], concurrency=1)
    hosts = dict(fixture=host, later=dict(host, platform="linux/arm64", ssh_host="later"))
    (config / "hosts.yaml").write_text(json.dumps(dict(
        schema_version="1.0.0", hosts=hosts,
        platform_mapping={"linux/amd64":"fixture", "linux/arm64":"later"})))
    (config / "config.yaml").write_text('{"schema_version":"1.0.0"}')
    (config / "repos.yaml").write_text(json.dumps(dict(schema_version="1.0.0",
        tools=dict(tool=dict(repo="fixture/tool", local_path=str(source), enabled=True)))))
    recipe = dict(tool_name="tool", repo="fixture/tool", local_path=str(source),
                  language="go", build_cmd="go build -o tool .", binary_name="tool",
                  targets=["linux/amd64", "linux/arm64"],
                  act_job_map={"linux/amd64":None, "linux/arm64":None})
    if operation not in ("resolve", "native-selection", "source-selection", "repos", "orchestration"):
        recipe["hosts"] = {"linux/amd64":"fixture", "linux/arm64":"later"}
    (config / "repos.d" / "tool.yaml").write_text(json.dumps(recipe))
    trace = case / "transport.jsonl"
    env = dict(environment, PATH=str(bindir) + os.pathsep + environment["PATH"],
               DSR_CONFIG_DIR=str(config), DSR_CONFIG_FILE=str(config / "config.yaml"),
               DSR_HOSTS_FILE=str(config / "hosts.yaml"), DSR_REPOS_FILE=str(config / "repos.yaml"),
               DSR_STATE_DIR=str(case / "state"), DSR_CACHE_DIR=str(case / "cache"),
               ACT_REPOS_DIR=str(config / "repos.d"), ACT_LOGS_DIR=str(case / "logs"),
               ACT_ARTIFACTS_DIR=str(case / "artifacts"), RCH_REQUIRE_REMOTE="0",
               DSR_READINESS_FAILURE=str(failure), DSR_READINESS_TRACE=str(trace), NO_COLOR="1")
    if operation == "public":
        command = ["bash", str(root / "dsr"), "--json", "build", "tool",
                   "--version", "v1.0.0", "--target", "linux/amd64",
                   "--output-dir", str(case / "output")]
    else:
        command = ["bash", "-c", driver, "_", str(root), operation]
    result = subprocess.run(command, env=env, text=True, capture_output=True, timeout=25)
    try: payload = json.loads(result.stdout)
    except ValueError: payload = None
    rows = [json.loads(line) for line in trace.read_text().splitlines()] if trace.exists() else []
    records.append(dict(case=label, exit_code=result.returncode, stdout=result.stdout,
                        stderr=result.stderr, requests=rows))
    (case / "stdout").write_text(result.stdout)
    (case / "stderr").write_text(result.stderr)
    return result.returncode, payload, rows, case

for operation in ("native", "source", "native-selection", "source-selection", "repos"):
    code, payload, rows, case = run(operation + "-TERM", operation, "SIGTERM")
    expected_stage = "host_selection" if operation in ("native-selection", "source-selection", "repos") else "host_readiness"
    check(operation + ": genuine readiness TERM remains143 with unpublishable execution evidence",
          code == 143 and isinstance(payload, dict) and payload.get("exit_code") == 143
          and payload.get("stage") == expected_stage
          and payload.get("native_execution", {}).get("build_program_dispatched") is False
          and payload.get("native_execution", {}).get("command_exit_code") == 143
          and payload.get("artifact_path") == "" and payload.get("artifact_paths") == [])
    check(operation + ": no later host, source write, compiler or artifact collection",
          len(rows) == 1 and rows[0][-2:] == ["fixture", "echo ok"] and
          not (case / "artifacts").exists() and not (case / "source" / "tool").exists() and
          not list((case / "cache" / "health").glob("*.json")))

for operation in ("resolve", "writable"):
    code, payload, rows, case = run(operation + "-PIPE", operation, "SIGPIPE")
    check(operation + ": PIPE propagates without static host fallback",
          code == 141 and len(rows) == 1 and rows[0][-2:] == ["fixture", "echo ok"])

code, payload, rows, case = run("orchestration-HUP", "orchestration", "SIGHUP")
check("coordinator: interrupted selection stops before another queued target",
      code == 130 and isinstance(payload, dict) and payload.get("status") == "failed"
      and len(rows) == 1 and rows[0][-2:] == ["fixture", "echo ok"] and
      not (case / "artifacts").exists())
targets = payload.get("targets", []) if isinstance(payload, dict) else []
check("coordinator: selected task retains HUP while queued work has no invented execution",
      len(targets) == 2 and targets[0].get("exit_code") == 129 and
      targets[0].get("stage") == "dispatch" and targets[0].get("execution_started") is False and
      targets[0].get("receipt_source") == "coordinator" and targets[0].get("attempt") == 0 and
      targets[0].get("native_execution", {}).get("phase") == "host_selection" and
      targets[0].get("native_execution", {}).get("command_exit_code") == 129 and
      targets[0].get("native_execution", {}).get("build_program_dispatched") is False and
      targets[0].get("target_triple", "") == "" and
      not targets[0].get("result_path") and not targets[0].get("artifact_paths") and
      targets[1].get("exit_code") == 130 and targets[1].get("execution_started") is False)

for failure in ("SIGHUP", "SIGPIPE"):
    code, payload, rows, case = run("public-" + failure, "public", failure)
    details = payload.get("details", {}) if isinstance(payload, dict) else {}
    check("public build " + failure + ": emits interruption exit5 with the original source status",
          code == 5 and isinstance(payload, dict) and payload.get("exit_code") == 5 and
          details.get("stage") == "source_sync" and
          details.get("sync_exit_code") == 128 + getattr(signal, failure))
    check("public build " + failure + ": no later staging, build or release inventory",
          len(rows) == 1 and rows[0][-2:] == ["fixture", "echo ok"] and
          not (case / "output" / "manifest.json").exists() and
          not (case / "source" / "tool").exists())

for failure in (124, 125, 137, 255):
    code, payload, rows, case = run("ordinary-" + str(failure), "native", failure)
    check(str(failure) + ": ordinary readiness refusal keeps exit4",
          code == 4 and isinstance(payload, dict) and payload.get("exit_code") == 4
          and payload.get("stage") == "host_readiness" and len(rows) == 1
          and "native_execution" not in payload and not (case / "artifacts").exists())

(work / "results.json").write_text(json.dumps(records, indent=2) + "\n")
print("Native readiness interruption: %d checks, %d failures" % (checks, failures), flush=True)
raise SystemExit(1 if failures else 0)
PY
}

if [[ "${1:-}" == --readiness-interruption-only ]]; then
    test_native_readiness_interruption
    exit $?
fi

# Pinned direct Bun inputs through the actual native backend and retained
# release validators. Only host readiness is adapted to the test machine.
# Git archives, private stages, Bun compilation and executable bytes are real.
test_strict_bun_source_inputs() {
    local dependency
    for dependency in bash python3 jq yq git bun tar; do
        command -v "$dependency" >/dev/null || {
            printf 'Missing strict Bun source test dependency: %s\n' "$dependency" >&2
            return 3
        }
    done
    python3 -I - "$PROJECT_ROOT" "${1:-inputs}" <<'PY'
import copy, hashlib, json, os, pathlib, shlex, shutil, signal, subprocess, sys, tarfile, tempfile

root = pathlib.Path(sys.argv[1])
workspace_mode = sys.argv[2] == 'workspace'
generated = sys.argv[2] in ('generated', 'workspace')
work = pathlib.Path(tempfile.mkdtemp(prefix='dsr-bun-inputs-', dir=os.environ.get('DSR_TEST_BUN_ROOT', '/var/tmp')))
print('Retained strict Bun source evidence: ' + str(work), flush=True)
environment = {key: value for key, value in os.environ.items()
               if not key.startswith(('BASH_FUNC_', 'GIT_'))}
environment.update(RCH_REQUIRE_REMOTE='0', NO_COLOR='1', DSR_TEST_ACT_RUNNER=environment.get('DSR_TEST_ACT_RUNNER', ''),
                   GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=os.devnull)
if environment['DSR_TEST_ACT_RUNNER']:
    baseline = work / 'baseline-module'
    baseline.mkdir()
    for module in (root / 'src').iterdir():
        if module.name == 'act_runner.sh':
            shutil.copy2(environment['DSR_TEST_ACT_RUNNER'], baseline / module.name)
        else:
            (baseline / module.name).symlink_to(module.resolve(), target_is_directory=module.is_dir())
    environment['DSR_TEST_ACT_RUNNER'] = str(baseline / 'act_runner.sh')
host = subprocess.check_output(['bun', '-e', 'console.log(process.platform + "/" + process.arch)'],
                               env=environment, text=True, timeout=10).strip()
platform = {'linux/x64': 'linux/amd64', 'linux/arm64': 'linux/arm64',
            'darwin/x64': 'darwin/amd64', 'darwin/arm64': 'darwin/arm64'}.get(host)
if platform is None:
    print('Strict Bun source test requires a supported Unix host', file=sys.stderr)
    sys.exit(3)
print('Real Bun version: ' + subprocess.check_output(['bun', '--version'], text=True).strip(), flush=True)
checks = failures = 0

def check(label, condition):
    global checks, failures
    checks += 1
    failures += not condition
    print(('PASS: ' if condition else 'FAIL: ') + label, flush=True)

def write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)

def git(directory, *arguments):
    return subprocess.check_output(['git', '-C', str(directory), *arguments],
                                   env=environment, stderr=subprocess.PIPE, timeout=20).decode().strip()

def commit(directory):
    git(directory, 'add', '.')
    git(directory, '-c', 'user.name=DSR Test', '-c', 'user.email=dsr-test@example.invalid',
        'commit', '-qm', 'pinned Bun source fixture')
    return git(directory, 'rev-parse', 'HEAD')

source, sibling = work / 'source', work / 'sibling'
for directory in (source, sibling):
    directory.mkdir()
    git(directory, 'init', '-q', '--template=')
write(source / 'main.ts', 'import { message } from "fixture-choice"; console.log(message);\n')
write(source / 'good.ts', 'export const message = "reviewed";\n')
write(source / 'nested/tool.ts', 'console.log("nested-reviewed");\n')
write(source / 'package.json', '{"name":"native-bun-source-fixture","private":true}\n')
write(source / 'tsconfig.json', json.dumps({'compilerOptions': {
    'baseUrl': '.', 'paths': {'fixture-choice': ['./good.ts']}}}))
write(source / 'asset.txt', 'a reviewed data input\n')
write(source / 'runtime.dat', 'a pinned direct runtime selector, not an executable fixture\n')
(source / 'safe.ts').symlink_to('main.ts')
(source / 'linked-dir').symlink_to('nested', target_is_directory=True)
write(sibling / 'entry.ts', 'console.log("sibling-reviewed");\n')
sibling_sha = commit(sibling)
if generated:
    project = source / ('suite/packages/cli' if workspace_mode else 'commands')
    dependency_root = source / 'suite' if workspace_mode else project
    library = dependency_root / 'packages/sample' if workspace_mode else project / 'sample'
    write(project / 'package.json', json.dumps({'name':'tools','private':True,
          'bin':{'tool':'primary.ts','worker':'worker.ts'},
          'dependencies':{'sample':'workspace:*' if workspace_mode else 'file:./sample'}}))
    write(library / 'package.json', '{"name":"sample","version":"1.0.0","main":"index.js"}')
    write(library / 'index.js', 'export default "locked-library";')
    if workspace_mode:
        write(dependency_root / 'package.json', json.dumps({'name':'native-workspace','private':True,
              'workspaces':['packages/*'], 'scripts':{'preinstall':'exit 79'}}))
    write(project / 'primary.ts', 'import s from "sample"; console.log(s);')
    write(project / 'worker.ts', 'console.log("pinned-worker");')
    write(project / '.dsr-bun-bin/tool', 'operator file')
    subprocess.run(['bun','install','--lockfile-only','--ignore-scripts'], cwd=dependency_root,
                   env=environment, check=True, capture_output=True, timeout=30)
sha = commit(source)
git(source, 'tag', 'v1.0.0')
outside = work / 'outside'
write(outside / 'entry.ts', 'console.log("outside-unpinned");\n')
write(outside / 'nested/tool.ts', 'console.log("outside-unpinned");\n')
write(outside / 'evil.ts', 'export const message = "outside-unpinned";\n')
write(outside / 'tsconfig.json', json.dumps({'compilerOptions': {
    'baseUrl': '.', 'paths': {'fixture-choice': [str(outside / 'evil.ts')]}}}))
config = work / 'config'
recipe_path = config / 'repos.d/inputs.yaml'
recipe = dict(tool_name='inputs', repo='fixture/inputs', language='typescript', binary_name='tool',
              local_path=str(source), targets=[platform], hosts={platform: 'localnative'},
              act_job_map={platform: None}, env={'PATH': environment['PATH']},
              build_cmd='bun build --compile ./main.ts --tsconfig-override ./tsconfig.json --outfile tool',
              sibling_crates=[dict(local_path=str(sibling), relative_path='sibling', revision=sibling_sha)],
              archive_format={'linux': 'tar.gz', 'darwin': 'tar.gz'}, include_files=[],
              include_extra_files=False, flat_archive=True)
if generated:
    del recipe['build_cmd']
    recipe.update(source_subdir=project.relative_to(source).as_posix(),workspace_binaries=['tool','worker'])
write(recipe_path, json.dumps(recipe))
build_root = work / 'stages'
if generated and os.environ.get('DSR_TEST_DISK_ROOT'):
    build_root = pathlib.Path(tempfile.mkdtemp(prefix='dsr-bun-stage-', dir=os.environ['DSR_TEST_DISK_ROOT']))
write(config / 'hosts.yaml', json.dumps(dict(schema_version='1.0.0', hosts={
    'localnative': dict(platform=platform, connection='local', concurrency=1, build_root=str(build_root))})))
write(config / 'repos.yaml', json.dumps(dict(schema_version='1.0.0', tools={})))
driver = r'''
set -uo pipefail
root=$1; work=$2; sha=$3; platform=$4; mode=$5; selected=$6
export DSR_CONFIG_DIR="$work/config" DSR_REPOS_FILE="$work/config/repos.yaml" DSR_HOSTS_FILE="$work/config/hosts.yaml"
export DSR_STATE_DIR="$work/state" DSR_CACHE_DIR="$work/cache" ACT_REPOS_DIR="$work/config/repos.d"
export ACT_ARTIFACTS_DIR="$work/artifacts" ACT_LOGS_DIR="$work/logs" DSR_BUILD_TIMEOUT=30
source "$root/src/config.sh" || exit 90
source "$root/src/artifact_naming.sh" || exit 91
runner="$root/src/act_runner.sh"
if [[ -n "$DSR_TEST_ACT_RUNNER" ]]; then runner="$DSR_TEST_ACT_RUNNER"; fi
source "$runner" || exit 92
host_health_is_ready() { return 0; }
case "$mode" in
  prepare)
    mkdir -p "$work/snapshot/source" "$work/snapshot/sibling" || exit 93
    _act_stream_git_archive "$work/source" "$sha" > "$work/snapshot/.source.tar" || exit 94
    _act_write_tracked_manifest "$work/source" "$sha" "$work/snapshot/.source.manifest" || exit 95
    tar -xf "$work/snapshot/.source.tar" -C "$work/snapshot/source" || exit 96
    sibling_sha=$(git -C "$work/sibling" rev-parse HEAD) || exit 97
    _act_stream_git_archive "$work/sibling" "$sibling_sha" > "$work/snapshot/.dependency-sibling.tar" || exit 94
    _act_write_tracked_manifest "$work/sibling" "$sibling_sha" "$work/snapshot/.dependency-sibling.manifest" || exit 95
    tar -xf "$work/snapshot/.dependency-sibling.tar" -C "$work/snapshot/sibling"
    ;;
  native)
    act_run_native_build inputs "$platform" v1.0.0 strict-bun-inputs "$work/snapshot/source" "$sha" v1.0.0 localnative
    ;;
  policy|windows-policy)
    shell_kind=unix; stage="$work/synthetic/source"; target="$platform"
    if [[ "$mode" == windows-policy ]]; then shell_kind=windows; stage=C:/dsr/source; target=windows/amd64; fi
    command_plan=$(_act_command_output_plan "$stage" "" "$selected" "$shell_kind" bun "$target") || exit $?
    _act_strict_bun_source_policy_json inputs "$sha" v1.0.0 "$command_plan"
    ;;
  reuse)
    _act_validate_strict_native_result inputs "$(cat "$selected")" "$sha" v1.0.0 "$platform" v1.0.0
    ;;
  command) act_get_build_cmd inputs "${selected:-$platform}" "" "" "$sha" ;;
  ordinary) act_run_native_build inputs "$platform" v1.0.0 ordinary-bun '' '' '' localnative ;;
  publication)
    contract=$(jq -nc --arg platform "$platform" '{exact_primary_assets:{($platform):"tool"}}') || exit 98
    _act_validate_contract_variant_inventory inputs "$(cat "$selected")" "$contract"
    ;;
esac
'''

observations = 0

def run(mode, selected='', extra_environment=None):
    global observations
    result = subprocess.run(['bash', '-c', driver, '_', str(root), str(work), sha, platform, mode, selected],
                            env=dict(environment, **(extra_environment or {})),
                            capture_output=True, text=True, timeout=180 if generated else 60)
    observations += 1
    prefix = '%03d-%s' % (observations, mode)
    write(work / 'observations' / (prefix + '.stdout'), result.stdout)
    write(work / 'observations' / (prefix + '.stderr'), result.stderr)
    return result

def parsed(result):
    try:
        return json.loads(result.stdout)
    except ValueError:
        return {}

prepared = run('prepare')
check('production Git archives and source manifests are prepared', prepared.returncode == 0)
if prepared.returncode:
    print(prepared.stderr, file=sys.stderr)
    sys.exit(1)
if generated:
    # Change the coordinator's HEAD after snapshotting. Only the release
    # commit's bin mapping and lockfile may select the staged commands.
    changed_package = json.loads((project / 'package.json').read_text())
    changed_package['bin'] = 'worker.ts'
    write(project / 'package.json', json.dumps(changed_package))
    later = commit(source)
    check('tag and coordinator HEAD are distinct', later != sha)
    pinned_plan = run('command')
    check('the release commit selects the primary before checkout',
          pinned_plan.returncode == 0 and '"./primary.ts"' in pinned_plan.stdout)
    git(source, 'checkout', '--detach', sha)
    if workspace_mode:
        check('the pinned enclosing workspace is installed before entering its selected member',
              pinned_plan.returncode == 0 and
              'cd "./suite" && bun install --frozen-lockfile --ignore-scripts && cd "./packages/cli"' in pinned_plan.stdout and
              not (project / 'bun.lock').exists() and not (project / 'bun.lockb').exists())
        write(config / 'config.yaml', 'schema_version: "1.0.0"\n')
        preview_environment = dict(environment, DSR_CONFIG_DIR=str(config),
            DSR_CONFIG_FILE=str(config / 'config.yaml'), DSR_REPOS_FILE=str(config / 'repos.yaml'),
            DSR_HOSTS_FILE=str(config / 'hosts.yaml'), DSR_STATE_DIR=str(work / 'preview-state'),
            DSR_CACHE_DIR=str(work / 'preview-cache'), ACT_REPOS_DIR=str(config / 'repos.d'))
        try:
            preview = subprocess.run(['bash', str(root / 'dsr'), '--json', '--dry-run', 'build', 'inputs',
                                      '--version', '1.0.0', '--no-sync'], env=preview_environment,
                                     capture_output=True, text=True, timeout=45)
        except subprocess.TimeoutExpired as error:
            preview_stdout, preview_stderr = error.stdout or '', error.stderr or ''
            if isinstance(preview_stdout, bytes):
                preview_stdout = preview_stdout.decode(errors='replace')
            if isinstance(preview_stderr, bytes):
                preview_stderr = preview_stderr.decode(errors='replace')
            preview = subprocess.CompletedProcess(error.cmd, 124, preview_stdout,
                preview_stderr + '\nPublic build preview exceeded its 45-second deadline\n')
        write(work / 'observations' / 'public-build.stdout', preview.stdout)
        write(work / 'observations' / 'public-build.stderr', preview.stderr)
        preview_row = parsed(preview)
        check('public build preview accepts the pinned workspace at the release checkout',
              preview.returncode == 0 and preview_row.get('exit_code') == 0 and
              preview_row.get('details', {}).get('mode') == 'dry_run' and git(source, 'rev-parse', 'HEAD') == sha)
    result = run('native')
    row = parsed(result)
    git(source, 'checkout', '--detach', later)
    check('native strict build produces the selected family', result.returncode == 0 and row.get('status') == 'success')
    if result.returncode:
        print(result.stderr, file=sys.stderr)
    if row.get('artifact_path'):
        expected = {'tool':'locked-library','worker':'pinned-worker'}
        collected = []
        with tarfile.open(row['artifact_path'], 'r|gz') as archive:
            for member in archive:
                name = pathlib.PurePosixPath(member.name).name
                if name not in expected:
                    continue
                executable = work / 'verify-executable'
                with executable.open('wb') as handle:
                    shutil.copyfileobj(archive.extractfile(member), handle)
                executable.chmod(0o700)
                check(name + ' archive member runs its selected code',
                      subprocess.check_output([str(executable)],text=True).strip() == expected[name])
                collected.append(name)
        check('archive has one executable per selected entry', sorted(collected) == sorted(expected))
        receipt = work / 'generated-receipt.json'
        write(receipt,json.dumps(row))
        check('receipt replay resolves the original manifest after HEAD changed', run('reuse',str(receipt)).returncode == 0)
    check('generated dependency install preserves the tagged checkout and user outputs',
          not (project / 'node_modules').exists() and not (dependency_root / 'node_modules').exists() and
          (project / '.dsr-bun-bin/tool').read_text() == 'operator file')
    recipe['workspace_binaries_by_target'] = {'windows/amd64':['tool']}
    recipe['targets'].append('windows/amd64')
    write(recipe_path,json.dumps(recipe))
    windows = run('command','windows/amd64')
    check('Windows family uses the requested PE target and output name', windows.returncode == 0 and
          '--target=bun-windows-x64' in windows.stdout and '/tool.exe"' in windows.stdout and 'worker.ts' not in windows.stdout)
    recipe['workspace_binaries_by_target']['windows/amd64'] = ['tool.exe']
    recipe['source_entry'] = 'worker.ts'
    write(recipe_path,json.dumps(recipe))
    suffixed = run('command','windows/amd64')
    check('a suffixed Windows primary honors the configured entry', suffixed.returncode == 0 and
          '"./worker.ts"' in suffixed.stdout and '/tool.exe"' in suffixed.stdout and 'primary.ts' not in suffixed.stdout)
    recipe['source_entry'] = '../outside.ts'
    write(recipe_path,json.dumps(recipe))
    check('escaping configured entry fails before dispatch', run('command').returncode == 4)
    recipe['build_cmd'] = 'bun run previously-configured-release'
    write(recipe_path,json.dumps(recipe))
    check('an explicit recipe stays authoritative', run('command').stdout.strip() == recipe['build_cmd'])
    del recipe['source_entry'], recipe['build_cmd'], recipe['workspace_binaries_by_target']
    recipe['workspace_binaries'] = ['tool','missing']
    write(recipe_path,json.dumps(recipe))
    check('a missing companion cannot compile the primary twice', run('command').returncode == 4)
    recipe['workspace_binaries'] = ['tool']
    write(recipe_path,json.dumps(recipe))
    ordinary = run('ordinary')
    ordinary_row = parsed(ordinary)
    check('ordinary build also stages the selected singleton', ordinary.returncode == 0 and ordinary_row.get('status') == 'success')
    if ordinary.returncode:
        print(ordinary.stderr, file=sys.stderr)
    if workspace_mode:
        # Planner controls use new immutable commits; none modifies the
        # original tag, retained snapshot, or successful build receipts.
        package_path = dependency_root / 'package.json'
        workspace = json.loads(package_path.read_text())
        selected_package = json.loads((project / 'package.json').read_text())
        for label, declaration, accepted in (
                ('literal member', ['packages/cli', 'packages/sample'], True),
                ('object workspace declaration', {'packages':['packages/*']}, True),
                ('recursive segments', ['**/packages/*'], True),
                ('a recursive glob includes its package parent', ['packages/cli/**', 'packages/sample'], True),
                ('single-character segment match', ['packages/cl?', 'packages/sample'], True),
                ('single star cannot cross directory boundaries', ['*'], False),
                ('unrelated ancestor lock', ['apps/*'], False),
                ('excluded member', ['packages/*', '!packages/cli'], False),
                ('exclusion order is independent', ['!packages/cli', 'packages/*'], False),
                ('recursive exclusion includes its root', ['packages/*', '!packages/cli/**'], False),
                ('explicit member survives exclusions', ['packages/*', '!packages/**', 'packages/cli'], True),
                ('external workspace is refused', ['packages/*', '../external'], False),
                ('extended patterns require a reviewed recipe', ['packages/{cli,sample}'], False),
                ('missing workspace declaration', None, False),
                ('malformed workspace declaration', {'packages':False}, False)):
            changed = dict(workspace, workspaces=declaration)
            write(package_path, json.dumps(changed))
            sha = commit(source)
            planned = run('command')
            check(label, planned.returncode == (0 if accepted else 4))
        write(package_path, json.dumps(dict(workspace, workspaces=['elsewhere/*'])))
        write(project / 'package.json', json.dumps(dict(selected_package, dependencies={})))
        sha = commit(source)
        independent = run('command')
        check('an independent dependency-free package does not adopt an unrelated ancestor lock',
              independent.returncode == 0 and 'bun install' not in independent.stdout)
        write(package_path, json.dumps(dict(workspace, dependencies={'sample':'workspace:*'})))
        sha = commit(source)
        hoisted = run('command')
        check('a declared workspace member inherits its committed root dependency install',
              hoisted.returncode == 0 and 'bun install --frozen-lockfile' in hoisted.stdout)

        # A repeated-star manifest must not trap release planning in regex
        # backtracking. The child owns a process group so a failing baseline
        # is stopped completely at the fixed five-second observation bound.
        long_project = dependency_root / 'packages' / ('a' * 80)
        write(long_project / 'package.json', json.dumps(dict(selected_package, name='bounded-pattern')))
        write(long_project / 'worker.ts', 'console.log("bounded-pattern");')
        write(package_path, json.dumps(dict(workspace, workspaces=['packages/' + '*a' * 32 + 'b'])))
        recipe['source_subdir'] = long_project.relative_to(source).as_posix()
        write(recipe_path, json.dumps(recipe))
        sha = commit(source)
        process = subprocess.Popen(['bash', '-c', driver, '_', str(root), str(work), sha, platform, 'command', ''],
                                   env=environment, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                   text=True, start_new_session=True)
        try:
            pattern_stdout, pattern_stderr = process.communicate(timeout=5)
            pattern_status = process.returncode
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            pattern_stdout, pattern_stderr = process.communicate()
            pattern_status = 124
        write(work / 'observations' / 'bounded-pattern.stdout', pattern_stdout)
        write(work / 'observations' / 'bounded-pattern.stderr', pattern_stderr)
        check('pathological wildcard planning refuses within five seconds', pattern_status == 4)
        recipe['source_subdir'] = project.relative_to(source).as_posix()
        write(recipe_path, json.dumps(recipe))
        write(package_path, json.dumps(workspace))
        write(project / 'package.json', json.dumps(dict(selected_package, name='')))
        sha = commit(source)
        check('Bun ignores unnamed packages, so they cannot acquire workspace authority', run('command').returncode == 4)
        write(project / 'package.json', json.dumps(selected_package))
        lock = next(path for path in (dependency_root / 'bun.lock', dependency_root / 'bun.lockb') if path.is_file())
        retained_lock = dependency_root / ('retained-' + lock.name)
        lock.rename(retained_lock)
        sha = commit(source)
        check('a dependency-bearing member requires the committed enclosing lock', run('command').returncode == 4)
        lock.symlink_to(retained_lock.name)
        sha = commit(source)
        linked = run('command')
        check('a linked nearest lock cannot authorize installation', linked.returncode == 4 and
              'committed regular file' in linked.stderr)
    print('Generated native Bun checks: %d passed, %d failed' % (checks - failures, failures), flush=True)
    sys.exit(1 if failures else 0)

saved_recipe = copy.deepcopy(recipe)
saved_receipt = None
cdpath_control = subprocess.run(['bash', '-c', 'cd nested && pwd'], cwd=source,
                               env=dict(environment, CDPATH=str(outside)), capture_output=True, text=True, timeout=5)
check('ambient CDPATH decoy would redirect an unisolated shell cd',
      cdpath_control.returncode == 0 and cdpath_control.stdout.splitlines()[-1] == str(outside / 'nested'))
for label, command, language, expected in [
    ('tracked-main-config', saved_recipe['build_cmd'], 'typescript', 'reviewed'),
    ('tracked-sibling', 'bun build --compile ../sibling/entry.ts --outfile tool', 'bun', 'sibling-reviewed'),
    ('tracked-monorepo-entry', 'bun build --compile nested/tool.ts --outfile tool', 'typescript', 'nested-reviewed'),
    ('monorepo-cd', 'cd nested && bun build --compile tool.ts --tsconfig-override ../tsconfig.json --outfile tool',
     'typescript', 'nested-reviewed'),
    ('monorepo-env-cwd', 'env -C nested bun build --compile tool.ts', 'bun', 'nested-reviewed'),
    ('sibling-cd', 'cd ../sibling && bun build --compile entry.ts --outfile tool', 'bun', 'sibling-reviewed'),
]:
    recipe.update(build_cmd=command, language=language)
    write(recipe_path, json.dumps(recipe))
    result = run('native', extra_environment={'CDPATH': str(outside)})
    receipt = parsed(result)
    ok = result.returncode == 0 and receipt.get('status') == 'success'
    check(label + ': actual strict native build succeeds', ok)
    if not ok:
        print(label + ': native exit ' + str(result.returncode) + '\n' + result.stdout + result.stderr,
              file=sys.stderr, flush=True)
        build_log = pathlib.Path(receipt.get('log_file') or '/not-produced')
        if build_log.is_file():
            print(build_log.read_text(errors='replace')[-12000:], file=sys.stderr, flush=True)
    artifact = pathlib.Path(receipt.get('artifact_path') or '/not-produced')
    execution = subprocess.run([str(artifact)], capture_output=True, text=True, timeout=5) if artifact.is_file() else None
    check(label + ': collected executable contains reviewed source behavior',
          execution is not None and execution.returncode == 0 and execution.stdout.strip() == expected)
    check(label + ': source receipt is retained with the pinned release identity',
          receipt.get('build_influence_env', {}).get('DSR_BUN_SOURCE_POLICY') == '2' and
          receipt.get('build_influence_env', {}).get('DSR_RELEASE_GIT_SHA') == sha and
          receipt.get('build_influence_env', {}).get('DSR_BUN_SOURCE_SCOPE') == 'direct')
    if label == 'tracked-main-config' and ok:
        saved_receipt = receipt
recipe = copy.deepcopy(saved_recipe)
write(source / 'untracked/entry.ts', 'console.log("untracked-cwd");\n')
for label, command in [
    ('absolute-entry', 'bun build --compile ' + shlex.quote(str(outside / 'entry.ts')) + ' --outfile tool'),
    ('external-config', 'bun build --compile main.ts --tsconfig-override ' +
     shlex.quote(str(outside / 'tsconfig.json')) + ' --outfile tool'),
    ('external-cwd', 'cd ' + shlex.quote(str(outside)) + ' && bun build --compile entry.ts --outfile tool'),
    ('linked-cwd', 'cd linked-dir && bun build --compile tool.ts --outfile tool'),
    ('untracked-cwd', 'cd untracked && bun build --compile entry.ts --outfile tool'),
    ('missing-cwd-traversal', 'cd missing/../nested && bun build --compile tool.ts --outfile tool'),
    ('metadata-cwd-traversal', 'cd .git/../nested && bun build --compile tool.ts --outfile tool'),
]:
    marker = work / (label + '.compiler-dispatched')
    recipe['build_cmd'] = 'printf dispatched > ' + shlex.quote(str(marker)) + '; ' + command
    write(recipe_path, json.dumps(recipe))
    result = run('native')
    receipt = parsed(result)
    check(label + ': strict backend rejects the unpinned direct input',
          result.returncode == 4 and receipt.get('stage') == 'bun_source_selection')
    check(label + ': no recipe execution or artifact authority',
          not marker.exists() and not receipt.get('artifact_path') and not receipt.get('artifact_paths'))
recipe = copy.deepcopy(saved_recipe)
write(recipe_path, json.dumps(recipe))

for label, command in [
    ('safe-file-link', 'bun build --compile safe.ts --outfile tool'),
    ('nested-file', 'bun build --compile nested/tool.ts --outfile /absolute/output/tool'),
    ('pinned-sibling', 'bun build --compile ../sibling/entry.ts --outfile tool'),
    ('pinned-asset', 'bun build --compile main.ts --asset asset.txt --outfile tool'),
    ('pinned-runtime-selection', 'bun build --compile main.ts --compile-executable-path runtime.dat --outfile tool'),
    ('nested-cwd', 'cd nested && bun build --compile tool.ts --outfile tool'),
    ('command-cwd', 'command cd nested && bun build --compile tool.ts --outfile tool'),
    ('nested-env-cwd', 'env -C nested bun build --compile tool.ts'),
    ('nested-wrappers', 'env -C nested env -C ../../sibling bun build --compile entry.ts --outfile tool'),
    ('sibling-cwd', 'cd ../sibling && bun build --compile entry.ts --outfile tool'),
    ('parent-traversal-cwd', 'cd nested/../nested && bun build --compile tool.ts --outfile tool'),
    ('sequential-cwd', 'cd nested && cd .. && bun build --compile main.ts --outfile tool'),
    ('relative-cwd-selectors', 'cd nested && bun build --compile tool.ts --asset ../asset.txt ' +
     '--tsconfig-override ../tsconfig.json --compile-executable-path ../runtime.dat --outfile tool'),
]:
    result = run('policy', command)
    check(label + ': admits the committed input identity', result.returncode == 0 and
          parsed(result).get('DSR_BUN_SOURCE_SCOPE') == 'direct')
for label, command in [
    ('unregistered-sibling', 'bun build --compile ../outside/entry.ts --outfile tool'),
    ('missing-entry', 'bun build --compile missing.ts --outfile tool'),
    ('linked-directory', 'bun build --compile linked-dir/tool.ts --outfile tool'),
    ('missing-traversal', 'bun build --compile missing/../main.ts --outfile tool'),
    ('Git-metadata', 'bun build --compile .git/config --outfile tool'),
    ('URI-entry', 'bun build --compile https://example.invalid/entry.ts --outfile tool'),
    ('external-asset', 'bun build --compile main.ts --asset /outside/asset.txt --outfile tool'),
    ('external-runtime', 'bun build --compile main.ts --compile-executable-path /outside/bun --outfile tool'),
    ('external-cwd', 'cd /outside && bun build --compile entry.ts --outfile tool'),
    ('unregistered-sibling-cwd', 'cd ../outside && bun build --compile entry.ts --outfile tool'),
    ('untracked-cwd', 'cd untracked && bun build --compile entry.ts --outfile tool'),
    ('linked-cwd', 'cd linked-dir && bun build --compile tool.ts --outfile tool'),
    ('linked-parent-cwd', 'cd linked-dir/../nested && bun build --compile tool.ts --outfile tool'),
    ('missing-parent-cwd', 'env -C missing/../nested bun build --compile tool.ts --outfile tool'),
    ('metadata-parent-cwd', 'cd .git/../nested && bun build --compile tool.ts --outfile tool'),
    ('explicit-cdpath', 'export CDPATH=..; cd nested && bun build --compile tool.ts --outfile tool'),
    ('earlier-cdpath', 'export CDPATH=..; cd nested; unset CDPATH; bun build --compile tool.ts --outfile tool'),
    ('repeated-env-cwd', 'env -C nested -C ../sibling bun build --compile entry.ts --outfile tool'),
    ('child-cd', 'env cd nested; bun build --compile tool.ts --outfile tool'),
    ('replacement-cd', 'exec cd nested; bun build --compile tool.ts --outfile tool'),
    ('nested-child-cd', 'env -C nested cd ..; bun build --compile main.ts --outfile tool'),
    ('global-bun-cwd', 'bun --cwd nested build --compile tool.ts --outfile tool'),
]:
    result = run('policy', command)
    check(label + ': refuses before any compiler', result.returncode == 4)
windows = run('windows-policy', 'bun build --compile NESTED/TOOL.TS --outfile tool')
check('CMD spelling resolves the committed case-insensitive file identity', windows.returncode == 0)
windows_cwd = run('windows-policy', 'cd /d NESTED && bun build --compile TOOL.TS --outfile tool')
check('CMD cwd resolves the committed directory and input case without a worker claim', windows_cwd.returncode == 0)
opaque = run('policy', 'bun run reviewed-build-script')
check('opaque reviewed scripts are distinguished from direct input proof',
      opaque.returncode == 0 and parsed(opaque).get('DSR_BUN_SOURCE_SCOPE') == 'opaque')

if saved_receipt is not None:
    record = work / 'retained.json'
    write(record, json.dumps(saved_receipt))
    check('unchanged completed native receipt is reusable', run('reuse', str(record)).returncode == 0)
    manifest = dict(version='v1.0.0', source=dict(git_sha=sha, git_ref='v1.0.0'),
                    artifacts=[dict(name='tool', target=platform)],
                    requested_targets=[platform], build_environments=[dict(
                        target=platform, method='native', host='localnative',
                        build_influence_env=saved_receipt.get('build_influence_env', {}), cargo_isolation=None)])
    manifest_file = work / 'manifest.json'
    write(manifest_file, json.dumps(manifest))
    check('unchanged native manifest retains source policy at publication', run('publication', str(manifest_file)).returncode == 0)
    for label, evidence in [('missing', {}), ('tampered', dict(saved_receipt.get('build_influence_env', {}),
                            DSR_BUN_SOURCE_INPUTS_SHA256='0' * 64)),
                            ('legacy-v1', dict(saved_receipt.get('build_influence_env', {}), DSR_BUN_SOURCE_POLICY='1'))]:
        altered = copy.deepcopy(saved_receipt)
        altered['build_influence_env'] = evidence
        write(record, json.dumps(altered))
        check(label + ' source receipt cannot authorize retained output reuse', run('reuse', str(record)).returncode == 4)
        changed_manifest = copy.deepcopy(manifest)
        changed_manifest['build_environments'][0]['build_influence_env'] = evidence
        write(manifest_file, json.dumps(changed_manifest))
        check(label + ' source receipt cannot authorize publication', run('publication', str(manifest_file)).returncode == 4)
    empty_manifest = copy.deepcopy(manifest)
    empty_manifest['build_environments'] = []
    write(manifest_file, json.dumps(empty_manifest))
    check('removing native environment rows cannot evade publication policy', run('publication', str(manifest_file)).returncode == 4)
    write(record, json.dumps(saved_receipt))
    write(manifest_file, json.dumps(manifest))
    recipe['build_cmd'] = 'bun build --compile nested/tool.ts --outfile tool'
    write(recipe_path, json.dumps(recipe))
    check('changed reviewed entrypoint invalidates retained output reuse', run('reuse', str(record)).returncode == 4)
    check('changed reviewed entrypoint invalidates publication', run('publication', str(manifest_file)).returncode == 4)
    for label, command in [
        ('cwd with the same source files', 'cd nested && bun build --compile ../main.ts ' +
         '--tsconfig-override ../tsconfig.json --outfile tool'),
        ('traversal with the same final cwd', 'cd . && ' + saved_recipe['build_cmd']),
    ]:
        recipe['build_cmd'] = command
        write(recipe_path, json.dumps(recipe))
        check('changed ' + label + ' invalidates retained output reuse', run('reuse', str(record)).returncode == 4)
        check('changed ' + label + ' invalidates publication', run('publication', str(manifest_file)).returncode == 4)
    recipe = copy.deepcopy(saved_recipe)
    write(recipe_path, json.dumps(recipe))
else:
    check('retained reuse and publication controls require a successful genuine native build', False)

module = work / 'module'
module.mkdir()
git(module, 'init', '-q', '--template=')
write(module / 'module.ts', 'console.log("submodule-reviewed");\n')
commit(module)
git(source, '-c', 'protocol.file.allow=always', 'submodule', 'add', '-q', str(module), 'vendor')
sha = commit(source)
submodule = run('policy', 'bun build --compile vendor/module.ts --outfile tool')
check('recursive pinned Gitlink input is admitted from its committed module', submodule.returncode == 0)
submodule_cwd = run('policy', 'cd vendor && bun build --compile module.ts --outfile tool')
check('recursive pinned Gitlink cwd is admitted from its committed module', submodule_cwd.returncode == 0)

real_git = shutil.which('git')
fault_bin = work / 'signal-bin'
fault_bin.mkdir()
write(fault_bin / 'git', '#!/usr/bin/env python3\nimport os,signal,sys\n'
      'if "ls-tree" in sys.argv:\n'
      '    open(os.environ["DSR_BUN_SIGNAL_MARKER"], "w").write("SIGTERM")\n'
      '    os.kill(os.getpid(), signal.SIGTERM)\n'
      'os.execv(' + repr(real_git) + ', [' + repr(real_git) + '] + sys.argv[1:])\n')
(fault_bin / 'git').chmod(0o755)
signal_marker = work / 'actual-Git-TERM'
interrupted = run('policy', 'bun build --compile main.ts --outfile tool',
                  {'PATH': str(fault_bin) + os.pathsep + environment['PATH'],
                   'DSR_BUN_SIGNAL_MARKER': str(signal_marker)})
check('genuine interrupted Git observation preserves terminal status',
      interrupted.returncode == 128 + signal.SIGTERM and signal_marker.is_file())
check('source checkout remains intact after refusal and interrupted observation',
      git(source, 'status', '--porcelain') == '' and
      git(sibling, 'status', '--porcelain') == '' and
      (outside / 'entry.ts').read_text() == 'console.log("outside-unpinned");\n')
print('Strict Bun source checks: %d passed, %d failed' % (checks - failures, failures), flush=True)
sys.exit(1 if failures else 0)
PY
}

if [[ "$#" -gt 0 ]]; then
    if [[ "$1" == --strict-bun-inputs-only ]]; then
        test_strict_bun_source_inputs
        exit $?
    elif [[ "$1" == --generated-bun-only ]]; then
        test_strict_bun_source_inputs generated
        exit $?
    elif [[ "$1" == --generated-bun-workspaces-only ]]; then
        test_strict_bun_source_inputs workspace
        exit $?
    fi
fi

# Real Bun compilation through the native backend and collector. The only
# runtime adapter is local host readiness; no compiler or artifact bytes are
# mocked. Planner cases also cover CMD paths without claiming a Windows run.
test_bun_native_output_selection() {
    local dependency
    for dependency in bash python3 jq yq bun cc tar gzip; do
        command -v "$dependency" >/dev/null || {
            printf 'Missing native Bun output test dependency: %s\n' "$dependency"
            return 3
        }
    done
    python3 -I - "$PROJECT_ROOT" "${1:-all}" <<'PY'
import hashlib, json, os, pathlib, shlex, shutil, subprocess, sys, tarfile, tempfile

root = pathlib.Path(sys.argv[1])
work = pathlib.Path(tempfile.mkdtemp(prefix='dsr-bun-outputs-', dir=os.environ.get('DSR_TEST_BUN_ROOT')))
print('Retained native Bun output evidence: ' + str(work), flush=True)
environment = {key: value for key, value in os.environ.items() if not key.startswith('BASH_FUNC_')}
environment.update(RCH_REQUIRE_REMOTE='0', NO_COLOR='1',
                   BUN_INSTALL_CACHE_DIR=str(work / 'bun-cache'))
host = subprocess.run(['bun', '-e', 'console.log(process.platform + "/" + process.arch)'],
                      env=environment, capture_output=True, text=True, timeout=10, check=True).stdout.strip()
platform = {'linux/x64': 'linux/amd64', 'linux/arm64': 'linux/arm64',
            'darwin/x64': 'darwin/amd64', 'darwin/arm64': 'darwin/arm64'}.get(host)
if platform is None:
    print('Native Bun fixture requires a supported Unix host', file=sys.stderr)
    sys.exit(3)
print('Real Bun version: ' + subprocess.check_output(['bun', '--version'], text=True).strip(), flush=True)
if environment.get('DSR_TEST_ACT_RUNNER'):
    baseline = work / 'baseline-module'
    baseline.mkdir()
    for module in (root / 'src').iterdir():
        if module.name == 'act_runner.sh':
            shutil.copy2(environment['DSR_TEST_ACT_RUNNER'], baseline / module.name)
        else:
            (baseline / module.name).symlink_to(module.resolve(), target_is_directory=module.is_dir())
    environment['DSR_TEST_ACT_RUNNER'] = str(baseline / 'act_runner.sh')
checks = failures = 0

def check(label, ok):
    global checks, failures
    checks += 1
    failures += not ok
    print(('PASS: ' if ok else 'FAIL: ') + label, flush=True)

def write(path, contents):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(contents)

def digest(path):
    with open(path, 'rb') as stream:
        result = hashlib.sha256()
        for block in iter(lambda: stream.read(1048576), b''):
            result.update(block)
        return result.hexdigest()

write(work / 'stale.c', '#include <stdio.h>\nint main(void) { puts("stale-output"); return 0; }\n')
write(work / 'ambient/nested/tool.cli.ts', 'console.log("ambient-cwd-decoy");\n')
# A real external cd can succeed without changing its parent shell. Compiler
# planning must not mistake that child for the shell builtin, or let exec skip
# the supposed later producer. Bun itself remains the genuine installed CLI.
write(work / 'commands/cd', '#!/bin/sh\nexit 0\n')
(work / 'commands/cd').chmod(0o755)
environment['PATH'] = str(work / 'commands') + os.pathsep + environment['PATH']
subprocess.run(['cc', str(work / 'stale.c'), '-o', str(work / 'stale')],
               env=environment, check=True, capture_output=True, timeout=20)
stale_hash = digest(work / 'stale')
driver = r'''
set -uo pipefail
root=$1; case_root=$2; platform=$3; mode=$4
export DSR_CONFIG_DIR="$case_root/config" DSR_STATE_DIR="$case_root/state" DSR_CACHE_DIR="$case_root/cache"
export ACT_REPOS_DIR="$DSR_CONFIG_DIR/repos.d" DSR_HOSTS_FILE="$DSR_CONFIG_DIR/hosts.yaml"
export ACT_ARTIFACTS_DIR="$case_root/artifacts" ACT_LOGS_DIR="$case_root/logs" DSR_BUILD_TIMEOUT=30
source "$root/src/config.sh" || exit 90
source "${DSR_TEST_ACT_RUNNER:-$root/src/act_runner.sh}" || exit 91
source "$root/src/artifact_naming.sh" || exit 92
host_health_is_ready() { return 0; }
case "$mode" in
  build) act_run_native_build outputs "$platform" v1.0.0 bun-output-test '' '' '' localnative ;;
  paths)
    _act_is_windows_host() { [[ "${DSR_TEST_BUN_SHELL:-unix}" == windows ]]; }
    _act_native_output_paths outputs "$platform" localnative false '{}' v1.0.0
    ;;
esac
'''

def setup(name, command, *, family=None, language='bun', target=platform, companion=False):
    case = work / name
    source = case / 'source'
    (source / 'dist').mkdir(parents=True)
    (source / 'nested').mkdir()
    write(source / 'main.ts', 'console.log("fresh-tool");\n')
    write(source / 'worker.ts', 'console.log("fresh-worker");\n')
    write(source / 'nested/tool.cli.ts', 'console.log("fresh-tool");\n')
    write(source / 'package.json', '{"name":"native-output-fixture","private":true}\n')
    for binary in ('tool', 'worker'):
        shutil.copy2(work / 'stale', source / binary)
        shutil.copy2(work / 'stale', source / 'dist' / binary)
    marker = source / '.recipe-dispatched'
    recipe = 'printf dispatched > ' + shlex.quote(str(marker)) + '; ' + command
    config = dict(tool_name='outputs', repo='fixture/outputs', language=language,
                  binary_name='tool', local_path=str(source), targets=[target],
                  act_job_map={target: None}, hosts={target: 'localnative'},
                  build_cmd=recipe, env={'PATH': environment['PATH']},
                  artifact_naming='${name}-${version}-${os}-${arch}.${ext}',
                  archive_format={'linux': 'tar.gz', 'darwin': 'tar.gz', 'windows': 'zip'},
                  include_files=[], include_extra_files=False, flat_archive=True)
    if family is not None:
        config['workspace_binaries'] = family
    if companion:
        config['workspace_archive_files'] = {target: [{'name': 'NOTICE', 'executable': False}]}
        write(source / 'dist/NOTICE', 'the selected output directory companion\n')
    write(case / 'config/repos.d/outputs.yaml', json.dumps(config))
    write(case / 'config/hosts.yaml', json.dumps(dict(schema_version='1.0.0', hosts={
        'localnative': dict(platform=platform, connection='local', concurrency=1)})))
    return case, source, marker

def invoke(case, target=platform, mode='build', extra_environment=None):
    env = dict(environment)
    if extra_environment:
        env.update(extra_environment)
    result = subprocess.run(['bash', '-c', driver, 'bun-output-test',
                             str(root), str(case), target, mode],
                            env=env, capture_output=True, text=True, timeout=60)
    write(case / (mode + '.stdout'), result.stdout)
    write(case / (mode + '.stderr'), result.stderr)
    return result

def run_case(name, command, *, family=None, language='bun', companion=False,
             expected=True, predispatch=False, selected='dist/emitted', inherited=None):
    case, source, marker = setup(name, command, family=family, language=language, companion=companion)
    controls = {path.name: path.read_bytes() for path in
                (source / 'main.ts', source / 'worker.ts', source / 'package.json')}
    result = invoke(case, extra_environment=inherited)
    try:
        receipt = json.loads(result.stdout)
    except ValueError:
        receipt = {}
    if not expected:
        check(name + ': rejects stale executable authority',
              result.returncode != 0 and not receipt.get('artifact_path') and not receipt.get('artifact_paths'))
        if predispatch:
            check(name + ': refuses before the actual recipe',
                  result.returncode == 4 and not marker.exists())
        return
    paths = receipt.get('artifact_paths', [])
    ok = result.returncode == 0 and receipt.get('status') == 'success' and len(paths) == 1
    check(name + ': native build and collection succeed', ok)
    fresh = False
    if ok:
        artifact = pathlib.Path(paths[0])
        if family:
            with tarfile.open(artifact) as archive:
                members = {member.name.lstrip('./'): member for member in archive.getmembers() if member.isfile()}
                expected_members = set(family) | ({'NOTICE'} if companion else set())
                fresh = set(members) == expected_members
                for binary in family:
                    if binary not in members:
                        fresh = False
                        continue
                    output = case / ('execute-' + binary)
                    with archive.extractfile(members[binary]) as incoming, output.open('wb') as outgoing:
                        shutil.copyfileobj(incoming, outgoing)
                    output.chmod(0o700)
                    execution = subprocess.run([str(output)], capture_output=True, text=True, timeout=5)
                    fresh = fresh and digest(output) == digest(source / 'dist' / binary) and \
                        execution.returncode == 0 and execution.stdout.strip() == 'fresh-' + binary
                if companion and 'NOTICE' in members:
                    fresh = fresh and archive.extractfile(members['NOTICE']).read() == (source / 'dist/NOTICE').read_bytes()
        else:
            execution = subprocess.run([str(artifact)], capture_output=True, text=True, timeout=5)
            fresh = digest(artifact) == digest(source / selected) and \
                execution.returncode == 0 and execution.stdout.strip() == 'fresh-tool'
    check(name + ': collected bytes are the actual fresh compiled family', fresh)
    if selected != 'tool':
        check(name + ': leaves conventional stale outputs untouched',
              all(digest(source / binary) == stale_hash for binary in ('tool', 'worker')))
    check(name + ': preserves tracked source controls',
          all((source / name).read_bytes() == contents for name, contents in controls.items()))

if sys.argv[2] != 'plans':
    child_cd = subprocess.run(['bash', '-c', 'env cd nested; pwd'], cwd=work, env=environment,
                              capture_output=True, text=True, timeout=5)
    check('external cd can succeed while its parent cwd stays unchanged',
          child_cd.returncode == 0 and child_cd.stdout.strip() == str(work))
    replacement_cd = subprocess.run(['bash', '-c', 'exec cd nested; printf unreachable'], cwd=work,
                                    env=environment, capture_output=True, text=True, timeout=5)
    check('exec cd can succeed while skipping the later producer',
          replacement_cd.returncode == 0 and replacement_cd.stdout == '')
    run_case('conventional-control', 'bun build --compile ./main.ts --outfile tool', selected='tool')
    run_case('implicit-entrypoint-alias', 'bun build --compile ./nested/tool.cli.ts',
             language='typescript', selected='tool.cli')
    run_case('nested-explicit-alias', 'bun build --compile ./main.ts --outfile=dist/emitted', language='typescript')
    run_case('monorepo-cd', 'cd nested && bun build --compile tool.cli.ts --outfile emitted',
             language='typescript', selected='nested/emitted', inherited={'CDPATH': str(work / 'ambient')})
    run_case('monorepo-env-cwd', 'env -C nested bun build --compile tool.cli.ts', selected='nested/tool.cli')
    run_case('complete-family',
             'bun build --compile ./main.ts --outfile dist/tool && '
             'bun build --compile ./worker.ts --outfile dist/worker',
             family=['tool', 'worker'], companion=True)
    run_case('missing-family-member', 'bun build --compile ./main.ts --outfile dist/tool',
             family=['tool', 'worker'], expected=False)
    for name, command in [
        ('help-nonproducer', 'bun build --compile ./main.ts --outfile dist/tool --help'),
        ('quoted-global-help', 'bun --help "build" --compile ./main.ts "--outfile" dist/tool'),
        ('disabled-compile', 'bun build --compile=false ./main.ts --outfile dist/tool'),
        ('skipped-producer', 'false && bun build --compile ./main.ts --outfile dist/tool; true'),
        ('mixed-opaque-producer',
         'bun build --compile ./main.ts --outfile dist/tool && bun run build-worker'),
        ('ambiguous-index-output', 'bun build --compile ./nested/index.ts'),
        ('implicit-disabled-compile', 'bun build --compile=false ./main.ts'),
        ('implicit-help', 'bun build --compile ./main.ts --help'),
        ('implicit-hidden-global-cwd', 'bun --cwd nested build --compile ./tool.cli.ts'),
        ('parent-traversal', 'bun build --compile ./main.ts --outfile dist/../tool'),
        ('explicit-cdpath', 'export CDPATH=..; cd nested && bun build --compile tool.cli.ts --outfile emitted'),
        ('quoted-global-cwd', 'bun --cwd . "build" --compile ./main.ts "--outfile" dist/tool'),
        ('repeated-env-cwd', 'env -C nested -C .. bun build --compile main.ts --outfile dist/tool'),
        ('child-cd', 'env cd nested; bun build --compile main.ts --outfile dist/tool'),
        ('replacement-cd', 'exec cd nested; bun build --compile main.ts --outfile dist/tool'),
        ('nested-child-cd', 'env -C nested cd ..; bun build --compile main.ts --outfile dist/tool'),
    ]:
        run_case(name, command, expected=False, predispatch=True)

for name, command, target, shell, expected in [
    ('implicit-namespace', 'bun build --compile ./nested/tool.cli.ts',
     platform, 'unix', 'in-tree\t@SOURCE@/tool.cli'),
    ('mixed-family-namespace', 'bun build --compile ./nested/tool.cli.ts && bun build --compile ./worker.ts --outfile dist/worker',
     platform, 'unix', 'in-tree\t@SOURCE@/tool.cli\nin-tree\t@SOURCE@/dist/worker'),
    ('implicit-windows-suffix', 'bun build --compile ./nested/tool.cli.ts --target=bun-windows-x64',
     'windows/amd64', 'unix', 'in-tree\t@SOURCE@/tool.cli.exe'),
    ('relative-namespace', 'bun build --compile ./main.ts --outfile dist/tool',
     platform, 'unix', 'in-tree\t@SOURCE@/dist/tool'),
    ('nested-cwd-namespace', 'cd nested && bun build --compile tool.cli.ts --outfile emitted',
     platform, 'unix', 'in-tree\t@SOURCE@/nested/emitted'),
    ('command-cwd-namespace', 'command cd nested && bun build --compile tool.cli.ts --outfile emitted',
     platform, 'unix', 'in-tree\t@SOURCE@/nested/emitted'),
    ('nested-env-cwd-namespace', 'env -C nested bun build --compile tool.cli.ts',
     platform, 'unix', 'in-tree\t@SOURCE@/nested/tool.cli'),
    ('absolute-namespace', 'bun build --compile ./main.ts --outfile /shared/tool',
     platform, 'unix', 'external\t/shared/tool'),
    ('family-namespaces',
     'bun build --compile ./main.ts --outfile dist/tool && bun build --compile ./worker.ts --outfile dist/worker',
     platform, 'unix', 'in-tree\t@SOURCE@/dist/tool\nin-tree\t@SOURCE@/dist/worker'),
    ('windows-suffix-cross', 'bun build --compile ./main.ts --target=bun-windows-x64 --outfile dist/tool',
     'windows/amd64', 'unix', 'in-tree\t@SOURCE@/dist/tool.exe'),
    ('windows-suffix-once', 'bun build --compile ./main.ts --target=bun-windows-x64 --outfile dist/tool.exe',
     'windows/amd64', 'unix', 'in-tree\t@SOURCE@/dist/tool.exe'),
    ('windows-case-sensitive-suffix', 'bun build --compile ./main.ts --target=bun-windows-x64 --outfile dist/tool.EXE',
     'windows/amd64', 'unix', 'in-tree\t@SOURCE@/dist/tool.EXE.exe'),
]:
    case, source, marker = setup('plan-' + name, command, target=target)
    # Namespace planning does not execute the command's marker or any compiler.
    result = invoke(case, target, 'paths', {'DSR_TEST_BUN_SHELL': shell})
    check(name + ': scheduler reserves the compiler-selected output',
          result.returncode == 0 and result.stdout.strip() == expected.replace('@SOURCE@', str(source)) and
          not marker.exists())

planner_driver = r'''
source "${DSR_TEST_ACT_RUNNER:-$1/src/act_runner.sh}" || exit 90
case "$2" in
    go) _act_go_output_plan "$3" "" "$4" "$5" ;;
    bun) _act_command_output_plan "$3" "" "$4" "$5" bun "$6" ;;
esac
'''
for label, compiler, command, shell, target, expected_path in [
    ('Go explicit file remains unchanged', 'go', 'go build -o dist/tool .', 'unix', platform, '/source/dist/tool'),
    ('Go Windows explicit file keeps exact operand', 'go', 'go build -o tool .', 'windows', 'windows/amd64', 'C:/source/tool'),
    ('CMD Bun suffix', 'bun', 'bun build --compile ./main.ts --outfile dist/tool', 'windows', 'windows/amd64', 'C:/source/dist/tool.exe'),
    ('CMD Bun quoted filename', 'bun', 'bun build --compile ./main.ts --outfile "dist/my tool.exe"', 'windows', 'windows/amd64', 'C:/source/dist/my tool.exe'),
    ('CMD Bun nested cwd', 'bun', 'cd /d nested && bun build --compile tool.ts --outfile tool', 'windows', 'windows/amd64', 'C:/source/nested/tool.exe'),
]:
    source = 'C:/source' if shell == 'windows' else '/source'
    result = subprocess.run(['bash', '-c', planner_driver, 'native-plan-test', str(root),
                             compiler, source, command, shell, target],
                            env=environment, capture_output=True, text=True, timeout=10)
    try:
        plan = json.loads(result.stdout)
    except ValueError:
        plan = None
    check(label, result.returncode == 0 and isinstance(plan, dict) and
          len(plan.get('operations', [])) == 1 and plan['operations'][0]['output'] == expected_path and
          (compiler != 'go' or 'compiler' not in plan))
for command in ('bun run build', 'bun ./build.ts', 'bash build.sh'):
    result = subprocess.run(['bash', '-c', planner_driver, 'opaque-plan-test', str(root),
                             'bun', '/source', command, 'unix', platform],
                            env=environment, capture_output=True, text=True, timeout=10)
    check(command + ': opaque recipe retains declared output convention',
          result.returncode == 0 and result.stdout.strip() == 'null')
print('Native Bun output checks: %d passed, %d failed' % (checks - failures, failures), flush=True)
sys.exit(1 if failures else 0)
PY
}

if [[ "${1:-}" == --bun-outputs-only || "${1:-}" == --bun-output-plans-only ]]; then
    if [[ "$1" == --bun-output-plans-only ]]; then
        test_bun_native_output_selection plans
    else
        test_bun_native_output_selection all
    fi
    exit $?
fi

test_cargo_target_directory_plans() {
    python3 -I - "$PROJECT_ROOT" <<'PY'
import os, pathlib, subprocess, sys, tempfile

root = pathlib.Path(sys.argv[1])
work = pathlib.Path(tempfile.mkdtemp(prefix='dsr-cargo-directory-plans-'))
module = os.environ.get('DSR_TEST_ACT_RUNNER', str(root / 'src/act_runner.sh'))
environment = {key: value for key, value in os.environ.items() if not key.startswith('BASH_FUNC_')}
target = 'x86_64-unknown-linux-gnu'
worker_environment = '\n'.join(['CARGO_BUILD_TARGET=' + target, 'DSR_TARGET_TRIPLE=' + target,
    'PATH=/absent/worker/compiler/path', 'BASH_ENV=' + str(work / 'startup.sh')])
(work / 'startup.sh').write_text('touch ' + str(work / 'startup-ran') + '\n')
driver = 'source "$1" || exit $?; _act_cargo_isolated_output_command "$2" "$3" "$4"'
checks = failures = 0

def check(label, condition):
    global checks, failures
    checks += 1
    failures += not condition
    print(('PASS: ' if condition else 'FAIL: ') + label, flush=True)

def plan(command):
    return subprocess.run(['bash', '-c', driver, 'cargo-directory-plan', module, command,
                           worker_environment, target], env=environment,
                          capture_output=True, text=True, timeout=10)

for label, command, expected in (
        ('relative directory', 'cargo build --target-dir build/output',
         'cargo build --target-dir "$CARGO_TARGET_DIR"'),
        ('absolute attached directory', 'cargo build --release --target-dir=/shared/old',
         'cargo build --release --target-dir="$CARGO_TARGET_DIR"'),
        ('quoted directory and profile', "cargo build --profile ship '--target-dir=old output'",
         'cargo build --profile ship --target-dir="$CARGO_TARGET_DIR"'),
        ('quoted option name', "cargo build '--target-dir' '../old output'",
         'cargo build \'--target-dir\' "$CARGO_TARGET_DIR"'),
        ('single-quoted literal dollar', "cargo build --target-dir '$UNKNOWN_OUTPUT/literal'",
         'cargo build --target-dir "$CARGO_TARGET_DIR"'),
        ('single-quoted literal substitution', "cargo build --target-dir '$(literal)`literal`'",
         'cargo build --target-dir "$CARGO_TARGET_DIR"'),
        ('escaped literal dollar', 'cargo build --target-dir \\$UNKNOWN_OUTPUT/literal',
         'cargo build --target-dir "$CARGO_TARGET_DIR"'),
        ('known private selector', 'cargo build --target-dir "$CARGO_TARGET_DIR"',
         'cargo build --target-dir "$CARGO_TARGET_DIR"'),
        ('quoted literal environment', 'env RUSTFLAGS="-C opt-level=2" cargo +stable build --target-dir out',
         'env RUSTFLAGS="-C opt-level=2" cargo +stable build --target-dir "$CARGO_TARGET_DIR"'),
        ('command wrapper', 'command -- cargo --color never build --target-dir=out',
         'command -- cargo --color never build --target-dir="$CARGO_TARGET_DIR"'),
        ('complete foreground family', 'cargo build --bin app --target-dir one && cargo build --bin helper --target-dir two',
         'cargo build --bin app --target-dir "$CARGO_TARGET_DIR" && cargo build --bin helper --target-dir "$CARGO_TARGET_DIR"'),
        ('xwin Cargo producer', 'cargo xwin build --release --target-dir=out',
         'cargo xwin build --release --target-dir="$CARGO_TARGET_DIR"'),
        ('explicit GNU ABI', 'cargo zigbuild --target=x86_64-unknown-linux-gnu.2.17 --target-dir out',
         'cargo zigbuild --target=x86_64-unknown-linux-gnu.2.17 --target-dir "$CARGO_TARGET_DIR"'),
        ('continued line', 'cargo build \\\n --target-dir out',
         'cargo build --target-dir "$CARGO_TARGET_DIR"'),
):
    result = plan(command)
    check(label + ' retains argv while selecting private output',
          result.returncode == 0 and result.stdout.rstrip('\n') == expected)

for label, command in (
        ('missing directory', 'cargo build --target-dir'),
        ('empty directory', "cargo build --target-dir=''"),
        ('duplicate directories', 'cargo build --target-dir one --target-dir=two'),
        ('dynamic directory', 'cargo build --target-dir "$UNKNOWN_OUTPUT"'),
        ('substitution directory', 'cargo build --target-dir "$(touch ' + str(work / 'substitution-ran') + ')"'),
        ('backtick directory', 'cargo build --target-dir "`touch ' + str(work / 'substitution-ran') + '`"'),
        ('conditional build', 'false && cargo build --target-dir out'),
        ('masked producer', 'cargo build --target-dir out || true'),
        ('output consumer', 'cargo build --target-dir out && cp out/app dist/app'),
        ('later command', 'cargo build --target-dir out; true'),
        ('redirection', 'cargo build --target-dir out > output.log'),
        ('file descriptor redirection', 'cargo build --target-dir out 2>&1'),
        ('input redirection', 'cargo build --target-dir out < input.txt'),
        ('pipeline', 'cargo build --target-dir out | tee output.log'),
        ('cwd change', 'cd project && cargo build --target-dir out'),
        ('environment replacement', 'CARGO_TARGET_DIR=other cargo build --target-dir out'),
        ('Cargo configuration override', 'cargo build --config build.target-dir="other" --target-dir out'),
        ('wrong target', 'cargo build --target aarch64-unknown-linux-gnu --target-dir out'),
        ('wrong target with canonical directory', 'cargo build --target aarch64-unknown-linux-gnu --target-dir "$CARGO_TARGET_DIR"'),
):
    result = plan(command)
    check(label + ' refuses before command execution', result.returncode == 4 and not result.stdout)

for command in ('bash build.sh', 'bash build.sh --target-dir out',
                "sh -c 'cargo build --target-dir out'", 'cargo build --release',
                'cargo rustc -- --cfg=literal_target_dir'):
    result = plan(command)
    check(command + ': existing recipe bytes remain unchanged',
          result.returncode == 0 and result.stdout.rstrip('\n') == command)
check('planning runs neither worker startup files nor command substitutions',
      not (work / 'startup-ran').exists() and not (work / 'substitution-ran').exists())
print('Cargo output-directory planning: %d passed, %d failed' % (checks - failures, failures), flush=True)
sys.exit(1 if failures else 0)
PY
}

if [[ "${1:-}" == --cargo-target-dir-plans-only ]]; then
    test_cargo_target_directory_plans
    exit $?
fi

# Real offline Cargo compilation through the native launcher and collector.
# Host readiness is the only adapter; no compiler, artifact, archive or profile
# selection is mocked. The retained paths permit replay on a baseline module.
test_cargo_native_profile_selection() {
    local dependency
    for dependency in bash python3 git jq yq cargo rustc tar gzip; do
        command -v "$dependency" >/dev/null || {
            printf 'Missing Cargo profile test dependency: %s\n' "$dependency"
            return 3
        }
    done
    python3 -I - "$PROJECT_ROOT" "${1:-profiles}" <<'PY'
import hashlib, json, os, pathlib, shlex, shutil, subprocess, sys, tarfile, tempfile

root = pathlib.Path(sys.argv[1])
mode = sys.argv[2]
work = pathlib.Path(tempfile.mkdtemp(prefix='dsr-cargo-profiles-'))
print('Retained native Cargo profile evidence: ' + str(work), flush=True)
environment = {key: value for key, value in os.environ.items()
               if not key.startswith(('BASH_FUNC_', 'CARGO_')) and key not in
               ('RUSTFLAGS', 'RUSTDOCFLAGS', 'RUSTC', 'RUSTC_WRAPPER', 'RUSTC_WORKSPACE_WRAPPER')}
environment.update(CARGO_HOME=str(work / 'unused-ambient-cargo'), CARGO_NET_OFFLINE='true',
                   RCH_REQUIRE_REMOTE='0', DSR_KEEP_BUILD_STAGES='1', NO_COLOR='1')
compiler = subprocess.run(['rustc', '-vV'], env=environment, check=True,
                          capture_output=True, text=True, timeout=15).stdout
triple = next(line.split(': ', 1)[1] for line in compiler.splitlines() if line.startswith('host: '))
platforms = {'x86_64-unknown-linux-gnu': 'linux/amd64', 'aarch64-unknown-linux-gnu': 'linux/arm64',
             'x86_64-apple-darwin': 'darwin/amd64', 'aarch64-apple-darwin': 'darwin/arm64'}
if triple not in platforms:
    print('Cargo profile fixture requires a supported native Unix host', file=sys.stderr)
    sys.exit(3)
platform = platforms[triple]
if environment.get('DSR_TEST_ACT_RUNNER'):
    # The Cargo observer intentionally refuses linked runtime modules. Replay
    # an original runner with real private copies of its unchanged siblings.
    baseline = work / 'baseline-module/src'
    shutil.copytree(root / 'src', baseline)
    shutil.copytree(root / 'scripts', baseline.parent / 'scripts')
    shutil.copy2(environment['DSR_TEST_ACT_RUNNER'], baseline / 'act_runner.sh')
    environment['DSR_TEST_ACT_RUNNER'] = str(baseline / 'act_runner.sh')
checks = failures = 0

def check(label, condition):
    global checks, failures
    checks += 1
    failures += not condition
    print(('PASS: ' if condition else 'FAIL: ') + label, flush=True)

def write(path, contents):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(contents)

driver = r'''
set -uo pipefail
root=$1; case_root=$2; platform=$3
export DSR_CONFIG_DIR="$case_root/config" DSR_STATE_DIR="$case_root/state" DSR_CACHE_DIR="$case_root/cache"
export ACT_REPOS_DIR="$DSR_CONFIG_DIR/repos.d" DSR_HOSTS_FILE="$DSR_CONFIG_DIR/hosts.yaml"
export ACT_ARTIFACTS_DIR="$case_root/artifacts" ACT_LOGS_DIR="$case_root/logs" DSR_BUILD_TIMEOUT=30
source "$root/src/config.sh" || exit 90
source "${DSR_TEST_ACT_RUNNER:-$root/src/act_runner.sh}" || exit 91
source "$root/src/artifact_naming.sh" || exit 92
host_health_is_ready() { return 0; }
if [[ "${4:-}" == strict ]]; then
    sha=$(git -C "$case_root/source" rev-parse HEAD) || exit 93
    _act_sync_strict_checkout localnative "$case_root/source" "$sha" \
        "$case_root/snapshot/source" source.tar profiles || exit 94
    _act_validate_strict_target_cargo_source_closure profiles "$platform" v1.0.0 localnative \
        "$case_root/snapshot/source" '[]' || exit 95
    act_run_native_build profiles "$platform" v1.0.0 profile-test \
        "$case_root/snapshot/source" "$sha" v1.0.0 localnative
else
    act_run_native_build profiles "$platform" v1.0.0 profile-test '' '' '' localnative
fi
'''

def run_case(name, command, directory, *, declared=None, family=False, refused=False,
             target_directory=None, repeat=False, strict=False):
    case = work / name
    source = case / 'source'
    source.mkdir(parents=True)
    write(source / 'Cargo.toml', '[package]\nname="profiletool"\nversion="1.0.0"\nedition="2021"\n'
          '[profile.ship]\ninherits="release"\nopt-level=0\n')
    write(source / 'Cargo.lock', 'version = 3\n[[package]]\nname = "profiletool"\nversion = "1.0.0"\n')
    write(source / 'src/main.rs', 'fn main() { println!("fresh-profiletool"); }\n')
    if family:
        write(source / 'src/bin/profilehelper.rs', 'fn main() { println!("fresh-profilehelper"); }\n')
    write(source / 'build-profile.sh', 'cargo build --locked --offline --profile ship\n')
    marker = case / 'compiler-dispatched'
    recipe = command
    decoys = {}
    if target_directory is not None:
        selected_directory = case / 'shared-old-output' if target_directory == 'absolute' else source / target_directory
        for binary in (['profiletool', 'profilehelper'] if family else ['profiletool']):
            decoy = selected_directory / triple / directory / binary
            decoy.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(stale_binary, decoy)
            decoys[decoy] = hashlib.sha256(decoy.read_bytes()).hexdigest()
        selector = str(selected_directory) if target_directory == 'absolute' else target_directory
        recipe = command.replace('@OUTPUT@', shlex.quote(selector))
    if mode == 'profiles':
        recipe = 'printf dispatched > ' + shlex.quote(str(marker)) + '; ' + recipe
    env = {'PATH': environment['PATH'], 'CARGO_TARGET_DIR': str(case / 'targets'),
           'CARGO_NET_OFFLINE': 'true'}
    for key in ('RUSTUP_HOME', 'RUSTUP_TOOLCHAIN'):
        if key in environment:
            env[key] = environment[key]
    if mode == 'directories':
        env.update(CARGO_PROFILE_DEV_DEBUG='0', CARGO_PROFILE_RELEASE_DEBUG='0',
                   CARGO_PROFILE_SHIP_DEBUG='0', CARGO_PROFILE_DEV_STRIP='symbols',
                   CARGO_PROFILE_RELEASE_STRIP='symbols', CARGO_PROFILE_SHIP_STRIP='symbols')
    config = dict(tool_name='profiles', repo='fixture/profiles', language='rust',
                  binary_name='profiletool', local_path=str(source), build_cmd=recipe,
                  targets=[platform], act_job_map={platform: None}, hosts={platform: 'localnative'},
                  linux_glibc_floor='native', env=env, archive_format='tar.gz',
                  artifact_naming='${name}-${version}-${os}-${arch}.${ext}',
                  include_files=[], include_extra_files=False, flat_archive=True)
    if declared is not None:
        config['build_profile'] = declared
    if family:
        config['workspace_binaries'] = ['profiletool', 'profilehelper']
    write(case / 'config/repos.d/profiles.yaml', json.dumps(config))
    write(case / 'config/hosts.yaml', json.dumps(dict(schema_version='1.0.0', hosts={
        'localnative': dict(platform=platform, connection='local', concurrency=1,
                            build_root=str(case / 'stages'))})))
    source_bytes = {path.relative_to(source): path.read_bytes() for path in source.rglob('*') if path.is_file()}
    if strict:
        for args in (['init', '-q', '-b', 'main'], ['add', '.'],
                     ['-c', 'user.name=DSR fixture', '-c', 'user.email=fixture@example.invalid',
                      'commit', '-qm', 'Pinned Cargo output fixture'], ['tag', 'v1.0.0']):
            subprocess.run(['git', '-C', str(source)] + args, env=environment,
                           capture_output=True, check=True, timeout=10)
    invocation = ['bash', '-c', driver, 'cargo-profile-test', str(root), str(case), platform,
                  'strict' if strict else 'ordinary']
    result = subprocess.run(invocation,
                            env=environment, capture_output=True, text=True, timeout=45)
    write(case / 'stdout.json', result.stdout)
    write(case / 'stderr.log', result.stderr)
    try:
        receipt = json.loads(result.stdout)
    except ValueError:
        receipt = {}
    if refused:
        check(name + ': invalid output selection refuses before the build program',
              result.returncode == 4 and not marker.exists() and
              not receipt.get('artifact_path') and not receipt.get('artifact_paths') and
              (mode != 'directories' or not (case / 'targets').exists()))
        return
    ok = result.returncode == 0 and receipt.get('status') == 'success'
    check(name + ': native Cargo build and collection succeed', ok)
    paths = receipt.get('artifact_paths', [])
    if not ok or len(paths) != 1:
        check(name + ': selected executable family is complete', False)
        return
    artifact = pathlib.Path(paths[0])
    target = pathlib.Path(receipt['cargo_isolation']['target_dir']) / triple / directory
    names = ['profiletool', 'profilehelper'] if family else ['profiletool']
    executable_bytes = {}
    if family:
        with tarfile.open(artifact) as archive:
            members = {member.name.lstrip('./'): member for member in archive.getmembers() if member.isfile()}
            if set(members) == set(names):
                executable_bytes = {name: archive.extractfile(members[name]).read() for name in names}
    else:
        executable_bytes['profiletool'] = artifact.read_bytes()
    matched = set(executable_bytes) == set(names)
    for binary in names:
        if binary not in executable_bytes or not (target / binary).is_file():
            matched = False
            continue
        matched = matched and hashlib.sha256(executable_bytes[binary]).digest() == \
            hashlib.sha256((target / binary).read_bytes()).digest()
        executable = case / ('run-' + binary)
        executable.write_bytes(executable_bytes[binary])
        executable.chmod(0o700)
        output = subprocess.run([str(executable)], capture_output=True, text=True, timeout=5)
        matched = matched and output.returncode == 0 and output.stdout.strip() == 'fresh-' + binary
    check(name + ': collected bytes equal and execute the actual selected-profile outputs', matched)
    if mode == 'directories':
        check(name + ': original source and previously shared outputs remain unchanged',
              all(path.is_file() and hashlib.sha256(path.read_bytes()).hexdigest() == digest
                  for path, digest in decoys.items()) and
              all((source / path).read_bytes() == contents for path, contents in source_bytes.items()))
        if strict:
            isolated = receipt.get('cargo_isolation', {})
            check(name + ': strict source, compiler and dependency receipts remain admitted',
                  isolated.get('mode') == 'strict-release-snapshot' and
                  isolated.get('toolchain', {}).get('target_triple') == triple and
                  bool(isolated.get('dependency_sources', {}).get('metadata_sha256')) and
                  bool(isolated.get('dependency_cache', {}).get('final')) and
                  all((case / 'snapshot/source' / path).read_bytes() == contents
                      for path, contents in source_bytes.items()))
        if repeat:
            first_artifact = artifact.read_bytes()
            repeated = subprocess.run(invocation, env=environment, capture_output=True, text=True, timeout=45)
            write(case / 'retry.stdout.json', repeated.stdout)
            write(case / 'retry.stderr.log', repeated.stderr)
            try:
                next_receipt = json.loads(repeated.stdout)
            except ValueError:
                next_receipt = {}
            check(name + ': retry owns distinct compiler and collection directories',
                  repeated.returncode == 0 and next_receipt.get('status') == 'success' and
                  next_receipt.get('cargo_isolation', {}).get('target_dir') != receipt['cargo_isolation']['target_dir'] and
                  next_receipt.get('artifact_paths') != paths and artifact.read_bytes() == first_artifact and
                  all(path.is_file() and hashlib.sha256(path.read_bytes()).hexdigest() == digest
                      for path, digest in decoys.items()))

if mode == 'directories':
    write(work / 'stale.rs', 'fn main() { println!("stale-output-must-not-be-collected"); }\n')
    stale_binary = work / 'stale-executable'
    subprocess.run(['rustc', '-C', 'debuginfo=0', '-C', 'strip=symbols', str(work / 'stale.rs'), '-o', str(stale_binary)],
                   env=environment, capture_output=True, check=True, timeout=30)
    run_case('relative-directory', 'cargo build --locked --offline --target-dir @OUTPUT@', 'debug',
             target_directory='old-output', repeat=True)
    run_case('absolute-directory', 'cargo build --locked --offline --release --target-dir=@OUTPUT@', 'release',
             target_directory='absolute')
    run_case('quoted-profile-directory', 'cargo build --locked --offline --profile ship --target-dir @OUTPUT@', 'ship',
             target_directory='old output')
    run_case('complete-directory-family',
             'cargo build --locked --offline --bin profiletool --target-dir @OUTPUT@ && '
             'cargo build --locked --offline --bin profilehelper --target-dir=@OUTPUT@', 'debug',
             target_directory='old-output', family=True)
    run_case('strict-directory-family', 'cargo build --locked --offline --bins --profile ship --target-dir @OUTPUT@',
             'ship', target_directory='absolute', family=True, strict=True)
    run_case('conflicting-directory-target',
             'cargo build --target definitely-wrong-target --target-dir out', '', refused=True)
    run_case('directory-output-consumer',
             'cargo build --target-dir out && cp out/profiletool dist/tool', '', refused=True)
    print('Native Cargo output-directory checks: %d passed, %d failed' % (checks - failures, failures), flush=True)
    sys.exit(1 if failures else 0)

run_case('custom-inherits-release', 'cargo build --locked --offline --profile ship', 'ship')
run_case('built-in-dev', 'cargo build --locked --offline --profile dev', 'debug', declared='dev')
run_case('built-in-bench', 'cargo build --locked --offline --profile bench', 'release', declared='bench')
run_case('implicit-declared-dev', 'cargo build --locked --offline', 'debug', declared='dev')
run_case('implicit-undeclared-family', 'cargo build --locked --offline --bins', 'debug', family=True)
run_case('opaque-declared-ship', 'bash build-profile.sh', 'ship', declared='ship')
run_case('complete-custom-family', 'cargo build --locked --offline --bins --profile=ship', 'ship', family=True)
run_case('mixed-default-dev-family',
         'cargo build --locked --offline --bin profiletool && '
         'cargo build --locked --offline --bin profilehelper --profile dev', 'debug', family=True)
run_case('conflicting-producers',
         'cargo build --profile ship && cargo build --release', '', refused=True)
print('Native Cargo profile checks: %d passed, %d failed' % (checks - failures, failures), flush=True)
sys.exit(1 if failures else 0)
PY
}

if [[ "${1:-}" == --cargo-profiles-only ]]; then
    test_cargo_native_profile_selection
    exit $?
fi

if [[ "${1:-}" == --cargo-target-dirs-only || "${1:-}" == --cargo-target-dir-builds-only ]]; then
    if [[ "$1" == --cargo-target-dirs-only ]]; then
        test_cargo_target_directory_plans || exit $?
    fi
    test_cargo_native_profile_selection directories
    exit $?
fi

# Genuine Go compiler and native backend: the installed-directory decoy must
# never replace the actual command output. Only host health is a fixture; the
# launcher, metadata probes, compiler, executable validation and collection run.
test_go_native_output_selection() {
    local dependency
    for dependency in python3 jq yq go; do
        command -v "$dependency" >/dev/null || { printf 'SKIP: Go output test needs %s\n' "$dependency"; return 3; }
    done
    [[ "$(go version 2>/dev/null)" == 'go version go'* ]] || { printf 'SKIP: real Go compiler unavailable\n'; return 3; }
    python3 -I - "$PROJECT_ROOT" "${1:-outputs}" <<'PY'
import hashlib, json, os, pathlib, shutil, subprocess, sys, tarfile, tempfile

root = pathlib.Path(sys.argv[1])
work = pathlib.Path(tempfile.mkdtemp(prefix='dsr-go-outputs-'))
print('Retained Go output evidence: ' + str(work), flush=True)
environment = {key: value for key, value in os.environ.items() if not key.startswith('BASH_FUNC_')}
# A declared real compiler cache lets repeated baseline/candidate controls use
# the same standard-library cache. Every source and output path stays fresh,
# and the genuine Go commands and their existing deadlines remain unchanged.
environment.update(GOENV='off', GOTOOLCHAIN='local', CGO_ENABLED='0', GOMAXPROCS='2',
                   GOCACHE=os.environ.get('DSR_TEST_GO_CACHE') or str(work / 'go-cache'),
                   GOPROXY='off', GOSUMDB='off', RCH_REQUIRE_REMOTE='0')
environment.pop('GOFLAGS', None)
host_go = json.loads(subprocess.run(['go', 'env', '-json', 'GOHOSTOS', 'GOHOSTARCH'],
                    env=environment, check=True, capture_output=True, text=True, timeout=10).stdout)
host_platform = host_go['GOHOSTOS'] + '/' + host_go['GOHOSTARCH']
environment.update(GOOS=host_go['GOHOSTOS'], GOARCH=host_go['GOHOSTARCH'])
print('Executable Go fixture platform: ' + host_platform, flush=True)
if environment.get('DSR_TEST_ACT_RUNNER'):
    # Retain the complete original module at a normal module-relative location.
    # A line-based function extractor cannot distinguish heredoc closing braces.
    baseline = work / 'baseline-module'
    baseline.mkdir()
    for dependency in (root / 'src').iterdir():
        if dependency.name == 'act_runner.sh':
            shutil.copy2(environment['DSR_TEST_ACT_RUNNER'], baseline / dependency.name)
        else:
            (baseline / dependency.name).symlink_to(dependency.resolve(), target_is_directory=dependency.is_dir())
    environment['DSR_TEST_ACT_RUNNER'] = str(baseline / 'act_runner.sh')
checks = failures = 0

def check(label, ok):
    global checks, failures
    checks += 1; failures += not ok
    print(('PASS: ' if ok else 'FAIL: ') + label, flush=True)

def write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)

def build(source, destination):
    subprocess.run(['go', '-C', str(source), 'build', '-p=1', '-buildvcs=false', '-o', str(destination), '.'],
                   env=environment, check=True, timeout=35, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

stale_source = work / 'stale-source'
write(stale_source / 'go.mod', 'module fixture.invalid/stale\n\ngo 1.21\n')
write(stale_source / 'main.go', 'package main\nfunc main() { println("stale-11") }\n')
stale = work / 'stale'
build(stale_source, stale)
stale_hash = hashlib.sha256(stale.read_bytes()).hexdigest()
driver = r'''
set -uo pipefail
root=$1; case_root=$2; platform=$3
export DSR_CONFIG_DIR="$case_root/config" DSR_STATE_DIR="$case_root/state" DSR_CACHE_DIR="$case_root/cache"
export ACT_REPOS_DIR="$DSR_CONFIG_DIR/repos.d" DSR_HOSTS_FILE="$DSR_CONFIG_DIR/hosts.yaml"
export ACT_ARTIFACTS_DIR="$case_root/artifacts" ACT_LOGS_DIR="$case_root/logs" DSR_BUILD_TIMEOUT=30
source "$root/src/config.sh" || exit 90
source "${DSR_TEST_ACT_RUNNER:-$root/src/act_runner.sh}" || exit 91
source "$root/src/artifact_naming.sh" || exit 92
host_health_is_ready() { return 0; }
if [[ -n ${DSR_TEST_GO_ATTEMPT_UUID:-} ]]; then
    _act_generate_uuid() { printf '%s\n' "$DSR_TEST_GO_ATTEMPT_UUID"; }
fi
if [[ -n ${DSR_TEST_GO_STAGE_ROOT:-} ]]; then
    revision=$(git -C "$case_root/source" rev-parse HEAD) || exit 93
    snapshot="$DSR_TEST_GO_STAGE_ROOT/snapshot/source"
    _act_sync_strict_checkout localnative "$case_root/source" "$revision" "$snapshot" source.tar outputs \
        > "$case_root/source-sync.json" || exit 94
    result=$(act_run_native_build outputs "$platform" v1.0.0 output-test "$snapshot" \
        "$revision" refs/tags/v1.0.0 localnative)
    status=$?
    printf '%s\n' "$result"
    if [[ "$status" == 0 ]]; then
        _act_validate_strict_go_result outputs "$result" "$revision" refs/tags/v1.0.0 "$platform" v1.0.0 \
            > "$case_root/reuse-check.stdout" 2> "$case_root/reuse-check.stderr"
        status=$?
        printf '%s\n' "$status" > "$case_root/reuse-check.status"
    fi
    exit "$status"
fi
act_run_native_build outputs "$platform" v1.0.0 output-test '' '' '' localnative
'''

def run_case(name, command, *, expected=True, platform=host_platform, overrides=None,
             inherited=None, library=False, family=None, preparation=None, predispatch=False,
             recipe=None, omit_binary_name=False, strict=False):
    case = work / name
    source, installed = case / 'source', case / 'installed'
    source.mkdir(parents=True); installed.mkdir()
    write(source / 'go.mod', 'module fixture.invalid/actual/v2\n\ngo 1.21\n')
    write(source / 'main.go', 'package main\nfunc main() { println("fresh-73") }\n')
    if library:
        write(source / 'library/lib.go', 'package library\nconst Value = 73\n')
    for binary in ['tool', 'actual', 'ghost']:
        shutil.copy2(stale, installed / binary)
        shutil.copy2(stale, source / binary)
    (source / 'dist').mkdir()
    if family:
        for binary in family:
            write(source / 'cmd' / binary / 'main.go',
                  'package main\nfunc main() { println("fresh-' + binary + '") }\n')
    recipe_env = {key: environment[key] for key in ('PATH', 'GOCACHE', 'GOTOOLCHAIN', 'GOENV', 'CGO_ENABLED', 'GOMAXPROCS')}
    if 'GOROOT' in environment:
        recipe_env['GOROOT'] = environment['GOROOT']
    recipe_env['GOBIN'] = str(installed)
    if overrides:
        recipe_env.update({key: str(value).replace('@CASE@', str(case)) for key, value in overrides.items()})
    if preparation:
        preparation(case)
    if predispatch:
        # A result with no artifact alone could be an unrelated later failure.
        # This marker proves admission stopped the actual user recipe as well.
        command = 'printf dispatched > .dsr-command-dispatched; ' + command
    config = dict(tool_name='outputs', repo='fixture/outputs', language='go', binary_name='tool',
                  local_path=str(source), targets=[platform], act_job_map={platform: None},
                  hosts={platform: 'localnative'},
                  env=recipe_env, artifact_naming='${name}-${version}-${os}-${arch}.${ext}',
                  archive_format={'linux': 'tar.gz', 'windows': 'zip'}, include_files=[],
                  include_extra_files=False, flat_archive=True)
    if family:
        config['workspace_binaries'] = family
    if command is not None:
        config['build_cmd'] = command.replace('@CASE@', str(case))
    if recipe:
        config.update(recipe)
    if omit_binary_name:
        del config['binary_name']
    write(case / 'config/repos.d/outputs.yaml', json.dumps(config))
    host = dict(platform=host_platform, connection='local', concurrency=1)
    env = dict(environment)
    if strict:
        stage = pathlib.Path(tempfile.mkdtemp(prefix='dsr-go-subdir-stage-',
                             dir=environment.get('DSR_TEST_DISK_ROOT', '/var/tmp')))
        host['build_root'] = str(stage)
        env['DSR_TEST_GO_STAGE_ROOT'] = str(stage)
        write(case / 'stage-root.txt', str(stage))
        write(source / '.gitignore', '/tool\n/actual\n/ghost\n/dist/\n')
        for args in (['init', '-q', '-b', 'main'], ['add', '.'],
                     ['-c', 'user.name=DSR Fixture', '-c', 'user.email=fixture@example.invalid',
                      'commit', '-qm', 'pinned selected module'], ['tag', 'v1.0.0']):
            subprocess.run(['git', '-C', str(source), *args], env=environment, check=True,
                           capture_output=True, timeout=10)
    write(case / 'config/hosts.yaml', json.dumps(dict(schema_version='1.0.0', hosts={'localnative':host})))
    if inherited:
        env.update(inherited)
    before = (source / 'go.mod').read_bytes()
    result = subprocess.run(['bash', '-c', driver, 'go-output-test', str(root), str(case), platform],
                            env=env, capture_output=True, text=True, timeout=45)
    write(case / 'result.json', result.stdout); write(case / 'stderr.log', result.stderr)
    try:
        receipt = json.loads(result.stdout)
    except ValueError:
        receipt = {}
    if expected:
        ok = result.returncode == 0 and receipt.get('status') == 'success'
        artifacts = receipt.get('artifact_paths', [])
        if ok and len(artifacts) == 1:
            artifact = pathlib.Path(artifacts[0])
            if family:
                with tarfile.open(artifact) as archive:
                    members = {member.name.lstrip('./'): member for member in archive.getmembers() if member.isfile()}
                    ok = set(members) == set(family)
                    for binary in family:
                        destination = case / ('extracted-' + binary)
                        destination.write_bytes(archive.extractfile(members[binary]).read()); destination.chmod(0o700)
                        output = subprocess.run([str(destination)], capture_output=True, text=True, timeout=5)
                        ok = ok and output.returncode == 0 and output.stderr.strip() == 'fresh-' + binary
            elif platform.startswith('windows/'):
                ok = artifact.name == 'tool.exe' and artifact.read_bytes()[:2] == b'MZ'
            else:
                output = subprocess.run([str(artifact)], capture_output=True, text=True, timeout=5)
                ok = output.returncode == 0 and output.stderr.strip() == 'fresh-73'
        else:
            ok = False
        check(name + ' collects the actual fresh command output', ok)
    else:
        check(name + ' refuses stale output authority', result.returncode != 0 and not receipt.get('artifact_paths'))
    if predispatch:
        check(name + ' stops before recipe execution',
              not (source / '.dsr-command-dispatched').exists() and 'native_execution' not in receipt)
    check(name + ' preserves source controls', before == (source / 'go.mod').read_bytes())
    return case, receipt

if sys.argv[2] in ('generated', 'subdirs'):
    def program(case, directory, value):
        write(case / 'source' / directory / 'main.go',
              'package main\nfunc main() { println(' + json.dumps(value) + ') }\n')

    def mapped(case):
        program(case, 'cmd/tool', 'wrong conventional primary')
        program(case, 'cmd/agent', 'wrong conventional companion')
        program(case, 'application/cli', 'fresh-tool')
        program(case, 'internal/service', 'fresh-agent')

    def public(case, arguments, expected, diagnostic='Go main_package'):
        config = case / 'config'
        write(config / 'config.yaml', 'schema_version: "1.0.0"\n')
        write(config / 'repos.yaml', '{"tools":{}}\n')
        cli_env = dict(environment, DSR_CONFIG_DIR=str(config),
                       DSR_STATE_DIR=str(case / 'state'), DSR_CACHE_DIR=str(case / 'cache'),
                       DSR_CONFIG_FILE=str(config / 'config.yaml'), DSR_REPOS_FILE=str(config / 'repos.yaml'),
                       DSR_HOSTS_FILE=str(config / 'hosts.yaml'))
        if arguments[0] == 'build':
            git = ['git', '-C', str(case / 'source')]
            for args in (['init', '-q'], ['add', '--', 'go.mod', '*.go'],
                         ['-c', 'user.name=DSR Fixture', '-c', 'user.email=fixture@example.invalid',
                          'commit', '-qm', 'generated Go release family'], ['tag', 'v1.0.0']):
                subprocess.run(git + args, env=cli_env, check=True, capture_output=True, timeout=10)
        result = subprocess.run(['bash', str(root / 'dsr'), '--json', '--dry-run', *arguments],
                                env=cli_env, capture_output=True, text=True, timeout=45)
        write(case / (arguments[0] + '-cli.stdout'), result.stdout)
        write(case / (arguments[0] + '-cli.stderr'), result.stderr)
        try:
            receipt = json.loads(result.stdout)
        except ValueError:
            receipt = {}
        ok = result.returncode == expected
        if arguments[0] == 'config':
            ok = ok and receipt.get('exit_code') == expected and receipt.get('details', {}).get('valid') == (expected == 0)
            if expected == 4:
                ok = ok and 'Invalid generated Go package configuration' in result.stdout
        elif expected == 4:
            ok = ok and diagnostic in result.stderr
        else:
            ok = ok and receipt.get('exit_code') == 0 and receipt.get('details', {}).get('mode') == 'dry_run'
        check(case.name + ' public ' + arguments[0] + ' exit ' + str(expected), ok)

    def nested_module(case, family=None):
        write(case / 'source/main.go', 'package main\nfunc main() { println("wrong-root") }\n')
        write(case / 'source/modules/cli/go.mod', 'module fixture.invalid/selected/v2\n\ngo 1.21\n')
        program(case, 'modules/cli', 'fresh-73')
        for name in family or []:
            program(case, 'cmd/' + name, 'wrong-root-' + name)
            program(case, 'modules/cli/cmd/' + name, 'fresh-' + name)

    case, _ = run_case('generated-module-subdir', None, recipe={'source_subdir':'modules/cli'},
                      preparation=nested_module)
    public(case, ['config', 'validate'], 0)
    run_case('generated-module-root-mapping', None,
             recipe={'source_subdir':'modules/cli', 'main_package':'./modules/cli'},
             preparation=nested_module)
    run_case('generated-module-family', None, family=['tool', 'agent'],
             recipe={'source_subdir':'modules/cli'},
             preparation=lambda case: nested_module(case, ['tool', 'agent']))
    def nested_mapped(case):
        nested_module(case, ['tool', 'agent'])
        program(case, 'modules/cli/app', 'fresh-tool')
        program(case, 'modules/cli/service', 'fresh-agent')
    mapped_subdir_case, _ = run_case('generated-module-mapped-family', None, family=['tool', 'agent'],
             recipe={'source_subdir':'modules/cli', 'main_package':'./modules/cli/app',
                     'workspace_binary_packages':{'agent':'./modules/cli/service'}},
             preparation=nested_mapped)
    public(mapped_subdir_case, ['config', 'validate'], 0)
    strict_case, strict_receipt = run_case('generated-module-strict-snapshot', None, strict=True,
             recipe={'source_subdir':'modules/cli'}, preparation=nested_module)
    check('nested-module strict output retains the pinned compiler policy and passes readmission',
          strict_receipt.get('build_influence_env', {}).get('DSR_GO_ENV_POLICY') == '4' and
          (strict_case / 'reuse-check.status').exists() and
          (strict_case / 'reuse-check.status').read_text().strip() == '0')
    strict_root = pathlib.Path((strict_case / 'stage-root.txt').read_text()) / 'snapshot/source'
    check('nested-module strict compilation preserves the pinned source snapshot',
          (strict_root / 'modules/cli/go.mod').is_file() and
          (strict_root / 'modules/cli/go.mod').read_bytes() ==
          (strict_case / 'source/modules/cli/go.mod').read_bytes() and
          not list(strict_root.rglob('dsr-build-*')) and not (strict_root / '.dsr-go-bin').exists())
    def linked_module(case):
        nested_module(case)
        (case / 'source/modules/linked').symlink_to('cli', target_is_directory=True)
    for strict in (False, True):
        linked_case, linked_receipt = run_case('generated-module-linked-' + str(strict), None,
                strict=strict, expected=False, recipe={'source_subdir':'modules/linked'},
                preparation=linked_module)
        check('linked generated module refuses before native execution, strict=' + str(strict),
              'native_execution' not in linked_receipt)
    windows_case, windows_receipt = run_case('generated-module-windows', None, platform='windows/amd64',
             recipe={'source_subdir':'modules/cli'}, preparation=nested_module)
    if windows_receipt.get('artifact_path'):
        module_info = subprocess.run(['go', 'version', '-m', windows_receipt['artifact_path']],
                                    capture_output=True, text=True, timeout=10)
        check('Windows cross build retains the selected Go module identity', module_info.returncode == 0 and
              '\tpath\tfixture.invalid/selected/v2\n' in module_info.stdout)
    else:
        check('Windows cross build retains the selected Go module identity', False)
    plan_driver = r'''
source "$1/src/config.sh"
source "$1/src/act_runner.sh"
command=$(_act_generated_go_command outputs "$2" windows/amd64 "$(cat "$2")" '' ../.dsr-go-bin) || exit 4
_act_command_output_plan C:/dsr/stage/source '' "$command" windows
'''
    plan_result = subprocess.run(['bash', '-c', plan_driver, 'windows-go-plan', str(root),
                                 str(windows_case / 'config/repos.d/outputs.yaml')],
                                env=environment, capture_output=True, text=True, timeout=15)
    write(windows_case / 'windows-command-plan.json', plan_result.stdout)
    try:
        plan = json.loads(plan_result.stdout)
        operation = plan['operations'][0]
    except (ValueError, KeyError, IndexError):
        plan = {}; operation = {}
    check('Windows CMD plan enters the selected module and keeps output beside the private source tree',
          plan_result.returncode == 0 and plan.get('shell') == 'windows' and
          operation.get('cwd', '').replace('\\', '/') == 'C:/dsr/stage/source/modules/cli' and
          operation.get('output', '').replace('\\', '/') == 'C:/dsr/stage/.dsr-go-bin/tool.exe' and
          operation.get('packages') == ['./'])
    for label, recipe in [
        ('parent', {'source_subdir':'../outside'}),
        ('dot-segment', {'source_subdir':'modules/../cli'}),
        ('git-admin', {'source_subdir':'.git'}),
        ('absolute', {'source_subdir':'/external'}),
        ('shell', {'source_subdir':'modules/cli; false'}),
        ('empty', {'source_subdir':''}),
        ('type', {'source_subdir':False}),
        ('primary-outside', {'source_subdir':'modules/cli', 'main_package':'.'}),
        ('companion-outside', {'source_subdir':'modules/cli',
                              'workspace_binary_packages':{'tool':'./outside'}}),
    ]:
        case, receipt = run_case('generated-subdir-refusal-' + label, None, expected=False, recipe=recipe)
        check(label + ' subdir selection refuses before native execution', 'native_execution' not in receipt)
        if label == 'parent':
            public(case, ['config', 'validate'], 4)
            public(case, ['build', 'outputs', '--version', '1.0.0', '--no-sync'], 4,
                   diagnostic='Go source_subdir')
    explicit_case, _ = run_case('generated-subdir-explicit-command', 'go build -o tool .',
                               recipe={'source_subdir':'../unused'})
    public(explicit_case, ['config', 'validate'], 0)
    source_policy = work / 'source-entry-override.json'
    write(source_policy, json.dumps(dict(language='go', binary_name='tool', source_subdir='project',
                                       source_entry='cmd/app', main_package='.')))
    source_driver = r'''
source "$1/src/config.sh"
source "$1/src/install_gen.sh"
source "$1/src/upgrade_verify.sh"
_install_gen_go_packages "$2" tool go || exit 4
_upgrade_go_providers linux/amd64 gnu tool "$(cat "$2")"
'''
    source_result = subprocess.run(['bash', '-c', source_driver, 'go-source-entry', str(root), str(source_policy)],
                                   env=environment, capture_output=True, text=True, timeout=15)
    try:
        generated, upgraded = [json.loads(line) for line in source_result.stdout.splitlines()]
    except (ValueError, TypeError):
        generated = upgraded = {}
    check('source installer and upgrade verifier retain source_entry precedence over native main_package',
          source_result.returncode == 0 and generated == {'main':'.', 'packages':{}} and
          upgraded.get('providers') == [{'name':'tool', 'paths':['project/cmd/app']}])
    if sys.argv[2] == 'subdirs':
        print(f'Generated Go subdirectories: checks={checks} passed={checks-failures} failed={failures}', flush=True)
        raise SystemExit(bool(failures))

    run_case('generated-root-singleton', None)
    run_case('generated-implicit-tool-name', None, omit_binary_name=True)
    run_case('generated-conventional-family', None, family=['alpha', 'beta'])
    run_case('generated-posix-suffix', None, family=['tool', 'tool.exe'],
             recipe={'workspace_binary_packages': {'tool': './cmd/native', 'tool.exe': './cmd/compat'}},
             preparation=lambda case: (program(case, 'cmd/native', 'fresh-tool'), program(case, 'cmd/compat', 'fresh-tool.exe')))
    def tracked(case):
        write(case / 'source/.dsr-go-bin/tool', 'operator file\n')
        git = ['git', '-C', str(case / 'source')]
        for args in (['init', '-q'], ['add', '.dsr-go-bin/tool', 'go.mod', 'main.go'],
                     ['-c', 'user.name=DSR Fixture', '-c', 'user.email=fixture@example.invalid',
                      'commit', '-qm', 'user-owned output-like path']):
            subprocess.run(git + args, check=True, capture_output=True, timeout=10)
    case, _ = run_case('generated-tracked-output', None, preparation=tracked)
    retry = subprocess.run(['bash', '-c', driver, 'go-output-test', str(root), str(case), host_platform],
                           env=environment, capture_output=True, text=True, timeout=45)
    check('retry executes fresh binary while preserving tracked output-like path',
          retry.returncode == 0 and subprocess.run([json.loads(retry.stdout)['artifact_path']],
          capture_output=True, text=True, timeout=5).stderr.strip() == 'fresh-73' and
          (case / 'source/.dsr-go-bin/tool').read_text() == 'operator file\n' and
          not list((case / 'source').glob('dsr-build-go-*')))
    collision_uuid = 'd7fd363d-7f13-4f83-b8fa-985ce6668a56'
    def linked(case):
        (case / 'operator').mkdir()
        write(case / 'operator/tool', 'untouched\n')
        (case / 'source' / ('dsr-build-go-' + collision_uuid.replace('-', ''))).symlink_to(case / 'operator', target_is_directory=True)
    case, receipt = run_case('generated-exclusive-output', None, expected=False, preparation=linked,
             inherited={'DSR_TEST_GO_ATTEMPT_UUID': collision_uuid})
    check('existing output link and its target survive refusal',
          (case / 'operator/tool').read_text() == 'untouched\n' and
          next((case / 'source').glob('dsr-build-go-*')).is_symlink() and 'native_execution' not in receipt)
    run_case('generated-library-package', None, library=True, recipe={'main_package':'./library'}, expected=False)
    run_case('generated-file-operand', None, recipe={'main_package':'./main.go'}, expected=False)
    mapped_case, _ = run_case('generated-selected-family', None, family=['tool', 'agent'],
             recipe={'workspace_binaries': ['unshipped'], 'workspace_binaries_by_target': {host_platform: ['tool', 'agent']},
                     'main_package': './application/cli', 'workspace_binary_packages': {'agent': './internal/service'}},
             preparation=mapped)
    public(mapped_case, ['config', 'validate'], 0)
    public(mapped_case, ['build', 'outputs', '--version', '1.0.0', '--no-sync'], 0)
    run_case('generated-windows-package', None, platform='windows/amd64',
             recipe={'main_package': './application/win'}, preparation=lambda case: program(case, 'application/win', 'fresh-73'))
    run_case('generated-empty-target-family', None, recipe={
        'workspace_binaries': ['unshipped'], 'workspace_binaries_by_target': {host_platform: []}})
    for label, recipe in [
        ('escaping-package', {'main_package': './../external'}),
        ('package-pattern', {'workspace_binary_packages': {'tool': './cmd/app...'}}),
        ('unselected-name', {'workspace_binary_packages': {'typo': '.'}}),
        ('nonmapping', {'workspace_binary_packages': False}),
    ]:
        case, receipt = run_case('generated-invalid-' + label, None, expected=False, recipe=recipe)
        check(label + ' fails before compiler dispatch', 'native_execution' not in receipt and
              not (case / 'source/.dsr-go-bin').exists())
        if label == 'escaping-package':
            public(case, ['config', 'validate'], 4)
            public(case, ['build', 'outputs', '--version', '1.0.0', '--no-sync'], 4)
    explicit = 'go build -o tool .'
    run_case('generated-explicit-global-recipe', explicit, recipe={'main_package': '../unused'})
    explicit_case, _ = run_case('generated-explicit-platform-recipe', None,
             recipe={'main_package': '../unused', 'cross_compile': {host_platform: {'build_cmd': explicit}}})
    public(explicit_case, ['config', 'validate'], 0)
elif sys.argv[2] == 'chdir':
    def nested(case):
        write(case / 'source/nested/main.go', 'package main\nfunc main() { println("fresh-73") }\n')

    # Put a real, older executable exactly where collection will look if the
    # compiler's shell follows its directory search path to another module.
    write(work / 'ambient/nested/go.mod', 'module fixture.invalid/other\n\ngo 1.21\n')
    write(work / 'ambient/nested/main.go', 'package main\nfunc main() { println("other-module") }\n')
    def nested_with_decoy(case):
        nested(case)
        shutil.copy2(stale, case / 'source/nested/tool')

    run_case('inherited-directory-search', 'cd nested && go build -buildvcs=false -o tool .',
             inherited={'CDPATH': str(work / 'ambient')}, preparation=nested_with_decoy)
    check('ambient module was never built', not (work / 'ambient/nested/tool').exists())
    run_case('configured-directory-search', 'export CDPATH=@CASE@/../ambient; cd nested; unset CDPATH; go build -buildvcs=false -o tool .',
             preparation=nested_with_decoy, expected=False, predispatch=True)
    run_case('explicit-current-directory', 'cd ./nested && go build -buildvcs=false -o tool .',
             overrides={'CDPATH': str(work / 'ambient')}, preparation=nested_with_decoy)
    run_case('local-only-directory-search', 'cd nested && go build -buildvcs=false -o tool .',
             overrides={'CDPATH': ':.::.'}, preparation=nested_with_decoy)

    # Each env process changes its own cwd once. A child command called cd
    # cannot establish the working directory of its parent shell.
    write(work / 'bin/cd', '#!/bin/sh\nexit 0\n')
    (work / 'bin/cd').chmod(0o755)
    for recipe, label in [('env cd nested; go build -buildvcs=false -o tool .', 'child-cd'),
                          ('exec cd nested; go build -buildvcs=false -o tool .', 'replacement-cd'),
                          ('env -C nested -C . go build -buildvcs=false -o tool .', 'repeated-env-chdir')]:
        run_case(label, recipe, preparation=nested_with_decoy,
                 overrides={'PATH': str(work / 'bin') + ':' + environment['PATH']},
                 expected=False, predispatch=True)

    for name, command in [
        ('global-long-chdir', 'go --C=nested build -p=1 -buildvcs=false -o tool .'),
        ('build-inline-chdir', 'go build -C=nested -p=1 -buildvcs=false -o tool .'),
        ('build-split-chdir', 'go build --C nested -p=1 -buildvcs=false -o tool .'),
    ]:
        case, _ = run_case(name, command, preparation=nested)
        compiled = case / 'source/nested/tool'
        fresh = subprocess.run([str(compiled)], capture_output=True, text=True, timeout=5) if compiled.is_file() else None
        check(name + ' compiles fresh nested output and preserves both stale alternatives',
              fresh is not None and fresh.returncode == 0 and fresh.stderr.strip() == 'fresh-73' and
              all(hashlib.sha256((case / directory / 'tool').read_bytes()).hexdigest() == stale_hash
                  for directory in ('source', 'installed')))

    run_case('install-selected-directory', 'go install -C nested -p=1 -buildvcs=false .', preparation=nested)

    def family_decoys(case):
        for name in ('alpha', 'beta'):
            shutil.copy2(stale, case / 'source' / name)

    run_case('chdir-family', 'go build --C=cmd/alpha -o alpha . && go build -C=cmd/beta -o beta .',
             family=['alpha', 'beta'], preparation=family_decoys)
    ownership_driver = 'source "${DSR_TEST_ACT_RUNNER:-$1/src/act_runner.sh}"; _act_go_output_paths "$2" "" "$3" "$4"'
    for name, root_path, command, shell, expected in [
        ('subcommand relative output', '/source', 'go build -C nested -o out .', 'unix', 'in-tree\t/source/nested/out'),
        ('global absolute cwd', '/source', 'go --C /shared build -o out .', 'unix', 'external\t/shared/out'),
        ('subcommand physical parent', '/source', 'go build --C=link/.. -o out .', 'unix', 'external\t*'),
        ('Windows drive selection', 'C:/source', 'go.exe build --C=D:/other -o tool.exe .', 'windows', 'external\td:/other/tool.exe'),
    ]:
        result = subprocess.run(['bash', '-c', ownership_driver, 'chdir-ownership', str(root), root_path, command, shell],
                                env=environment, capture_output=True, text=True, timeout=10)
        check(name + ' reserves the worker output namespace', result.returncode == 0 and result.stdout.strip() == expected)
elif sys.argv[2] == 'paths':
    def linked_source(case):
        physical = case / 'source/physical'
        write(physical / 'go.mod', 'module fixture.invalid/physical\n\ngo 1.21\n')
        write(physical / 'main.go', 'package main\nfunc main() { println("fresh-physical-89") }\n')
        write(physical / 'child/go.mod', 'module fixture.invalid/child\n\ngo 1.21\n')
        write(physical / 'child/main.go', 'package main\nfunc main() { println("fresh-73") }\n')
        (case / 'source/jump').symlink_to('physical/child', target_is_directory=True)

    # The compiler really resolves jump/.. through the symlink. A lexical
    # cleanup instead selects source/tool, which contains the old executable.
    # Require the precise refusal plus a successful fresh compiler output so
    # a failed setup, health check or compiler cannot satisfy the regression.
    for name, command, expected_output, output_name in [
        ('physical-go-cwd', 'go -C jump/.. build -p=1 -buildvcs=false -o tool .', 'fresh-physical-89', 'tool'),
        ('physical-go-default-cwd', 'go -C jump/.. build -p=1 -buildvcs=false .', 'fresh-physical-89', 'physical'),
        ('physical-env-cwd', 'env -C jump/.. go build -p=1 -buildvcs=false -o tool .', 'fresh-physical-89', 'tool'),
        ('physical-cwd-after-logical-cd', 'cd jump && go -C .. build -p=1 -buildvcs=false -o tool .', 'fresh-physical-89', 'tool'),
        ('physical-output-operand', 'go build -p=1 -buildvcs=false -o jump/../tool .', 'fresh-73', 'tool'),
    ]:
        case, receipt = run_case(name, command, expected=False, preparation=linked_source)
        compiled = case / 'source/physical' / output_name
        fresh = subprocess.run([str(compiled)], capture_output=True, text=True, timeout=5) if compiled.is_file() else None
        check(name + ' really compiled the physical destination', fresh is not None and
              fresh.returncode == 0 and fresh.stderr.strip() == expected_output)
        check(name + ' reports worker path identity divergence',
              'physical Go path changes identity when normalized' in (case / 'stderr.log').read_text())

    # Logical shell cd retains the shell's path semantics. Ordinary parent
    # traversals without a divergent symlink and symlink-only selectors also
    # keep working; the fix does not ban these useful recipe forms.
    run_case('logical-shell-cwd', 'cd jump/.. && go build -p=1 -buildvcs=false -o tool .',
             preparation=linked_source)
    run_case('ordinary-go-parent', 'go -C dist/.. build -p=1 -buildvcs=false -o tool .')
    run_case('ordinary-env-parent', 'env -C dist/.. go build -p=1 -buildvcs=false -o tool .')
    run_case('ordinary-output-parent', 'go build -p=1 -buildvcs=false -o dist/../tool .')
    run_case('symlink-without-parent', 'go -C jump build -p=1 -buildvcs=false -o tool .',
             preparation=linked_source)

    path_driver = 'source "${DSR_TEST_ACT_RUNNER:-$1/src/act_runner.sh}"; _act_go_output_paths "$2" "" "$3" unix'
    source_root = '/worker/source'
    for name, command, expected in [
        ('physical Go cwd', 'go -C jump/.. build -o tool .', 'external\t*'),
        ('physical env cwd', 'env -C jump/.. go build -o tool .', 'external\t*'),
        ('physical cwd after logical cd', 'cd jump && go -C .. build -o tool .', 'external\t*'),
        ('physical output operand', 'go build -o jump/../tool .', 'external\t*'),
        ('unobserved parent without symlink', 'go -C dist/.. build -o tool .', 'external\t*'),
        ('logical shell cwd', 'cd jump/.. && go build -o tool .', 'in-tree\t/worker/source/tool'),
        ('ordinary relative output', 'go build -o dist/tool .', 'in-tree\t/worker/source/dist/tool'),
    ]:
        result = subprocess.run(['bash', '-c', path_driver, 'go-paths', str(root), source_root, command],
                                env=environment, capture_output=True, text=True, timeout=10)
        check(name + ' retains conservative scheduler ownership',
              result.returncode == 0 and result.stdout.strip() == expected)
elif sys.argv[2] == 'context':
    # The positive combines ordinary separators, an optional stateless marker,
    # literal expansion-looking text, and a final complete-family conjunction.
    run_case('foreground-context',
             'printf "%s" \'${GOFLAGS:=-n}\' >/dev/null; false && printf optional; mkdir -p dist && '
             'go build -p=1 -buildvcs=false -o dist/alpha ./cmd/alpha && go build -p=1 -buildvcs=false -o dist/beta ./cmd/beta',
             overrides={'GOFLAGS': ''}, family=['alpha', 'beta'])
    run_case('terminal-failure', 'go build -p=1 -buildvcs=false -o tool . && false', expected=False)
    run_case('masked-failed-predicate', 'false && go build -p=1 -buildvcs=false -o tool .; true',
             expected=False, predispatch=True)
    run_case('masked-family-producer',
             'false && go build -p=1 -buildvcs=false -o dist/alpha ./cmd/alpha; go build -p=1 -buildvcs=false -o dist/beta ./cmd/beta',
             family=['alpha', 'beta'], expected=False, predispatch=True,
             preparation=lambda case: shutil.copy2(stale, case / 'source/dist/alpha'))
    run_case('skipped-directory-change', 'false && cd dist; go build -p=1 -buildvcs=false -o tool .',
             expected=False, predispatch=True,
             preparation=lambda case: shutil.copy2(stale, case / 'source/dist/tool'))
    run_case('marker-word-mutation', 'printf "%s" "${GOFLAGS:=-n}" >/dev/null; go build -p=1 -buildvcs=false -o tool .',
             overrides={'GOFLAGS': ''}, expected=False, predispatch=True)
    run_case('redirection-word-mutation', 'printf marker > "${GOFLAGS:=-n}"; go build -p=1 -buildvcs=false -o tool .',
             overrides={'GOFLAGS': ''}, expected=False, predispatch=True)

    # These are coordinator admission checks, not native CMD execution claims.
    # CMD builtins are case-insensitive and sequential commands have no
    # equivalent of the Unix worker's errexit guarantee.
    planner_driver = 'source "${DSR_TEST_ACT_RUNNER:-$1/src/act_runner.sh}"; _act_go_output_plan "$2" GOFLAGS= "$3" "$4"'
    expected_paths = {
        'CMD explicit drive change': ('D:/other', 'D:/other/tool.exe'),
        'CMD rooted directory change': ('C:/other', 'C:/other/tool.exe'),
        'CMD rooted output': ('C:/source', 'C:/outputs/tool.exe'),
    }
    for name, command, shell, accepted in [
        ('Unix multiline conjunction', 'mkdir -p dist &&\ngo build -o dist/tool .\n', 'unix', True),
        ('Unix standalone producers', 'go build -o alpha .; go build -o beta .', 'unix', True),
        ('Unix skipped export', 'false && export GOBIN=/tmp/stale; go install .', 'unix', False),
        ('Unix skipped unset', 'false && unset GOFLAGS; go build -o tool .', 'unix', False),
        ('Unix arithmetic marker', 'printf "%s" "$((GOFLAGS=1))"; go build -o tool .', 'unix', False),
        ('CMD final conjunction', 'mkdir dist && go build -o dist/tool.exe .', 'windows', True),
        ('CMD stateless prefix', 'ver & go build -o tool.exe .', 'windows', True),
        ('CMD uppercase compiler', 'GO.EXE build -o tool.exe .', 'windows', True),
        ('CMD uppercase compiler mutation', 'SET GOFLAGS=-n && GO.EXE build -o tool.exe .', 'windows', False),
        ('CMD echo-suppressed compiler', '@GO.EXE build -o tool.exe .', 'windows', True),
        ('CMD echo-suppressed mutation', '@SET GOFLAGS=-n && GO.EXE build -o tool.exe .', 'windows', False),
        ('CMD uppercase wrapped compiler', 'cmd /c "GO build -o tool.exe ."', 'windows', False),
        ('CMD opaque uppercase wrapper', 'wrapper GO.EXE build -o tool.exe .', 'windows', False),
        ('CMD implicit drive change', 'cd D:/other && go build -o tool.exe .', 'windows', False),
        ('CMD explicit drive change', 'CD /D D:/other && go build -o tool.exe .', 'windows', True),
        ('CMD rooted directory change', 'CD /D /other && go build -o tool.exe .', 'windows', True),
        ('CMD rooted output', 'go build -o /outputs/tool.exe .', 'windows', True),
        ('CMD implicit parent directory change', 'cd.. && go build -o tool.exe .', 'windows', False),
        ('CMD uppercase environment mutation', 'SET GOFLAGS=-n && go build -o tool.exe .', 'windows', False),
        ('CMD uppercase early exit', 'EXIT 0 & go build -o tool.exe .', 'windows', False),
        ('CMD masked producer', 'go build -o tool.exe . & echo done', 'windows', False),
        ('CMD newline-masked producer', 'go build -o tool.exe .\necho done', 'windows', False),
        ('CMD batch context mutation', 'call setup.cmd && go build -o tool.exe .', 'windows', False),
        ('CMD implicit batch context mutation', 'setup.cmd && go build -o tool.exe .', 'windows', False),
    ]:
        source_root = 'C:/source' if shell == 'windows' else '/tmp/source'
        result = subprocess.run(['bash', '-c', planner_driver, 'go-planner', str(root), source_root, command, shell],
                                env=environment, capture_output=True, text=True, timeout=10)
        planned = json.loads(result.stdout) if result.returncode == 0 else None
        path_matches = (name not in expected_paths or isinstance(planned, dict) and
                        bool(planned.get('operations')) and
                        (planned['operations'][0]['cwd'], planned['operations'][0]['output']) == expected_paths[name])
        check(name + (' remains admitted' if accepted else ' is refused before dispatch'),
              (result.returncode == 0 and isinstance(planned, dict) and bool(planned.get('operations')) and path_matches)
              if accepted else result.returncode != 0 and not result.stdout)
else:
    # Use the shipped recipe verbatim. Its registry entry is named outputs,
    # while the configured executable and Go package directory are named tool.
    template = subprocess.check_output(['yq', '-r', '.build_cmd',
                                        str(root / 'config/repos.d/_template_go.yaml')], text=True).strip()
    run_case('shipped-go-template', template,
             preparation=lambda case: write(case / 'source/cmd/tool/main.go',
                                            'package main\nfunc main() { println("fresh-73") }\n'))
    case, _ = run_case('explicit-file', 'go build -p=1 -buildvcs=false -o tool .')
    check('go build leaves old GOBIN executable untouched', hashlib.sha256((case / 'installed/tool').read_bytes()).hexdigest() == stale_hash)
    run_case('explicit-alias', 'go build -p=1 -buildvcs=false -o chosen-name .')
    run_case('existing-directory', 'go build -p=1 -buildvcs=false -o dist .')
    run_case('default-module-name', 'go build -p=1 -buildvcs=false .')
    run_case('install-target', 'go install -p=1 -buildvcs=false .')
    run_case('reviewed-goflags-directory', 'go build -p=1 -buildvcs=false .', overrides={'GOFLAGS': '-o=dist'})
    run_case('command-overrides-goflags', 'go build -p=1 -buildvcs=false -o tool .', overrides={'GOFLAGS': '-o=dist'})
    run_case('compile-only-decoy', 'go build -p=1 -buildvcs=false ./...', library=True, expected=False)
    run_case('compile-only-then-producer', 'go build -p=1 -buildvcs=false ./... && go build -p=1 -buildvcs=false -o chosen-name .', library=True)
    run_case('ambient-no-build', 'go build -p=1 -buildvcs=false -o tool .', inherited={'GOFLAGS': '-n'}, expected=False)
    run_case('persisted-output', 'go build -p=1 -buildvcs=false .', expected=False,
             overrides={'GOENV': '@CASE@/go-env'},
             preparation=lambda case: write(case / 'go-env', 'GOFLAGS=-o=elsewhere\n'))
    run_case('workspace-chain', 'go build -p=1 -buildvcs=false -o dist/alpha ./cmd/alpha && go build -p=1 -buildvcs=false -o dist/beta ./cmd/beta', family=['alpha', 'beta'])
    run_case('unix-windows-explicit-no-suffix', 'go build -p=1 -buildvcs=false -o chosen-name .', platform='windows/amd64')
    for name, command in [
        ('exit-before-build', 'exit 0; go build -o tool .'),
        ('mutating-go-env', 'go env -w GOFLAGS=-n; go build -o tool .; go env -u GOFLAGS'),
        ('conditional-output', 'if true; then go build -o tool .; fi'),
        ('prefix-expansion', 'GOBIN=@CASE@/source go build -o "$GOBIN/tool" .'),
        ('prefix-cd-expansion', 'GOBIN=@CASE@/source cd "$GOBIN"; go build -o tool .'),
        ('unexported-selector', 'GOBIN=@CASE@/source; go install .'),
        ('declared-selector', 'declare -x GOFLAGS=-n; go build -o tool .'),
    ]:
        case, receipt = run_case(name, command, expected=False)
        check(name + ' refuses before compiler dispatch', 'native_execution' not in receipt)

print(f'Go native outputs: checks={checks} passed={checks-failures} failed={failures}', flush=True)
raise SystemExit(bool(failures))
PY
}

if [[ "${1:-}" == --go-outputs-only ]]; then
    test_go_native_output_selection
    exit $?
fi
if [[ "${1:-}" == --generated-go-only ]]; then
    test_go_native_output_selection generated
    exit $?
fi
if [[ "${1:-}" == --generated-go-subdirs-only ]]; then
    test_go_native_output_selection subdirs
    exit $?
fi
if [[ "${1:-}" == --go-command-context-only ]]; then
    test_go_native_output_selection context
    exit $?
fi
if [[ "${1:-}" == --go-paths-only ]]; then
    test_go_native_output_selection paths
    exit $?
fi
if [[ "${1:-}" == --go-chdir-only ]]; then
    test_go_native_output_selection chdir
    exit $?
fi

# A checksum can run for minutes after a successful transfer. Interrupt it
# after it prints a correct digest, on either side of closing the held file.
test_native_artifact_verification() {
    python3 -I - "${DSR_TEST_ACT_RUNNER:-$SRC_DIR/act_runner.sh}" <<'PY'
import hashlib, json, os, subprocess, sys, tempfile
from pathlib import Path

work = Path(tempfile.mkdtemp(prefix='dsr-collection-verification-'))
print('Retained collection verification evidence: ' + str(work), flush=True)
source = work / 'producer'
source.write_bytes(bytes(range(256)) * 256)
checksum = work / 'sha256sum'
checksum.write_text(r'''#!/usr/bin/env python3
import hashlib, os, signal, sys
from pathlib import Path
digest = hashlib.sha256(sys.stdin.buffer.read()).hexdigest()
print(digest + '  -', flush=True)
trace = Path(os.environ['TRACE'])
with trace.open('a') as file:
    file.write(digest + '\n')
if len(trace.read_text().splitlines()) == int(os.environ['STOP_AT']):
    outcome = os.environ['OUTCOME']
    if outcome.startswith('SIG'):
        number = getattr(signal, outcome)
        signal.signal(number, signal.SIG_DFL)
        os.kill(os.getpid(), number)
    sys.exit(int(outcome))
''')
checksum.chmod(0o700)
driver = r'''
source "$1" || exit 91
_act_collect_stream_exclusive "$2" 600 --transport-status _act_stream_local_file "$3"
'''
digest = hashlib.sha256(source.read_bytes()).hexdigest()
count = 0
for stop in (1, 2):
    for outcome, expected in (('SIGINT', 130), ('SIGTERM', 143), ('73', 4), ('137', 4), ('0', 0)):
        label = f'hash-{stop}-{outcome}'
        dest, trace = work / label, work / (label + '.trace')
        env = dict(os.environ, PATH=str(work) + os.pathsep + os.environ['PATH'],
                   TRACE=str(trace), STOP_AT=str(stop), OUTCOME=outcome)
        run = subprocess.run(['bash', '-c', driver, '_', sys.argv[1], dest, source],
                             env=env, capture_output=True, timeout=10)
        assert dest.read_bytes() == source.read_bytes(), label
        assert trace.read_text().splitlines() == [digest] * (stop if expected else 2), label
        assert run.returncode == expected, (label, run.returncode, expected, run.stderr)
        if expected:
            assert run.stdout == b'', label
        else:
            assert json.loads(run.stdout)['sha256'] == digest, label
        count += 1
print(f'Native artifact verification: {count} passed')
PY
}

if [[ "${1:-}" == --artifact-verification-only || "${1:-}" == --artifact-cancellation-only ]]; then
    test_native_artifact_verification || exit $?
    [[ "$1" != --artifact-verification-only ]] || exit 0
fi

# Run real native collection and external SSH/SCP processes under the existing
# transfer budget. Host readiness and compiler execution are controlled; the
# collector, destination custody, process supervisor and result JSON are real.
test_native_artifact_transfer_deadline() {
    local dependency
    for dependency in bash python3 jq yq git gzip iconv base64 ps; do
        command -v "$dependency" >/dev/null || { printf 'Missing test dependency: %s\n' "$dependency" >&2; return 3; }
    done
    python3 -I - "$PROJECT_ROOT" "${1:-deadline}" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import signal
import stat
import subprocess
import sys
import tempfile
import time
import zipfile

root = Path(sys.argv[1])
module = Path(os.environ.get('DSR_TEST_ACT_RUNNER', str(root / 'src/act_runner.sh'))).resolve()
work = Path(tempfile.mkdtemp(prefix='dsr-native-artifact-transfer-'))
print('Retained native artifact transfer evidence: ' + str(work), flush=True)
cancellation_only = sys.argv[2] == 'cancellation'
checks = failures = 0


def check(label, condition):
    global checks, failures
    checks += 1
    failures += not condition
    print(('PASS: ' if condition else 'FAIL: ') + label, flush=True)


def fingerprint(path):
    path = Path(path)
    info = path.stat()
    return (info.st_dev, info.st_ino, stat.S_IMODE(info.st_mode), info.st_size,
            hashlib.sha256(path.read_bytes()).hexdigest())


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    if Path('/proc/self/stat').is_file():
        try:
            state = (Path('/proc') / str(pid) / 'stat').read_text().rsplit(') ', 1)[1].split()[0]
        except FileNotFoundError:
            return False
        return state not in ('Z', 'X')
    state = subprocess.run(['ps', '-o', 'stat=', '-p', str(pid)],
                           capture_output=True, text=True, timeout=2).stdout.strip()
    return bool(state) and not state.startswith('Z')


bin_dir = work / 'bin'
bin_dir.mkdir()
transport = r'''#!/usr/bin/env python3
import base64, hashlib, json, os, re, shlex, signal, subprocess, sys, time
from pathlib import Path
case = Path(os.environ['DSR_COLLECTION_CASE'])
kind = Path(sys.argv[0]).name
if kind == 'scp':
    source, destination = sys.argv[-2:]
    if ':' in destination:
        # Both the compiler and its output observer now have staged scripts.
        # Bind each simulated invocation to what SCP actually transferred.
        script = Path(source).read_bytes()
        (case / hashlib.sha256(script).hexdigest()).write_bytes(script)
        raise SystemExit(0)
    name = source.rsplit('/', 1)[-1]
else:
    command = sys.argv[-1]
    if '-EncodedCommand ' in command:
        decoded = base64.b64decode(command.rsplit(' ', 1)[-1]).decode('utf-16-le')
        match = re.search(r"OpenRead\('((?:[^']|'')*)'\)", decoded)
        if not match:
            raise SystemExit('unexpected Windows stream command')
        source = match.group(1).replace("''", "'")
    else:
        arguments = shlex.split(command)
        if arguments[:2] != ['cat', '--'] or len(arguments) != 3:
            raise SystemExit('unexpected Unix stream command')
        source = arguments[-1]
    name = source.rsplit('/', 1)[-1]
    destination = os.environ['DSR_COLLECTION_DESTINATION']
payload_path = Path(os.environ['DSR_COLLECTION_INPUTS']) / name
record = dict(kind=kind, pid=os.getpid(), pgid=os.getpgrp(), source=source,
              destination=destination, name=name, child=None, started=time.monotonic(),
              stdin_bytes=len(sys.stdin.buffer.read()), arguments=sys.argv[1:])
mode = os.environ['DSR_COLLECTION_MODE'] if name == os.environ['DSR_COLLECTION_FAULT'] else 'success'
if not payload_path.is_file():
    record['missing'] = True
else:
    payload = payload_path.read_bytes()
    record.update(bytes=len(payload), sha256=hashlib.sha256(payload).hexdigest())
    data = payload[:97] if mode in ('fail', 'stall') or mode.startswith('signal:') else payload
    if kind == 'scp':
        Path(destination).write_bytes(data)
    else:
        sys.stdout.buffer.write(data)
        sys.stdout.buffer.flush()
    if mode == 'stall':
        ready = case / (name + '.child-ready')
        child = subprocess.Popen([sys.executable, '-c',
            'import os, signal, sys, time; from pathlib import Path; '
            'signal.signal(signal.SIGTERM, signal.SIG_IGN); '
            'Path(sys.argv[1]).write_text(str(os.getpid())); time.sleep(30)', str(ready)],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        until = time.monotonic() + 2
        while not ready.exists() and time.monotonic() < until:
            time.sleep(0.01)
        if not ready.exists():
            raise SystemExit('fixture child failed to start')
        record['child'] = child.pid
with (case / 'transfers.jsonl').open('a') as stream:
    stream.write(json.dumps(record) + '\n')
print('controlled transfer diagnostic: ' + name, file=sys.stderr, flush=True)
if mode == 'stall' and not record.get('missing'):
    time.sleep(30)
if mode.startswith('signal:') and not record.get('missing'):
    import resource
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    number = int(mode.split(':', 1)[1])
    signal.signal(number, signal.SIG_DFL)
    os.kill(os.getpid(), number)
    raise SystemExit(94)
if mode.startswith('exit:') and not record.get('missing'):
    raise SystemExit(int(mode.split(':', 1)[1]))
raise SystemExit(23 if mode == 'fail' or record.get('missing') else 0)
'''
for name in ('ssh', 'scp'):
    (bin_dir / name).write_text(transport)
    (bin_dir / name).chmod(0o700)

driver = work / 'driver.bash'
driver.write_text(r'''#!/usr/bin/env bash
set -uo pipefail
source "$DSR_COLLECTION_PROJECT/src/config.sh" || exit $?
source "$DSR_COLLECTION_MODULE" || exit $?
host_health_is_ready() { return 0; }
_act_is_windows_host() { return 0; }
_act_is_local_host() { return 1; }
_act_get_ssh_destination() { printf 'fixture-windows\n'; }
_act_windows_storage_config() { return 1; }
_act_ssh_exec() {
    local decoded launcher
    decoded=$(_act_windows_command_script "$2") || return 94
    if [[ "$decoded" == *'Launcher digest mismatch'* ]]; then
        [[ "$decoded" =~ [0-9a-f]{64} ]] || return 95
        launcher="$DSR_COLLECTION_CASE/${BASH_REMATCH[0]}"
        [[ -f "$launcher" ]] || return 96
        if grep -Fq 'Get-GoSourceControls' "$launcher"; then
            [[ -f "$DSR_COLLECTION_CASE/build-events" ]] || return 97
            jq -nc --argjson n "$DSR_COLLECTION_OUTPUT_COUNT" \
                '[range($n) | {directory:false,packages:""}]'
            return
        fi
        printf 'completed compiler\n' >> "$DSR_COLLECTION_CASE/build-events"
        printf 'controlled compiler completed\n'
    fi
    return 0
}
_ACT_SYNC_TIMEOUT=1
_ACT_SSH_TIMEOUT=1
_ACT_BUILD_TIMEOUT=1
case "$1" in
    unix)
        _act_collect_stream_exclusive "$DSR_COLLECTION_DESTINATION" 600 \
            _act_stream_remote_unix_file fixture-unix /fixture/payload.bin
        ;;
    windows)
        _act_collect_stream_exclusive "$DSR_COLLECTION_DESTINATION" 600 \
            _act_stream_remote_windows_file fixture-windows C:/fixture/payload.bin
        ;;
    ordinary)
        act_run_native_build collect windows/amd64 1.0.0 \
            44444444-4444-4444-8444-444444444444 '' '' '' fixture
        ;;
    strict)
        act_run_native_build collect windows/amd64 1.0.0 \
            44444444-4444-4444-8444-444444444444 C:/fixture/release/source \
            "$DSR_COLLECTION_SHA" v1.0.0 fixture
        ;;
    *) exit 94 ;;
esac
''')
config = work / 'config'
(config / 'repos.d').mkdir(parents=True)
source = work / 'source'
source.mkdir()
(source / 'main.ts').write_text('console.log("collection fixture");\n')
subprocess.run(['git', '-C', str(source), 'init', '-q', '-b', 'main'], check=True)
subprocess.run(['git', '-C', str(source), 'add', 'main.ts'], check=True)
subprocess.run(['git', '-C', str(source), '-c', 'user.name=DSR fixture',
    '-c', 'user.email=fixture@example.invalid', '-c', 'commit.gpgsign=false',
    'commit', '-qm', 'Native transfer fixture'], check=True)
sha = subprocess.check_output(['git', '-C', str(source), 'rev-parse', 'HEAD']).decode().strip()
(config / 'hosts.yaml').write_text(json.dumps({'hosts': {'fixture': {
    'platform': 'windows/amd64', 'connection': 'ssh', 'ssh_host': 'fixture-windows'}}}))
inputs = work / 'inputs'
inputs.mkdir()
payload = bytes(range(256)) * 64
(inputs / 'payload.bin').write_bytes(payload)
# A PE executable must carry IMAGE_FILE_EXECUTABLE_IMAGE in its COFF flags.
header = b'MZ' + b'\0' * 58 + b'\x40\0\0\0PE\0\0\x64\x86' + b'\0' * 16 + b'\x02\0\x0b\x02' + b'\0' * 6
(inputs / 'collect.exe').write_bytes(header + payload)
(inputs / 'NOTICE').write_bytes(b'retained archive member\n' * 10)
(inputs / 'metadata.json').write_text(json.dumps({'source': sha, 'value': 'retained companion'}))
environment = dict(os.environ, PATH=str(bin_dir) + os.pathsep + os.environ['PATH'],
    DSR_COLLECTION_MODULE=str(module), DSR_COLLECTION_PROJECT=str(root),
    DSR_COLLECTION_INPUTS=str(inputs), DSR_COLLECTION_SHA=sha,
    DSR_CONFIG_DIR=str(config), DSR_HOSTS_FILE=str(config / 'hosts.yaml'),
    ACT_REPOS_DIR=str(config / 'repos.d'), ACT_ARTIFACTS_DIR=str(work / 'artifacts'),
    ACT_LOGS_DIR=str(work / 'logs'), RCH_REQUIRE_REMOTE='0', NO_COLOR='1')


def invoke(label, operation, mode='success', fault='payload.bin', family=False, destination=None,
           siblings=False):
    case = work / label
    case.mkdir()
    recipe = {'tool_name': 'collect', 'language': 'bun', 'repo': 'owner/collect',
        'local_path': str(source), 'binary_name': 'collect',
        'build_cmd': 'bun build --compile ./main.ts --outfile collect.exe',
        'host_paths': {'fixture': 'C:/fixture/source'}, 'targets': ['windows/amd64']}
    if fault == 'collect' or sys.argv[2] == 'disconnect':
        # A literal Bun --outfile must never fall back to a different file.
        # Use a conventional output recipe to exercise the bare-name retry.
        recipe.update(language='python', build_cmd='python -m PyInstaller --onefile collect.py')
    elif siblings:
        for name in ('collect-worker', 'collect-last'):
            recipe['build_cmd'] += ' && bun build --compile ./main.ts --outfile ' + name + '.exe'
    if family:
        recipe.update(workspace_binaries=['collect', 'collect-worker', 'collect-last'] if siblings else ['collect'],
            archive_format='zip',
            workspace_archive_files={'windows/amd64': [{'name': 'NOTICE', 'executable': False}]},
            workspace_additional_artifacts={'windows/amd64': [{'name': 'metadata.json', 'format': 'json'}]})
    (config / 'repos.d/collect.yaml').write_text(json.dumps(recipe))
    target = Path(destination) if destination else case / 'payload.bin'
    env = dict(environment, DSR_COLLECTION_CASE=str(case), DSR_COLLECTION_MODE=mode,
               DSR_COLLECTION_OUTPUT_COUNT='3' if siblings else '1',
               DSR_COLLECTION_FAULT=fault, DSR_COLLECTION_DESTINATION=str(target))
    outer = False
    with (case / 'stdout').open('wb') as output, (case / 'stderr').open('wb') as error:
        process = subprocess.Popen(['bash', str(driver), operation], env=env,
            stdin=subprocess.PIPE, stdout=output, stderr=error, start_new_session=True)
        process.stdin.write(b'caller input must not reach artifact transfers\n')
        process.stdin.close()
        try:
            status = process.wait(timeout=12)
        except subprocess.TimeoutExpired:
            outer = True
            os.killpg(process.pid, signal.SIGTERM)
            try:
                status = process.wait(timeout=1)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                status = process.wait(timeout=2)
    finished = time.monotonic()
    records = [json.loads(line) for line in (case / 'transfers.jsonl').read_text().splitlines()] \
        if (case / 'transfers.jsonl').exists() else []
    live = [pid for row in records for pid in (row['pid'], row.get('child')) if pid and alive(pid)]
    # Observe first; then retire only fixture-owned groups after a failed gate.
    for row in records:
        members = [pid for pid in (row['pid'], row.get('child')) if pid in live and alive(pid)]
        if members and row['pgid'] > 1 and row['pgid'] != os.getpgrp():
            if any(os.getpgid(pid) == row['pgid'] for pid in members):
                os.killpg(row['pgid'], signal.SIGKILL)
    try:
        result = json.loads((case / 'stdout').read_text())
    except (ValueError, UnicodeError):
        result = {}
    return case, target, status, outer, finished, records, live, result


def stalled(label, operation, fault, family=False):
    result = invoke(label, operation, 'stall', fault, family)
    case, target, status, outer, finished, records, live, receipt = result
    faults = [row for row in records if row['name'] == fault and not row.get('missing')]
    check(label + ': real external transfer reaches the stalled producer',
          len(faults) == 1 and bool(faults[0].get('child')))
    check(label + ': one-second transfer budget returns before the independent failsafe',
          not outer and bool(faults) and finished - faults[0]['started'] < 8)
    check(label + ': owned process group drains the termination-resistant child', bool(faults) and not live)
    if operation in ('unix', 'windows'):
        check(label + ': partial bytes remain private and have no success receipt',
              status == 7 and not receipt and target.is_file() and target.read_bytes() == payload[:97])
    else:
        check(label + ': native result refuses partial output after a completed compiler',
              status == 7 and receipt.get('status') == 'failed' and not receipt.get('artifact_paths') and
              not receipt.get('additional_artifacts') and
              receipt.get('native_execution', {}).get('command_exit_code') == 0 and
              (case / 'build-events').read_text().splitlines() == ['completed compiler']
              if (case / 'build-events').exists() else False)
    return result


if sys.argv[2] == 'disconnect':
    # This alternate path holds a valid, different executable. Losing SSH
    # while reading the requested file must not select this stale output.
    primary = (inputs / 'collect.exe').read_bytes()
    (inputs / 'collect').write_bytes(primary + b'old build')
    for operation in ('ordinary', 'strict'):
        for code, fault, expected in (
            (255, 'collect.exe', ['collect.exe']),
            (124, 'collect.exe', ['collect.exe']),
            (125, 'NOTICE', ['collect.exe', 'NOTICE']),
            (137, 'metadata.json', ['collect.exe', 'NOTICE', 'metadata.json']),
        ):
            label = operation + '-disconnect-' + str(code)
            case, _, status, outer, _, records, live, receipt = invoke(
                label, operation, 'exit:' + str(code), fault, True)
            check(label + ': no alternate or later transfer after the failure',
                  not outer and not live and [row['name'] for row in records] == expected)
            check(label + ': failed target has no artifact authority',
                  status == 7 and receipt.get('status') == 'failed' and
                  receipt.get('exit_code') == 7 and receipt.get('artifact_paths') == [] and
                  receipt.get('additional_artifacts') == [] and receipt.get('artifact_path') == '')
            check(label + ': transfer and successful compiler observations are distinct',
                  receipt.get('stage') == 'artifact_collection' and
                  receipt.get('transport_exit_code') == code and
                  receipt.get('native_execution', {}).get('command_exit_code') == 0)
        # A file-level failure can still recover the legitimate bare name.
        (inputs / 'collect.exe').rename(inputs / 'held.exe')
        _, _, status, outer, _, records, live, receipt = invoke(
            operation + '-missing-primary', operation, family=True)
        (inputs / 'held.exe').rename(inputs / 'collect.exe')
        check(operation + ': missing suffix remains recoverable',
              not outer and not live and status == 0 and receipt.get('status') == 'success' and
              [row['name'] for row in records] == ['collect.exe', 'collect', 'NOTICE', 'metadata.json'])
    print(f'Native artifact disconnects: {checks-failures} passed, {failures} failed', flush=True)
    sys.exit(1 if failures else 0)

if cancellation_only:
    held = {}

    def cancelled(label, operation, number, fault='payload.bin', family=False,
                  names=None, siblings=False):
        prior_paths = {str(path) for path in (work / 'artifacts').rglob('*') if path.is_file()}
        case, target, status, outer, _, records, live, receipt = invoke(
            label, operation, 'signal:' + str(number), fault, family, siblings=siblings)
        faults = [row for row in records if row['name'] == fault and not row.get('missing')]
        check(label + ': actual producer signal survives the collector and caller',
              status == 128 + number and not outer and len(faults) == 1 and not live)
        check(label + ': cancellation stops all later transfers and preserves stdin',
              [row['name'] for row in records] == (names or [fault]) and
              all(row['stdin_bytes'] == 0 for row in records))
        if operation in ('unix', 'windows'):
            check(label + ': partial stream has no admitted receipt',
                  not receipt and target.is_file() and target.read_bytes() == payload[:97])
        else:
            observed = receipt.get('native_execution', {})
            check(label + ': native receipt advertises no complete artifact family',
                  receipt.get('status') == 'failed' and receipt.get('exit_code') == 128 + number and
                  receipt.get('stage') == 'artifact_collection' and
                  receipt.get('artifact_path') == '' and receipt.get('artifact_paths') == [] and
                  receipt.get('additional_artifacts') == [] and
                  all(receipt.get(key) is None for key in (
                      'collected_sha256', 'collected_size_bytes', 'collected_identity')))
            check(label + ': successful compiler observation remains truthful',
                  observed.get('command_exit_code') == 0 and observed.get('failure_kind') is None and
                  observed.get('build_program_dispatched') is True and
                  (case / 'build-events').is_file() and
                  (case / 'build-events').read_text().splitlines() == ['completed compiler'])
            # Observe the fault before any explicit retry. For strict streams,
            # the collector destination is in the retained private artifact tree.
            fault_bytes = (inputs / fault).read_bytes()[:97]
            destinations = [Path(row['destination']) for row in faults
                            if Path(row['destination']).is_file()]
            if operation == 'strict':
                destinations = [path for path in (work / 'artifacts').rglob('*')
                                if str(path) not in prior_paths and path.is_file() and
                                path.read_bytes() == fault_bytes]
            check(label + ': failed transfer bytes remain available for explicit recovery',
                  bool(destinations) and any(path.read_bytes() == fault_bytes for path in destinations))
            for path in destinations:
                held[str(path)] = fingerprint(path)

    # Six distinct real signals exercise the common stream collector without
    # repeating the expensive native build fixture for every signal.
    for number in (signal.SIGHUP, signal.SIGINT, signal.SIGQUIT,
                   signal.SIGSEGV, signal.SIGPIPE, signal.SIGTERM):
        cancelled('stream-signal-' + str(number), 'unix', number)

    # A usable bare-name artifact makes an unintended retry observable.
    (inputs / 'collect').write_bytes((inputs / 'collect.exe').read_bytes())
    for operation in ('ordinary', 'strict'):
        for number in (signal.SIGINT, signal.SIGTERM):
            cancelled(operation + '-primary-' + str(number), operation, number,
                      'collect.exe', True)

    (inputs / 'collect.exe').rename(inputs / 'retained-signal-collect.exe')
    for operation in ('ordinary', 'strict'):
        cancelled(operation + '-alias', operation, signal.SIGINT, 'collect', True,
                  ['collect.exe', 'collect'])
    (inputs / 'retained-signal-collect.exe').rename(inputs / 'collect.exe')

    for name in ('collect-worker.exe', 'collect-last.exe'):
        (inputs / name).write_bytes((inputs / 'collect.exe').read_bytes())
    for operation in ('ordinary', 'strict'):
        cancelled(operation + '-later-binary', operation, signal.SIGTERM,
                  'collect-worker.exe', True, ['collect.exe', 'collect-worker.exe'], True)
        cancelled(operation + '-archive-member', operation, signal.SIGINT,
                  'NOTICE', True, ['collect.exe', 'NOTICE'])
        cancelled(operation + '-companion', operation, signal.SIGTERM,
                  'metadata.json', True, ['collect.exe', 'NOTICE', 'metadata.json'])

    for code in (23, 124, 125, 137, 255):
        case, target, status, outer, _, records, live, receipt = invoke(
            'ordinary-status-' + str(code), 'unix', 'exit:' + str(code))
        check('ordinary status ' + str(code) + ': existing collection error policy is unchanged',
              status == 7 and not outer and not live and not receipt and len(records) == 1)

    for operation in ('ordinary', 'strict'):
        case, _, status, outer, _, records, live, receipt = invoke(
            operation + '-healthy-family', operation, family=True)
        archive = Path(receipt.get('artifact_path') or '/nonexistent-dsr-transfer-fixture')
        check(operation + ': explicit healthy retry collects the complete family',
              status == 0 and not outer and not live and receipt.get('status') == 'success' and
              archive.is_file() and [row['name'] for row in records] ==
              ['collect.exe', 'NOTICE', 'metadata.json'])
        exact_archive = False
        if archive.is_file():
            with zipfile.ZipFile(archive) as bundle:
                exact_archive = sorted(bundle.namelist()) == ['NOTICE', 'collect.exe'] and all(
                    bundle.read(name) == (inputs / name).read_bytes() for name in bundle.namelist())
        companions = receipt.get('additional_artifacts', [])
        check(operation + ': successful archive and companion preserve exact producer bytes',
              exact_archive and len(companions) == 1 and
              companions[0].get('sha256') ==
              hashlib.sha256((inputs / 'metadata.json').read_bytes()).hexdigest())
    check('explicit retries preserve prior failed-transfer bytes and inode identities',
          len(held) >= 8 and all(fingerprint(path) == identity for path, identity in held.items()))
    print(f'Native artifact cancellation: {checks-failures} passed, {failures} failed', flush=True)
    sys.exit(1 if failures else 0)

unix_failure = stalled('strict-unix-stall', 'unix', 'payload.bin')
stalled('strict-windows-stall', 'windows', 'payload.bin')
stalled('native-strict-stall', 'strict', 'collect.exe')
stalled('ordinary-primary-stall', 'ordinary', 'collect.exe')
(inputs / 'collect').write_bytes((inputs / 'collect.exe').read_bytes())
(inputs / 'collect.exe').rename(inputs / 'retained-collect.exe')
stalled('ordinary-fallback-stall', 'ordinary', 'collect')
(inputs / 'retained-collect.exe').rename(inputs / 'collect.exe')
# The bare-name fallback is unavailable for the other controlled failures.
(inputs / 'collect').rename(inputs / 'retained-collect')
stalled('ordinary-archive-stall', 'ordinary', 'NOTICE', True)
stalled('ordinary-additional-stall', 'ordinary', 'metadata.json', True)

failed_path = unix_failure[1]
before = fingerprint(failed_path)
case, _, status, outer, _, records, _, receipt = invoke(
    'strict-existing-destination', 'unix', destination=failed_path)
check('strict retry: existing partial inode is retained without another producer',
      status == 4 and not outer and not receipt and not records and fingerprint(failed_path) == before)
for operation in ('unix', 'windows'):
    case, target, status, outer, _, records, live, receipt = invoke('strict-' + operation + '-success', operation)
    check(operation + ': complete successful stream retains exact bytes and hash receipt',
          status == 0 and not outer and not live and target.read_bytes() == payload and
          receipt.get('sha256') == hashlib.sha256(payload).hexdigest() and
          receipt.get('size_bytes') == len(payload) and receipt.get('path') == str(target))
    check(operation + ': transport receives EOF and its diagnostics stay out of the receipt',
          len(records) == 1 and records[0]['stdin_bytes'] == 0 and
          'controlled transfer diagnostic' in (case / 'stderr').read_text() and
          'controlled transfer diagnostic' not in (case / 'stdout').read_text())

partial_paths = [Path(row['destination']) for label in ('ordinary-primary-stall', 'ordinary-fallback-stall',
    'ordinary-archive-stall', 'ordinary-additional-stall')
    if (work / label / 'transfers.jsonl').is_file()
    for row in [json.loads(line) for line in (work / label / 'transfers.jsonl').read_text().splitlines()]
    if not row.get('missing') and Path(row['destination']).is_file()]
held = {str(path): fingerprint(path) for path in partial_paths}
case, _, status, outer, _, records, live, receipt = invoke('ordinary-family-retry', 'ordinary', family=True)
archive = Path(receipt.get('artifact_path', '/nonexistent-dsr-transfer-fixture'))
check('native retry: all ordinary download branches complete with real archive and companion receipts',
      status == 0 and not outer and not live and receipt.get('status') == 'success' and archive.is_file() and
      [row['name'] for row in records] == ['collect.exe', 'NOTICE', 'metadata.json'] and
      len(receipt.get('additional_artifacts', [])) == 1)
if archive.is_file():
    with zipfile.ZipFile(archive) as bundle:
        exact_archive = sorted(bundle.namelist()) == ['NOTICE', 'collect.exe'] and all(
            bundle.read(name) == (inputs / name).read_bytes() for name in bundle.namelist())
else:
    exact_archive = False
companion = receipt.get('additional_artifacts', [{}])[0] if receipt.get('additional_artifacts') else {}
check('native retry: published payload bytes and companion hash match the successful producer',
      exact_archive and companion.get('sha256') == hashlib.sha256((inputs / 'metadata.json').read_bytes()).hexdigest())
check('native retry: earlier partial destinations retain their bytes and inode identities',
      len(held) >= 4 and all(fingerprint(path) == identity for path, identity in held.items()) and
      all(row['destination'] not in held for row in records))
check('ordinary transfers are noninteractive and cannot drain the caller input',
      len(records) == 3 and all(row['stdin_bytes'] == 0 and 'BatchMode=yes' in row['arguments'] for row in records))
check('SCP checks server liveness for binaries, archive members and companions',
      len(records) == 3 and all({'ControlPath=none', 'ControlMaster=no', 'ServerAliveInterval=15',
                                 'ServerAliveCountMax=4'}.issubset(row['arguments']) for row in records))
print(f'Native artifact transfer: {checks-failures} passed, {failures} failed', flush=True)
sys.exit(1 if failures else 0)
PY
}

if [[ "${1:-}" == --artifact-transfer-only || "${1:-}" == --artifact-cancellation-only || "${1:-}" == --artifact-disconnect-only ]]; then
    if [[ "$1" == --artifact-disconnect-only ]]; then
        test_native_artifact_transfer_deadline disconnect
    elif [[ "$1" == --artifact-cancellation-only ]]; then
        test_native_artifact_transfer_deadline cancellation
    else
        test_native_artifact_transfer_deadline
    fi
    exit $?
fi

# Exercise the actual strict metadata and native build callers, generated
# Windows payloads, external SCP process and owned deadline supervisor. Only
# host readiness and the network endpoints are controlled; this does not
# execute the retained PowerShell payload or qualify a native Windows host.
test_windows_launcher_transfer_deadline() {
    local dependency
    for dependency in bash python3 jq yq git gzip iconv base64 ps; do
        command -v "$dependency" >/dev/null || { printf 'Missing test dependency: %s\n' "$dependency" >&2; return 3; }
    done
    python3 -I - "$PROJECT_ROOT" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

root = Path(sys.argv[1])
module = Path(os.environ.get('DSR_TEST_ACT_RUNNER', str(root / 'src/act_runner.sh'))).resolve()
work = Path(tempfile.mkdtemp(prefix='dsr-windows-launcher-transfer-'))
print('Retained Windows launcher transfer evidence: ' + str(work), flush=True)
checks = failures = 0


def check(label, condition):
    global checks, failures
    checks += 1
    failures += not condition
    print(('PASS: ' if condition else 'FAIL: ') + label, flush=True)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    if Path('/proc/self/stat').is_file():
        try:
            state = (Path('/proc') / str(pid) / 'stat').read_text().rsplit(') ', 1)[1].split()[0]
        except FileNotFoundError:
            return False
        return state not in ('Z', 'X')
    state = subprocess.run(['ps', '-o', 'stat=', '-p', str(pid)],
                           capture_output=True, text=True, timeout=2).stdout.strip()
    return bool(state) and not state.startswith('Z')


bin_dir = work / 'bin'
bin_dir.mkdir()
(bin_dir / 'ssh').write_text(r'''#!/usr/bin/env bash
set -uo pipefail
source "$DSR_TRANSFER_MODULE" || exit $?
decoded=$(_act_windows_command_script "${!#}") || exit 94
if [[ "$decoded" == *'Launcher parent is not a plain directory'* ]]; then
    printf 'setup\n' >> "$DSR_TRANSFER_CASE/ssh-events"
    if [[ "$DSR_TRANSFER_MODE" == setup-cancel-* ]]; then
        python3 - "$DSR_TRANSFER_MODE" <<'SIGNAL'
import os, signal, sys
chosen = signal.SIGINT if sys.argv[1].endswith('-130') else signal.SIGTERM
signal.signal(chosen, signal.SIG_DFL)
os.kill(os.getpid(), chosen)
SIGNAL
        exit $?
    fi
else
    printf 'execute\n' >> "$DSR_TRANSFER_CASE/ssh-events"
    printf 'unexpected remote execution\n' >&2
    exit 95
fi
''')
(bin_dir / 'scp').write_text(r'''#!/usr/bin/env python3
import hashlib, json, os, signal, subprocess, sys, time
from pathlib import Path
case = Path(os.environ['DSR_TRANSFER_CASE'])
mode = os.environ['DSR_TRANSFER_MODE']
source, destination = sys.argv[-2:]
payload = Path(source).read_bytes()
remote = Path(os.environ['DSR_TRANSFER_REMOTE']) / destination.split(':', 1)[1]
remote.parent.mkdir(parents=True, exist_ok=True)
with remote.open('xb') as stream:
    stream.write(payload[:97] if mode in ('fail', 'stall') else payload)
stdin = sys.stdin.buffer.read()
child = None
if mode == 'stall':
    child = subprocess.Popen([sys.executable, '-c',
        'import os, signal, time; from pathlib import Path; '
        'signal.signal(signal.SIGTERM, signal.SIG_IGN); '
        'Path(os.environ["DSR_TRANSFER_CASE"], "child-ready").write_text(str(os.getpid())); '
        'time.sleep(30)'])
    until = time.monotonic() + 2
    while not (case / 'child-ready').exists() and time.monotonic() < until:
        time.sleep(0.01)
    if not (case / 'child-ready').exists():
        raise SystemExit('fixture child failed to start')
record = dict(pid=os.getpid(), pgid=os.getpgrp(), child=child.pid if child else None,
              source=source, destination=destination, remote=str(remote),
              bytes=len(payload), sha256=hashlib.sha256(payload).hexdigest(), stdin_bytes=len(stdin))
(case / 'scp.json').write_text(json.dumps(record))
print('SCP fixture progress on stdout', flush=True)
print('SCP fixture diagnostic on stderr', file=sys.stderr, flush=True)
if mode.startswith('upload-cancel-'):
    chosen = signal.SIGINT if mode.endswith('-130') else signal.SIGTERM
    signal.signal(chosen, signal.SIG_DFL)
    os.kill(os.getpid(), chosen)
if mode == 'stall':
    time.sleep(30)
raise SystemExit(23 if mode == 'fail' else 0)
''')
for path in bin_dir.iterdir():
    path.chmod(0o700)
driver = work / 'driver.bash'
driver.write_text(r'''#!/usr/bin/env bash
set -uo pipefail
source "$DSR_TRANSFER_MODULE" || exit $?
_act_is_windows_host() { return 0; }
_act_is_local_host() { return 1; }
_act_get_ssh_destination() { printf 'fixture-windows\n'; }
_act_windows_storage_config() { return 1; }
host_health_is_ready() { return 0; }
_ACT_SYNC_TIMEOUT=1
_ACT_SSH_TIMEOUT=1
_ACT_BUILD_TIMEOUT=30
case "$1" in
    metadata)
        _act_strict_cargo_metadata_json fixture C:/fixture/source 'cargo build --release --locked' ''
        ;;
    build)
        act_run_native_build transfer windows/amd64 1.0.0 \
            33333333-3333-4333-8333-333333333333 '' '' '' fixture
        ;;
    stage)
        script=$(_act_windows_private_cargo_home_script C:/fixture/source metadata-transfer) || exit $?
        body=$(_act_windows_cargo_metadata_body 'cargo build --release --locked' '') || exit $?
        script+=$'\n'"$body"
        printf '%s\n' "$script" > "$DSR_TRANSFER_CASE/expected.ps1" || exit $?
        command=$(_act_windows_cache_command fixture C:/fixture/source "$script") || exit $?
        _act_windows_command_script "$command" > "$DSR_TRANSFER_CASE/guard.ps1" || exit $?
        printf '%s\n' "$command"
        ;;
    *) exit 94 ;;
esac
''')
config = work / 'config'
(config / 'repos.d').mkdir(parents=True)
(work / 'source').mkdir()
(config / 'hosts.yaml').write_text(json.dumps({'hosts': {'fixture': {
    'platform': 'windows/amd64', 'connection': 'ssh', 'ssh_host': 'fixture-windows'}}}))
(config / 'repos.d/transfer.yaml').write_text(json.dumps({
    'tool_name': 'transfer', 'language': 'go', 'local_path': str(work / 'source'),
    'binary_name': 'transfer', 'build_cmd': 'go build -o transfer.exe .',
    'host_paths': {'fixture': 'C:/fixture/source'}, 'targets': ['windows/amd64']}))
environment = dict(os.environ, PATH=str(bin_dir) + os.pathsep + os.environ['PATH'],
    DSR_TRANSFER_MODULE=str(module), DSR_TRANSFER_REMOTE=str(work / 'remote'),
    DSR_CONFIG_DIR=str(config), DSR_HOSTS_FILE=str(config / 'hosts.yaml'),
    ACT_REPOS_DIR=str(config / 'repos.d'), ACT_ARTIFACTS_DIR=str(work / 'artifacts'),
    ACT_LOGS_DIR=str(work / 'logs'), RCH_REQUIRE_REMOTE='0', NO_COLOR='1')


def invoke(operation, mode, label):
    case = work / label
    case.mkdir()
    env = dict(environment, DSR_TRANSFER_CASE=str(case), DSR_TRANSFER_MODE=mode)
    started = time.monotonic()
    outer_timeout = False
    with (case / 'stdout').open('wb') as output, (case / 'stderr').open('wb') as error:
        process = subprocess.Popen(['bash', str(driver), operation], env=env,
            stdin=subprocess.PIPE, stdout=output, stderr=error, start_new_session=True)
        process.stdin.write(b'caller input must not reach the uploader\n')
        process.stdin.close()
        try:
            status = process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            outer_timeout = True
            os.killpg(process.pid, signal.SIGTERM)
            try:
                status = process.wait(timeout=1)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                status = process.wait(timeout=2)
    elapsed = time.monotonic() - started
    record = json.loads((case / 'scp.json').read_text()) if (case / 'scp.json').exists() else {}
    live = [pid for pid in (record.get('pid'), record.get('child')) if pid and alive(pid)]
    # Retain the failure observation before retiring only fixture-owned groups.
    if live:
        pgid = record['pgid']
        if pgid > 1 and pgid != os.getpgrp() and any(os.getpgid(pid) == pgid for pid in live):
            os.killpg(pgid, signal.SIGKILL)
    events = (case / 'ssh-events').read_text().splitlines() if (case / 'ssh-events').exists() else []
    return case, status, outer_timeout, elapsed, record, live, events


for operation in ('metadata', 'build'):
    case, status, outer, elapsed, record, live, events = invoke(operation, 'stall', operation + '-stall')
    check(operation + ': upload uses its one-second deadline before the outer failsafe',
          not outer and status == 4 and elapsed < 9)
    check(operation + ': actual caller reached the real external SCP upload',
          bool(record) and Path(record['source']).is_file() and events == ['setup'])
    check(operation + ': refusal emits no success receipt or later remote execution',
          events == ['setup'] and (case / 'stdout').stat().st_size == 0)
    check(operation + ': upload deadline drains the child that ignores termination',
          bool(record.get('child')) and not live)
    if operation == 'metadata':
        check('strict metadata fixture uses its genuine program above 128 KiB', record.get('bytes', 0) > 131072)

failed, status, outer, _, failure, live, events = invoke('metadata', 'fail', 'transfer-failure')
check('nonzero SCP failure stops metadata without launching or reporting success',
      status == 4 and not outer and not live and events == ['setup'] and
      (failed / 'stdout').stat().st_size == 0 and failure.get('bytes', 0) > 131072)
retained = {name: (Path(failure[name]).stat().st_ino, digest(Path(failure[name])))
            for name in ('source', 'remote')} if failure else {}
successful, status, outer, _, receipt, live, events = invoke('stage', 'success', 'retry')
check('a successful retry returns a bounded held-file launcher',
      status == 0 and not outer and not live and events == ['setup'] and
      0 < (successful / 'stdout').stat().st_size < 7000)
check('successful upload preserves every byte of the generated metadata program',
      bool(receipt) and Path(receipt['remote']).read_bytes() == (successful / 'expected.ps1').read_bytes() and
      receipt['sha256'] == digest(successful / 'expected.ps1') and receipt['bytes'] > 131072)
guard = (successful / 'guard.ps1').read_text() if (successful / 'guard.ps1').exists() else ''
check('returned launcher holds and verifies the exact uploaded script hash',
      bool(receipt) and receipt['sha256'] in guard and '[IO.FileShare]::Read' in guard and
      'Launcher digest mismatch' in guard)
check('retry owns a fresh destination and leaves failed local and remote evidence intact',
      bool(receipt) and bool(failure) and receipt['destination'] != failure['destination'] and
      receipt['source'] != failure['source'] and all(
          (Path(failure[name]).stat().st_ino, digest(Path(failure[name]))) == value
          for name, value in retained.items()))
check('upload stdin is isolated and SCP progress remains on stderr',
      bool(receipt) and receipt['stdin_bytes'] == 0 and
      'SCP fixture progress on stdout' in (successful / 'stderr').read_text() and
      'SCP fixture diagnostic on stderr' in (successful / 'stderr').read_text() and
      'SCP fixture' not in (successful / 'stdout').read_text())
for phase in ('setup', 'upload'):
    for code in (130, 143):
        label = phase + '-cancel-' + str(code)
        case, status, outer, _, record, live, events = invoke('build', label, label)
        try:
            result = json.loads((case / 'stdout').read_text())
        except ValueError:
            result = {}
        check(label + ': native launcher preserves actual transport cancellation',
              status == code and not outer and not live and events == ['setup'] and
              bool(record) == (phase == 'upload') and
              result.get('status') == 'failed' and result.get('exit_code') == code)
        check(label + ': interrupted preparation cannot authorize build output',
              result.get('stage') == 'build_preparation' and
              result.get('native_execution', {}).get('command_exit_code') == code and
              result.get('native_execution', {}).get('build_program_dispatched') is False and
              result.get('artifact_path') == '' and result.get('artifact_paths') == [] and
              result.get('additional_artifacts') == [])
print(f'Windows launcher transfer: {checks-failures} passed, {failures} failed', flush=True)
sys.exit(1 if failures else 0)
PY
}

# Exercise planning, guard generation, launcher staging and output selection
# together. Substitute only the Windows transport and its worker observation.
test_windows_output_probe_transport() (
    source "${DSR_TEST_ACT_RUNNER:-$PROJECT_ROOT/src/act_runner.sh}" || exit 1
    local work plan resolved compiler recipe status=0
    work=$(mktemp -d) || exit 1
    ACT_ARTIFACTS_DIR="$work/artifacts"
    local source_root="C:/dsr/build/source" launcher_source="C:/dsr/pinned"
    local transfer_exit=0 execution_exit=0
    _act_get_ssh_destination() { printf '%s\n' fixture@windows; }
    _act_run_with_timeout() {
        [[ "$1" == "$_ACT_SYNC_TIMEOUT" && "$2" == scp ]] || return 91
        [[ "${!#}" == fixture@windows:C:/dsr/launcher-*/build.ps1 ]] || return 92
        printf '%s\n' "${@: -2:1}" > "$work/upload"
        return "$transfer_exit"
    }
    _act_ssh_exec() {
        local command digest
        [[ "$1" == windows && ${#2} -le 7000 ]] || return 93
        command=$(_act_windows_command_script "$2") || return 94
        if [[ "$command" == *"Launcher parent is not a plain directory"* ]]; then
            [[ "$command" == *"Get-Item -LiteralPath 'C:/dsr'"* ]]
            return
        fi
        [[ "$3" -eq $((_ACT_SYNC_TIMEOUT + 60)) ]] || return 95
        digest=$(_act_sha256 "$(cat "$work/upload")") || return 96
        [[ "$command" == *"$digest"* && "$command" == *"Launcher digest mismatch"* ]] || return 97
        printf 'executed\n' >> "$work/executions"
        [[ "$execution_exit" == 0 ]] || return "$execution_exit"
        printf '%s\n' '[{"directory":false,"packages":""}]'
    }
    for compiler in go bun; do
        recipe='go build -o tool.exe .'
        [[ "$compiler" == go ]] || recipe='bun build --compile --outfile tool.exe src/tool.ts'
        plan=$(_act_command_output_plan "$source_root" '' "$recipe" windows "$compiler" windows/amd64) || exit 1
        resolved=$(_act_command_resolve_outputs windows "$plan" tool windows/amd64 true "$launcher_source") || exit 1
        jq -e --arg path "$source_root/tool.exe" '.binaries.tool == $path' <<< "$resolved" >/dev/null || exit 1
        local guard expected
        guard=$(cat "$(cat "$work/upload")") || exit 1
        expected=$(_act_command_output_probe_script "$plan" true) || exit 1
        expected=$(_act_windows_build_guard_script "$_ACT_SYNC_TIMEOUT" "$expected") || exit 1
        [[ "$guard" == "$expected" ]] || exit 1
        printf 'PASS: full Windows %s output guard staged and resolved\n' "$compiler"
    done
    transfer_exit=130
    resolved=$(_act_command_resolve_outputs windows "$plan" tool windows/amd64 true "$launcher_source") || status=$?
    [[ "$status" == 130 && -z "$resolved" && $(wc -l < "$work/executions") -eq 2 ]] || exit 1
    printf 'PASS: interrupted probe upload stops before execution\n'
    transfer_exit=0
    execution_exit=124
    status=0
    resolved=$(_act_command_resolve_outputs windows "$plan" tool windows/amd64 true "$launcher_source") || status=$?
    [[ "$status" == 124 && -z "$resolved" && $(wc -l < "$work/executions") -eq 3 ]] || exit 1
    printf 'PASS: remote probe timeout withholds all outputs\n'
)

if [[ "${1:-}" == --windows-output-probe-only ]]; then
    test_windows_output_probe_transport
    exit $?
fi

if [[ "${1:-}" == --windows-launcher-transfer-only ]]; then
    test_windows_output_probe_transport || exit $?
    test_windows_launcher_transfer_deadline
    exit $?
fi

# Real native allocation/collection/manifest code with controlled remote
# admission, transport and Rust cache protocol responses. No compiler, network
# request or native Windows execution is claimed. Every fixture is retained.
test_native_attempt_isolation() {
    local dependency
    for dependency in python3 yq jq git; do
        command -v "$dependency" >/dev/null || { printf 'Missing test dependency: %s\n' "$dependency" >&2; return 3; }
    done
    python3 - "$PROJECT_ROOT" "${1:-all}" <<'PY'
import copy
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile

root = Path(sys.argv[1])
mode = sys.argv[2]
work = Path(tempfile.mkdtemp(prefix='dsr-native-attempts-'))
print('Retained native attempt evidence: ' + str(work), flush=True)
checks = failures = 0
run_id = '11111111-1111-4111-8111-111111111111'
triple = 'x86_64-pc-windows-msvc'
module = Path(os.environ.get('DSR_NATIVE_ATTEMPT_MODULE', str(root / 'src/act_runner.sh')))


def check(label, condition):
    global checks, failures
    checks += 1
    failures += not condition
    print(('PASS: ' if condition else 'FAIL: ') + label, flush=True)


def save(path, value):
    path.write_text(json.dumps(value, sort_keys=True) + '\n')


def snapshot(paths):
    result = {}
    for path in map(Path, paths):
        info = path.stat()
        result[str(path)] = (info.st_dev, info.st_ino, stat.S_IMODE(info.st_mode),
                            info.st_size, hashlib.sha256(path.read_bytes()).hexdigest())
    return result


program = r'''
source "$DSR_ATTEMPT_PROJECT/src/config.sh" || exit $?
source "$DSR_ATTEMPT_MODULE" || exit $?
host_health_is_ready() { [[ "${DSR_ATTEMPT_HEALTH:-healthy}" == healthy ]]; }
_act_ssh_exec() {
    local decoded
    decoded=$(_act_windows_command_script "$2") || return 94
    if [[ "$decoded" == *'Launcher parent is not a plain directory'* ]]; then
        printf '%s\n' "$DSR_ATTEMPT_LABEL" >> "$DSR_ATTEMPT_CASE/launcher-events"
        return 0
    fi
    [[ "$decoded" == *'Launcher digest mismatch'* ]] || return 95
    printf 'remote invocation %s\n' "$DSR_ATTEMPT_LABEL" >> "$DSR_ATTEMPT_CASE/transport-events"
    if [[ -n "${DSR_ATTEMPT_BARRIER:-}" ]]; then
        : > "$DSR_ATTEMPT_BARRIER/$DSR_ATTEMPT_LABEL"
        while [[ $(find "$DSR_ATTEMPT_BARRIER" -type f | wc -l) -lt 2 ]]; do sleep 0.05; done
    fi
    printf 'controlled remote output: %s\n' "$DSR_ATTEMPT_LABEL"
    return "${DSR_ATTEMPT_EXIT:-0}"
}
scp() {
    local destination="${!#}" source="${*: -2:1}"
    # Guarded PowerShell programs may be staged through this same transport.
    if [[ "$destination" == *:* ]]; then
        [[ "$destination" == */launcher-*/build.ps1 ]] || return 96
        cp "$source" "$DSR_ATTEMPT_CASE/$DSR_ATTEMPT_LABEL.guard.ps1"
        return $?
    fi
    cp "$DSR_ATTEMPT_INPUTS/${source##*/}" "$destination"
}
ssh() {
    local command="${!#}" decoded path
    decoded=$(_act_windows_command_script "$command") || return 91
    [[ "$decoded" == *"[IO.File]::OpenRead('"* ]] || return 92
    path="${decoded#*OpenRead(\'}"
    path="${path%%\'*}"
    cat "$DSR_ATTEMPT_INPUTS/${path##*/}"
}
# These two responses isolate native attempt storage from the independently
# tested remote Cargo cache implementation. Collection and receipts stay real.
_act_prepare_windows_nonstrict_cargo_home() {
    jq -nc --arg home "$4" '{mode:"private-copy",cargo_home:$home,
        receipt_sha256:("3"*64),inventory_sha256:("4"*64),file_count:0,size_bytes:0,caches:[]}'
}
_act_finish_windows_private_cargo_home() {
    local native_execution=false
    if [[ "${1:-}" == --native-execution ]]; then native_execution=true; shift; fi
    jq -nc --arg home "$2" --argjson native_execution "$native_execution" '
        {mode:"inventory",cargo_home:$home,
         receipt_sha256:("5"*64),inventory_sha256:("4"*64),file_count:0,size_bytes:0,caches:[]}
        | if $native_execution then {command_exit_code:0,receipt:.} else . end'
}
if [[ "${DSR_ATTEMPT_MKTEMP_FAIL:-}" == logs ]]; then
    mktemp() {
        if [[ "$*" == *"$ACT_LOGS_DIR/"* ]]; then
            printf 'controlled native log allocation failure\n' >&2
            return 19
        fi
        command mktemp "$@"
    }
fi
case "$DSR_ATTEMPT_OPERATION" in
    build)
        selected='' source_root=''
        [[ "$DSR_ATTEMPT_MODE" != variant ]] || selected=x86_64-pc-windows-msvc
        [[ "$DSR_ATTEMPT_MODE" != strict ]] || source_root=C:/fixture/release/source
        act_run_native_build attempt windows/amd64 1.0.0 "$DSR_ATTEMPT_RUN" \
            "$source_root" '' '' fixture "$selected"
        ;;
    receipts) _act_result_artifact_receipts "$(cat "$DSR_ATTEMPT_RESULT")" ;;
    available) _act_target_result_available "$(cat "$DSR_ATTEMPT_RESULT")" ;;
    manifest) act_generate_manifest "$(cat "$DSR_ATTEMPT_RESULT")" "$DSR_ATTEMPT_MANIFEST" ;;
    *) exit 93 ;;
esac
'''


def prepare(name, mode='ordinary'):
    case = work / name
    (case / 'config/repos.d').mkdir(parents=True)
    source = case / 'source'
    source.mkdir()
    (source / 'main.go').write_text('package main\nfunc main() {}\n')
    subprocess.run(['git', '-C', str(source), 'init', '-q', '-b', 'main'], check=True)
    blob = subprocess.check_output(['git', '-C', str(source), 'hash-object', '-w', 'main.go']).decode().strip()
    tree = subprocess.check_output(['git', '-C', str(source), 'mktree'],
                                   input=('100644 blob ' + blob + '\tmain.go\n').encode()).decode().strip()
    sha = subprocess.check_output(['git', '-C', str(source), '-c', 'user.name=DSR fixture',
        '-c', 'user.email=fixture@example.invalid', '-c', 'commit.gpgsign=false',
        'commit-tree', tree, '-m', 'Native attempt custody fixture']).decode().strip()
    save(case / 'config/repos.yaml', {'tools': {}})
    save(case / 'config/hosts.yaml', {'hosts': {'fixture': {
        'platform': 'windows/amd64', 'connection': 'ssh', 'ssh_host': 'fixture.invalid', 'enabled': True}}})
    config = {'tool_name': 'attempt', 'repo': 'owner/attempt', 'local_path': str(source),
        'host_paths': {'fixture': 'C:/fixture/attempt'}, 'language': 'go', 'binary_name': 'attempt',
        'build_cmd': 'go build -o attempt.exe', 'targets': ['windows/amd64'],
        'act_job_map': {'windows/amd64': None},
        'workspace_additional_artifacts': {'windows/amd64': [{'name': 'metadata.json', 'format': 'json'}]}}
    if mode == 'variant':
        config.update(language='rust', build_cmd='cargo build --release --target ${target_triple}',
                      target_triples={'windows/amd64': triple})
    save(case / 'config/repos.d/attempt.yaml', config)
    env = dict(os.environ, DSR_CONFIG_DIR=str(case / 'config'), DSR_REPOS_FILE=str(case / 'config/repos.yaml'),
        DSR_HOSTS_FILE=str(case / 'config/hosts.yaml'), DSR_STATE_DIR=str(case / 'state'),
        ACT_ARTIFACTS_DIR=str(case / 'artifacts'), ACT_LOGS_DIR=str(case / 'logs'),
        DSR_ATTEMPT_PROJECT=str(root), DSR_ATTEMPT_MODULE=str(module), DSR_ATTEMPT_CASE=str(case),
        DSR_ATTEMPT_RUN=run_id, DSR_ATTEMPT_MODE=mode, DSR_ATTEMPT_OPERATION='build',
        RCH_REQUIRE_REMOTE='0', NO_COLOR='1')
    return case, env, sha


def launch(context, label, **overrides):
    case, env, _ = context
    inputs = case / ('inputs-' + label)
    inputs.mkdir()
    header = b'MZ' + b'\0' * 58 + b'\x40\0\0\0PE\0\0\x64\x86' + b'\0' * 18 + b'\x0b\x02' + b'\0' * 6
    (inputs / 'attempt.exe').write_bytes(header + ('inert fixture ' + label + '\n').encode())
    recipe = json.loads((case / 'config/repos.d/attempt.yaml').read_text())
    if recipe['language'] == 'bash':
        (inputs / 'attempt.exe').write_text('#!/usr/bin/env bash\nprintf "native-inventory\\n"\n')
    for companion in next(iter(recipe['workspace_additional_artifacts'].values())):
        data = {'attempt': label}
        if companion['name'] != 'metadata.json':
            data['name'] = companion['name']
        save(inputs / companion['name'], data)
    child_env = dict(env, DSR_ATTEMPT_LABEL=label, DSR_ATTEMPT_INPUTS=str(inputs), **overrides)
    return subprocess.Popen(['bash', '-c', program], env=child_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)


def finish(context, label, process):
    case, env, _ = context
    stdout, stderr = process.communicate(timeout=45)
    (case / (label + '.stdout')).write_bytes(stdout)
    (case / (label + '.stderr')).write_bytes(stderr)
    rows = [line for line in stdout.splitlines() if line.startswith(b'{')]
    result = json.loads(rows[-1]) if rows else {}
    if result.get('status') == 'success':
        result_path = case / (label + '.result.json')
        save(result_path, result)
        observed = subprocess.run(['bash', '-c', program], env=dict(env,
            DSR_ATTEMPT_OPERATION='receipts', DSR_ATTEMPT_RESULT=str(result_path)),
            capture_output=True, timeout=20)
        if observed.returncode:
            raise AssertionError('Cannot read actual collected receipts: ' + observed.stderr.decode())
        result['resume_artifacts'] = json.loads(observed.stdout)
    save(case / (label + '.result.json'), result)
    return process.returncode, result


def build(context, label, **overrides):
    return finish(context, label, launch(context, label, **overrides))


def retained_paths(result):
    return [result['log_file'], *[row['path'] for row in result['resume_artifacts']]]


def accepted(context, label, outcome):
    code, result = outcome
    check(label + ': native collection succeeds', code == 0 and result.get('status') == 'success')
    guard = context[0] / (label + '.guard.ps1')
    check(label + ': Windows compiler uses its retained private file guard',
          guard.is_file() and '$dsrBuildDirectoryHandles=' in guard.read_text() and
          label in (context[0] / 'launcher-events').read_text().splitlines())
    check(label + ': primary name and physical target are unchanged',
          result.get('platform') == 'windows/amd64' and result.get('method') == 'native' and
          [Path(p).name for p in result.get('artifact_paths', [])] == ['attempt.exe'])
    check(label + ': typed companion has its own complete held receipt',
          [Path(r['path']).name for r in result.get('additional_artifacts', [])] == ['metadata.json'] and
          len(result.get('resume_artifacts', [])) == 2)
    check(label + ': actual primary and companion bytes belong to this attempt',
          Path(result['artifact_paths'][0]).read_bytes().endswith(('inert fixture ' + label + '\n').encode()) and
          json.loads(Path(result['additional_artifacts'][0]['path']).read_text()) == {'attempt': label})
    check(label + ': native log contains its own remote output',
          ('controlled remote output: ' + label) in Path(result['log_file']).read_text())
    check(label + ': log directory and file have private permissions',
          stat.S_IMODE(Path(result['log_file']).parent.stat().st_mode) == 0o700 and
          stat.S_IMODE(Path(result['log_file']).stat().st_mode) == 0o600)
    return result


def admission(context, label, result):
    case, env, sha = context
    receipt = case / (label + '.readback.json')
    save(receipt, result)
    available = subprocess.run(['bash', '-c', program], env=dict(env,
        DSR_ATTEMPT_OPERATION='available', DSR_ATTEMPT_RESULT=str(receipt)), capture_output=True, timeout=20)
    check(label + ': production resume verifies the original bytes after later attempts', available.returncode == 0)
    inventory = {'tool': 'attempt', 'version': '1.0.0', 'run_id': run_id,
        'git_sha': sha, 'git_ref': 'v1.0.0', 'status': 'success',
        'summary': {'total': 1, 'success': 1, 'failed': 0}, 'duration_seconds': 0, 'targets': [result]}
    save(receipt, inventory)
    manifest = case / (label + '.manifest.json')
    generated = subprocess.run(['bash', '-c', program], env=dict(env,
        DSR_ATTEMPT_OPERATION='manifest', DSR_ATTEMPT_RESULT=str(receipt), DSR_ATTEMPT_MANIFEST=str(manifest)),
        capture_output=True, timeout=30)
    (case / (label + '.manifest.stderr')).write_bytes(generated.stderr)
    check(label + ': production manifest still admits the complete original inventory', generated.returncode == 0)
    if generated.returncode == 0:
        actual = json.loads(manifest.read_text())['artifacts']
        expected = {Path(r['path']).name: r['sha256'] for r in result['resume_artifacts']}
        check(label + ': manifest hashes and owners match retained original receipts',
              {r['name']: r['sha256'] for r in actual} == expected and
              all(r['target'] == result['platform'] for r in actual))


if mode == 'large-inventory':
    # Every receipt comes from a real collected file. Long valid configured
    # storage paths reproduce exec's single-argument limit without thousands
    # of subprocesses or padding a receipt with invented observation fields.
    # Unlike the Windows attempt fixtures below, this lane runs a real local
    # shell producer and local collection. Only host readiness is controlled.
    program = r'''
source "$DSR_ATTEMPT_PROJECT/src/config.sh" || exit $?
source "$DSR_ATTEMPT_MODULE" || exit $?
host_health_is_ready() { return 0; }
case "$DSR_ATTEMPT_OPERATION" in
    build) act_run_native_build attempt linux/amd64 1.0.0 "$DSR_ATTEMPT_RUN" '' '' '' fixture ;;
    receipts) _act_result_artifact_receipts "$(cat "$DSR_ATTEMPT_RESULT")" ;;
    available) _act_target_result_available "$(cat "$DSR_ATTEMPT_RESULT")" ;;
    manifest) act_generate_manifest "$(cat "$DSR_ATTEMPT_RESULT")" "$DSR_ATTEMPT_MANIFEST" ;;
    *) exit 93 ;;
esac
'''
    context = prepare('large-inventory')
    case, env, _ = context
    output = case / 'artifacts'
    while len(str(output)) < 3700:
        output = output / ('storage-' + 'x' * 92)
    env['ACT_ARTIFACTS_DIR'] = str(output)
    config_path = case / 'config/repos.d/attempt.yaml'
    config = json.loads(config_path.read_text())
    names = ['metadata-%02d.json' % index for index in range(36)]
    config.update(language='bash', build_cmd='bash ./build.sh',
                  targets=['linux/amd64'], act_job_map={'linux/amd64': None},
                  host_paths={'fixture': str(case / 'source')},
                  workspace_additional_artifacts={'linux/amd64': [
                      {'name': name, 'format': 'json'} for name in names]})
    save(config_path, config)
    save(case / 'config/hosts.yaml', {'hosts': {'fixture': {
        'platform': 'linux/amd64', 'connection': 'local', 'enabled': True}}})
    (case / 'source/build.sh').write_text('''#!/usr/bin/env bash
set -uo pipefail
cp "$DSR_ATTEMPT_INPUTS/attempt.exe" attempt && chmod 755 attempt || exit 1
for companion in "$DSR_ATTEMPT_INPUTS"/*.json; do
    cp "$companion" "${companion##*/}" || exit 1
done
''')
    code, result = build(context, 'large')
    check('large native inventory returns a complete success after collection',
          code == 0 and result.get('status') == 'success')
    paths = sorted(output.rglob('metadata-*.json')) if output.exists() else []
    check('all configured companions were physically collected before result serialization',
          len(paths) == len(names) and all(json.loads(path.read_text()) ==
              {'attempt': 'large', 'name': path.name} for path in paths))
    check('real collected receipt paths exceed the single exec argument limit',
          sum(len(str(path)) for path in paths) > 131072)
    receipts = result.get('additional_artifacts', [])
    check('result retains every typed companion receipt without truncation',
          len(receipts) == len(names) and
          sorted(Path(row['path']).name for row in receipts) == names and
          all(row['sha256'] == hashlib.sha256(Path(row['path']).read_bytes()).hexdigest()
              and row['size_bytes'] == Path(row['path']).stat().st_size for row in receipts))
    check('frozen resume inventory covers the primary and every companion',
          len(result.get('resume_artifacts', [])) == len(names) + 1)
    if result.get('status') == 'success':
        held = snapshot(retained_paths(result))
        admission(context, 'large', result)
        check('receipt and manifest inspection preserves collected bytes and inodes', snapshot(held) == held)
        first = Path(receipts[0]['path'])
        first.write_bytes(first.read_bytes() + b'changed companion bytes\n')
        held_result = case / 'large.result.json'
        rejected = subprocess.run(['bash', '-c', program], env=dict(env,
            DSR_ATTEMPT_OPERATION='available', DSR_ATTEMPT_RESULT=str(held_result)),
            capture_output=True, timeout=20)
        check('changed companion still invalidates the complete large resume inventory', rejected.returncode != 0)
    print('Large native inventory: %d checks, %d failures' % (checks, failures), flush=True)
    raise SystemExit(1 if failures else 0)

context = prepare('sequential')
case, env, _ = context
legacy_payload = case / 'artifacts' / run_id / 'windows-amd64' / 'attempt.exe'
legacy_payload.parent.mkdir(parents=True)
legacy_payload.write_bytes(b'preexisting native payload must be retained\n')
(case / 'logs').mkdir()
legacy_log = case / 'logs' / ('attempt-windows-amd64-' + run_id + '.log')
legacy_log.write_text('preexisting native log must be retained\n')
legacy = snapshot([legacy_payload, legacy_log])
first = accepted(context, 'first', build(context, 'first'))
held = snapshot(retained_paths(first))
second = accepted(context, 'second', build(context, 'second'))
check('retry: earlier payload, companion and log bytes/inodes remain unchanged', snapshot(held) == held)
check('retry: primary and companion attempt directories are distinct',
      Path(first['artifact_paths'][0]).parent != Path(second['artifact_paths'][0]).parent and
      Path(first['additional_artifacts'][0]['path']).parent != Path(second['additional_artifacts'][0]['path']).parent)
check('retry: native logs have distinct paths', first['log_file'] != second['log_file'])
check('retry: preexisting legacy payload and log remain unchanged', snapshot(legacy) == legacy)
held_second = snapshot(retained_paths(second))
code, failed = build(context, 'failed-retry', DSR_ATTEMPT_EXIT='23')
check('failed retry: real nonzero transport becomes a failed build without artifacts',
      code != 0 and failed.get('status') == 'failed' and failed.get('artifact_paths') == [] and
      failed.get('additional_artifacts') == [])
check('failed retry: its native log is retained separately',
      failed.get('log_file') not in (first['log_file'], second['log_file']) and
      'failed-retry' in Path(failed['log_file']).read_text())
check('failed retry: both prior complete receipts and logs stay unchanged',
      snapshot(held) == held and snapshot(held_second) == held_second)
admission(context, 'first-after-retry', first)
admission(context, 'second-after-failure', second)

context = prepare('concurrent')
barrier = context[0] / 'barrier'
barrier.mkdir()
left = launch(context, 'left', DSR_ATTEMPT_BARRIER=str(barrier))
right = launch(context, 'right', DSR_ATTEMPT_BARRIER=str(barrier))
a = accepted(context, 'left', finish(context, 'left', left))
b = accepted(context, 'right', finish(context, 'right', right))
check('concurrent: both native calls reached the remote barrier', len(list(barrier.iterdir())) == 2)
check('concurrent: no payload, companion or log path is shared', set(retained_paths(a)).isdisjoint(retained_paths(b)))
admission(context, 'left-after-peer', a)
admission(context, 'right-after-peer', b)

for mode in ('strict', 'variant'):
    context = prepare(mode, mode)
    a = accepted(context, mode + '-first', build(context, mode + '-first'))
    before = snapshot(retained_paths(a))
    b = accepted(context, mode + '-second', build(context, mode + '-second'))
    check(mode + ': existing payload isolation and new log isolation both remain private',
          set(retained_paths(a)).isdisjoint(retained_paths(b)) and snapshot(before) == before)
    check(mode + ': target label remains present in the native log namespace',
          'windows-amd64' in str(Path(a['log_file']).parent) and
          (mode != 'variant' or triple in str(Path(a['log_file']).parent)))

for obstruction in ('log-file', 'log-symlink', 'log-mktemp', 'unhealthy'):
    context = prepare(obstruction)
    case, env, _ = context
    extra = {}
    victim = case / 'retained-victim'
    victim.mkdir()
    (victim / 'marker').write_text('unchanged\n')
    before = snapshot([victim / 'marker'])
    if obstruction == 'log-file':
        (case / 'logs').write_text('preexisting regular file\n')
    elif obstruction == 'log-symlink':
        (case / 'logs').symlink_to(victim, target_is_directory=True)
    elif obstruction == 'log-mktemp':
        extra['DSR_ATTEMPT_MKTEMP_FAIL'] = 'logs'
    else:
        extra['DSR_ATTEMPT_HEALTH'] = 'unhealthy'
    code, result = build(context, obstruction, **extra)
    check(obstruction + ': unavailable admission/log storage refuses the native build',
          code == 4 and result.get('status') == 'error')
    check(obstruction + ': no remote compiler invocation or artifact collection occurred',
          not (case / 'transport-events').exists() and not (case / 'artifacts').exists())
    check(obstruction + ': existing outside bytes remain unchanged', snapshot(before) == before)

print('Native attempt isolation: %d checks, %d failures' % (checks, failures), flush=True)
raise SystemExit(1 if failures else 0)
PY
}

if [[ "${1:-}" == --attempt-isolation-only || "${1:-}" == --large-inventory-only ]]; then
    if [[ "$1" == --large-inventory-only ]]; then
        test_native_attempt_isolation large-inventory
    else
        test_native_attempt_isolation
    fi
    exit $?
fi

# Run the complete ordinary native backend with real local shell builds,
# collection, archivers, worker receipts and manifest/resume readers. Admission
# is controlled; no remote host or machine-code compiler is claimed. Faults
# alter actual collected files at copy/archive boundaries, retaining evidence.
test_native_workspace_archives() {
    local dependency
    for dependency in python3 yq jq git tar gzip xz zip unzip; do
        command -v "$dependency" >/dev/null || { printf 'Missing test dependency: %s\n' "$dependency" >&2; return 3; }
    done
    python3 - "$PROJECT_ROOT" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import zipfile

root = Path(sys.argv[1])
module = Path(os.environ.get('DSR_TEST_ACT_RUNNER', str(root / 'src/act_runner.sh')))
work = Path(tempfile.mkdtemp(prefix='dsr-native-workspace-archives-'))
print('Retained native workspace archive evidence: ' + str(work), flush=True)
checks = failures = 0
run_id = '22222222-2222-4222-8222-222222222222'


def check(label, condition):
    global checks, failures
    checks += 1
    failures += not condition
    print(('PASS: ' if condition else 'FAIL: ') + label, flush=True)


def save(path, value):
    path.write_text(json.dumps(value, sort_keys=True) + '\n')


def snapshot(paths):
    return {str(path): (path.stat().st_dev, path.stat().st_ino,
            stat.S_IMODE(path.stat().st_mode), path.read_bytes()) for path in map(Path, paths)}


program = r'''
set -uo pipefail
umask 022
source "$DSR_WS_PROJECT/src/config.sh" || exit $?
source "$DSR_WS_MODULE" || exit $?
host_health_is_ready() { [[ "$DSR_WS_FAULT" != unhealthy ]]; }
selector_acquire_slot() { return 0; }
selector_release_slot() { return 0; }

# The build command itself runs through the real local transport. These
# wrappers affect only collection into its fresh artifact attempt directory.
cp() {
    local destination="${!#}" rc=0
    if [[ "$destination" == "$ACT_ARTIFACTS_DIR/"*/helper &&
          "$DSR_WS_FAULT" == collection-mutation ]]; then
        python3 - "${destination%/*}/app" <<'MUTATE'
from pathlib import Path
import sys
p = Path(sys.argv[1])
p.write_bytes(p.read_bytes().replace(b'app:', b'APP:', 1))
MUTATE
        printf 'collection-mutation\n' > "$DSR_WS_CASE/$DSR_WS_LABEL.fault-observed"
    fi
    command cp "$@" || rc=$?
    if [[ "$rc" == 0 && "$destination" == "$ACT_ARTIFACTS_DIR/"*/app &&
          "$DSR_WS_FAULT" == collection-missing ]]; then
        mv "$DSR_WS_SOURCE/helper" "$DSR_WS_SOURCE/helper.retained"
        printf 'collection-missing\n' > "$DSR_WS_CASE/$DSR_WS_LABEL.fault-observed"
    fi
    if [[ "$rc" == 0 && "$destination" == "$ACT_ARTIFACTS_DIR/"*/helper &&
          "$DSR_WS_FAULT" == occupied-output ]]; then
        python3 - "${destination%/*}/occupied.zip" "$DSR_WS_CASE/$DSR_WS_LABEL.occupant.json" <<'OCCUPIED'
import hashlib
import json
from pathlib import Path
import sys
p = Path(sys.argv[1])
with p.open('xb') as stream:
    stream.write(b'preexisting archive output must remain unchanged\n')
Path(sys.argv[2]).write_text(json.dumps({'path': str(p), 'device': p.stat().st_dev,
    'inode': p.stat().st_ino, 'sha256': hashlib.sha256(p.read_bytes()).hexdigest()}))
OCCUPIED
        printf 'occupied-output\n' > "$DSR_WS_CASE/$DSR_WS_LABEL.fault-observed"
    fi
    return "$rc"
}

_ws_archiver() {
    local kind="$1" create=false rc=0
    shift
    if [[ "$kind" == zip ]]; then
        create=true
    else
        local argument
        for argument in "$@"; do
            case "$argument" in -c*|--create) create=true ;; esac
        done
    fi
    if $create && [[ "$PWD" == "$ACT_ARTIFACTS_DIR/"* ]]; then
        case "$DSR_WS_FAULT" in
            archive-missing)
                mv helper helper.retained || return 96
                ;;
            archive-mutation)
                python3 - helper <<'MUTATE'
from pathlib import Path
import sys
p = Path(sys.argv[1])
p.write_bytes(p.read_bytes().replace(b'helper:', b'HELPER:', 1))
MUTATE
                ;;
            archive-mode) chmod 644 helper || return 96 ;;
            archive-include-mutation)
                python3 - LICENSE <<'MUTATE'
from pathlib import Path
import sys
p = Path(sys.argv[1])
p.write_bytes(p.read_bytes().replace(b'complete', b'COMPLETE', 1))
MUTATE
                ;;
            archive-data-mutation)
                python3 - metadata.json <<'MUTATE'
from pathlib import Path
import sys
p = Path(sys.argv[1])
p.write_bytes(p.read_bytes().replace(b'attempt', b'ATTEMPT', 1))
MUTATE
                ;;
            archive-extra)
                printf 'unrequested archive member\n' > unrequested.txt
                set -- "$@" unrequested.txt
                ;;
        esac
        printf '%s\n' "$PWD" > "$DSR_WS_CASE/$DSR_WS_LABEL.archive-directory"
        printf '%s\n' "$DSR_WS_FAULT" > "$DSR_WS_CASE/$DSR_WS_LABEL.fault-observed"
    fi
    if [[ "$kind" == zip ]]; then
        "$DSR_WS_REAL_ZIP" "$@" || rc=$?
    else
        "$DSR_WS_REAL_TAR" "$@" || rc=$?
    fi
    if $create && [[ "$PWD" == "$ACT_ARTIFACTS_DIR/"* ]]; then
        printf '%s %s\n' "$kind" "$rc" >> "$DSR_WS_CASE/$DSR_WS_LABEL.archiver-status"
        # Model an archiver that reports a write/finalization failure after
        # producing bytes; the archive is made by the genuine tool above.
        [[ "$DSR_WS_FAULT" != archive-exit ]] || return 23
    fi
    return "$rc"
}
tar() { _ws_archiver tar "$@"; }
if [[ "$DSR_WS_FAULT" != missing-zip ]]; then
    zip() { _ws_archiver zip "$@"; }
else
    if command -v zip >/dev/null 2>&1; then exit 97; fi
    printf 'zip unavailable on actual PATH\n' > "$DSR_WS_CASE/$DSR_WS_LABEL.fault-observed"
fi

case "$DSR_WS_OPERATION" in
    native)
        act_run_native_build workspace linux/amd64 1.0.0 "$DSR_WS_RUN" '' '' '' fixture
        ;;
    worker)
        _act_run_target_worker workspace 1.0.0 "$DSR_WS_RUN" linux/amd64 \
            "$DSR_WS_ATTEMPT" "$DSR_WS_CASE/$DSR_WS_LABEL.worker.log" "$DSR_WS_RESULT" \
            false null '{}' '' '' fixture release
        ;;
    receipts) _act_result_artifact_receipts "$(cat "$DSR_WS_RESULT")" ;;
    available) _act_target_result_available "$(cat "$DSR_WS_RESULT")" ;;
    manifest) act_generate_manifest "$(cat "$DSR_WS_RESULT")" "$DSR_WS_MANIFEST" ;;
    *) exit 98 ;;
esac
'''


def prepare(name, extension, naming=None):
    case = work / name
    (case / 'config/repos.d').mkdir(parents=True)
    source = case / 'source'
    (source / 'docs').mkdir(parents=True)
    includes = {'LICENSE': (b'complete license\n', 0o644), 'EMPTY': (b'', 0o644),
                'docs/README.md': (b'workspace installation notes\n', 0o644),
                'install.sh': (b'#!/usr/bin/env bash\nprintf "install\\n"\n', 0o755)}
    for name, (content, mode) in includes.items():
        (source / name).write_bytes(content)
        (source / name).chmod(mode)
    (source / 'build.sh').write_text('''#!/usr/bin/env bash
set -uo pipefail
printf '%s\\n' "$DSR_WS_LABEL" >> "$DSR_WS_CASE/build-events"
cp "$DSR_WS_INPUTS/app" app && cp "$DSR_WS_INPUTS/helper" helper &&
    cp "$DSR_WS_INPUTS/metadata.json" metadata.json && cp "$DSR_WS_INPUTS/verify.sh" verify.sh
''')
    subprocess.run(['git', '-C', str(source), 'init', '-q', '-b', 'main'], check=True)
    subprocess.run(['git', '-C', str(source), 'add', '.'], check=True)
    subprocess.run(['git', '-C', str(source), '-c', 'user.name=DSR fixture',
                    '-c', 'user.email=fixture@example.invalid', '-c', 'commit.gpgsign=false',
                    'commit', '-qm', 'Ordinary workspace archive fixture'], check=True)
    sha = subprocess.check_output(['git', '-C', str(source), 'rev-parse', 'HEAD']).decode().strip()
    save(case / 'config/repos.yaml', {'tools': {}})
    save(case / 'config/hosts.yaml', {'hosts': {'fixture': {
        'platform': 'linux/amd64', 'connection': 'local', 'enabled': True, 'concurrency': 2}}})
    config = {'tool_name': 'workspace', 'repo': 'owner/workspace', 'local_path': str(source),
        'language': 'bash', 'binary_name': 'app', 'build_cmd': 'bash ./build.sh',
        'targets': ['linux/amd64'], 'act_job_map': {'linux/amd64': None},
        'workspace_binaries': ['app', 'helper'], 'archive_format': extension,
        'include_files': list(includes), 'workspace_archive_files': {'linux/amd64': [
            {'name': 'metadata.json', 'executable': False}, {'name': 'verify.sh', 'executable': True}]}}
    if naming is not None:
        config['artifact_naming'] = naming
    save(case / 'config/repos.d/workspace.yaml', config)
    env = dict(os.environ, DSR_CONFIG_DIR=str(case / 'config'),
        DSR_REPOS_FILE=str(case / 'config/repos.yaml'), DSR_HOSTS_FILE=str(case / 'config/hosts.yaml'),
        DSR_STATE_DIR=str(case / 'state'), ACT_REPOS_DIR=str(case / 'config/repos.d'),
        ACT_ARTIFACTS_DIR=str(case / 'artifacts'), ACT_LOGS_DIR=str(case / 'logs'),
        DSR_WS_PROJECT=str(root), DSR_WS_MODULE=str(module), DSR_WS_CASE=str(case),
        DSR_WS_SOURCE=str(source), DSR_WS_RUN=run_id, DSR_WS_REAL_TAR=shutil.which('tar'),
        DSR_WS_REAL_ZIP=shutil.which('zip'), RCH_REQUIRE_REMOTE='0', DSR_NATIVE_OUTPUT_STAGE='0', NO_COLOR='1')
    return case, env, includes, sha


def invoke(context, operation, label, **extra):
    case, env, _, _ = context
    child = dict(env, DSR_WS_LABEL=label, DSR_WS_OPERATION=operation, DSR_WS_FAULT='none',
                 DSR_WS_RESULT=str(case / (label + '.result.json')))
    child.update(extra)
    result = subprocess.run(['bash', '-c', program], env=child, capture_output=True, timeout=75)
    (case / (label + '.' + operation + '.stdout')).write_bytes(result.stdout)
    (case / (label + '.' + operation + '.stderr')).write_bytes(result.stderr)
    return result


def build(context, label, fault='none', operation='native', attempt=1, path=None):
    case, env, includes, _ = context
    inputs = case / ('inputs-' + label)
    inputs.mkdir()
    payloads = {name: (('#!/usr/bin/env bash\nprintf "' + name + ':' + label + '\\n"\n').encode(), 0o755)
                for name in ('app', 'helper')}
    payloads.update({'metadata.json': ((json.dumps({'attempt': label}) + '\n').encode(), 0o644),
                     'verify.sh': (b'#!/usr/bin/env bash\nprintf "verified\\n"\n', 0o755)})
    for name, (content, mode) in payloads.items():
        (inputs / name).write_bytes(content)
        (inputs / name).chmod(mode)
    kwargs = {'DSR_WS_FAULT': fault, 'DSR_WS_INPUTS': str(inputs), 'DSR_WS_ATTEMPT': str(attempt)}
    if path is not None:
        kwargs['PATH'] = path
    process = invoke(context, operation, label, **kwargs)
    result_file = case / (label + '.result.json')
    if operation == 'worker' and result_file.exists():
        result = json.loads(result_file.read_text())
    else:
        rows = [row for row in process.stdout.splitlines() if row.startswith(b'{')]
        result = json.loads(rows[-1]) if rows else {}
        save(result_file, result)
    # Declared non-binary members stay private during collection. Published
    # archive modes are normalized independently of those retained sources.
    expected = dict(includes, **payloads)
    return process.returncode, result, expected


def archive_members(path):
    if path.name.endswith('.zip'):
        with zipfile.ZipFile(path) as archive:
            return {entry.filename: (archive.read(entry), (entry.external_attr >> 16) & 0o777)
                    for entry in archive.infolist()}
    with tarfile.open(path) as archive:
        return {entry.name: (archive.extractfile(entry).read(), entry.mode & 0o777)
                for entry in archive.getmembers()}


def accepted(context, label, outcome):
    code, result, expected = outcome
    paths = result.get('artifact_paths', [])
    good = code == 0 and result.get('status') == 'success' and len(paths) == 1
    private_companions_intact = False
    if good:
        archive = Path(paths[0])
        good = archive_members(archive) == expected
        good = good and result.get('collected_sha256') == hashlib.sha256(archive.read_bytes()).hexdigest()
        good = good and result.get('collected_size_bytes') == archive.stat().st_size
        good = good and bool(result.get('collected_identity'))
        private_companions_intact = all(
            stat.S_IMODE((archive.parent / member).stat().st_mode) == mode and
            (archive.parent / member).read_bytes() == expected[member][0]
            for member, mode in (('metadata.json', 0o600), ('verify.sh', 0o700)))
        # Execute the actual collected Bash payloads; no machine-code-shaped
        # header or architecture validator is substituted for script support.
        for binary in ('app', 'helper'):
            ran = subprocess.run([str(archive.parent / binary)], capture_output=True, timeout=10)
            good = good and ran.returncode == 0 and ran.stdout == (binary + ':' + label + '\n').encode()
    check(label + ': real native Bash build produces one complete archive with frozen bytes and normalized modes', good)
    check(label + ': normalization preserves private collected companion bytes and modes', private_companions_intact)
    return result


def refused(context, label, outcome, expected_code=7):
    code, result, _ = outcome
    check(label + ': failed packaging advertises no primary or companion artifact',
          code == expected_code and result.get('status') == 'failed' and
          result.get('exit_code') == expected_code and result.get('artifact_path', '') == '' and
          result.get('artifact_paths', []) == [] and result.get('additional_artifacts', []) == [] and
          not result.get('collected_sha256'))
    # Native results acquire resume receipts at the real worker boundary.
    # Freeze their actual advertised inventory before checking availability,
    # so an incorrectly successful native result is not rejected merely for
    # lacking worker metadata. Existing worker receipts remain untouched.
    receipt_result = dict(result)
    if 'build_purpose' not in result:
        receipts = invoke(context, 'receipts', label)
        if receipts.returncode == 0:
            receipt_result['resume_artifacts'] = json.loads(receipts.stdout)
    readback = context[0] / (label + '.resume-readback.json')
    save(readback, receipt_result)
    available = invoke(context, 'available', label, DSR_WS_RESULT=str(readback))
    check(label + ': failed attempt cannot be reused as a completed release target', available.returncode != 0)
    return result


for extension in ('tar.gz', 'tar.xz', 'zip'):
    context = prepare('success-' + extension, extension)
    accepted(context, extension, build(context, extension))
    for fault in ('archive-missing', 'archive-mutation', 'archive-mode', 'archive-exit'):
        label = extension + '-' + fault
        context = prepare(label, extension)
        refused(context, label, build(context, label, fault))
        case = context[0]
        observed = case / (label + '.archiver-status')
        check(label + ': genuine archiver ran against the altered collected inputs', observed.exists())
        if fault == 'archive-missing' and observed.exists():
            statuses = observed.read_text().splitlines()
            fields = statuses[0].split() if len(statuses) == 1 else []
            # GNU tar reports 2 here; BSD tar may report 1. Both must be
            # actual nonzero exits, while ZIP's deceptive success is exact.
            expected_status = (fields == ['zip', '0'] if extension == 'zip' else
                               len(fields) == 2 and fields[0] == 'tar' and
                               fields[1].isdigit() and int(fields[1]) != 0)
            archives = list((case / 'artifacts').rglob('*.' + extension))
            partial = len(archives) == 1 and 'helper' not in archive_members(archives[0])
            check(label + ': real archiver leaves a readable partial archive with its genuine exit status',
                  expected_status and partial)

for fault in ('collection-mutation', 'collection-missing', 'archive-extra',
              'archive-include-mutation', 'archive-data-mutation'):
    context = prepare(fault, 'zip')
    refused(context, fault, build(context, fault, fault))
    check(fault + ': fault reached actual native collection or archiving',
          (context[0] / (fault + '.fault-observed')).exists())

context = prepare('occupied-output', 'zip', naming='occupied.zip')
refused(context, 'occupied-output', build(context, 'occupied-output', 'occupied-output'))
occupant = json.loads((context[0] / 'occupied-output.occupant.json').read_text())
retained = Path(occupant['path'])
check('occupied output: existing bytes and inode survive refusal before archiver execution',
      (retained.stat().st_dev, retained.stat().st_ino, hashlib.sha256(retained.read_bytes()).hexdigest()) ==
      (occupant['device'], occupant['inode'], occupant['sha256']) and
      not (context[0] / 'occupied-output.archiver-status').exists())

context = prepare('unknown-format', 'rar')
refused(context, 'unknown-format', build(context, 'unknown-format'))

# The search path contains actual executable tools but no zip executable.
# This checks a missing dependency without pretending a failing zip is absent.
without_zip = work / 'path-without-zip'
without_zip.mkdir()
for directory in os.environ['PATH'].split(os.pathsep):
    if not directory or not Path(directory).is_dir():
        continue
    for entry in Path(directory).iterdir():
        destination = without_zip / entry.name
        if entry.name != 'zip' and not destination.exists() and not destination.is_symlink() and entry.is_file() and os.access(entry, os.X_OK):
            destination.symlink_to(entry.resolve())
context = prepare('missing-zip', 'zip')
refused(context, 'missing-zip', build(context, 'missing-zip', 'missing-zip', path=str(without_zip)))
check('missing zip: dependency absence is observed on the actual search path',
      (context[0] / 'missing-zip.fault-observed').exists())

# Real workers persist the receipts used by resume. A later failed or successful
# retry must not mutate the earlier success, and failed archives never enter it.
context = prepare('worker-retry', 'zip')
first = accepted(context, 'first', build(context, 'first', operation='worker'))
case = context[0]
first_paths = [Path(row['path']) for row in first.get('resume_artifacts', [])]
first_paths.append(case / 'first.result.json')
if first.get('log_file'):
    first_paths.append(Path(first['log_file']))
before = snapshot(first_paths)
failed = refused(context, 'failed', build(context, 'failed', 'archive-missing', operation='worker', attempt=2))
third = accepted(context, 'retry', build(context, 'retry', operation='worker', attempt=3))
check('worker retry: persisted failure and both successes represent genuine execution attempts',
      (case / 'build-events').read_text().splitlines() == ['first', 'failed', 'retry'] and
      not failed.get('resume_artifacts') and bool(first.get('resume_artifacts')) and bool(third.get('resume_artifacts')))
check('worker retry: actual worker receipts retain release purpose and scheduled target identity',
      all(row.get('build_purpose') == 'release' and row.get('publishable') is True and
          row.get('task_key') == 'linux/amd64' and row.get('platform') == 'linux/amd64' and
          row.get('host') == 'fixture' and row.get('method') == 'native' for row in (first, failed, third)))
check('worker retry: prior archive, log and receipt bytes remain immutable',
      snapshot(first_paths) == before and first.get('artifact_paths') != third.get('artifact_paths') and
      invoke(context, 'available', 'first').returncode == 0 and invoke(context, 'available', 'retry').returncode == 0)

inventory = {'tool': 'workspace', 'version': '1.0.0', 'run_id': run_id, 'git_sha': context[3],
             'git_ref': 'v1.0.0', 'status': 'success', 'summary': {'total': 1, 'success': 1, 'failed': 0},
             'duration_seconds': 0, 'targets': [first]}
inventory_file = case / 'inventory.json'
save(inventory_file, inventory)
manifest = case / 'manifest.json'
generated = invoke(context, 'manifest', 'publication', DSR_WS_RESULT=str(inventory_file), DSR_WS_MANIFEST=str(manifest))
rows = json.loads(manifest.read_text()).get('artifacts', []) if generated.returncode == 0 else []
check('publication: complete retained archive reaches the real manifest with its original hash and target',
      generated.returncode == 0 and len(rows) == 1 and rows[0].get('target') == 'linux/amd64' and
      rows[0].get('sha256') == first.get('collected_sha256'))

failure_inventory = dict(inventory, targets=[failed])
if failed.get('status') != 'success':
    failure_inventory.update(status='failed', summary={'total': 1, 'success': 0, 'failed': 1})
failure_file = case / 'failed-inventory.json'
save(failure_file, failure_inventory)
failure_manifest = case / 'failed-manifest.json'
rejected = invoke(context, 'manifest', 'failed-publication', DSR_WS_RESULT=str(failure_file),
                  DSR_WS_MANIFEST=str(failure_manifest))
check('publication: incomplete worker output contributes no release artifact to the real manifest',
      rejected.returncode != 0 or not json.loads(failure_manifest.read_text()).get('artifacts'))

if third.get('artifact_paths'):
    archive = Path(third['artifact_paths'][0])
    with archive.open('ab') as stream:
        stream.write(b'changed after worker completion\n')
    check('resume: changed archive bytes cannot replace the frozen completed attempt',
          invoke(context, 'available', 'retry').returncode != 0)

context = prepare('unhealthy', 'zip')
code, result, _ = build(context, 'unhealthy', 'unhealthy')
check('readiness: explicit host refusal remains code 4 without any build or collection attempt',
      code == 4 and result.get('stage') == 'host_readiness' and result.get('exit_code') == 4 and
      not (context[0] / 'build-events').exists() and not (context[0] / 'artifacts').exists())

print('Native workspace archives: %d checks, %d failures' % (checks, failures), flush=True)
raise SystemExit(1 if failures else 0)
PY
}

if [[ "${1:-}" == --workspace-archives-only ]]; then
    test_native_workspace_archives
    exit $?
fi

# Verify actual archive bytes through production checksum/signing functions and
# the generated installer. Keys are ephemeral; every install is offline. No
# signing, checksum, archive or installer implementation is substituted.
test_native_archive_delivery() {
    local dependency
    for dependency in python3 yq jq tar gzip xz zip unzip minisign; do
        command -v "$dependency" >/dev/null || { printf 'Missing archive delivery dependency: %s\n' "$dependency" >&2; return 3; }
    done
    python3 - "$PROJECT_ROOT" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import platform
import stat
import subprocess
import sys
import tarfile
import tempfile
import zipfile

root = Path(sys.argv[1])
module = Path(os.environ.get('DSR_TEST_ACT_RUNNER', str(root / 'src/act_runner.sh')))
work = Path(tempfile.mkdtemp(prefix='dsr-native-archive-delivery-')).resolve()
print('Retained real archive delivery evidence: ' + str(work), flush=True)
checks = 0
operations = 0


def check(label, condition):
    global checks
    if not condition:
        raise AssertionError(label)
    checks += 1
    print('PASS: ' + label, flush=True)


def invoke(label, arguments, env=None, expected=0):
    global operations
    operations += 1
    result = subprocess.run(list(map(str, arguments)), capture_output=True, timeout=90, env=env)
    (work / ('%03d.stdout' % operations)).write_bytes(result.stdout)
    (work / ('%03d.stderr' % operations)).write_bytes(result.stderr)
    if result.returncode != expected:
        raise AssertionError(label + ': exit %d, expected %d\n%s' % (
            result.returncode, expected, result.stderr.decode(errors='replace')))
    check(label, True)
    return result


def api(label, source, *arguments, env=None):
    return invoke(label, ['bash', '-c', 'source "$1" || exit $?; shift; "$@"',
                         '_', source, *arguments], env=env)


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


host_os = platform.system().lower()
host_arch = {'x86_64': 'amd64', 'aarch64': 'arm64', 'arm64': 'arm64'}.get(platform.machine())
if host_os not in ('linux', 'darwin') or host_arch is None:
    raise SystemExit('Archive delivery integration requires a Linux/macOS amd64/arm64 host')
payload = work / 'payload'
payload.mkdir(mode=0o700)
contents = {'delivery': (b'#!/bin/sh\nprintf "delivery 1.2.3\\n"\n', 0o700),
            'helper': (b'#!/bin/sh\nprintf "helper 1.2.3\\n"\n', 0o700),
            'NOTICE': (b'Archive delivery fixture: redistribution permitted.\n', 0o600)}
for name, (data, mode) in contents.items():
    (payload / name).write_bytes(data)
    (payload / name).chmod(mode)
before = {name: (sha(payload / name), (payload / name).stat().st_ino,
                 stat.S_IMODE((payload / name).stat().st_mode)) for name in contents}
private = work / 'ephemeral.key'
public = work / 'ephemeral.pub'
invoke('generate real ephemeral Minisign key', ['minisign', '-G', '-W', '-s', private, '-p', public])
key = public.read_text().splitlines()[1]

for fmt, producer in (('tar.gz', '_act_stream_workspace_tar_gz'),
                      ('tar.xz', '_act_stream_workspace_tar_xz'),
                      ('zip', '_act_stream_workspace_zip')):
    case = work / fmt
    assets = case / 'assets'
    assets.mkdir(parents=True, mode=0o700)
    config = case / 'config'
    (config / 'repos.d').mkdir(parents=True)
    env = dict(os.environ, DSR_CONFIG_DIR=str(config), DSR_INSTALLER_DIR=str(case / 'generated'), NO_COLOR='1')
    asset_name = 'delivery-1.2.3-%s-%s.%s' % (host_os, host_arch, fmt)
    archive = assets / asset_name
    receipt = api(fmt + ': produce real native archive with held receipt', module,
        '_act_collect_stream_exclusive', archive, '600', producer, payload, *contents, env=env)
    receipt = json.loads(receipt.stdout)
    check(fmt + ': frozen archive hash and size match actual final bytes',
          receipt['sha256'] == sha(archive) and receipt['size_bytes'] == archive.stat().st_size)
    if fmt == 'zip':
        with zipfile.ZipFile(archive) as package:
            observed = {m.filename: (package.read(m), stat.S_IMODE(m.external_attr >> 16))
                        for m in package.infolist()}
    else:
        with tarfile.open(archive) as package:
            entries = package.getmembers()
            observed = {m.name: (package.extractfile(m).read(), m.mode) for m in entries}
            check(fmt + ': tar members have anonymous numeric root ownership',
                  all((m.uid, m.gid, m.uname, m.gname) == (0, 0, '', '') for m in entries))
    check(fmt + ': generated members have normalized modes and original bytes',
          observed == {name: (data, 0o755 if mode & 0o111 else 0o644)
                       for name, (data, mode) in contents.items()})
    checksum = Path(str(archive) + '.sha256')
    signature = Path(str(archive) + '.minisig')
    api(fmt + ': production checksum generation', root / 'src/checksum_sync.sh',
        'checksum_generate', assets, '--output', checksum, env=env)
    api(fmt + ': production strict checksum verification', root / 'src/checksum_sync.sh',
        'checksum_verify', checksum, assets, '--strict', env=env)
    api(fmt + ': production signing with real Minisign', root / 'src/signing.sh',
        'signing_sign_exact', archive, signature, private, key,
        'DSR archive normalization integration', sha(archive), env=env)
    api(fmt + ': production exact signature verification', root / 'src/signing.sh',
        'signing_verify_exact', archive, signature, key, env=env)
    frozen = (sha(archive), archive.stat().st_ino, sha(checksum), sha(signature))
    (config / 'repos.d/delivery.yaml').write_text(json.dumps({
        'tool_name': 'delivery', 'repo': 'example/delivery', 'binary_name': 'delivery',
        'language': 'bash', 'workspace_binaries': ['delivery', 'helper'],
        'archive_format': fmt, 'artifact_naming': '${name}-${version}-${os}-${arch}',
        'minisign_pubkey': key}))
    generated = api(fmt + ': generate actual signed installer', root / 'src/install_gen.sh',
        'install_gen_create', 'delivery', env=env)
    installer = Path(generated.stdout.decode().strip())
    invoke(fmt + ': generated installer parses', ['bash', '-n', installer])
    cache = case / 'cache'
    # Seed the real installer cache helper with the already verified artifact;
    # subsequent main invocations run cache-only, with no network fallback.
    invoke(fmt + ': retain verified bytes with generated cache helper', [
        'bash', '-c', 'source "$1" --help >/dev/null || exit $?; _CACHE_DIR="$2"; '
        '_cache_put "$3" v1.2.3 "$4" "$5"', '_', installer, cache, archive,
        host_os + '/' + host_arch, fmt], env=env)
    prefix = case / 'installed'
    install_args = ['bash', installer, '--version', 'v1.2.3', '--offline',
                    '--cache-dir', cache, '--dir', prefix, '--non-interactive',
                    '--require-signatures', '--json', '--no-skills']
    installed = invoke(fmt + ': install complete family from signed offline cache', install_args, env=env)
    check(fmt + ': generated installer reports both actual payload hashes',
          json.loads(installed.stdout)['status'] == 'success' and
          {row['name']: row['sha256'] for row in json.loads(installed.stdout)['binaries']} ==
          {name: sha(payload / name) for name in ('delivery', 'helper')})
    for name in ('delivery', 'helper'):
        check(fmt + ': installed ' + name + ' bytes and permissions are usable',
              (prefix / name).read_bytes() == contents[name][0] and
              stat.S_IMODE((prefix / name).stat().st_mode) == 0o755)
        invoked = invoke(fmt + ': execute installed ' + name, [prefix / name])
        check(fmt + ': installed ' + name + ' executes expected program',
              invoked.stdout == (name + ' 1.2.3\n').encode())
    check(fmt + ': checksum/signing/install leave archive and sidecars unchanged',
          frozen == (sha(archive), archive.stat().st_ino, sha(checksum), sha(signature)))

    cached = cache / 'delivery/v1.2.3' / (host_os + '-' + host_arch + '.' + fmt)
    installed_before = {name: (sha(prefix / name), (prefix / name).stat().st_ino)
                        for name in ('delivery', 'helper')}
    # A changed payload must fail checksums before installation; recomputing a
    # matching checksum still cannot authorize bytes under the old signature.
    with cached.open('ab') as stream:
        stream.write(b'changed after signing\n')
    rejected = subprocess.run(list(map(str, install_args)), capture_output=True, timeout=90, env=env)
    (case / 'checksum-refusal.stderr').write_bytes(rejected.stderr)
    check(fmt + ': signed offline installer rejects altered archive checksum',
          rejected.returncode != 0 and b'Checksum mismatch' in rejected.stderr)
    Path(str(cached) + '.sha256').write_text(sha(cached) + '  ' + asset_name + '\n')
    rejected = subprocess.run(list(map(str, install_args)), capture_output=True, timeout=90, env=env)
    (case / 'signature-refusal.stderr').write_bytes(rejected.stderr)
    check(fmt + ': recomputed checksum cannot bypass real signature rejection',
          rejected.returncode != 0 and b'Signature verification FAILED' in rejected.stderr)
    check(fmt + ': rejected archives leave installed family bytes and inodes intact',
          installed_before == {name: (sha(prefix / name), (prefix / name).stat().st_ino)
                               for name in ('delivery', 'helper')})

check('all delivery paths preserve private source modes, inodes and bytes', before == {
    name: (sha(payload / name), (payload / name).stat().st_ino,
           stat.S_IMODE((payload / name).stat().st_mode)) for name in contents})
print('Native archive delivery: %d checks passed; real Minisign and offline generated installers' % checks, flush=True)
PY
}

if [[ "${1:-}" == --archive-delivery-only ]]; then
    test_native_archive_delivery
    exit $?
fi

# Controlled admission boundaries through the complete production modules and
# real configuration parsers. Healthy cases stop at transport resolution or
# context export, never at a compiler. Receipts and fixtures are retained.
test_native_host_health_admission() (
    command -v python3 >/dev/null && command -v yq >/dev/null && command -v jq >/dev/null || return 3
    # Pass literal programs as arguments: even a small here-document blocked
    # in heredoc_write on the native macOS Bash used for these tests.
    local boundary_program='
source "$1/src/config.sh" || exit $?
source "$2" || exit $?
shift 2
host_health_is_ready() {
    printf "health:%s\n" "$1" >> "$ADMISSION_EVENTS"
    [[ "$1" != "$ADMISSION_UNHEALTHY" ]]
}
[[ "$ADMISSION_HEALTH" != missing ]] || unset -f host_health_is_ready
selector_choose_host() { printf "selector\n" >> "$ADMISSION_EVENTS"; return 1; }
_act_get_ssh_destination() { printf "destination:%s\n" "$1" >> "$ADMISSION_EVENTS"; return 97; }
_act_ssh_exec() { printf "UNEXPECTED-SSH\n" >> "$ADMISSION_EVENTS"; return 98; }
git_ops_export_build_context() { return 99; }
_act_export_ordinary_git_contexts() { printf "contexts\n" >> "$ADMISSION_EVENTS"; return 99; }
_act_prepare_ordinary_source_root() { printf "UNEXPECTED-STAGING\n" >> "$ADMISSION_EVENTS"; return 98; }
"$@"
'
    python3 -c "
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

root, module = map(Path, sys.argv[1:3])
program = sys.argv[3]
work = Path(tempfile.mkdtemp(prefix='dsr-native-admission-',
                           dir=os.environ.get('DSR_NATIVE_ADMISSION_TEST_ROOT')))
print('Retained native admission evidence:', work, flush=True)
# Fixed before execution: 24 cases, each with status, actual event-sequence,
# and output/namespace checks. A passing boundary is not a successful build.
cases = [
    ('bound-healthy', 'bound', 'healthy'), ('bound-unhealthy', 'bound', 'unhealthy'),
    ('bound-missing', 'bound', 'missing'), ('pin-healthy', 'pin', 'healthy'),
    ('pin-unhealthy', 'pin', 'unhealthy'), ('fallback-healthy', 'fallback', 'healthy'),
    ('fallback-unhealthy', 'fallback', 'unhealthy'), ('disabled-unhealthy', 'disabled', 'unhealthy'),
    ('strict-healthy', 'strict', 'healthy'), ('strict-unhealthy', 'strict', 'unhealthy'),
    ('strict-missing', 'strict', 'missing'), ('strict-missing-root', 'missing-root', 'healthy'),
    ('strict-missing-host', 'missing-host', 'healthy'), ('required-remote', 'required', 'healthy'),
    ('invalid-remote-policy', 'invalid', 'healthy'), ('sync-healthy', 'sync', 'healthy'),
    ('sync-unhealthy', 'sync', 'unhealthy'), ('sync-missing', 'sync', 'missing'),
    ('sync-late-unhealthy', 'late', 'unhealthy'), ('sync-deduplicated', 'duplicate', 'healthy'),
    ('native-act-alias-healthy', 'local-alias', 'healthy'),
    ('native-act-alias-unhealthy', 'local-alias', 'unhealthy'),
    ('native-act-alias-missing', 'local-alias', 'missing'),
    ('act-only-sync', 'act', 'missing'),
]
checks = failures = 0
def check(label, condition):
    global checks, failures
    checks += 1
    failures += not condition
    print(('PASS: ' if condition else 'FAIL: ') + label, flush=True)

watched = [module, root / 'src/config.sh', root / 'src/guardrails.sh',
           root / 'scripts/tests/test_act_runner_native.sh']
def hashes():
    return {str(path): hashlib.sha256(path.read_bytes()).hexdigest() for path in watched}
before = hashes()
(work / 'pre.sha256.json').write_text(json.dumps(before, indent=2) + '\n')
for label, route, health in cases:
    directory = work / label
    config = directory / 'config'
    recipes = config / 'repos.d'
    recipes.mkdir(parents=True)
    source = directory / 'source'
    source.mkdir()
    events = directory / 'events'
    env = dict(os.environ, DSR_CONFIG_DIR=str(config), ACT_CONFIG_DIR=str(config),
               ACT_REPOS_DIR=str(recipes), DSR_HOSTS_FILE=str(config / 'hosts.yaml'),
               DSR_REPOS_FILE=str(config / 'repos.yaml'), DSR_CONFIG_FILE=str(config / 'config.yaml'),
               DSR_STATE_DIR=str(directory / 'state'), DSR_CACHE_DIR=str(directory / 'cache'),
               ADMISSION_EVENTS=str(events), ADMISSION_HEALTH=health,
               ADMISSION_UNHEALTHY=('second' if route == 'late' else 'act' if route == 'local-alias' else 'first') if health == 'unhealthy' else '',
               DSR_DISABLE_HOST_SELECTOR='1' if route == 'disabled' else '0',
               RCH_REQUIRE_REMOTE='1' if route == 'required' else 'bad-policy' if route == 'invalid' else '0',
               NO_COLOR='1')
    hosts = {name: dict(platform='darwin/arm64', connection='ssh', ssh_host=name, enabled=True)
             for name in ['first', 'second', 'act']}
    (config / 'hosts.yaml').write_text(json.dumps(dict(hosts=hosts,
        platform_mapping={'darwin/arm64': 'first'})))
    recipe = dict(local_path=str(source), language='go', targets=['darwin/arm64'],
                  act_job_map={'darwin/arm64': None})
    if route not in ('fallback', 'disabled'):
        recipe['hosts'] = {'darwin/arm64': 'first'}
    if route in ('late', 'duplicate'):
        recipe['targets'].append('darwin/amd64')
        recipe['hosts']['darwin/amd64'] = 'second' if route == 'late' else 'first'
    if route == 'local-alias': recipe['hosts']['darwin/arm64'] = 'act'
    if route == 'act':
        recipe['act_job_map']['darwin/arm64'] = 'fixture-act-job'
    if route not in ('bound', 'strict', 'missing-root', 'missing-host', 'required', 'invalid'):
        (recipes / 'tool.yaml').write_text(json.dumps(recipe))
    if route in ('sync', 'late', 'duplicate', 'local-alias', 'act'):
        arguments = ['act_sync_sources', 'tool', '--stage-ordinary']
        expected = ([] if health == 'missing' else
                    ['health:first', 'health:second'] if route == 'late' else
                    ['health:act'] if route == 'local-alias' else ['health:first'])
        if route == 'act': expected = []
        elif health == 'healthy':
            expected += ['health:act' if route == 'local-alias' else 'health:first', 'contexts']
    else:
        arguments = ['act_run_native_build', 'tool', 'darwin/arm64', 'v0.0.0', 'fixture']
        if route in ('strict', 'missing-root', 'missing-host'):
            arguments += ['' if route == 'missing-root' else '/remote/source', '1' * 40,
                          'v0.0.0', '' if route == 'missing-host' else 'first']
        elif route not in ('pin', 'fallback', 'disabled'):
            arguments += ['', '', '', 'first']
        expected = ['selector'] if route == 'fallback' else []
        if route not in ('missing-root', 'missing-host', 'required', 'invalid'):
            if health != 'missing': expected.append('health:first')
            if health == 'healthy': expected.append('destination:first')
    command = [os.environ.get('BASH', 'bash'), '-c', program, '_', str(root), str(module), *arguments]
    (directory / 'command.json').write_text(json.dumps(command, indent=2) + '\n')
    result = subprocess.run(command, env=env, text=True, capture_output=True,
                            stdin=subprocess.DEVNULL, timeout=20)
    (directory / 'stdout').write_text(result.stdout)
    (directory / 'stderr').write_text(result.stderr)
    (directory / 'exit').write_text(str(result.returncode) + '\n')
    observed = events.read_text().splitlines() if events.exists() else []
    check(label + ' actual exit', result.returncode == (0 if route == 'act' else 4))
    check(label + ' actual ordered admission/boundary calls', observed == expected)
    context_path = directory / 'state/source-contexts'
    try:
        value = json.loads(result.stdout)
    except (ValueError, TypeError):
        value = None
    if route == 'act':
        valid = isinstance(value, dict) and value.get('status') == 'skipped' and not context_path.exists()
    elif route in ('required', 'invalid'):
        valid = isinstance(value, dict) and value.get('reason_code') == (
            'RCH_REQUIRED_NATIVE_UNAVAILABLE' if route == 'required'
            else 'INVALID_RCH_REQUIRE_REMOTE') and not context_path.exists()
    elif route in ('missing-root', 'missing-host'):
        valid = isinstance(value, dict) and value.get('error') == 'Missing strict native source binding' and not context_path.exists()
    elif route in ('sync', 'late', 'duplicate', 'local-alias'):
        valid = isinstance(value, dict) and (value.get('error') == 'Cannot capture ordinary source Git contexts' and context_path.is_dir()
                 if health == 'healthy' else
                 isinstance(value, dict) and value.get('error') == 'Native source host is not ready' and not context_path.exists())
    elif health == 'healthy':
        valid = not result.stdout and not context_path.exists()
    else:
        valid = isinstance(value, dict) and value.get('error') == 'Native build host is not ready' and value.get('host') == 'first' and not context_path.exists()
    check(label + ' structured result and source namespace', valid)
after = hashes()
(work / 'post.sha256.json').write_text(json.dumps(after, indent=2) + '\n')
check('all exact source and test hashes unchanged', before == after)
print(f'Native admission: cases={len(cases)} checks={checks} failures={failures}', flush=True)
sys.exit(bool(failures))
" "$PROJECT_ROOT" "${DSR_TEST_NATIVE_ADMISSION_MODULE:-$SRC_DIR/act_runner.sh}" "$boundary_program"
)

if [[ "${1:-}" == --host-health-admission-tests ]]; then
    test_native_host_health_admission
    exit $?
fi

# Exercise real configuration, source/native consumers, writable-path inventory,
# host observation program, disk policy, and fresh admission. Only raw machine
# capacity and the downstream compiler/cache/transfer boundaries are controlled.
# No fixture compiler result is represented as a successful release build.
test_native_writable_path_admission() (
    command -v python3 >/dev/null && command -v yq >/dev/null && command -v jq >/dev/null || return 3
    python3 - "$PROJECT_ROOT" "${DSR_TEST_NATIVE_ADMISSION_MODULE:-$SRC_DIR/act_runner.sh}" <<'PY'
import concurrent.futures
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import uuid

project, module = map(Path, sys.argv[1:3])
os.umask(0o077)
work = Path(tempfile.mkdtemp(prefix='dsr-native-paths-',
                           dir=os.environ.get('DSR_NATIVE_ADMISSION_TEST_ROOT')))
print('Retained native writable-path evidence:', work, flush=True)
source = work / 'committed-source'
source.mkdir()
(source / 'tracked.txt').write_text('release source fixture\n')
git = ['git', '-C', str(source)]
subprocess.run(git + ['init', '-q', '-b', 'main'], check=True)
subprocess.run(git + ['add', 'tracked.txt'], check=True)
subprocess.run(git + ['-c', 'user.name=DSR Fixture', '-c', 'user.email=fixture@example.invalid',
                     '-c', 'commit.gpgsign=false', 'commit', '-qm', 'Writable path fixture'], check=True)
sha = subprocess.check_output(git + ['rev-parse', 'HEAD'], text=True).strip()

observer = work / 'observe.py'
observer.write_text(r'''import json, os, shlex, sys, types
from pathlib import Path
program = sys.stdin.read()
lines = program.splitlines()
argv = shlex.split(lines[0].split(' <<')[0])
sys.argv = ['probe', *argv[3:]]
code = '\n'.join(lines[1:-1])
case = Path(os.environ['DSR_PATH_CASE'])
selected = os.environ.get('DSR_PATH_FULL', '')
if (case / 'capacity-dropped').exists():
    selected = os.environ['DSR_PATH_DROP']
original_stat = os.stat
def limited(path):
    text = str(path)
    return selected and (text == selected or text.startswith(selected + '/'))
def stat(path, *args, **kwargs):
    result = original_stat(path, *args, **kwargs)
    if limited(path):
        values = list(result)
        values[2] = 987654321
        return os.stat_result(values)
    return result
def statvfs(path):
    available = (2 if limited(path) else 60) * 1024**3
    return types.SimpleNamespace(f_frsize=4096, f_bsize=4096,
                                 f_bavail=available // 4096, f_blocks=100 * 1024**3 // 4096)
os.stat, os.statvfs = stat, statvfs
# Portable controlled Unix observations; the separate host-health suite owns
# native APFS plist/container accounting. Real paths, nearest ancestors and
# directory checks remain production code.
sys.platform = 'linux'
namespace = {'__name__': 'fixture'}
exec(compile(code, 'production-writable-probe', 'exec'), namespace)
namespace['main']()
''')
driver = work / 'driver.sh'
driver.write_text(r'''#!/usr/bin/env bash
set -uo pipefail
source "$DSR_PATH_PROJECT/src/logging.sh" || exit $?
source "$DSR_PATH_PROJECT/src/config.sh" || exit $?
source "$DSR_PATH_PROJECT/src/host_health.sh" || exit $?
source "$DSR_PATH_MODULE" || exit $?
_hh_exec_on_host() {
    if [[ "$4" == *DSR_UNIX_WRITABLE_PY* ]]; then
        local result
        result=$(printf '%s' "$4" | python3 "$DSR_PATH_OBSERVER") || return $?
        printf '%s\n' "$result" >> "$DSR_PATH_CASE/observations.jsonl"
        printf '%s\n' "$result"
    else
        "$BASH" -c "$4"
    fi
}
_act_prepare_unix_private_cargo_home() {
    printf 'prepare:strict\n' >> "$DSR_PATH_CASE/events"
    return 97
}
_act_prepare_unix_nonstrict_cargo_home() {
    printf 'prepare:ordinary\n' >> "$DSR_PATH_CASE/events"
    if [[ "$DSR_PATH_MODE" != drop ]]; then return 97; fi
    printf 'full\n' > "$DSR_PATH_CASE/capacity-dropped"
    jq -nc --arg home "$4" '{cargo_home:$home,receipt_sha256:("1"*64)}'
}
_act_ssh_exec() { printf 'compile\n' >> "$DSR_PATH_CASE/events"; return 97; }
_act_remove_build_stage_root() { return 0; }
_act_sync_strict_checkout() { printf 'sync\n' >> "$DSR_PATH_CASE/events"; return 97; }
_act_sync_source() { printf 'sync\n' >> "$DSR_PATH_CASE/events"; return 97; }
_act_prepare_ordinary_source_root() { printf 'stage\n' >> "$DSR_PATH_CASE/events"; return 97; }
_act_export_ordinary_git_contexts() { printf 'contexts\n' >> "$DSR_PATH_CASE/events"; return 97; }
"$@"
''')

cases = [
    ('strict-source-full', 'strict-sync', 'source', True),
    ('strict-source-healthy', 'strict-sync', 'source', False),
    ('recipe-temp-full', 'native', 'temp', True),
    ('recipe-temp-healthy', 'native', 'temp', False),
    ('ordinary-target-full', 'ordinary-rust', 'cargo_target', True),
    ('ordinary-target-healthy', 'ordinary-rust', 'cargo_target', False),
    ('strict-cache-full', 'strict-rust', 'cargo_cache', True),
    ('strict-cache-healthy', 'strict-rust', 'cargo_cache', False),
    ('ordinary-build-dir-full', 'ordinary-rust', 'cargo_build', True),
    ('strict-build-dir-full', 'strict-rust', 'cargo_build', True),
    ('same-host-second-temp-full', 'sync-two', 'temp', True),
    ('same-host-second-temp-healthy', 'sync-two', 'temp', False),
    ('strict-overridden-paths', 'strict-overridden', 'cargo_target', False),
    ('platform-temp-overrides-global', 'duplicate', 'temp', False),
    ('cache-preparation-fills-target', 'drop', 'cargo_target', True),
    ('relative-temp-in-private-stage', 'relative', 'temp', False),
    ('source-relative-target-overrides-global', 'source-relative', 'cargo_target', False),
    ('source-sibling-full-trailing-slashes', 'source-sibling', 'source_dependency', True),
    ('source-sibling-healthy-trailing-slashes', 'source-sibling', 'source_dependency', False),
    ('go-cache-full', 'go-native', 'go_cache', True),
    ('go-cache-healthy', 'go-native', 'go_cache', False),
    ('go-module-cache-full', 'go-native', 'go_modcache', True),
    ('go-module-cache-healthy', 'go-native', 'go_modcache', False),
    ('go-temp-full', 'go-native', 'go_temp', True),
    ('go-temp-healthy', 'go-native', 'go_temp', False),
    ('go-source-cache-full', 'go-sync', 'go_cache', True),
    ('go-source-cache-healthy', 'go-sync', 'go_cache', False),
    ('go-source-module-cache-full', 'go-sync', 'go_modcache', True),
    ('go-source-module-cache-healthy', 'go-sync', 'go_modcache', False),
    ('go-source-temp-full', 'go-sync', 'go_temp', True),
    ('go-source-temp-healthy', 'go-sync', 'go_temp', False),
    ('go-relative-temp-in-private-stage', 'go-relative', 'go_temp', False),
    ('go-platform-cache-overrides-global', 'go-duplicate', 'go_cache', False),
    ('go-explicit-module-cache-overrides-gopath', 'go-explicit', 'go_modcache', False),
]

def run_case(spec):
    label, route, role, refused = spec
    case = work / label
    config, healthy, full = case / 'config', case / 'healthy', case / 'full'
    for directory in [config / 'repos.d', healthy / 'build', healthy / 'target',
                      case / 'home', case / 'temp', full, case / 'strict/source']:
        directory.mkdir(parents=True)
    target = 'darwin/arm64'
    root = full if refused and route != 'drop' else healthy
    selected = root / {'source': 'snapshots', 'temp': 'new temp',
                       'cargo_target': 'target', 'cargo_cache': 'cargo-cache',
                       'cargo_build': 'intermediates', 'source_dependency': 'dependency',
                       'go_cache': 'go cache', 'go_modcache': 'go-modules',
                       'go_temp': 'go temp'}[role]
    recipe = dict(tool_name='tool', repo='fixture/tool', local_path=str(source),
                  binary_name='tool', build_cmd='printf compiler', language='go',
                  targets=[target], hosts={target: 'fixture'}, act_job_map={target: None})
    real_home = Path.home()
    env = dict(os.environ, DSR_PATH_PROJECT=str(project), DSR_PATH_MODULE=str(module),
               DSR_PATH_OBSERVER=str(observer), DSR_PATH_CASE=str(case), DSR_PATH_MODE=route,
               DSR_PATH_FULL=str(full) if refused and route != 'drop' else '',
               DSR_PATH_DROP=str(healthy / 'target'), HOME=str(case / 'home'), TMPDIR=str(case / 'temp'),
               DSR_CONFIG_DIR=str(config), ACT_CONFIG_DIR=str(config),
               ACT_REPOS_DIR=str(config / 'repos.d'), DSR_HOSTS_FILE=str(config / 'hosts.yaml'),
               DSR_CONFIG_FILE=str(config / 'config.yaml'), DSR_REPOS_FILE=str(config / 'repos.yaml'),
               DSR_CACHE_DIR=str(case / 'cache'), DSR_STATE_DIR=str(case / 'state'),
               ACT_LOGS_DIR=str(case / 'logs'), ACT_ARTIFACTS_DIR=str(case / 'artifacts'),
               DSR_DISABLE_HOST_SELECTOR='1', RCH_REQUIRE_REMOTE='0', NO_COLOR='1')
    if 'RUSTUP_HOME' not in env and (real_home / '.rustup').is_dir():
        env['RUSTUP_HOME'] = str(real_home / '.rustup')
    for name in ['CARGO_HOME', 'CARGO_TARGET_DIR', 'CARGO_BUILD_BUILD_DIR', 'DSR_STRICT_BUILD_ROOT',
                 'DSR_NATIVE_OUTPUT_STAGE', 'DSR_CONFIG_LOADED', 'ACT_REPO_LOCAL_PATH']:
        env.pop(name, None)
    (config / 'hosts.yaml').write_text(json.dumps({'hosts': {'fixture': dict(
        platform='linux/amd64', connection='local', enabled=True, capabilities=[],
        build_root=str(healthy / 'build'))}}))
    run = str(uuid.uuid4())
    args = ['act_run_native_build', 'tool', target, '1.0.0', run, '', '', '', 'fixture']
    expected = 'compile'
    setting = {'temp': 'TMPDIR', 'cargo_target': 'CARGO_TARGET_DIR',
               'cargo_build': 'CARGO_BUILD_BUILD_DIR', 'go_cache': 'GOCACHE',
               'go_modcache': 'GOMODCACHE', 'go_temp': 'GOTMPDIR'}.get(role)
    if setting:
        recipe['env'] = {setting: str(selected)}
    if route in ['ordinary-rust', 'strict-rust', 'strict-overridden', 'drop']:
        recipe['language'] = 'rust'
        recipe['build_cmd'] = 'cargo +stable build --release'
        expected = 'prepare:strict' if route.startswith('strict') else 'prepare:ordinary'
    if route.startswith('strict') and route != 'strict-sync':
        args[5] = str(case / 'strict/source')
    if role == 'cargo_cache':
        recipe['strict_cargo_cache_root'] = str(selected)
    if route == 'strict-overridden':
        env['DSR_PATH_FULL'] = str(full)
        recipe['env'] = {'CARGO_HOME': str(full / 'ignored-home'),
                         'CARGO_TARGET_DIR': str(full / 'ignored-target')}
    if route == 'duplicate':
        recipe['env'] = {'TMPDIR': str(full / 'ignored-temp')}
        recipe['cross_compile'] = {target: {'env': {'TMPDIR': str(healthy / 'new temp')}}}
        env['DSR_PATH_FULL'] = str(full)
    if route == 'relative':
        recipe['env'] = {'TMPDIR': './scratch space'}
        env['DSR_NATIVE_OUTPUT_STAGE'] = '1'
    if route == 'go-sync':
        args = ['act_sync_sources', 'tool', '--stage-ordinary']
        expected = 'contexts'
    if route == 'go-relative':
        recipe['env'] = {'GOTMPDIR': './go scratch space'}
        env['DSR_NATIVE_OUTPUT_STAGE'] = '1'
    if route == 'go-duplicate':
        recipe['env'] = {'GOCACHE': str(full / 'ignored-go-cache')}
        recipe['cross_compile'] = {target: {'env': {'GOCACHE': str(selected)}}}
        env['DSR_PATH_FULL'] = str(full)
    if route == 'go-explicit':
        recipe['env'] = {'GOPATH': str(full / 'unused-go-path'),
                         'GOENV': 'off', 'GOMODCACHE': str(selected)}
        env['DSR_PATH_FULL'] = str(full)
    if route == 'strict-sync':
        recipe['release_contract'] = dict(checksum_sidecar='sha256',
            exact_primary_assets={target: 'tool-aarch64-apple-darwin'})
        env['DSR_STRICT_BUILD_ROOT'] = str(selected)
        args = ['act_sync_sources', 'tool', '--strict-release', '--run-id', run, '--git-sha', sha]
        expected = 'sync'
    if route == 'sync-two':
        second = 'darwin/amd64'
        recipe['targets'].append(second)
        recipe['hosts'][second] = 'fixture'
        recipe['act_job_map'][second] = None
        recipe['env'] = {'TMPDIR': str(healthy / 'first-temp')}
        recipe['cross_compile'] = {second: {'env': {'TMPDIR': str(selected)}}}
        args = ['act_sync_sources', 'tool', '--stage-ordinary']
        expected = 'contexts'
    if route == 'source-relative':
        recipe['language'] = 'rust'
        recipe['env'] = {'CARGO_TARGET_DIR': str(full / 'ignored-target')}
        recipe['cross_compile'] = {target: {'env': {'CARGO_TARGET_DIR': '${HOME}/ignored-relative'}}}
        env['DSR_PATH_FULL'] = str(full)
        args = ['act_sync_sources', 'tool', '--stage-ordinary']
        expected = 'contexts'
    if route == 'source-sibling':
        destination = healthy / 'inplace/source'
        selected = healthy / 'inplace' / source.name
        destination.mkdir(parents=True)
        selected.mkdir()
        env['DSR_PATH_FULL'] = str(selected) if refused else ''
        recipe['host_paths'] = {'fixture': str(destination) + '/'}
        recipe['sibling_crates'] = [{'local_path': str(source) + '/'}]
        args = ['act_sync_sources', 'tool']
        expected = 'sync'
    (config / 'repos.d/tool.yaml').write_text(json.dumps(recipe))
    result = subprocess.run([os.environ.get('BASH', 'bash'), str(driver), *args], env=env,
                            text=True, capture_output=True, timeout=45)
    (case / 'stdout').write_text(result.stdout)
    (case / 'stderr').write_text(result.stderr)
    (case / 'exit').write_text(str(result.returncode) + '\n')
    events = (case / 'events').read_text().splitlines() if (case / 'events').exists() else []
    observation_file = case / 'observations.jsonl'
    observations = [json.loads(line) for line in observation_file.read_text().splitlines()] if observation_file.exists() else []
    requests = [row for value in observations for row in value['roles'] if row.get('requested')]
    checks = []
    if refused:
        checks += [('refuses with the established terminal status', result.returncode == 4),
                   ('stops before source/cache/compiler side effects',
                    events == (['prepare:ordinary'] if route == 'drop' else [])),
                   ('observes the full selected volume with healthy defaults',
                    any(row['role'] == role and row['available_bytes'] == 2 * 1024**3 for row in requests)
                    and all(row['available_bytes'] == 60 * 1024**3
                            for value in observations for row in value['roles'] if not row.get('requested')))]
        if args[0] == 'act_run_native_build':
            try:
                refusal = json.loads(result.stdout)
            except ValueError:
                refusal = {}
            checks += [('native refusal retains its identity and pre-compiler stage',
                        refusal.get('platform') == target and refusal.get('method') == 'native'
                        and refusal.get('host') == 'fixture' and refusal.get('stage') == 'host_readiness'
                        and refusal.get('exit_code') == 4
                        and refusal.get('status') in ('error', 'failed'))]
    else:
        checks += [('healthy selected paths reach existing execution boundary', expected in events),
                   ('healthy path evidence is present', bool(requests)),
                   ('fixture is not misrepresented as successful build', result.returncode != 0)]
    if route in ['strict-overridden', 'duplicate', 'source-relative', 'go-duplicate', 'go-explicit']:
        checks += [('inactive overridden paths are not admitted',
                    all(not row['path'].startswith(str(full)) for row in requests))]
    if route == 'relative':
        checks += [('relative temp resolves inside the actual unique output stage',
                    any(row['role'] == 'temp' and '/dsr-build-tool-darwin-arm64-' in row['path']
                        and row['path'].endswith('/source/scratch space') for row in requests))]
    if route == 'go-relative':
        checks += [('relative Go temp resolves inside the actual unique output stage',
                    any(row['role'] == 'go_temp' and '/dsr-build-tool-darwin-arm64-' in row['path']
                        and row['path'].endswith('/source/go scratch space') for row in requests))]
    if role.startswith('go_') and route != 'go-relative':
        checks += [('selected Go role retains the actual destination',
                    any(row['role'] == role and row['path'] == str(selected) for row in requests))]
    if route == 'source-sibling':
        checks += [('sibling probe matches dirname/basename transfer semantics',
                    any(row['role'] == 'source_dependency' and row['path'] == str(selected)
                        for row in requests))]
    if route == 'drop':
        try:
            receipt = json.loads(result.stdout)
        except ValueError:
            receipt = {}
        checks += [('late refusal records failed build without artifact or final-cache authority',
                    receipt.get('status') == 'failed' and receipt.get('exit_code') == 4
                    and receipt.get('artifact_paths') == [] and receipt.get('artifact_path') == ''
                    and 'build command was not started' in receipt.get('error', '')
                    and 'final' not in receipt.get('cargo_isolation', {}).get('dependency_cache', {}))]
    if route.startswith('sync') or route in ['strict-sync', 'go-sync']:
        checks += [('refused plan leaves no source context or snapshot',
                    not refused or (not (case / 'state/source-contexts').exists()
                                    and not selected.exists()))]
    return [(label + ': ' + check, valid) for check, valid in checks]

results = []
with concurrent.futures.ThreadPoolExecutor(max_workers=4) as executor:
    for case_checks in executor.map(run_case, cases):
        results += case_checks
for label, valid in results:
    print(('PASS: ' if valid else 'FAIL: ') + label, flush=True)

# Resolver controls exercise actual literal/precedence decisions without a
# compiler or synthetic health verdict. Paths with spaces/single quotes remain
# literal; shell expansion and Cargo templates cannot masquerade as evidence.
resolver_start = len(results)
def resolve(environment, absolute_only=False, language='rust'):
    command = ['bash', '-c', 'source "$1"; shift; _act_native_writable_paths_json "$@"',
               '_', str(module), '/planned/source', '/planned/stage/source', environment,
               language, '', '[]', str(absolute_only).lower()]
    return subprocess.run(command, text=True, capture_output=True, timeout=10)

literal = resolve("TMPDIR=/unused\nTMPDIR=./scratch space\nCARGO_BUILD_BUILD_DIR=objects")
try:
    rows = json.loads(literal.stdout)
except ValueError:
    rows = []
results.append(('resolver last assignment and actual cwd',
                literal.returncode == 0 and
                {'role': 'temp', 'path': '/planned/stage/source/scratch space'} in rows and
                {'role': 'cargo_build', 'path': '/planned/stage/source/objects'} in rows))
quoted = resolve("TMPDIR=/scratch/John's directory")
results.append(('literal single quotes and spaces remain supported', quoted.returncode == 0))
for label, environment in [
    ('variable expansion', 'TMPDIR=/scratch/$HOME'),
    ('command substitution', 'TMPDIR=/scratch/$(touch refused)'),
    ('backtick substitution', 'TMPDIR=/scratch/' + chr(96) + 'false' + chr(96)),
    ('double quote shell syntax', 'TMPDIR=/scratch/"redirect"'),
    ('backslash shell syntax', 'TMPDIR=/scratch/escape\\space'),
    ('Cargo build-directory templates', 'CARGO_BUILD_BUILD_DIR={cargo-cache-home}/build'),
]:
    response = resolve(environment)
    results.append((label + ' is refused before path observation',
                    response.returncode == 4 and not response.stdout))
for label, environment in [
    ('relative Go build cache', 'GOCACHE=cache'),
    ('relative Go module cache', 'GOMODCACHE=modules'),
    ('disabled required Go build cache', 'GOCACHE=off'),
    ('Go cache variable expansion', 'GOCACHE=/scratch/$HOME'),
    ('Go module cache command substitution', 'GOMODCACHE=/scratch/$(touch refused)'),
    ('Go temp shell expansion', 'GOTMPDIR=${HOME}/tmp'),
]:
    response = resolve(environment, absolute_only=True, language='go')
    results.append((label + ' is refused before source observation',
                    response.returncode == 4 and not response.stdout))
for label, environment, expected in [
    ('Go cache last assignment', "GOCACHE=/ignored\nGOCACHE=/scratch/John's cache",
     [{'role': 'go_cache', 'path': "/scratch/John's cache"}]),
    ('explicit empty Go paths retain target defaults', 'GOCACHE=\nGOMODCACHE=\nGOTMPDIR=', []),
    ('GOENV off still leaves GOROOT go.env defaults unclaimed',
     'GOENV=off\nGOMODCACHE=\nGOPATH=/first/:/unused', []),
    ('GOPATH does not invent an inherited module cache override', 'GOENV=off\nGOPATH=/first', []),
    ('GOPATH does not invent a persisted module cache override', 'GOMODCACHE=\nGOPATH=/first', []),
    ('explicit module cache takes precedence over GOPATH',
     'GOENV=off\nGOMODCACHE=/selected\nGOPATH=/unused',
     [{'role': 'go_modcache', 'path': '/selected'}]),
    ('unused Go install directory does not gate go build', 'GOBIN=/unused', []),
]:
    response = resolve(environment, language='go')
    try:
        rows = json.loads(response.stdout)
    except ValueError:
        rows = []
    results.append((label, response.returncode == 0 and
                    [row for row in rows if row['role'].startswith('go_')] == expected))
for label, valid in results[resolver_start:]:
    print(('PASS: ' if valid else 'FAIL: ') + label, flush=True)
failures = sum(not valid for _, valid in results)
print(f'Native writable paths: cases={len(cases)} checks={len(results)} failures={failures}', flush=True)
sys.exit(bool(failures))
PY
)

if [[ "${1:-}" == --host-writable-path-tests ]]; then
    test_native_writable_path_admission
    exit $?
fi

# Real selector and health-cache readers over explicitly controlled machine
# observations. Transport boundaries stop before staging or compilation; these
# checks do not assert that the fixture hosts or their disks actually exist.
test_native_host_capability_admission() (
    unset -f yq ssh scp rsync config_get_host_for_platform selector_choose_host host_health_is_ready
    command -v yq >/dev/null && command -v jq >/dev/null || return 3
    local work
    work=$(mktemp -d "${DSR_NATIVE_ADMISSION_TEST_ROOT:-${TMPDIR:-/tmp}}/dsr-native-capabilities.XXXXXXXX") || return 1
    printf 'Retained native capability evidence: %s\n' "$work"
    export DSR_CONFIG_DIR="$work/config" DSR_CACHE_DIR="$work/cache" DSR_STATE_DIR="$work/state"
    export DSR_HOSTS_FILE="$DSR_CONFIG_DIR/hosts.yaml" DSR_CONFIG_FILE="$DSR_CONFIG_DIR/config.yaml"
    export DSR_REPOS_FILE="$DSR_CONFIG_DIR/repos.yaml" ACT_CONFIG_DIR="$DSR_CONFIG_DIR"
    export ACT_REPOS_DIR="$DSR_CONFIG_DIR/repos.d" RCH_REQUIRE_REMOTE=0 DSR_DISABLE_HOST_SELECTOR=0
    mkdir -p "$ACT_REPOS_DIR" "$DSR_CACHE_DIR" "$work/source" || return 1
    source "$SRC_DIR/config.sh" || return 1
    source "$SRC_DIR/host_health.sh" || return 1
    source "$SRC_DIR/host_selector.sh" || return 1
    source "$SRC_DIR/act_runner.sh" || return 1
    local checks=0 failures=0 result status capability program
    _cap_check() {
        local label="$1"; shift
        checks=$((checks + 1))
        if "$@"; then printf 'PASS: %s\n' "$label"
        else failures=$((failures + 1)); printf 'FAIL: %s\n' "$label"; fi
    }
    _cap_recipe() {
        jq -nc --arg command "$1" --arg host "${2:-}" --arg source "$work/source" '
            {language:"go",local_path:$source,build_cmd:$command,binary_name:"tool",
             targets:["linux/amd64"],act_job_map:{"linux/amd64":null}} +
            (if $host == "" then {} else {hosts:{"linux/amd64":$host}} end)
        ' > "$ACT_REPOS_DIR/tool.yaml"
    }
    printf '%s\n' '{"hosts":{
        "incapable":{"platform":"linux/amd64","connection":"ssh","ssh_host":"incapable.invalid","concurrency":8,"capabilities":["rust","go","bun","node"]},
        "capable":{"platform":"linux/amd64","connection":"ssh","ssh_host":"capable.invalid","concurrency":1,"capabilities":["rust","go","bun","node"]}},
        "platform_mapping":{"linux/amd64":"incapable"}}' > "$DSR_HOSTS_FILE" || return 1
    _cap_seed() {
        local hostname="$1" supported="$2" host fingerprint receipt disk concurrent_builds
        host=$(_hh_get_host_config "$hostname") || return 1
        fingerprint=$(_hh_admission_fingerprint "$host") || return 1
        concurrent_builds=$(_hh_disk_concurrency "$host") || return 1
        # Supply complete controlled capacity observations, then let the real
        # policy classify them for each host's configured build count. These
        # fixtures isolate compiler capability, not disk-evidence validation.
        disk=$(jq -nc '
            [{role:"root",path:"/"}, {role:"home",path:"/fixture/home"},
             {role:"build_root",path:"/var/tmp"},
             {role:"cargo_home",path:"/fixture/home/.cargo"}, {role:"temp",path:"/tmp"}] |
            {requested_paths:[],roles:map(. + {probe_path:.path,
                filesystem_id:"1",capacity_group:"filesystem:1",usage_percent:50,
                available_bytes:214748364800,total_bytes:429496729600})}
        ' | _hh_writable_storage_verdict null '[]' "$concurrent_builds") || return 1
        receipt=$(jq -nc --arg hostname "$hostname" --arg fingerprint "$fingerprint" \
            --argjson supported "$supported" --argjson disk "$disk" '
            {hostname:$hostname,platform:"linux/amd64",description:"Controlled scheduling fixture",
             connection:"ssh",status:"ok",healthy:true,errors:0,warnings:0,
             admission_fingerprint:$fingerprint,checked_at:"fixture",
             checks:{connectivity:{reachable:true},disk_space:$disk,docker:{},clock_drift:{},
                toolchains:(["rust","go","bun","node"] | map(. as $cap |
                    {key:$cap,value:{status:(if $supported | index($cap) then "ok" else "missing" end),version:"fixture"}}) | from_entries)}}
        ') || return 1
        _hh_init_cache && _hh_cache_write "$hostname" "$receipt"
    }
    _cap_seed incapable '[]' && _cap_seed capable '["rust","go","bun","node"]' || return 1
    _hh_check_connectivity() { printf 'UNEXPECTED-PROBE\n' >> "$work/events"; return 98; }
    _act_get_ssh_destination() { printf 'destination:%s\n' "$1" >> "$work/events"; return 97; }
    _act_ssh_exec() { printf 'UNEXPECTED-TRANSPORT\n' >> "$work/events"; return 98; }
    _act_export_ordinary_git_contexts() { printf 'UNEXPECTED-CONTEXT\n' >> "$work/events"; return 98; }
    _act_prepare_ordinary_source_root() { printf 'UNEXPECTED-STAGING\n' >> "$work/events"; return 98; }
    result=$(selector_choose_host --target linux/amd64) || return 1
    _cap_check 'unfiltered scheduling would prefer the incapable host' test "$result" = incapable
    for program in cargo go bun node; do
        _cap_recipe "$program build" || return 1
        capability="$program"; [[ "$program" != cargo ]] || capability=rust
        result=$(_act_native_host_capability tool linux/amd64) || return 1
        _cap_check "$program uses its actual command capability" test "$result" = "$capability"
        result=$(act_get_native_host linux/amd64 tool) || return 1
        _cap_check "$program selects the capable host over the preferred incapable host" test "$result" = capable
    done
    for program in 'cargo +nightly build' '/opt/toolchain/cargo build' 'bash build.sh' 'rustc main.rs'; do
        _cap_recipe "$program" || return 1
        result=$(_act_native_host_capability tool linux/amd64) || return 1
        _cap_check "$program retains its own toolchain admission" test -z "$result"
    done
    for capability in PATH RUSTUP_TOOLCHAIN; do
        jq -nc --arg key "$capability" --arg source "$work/source" '
            {language:"rust",local_path:$source,build_cmd:"cargo build",env:{($key):"selected"}}
        ' > "$ACT_REPOS_DIR/tool.yaml" || return 1
        result=$(_act_native_host_capability tool linux/amd64) || return 1
        _cap_check "$capability selection does not require an unrelated ambient compiler" test -z "$result"
    done
    for capability in global platform; do
        jq -nc --arg scope "$capability" '
            {build_cmd:"go build"} +
            (if $scope == "global" then {env:false}
             else {cross_compile:{"linux/amd64":{env:[]}}} end)
        ' > "$ACT_REPOS_DIR/tool.yaml" || return 1
        status=0
        result=$(_act_native_host_capability tool linux/amd64 2> "$work/invalid-env.stderr") || status=$?
        _cap_check "$capability malformed env refuses capability selection" test "$status" -eq 4
        _cap_check "$capability malformed env has an actionable diagnostic" grep -q 'invalid environment configuration' "$work/invalid-env.stderr"
    done
    _cap_recipe 'go build' incapable || return 1
    result=$(act_get_native_host linux/amd64 tool) || return 1
    _cap_check 'an explicit host pin is never silently retargeted' test "$result" = incapable
    status=0
    result=$(act_run_native_build tool linux/amd64 v1.0.0 fixture) || status=$?
    _cap_check 'pinned missing compiler refuses native build before transport' test "$status" -eq 4
    _cap_check 'native compiler refusal identifies the pinned host' jq -e '.host == "incapable" and .error == "Native build host is not ready"' <<< "$result"
    status=0
    result=$(act_sync_sources tool --stage-ordinary) || status=$?
    _cap_check 'pinned missing compiler refuses source staging' test "$status" -eq 4
    _cap_check 'source compiler refusal precedes context namespace creation' test ! -e "$DSR_STATE_DIR/source-contexts"
    _cap_recipe 'go build' || return 1
    status=0
    result=$(DSR_DISABLE_HOST_SELECTOR=1 act_run_native_build tool linux/amd64 v1.0.0 fixture) || status=$?
    _cap_check 'static fallback cannot bypass required compiler admission' test "$status" -eq 4
    status=0
    result=$(act_run_native_build tool linux/amd64 v1.0.0 fixture '' '' '' incapable) || status=$?
    _cap_check 'a bound host cannot bypass required compiler admission' test "$status" -eq 4
    _cap_seed capable '["go"]' || return 1
    jq -nc --arg source "$work/source" '
        {language:"go",local_path:$source,build_cmd:"go build",targets:["linux/amd64","linux/arm64"],
         act_job_map:{"linux/amd64":null,"linux/arm64":null},hosts:{"linux/amd64":"capable","linux/arm64":"capable"},
         cross_compile:{"linux/arm64":{build_cmd:"bun build"}}}
    ' > "$ACT_REPOS_DIR/tool.yaml" || return 1
    status=0
    result=$(act_sync_sources tool --stage-ordinary) || status=$?
    _cap_check 'shared staging checks each target toolchain on the same host' test "$status" -eq 4
    _cap_check 'all incapable native paths stop before probes or transport' test ! -e "$work/events"
    jq -nc --arg source "$work/source" '
        {language:"go",local_path:$source,build_cmd:"go build",targets:["linux/amd64"],act_job_map:{"linux/amd64":"workflow"}}
    ' > "$ACT_REPOS_DIR/tool.yaml" || return 1
    result=$(unset -f host_health_is_ready; act_sync_sources tool --stage-ordinary) || return 1
    _cap_check 'act-only source routing does not require native compilers' jq -e '.status == "skipped"' <<< "$result"
    _cap_recipe 'go build' || return 1
    status=0
    result=$(act_run_native_build tool linux/amd64 v1.0.0 fixture) || status=$?
    _cap_check 'capable native host reaches the existing transport boundary' test "$(cat "$work/events")" = destination:capable
    _cap_recipe 'cargo build' || return 1
    printf 'nightly\n' > "$work/source/rust-toolchain" || return 1
    result=$(_act_native_host_capability tool linux/amd64) || return 1
    _cap_check 'project-selected Rust toolchain avoids ambient default admission' test -z "$result"
    # This negative supplies output together with failure. No toolchain success
    # or Windows execution is inferred from the controlled process boundary.
    result=$(
        _hh_exec_on_host() { printf 'diagnostic before failure\n'; return 9; }
        _hh_check_toolchains fixture local '' 'rust go' linux/amd64
    ) || return 1
    _cap_check 'failed compiler probes cannot become healthy from stdout' jq -e '.rust.status == "missing" and .go.status == "missing"' <<< "$result"
    result=$(
        _hh_exec_on_host() {
            bash -c 'cargo() { return 127; }; rustc() { printf "rustc fixture\n"; }; eval "$1"' _ "$4"
        }
        _hh_check_toolchains fixture local '' rust linux/amd64
    ) || return 1
    _cap_check 'rustc without Cargo cannot admit a Cargo build host' jq -e '.rust.status == "missing"' <<< "$result"
    local host fingerprint old_receipt old_contract old_fingerprint
    host=$(_hh_get_host_config incapable) || return 1
    fingerprint=$(_hh_admission_fingerprint "$host") || return 1
    old_receipt=$(_hh_cache_read incapable) || return 1
    # Retain the historical v5 contract after percentage-only errors were
    # removed; do not depend on a threshold absent from the current policy.
    old_contract=$(jq -ncS --argjson host "$host" --arg disk_warn "$_HH_DISK_WARN_THRESHOLD" \
        --arg disk_error "95" --arg disk_min_free "$_HH_DISK_MIN_FREE_BYTES" \
        --arg clock_warn "$_HH_CLOCK_DRIFT_WARN" --arg ssh_timeout "$_HH_SSH_TIMEOUT" \
        --arg command_timeout "$_HH_CMD_TIMEOUT" '
        {schema:"dsr-host-admission-v5",host:$host,policy:{disk_warn:$disk_warn,disk_error:$disk_error,
         clock_warn:$clock_warn,disk_min_free_bytes:$disk_min_free,ssh_timeout:$ssh_timeout,command_timeout:$command_timeout}}'
    ) || return 1
    if command -v sha256sum >/dev/null; then
        old_fingerprint=$(printf '%s\n' "$old_contract" | sha256sum) || return 1
    else
        old_fingerprint=$(printf '%s\n' "$old_contract" | shasum -a 256) || return 1
    fi
    old_receipt=$(jq --arg fingerprint "${old_fingerprint%% *}" '.admission_fingerprint=$fingerprint' <<< "$old_receipt") || return 1
    _hh_cache_write incapable "$old_receipt" || return 1
    status=0
    _hh_cache_get incapable "$fingerprint" >/dev/null || status=$?
    _cap_check 'prior rustc-only v5 evidence is refused by the real cache reader' test "$status" -ne 0
    printf 'Native capability checks: %s passed, %s failed\n' "$((checks-failures))" "$failures"
    [[ "$failures" == 0 ]]
)

if [[ "${1:-}" == --host-capability-admission-tests ]]; then
    test_native_host_capability_admission
    exit $?
fi

# Actual native entry-point refusals only: no compiler, SSH, substituted
# backend, cleanup or fake successful RCH receipt. This is not native-build
# qualification. Run only after the release wave's external admission gates.
if [[ "${1:-}" == --rch-required-refusal-tests ]]; then
    source "$SRC_DIR/act_runner.sh"
    ACT_REPOS_DIR="$PROJECT_ROOT/.__rch_policy_no_configuration"
    [[ ! -e "$ACT_REPOS_DIR" && ! -L "$ACT_REPOS_DIR" ]] || exit 1
    policy_health_root=$(mktemp -d) || exit 1
    policy_health_trace="$policy_health_root/health-calls"
    printf 'Retained policy admission trace: %s\n' "$policy_health_root"
    host_health_is_ready() { printf '%s\n' "$1" >> "$policy_health_trace"; }
    # "act" is this native function's local-host alias; these calls stop
    # before compilation and do not invoke a workflow runner.
    for policy in 1 true TRUE yes YeS on enabled EnAbLeD $' \ttrue\r\n'; do
        for platform in linux/amd64 linux/arm64 darwin/amd64 darwin/arm64 windows/amd64; do
            policy_status=0
            policy_result=$(RCH_REQUIRE_REMOTE="$policy" act_run_native_build \
                no-config-policy-case "$platform" v0.0.0 unused "" "" "" act) || policy_status=$?
            printf '%s\n' "$policy_result" >&2
            [[ "$policy_status" -eq 4 ]] || exit 1
            printf '%s\n' "$policy_result" | jq -se --arg platform "$platform" '
                length == 1 and .[0].status == "error" and .[0].exit_code == 4 and
                .[0].platform == $platform and
                .[0].reason_code == "RCH_REQUIRED_NATIVE_UNAVAILABLE" and
                .[0].error == "RCH-required native execution is unavailable; no build dispatched"
            ' >/dev/null || exit 1
        done
    done
    [[ ! -e "$policy_health_trace" ]] || exit 1
    for policy in definitely-not-a-boolean $'\xc2\xa01\xc2\xa0'; do
        policy_status=0
        policy_result=$(RCH_REQUIRE_REMOTE="$policy" act_run_native_build \
            no-config-policy-case linux/amd64 v0.0.0 unused "" "" "" act) || policy_status=$?
        printf '%s\n' "$policy_result" >&2
        [[ "$policy_status" -eq 4 ]] || exit 1
        # Locale-dependent trimming may recognize Unicode whitespace; either
        # refusal must still precede configuration and direct compilation.
        printf '%s\n' "$policy_result" | jq -se --arg policy "$policy" '
            length == 1 and .[0].status == "error" and .[0].exit_code == 4 and
            .[0].platform == "linux/amd64" and
            (if $policy == "definitely-not-a-boolean" then
                .[0].reason_code == "INVALID_RCH_REQUIRE_REMOTE"
             else
                (.[0].reason_code == "INVALID_RCH_REQUIRE_REMOTE" or
                 .[0].reason_code == "RCH_REQUIRED_NATIVE_UNAVAILABLE")
             end)
        ' >/dev/null || exit 1
    done
    [[ ! -e "$policy_health_trace" ]] || exit 1
    policy_expected_health_calls=0
    for policy in '' 0 false FaLsE no OFF disabled $' \tfalse\r\n'; do
        policy_status=0
        policy_result=$(RCH_REQUIRE_REMOTE="$policy" act_run_native_build \
            no-config-policy-case linux/amd64 v0.0.0 unused "" "" "" act) || policy_status=$?
        printf '%s\n' "$policy_result" >&2
        [[ "$policy_status" -eq 4 ]] || exit 1
        printf '%s\n' "$policy_result" | jq -se '
            length == 1 and .[0].status == "error" and .[0].exit_code == 4 and
            .[0].reason_code == null and (.[0].error | startswith("Config not found:"))
        ' >/dev/null || exit 1
        ((policy_expected_health_calls+=1))
        [[ $(wc -l < "$policy_health_trace") -eq "$policy_expected_health_calls" ]] || exit 1
    done
    # Parsed recipe-environment tests, not YAML/CLI/native-release proof.
    for policy_environment in \
        'RCH_REQUIRE_REMOTE=1' \
        $'RCH_REQUIRE_REMOTE=0\nRCH_REQUIRE_REMOTE=true' \
        $'RCH_REQUIRE_REMOTE=true\nRCH_REQUIRE_REMOTE=0' \
        $'OTHER=value\nRCH_REQUIRE_REMOTE= EnAbLeD \nRCH_DISABLED=1'; do
        policy_status=0
        policy_result=$(RCH_REQUIRE_REMOTE=0 dsr_native_rch_environment_policy \
            linux/amd64 "$policy_environment") || policy_status=$?
        printf '%s\n' "$policy_result" >&2
        [[ "$policy_status" -eq 4 ]] || exit 1
        printf '%s\n' "$policy_result" | jq -se '
            length == 1 and .[0].status == "error" and .[0].exit_code == 4 and
            .[0].platform == "linux/amd64" and
            .[0].reason_code == "RCH_REQUIRED_NATIVE_UNAVAILABLE"
        ' >/dev/null || exit 1
    done
    for policy_environment in '' 'OTHER=value' \
        $'RCH_REQUIRE_REMOTE=0\nOTHER=value\nRCH_REQUIRE_REMOTE=disabled'; do
        policy_status=0
        policy_result=$(dsr_native_rch_environment_policy \
            linux/amd64 "$policy_environment") || policy_status=$?
        [[ "$policy_status" -eq 0 && -z "$policy_result" ]] || exit 1
    done
    [[ ! -e "$ACT_REPOS_DIR" && ! -L "$ACT_REPOS_DIR" ]] || exit 1
    printf 'Native RCH-policy refusal cases completed; no build or source namespace created\n'
    exit 0
fi

# Real recipe parsing, not substituted yq/native/compiler output. Supply an
# existing admitted retention root; this mode never cleans up or builds.
if [[ "${1:-}" == --rch-env-validation-tests ]]; then
    command -v yq >/dev/null || exit 3
    command -v jq >/dev/null || exit 3
    recipe_test_root="${DSR_RCH_ENV_TEST_ROOT:-}"
    [[ "$recipe_test_root" == /* && -d "$recipe_test_root" && ! -L "$recipe_test_root" ]] || exit 4
    source "$SRC_DIR/act_runner.sh" || exit 3
    ACT_REPOS_DIR=$(mktemp -d "$recipe_test_root/dsr-recipe-policy.XXXXXXXX") || exit 1
    printf 'Retained recipe fixtures: %s\n' "$ACT_REPOS_DIR"
    printf '%s\n' 'language: rust' 'derive_cargo_build_target: false' \
        'env: {RCH_REQUIRE_REMOTE: "1"}' \
        'cross_compile: {"linux/amd64": {env: {RCH_REQUIRE_REMOTE: "0"}}}' > "$ACT_REPOS_DIR/required.yaml"
    recipe_result=$(act_get_build_env required linux/amd64) || exit 1
    printf '%s\n' "$recipe_result" >&2
    [[ "$recipe_result" == RCH_REQUIRE_REMOTE=1$'\n'RCH_REQUIRE_REMOTE=0$'\n'* ]] || exit 1
    recipe_status=0
    recipe_policy=$(dsr_native_rch_environment_policy linux/amd64 "$recipe_result") || recipe_status=$?
    printf '%s\n' "$recipe_policy" >&2
    [[ "$recipe_status" -eq 4 ]] || exit 1
    jq -se 'length==1 and .[0].reason_code=="RCH_REQUIRED_NATIVE_UNAVAILABLE"' <<< "$recipe_policy" >/dev/null || exit 1
    printf '%s\n' 'language: rust' 'derive_cargo_build_target: false' 'env: {}' > "$ACT_REPOS_DIR/empty.yaml"
    recipe_result=$(act_get_build_env empty linux/amd64) || exit 1
    dsr_native_rch_environment_policy linux/amd64 "$recipe_result" || exit 1
    printf '%s\n' 'env: [' > "$ACT_REPOS_DIR/broken-yaml.yaml"
    printf '%s\n' 'env: {BROKEN: {nested: value}}' > "$ACT_REPOS_DIR/broken-global.yaml"
    printf '%s\n' 'env: {RCH_REQUIRE_REMOTE: "1"}' \
        'cross_compile: {"linux/amd64": {env: {BROKEN: {nested: value}}}}' > "$ACT_REPOS_DIR/broken-platform.yaml"
    for recipe in broken-yaml broken-global broken-platform; do
        recipe_status=0
        recipe_result=$(act_get_build_env "$recipe" linux/amd64) || recipe_status=$?
        printf '%s\n' "$recipe_result" >&2
        [[ "$recipe_status" -eq 4 && -z "$recipe_result" ]] || exit 1
    done
    printf 'Recipe policy/parser cases completed; no native build qualified\n'
    exit 0
fi

# Retained, non-destructive cache tests. The compilation lane must be invoked
# through RCH/DSR; the ordinary lane runs no compiler or build command.
if [[ "${1:-}" == --strict-cargo-cache-tests || "${1:-}" == --strict-cargo-cache-cargo-tests ]]; then
    source "$SRC_DIR/act_runner.sh"
    # Matches the native host launcher; the Cargo test mode belongs on RCH/DSR.
    export RCH_CARGO_WRAPPER_BYPASS=1 RCH_DISABLED=1
    cache_test_root=$(mktemp -d /var/tmp/dsr-cargo-cache-test.XXXXXXXX) || exit 1
    cache_test_root=$(cd "$cache_test_root" && pwd -P)
    printf 'Retained cache fixture: %s\n' "$cache_test_root"
    mkdir -m 700 "$cache_test_root/cache" "$cache_test_root/source" || exit 1
    printf '[package]\nname="cache_probe"\nversion="0.1.0"\nedition="2021"\n' > "$cache_test_root/source/Cargo.toml"
    mkdir "$cache_test_root/source/src" || exit 1
    printf 'fn main() {}\n' > "$cache_test_root/source/src/main.rs"
    printf 'version = 4\n[[package]]\nname = "cache_probe"\nversion = "0.1.0"\n' > "$cache_test_root/source/Cargo.lock"
    cache_contract='{"tool":"cache-test","platform":"native","profile":"dev","command":"fixture"}'
    cache_test_mode="$1"
    cache_run() (
        cd "$cache_test_root/source" || exit 1
        export CARGO_TARGET_DIR="$cache_test_root/$1"
        cache_command="$2"
        if [[ "$cache_test_mode" == --strict-cargo-cache-tests ]]; then
            # Supply an actual direct Cargo invocation for selection without
            # compiling; the remaining fixture exercises custody/detachment.
            cache_command='cargo metadata --frozen --format-version=1 >/dev/null; '"$cache_command"
        fi
        bash -c "$(_act_strict_cargo_cache_script "$cache_test_root/cache" "$cache_contract" "$cache_command")"
    )
    if [[ "$1" == --strict-cargo-cache-cargo-tests ]]; then
        mkdir -p "$cache_test_root/dep/src" "$cache_test_root/source/src" || exit 1
        cat > "$cache_test_root/dep/Cargo.toml" <<'EOF'
[package]
name="cache_dep"
version="0.1.0"
edition="2021"
EOF
        printf 'pub fn value() -> u32 { 42 }\n' > "$cache_test_root/dep/src/lib.rs"
        printf '\n[dependencies]\ncache_dep={path="../dep"}\n' >> "$cache_test_root/source/Cargo.toml"
        cat > "$cache_test_root/source/Cargo.lock" <<'EOF'
version = 4
[[package]]
name = "cache_dep"
version = "0.1.0"
[[package]]
name = "cache_probe"
version = "0.1.0"
dependencies = ["cache_dep"]
EOF
        printf 'fn main() { println!("first:{}", cache_dep::value()); }\n' > "$cache_test_root/source/src/main.rs"
        # A distinct immutable source path; the stable dependency simulates the
        # unchanged registry source. Precreate ALL snapshots before compilation:
        # newer mtimes would conceal stale workspace artifacts in Cargo's cache.
        cp -R "$cache_test_root/source" "$cache_test_root/second-source" || exit 1
        printf 'fn main() { println!("other:{}", cache_dep::value()); }\n' > "$cache_test_root/second-source/src/main.rs"
        cp -R "$cache_test_root/source" "$cache_test_root/invalid-source" || exit 1
        printf 'compile_error!("planted cache stale-output refusal");\n' > "$cache_test_root/invalid-source/src/main.rs"
        cp -R "$cache_test_root/source" "$cache_test_root/script-source" || exit 1
        mkdir -p "$cache_test_root/script-dep/src" || exit 1
        cp "$cache_test_root/dep/Cargo.toml" "$cache_test_root/script-dep/Cargo.toml" || exit 1
        printf 'include!(concat!(env!("OUT_DIR"), "/generated.rs"));\n' > "$cache_test_root/script-dep/src/lib.rs"
        printf '42\n' > "$cache_test_root/script-dep/input.txt"
        cat > "$cache_test_root/script-dep/build.rs" <<'EOF'
fn main() {
    println!("cargo::rerun-if-changed=input.txt");
    let input = std::fs::read_to_string("input.txt").unwrap();
    std::fs::write(std::path::Path::new(&std::env::var("OUT_DIR").unwrap()).join("generated.rs"),
        format!("pub fn value() -> u32 {{ {} }}", input.trim())).unwrap();
}
EOF
        cat > "$cache_test_root/script-source/Cargo.toml" <<'EOF'
[package]
name="cache_probe"
version="0.1.0"
edition="2021"
[dependencies]
cache_dep={path="../script-dep", optional=true}
EOF
        python3 - "$cache_test_root" <<'PY' || exit 1
import os, pathlib, sys
root = pathlib.Path(sys.argv[1])
for name in ('source', 'second-source', 'invalid-source', 'dep', 'script-source', 'script-dep'):
    for path in (root / name).rglob('*'):
        if path.is_file():
            os.utime(path, ns=(1_000_000_000, 1_000_000_000))
assert (root / 'source/src/main.rs').stat().st_size == (root / 'second-source/src/main.rs').stat().st_size
PY
        cache_run first 'cargo build --frozen --message-format=json' > "$cache_test_root/first.jsonl" || exit 1
        [[ "$("$cache_test_root/first/debug/cache_probe")" == first:42 ]] || exit 1
        (
            cd "$cache_test_root/second-source" || exit 1
            export CARGO_TARGET_DIR="$cache_test_root/second"
            bash -c "$(_act_strict_cargo_cache_script "$cache_test_root/cache" "$cache_contract" 'cargo build --offline --message-format=json')"
        ) > "$cache_test_root/second.jsonl" || exit 1
        [[ "$("$cache_test_root/second/debug/cache_probe")" == other:42 ]] || exit 1
        python3 - "$cache_test_root/second.jsonl" <<'PY' || exit 1
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1]) if line.startswith('{')]
assert any(row.get('reason') == 'compiler-artifact' and row['target']['name'] == 'cache_dep' and row['fresh'] for row in rows)
assert any(row.get('reason') == 'compiler-artifact' and row['target']['name'] == 'cache_probe' and not row['fresh'] for row in rows)
PY
        if (
            cd "$cache_test_root/invalid-source" || exit 1
            export CARGO_TARGET_DIR="$cache_test_root/failed"
            bash -c "$(_act_strict_cargo_cache_script "$cache_test_root/cache" "$cache_contract" 'cargo build --offline --message-format=json')"
        ) > "$cache_test_root/failed.jsonl"; then
            echo 'FAIL: invalid source accepted' >&2; exit 1
        fi
        [[ ! -e "$cache_test_root/failed/debug/cache_probe" && ! -e "$cache_test_root/failed.cache-receipt.json" ]] || exit 1
        [[ "$("$cache_test_root/first/debug/cache_probe")" == first:42 ]] || exit 1
        if (
            cd "$cache_test_root/script-source" || exit 1
            export CARGO_TARGET_DIR="$cache_test_root/script-final"
            bash -c "$(_act_strict_cargo_cache_script "$cache_test_root/cache" "$cache_contract" 'cargo build --frozen --all-features --message-format=json')"
        ) > "$cache_test_root/script.jsonl" 2> "$cache_test_root/script.stderr"; then
            echo 'FAIL: transitive build script accepted' >&2; exit 1
        fi
        cat "$cache_test_root/script.stderr"
        grep -q 'strict cache does not support build scripts' "$cache_test_root/script.stderr" || exit 1
        [[ ! -e "$cache_test_root/script-final" && ! -e "$cache_test_root/script-final.cache-receipt.json" ]] || exit 1
        echo 'PASS: equal-old-timestamp dependency reuse, changed marker, failed-build refusal, transitive build-script refusal'
        exit 0
    fi
    cache_run first 'mkdir -p "$CARGO_BUILD_BUILD_DIR" "$CARGO_TARGET_DIR"; printf first > "$CARGO_BUILD_BUILD_DIR/shared"; ln "$CARGO_BUILD_BUILD_DIR/shared" "$CARGO_TARGET_DIR/result"' || exit 1
    python3 - "$cache_test_root" <<'PY' || exit 1
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
receipt = json.loads((root / 'first.cache-receipt.json').read_text())
assert (root / 'first/result').stat().st_nlink == 1
(pathlib.Path(receipt['build_dir']) / 'shared').write_text('changed-cache')
assert (root / 'first/result').read_text() == 'first'
PY
    cache_run same 'mkdir -p "$CARGO_BUILD_BUILD_DIR" "$CARGO_TARGET_DIR"' || exit 1
    (export RUSTFLAGS='--cfg dsr_cache_changed'; cache_run changed 'mkdir -p "$CARGO_BUILD_BUILD_DIR" "$CARGO_TARGET_DIR"') || exit 1
    (cache_contract='{"tool":"cache-test","platform":"native","profile":"dev","command":"changed"}'; cache_run configured 'mkdir -p "$CARGO_BUILD_BUILD_DIR" "$CARGO_TARGET_DIR"') || exit 1
    python3 - "$cache_test_root" <<'PY' || exit 1
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
def key(name):
    return json.loads((root / (name + '.cache-receipt.json')).read_text())['namespace']
assert key('first') == key('same')
assert key('first') != key('changed')
assert key('first') != key('configured')
PY
    cache_run holder 'mkdir -p "$CARGO_BUILD_BUILD_DIR" "$CARGO_TARGET_DIR"; touch "$CARGO_TARGET_DIR/ready"; sleep 3' &
    holder_pid=$!
    for _ in {1..100}; do
        [[ -e "$cache_test_root/holder/ready" ]] && break
        sleep 0.05
    done
    [[ -e "$cache_test_root/holder/ready" ]] || exit 1
    if cache_run contender ':'; then
        echo 'FAIL: concurrent custody admitted' >&2; exit 1
    fi
    wait "$holder_pid" || exit 1
    ln -s "$cache_test_root/cache" "$cache_test_root/unsafe" || exit 1
    if (
        cd "$cache_test_root/source" || exit 1
        export CARGO_TARGET_DIR="$cache_test_root/unsafe-target"
        bash -c "$(_act_strict_cargo_cache_script "$cache_test_root/unsafe" "$cache_contract" 'cargo metadata --frozen --format-version=1 >/dev/null; :')"
    ); then
        echo 'FAIL: symlink cache admitted' >&2; exit 1
    fi
    if cache_run first ':'; then
        echo 'FAIL: nonfresh final target admitted' >&2; exit 1
    fi
    mkdir "$cache_test_root/fake-bin" || exit 1
    # Same version output is insufficient: this unknown launcher injects a
    # build flag while forwarding version probes unchanged. No build is run.
    real_launcher=$(command -v cargo)
    printf '#!/bin/sh\nexport RUSTFLAGS="--cfg injected_by_unknown_wrapper"\nexec "%s" "$@"\n' "$real_launcher" > "$cache_test_root/fake-bin/cargo"
    chmod 700 "$cache_test_root/fake-bin/cargo" || exit 1
    if (export PATH="$cache_test_root/fake-bin:$PATH"; cache_run unknown-wrapper ':'); then
        echo 'FAIL: same-version unknown compiler script admitted' >&2; exit 1
    fi
    [[ ! -e "$cache_test_root/unknown-wrapper.cache-receipt.json" ]] || exit 1
    if (export RUSTC_WRAPPER="$cache_test_root/fake-bin/cargo"; cache_run rustc-wrapper ':'); then
        echo 'FAIL: explicit rustc wrapper admitted' >&2; exit 1
    fi
    if cache_run linked-final 'mkdir -p "$CARGO_BUILD_BUILD_DIR"; ln -s "$CARGO_BUILD_BUILD_DIR" "$CARGO_TARGET_DIR"'; then
        echo 'FAIL: linked final target admitted' >&2; exit 1
    fi
    [[ ! -e "$cache_test_root/linked-final.cache-receipt.json" ]] || exit 1
    echo 'PASS: namespace reuse/flags/config invalidation, hardlink detachment, exclusive custody, unsafe path/nonfresh output/unknown and rustc wrapper/linked final refusal'
    exit 0
fi

# Colors
if [[ -z "${NO_COLOR:-}" && -t 2 ]]; then
    RED=$'\033[0;31m'
    GREEN=$'\033[0;32m'
    YELLOW=$'\033[0;33m'
    NC=$'\033[0m'
else
    RED='' GREEN='' YELLOW='' NC=''
fi

PASS_COUNT=0
FAIL_COUNT=0

log_pass() { echo -e "${GREEN}PASS${NC} $1"; ((PASS_COUNT+=1)); }
log_fail() { echo -e "${RED}FAIL${NC} $1"; ((FAIL_COUNT+=1)); }
log_test() { echo -e "\n${YELLOW}===${NC} $1 ${YELLOW}===${NC}"; }

# Create mock directories
MOCK_DIR=$(mktemp -d)
export DSR_CONFIG_DIR="$MOCK_DIR"
export DSR_CONFIG_FILE="$MOCK_DIR/config.yaml"
export DSR_REPOS_FILE="$MOCK_DIR/repos.yaml"
unset DSR_HOSTS_FILE
export ACT_LOGS_DIR="$MOCK_DIR/logs"
export ACT_ARTIFACTS_DIR="$MOCK_DIR/artifacts"
export ACT_REPOS_DIR="$MOCK_DIR/repos.d"
export ACT_CONFIG_DIR="$MOCK_DIR"
export RCH_REQUIRE_REMOTE=0

# State capture files (avoids subshell variable loss)
SSH_ARGS_FILE="$MOCK_DIR/ssh_args.txt"
SCP_ARGS_FILE="$MOCK_DIR/scp_args.txt"
SSH_EXIT_CODE_FILE="$MOCK_DIR/ssh_exit_code.txt"
SCP_EXIT_CODE_FILE="$MOCK_DIR/scp_exit_code.txt"
RAW_SSH_ARGS_FILE="$MOCK_DIR/raw_ssh_args.txt"
RSYNC_ARGS_FILE="$MOCK_DIR/rsync_args.txt"
RAW_SSH_EXIT_CODE_FILE="$MOCK_DIR/raw_ssh_exit_code.txt"
RSYNC_EXIT_CODE_FILE="$MOCK_DIR/rsync_exit_code.txt"

mkdir -p "$ACT_LOGS_DIR" "$ACT_ARTIFACTS_DIR" "$ACT_REPOS_DIR"

# Default exit codes (can be overridden per test)
echo "0" > "$SSH_EXIT_CODE_FILE"
echo "0" > "$SCP_EXIT_CODE_FILE"
echo "0" > "$RAW_SSH_EXIT_CODE_FILE"
echo "0" > "$RSYNC_EXIT_CODE_FILE"

# Focused regression lanes can compare an archived src/ tree with the working
# module without undoing either tree.
# shellcheck source=../../src/act_runner.sh
source "${DSR_NATIVE_ENV_MODULE:-${DSR_NATIVE_FAILURE_MODULE:-$SRC_DIR/act_runner.sh}}"
# This suite controls host state and SSH command construction. Real host-health
# qualification belongs to its integration suite; admission regressions above
# explicitly exercise healthy, unhealthy, and missing implementations.
host_health_is_ready() { return 0; }
# act_runner.sh derives ACT_CONFIG_DIR/ACT_REPOS_DIR from DSR_CONFIG_DIR at
# source time, which silently pointed this suite's `touch`/`rm -f` of
# tool.yaml and frankenterm.yaml at the operator's real ~/.config/dsr/repos.d.
# Re-assert the fixture directories and refuse to run otherwise.
export ACT_CONFIG_DIR="$MOCK_DIR" ACT_REPOS_DIR="$MOCK_DIR/repos.d"
[[ "$ACT_REPOS_DIR" == "$MOCK_DIR"/* ]] || { echo "ACT_REPOS_DIR is not isolated: $ACT_REPOS_DIR" >&2; exit 1; }

# Decode a `-EncodedCommand` payload back to the PowerShell text so mocks can
# assert on the script the host would actually run (mirrors the helper in
# test_act_orchestration.sh). A cmd.exe line wrapped by
# _act_windows_cmd_via_powershell is unwrapped to the cmd line itself.
_test_decode_remote_command() {
    local command="$1" decoded inner
    if [[ "$command" == '# DSR_UNIX_BUILD_GUARD'* ]]; then
        # Command-construction fixtures inspect the original build program;
        # test_act_runner.sh executes the supervisor and its processes for real.
        inner="${command#*dsr_build_program = \"}"
        inner="${inner%%\"*}"
        printf '%s' "$inner" | base64 -d
        return
    fi
    if [[ "$command" == powershell\ -NoProfile\ -NonInteractive\ * ||
          "$command" == pwsh\ -NoProfile\ -NonInteractive\ * ]]; then
        decoded=$(_act_windows_command_script "$command") || return 1
        if [[ "$decoded" == *"[IO.File]::Open("* && "$decoded" == *"Launcher digest mismatch"* ]]; then
            decoded=$(printf '%s' "$decoded" | python3 -c '
import hashlib, pathlib, re, sys
match = re.search(r"\$held=\[IO\.File\]::Open\(\x27((?:[^\x27]|\x27\x27)*)\x27,", sys.stdin.read())
if match is None:
    raise SystemExit("missing staged launcher path")
remote = match[1].replace("\x27\x27", "\x27")
key = hashlib.sha256(remote.encode()).hexdigest()
sys.stdout.buffer.write((pathlib.Path(sys.argv[1]) / "staged-launchers" / key).read_bytes())
' "$MOCK_DIR") || return 1
        fi
        if [[ "$decoded" == *'$dsrBuildScript='* ]]; then
            decoded=$(printf '%s' "$decoded" | python3 -c '
import re, sys
source = sys.stdin.read()
match = re.search(r"(?m)^\$dsrBuildScript=\x27((?:[^\x27]|\x27\x27)*)\x27\n\$dsrBuildDirectoryHandles=", source)
if match is None:
    raise SystemExit("missing guarded build script")
sys.stdout.write(match[1].replace("\x27\x27", "\x27"))
') || return 1
        fi
        decoded="${decoded#\[Console\]::OutputEncoding=\[Text.UTF8Encoding\]::new\(\)\; }"
        decoded="${decoded#\$ProgressPreference=\'SilentlyContinue\'; }"
        if [[ "$decoded" == "\$ErrorActionPreference='Stop'; \$c=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('"* ]]; then
            inner="${decoded#*FromBase64String(\'}"
            inner="${inner%%\'*}"
            printf '%s' "$inner" | base64 -d 2>/dev/null
            return 0
        fi
        printf '%s' "$decoded"
        return 0
    fi
    printf '%s' "$command"
}

# ============================================================================
# Mock Functions (override after sourcing act_runner.sh)
# ============================================================================

# Mock logging
_log_info()  { :; }  # Silent for tests
_log_error() { :; }
_log_ok()    { :; }
_log_warn()  { :; }

# Run commands directly so shell-function mocks for ssh/rsync are honored.
_act_run_with_timeout() {
    local _seconds="$1"
    shift
    "$@"
}

# Transport evidence only: the source authentication integration tests run the
# real registry/Git proof gate. Keep every digest distinct so the coordinator
# cannot accidentally substitute cache or toolchain authority for this proof.
_test_native_dependency_sources() {
    jq -nc '{schema_version:1,kind:"dsr-cargo-dependency-sources",
        sha256:("8" * 64),metadata_sha256:("7" * 64),
        package_count:2,root_count:2,file_count:4,size_bytes:128,
        authentication:{lockfile_sha256:("9" * 64),locked_archive_packages:1,
            locked_git_packages:1,workspace_snapshot_packages:0}}'
}

_test_native_windows_toolchain() {
    jq -nc --arg source "$1" --arg triple "${MOCK_COMPANION_NATIVE_TRIPLE:-x86_64-pc-windows-msvc}" '
        def tool($name; $digest): {program:$name,selected_path:("C:/Rust/bin/" + $name + ".exe"),
            selected_sha256:($digest * 64),selected_kind:"executable",version:($name + " 1.0.0")};
        {schema_version:1,cwd:$source,target_triple:$triple,linker_variable:null,
         tools:{cargo:(tool("cargo";"a") + {resolved_path:"C:/Rust/toolchains/stable/bin/cargo.exe",
             resolved_sha256:("d"*64),resolved_kind:"executable"}),
             rustc:tool("rustc";"b"),linker:tool("link";"c")},
         selection:{rustup_toolchain:"stable",cargo_commands:["build"],
             cargo_config:[{path:($source + "/.cargo/config.toml"),sha256:("e"*64)}]}}'
}

# Mock _act_ssh_exec - captures args to file
_act_ssh_exec() {
    local host="$1"
    local cmd
    cmd=$(_test_decode_remote_command "$2")
    if [[ "$cmd" == *DSR_GO_OUTPUT_PROBE* || "$cmd" == *Get-GoSourceControls* ]]; then
        # Synthetic worker metadata for the command-construction suite only.
        # The --go-outputs-only lane compiles and observes real Go packages.
        # Record this transport separately so compiler guard assertions still
        # count the one actual build invocation, not its metadata observation.
        printf 'GO_OUTPUT_PROBE_HOST:%s\nGO_OUTPUT_PROBE_TIMEOUT:%s\n' \
            "$host" "${3:-0}" >> "$SSH_ARGS_FILE"
        local probe_status
        probe_status=$(cat "$SSH_EXIT_CODE_FILE")
        if [[ "$probe_status" -eq 0 ]]; then
            jq -nc --arg name "${MOCK_BINARY_NAME:-tool}" \
                '[{directory:false,packages:({Name:"main",ImportPath:("fixture/"+$name)}|tojson)}]'
        fi
        return "$probe_status"
    fi
    if [[ "$2" == '# DSR_UNIX_BUILD_GUARD'* ]]; then
        printf 'UNIX_GUARD_TIMEOUT:%s\n' "${3:-0}" >> "$SSH_ARGS_FILE"
    fi
    # Append for subshell-safe capture: a build now issues follow-up exec
    # calls (stage-root cleanup) and the build command must stay recorded.
    # Prefix every line so get_ssh_cmd retains the complete PowerShell command,
    # including the body and tail of embedded functions.
    printf '%s\n' "HOST:$host" >> "$SSH_ARGS_FILE"
    local command_line
    while IFS= read -r command_line || [[ -n "$command_line" ]]; do
        printf 'CMD:%s\n' "$command_line" >> "$SSH_ARGS_FILE"
    done <<< "$cmd"
    # Select the compiler request by its transport boundary, independent of
    # how the generated environment cleanup enumerates inherited selectors.
    if [[ -n "${SDK_COMMAND_FILE:-}" && "$2" == '# DSR_UNIX_BUILD_GUARD'* ]]; then
        printf '%s\n' "$cmd" > "$SDK_COMMAND_FILE"
    fi
    local exit_code
    exit_code=$(cat "$SSH_EXIT_CODE_FILE")
    # Controlled transport outcomes for the failure-evidence integration lane.
    # The native entry point, log ownership, validation and collector remain
    # real. No compiler, SSH connection, or signing operation runs here.
    if [[ -n "${MOCK_NATIVE_EVENT_FILE:-}" ]]; then
        if [[ "$2" == '# DSR_UNIX_BUILD_GUARD'* ]]; then
            printf 'build_execution %s\n' "${3:-0}" >> "$MOCK_NATIVE_EVENT_FILE"
            printf 'controlled build stdout\n'
            printf 'controlled build stderr\n' >&2
            return "${MOCK_NATIVE_BUILD_EXIT_CODE:-0}"
        elif [[ "$cmd" == *'dsr_verified_sources='* && "$cmd" != *DSR_PRIVATE_CACHE_SEED* ]]; then
            printf 'source_verification %s\n' "${3:-0}" >> "$MOCK_NATIVE_EVENT_FILE"
            printf 'controlled source verifier stdout\n'
            printf 'controlled source verifier stderr\n' >&2
            return "${MOCK_SOURCE_VERIFY_EXIT_CODE:-0}"
        elif [[ "$cmd" == *DSR_TOOLCHAIN_IDENTITY_PY* && "$cmd" == *'-I - record '* ]]; then
            printf 'toolchain_observation %s\n' "${3:-0}" >> "$MOCK_NATIVE_EVENT_FILE"
            printf 'controlled toolchain observer stderr\n' >&2
            case "${MOCK_NATIVE_OBSERVER_RESULT:-valid}" in
                timeout) return 124 ;;
                transport_error) return 255 ;;
                malformed) printf '{"unexpected":"observation"}\n'; return 0 ;;
            esac
        elif [[ "$cmd" == *DSR_PRIVATE_CACHE_SEED* && "$cmd" != *DSR_PRIVATE_CACHE_COMPARE* ]]; then
            printf 'cargo_final_verification %s\n' "${3:-0}" >> "$MOCK_NATIVE_EVENT_FILE"
            printf 'controlled Cargo final verifier stderr\n' >&2
            case "${MOCK_NATIVE_FINAL_CARGO_RESULT:-valid}" in
                timeout) return 124 ;;
                transport_error) return 4 ;;
                malformed) printf '{"unexpected":"cache inventory"}\n'; return 0 ;;
            esac
        elif [[ "$cmd" == *DSR_TOOLCHAIN_IDENTITY_PY* && "$cmd" == *'-I - read '* ]]; then
            printf 'toolchain_final_verification %s\n' "${3:-0}" >> "$MOCK_NATIVE_EVENT_FILE"
            printf 'controlled toolchain final verifier stderr\n' >&2
            case "${MOCK_NATIVE_FINAL_TOOLCHAIN_RESULT:-valid}" in
                timeout) return 124 ;;
                mismatch)
                    jq '.tools.rustc.selected_sha256 = ("6" * 64)' "$MOCK_DIR/toolchain-observation.json"
                    return $?
                    ;;
            esac
        elif [[ "$cmd" =~ ^cat\ \'/[^\']+\.cache-receipt\.json\'$ ]]; then
            printf 'cache_receipt_verification %s\n' "${3:-0}" >> "$MOCK_NATIVE_EVENT_FILE"
            printf 'controlled cache receipt stderr\n' >&2
            if [[ "${MOCK_NATIVE_CACHE_RECEIPT_RESULT:-valid}" == malformed ]]; then
                jq -nc '{namespace:("a"*64),final_output_policy:"not-detached"}'
                return $?
            fi
        fi
    fi
    if [[ "$cmd" == *'dsr_verified_sources='* && "$cmd" != *DSR_PRIVATE_CACHE_SEED* &&
          -n "${MOCK_SOURCE_VERIFY_EXIT_CODE:-}" ]]; then
        return "$MOCK_SOURCE_VERIFY_EXIT_CODE"
    fi
    # Compilation itself is a transport boundary in this shell suite. The
    # PowerShell context suite executes the shared launcher and Cargo for real.
    if [[ "$cmd" == *'$dsrBuildResult=Invoke-DsrCargoContext -Context $dsrContext -Operation Build'* ]]; then
        return "$exit_code"
    fi
    # Exercise the actual Windows orchestration; only remote filesystem/cache
    # responses are fixtures here. test_cargo_cache_windows.ps1 runs the helper
    # and generated admission scripts against real files and Cargo.
    # Ordinary compiler launchers source the same helper definitions. Only a
    # cache operation requests a cache receipt from the worker.
    if [[ "$exit_code" -eq 0 && "$cmd" == *'=Invoke-DsrCargoCache -Operation '* ]]; then
        local cache_home="" cache_source="" cache_suffix="" cache_mode=private-copy cache_receipt cache_context=false
        local source_prefix="\$dsrPhysicalSource=(Get-Item -LiteralPath '"
        local suffix_prefix="\$dsrStrictHome=Join-Path \$dsrSourceParent '"
        while IFS= read -r command_line; do
            case "$command_line" in
                "$source_prefix"*)
                    cache_source=${command_line#"$source_prefix"}
                    cache_source=${cache_source%%\'*}
                    ;;
                "$suffix_prefix"*)
                    cache_suffix=${command_line#"$suffix_prefix"}
                    cache_suffix=${cache_suffix%\'}
                    ;;
                "Assert-DsrCargoHome -Path '"*)
                    cache_home=${command_line#"Assert-DsrCargoHome -Path '"}
                    cache_home=${cache_home%\'}
                    ;;
            esac
        done <<< "$cmd"
        if [[ "$cmd" == *'$dsrPrivateSummary | ConvertTo-Json'* ]]; then
            [[ -n "$cache_source" && -n "$cache_suffix" ]] || return 99
            cache_home="${cache_source%/*}/$cache_suffix"
            cache_context=true
        elif [[ "$cmd" == *'$dsrFinal | ConvertTo-Json'* ]]; then
            cache_mode=inventory
        elif [[ "$cmd" != *'$dsrSummary | ConvertTo-Json'* ]]; then
            return 99
        fi
        [[ -n "$cache_home" ]] || return 99
        cache_receipt="$cache_home/.dsr-cache-seed.json"
        [[ "$cache_mode" != inventory ]] || cache_receipt="$cache_home.final.json"
        jq -nc --arg home "$cache_home" --arg mode "$cache_mode" --arg receipt "$cache_receipt" \
            --argjson context "$cache_context" --argjson sources "$(_test_native_dependency_sources)" \
            --argjson toolchain "$(_test_native_windows_toolchain "$cache_source")" \
            '{schema_version:1, mode:$mode, cargo_home:$home, receipt_path:$receipt,
              receipt_sha256:("3" * 64), inventory_sha256:("4" * 64), caches:["git","registry"],
              file_count:2, size_bytes:10}
             + (if $context then {dependency_sources:$sources,toolchain:$toolchain,cargo_context:{schema_version:1,
                 fingerprint:("5" * 64),receipt_sha256:("6" * 64)},
                 selection:{kind:"cargo-lock-downloads",lockfile_sha256:$sources.authentication.lockfile_sha256,
                     registry_packages:1,git_revisions:[("a" * 40)]}} else {} end)'
        return 0
    fi
    # These command-construction tests return explicit transport receipts.
    # test_strict_cargo_private_cache.sh executes the real preparation, Cargo
    # mutation, final inventory and refusal paths on actual private inodes.
    # These remain synthetic command-construction receipts. The real
    # test_toolchain_identity.sh observes executables and private file inodes.
    if [[ "$exit_code" -eq 0 && "$cmd" == *DSR_TOOLCHAIN_IDENTITY_PY* &&
          ( "$cmd" == *'-I - record '* || "$cmd" == *'-I - read '* ) ]]; then
        local identity_cwd="" identity_target="x86_64-unknown-linux-gnu" identity_json
        if [[ "$cmd" == *'-I - record '* ]]; then
            [[ "$cmd" =~ cd\ \'([^\']+)\'\; ]] || return 99
            identity_cwd="${BASH_REMATCH[1]}"
            if [[ "$cmd" =~ CARGO_BUILD_TARGET=([^\"\;[:space:]]+) ]]; then
                identity_target="${BASH_REMATCH[1]}"
            fi
        else
            # The real consumer requires the coordinator's exact original
            # observation; this fixture preserves the last record response.
            cat "$MOCK_DIR/toolchain-observation.json"
            return 0
        fi
        identity_json=$(jq -nc --arg cwd "$identity_cwd" --arg target "$identity_target" '
            def tool($name): {program: $name, selected_path: ("/fixture/bin/" + $name),
                selected_sha256: ("5" * 64), selected_kind: "executable", version: ($name + " 1.0.0")};
            {schema_version: 1, cwd: $cwd, target_triple: $target, linker_variable: null,
             tools: {cargo: tool("cargo"), rustc: tool("rustc"), linker: tool("cc")}}') || return 99
        printf '%s\n' "$identity_json" > "$MOCK_DIR/toolchain-observation.json"
        jq -nc --argjson identity "$identity_json" \
            '{identity:$identity,pin:{sha256:("5"*64),identity:"1:2:33152:1:1000:1000:100:123:123"}}'
        return 0
    fi
    if [[ "$exit_code" -eq 0 && "$cmd" =~ ^cat\ \'/[^\']+\.cache-receipt\.json\'$ ]]; then
        jq -nc '{namespace:("a"*64),final_output_policy:"fresh-run-target-detached-under-custody"}'
        return 0
    fi
    # Ordinary builds prepare a private stage-root cache the same way.
    if [[ "$exit_code" -eq 0 && "$cmd" == *'dsr_seed_summary=$(_cargo_cache_run snapshot "$ambient_home"'* ]]; then
        local nonstrict_home=""
        while IFS= read -r command_line; do
            [[ "$command_line" == "_dsr_cargo_home_guard '"* ]] || continue
            nonstrict_home=${command_line#"_dsr_cargo_home_guard '"}
            nonstrict_home=${nonstrict_home%\'}
        done <<< "$cmd"
        [[ -n "$nonstrict_home" ]] || return 99
        jq -nc --arg home "$nonstrict_home" \
            '{schema_version:1, mode:"private-copy", cargo_home:$home,
              receipt_path:($home + "/.dsr-cache-seed.json"), receipt_sha256:("3" * 64),
              inventory_sha256:("4" * 64), caches:[], file_count:0, size_bytes:0}'
        return 0
    fi
    if [[ "$exit_code" -eq 0 && ( "$cmd" == *DSR_PRIVATE_CACHE_COMPARE* ||
                                  "$cmd" == *DSR_PRIVATE_CACHE_SEED* ) ]]; then
        local fixture_source="" fixture_suffix="" fixture_home="" fixture_mode fixture_receipt
        local source_prefix="physical_source_root=\$(cd '"
        local suffix_prefix='strict_home="${physical_source_root%/*}/.cargo-home-'
        while IFS= read -r command_line; do
            case "$command_line" in
                "$source_prefix"*)
                    fixture_source=${command_line#"$source_prefix"}
                    fixture_source=${fixture_source%%"' && pwd -P)"}
                    ;;
                "$suffix_prefix"*)
                    fixture_suffix=${command_line#"$suffix_prefix"}
                    fixture_suffix=${fixture_suffix%\"}
                    ;;
                "_dsr_cargo_home_guard '"*)
                    fixture_home=${command_line#"_dsr_cargo_home_guard '"}
                    fixture_home=${fixture_home%\'}
                    ;;
            esac
        done <<< "$cmd"
        if [[ "$cmd" == *DSR_PRIVATE_CACHE_COMPARE* ]]; then
            [[ -n "$fixture_source" && -n "$fixture_suffix" ]] || return 99
            fixture_home="${fixture_source%/*}/.cargo-home-$fixture_suffix"
            fixture_mode=private-copy
            fixture_receipt="$fixture_home/.dsr-cache-seed.json"
        else
            [[ -n "$fixture_home" ]] || return 99
            fixture_mode=inventory
            fixture_receipt="$fixture_home.final.json"
        fi
        jq -nc --arg home "$fixture_home" --arg mode "$fixture_mode" --arg receipt "$fixture_receipt" \
            --argjson sources "$(_test_native_dependency_sources)" \
            '{schema_version:1, mode:$mode, cargo_home:$home, receipt_path:$receipt,
              receipt_sha256:("1" * 64), inventory_sha256:("2" * 64),
              caches:["git","registry"], file_count:6, size_bytes:256}
             + (if $mode == "private-copy" then {dependency_sources:$sources,
                 selection:{kind:"cargo-lock-downloads",lockfile_sha256:$sources.authentication.lockfile_sha256,
                     registry_packages:1,git_revisions:[("a" * 40)]}} else {} end)'
        return 0
    fi
    if [[ "$exit_code" -eq 0 && "$cmd" == *"Cargo target source identity mismatch"* && \
          "$cmd" =~ Write-Output\ \'([A-Za-z]:/d/t/[0-9a-f-]+/(amd64|arm64))\' ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
    fi
    return "$exit_code"
}

# Write a minimal but format-valid executable for the collection gate
# (_act_accept_collected_binary validates real ELF/Mach-O/PE headers, so an
# empty `touch`ed file no longer passes). Kind is MOCK_ARTIFACT_KIND, or
# inferred: .exe -> PE32+ x64, otherwise Mach-O arm64 (most tests build
# darwin/arm64).
write_mock_artifact() {
    local dest="$1"
    local kind="${MOCK_ARTIFACT_KIND:-auto}"
    if [[ "$kind" == "auto" ]]; then
        case "$dest" in
            *.exe) kind="pe-amd64" ;;
            *) kind="macho-arm64" ;;
        esac
    fi
    case "$kind" in
        macho-arm64)
            { printf '\317\372\355\376\014\000\000\001'; head -c 4 /dev/zero; printf '\002\000\000\000'; head -c 16 /dev/zero; } > "$dest"
            ;;
        macho-amd64)
            { printf '\317\372\355\376\007\000\000\001'; head -c 4 /dev/zero; printf '\002\000\000\000'; head -c 16 /dev/zero; } > "$dest"
            ;;
        elf-amd64|elf-arm64)
            # A sectionless ELF with an optional version-need chain for libc.
            python3 - "$dest" "$kind" "${@:2}" <<'PY' || return 1
import struct
import sys
from pathlib import Path

dest, kind, *versions = sys.argv[1:]
base = 0x400000
phnum = 2 if versions else 1
dynamic_offset = 64 + phnum * 56
body = b''
if versions:
    strings = bytearray(b'\0libc.so.6\0')
    aux = bytearray()
    for i, version in enumerate(versions):
        aux += struct.pack('<IHHII', 0, 0, i + 2, len(strings), 16 if i + 1 < len(versions) else 0)
        strings += version.encode('ascii') + b'\0'
    string_offset = dynamic_offset + 5 * 16
    needs_offset = string_offset + len(strings)
    tags = [(5, base + string_offset), (10, len(strings)), (0x6ffffffe, base + needs_offset),
            (0x6fffffff, 1), (0, 0)]
    body = (b''.join(struct.pack('<qQ', *tag) for tag in tags) + strings
            + struct.pack('<HHIII', 1, len(versions), 1, 16, 0) + aux)
size = dynamic_offset + len(body)
ident = b'\x7fELF\x02\x01\x01' + b'\0' * 9
machine = 62 if kind == 'elf-amd64' else 183
header = struct.pack('<16sHHIQQQIHHHHHH', ident, 2, machine, 1, base, 64, 0, 0, 64, 56, phnum, 0, 0, 0)
load = struct.pack('<IIQQQQQQ', 1, 5, 0, base, base, size, size, 4096)
dynamic = (struct.pack('<IIQQQQQQ', 2, 4, dynamic_offset, base + dynamic_offset,
                       base + dynamic_offset, 5 * 16, 5 * 16, 8) if versions else b'')
Path(dest).write_bytes(header + load + dynamic + body)
PY
            ;;
        pe-amd64)
            { printf 'MZ'; head -c 58 /dev/zero; printf '\100\000\000\000PE\000\000\144\206'; head -c 16 /dev/zero; printf '\002\000\013\002'; head -c 6 /dev/zero; } > "$dest"
            ;;
        *)
            : > "$dest"
            ;;
    esac
    chmod 755 "$dest" 2>/dev/null || true
}

# Retain each upload by its remote path. Cache preparation can stage another
# script between build-guard upload and invocation; those are distinct files.
_test_capture_windows_launcher() {
    local source="$1" destination="$2"
    python3 - "$source" "$destination" "$MOCK_DIR" <<'PY' || return 1
import hashlib, pathlib, sys
source, destination, fixture = sys.argv[1:]
remote = destination.split(":", 1)[1]
directory = pathlib.Path(fixture) / "staged-launchers"
directory.mkdir(exist_ok=True)
(directory / hashlib.sha256(remote.encode()).hexdigest()).write_bytes(pathlib.Path(source).read_bytes())
PY
    cat "$source" > "$MOCK_DIR/staged-command.ps1" || return 1
    if grep -q '\$dsrBuildScript=' "$source"; then
        cat "$source" > "$MOCK_DIR/staged-build.ps1" || return 1
    fi
}

# Mock scp - captures args to file
scp() {
    printf '%s\n' "$@" > "$SCP_ARGS_FILE"
    local exit_code
    exit_code=$(cat "$SCP_EXIT_CODE_FILE")
    if [[ "$exit_code" -eq 0 ]]; then
        # Materialize the target file (last arg) to simulate a download
        local target="${!#}"
        if [[ "$target" == *:* ]]; then
            # Launcher uploads must not create a bogus host:path tree locally.
            local source="${*: -2:1}"
            if [[ "$target" == */build.ps1 && -f "$source" ]]; then
                _test_capture_windows_launcher "$source" "$target" || return 1
            fi
            return 0
        fi
        mkdir -p "$(dirname "$target")" 2>/dev/null || true
        write_mock_artifact "$target" 2>/dev/null || true
    fi
    return "$exit_code"
}

ssh() {
    local -a ssh_args=()
    local ssh_arg
    for ssh_arg in "$@"; do
        ssh_args+=("$(_test_decode_remote_command "$ssh_arg")")
    done
    printf '%s\n' "${ssh_args[@]}" > "$RAW_SSH_ARGS_FILE"
    local exit_code
    exit_code=$(cat "$RAW_SSH_EXIT_CODE_FILE")
    if [[ "$exit_code" -eq 0 && -n "${MOCK_SSH_STREAM_FILE:-}" ]]; then
        cat "$MOCK_SSH_STREAM_FILE"
    fi
    return "$exit_code"
}

rsync() {
    printf '%s\n' "$@" > "$RSYNC_ARGS_FILE"
    local exit_code
    exit_code=$(cat "$RSYNC_EXIT_CODE_FILE")
    return "$exit_code"
}

# Mock yq for config parsing
# Handles: yq -r 'query' file OR yq 'query' file
yq() {
    local query

    if [[ "${1:-}" == -o=json && "${2:-}" == . ]]; then
        jq -nc --argjson triples "${MOCK_ADDITIONAL_TARGET_TRIPLES:-null}" '{target_triples:$triples}'
        return $?
    fi

    if [[ "${1:-}" == ea && "${2:-}" == -o=json && "${3:-}" == -I=0 && "${4:-}" == '[.]' ]]; then
        if [[ -n "${MOCK_WORKSPACE_ADDITIONAL_MAP:-}" ]]; then
            jq -nc --argjson additional "$MOCK_WORKSPACE_ADDITIONAL_MAP" \
                --argjson triples "${MOCK_ADDITIONAL_TARGET_TRIPLES:-null}" \
                '[{workspace_additional_artifacts:$additional,target_triples:$triples}]'
        else
            jq -nc --arg target "${DSR_TARGET_PLATFORM:-windows/amd64}" \
                --argjson additional "${MOCK_WORKSPACE_ADDITIONAL_ARTIFACTS:-[]}" \
                --argjson triples "${MOCK_ADDITIONAL_TARGET_TRIPLES:-null}" \
                '[{workspace_additional_artifacts:{($target):$additional},target_triples:$triples}]'
        fi
        return $?
    fi

    # The strict workspace selector now validates the entire JSON config.
    # These command-construction fixtures are single-binary repositories.
    if [[ "${1:-}" == -o=json && "${2:-}" == -I=0 ]]; then
        case "${3:-}" in
            .)
                jq -nc --arg language "${MOCK_LANGUAGE:-go}" --arg command "${MOCK_BUILD_CMD:-go build}" \
                    --arg binary "${MOCK_BINARY_NAME:-tool}" --arg profile "${MOCK_BUILD_PROFILE:-release}" \
                    --arg target "${DSR_TARGET_PLATFORM:-windows/amd64}" \
                    --argjson triples "${MOCK_ADDITIONAL_TARGET_TRIPLES:-null}" \
                    --argjson files "${MOCK_WORKSPACE_ARCHIVE_FILES:-[]}" \
                    '{language:$language,build_cmd:$command,binary_name:$binary,build_profile:$profile,
                      target_triples:$triples,workspace_archive_files:{($target):$files}}'
                return $? ;;
            '.hosts[strenv(DSR_STORAGE_HOST)].windows_storage')
                printf 'null\n'; return 0 ;;
        esac
    fi

    # Skip -r flag if present
    if [[ "$1" == "-r" ]]; then
        shift
    fi

    query="${1:-}"
    # $2 is the file path (unused in mock - we return based on query pattern)

    # Handle various config queries
    case "$query" in
        '.tool_name // ""')
            echo "${MOCK_TOOL_NAME:-tool}"
            ;;
        '.repo // ""')
            echo "${MOCK_REPO:-owner/tool}"
            ;;
        '.local_path // ""')
            echo "${MOCK_LOCAL_PATH:-/local/path/tool}"
            ;;
        '.language // ""')
            echo "${MOCK_LANGUAGE:-go}"
            ;;
        '.binary_name // ""')
            echo "${MOCK_BINARY_NAME:-tool}"
            ;;
        '.build_cmd // ""')
            echo "${MOCK_BUILD_CMD:-go build}"
            ;;
        *'.build_cmd // .build_cmd // ""')
            echo "${MOCK_BUILD_CMD:-go build}"
            ;;
        '.build_profile // "release"')
            echo "${MOCK_BUILD_PROFILE:-release}"
            ;;
        '.build_profile // ""')
            echo "${MOCK_BUILD_PROFILE:-}"
            ;;
        '.strict_cargo_cache_root // ""')
            echo "${MOCK_STRICT_CARGO_CACHE_ROOT:-}"
            ;;
        '.target_triples')
            printf '%s\n' "${MOCK_ADDITIONAL_TARGET_TRIPLES:-null}"
            ;;
        '.workflow // ".github/workflows/release.yml"')
            echo ".github/workflows/release.yml"
            ;;
        '.host_paths.'*' // ""')
            # Extract host name from query like .host_paths.mmini // ""
            local host_match
            host_match=$(echo "$query" | sed -n 's/.*\.host_paths\.\([a-zA-Z]*\).*/\1/p')
            case "$host_match" in
                mmini) echo "${MOCK_HOST_PATH_MMINI:-}" ;;
                wlap)  echo "${MOCK_HOST_PATH_WLAP:-}" ;;
                trj)   echo "${MOCK_HOST_PATH_TRJ:-}" ;;
                *)     echo "" ;;
            esac
            ;;
        '.env // {} | to_entries | map(.key + "=" + .value) | .[]')
            echo "${MOCK_GLOBAL_ENV:-}"
            ;;
        '.hosts.'*'.build_root // ""')
            echo "${MOCK_HOST_BUILD_ROOT:-}"
            ;;
        *'.cross_compile.'*'.env'*)
            echo "${MOCK_PLATFORM_ENV:-}"
            ;;
        '.sibling_crates // [] | length')
            if [[ -n "${MOCK_SIBLING_RELATIVE:-}" ]]; then echo 1; else echo 0; fi
            ;;
        '.sibling_crates[0].relative_path // ""')
            echo "${MOCK_SIBLING_RELATIVE:-}"
            ;;
        '.sibling_crates[0].local_path // ""')
            echo "${MOCK_SIBLING_LOCAL_PATH:-}"
            ;;
        *'.linux_glibc_floor'*)
            echo "${MOCK_GLIBC_FLOOR:-}"
            ;;
        '.derive_cargo_build_target')
            echo "${MOCK_DERIVE_OPT:-}"
            ;;
        *)
            echo ""
            ;;
    esac
}

# Reset test state
reset_state() {
    : > "$MOCK_DIR/staged-build.ps1"
    : > "$MOCK_DIR/staged-command.ps1"
    rm -f "$SSH_ARGS_FILE" "$SCP_ARGS_FILE" "$RAW_SSH_ARGS_FILE" "$RSYNC_ARGS_FILE"
    echo "0" > "$SSH_EXIT_CODE_FILE"
    echo "0" > "$SCP_EXIT_CODE_FILE"
    echo "0" > "$RAW_SSH_EXIT_CODE_FILE"
    echo "0" > "$RSYNC_EXIT_CODE_FILE"

    # Reset mock config values
    unset MOCK_TOOL_NAME MOCK_REPO MOCK_LOCAL_PATH MOCK_LANGUAGE
    unset MOCK_BINARY_NAME MOCK_BUILD_CMD MOCK_BUILD_PROFILE
    unset MOCK_HOST_PATH_MMINI MOCK_HOST_PATH_WLAP MOCK_HOST_PATH_TRJ
    unset MOCK_GLOBAL_ENV MOCK_PLATFORM_ENV
    unset MOCK_SSH_STREAM_FILE
    unset MOCK_SIBLING_RELATIVE MOCK_SIBLING_LOCAL_PATH
    unset MOCK_ARTIFACT_KIND MOCK_GLIBC_FLOOR MOCK_DERIVE_OPT
    unset MOCK_SOURCE_VERIFY_EXIT_CODE MOCK_STRICT_CARGO_CACHE_ROOT
    unset MOCK_WORKSPACE_ARCHIVE_FILES MOCK_WORKSPACE_ADDITIONAL_ARTIFACTS MOCK_WORKSPACE_ADDITIONAL_MAP
    unset MOCK_ADDITIONAL_TARGET_TRIPLES
    unset MOCK_COMPANION_NATIVE_TRIPLE
    unset DSR_HOSTS_FILE MOCK_HOST_BUILD_ROOT

    # Defaults
    MOCK_LOCAL_PATH="/local/path/tool"
    MOCK_LANGUAGE="go"
    MOCK_BINARY_NAME="tool"
    MOCK_BUILD_CMD="go build"

    # Create mock config file
    touch "$ACT_REPOS_DIR/tool.yaml"
}

# Get captured SSH command
get_ssh_cmd() {
    if [[ -f "$SSH_ARGS_FILE" ]]; then
        grep "^CMD:" "$SSH_ARGS_FILE" | sed 's/^CMD://'
        cat "$MOCK_DIR/staged-build.ps1"
    else
        echo ""
    fi
}

# Full captured SSH exchange, including every line of multi-line commands
# (get_ssh_cmd keeps only lines that start with CMD:, which drops the tail of
# a command containing embedded newlines, e.g. the staged glibc-floor shim).
get_ssh_capture() {
    if [[ -f "$SSH_ARGS_FILE" ]]; then
        cat "$SSH_ARGS_FILE"
    else
        echo ""
    fi
}

# Get captured SSH host
get_ssh_host() {
    if [[ -f "$SSH_ARGS_FILE" ]]; then
        grep "^HOST:" "$SSH_ARGS_FILE" | sed 's/^HOST://'
    else
        echo ""
    fi
}

# Get captured SCP args as a single line
get_scp_args() {
    if [[ -f "$SCP_ARGS_FILE" ]]; then
        tr '\n' ' ' < "$SCP_ARGS_FILE"
    else
        echo ""
    fi
}

get_raw_ssh_args() {
    if [[ -f "$RAW_SSH_ARGS_FILE" ]]; then
        tr '\n' ' ' < "$RAW_SSH_ARGS_FILE"
    else
        echo ""
    fi
}

get_rsync_args() {
    if [[ -f "$RSYNC_ARGS_FILE" ]]; then
        tr '\n' ' ' < "$RSYNC_ARGS_FILE"
    else
        echo ""
    fi
}

# ============================================================================
# Test Cases: Unix Command Construction
# ============================================================================

test_unix_cd_command() {
    log_test "Unix: cd command uses single quotes"
    reset_state
    MOCK_LOCAL_PATH="/local/path/tool"

    act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" >/dev/null 2>&1

    local cmd
    cmd=$(get_ssh_cmd)

    if [[ "$cmd" == *"cd '/local/path/tool'"* ]]; then
        log_pass "cd uses single quotes: cd '/local/path/tool'"
    else
        log_fail "Expected cd '/local/path/tool' but got: $cmd"
    fi
    if [[ "$(grep '^UNIX_GUARD_TIMEOUT:' "$SSH_ARGS_FILE")" == "UNIX_GUARD_TIMEOUT:$((_ACT_BUILD_TIMEOUT + 10))" ]]; then
        log_pass "Ordinary native compiler is supervised once with transport cleanup grace"
    else
        log_fail "Ordinary native compiler lacks its Unix host guard"
    fi
    if [[ "$(grep '^GO_OUTPUT_PROBE_TIMEOUT:' "$SSH_ARGS_FILE")" == "GO_OUTPUT_PROBE_TIMEOUT:$((_ACT_SYNC_TIMEOUT + 10))" ]]; then
        log_pass "Go output observation has a separate supervised transport"
    else
        log_fail "Go output observation was not separately supervised"
    fi
}

test_unix_env_export_syntax() {
    log_test "Unix: env vars use export syntax"
    reset_state
    MOCK_GLOBAL_ENV="CARGO_TERM_COLOR=always"
    MOCK_PLATFORM_ENV="RUST_BACKTRACE=1"

    act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" >/dev/null 2>&1

    local cmd
    cmd=$(get_ssh_cmd)

    if [[ "$cmd" == *'export "CARGO_TERM_COLOR=always"'* ]] || [[ "$cmd" == *"export CARGO_TERM_COLOR=always"* ]]; then
        log_pass "Uses export for env vars"
    else
        log_fail "Expected export syntax for CARGO_TERM_COLOR in: $cmd"
    fi
}

test_unix_rust_unsets_ambient_cargo_path_env() {
    log_test "Unix Rust: ambient Cargo path env is cleared unless configured"
    reset_state
    MOCK_LANGUAGE="rust"
    MOCK_BUILD_CMD="cargo build --release"

    act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" >/dev/null 2>&1

    local cmd
    cmd=$(get_ssh_cmd)

    if [[ "$cmd" == *"unset CARGO_TARGET_DIR;"* && \
          "$cmd" == *"unset CARGO_BUILD_BUILD_DIR;"* && \
          "$cmd" == *"unset CARGO_BUILD_TARGET;"* && \
          "$cmd" == *"export RCH_DISABLED=1; export RCH_CARGO_WRAPPER_BYPASS=1;"* && \
          "$cmd" == *"cargo build --release"* ]]; then
        log_pass "Unsets ambient Cargo paths and keeps native Rust compilation local"
    else
        log_fail "Expected Cargo path env unsets in: $cmd"
    fi
}

test_unix_rust_isolation_guards_ram_backed_root() {
    log_test "Unix Rust: staging creates the isolation root and refuses tmpfs/ramfs"
    reset_state
    MOCK_LANGUAGE="rust"
    MOCK_BUILD_CMD="cargo build --release"

    act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" >/dev/null 2>&1

    local cmd
    cmd=$(get_ssh_cmd)

    if [[ "$cmd" == *"mkdir -p '/private/tmp'; _dsr_fstype=\$( (findmnt -no FSTYPE -T '/private/tmp'"* && \
          "$cmd" == *"tmpfs|ramfs) echo \"[dsr] refusing to stage the build under RAM-backed /private/tmp"* && \
          "$cmd" == *"mkdir '/private/tmp/dsr-build-tool-darwin-arm64-"* ]]; then
        log_pass "Isolation root is created and guarded against RAM-backed filesystems"
    else
        log_fail "Expected isolation root mkdir + RAM-backed guard in: $cmd"
    fi
}

test_unix_rust_isolation_honors_host_build_root() {
    log_test "Unix Rust: hosts.yaml build_root replaces the default isolation root"
    reset_state
    MOCK_LANGUAGE="rust"
    MOCK_BUILD_CMD="cargo build --release"
    MOCK_HOST_BUILD_ROOT="/srv/dsr-builds"
    export DSR_HOSTS_FILE="$MOCK_DIR/hosts.yaml"
    touch "$DSR_HOSTS_FILE"

    local result
    result=$(act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" 2>/dev/null)

    local cmd
    cmd=$(get_ssh_cmd)
    unset DSR_HOSTS_FILE MOCK_HOST_BUILD_ROOT

    if [[ "$cmd" == *"mkdir -p '/srv/dsr-builds'; _dsr_fstype="* && \
          "$cmd" == *"mkdir '/srv/dsr-builds/dsr-build-tool-darwin-arm64-"* && \
          "$cmd" != *"/private/tmp/dsr-build-"* ]] && \
       jq -e '.cargo_isolation.source_root | startswith("/srv/dsr-builds/dsr-build-tool-darwin-arm64-")' \
          <<< "$result" >/dev/null; then
        log_pass "hosts.yaml build_root is used for the Rust isolation root"
    else
        log_fail "Expected /srv/dsr-builds isolation root in: $cmd result=$result"
    fi
}

test_unix_rust_isolation_rejects_invalid_host_build_root() {
    log_test "Unix Rust: an unsafe hosts.yaml build_root fails closed"
    reset_state
    MOCK_LANGUAGE="rust"
    MOCK_BUILD_CMD="cargo build --release"
    MOCK_HOST_BUILD_ROOT="/srv/../etc"
    export DSR_HOSTS_FILE="$MOCK_DIR/hosts.yaml"
    touch "$DSR_HOSTS_FILE"

    local result status=0
    result=$(act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" 2>/dev/null) || status=$?
    local cmd
    cmd=$(get_ssh_cmd)
    unset DSR_HOSTS_FILE MOCK_HOST_BUILD_ROOT

    if [[ $status -eq 4 && -z "$cmd" ]] && \
       jq -e '.status == "error" and .error == "Invalid hosts.yaml build_root"' <<< "$result" >/dev/null; then
        log_pass "Invalid build_root aborts before any remote command runs"
    else
        log_fail "Expected exit 4 and no remote command for invalid build_root: status=$status cmd=$cmd result=$result"
    fi
}

test_unix_rust_keeps_configured_cargo_path_env() {
    log_test "Unix Rust: configured absolute target is a private attempt's base"
    reset_state
    MOCK_LANGUAGE="rust"
    MOCK_BUILD_CMD="cargo build --release"
    MOCK_PLATFORM_ENV=$'CARGO_TARGET_DIR=/Users/jemanuel/tmp/rch-target-dsr\nCARGO_HOME=/Users/jemanuel/.cargo-operator'

    local result
    result=$(act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" 2>/dev/null)

    local cmd target
    cmd=$(get_ssh_cmd)
    target=$(jq -r '.cargo_isolation.target_dir' <<< "$result")

    if [[ "$cmd" == *"unset CARGO_HOME; unset CARGO_TARGET_DIR;"* ]] && \
       [[ "$target" == /Users/jemanuel/tmp/rch-target-dsr/dsr-darwin-arm64-* ]] && \
       [[ "$cmd" == *"export \"CARGO_TARGET_DIR=$target\""* ]] && \
       [[ "$cmd" == *'export "CARGO_HOME=/private/tmp/dsr-build-tool-darwin-arm64-'* ]] && \
       [[ "$cmd" != *'/Users/jemanuel/.cargo-operator'* ]] && \
       jq -e --arg target "$target" \
          '.cargo_isolation.target_dir == $target and
           .build_influence_env.CARGO_TARGET_DIR == $target and
           .cargo_isolation.cargo_home == .build_influence_env.CARGO_HOME and
           (.cargo_isolation.source_root | startswith("/private/tmp/dsr-build-tool-darwin-arm64-"))' \
          <<< "$result" >/dev/null; then
        log_pass "Configured target base survives with fresh outputs and a private CARGO_HOME"
    else
        log_fail "Expected sanitize-then-restore Cargo isolation command: $cmd result=$result"
    fi
}

test_unix_rust_singleton_rejects_stale_outputs() {
    log_test "Unix Rust: singleton no-op builds cannot reuse stable or previous attempt outputs"
    reset_state

    local case_root="$MOCK_DIR/ordinary-rust-outputs"
    local source_root="$case_root/source" target_base="$case_root/shared-target"
    local relative_binary="x86_64-unknown-linux-gnu/release-interactive/tool"
    local MOCK_HOST_BUILD_ROOT="$case_root/stages" DSR_HOSTS_FILE="$MOCK_DIR/hosts.yaml"
    mkdir -p "$source_root" "$target_base/${relative_binary%/*}"
    touch "$DSR_HOSTS_FILE"
    MOCK_LANGUAGE=rust
    MOCK_ARTIFACT_KIND=elf-amd64
    MOCK_LOCAL_PATH="$source_root"
    MOCK_BUILD_PROFILE=release-interactive
    MOCK_GLIBC_FLOOR=native
    MOCK_PLATFORM_ENV="CARGO_TARGET_DIR=$target_base"
    write_mock_artifact "$target_base/$relative_binary"
    printf 'old-release\n' >> "$target_base/$relative_binary"
    cp "$target_base/$relative_binary" "$case_root/original-binary"
    write_mock_artifact "$source_root/fresh-binary"
    printf 'current-release\n' >> "$source_root/fresh-binary"

    local mode result status target artifact
    local targets=() fresh_target=""
    for mode in stale-base fresh-output no-op-retry; do
        MOCK_BUILD_CMD=:
        if [[ "$mode" == fresh-output ]]; then
            MOCK_BUILD_CMD='mkdir -p "$CARGO_TARGET_DIR/$CARGO_BUILD_TARGET/release-interactive" && cp fresh-binary "$CARGO_TARGET_DIR/$CARGO_BUILD_TARGET/release-interactive/tool"'
        fi
        status=0
        # Run the actual source/cache preparation, generated Unix command,
        # and local artifact collection. No compiler is needed: the producer
        # copies a format-valid fixture, while the two no-op producers emit
        # nothing. Keep all stages and exclude the operator's dependency cache.
        result=$(
            _act_ssh_exec() { bash -s <<< "$2"; }
            _act_is_local_host() { return 0; }
            CARGO_HOME="$case_root/no-ambient-cache" DSR_KEEP_BUILD_STAGES=1 \
                act_run_native_build tool linux/amd64 v1.0.0 ordinary-output-retry "" "" "" trj
        ) 2>"$case_root/$mode.stderr" || status=$?
        printf '%s\n' "$result" > "$case_root/$mode.json"
        target=$(jq -r '.cargo_isolation.target_dir // ""' <<< "$result")
        targets+=("$target")
        if [[ "$mode" == fresh-output ]]; then
            fresh_target="$target"
            artifact=$(jq -r '.artifact_path // ""' <<< "$result")
            if [[ "$status" -eq 0 && -f "$artifact" ]] && \
               cmp -s "$source_root/fresh-binary" "$artifact" && \
               jq -e '.status == "success" and
                   .build_influence_env.CARGO_BUILD_TARGET == "x86_64-unknown-linux-gnu" and
                   .build_influence_env.CARGO_TARGET_DIR == .cargo_isolation.target_dir' \
                   <<< "$result" >/dev/null; then
                log_pass "Fresh singleton output is collected with its requested compiler target and profile"
            else
                log_fail "Fresh singleton output failed: status=$status result=$result"
            fi
        elif [[ "$status" -eq 7 ]] && \
             jq -e '.status == "failed" and .artifact_path == "" and
                 (.artifact_paths | length) == 0' <<< "$result" >/dev/null; then
            log_pass "$mode cannot claim a previously produced binary after a successful no-op"
        else
            log_fail "$mode admitted stale output or failed before collection: status=$status result=$result"
        fi
    done
    if [[ "${targets[0]}" == "$target_base"/dsr-linux-amd64-* && \
          "${targets[1]}" == "$target_base"/dsr-linux-amd64-* && \
          "${targets[2]}" == "$target_base"/dsr-linux-amd64-* && \
          "${targets[0]}" != "${targets[1]}" && "${targets[0]}" != "${targets[2]}" && \
          "${targets[1]}" != "${targets[2]}" ]]; then
        log_pass "Repeated singleton attempts retain the configured base and use distinct target directories"
    else
        log_fail "Singleton target directories were reused or escaped the configured base: ${targets[*]}"
    fi
    if cmp -s "$case_root/original-binary" "$target_base/$relative_binary" && \
       cmp -s "$source_root/fresh-binary" "$fresh_target/$relative_binary"; then
        log_pass "Stale base and earlier successful output bytes remain untouched"
    else
        log_fail "A singleton retry changed bytes belonging to another attempt or the configured base"
    fi
}

test_unix_rust_isolation_executes_outside_operator_config() {
    log_test "Unix Rust: real Cargo invocation excludes every operator config category"
    reset_state

    local source_root="$MOCK_DIR/remote-rust-source"
    local sibling_root="$MOCK_DIR/operator-dep"
    local operator_home="$MOCK_DIR/operator-home"
    local probe_output="$MOCK_DIR/isolation-probe.txt"
    local expected_target="$MOCK_DIR/.dsr-cargo-target-tool-linux-amd64"
    mkdir -p "$source_root/src" "$sibling_root/src" "$operator_home/.cargo"
    printf '[package]\nname = "isolation_probe"\nversion = "0.1.0"\nedition = "2021"\n[dependencies]\noperator_dep = { path = "../operator-dep" }\n' \
        > "$source_root/Cargo.toml"
    printf 'pub fn probe() -> bool { operator_dep::probe() }\n' > "$source_root/src/lib.rs"
    printf '[package]\nname = "operator_dep"\nversion = "0.1.0"\nedition = "2021"\n' \
        > "$sibling_root/Cargo.toml"
    printf 'pub fn probe() -> bool { true }\n' > "$sibling_root/src/lib.rs"
    git -C "$source_root" init -q
    git -C "$source_root" config user.name "DSR Test"
    git -C "$source_root" config user.email "dsr-test@example.invalid"
    git -C "$source_root" add Cargo.toml src/lib.rs
    git -C "$source_root" commit -qm "initial fixture"
    printf '%s\n' \
        '[alias]' \
        'operator-alias = "metadata --format-version 1 --no-deps"' \
        '[build]' \
        'rustc-wrapper = "/definitely/not/a/rustc-wrapper"' \
        'target-dir = "/definitely/operator-target"' \
        '[target.x86_64-unknown-linux-gnu]' \
        'linker = "/definitely/not/a/linker"' \
        '[source.crates-io]' \
        'replace-with = "operator-source"' \
        '[source.operator-source]' \
        'registry = "sparse+https://example.invalid/index/"' \
        '[patch.crates-io]' \
        'serde = { path = "/definitely/not/a/serde-checkout" }' \
        > "$operator_home/.cargo/config.toml"
    mkdir -p "$operator_home/.cargo/git/checkouts/shared-mutable-checkout"

    local mock_elf="$MOCK_DIR/isolation-tool-elf"
    MOCK_ARTIFACT_KIND="elf-amd64" write_mock_artifact "$mock_elf" "GLIBC_2.28"
    MOCK_LOCAL_PATH="$source_root"
    MOCK_LANGUAGE="rust"
    MOCK_ARTIFACT_KIND="elf-amd64"
    MOCK_SIBLING_RELATIVE="operator-dep"
    MOCK_SIBLING_LOCAL_PATH="$sibling_root"
    # This checks Cargo configuration isolation on the executing host. The
    # separately synthetic ELF collection fixture does not require installing
    # a Linux standard library on a Mac merely to check a two-function library.
    MOCK_BUILD_CMD='git diff-index --quiet HEAD -- && cargo check --offline --quiet --target "$(rustc -vV | sed -n "s/^host: //p")" && if cargo operator-alias >/dev/null 2>&1; then exit 91; fi && printf "%s\n%s\n" "$PWD" "$CARGO_HOME" > "$DSR_PROBE_OUTPUT" && mkdir -p "$CARGO_TARGET_DIR/$CARGO_BUILD_TARGET/release" && cp "$DSR_MOCK_ELF" "$CARGO_TARGET_DIR/$CARGO_BUILD_TARGET/release/tool" && chmod 755 "$CARGO_TARGET_DIR/$CARGO_BUILD_TARGET/release/tool"'
    MOCK_PLATFORM_ENV="CARGO_HOME=$operator_home/.cargo
CARGO_TARGET_DIR=relative-operator-target
DSR_PROBE_OUTPUT=$probe_output
DSR_MOCK_ELF=$mock_elf"

    local result status=0
    result=$(
        _act_ssh_exec() { bash -s <<< "$2"; }
        CARGO_HOME="$operator_home/.cargo" \
        RUSTC_WRAPPER="/definitely/ambient-wrapper" \
            act_run_native_build "tool" "linux/amd64" "v1.0.0" "isolation-run"
    ) 2>/dev/null || status=$?

    local observed_source="" observed_home=""
    if [[ -f "$probe_output" ]]; then
        observed_source=$(sed -n '1p' "$probe_output")
        observed_home=$(sed -n '2p' "$probe_output")
    fi
    if [[ $status -eq 0 && -n "$observed_source" && -n "$observed_home" ]] && \
       jq -e \
          --arg original "$source_root" \
          --arg source "$observed_source" \
          --arg home "$observed_home" \
          --arg target "$expected_target" \
          --arg sibling "${observed_source%/source}/operator-dep" '
            .status == "success" and
            .cargo_isolation.original_source_root == $original and
            .cargo_isolation.source_root == $source and
            .cargo_isolation.cargo_home == $home and
            (.cargo_isolation.target_dir | startswith($target + "/dsr-linux-amd64-")) and
            .cargo_isolation.sibling_roots == [{
              relative_path: "operator-dep",
              original_source_root: ($original | sub("/remote-rust-source$"; "/operator-dep")),
              source_root: $sibling
            }] and
            .build_influence_env.CARGO_HOME == $home and
            .build_influence_env.CARGO_TARGET_DIR == .cargo_isolation.target_dir and
            (.cargo_isolation.excluded_cargo_home_entries | sort) ==
              (["config", "config.toml", "credentials", "credentials.toml"] | sort)' \
          <<< "$result" >/dev/null && \
       [[ "$observed_source" == /var/tmp/dsr-build-tool-linux-amd64-*/source ]] && \
       [[ "$observed_source" != "$source_root" ]] && \
       [[ "$observed_home" != "$operator_home/.cargo" ]] && \
       [[ ! -e "$observed_home/git" ]] && \
       [[ ! -e "$observed_home/config.toml" ]]; then
        log_pass "Cargo ran with isolated mutable Git state and a config-free home"
    else
        log_fail "Operator Cargo config leaked or isolation receipt disagreed: status=$status result=$result"
    fi
}

test_windows_rust_isolation_receipt_matches_command() {
    log_test "Windows Rust: receipt paths exactly match the sanitized process command"
    reset_state
    MOCK_LOCAL_PATH="C:/Users/jeffr/projects/tool"
    MOCK_LANGUAGE="rust"
    MOCK_BUILD_CMD="cargo build --release --locked"
    MOCK_PLATFORM_ENV=$'CARGO_HOME=C:/Users/jeffr/.cargo-operator\nCARGO_TARGET_DIR=relative-target'

    local result cmd source home target
    result=$(act_run_native_build "tool" "windows/amd64" "v1.0.0" "windows-isolation" 2>/dev/null)
    cmd=$(get_ssh_cmd)
    source=$(jq -r '.cargo_isolation.source_root' <<< "$result")
    home=$(jq -r '.cargo_isolation.cargo_home' <<< "$result")
    target=$(jq -r '.cargo_isolation.target_dir' <<< "$result")

    local win_source="${source//\//\\}"
    local win_home="${home//\//\\}"
    if jq -e \
         '.status == "success" and
          (.cargo_isolation.stage_root | startswith("C:/d/dsr-build-")) and
          .cargo_isolation.cargo_home == .build_influence_env.CARGO_HOME and
          .cargo_isolation.target_dir == .build_influence_env.CARGO_TARGET_DIR' \
         <<< "$result" >/dev/null && \
       [[ "$target" == C:/Users/jeffr/projects/.dsr-cargo-target-tool-windows-amd64/dsr-windows-amd64-* ]] && \
       [[ "$cmd" == *"WorkingDirectory='$win_source'"* ]] && \
       [[ "$cmd" == *"EnvironmentVariables['CARGO_HOME']='$win_home'"* ]] && \
       [[ "$cmd" != *'C:\Users\jeffr\.cargo-operator'* ]]; then
        log_pass "Windows process and receipt share one unique public isolation root"
    else
        log_fail "Windows command diverged from its isolation receipt: cmd=$cmd result=$result"
    fi
}

test_windows_rust_absolute_target_is_private() {
    log_test "Windows Rust: configured absolute output base is private to each attempt"
    reset_state
    MOCK_LOCAL_PATH="C:/Users/jeffr/projects/tool"
    MOCK_LANGUAGE=rust
    MOCK_BUILD_CMD="cargo build --release --locked"
    MOCK_PLATFORM_ENV="CARGO_TARGET_DIR=D:/dsr-targets"

    local result cmd target target_b64 previous="" attempt
    for attempt in 1 2; do
        result=$(act_run_native_build tool windows/amd64 v1.0.0 windows-output-retry 2>/dev/null)
        cmd=$(get_ssh_cmd)
        target=$(jq -r '.cargo_isolation.target_dir' <<< "$result")
        target_b64=$(printf '%s' "$target" | base64 | tr -d '\r\n')
        if [[ "$target" == D:/dsr-targets/dsr-windows-amd64-* && "$target" != "$previous" && \
              "$cmd" == *"FromBase64String('$target_b64')"* ]] && \
           jq -e '.status == "success" and
               .cargo_isolation.target_dir == .build_influence_env.CARGO_TARGET_DIR and
               .build_influence_env.CARGO_BUILD_TARGET == "x86_64-pc-windows-msvc"' \
               <<< "$result" >/dev/null && \
           [[ "$(get_scp_args)" == *"wlap:$target/x86_64-pc-windows-msvc/release/tool.exe "* ]]; then
            log_pass "Windows attempt $attempt launches and collects from its fresh configured target child"
        else
            log_fail "Windows output isolation disagrees with launch/collection: result=$result"
        fi
        previous="$target"
    done
}

test_frankenterm_profile_override_rejection() {
    log_test "Strict FrankenTerm: merged profile overrides fail before identity or compilation"
    local platform placement case_dir remote_root bound_host result status key
    local MOCK_LANGUAGE=rust MOCK_BUILD_CMD=PROFILE_BUILD_MUST_NOT_RUN
    local MOCK_BUILD_PROFILE=release-interactive MOCK_TOOL_NAME=frankenterm
    local MOCK_LOCAL_PATH=/local/path/frankenterm MOCK_BINARY_NAME=tool
    local MOCK_GLOBAL_ENV MOCK_PLATFORM_ENV
    local SSH_ARGS_FILE SCP_ARGS_FILE RAW_SSH_ARGS_FILE RSYNC_ARGS_FILE
    touch "$ACT_REPOS_DIR/frankenterm.yaml"

    for platform in darwin/arm64 linux/amd64 linux/arm64 windows/amd64; do
        case "$platform" in
            windows/*) remote_root=C:/build/.dsr-release-snapshots/profile/source; bound_host=wlap ;;
            darwin/*) remote_root=/remote/.dsr-release-snapshots/profile/source; bound_host=mmini ;;
            *) remote_root=/remote/.dsr-release-snapshots/profile/source; bound_host=trj ;;
        esac
        for placement in global target clean; do
            case_dir="$MOCK_DIR/profile-${platform//\//-}-$placement"
            mkdir -p "$case_dir"
            SSH_ARGS_FILE="$case_dir/ssh"
            SCP_ARGS_FILE="$case_dir/scp"
            RAW_SSH_ARGS_FILE="$case_dir/raw-ssh"
            RSYNC_ARGS_FILE="$case_dir/rsync"
            : > "$MOCK_DIR/staged-build.ps1"
            MOCK_GLOBAL_ENV=""
            MOCK_PLATFORM_ENV=$'CARGO_PROFILE=allowed-near-prefix\nCARGO_PROFILES_RELEASE_OPT_LEVEL=allowed-near-prefix\nCARGO_BUILD_JOBS=2'
            if [[ "$placement" == global ]]; then
                key=CARGO_PROFILE_RELEASE_INTERACTIVE_OPT_LEVEL
                MOCK_GLOBAL_ENV="$key=private-profile-value"
            elif [[ "$placement" == target ]]; then
                key=cArGo_PrOfIlE_ReLeAsE_PaNiC
                MOCK_PLATFORM_ENV+=$'\n'"$key="
            fi
            status=0
            result=$(
                host_health_is_ready() { return 0; }
                _log_error() { printf '%s\n' "$*" >&2; }
                _act_frankenterm_build_identity() {
                    printf 'identity reached\n' > "$case_dir/identity-reached"
                    return 73
                }
                # Ambient inputs are removed by the existing host launcher;
                # they must not be mistaken for explicitly configured inputs.
                export CARGO_PROFILE_RELEASE_OPT_LEVEL=ambient-profile-value
                act_run_native_build frankenterm "$platform" v1.0.0 22222222-2222-4222-8222-222222222222 \
                    "$remote_root" 1111111111111111111111111111111111111111 v1.0.0 "$bound_host" \
                    2> "$case_dir/stderr"
            ) || status=$?
            if [[ "$placement" == clean ]]; then
                if [[ "$status" -eq 4 && -s "$case_dir/identity-reached" ]]; then
                    log_pass "$platform source profile reaches identity despite unrelated or ambient inputs"
                else
                    log_fail "$platform source profile did not reach identity: status=$status result=$result"
                fi
            elif [[ "$status" -eq 4 && ! -e "$case_dir/identity-reached" ]] && \
                 jq -e --arg key "$key" \
                    '.status == "error" and .exit_code == 4 and
                     (.error | contains($key)) and
                     (.error | contains("change committed Cargo.toml")) and
                     (.error | contains("private-profile-value") | not)' <<< "$result" >/dev/null && \
                 grep -F "$key" "$case_dir/stderr" >/dev/null && \
                 grep -F 'change committed Cargo.toml' "$case_dir/stderr" >/dev/null && \
                 ! grep -F 'private-profile-value' "$case_dir/stderr" >/dev/null && \
                 ! grep -F 'PROFILE_BUILD_MUST_NOT_RUN' "$SSH_ARGS_FILE" >/dev/null 2>&1; then
                log_pass "$platform $placement override rejected before identity/build without its value"
            else
                log_fail "$platform $placement profile override escaped rejection: status=$status result=$result"
            fi
        done
    done
}

test_profile_overrides_preserve_ordinary_and_other_tools() {
    log_test "Ordinary FrankenTerm and strict other tools retain configured profile overrides"
    reset_state
    local platform mode tool_name case_dir result status command remote_root run_id encoded_key
    local MOCK_LANGUAGE=rust MOCK_BUILD_CMD="cargo build --profile release-interactive" MOCK_BUILD_PROFILE=release-interactive
    local MOCK_BINARY_NAME=tool MOCK_LOCAL_PATH=/local/path/tool
    local MOCK_GLOBAL_ENV=CARGO_PROFILE_RELEASE_INTERACTIVE_OPT_LEVEL=3
    local MOCK_PLATFORM_ENV="" MOCK_SSH_STREAM_FILE
    local SSH_ARGS_FILE SCP_ARGS_FILE RAW_SSH_ARGS_FILE RSYNC_ARGS_FILE
    touch "$ACT_REPOS_DIR/tool.yaml" "$ACT_REPOS_DIR/frankenterm.yaml"
    for platform in darwin/arm64 windows/amd64; do
        for mode in ordinary-frankenterm strict-other-tool; do
            case_dir="$MOCK_DIR/profile-preserved-${platform//\//-}-$mode"
            mkdir -p "$case_dir"
            SSH_ARGS_FILE="$case_dir/ssh"
            SCP_ARGS_FILE="$case_dir/scp"
            RAW_SSH_ARGS_FILE="$case_dir/raw-ssh"
            RSYNC_ARGS_FILE="$case_dir/rsync"
            : > "$MOCK_DIR/staged-build.ps1"
            MOCK_SSH_STREAM_FILE="$case_dir/artifact"
            if [[ "$platform" == windows/* ]]; then
                MOCK_LOCAL_PATH=C:/build/tool
                remote_root=C:/build/.dsr-release-snapshots/profile/source
                MOCK_ARTIFACT_KIND=pe-amd64 write_mock_artifact "$MOCK_SSH_STREAM_FILE"
            else
                MOCK_LOCAL_PATH=/local/path/tool
                remote_root=/remote/.dsr-release-snapshots/profile/source
                MOCK_ARTIFACT_KIND=macho-arm64 write_mock_artifact "$MOCK_SSH_STREAM_FILE"
            fi
            status=0
            if [[ "$mode" == ordinary-frankenterm ]]; then
                tool_name=frankenterm
                run_id=33333333-3333-4333-8333-333333333333
                result=$(act_run_native_build "$tool_name" "$platform" v1.0.0 "$run_id" 2>/dev/null) || status=$?
            else
                tool_name=tool
                run_id=44444444-4444-4444-8444-444444444444
                result=$(act_run_native_build "$tool_name" "$platform" v1.0.0 "$run_id" "$remote_root" 2>/dev/null) || status=$?
            fi
            command=$(get_ssh_cmd)
            encoded_key=$(printf '%s' CARGO_PROFILE_RELEASE_INTERACTIVE_OPT_LEVEL | base64 | tr -d '\r\n')
            if [[ "$status" -eq 0 && ( "$command" == *CARGO_PROFILE_RELEASE_INTERACTIVE_OPT_LEVEL* || \
                  "$command" == *"$encoded_key"* ) ]] && \
               jq -e '.status == "success" and
                  .build_influence_env.CARGO_PROFILE_RELEASE_INTERACTIVE_OPT_LEVEL == "3"' \
                  <<< "$result" >/dev/null; then
                log_pass "$platform $mode preserves the configured profile and its receipt"
            else
                log_fail "$platform $mode changed ordinary profile behavior: status=$status result=$result"
            fi
        done
    done
}

test_rust_build_influence_name_xwin_boundaries() {
    log_test "Rust build influence names: XWIN matching is case-insensitive and bounded"

    local name expected actual
    local failures=""
    while IFS='|' read -r name expected; do
        if _act_is_rust_build_influence_name "$name"; then
            actual="match"
        else
            actual="miss"
        fi
        if [[ "$actual" != "$expected" ]]; then
            failures+=" $name:$actual"
        fi
    done <<'CASES'
XWIN_FUTURE_TOOLCHAIN_SWITCH|match
xwin_cache_dir|match
XwIn_MsVc_SySrOoT_Download_Url|match
DSR_RELEASE_GIT_SHA|match
dsr_release_git_ref|match
FT_ATOMIC_BUILD_IDENTITY|match
ft_atomic_build_profile|match
FT_ATOMIC_BUILD_IDENTITY_EXTRA|miss
NOT_FT_ATOMIC_BUILD_PROFILE|miss
XWIN|miss
XWINNER_CACHE_DIR|miss
NOT_XWIN_CACHE_DIR|miss
XWIN-CACHE-DIR|miss
DSR_RELEASE_GIT_SHA_EXTRA|miss
OPENSSL_DIR|match
openssl_static|match
X86_64_PC_WINDOWS_MSVC_OPENSSL_DIR|match
aarch64_unknown_linux_gnu_OPENSSL_NO_VENDOR|match
PKG_CONFIG|match
PKG_CONFIG_PATH_aarch64-unknown-linux-gnu|match
PKG_CONFIG_LIBDIR_aarch64_unknown_linux_gnu|match
HOST_PKG_CONFIG|match
TARGET_PKG_CONFIG_SYSROOT_DIR|match
FONTCONFIG_NO_PKG_CONFIG|match
LIBCLANG_PATH|match
libclang_path|match
OPENSSL|miss
OPENSSLX_DIR|miss
NOTPKG_CONFIG|miss
HOST_PKG_CONFIGURED|miss
LIBCLANG_PATH_EXTRA|miss
NOT_LIBCLANG_PATH|miss
CASES

    if [[ -z "$failures" ]]; then
        log_pass "XWIN build influence matching accepts case variants without prefix near-misses"
    else
        log_fail "Unexpected XWIN influence classifications:$failures"
    fi
}

test_unix_rust_sdk_environment() {
    log_test "Unix strict and ordinary Rust: configured SDK selectors replace ambient values"
    local mode result cmd launch observed status cleanup SDK_COMMAND_FILE literal_env
    literal_env='  $DSR_ENV_AMBIENT "quoted" \slash `printf backtick-expanded` $(printf command-expanded) = value  '
    if ! cleanup=$(_act_unix_rust_sdk_env_cleanup) || [[ -z "$cleanup" ]]; then
        log_fail "Unix SDK cleanup program could not be generated"
        return
    fi
    for mode in strict ordinary; do
        reset_state
        MOCK_LANGUAGE=rust
        MOCK_PLATFORM_ENV=$'OPENSSL_DIR=/configured/openssl with spaces\nOPENSSL_STATIC=1\nPKG_CONFIG=/configured/pkg-config\nPKG_CONFIG_LIBDIR_aarch64_unknown_linux_gnu=/configured/pkgconfig\nLIBCLANG_PATH=/configured/libclang\nRCH_DISABLED=0\nRCH_CARGO_WRAPPER_BYPASS=0\nRCH_CARGO_WRAPPER_ORIGIN=caller'
        MOCK_PLATFORM_ENV+=$'\nRUSTFLAGS=--cfg dsr_build="release"\nREVIEW_EMPTY=\n'"REVIEW_NOTE=$literal_env"
        MOCK_BUILD_CMD='cargo build --release'
        SDK_COMMAND_FILE="$MOCK_DIR/sdk-unix-$mode-command"
        MOCK_SSH_STREAM_FILE="$MOCK_DIR/sdk-unix-$mode-artifact"
        write_mock_artifact "$MOCK_SSH_STREAM_FILE"
        status=0
        if [[ "$mode" == strict ]]; then
            result=$(act_run_native_build tool darwin/arm64 v1.0.0 sdk-unix \
                /remote/.dsr-release-snapshots/sdk/source) || status=$?
        else
            result=$(act_run_native_build tool darwin/arm64 v1.0.0 sdk-unix) || status=$?
        fi
        # Execute only the build request, excluding the subsequent cache
        # inventory request captured by the shared SSH transcript.
        cmd=$(cat "$SDK_COMMAND_FILE" 2>/dev/null)
        if [[ "$status" -ne 0 || "$cmd" != *"$cleanup"* ]]; then
            log_fail "$mode Unix SDK command construction failed: status=$status result=$result"
            continue
        fi
        # Execute the actual generated environment portion without staging a
        # source tree or running a compiler. Keep the configured Cargo command
        # valid for strict toolchain parsing and observe its child environment
        # through a shell fixture at the compiler boundary.
        # Require the complete shared cleanup in the actual captured program,
        # then run that program's environment suffix at the Cargo boundary.
        launch="$cleanup${cmd#*"$cleanup"}"
        # The strict toolchain attestation heredocs write receipts beside a
        # real snapshot; test_strict_cargo_private_cache.sh runs them for real.
        launch=$(printf '%s\n' "$launch" | awk '
            skip && /^DSR_TOOLCHAIN_IDENTITY_PY$/ { skip = 0; next }
            skip { next }
            match($0, /["][$]dsr_tool_python["] -I - (record|verify) /) { print substr($0, 1, RSTART - 1); skip = 1; next }
            { print }')
        observed=$(DSR_ENV_AMBIENT=must-not-expand \
            RCH_CARGO_WRAPPER_BYPASS=0 RCH_CARGO_WRAPPER_ORIGIN=inherited \
            OPENSSL_DIR=/ambient/openssl OPENSSL_NO_VENDOR=1 \
            X86_64_PC_WINDOWS_MSVC_OPENSSL_DIR=/ambient/target-openssl \
            PKG_CONFIG=/ambient/pkg-config TARGET_PKG_CONFIG_PATH=/ambient/target-pc \
            HOST_PKG_CONFIG=/ambient/host-pc FONTCONFIG_NO_PKG_CONFIG=1 \
            LIBCLANG_PATH=/ambient/libclang LIBCLANG_PATH_EXTRA=preserve \
            "$BASH" -c "set -e; cargo() { env; }; $launch") || status=$?
        if [[ "$status" -eq 0 ]] && printf '%s\n' "$observed" | \
            grep -Fx 'OPENSSL_DIR=/configured/openssl with spaces' >/dev/null && \
           printf '%s\n' "$observed" | grep -Fx 'OPENSSL_STATIC=1' >/dev/null && \
           printf '%s\n' "$observed" | grep -Fx 'PKG_CONFIG=/configured/pkg-config' >/dev/null && \
           printf '%s\n' "$observed" | grep -Fx 'PKG_CONFIG_LIBDIR_aarch64_unknown_linux_gnu=/configured/pkgconfig' >/dev/null && \
           printf '%s\n' "$observed" | grep -Fx 'LIBCLANG_PATH=/configured/libclang' >/dev/null && \
           printf '%s\n' "$observed" | grep -Fx 'LIBCLANG_PATH_EXTRA=preserve' >/dev/null && \
           ! printf '%s\n' "$observed" | grep -E '^(OPENSSL_NO_VENDOR|X86_64_PC_WINDOWS_MSVC_OPENSSL_DIR|TARGET_PKG_CONFIG_PATH|HOST_PKG_CONFIG|FONTCONFIG_NO_PKG_CONFIG)=' >/dev/null && \
           jq -e '.status == "success" and
             .build_influence_env.OPENSSL_DIR == "/configured/openssl with spaces" and
             .build_influence_env.OPENSSL_STATIC == "1" and
             .build_influence_env.PKG_CONFIG == "/configured/pkg-config" and
             .build_influence_env.PKG_CONFIG_LIBDIR_aarch64_unknown_linux_gnu == "/configured/pkgconfig" and
             .build_influence_env.LIBCLANG_PATH == "/configured/libclang" and
             (.build_influence_env | has("OPENSSL_NO_VENDOR") | not)' <<< "$result" >/dev/null; then
            log_pass "$mode Unix generated SDK cleanup removes inherited selectors and records configured values"
        else
            log_fail "$mode Unix SDK environment/receipt mismatch: status=$status result=$result"
        fi
        if [[ "$status" -eq 0 ]] &&
           grep -Fx 'RUSTFLAGS=--cfg dsr_build="release"' <<< "$observed" >/dev/null &&
           grep -Fx "REVIEW_NOTE=$literal_env" <<< "$observed" >/dev/null &&
           grep -Fx 'REVIEW_EMPTY=' <<< "$observed" >/dev/null; then
            log_pass "$mode Unix native launcher preserves quoted Rust flags and literal recipe values"
        else
            log_fail "$mode Unix native launcher expanded or changed configured environment bytes"
        fi
        if [[ "$status" -eq 0 ]] &&
           printf '%s\n' "$observed" | grep -Fx 'RCH_DISABLED=1' >/dev/null &&
           printf '%s\n' "$observed" | grep -Fx 'RCH_CARGO_WRAPPER_BYPASS=1' >/dev/null &&
           printf '%s\n' "$observed" | grep -Fx 'RCH_CARGO_WRAPPER_ORIGIN=rch' >/dev/null; then
            log_pass "$mode Unix native child establishes the paired RCH Cargo markers"
        else
            log_fail "$mode Unix native child did not establish the paired RCH Cargo markers"
        fi
        status=0
        observed=$(env 'PKG_CONFIG_PATH_aarch64-unknown-linux-gnu=/ambient/target-pc' \
            "$BASH" -c "set -e; cargo() { env; }; $launch" 2>&1) || status=$?
        if [[ "$status" -eq 4 &&
              "$observed" == *'SDK environment name cannot be isolated by this shell:'* &&
              "$observed" == *'PKG_CONFIG_PATH_aarch64-unknown-linux-gnu'* ]]; then
            log_pass "$mode Unix refuses inherited SDK names that shell unset silently preserves"
        else
            log_fail "$mode Unix leaked an unsupported target SDK selector: status=$status"
        fi
    done
}

test_windows_rust_sdk_environment() {
    log_test "Windows strict and ordinary Rust: SDK cleanup, last assignment, and receipt agree"
    local mode result cmd status script observed env_section first_prefix last_prefix
    local first_b64 last_b64
    local configured_marker='$dsrConfiguredEnvironment=[Collections.Generic.List[string]]::new()'
    first_b64=$(printf '%s' 'C:/configured/first' | base64 | tr -d '\r\n')
    last_b64=$(printf '%s' 'C:/configured/last with spaces' | base64 | tr -d '\r\n')
    for mode in strict ordinary; do
        reset_state
        MOCK_LANGUAGE=rust
        MOCK_BUILD_CMD='cargo build --release'
        MOCK_LOCAL_PATH='C:/Users/dsr/projects/tool'
        MOCK_PLATFORM_ENV=$'OpenSSL_DIR=C:/configured/first\nopenssl_dir=C:/configured/last with spaces\nOPENSSL_STATIC=1\nX86_64_PC_WINDOWS_MSVC_OPENSSL_DIR=C:/configured/target\nPKG_CONFIG=C:/configured/pkg-config\nPKG_CONFIG_LIBDIR_aarch64_unknown_linux_gnu=C:/configured/pkgconfig\nLIBCLANG_PATH=C:/configured/libclang\nRCH_DISABLED=0\nRCH_CARGO_WRAPPER_BYPASS=0\nRCH_CARGO_WRAPPER_ORIGIN=caller'
        MOCK_SSH_STREAM_FILE="$MOCK_DIR/sdk-windows-$mode-artifact"
        MOCK_ARTIFACT_KIND=pe-amd64 write_mock_artifact "$MOCK_SSH_STREAM_FILE"
        status=0
        if [[ "$mode" == strict ]]; then
            result=$(act_run_native_build tool windows/amd64 v1.0.0 \
                12345678-1234-4234-8234-123456789abc \
                C:/build/.dsr-release-snapshots/sdk/source) || status=$?
        else
            result=$(act_run_native_build tool windows/amd64 v1.0.0 sdk-windows) || status=$?
        fi
        cmd=$(get_ssh_cmd)
        first_prefix="${cmd%%"$first_b64"*}"
        last_prefix="${cmd%%"$last_b64"*}"
        if [[ "$status" -ne 0 || "$cmd" != *"$first_b64"* || "$cmd" != *"$last_b64"* || \
              ${#first_prefix} -ge ${#last_prefix} ]] || \
           ! jq -e '.status == "success" and
             .build_influence_env.OPENSSL_DIR == "C:/configured/last with spaces" and
             ([.build_influence_env | keys[] | select(ascii_upcase == "OPENSSL_DIR")] | length) == 1 and
             .build_influence_env.OPENSSL_STATIC == "1" and
             .build_influence_env.X86_64_PC_WINDOWS_MSVC_OPENSSL_DIR == "C:/configured/target" and
             .build_influence_env.PKG_CONFIG == "C:/configured/pkg-config" and
             .build_influence_env.PKG_CONFIG_LIBDIR_AARCH64_UNKNOWN_LINUX_GNU == "C:/configured/pkgconfig" and
             .build_influence_env.LIBCLANG_PATH == "C:/configured/libclang"' <<< "$result" >/dev/null; then
            log_fail "$mode Windows SDK command/receipt mismatch: status=$status result=$result"
            continue
        fi
        log_pass "$mode Windows SDK receipt preserves configured values and case-insensitive last assignment"
        if ! command -v pwsh >/dev/null 2>&1; then
            printf 'SKIP %s Windows SDK runtime control: pwsh is not installed\n' "$mode"
            continue
        fi
        # Run only the generated environment mutations. StringDictionary has
        # Windows' case-insensitive environment semantics even on a POSIX test
        # host; this is a PowerShell control, not a native Windows build proof.
        if [[ "$mode" == strict ]]; then
            # Execute the actual shared environment constructor with the
            # ordered assignments emitted for the build. Its pure environment
            # boundary needs no substitute Windows path or process semantics.
            env_section="${cmd##*"$configured_marker"}"
            env_section="${env_section%%\$dsrContext=New-DsrCargoContext*}"
            env_section="${env_section//\'\'/\'}"
            if [[ "$env_section" == "$cmd" || "$env_section" != *"$last_b64"* ]]; then
                log_fail "$mode Windows configured context environment is missing"
                continue
            fi
        else
            env_section="${cmd#*\$psi.UseShellExecute=\$false}"
            env_section="${env_section#; }"
            env_section="${env_section%%\$psi.FileName=*}"
            if [[ "$env_section" == "$cmd" || "$env_section" != *"$(_act_rust_sdk_influence_regex)"* ]]; then
                log_fail "$mode Windows generated environment section is missing"
                continue
            fi
        fi
        script="$MOCK_DIR/sdk-windows-$mode.ps1"
        cat > "$script" <<'POWERSHELL'
$ErrorActionPreference = 'Stop'
$sdkEnvironment = New-Object System.Collections.Specialized.StringDictionary
foreach ($sdkName in @('OPENSSL_DIR', 'OPENSSL_NO_VENDOR', 'X86_64_PC_WINDOWS_MSVC_OPENSSL_DIR', 'PKG_CONFIG', 'PKG_CONFIG_PATH_aarch64-unknown-linux-gnu', 'HOST_PKG_CONFIG', 'TARGET_PKG_CONFIG_PATH', 'FONTCONFIG_NO_PKG_CONFIG', 'LIBCLANG_PATH')) {
    $sdkEnvironment[$sdkName] = 'ambient-value'
}
$sdkEnvironment['LIBCLANG_PATH_EXTRA'] = 'preserve'
$sdkEnvironment['RCH_CARGO_WRAPPER_BYPASS'] = '0'
$sdkEnvironment['RCH_CARGO_WRAPPER_ORIGIN'] = 'inherited'
$psi = [pscustomobject]@{ EnvironmentVariables = $sdkEnvironment }
POWERSHELL
        if [[ "$mode" == strict ]]; then
            printf '. '\''%s/cargo_context_windows.ps1'\''\n' "$_ACT_RUNNER_MODULE_DIR" >> "$script"
            cat >> "$script" <<'POWERSHELL'
foreach ($sdkName in $sdkEnvironment.Keys) {
    [Environment]::SetEnvironmentVariable($sdkName,$sdkEnvironment[$sdkName],'Process')
}
$dsrStrictHome='C:/managed/cargo'
$dsrConfiguredEnvironment=[Collections.Generic.List[string]]::new()
POWERSHELL
        fi
        printf '%s\n' "$env_section" >> "$script"
        if [[ "$mode" == strict ]]; then
            cat >> "$script" <<'POWERSHELL'
$sdkContext=New-DsrCargoContextEnvironment -CargoHome $dsrStrictHome -Environment ($dsrConfiguredEnvironment.ToArray())
$psi=[pscustomobject]@{EnvironmentVariables=$sdkContext.Environment}
POWERSHELL
        fi
        cat >> "$script" <<'POWERSHELL'
$sdkObserved = @{}
foreach ($sdkName in $psi.EnvironmentVariables.Keys) {
    $sdkObserved[$sdkName.ToUpperInvariant()] = $psi.EnvironmentVariables[$sdkName]
}
$sdkObserved | ConvertTo-Json -Compress
POWERSHELL
        observed=$(pwsh -NoProfile -NonInteractive -File "$script") || status=$?
        if [[ "$status" -eq 0 ]] && jq -e '
            .OPENSSL_DIR == "C:/configured/last with spaces" and .OPENSSL_STATIC == "1" and
            .X86_64_PC_WINDOWS_MSVC_OPENSSL_DIR == "C:/configured/target" and
            .PKG_CONFIG == "C:/configured/pkg-config" and
            .PKG_CONFIG_LIBDIR_AARCH64_UNKNOWN_LINUX_GNU == "C:/configured/pkgconfig" and
            .LIBCLANG_PATH == "C:/configured/libclang" and .LIBCLANG_PATH_EXTRA == "preserve" and
            (has("OPENSSL_NO_VENDOR") | not) and
            (has("PKG_CONFIG_PATH_AARCH64-UNKNOWN-LINUX-GNU") | not) and
            (has("HOST_PKG_CONFIG") | not) and (has("TARGET_PKG_CONFIG_PATH") | not) and
            (has("FONTCONFIG_NO_PKG_CONFIG") | not)' <<< "$observed" >/dev/null; then
            log_pass "$mode Windows generated PowerShell removes ambient SDK selectors before configured assignments"
        else
            log_fail "$mode Windows generated SDK cleanup failed: status=$status observed=$observed"
        fi
        if [[ "$status" -eq 0 ]] && jq -e '
            .RCH_DISABLED == "1" and .RCH_CARGO_WRAPPER_BYPASS == "1" and
            .RCH_CARGO_WRAPPER_ORIGIN == "rch"' <<< "$observed" >/dev/null; then
            log_pass "$mode Windows native child establishes the paired RCH Cargo markers"
        else
            log_fail "$mode Windows native child did not establish the paired RCH Cargo markers"
        fi
    done
}

test_frankenterm_windows_archive_manifest() {
    log_test "Windows family ZIP: exact manifest bytes and hostile namespace rejection"
    local fixture="$MOCK_DIR/windows-family-zip"
    mkdir "$fixture" || { log_fail "Cannot create Windows ZIP fixtures"; return; }
    python3 - "$fixture" <<'PY'
import hashlib, json, pathlib, stat, sys, zipfile
root = pathlib.Path(sys.argv[1])
components = {"ft.exe":"ft", "frankenterm-gui.exe":"frankenterm-gui",
    "frankenterm-mux-server.exe":"frankenterm-mux-server",
    "frankenterm-pty-guardian.exe":"frankenterm-pty-guardian"}
files = {name: ("synthetic ZIP-parser fixture: " + name).encode() for name in components}
files["verify-components.sh"] = b"synthetic verifier fixture"
manifest_name = "ft-windows-amd64.component-manifest.json"
records = []
for name, data in files.items():
    record = dict(path=name, bytes=len(data), sha256=hashlib.sha256(data).hexdigest(),
                  executable=name.endswith(".sh"), kind="executable" if name in components else "verifier")
    if name in components:
        record["component"] = components[name]
    records.append(record)
manifest = dict(schema_version="ft.atomic_component_manifest.v1", identity=dict(
    build_id="a"*64, source_revision="b"*40, version="1.2.3",
    target="x86_64-pc-windows-msvc", profile="release-interactive",
    feature_contract="application-family-gui-ft-mux-server-pty-guardian-default-features-v1"),
    inventory=dict(mode="exact", file_count=5), files=records)
def encoded(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode()
manifest["manifest_id"] = "sha256:" + hashlib.sha256(encoded(manifest)).hexdigest()
files[manifest_name] = encoded(manifest)
for case in ("valid", "bytes", "manifest", "duplicate", "case", "traversal", "missing", "symlink"):
    entries = list(files.items())
    if case == "bytes": entries[0] = (entries[0][0], b"changed executable")
    if case == "manifest": entries[-1] = (manifest_name, files[manifest_name].replace(b'"1.2.3"', b'"9.9.9"'))
    if case == "duplicate": entries[-1] = entries[0]
    if case == "case": entries[0] = ("FT.exe", entries[0][1])
    if case == "traversal": entries[0] = ("../ft.exe", entries[0][1])
    if case == "missing": entries.pop(1)
    with zipfile.ZipFile(root / (case + ".zip"), "x") as archive:
        for name, data in entries:
            info = zipfile.ZipInfo(name)
            info.create_system = 3
            mode = stat.S_IFREG | (0o700 if name.endswith(".sh") else 0o600)
            if case == "symlink" and name == "ft.exe": mode = stat.S_IFLNK | 0o777
            info.external_attr = mode << 16
            archive.writestr(info, data)
PY
    if [[ $? -ne 0 ]]; then log_fail "Windows ZIP fixture generation failed"; return; fi
    local revision=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
    local identity=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    local case
    if _act_validate_frankenterm_windows_archive "$fixture/valid.zip" "$revision" 1.2.3 "$identity"; then
        log_pass "Exact Windows family ZIP manifest accepted (parser fixture only)"
    else
        log_fail "Exact Windows family ZIP manifest rejected"
    fi
    for case in bytes manifest duplicate case traversal missing symlink; do
        if _act_validate_frankenterm_windows_archive "$fixture/$case.zip" "$revision" 1.2.3 "$identity" >/dev/null 2>&1; then
            log_fail "Windows ZIP accepted invalid $case fixture"
        else
            log_pass "Windows ZIP rejected $case fixture"
        fi
    done
}

test_unix_strict_rust_forces_out_of_snapshot_target_dir() {
    log_test "Unix Rust strict build: Cargo output stays outside source snapshot"
    reset_state
    local SDK_COMMAND_FILE="$MOCK_DIR/source-isolation-build.sh"
    MOCK_LANGUAGE="rust"
    MOCK_BUILD_CMD="cargo build --release"
    MOCK_BINARY_NAME="tool"
    MOCK_PLATFORM_ENV=$'CARGO_TARGET_DIR=in-tree-target\nCARGO_HOME=/ambient/cargo-home\nRUSTFLAGS=-C target-cpu=apple-m4\nXWIN_CACHE_DIR=/pinned/xwin-cache\nXWIN_MSVC_SYSROOT_DOWNLOAD_URL=https://example.invalid/pinned-sysroot.tar.xz'
    export RUSTC_WRAPPER="/ambient/evil-wrapper"
    export RUSTFLAGS="-C link-arg=ambient-evil"
    export CARGO_PROFILE_RELEASE_OPT_LEVEL="0"
    export CARGO_TARGET_AARCH64_APPLE_DARWIN_LINKER="/ambient/evil-linker"
    export XWIN_CACHE_DIR="/ambient/evil-xwin-cache"
    export XWIN_CROSS_COMPILER="ambient-evil-compiler"
    export DSR_RELEASE_GIT_SHA="ambient-evil-sha"
    export DSR_RELEASE_GIT_REF="ambient-evil-ref"
    MOCK_SSH_STREAM_FILE="$MOCK_DIR/strict-unix-artifact"
    write_mock_artifact "$MOCK_SSH_STREAM_FILE"

    local result
    result=$(
        host_health_is_ready() { [[ "$1" == "mmini" ]]; }
        act_run_native_build \
            "tool" "darwin/arm64" "v1.0.0" "run1" \
            "/remote/.dsr-release-snapshots/tool-run/source" \
            "1111111111111111111111111111111111111111" "v1.0.0" "mmini" 2>/dev/null
    )

    local cmd scp_args raw_ssh_args expected_target expected_home expected_sources environments
    # Check the actual compiler request, not the concatenated metadata,
    # verification and cleanup exchange (which may include staged launchers).
    cmd=$(cat "$SDK_COMMAND_FILE" 2>/dev/null)
    scp_args=$(get_scp_args)
    raw_ssh_args=$(get_raw_ssh_args)
    expected_target="/remote/.dsr-release-snapshots/tool-run/.cargo-target-darwin-arm64"
    expected_home=$(jq -r '.build_influence_env.CARGO_HOME // empty' <<< "$result")
    expected_sources=$(_test_native_dependency_sources)
    if [[ "$expected_home" == /remote/.dsr-release-snapshots/tool-run/.cargo-home-darwin-arm64-* && \
          "$cmd" == *"export \"CARGO_TARGET_DIR=$expected_target\""* && \
          "$cmd" == *"export \"CARGO_HOME=$expected_home\""* && \
          "$cmd" == *"unset RUSTC_WRAPPER;"* && "$cmd" == *"unset RUSTFLAGS;"* && \
          "$cmd" == *'case "$variable" in CARGO_*|RUST*|XWIN_*'* && \
          "$cmd" == *'export "RUSTFLAGS=-C target-cpu=apple-m4"'* && \
          "$cmd" == *'export "XWIN_CACHE_DIR=/pinned/xwin-cache"'* && \
          "$cmd" == *'export "XWIN_MSVC_SYSROOT_DOWNLOAD_URL=https://example.invalid/pinned-sysroot.tar.xz"'* && \
          "$cmd" == *'export "DSR_RELEASE_GIT_SHA=1111111111111111111111111111111111111111"'* && \
          "$cmd" == *'export "DSR_RELEASE_GIT_REF=v1.0.0"'* && \
          "$cmd" != *"/ambient/evil-wrapper"* && "$cmd" != *"ambient-evil"* && \
          "$cmd" != *"/ambient/evil-linker"* && \
          "$cmd" != *"CARGO_TARGET_DIR=in-tree-target"* && \
          "$cmd" != *"CARGO_HOME=/ambient/cargo-home"* && \
          -z "$scp_args" && "$raw_ssh_args" == *"cat --"* ]] && \
       echo "$result" | jq -e \
            --arg home "$expected_home" --argjson sources "$expected_sources" \
            '.build_influence_env.CARGO_HOME == $home and
             .cargo_isolation.cache_reuse == [] and
             .cargo_isolation.dependency_cache.mode == "private-copy" and
             .cargo_isolation.dependency_cache.seed.cargo_home == $home and
             .cargo_isolation.dependency_cache.final.cargo_home == $home and
             .cargo_isolation.dependency_sources == $sources and
             (.cargo_isolation.dependency_cache.seed | has("dependency_sources") | not) and
             (.cargo_isolation.dependency_cache.final | has("dependency_sources") | not) and
             .build_influence_env.RUSTFLAGS == "-C target-cpu=apple-m4" and
             .build_influence_env.XWIN_CACHE_DIR == "/pinned/xwin-cache" and
             .build_influence_env.XWIN_MSVC_SYSROOT_DOWNLOAD_URL == "https://example.invalid/pinned-sysroot.tar.xz" and
             .build_influence_env.DSR_RELEASE_GIT_SHA == "1111111111111111111111111111111111111111" and
             .build_influence_env.DSR_RELEASE_GIT_REF == "v1.0.0" and
             (.build_influence_env | has("RUSTC_WRAPPER") | not) and
             .status == "success" and
             (.collected_sha256 | test("^[0-9a-f]{64}$")) and
             .collected_size_bytes > 0 and
             (.collected_identity | test("^(gnu:|bsd:)"))' >/dev/null; then
        log_pass "Strict Unix build isolates Cargo config and compiler influence env"
    else
        log_fail "Strict Unix Cargo/env isolation was not enforced: cmd=$cmd scp=$scp_args result=$result"
    fi
    environments=$(_act_build_environments_json "$(jq -nc --argjson target "$result" '{targets:[$target]}')")
    if jq -e --argjson sources "$expected_sources" \
            'length == 1 and .[0].cargo_isolation.dependency_sources == $sources and
             (.[0].cargo_isolation.dependency_cache.seed | has("dependency_sources") | not)' \
            <<< "$environments" >/dev/null; then
        log_pass "Native worker and manifest projection retain the held dependency source authority"
    else
        log_fail "Native dependency source evidence was lost or mixed into cache evidence: $environments"
    fi
    if [[ "$(grep '^UNIX_GUARD_TIMEOUT:' "$SSH_ARGS_FILE")" == "UNIX_GUARD_TIMEOUT:$((_ACT_BUILD_TIMEOUT + 10))" ]] &&
       [[ "$cmd" == *DSR_TOOLCHAIN_IDENTITY_PY* && "$cmd" == *'cargo build --release'* ]]; then
        log_pass "Strict reconstructed compiler and toolchain checks share the Unix host guard"
    else
        log_fail "Strict compiler reconstruction bypassed the Unix host guard"
    fi
    unset RUSTC_WRAPPER RUSTFLAGS CARGO_PROFILE_RELEASE_OPT_LEVEL
    unset XWIN_CACHE_DIR XWIN_CROSS_COMPILER DSR_RELEASE_GIT_SHA DSR_RELEASE_GIT_REF
    unset CARGO_TARGET_AARCH64_APPLE_DARWIN_LINKER
}

test_unix_strict_rust_executes_xwin_sanitizer_before_exports() {
    log_test "Unix Rust strict build: XWIN sanitizer runs before configured exports"
    reset_state
    MOCK_LANGUAGE="rust"
    MOCK_BINARY_NAME="tool"
    MOCK_PLATFORM_ENV="XWIN_CACHE_DIR=/configured/xwin-cache"

    local strict_root="$MOCK_DIR/unix-xwin-order/run"
    local observed_env="$MOCK_DIR/unix-xwin-order/observed-env"
    # The strict launcher now admits metadata for every compiler context,
    # including reuse of a download seed. Exercise that real admission with a
    # dependency-free Cargo project; this ordering fixture needs no compiler.
    mkdir -p "$strict_root/source/src" "$strict_root/ambient"
    printf '[package]\nname="tool"\nversion="0.1.0"\nedition="2021"\n' > "$strict_root/source/Cargo.toml"
    printf 'fn main() {}\n' > "$strict_root/source/src/main.rs"
    printf 'version = 4\n[[package]]\nname = "tool"\nversion = "0.1.0"\n' > "$strict_root/source/Cargo.lock"
    bash "$SRC_DIR/cargo_cache.sh" snapshot "$strict_root/ambient" "$strict_root/.cargo-home" \
        "$strict_root/source/Cargo.lock" >/dev/null || return 1
    MOCK_BUILD_CMD="cargo metadata --frozen --format-version=1 >/dev/null && printf '%s\\n' \"\${XWIN_CACHE_DIR-<unset>}\" \"\${XWIN_CROSS_COMPILER-<unset>}\" > '$observed_env'"
    MOCK_SSH_STREAM_FILE="$MOCK_DIR/unix-xwin-order/artifact"
    write_mock_artifact "$MOCK_SSH_STREAM_FILE"
    export XWIN_CACHE_DIR="/ambient/evil-xwin-cache"
    export XWIN_CROSS_COMPILER="ambient-evil-compiler"

    local result status=0
    result=$(
        _act_ssh_exec() {
            printf '%s\n' "HOST:$1" "CMD:$2" > "$SSH_ARGS_FILE"
            "$BASH" -s <<< "$2"
        }
        act_run_native_build \
            "tool" "darwin/arm64" "v1.0.0" "run1" \
            "$strict_root/source" 2>/dev/null
    ) || status=$?

    local -a observed_values=()
    if [[ -f "$observed_env" ]]; then
        mapfile -t observed_values < "$observed_env"
    fi
    if [[ $status -eq 0 && ${#observed_values[@]} -eq 2 && \
          "${observed_values[0]}" == "/configured/xwin-cache" && \
          "${observed_values[1]}" == "<unset>" ]] && \
       echo "$result" | jq -e \
            '.status == "success" and
             .build_influence_env.XWIN_CACHE_DIR == "/configured/xwin-cache" and
             (.build_influence_env | has("XWIN_CROSS_COMPILER") | not)' >/dev/null; then
        log_pass "Ambient XWIN values are removed before configured XWIN values are exported"
    else
        log_fail "Executed XWIN sanitizer ordering was incorrect: status=$status values=${observed_values[*]-} result=$result"
    fi
    unset XWIN_CACHE_DIR XWIN_CROSS_COMPILER
}

test_windows_strict_rust_forces_out_of_snapshot_target_dir() {
    log_test "Windows Rust strict build: Cargo output stays outside source snapshot"
    reset_state
    MOCK_LANGUAGE="rust"
    MOCK_BUILD_CMD="cargo build --release"
    MOCK_BINARY_NAME="tool"
    MOCK_PLATFORM_ENV=$'CARGO_TARGET_DIR=in-tree-target\nCARGO_HOME=C:/ambient/cargo-home\nRUSTFLAGS=-C target-feature=+crt-static\nXwIn_CaChE_DiR=C:/pinned/xwin-cache-first\nxwin_cache_dir=C:/pinned/xwin-cache-last\nXWIN_MSVC_SYSROOT_DOWNLOAD_URL=https://example.invalid/pinned-sysroot.tar.xz'
    export RUSTC_WRAPPER="C:/ambient/evil-wrapper.exe"
    export RUSTFLAGS="-C link-arg=ambient-evil"
    export CARGO_PROFILE_RELEASE_OPT_LEVEL="0"
    export CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_LINKER="C:/ambient/evil-linker.exe"
    export XWIN_CACHE_DIR="C:/ambient/evil-xwin-cache"
    export XWIN_CROSS_COMPILER="ambient-evil-compiler"
    MOCK_SSH_STREAM_FILE="$MOCK_DIR/strict-windows-artifact"
    MOCK_ARTIFACT_KIND=pe-amd64 write_mock_artifact "$MOCK_SSH_STREAM_FILE"

    local result environments expected_toolchain
    expected_toolchain=$(_test_native_windows_toolchain 'C:/build/.dsr-release-snapshots/tool-run/source')
    result=$(act_run_native_build \
        "tool" "windows/amd64" "v1.0.0" "12345678-1234-4234-8234-123456789abc" \
        "C:/build/.dsr-release-snapshots/tool-run/source" 2>/dev/null)

    local cmd scp_args raw_ssh_args expected_target expected_home
    local first_xwin_value_b64 last_xwin_value_b64 first_xwin_prefix last_xwin_prefix
    cmd=$(get_ssh_cmd)
    scp_args=$(get_scp_args)
    raw_ssh_args=$(get_raw_ssh_args)
    first_xwin_value_b64=$(printf '%s' 'C:/pinned/xwin-cache-first' | base64 | tr -d '\r\n')
    last_xwin_value_b64=$(printf '%s' 'C:/pinned/xwin-cache-last' | base64 | tr -d '\r\n')
    first_xwin_prefix="${cmd%%"$first_xwin_value_b64"*}"
    last_xwin_prefix="${cmd%%"$last_xwin_value_b64"*}"
    expected_target="C:/d/t/12345678-1234-4234-8234-123456789abc/amd64"
    expected_home=$(jq -r '.cargo_isolation.cargo_home // ""' <<< "$result")
    if [[ "$cmd" == *"$expected_home"* && \
          "$cmd" == *'Assert-DsrCargoHome -Path $dsrStrictHome'* && \
          "$cmd" == *'New-DsrCargoContext -BuildCommand'* && \
          "$cmd" == *"Diagnostics.ProcessStartInfo"* && \
          "$cmd" == *"^(CARGO_|RUST|XWIN_|GIT_)"* && \
          "$cmd" == *"EnvironmentVariables.Clear"* && \
          "$cmd" == *"FromBase64String"* && \
          "$cmd" == *"$first_xwin_value_b64"* && \
          "$cmd" == *"$last_xwin_value_b64"* && \
          ${#first_xwin_prefix} -lt ${#last_xwin_prefix} && \
          "$cmd" != *"C:/ambient/evil-wrapper.exe"* && "$cmd" != *"ambient-evil"* && \
          "$cmd" != *"C:/ambient/evil-linker.exe"* && \
          "$cmd" != *"CARGO_TARGET_DIR=in-tree-target"* && \
          "$cmd" != *"CARGO_HOME=C:/ambient/cargo-home"* && \
          "$scp_args" == *"/build.ps1"* && "$raw_ssh_args" == *"File]::OpenRead"* && \
          "$raw_ssh_args" == *"CopyTo"* && \
          "$raw_ssh_args" == *'$output.Dispose()'* ]] && \
       echo "$result" | jq -e \
            --arg home "$expected_home" --argjson sources "$(_test_native_dependency_sources)" \
            --argjson toolchain "$expected_toolchain" \
            '.build_influence_env.CARGO_HOME == $home and
             ($home | startswith("C:/build/.dsr-release-snapshots/tool-run/.c-")) and
             .cargo_isolation.cache_reuse == [] and
             .cargo_isolation.dependency_cache.seed.mode == "private-copy" and
             .cargo_isolation.dependency_cache.seed.selection.kind == "cargo-lock-downloads" and
             .cargo_isolation.dependency_cache.seed.selection.lockfile_sha256 == $sources.authentication.lockfile_sha256 and
             .cargo_isolation.dependency_cache.final.mode == "inventory" and
             (.cargo_isolation.dependency_cache.final | has("selection") | not) and
             .cargo_isolation.cargo_context.fingerprint == ("5" * 64) and
             .cargo_isolation.cargo_context.receipt_sha256 == ("6" * 64) and
             .cargo_isolation.toolchain == $toolchain and
             (.cargo_isolation.cargo_context | keys | sort) == ["fingerprint", "receipt_sha256", "schema_version"] and
             .cargo_isolation.dependency_sources == $sources and
             (.cargo_isolation.dependency_cache.seed | has("dependency_sources") | not) and
             (.cargo_isolation.dependency_cache.seed | has("cargo_context") | not) and
             (.cargo_isolation.dependency_cache.seed | has("toolchain") | not) and
             .build_influence_env.RUSTFLAGS == "-C target-feature=+crt-static" and
             .build_influence_env.XWIN_CACHE_DIR == "C:/pinned/xwin-cache-last" and
             ([.build_influence_env | keys[] | select(ascii_upcase == "XWIN_CACHE_DIR")] | length) == 1 and
             .build_influence_env.XWIN_MSVC_SYSROOT_DOWNLOAD_URL == "https://example.invalid/pinned-sysroot.tar.xz" and
             (.build_influence_env | has("RUSTC_WRAPPER") | not) and
             .status == "success" and
             (.collected_sha256 | test("^[0-9a-f]{64}$")) and
             .collected_size_bytes > 0 and
             (.collected_identity | test("^(gnu:|bsd:)"))' >/dev/null; then
        log_pass "Strict Windows build isolates Cargo config and compiler influence env"
    else
        log_fail "Strict Windows Cargo/env isolation was not enforced: cmd=$cmd scp=$scp_args result=$result"
    fi
    environments=$(_act_build_environments_json "$(jq -nc --argjson target "$result" '{targets:[$target]}')")
    if jq -e --argjson toolchain "$expected_toolchain" 'length == 1 and
            .[0].cargo_isolation.toolchain == $toolchain and
            (.[0].cargo_isolation.cargo_context | keys | sort) == ["fingerprint", "receipt_sha256", "schema_version"]' \
            <<< "$environments" >/dev/null; then
        log_pass "Windows executable identities and digest-only context survive manifest projection"
    else
        log_fail "Windows toolchain evidence changed during manifest projection: $environments"
    fi
    unset RUSTC_WRAPPER RUSTFLAGS CARGO_PROFILE_RELEASE_OPT_LEVEL
    unset XWIN_CACHE_DIR XWIN_CROSS_COMPILER
    unset CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_LINKER
}

test_strict_native_source_binding() {
    log_test "Strict native source binding: reject absent or unhealthy authority before side effects"
    local binding_case result status source_root bound_host sentinel
    for binding_case in missing-root missing-host unhealthy missing-health; do
        reset_state
        source_root="/remote/release/source"
        bound_host="mmini"
        sentinel="$MOCK_DIR/binding-$binding_case-side-effect"
        [[ "$binding_case" == "missing-root" ]] && source_root=""
        [[ "$binding_case" == "missing-host" ]] && bound_host=""
        status=0
        result=$(
            act_get_native_host() { printf 'selected\n' >> "$sentinel"; printf 'wlap\n'; }
            act_get_local_path() { printf 'configured\n' >> "$sentinel"; printf '/local/path/tool\n'; }
            _act_ssh_exec() { printf 'ssh\n' >> "$sentinel"; return 99; }
            host_health_is_ready() { [[ "$binding_case" != "unhealthy" ]]; }
            [[ "$binding_case" != "missing-health" ]] || unset -f host_health_is_ready
            act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" \
                "$source_root" "1111111111111111111111111111111111111111" "v1.0.0" "$bound_host"
        ) || status=$?
        if [[ "$status" -eq 4 && ! -e "$sentinel" ]] && \
           jq -e '.status == "error" and .exit_code == 4' <<< "$result" >/dev/null; then
            log_pass "Strict $binding_case fails before selection, configuration, or SSH"
        else
            log_fail "Strict $binding_case escaped its source boundary: status=$status result=$result"
        fi
    done

    reset_state
    sentinel="$MOCK_DIR/binding-positive-selector"
    MOCK_SSH_STREAM_FILE="$MOCK_DIR/binding-positive-artifact"
    write_mock_artifact "$MOCK_SSH_STREAM_FILE"
    status=0
    result=$(
        # Strict non-Rust staging reads the pinned source dependencies. Use
        # the real config reader and parser for this single-repository fixture,
        # preserving the host/source admission checks under test.
        export DSR_CONFIG_DIR="$MOCK_DIR" DSR_REPOS_FILE="$MOCK_DIR/repos.yaml"
        local binding_repo="$MOCK_DIR/binding-source" binding_sha
        git init -q -b main "$binding_repo" || exit 1
        printf 'package main\nfunc main() {}\n' > "$binding_repo/main.go"
        git -C "$binding_repo" add main.go || exit 1
        git -C "$binding_repo" -c user.name='DSR Fixture' \
            -c user.email='fixture@example.invalid' -c commit.gpgsign=false \
            commit -qm 'Pinned source binding fixture' || exit 1
        binding_sha=$(git -C "$binding_repo" rev-parse HEAD) || exit 1
        jq -nc --arg local_path "$binding_repo" \
            '{tool_name:"tool", repo:"owner/tool", local_path:$local_path,
              language:"go", binary_name:"tool", build_cmd:"go build", sibling_crates:[]}' \
            > "$ACT_REPOS_DIR/tool.yaml" || exit 1
        unset -f yq
        source "$SRC_DIR/config.sh"
        act_get_native_host() { printf 'selected\n' > "$sentinel"; printf 'wlap\n'; }
        host_health_is_ready() { [[ "$1" == "mmini" ]]; }
        act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" \
            "/remote/release/source" "$binding_sha" "v1.0.0" "mmini"
    ) || status=$?
    if [[ "$status" -eq 0 && ! -e "$sentinel" ]] && \
       jq -e '.status == "success" and .host == "mmini"' <<< "$result" >/dev/null && \
       [[ "$(get_ssh_cmd)" == *"/remote/release/source"* ]]; then
        log_pass "Strict native build stays on its synchronized host despite selector drift"
    else
        log_fail "Strict native build lost its source host: status=$status result=$result"
    fi
}

test_unix_strict_validation_failure_stops_build() {
    log_test "Unix Rust strict build: isolation failure stops build command"
    reset_state
    MOCK_LANGUAGE="rust"
    local strict_root="$MOCK_DIR/unix-fail-fast/run"
    local sentinel="$MOCK_DIR/unix-fail-fast-build-ran"
    mkdir -p "$strict_root/source" "$strict_root/.cargo-home"
    printf '[net]\noffline = false\n' > "$strict_root/.cargo-home/config.toml"
    MOCK_BUILD_CMD="printf reached > '$sentinel'"

    local status=0
    (
        _act_ssh_exec() { "$BASH" -s <<< "$2"; }
        act_run_native_build \
            "tool" "darwin/arm64" "v1.0.0" "run1" \
            "$strict_root/source" >/dev/null 2>&1
    ) || status=$?

    if [[ $status -ne 0 && ! -e "$sentinel" ]]; then
        log_pass "Unix strict validation failure prevented the build sentinel"
    else
        log_fail "Unix strict validation failure reached the build command"
    fi
}

test_unix_strict_dependency_sources_authority() {
    log_test "Strict Unix Rust: cache copies alone cannot authorize dependency sources"
    local boundary status prepared launched
    for boundary in missing metadata_digest lockfile_digest authentication_counts root_count; do
        reset_state
        MOCK_LANGUAGE=rust
        MOCK_BUILD_CMD='cargo build --release'
        prepared="$MOCK_DIR/sources-$boundary-prepared"
        launched="$MOCK_DIR/sources-$boundary-launched"
        status=0
        (
            _act_prepare_unix_private_cargo_home() {
                printf 'prepared\n' > "$prepared"
                jq -nc --argjson sources "$(_test_native_dependency_sources)" --arg boundary "$boundary" '
                    {schema_version:1,mode:"private-copy",cargo_home:"/remote/run/private-home",
                     receipt_path:"/remote/run/private-home/.dsr-cache-seed.json",
                     receipt_sha256:("1"*64),inventory_sha256:("2"*64),
                     caches:["git","registry"],file_count:6,size_bytes:256,dependency_sources:$sources}
                    | if $boundary == "missing" then del(.dependency_sources)
                      elif $boundary == "metadata_digest" then .dependency_sources.metadata_sha256 = ("7"*63)
                      elif $boundary == "lockfile_digest" then del(.dependency_sources.authentication.lockfile_sha256)
                      elif $boundary == "authentication_counts" then .dependency_sources.authentication.locked_git_packages = 2
                      else .dependency_sources.root_count = 3 end'
            }
            _act_ssh_exec() { printf 'launched\n' > "$launched"; return 99; }
            act_run_native_build tool darwin/arm64 v1.0.0 source-authority \
                /remote/run/source >/dev/null 2>&1
        ) || status=$?
        if [[ "$status" -eq 4 && -s "$prepared" && ! -e "$launched" ]]; then
            log_pass "Strict Unix $boundary source authority rejected before process launch"
        else
            log_fail "Strict Unix $boundary evidence reached a process: status=$status"
        fi
    done
}

test_windows_strict_dependency_sources_authority() {
    log_test "Strict Windows Rust: copied cache receipts cannot replace authenticated sources"
    local boundary status prepared command
    for boundary in missing metadata_digest lockfile_digest authentication_counts root_count \
            selection_missing selection_kind selection_lock selection_count selection_revision; do
        reset_state
        MOCK_LANGUAGE=rust
        MOCK_BUILD_CMD='cargo build --release'
        MOCK_LOCAL_PATH='C:/Users/dsr/projects/tool'
        prepared="$MOCK_DIR/windows-sources-$boundary-prepared"
        status=0
        (
            _act_prepare_windows_private_cargo_home() {
                printf 'prepared\n' > "$prepared"
                jq -nc --argjson sources "$(_test_native_dependency_sources)" \
                    --argjson toolchain "$(_test_native_windows_toolchain 'C:/run/source')" --arg boundary "$boundary" '
                    {schema_version:1,mode:"private-copy",cargo_home:"C:/run/private-home",
                     receipt_path:"C:/run/private-home/.dsr-cache-seed.json",
                     receipt_sha256:("1"*64),inventory_sha256:("2"*64),
                     caches:["git","registry"],file_count:6,size_bytes:256,dependency_sources:$sources,toolchain:$toolchain,
                     selection:{kind:"cargo-lock-downloads",lockfile_sha256:$sources.authentication.lockfile_sha256,
                         registry_packages:1,git_revisions:[("a"*40)]},
                     cargo_context:{schema_version:1,fingerprint:("5"*64),receipt_sha256:("6"*64)}}
                    | if $boundary == "missing" then del(.dependency_sources)
                      elif $boundary == "metadata_digest" then .dependency_sources.metadata_sha256 = ("7"*63)
                      elif $boundary == "lockfile_digest" then del(.dependency_sources.authentication.lockfile_sha256)
                      elif $boundary == "authentication_counts" then .dependency_sources.authentication.locked_git_packages = 2
                      elif $boundary == "selection_missing" then del(.selection)
                      elif $boundary == "selection_kind" then .selection.kind = "whole-cache"
                      elif $boundary == "selection_lock" then .selection.lockfile_sha256 = ("0"*64)
                      elif $boundary == "selection_count" then .selection.registry_packages = -1
                      elif $boundary == "selection_revision" then .selection.git_revisions = ["not-a-commit"]
                      else .dependency_sources.root_count = 3 end'
            }
            act_run_native_build tool windows/amd64 v1.0.0 \
                12345678-1234-4234-8234-123456789abc C:/run/source >/dev/null 2>&1
        ) || status=$?
        command=$(get_ssh_cmd)
        if [[ "$status" -eq 4 && -s "$prepared" &&
              "$command" != *'$dsrBuildResult=Invoke-DsrCargoContext'* ]]; then
            log_pass "Strict Windows $boundary source authority rejected before compiler launch"
        else
            log_fail "Strict Windows $boundary evidence reached a process: status=$status"
        fi
    done
}

test_windows_strict_toolchain_authority() {
    log_test "Strict Windows Rust: executable identities are required before compilation"
    local boundary status prepared command
    for boundary in missing cwd compiler_path linker_hash resolved_pair script_kind config_path; do
        reset_state
        MOCK_LANGUAGE=rust
        MOCK_BUILD_CMD='cargo build --release'
        MOCK_LOCAL_PATH='C:/Users/dsr/projects/tool'
        prepared="$MOCK_DIR/windows-toolchain-$boundary-prepared"
        status=0
        (
            _act_prepare_windows_private_cargo_home() {
                printf 'prepared\n' > "$prepared"
                jq -nc --argjson sources "$(_test_native_dependency_sources)" \
                    --argjson toolchain "$(_test_native_windows_toolchain 'C:/run/source')" --arg boundary "$boundary" '
                    {schema_version:1,mode:"private-copy",cargo_home:"C:/run/private-home",
                     receipt_path:"C:/run/private-home/.dsr-cache-seed.json",
                     receipt_sha256:("1"*64),inventory_sha256:("2"*64),
                     caches:["git","registry"],file_count:6,size_bytes:256,
                     dependency_sources:$sources,toolchain:$toolchain,
                     selection:{kind:"cargo-lock-downloads",lockfile_sha256:$sources.authentication.lockfile_sha256,
                         registry_packages:1,git_revisions:[("a"*40)]},
                     cargo_context:{schema_version:1,fingerprint:("5"*64),receipt_sha256:("6"*64)}}
                    | if $boundary == "missing" then del(.toolchain)
                      elif $boundary == "cwd" then .toolchain.cwd = "C:/other/source"
                      elif $boundary == "compiler_path" then .toolchain.tools.rustc.selected_path = "/usr/bin/rustc"
                      elif $boundary == "linker_hash" then .toolchain.tools.linker.selected_sha256 = ("c"*63)
                      elif $boundary == "resolved_pair" then del(.toolchain.tools.cargo.resolved_sha256)
                      elif $boundary == "script_kind" then .toolchain.tools.cargo.selected_kind = "script"
                      else .toolchain.selection.cargo_config[0].path = "relative/config.toml" end'
            }
            act_run_native_build tool windows/amd64 v1.0.0 \
                12345678-1234-4234-8234-123456789abc C:/run/source >/dev/null 2>&1
        ) || status=$?
        command=$(get_ssh_cmd)
        if [[ "$status" -eq 4 && -s "$prepared" &&
              "$command" != *'$dsrBuildResult=Invoke-DsrCargoContext'* ]]; then
            log_pass "Strict Windows $boundary toolchain authority rejected before compiler launch"
        else
            log_fail "Strict Windows $boundary toolchain authority reached compilation: status=$status"
        fi
    done
}

test_windows_strict_dependency_sources_final_gate() {
    log_test "Strict Windows Rust: independent source admission gates artifact collection"
    local boundary result status finish_args raw_ssh expected_sources source_root command
    expected_sources=$(_test_native_dependency_sources)
    source_root=C:/build/windows-source-final/source
    for boundary in admitted changed; do
        reset_state
        MOCK_LANGUAGE=rust
        MOCK_BUILD_CMD='cargo build --release'
        MOCK_LOCAL_PATH='C:/Users/dsr/projects/tool'
        MOCK_SSH_STREAM_FILE="$MOCK_DIR/windows-source-final-$boundary-artifact"
        MOCK_ARTIFACT_KIND=pe-amd64 write_mock_artifact "$MOCK_SSH_STREAM_FILE"
        finish_args="$MOCK_DIR/windows-source-final-$boundary-arguments.json"
        status=0
        result=$(
            _act_finish_windows_private_cargo_home() {
                local native_execution=false
                if [[ "${1:-}" == --native-execution ]]; then native_execution=true; shift; fi
                jq -nc --arg host "$1" --arg home "$2" --arg seed "$3" \
                    --arg source "${4-}" --argjson sources "${5-null}" \
                    --arg command "${6-}" --arg environment "${7-}" --argjson context "${8-null}" \
                    '{host:$host,home:$home,seed:$seed,source:$source,sources:$sources,
                      command:$command,environment:$environment,context:$context}' > "$finish_args"
                if [[ "$boundary" == changed ]]; then
                    [[ "$native_execution" != true ]] || printf '{"command_exit_code":7,"receipt":null}\n'
                    return 7
                fi
                jq -nc --arg home "$2" --argjson native_execution "$native_execution" '
                    {schema_version:1,mode:"inventory",cargo_home:$home,
                    receipt_path:($home + ".final.json"),receipt_sha256:("1"*64),
                    inventory_sha256:("2"*64),caches:["git","registry"],file_count:6,size_bytes:256}
                    | if $native_execution then {command_exit_code:0,receipt:.} else . end'
            }
            act_run_native_build tool windows/amd64 v1.0.0 \
                12345678-1234-4234-8234-123456789abc "$source_root"
        ) 2>/dev/null || status=$?
        raw_ssh=$(get_raw_ssh_args)
        command=$(get_ssh_cmd)
        if [[ ! -s "$finish_args" ]] || ! jq -e --arg root "$source_root" --argjson sources "$expected_sources" \
                '.source == $root and .sources == $sources and .seed == ("3"*64) and
                 .command == "cargo build --release" and
                 (.home as $home | .environment | contains("CARGO_HOME=" + $home)) and
                 .context.fingerprint == ("5"*64) and .context.receipt_sha256 == ("6"*64) and
                 (.home | startswith("C:/build/windows-source-final/.c-"))' \
                "$finish_args" >/dev/null; then
            log_fail "Strict Windows $boundary finish did not receive held source authority"
        elif [[ "$boundary" == admitted && "$status" -eq 0 && "$raw_ssh" == *'File]::OpenRead'* &&
                "$command" == *'Invoke-DsrCargoSources -Operation verify'* ]] && \
             jq -e --argjson sources "$expected_sources" '.status == "success" and
                 .cargo_isolation.dependency_sources == $sources and
                 .cargo_isolation.dependency_cache.seed.selection.kind == "cargo-lock-downloads" and
                 .cargo_isolation.dependency_cache.seed.selection.lockfile_sha256 == $sources.authentication.lockfile_sha256 and
                 .cargo_isolation.dependency_cache.final.mode == "inventory" and
                 (.cargo_isolation.dependency_cache.final | has("selection") | not)' <<< "$result" >/dev/null; then
            log_pass "Strict Windows source authority reaches pre-build checks, independent finish, and results"
        elif [[ "$boundary" == changed && "$status" -ne 0 && -z "$raw_ssh" ]] && \
             jq -e --argjson sources "$expected_sources" '.status != "success" and
                 ((.artifact_path // "") == "") and .cargo_isolation.dependency_cache.final == null and
                 .cargo_isolation.dependency_sources == $sources' <<< "$result" >/dev/null; then
            log_pass "Independent Windows source refusal prevents collection after remote success"
        else
            log_fail "Strict Windows $boundary source finish failed: status=$status result=$result"
        fi
    done
}

test_unix_strict_dependency_sources_final_gate() {
    log_test "Strict Unix Rust: successful remote execution still requires source verification"
    local boundary result status finish_args raw_ssh expected_sources source_root SDK_COMMAND_FILE
    expected_sources=$(_test_native_dependency_sources)
    source_root=/remote/source-final/source
    for boundary in admitted pre_changed changed; do
        reset_state
        MOCK_LANGUAGE=rust
        MOCK_BUILD_CMD='cargo build --release'
        MOCK_SSH_STREAM_FILE="$MOCK_DIR/source-final-$boundary-artifact"
        write_mock_artifact "$MOCK_SSH_STREAM_FILE"
        finish_args="$MOCK_DIR/source-final-$boundary-arguments.json"
        SDK_COMMAND_FILE="$MOCK_DIR/source-final-$boundary-build.sh"
        [[ "$boundary" != pre_changed ]] || MOCK_SOURCE_VERIFY_EXIT_CODE=7
        status=0
        result=$(
            _act_finish_unix_private_cargo_home() {
                local native_execution=false
                if [[ "${1:-}" == --native-execution ]]; then native_execution=true; shift; fi
                jq -nc --arg host "$1" --arg home "$2" --arg seed "$3" \
                    --arg source "${4-}" --argjson sources "${5-null}" \
                    '{host:$host,home:$home,seed:$seed,source:$source,sources:$sources}' > "$finish_args"
                # The compiler transport reports success in both cases. The
                # independent finish request must still be authoritative when
                # a remote command skips its own verification postlude.
                if [[ "$boundary" == changed ]]; then
                    [[ "$native_execution" != true ]] || printf '{"command_exit_code":7,"receipt":null}\n'
                    return 7
                fi
                jq -nc --arg home "$2" --argjson native_execution "$native_execution" '
                    {schema_version:1,mode:"inventory",cargo_home:$home,
                    receipt_path:($home + ".final.json"),receipt_sha256:("1"*64),
                    inventory_sha256:("2"*64),caches:["git","registry"],file_count:6,size_bytes:256}
                    | if $native_execution then {command_exit_code:0,receipt:.} else . end'
            }
            act_run_native_build tool darwin/arm64 v1.0.0 source-final "$source_root"
        ) 2>/dev/null || status=$?
        raw_ssh=$(get_raw_ssh_args)
        if [[ "$boundary" == pre_changed ]]; then
            if [[ "$status" -ne 0 && ! -e "$SDK_COMMAND_FILE" && ! -e "$finish_args" && -z "$raw_ssh" ]] && \
               jq -e '.status != "success" and ((.artifact_path // "") == "")' <<< "$result" >/dev/null; then
                log_pass "Precompilation source verification failure prevents compiler and collection requests"
            else
                log_fail "Precompilation source refusal reached the compiler or collector: status=$status result=$result"
            fi
        elif [[ ! -s "$finish_args" ]] || ! jq -e --arg root "$source_root" --argjson sources "$expected_sources" \
                '.source == $root and .sources == $sources and .seed == ("1"*64) and
                 (.home | startswith("/remote/source-final/.cargo-home-darwin-arm64-"))' \
                "$finish_args" >/dev/null; then
            log_fail "Strict Unix $boundary finish did not receive held source authority"
        elif [[ "$boundary" == admitted && "$status" -eq 0 && "$raw_ssh" == *'cat --'* ]] && \
             jq -e --argjson sources "$expected_sources" '.status == "success" and
                 .cargo_isolation.dependency_sources == $sources and
                 .cargo_isolation.dependency_cache.final.mode == "inventory"' <<< "$result" >/dev/null; then
            log_pass "Strict Unix source authority reaches independent finish and the successful result"
        elif [[ "$boundary" == changed && "$status" -ne 0 && -z "$raw_ssh" ]] && \
             jq -e --argjson sources "$expected_sources" '.status != "success" and
                 ((.artifact_path // "") == "") and .cargo_isolation.dependency_cache.final == null and
                 .cargo_isolation.dependency_sources == $sources' <<< "$result" >/dev/null; then
            log_pass "Independent source verification failure blocks artifact collection after remote success"
        else
            log_fail "Strict Unix $boundary source finish boundary failed: status=$status result=$result"
        fi
    done
}

test_unix_strict_dependency_source_transport_size() {
    log_test "Strict Unix Rust: cached build commands stay within their transport limits"
    reset_state
    MOCK_LANGUAGE=rust
    MOCK_BUILD_CMD='cargo build --release'
    MOCK_STRICT_CARGO_CACHE_ROOT=/remote/private-build-cache
    MOCK_SSH_STREAM_FILE="$MOCK_DIR/source-transport-artifact"
    write_mock_artifact "$MOCK_SSH_STREAM_FILE"
    local SDK_COMMAND_FILE="$MOCK_DIR/source-transport-build.sh"
    local result status=0 command bytes
    result=$(act_run_native_build tool darwin/arm64 v1.0.0 source-transport \
        /remote/source-transport/source 2>/dev/null) || status=$?
    command=$(cat "$SDK_COMMAND_FILE" 2>/dev/null)
    bytes=$(printf '%s' "$command" | wc -c | tr -d ' ')
    # Linux permits at most 128 KiB in one exec argument. _act_ssh_exec sends
    # programs above its argv bound on stdin (dsr-00n2; the transport itself is
    # exercised by test_ssh_exec_large_program.sh). Check the actual generated
    # text against the route it takes, without pretending the mock compiler
    # transport executes the Cargo/cache program itself.
    local transport=argv transport_ok=false
    if _act_unix_program_needs_stdin "$command"; then
        transport=stdin
        "$BASH" -n -s <<< $'{\n'"$command"$'\n} </dev/null' && transport_ok=true
    elif [[ "$bytes" -lt 131072 ]] && "$BASH" -c 'test -n "$1"' source-transport "$command"; then
        transport_ok=true
    fi
    if [[ "$status" -eq 0 && "$bytes" -gt 0 && "$transport_ok" == true &&
          "$command" == *'CARGO_BUILD_BUILD_DIR'* && "$command" == *'DSR_TOOLCHAIN_IDENTITY_PY'* &&
          "$command" != *'dsr_verified_sources='* ]] && \
       jq -e '.status == "success" and
           .cargo_isolation.intermediate_cache.receipt.final_output_policy == "fresh-run-target-detached-under-custody"' \
           <<< "$result" >/dev/null; then
        log_pass "Cached compiler request is $bytes bytes and reaches the host intact via $transport"
    else
        log_fail "Cached compiler request exceeded or skipped its transport boundary: status=$status bytes=$bytes transport=$transport"
    fi
}

test_windows_strict_validation_failure_stops_build() {
    log_test "Windows Rust strict build: missing context authority guards process launch"
    reset_state
    MOCK_LANGUAGE="rust"
    MOCK_BUILD_CMD="cargo build --release"
    local sentinel="$MOCK_DIR/windows-fail-fast-build-ran"
    local prepared="$MOCK_DIR/windows-fail-fast-cache-prepared"
    local status=0
    (
        # The fixture supplies storage and dependency preparation separately;
        # this test observes the subsequent context-admission boundary.
        _act_windows_short_target_directory() { printf '%s\n' 'C:/build/private-target'; }
        _act_prepare_windows_private_cargo_home() {
            printf 'prepared\n' > "$prepared"
            # Valid private-cache evidence alone must not authorize a Windows
            # compiler after metadata/build context binding became mandatory.
            jq -nc --argjson sources "$(_test_native_dependency_sources)" \
                --argjson toolchain "$(_test_native_windows_toolchain 'C:/build/.dsr-release-snapshots/tool-run/source')" '
                {schema_version:1,mode:"private-copy",cargo_home:"C:/build/private-home",
                receipt_path:"C:/build/private-home/.dsr-cache-seed.json",receipt_sha256:("3"*64),
                inventory_sha256:("4"*64),caches:["git","registry"],file_count:6,size_bytes:256,
                dependency_sources:$sources,toolchain:$toolchain,
                selection:{kind:"cargo-lock-downloads",lockfile_sha256:$sources.authentication.lockfile_sha256,
                    registry_packages:1,git_revisions:[("a"*40)]}}'
        }
        _act_ssh_exec() {
            printf 'reached\n' > "$sentinel"
            return 1
        }
        act_run_native_build \
            "tool" "windows/amd64" "v1.0.0" "12345678-1234-4234-8234-123456789abc" \
            "C:/build/.dsr-release-snapshots/tool-run/source" >/dev/null 2>&1
    ) || status=$?

    if [[ $status -ne 0 && -s "$prepared" && ! -e "$sentinel" ]]; then
        log_pass "Windows context authority is required after successful private-cache preparation"
    else
        log_fail "Windows strict validation failure reached process launch"
    fi
}

test_strict_collector_keeps_symlink_victim_unchanged() {
    log_test "Strict collection: held descriptor defeats destination replacement"
    reset_state

    local destination="$MOCK_DIR/strict-race/artifact"
    local victim="$MOCK_DIR/strict-race/victim"
    mkdir -p "$(dirname "$destination")"
    printf 'victim must remain unchanged\n' > "$victim"

    local status=0
    (
        replace_destination_then_stream() {
            mv "$destination" "${destination}.opened" || return 1
            ln -s "$victim" "$destination" || return 1
            printf 'artifact bytes\n'
        }
        _act_collect_stream_exclusive \
            "$destination" 700 replace_destination_then_stream
    ) >/dev/null 2>&1 || status=$?

    if [[ $status -eq 4 && "$(cat "$victim")" == "victim must remain unchanged" ]]; then
        log_pass "Strict collector rejected replacement without touching symlink victim"
    else
        log_fail "Strict collector accepted destination replacement or changed victim"
    fi
}

test_strict_collector_rejects_partial_producer_failure() {
    log_test "Strict collection: partial producer failure has no receipt"
    reset_state

    local destination="$MOCK_DIR/strict-partial/artifact"
    mkdir -p "$(dirname "$destination")"
    local receipt status=0
    receipt=$(
        partial_producer() {
            printf 'partial bytes\n'
            return 23
        }
        _act_collect_stream_exclusive "$destination" 700 partial_producer
    ) || status=$?

    if [[ $status -eq 7 && -z "$receipt" && -s "$destination" ]]; then
        log_pass "Strict collector retained partial evidence but emitted no receipt"
    else
        log_fail "Partial producer failure was accepted: status=$status receipt=$receipt"
    fi
}

test_strict_collection_loop_streams_every_remote_artifact() {
    log_test "Strict collection: remote streams never drain the collection loop"
    reset_state

    # Production collects workspace members and additional artifacts inside
    # `while read` loops fed by process substitutions.  A remote stream that
    # inherits that stdin (ssh without -n) swallows the loop's remaining
    # lines, so only the FIRST artifact was ever collected — silently, since
    # the loop simply ended.  The fake ssh reads stdin to EOF exactly like
    # the real one before answering; three artifacts per transport are
    # expected on the other side.
    local loop_dir="$MOCK_DIR/strict-loop"
    local collected_file="$loop_dir/collected.txt"
    mkdir -p "$loop_dir/unix" "$loop_dir/windows"
    (
        ssh() {
            cat >/dev/null
            printf 'artifact bytes for %s\n' "${!#}"
        }
        local name
        while IFS= read -r name; do
            if _act_collect_stream_exclusive "$loop_dir/unix/$name" 600 \
                    _act_stream_remote_unix_file mock-unix "/remote/$name" >/dev/null; then
                printf 'unix:%s\n' "$name" >> "$collected_file"
            fi
        done < <(printf '%s\n' first second third)
        while IFS= read -r name; do
            if _act_collect_stream_exclusive "$loop_dir/windows/$name" 600 \
                    _act_stream_remote_windows_file mock-windows "C:/remote/$name" >/dev/null; then
                printf 'windows:%s\n' "$name" >> "$collected_file"
            fi
        done < <(printf '%s\n' first second third)
    ) 2>/dev/null

    local expected
    expected=$(printf '%s\n' unix:first unix:second unix:third \
        windows:first windows:second windows:third)
    if [[ -f "$collected_file" && "$(cat "$collected_file")" == "$expected" && \
          -s "$loop_dir/unix/third" && -s "$loop_dir/windows/third" ]]; then
        log_pass "Every artifact in the collection loop was streamed"
    else
        log_fail "Collection loop lost artifacts: collected=$(tr '\n' ' ' < "$collected_file" 2>/dev/null)"
    fi
}

test_strict_windows_bare_name_retry_uses_fresh_destination() {
    log_test "Strict collection: Windows bare-name retry gets a fresh destination"
    reset_state
    MOCK_LANGUAGE="rust"
    MOCK_BUILD_CMD="cargo build --release"
    MOCK_BINARY_NAME="tool"

    local attempts_file="$MOCK_DIR/strict-windows-retry-attempts"
    local complete_file="$MOCK_DIR/strict-windows-complete"
    MOCK_ARTIFACT_KIND=pe-amd64 write_mock_artifact "$complete_file"
    local result
    result=$(
        ssh() {
            local remote_command
            remote_command=$(_test_decode_remote_command "${!#}")
            printf '%s\n' "$remote_command" >> "$attempts_file"
            if [[ "$remote_command" == *"tool.exe"* ]]; then
                printf 'partial exe attempt\n'
                return 1
            fi
            cat "$complete_file"
        }
        act_run_native_build \
            "tool" "windows/amd64" "v1.0.0" "23456789-1234-4234-8234-123456789abc" \
            "C:/build/.dsr-release-snapshots/tool-run/source" 2>/dev/null
    )

    local collected_path attempt_count retained_count retained_path
    collected_path=$(jq -r '.artifact_path // empty' <<< "$result")
    attempt_count=$(wc -l < "$attempts_file" | tr -d ' ')
    retained_count=$(find "$ACT_ARTIFACTS_DIR" -path '*23456789-1234-4234-8234-123456789abc*' \
        -type f -name 'tool.exe' | wc -l | tr -d ' ')
    retained_path=$(find "$ACT_ARTIFACTS_DIR" -path '*23456789-1234-4234-8234-123456789abc*/retry.*/tool.exe' \
        -type f)
    if [[ "$attempt_count" -eq 2 && "$retained_count" -eq 2 && \
          "$collected_path" == */tool.exe && "$collected_path" != */retry.*/* && \
          -f "$retained_path" && "$(cat "$retained_path")" == 'partial exe attempt' && \
          "$(get_scp_args)" == *"/build.ps1"* ]] && \
       cmp -s "$collected_path" "$complete_file" && \
       jq -e '.status == "success" and (.collected_sha256 | test("^[0-9a-f]{64}$"))' \
           <<< "$result" >/dev/null; then
        log_pass "Strict Windows retry retained partial evidence and streamed the bare-name executable"
    else
        log_fail "Strict Windows retry did not isolate attempts: result=$result attempts=$attempt_count files=$retained_count"
    fi
}

test_unix_chained_with_and() {
    log_test "Unix: commands run under fail-fast shell mode"
    reset_state

    act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" >/dev/null 2>&1

    local cmd
    cmd=$(get_ssh_cmd)

    if [[ "$cmd" == "set -e; cd "* ]]; then
        log_pass "Commands run with set -e before cd and build"
    else
        log_fail "Expected fail-fast command construction in: $cmd"
    fi
}

test_unix_host_path_override() {
    log_test "Unix: uses host_paths override when set"
    reset_state
    MOCK_HOST_PATH_MMINI="/Users/jemanuel/projects/tool"

    act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" >/dev/null 2>&1

    local cmd
    cmd=$(get_ssh_cmd)

    if [[ "$cmd" == *"cd '/Users/jemanuel/projects/tool'"* ]]; then
        log_pass "Uses host_paths override: /Users/jemanuel/projects/tool"
    else
        log_fail "Expected host_paths override in: $cmd"
    fi
}

test_unix_fallback_to_local_path() {
    log_test "Unix: falls back to local_path when no host_paths"
    reset_state
    MOCK_HOST_PATH_MMINI=""  # No override
    MOCK_LOCAL_PATH="/data/projects/mytool"

    act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" >/dev/null 2>&1

    local cmd
    cmd=$(get_ssh_cmd)

    if [[ "$cmd" == *"cd '/data/projects/mytool'"* ]]; then
        log_pass "Falls back to local_path"
    else
        log_fail "Expected fallback to local_path in: $cmd"
    fi
}

# ============================================================================
# Test Cases: Windows Command Construction
# ============================================================================

test_windows_build_guard_transport_and_timeout_validation() {
    log_test "Windows guard: literal source survives transport and invalid deadlines fail"
    local utf8_command utf8_payload
    utf8_command=$(_act_windows_encoded_powershell "Write-Output '日本語'" pwsh)
    utf8_payload=$(printf '%s' "${utf8_command##* }" | base64 -d | iconv -f UTF-16LE -t UTF-8)
    if [[ "$utf8_payload" == '[Console]::OutputEncoding=[Text.UTF8Encoding]::new(); '* ]]; then
        log_pass "Windows wrapper explicitly emits UTF-8 instead of inherited console bytes"
    else
        log_fail "Windows wrapper omitted UTF-8 output encoding"
    fi
    local script=$'Write-Output '\''日本語 '\'''\'' quoted'\''\nexit 37'
    local guard encoded decoded bad rejected=true
    guard=$(_act_windows_build_guard_script 30 "$script") || {
        log_fail "Guard construction failed"
        return
    }
    encoded=$(_act_windows_encoded_powershell "$guard") || {
        log_fail "Guard transport encoding failed"
        return
    }
    decoded=$(_test_decode_remote_command "$encoded")
    if [[ "$decoded" == "$script" ]]; then
        log_pass "Guard preserves exact Unicode, quoting, newline and exit script"
    else
        log_fail "Guard changed the original build script"
    fi
    # The actual private Cargo runtime is already larger than Windows accepts
    # as a child command line. Preserve that complete source through the same
    # generator/transport boundary; the PowerShell fixture executes it by file.
    local large_script large_guard large_encoded large_decoded
    large_script=$(printf '# retained build runtime\n%.0s' {1..9000})$'\n'"$script"
    if ! large_guard=$(_act_windows_build_guard_script 30 "$large_script") ||
       ! large_encoded=$(_act_windows_encoded_powershell "$large_guard") ||
       ! large_decoded=$(_test_decode_remote_command "$large_encoded"); then
        log_fail "Large guard transport failed"
        return
    fi
    if [[ "${#large_script}" -gt 131072 && "$large_decoded" == "$large_script" ]]; then
        log_pass "Guard retains a complete script larger than process argument limits"
    else
        log_fail "Large guard source was truncated or changed"
    fi
    for bad in 0 -1 2147484 invalid '1;exit'; do
        if _act_windows_build_guard_script "$bad" "$script" >/dev/null 2>&1; then
            rejected=false
        fi
    done
    if $rejected; then
        log_pass "Guard rejects invalid or overflowing remote deadlines"
    else
        log_fail "Guard accepted an invalid remote deadline"
    fi
    local source_path parent parent_quoted staged_command staged_guard setup_command
    for source_path in '/c/Users/dsr/work tree/tool' "C:/Users/O'Brien/tool" 'C:/tool'; do
        case "$source_path" in
            /c/*) parent='c:/Users/dsr/work tree' ;;
            "C:/Users/O'Brien/tool") parent="C:/Users/O'Brien" ;;
            *) parent='C:/' ;;
        esac
        parent_quoted="${parent//\'/\'\'}"
        reset_state
        if ! staged_command=$(_act_windows_stage_build_script wlap "$source_path" "$script"); then
            log_fail "Guard staging refused the admitted Windows path: $source_path"
            continue
        fi
        staged_guard=$(_act_windows_command_script "$staged_command") || {
            log_fail "Guard staging returned an invalid file launcher"
            continue
        }
        setup_command=$(get_ssh_cmd)
        if [[ "$setup_command" == *"Get-Item -LiteralPath '$parent_quoted' -Force"* &&
              "$staged_guard" == *"Get-Item -LiteralPath '${parent_quoted%/}/launcher-"* ]]; then
            log_pass "Guard uses the existing parent with literal Windows path: $source_path"
        else
            log_fail "Guard staging changed the Windows parent or quoting: $source_path"
        fi
        if [[ "$(cat "$MOCK_DIR/staged-command.ps1")" == "$script" &&
              ${#staged_command} -le 7000 && "$staged_guard" == *'Launcher digest mismatch'* &&
              "$staged_guard" == *'[IO.FileShare]::Read'* ]]; then
            log_pass "Staging retains exact source and sends only its held file launcher"
        else
            log_fail "Staging changed source bytes or lost bounded held-file transport"
        fi
        if [[ "$staged_guard" == *'| ForEach-Object { [Console]::Error.WriteLine($_) }'* &&
              "$staged_guard" == *"if (\$LASTEXITCODE -ne 0) { throw 'Launcher security scan failed' }"* ]]; then
            log_pass "Scanner diagnostics stay off protocol stdout and failures remain fatal"
        else
            log_fail "Scanner diagnostics pollute protocol stdout or failure gate is missing"
        fi
    done
}

test_windows_cd_command() {
    log_test "Windows: cd /d with double quotes and backslashes"
    reset_state
    MOCK_LOCAL_PATH="/c/Users/jeffr/projects/tool"

    act_run_native_build "tool" "windows/amd64" "v1.0.0" "run1" >/dev/null 2>&1

    local cmd
    cmd=$(get_ssh_cmd)

    # Windows should convert / to \ and use double quotes
    if [[ "$cmd" == *'cd /d "'* ]] && [[ "$cmd" == *'\'* ]]; then
        log_pass "Windows uses cd /d with backslashes"
    else
        log_fail "Expected Windows cd /d with backslashes in: $cmd"
    fi
}

test_windows_env_set_syntax() {
    log_test "Windows: env vars use set syntax"
    reset_state
    MOCK_LOCAL_PATH="/c/Users/jeffr/projects/tool"
    MOCK_GLOBAL_ENV="CARGO_TERM_COLOR=always"

    act_run_native_build "tool" "windows/amd64" "v1.0.0" "run1" >/dev/null 2>&1

    local cmd
    cmd=$(get_ssh_cmd)

    if [[ "$cmd" == *'set "'*'='*'"'* ]] || [[ "$cmd" == *'set "CARGO_TERM_COLOR=always"'* ]]; then
        log_pass "Windows uses set for env vars"
    else
        log_fail "Expected Windows set syntax in: $cmd"
    fi
}

test_windows_slash_conversion() {
    log_test "Windows: forward slashes converted to backslashes"
    reset_state
    MOCK_LOCAL_PATH="/c/Users/jeffr/projects/tool"

    act_run_native_build "tool" "windows/amd64" "v1.0.0" "run1" >/dev/null 2>&1

    local cmd
    cmd=$(get_ssh_cmd)

    # Check for backslash in the path
    if [[ "$cmd" == *'\c\Users\jeffr\projects\tool'* ]]; then
        log_pass "Forward slashes converted to backslashes"
    else
        log_fail "Expected backslash path in: $cmd"
    fi
}

test_windows_rsync_path_conversion() {
    log_test "Windows: rsync path uses /cygdrive form"
    reset_state

    local path
    path=$(_act_windows_rsync_path "C:/Users/jeffr/release-work/tool")

    if [[ "$path" == "/cygdrive/c/Users/jeffr/release-work/tool" ]]; then
        log_pass "Windows rsync path converted to /cygdrive form"
    else
        log_fail "Expected /cygdrive path but got: $path"
    fi
}

test_windows_rsync_probe_uses_where() {
    log_test "Windows: rsync probe uses where, not command -v"
    reset_state

    _act_has_rsync "wlap" >/dev/null 2>&1 || true

    local ssh_args
    ssh_args=$(get_raw_ssh_args)

    if [[ "$ssh_args" == *"where rsync >NUL 2>&1"* ]]; then
        log_pass "Windows rsync probe uses where"
    else
        log_fail "Expected Windows rsync probe to use where in: $ssh_args"
    fi
}

test_windows_sync_uses_cygdrive_remote_path() {
    log_test "Windows: rsync sync uses cygdrive remote path"
    reset_state

    local local_src="$MOCK_DIR/local-src"
    mkdir -p "$local_src"
    printf 'hello\n' > "$local_src/hello.txt"

    _act_sync_source "wlap" "$local_src" "C:/Users/jeffr/release-work/tool" >/dev/null 2>&1

    local rsync_args
    rsync_args=$(get_rsync_args)

    if [[ "$rsync_args" == *"wlap:/cygdrive/c/Users/jeffr/release-work/tool/"* ]]; then
        log_pass "Windows rsync sync uses /cygdrive remote path"
    else
        log_fail "Expected /cygdrive rsync target in: $rsync_args"
    fi
}

test_sync_uses_gitignore_exclude_file_by_default() {
    log_test "Sync: uses .gitignore as rsync exclude file by default"
    reset_state

    local local_src="$MOCK_DIR/local-src-gitignore"
    mkdir -p "$local_src"
    printf 'src/test_*.rs\n' > "$local_src/.gitignore"
    printf 'hello\n' > "$local_src/hello.txt"

    _act_sync_source "wlap" "$local_src" "C:/Users/jeffr/release-work/tool" >/dev/null 2>&1

    local rsync_args
    rsync_args=$(get_rsync_args)

    if [[ "$rsync_args" == *"--exclude-from=$local_src/.gitignore"* ]]; then
        log_pass ".gitignore is injected into rsync excludes by default"
    else
        log_fail "Expected --exclude-from=.gitignore in: $rsync_args"
    fi
}

test_sync_can_disable_gitignore_exclude_file() {
    log_test "Sync: can disable .gitignore rsync excludes"
    reset_state

    local local_src="$MOCK_DIR/local-src-gitignore-disabled"
    mkdir -p "$local_src"
    printf 'src/test_*.rs\n' > "$local_src/.gitignore"
    printf 'hello\n' > "$local_src/hello.txt"

    _act_sync_source "wlap" "$local_src" "C:/Users/jeffr/release-work/tool" --no-gitignore-excludes >/dev/null 2>&1

    local rsync_args
    rsync_args=$(get_rsync_args)

    if [[ "$rsync_args" == *"--exclude-from="* ]]; then
        log_fail "Did not expect --exclude-from=.gitignore in: $rsync_args"
    else
        log_pass ".gitignore excludes can be disabled per sync"
    fi
}

# ============================================================================
# Test Cases: Path Handling
# ============================================================================

test_path_with_spaces_unix() {
    log_test "Path with spaces (Unix): properly quoted"
    reset_state
    MOCK_LOCAL_PATH="/Users/John Doe/My Projects/tool"

    act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" >/dev/null 2>&1

    local cmd
    cmd=$(get_ssh_cmd)

    # Single quotes should protect spaces
    if [[ "$cmd" == *"cd '/Users/John Doe/My Projects/tool'"* ]]; then
        log_pass "Spaces handled with single quotes"
    else
        log_fail "Expected proper quoting for spaces in: $cmd"
    fi
}

test_path_with_single_quote() {
    log_test "Path with single quote: properly escaped"
    reset_state
    MOCK_LOCAL_PATH="/Users/O'Brien/projects/tool"

    act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" >/dev/null 2>&1

    local cmd
    cmd=$(get_ssh_cmd)

    # Single quote should be escaped as '\''
    if [[ "$cmd" == *"'\\''"* ]] || [[ "$cmd" == *"O'Brien"* ]]; then
        log_pass "Single quote in path handled"
    else
        log_fail "Expected escaped single quote in: $cmd"
    fi
}

# ============================================================================
# Test Cases: SCP Commands
# ============================================================================

test_scp_unix_artifact_path() {
    log_test "SCP Unix: correct artifact path for Go"
    reset_state
    MOCK_LANGUAGE="go"
    MOCK_BINARY_NAME="mytool"
    MOCK_LOCAL_PATH="/local/path/mytool"

    act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" >/dev/null 2>&1

    local scp_args
    scp_args=$(get_scp_args)

    # Go binary should be at project root
    # Note: scp now uses separate shell arguments, so path is not embedded-quoted
    if [[ "$scp_args" == *"mmini:/local/path/mytool/mytool "* ]]; then
        log_pass "Go artifact path correct: /local/path/mytool/mytool"
    else
        log_fail "Expected Go artifact path in: $scp_args"
    fi
}

test_go_artifact_path_honors_gobin() {
    log_test "Go artifact path honors absolute GOBIN outside the source root"

    local unix_path windows_path
    unix_path=$(act_get_remote_artifact_path \
        "go" "/snapshot/source" $'GOBIN=/snapshot/go-bin-linux-amd64' \
        "mytool" "linux/amd64")
    windows_path=$(act_get_remote_artifact_path \
        "go" "/snapshot/source" $'GOBIN=/snapshot/go-bin-windows-amd64' \
        "mytool" "windows/amd64")

    if [[ "$unix_path" == "/snapshot/go-bin-linux-amd64/mytool" && \
          "$windows_path" == "/snapshot/go-bin-windows-amd64/mytool.exe" ]]; then
        log_pass "Go artifact paths resolve from GOBIN for Unix and Windows targets"
    else
        log_fail "Unexpected GOBIN artifact paths: unix=$unix_path windows=$windows_path"
    fi
}

test_windows_literal_artifact_paths() {
    log_test "Windows companion paths preserve literal names and binary suffix rules"
    local name actual expected status
    for name in ui-1.6.0-x86_64.msi bundle.zip manifest.json verify-components.sh NOTICE cli.EXE; do
        actual=$(act_get_remote_artifact_path rust 'C:\source' \
            $'CARGO_TARGET_DIR=D:/build-output\nCARGO_BUILD_TARGET=x86_64-pc-windows-msvc' \
            "$name" windows/amd64 release-interactive file)
        expected="D:/build-output/x86_64-pc-windows-msvc/release-interactive/$name"
        if [[ "$actual" == "$expected" ]]; then
            log_pass "Literal companion preserved: $name"
        else
            log_fail "Literal companion $name resolved to $actual (expected $expected)"
        fi
    done
    for name in tool tool.exe tool.EXE tool.debug; do
        actual=$(act_get_remote_artifact_path go C:/source 'GOBIN=D:/go-output' \
            "$name" windows/amd64)
        case "$name" in
            tool.debug) expected=D:/go-output/tool.debug.exe ;;
            *) expected=D:/go-output/tool.exe ;;
        esac
        if [[ "$actual" == "$expected" ]]; then
            log_pass "Executable suffix preserved: $name"
        else
            log_fail "Executable suffix changed for $name: $actual"
        fi
    done
    actual=$(act_get_remote_artifact_path rust /source 'CARGO_TARGET_DIR=out' \
        NOTICE linux/amd64 debug file)
    if [[ "$actual" == /source/out/debug/NOTICE ]]; then
        log_pass "Unix literal file keeps configured output root and profile"
    else
        log_fail "Unix literal output path changed: $actual"
    fi
    status=0
    actual=$(act_get_remote_artifact_path go C:/source '' tool windows/amd64 release unknown) || status=$?
    if [[ "$status" -eq 4 && -z "$actual" ]]; then
        log_pass "Unknown artifact kind refuses before resolving a path"
    else
        log_fail "Unknown artifact kind was accepted: status=$status path=$actual"
    fi
}

# Compilation and SSH are controlled protocol boundaries. The production
# collector, content validators, paths and collection receipts operate on the
# actual fixture files, including the deliberate .exe decoy.
_test_windows_companion_collection() (
    local fixture_mode="$1" inputs="$2" case_dir="$3" missing_name="${4:-}" mutation="${5:-}"
    local selected_triple="${6:-}"
    local override="" sha="" ref="" bound_host=""
    exec 2> "$case_dir/stderr"
    _log_error() { printf '%s\n' "$*" >&2; }
    _literal_remote_file() {
        local remote="$1" selected
        printf '%s\n' "$remote" >> "$case_dir/requests"
        if [[ -n "$selected_triple" ]]; then
            [[ "$remote" == C:/*/"$selected_triple"/release/* ]] || return 7
            selected="${remote##*/}"
        elif [[ "$fixture_mode" == strict && "$MOCK_LANGUAGE" == go ]]; then
            [[ "$remote" =~ ^C:/literal/dsr-build-tool-windows-amd64-[a-f0-9]{32}/source/([^/]+)$ ]] || return 7
            selected="${BASH_REMATCH[1]}"
        else
            [[ "$remote" == C:/literal/source/* ]] || return 7
            selected="${remote#C:/literal/source/}"
        fi
        [[ "$selected" != */* && "$selected" != "$missing_name" ]] || return 7
        [[ -f "$inputs/$selected" ]] || return 7
        printf '%s\n' "$inputs/$selected"
    }
    scp() {
        local source="${*: -2:1}" destination="${!#}" selected
        if [[ "$destination" == wlap:*/build.ps1 ]]; then
            _test_capture_windows_launcher "$source" "$destination"
            return $?
        fi
        [[ "$source" == wlap:* ]] || return 7
        selected=$(_literal_remote_file "${source#wlap:}") || return 7
        cp "$selected" "$destination"
    }
    ssh() {
        local program remote selected
        program=$(_test_decode_remote_command "${!#}") || return 7
        [[ "$program" == *"[IO.File]::OpenRead('"* ]] || return 7
        remote="${program#*OpenRead(\'}"
        remote="${remote%%\'*}"
        selected=$(_literal_remote_file "$remote") || return 7
        cat "$selected"
    }
    if [[ "$mutation" == after-json-validation ]]; then
        # Validate real JSON first, then change bytes on the same inode. The
        # surrounding receipt gate, not the parser, must catch this mutation.
        # shellcheck source=src/artifact_formats.sh
        source "$SRC_DIR/artifact_formats.sh" || return 3
        artifact_format_validate_json() {
            _artifact_format_validate json "$@" || return $?
            printf 'changed after content admission\n' >> "$1"
        }
    fi
    [[ "$fixture_mode" != strict ]] || override="$MOCK_LOCAL_PATH"
    if [[ "$fixture_mode" == strict && "$MOCK_LANGUAGE" == go ]]; then
        local checkout="$MOCK_DIR/windows-go-source"
        if [[ ! -d "$checkout/.git" ]]; then
            git init -q -b main "$checkout" || return 1
            printf 'module fixture/tool\n\ngo 1.21\n' > "$checkout/go.mod"
            printf 'package main\nfunc main() {}\n' > "$checkout/main.go"
            git -C "$checkout" add go.mod main.go &&
                git -C "$checkout" -c user.name=DSR-Test -c user.email=dsr-test@example.invalid commit -qm fixture &&
                git -C "$checkout" tag v1.6.0 || return 1
        fi
        ref=v1.6.0
        sha=$(git -C "$checkout" rev-parse "$ref^{commit}") || return 1
        bound_host=wlap
        export DSR_CONFIG_DIR="$case_dir/config" ACT_REPOS_DIR="$case_dir/config/repos.d"
        export DSR_REPOS_FILE="$case_dir/config/repos.yaml"
        mkdir -p "$ACT_REPOS_DIR" || return 1
        jq -nc --arg path "$checkout" --argjson files "${MOCK_WORKSPACE_ARCHIVE_FILES:-[]}" \
            --argjson additional "$MOCK_WORKSPACE_ADDITIONAL_ARTIFACTS" \
            '{tool_name:"tool",repo:"Test/tool",local_path:$path,language:"go",binary_name:"tool",
              build_cmd:"go build",targets:["windows/amd64"],sibling_crates:[],
              workspace_archive_files:{"windows/amd64":$files},
              workspace_additional_artifacts:{"windows/amd64":$additional}}' > "$ACT_REPOS_DIR/tool.yaml" || return 1
        unset -f yq
        # shellcheck source=../../src/config.sh
        source "$SRC_DIR/config.sh" || return 1
    fi
    ACT_ARTIFACTS_DIR="$case_dir/artifacts" \
        act_run_native_build tool windows/amd64 v1.6.0 \
            44444444-4444-4444-8444-444444444444 "$override" "$sha" "$ref" "$bound_host" "$selected_triple"
)

test_native_variant_companion_collection() {
    log_test "Each native compiler task collects only its declared companion files"
    reset_state
    MOCK_LANGUAGE=rust
    MOCK_BUILD_CMD='cargo build --release --target "$DSR_TARGET_TRIPLE"'
    MOCK_LOCAL_PATH=C:/literal/source
    MOCK_ADDITIONAL_TARGET_TRIPLES='{"windows/amd64":["x86_64-pc-windows-msvc","x86_64-pc-windows-gnu"]}'
    MOCK_WORKSPACE_ADDITIONAL_ARTIFACTS='[
        {"name":"common.json","format":"json"},
        {"name":"msvc-runtime.json","format":"json","target_triple":"x86_64-pc-windows-msvc"},
        {"name":"gnu-runtime.json","format":"json","target_triple":"x86_64-pc-windows-gnu"}]'
    local inputs mode triple expected case_dir result status missing
    inputs=$(mktemp -d "$MOCK_DIR/native-owned-companions.XXXXXXXX") || return
    MOCK_ARTIFACT_KIND=pe-amd64 write_mock_artifact "$inputs/tool.exe"
    printf '{"shared":true}\n' > "$inputs/common.json"
    printf '{"runtime":"msvc"}\n' > "$inputs/msvc-runtime.json"
    printf '{"runtime":"gnu"}\n' > "$inputs/gnu-runtime.json"
    # The compile/SSH boundary uses the same existing protocol fixture. This
    # exercises production selection, transport, content checks and receipts;
    # it does not claim to execute a Windows compiler.
    for mode in ordinary strict; do
        for triple in x86_64-pc-windows-msvc x86_64-pc-windows-gnu; do
            MOCK_COMPANION_NATIVE_TRIPLE="$triple"
            expected='["gnu-runtime.json"]'
            [[ "$triple" != x86_64-pc-windows-msvc ]] || expected='["common.json","msvc-runtime.json"]'
            for missing in '' gnu-runtime.json; do
                [[ -z "$missing" || "$triple" == x86_64-pc-windows-gnu ]] || continue
                case_dir=$(mktemp -d "$MOCK_DIR/native-owned-${mode}.XXXXXXXX") || return
                status=0
                result=$(_test_windows_companion_collection "$mode" "$inputs" "$case_dir" "$missing" "" "$triple") || status=$?
                printf '%s\n' "$result" > "$case_dir/result.json"
                if [[ -n "$missing" ]]; then
                    if jq -e '.status != "success" and
                        all(.additional_artifacts[]?; (.path | endswith("/gnu-runtime.json")) | not)' \
                        <<< "$result" >/dev/null &&
                        grep -q 'Failed to collect additional release artifact gnu-runtime.json' "$case_dir/stderr" &&
                        grep -q '/x86_64-pc-windows-gnu/release/gnu-runtime.json' "$case_dir/requests"; then
                        log_pass "$mode secondary task refuses a missing variant-owned companion"
                    else
                        log_fail "$mode secondary task accepted its missing companion: $case_dir"
                    fi
                elif [[ "$status" == 0 ]] && jq -e --arg triple "$triple" --argjson expected "$expected" '
                    .status == "success" and
                    ([.additional_artifacts[].path | split("/") | last] | sort) == $expected and
                    all(.additional_artifacts[]; if (.path | endswith("/common.json"))
                        then (has("target_triple") | not) else .target_triple == $triple end)
                ' <<< "$result" >/dev/null; then
                    log_pass "$mode $triple retains only its own validated files and exact selector"
                else
                    log_fail "$mode native companion selection failed: status=$status evidence=$case_dir"
                fi
            done
        done
    done
}

test_windows_literal_companion_collection() {
    log_test "Windows companions: actual ordinary and strict collection retain exact bytes and names"
    reset_state
    MOCK_LANGUAGE=go
    MOCK_LOCAL_PATH=C:/literal/source
    MOCK_WORKSPACE_ARCHIVE_FILES='[{"name":"verify-components.sh","executable":true},{"name":"manifest.json","executable":false}]'
    MOCK_WORKSPACE_ADDITIONAL_ARTIFACTS='["ui-1.6.0-x86_64.msi","bundle.zip","NOTICE"]'
    local inputs
    inputs=$(mktemp -d "$MOCK_DIR/literal-input.XXXXXXXX") || { log_fail "Cannot create companion inputs"; return; }
    MOCK_ARTIFACT_KIND=pe-amd64 write_mock_artifact "$inputs/tool.exe"
    printf '#!/bin/sh\nprintf verified\\n\n' > "$inputs/verify-components.sh"
    printf '{"version":"1.6.0","fixture":true}\n' > "$inputs/manifest.json"
    # Format is intentionally outside this collection test. Distinct bytes and
    # the original basename must survive transport and receipt generation.
    printf '\320\317\021\340\241\261\032\341retained MSI payload\n' > "$inputs/ui-1.6.0-x86_64.msi"
    printf 'retained archive payload\n' > "$inputs/bundle.zip"
    printf 'retained extensionless notice\n' > "$inputs/NOTICE"
    printf 'wrong suffix decoy\n' > "$inputs/ui-1.6.0-x86_64.msi.exe"
    local mode outcome case_dir result status missing_name name path digest size identity source_pattern
    for mode in ordinary strict; do
        source_pattern=C:/literal/source
        [[ "$mode" != strict ]] || source_pattern='C:/literal/dsr-build-tool-windows-amd64-[0-9a-f]{32}/source'
        for outcome in complete missing; do
            case_dir=$(mktemp -d "$MOCK_DIR/literal-${mode}-${outcome}.XXXXXXXX") || return
            status=0
            missing_name=""
            [[ "$outcome" != missing ]] || missing_name=ui-1.6.0-x86_64.msi
            result=$(_test_windows_companion_collection "$mode" "$inputs" "$case_dir" "$missing_name") || status=$?
            printf '%s\n' "$result" > "$case_dir/result.json"
            if [[ "$outcome" == missing ]]; then
                if jq -e '.status != "success" and
                    all(.additional_artifacts[]; (.path | endswith("/ui-1.6.0-x86_64.msi")) | not)' \
                    <<< "$result" >/dev/null 2>&1 &&
                   grep -Eq "$source_pattern/"'ui-1\.6\.0-x86_64\.msi([^[:alnum:].]|$)' "$case_dir/stderr" &&
                   ! grep -Fq 'ui-1.6.0-x86_64.msi.exe' "$case_dir/requests" &&
                   { [[ "$mode" == ordinary ]] || [[ "$status" -eq 7 ]]; }; then
                    log_pass "$mode missing MSI refuses its receipt, reports exact path and never uses the .exe decoy"
                else
                    log_fail "$mode missing MSI was accepted or lost its path diagnostic: status=$status result=$result"
                fi
                continue
            fi
            if [[ "$status" -eq 0 ]] && jq -e '.status == "success" and
                (.artifact_paths | length) == 3 and (.additional_artifacts | length) == 3' \
                <<< "$result" >/dev/null 2>&1; then
                log_pass "$mode full native collector admits all configured companion names"
            else
                log_fail "$mode native collection failed: status=$status result=$result"
                continue
            fi
            for name in verify-components.sh manifest.json ui-1.6.0-x86_64.msi bundle.zip NOTICE; do
                path=$(jq -r --arg name "$name" \
                    '[.artifact_paths[], .additional_artifacts[].path][] |
                     select(endswith("/" + $name))' <<< "$result")
                if [[ -f "$path" ]] && cmp -s "$inputs/$name" "$path" &&
                   { [[ "$name" == verify-components.sh && -x "$path" ]] ||
                     [[ "$name" != verify-components.sh && ! -x "$path" ]]; }; then
                    log_pass "$mode retains bytes and declared permissions for $name"
                else
                    log_fail "$mode companion bytes, name or mode changed: $name ($path)"
                fi
            done
            for name in ui-1.6.0-x86_64.msi bundle.zip NOTICE; do
                path=$(jq -r --arg name "$name" '.additional_artifacts[] |
                    select(.path | endswith("/" + $name)) | .path' <<< "$result")
                digest=$(_act_sha256 "$inputs/$name")
                size=$(_act_file_size "$inputs/$name")
                identity=$(_act_file_identity "$path")
                if jq -e --arg path "$path" --arg digest "$digest" --arg identity "$identity" \
                    --argjson size "$size" '.additional_artifacts[] |
                    select(.path == $path) | .sha256 == $digest and .size_bytes == $size and .identity == $identity' \
                    <<< "$result" >/dev/null 2>&1; then
                    log_pass "$mode binds actual $name bytes and destination identity into its receipt"
                else
                    log_fail "$mode retained an invalid $name receipt"
                fi
            done
        done
    done
}

test_typed_additional_artifact_preflight() {
    log_test "Typed companion declarations reject before source or compiler side effects"
    local invalid case_dir result status
    for invalid in unknown-format unsafe-name nonselected-invalid descriptor-keys duplicate-owner; do
        reset_state
        MOCK_LANGUAGE=go
        MOCK_LOCAL_PATH=C:/literal/source
        case "$invalid" in
            unknown-format) MOCK_WORKSPACE_ADDITIONAL_ARTIFACTS='[{"name":"installer.msi","format":"guess"}]' ;;
            unsafe-name) MOCK_WORKSPACE_ADDITIONAL_ARTIFACTS='[{"name":"../installer.msi","format":"msi"}]' ;;
            nonselected-invalid)
                MOCK_WORKSPACE_ADDITIONAL_MAP='{"windows/amd64":[{"name":"installer.msi","format":"msi"}],"linux/armv7":[{"name":"notes.json","format":"guess"}]}' ;;
            descriptor-keys) MOCK_WORKSPACE_ADDITIONAL_ARTIFACTS='[{"name":"installer.msi","format":"msi","path":"elsewhere"}]' ;;
            duplicate-owner)
                MOCK_WORKSPACE_ADDITIONAL_MAP='{"windows/amd64":[{"name":"Installer.msi","format":"msi"}],"linux/amd64":["installer.msi"]}' ;;
        esac
        case_dir=$(mktemp -d "$MOCK_DIR/typed-preflight-${invalid}.XXXXXXXX") || return
        status=0
        result=$(
            exec 2> "$case_dir/stderr"
            _act_ssh_exec() { printf 'unexpected source/compiler command\n' >> "$case_dir/events"; return 99; }
            ACT_ARTIFACTS_DIR="$case_dir/artifacts" act_run_native_build tool windows/amd64 v1.6.0 \
                44444444-4444-4444-8444-444444444444
        ) || status=$?
        if [[ "$status" -eq 4 && ! -e "$case_dir/events" && ! -e "$case_dir/artifacts" ]] &&
           jq -e '.status == "error" and .exit_code == 4' <<< "$result" >/dev/null &&
           grep -q workspace_additional_artifacts "$case_dir/stderr"; then
            log_pass "$invalid declaration refuses before source, compiler and artifact writes"
        else
            log_fail "$invalid declaration crossed preflight: status=$status result=$result"
        fi
    done

    log_test "Actual configuration parser admits typed act owners and refuses malformed producers before work"
    local route owner job
    for route in load orchestrate native act-control native-control; do
        case_dir=$(mktemp -d "$MOCK_DIR/typed-producer-${route}.XXXXXXXX") || return
        mkdir -p "$case_dir/config/repos.d" || return
        owner=linux/amd64
        [[ "$route" != native-control ]] || owner=windows/amd64
        job=false
        [[ "$route" != *-control ]] || job='"release-linux"'
        jq -nc --arg owner "$owner" --argjson job "$job" --arg source "$case_dir/source" '
            {tool_name:"tool",repo:"Test/tool",language:"go",binary_name:"tool",local_path:$source,
             targets:["linux/amd64","windows/amd64"],
             act_job_map:{"linux/amd64":$job,"windows/amd64":null},
             workspace_additional_artifacts:{($owner):[{name:"notes.json",format:"json"}]}}
        ' > "$case_dir/config/repos.d/tool.yaml" || return
        status=0
        result=$(
            exec 2> "$case_dir/stderr"
            unset -f yq
            export DSR_CONFIG_DIR="$case_dir/config" ACT_REPOS_DIR="$case_dir/config/repos.d"
            export DSR_REPOS_FILE="$case_dir/config/repos.yaml" ACT_ARTIFACTS_DIR="$case_dir/artifacts"
            # shellcheck source=src/config.sh
            source "$SRC_DIR/config.sh" || exit $?
            _log_error() { printf '%s\n' "$*" >&2; }
            act_get_local_path() { printf 'source-selection\n' >> "$case_dir/events"; printf '%s\n' "$case_dir/source"; }
            act_get_native_host() { printf 'wlap\n'; }
            _act_get_ssh_destination() { printf '%s\n' "$1"; }
            _act_ssh_exec() { printf 'unexpected-transport\n' >> "$case_dir/events"; return 99; }
            case "$route" in
                load) act_load_repo_config tool ;;
                orchestrate) act_orchestrate_build tool v1.6.0 -- windows/amd64 ;;
                native) act_run_native_build tool windows/amd64 v1.6.0 44444444-4444-4444-8444-444444444444 ;;
                act-control|native-control)
                    act_load_repo_config tool || exit $?
                    [[ "$(act_get_job_for_target tool linux/amd64)" == release-linux ]] || exit 99
                    [[ -z "$(act_get_job_for_target tool windows/amd64)" ]] || exit 99
                    ;;
            esac
        ) || status=$?
        if [[ "$route" == *-control ]]; then
            if [[ "$status" -eq 0 && "$(cat "$case_dir/events")" == source-selection ]]; then
                log_pass "$route typed companions retain exact native/act target selection"
            else
                log_fail "$route typed companion configuration changed target selection: status=$status evidence=$case_dir"
            fi
        elif [[ "$status" -eq 4 && ! -e "$case_dir/events" && ! -e "$case_dir/artifacts" ]] &&
             grep -q 'linux/amd64' "$case_dir/stderr" && grep -Eq 'act_job_map|act job selector' "$case_dir/stderr"; then
            log_pass "$route rejects the nonselected malformed producer before source, transport or compiler work"
        else
            log_fail "$route malformed producer crossed admission: status=$status result=$result evidence=$case_dir"
        fi
    done
}

test_typed_additional_artifact_collection() {
    log_test "Typed companions validate actual content and bind collection receipts"
    local valid_only="${1:-false}"
    reset_state
    MOCK_LANGUAGE=go
    MOCK_LOCAL_PATH=C:/literal/source
    MOCK_WORKSPACE_ADDITIONAL_ARTIFACTS='[
        {"name":"ui-1.6.0-x86_64.msi","format":"msi"},
        {"name":"manifest.json","format":"json"},
        {"name":"bundle.zip","format":"zip"},
        {"name":"source.tar.gz","format":"tar.gz"},
        {"name":"source.tar.xz","format":"tar.xz"},
        {"name":"helper.EXE","format":"binary"},
        "NOTICE"
    ]'
    local inputs
    inputs=$(mktemp -d "$MOCK_DIR/typed-input.XXXXXXXX") || return
    if ! bash "$SCRIPT_DIR/test_artifact_formats.sh" --write-fixtures "$inputs/formats"; then
        log_fail "Cannot prepare independent MSI format fixtures"
        return
    fi
    cp "$inputs/formats/suitable.msi" "$inputs/ui-1.6.0-x86_64.msi"
    MOCK_ARTIFACT_KIND=pe-amd64 write_mock_artifact "$inputs/tool.exe"
    MOCK_ARTIFACT_KIND=pe-amd64 write_mock_artifact "$inputs/helper.EXE"
    printf '{"version":"1.6.0","fixture":true}\n' > "$inputs/manifest.json"
    printf 'opaque notice stays opaque\n' > "$inputs/NOTICE"
    printf 'wrong executable suffix decoy\n' > "$inputs/ui-1.6.0-x86_64.msi.exe"
    if ! python3 - "$inputs" <<'PY'
import io
from pathlib import Path
import sys
import tarfile
import zipfile
directory = Path(sys.argv[1])
content = b'actual archive member bytes\n'
with zipfile.ZipFile(directory / 'bundle.zip', 'w', compression=zipfile.ZIP_DEFLATED) as archive:
    archive.writestr('payload.txt', content)
for name, mode in [('source.tar.gz', 'w:gz'), ('source.tar.xz', 'w:xz')]:
    with tarfile.open(directory / name, mode) as archive:
        member = tarfile.TarInfo('payload.txt')
        member.size = len(content)
        member.mode = 0o644
        archive.addfile(member, io.BytesIO(content))
PY
    then
        log_fail "Cannot prepare real ZIP/tar format fixtures"
        return
    fi
    local mode outcome case_dir case_inputs result status rejected mutation missing_name path name
    for mode in ordinary strict; do
        for outcome in valid wrong-msi invalid-json invalid-zip wrong-targz wrong-tarxz wrong-binary wrong-primary missing after-json-validation; do
            [[ "$valid_only" != true || "$outcome" == valid ]] || continue
            case_dir=$(mktemp -d "$MOCK_DIR/typed-${mode}-${outcome}.XXXXXXXX") || return
            case_inputs="$case_dir/inputs"
            mkdir "$case_inputs" || return
            for name in tool.exe helper.EXE ui-1.6.0-x86_64.msi manifest.json bundle.zip source.tar.gz source.tar.xz NOTICE ui-1.6.0-x86_64.msi.exe; do
                cp "$inputs/$name" "$case_inputs/$name" || return
            done
            rejected="" mutation="" missing_name=""
            case "$outcome" in
                wrong-msi)
                    rejected=ui-1.6.0-x86_64.msi
                    cp "$inputs/formats/ordinary-ole.msi" "$case_inputs/$rejected" ;;
                invalid-json)
                    rejected=manifest.json
                    printf '{"duplicate":1,"duplicate":2}\n' > "$case_inputs/$rejected" ;;
                invalid-zip)
                    rejected=bundle.zip
                    printf 'PK\003\004truncated archive\n' > "$case_inputs/$rejected" ;;
                wrong-targz)
                    rejected=source.tar.gz
                    cp "$inputs/source.tar.xz" "$case_inputs/$rejected" ;;
                wrong-tarxz)
                    rejected=source.tar.xz
                    cp "$inputs/source.tar.gz" "$case_inputs/$rejected" ;;
                wrong-binary)
                    rejected=helper.EXE
                    MOCK_ARTIFACT_KIND=elf-amd64 write_mock_artifact "$case_inputs/$rejected" ;;
                wrong-primary)
                    rejected=tool.exe
                    MOCK_ARTIFACT_KIND=elf-amd64 write_mock_artifact "$case_inputs/$rejected" ;;
                missing)
                    rejected=ui-1.6.0-x86_64.msi
                    missing_name="$rejected" ;;
                after-json-validation)
                    rejected=manifest.json
                    mutation="$outcome" ;;
            esac
            status=0
            result=$(_test_windows_companion_collection "$mode" "$case_inputs" "$case_dir" "$missing_name" "$mutation") || status=$?
            printf '%s\n' "$result" > "$case_dir/result.json"
            if [[ "$mode" == strict && "$outcome" == wrong-primary ]]; then
                # Strict collection freezes raw primary bytes first; its
                # independent staging gate owns executable admission.
                mkdir -p "$case_dir/config/repos.d" || return
                printf '%s\n' '{"tool_name":"tool","language":"go","binary_name":"tool","targets":["windows/amd64"]}' \
                    > "$case_dir/config/repos.d/tool.yaml"
                local staged staging_status=0
                staged=$(
                    exec 2> "$case_dir/staging-stderr"
                    unset -f yq
                    export DSR_CONFIG_DIR="$case_dir/config" ACT_REPOS_DIR="$case_dir/config/repos.d"
                    export DSR_REPOS_FILE="$case_dir/config/repos.yaml" ACT_ARTIFACTS_DIR="$case_dir/staging"
                    # shellcheck source=src/config.sh
                    source "$SRC_DIR/config.sh" || exit $?
                    _log_error() { printf '%s\n' "$*" >&2; }
                    _act_stage_contract_primary tool v1.6.0 44444444-4444-4444-8444-444444444444 \
                        windows/amd64 "$result" '{"exact_primary_assets":{"windows/amd64":"tool.exe"}}'
                ) || staging_status=$?
                if [[ "$status" -eq 0 && "$staging_status" -eq 4 && -z "$staged" ]] &&
                   grep -q 'PE executable' "$case_dir/staging-stderr"; then
                    log_pass "Strict primary staging still rejects a different native format after raw collection"
                else
                    log_fail "Strict primary executable gate failed: collection=$status staging=$staging_status evidence=$case_dir"
                fi
                continue
            fi
            if [[ "$outcome" != valid ]]; then
                if jq -e --arg name "$rejected" '.status != "success" and
                    all((.artifact_paths[]?, .additional_artifacts[]?.path); (endswith("/" + $name) | not))' \
                    <<< "$result" >/dev/null &&
                   { [[ "$mode" == ordinary ]] || [[ "$status" -eq 7 ]]; } &&
                   { [[ "$outcome" != after-json-validation ]] || grep -q 'changed during format validation' "$case_dir/stderr"; } &&
                   ! grep -Fq 'ui-1.6.0-x86_64.msi.exe' "$case_dir/requests"; then
                    log_pass "$mode $outcome refuses the invalid payload receipt and retains exact literal paths"
                else
                    log_fail "$mode $outcome admitted invalid companion/primary: status=$status result=$result"
                fi
                continue
            fi
            if [[ "$status" -eq 0 ]] && jq -e '.status == "success" and
                (.artifact_paths | length) == 1 and (.additional_artifacts | length) == 7 and
                ([.additional_artifacts[].path | split("/")[-1]] | sort) ==
                 ["NOTICE","bundle.zip","helper.EXE","manifest.json","source.tar.gz","source.tar.xz","ui-1.6.0-x86_64.msi"]' \
                <<< "$result" >/dev/null; then
                log_pass "$mode collection accepts valid MSI database, JSON, ZIP, gzip/xz tar, native binary and opaque notice"
            else
                log_fail "$mode typed collection failed: status=$status result=$result"
                continue
            fi
            for name in ui-1.6.0-x86_64.msi manifest.json bundle.zip source.tar.gz source.tar.xz helper.EXE NOTICE; do
                path=$(jq -r --arg name "$name" '.additional_artifacts[] | select(.path | endswith("/" + $name)) | .path' <<< "$result")
                if cmp -s "$case_inputs/$name" "$path" && jq -e --arg path "$path" \
                    --arg sha "$(_act_sha256 "$path")" --argjson size "$(_act_file_size "$path")" \
                    --arg identity "$(_act_file_identity "$path")" '.additional_artifacts[] |
                        select(.path == $path) | .sha256 == $sha and .size_bytes == $size and .identity == $identity' \
                    <<< "$result" >/dev/null; then
                    log_pass "$mode typed $name receipt binds the transferred bytes and destination identity"
                else
                    log_fail "$mode typed $name receipt is inconsistent"
                fi
            done
            if [[ "$mode" == strict ]]; then
                TYPED_COMPANION_VALID_RESULT="$result"
                TYPED_COMPANION_SPECS="$MOCK_WORKSPACE_ADDITIONAL_ARTIFACTS"
                TYPED_COMPANION_MSI_FIXTURES="$inputs/formats"
            fi
        done
    done
}

_test_variant_companion_strict_preflight() (
    local case_dir="$1" source_root="$2" primary contract manifest status mutation
    unset -f yq
    export DSR_CONFIG_DIR="$case_dir/config" ACT_REPOS_DIR="$case_dir/config/repos.d"
    export DSR_REPOS_FILE="$case_dir/config/repos.yaml"
    # All ownership, byte, Git, contract and manifest checks remain production.
    # Only the GitHub tag lookup returns the already pinned local fixture tag.
    source "$SRC_DIR/config.sh" || return 4
    source "$SRC_DIR/git_ops.sh" || return 4
    # shellcheck source=/dev/null
    source <(awk '/^_release_(contract_preflight|contract_raw_installer_plan|require_publishable_artifacts|sha256|sha256_line|file_size)\(\) \{/{copy=1} copy{print} copy && /^\}/{copy=0}' "$PROJECT_ROOT/dsr") || return 4
    log_error() { printf '%s\n' "$*" >&2; }
    gh_resolve_tag_sha() { command git -C "$source_root" rev-parse "refs/tags/$2"; }
    primary=$(jq -r '.targets[0].artifact_path' "$case_dir/result.json") || return 4
    cp "$primary" "$case_dir/payloads/tool.exe" || return 4
    cp "$case_dir/manifest.json" "$case_dir/payloads/tool-v1.6.0-manifest.json" || return 4
    manifest="$case_dir/payloads/tool-v1.6.0-manifest.json"
    contract=$(config_get_release_contract_json tool) || return 4
    _release_contract_preflight tool v1.6.0 Test/tool "$source_root" "$case_dir/payloads" \
        "$manifest" "$contract" plan > "$case_dir/preflight-plan.json" || return 4
    jq -e 'any(.assets[]; .name == "bundle.zip" and .kind == "additional" and
        .target == "windows/amd64" and .target_triple == "x86_64-pc-windows-msvc") and
        any(.assets[]; .name == "tool.exe" and .kind == "primary")' "$case_dir/preflight-plan.json" >/dev/null || return 4
    for mutation in missing-owner wrong-owner shared-owner missing-primary; do
        jq --arg mutation "$mutation" '
            if $mutation == "missing-primary" then .artifacts |= map(select(.name != "tool.exe"))
            else (.artifacts[] | select(.name == "bundle.zip")) |=
                (if $mutation == "missing-owner" then del(.target_triple)
                 elif $mutation == "wrong-owner" then .target_triple="x86_64-pc-windows-gnu"
                 else .target="additional" | del(.target_triple) end) end
        ' "$case_dir/manifest.json" > "$manifest" || return 4
        status=0
        _release_contract_preflight tool v1.6.0 Test/tool "$source_root" "$case_dir/payloads" \
            "$manifest" "$contract" plan > "$case_dir/preflight-$mutation.json" || status=$?
        [[ "$status" == 4 && ! -s "$case_dir/preflight-$mutation.json" ]] || return 4
    done
)

test_typed_additional_artifact_manifests() {
    log_test "Ordinary and strict manifests independently enforce configured additional content"
    if [[ -z "${TYPED_COMPANION_VALID_RESULT:-}" ]]; then
        log_fail "Typed manifest checks require a successful real collection fixture"
        return
    fi
    local source_root source_sha
    # Publication must replay the exact source recorded by collection.
    source_root="$MOCK_DIR/windows-go-source"
    source_sha=$(command git -C "$source_root" rev-parse 'v1.6.0^{commit}') || return 1
    local mode outcome case_dir target_result input receipt source_path destination name sha size identity rows row
    local status manifest declared_specs
    for mode in ordinary strict; do
        for outcome in valid variant-owned wrong-msi invalid-json invalid-zip receipt-tamper missing extra duplicate primary-overlap name-collision after-json-validation forged-format null-receipts false-receipts; do
            case_dir=$(mktemp -d "$MOCK_DIR/typed-manifest-${mode}-${outcome}.XXXXXXXX") || return
            mkdir -p "$case_dir/config/repos.d" "$case_dir/payloads" || return
            rows='[]'
            while IFS= read -r receipt; do
                source_path=$(jq -r '.path' <<< "$receipt") || return
                name=$(basename "$source_path")
                destination="$case_dir/payloads/$name"
                cp "$source_path" "$destination" || return
                case "$outcome:$name" in
                    wrong-msi:ui-1.6.0-x86_64.msi)
                        cp "$TYPED_COMPANION_MSI_FIXTURES/ordinary-ole.msi" "$destination" ;;
                    invalid-json:manifest.json|forged-format:manifest.json)
                        printf '{"duplicate":1,"duplicate":2}\n' > "$destination" ;;
                    invalid-zip:bundle.zip)
                        printf 'PK\003\004truncated archive\n' > "$destination" ;;
                esac
                sha=$(_act_sha256 "$destination") || return
                size=$(_act_file_size "$destination") || return
                identity=$(_act_file_identity "$destination") || return
                row=$(jq -nc --arg path "$destination" --arg sha "$sha" --argjson size "$size" \
                    --arg identity "$identity" '{path:$path, sha256:$sha, size_bytes:$size, identity:$identity}') || return
                rows=$(jq -c --argjson row "$row" '. + [$row]' <<< "$rows") || return
            done < <(jq -c '.additional_artifacts[]' <<< "$TYPED_COMPANION_VALID_RESULT")
            target_result=$(jq -c --argjson rows "$rows" '.additional_artifacts = $rows' \
                <<< "$TYPED_COMPANION_VALID_RESULT") || return
            case "$outcome" in
                receipt-tamper) printf '\n' >> "$case_dir/payloads/manifest.json" ;;
                missing) target_result=$(jq -c '.additional_artifacts |= .[1:]' <<< "$target_result") ;;
                extra)
                    cp "$case_dir/payloads/NOTICE" "$case_dir/payloads/unconfigured.txt"
                    row=$(jq -nc --arg path "$case_dir/payloads/unconfigured.txt" \
                        --arg sha "$(_act_sha256 "$case_dir/payloads/unconfigured.txt")" \
                        --argjson size "$(_act_file_size "$case_dir/payloads/unconfigured.txt")" \
                        --arg identity "$(_act_file_identity "$case_dir/payloads/unconfigured.txt")" \
                        '{path:$path, sha256:$sha, size_bytes:$size, identity:$identity}') || return
                    target_result=$(jq -c --argjson row "$row" '.additional_artifacts += [$row]' <<< "$target_result") ;;
                duplicate) target_result=$(jq -c '.additional_artifacts += [.additional_artifacts[0]]' <<< "$target_result") ;;
                forged-format)
                    target_result=$(jq -c '.additional_artifacts |= map(. + {format:"file",declared_format:"file"})' <<< "$target_result") ;;
                null-receipts) target_result=$(jq -c '.additional_artifacts = null' <<< "$target_result") ;;
                false-receipts) target_result=$(jq -c '.additional_artifacts = false' <<< "$target_result") ;;
            esac
            declared_specs="$TYPED_COMPANION_SPECS"
            if [[ "$outcome" == variant-owned ]]; then
                declared_specs=$(jq -c 'map(if type == "object" and .name == "bundle.zip"
                    then . + {target_triple:"x86_64-pc-windows-msvc"} else . end)' <<< "$declared_specs") || return
                target_result=$(jq -c '(.additional_artifacts[] | select(.path | endswith("/bundle.zip"))) +=
                    {target_triple:"x86_64-pc-windows-msvc"}' <<< "$target_result") || return
            fi
            # Even an empty configured inventory cannot turn an explicitly
            # malformed provided receipt value into an absent field.
            case "$outcome" in null-receipts|false-receipts) declared_specs='[]' ;; esac
            jq -nc --arg source "$source_root" --arg mode "$mode" --arg outcome "$outcome" \
                --argjson additional "$declared_specs" '
                {tool_name:"tool", repo:"Test/tool", local_path:$source, language:"go", binary_name:"tool",
                 build_cmd:"go build", targets:["windows/amd64"], include_extra_files:false,
                 workspace_additional_artifacts:{"windows/amd64":$additional}} +
                (if $outcome == "variant-owned" then {target_triples:{"windows/amd64":"x86_64-pc-windows-msvc"}} else {} end) +
                (if $mode == "strict" then {release_contract:{checksum_sidecar:"sha256",
                    exact_primary_assets:{"windows/amd64":"tool.exe"},
                    exact_additional_assets:($additional | map(if type == "string" then . else .name end))}}
                 else {} end)' > "$case_dir/config/repos.d/tool.yaml" || return
            status=0
            manifest=$(
                exec 2> "$case_dir/stderr"
                unset -f yq
                export DSR_CONFIG_DIR="$case_dir/config" ACT_CONFIG_DIR="$case_dir/config"
                export ACT_REPOS_DIR="$case_dir/config/repos.d" ACT_ARTIFACTS_DIR="$case_dir/staging"
                export DSR_REPOS_FILE="$case_dir/config/repos.yaml" DSR_CONFIG_FILE="$case_dir/config/config.yaml"
                export ACT_REPO_LOCAL_PATH="$source_root"
                # shellcheck source=src/config.sh
                source "$SRC_DIR/config.sh" || exit $?
                _log_error() { printf '%s\n' "$*" >&2; }
                if [[ "$mode" == strict ]]; then
                    target_result=$(_act_stage_contract_primary tool v1.6.0 \
                        44444444-4444-4444-8444-444444444444 windows/amd64 "$target_result" \
                        "$(config_get_release_contract_json tool)") || exit $?
                fi
                if [[ "$outcome" == primary-overlap ]]; then
                    target_result=$(jq -c '.artifact_paths += [.additional_artifacts[0].path]' <<< "$target_result") || exit $?
                elif [[ "$outcome" == name-collision ]]; then
                    mkdir "$case_dir/primary" || exit $?
                    cp "$case_dir/payloads/helper.EXE" "$case_dir/primary/helper.EXE" || exit $?
                    target_result=$(jq -c --arg path "$case_dir/primary/helper.EXE" \
                        '.artifact_paths += [$path]' <<< "$target_result") || exit $?
                fi
                input=$(jq -nc --arg sha "$source_sha" --argjson target "$target_result" '
                    {tool:"tool",version:"v1.6.0",run_id:"44444444-4444-4444-8444-444444444444",
                     git_sha:$sha,git_ref:"v1.6.0",source_dependencies:[],build_purpose:"release",publishable:true,
                     requested_targets:["windows/amd64"],status:"success",summary:{total:1,success:1,failed:0},
                     targets:[$target + {build_purpose:"release",publishable:true}]}') || exit $?
                printf '%s\n' "$input" > "$case_dir/result.json"
                if [[ "$outcome" == after-json-validation ]]; then
                    # shellcheck source=src/artifact_formats.sh
                    source "$SRC_DIR/artifact_formats.sh" || exit $?
                    artifact_format_validate_json() {
                        _artifact_format_validate json "$@" || return $?
                        printf 'same inode, different bytes\n' >> "$1"
                    }
                fi
                act_generate_manifest "$input" "$case_dir/manifest.json" || exit $?
                cat "$case_dir/manifest.json"
            ) || status=$?
            if [[ "$outcome" == variant-owned ]]; then
                if [[ "$status" == 0 ]] && jq -e --arg mode "$mode" '
                    (.artifacts | length) == 8 and
                    any(.artifacts[]; .name == "bundle.zip" and .target == "windows/amd64" and
                        .target_triple == "x86_64-pc-windows-msvc" and .archive_format == "zip") and
                    (if $mode == "strict" then all(.artifacts[] | select(.name != "tool.exe" and .name != "bundle.zip");
                        .target == "additional" and (has("target_triple") | not)) else true end)
                ' <<< "$manifest" >/dev/null; then
                    log_pass "$mode manifest retains explicit runtime compiler ownership and existing shared asset shapes"
                else
                    log_fail "$mode explicit runtime manifest failed: status=$status evidence=$case_dir"
                fi
                if [[ "$mode" == strict ]]; then
                    if _test_variant_companion_strict_preflight "$case_dir" "$source_root" \
                        > "$case_dir/preflight.stdout" 2> "$case_dir/preflight.stderr"; then
                        log_pass "Strict publication retains explicit companion ownership and refuses relabeling or a missing primary"
                    else
                        log_fail "Strict explicit-companion publication preflight failed: $case_dir"
                    fi
                fi
            elif [[ "$outcome" == valid ]]; then
                if [[ "$status" -eq 0 ]] && jq -e --arg sha "$source_sha" '
                    .source.git_sha == $sha and .status == "success" and .publishable == true and
                    (.artifacts | length) == 8 and
                    ([.artifacts[].name] | sort) == ["NOTICE","bundle.zip","helper.EXE","manifest.json",
                        "source.tar.gz","source.tar.xz","tool.exe","ui-1.6.0-x86_64.msi"] and
                    all(.artifacts[]; (.sha256 | test("^[0-9a-f]{64}$")) and .size_bytes > 0)' \
                    <<< "$manifest" >/dev/null; then
                    log_pass "$mode manifest accepts all typed companions with unchanged literal names and source identity"
                else
                    log_fail "$mode valid typed manifest failed: status=$status evidence=$case_dir"
                fi
            elif [[ "$status" -ne 0 && ! -e "$case_dir/manifest.json" && -z "$manifest" ]] &&
                 { [[ "$outcome" != after-json-validation ]] || grep -q 'changed during format validation' "$case_dir/stderr"; }; then
                log_pass "$mode manifest refuses $outcome before writing any manifest"
            else
                log_fail "$mode manifest accepted $outcome or left output: status=$status evidence=$case_dir"
            fi
        done
    done

    log_test "Additional assets retain one configured owner across native target triples"
    for outcome in valid wrong-owner duplicate-owner explicit-valid explicit-wrong-producer explicit-wrong-receipt explicit-missing-receipt explicit-missing-primary; do
        case_dir=$(mktemp -d "$MOCK_DIR/typed-variant-${outcome}.XXXXXXXX") || return
        mkdir -p "$case_dir/config/repos.d" "$case_dir/gnu" "$case_dir/musl" || return
        MOCK_ARTIFACT_KIND=elf-amd64 write_mock_artifact "$case_dir/gnu/tool"
        MOCK_ARTIFACT_KIND=elf-amd64 write_mock_artifact "$case_dir/musl/tool"
        # A literal metadata name can mention a different platform. Its
        # configured producer and declared JSON format remain authoritative.
        printf '{"included_targets":["linux/arm64"]}\n' > "$case_dir/manifest-linux-arm64.json"
        receipt=$(jq -nc --arg path "$case_dir/manifest-linux-arm64.json" \
            --arg sha "$(_act_sha256 "$case_dir/manifest-linux-arm64.json")" \
            --argjson size "$(_act_file_size "$case_dir/manifest-linux-arm64.json")" \
            --arg identity "$(_act_file_identity "$case_dir/manifest-linux-arm64.json")" \
            '{path:$path,sha256:$sha,size_bytes:$size,identity:$identity}') || return
        if [[ "$outcome" == explicit-* && "$outcome" != explicit-missing-receipt ]]; then
            receipt=$(jq -c --arg outcome "$outcome" '. + {target_triple:
                (if $outcome == "explicit-wrong-receipt" then "x86_64-unknown-linux-gnu"
                 else "x86_64-unknown-linux-musl" end)}' <<< "$receipt") || return
        fi
        jq -nc --arg source "$source_root" --arg outcome "$outcome" '
            {tool_name:"tool",repo:"Test/tool",local_path:$source,language:"rust",binary_name:"tool",
             targets:["linux/amd64"],target_triples:{"linux/amd64":["x86_64-unknown-linux-gnu","x86_64-unknown-linux-musl"]},
             workspace_additional_artifacts:{"linux/amd64":[{name:"manifest-linux-arm64.json",format:"json"} +
                (if $outcome | startswith("explicit-") then {target_triple:"x86_64-unknown-linux-musl"} else {} end)]}}
        ' > "$case_dir/config/repos.d/tool.yaml" || return
        input=$(jq -nc --arg directory "$case_dir" --arg sha "$source_sha" --arg outcome "$outcome" \
            --argjson receipt "$receipt" '
            {tool:"tool",version:"v1.6.0",run_id:"44444444-4444-4444-8444-444444444444",
             git_sha:$sha,git_ref:"v1.6.0",status:"success",requested_targets:["linux/amd64"],
             summary:{total:2,success:2,failed:0},targets:[
                {platform:"linux/amd64",target_triple:"x86_64-unknown-linux-gnu",host:"trj",method:"native",status:"success",
                 artifact_path:($directory + "/gnu/tool"),artifact_paths:[($directory + "/gnu/tool")],
                 additional_artifacts:(if $outcome == "wrong-owner" or
                     (($outcome | startswith("explicit-")) and $outcome != "explicit-wrong-producer")
                     then [] else [$receipt] end)},
                {platform:"linux/amd64",target_triple:"x86_64-unknown-linux-musl",host:"trj",method:"native",status:"success",
                 artifact_path:(if $outcome == "explicit-missing-primary" then "" else ($directory + "/musl/tool") end),
                 artifact_paths:(if $outcome == "explicit-missing-primary" then [] else [($directory + "/musl/tool")] end),
                 additional_artifacts:(if $outcome == "valid" or $outcome == "explicit-wrong-producer"
                     then [] else [$receipt] end)}]}
        ') || return
        status=0
        manifest=$(
            exec 2> "$case_dir/stderr"
            unset -f yq
            export DSR_CONFIG_DIR="$case_dir/config" ACT_REPOS_DIR="$case_dir/config/repos.d"
            export DSR_REPOS_FILE="$case_dir/config/repos.yaml"
            # shellcheck source=src/config.sh
            source "$SRC_DIR/config.sh" || exit $?
            act_generate_manifest "$input" "$case_dir/manifest.json" || exit $?
            if [[ "$outcome" == explicit-valid ]]; then
                local incomplete
                incomplete=$(jq '.artifacts |= map(select(.target_triple != "x86_64-unknown-linux-musl" or
                    .name == "manifest-linux-arm64.json"))' "$case_dir/manifest.json") || exit 4
                if _act_validate_native_manifest_inventory tool "$incomplete"; then
                    printf 'Variant companion incorrectly satisfied the standalone primary inventory\n' >&2
                    exit 4
                fi
            fi
            cat "$case_dir/manifest.json"
        ) || status=$?
        if [[ "$outcome" == valid || "$outcome" == explicit-valid ]]; then
            if [[ "$status" -eq 0 ]] && jq -e --arg outcome "$outcome" '(.artifacts | length) == 3 and
                any(.artifacts[]; .name == "manifest-linux-arm64.json" and .target == "linux/amd64" and
                    .target_triple == (if $outcome == "explicit-valid" then "x86_64-unknown-linux-musl"
                        else "x86_64-unknown-linux-gnu" end)) and
                ([.artifacts[] | select(.name != "manifest-linux-arm64.json") | .target_triple] | sort) ==
                    ["x86_64-unknown-linux-gnu","x86_64-unknown-linux-musl"]' <<< "$manifest" >/dev/null; then
                log_pass "Native variants preserve $outcome companion ownership and both primary identities"
            else
                log_fail "Valid variant companion ownership failed: status=$status evidence=$case_dir"
            fi
        elif [[ "$status" -eq 4 && ! -e "$case_dir/manifest.json" && -z "$manifest" ]]; then
            log_pass "Native variant manifest rejects $outcome companions"
        else
            log_fail "Native variant manifest admitted $outcome companions: status=$status evidence=$case_dir"
        fi
    done
}

test_scp_rust_artifact_path() {
    log_test "SCP Unix: Rust default target is derived outside staged source"
    reset_state
    MOCK_LANGUAGE="rust"
    MOCK_BINARY_NAME="mytool"
    MOCK_LOCAL_PATH="/local/path/mytool"

    local result target
    result=$(act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" 2>/dev/null)
    target=$(jq -r '.cargo_isolation.target_dir' <<< "$result")

    local scp_args
    scp_args=$(get_scp_args)

    if [[ "$target" == /local/path/.dsr-cargo-target-tool-darwin-arm64/dsr-darwin-arm64-* && \
          "$scp_args" == *"mmini:$target/aarch64-apple-darwin/release/mytool "* ]]; then
        log_pass "Rust artifact path follows its private attempt outside the ephemeral source copy"
    else
        log_fail "Expected Rust artifact path in: $scp_args"
    fi
}

test_scp_rust_artifact_path_with_absolute_cargo_target_dir() {
    log_test "SCP Unix: Rust honors absolute CARGO_TARGET_DIR as an output base"
    reset_state
    MOCK_LANGUAGE="rust"
    MOCK_BINARY_NAME="mytool"
    MOCK_LOCAL_PATH="/local/path/mytool"
    MOCK_PLATFORM_ENV="CARGO_TARGET_DIR=/Users/jemanuel/tmp/rch-target-dsr"

    local result target
    result=$(act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" 2>/dev/null)
    target=$(jq -r '.cargo_isolation.target_dir' <<< "$result")

    local scp_args
    scp_args=$(get_scp_args)

    if [[ "$target" == /Users/jemanuel/tmp/rch-target-dsr/dsr-darwin-arm64-* && \
          "$scp_args" == *"mmini:$target/aarch64-apple-darwin/release/mytool "* ]]; then
        log_pass "Rust artifact path honors the configured base and fresh attempt directory"
    else
        log_fail "Expected absolute CARGO_TARGET_DIR artifact path in: $scp_args"
    fi
}

test_scp_rust_artifact_path_with_relative_cargo_target_dir() {
    log_test "SCP Unix: Rust replaces unsafe relative CARGO_TARGET_DIR"
    reset_state
    MOCK_LANGUAGE="rust"
    MOCK_BINARY_NAME="mytool"
    MOCK_LOCAL_PATH="/local/path/mytool"
    MOCK_PLATFORM_ENV="CARGO_TARGET_DIR=custom-target"

    local result target
    result=$(act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" 2>/dev/null)
    target=$(jq -r '.cargo_isolation.target_dir' <<< "$result")

    local scp_args
    scp_args=$(get_scp_args)

    if [[ "$target" == /local/path/.dsr-cargo-target-tool-darwin-arm64/dsr-darwin-arm64-* && \
          "$scp_args" == *"mmini:$target/aarch64-apple-darwin/release/mytool "* ]]; then
        log_pass "Relative CARGO_TARGET_DIR cannot follow the ephemeral source cwd"
    else
        log_fail "Expected derived absolute CARGO_TARGET_DIR artifact path in: $scp_args"
    fi
}

test_scp_rust_artifact_path_with_cargo_build_target() {
    log_test "SCP Unix: Rust honors CARGO_BUILD_TARGET subdirectory"
    reset_state
    MOCK_LANGUAGE="rust"
    MOCK_BINARY_NAME="mytool"
    MOCK_ARTIFACT_KIND="macho-amd64"
    MOCK_LOCAL_PATH="/local/path/mytool"
    MOCK_PLATFORM_ENV=$'CARGO_TARGET_DIR=/Users/jemanuel/tmp/rch-target-dsr\nCARGO_BUILD_TARGET=x86_64-apple-darwin'

    local result target
    result=$(act_run_native_build "tool" "darwin/amd64" "v1.0.0" "run1" "" "" "" "mmini" 2>/dev/null)
    target=$(jq -r '.cargo_isolation.target_dir' <<< "$result")

    local scp_args
    scp_args=$(get_scp_args)

    if [[ "$target" == /Users/jemanuel/tmp/rch-target-dsr/dsr-darwin-amd64-* && \
          "$scp_args" == *"mmini:$target/x86_64-apple-darwin/release/mytool "* ]]; then
        log_pass "Rust artifact path honors CARGO_BUILD_TARGET subdirectory"
    else
        log_fail "Expected CARGO_BUILD_TARGET artifact path in: $scp_args"
    fi
}

test_scp_rust_artifact_path_with_custom_profile() {
    log_test "SCP Unix: Rust honors configured Cargo profile directory"
    reset_state
    MOCK_LANGUAGE="rust"
    MOCK_BINARY_NAME="mytool"
    MOCK_LOCAL_PATH="/local/path/mytool"
    MOCK_BUILD_PROFILE="release-interactive"
    MOCK_BUILD_CMD="cargo build --profile release-interactive"
    MOCK_PLATFORM_ENV=$'CARGO_TARGET_DIR=/Users/jemanuel/tmp/rch-target-dsr\nCARGO_BUILD_TARGET=aarch64-apple-darwin'

    local result target
    result=$(act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" 2>/dev/null)
    target=$(jq -r '.cargo_isolation.target_dir' <<< "$result")

    local scp_args
    scp_args=$(get_scp_args)

    if [[ "$target" == /Users/jemanuel/tmp/rch-target-dsr/dsr-darwin-arm64-* && \
          "$scp_args" == *"mmini:$target/aarch64-apple-darwin/release-interactive/mytool "* ]]; then
        log_pass "Rust artifact path honors configured Cargo profile directory"
    else
        log_fail "Expected custom-profile artifact path in: $scp_args"
    fi
}

test_scp_windows_exe_extension() {
    log_test "SCP Windows: .exe extension added"
    reset_state
    MOCK_LANGUAGE="go"
    MOCK_BINARY_NAME="mytool"
    MOCK_LOCAL_PATH="/c/projects/mytool"

    act_run_native_build "tool" "windows/amd64" "v1.0.0" "run1" >/dev/null 2>&1

    local scp_args
    scp_args=$(get_scp_args)

    if [[ "$scp_args" == *".exe"* ]]; then
        log_pass "Windows artifact has .exe extension"
    else
        log_fail "Expected .exe extension in: $scp_args"
    fi
}

test_scp_windows_forward_slash_path() {
    log_test "SCP Windows: forward slashes (OpenSSH SCP convention)"
    reset_state
    MOCK_LANGUAGE="go"
    MOCK_BINARY_NAME="mytool"
    MOCK_LOCAL_PATH="/c/Users/jeffr/projects/mytool"

    act_run_native_build "tool" "windows/amd64" "v1.0.0" "run1" >/dev/null 2>&1

    local scp_args
    scp_args=$(get_scp_args)

    # OpenSSH SCP uses forward slashes even on Windows (see act_runner.sh line 1144)
    if [[ "$scp_args" == *"/c/Users/jeffr/projects/mytool/mytool.exe"* ]]; then
        log_pass "Windows SCP path uses forward slashes (OpenSSH convention)"
    else
        log_fail "Expected forward-slash path in SCP args: $scp_args"
    fi
}

# ============================================================================
# Test Cases: Host Detection
# ============================================================================

test_host_detection_darwin() {
    log_test "Host detection: darwin/* -> mmini"
    reset_state

    local host
    host=$(act_get_native_host "darwin/arm64")

    if [[ "$host" == "mmini" ]]; then
        log_pass "darwin/arm64 -> mmini"
    else
        log_fail "Expected mmini but got: $host"
    fi
}

test_host_detection_windows() {
    log_test "Host detection: windows/amd64 -> wlap; windows/arm64 requires explicit mapping"
    reset_state

    local amd64_host arm64_implicit_host arm64_mapped_host
    amd64_host=$(act_get_native_host "windows/amd64")
    arm64_implicit_host=$(act_get_native_host "windows/arm64" 2>/dev/null || true)
    arm64_mapped_host=$(
        config_get_host_for_platform() { [[ "$1" == "windows/arm64" ]] && printf 'wlap\n'; }
        act_get_native_host "windows/arm64"
    )

    if [[ "$amd64_host" == "wlap" && -z "$arm64_implicit_host" && "$arm64_mapped_host" == "wlap" ]]; then
        log_pass "windows/amd64 -> wlap, implicit windows/arm64 cross-arch refused, explicit mapping -> wlap"
    else
        log_fail "Unexpected Windows host routing: amd64=$amd64_host implicit_arm64=$arm64_implicit_host mapped_arm64=$arm64_mapped_host"
    fi
}

test_host_detection_linux() {
    log_test "Host detection: linux/* -> trj"
    reset_state

    local host
    host=$(act_get_native_host "linux/amd64")

    if [[ "$host" == "trj" ]]; then
        log_pass "linux/amd64 -> trj"
    else
        log_fail "Expected trj but got: $host"
    fi
}

test_host_detection_unknown() {
    log_test "Host detection: unknown platform returns empty"
    reset_state

    local host
    host=$(act_get_native_host "freebsd/amd64")

    if [[ -z "$host" ]]; then
        log_pass "Unknown platform returns empty"
    else
        log_fail "Expected empty but got: $host"
    fi
}

# ============================================================================
# Test Cases: Host Selection (health/capacity-aware)
# ============================================================================

# The selector and the static mapping are both optional collaborators that
# act_get_native_host discovers with `declare -F`. Define them locally so these
# tests exercise the real resolution order without a live health cache.
_stub_host_resolution() {
    _STUB_MAPPED_HOST="$1"
    _STUB_SELECTED_HOST="$2"

    # Same reason as the SSH/SCP capture files above: act_get_native_host is
    # usually called through $( ), so a stub recording to a variable would lose
    # it with the subshell. Lives under MOCK_DIR so suite teardown reaps it.
    _STUB_SELECTOR_ARGS_FILE="$MOCK_DIR/selector_args.txt"
    : > "$_STUB_SELECTOR_ARGS_FILE"

    config_get_host_for_platform() { printf '%s\n' "$_STUB_MAPPED_HOST"; }
    selector_choose_host() {
        printf '%s' "$*" > "$_STUB_SELECTOR_ARGS_FILE"
        [[ -n "$_STUB_SELECTED_HOST" ]] || return 1
        printf '%s\n' "$_STUB_SELECTED_HOST"
    }
}

_unstub_host_resolution() {
    unset -f config_get_host_for_platform selector_choose_host 2>/dev/null || true
    unset DSR_DISABLE_HOST_SELECTOR
    unset _STUB_SELECTOR_ARGS_FILE _STUB_MAPPED_HOST _STUB_SELECTED_HOST
    # Unconditional success: a bare `[[ ]] && ...` tail would return non-zero
    # whenever the guard is false, and callers here run under `set -o pipefail`.
    return 0
}

test_host_resolution_literal_values() {
    log_test "Host resolution fixture treats configured values as literal data"
    local marker="$MOCK_DIR/selector-injection-marker" mapped selected result mapped_result
    mapped="mapped'; printf INJECTED > '$marker'; : '"
    selected="selected'; printf INJECTED > '$marker'; : '"
    _stub_host_resolution "$mapped" "$selected"
    mapped_result=$(config_get_host_for_platform)
    result=$(selector_choose_host 'argument with spaces')
    if [[ "$mapped_result" == "$mapped" && "$result" == "$selected" && ! -e "$marker" ]] &&
        [[ "$(cat "$_STUB_SELECTOR_ARGS_FILE")" == 'argument with spaces' ]]; then
        log_pass "Host mapping and selector values preserve quotes without executing them"
    else
        log_fail "Host resolution fixture executed or changed literal input"
    fi
    _unstub_host_resolution
}

test_host_selection_selector_wins() {
    log_test "Host selection: healthy selector result overrides platform_mapping"
    reset_state
    _stub_host_resolution "wlap" "wsurf"

    local host
    host=$(act_get_native_host "windows/amd64")

    if [[ "$host" == "wsurf" ]]; then
        log_pass "selector choice used instead of mapped host"
    else
        log_fail "Expected wsurf but got: $host"
    fi
    _unstub_host_resolution
}

test_host_selection_prefers_mapped_host() {
    log_test "Host selection: platform_mapping host is passed as --prefer"
    reset_state
    _stub_host_resolution "wlap" "wlap"

    act_get_native_host "windows/amd64" >/dev/null

    local selector_args
    selector_args=$(cat "$_STUB_SELECTOR_ARGS_FILE" 2>/dev/null || true)

    if [[ "$selector_args" == *"--prefer wlap"* ]]; then
        log_pass "mapped host forwarded as --prefer"
    else
        log_fail "Expected --prefer wlap in selector args: $selector_args"
    fi
    _unstub_host_resolution
}

test_host_selection_falls_back_to_mapping() {
    log_test "Host selection: selector failure falls back to platform_mapping"
    reset_state
    _stub_host_resolution "wlap" ""

    local host
    host=$(act_get_native_host "windows/amd64")

    if [[ "$host" == "wlap" ]]; then
        log_pass "fell back to mapped host when selector found nothing"
    else
        log_fail "Expected wlap but got: $host"
    fi
    _unstub_host_resolution
}

test_host_selection_can_be_disabled() {
    log_test "Host selection: DSR_DISABLE_HOST_SELECTOR=1 bypasses selector"
    reset_state
    _stub_host_resolution "wlap" "wsurf"
    export DSR_DISABLE_HOST_SELECTOR=1

    local host
    host=$(act_get_native_host "windows/amd64")

    if [[ "$host" == "wlap" ]]; then
        log_pass "selector bypassed, mapped host used"
    else
        log_fail "Expected wlap but got: $host"
    fi
    _unstub_host_resolution
}

# ============================================================================
# Test Cases: Error Handling
# ============================================================================

test_ssh_failure_propagates() {
    log_test "Error: SSH failure returns exit code 6"
    reset_state
    echo "1" > "$SSH_EXIT_CODE_FILE"

    local result exit_code=0
    result=$(act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" 2>/dev/null) || exit_code=$?

    if [[ "$exit_code" -eq 6 ]]; then
        log_pass "SSH failure returns exit code 6"
    else
        log_fail "Expected exit code 6 but got: $exit_code"
    fi
}

test_ssh_failure_json_status() {
    log_test "Error: SSH failure sets status to 'failed'"
    reset_state
    echo "1" > "$SSH_EXIT_CODE_FILE"

    local result
    result=$(act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" 2>/dev/null) || true

    local status
    status=$(echo "$result" | jq -r '.status // "unknown"')

    if [[ "$status" == "failed" ]]; then
        log_pass "SSH failure status is 'failed'"
    else
        log_fail "Expected status 'failed' but got: $status"
    fi
}

test_ssh_timeout_returns_5() {
    log_test "Error: SSH timeout (exit 124) returns code 5"
    reset_state
    echo "124" > "$SSH_EXIT_CODE_FILE"

    local exit_code=0
    act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" >/dev/null 2>&1 || exit_code=$?

    if [[ "$exit_code" -eq 5 ]]; then
        log_pass "SSH timeout returns exit code 5"
    else
        log_fail "Expected exit code 5 but got: $exit_code"
    fi
}

test_ssh_timeout_json_status() {
    log_test "Error: SSH timeout sets status to 'timeout'"
    reset_state
    echo "124" > "$SSH_EXIT_CODE_FILE"

    local result
    result=$(act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" 2>/dev/null) || true

    local status
    status=$(echo "$result" | jq -r '.status // "unknown"')

    if [[ "$status" == "timeout" ]]; then
        log_pass "SSH timeout status is 'timeout'"
    else
        log_fail "Expected status 'timeout' but got: $status"
    fi
}

# Exercise the complete native entry point through its retained log and JSON
# result. Only configuration/remote responses use this suite's existing
# fixtures; this lane does not claim Rust compilation, real SSH, or signing.
# Exercise the actual native preparation/verification consumers. Only the
# remote endpoint is controlled: a real child terminates itself with INT/TERM,
# and the native runner must preserve that outcome before scheduler admission.
test_native_phase_cancellation() {
    log_test "Native process cancellation stays terminal across preparation and compilation"
    local mode platform phase signal case_dir result status expected dispatched
    local selected_platform="${1:-}" selected_mode="${2:-}"
    case "$selected_platform" in ''|linux/arm64|windows/amd64) ;; *) return 4 ;; esac
    case "$selected_mode" in ''|strict|ordinary) ;; *) return 4 ;; esac
    local original_ssh original_name
    original_ssh=$(declare -f _act_ssh_exec)
    original_name=${original_ssh/_act_ssh_exec ()/_test_uncancelled_ssh ()}
    eval "$original_name"
    local _ACT_SYNC_TIMEOUT=13 _ACT_BUILD_TIMEOUT=29
    for mode in strict ordinary; do
        [[ -z "$selected_mode" || "$selected_mode" == "$mode" ]] || continue
        for platform in linux/arm64 windows/amd64; do
            [[ -z "$selected_platform" || "$selected_platform" == "$platform" ]] || continue
            for phase in cargo_target_preparation cargo_preparation build_execution cargo_final_verification; do
                if [[ "$phase" == cargo_target_preparation &&
                      ( "$mode" != strict || "$platform" != windows/* ) ]]; then
                    continue
                fi
                for signal in INT TERM; do
                    case_dir="$MOCK_DIR/native-cancel-$mode-${platform//\//-}-$phase-$signal"
                    mkdir -p "$case_dir/logs" "$case_dir/artifacts"
                    status=0 expected=130 dispatched=false
                    [[ "$signal" != TERM ]] || expected=143
                    [[ "$phase" != cargo_final_verification && "$phase" != build_execution ]] || dispatched=true
                    (
                        RCH_REQUIRE_REMOTE=0
                        export ACT_LOGS_DIR="$case_dir/logs" ACT_ARTIFACTS_DIR="$case_dir/artifacts"
                        SSH_ARGS_FILE="$case_dir/ssh-args"
                        SCP_ARGS_FILE="$case_dir/scp-args"
                        RAW_SSH_ARGS_FILE="$case_dir/raw-ssh-args"
                        SSH_EXIT_CODE_FILE="$case_dir/ssh-status"
                        SCP_EXIT_CODE_FILE="$case_dir/scp-status"
                        RAW_SSH_EXIT_CODE_FILE="$case_dir/raw-ssh-status"
                        printf '0\n' > "$SSH_EXIT_CODE_FILE"
                        printf '0\n' > "$SCP_EXIT_CODE_FILE"
                        printf '0\n' > "$RAW_SSH_EXIT_CODE_FILE"
                        : > "$ACT_REPOS_DIR/tool.yaml"
                        MOCK_LOCAL_PATH=/local/path/tool
                        [[ "$platform" != windows/* ]] || MOCK_LOCAL_PATH=C:/fixture/source
                        MOCK_LANGUAGE=rust MOCK_BINARY_NAME=tool
                        MOCK_BUILD_CMD='cargo build --release --locked --bin tool'
                        _act_is_windows_host() { [[ "$platform" == windows/* ]]; }
                        _act_is_local_host() { return 1; }
                        _act_ssh_exec() {
                            local decoded current_phase=other
                            decoded=$(_test_decode_remote_command "$2") || return 94
                            case "$decoded" in
                                *'Cargo target source identity mismatch'*)
                                    current_phase=cargo_target_preparation ;;
                                *DSR_NATIVE_CARGO_PREPARED*|*'dsr_seed_summary=$(_cargo_cache_run snapshot'*|\
                                *'$dsrPrivateSummary | ConvertTo-Json'*|*'$dsrSummary | ConvertTo-Json'*)
                                    current_phase=cargo_preparation ;;
                                *'$dsrFinal | ConvertTo-Json'*|*DSR_PRIVATE_CACHE_SEED*)
                                    current_phase=cargo_final_verification ;;
                            esac
                            if [[ "$2" == '# DSR_UNIX_BUILD_GUARD'* ||
                                  "$decoded" == *'$dsrBuildResult=Invoke-DsrCargoContext -Context $dsrContext -Operation Build'* ||
                                  "$current_phase" == other && "$platform" == windows/* &&
                                  "$decoded" == *'$process=[Diagnostics.Process]::Start($psi)'* ]]; then
                                current_phase=build_execution
                            fi
                            if [[ -e "$case_dir/interrupted" ]]; then
                                printf '%s\n' "$current_phase" >> "$case_dir/after-interruption"
                            fi
                            if [[ "$current_phase" == "$phase" ]]; then
                                printf '%s\n' "$current_phase" > "$case_dir/interrupted"
                                "$BASH" -c 'kill -s "$1" "$BASHPID"' _ "$signal"
                                return $?
                            fi
                            _test_uncancelled_ssh "$@"
                        }
                        # Cleanup is a separate local lifecycle operation; this
                        # probe concerns dispatch of further source/compiler and
                        # verification work after the endpoint is interrupted.
                        _act_remove_build_stage_root() { return 0; }
                        local source_root=''
                        if [[ "$mode" == strict ]]; then
                            source_root=/remote/cancel/source
                            [[ "$platform" != windows/* ]] || source_root=C:/fixture/cancel/source
                        fi
                        act_run_native_build tool "$platform" v1.0.0 11111111-1111-4111-8111-111111111111 \
                            "$source_root" '' '' fixture
                    ) > "$case_dir/stdout" 2> "$case_dir/stderr" || status=$?
                    result=$(cat "$case_dir/stdout")
                    if [[ "$status" -eq "$expected" ]] && jq -se --argjson code "$expected" '
                            length == 1 and .[0].status == "failed" and .[0].exit_code == $code
                        ' <<< "$result" >/dev/null 2>&1; then
                        log_pass "$mode $platform $phase $signal preserves process cancellation"
                    else
                        log_fail "$mode $platform $phase $signal changed cancellation to $status: $result"
                    fi
                    if [[ "$(cat "$case_dir/interrupted" 2>/dev/null)" == "$phase" &&
                          ! -s "$case_dir/after-interruption" ]] &&
                       jq -e --arg phase "$phase" --argjson raw "$expected" --argjson dispatched "$dispatched" '
                            .native_execution.phase == $phase and
                            .native_execution.command_exit_code == $raw and
                            .native_execution.build_program_dispatched == $dispatched and
                            .artifact_path == "" and .artifact_paths == [] and .additional_artifacts == []
                        ' <<< "$result" >/dev/null 2>&1; then
                        log_pass "$mode $platform $phase $signal stops later work and retains the interrupted phase"
                    else
                        log_fail "$mode $platform $phase $signal lost phase evidence or continued remote work"
                    fi
                done
            done
        done
    done
    # The final inventory transport can be interrupted while its diagnostic
    # envelope also fails to serialize. The real process outcome must survive
    # both failures; ordinary errors and deadlines retain their prior mapping.
    local observed_exit
    for observed_exit in 130 143 23 124; do
        case_dir="$MOCK_DIR/native-cancel-final-envelope-$observed_exit"
        mkdir -p "$case_dir"
        status=0 expected=4
        [[ "$observed_exit" != 130 && "$observed_exit" != 143 ]] || expected="$observed_exit"
        (
            _act_ssh_exec() {
                case "$observed_exit" in
                    130) "$BASH" -c 'kill -INT "$BASHPID"' ;;
                    143) "$BASH" -c 'kill -TERM "$BASHPID"' ;;
                    *) return "$observed_exit" ;;
                esac
            }
            jq() { printf 'observed\n' > "$case_dir/serializer-failed"; return 23; }
            _act_finish_private_cargo_home_receipt fixture 'controlled final inventory' /fixture/cargo true
        ) > "$case_dir/stdout" 2> "$case_dir/stderr" || status=$?
        if [[ "$status" -eq "$expected" && -f "$case_dir/serializer-failed" && ! -s "$case_dir/stdout" ]]; then
            log_pass "final inventory envelope failure preserves process outcome $observed_exit"
        else
            log_fail "final inventory envelope failure changed process outcome $observed_exit to $status"
        fi
    done
}

test_native_failure_evidence() {
    log_test "Native failure evidence: distinguish preparation from build execution"
    local scenario case_dir result code expected_code expected_status phase raw kind
    local dispatched budget transport expected_events observed_events log_file diagnostic
    local _ACT_SYNC_TIMEOUT=13 _ACT_BUILD_TIMEOUT=29
    for scenario in source_timeout source_error observer_timeout observer_transport_error \
                    observer_malformed build_timeout build_error success \
                    ordinary_timeout ordinary_error ordinary_success \
                    cargo_final_timeout cargo_final_transport_error cargo_final_malformed toolchain_final_timeout \
                    toolchain_final_mismatch cache_receipt_malformed; do
        case_dir="$MOCK_DIR/failure-evidence-$scenario"
        mkdir -p "$case_dir/logs" "$case_dir/artifacts"
        phase=build_execution raw=0 kind=null dispatched=true budget=29 transport=39
        expected_code=0 expected_status=success
        expected_events=$'source_verification 13\ntoolchain_observation 13\nbuild_execution 39'
        diagnostic='controlled build stderr'
        case "$scenario" in
            source_timeout|source_error)
                phase=source_verification dispatched=false budget=13 transport=13
                expected_events='source_verification 13'
                diagnostic='controlled source verifier stderr'
                ;;
            observer_*)
                phase=toolchain_observation dispatched=false budget=13 transport=13
                expected_events=$'source_verification 13\ntoolchain_observation 13'
                diagnostic='controlled toolchain observer stderr'
                ;;
            ordinary_*) expected_events='build_execution 39' ;;
            cargo_final_*)
                phase=cargo_final_verification budget=13 transport=13
                expected_events+=$'\ncargo_final_verification 13'
                diagnostic='controlled Cargo final verifier stderr'
                ;;
            toolchain_final_*)
                phase=toolchain_final_verification budget=30 transport=30
                expected_events+=$'\ncargo_final_verification 13\ntoolchain_final_verification 30'
                diagnostic='controlled toolchain final verifier stderr'
                ;;
            cache_receipt_*)
                phase=cache_receipt_verification budget=30 transport=30
                expected_events+=$'\ncargo_final_verification 13\ntoolchain_final_verification 30\ncache_receipt_verification 30'
                diagnostic='controlled cache receipt stderr'
                ;;
            success) expected_events+=$'\ncargo_final_verification 13\ntoolchain_final_verification 30' ;;
        esac
        case "$scenario" in
            *_timeout) raw=124 kind=command expected_code=5 expected_status=timeout ;;
            observer_transport_error) raw=255 kind=command expected_code=6 expected_status=failed ;;
            observer_malformed) raw=0 kind=validation expected_code=6 expected_status=failed ;;
            cargo_final_transport_error) raw=4 kind=command expected_code=6 expected_status=failed ;;
            cargo_final_malformed|toolchain_final_mismatch|cache_receipt_malformed)
                raw=0 kind=validation expected_code=6 expected_status=failed ;;
            *_error) raw=7 kind=command expected_code=6 expected_status=failed ;;
        esac
        code=0
        (
            # Each case owns fresh capture paths; retain all cases without
            # clearing an earlier attempt's files or changing operator state.
            RCH_REQUIRE_REMOTE=0
            export ACT_LOGS_DIR="$case_dir/logs" ACT_ARTIFACTS_DIR="$case_dir/artifacts"
            SSH_ARGS_FILE="$case_dir/ssh-args"
            SCP_ARGS_FILE="$case_dir/scp-args"
            RAW_SSH_ARGS_FILE="$case_dir/raw-ssh-args"
            SSH_EXIT_CODE_FILE="$case_dir/ssh-status"
            SCP_EXIT_CODE_FILE="$case_dir/scp-status"
            RAW_SSH_EXIT_CODE_FILE="$case_dir/raw-ssh-status"
            printf '0\n' > "$SSH_EXIT_CODE_FILE"
            printf '0\n' > "$SCP_EXIT_CODE_FILE"
            printf '0\n' > "$RAW_SSH_EXIT_CODE_FILE"
            : > "$ACT_REPOS_DIR/tool.yaml"
            MOCK_LOCAL_PATH=/local/path/tool
            MOCK_LANGUAGE=rust
            MOCK_BINARY_NAME=tool
            MOCK_BUILD_CMD='cargo build --release --locked --bin tool'
            MOCK_ARTIFACT_KIND=elf-arm64
            MOCK_NATIVE_EVENT_FILE="$case_dir/events"
            MOCK_NATIVE_OBSERVER_RESULT=valid
            MOCK_NATIVE_BUILD_EXIT_CODE=0
            MOCK_NATIVE_FINAL_CARGO_RESULT=valid
            MOCK_NATIVE_FINAL_TOOLCHAIN_RESULT=valid
            MOCK_NATIVE_CACHE_RECEIPT_RESULT=valid
            MOCK_SOURCE_VERIFY_EXIT_CODE=0
            MOCK_SSH_STREAM_FILE="$case_dir/controlled-arm64-header"
            SDK_COMMAND_FILE="$case_dir/build-program"
            write_mock_artifact "$MOCK_SSH_STREAM_FILE"
            _log_error() { printf '%s\n' "$*" >&2; }
            local source_root=/remote/failure-evidence/source
            case "$scenario" in
                source_timeout) MOCK_SOURCE_VERIFY_EXIT_CODE=124 ;;
                source_error) MOCK_SOURCE_VERIFY_EXIT_CODE=7 ;;
                observer_timeout) MOCK_NATIVE_OBSERVER_RESULT=timeout ;;
                observer_transport_error) MOCK_NATIVE_OBSERVER_RESULT=transport_error ;;
                observer_malformed) MOCK_NATIVE_OBSERVER_RESULT=malformed ;;
                build_timeout|ordinary_timeout) MOCK_NATIVE_BUILD_EXIT_CODE=124 ;;
                build_error|ordinary_error) MOCK_NATIVE_BUILD_EXIT_CODE=7 ;;
                cargo_final_timeout) MOCK_NATIVE_FINAL_CARGO_RESULT=timeout ;;
                cargo_final_transport_error) MOCK_NATIVE_FINAL_CARGO_RESULT=transport_error ;;
                cargo_final_malformed) MOCK_NATIVE_FINAL_CARGO_RESULT=malformed ;;
                toolchain_final_timeout) MOCK_NATIVE_FINAL_TOOLCHAIN_RESULT=timeout ;;
                toolchain_final_mismatch) MOCK_NATIVE_FINAL_TOOLCHAIN_RESULT=mismatch ;;
                cache_receipt_malformed)
                    MOCK_STRICT_CARGO_CACHE_ROOT=/remote/private-build-cache
                    MOCK_NATIVE_CACHE_RECEIPT_RESULT=malformed
                    ;;
            esac
            if [[ "$scenario" == ordinary_* ]]; then
                MOCK_LANGUAGE=go
                MOCK_BUILD_CMD='go build -o tool'
                source_root=''
            fi
            act_run_native_build tool linux/arm64 v1.0.0 failure-evidence \
                "$source_root" '' '' fixture
        ) > "$case_dir/stdout" 2> "$case_dir/stderr" || code=$?
        printf '%s\n' "$code" > "$case_dir/exit-code"
        if jq -se 'length == 1 and (.[0] | type == "object")' \
                "$case_dir/stdout" >/dev/null 2>&1; then
            log_pass "$scenario returns exactly one JSON result on stdout"
        else
            log_fail "$scenario leaked diagnostics or did not return one JSON result: $case_dir/stdout"
        fi
        # Keep inspecting the terminal result on the old implementation too,
        # so a before/after run proves more than its existing stdout leak.
        result=$(tail -1 "$case_dir/stdout")
        if [[ "$code" -eq "$expected_code" ]] && jq -e \
                --arg status "$expected_status" --argjson code "$expected_code" \
                '.status == $status and .exit_code == $code' <<< "$result" >/dev/null 2>&1; then
            log_pass "$scenario keeps the required public status and exit code"
        else
            log_fail "$scenario returned unexpected status/code: process=$code result=$(jq -c '{status,exit_code}' <<< "$result" 2>/dev/null)"
        fi
        if jq -e --arg phase "$phase" --argjson raw "$raw" --arg kind "$kind" \
                --argjson dispatched "$dispatched" --argjson budget "$budget" \
                --argjson transport "$transport" '
                .native_execution == {
                    phase:$phase, timeout_seconds:$budget, transport_timeout_seconds:$transport,
                    command_exit_code:$raw, failure_kind:(if $kind == "null" then null else $kind end),
                    build_program_dispatched:$dispatched}' <<< "$result" >/dev/null 2>&1; then
            log_pass "$scenario identifies the measured phase, raw outcome and actual deadline"
        else
            log_fail "$scenario lost or misattributed native execution evidence: $(jq -c '.native_execution' <<< "$result" 2>/dev/null)"
        fi
        observed_events=$(cat "$case_dir/events" 2>/dev/null || true)
        if [[ "$observed_events" == "$expected_events" ]]; then
            log_pass "$scenario dispatches only the admitted stages with their own budgets"
        else
            log_fail "$scenario dispatched unexpected stages: $observed_events"
        fi
        if { [[ "$dispatched" == false ]] && ! grep -q '^UNIX_GUARD_TIMEOUT:' "$case_dir/ssh-args"; } ||
           { [[ "$dispatched" == true ]] && grep -q '^UNIX_GUARD_TIMEOUT:39$' "$case_dir/ssh-args"; }; then
            log_pass "$scenario build dispatch evidence matches the transport trace"
        else
            log_fail "$scenario build dispatch evidence disagrees with the transport trace"
        fi
        if [[ "$expected_status" != success ]]; then
            if [[ ! -s "$case_dir/raw-ssh-args" && ! -s "$case_dir/scp-args" ]] &&
               jq -e '.artifact_path == "" and .artifact_paths == [] and
                   .additional_artifacts == [] and .collected_sha256 == null and
                   .collected_identity == null' <<< "$result" >/dev/null 2>&1; then
                log_pass "$scenario refuses artifact collection after failure"
            else
                log_fail "$scenario exposed an artifact or reached collection after failure"
            fi
        elif [[ -s "$case_dir/raw-ssh-args" || -s "$case_dir/scp-args" ]] &&
             jq -e '.artifact_paths | length == 1' <<< "$result" >/dev/null 2>&1; then
            log_pass "$scenario preserves successful architecture-checked fixture collection"
        else
            log_fail "$scenario did not preserve the successful collection path"
        fi
        log_file=$(jq -r '.log_file // ""' <<< "$result" 2>/dev/null)
        if [[ "$log_file" == "$case_dir/logs/"* && -f "$log_file" ]] &&
           grep -Fxq "$diagnostic" "$log_file" &&
           [[ "$(stat -c '%a' "$log_file" 2>/dev/null || stat -f '%Lp' "$log_file")" == 600 ]]; then
            log_pass "$scenario retains original stderr in its private attempt log"
        else
            log_fail "$scenario lost original stderr or private log ownership: $log_file"
        fi
        if [[ "$scenario" == observer_malformed ]]; then
            if grep -Fxq '{"unexpected":"observation"}' "$log_file"; then
                log_pass "malformed observer output is retained for diagnosis"
            else
                log_fail "malformed observer output disappeared from the attempt log"
            fi
        fi
        if [[ "$scenario" == cargo_final_* || "$scenario" == toolchain_final_* || "$scenario" == cache_receipt_* ]]; then
            if jq -e --argjson sources "$(_test_native_dependency_sources)" '
                    (.cargo_isolation | type == "object") and
                    .cargo_isolation.dependency_cache.seed.receipt_sha256 == ("1" * 64) and
                    .cargo_isolation.dependency_sources == $sources and
                    .native_execution.build_program_dispatched == true and
                    .native_execution.phase != "build_execution"' <<< "$result" >/dev/null 2>&1; then
                log_pass "$scenario preserves the preparation receipt after a successful build command"
            else
                log_fail "$scenario discarded preparation evidence or mislabeled a post-build refusal"
            fi
        fi
    done
}

test_scp_failure_returns_7() {
    log_test "Error: SCP failure returns exit code 7"
    reset_state
    echo "0" > "$SSH_EXIT_CODE_FILE"  # SSH succeeds
    echo "1" > "$SCP_EXIT_CODE_FILE"  # SCP fails

    local exit_code=0
    act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" >/dev/null 2>&1 || exit_code=$?

    if [[ "$exit_code" -eq 7 ]]; then
        log_pass "SCP failure returns exit code 7"
    else
        log_fail "Expected exit code 7 but got: $exit_code"
    fi
}

test_scp_failure_empty_artifact_path() {
    log_test "Error: SCP failure sets artifact_path to empty"
    reset_state
    echo "0" > "$SSH_EXIT_CODE_FILE"
    echo "1" > "$SCP_EXIT_CODE_FILE"

    local result
    result=$(act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" 2>/dev/null) || true

    local artifact_path
    artifact_path=$(echo "$result" | jq -r '.artifact_path // "null"')

    if [[ "$artifact_path" == "" || "$artifact_path" == "null" ]]; then
        log_pass "SCP failure clears artifact_path"
    else
        log_fail "Expected empty artifact_path but got: $artifact_path"
    fi
}

test_missing_config_returns_4() {
    log_test "Error: Missing config returns exit code 4"
    reset_state
    rm -f "$ACT_REPOS_DIR/tool.yaml"

    local exit_code=0
    act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" >/dev/null 2>&1 || exit_code=$?

    # Recreate for other tests
    touch "$ACT_REPOS_DIR/tool.yaml"

    if [[ "$exit_code" -eq 4 ]]; then
        log_pass "Missing config returns exit code 4"
    else
        log_fail "Expected exit code 4 but got: $exit_code"
    fi
}

test_unknown_platform_returns_4() {
    log_test "Error: Unknown platform returns exit code 4"
    reset_state

    local exit_code=0
    act_run_native_build "tool" "freebsd/amd64" "v1.0.0" "run1" >/dev/null 2>&1 || exit_code=$?

    if [[ "$exit_code" -eq 4 ]]; then
        log_pass "Unknown platform returns exit code 4"
    else
        log_fail "Expected exit code 4 but got: $exit_code"
    fi
}

# ============================================================================
# Test Cases: Result JSON Structure
# ============================================================================

test_result_json_has_required_fields() {
    log_test "Result JSON: has all required fields"
    reset_state

    local result
    result=$(act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" 2>/dev/null) || true

    local has_all=true
    for field in tool platform host method status exit_code duration_seconds artifact_path log_file; do
        if ! echo "$result" | jq -e "has(\"$field\")" >/dev/null 2>&1; then
            log_fail "Missing field: $field"
            has_all=false
        fi
    done

    if $has_all; then
        log_pass "All required fields present"
    fi
}

test_result_json_correct_platform() {
    log_test "Result JSON: platform matches input"
    reset_state

    local result
    result=$(act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" 2>/dev/null) || true

    local platform
    platform=$(echo "$result" | jq -r '.platform')

    if [[ "$platform" == "darwin/arm64" ]]; then
        log_pass "Platform correct: darwin/arm64"
    else
        log_fail "Expected darwin/arm64 but got: $platform"
    fi
}

test_result_json_method_native() {
    log_test "Result JSON: method is 'native'"
    reset_state

    local result
    result=$(act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" 2>/dev/null) || true

    local method
    method=$(echo "$result" | jq -r '.method')

    if [[ "$method" == "native" ]]; then
        log_pass "Method is 'native'"
    else
        log_fail "Expected 'native' but got: $method"
    fi
}

test_result_json_success_has_artifact() {
    log_test "Result JSON: success includes artifact_path"
    reset_state

    local result
    result=$(act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" 2>/dev/null) || true

    local artifact_path
    artifact_path=$(echo "$result" | jq -r '.artifact_path')

    if [[ "$artifact_path" == *"$ACT_ARTIFACTS_DIR"* ]]; then
        log_pass "Success result has artifact_path"
    else
        log_fail "Expected artifact in $ACT_ARTIFACTS_DIR but got: $artifact_path"
    fi
}

test_go_derives_build_target() {
    log_test "Go: every requested platform supplies one explicit GOOS/GOARCH pair"
    local platform result expected_os expected_arch
    for platform in linux/amd64 linux/arm64 darwin/amd64 darwin/arm64 windows/amd64 windows/arm64 windows/386; do
        reset_state
        MOCK_LANGUAGE=go
        MOCK_GLOBAL_ENV='CGO_ENABLED=1'
        result=$(act_get_build_env tool "$platform") || { log_fail "Go environment failed for $platform"; continue; }
        expected_os="${platform%%/*}"; expected_arch="${platform##*/}"
        if [[ "$(act_get_build_env_value "$result" GOOS)" == "$expected_os" &&
              "$(act_get_build_env_value "$result" GOARCH)" == "$expected_arch" &&
              "$(grep -c '^GOOS=' <<< "$result")" == 1 &&
              "$(grep -c '^GOARCH=' <<< "$result")" == 1 &&
              "$(act_get_build_env_value "$result" CGO_ENABLED)" == 1 ]]; then
            log_pass "Go $platform is explicit without changing configured cgo policy"
        else
            log_fail "Incorrect Go target environment for $platform: $result"
        fi
    done
}

test_go_target_platform_override() {
    log_test "Go: platform selectors override global defaults and normalize duplicates"
    reset_state
    MOCK_LANGUAGE=go
    MOCK_GLOBAL_ENV=$'GOOS=linux\nGOARCH=amd64'
    MOCK_PLATFORM_ENV=$'GOOS=darwin\nGOARCH=arm64'
    local result
    result=$(act_get_build_env tool darwin/arm64) || { log_fail 'Go platform override failed'; return; }
    if [[ "$(act_get_build_env_value "$result" GOOS)" == darwin &&
          "$(act_get_build_env_value "$result" GOARCH)" == arm64 &&
          "$(grep -c '^GOOS=' <<< "$result")" == 1 &&
          "$(grep -c '^GOARCH=' <<< "$result")" == 1 ]]; then
        log_pass "Only effective Go platform selectors reach the launcher"
    else
        log_fail "Global target survived platform override: $result"
    fi
}

test_go_armv7_target_alias() {
    log_test "Go: configured ARMv7 targets resolve to arm with ISA level 7"
    local mode result
    for mode in derived explicit platform_override; do
        reset_state
        MOCK_LANGUAGE=go
        MOCK_GLOBAL_ENV='CGO_ENABLED=1'
        case "$mode" in
            explicit) MOCK_GLOBAL_ENV+=$'\nGOARCH=arm\nGOARM=7' ;;
            platform_override)
                MOCK_GLOBAL_ENV+=$'\nGOARCH=amd64\nGOARM=6'
                MOCK_PLATFORM_ENV=$'GOARCH=arm\nGOARM=7'
                ;;
        esac
        result=$(act_get_build_env tool linux/armv7) || { log_fail "ARMv7 $mode environment failed"; continue; }
        if [[ "$(act_get_build_env_value "$result" GOOS)" == linux &&
              "$(act_get_build_env_value "$result" GOARCH)" == arm &&
              "$(act_get_build_env_value "$result" GOARM)" == 7 &&
              "$(act_get_build_env_value "$result" DSR_TARGET_ARCH)" == armv7 &&
              "$(act_get_build_env_value "$result" CGO_ENABLED)" == 1 &&
              "$(grep -c '^GOARCH=' <<< "$result")" == 1 &&
              "$(grep -c '^GOARM=' <<< "$result")" == 1 ]]; then
            log_pass "ARMv7 $mode retains its routing identity and resolves one Go ISA selector"
        else
            log_fail "Incorrect ARMv7 $mode environment: $result"
        fi
    done

    local assignment status
    for assignment in 'GOARM=6' 'GOARM=5' 'GOARM=' 'GOARCH=armv7'; do
        reset_state
        MOCK_LANGUAGE=go
        MOCK_GLOBAL_ENV=$'GOARCH=arm\nGOARM=7'
        MOCK_PLATFORM_ENV="$assignment"
        status=0
        result=$(act_run_native_build tool linux/armv7 v1.0.0 armv7-conflict "" "" "" trj 2>/dev/null) || status=$?
        if [[ "$status" == 4 && -z "$(get_ssh_capture)" ]] &&
           jq -e '.status == "error" and .error == "Invalid native target environment"' <<< "$result" >/dev/null; then
            log_pass "ARMv7 conflicting $assignment was refused before dispatch"
        else
            log_fail "ARMv7 conflicting $assignment reached native dispatch: status=$status result=$result"
        fi
    done
}

test_go_armv7_native_launch() {
    log_test "Go: ARMv7 launchers reset ambient ISA selection without changing other targets"
    reset_state
    MOCK_LANGUAGE=go
    GOARM=6 act_run_native_build tool linux/armv7 v1.0.0 armv7-unix "" "" "" trj >/dev/null 2>&1
    local command
    command=$(get_ssh_capture)
    if [[ "$command" == *'unset GOOS; unset GOARCH;'* &&
          "$command" == *'unset GOARM;'* &&
          "$command" == *'export "GOARCH=arm"'* && "$command" == *'export "GOARM=7"'* ]]; then
        log_pass "Unix ARMv7 launcher replaces ambient GOARM with the requested ISA"
    else
        log_fail "Unix ARMv7 ISA selection missing: $command"
    fi
    reset_state
    MOCK_LANGUAGE=go
    MOCK_HOST_PATH_WLAP='C:/source/tool'
    GOARM=6 act_run_native_build tool linux/armv7 v1.0.0 armv7-windows "" "" "" wlap >/dev/null 2>&1
    command=$(get_ssh_capture)
    if [[ "$command" == *'set "GOARM="'* && "$command" == *'set "GOARCH=arm"'* &&
          "$command" == *'set "GOARM=7"'* ]]; then
        log_pass "Windows ARMv7 launcher replaces ambient GOARM with the requested ISA"
    else
        log_fail "Windows ARMv7 ISA selection missing: $command"
    fi

    local platform result
    for platform in linux/386 linux/arm64; do
        reset_state
        MOCK_LANGUAGE=go
        MOCK_GLOBAL_ENV='GOARM=6'
        MOCK_PLATFORM_ENV='GOARM=5'
        result=$(act_get_build_env tool "$platform") || { log_fail "$platform GOARM policy failed"; continue; }
        GOARM=7 act_run_native_build tool "$platform" v1.0.0 preserve-goarm "" "" "" trj >/dev/null 2>&1
        command=$(get_ssh_capture)
        if [[ "$(grep '^GOARM=' <<< "$result")" == $'GOARM=6\nGOARM=5' &&
              "$command" != *'unset GOARM;'* && "$command" == *'export "GOARM=6"; export "GOARM=5";'* ]]; then
            log_pass "$platform preserves configured GOARM precedence without an ISA reset"
        else
            log_fail "$platform GOARM policy changed: $result command=$command"
        fi
    done

    reset_state
    MOCK_LANGUAGE=go
    MOCK_GLOBAL_ENV='GOARM=6'
    MOCK_PLATFORM_ENV='GOARM=5'
    local unsupported_status=0
    GOARM=7 act_run_native_build tool linux/arm v1.0.0 unsupported-arm "" "" "" trj >/dev/null 2>&1 || unsupported_status=$?
    command=$(get_ssh_capture)
    if [[ "$unsupported_status" -eq 4 && -z "$command" ]]; then
        log_pass "linux/arm is refused before dispatch under canonical platform validation"
    else
        log_fail "Expected linux/arm refusal (exit 4, no SSH), got status=$unsupported_status command=$command"
    fi
}

test_go_rejects_conflicting_targets() {
    log_test "Go: contradictory configured selectors stop before native execution"
    local assignment result status
    for assignment in 'GOOS=linux' 'GOARCH=amd64' 'GOOS=' 'GOARCH='; do
        reset_state
        MOCK_LANGUAGE=go
        MOCK_GLOBAL_ENV=$'GOOS=darwin\nGOARCH=arm64'
        MOCK_PLATFORM_ENV="$assignment"
        status=0
        result=$(act_run_native_build tool darwin/arm64 v1.0.0 conflict 2>/dev/null) || status=$?
        if [[ "$status" == 4 && -z "$(get_ssh_capture)" ]] &&
           jq -e '.status == "error" and .error == "Invalid native target environment"' <<< "$result" >/dev/null; then
            log_pass "Conflicting $assignment was refused before dispatch"
        else
            log_fail "Configured $assignment did not stop native dispatch: status=$status result=$result"
        fi
    done
}

test_go_native_launch_overrides_ambient_target() {
    log_test "Go: Unix and Windows launchers reset inherited target selectors"
    reset_state
    MOCK_LANGUAGE=go
    GOOS=plan9 GOARCH=386 act_run_native_build tool darwin/arm64 v1.0.0 go-unix >/dev/null 2>&1
    local command
    command=$(get_ssh_capture)
    if [[ "$command" == *'unset GOOS; unset GOARCH;'* &&
          "$command" == *'export "GOOS=darwin"'* && "$command" == *'export "GOARCH=arm64"'* ]]; then
        log_pass "Unix launcher supplies the requested Go target after resetting ambient selectors"
    else
        log_fail "Unix Go target exports missing: $command"
    fi
    reset_state
    MOCK_LANGUAGE=go
    MOCK_HOST_PATH_WLAP='C:/source/tool'
    GOOS=plan9 GOARCH=386 act_run_native_build tool windows/amd64 v1.0.0 go-windows >/dev/null 2>&1
    command=$(get_ssh_capture)
    if [[ "$command" == *'set "GOOS="'* && "$command" == *'set "GOARCH="'* &&
          "$command" == *'set "GOOS=windows"'* && "$command" == *'set "GOARCH=amd64"'* ]]; then
        log_pass "Windows launcher supplies the requested Go target after resetting ambient selectors"
    else
        log_fail "Windows Go target exports missing: $command"
    fi
}

# Real YAML parsing, environment assembly, target admission and collector path
# selection; no Cargo command, SSH request, compiler, or signing is executed.
test_build_env_precedence() {
    log_test "Build environment: platform overrides agree with ordered shell exports"
    if ! type -P yq >/dev/null; then
        log_fail "Environment precedence integration requires the real yq executable"
        return 3
    fi
    local fixture="$MOCK_DIR/env-precedence" scenario pairs actual oracle code oracle_code expected
    local environment exported target derived artifact floor checked_env selected result status
    local command='cargo build --locked --release --bin asupersync --features cli'
    mkdir -p "$fixture"

    # Bypass this file's config mock only inside these calls. The production
    # resolver consumes the YAML documents below through the installed yq.
    _test_env_real_config() (
        yq() { command yq "$@"; }
        "$@"
    )
    for scenario in duplicate empty literal missing; do
        expected=0
        case "$scenario" in
            duplicate) pairs=$'DSR_TEST_ENV_VALUE=global\n\nDSR_TEST_ENV_VALUE=platform' ;;
            empty) pairs=$'DSR_TEST_ENV_VALUE=global\nDSR_TEST_ENV_VALUE=' ;;
            literal) pairs=$'DSR_TEST_ENV_VALUE=global\nDSR_TEST_ENV_VALUE= keep=every byte = end ' ;;
            missing) pairs=$'DSR_TEST_ENV_VALUE_SUFFIX=near-key\nPREFIX_DSR_TEST_ENV_VALUE=near-key'; expected=1 ;;
        esac
        code=0 oracle_code=0
        actual=$(act_get_build_env_value "$pairs" DSR_TEST_ENV_VALUE) || code=$?
        oracle=$(
            unset DSR_TEST_ENV_VALUE
            while IFS= read -r binding; do
                [[ -z "$binding" ]] || export "$binding"
            done <<< "$pairs"
            [[ "${DSR_TEST_ENV_VALUE+x}" == x ]] || exit 1
            printf '%s' "$DSR_TEST_ENV_VALUE"
        ) || oracle_code=$?
        if [[ "$code" -eq "$expected" && "$code" -eq "$oracle_code" && "$actual" == "$oracle" ]]; then
            log_pass "$scenario getter preserves shell value and set-versus-absent status"
        else
            log_fail "$scenario getter disagrees with exports: getter=[$actual]/$code shell=[$oracle]/$oracle_code"
        fi
    done

    pairs=$'GOBIN=/global/bin\nGOBIN=/platform/bin=tools with spaces'
    artifact=$(act_get_remote_artifact_path go /remote/source "$pairs" tool linux/arm64)
    if [[ "$artifact" == '/platform/bin=tools with spaces/tool' ]]; then
        log_pass "Go collector honors the same final GOBIN binding"
    else
        log_fail "Go collector selected an overridden GOBIN: $artifact"
    fi

    cat > "$ACT_REPOS_DIR/env-precedence-arm.yaml" <<'YAML'
language: rust
env:
  CARGO_BUILD_TARGET: x86_64-unknown-linux-gnu
  CARGO_TARGET_DIR: /global/output
  DSR_TEST_ENV_VALUE: global
cross_compile:
  linux/arm64:
    env:
      CARGO_BUILD_TARGET: aarch64-unknown-linux-gnu
      CARGO_TARGET_DIR: /platform/output=arm with spaces
      DSR_TEST_ENV_VALUE: ' keep=every byte = end '
YAML
    status=0
    environment=$(_test_env_real_config act_get_build_env env-precedence-arm linux/arm64) || status=$?
    printf '%s\n' "$environment" > "$fixture/arm-environment"
    exported=$(
        while IFS= read -r binding; do
            [[ -z "$binding" ]] || export "$binding"
        done <<< "$environment"
        jq -nc --arg target "${CARGO_BUILD_TARGET:-}" --arg dir "${CARGO_TARGET_DIR:-}" \
            --arg literal "${DSR_TEST_ENV_VALUE:-}" '{target:$target,dir:$dir,literal:$literal}'
    )
    printf '%s\n' "$exported" > "$fixture/arm-shell-exports.json"
    if [[ "$status" -eq 0 ]] && jq -e '
            .target == "aarch64-unknown-linux-gnu" and
            .dir == "/platform/output=arm with spaces" and
            .literal == " keep=every byte = end "' <<< "$exported" >/dev/null; then
        log_pass "Real YAML assembles global then platform bindings with literal values intact"
    else
        log_fail "Real YAML environment did not reach shell exports: status=$status exported=$exported"
    fi
    target=$(act_get_build_env_value "$environment" CARGO_BUILD_TARGET)
    derived=$(act_get_build_env_value "$environment" DSR_TARGET_TRIPLE)
    if [[ "$target" == aarch64-unknown-linux-gnu && "$derived" == "$target" ]]; then
        log_pass "Unlisted ARM target derives the effective platform compiler identity"
    else
        log_fail "ARM compiler identity disagrees with exports: target=$target derived=$derived"
    fi
    artifact=$(act_get_remote_artifact_path rust /remote/source "$environment" asupersync linux/arm64)
    printf '%s\n' "$artifact" > "$fixture/arm-artifact-path"
    if [[ "$artifact" == '/platform/output=arm with spaces/aarch64-unknown-linux-gnu/release/asupersync' ]]; then
        log_pass "Rust collector uses the platform target directory and ARM triple"
    else
        log_fail "Rust collector selected overridden output: $artifact"
    fi
    floor=$(_test_env_real_config _act_linux_glibc_floor env-precedence-arm linux/arm64 \
        "$ACT_REPOS_DIR/env-precedence-arm.yaml" "$environment" "$command")
    checked_env="$environment"$'\n'"DSR_RUST_TARGET=$target"$'\n'"DSR_ZIG_TARGET=$target.$floor"$'\n'"DSR_LINUX_GLIBC_FLOOR=$floor"
    printf '%s\n' "$checked_env" > "$fixture/arm-qualified-environment"
    status=0
    _act_validate_native_target_command "$command" "$checked_env" "$target" \
        > "$fixture/arm-admission.stdout" 2> "$fixture/arm-admission.stderr" || status=$?
    printf '%s\n' "$status" > "$fixture/arm-admission.status"
    if [[ "$floor" == 2.28 && "$status" -eq 0 && "$target" == aarch64-unknown-linux-gnu ]]; then
        log_pass "Real target admission accepts the ARM command with the existing glibc floor"
    else
        log_fail "Valid ARM command was refused or misrouted: target=$target floor=$floor status=$status"
    fi
    status=0
    _act_validate_native_target_command "$command --target x86_64-unknown-linux-gnu" \
        "$environment" aarch64-unknown-linux-gnu >/dev/null 2>&1 || status=$?
    if [[ "$status" -eq 4 ]]; then
        log_pass "An explicit wrong-architecture command remains refused"
    else
        log_fail "Wrong-architecture command escaped target admission: $status"
    fi

    status=0
    selected=$(_test_env_real_config act_get_build_env env-precedence-arm linux/arm64 \
        aarch64-unknown-linux-gnu) || status=$?
    if [[ "$status" -eq 0 && "$(act_get_build_env_value "$selected" CARGO_BUILD_TARGET)" == aarch64-unknown-linux-gnu &&
          "$(grep -c '^CARGO_BUILD_TARGET=' <<< "$selected")" -eq 1 ]]; then
        log_pass "Explicit admitted ARM variant keeps one compiler target binding"
    else
        log_fail "Admitted ARM variant lost its target authority: status=$status env=$selected"
    fi
    cat > "$ACT_REPOS_DIR/env-precedence-conflict.yaml" <<'YAML'
language: rust
target_triples:
  linux/arm64: [aarch64-unknown-linux-gnu, aarch64-unknown-linux-musl]
env:
  CARGO_BUILD_TARGET: aarch64-unknown-linux-gnu
YAML
    for selected in aarch64-unknown-linux-musl x86_64-unknown-linux-gnu; do
        status=0
        result=$(_test_env_real_config act_get_build_env env-precedence-conflict linux/arm64 \
            "$selected" 2>/dev/null) || status=$?
        if [[ "$status" -eq 4 && -z "$result" ]]; then
            log_pass "Conflicting or undeclared selected variant remains refused: $selected"
        else
            log_fail "Selected variant bypassed configured authority: $selected status=$status"
        fi
    done
    cat > "$ACT_REPOS_DIR/env-precedence-empty.yaml" <<'YAML'
language: rust
env:
  CARGO_BUILD_TARGET: x86_64-unknown-linux-gnu
cross_compile:
  linux/arm64:
    env:
      CARGO_BUILD_TARGET: ''
YAML
    environment=$(_test_env_real_config act_get_build_env env-precedence-empty linux/arm64)
    if [[ "$(act_get_build_env_value "$environment" CARGO_BUILD_TARGET)" == aarch64-unknown-linux-gnu &&
          "$(act_get_build_env_value "$environment" DSR_TARGET_TRIPLE)" == aarch64-unknown-linux-gnu ]]; then
        log_pass "Empty platform target enables normal ARM target derivation"
    else
        log_fail "Empty platform target retained an overridden compiler identity: $environment"
    fi
    cat > "$ACT_REPOS_DIR/env-precedence-policy.yaml" <<'YAML'
language: rust
env:
  RCH_REQUIRE_REMOTE: '1'
cross_compile:
  linux/arm64:
    env:
      RCH_REQUIRE_REMOTE: '0'
YAML
    environment=$(_test_env_real_config act_get_build_env env-precedence-policy linux/arm64)
    status=0
    dsr_native_rch_environment_policy linux/arm64 "$environment" >/dev/null 2>&1 || status=$?
    if [[ "$status" -eq 4 && "$(grep -c '^RCH_REQUIRE_REMOTE=' <<< "$environment")" -eq 2 ]]; then
        log_pass "Retained declarations preserve remote-only policy refusal after a later false binding"
    else
        log_fail "Environment resolution lost the remote-only refusal: status=$status env=$environment"
    fi

    # All native languages use the same newline-delimited transport. A
    # non-selector entry must not create another assignment or change its key
    # before Go/Bun/TypeScript policy or the launcher sees it. These are real
    # YAML/parser/resolver checks; they do not claim native compiler execution.
    local language scope kind literal null_value empty_value
    literal='  $DSR_ENV_TOKEN "quoted" \slash = value  '
    for language in rust go bun typescript; do
        jq -n --arg language "$language" --arg literal "$literal" '{
            language:$language,derive_cargo_build_target:false,
            env:{REVIEW_NOTE:$literal,REVIEW_EMPTY:"",REVIEW_NULL:null,
                 REVIEW_NUMBER:42,REVIEW_ZERO:0,REVIEW_ENABLED:false,
                 REVIEW_OVERRIDE:"global",C_INCLUDE_PATH:$literal},
            cross_compile:{"linux/amd64":{env:{REVIEW_OVERRIDE:""}}}
        }' > "$ACT_REPOS_DIR/env-boundaries.yaml" || return 1
        status=0
        environment=$(_test_env_real_config act_get_build_env env-boundaries linux/amd64 \
            2> "$fixture/$language-valid.stderr") || status=$?
        null_value=$(act_get_build_env_value "$environment" REVIEW_NULL) || status=9
        empty_value=$(act_get_build_env_value "$environment" REVIEW_EMPTY) || status=9
        if [[ "$status" -eq 0 &&
              "$(act_get_build_env_value "$environment" REVIEW_NOTE)" == "$literal" &&
              "$(act_get_build_env_value "$environment" C_INCLUDE_PATH)" == "$literal" &&
              "$(act_get_build_env_value "$environment" REVIEW_NUMBER)" == 42 &&
              "$(act_get_build_env_value "$environment" REVIEW_ZERO)" == 0 &&
              "$(act_get_build_env_value "$environment" REVIEW_ENABLED)" == false &&
              "$(act_get_build_env_value "$environment" REVIEW_OVERRIDE)" == "" &&
              "$null_value" == "" && "$empty_value" == "" ]]; then
            log_pass "$language serialization preserves printable bytes, scalar coercion and empty overrides"
        else
            log_fail "$language valid environment serialization changed: status=$status"
        fi

        for scope in global platform; do
            for kind in lf-value cr-value nul-value lf-name nul-name equals-name trailing-lf-name array-env; do
                jq -n --arg language "$language" --arg scope "$scope" --arg kind "$kind" '
                    (if $kind=="lf-value" then {REVIEW_NOTE:"original\nGOFLAGS=-trimpath"}
                     elif $kind=="cr-value" then {REVIEW_NOTE:"original\rvalue"}
                     elif $kind=="nul-value" then {REVIEW_NOTE:"original\u0000value"}
                     elif $kind=="lf-name" then {"REVIEW=original\nGOFLAGS":"-trimpath"}
                     elif $kind=="nul-name" then {"GOFL\u0000AGS":"-trimpath"}
                     elif $kind=="equals-name" then {"GOFLAGS=-trimpath":"unexpected"}
                     elif $kind=="trailing-lf-name" then {"GOFLAGS\n":"-trimpath"}
                     else [] end) as $entries |
                    {language:$language,derive_cargo_build_target:false} |
                    if $scope=="global" then .env=$entries
                    else .cross_compile["linux/amd64"].env=$entries end
                ' > "$ACT_REPOS_DIR/env-boundaries.yaml" || return 1
                status=0
                result=$(_test_env_real_config act_get_build_env env-boundaries linux/amd64 \
                    2> "$fixture/$language-$scope-$kind.stderr") || status=$?
                if [[ "$status" -eq 4 && -z "$result" ]]; then
                    log_pass "$language $scope $kind refuses before partial environment output"
                else
                    log_fail "$language $scope $kind reached line transport: status=$status"
                fi
            done

            # Match the existing // {} mapping defaults. A false mapping is
            # currently absent; false as an entry value remains the string
            # 'false' in the positive control above.
            for kind in missing null false; do
                jq -n --arg language "$language" --arg scope "$scope" --arg kind "$kind" '
                    {language:$language,derive_cargo_build_target:false} |
                    if $kind=="missing" then .
                    elif $scope=="global" then .env=(if $kind=="null" then null else false end)
                    else .cross_compile["linux/amd64"].env=(if $kind=="null" then null else false end) end
                ' > "$ACT_REPOS_DIR/env-boundaries.yaml" || return 1
                status=0
                result=$(_test_env_real_config act_get_build_env env-boundaries linux/amd64 \
                    2> "$fixture/$language-$scope-$kind.stderr") || status=$?
                if [[ "$status" -eq 0 &&
                      "$(act_get_build_env_value "$result" DSR_TARGET_PLATFORM)" == linux/amd64 ]]; then
                    log_pass "$language $scope $kind mapping keeps the existing empty default"
                else
                    log_fail "$language $scope $kind mapping default changed: status=$status"
                fi
            done
        done
    done
}

test_rust_derives_build_target_and_dsr_env() {
    log_test "Rust: CARGO_BUILD_TARGET and DSR_TARGET_* derived from the platform"
    reset_state
    MOCK_LANGUAGE="rust"
    MOCK_BINARY_NAME="mytool"
    MOCK_BUILD_CMD="cargo build --release"

    act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" >/dev/null 2>&1

    local cmd
    cmd=$(get_ssh_capture)

    if [[ "$cmd" == *'export "CARGO_BUILD_TARGET=aarch64-apple-darwin"'* && \
          "$cmd" == *'export "DSR_TARGET_PLATFORM=darwin/arm64"'* && \
          "$cmd" == *'export "DSR_TARGET_OS=darwin"'* && \
          "$cmd" == *'export "DSR_TARGET_ARCH=arm64"'* ]]; then
        log_pass "Derived CARGO_BUILD_TARGET and DSR_TARGET_* are exported"
    else
        log_fail "Expected derived target env in: $cmd"
    fi
}

test_rust_derive_build_target_opt_out() {
    log_test "Rust: derive_cargo_build_target: false suppresses the derived triple"
    reset_state
    MOCK_LANGUAGE="rust"
    MOCK_BINARY_NAME="mytool"
    MOCK_BUILD_CMD="cargo build --release"
    MOCK_DERIVE_OPT="false"

    act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" >/dev/null 2>&1

    local cmd
    cmd=$(get_ssh_capture)

    if [[ "$cmd" != *'export "CARGO_BUILD_TARGET='* && \
          "$cmd" == *'export "DSR_TARGET_PLATFORM=darwin/arm64"'* ]]; then
        log_pass "Opt-out keeps the build untargeted while DSR_TARGET_* remain"
    else
        log_fail "Expected no derived CARGO_BUILD_TARGET in: $cmd"
    fi
}

test_windows_rejects_posix_source_root() {
    log_test "Windows: POSIX source root is rejected before any remote work"
    reset_state
    MOCK_LOCAL_PATH="/dp/tool"

    local result status=0
    result=$(act_run_native_build "tool" "windows/amd64" "v1.0.0" "run1" 2>/dev/null) || status=$?

    if [[ $status -eq 4 && "$result" == *"drive-qualified"* && ! -f "$SSH_ARGS_FILE" ]]; then
        log_pass "POSIX root on a Windows host fails fast with an actionable error"
    else
        log_fail "Expected exit 4 with drive-qualified error, got status=$status result=$result"
    fi
}

test_rust_linux_glibc_floor_shim_injected() {
    log_test "Rust linux: glibc floor shim staged and env exported by default"
    reset_state
    MOCK_LANGUAGE="rust"
    MOCK_BINARY_NAME="mytool"
    MOCK_BUILD_CMD="cargo build --release"
    MOCK_ARTIFACT_KIND="elf-amd64"

    act_run_native_build "tool" "linux/amd64" "v1.0.0" "run1" >/dev/null 2>&1

    local cmd
    cmd=$(get_ssh_capture)

    if [[ "$cmd" == *"DSR_ZIG_SHIM_EOF"* && \
          "$cmd" == *'export "DSR_ZIG_TARGET=x86_64-unknown-linux-gnu.2.28"'* && \
          "$cmd" == *"/.dsr-bin':\"\$PATH\""* ]]; then
        log_pass "Default 2.28 floor stages the cargo shim and PATH override"
    else
        log_fail "Expected glibc floor shim in: $cmd"
    fi
}

test_rust_linux_glibc_floor_command_positions() {
    log_test "Rust linux: only real toolchain invocations exempt the default floor"
    reset_state
    local build_env='CARGO_BUILD_TARGET=x86_64-unknown-linux-gnu'
    local command floor enforced status
    local -a default_commands=(
        'cargo build --release -p xwindow'
        'cargo build --release --features=zigbuild'
        'cargo build --release --features "cross build"'
        'printf "%s\n" "cargo zigbuild" && cargo build --release'
        'cargo build --release # cross build is not invoked'
        'LABEL=zigbuild cargo build --release'
        'env LABEL=xwin cargo build --release'
        'cargo build --release >zigbuild.log'
        'command -v xwin; cargo build --release'
        'cargo build --release && cargo xwin build --release'
        'sh -c "cargo zigbuild --release"'
        $'cat <<EOF\ncross build\nEOF\ncargo build --release'
    )
    for command in "${default_commands[@]}"; do
        status=0
        floor=$(_act_linux_glibc_floor tool linux/amd64 "$ACT_REPOS_DIR/tool.yaml" \
            "$build_env" "$command") || status=$?
        enforced=$(_act_linux_glibc_floor_enforced tool linux/amd64 "$ACT_REPOS_DIR/tool.yaml" \
            "$build_env" "$command") || status=$?
        if [[ "$status" -eq 0 && "$floor" == 2.28 && "$enforced" == 2.28 ]]; then
            log_pass "Default shim and output ceiling retained for: $command"
        else
            log_fail "Incidental or opaque command suppressed the floor: status=$status floor=$floor enforced=$enforced command=$command"
        fi
    done

    local -a owned_commands=(
        'cargo zigbuild --release'
        'cargo +stable --offline --color never zigbuild --release'
        "'cargo' --color='never' 'zigbuild' --release"
        'command -- cargo +stable -vv zigbuild --release'
        'env LABEL=value cargo xwin build --release'
        '/opt/toolchain/cargo xwin build --release'
        'cross build --release'
        'cross +stable --color=never build --release'
        'cargo metadata --format-version=1 && cargo zigbuild --release'
        $'cargo zi\\\ngbuild --release'
    )
    for command in "${owned_commands[@]}"; do
        status=0
        floor=$(_act_linux_glibc_floor tool linux/amd64 "$ACT_REPOS_DIR/tool.yaml" \
            "$build_env" "$command") || status=$?
        enforced=$(MOCK_GLIBC_FLOOR=2.28 _act_linux_glibc_floor_enforced \
            tool linux/amd64 "$ACT_REPOS_DIR/tool.yaml" "$build_env" "$command") || status=$?
        if [[ "$status" -eq 1 && -z "$floor" && "$enforced" == 2.28 ]]; then
            log_pass "Owned toolchain keeps dispatch and explicit output ceiling: $command"
        else
            log_fail "Owned toolchain routing changed: status=$status floor=$floor enforced=$enforced command=$command"
        fi
    done
}

test_rust_linux_glibc_floor_native_opt_out() {
    log_test "Rust linux: linux_glibc_floor: native disables the shim"
    reset_state
    MOCK_LANGUAGE="rust"
    MOCK_BINARY_NAME="mytool"
    MOCK_BUILD_CMD="cargo build --release"
    MOCK_GLIBC_FLOOR="native"
    MOCK_ARTIFACT_KIND="elf-amd64"

    act_run_native_build "tool" "linux/amd64" "v1.0.0" "run1" >/dev/null 2>&1

    local cmd
    cmd=$(get_ssh_capture)

    if [[ "$cmd" != *"DSR_ZIG_SHIM_EOF"* && "$cmd" != *"DSR_ZIG_TARGET"* ]]; then
        log_pass "native opt-out builds against the host glibc"
    else
        log_fail "Expected no glibc floor shim in: $cmd"
    fi
}

test_rust_linux_glibc_floor_skips_musl() {
    log_test "Rust linux: musl targets get no glibc floor"
    reset_state
    MOCK_LANGUAGE="rust"
    MOCK_BINARY_NAME="mytool"
    MOCK_BUILD_CMD="cargo build --release"
    MOCK_PLATFORM_ENV="CARGO_BUILD_TARGET=x86_64-unknown-linux-musl"
    MOCK_ARTIFACT_KIND="elf-amd64"

    act_run_native_build "tool" "linux/amd64" "v1.0.0" "run1" >/dev/null 2>&1

    local cmd
    cmd=$(get_ssh_capture)

    if [[ "$cmd" != *"DSR_ZIG_TARGET"* ]]; then
        log_pass "musl target is already portable; no floor applied"
    else
        log_fail "Expected no glibc floor for musl in: $cmd"
    fi
}

test_rust_linux_glibc_floor_skips_operator_linker() {
    log_test "Rust linux: an operator cross toolchain suppresses the floor"
    reset_state
    MOCK_LANGUAGE="rust"
    MOCK_BINARY_NAME="mytool"
    MOCK_BUILD_CMD="cargo build --release"
    MOCK_PLATFORM_ENV=$'CARGO_BUILD_TARGET=aarch64-unknown-linux-gnu\nCARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER=aarch64-linux-gnu-gcc'
    MOCK_ARTIFACT_KIND="elf-arm64"

    act_run_native_build "tool" "linux/arm64" "v1.0.0" "run1" "" "" "" "trj" >/dev/null 2>&1

    local cmd
    cmd=$(get_ssh_capture)

    if [[ "$cmd" != *"DSR_ZIG_TARGET"* && "$cmd" == *'export "CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER=aarch64-linux-gnu-gcc"'* ]]; then
        log_pass "Configured cross linker owns the libc baseline; floor skipped"
    else
        log_fail "Expected operator toolchain to suppress floor in: $cmd"
    fi
}

test_collection_rejects_wrong_arch() {
    log_test "Collection: wrong-architecture artifact is refused"
    reset_state
    MOCK_LANGUAGE="rust"
    MOCK_BINARY_NAME="mytool"
    MOCK_BUILD_CMD="cargo build --release"
    MOCK_ARTIFACT_KIND="elf-amd64"

    local result status=0
    result=$(act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" 2>/dev/null) || status=$?

    local json_status
    json_status=$(jq -r '.status' <<< "$result" 2>/dev/null)

    if [[ "$json_status" == "failed" && $status -eq 7 ]]; then
        log_pass "An x86-64 ELF cannot ship under a darwin/arm64 name"
    else
        log_fail "Expected failed/7 for wrong-arch artifact, got status=$status json=$result"
    fi
}

test_glibc_version_helpers() {
    log_test "glibc helpers: max version extraction and comparison"
    local probe="$MOCK_DIR/glibc-probe.bin"
    local MOCK_ARTIFACT_KIND=elf-amd64
    write_mock_artifact "$probe" GLIBC_2.17 GLIBC_2.2.5 GLIBC_2.34
    printf '\0GLIBC_99.9\0GLIBC_ABI_DT_RELR\0' >> "$probe"

    local max_version
    max_version=$(_act_max_glibc_version "$probe")

    if [[ "$max_version" == "2.34" ]] && \
       _act_glibc_version_le "2.34" "2.34" && \
       _act_glibc_version_le "2.28" "2.34" && \
       ! _act_glibc_version_le "2.34" "2.28" && \
       ! _act_glibc_version_le "2.2.5" "2.2" && \
       _act_glibc_version_le "2.2.5" "2.3"; then
        log_pass "Versioned imports set the floor and unrelated data is ignored"
    else
        log_fail "glibc helpers misbehaved: max=$max_version"
    fi
    write_mock_artifact "$probe" GLIBC_2.34 GLIBC_ABI_DT_RELR
    if ! _act_collected_glibc_within_floor "$probe" 2.35 2>/dev/null &&
       _act_collected_glibc_within_floor "$probe" 2.36; then
        log_pass "Packed relative relocation imports require glibc 2.36"
    else
        log_fail "GLIBC_ABI_DT_RELR must impose a 2.36 floor"
    fi
    write_mock_artifact "$probe" GLIBC_ABI_GNU2_TLS GLIBC_ABI_DT_X86_64_PLT
    if ! _act_collected_glibc_within_floor "$probe" 2.42 2>/dev/null &&
       _act_collected_glibc_within_floor "$probe" 2.43; then
        log_pass "x86 ABI markers require a release providing the version tags"
    else
        log_fail "x86 ABI markers must impose a 2.43 floor"
    fi
    write_mock_artifact "$probe" GLIBC_PRIVATE
    if ! _act_collected_glibc_within_floor "$probe" 2.43 2>/dev/null; then
        log_pass "An unversioned private glibc requirement cannot certify a numeric floor"
    else
        log_fail "GLIBC_PRIVATE passed a configured floor"
    fi
    write_mock_artifact "$probe"
    printf '\0GLIBC_99.9\0' >> "$probe"
    if _act_collected_glibc_within_floor "$probe" 2.17; then
        log_pass "Static artifacts have no glibc requirement"
    else
        log_fail "A static artifact was rejected"
    fi
    write_mock_artifact "$probe" GLIBC_2.17
    # Truncate the last version record after its linked ELF metadata is written.
    python3 -c 'from pathlib import Path; import sys; p=Path(sys.argv[1]); p.write_bytes(p.read_bytes()[:-1])' "$probe"
    if ! _act_collected_glibc_within_floor "$probe" 2.17 2>/dev/null; then
        log_pass "Unreadable ELF version requirements block collection"
    else
        log_fail "Truncated ELF passed a configured floor"
    fi
    write_mock_artifact "$probe" GLIBC_2.34
    python3 - "$probe" <<'PY'
import struct
import sys
from pathlib import Path

path = Path(sys.argv[1])
original = path.read_bytes()
dynamic_header = 64 + 56  # Second program header in the ELF64 fixture.
table = struct.unpack_from('<Q', original, dynamic_header + 8)[0]
for suffix, field in [('unmapped', dynamic_header + 16), ('empty-count', table + 3 * 16 + 8)]:
    modified = bytearray(original)
    struct.pack_into('<Q', modified, field, 0)
    path.with_suffix('.' + suffix).write_bytes(modified)
PY
    local suffix
    for suffix in unmapped empty-count; do
        if [[ -s "${probe%.bin}.$suffix" ]] &&
           ! _act_collected_glibc_within_floor "${probe%.bin}.$suffix" 2.34 2>/dev/null; then
            log_pass "Inconsistent ELF version metadata blocks collection ($suffix)"
        else
            log_fail "Expected an invalid version table to block collection ($suffix)"
        fi
    done
}

# An in-tree output shared with a concurrent same-host target (flagged by the
# orchestrator via DSR_NATIVE_OUTPUT_STAGE=1) is built in a private source
# copy, collected from that copy, and the copy is removed only afterwards.
test_output_stage_builds_and_collects_privately() {
    log_test "Output stage: shared in-tree output builds in a private source copy"
    reset_state
    MOCK_LANGUAGE="go"
    MOCK_BINARY_NAME="tool"
    MOCK_BUILD_CMD="go build -o tool ./cmd/tool"

    local result status=0 capture scp_args stage_root
    result=$(DSR_NATIVE_OUTPUT_STAGE=1 act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" 2>/dev/null) || status=$?
    capture=$(get_ssh_capture)
    scp_args=$(get_scp_args)
    stage_root=$(grep -o "/var/tmp/dsr-build-tool-darwin-arm64-[0-9a-f]*" <<< "$capture" | head -1)

    if [[ $status -eq 0 && -n "$stage_root" && \
          "$capture" == *"mkdir '$stage_root' '$stage_root/source'; cp -R '/local/path/tool/.' '$stage_root/source/'"* && \
          "$capture" == *"cd '$stage_root/source'; "*"go build -o tool ./cmd/tool"* && \
          "$scp_args" == *":$stage_root/source/tool "* ]] && \
       [[ "$(grep '^CMD:' "$SSH_ARGS_FILE" | tail -1)" == "CMD:rm -rf '$stage_root'" ]] && \
       jq -e '.status == "success"' <<< "$result" >/dev/null; then
        log_pass "Private copy built, collected from, then removed"
    else
        log_fail "Output stage misbehaved: status=$status scp=$scp_args capture=$capture result=$result"
    fi

    reset_state
    MOCK_LANGUAGE="go"
    MOCK_BINARY_NAME="tool"
    MOCK_BUILD_CMD="go build -o tool ./cmd/tool"
    act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" >/dev/null 2>&1
    capture=$(get_ssh_capture)
    reset_state
    MOCK_LANGUAGE="rust"
    MOCK_BINARY_NAME="tool"
    MOCK_BUILD_CMD="cargo build --release"
    DSR_NATIVE_OUTPUT_STAGE=1 act_run_native_build "tool" "darwin/arm64" "v1.0.0" "run1" >/dev/null 2>&1
    if [[ "$capture" != *"dsr-build-tool"* && "$capture" == *"cd '/local/path/tool'"* && \
          "$(get_ssh_capture)" != *"/var/tmp/dsr-build-tool-"* ]]; then
        log_pass "No stage without a detected collision, and never for Rust"
    else
        log_fail "Output stage applied where it should not be"
    fi
}

# A strict (release-contract) Linux Rust build once skipped the glibc floor
# entirely, so focr v0.9.1 first shipped needing GLIBC_2.39 despite a
# documented 2.17 floor. Strict builds must stage the zigbuild shim OUTSIDE
# the byte-verified snapshot and hold the collected bytes to the floor.
_run_strict_linux_rust_build() {
    local platform="$1"
    host_health_is_ready() { [[ "$1" == "ts1" ]]; }
    act_run_native_build \
        "tool" "$platform" "v1.0.0" "run1" \
        "/remote/.dsr-release-snapshots/tool-run/source" \
        "1111111111111111111111111111111111111111" "v1.0.0" "ts1"
}

test_strict_rust_linux_glibc_floor_shim_outside_snapshot() {
    log_test "Strict Rust linux: configured glibc floor stages the shim beside the snapshot"
    reset_state
    MOCK_LANGUAGE="rust"
    MOCK_BINARY_NAME="tool"
    MOCK_BUILD_CMD="cargo build --locked --release --bin tool"
    MOCK_GLIBC_FLOOR="2.17"
    MOCK_ARTIFACT_KIND="elf-arm64"
    MOCK_PLATFORM_ENV="CARGO_BUILD_TARGET=aarch64-unknown-linux-gnu"
    MOCK_SSH_STREAM_FILE="$MOCK_DIR/strict-glibc-ok"
    write_mock_artifact "$MOCK_SSH_STREAM_FILE" GLIBC_2.17 GLIBC_2.2.5

    local result status=0 cmd shim_dir
    result=$(_run_strict_linux_rust_build linux/arm64 2>/dev/null) || status=$?
    cmd=$(get_ssh_capture)
    shim_dir="/remote/.dsr-release-snapshots/tool-run/.dsr-bin-linux-arm64"

    if [[ $status -eq 0 && "$cmd" == *"DSR_ZIG_SHIM_EOF"* && \
          "$cmd" == *"cat > '$shim_dir/cargo'"* && \
          "$cmd" == *"export PATH='$shim_dir':\"\$PATH\""* && \
          "$cmd" == *'export "DSR_ZIG_TARGET=aarch64-unknown-linux-gnu.2.17"'* && \
          "$cmd" != *"/source/.dsr-bin"* ]] && \
       jq -e '.status == "success" and
              .build_influence_env.DSR_ZIG_TARGET == "aarch64-unknown-linux-gnu.2.17" and
              .build_influence_env.DSR_LINUX_GLIBC_FLOOR == "2.17"' <<< "$result" >/dev/null; then
        log_pass "Strict build routes cargo build through zigbuild at the 2.17 floor and records it"
    else
        log_fail "Strict glibc floor shim missing or misplaced: status=$status result=$result cmd=$cmd"
    fi
}

test_strict_rust_linux_glibc_floor_rejects_newer_glibc() {
    log_test "Strict Rust linux: a collected binary above the floor fails the target"
    reset_state
    MOCK_LANGUAGE="rust"
    MOCK_BINARY_NAME="tool"
    MOCK_BUILD_CMD="cargo build --locked --release --bin tool"
    MOCK_GLIBC_FLOOR="2.17"
    MOCK_ARTIFACT_KIND="elf-amd64"
    MOCK_PLATFORM_ENV="CARGO_BUILD_TARGET=x86_64-unknown-linux-gnu"
    MOCK_SSH_STREAM_FILE="$MOCK_DIR/strict-glibc-too-new"
    write_mock_artifact "$MOCK_SSH_STREAM_FILE" GLIBC_2.17 GLIBC_2.39

    local result status=0 errors
    errors=$(
        _log_error() { printf '%s\n' "$*" >&2; }
        _run_strict_linux_rust_build linux/amd64 2>&1 >/dev/null
    ) || true
    result=$(_run_strict_linux_rust_build linux/amd64 2>/dev/null) || status=$?

    if [[ $status -eq 7 ]] && \
       jq -e '.status == "failed" and .artifact_paths == [] and .collected_sha256 == null' \
           <<< "$result" >/dev/null && \
       [[ "$errors" == *"needs GLIBC_2.39, above the glibc floor 2.17"* ]]; then
        log_pass "GLIBC_2.39 binary refused under a 2.17 floor with an actionable error"
    else
        log_fail "Strict build accepted a binary above its glibc floor: status=$status result=$result errors=$errors"
    fi
}

test_strict_rust_linux_glibc_floor_ignores_incidental_tokens() {
    log_test "Strict Rust linux: incidental words cannot admit an incompatible ELF"
    local command requirement result status capture index=0
    local -a commands=(
        'cargo build --locked --release -p xwindow'
        'cargo build --locked --release --features=zigbuild'
        'printf "%s\n" "cross build"; cargo build --locked --release'
        'cargo build --locked --release # cargo zigbuild is a comment'
    )
    for command in "${commands[@]}"; do
        ((index+=1))
        for requirement in 2.17 2.39; do
            reset_state
            MOCK_LANGUAGE=rust
            MOCK_BINARY_NAME=tool
            MOCK_BUILD_CMD="$command"
            MOCK_ARTIFACT_KIND=elf-amd64
            MOCK_PLATFORM_ENV='CARGO_BUILD_TARGET=x86_64-unknown-linux-gnu'
            MOCK_SSH_STREAM_FILE="$MOCK_DIR/glibc-routing-$index-$requirement"
            write_mock_artifact "$MOCK_SSH_STREAM_FILE" "GLIBC_$requirement"
            status=0
            result=$(_run_strict_linux_rust_build linux/amd64 2>/dev/null) || status=$?
            capture=$(get_ssh_capture)
            if [[ "$capture" == *'export "DSR_ZIG_TARGET=x86_64-unknown-linux-gnu.2.28"'* &&
                  "$capture" == *"DSR_ZIG_SHIM_EOF"* ]] &&
               jq -e '.build_influence_env.DSR_LINUX_GLIBC_FLOOR == "2.28"' \
                   <<< "$result" >/dev/null; then
                log_pass "Incidental command $index receives the default compiler route for GLIBC_$requirement"
            else
                log_fail "Incidental command $index lost the default route: status=$status result=$result"
            fi
            if [[ "$requirement" == 2.17 && "$status" -eq 0 ]] &&
               jq -e '.status == "success" and (.artifact_paths | length) == 1' <<< "$result" >/dev/null; then
                log_pass "Incidental command $index retains compatible output"
            elif [[ "$requirement" == 2.39 && "$status" -eq 7 ]] &&
                 jq -e '.status == "failed" and .artifact_paths == [] and .collected_sha256 == null' \
                     <<< "$result" >/dev/null; then
                log_pass "Incidental command $index withholds output above the default ceiling"
            else
                log_fail "Incidental command $index admitted the wrong output: requirement=$requirement status=$status result=$result"
            fi
        done
    done
}

test_strict_explicit_zig_dispatch_and_output_ceiling() {
    log_test "Strict explicit Zig: coordinator stages verified dispatch and preserves the output ceiling"
    local platform triple suffix requirement result status cmd shim_dir
    for platform in linux/amd64 linux/arm64; do
        triple=$(_act_default_rust_target_triple "$platform")
        for requirement in 2.17 2.39; do
            reset_state
            MOCK_LANGUAGE=rust
            MOCK_BINARY_NAME=tool
            MOCK_BUILD_CMD="cargo +selected --quiet zigbuild --locked --release --target=$triple.2.17"
            MOCK_GLIBC_FLOOR=2.28
            MOCK_ARTIFACT_KIND="elf-${platform#linux/}"
            MOCK_PLATFORM_ENV="CARGO_BUILD_TARGET=$triple"
            suffix="${platform//\//-}-$requirement"
            MOCK_SSH_STREAM_FILE="$MOCK_DIR/explicit-zig-$suffix"
            write_mock_artifact "$MOCK_SSH_STREAM_FILE" "GLIBC_$requirement"
            status=0
            result=$(_run_strict_linux_rust_build "$platform" 2>/dev/null) || status=$?
            cmd=$(get_ssh_capture)
            shim_dir="/remote/.dsr-release-snapshots/tool-run/.dsr-bin-${platform//\//-}"
            if [[ "$cmd" == *"cat > '$shim_dir/cargo'"* &&
                  "$cmd" == *"export PATH='$shim_dir':\"\$PATH\""* &&
                  "$cmd" == *"DSR_ZIG_TARGET=$triple.2.17"* &&
                  "$cmd" == *"$MOCK_BUILD_CMD"* ]] &&
               jq -e --arg triple "$triple" '
                   .target_triple == $triple and
                   .build_influence_env.CARGO_BUILD_TARGET == $triple and
                   .build_influence_env.DSR_ZIG_TARGET == ($triple + ".2.17") and
                   .build_influence_env.DSR_LINUX_GLIBC_FLOOR == "2.17"' <<< "$result" >/dev/null; then
                log_pass "$platform explicit command retains its floor and receives the staged dispatcher"
            else
                log_fail "$platform explicit dispatcher missing or changed selectors: status=$status result=$result"
            fi
            if [[ "$requirement" == 2.17 && "$status" -eq 0 ]] &&
               jq -e '.status == "success" and (.artifact_paths | length) == 1' <<< "$result" >/dev/null; then
                log_pass "$platform lower requested ABI is admitted under the configured 2.28 ceiling"
            elif [[ "$requirement" == 2.39 && "$status" -eq 7 ]] &&
                 jq -e '.status == "failed" and .artifact_paths == [] and .collected_sha256 == null' \
                    <<< "$result" >/dev/null; then
                log_pass "$platform explicit request cannot authorize output above the configured 2.28 ceiling"
            else
                log_fail "$platform explicit Zig output ceiling failed: requirement=$requirement status=$status result=$result"
            fi
        done
    done
}

test_rust_linux_glibc_floor_enforced_for_owned_toolchain() {
    log_test "Rust linux: an explicit floor is enforced even when build_cmd owns zigbuild"
    reset_state
    MOCK_LANGUAGE="rust"
    MOCK_BINARY_NAME="mytool"
    MOCK_BUILD_CMD="cargo zigbuild --release --target x86_64-unknown-linux-gnu"
    MOCK_ARTIFACT_KIND="elf-amd64"

    # Return a binary from scp that imports a too-new glibc version.
    local status_explicit=0 status_default=0 cmd
    (
        act_get_native_host() { echo ts1; }
        scp() {
            local target="${!#}"
            mkdir -p "$(dirname "$target")"
            write_mock_artifact "$target" GLIBC_2.39
        }
        MOCK_GLIBC_FLOOR="2.28"
        act_run_native_build "tool" "linux/amd64" "v1.0.0" "run1" >/dev/null 2>&1
    ) || status_explicit=$?
    cmd=$(get_ssh_capture)
    reset_state
    MOCK_LANGUAGE="rust"
    MOCK_BINARY_NAME="mytool"
    MOCK_BUILD_CMD="cargo zigbuild --release --target x86_64-unknown-linux-gnu"
    MOCK_ARTIFACT_KIND="elf-amd64"
    (
        act_get_native_host() { echo ts1; }
        scp() {
            local target="${!#}"
            mkdir -p "$(dirname "$target")"
            write_mock_artifact "$target" GLIBC_2.39
        }
        act_run_native_build "tool" "linux/amd64" "v1.0.0" "run1" >/dev/null 2>&1
    ) || status_default=$?

    if [[ $status_explicit -eq 7 && $status_default -eq 0 && "$cmd" != *"DSR_ZIG_SHIM_EOF"* ]]; then
        log_pass "Owned toolchain: no shim, explicit floor enforced, unconfigured default not imposed"
    else
        log_fail "Owned-toolchain floor handling wrong: explicit=$status_explicit default=$status_default"
    fi
}

test_windows_strict_cargo_metadata_command() {
    log_test "Strict Cargo metadata: Windows uses the selected build command and locked offline closure"
    reset_state

    local command_file="$MOCK_DIR/windows_metadata_command.txt"
    local status=0 command_b64
    command_b64=$(printf '%s' 'cargo +selected build --release --target x86_64-pc-windows-msvc' | base64 | tr -d '\r\n')
    (
        _act_is_windows_host() { return 0; }
        _act_ssh_exec() {
            printf '%s\n' "$(_test_decode_remote_command "$2")" >> "$command_file"
            printf '%s\n' 'C:\build\source'
            printf '%s\n' '{"workspace_root":"C:\\\\build\\\\source","packages":[{"manifest_path":"C:\\\\build\\\\source\\\\Cargo.toml","source":null}]}'
        }
        _act_validate_strict_cargo_source_closure \
            "wlap" "C:/build/source" '[]' \
            'cargo +selected build --release --target x86_64-pc-windows-msvc' >/dev/null
    ) 2>/dev/null || status=$?

    if [[ $status -eq 0 ]] && \
       grep -Fq 'Invoke-DsrCargoCache -Operation verify -First $dsrSeedHome' "$command_file" && \
       grep -Fq 'Invoke-DsrCargoCache -Operation snapshot -First $dsrSeedHome -Second $dsrStrictHome -Lockfile $dsrLockfile' "$command_file" && \
       grep -Fq 'Invoke-DsrCargoCache -Operation snapshot -First $dsrAmbient -Second $dsrStrictHome -Lockfile $dsrLockfile' "$command_file" && \
       grep -Fq 'Invoke-DsrCargoCache -Operation snapshot -First $dsrStrictHome -Second $dsrSeedHome -Lockfile $dsrLockfile' "$command_file" && \
       grep -Fq 'Open-DsrCacheEntry $dsrLockfile' "$command_file" && \
       grep -Fq 'Assert-DsrCargoHome -Path $dsrStrictHome' "$command_file" && \
       grep -Fq 'New-DsrCargoContext -BuildCommand' "$command_file" && \
       grep -Fq "$command_b64" "$command_file" && \
       grep -Fq 'Invoke-DsrCargoContext -Context $dsrContext -Operation Metadata' "$command_file" && \
       grep -Fq 'Write-DsrCargoContextReceipt -Context $dsrContext' "$command_file" && \
       ! grep -Fq 'New-Item -ItemType Junction' "$command_file" && \
       ! grep -Fq 'physical_source_root=' "$command_file" && \
       grep -Fq ' metadata --locked --offline --all-features --format-version 1' \
            "$command_file"; then
        log_pass "Windows strict metadata command is locked and offline"
    else
        log_fail "Windows strict metadata command was not constructed safely"
    fi
}

# ============================================================================
# Run All Tests
# ============================================================================

test_windows_split_target_and_collection() {
    log_test "Windows split storage preserves source binding and initializes collection"
    local result status=0
    result=$(
        source "$SRC_DIR/config.sh"
        config_windows_storage_json() {
            printf '%s' '{"drive":"R","source_drive":"C","server":"192.0.2.1","export":"/owned/builds","source_budget_bytes":2147483648,"source_reserve_bytes":8589934592,"target_min_free_bytes":21474836480}'
        }
        reset_state
        local canonical='C:/owned/run/.cargo-target-windows-amd64' target command
        target=$(_act_windows_short_target_directory mock-windows "$canonical" \
            12345678-1234-4234-8234-123456789abc windows/amd64) || exit 1
        [[ "$target" == R:/d/t/12345678-1234-4234-8234-123456789abc/amd64 ]] || exit 2
        command=$(get_ssh_cmd)
        [[ "$command" == *"\$root='R:/'"* && "$command" == *"'$canonical'"* &&
           "$command" == *"Build scratch is not a plain directory"* ]] || exit 3
        MOCK_SSH_STREAM_FILE="$MOCK_DIR/split-stream-input"
        MOCK_ARTIFACT_KIND=pe-amd64 write_mock_artifact "$MOCK_SSH_STREAM_FILE"
        _act_stream_remote_windows_file mock-windows "$target/tool.exe" > "$MOCK_DIR/split-stream-output" || exit 4
        cmp "$MOCK_SSH_STREAM_FILE" "$MOCK_DIR/split-stream-output" || exit 5
        command=$(get_raw_ssh_args)
        [[ "$command" == *"DSR NFS mapping identity mismatch"* &&
           "$command" == *"File]::OpenRead"* && "$command" == *'-o fileaccess=777'* ]] || exit 6
        printf 'split-target-and-binary-collection-pass'
    ) || status=$?
    if [[ $status -eq 0 && "$result" == split-target-and-binary-collection-pass ]]; then
        log_pass "Mapped output retains canonical source marker and binary-safe initialized collection"
    else
        log_fail "Split target/collection: status=$status result=$result"
    fi
}

test_windows_split_source_budget() {
    log_test "Windows source admission charges retained archives and sibling allocations"
    local mode result status script expected program
    if ! command -v pwsh >/dev/null; then log_fail "PowerShell required for source admission tests"; return; fi
    script=$(
        _act_windows_storage_config() {
            printf '%s' '{"source_drive":"C","source_budget_bytes":2147483648,"source_reserve_bytes":8589934592}'
        }
        _act_windows_source_budget_script fixture C:/owned/run 400000000 20000
    )
    for mode in valid sibling_overflow low_source; do
        status=0
        expected=ADMITTED
        [[ "$mode" == valid ]] || expected='Source archives and sibling allocation exceed split-storage admission'
        program=$(
            {
                printf "\$ErrorActionPreference='Stop'; \$mode='%s';\n" "$mode"
                cat <<'POWERSHELL'
function Test-Path { return ($mode -eq 'sibling_overflow') }
function Get-ChildItem { return [pscustomobject]@{Attributes=0;PSIsContainer=$false;Length=1500000000} }
function Get-CimInstance { $free=if($mode -eq 'low_source'){8800000000}else{12GB}; return [pscustomobject]@{FreeSpace=$free} }
try {
POWERSHELL
                printf '%s\n' "$script"
                printf '%s\n\n' 'Write-Output ADMITTED } catch { Write-Output $_.Exception.Message }'
            }
        ) || return 1
        result=$(pwsh -NoLogo -NoProfile -NonInteractive -Command "$program") || status=$?
        result=$(printf '%s' "$result" | tr -d '\r')
        if [[ $status -eq 0 && "$result" == "$expected" ]]; then
            log_pass "Source allocation $mode causal branch"
        else
            log_fail "Source allocation $mode: status=$status result=$result expected=$expected"
        fi
    done
}

test_windows_private_cache_collection() {
    log_test "Windows private caches bind seed/final receipts and gate collection"
    local mode boundary result status command
    for mode in ordinary strict; do
        for boundary in admitted prepare_failure final_failure; do
            reset_state
            MOCK_LANGUAGE=rust
            MOCK_BUILD_CMD='cargo build --release'
            MOCK_LOCAL_PATH='C:/Users/dsr/projects/tool'
            MOCK_SSH_STREAM_FILE="$MOCK_DIR/cache-windows-artifact"
            MOCK_ARTIFACT_KIND=pe-amd64 write_mock_artifact "$MOCK_SSH_STREAM_FILE"
            status=0
            result=$(
                if [[ "$boundary" == prepare_failure ]]; then
                    _act_prepare_windows_private_cargo_home() { return 7; }
                    _act_prepare_windows_nonstrict_cargo_home() { return 7; }
                elif [[ "$boundary" == final_failure ]]; then
                    _act_finish_windows_private_cargo_home() { return 7; }
                fi
                if [[ "$mode" == strict ]]; then
                    act_run_native_build tool windows/amd64 v1.0.0 \
                        12345678-1234-4234-8234-123456789abc C:/build/cache-run/source
                else
                    act_run_native_build tool windows/amd64 v1.0.0 cache-windows
                fi
            ) 2>/dev/null || status=$?
            command=$(get_ssh_cmd)
            if [[ "$boundary" == admitted ]] && [[ "$status" -eq 0 ]] &&
               [[ "$command" != *'New-Item -ItemType Junction'* ]] &&
               jq -e --arg mode "$mode" --argjson sources "$(_test_native_dependency_sources)" '
                   .status == "success" and .cargo_isolation.cache_reuse == [] and
                   .cargo_isolation.dependency_cache.mode == "private-copy" and
                   .cargo_isolation.dependency_cache.seed.mode == "private-copy" and
                   .cargo_isolation.dependency_cache.final.mode == "inventory" and
                   .cargo_isolation.dependency_cache.seed.cargo_home == .cargo_isolation.cargo_home and
                   .cargo_isolation.dependency_cache.final.cargo_home == .cargo_isolation.cargo_home and
                   .cargo_isolation.dependency_cache.seed.file_count == 2 and
                   (.cargo_isolation.dependency_cache.final | has("selection") | not) and
                   (if $mode == "strict" then
                       .cargo_isolation.dependency_cache.seed.selection.kind == "cargo-lock-downloads" and
                       .cargo_isolation.dependency_cache.seed.selection.lockfile_sha256 == $sources.authentication.lockfile_sha256
                    else (.cargo_isolation.dependency_cache.seed | has("selection") | not) end)' <<< "$result" >/dev/null; then
                log_pass "$mode Windows build preserves private dependency cache authority"
            elif [[ "$boundary" != admitted && "$status" -ne 0 ]] &&
                 jq -e '.status != "success" and ((.artifact_path // "") == "") and
                     (.cargo_isolation.dependency_cache.final == null)' <<< "$result" >/dev/null; then
                if [[ "$boundary" != prepare_failure || "$command" != *'$process=[Diagnostics.Process]::Start($psi)'* ]]; then
                    log_pass "$mode Windows $boundary refuses artifact collection"
                else
                    log_fail "$mode Windows ran a compiler after cache preparation failed"
                fi
            else
                log_fail "$mode Windows $boundary did not enforce private cache custody: status=$status result=$result"
            fi
        done
    done
}

main() {
    if [[ "${1:-}" == --phase-cancellation-only ]]; then
        test_native_phase_cancellation "${2:-}" "${3:-}"
        printf 'Native phase cancellation tests: passed=%s failed=%s fixtures=%s\n' "$PASS_COUNT" "$FAIL_COUNT" "$MOCK_DIR"
        [[ "$FAIL_COUNT" -eq 0 ]]
        return $?
    fi
    if [[ "${1:-}" == --unix-native-env-only ]]; then
        test_unix_rust_sdk_environment
        printf 'Unix native environment tests: passed=%s failed=%s fixtures=%s\n' "$PASS_COUNT" "$FAIL_COUNT" "$MOCK_DIR"
        [[ "$FAIL_COUNT" -eq 0 ]]
        return $?
    fi
    if [[ "${1:-}" == --rch-managed-env-only ]]; then
        test_unix_rust_sdk_environment
        test_windows_rust_sdk_environment
        printf 'Managed Cargo environment tests: passed=%s failed=%s fixtures=%s\n' "$PASS_COUNT" "$FAIL_COUNT" "$MOCK_DIR"
        [[ "$FAIL_COUNT" -eq 0 ]]
        return $?
    fi
    if [[ "${1:-}" == --glibc-routing-only ]]; then
        test_rust_linux_glibc_floor_command_positions
        test_strict_rust_linux_glibc_floor_ignores_incidental_tokens
        printf 'Native glibc routing tests: passed=%s failed=%s fixtures=%s\n' "$PASS_COUNT" "$FAIL_COUNT" "$MOCK_DIR"
        [[ "$FAIL_COUNT" -eq 0 ]]
        return $?
    fi
    if [[ "${1:-}" == --zig-dispatch-only ]]; then
        test_glibc_version_helpers
        test_rust_linux_glibc_floor_shim_injected
        test_rust_linux_glibc_floor_command_positions
        test_rust_linux_glibc_floor_native_opt_out
        test_rust_linux_glibc_floor_skips_musl
        test_strict_rust_linux_glibc_floor_shim_outside_snapshot
        test_strict_rust_linux_glibc_floor_rejects_newer_glibc
        test_strict_rust_linux_glibc_floor_ignores_incidental_tokens
        test_strict_explicit_zig_dispatch_and_output_ceiling
        test_rust_linux_glibc_floor_enforced_for_owned_toolchain
        printf 'Native Zig dispatch tests: passed=%s failed=%s fixtures=%s\n' "$PASS_COUNT" "$FAIL_COUNT" "$MOCK_DIR"
        [[ "$FAIL_COUNT" -eq 0 ]]
        return $?
    fi
    if [[ "${1:-}" == --env-precedence-only ]]; then
        test_build_env_precedence || return $?
        printf 'Build environment precedence tests: passed=%s failed=%s fixtures=%s\n' "$PASS_COUNT" "$FAIL_COUNT" "$MOCK_DIR"
        [[ "$FAIL_COUNT" -eq 0 ]]
        return $?
    fi
    if [[ "${1:-}" == --failure-evidence-only ]]; then
        test_native_failure_evidence
        printf 'Native failure evidence tests: passed=%s failed=%s fixtures=%s\n' "$PASS_COUNT" "$FAIL_COUNT" "$MOCK_DIR"
        [[ "$FAIL_COUNT" -eq 0 ]]
        return $?
    fi
    if [[ "${1:-}" == --windows-guard-only ]]; then
        test_windows_build_guard_transport_and_timeout_validation
        test_windows_rust_isolation_receipt_matches_command
        test_windows_rust_absolute_target_is_private
        printf 'Windows guard transport tests: passed=%s failed=%s fixtures=%s\n' "$PASS_COUNT" "$FAIL_COUNT" "$MOCK_DIR"
        [[ "$FAIL_COUNT" -eq 0 ]]
        return $?
    fi
    if [[ "${1:-}" == --typed-companion-preflight-only ]]; then
        test_typed_additional_artifact_preflight
        printf 'Typed companion preflight tests: passed=%s failed=%s fixtures=%s\n' "$PASS_COUNT" "$FAIL_COUNT" "$MOCK_DIR"
        [[ "$FAIL_COUNT" -eq 0 ]]
        return $?
    fi
    if [[ "${1:-}" == --variant-companions-only ]]; then
        test_native_variant_companion_collection
        printf 'Native variant companion tests: passed=%s failed=%s fixtures=%s\n' "$PASS_COUNT" "$FAIL_COUNT" "$MOCK_DIR"
        [[ "$FAIL_COUNT" -eq 0 ]]
        return $?
    fi
    if [[ "${1:-}" == --typed-companion-manifests-only ]]; then
        test_typed_additional_artifact_collection true
        test_typed_additional_artifact_manifests
        printf 'Typed companion manifest tests: passed=%s failed=%s fixtures=%s\n' "$PASS_COUNT" "$FAIL_COUNT" "$MOCK_DIR"
        [[ "$FAIL_COUNT" -eq 0 ]]
        return $?
    fi
    if [[ "${1:-}" == --typed-companions-only ]]; then
        test_windows_literal_artifact_paths
        test_windows_literal_companion_collection
        test_typed_additional_artifact_preflight
        test_typed_additional_artifact_collection
        test_native_variant_companion_collection
        test_typed_additional_artifact_manifests
        printf 'Typed companion tests: passed=%s failed=%s fixtures=%s\n' "$PASS_COUNT" "$FAIL_COUNT" "$MOCK_DIR"
        [[ "$FAIL_COUNT" -eq 0 ]]
        return $?
    fi
    if [[ "${1:-}" == --literal-companions-only ]]; then
        test_windows_literal_artifact_paths
        test_windows_literal_companion_collection
        printf 'Literal companion tests: passed=%s failed=%s fixtures=%s\n' "$PASS_COUNT" "$FAIL_COUNT" "$MOCK_DIR"
        [[ "$FAIL_COUNT" -eq 0 ]]
        return $?
    fi
    if [[ "${1:-}" == --native-guard-integration-only ]]; then
        test_unix_cd_command
        test_unix_strict_rust_forces_out_of_snapshot_target_dir
        test_windows_build_guard_transport_and_timeout_validation
        printf 'Native guard integration tests: passed=%s failed=%s fixtures=%s\n' "$PASS_COUNT" "$FAIL_COUNT" "$MOCK_DIR"
        [[ "$FAIL_COUNT" -eq 0 ]]
        return $?
    fi
    if [[ $# -eq 0 ]]; then
        if test_native_host_health_admission; then
            log_pass "Native host admission preserves healthy boundaries and refuses before source writes"
        else
            log_fail "Native host admission regression cases failed"
        fi
        if test_native_host_capability_admission; then
            log_pass "Native capability routing admits the required toolchain before transport"
        else
            log_fail "Native capability routing regression cases failed"
        fi
        if test_native_writable_path_admission; then
            log_pass "Native staging and builds admit their actual writable paths"
        else
            log_fail "Native writable-path regression cases failed"
        fi
    fi
    if [[ "${1:-}" == --go-targets-only ]]; then
        test_go_derives_build_target
        test_go_target_platform_override
        test_go_armv7_target_alias
        test_go_armv7_native_launch
        test_go_rejects_conflicting_targets
        test_go_native_launch_overrides_ambient_target
        printf 'Go target tests: passed=%s failed=%s fixtures=%s\n' "$PASS_COUNT" "$FAIL_COUNT" "$MOCK_DIR"
        [[ "$FAIL_COUNT" -eq 0 ]]
        return $?
    fi
    if [[ "${1:-}" == --ordinary-rust-outputs-only ]]; then
        test_unix_rust_singleton_rejects_stale_outputs
        test_unix_rust_keeps_configured_cargo_path_env
        test_windows_rust_isolation_receipt_matches_command
        test_windows_rust_absolute_target_is_private
        test_scp_rust_artifact_path
        test_scp_rust_artifact_path_with_absolute_cargo_target_dir
        test_scp_rust_artifact_path_with_relative_cargo_target_dir
        test_scp_rust_artifact_path_with_cargo_build_target
        test_scp_rust_artifact_path_with_custom_profile
        printf 'Ordinary Rust output tests: passed=%s failed=%s fixtures=%s\n' "$PASS_COUNT" "$FAIL_COUNT" "$MOCK_DIR"
        [[ "$FAIL_COUNT" -eq 0 ]]
        return $?
    fi
    if [[ "${1:-}" == --collection-retry-only ]]; then
        test_strict_collector_keeps_symlink_victim_unchanged
        test_strict_collector_rejects_partial_producer_failure
        test_strict_collection_loop_streams_every_remote_artifact
        test_strict_windows_bare_name_retry_uses_fresh_destination
        printf 'Native collection retry tests: passed=%s failed=%s fixtures=%s\n' "$PASS_COUNT" "$FAIL_COUNT" "$MOCK_DIR"
        [[ "$FAIL_COUNT" -eq 0 ]]
        return $?
    fi
    if [[ "${1:-}" == --dependency-sources-only ]]; then
        test_unix_strict_rust_forces_out_of_snapshot_target_dir
        test_windows_strict_rust_forces_out_of_snapshot_target_dir
        test_unix_strict_dependency_sources_authority
        test_windows_strict_dependency_sources_authority
        test_windows_strict_toolchain_authority
        test_unix_strict_dependency_sources_final_gate
        test_windows_strict_dependency_sources_final_gate
        test_unix_strict_dependency_source_transport_size
        test_windows_strict_validation_failure_stops_build
        test_windows_strict_cargo_metadata_command
        test_windows_private_cache_collection
        printf 'Native source authority tests: passed=%s failed=%s fixtures=%s\n' "$PASS_COUNT" "$FAIL_COUNT" "$MOCK_DIR"
        [[ "$FAIL_COUNT" -eq 0 ]]
        return $?
    fi
    if [[ "${1:-}" == --windows-storage-only ]]; then
        test_windows_split_target_and_collection
        test_windows_split_source_budget
        test_windows_cache_junction_identity
        printf 'Windows storage tests: passed=%s failed=%s fixtures=%s\n' "$PASS_COUNT" "$FAIL_COUNT" "$MOCK_DIR"
        [[ "$FAIL_COUNT" -eq 0 ]]
        return $?
    fi
    if [[ "${1:-}" == --profile-env-only ]]; then
        test_frankenterm_profile_override_rejection
        test_profile_overrides_preserve_ordinary_and_other_tools
        printf 'Profile environment tests: passed=%s failed=%s fixtures=%s\n' "$PASS_COUNT" "$FAIL_COUNT" "$MOCK_DIR"
        [[ "$FAIL_COUNT" -eq 0 ]]
        return $?
    fi
    if [[ "${1:-}" == --sdk-env-only ]]; then
        test_rust_build_influence_name_xwin_boundaries
        test_unix_rust_sdk_environment
        test_windows_rust_sdk_environment
        test_unix_strict_rust_forces_out_of_snapshot_target_dir
        test_unix_strict_rust_executes_xwin_sanitizer_before_exports
        test_windows_strict_rust_forces_out_of_snapshot_target_dir
        test_windows_rust_isolation_receipt_matches_command
        test_strict_native_source_binding
        printf 'SDK environment tests: passed=%s failed=%s fixtures=%s\n' "$PASS_COUNT" "$FAIL_COUNT" "$MOCK_DIR"
        [[ "$FAIL_COUNT" -eq 0 ]]
        return $?
    fi
    if [[ "${1:-}" == --windows-family-only ]]; then
        test_rust_build_influence_name_xwin_boundaries
        test_frankenterm_windows_archive_manifest
        printf 'Windows family parser tests: passed=%s failed=%s fixtures=%s\n' "$PASS_COUNT" "$FAIL_COUNT" "$MOCK_DIR"
        [[ "$FAIL_COUNT" -eq 0 ]]
        return $?
    fi
    echo "================================================================"
    echo "  act_runner.sh Native Build Unit Tests"
    echo "================================================================"

    # Unix command construction
    test_unix_cd_command
    test_unix_env_export_syntax
    test_unix_rust_unsets_ambient_cargo_path_env
    test_unix_rust_isolation_guards_ram_backed_root
    test_unix_rust_isolation_honors_host_build_root
    test_unix_rust_isolation_rejects_invalid_host_build_root
    test_unix_rust_keeps_configured_cargo_path_env
    test_unix_rust_singleton_rejects_stale_outputs
    test_unix_rust_isolation_executes_outside_operator_config
    test_windows_rust_isolation_receipt_matches_command
    test_windows_rust_absolute_target_is_private
    test_frankenterm_profile_override_rejection
    test_profile_overrides_preserve_ordinary_and_other_tools
    test_rust_build_influence_name_xwin_boundaries
    test_unix_rust_sdk_environment
    test_windows_rust_sdk_environment
    test_frankenterm_windows_archive_manifest
    test_unix_strict_rust_forces_out_of_snapshot_target_dir
    test_unix_strict_rust_executes_xwin_sanitizer_before_exports
    test_windows_strict_rust_forces_out_of_snapshot_target_dir
    test_strict_native_source_binding
    test_unix_strict_validation_failure_stops_build
    test_unix_strict_dependency_sources_authority
    test_windows_strict_dependency_sources_authority
    test_windows_strict_toolchain_authority
    test_unix_strict_dependency_sources_final_gate
    test_windows_strict_dependency_sources_final_gate
    test_unix_strict_dependency_source_transport_size
    test_windows_strict_validation_failure_stops_build
    test_strict_collector_keeps_symlink_victim_unchanged
    test_strict_collector_rejects_partial_producer_failure
    test_strict_collection_loop_streams_every_remote_artifact
    test_strict_windows_bare_name_retry_uses_fresh_destination
    test_unix_chained_with_and
    test_unix_host_path_override
    test_unix_fallback_to_local_path

    # Windows command construction
    test_windows_build_guard_transport_and_timeout_validation
    test_windows_cd_command
    test_windows_env_set_syntax
    test_windows_slash_conversion
    test_windows_rsync_path_conversion
    test_windows_rsync_probe_uses_where
    test_windows_sync_uses_cygdrive_remote_path
    test_sync_uses_gitignore_exclude_file_by_default
    test_sync_can_disable_gitignore_exclude_file

    # Path handling
    test_path_with_spaces_unix
    test_path_with_single_quote

    # SCP commands
    test_scp_unix_artifact_path
    test_go_artifact_path_honors_gobin
    test_windows_literal_artifact_paths
    test_windows_literal_companion_collection
    test_typed_additional_artifact_preflight
    test_typed_additional_artifact_collection
    test_typed_additional_artifact_manifests
    test_native_variant_companion_collection
    test_scp_rust_artifact_path
    test_scp_rust_artifact_path_with_absolute_cargo_target_dir
    test_scp_rust_artifact_path_with_relative_cargo_target_dir
    test_scp_rust_artifact_path_with_cargo_build_target
    test_scp_rust_artifact_path_with_custom_profile
    test_scp_windows_exe_extension
    test_scp_windows_forward_slash_path

    # Host detection
    test_host_detection_darwin
    test_host_detection_windows
    test_host_detection_linux
    test_host_detection_unknown

    # Host selection (health/capacity-aware)
    test_host_resolution_literal_values
    test_host_selection_selector_wins
    test_host_selection_prefers_mapped_host
    test_host_selection_falls_back_to_mapping
    test_host_selection_can_be_disabled

    # Error handling
    test_ssh_failure_propagates
    test_ssh_failure_json_status
    test_ssh_timeout_returns_5
    test_ssh_timeout_json_status
    test_native_failure_evidence
    test_scp_failure_returns_7
    test_scp_failure_empty_artifact_path
    test_missing_config_returns_4
    test_unknown_platform_returns_4

    # Result JSON structure
    test_result_json_has_required_fields
    test_result_json_correct_platform
    test_result_json_method_native
    test_result_json_success_has_artifact
    test_windows_strict_cargo_metadata_command
    test_windows_split_target_and_collection
    test_windows_split_source_budget
    test_windows_private_cache_collection

    # Derived build identity, Windows path guard, glibc floor (issues #7/#8/#9)
    test_go_derives_build_target
    test_go_target_platform_override
    test_go_armv7_target_alias
    test_go_armv7_native_launch
    test_go_rejects_conflicting_targets
    test_go_native_launch_overrides_ambient_target
    test_build_env_precedence
    test_rust_derives_build_target_and_dsr_env
    test_rust_derive_build_target_opt_out
    test_windows_rejects_posix_source_root
    test_rust_linux_glibc_floor_shim_injected
    test_rust_linux_glibc_floor_command_positions
    test_rust_linux_glibc_floor_native_opt_out
    test_rust_linux_glibc_floor_skips_musl
    test_rust_linux_glibc_floor_skips_operator_linker
    test_collection_rejects_wrong_arch
    test_glibc_version_helpers
    test_output_stage_builds_and_collects_privately
    test_strict_rust_linux_glibc_floor_shim_outside_snapshot
    test_strict_rust_linux_glibc_floor_rejects_newer_glibc
    test_strict_rust_linux_glibc_floor_ignores_incidental_tokens
    test_strict_explicit_zig_dispatch_and_output_ceiling
    test_rust_linux_glibc_floor_enforced_for_owned_toolchain

    # Summary
    echo ""
    echo "================================================================"
    echo "  Summary"
    echo "================================================================"
    echo -e "  ${GREEN}Passed:${NC}  $PASS_COUNT"
    echo -e "  ${RED}Failed:${NC}  $FAIL_COUNT"

    # Cleanup
    if [[ "${DSR_TEST_KEEP_TEMP:-0}" != 1 ]]; then
        rm -rf "$MOCK_DIR"
    else
        printf 'Retained fixtures: %s\n' "$MOCK_DIR"
    fi

    if [[ $FAIL_COUNT -gt 0 ]]; then
        exit 1
    fi
    exit 0
}

main "$@"
