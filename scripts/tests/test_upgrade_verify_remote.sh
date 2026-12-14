#!/usr/bin/env bash
# dsr-uphs: exercise the real host-selected upgrade verifier and its bundled
# runner. Only SSH transport and an intentionally stalled Go module proxy are
# fixtures. Config parsing, source builds, updater execution, supervision and
# receipt aggregation are production code. This does not qualify native hosts.
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P) || exit 1
compiler=go
[[ ${1:-} != --bun-family-only ]] || compiler=bun
for dependency in bash jq yq python3 "$compiler"; do
    command -v "$dependency" >/dev/null || { printf 'SKIP: %s is required\n' "$dependency"; exit 0; }
done
if ! deadline=$(command -v timeout || command -v gtimeout); then
    printf 'SKIP: timeout or gtimeout is required\n'
    exit 0
fi
if [[ "$compiler" == go ]]; then
    go version >/dev/null 2>&1 || { printf 'SKIP: an executable Go compiler is required\n'; exit 0; }
else
    bun --version >/dev/null 2>&1 || { printf 'SKIP: an executable Bun compiler is required\n'; exit 0; }
fi
WORK=$(mktemp -d "${TMPDIR:-/tmp}/dsr-upgrade-hosts.XXXXXXXX") || exit 1
WORK=$(cd "$WORK" && pwd -P) || exit 1
printf 'Fixtures: %s\n' "$WORK"
proxy_pid=''
finish() {
    if [[ -n "$proxy_pid" ]]; then
        kill "$proxy_pid" 2>/dev/null || true
        wait "$proxy_pid" 2>/dev/null || true
    fi
    printf 'Retained fixtures: %s\n' "$WORK"
}
trap finish EXIT

checks=0 failures=0
check() {
    local label="$1"
    shift
    checks=$((checks + 1))
    if "$@"; then printf 'ok %s - %s\n' "$checks" "$label"
    else
        failures=$((failures + 1))
        printf 'FAIL %s - %s\n' "$checks" "$label" >&2
        [[ ! -f "${CASE:-}/stderr" ]] || tail -n 20 "$CASE/stderr" >&2
        [[ ! -f "${CASE:-}/stdout" ]] || head -c 3000 "$CASE/stdout" >&2
    fi
}
json_is() { jq -es "$1" "$CASE/stdout" >/dev/null 2>&1; }
report_is() { jq -es "length == 1 and (.[0] | $1)" "$CASE/stdout" >/dev/null 2>&1; }
no_execution() { [[ ! -s "$CASE/ssh.log" && ! -s "$CASE/updater.jsonl" ]]; }
updater_count() { [[ -f "$CASE/updater.jsonl" ]] && [[ $(wc -l < "$CASE/updater.jsonl") -eq "$1" ]]; }

case "$(uname -s)/$(uname -m)" in
    Linux/x86_64) PLATFORM=linux/amd64; WRONG_PLATFORM=linux/arm64 ;;
    Linux/aarch64|Linux/arm64) PLATFORM=linux/arm64; WRONG_PLATFORM=linux/amd64 ;;
    Darwin/x86_64) PLATFORM=darwin/amd64; WRONG_PLATFORM=darwin/arm64 ;;
    Darwin/arm64) PLATFORM=darwin/arm64; WRONG_PLATFORM=darwin/amd64 ;;
    *) printf 'SKIP: fixture needs a supported native Linux/macOS host\n'; exit 0 ;;
esac
OBSERVED_HOST=$(hostname) || exit 1
ORIGINAL_PATH=$PATH
mkdir -p "$WORK/config/repos.d" "$WORK/bin" "$WORK/transport" "$WORK/no-go" "$WORK/go-cache" "$WORK/go-modules" || exit 1
export DSR_CONFIG_DIR="$WORK/config" ACT_CONFIG_DIR="$WORK/config" ACT_REPOS_DIR="$WORK/config/repos.d"
export DSR_HOSTS_FILE="$WORK/config/hosts.yaml" DSR_REPOS_FILE="$WORK/config/repos.yaml"
export DSR_CONFIG_FILE="$WORK/config/config.yaml" DSR_STATE_DIR="$WORK/persistent-state" DSR_CACHE_DIR="$WORK/persistent-cache"
export GOCACHE="$WORK/go-cache" GOMODCACHE="$WORK/go-modules" CGO_ENABLED=0 GOTOOLCHAIN=local
export GOPROXY=off GOSUMDB=off GONOPROXY=none GOPRIVATE=''
export DSR_UPGRADE_HOST_TIMEOUT=30 DSR_BUILD_TIMEOUT=20 UPGRADE_VERIFY_TIMEOUT=10
export NO_COLOR=1
printf '{}\n' > "$DSR_CONFIG_FILE"
printf '{"tools":{}}\n' > "$DSR_REPOS_FILE"

# These characters must reach the executable as one literal argument. The
# fixture executable compares argv, and the test also checks the named file.
LITERAL="literal ; \$(touch '$WORK/argv-was-evaluated') & 'quoted value'"
export DSR_UPGRADE_FIXTURE_LITERAL="$LITERAL"

make_source() {
    local directory="$1" flavor="$2"
    mkdir -p "$directory/module/cmd/upgrader" || return 1
    cat > "$directory/module/go.mod" <<'EOF'
module example.invalid/upgrade-fixture

go 1.18
EOF
    printf 'package main\nconst buildFlavor = "%s"\n' "$flavor" > "$directory/module/cmd/upgrader/flavor.go"
    cat > "$directory/module/cmd/upgrader/main.go" <<'EOF'
package main

import (
    "encoding/json"
    "fmt"
    "os"
    "syscall"
    "time"
)

func main() {
    if len(os.Args) != 4 || os.Args[1] != "update" || os.Args[2] != "--check" || os.Args[3] != os.Getenv("DSR_UPGRADE_FIXTURE_LITERAL") {
        fmt.Fprintln(os.Stderr, "unexpected literal updater argv", os.Args[1:])
        os.Exit(64)
    }
    cwd, _ := os.Getwd()
    file, err := os.OpenFile(os.Getenv("DSR_UPGRADE_FIXTURE_LOG"), os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0600)
    if err != nil { fmt.Fprintln(os.Stderr, err); os.Exit(65) }
    err = json.NewEncoder(file).Encode(map[string]interface{}{"argv":os.Args[1:], "flavor":buildFlavor, "cwd":cwd, "pid":os.Getpid()})
    file.Close()
    if err != nil { os.Exit(66) }
    switch os.Getenv("DSR_UPGRADE_FIXTURE_MODE") {
    case "mismatch":
        fmt.Println("Latest version: 9.9.9\nUpdate available")
    case "asset-failure":
        fmt.Println("Latest version: 1.2.3\nUpdate available\nNo suitable release asset")
    case "hang":
        fmt.Println("Latest version: 1.2.3\nUpdate available")
        time.Sleep(30 * time.Second)
    case "interrupt":
        syscall.Kill(os.Getpid(), syscall.SIGINT)
        time.Sleep(30 * time.Second)
    default:
        fmt.Println("Latest version: 1.2.3\nUpdate available")
    }
}
EOF
}
if [[ "$compiler" == go ]]; then
    make_source "$WORK/local-source" local || exit 1
    make_source "$WORK/remote-source" remote || exit 1
    make_source "$WORK/installed-source" installed || exit 1
    # Warm the genuine compiler once and install a fixture executable. Later
    # --build-from-source checks must ignore these installed bytes.
    if ! (cd "$WORK/installed-source/module" && go build -o "$WORK/bin/upgrade-demo" ./cmd/upgrader) > "$WORK/compiler.log" 2>&1; then
        cat "$WORK/compiler.log" >&2
        exit 1
    fi
fi
export PATH="$WORK/transport:$WORK/bin:$ORIGINAL_PATH"

jq -n --arg platform "$PLATFORM" --arg wrong "$WRONG_PLATFORM" '{hosts:{
    local:{platform:$platform,connection:"local"},
    remote:{platform:$platform,connection:"ssh",ssh_host:"fixture-good"},
    other:{platform:$wrong,connection:"ssh",ssh_host:"fixture-good"},
    offline:{platform:$platform,connection:"ssh",ssh_host:"fixture-offline"},
    cancelled:{platform:$platform,connection:"ssh",ssh_host:"fixture-cancel"},
    later:{platform:$platform,connection:"ssh",ssh_host:"fixture-later"},
    windows:{platform:"windows/amd64",connection:"ssh",ssh_host:"fixture-windows"},
    windows_local:{platform:"windows/amd64",connection:"local"},
    disabled:{platform:$platform,connection:"ssh",ssh_host:"fixture-disabled",enabled:false}
}}' > "$DSR_HOSTS_FILE" || exit 1
cp "$DSR_HOSTS_FILE" "$WORK/original-hosts.json" || exit 1
jq -n --arg source "$WORK/local-source" --arg remote "$WORK/remote-source" --arg literal "$LITERAL" \
    '{repo:"example/upgrade-demo",tool_name:"upgrade-demo",binary_name:"upgrade-demo",language:"go",
      local_path:$source,source_subdir:"module",source_entry:"cmd/upgrader",
      upgrade_source_paths:{remote:$remote},upgrade_check_args:["update","--check",$literal]}' \
    > "$ACT_REPOS_DIR/upgrade-demo.yaml" || exit 1
cp "$ACT_REPOS_DIR/upgrade-demo.yaml" "$WORK/original-recipe.json" || exit 1

# A restricted host PATH provides real utilities and the fixture executable,
# but no Go compiler. This is a missing dependency, not a compiler stub.
for utility in bash jq yq python3 uname hostname tr cat mkdir mktemp chmod cp rm dirname basename date sleep ps awk sed grep head tail stat tar gzip base64 env kill timeout gtimeout; do
    utility_path=$(command -v "$utility") || continue
    [[ "$utility_path" == /* && -f "$utility_path" ]] || continue
    ln -s "$utility_path" "$WORK/no-go/$utility" || exit 1
done
ln -s "$WORK/bin/upgrade-demo" "$WORK/no-go/upgrade-demo" || exit 1
export DSR_UPGRADE_FIXTURE_NO_GO_PATH="$WORK/no-go"
cat > "$WORK/transport/ssh" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
while (($#)); do
    case "$1" in
        -o|-p|-i|-F|-l) shift 2 ;;
        -T|-n|-q) shift ;;
        --) shift; break ;;
        -*) printf 'Unexpected SSH flag: %s\n' "$1" >&2; exit 64 ;;
        *) break ;;
    esac
done
(($# >= 2)) || exit 64
destination=$1
shift
printf '%s\n' "$destination" >> "$DSR_UPGRADE_FIXTURE_SSH_LOG"
case "$destination" in
    fixture-good|fixture-later|fixture-windows) ;;
    fixture-offline) printf 'fixture: connection refused\n' >&2; exit 255 ;;
    fixture-cancel)
        exec python3 -c 'import os, signal; signal.signal(signal.SIGINT, signal.SIG_DFL); os.kill(os.getpid(), signal.SIGINT)'
        ;;
    *) printf 'Unexpected SSH destination: %s\n' "$destination" >&2; exit 64 ;;
esac
case "${DSR_UPGRADE_FIXTURE_TRANSPORT:-normal}" in
    hang) exec sleep 30 ;;
    missing-go) export PATH="$DSR_UPGRADE_FIXTURE_NO_GO_PATH" ;;
    contaminated) printf 'transport output must not be accepted as a receipt\n' ;;
esac
# Execute the exact remote command with its supplied stdin. There is no
# installed DSR on this PATH and no replacement for any production helper.
if [[ "${DSR_UPGRADE_FIXTURE_TRANSPORT:-normal}" == wrong-go-tags ]]; then
    status=0
    result=$(bash --noprofile --norc -c "$*") || status=$?
    printf '%s\n' "$result" | jq -c '.go_tags=["changed.in.transit"]' || exit 64
    exit "$status"
fi
if [[ "${DSR_UPGRADE_FIXTURE_TRANSPORT:-normal}" == capture-bun ]]; then
    status=0
    bash --noprofile --norc -c "$*" > "$DSR_UPGRADE_FIXTURE_BUN_RECEIPT" || status=$?
    cat "$DSR_UPGRADE_FIXTURE_BUN_RECEIPT"
    exit "$status"
fi
if [[ "${DSR_UPGRADE_FIXTURE_TRANSPORT:-normal}" == bun-receipt-* ]]; then
    # Reuse only the real completed worker result above. These mutations test
    # controller admission without repeating two costly native compilations.
    cat >/dev/null
    case "$DSR_UPGRADE_FIXTURE_TRANSPORT" in
        bun-receipt-valid) filter='.' ;;
        bun-receipt-missing) filter='del(.bun_source.entries[1])' ;;
        bun-receipt-extra) filter='.bun_source.entries += [.bun_source.entries[1]]' ;;
        bun-receipt-reordered) filter='.bun_source.entries |= reverse' ;;
        bun-receipt-renamed) filter='.bun_source.entries[1].name="unselected-helper"' ;;
        bun-receipt-primary) filter='.bun_source.entries[0].entry="packages/tool/src/default.ts"' ;;
        bun-receipt-outside) filter='.bun_source.entries[1].entry="packages/other/helper.ts"' ;;
        bun-receipt-parent) filter='.bun_source.entries[1].entry="packages/tool/../other/helper.ts"' ;;
        bun-receipt-hash) filter='.bun_source.entries[1].sha256="not-a-hash"' ;;
        bun-receipt-libc) filter='.bun_source.libc="unknown"' ;;
        bun-receipt-absent) filter='del(.bun_source)' ;;
        bun-receipt-installed) filter='.built_from_source=false' ;;
        *) exit 64 ;;
    esac
    jq -c "$filter" "$DSR_UPGRADE_FIXTURE_BUN_RECEIPT" || exit 64
    exit 0
fi
exec bash --noprofile --norc -c "$*"
EOF
chmod +x "$WORK/transport/ssh" || exit 1

new_case() {
    CASE="$WORK/$1"
    mkdir "$CASE" || return 1
    export DSR_UPGRADE_FIXTURE_LOG="$CASE/updater.jsonl" DSR_UPGRADE_FIXTURE_SSH_LOG="$CASE/ssh.log"
    export DSR_UPGRADE_FIXTURE_MODE=normal DSR_UPGRADE_FIXTURE_TRANSPORT=normal
    export DSR_UPGRADE_HOST_TIMEOUT=30 DSR_BUILD_TIMEOUT=20 UPGRADE_VERIFY_TIMEOUT=10
    export GOPROXY=off
}
run_module() {
    STATUS=0
    "$deadline" -k 2 35 bash -c '
        source "$1/src/logging.sh" || exit 3
        source "$1/src/upgrade_verify_remote.sh" || exit 3
        shift
        upgrade_verify_hosts "$@" --json
    ' _ "$ROOT" "$@" > "$CASE/stdout" 2> "$CASE/stderr" || STATUS=$?
}
run_cli() {
    STATUS=0
    "$deadline" -k 2 35 bash "$ROOT/dsr" --json --non-interactive verify upgrade "$@" \
        > "$CASE/stdout" 2> "$CASE/stderr" || STATUS=$?
}
run_prepared_plan() {
    STATUS=0
    "$deadline" -k 2 35 bash -c '
        source "$1/src/upgrade_verify_remote.sh" || exit 3
        plan=$(cat "$2") || exit 4
        upgrade_verify_hosts_plan "$plan" --json
    ' _ "$ROOT" "$1" > "$CASE/stdout" 2> "$CASE/stderr" || STATUS=$?
}

test_bun_family() {
    local source="$WORK/bun-source" plan="$WORK/bun-plan.json" fault
    export DSR_UPGRADE_FIXTURE_REAL_BUN DSR_UPGRADE_FIXTURE_BUN_RECEIPT="$WORK/bun-worker.json"
    export DSR_UPGRADE_FIXTURE_BUN_INSTALLS="$WORK/bun-installs.log" DSR_UPGRADE_FIXTURE_BUN_BUILDS="$WORK/bun-builds.log"
    export DSR_UPGRADE_FIXTURE_DECOY="$WORK/ambient-helper.log" DSR_UPGRADE_FIXTURE_CHDIR="$WORK"
    DSR_UPGRADE_FIXTURE_REAL_BUN=$(command -v bun) || return 1
    mkdir -p "$source/packages/tool/src" || return 1
    printf '{"name":"host-family-root","private":true,"workspaces":["packages/*"]}\n' > "$source/package.json"
    cat > "$source/packages/tool/package.json" <<'EOF'
{"name":"bun-host-family","version":"1.0.0","bin":{"bun-updater":"src/default.ts","bun-helper":"./src/helper.ts"}}
EOF
    cat > "$source/packages/tool/src/updater.ts" <<'EOF'
import { appendFileSync } from "node:fs";
process.chdir(process.env.DSR_UPGRADE_FIXTURE_CHDIR!);
const child = Bun.spawnSync(["bun-helper"], { env: process.env });
const helper = child.stdout.toString().trim();
if (child.exitCode !== 0 || helper !== "fresh-bun-helper") process.exit(64);
if (process.argv.slice(2).join(" ") !== "update --check") process.exit(65);
appendFileSync(process.env.DSR_UPGRADE_FIXTURE_LOG!, JSON.stringify({ helper, cwd: process.cwd() }) + "\n");
console.log("Latest version: 1.2.3\nUpdate available");
EOF
    printf 'console.log("fresh-bun-helper");\n' > "$source/packages/tool/src/helper.ts"
    printf 'process.exit(91);\n' > "$source/packages/tool/src/default.ts"
    (cd "$source" && "$DSR_UPGRADE_FIXTURE_REAL_BUN" install --ignore-scripts) > "$WORK/bun-lock.log" 2>&1 || return 1
    git -C "$source" init -q || return 1
    git -C "$source" add package.json bun.lock packages/tool/package.json packages/tool/src || return 1
    git -C "$source" -c user.name='DSR fixture' -c user.email='fixture@example.invalid' commit -qm 'Bun updater family fixture' || return 1
    cat > "$WORK/bin/bun-helper" <<'EOF'
#!/usr/bin/env bash
printf 'ambient helper ran\n' >> "$DSR_UPGRADE_FIXTURE_DECOY"
exit 79
EOF
    cat > "$WORK/bin/bun" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    install) printf '%s\n' "$*" >> "$DSR_UPGRADE_FIXTURE_BUN_INSTALLS" ;;
    build) printf '%s\n' "$*" >> "$DSR_UPGRADE_FIXTURE_BUN_BUILDS" ;;
esac
exec "$DSR_UPGRADE_FIXTURE_REAL_BUN" "$@"
EOF
    chmod +x "$WORK/bin/bun" "$WORK/bin/bun-helper" || return 1
    jq -n --arg source "$source" --arg platform "$PLATFORM" '{
        language:"typescript",binary_name:"bun-updater",local_path:$source,
        source_subdir:"packages/tool",source_entry:"src/updater.ts",upgrade_check_args:["update","--check"],
        workspace_binaries:["bun-updater","bun-helper","unused-helper"],
        workspace_binaries_by_target:{($platform):["bun-updater","bun-helper"]}
    }' > "$ACT_REPOS_DIR/bun-demo.yaml" || return 1

    new_case bun-family-plan
    run_module bun-demo --host remote --version 1.2.3 --build-from-source --prepare-plan
    check 'Bun family plan preserves all selected-family fields' report_is \
        '.checks[0].request.config | .workspace_binaries == ["bun-updater","bun-helper","unused-helper"] and
            (.workspace_binaries_by_target | length == 1) and .source_entry == "src/updater.ts"'
    check 'Bun family planning does not execute a host or updater' no_execution
    [[ "$STATUS" == 0 ]] || return 1
    cp "$CASE/stdout" "$plan" || return 1
    printf '{"language":"bun","binary_name":"changed","workspace_binaries":"invalid"}\n' > "$ACT_REPOS_DIR/bun-demo.yaml"

    new_case bun-family-frozen
    DSR_UPGRADE_FIXTURE_TRANSPORT=capture-bun run_prepared_plan "$plan"
    check 'frozen host plan builds and executes the real complete Bun family' test "$STATUS" -eq 0
    check 'fresh Bun helper resolves through private PATH after changing directory' jq -es \
        'length == 1 and .[0].helper == "fresh-bun-helper"' "$CASE/updater.jsonl"
    check 'ambient installed helper is never invoked' test ! -e "$DSR_UPGRADE_FIXTURE_DECOY"
    check 'one frozen dependency install serves both compiled commands' bash -c \
        '[[ $(wc -l < "$1") -eq 1 && $(cat "$1") == "install --frozen-lockfile" && $(wc -l < "$2") -eq 2 ]]' \
        _ "$DSR_UPGRADE_FIXTURE_BUN_INSTALLS" "$DSR_UPGRADE_FIXTURE_BUN_BUILDS"
    check 'host receipt binds configured names to distinct source entries and output hashes' report_is \
        '.summary.passed == 1 and .checks[0].built_from_source == true and
         (.checks[0].bun_source.entries | map({name,entry})) == [
           {name:"bun-updater",entry:"packages/tool/src/updater.ts"},
           {name:"bun-helper",entry:"packages/tool/src/helper.ts"}] and
         (.checks[0].bun_source.entries | all(.[]; .sha256 | test("^[0-9a-f]{64}$")))'
    [[ "$STATUS" == 0 ]] || return 1

    new_case bun-receipt-control
    DSR_UPGRADE_FIXTURE_TRANSPORT=bun-receipt-valid run_prepared_plan "$plan"
    check 'unchanged completed worker evidence passes controller admission' test "$STATUS" -eq 0
    for fault in missing extra reordered renamed primary outside parent hash libc absent installed; do
        new_case "bun-receipt-$fault"
        DSR_UPGRADE_FIXTURE_TRANSPORT="bun-receipt-$fault" run_prepared_plan "$plan"
        check "Bun $fault receipt cannot certify the selected family" test "$STATUS" -ne 0
        check "Bun $fault receipt returns an explicit transport evidence failure" report_is \
            '.summary.passed == 0 and .checks[0].phase == "transport"'
    done

    new_case bun-family-invalid-plan
    jq '.checks[0].request.config.workspace_binaries_by_target |= with_entries(.value=["bun-updater","bun-updater"])' \
        "$plan" > "$CASE/plan.json" || return 1
    run_prepared_plan "$CASE/plan.json"
    check 'duplicate Bun family members refuse retained-plan admission' test "$STATUS" -eq 4
    check 'invalid retained Bun family starts no worker' no_execution

    new_case bun-family-windows-selection
    jq '.checks[0].request | .expected_platform="windows/amd64" |
        .config.workspace_binaries=["Bun-Updater.exe","bun-helper.exe"] |
        .config.binary_name="Bun-Updater.exe" | .config.workspace_binaries_by_target={}' "$plan" > "$CASE/request.json" || return 1
    bash -c 'source "$1/src/upgrade_verify_remote.sh" || exit 3;
        _upgrade_host_windows_program "$(cat "$2")"' _ "$ROOT" "$CASE/request.json" > "$CASE/program.ps1" || return 1
    python3 - "$CASE/program.ps1" <<'PY'
import base64, json, pathlib, re, sys
program = pathlib.Path(sys.argv[1]).read_text()
payload = re.search(r"FromBase64String\('([^']+)'\)", program).group(1)
request = json.loads(base64.b64decode(payload))
assert request["config"]["bun_updater_names"] == ["Bun-Updater.exe", "bun-helper.exe"]
PY
    check 'Windows worker transport freezes exact configured executable identities' test "$?" -eq 0
}

if [[ "${1:-}" == --bun-family-only ]]; then
    test_bun_family || exit $?
    printf 'Bun family host verification: %s checks, %s failures\n' "$checks" "$failures"
    [[ $failures -eq 0 ]]; exit $?
fi

# The SSH boundary adapter still executes the complete bundled worker and real
# Go compiler. Distinct conditional source bytes prove tags cross the request,
# frozen-plan, build and receipt boundaries rather than only a planner field.
test_go_tags() {
    local flavor invalid index=0
    export DSR_GO_TAG_REAL
    DSR_GO_TAG_REAL=$(command -v go) || return 1
    cat > "$WORK/transport/go" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
if [[ -n "${DSR_GO_TAG_ARGV:-}" ]]; then
    jq -nc --args '$ARGS.positional' -- "$@" >> "$DSR_GO_TAG_ARGV" || exit 1
fi
exec "$DSR_GO_TAG_REAL" "$@"
EOF
    chmod +x "$WORK/transport/go" || return 1
    for flavor in local remote; do
        printf '//go:build !cli.feature || !sqlite\n\npackage main\nconst buildFlavor = "%s"\n' "$flavor" \
            > "$WORK/$flavor-source/module/cmd/upgrader/flavor.go"
        printf '//go:build cli.feature && sqlite\n\npackage main\nconst buildFlavor = "%s-tagged"\n' "$flavor" \
            > "$WORK/$flavor-source/module/cmd/upgrader/tagged.go"
    done
    new_case go-tags-default
    run_module upgrade-demo --host remote --version 1.2.3 --build-from-source
    check 'unconfigured remote Go build reports an empty admitted selection' report_is \
        '.summary.passed == 1 and .checks[0].go_tags == [] and .checks[0].built_from_source == true'
    check 'unconfigured source still executes its ordinary implementation' jq -es \
        'length == 1 and .[0].flavor == "remote"' "$CASE/updater.jsonl"

    jq '.source_go_tags=["sqlite","cli.feature"]' "$WORK/original-recipe.json" \
        > "$ACT_REPOS_DIR/upgrade-demo.yaml" || return 1
    new_case go-tags-selected
    export DSR_GO_TAG_ARGV="$CASE/go-argv.jsonl"
    GOFLAGS=-tags=ambient GOOS=plan9 GOARCH=386 \
        run_module upgrade-demo --host remote,local --version 1.2.3 --build-from-source
    check 'configured Go tags execute on both selected native workers' test "$STATUS" -eq 0
    check 'both worker receipts retain declared tag order' report_is \
        '.summary.passed == 2 and all(.checks[]; .built_from_source == true and .go_tags == ["sqlite","cli.feature"])'
    check 'the actual freshly compiled programs contain the tag-selected bytes' jq -es \
        'map(.flavor) == ["remote-tagged","local-tagged"]' "$CASE/updater.jsonl"
    check 'both workers resolve and compile with identical literal tags' jq -se '
        length == 4 and all(.[]; (.[0] == "list" or .[0] == "build") and
            ([.[] | select(. == "-tags")] | length) == 1 and .[(index("-tags")+1)] == "sqlite,cli.feature")
    ' "$DSR_GO_TAG_ARGV"

    new_case go-tags-plan
    run_module upgrade-demo --host remote --version 1.2.3 --build-from-source --prepare-plan
    check 'prepared host request retains the complete Go tag selection' report_is \
        '.checks[0].request.config.source_go_tags == ["sqlite","cli.feature"]'
    cp "$CASE/stdout" "$WORK/go-tags-plan.json" || return 1
    jq '.source_go_tags=["changed.after.planning"]' "$WORK/original-recipe.json" \
        > "$ACT_REPOS_DIR/upgrade-demo.yaml" || return 1
    new_case go-tags-frozen
    run_prepared_plan "$WORK/go-tags-plan.json"
    check 'retained plan executes its admitted tags after the live recipe changes' test "$STATUS" -eq 0
    check 'frozen plan runs the configured tagged implementation' jq -es \
        'length == 1 and .[0].flavor == "remote-tagged"' "$CASE/updater.jsonl"
    check 'frozen receipt records the tags compiled by that plan' report_is \
        '.checks[0].go_tags == ["sqlite","cli.feature"]'

    new_case go-tags-wrong-receipt
    DSR_UPGRADE_FIXTURE_TRANSPORT=wrong-go-tags run_prepared_plan "$WORK/go-tags-plan.json"
    check 'a worker receipt with different Go tags cannot certify the requested build' test "$STATUS" -eq 1
    check 'tag receipt mismatch is a transport failure without a passing check' report_is \
        '.summary.passed == 0 and .checks[0].phase == "transport"'

    for invalid in 'null' '"cli"' '["cli","cli"]' '["cli,sqlite"]' '["-race"]' '["cli\n"]'; do
        index=$((index + 1))
        jq --argjson tags "$invalid" '.source_go_tags=$tags' "$WORK/original-recipe.json" \
            > "$ACT_REPOS_DIR/upgrade-demo.yaml" || return 1
        new_case "go-tags-invalid-$index"
        run_module upgrade-demo --host remote --build-from-source
        check "invalid transported Go policy $index fails admission" test "$STATUS" -eq 4
        check "invalid transported Go policy $index never starts SSH or an updater" no_execution
    done
    for flavor in rust absent; do
        jq --arg language "$flavor" '.source_go_tags=[] |
            if $language == "absent" then del(.language) else .language=$language end' \
            "$WORK/original-recipe.json" > "$ACT_REPOS_DIR/upgrade-demo.yaml" || return 1
        new_case "go-tags-language-$flavor"
        run_module upgrade-demo --host remote --build-from-source
        check "empty Go policy still requires explicit Go language ($flavor)" test "$STATUS" -eq 4
        check "wrong Go language ($flavor) never starts a worker" no_execution
    done
    jq '.checks[0].request.config.source_go_tags=["-race"]' "$WORK/go-tags-plan.json" \
        > "$WORK/go-tags-invalid-plan.json" || return 1
    new_case go-tags-invalid-plan
    run_prepared_plan "$WORK/go-tags-invalid-plan.json"
    check 'malformed tags in a retained plan fail complete admission' test "$STATUS" -eq 4
    check 'malformed retained policy starts no worker' no_execution
    cp "$WORK/original-recipe.json" "$ACT_REPOS_DIR/upgrade-demo.yaml" || return 1
    unset DSR_GO_TAG_ARGV
}

if [[ "${1:-}" == --go-tags-only ]]; then
    test_go_tags || exit $?
    printf 'Go tag host verification: %s checks, %s failures\n' "$checks" "$failures"
    [[ $failures -eq 0 ]]; exit $?
fi

if ! bash "$ROOT/scripts/tests/test_upgrade_verify_bash.sh"; then
    printf 'FAIL: committed Bash updater family checks\n' >&2
    exit 1
fi

# A mixed release matrix can verify an installed Python console script alongside
# native executables without compiling or installing anything on the worker.
new_case python-matrix
mkdir -p "$CASE/config/repos.d" || exit 1
cp "$WORK/original-recipe.json" "$CASE/config/repos.d/upgrade-demo.yaml" || exit 1
cat > "$CASE/config/repos.d/python-tool.yaml" <<'EOF'
language: python
binary_name: python-updater
upgrade_check_args: [update, --check]
EOF
cat > "$WORK/bin/python-updater" <<'EOF'
#!/usr/bin/env python3
import json, os, sys
if sys.argv[1:] != ["update", "--check"]:
    sys.exit(64)
with open(os.environ["DSR_UPGRADE_FIXTURE_LOG"], "a") as out:
    print(json.dumps({"flavor": "python"}), file=out)
print("Latest version: 1.2.3")
EOF
chmod +x "$WORK/bin/python-updater" || exit 1
DSR_CONFIG_DIR="$CASE/config" ACT_CONFIG_DIR="$CASE/config" ACT_REPOS_DIR="$CASE/config/repos.d" \
    run_cli --all-tools --host remote --version 1.2.3
check 'public host matrix verifies installed Python and Go updaters' test "$STATUS" -eq 0
check 'both receipts retain the exact version without a source build' json_is \
    'length == 1 and (.[0].details | .summary.passed == 2 and
        [.checks[].tool] == ["python-tool","upgrade-demo"] and
        all(.checks[]; .built_from_source == false and .latest_version == "1.2.3"))'
check 'both actual programs ran once' jq -es 'map(.flavor) == ["python","installed"]' "$CASE/updater.jsonl"

new_case python-source-plan
DSR_CONFIG_DIR="$WORK/python-matrix/config" ACT_CONFIG_DIR="$WORK/python-matrix/config" \
    ACT_REPOS_DIR="$WORK/python-matrix/config/repos.d" run_cli --all-tools --host remote --build-from-source
check 'unsupported explicit Python source build fails complete matrix admission' test "$STATUS" -eq 4
check 'unsupported build starts neither transport nor updater' no_execution

new_case python-missing
mkdir -p "$CASE/config/repos.d" || exit 1
printf 'language: python\nbinary_name: absent-python-updater\nupgrade_check_args: [update, --check]\n' \
    > "$CASE/config/repos.d/python-missing.yaml"
DSR_CONFIG_DIR="$CASE/config" ACT_CONFIG_DIR="$CASE/config" ACT_REPOS_DIR="$CASE/config/repos.d" \
    run_cli python-missing --host remote --version 1.2.3
check 'missing Python updater reports an unavailable worker capability' json_is \
    'length == 1 and (.[0] | .exit_code == 1 and .details.checks[0].verification_exit_code == 3 and
        .details.checks[0].phase == "dependency" and .details.checks[0].exit_code == null)'
check 'no substitute program ran for the missing Python updater' test ! -e "$CASE/updater.jsonl"

new_case installed-local
run_module upgrade-demo --host local --version v1.2.3
check 'local host executes exactly one installed updater' test "$STATUS" -eq 0
check 'local receipt binds requested and observed native platform' report_is \
    ".mode == \"hosts\" and .summary.passed == 1 and (.checks | length) == 1 and
     .checks[0].host == \"local\" and .checks[0].platform == \"$PLATFORM\" and
     .checks[0].expected_platform == \"$PLATFORM\" and .checks[0].expected_version == \"1.2.3\" and
     .checks[0].latest_version == \"1.2.3\" and .checks[0].status == \"passed\""
check 'updater is invoked once with literal metacharacter argument' updater_count 1
check 'literal argument is never evaluated as shell source' test ! -e "$WORK/argv-was-evaluated"

new_case installed-remote
run_module upgrade-demo --host remote --version 1.2.3
check 'bundled SSH runner succeeds without remotely installed DSR' test "$STATUS" -eq 0
check 'SSH receipt reports actual observed hostname and connection' report_is \
    ".checks[0].host == \"remote\" and .checks[0].connection == \"ssh\" and
     .checks[0].observed_hostname == \"$OBSERVED_HOST\" and .checks[0].built_from_source == false"
check 'configured SSH destination is used exactly once' bash -c '[[ $(cat "$1") == fixture-good ]]' _ "$CASE/ssh.log"
check 'remote installed updater executes once' updater_count 1

new_case build-local
run_module upgrade-demo --host local --version 1.2.3 --build-from-source
check 'real local Go build honors nested source recipe' test "$STATUS" -eq 0
check 'local source build is reported accurately' report_is '.checks[0].built_from_source == true and .checks[0].status == "passed"'
check 'source selection overrides installed updater bytes' jq -es 'length == 1 and .[0].flavor == "local"' "$CASE/updater.jsonl"

new_case build-remote
run_module upgrade-demo --host remote --version 1.2.3 --build-from-source
check 'remote bundled runner executes a real Go compiler' test "$STATUS" -eq 0
check 'per-host source checkout mapping is honored' jq -es 'length == 1 and .[0].flavor == "remote"' "$CASE/updater.jsonl"
check 'remote source result retains version and host binding' report_is \
    '.checks[0].host == "remote" and .checks[0].built_from_source == true and .checks[0].latest_version == "1.2.3"'

test_go_tags || exit $?

new_case dry-run
run_module upgrade-demo --host local,remote --version 1.2.3 --build-from-source --dry-run
check 'host matrix preview succeeds' test "$STATUS" -eq 0
check 'preview describes two planned checks without claiming observations' report_is \
    '.dry_run == true and .summary.planned == 2 and .summary.passed == 0 and
     (.checks | length) == 2 and all(.checks[]; .status == "planned" and .platform == null)'
check 'preview launches neither transport nor updater' no_execution
check 'preview never creates release/build persistent state' bash -c '[[ ! -e "$1" && ! -e "$2" ]]' _ "$DSR_STATE_DIR" "$DSR_CACHE_DIR"
check 'preview preserves configured recipe bytes' cmp -s "$WORK/original-recipe.json" "$ACT_REPOS_DIR/upgrade-demo.yaml"

new_case prepare-plan
run_module upgrade-demo --host remote,local --version 1.2.3 --prepare-plan
check 'preparation admits a complete immutable execution matrix' test "$STATUS" -eq 0
check 'prepared matrix pins destinations, requests and deadlines' report_is \
    '.schema_version == 1 and .timeout == 30 and (.checks | length) == 2 and
     .checks[0].host == "remote" and .checks[0].host_config.ssh_host == "fixture-good" and
     .checks[0].request.version == "1.2.3" and .checks[0].request.config.binary_name == "upgrade-demo" and
     .checks[1].host == "local" and .checks[1].host_config.connection == "local"'
check 'preparation launches no worker or transport' no_execution
cp "$CASE/stdout" "$WORK/prepared-plan.json" || exit 1

new_case execute-frozen-plan
printf '{"hosts":{}}\n' > "$DSR_HOSTS_FILE"
printf 'binary_name: changed-after-plan\nupgrade_check_args: invalid\n' > "$ACT_REPOS_DIR/upgrade-demo.yaml"
run_prepared_plan "$WORK/prepared-plan.json"
check 'retained plan remains executable after host and recipe configuration changes' test "$STATUS" -eq 0
check 'retained plan executes its original two exact requests' report_is \
    '.summary.passed == 2 and [.checks[].host] == ["remote","local"] and
     all(.checks[]; .binary == "upgrade-demo" and .expected_version == "1.2.3")'
check 'retained plan runs each selected updater once' updater_count 2
check 'retained plan preserves the admitted SSH destination' bash -c '[[ $(cat "$1") == fixture-good ]]' _ "$CASE/ssh.log"
cp "$WORK/original-hosts.json" "$DSR_HOSTS_FILE" || exit 1
cp "$WORK/original-recipe.json" "$ACT_REPOS_DIR/upgrade-demo.yaml" || exit 1

for plan_fault in late-argv duplicate-host wrong-platform; do
    new_case "invalid-plan-$plan_fault"
    case "$plan_fault" in
        late-argv) jq '.checks[1].request.config.upgrade_check_args="not-an-array"' "$WORK/prepared-plan.json" > "$CASE/plan.json" ;;
        duplicate-host) jq '.checks += [.checks[0]]' "$WORK/prepared-plan.json" > "$CASE/plan.json" ;;
        wrong-platform) jq '.checks[1].request.expected_platform="windows/amd64"' "$WORK/prepared-plan.json" > "$CASE/plan.json" ;;
    esac
    run_prepared_plan "$CASE/plan.json"
    check "$plan_fault refuses the complete plan before execution" test "$STATUS" -eq 4
    check "$plan_fault never reaches the first valid host" no_execution
    check "$plan_fault returns one explicit admission error" report_is \
        '.phase == "admission" and .verification_exit_code == 4 and .checks == []'
done

new_case windows-installed-plan
run_module upgrade-demo --host windows --version 1.2.3 --dry-run
check 'Windows installed verification accepts an unused Unix checkout path' test "$STATUS" -eq 0
check 'Windows preview binds its platform without claiming a host observation' report_is \
    '.summary.planned == 1 and .checks[0].expected_platform == "windows/amd64" and .checks[0].platform == null'
check 'Windows installed preview launches no transport or updater' no_execution

new_case windows-build-path
run_module upgrade-demo --host windows --version 1.2.3 --build-from-source --dry-run
check 'Windows source build refuses a Unix checkout path before transport' test "$STATUS" -eq 4
check 'invalid Windows source path has no execution side effect' no_execution
jq '.upgrade_source_paths.windows="C:\\src\\project"' "$WORK/original-recipe.json" \
    > "$ACT_REPOS_DIR/upgrade-demo.yaml" || exit 1
new_case windows-build-plan
run_module upgrade-demo --host windows --version 1.2.3 --build-from-source --dry-run
check 'Windows source preview accepts an explicit Windows host-local checkout' test "$STATUS" -eq 0
check 'Windows source preview records the configured host-local source' report_is \
    '.summary.planned == 1 and .checks[0].build_planned == true and .checks[0].source_path == "C:\\src\\project"'
check 'Windows build preview launches no transport or updater' no_execution
cp "$WORK/original-recipe.json" "$ACT_REPOS_DIR/upgrade-demo.yaml" || exit 1

new_case intersection
run_module upgrade-demo --host local,remote,other --platform "$PLATFORM" --dry-run
check 'platform selection intersects explicit host selection' test "$STATUS" -eq 0
check 'opposite architecture is not reported as selected work' report_is \
    '.summary.planned == 2 and ([.checks[].host] | sort) == ["local","remote"]'

for bad_host in unknown disabled; do
    new_case "invalid-$bad_host"
    run_module upgrade-demo --host "$bad_host" --version 1.2.3
    check "$bad_host selection fails before any execution" test "$STATUS" -eq 4
    check "$bad_host selection has no transport or updater side effect" no_execution
done

new_case wrong-platform
run_module upgrade-demo --host other --build-from-source --version 1.2.3
check 'observed host architecture mismatch fails verification' test "$STATUS" -eq 1
check 'platform mismatch retains expected and observed identities' report_is \
    ".checks[0].status == \"error\" and .checks[0].verification_exit_code == 4 and
     .checks[0].expected_platform == \"$WRONG_PLATFORM\" and .checks[0].platform == \"$PLATFORM\""
check 'wrong platform never runs the updater' test ! -e "$CASE/updater.jsonl"

new_case offline
run_module upgrade-demo --host offline --version 1.2.3
check 'unavailable SSH host is a failed check' test "$STATUS" -eq 1
check 'unavailable host never invents a platform observation' report_is \
    '.checks[0].verification_exit_code == 8 and .checks[0].platform == null and .summary.failed == 1'
check 'unavailable host does not run a local fallback updater' test ! -e "$CASE/updater.jsonl"

new_case missing-compiler
export DSR_UPGRADE_FIXTURE_TRANSPORT=missing-go
run_module upgrade-demo --host remote --version 1.2.3 --build-from-source
check 'missing remote compiler cannot reuse installed binary' test "$STATUS" -eq 1
check 'missing compiler reports a dependency failure' report_is '.checks[0].verification_exit_code == 3 and .summary.failed == 1'
check 'missing compiler never runs installed updater' test ! -e "$CASE/updater.jsonl"

new_case mismatch
export DSR_UPGRADE_FIXTURE_MODE=mismatch
run_module upgrade-demo --host remote --version 1.2.3
check 'zero-exit updater cannot satisfy a different requested version' test "$STATUS" -eq 1
check 'version mismatch retains actual latest and requested release' report_is \
    '.checks[0].status == "failed" and .checks[0].exit_code == 0 and
     .checks[0].expected_version == "1.2.3" and .checks[0].latest_version == "9.9.9"'

new_case asset-failure
export DSR_UPGRADE_FIXTURE_MODE=asset-failure
run_module upgrade-demo --host remote --version 1.2.3
check 'missing-asset output wins over an earlier matching latest version' test "$STATUS" -eq 1

new_case contaminated-receipt
export DSR_UPGRADE_FIXTURE_TRANSPORT=contaminated
run_module upgrade-demo --host remote --version 1.2.3
check 'SSH stdout contamination cannot count as a successful receipt' test "$STATUS" -eq 1
check 'contaminated receipt records no passed checks' report_is '.summary.passed == 0 and .summary.failed == 1'

new_case aggregate
run_module upgrade-demo --host offline,remote --version 1.2.3
check 'ordinary host failure still permits independent later verification' test "$STATUS" -eq 1
check 'aggregate retains both failed and successful check evidence' report_is \
    '.summary.passed == 1 and .summary.failed == 1 and (.checks | length) == 2'
check 'only reachable host executes the updater' updater_count 1

new_case transport-cancellation
run_module upgrade-demo --host cancelled,later --version 1.2.3
check 'actual transport SIGINT is terminal across host aggregation' test "$STATUS" -eq 5
check 'interrupted transport is not relabeled a retryable host failure' report_is \
    '.summary.interrupted == 1 and .summary.passed == 0 and .checks[0].verification_exit_code == 5'
check 'transport cancellation prevents the later SSH launch' bash -c '[[ $(cat "$1") == fixture-cancel ]]' _ "$CASE/ssh.log"

new_case updater-cancellation
export DSR_UPGRADE_FIXTURE_MODE=interrupt
run_module upgrade-demo --host remote,later --version 1.2.3
check 'genuine updater SIGINT is terminal across host aggregation' test "$STATUS" -eq 5
check 'interrupted updater is executed once before stopping' updater_count 1
check 'updater interruption is retained in the aggregate report' report_is '.summary.interrupted == 1 and .summary.passed == 0'

new_case updater-timeout
export DSR_UPGRADE_FIXTURE_MODE=hang UPGRADE_VERIFY_TIMEOUT=1
run_module upgrade-demo --host remote --version 1.2.3
check 'updater timeout rejects previously printed success text' test "$STATUS" -eq 1
check 'updater timeout retains its actual nonzero exit code' report_is \
    '.summary.failed == 1 and .checks[0].status == "failed" and .checks[0].exit_code != 0'

new_case transport-timeout
export DSR_UPGRADE_FIXTURE_TRANSPORT=hang DSR_UPGRADE_HOST_TIMEOUT=1
run_module upgrade-demo --host remote --version 1.2.3
check 'whole-host deadline bounds an unresponsive SSH transport' test "$STATUS" -eq 1
check 'transport timeout is bound to its selected host and phase' report_is \
    '.checks[0].host == "remote" and .checks[0].verification_exit_code == 8 and .summary.passed == 0'
check 'transport deadline never runs local verification' test ! -e "$CASE/updater.jsonl"

# A real Go dependency request is held by a localhost server, causing the
# production source-build watchdog to expire. No compiler behavior is mocked.
mkdir -p "$WORK/stalled-source/module/cmd/upgrader" || exit 1
cat > "$WORK/stalled-source/module/go.mod" <<'EOF'
module example.invalid/stalled-upgrade

go 1.13

require example.invalid/stalled-dependency v0.0.1
EOF
cat > "$WORK/stalled-source/module/cmd/upgrader/main.go" <<'EOF'
package main
import _ "example.invalid/stalled-dependency"
func main() {}
EOF
cat > "$WORK/proxy.py" <<'EOF'
import http.server
import io
from pathlib import Path
import sys
import time
import zipfile

root = Path(sys.argv[1])
module = b'module example.invalid/stalled-dependency\n\ngo 1.13\n'
archive = io.BytesIO()
with zipfile.ZipFile(archive, 'w') as bundle:
    bundle.writestr('example.invalid/stalled-dependency@v0.0.1/go.mod', module)
    bundle.writestr('example.invalid/stalled-dependency@v0.0.1/dependency.go', 'package dependency\n')
responses = {
    '/example.invalid/stalled-dependency/@v/v0.0.1.mod': module,
    '/example.invalid/stalled-dependency/@v/v0.0.1.info': b'{"Version":"v0.0.1","Time":"2020-01-01T00:00:00Z"}',
    '/example.invalid/stalled-dependency/@v/v0.0.1.zip': archive.getvalue(),
    '/example.invalid/stalled-dependency/@v/list': b'v0.0.1\n',
}
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if (root / 'proxy-stall').exists():
            with (root / "proxy-requests").open("a") as stream:
                stream.write(self.path + "\n")
            time.sleep(30)
            self.send_error(503)
            return
        body = responses.get(self.path)
        if body is None:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args):
        pass
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
(root / "proxy-port").write_text(str(server.server_port))
server.serve_forever()
EOF
python3 "$WORK/proxy.py" "$WORK" > "$WORK/proxy.log" 2>&1 &
proxy_pid=$!
for _ in {1..50}; do [[ -s "$WORK/proxy-port" ]] && break; sleep 0.1; done
[[ -s "$WORK/proxy-port" ]] || { printf 'Proxy fixture did not start\n' >&2; exit 1; }
# Seed genuine go.sum entries in a separate cache. Production Go's default
# readonly module policy must reach the stalled proxy, not reject missing sums.
proxy_url="http://127.0.0.1:$(cat "$WORK/proxy-port")" || exit 1
if ! (cd "$WORK/stalled-source/module" && "$deadline" -k 2 10 env \
    GOMODCACHE="$WORK/proxy-seed" GOPROXY="$proxy_url" go mod download) > "$WORK/proxy-seed.log" 2>&1; then
    cat "$WORK/proxy-seed.log" >&2
    exit 1
fi
[[ -s "$WORK/stalled-source/module/go.sum" ]] || { printf 'Go did not produce dependency checksums\n' >&2; exit 1; }
touch "$WORK/proxy-stall" || exit 1
jq --arg source "$WORK/stalled-source" '.upgrade_source_paths.remote=$source' "$WORK/original-recipe.json" \
    > "$ACT_REPOS_DIR/stalled-demo.yaml" || exit 1
new_case build-timeout
export DSR_BUILD_TIMEOUT=1 GOPROXY="$proxy_url"
run_module stalled-demo --host remote,later --version 1.2.3 --build-from-source
check 'genuine dependency build is stopped by source deadline' test "$STATUS" -eq 5
check 'Go actually requested the stalled dependency from localhost' test -s "$WORK/proxy-requests"
check 'source timeout prevents updater execution' test ! -e "$CASE/updater.jsonl"
check 'source timeout stops aggregation before the later host' bash -c '[[ $(cat "$1") == fixture-good ]]' _ "$CASE/ssh.log"

new_case public-cli
run_cli upgrade-demo --host remote --version v1.2.3
check 'public CLI exposes the host-selected verifier' test "$STATUS" -eq 0
check 'public CLI emits one typed result envelope' json_is \
    'length == 1 and .[0].command == "verify-upgrade" and .[0].exit_code == 0 and
     .[0].status == "success" and .[0].details.mode == "hosts" and .[0].details.summary.passed == 1'
check 'CLI JSON mode invokes the remote updater only once' updater_count 1

new_case public-deadline
export DSR_UPGRADE_FIXTURE_MODE=hang UPGRADE_VERIFY_TIMEOUT=1
run_cli upgrade-demo --host remote --version 1.2.3
check 'public CLI preserves the selected updater deadline through module loading' test "$STATUS" -eq 1
check 'CLI deadline retains the actual updater timeout instead of a transport error' json_is \
    'length == 1 and .[0].exit_code == 1 and .[0].details.checks[0].status == "failed" and
     .[0].details.checks[0].verification_exit_code == 1 and
     (.[0].details.checks[0].exit_code == 124 or .[0].details.checks[0].exit_code == 137)'
check 'CLI updater deadline executes one updater without retry' updater_count 1

new_case public-all
run_cli --all --host remote --dry-run --version 1.2.3
check 'all-tools selection composes with host planning' test "$STATUS" -eq 0
check 'all-tools plan includes each configured explicit updater' json_is \
    'length == 1 and .[0].details.mode == "hosts" and .[0].details.summary.planned == 2'
check 'all-tools dry-run invokes no transport or updater' no_execution

# Exercise the complete Windows transport and JSON loader with genuine pwsh.
# This host is Linux/macOS, so the correct outcome is an observed-platform
# refusal. Positive native execution belongs to the Windows worker fixture;
# no platform-observation replacement is installed in these controller tests.
if command -v pwsh >/dev/null; then
    for selected_host in windows_local windows; do
        new_case "powershell-controller-$selected_host"
        run_module upgrade-demo --host "$selected_host" --version v1.2.3
        check "PowerShell controller refuses a non-Windows $selected_host worker" test "$STATUS" -eq 1
        check "PowerShell $selected_host receipt retains real platform and selected release" report_is \
            ".checks[0].host == \"$selected_host\" and .checks[0].platform == \"$PLATFORM\" and
             .checks[0].expected_platform == \"windows/amd64\" and .checks[0].expected_version == \"1.2.3\" and
             .checks[0].verification_exit_code == 4 and .checks[0].status == \"error\" and
             .summary.passed == 0 and .summary.failed == 1"
        check "PowerShell $selected_host platform refusal cannot run an updater" test ! -e "$CASE/updater.jsonl"
    done
    check 'Windows transport uses its configured SSH destination' bash -c '[[ $(cat "$1") == fixture-windows ]]' _ "$CASE/ssh.log"
else
    printf 'SKIP: PowerShell controller transport requires pwsh\n'
fi

printf '%s checks, %s failures\n' "$checks" "$failures"
[[ "$failures" -eq 0 ]]

