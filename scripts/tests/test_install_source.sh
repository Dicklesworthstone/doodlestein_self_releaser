#!/usr/bin/env bash
# Real Git HTTPS credentials plus Git/Go source-build regressions. HTTPS uses
# a private loopback CONNECT service and fixture CA, never a public endpoint.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SOURCE_MODULE="${DSR_TEST_INSTALL_SOURCE_MODULE:-$ROOT/src/install_source.sh}"
case "$#:${1:-}" in
    0:|1:--credentials-only|1:--go-workspaces-only|1:--go-tags-only) ;;
    *) printf 'Usage: %s [--credentials-only|--go-workspaces-only|--go-tags-only]\n' "$0" >&2; exit 4 ;;
esac

# Actual offline Go builds distinguish workspace support from merely passing a
# GOWORK argument. Every source fetch, module parser and compiler is genuine;
# Git's remote is the local fixture, and an independently detected hosted PID
# namespace mismatch is the only optional watchdog boundary adaptation.
test_go_workspaces() (
    local mode="${1:-workspaces}" dependency real_go work status=0 passed=0 failed=0 pin base_work_hash
    for dependency in git jq go ps; do
        command -v "$dependency" >/dev/null 2>&1 || {
            printf 'SKIP: Go workspace source builds require %s\n' "$dependency"; return 3;
        }
    done
    if [[ "$mode" == tags ]] && ! command -v yq >/dev/null 2>&1; then
        printf 'SKIP: generated Go tag source installer requires yq\n'; return 3
    fi
    real_go=$(command -v go)
    "$real_go" version >/dev/null 2>&1 || {
        printf 'SKIP: Go workspace source builds require the Go compiler\n'; return 3;
    }
    # shellcheck source=../../src/install_source.sh
    source "$SOURCE_MODULE"
    work=$(mktemp -d "${TMPDIR:-/tmp}/dsr-source-workspaces.XXXXXXXX") || return 1
    work=$(cd "$work" && pwd -P) || return 1
    printf 'Go workspace source fixtures retained at: %s\n' "$work"
    _isb_run 3 "$work/watchdog-probe.log" printf 'watchdog-ready\n' \
        > "$work/watchdog-probe.out" 2> "$work/watchdog-probe.err" || status=$?
    if ((status != 0)); then
        local namespace_pid="$BASHPID" host_pid='' namespace_line='' observed_pid='' line
        local -a namespace_pids=()
        if [[ -r /proc/self/stat && -r /proc/self/status ]]; then
            read -r host_pid _ < /proc/self/stat
            while IFS= read -r line; do
                [[ "$line" != NSpid:* ]] || namespace_line="${line#NSpid:}"
            done < /proc/self/status
            observed_pid=$(ps -o pid= -p "$namespace_pid" 2> "$work/namespace-probe.err" || true)
            observed_pid="${observed_pid//[[:space:]]/}"
        fi
        read -r -a namespace_pids <<< "$namespace_line"
        if [[ $status -ne 3 || -e "$work/watchdog-probe.log" ||
              ${#namespace_pids[@]} -lt 2 || "$host_pid" == "$namespace_pid" ||
              "${namespace_pids[0]:-}" != "$host_pid" ||
              "${namespace_pids[${#namespace_pids[@]}-1]:-}" != "$namespace_pid" ||
              "$observed_pid" == "$namespace_pid" ]]; then
            printf 'FAIL: watchdog failed without independent PID namespace evidence (status %s)\n' "$status" >&2
            return 1
        fi
        printf 'BOUNDARY: hosted PID namespace requires synchronous real commands with retained logs\n'
        _isb_run() {
            local limit="$1" log="$2"; shift 2
            [[ "$limit" =~ ^[1-9][0-9]{0,4}$ && ! -e "$log" && ! -L "$log" ]] || return 4
            "$@" </dev/null > "$log" 2>&1
        }
    fi
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$work/gitconfig"
    export DSR_GH_TOKEN='' GITHUB_TOKEN='' GH_TOKEN=''
    export GOPROXY=off GOSUMDB=off GOTOOLCHAIN=local GOTELEMETRY=off GOMAXPROCS=2
    export GOCACHE="${DSR_TEST_GO_CACHE:-/tmp/dsr-test-go-workspace-cache}"
    gh() { return 1; }
    local calls='' mutation=false
    go() {
        printf '%s\n' "$*" >> "$calls"
        jq -nc --args '$ARGS.positional' -- "$@" >> "$calls.jsonl" || return 1
        local code=0
        "$real_go" "$@" || code=$?
        if $mutation && [[ "$1" == build && $code == 0 && "${GOWORK:-off}" != off ]]; then
            printf '\n// changed during compilation\n' >> "$GOWORK"
        fi
        return "$code"
    }
    workspace_check() {
        local label="$1"; shift
        if "$@"; then passed=$((passed + 1)); printf 'PASS: %s\n' "$label"
        else failed=$((failed + 1)); printf 'FAIL: %s\n' "$label" >&2; fi
    }
    workspace_equal() { [[ "$1" == "$2" ]]; }
    workspace_commit() {
        git -C "$work/upstream" add . &&
            git -C "$work/upstream" commit -qm "$1"
    }
    workspace_build() {
        local name="$1" subdir="$2"; shift 2
        calls="$work/$name.calls"
        : > "$calls"
        status=0
        install_source_build example/workspace-fixture HEAD go app "$work/$name" \
            --allow-build --subdir "$subdir" --bin helper --bin app --timeout 60 "$@" \
            > "$work/$name.json" 2> "$work/$name.log" || status=$?
    }
    workspace_refused() {
        local name="$1" subdir="$2" label="$3"
        workspace_build "$name" "$subdir"
        workspace_check "$label" workspace_equal "$status" 4
        workspace_check "$label before package resolution or compilation" \
            bash -c '! grep -Eq "^(list|build) " "$1"' _ "$calls"
        workspace_check "$label publishes no source receipt" test ! -e "$work/$name/receipt.json"
    }
    mkdir -p "$work/upstream/app/cmd/app" "$work/upstream/app/cmd/helper" \
        "$work/upstream/app/vendor" "$work/upstream/vendor" "$work/upstream/shared" \
        "$work/ambient" "$work/outside" || return 1
    git init -q -b main "$work/upstream" || return 1
    git -C "$work/upstream" config user.name 'DSR Go workspace fixture'
    git -C "$work/upstream" config user.email 'workspace@example.invalid'
    git config --file "$GIT_CONFIG_GLOBAL" \
        url."file://$work/upstream".insteadOf https://github.com/example/workspace-fixture.git
    cat > "$work/upstream/app/go.mod" <<'MOD'
module example.invalid/workspace-app
go 1.22
require example.invalid/shared v0.0.0
MOD
    cat > "$work/upstream/shared/go.mod" <<'MOD'
module example.invalid/shared
go 1.22
MOD
    printf 'package shared\nconst Message = "pinned-sibling"\n' > "$work/upstream/shared/shared.go"
    cat > "$work/upstream/app/cmd/app/main.go" <<'GO'
package main
import ("fmt"; "example.invalid/shared")
func main() { fmt.Println("app-" + shared.Message) }
GO
    cat > "$work/upstream/app/cmd/helper/main.go" <<'GO'
package main
import ("fmt"; "example.invalid/shared")
func main() { fmt.Println("helper-" + shared.Message) }
GO
    printf 'go 1.22\nuse (\n ./app\n ./shared\n)\n' > "$work/upstream/go.work"
    : > "$work/upstream/app/go.sum"
    : > "$work/upstream/go.work.sum"
    # Go ignores a member's vendor directory in workspace mode. Its presence
    # must not switch an admitted workspace to that unrelated module inventory.
    printf 'not the workspace vendor inventory\n' > "$work/upstream/app/vendor/modules.txt"
    printf '# legacy.example/dependency v1.0.0\n## explicit; go 1.22\n' > "$work/upstream/vendor/modules.txt"
    printf 'go 1.22\nuse ../outside\n' > "$work/ambient/go.work"
    printf 'module example.invalid/outside\ngo 1.22\n' > "$work/outside/go.mod"
    if [[ "$mode" == tags ]]; then
        local member
        for member in app helper; do
            printf '//go:build cli.feature && sqlite\n\npackage main\nimport ("fmt"; "example.invalid/shared")\nfunc main() { fmt.Println("%s-" + shared.Message) }\n' \
                "$member" > "$work/upstream/app/cmd/$member/main.go"
        done
    fi
    workspace_commit 'Pinned sibling workspace' || return 1
    pin=$(git -C "$work/upstream" rev-parse HEAD) || return 1
    base_work_hash=$(_isb_sha256 "$work/upstream/go.work") || return 1
    if [[ "$mode" == tags ]]; then
        GOFLAGS=-tags=cli.feature,sqlite workspace_build ambient-tags app
        workspace_check 'ambient Go tags cannot select a source executable' workspace_equal "$status" 6
        workspace_check 'excluded package produces no source receipt' test ! -e "$work/ambient-tags/receipt.json"
        GOFLAGS=-buildmode=archive GOWORK="$work/ambient/go.work" GOOS=windows GOARCH=arm64 \
            workspace_build selected-tags app --go-tag cli.feature --go-tag sqlite
        workspace_check 'declared Go tags build the real pinned executable family offline' workspace_equal "$status" 0
        workspace_check 'tag-selected primary runs the pinned sibling dependency' workspace_equal \
            "$("$work/selected-tags/output/bin/app" 2>/dev/null)" app-pinned-sibling
        workspace_check 'tag-selected companion runs its own package' workspace_equal \
            "$("$work/selected-tags/output/bin/helper" 2>/dev/null)" helper-pinned-sibling
        workspace_check 'source receipt retains tag order, commit and workspace evidence' jq -e --arg pin "$pin" '
            .go_tags == ["cli.feature","sqlite"] and .source_commit == $pin and
            .go_workspace.path == "go.work" and [.binaries[].name] == ["helper","app"]
        ' "$work/selected-tags.json"
        workspace_check 'every Go list and build receives the same single literal tag list' jq -se '
            [.[] | select(.[0] == "list" or .[0] == "build")] as $calls |
            ($calls | length) == 4 and all($calls[];
                ([.[] | select(. == "-tags")] | length) == 1 and
                .[(index("-tags") + 1)] == "cli.feature,sqlite")
        ' "$work/selected-tags.calls.jsonl"
        mkdir -p "$work/installer-config/repos.d" || return 1
        printf '%s\n' '{"tool_name":"go-tags","repo":"example/workspace-fixture","binary_name":"app","language":"go","source_subdir":"app","source_go_tags":["cli.feature","sqlite"],"workspace_binaries":["helper","app"]}' \
            > "$work/installer-config/repos.d/go-tags.yaml"
        local installer
        installer=$(
            export DSR_CONFIG_DIR="$work/installer-config" DSR_INSTALLER_DIR="$work/generated"
            unset DSR_CONFIG_FILE DSR_REPOS_FILE ACT_REPOS_DIR
            # shellcheck source=../../src/install_gen.sh
            source "$ROOT/src/install_gen.sh" || exit 3
            install_gen_create go-tags
        ) 2> "$work/generation.log" || return $?
        status=0
        (
            export -f gh
            GOFLAGS=-buildmode=archive bash "$installer" --from-source --source-ref "$pin" \
                --source-timeout 60 --dir "$work/installed" --non-interactive --yes --json
        ) > "$work/generated-install.json" 2> "$work/generated-install.log" || status=$?
        workspace_check 'generated Bash installer builds and installs the tag-selected family' workspace_equal "$status" 0
        workspace_check 'generated installer reports the admitted tags and exact source commit' jq -e --arg pin "$pin" '
            .status == "success" and .method == "source" and .source.go_tags == ["cli.feature","sqlite"] and
            .source.source_commit == $pin and [.source.binaries[].name] == ["helper","app"]
        ' "$work/generated-install.json"
        workspace_check 'generated installer primary executes the selected source bytes' workspace_equal \
            "$("$work/installed/app" 2>/dev/null)" app-pinned-sibling
        workspace_check 'generated installer companion is committed with its primary' workspace_equal \
            "$("$work/installed/helper" 2>/dev/null)" helper-pinned-sibling
        local invalid case_index=0
        for invalid in '' 'cli.feature,sqlite' 'two tags' '--race' 'cli/feature' $'cli\n' 'cli;echo'; do
            case_index=$((case_index + 1))
            workspace_build "invalid-tag-$case_index" app --go-tag "$invalid"
            workspace_check "invalid Go tag $case_index is rejected before acquisition" \
                workspace_equal "$status" 4
            workspace_check "invalid Go tag $case_index creates no destination" test ! -e "$work/invalid-tag-$case_index"
        done
        workspace_build duplicate-tags app --go-tag cli.feature --go-tag cli.feature
        workspace_check 'duplicate Go tags are rejected rather than silently normalized' workspace_equal "$status" 4
        workspace_check 'duplicate Go tags never start acquisition' test ! -e "$work/duplicate-tags"
        local -a too_many=()
        for ((case_index=0; case_index<65; case_index++)); do too_many+=(--go-tag "tag$case_index"); done
        workspace_build too-many-tags app "${too_many[@]}"
        workspace_check 'more than 64 Go tags are rejected before acquisition' workspace_equal "$status" 4
        printf -v invalid '%0129d' 0
        workspace_build long-tag app --go-tag "$invalid"
        workspace_check 'Go tags longer than 128 characters are rejected' workspace_equal "$status" 4
        status=0
        install_source_build example/workspace-fixture HEAD rust app "$work/non-go-tags" \
            --allow-build --go-tag cli > "$work/non-go-tags.json" 2> "$work/non-go-tags.log" || status=$?
        workspace_check 'Go tag options cannot be silently ignored by another language' workspace_equal "$status" 4
        workspace_check 'non-Go tag rejection precedes acquisition' test ! -e "$work/non-go-tags"
        printf 'Go source tag tests: %s passed, %s failed\n' "$passed" "$failed"
        [[ $failed -eq 0 ]]; return $?
    fi
    GOWORK="$work/ambient/go.work" GOFLAGS=-buildmode=archive GO111MODULE=off GOOS=windows GOARCH=arm64 \
        workspace_build siblings app
    workspace_check 'committed sibling workspace builds offline despite hostile ambient Go selection' workspace_equal "$status" 0
    workspace_check 'primary executes code from the pinned sibling module' workspace_equal \
        "$("$work/siblings/output/bin/app" 2>/dev/null)" app-pinned-sibling
    workspace_check 'companion executes its own package with the same pinned sibling' workspace_equal \
        "$("$work/siblings/output/bin/helper" 2>/dev/null)" helper-pinned-sibling
    workspace_check 'workspace source receipt binds the real commit, workspace and both module files' jq -e \
        --arg pin "$pin" --arg sha "$base_work_hash" '
        .source_commit == $pin and .method == "source" and .signed_release == false and
        .go_workspace.path == "go.work" and .go_workspace.sha256 == $sha and
        ([.go_workspace.modules[] | .path] | sort) == ["app","shared"] and
        all(.go_workspace.modules[]; (.go_mod_sha256 | test("^[0-9a-f]{64}$"))) and
        [.binaries[].name] == ["helper","app"]' "$work/siblings.json"
    workspace_check 'workspace receipt contains no private absolute source paths' jq -e --arg root "$work" \
        '.go_workspace | tostring | contains($root) | not' "$work/siblings.json"
    workspace_check 'workspace mode keeps readonly dependency resolution' grep -q '^build -mod=readonly ' "$calls"
    workspace_check 'legacy root vendor data is not mistaken for workspace vendoring' jq -e \
        '.go_workspace.vendor == false' "$work/siblings.json"
    workspace_check 'empty committed module and workspace checksum files remain valid' \
        test -f "$work/siblings/source/go.work.sum"

    printf 'go.work text eol=crlf\n*.mod text eol=crlf\n' > "$work/upstream/.gitattributes"
    workspace_commit 'Committed Go metadata with checkout line-ending conversion' || return 1
    workspace_build crlf app
    workspace_check 'Git CRLF checkout conversion preserves committed Go workspace admission' workspace_equal "$status" 0
    workspace_check 'line-ending fixture actually checks out CRLF metadata' grep -q $'\r' "$work/crlf/source/go.work"
    workspace_check 'workspace receipt hashes the actual parsed CRLF bytes' jq -e \
        --arg sha "$(_isb_sha256 "$work/crlf/source/go.work")" '.go_workspace.sha256 == $sha' "$work/crlf.json"
    workspace_check 'CRLF workspace builds a genuine native executable' workspace_equal \
        "$("$work/crlf/output/bin/app" 2>/dev/null)" app-pinned-sibling

    # A workspace replacement supersedes the main module's obsolete local
    # replacement; rejecting the ignored path would break a valid workspace.
    printf '\nreplace example.invalid/shared => ../../outside\n' >> "$work/upstream/app/go.mod"
    printf 'go 1.22\nuse ./app\nreplace example.invalid/shared => ./shared\n' > "$work/upstream/go.work"
    workspace_commit 'Workspace replacement selects pinned sibling' || return 1
    workspace_build replacement app
    workspace_check 'workspace-local replacement overrides ignored module replacement' workspace_equal "$status" 0
    workspace_check 'replacement source family executes the committed dependency' workspace_equal \
        "$("$work/replacement/output/bin/helper" 2>/dev/null)" helper-pinned-sibling

    printf 'go 1.22\nuse ./app\n' > "$work/upstream/go.work"
    workspace_commit 'Unconfined active module replacement' || return 1
    workspace_refused outside-replacement app 'active local replacement outside the fetched checkout is refused'
    printf 'go 1.22\nuse (\n ./app\n ../../outside\n)\n' > "$work/upstream/go.work"
    workspace_commit 'Unconfined workspace member' || return 1
    workspace_refused outside-use app 'workspace use outside the fetched checkout is refused'

    printf 'go 1.22\nuse ./app\nreplace example.invalid/shared => ./shared\n' > "$work/upstream/go.work"
    ln -s shared "$work/upstream/shared-link" || return 1
    printf 'go 1.22\nuse (\n ./app\n ./shared-link\n)\n' > "$work/upstream/go.work"
    workspace_commit 'Linked workspace member' || return 1
    workspace_refused linked-use app 'symlinked workspace member cannot change source custody'
    printf 'go 1.22\nuse (\n ./app\n ./missing\n)\n' > "$work/upstream/go.work"
    workspace_commit 'Missing workspace member' || return 1
    workspace_refused missing-use app 'missing committed workspace module is refused'

    printf 'deliberately invalid outer workspace\n' > "$work/upstream/go.work"
    cat > "$work/upstream/app/go.mod" <<'MOD'
module example.invalid/workspace-app
go 1.22
require example.invalid/shared v0.0.0
MOD
    mv "$work/upstream/app/vendor" "$work/upstream/app/member-vendor-evidence" || return 1
    printf 'go 1.22\nuse (\n .\n ../shared\n)\n' > "$work/upstream/app/go.work"
    workspace_commit 'Nearest nested workspace' || return 1
    workspace_build nearest app
    workspace_check 'nearest committed workspace takes precedence over an invalid ancestor' workspace_equal "$status" 0
    workspace_check 'nested workspace admits parent-relative sibling paths inside the checkout' jq -e \
        '.go_workspace.path == "app/go.work" and any(.go_workspace.modules[]; .path == "shared")' "$work/nearest.json"
    workspace_check 'nested workspace executable uses the selected sibling' workspace_equal \
        "$("$work/nearest/output/bin/app" 2>/dev/null)" app-pinned-sibling
    mutation=true
    workspace_build changed-workspace app
    mutation=false
    workspace_check 'a real successful compile cannot attest a modified workfile' workspace_equal "$status" 6
    workspace_check 'changed tracked workspace leaves no successful source receipt' test ! -e "$work/changed-workspace/receipt.json"

    # A workspace root is not required to be a Go module itself. The family
    # selects two command modules by their conventional cmd/<name> directories.
    mkdir -p "$work/upstream/cmd/app" "$work/upstream/cmd/helper" || return 1
    printf 'module example.invalid/root-app\ngo 1.22\n' > "$work/upstream/cmd/app/go.mod"
    printf 'module example.invalid/root-helper\ngo 1.22\n' > "$work/upstream/cmd/helper/go.mod"
    cp "$work/upstream/app/cmd/app/main.go" "$work/upstream/cmd/app/main.go" || return 1
    cp "$work/upstream/app/cmd/helper/main.go" "$work/upstream/cmd/helper/main.go" || return 1
    printf 'go 1.22\nuse (\n ./cmd/app\n ./cmd/helper\n ./shared\n)\n' > "$work/upstream/go.work"
    workspace_commit 'Moduleless executable-family workspace root' || return 1
    workspace_build moduleless .
    workspace_check 'moduleless workspace root builds command modules as a complete family' workspace_equal "$status" 0
    workspace_check 'moduleless workspace records every selected module' jq -e \
        '([.go_workspace.modules[].path] | sort) == ["cmd/app","cmd/helper","shared"]' "$work/moduleless.json"
    workspace_check 'moduleless workspace primary runs' workspace_equal \
        "$("$work/moduleless/output/bin/app" 2>/dev/null)" app-pinned-sibling
    workspace_check 'moduleless workspace companion runs' workspace_equal \
        "$("$work/moduleless/output/bin/helper" 2>/dev/null)" helper-pinned-sibling

    # Generate the vendor inventory with real Go, then compile only from the
    # pinned vendor and workspace sources under the normal installer engine.
    calls="$work/vendor-prepare.calls"
    (cd "$work/upstream" && GOENV=off GOFLAGS='' GO111MODULE=on GOWORK="$work/upstream/go.work" \
        "$real_go" work vendor) > "$work/vendor-prepare.log" 2>&1 || return 1
    workspace_commit 'Committed workspace vendor inventory' || return 1
    workspace_build vendored .
    workspace_check 'committed workspace vendor inventory supports offline family builds' workspace_equal "$status" 0
    workspace_check 'workspace vendor selection is explicit' grep -q '^build -mod=vendor ' "$calls"
    workspace_check 'vendored workspace binary still binds the committed sibling' workspace_equal \
        "$("$work/vendored/output/bin/helper" 2>/dev/null)" helper-pinned-sibling

    # Vendoring snapshots a replacement's bytes. Its original checkout is no
    # longer a build input and need not exist on the installer's machine.
    mkdir -p "$work/vendor-original" || return 1
    cp "$work/upstream/shared/go.mod" "$work/upstream/shared/shared.go" "$work/vendor-original/" || return 1
    printf 'module example.invalid/root-app\ngo 1.22\nrequire example.invalid/shared v0.0.0\n' > "$work/upstream/cmd/app/go.mod"
    printf 'module example.invalid/root-helper\ngo 1.22\nrequire example.invalid/shared v0.0.0\n' > "$work/upstream/cmd/helper/go.mod"
    printf 'go 1.22\nuse (\n ./cmd/app\n ./cmd/helper\n)\nreplace example.invalid/shared => ../vendor-original\n' > "$work/upstream/go.work"
    (cd "$work/upstream" && GOENV=off GOFLAGS='' GO111MODULE=on GOWORK="$work/upstream/go.work" \
        "$real_go" work vendor) > "$work/vendor-original-prepare.log" 2>&1 || return 1
    workspace_commit 'Self-contained vendor tree with an unavailable original replacement' || return 1
    mv "$work/vendor-original" "$work/vendor-original-unavailable" || return 1
    workspace_build vendored-absent .
    workspace_check 'committed workspace vendor builds without the original local replacement checkout' workspace_equal "$status" 0
    workspace_check 'vendor receipt binds its committed inventory and omits inactive replacement paths' jq -e \
        --arg sha "$(_isb_sha256 "$work/vendored-absent/source/vendor/modules.txt")" '
        .go_workspace.vendor == true and .go_workspace.vendor_modules_sha256 == $sha and
        .go_workspace.local_replacements == []' "$work/vendored-absent.json"
    workspace_check 'self-contained vendored executable runs the pinned dependency bytes' workspace_equal \
        "$("$work/vendored-absent/output/bin/app" 2>/dev/null)" app-pinned-sibling
    printf 'Go workspace source tests: %s passed, %s failed\n' "$passed" "$failed"
    [[ $failed -eq 0 ]]
)

if [[ "${1:-}" == --go-workspaces-only || "${1:-}" == --go-tags-only ]]; then
    if [[ "$1" == --go-tags-only ]]; then test_go_workspaces tags
    else test_go_workspaces; fi
    exit $?
fi

test_source_credentials() {
    local dependency
    for dependency in python3 openssl git jq; do
        command -v "$dependency" >/dev/null 2>&1 || { printf 'SKIP: Git HTTPS credentials require %s\n' "$dependency"; return 3; }
    done
    python3 -I - "$SOURCE_MODULE" <<'PY'
import base64
from http.server import BaseHTTPRequestHandler
import json
import os
from pathlib import Path
import shutil
import socket
import socketserver
import ssl
import subprocess
import sys
import tempfile
import threading
from urllib.parse import urlsplit

module = Path(sys.argv[1]).resolve()
work = Path(tempfile.mkdtemp(prefix='dsr-source-git-credentials-')).resolve()
print('Git HTTPS source fixtures retained at: ' + str(work), flush=True)
git = shutil.which('git')
bash = shutil.which('bash')
passed = failed = 0

def check(label, condition):
    global passed, failed
    if condition:
        passed += 1
        print('PASS: ' + label, flush=True)
    else:
        failed += 1
        print('FAIL: ' + label, flush=True)

env = dict(os.environ)
if shutil.which('rustup') and not env.get('RUSTUP_HOME'):
    # Isolate Git credentials without hiding the installed compiler from rustup.
    env['RUSTUP_HOME'] = subprocess.check_output(['rustup', 'show', 'home'], text=True).strip()
for name in list(env):
    if (name.lower().endswith('_proxy') or name.startswith('GIT_') or
            name in ('DSR_GH_TOKEN', 'GITHUB_TOKEN', 'GH_TOKEN', 'GH_HOST',
                     'DSR_INSTALLER_GIT_TOKEN', 'DSR_INSTALLER_GIT_REPOSITORY')):
        env.pop(name)
env.update(HOME=str(work / 'home'), GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL='/dev/null')
(work / 'home').mkdir()
upstream = work / 'upstream'
subprocess.run([git, 'init', '-q', '-b', 'main', str(upstream)], env=env, check=True)
(upstream / 'src').mkdir()
(upstream / 'Cargo.toml').write_text('[package]\nname="private_fixture"\nversion="1.0.0"\nedition="2021"\n')
(upstream / 'Cargo.lock').write_text('version = 4\n\n[[package]]\nname = "private_fixture"\nversion = "1.0.0"\n')
(upstream / 'src/main.rs').write_text('fn main() { println!("private-source-fixture"); }\n')
subprocess.run([git, '-C', str(upstream), 'add', '.'], env=env, check=True)
subprocess.run([git, '-C', str(upstream), '-c', 'user.name=DSR Fixture',
                '-c', 'user.email=dsr-fixture@example.invalid', 'commit', '-qm', 'private source'], env=env, check=True)
subprocess.run([git, '-C', str(upstream), '-c', 'user.name=DSR Fixture',
                '-c', 'user.email=dsr-fixture@example.invalid', 'tag', '-a', 'v1.0.0', '-m', 'source tag'], env=env, check=True)
pin = subprocess.check_output([git, '-C', str(upstream), 'rev-parse', 'HEAD'], env=env, text=True).strip()
remotes = work / 'remotes'
(remotes / 'example').mkdir(parents=True)
subprocess.run([git, 'clone', '-q', '--bare', str(upstream), str(remotes / 'example/source-fixture.git')], env=env, check=True)
backend = Path(subprocess.check_output([git, '--exec-path'], env=env, text=True).strip()) / 'git-http-backend'
if not backend.is_file():
    raise SystemExit('Real Git HTTP backend is required')
cert, key = work / 'certificate.pem', work / 'fixture-key.pem'
with (work / 'openssl.log').open('wb') as log:
    subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
                    '-keyout', str(key), '-out', str(cert), '-subj', '/CN=github.com',
                    '-addext', 'subjectAltName=DNS:github.com,DNS:other.example.invalid'],
                   check=True, stdout=log, stderr=log)
key.chmod(0o600)
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain(cert, key)
state = {'expected': '', 'mode': 'private', 'requests': [], 'connects': [], 'errors': []}

class Endpoint(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *args):
        pass

    def response(self, status, body=b'', headers=None):
        self.send_response(status)
        for name, value in (headers or {}).items():
            if name.lower() not in ('content-length', 'connection'):
                self.send_header(name, value)
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Connection', 'close')
        self.end_headers()
        self.wfile.write(body)
        self.close_connection = True

    def route(self):
        authorization = self.headers.get('Authorization', '')
        correct = authorization == 'Basic ' + base64.b64encode(('x-access-token:' + state['expected']).encode()).decode()
        state['requests'].append({'host': self.target_host, 'path': self.path,
                                  'has_authorization': bool(authorization), 'selected_account': correct})
        if self.target_host != 'github.com':
            return self.response(403)
        if state['mode'] != 'anonymous' and not correct:
            return self.response(401, headers={'WWW-Authenticate': 'Basic realm="owned Git fixture"'})
        if state['mode'] == 'redirect':
            return self.response(302, headers={'Location': 'https://other.example.invalid' + self.path})
        if state['mode'] == 'redirect-repository':
            return self.response(302, headers={'Location': 'https://github.com/unrelated/project.git/info/refs?service=git-upload-pack'})
        url = urlsplit(self.path)
        if not url.path.startswith('/example/source-fixture.git/'):
            return self.response(404)
        incoming = self.rfile.read(int(self.headers.get('Content-Length', '0')))
        backend_env = dict(env, GIT_PROJECT_ROOT=str(remotes), GIT_HTTP_EXPORT_ALL='1',
                           REQUEST_METHOD=self.command, PATH_INFO=url.path, QUERY_STRING=url.query,
                           CONTENT_TYPE=self.headers.get('Content-Type', ''), CONTENT_LENGTH=str(len(incoming)),
                           SERVER_PROTOCOL='HTTP/1.1', REMOTE_USER='fixture',
                           HTTP_GIT_PROTOCOL=self.headers.get('Git-Protocol', ''))
        result = subprocess.run([str(backend)], env=backend_env, input=incoming, capture_output=True, timeout=15)
        if result.returncode:
            state['errors'].append('git-http-backend failed')
            return self.response(500)
        header, body = result.stdout.split(b'\r\n\r\n', 1)
        fields = dict(line.decode('iso-8859-1').split(': ', 1) for line in header.split(b'\r\n'))
        status = int(fields.pop('Status', '200 OK').split()[0])
        return self.response(status, body, fields)

    do_GET = route
    do_POST = route

class Proxy(socketserver.BaseRequestHandler):
    def handle(self):
        try:
            self.request.settimeout(15)
            data = b''
            while not data.endswith(b'\r\n\r\n'):
                block = self.request.recv(1)
                if not block or len(data) > 8192:
                    return
                data += block
            fields = data.split(b'\r\n', 1)[0].split()
            if len(fields) != 3 or fields[0] != b'CONNECT':
                return
            host = fields[1].decode()
            state['connects'].append(host)
            if host not in ('github.com:443', 'other.example.invalid:443'):
                self.request.sendall(b'HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n')
                return
            self.request.sendall(b'HTTP/1.1 200 Connection established\r\n\r\n')
            with tls.wrap_socket(self.request, server_side=True) as secure:
                class BoundEndpoint(Endpoint):
                    target_host = host.rsplit(':', 1)[0]
                BoundEndpoint(secure, self.client_address, self.server)
        except (BrokenPipeError, ConnectionResetError, ssl.SSLError, socket.timeout):
            pass  # Certificate and redirect refusals can close the client early.
        except Exception as error:
            state['errors'].append(type(error).__name__ + ': ' + str(error))

class Server(socketserver.ThreadingTCPServer):
    daemon_threads = True
    allow_reuse_address = True

server = Server(('127.0.0.1', 0), Proxy)
threading.Thread(target=server.serve_forever, daemon=True).start()
proxy = 'http://127.0.0.1:' + str(server.server_address[1])
env.update(HTTPS_PROXY=proxy, https_proxy=proxy, HTTP_PROXY=proxy, http_proxy=proxy,
           ALL_PROXY='', all_proxy='', NO_PROXY='', no_proxy='', GIT_SSL_CAINFO=str(cert))
bin_dir = work / 'bin'
git_only = work / 'git-only'
bin_dir.mkdir(); git_only.mkdir()
git_wrapper = '''#!/bin/sh
printf '%s\\n' "$@" >> "$DSR_TEST_GIT_ARGV"
exec "$DSR_TEST_REAL_GIT" "$@"
'''
for directory in (bin_dir, git_only):
    (directory / 'git').write_text(git_wrapper)
    (directory / 'git').chmod(0o755)
    (directory / 'jq').symlink_to(shutil.which('jq'))
(bin_dir / 'gh').write_text('''#!/bin/sh
printf '%s %s\\n' "${GH_HOST:-}" "$*" >> "$DSR_TEST_GH_LOG"
test "$*" = 'auth token --hostname github.com' && test "${GH_HOST:-}" = github.com || exit 1
test -n "${DSR_TEST_STORED_TOKEN:-}" || exit 1
printf '%s\\n' "$DSR_TEST_STORED_TOKEN"
''')
(bin_dir / 'gh').chmod(0o755)
ambient_helper = work / 'ambient-credential'
ambient_helper.write_text('''#!/bin/sh
test "$1" = get || exit 0
printf '%s\\n' 'username=x-access-token' 'password=ambient-fixture-secret'
''')
ambient_helper.chmod(0o755)
env.update(PATH=str(bin_dir) + os.pathsep + env['PATH'], DSR_TEST_REAL_GIT=git,
           GH_HOST='enterprise.example.invalid')
tokens = ('dsr-fixture-secret', 'ci-fixture-secret', 'cli-fixture-secret', 'stored-fixture-secret', 'ambient-fixture-secret')

def run(label, selected=None, expected='', mode='private', configuration='', no_gh=False, ref='refs/tags/v1.0.0', build=False, tracing=False, netrc=False):
    case = work / label
    case.mkdir()
    state.update(expected=expected, mode=mode, requests=[], connects=[], errors=[])
    config = case / 'gitconfig'
    config.write_text(configuration)
    selected_env = dict(env, GIT_CONFIG_GLOBAL=str(config), DSR_TEST_GIT_ARGV=str(case / 'git-argv'),
                        DSR_TEST_GH_LOG=str(case / 'gh-lookup'), DSR_GH_TOKEN='', GITHUB_TOKEN='', GH_TOKEN='',
                        DSR_TEST_STORED_TOKEN='', GIT_TRACE=str(case / 'git-trace'),
                        GIT_TRACE_CURL=str(case / 'git-curl-trace'), GIT_TRACE_REDACT='0', GIT_CURL_VERBOSE='1',
                        DSR_INSTALLER_GIT_TOKEN='caller-sentinel', DSR_INSTALLER_GIT_REPOSITORY='caller/repository')
    selected_env.update(selected or {})
    if netrc:
        credential_directory = case / 'credential-home'
        credential_directory.mkdir()
        netrc_file = credential_directory / '.netrc'
        netrc_file.write_text('machine github.com login x-access-token password ambient-fixture-secret\n')
        netrc_file.chmod(0o600)
        selected_env['HOME'] = str(credential_directory)
    if no_gh:
        selected_env['PATH'] = str(git_only)
    command = '''source "$1" || exit $?
if [[ "$4" == build ]]; then
    install_source_build example/source-fixture "$3" rust private_fixture "$2/build" --allow-build --timeout 60
else
    if [[ "$5" == tracing ]]; then set -x; fi
    _isb_checkout example/source-fixture "$3" "$2/source"
    checkout_status=$?
    if [[ "$5" == tracing ]]; then
        tracing_flags=$-; set +x
        [[ "$tracing_flags" == *x* && "$DSR_INSTALLER_GIT_TOKEN" == caller-sentinel &&
           "$DSR_INSTALLER_GIT_REPOSITORY" == caller/repository && "$GIT_CONFIG_GLOBAL" == "$2/gitconfig" &&
           "$GIT_TRACE_REDACT" == 0 && "$GH_HOST" == enterprise.example.invalid ]] || exit 99
        printf 'caller-state-preserved\\n'
    fi
    exit "$checkout_status"
fi
'''
    result = subprocess.run([bash, '-c', command, '_', str(module), str(case), ref,
                             'build' if build else 'checkout', 'tracing' if tracing else 'quiet'],
                            env=selected_env, capture_output=True, timeout=90)
    (case / 'stdout').write_bytes(result.stdout); (case / 'stderr').write_bytes(result.stderr)
    (case / 'transport.json').write_text(json.dumps({'requests': state['requests'], 'connects': state['connects'], 'errors': state['errors']}, indent=2))
    check(label + ': real Git HTTP backend has no fixture error', not state['errors'])
    return result, case

def pinned(result, case):
    if result.returncode or not (case / 'source/src/main.rs').is_file():
        return False
    current = subprocess.check_output([git, '-C', str(case / 'source'), 'rev-parse', 'HEAD'], env=env, text=True).strip()
    return current == pin and (case / 'source/src/main.rs').read_bytes() == (upstream / 'src/main.rs').read_bytes()

def no_persisted_token(case):
    needles = [value.encode() for value in tokens]
    needles += [base64.b64encode(('x-access-token:' + value).encode()) for value in tokens]
    paths = [path for name in ('source', 'build') for path in (case / name).rglob('*') if path.is_file()]
    paths += [case / name for name in ('stdout', 'stderr', 'git-argv', 'git-trace', 'git-curl-trace') if (case / name).is_file()]
    return not any(needle in path.read_bytes() for path in paths for needle in needles)

try:
    ambient = '[credential]\n\thelper = ' + json.dumps(str(ambient_helper)) + '\n'
    poison = '[url "https://other.example.invalid/"]\n\tinsteadOf = https://github.com/\n' + ambient
    for label, selected, expected in (
        ('dsr', dict(DSR_GH_TOKEN=tokens[0], GITHUB_TOKEN=tokens[1], GH_TOKEN=tokens[2], DSR_TEST_STORED_TOKEN=tokens[3]), tokens[0]),
        ('github', dict(GITHUB_TOKEN=tokens[1], GH_TOKEN=tokens[2], DSR_TEST_STORED_TOKEN=tokens[3]), tokens[1]),
        ('gh', dict(GH_TOKEN=tokens[2], DSR_TEST_STORED_TOKEN=tokens[3]), tokens[2]),
        ('stored', dict(DSR_TEST_STORED_TOKEN=tokens[3]), tokens[3]),
    ):
        result, case = run(label, selected, expected, configuration=poison)
        check(label + ': selected account fetches and peels the real annotated Git tag', pinned(result, case))
        check(label + ': credential reaches only the requested GitHub repository', bool(state['requests']) and
              all(row['host'] == 'github.com' and row['path'].startswith('/example/source-fixture.git/') and
                  (not row['has_authorization'] or row['selected_account']) for row in state['requests']))
        check(label + ': no token in checkout, logs, trace or real Git argv', no_persisted_token(case))
        lookup = (case / 'gh-lookup').read_text() if (case / 'gh-lookup').exists() else ''
        check(label + ': explicit tokens never probe a stored account',
              lookup == ('github.com auth token --hostname github.com\n' if label == 'stored' else ''))
    result, case = run('without-gh', dict(DSR_GH_TOKEN=tokens[0]), tokens[0], no_gh=True, ref=pin)
    check('explicit token works without gh and preserves the exact commit pin', pinned(result, case))
    result, case = run('invalid-explicit', dict(DSR_GH_TOKEN='invalid-fixture-token', GH_TOKEN=tokens[4]), tokens[4], configuration=ambient)
    check('invalid explicit token cannot fall back to ambient helper or GH_TOKEN', result.returncode == 8 and not (case / 'source/src/main.rs').exists())
    check('invalid explicit token never authenticates through another account', not any(row['selected_account'] for row in state['requests']))
    result, case = run('netrc-precedence', dict(DSR_GH_TOKEN=tokens[0]), tokens[0], netrc=True)
    check('selected source credential takes precedence over libcurl netrc credentials', pinned(result, case) and
          all(not row['has_authorization'] or row['selected_account'] for row in state['requests']))
    result, case = run('netrc-invalid-explicit', dict(DSR_GH_TOKEN='invalid-fixture-token'), tokens[4], netrc=True)
    check('invalid explicit token cannot install through a different netrc account', result.returncode == 8 and not (case / 'source/src/main.rs').exists())
    for label in ('redirect', 'redirect-repository'):
        result, case = run(label, dict(DSR_GH_TOKEN=tokens[0]), tokens[0], mode=label)
        check(label + ': authenticated redirect is refused before source checkout', result.returncode == 8 and not (case / 'source/src/main.rs').exists())
        check(label + ': no other origin or repository receives a request', all(
            row['host'] == 'github.com' and row['path'].startswith('/example/source-fixture.git/') for row in state['requests']))
    result, case = run('bad-certificate', dict(DSR_GH_TOKEN=tokens[0], GIT_SSL_CAINFO=str(work / 'missing-ca'), GIT_SSL_NO_VERIFY='1'), tokens[0])
    check('explicit token never disables HTTPS certificate validation', result.returncode == 8 and not any(row['has_authorization'] for row in state['requests']))
    result, case = run('malformed-token', dict(DSR_GH_TOKEN='bad\nusername=other'), tokens[0])
    check('credential protocol injection is refused before any Git network request', result.returncode == 8 and not state['requests'] and not state['connects'])
    result, case = run('anonymous', mode='anonymous', no_gh=True)
    check('Git-only anonymous checkout remains available', pinned(result, case))
    result, case = run('ambient-helper', expected=tokens[4], configuration=ambient, no_gh=True)
    check('Git-only custom credential helper remains available', pinned(result, case))
    rewrite = '[url "' + upstream.as_uri() + '"]\n\tinsteadOf = https://github.com/example/source-fixture.git\n'
    result, case = run('ambient-url-policy', configuration=rewrite, no_gh=True)
    check('Git-only URL policy still uses the real local Git transport', pinned(result, case) and not state['requests'])
    result, case = run('caller-state', dict(DSR_GH_TOKEN=tokens[0]), tokens[0], tracing=True)
    check('authenticated checkout preserves caller environment and tracing state', pinned(result, case) and result.stdout == b'caller-state-preserved\n')
    check('shell tracing cannot expose the selected source token', no_persisted_token(case))
    if shutil.which('cargo', path=env['PATH']) and shutil.which('rustc', path=env['PATH']):
        result, case = run('private-build', dict(DSR_GH_TOKEN=tokens[0]), tokens[0], build=True)
        check('private pinned source completes a genuine Rust source build', result.returncode == 0)
        receipt = json.loads(result.stdout) if result.returncode == 0 else {}
        payload = Path(receipt.get('path', str(case / 'missing')))
        check('private source receipt binds the fetched commit and locally built executable',
              receipt.get('source_commit') == pin and receipt.get('method') == 'source' and receipt.get('signed_release') is False and payload.is_file())
        check('private source executable actually runs', payload.is_file() and
              subprocess.check_output([str(payload)], env=env).strip() == b'private-source-fixture')
        check('private build evidence never stores the selected Git token', no_persisted_token(case))
    else:
        print('SKIP: genuine private Rust build requires cargo and rustc; Git HTTPS checks ran', flush=True)
finally:
    server.shutdown(); server.server_close()
print('Git HTTPS source credentials: %d passed, %d failed' % (passed, failed), flush=True)
sys.exit(0 if failed == 0 else 1)
PY
}

if [[ $# -eq 0 ]]; then
    workspace_status=0
    test_go_workspaces || workspace_status=$?
    [[ "$workspace_status" == 0 ]] || exit "$workspace_status"
    test_go_workspaces tags || workspace_status=$?
    [[ "$workspace_status" == 0 ]] || exit "$workspace_status"
fi
credential_status=0
test_source_credentials || credential_status=$?
[[ "$credential_status" == 0 ]] || exit "$credential_status"
[[ "${1:-}" != --credentials-only ]] || exit 0
# shellcheck source=../../src/install_source.sh
source "$SOURCE_MODULE"
# These retained local-transport cases deliberately have no GitHub account.
# The HTTPS fixture above covers every selected-credential route separately.
export DSR_GH_TOKEN='' GITHUB_TOKEN='' GH_TOKEN=''
gh() { return 1; }
for tool in git jq go; do command -v "$tool" >/dev/null || { echo "SKIP: $tool required"; exit 0; }; done
TEMP=$(mktemp -d "${TMPDIR:-/tmp}/dsr-source-test.XXXXXXXX") || exit 1
trap '[[ "${DSR_TEST_KEEP_TEMP:-0}" == 1 ]] || rm -rf -- "$TEMP"' EXIT
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$TEMP/gitconfig" HOME="$TEMP/home"
export GOCACHE="${DSR_TEST_GO_CACHE:-/tmp/dsr-test-go-cache}"
mkdir -p "$HOME" "$TEMP/upstream" "$TEMP/results"
# The transport rewrite is the only remote boundary substitution. init,
# fetch, tag peeling, checkout and compilation use the real tools.
git init -q -b main "$TEMP/upstream"
git -C "$TEMP/upstream" config user.name 'DSR test'
git -C "$TEMP/upstream" config user.email 'test@example.invalid'
cat > "$TEMP/upstream/go.mod" <<'MOD'
module example.invalid/source-fixture

go 1.20
MOD
cat > "$TEMP/upstream/main.go" <<'GO'
package main
import "fmt"
func main() { fmt.Println("source-tag-v1") }
GO
git -C "$TEMP/upstream" add go.mod main.go
git -C "$TEMP/upstream" commit -qm initial
git -C "$TEMP/upstream" tag -a v1.0.0 -m release
PIN=$(git -C "$TEMP/upstream" rev-parse HEAD)
cat > "$TEMP/upstream/main.go" <<'GO'
package main
import "fmt"
func main() { fmt.Println("source-main-v2") }
GO
git -C "$TEMP/upstream" commit -qam next
HEAD_PIN=$(git -C "$TEMP/upstream" rev-parse HEAD)
git config --file "$GIT_CONFIG_GLOBAL" url."file://$TEMP/upstream".insteadOf https://github.com/example/source-fixture.git
passed=0 failed=0 seq=0
check() {
    local label="$1"; shift
    if "$@"; then passed=$((passed + 1)); printf 'PASS: %s\n' "$label"
    else failed=$((failed + 1)); printf 'FAIL: %s\n' "$label" >&2; fi
}
equal() { [[ "$1" == "$2" ]]; }
run_build() {
    local name="$1"; shift
    status=0
    install_source_build example/source-fixture "$@" > "$TEMP/results/$name.json" 2> "$TEMP/results/$name.log" || status=$?
}
reject() {
    local label="$1"; shift
    seq=$((seq + 1))
    local out code=0
    out=$(install_source_build "$@" 2>/dev/null) || code=$?
    check "$label" equal "$code:$out" '4:'
}
run_build tag refs/tags/v1.0.0 go fixture "$TEMP/tag-build" --allow-build --timeout 60
check 'annotated release tag builds successfully' equal "$status" 0
check 'one source receipt document' jq -es 'length == 1 and .[0].method == "source" and .[0].signed_release == false' "$TEMP/results/tag.json"
check 'annotated tag is peeled to the actual commit' equal "$(jq -r .source_commit "$TEMP/results/tag.json")" "$PIN"
PAYLOAD=$(jq -r .path "$TEMP/results/tag.json")
check 'tag build did not silently use main' equal "$("$PAYLOAD")" source-tag-v1
check 'receipt names the actual binary hash' equal "$(jq -r .sha256 "$TEMP/results/tag.json")" "$(_isb_sha256 "$PAYLOAD")"
check 'receipt persisted after successful build' cmp -s "$TEMP/results/tag.json" "$TEMP/tag-build/receipt.json"
check 'compiler version is recorded' jq -e '.compiler | startswith("go version ")' "$TEMP/results/tag.json"
check 'source worktree is detached at the pin' equal "$(git -C "$TEMP/tag-build/source" rev-parse HEAD)" "$PIN"
check 'no detached checkout branch created' bash -c '! git -C "$1" symbolic-ref -q HEAD' _ "$TEMP/tag-build/source"
run_build head HEAD go fixture "$TEMP/head-build" --allow-build --timeout 60
check 'default branch builds at an exact recorded commit' equal "$status" 0
check 'HEAD receipt uses current fetched revision' equal "$(jq -r .source_commit "$TEMP/results/head.json")" "$HEAD_PIN"
check 'default branch executable is current' equal "$("$(jq -r .path "$TEMP/results/head.json")")" source-main-v2
run_build sha "$PIN" go fixture "$TEMP/sha-build" --allow-build --timeout 60
check 'full commit pin is accepted' equal "$status" 0
check 'full pin is not redirected to current branch' equal "$(jq -r .source_commit "$TEMP/results/sha.json")" "$PIN"
run_build missing refs/tags/missing go fixture "$TEMP/missing-build" --allow-build --timeout 10
check 'missing explicit tag fails instead of building HEAD' equal "$status" 8
check 'failed fetch emits no success JSON' test ! -s "$TEMP/results/missing.json"
check 'failed fetch creates no completed receipt' test ! -e "$TEMP/missing-build/receipt.json"
reject 'source execution requires opt-in' example/source-fixture HEAD go fixture "$TEMP/no-consent"
check 'refused consent has no filesystem side effects' test ! -e "$TEMP/no-consent"
reject 'missing positional arguments' example/source-fixture HEAD
for ref in main v1.0.0 '--upload-pack=sh' 'HEAD:refs/heads/write' 'HEAD~1' 'refs/tags/a..b' 'refs/heads/x;echo'; do
    reject "invalid or ambiguous ref: $ref" example/source-fixture "$ref" go fixture "$TEMP/reject-ref" --allow-build
done
for path in ../escape /tmp/escape a/../b a//b .git a/.git/config 'a b' '-flags' 'a/'; do
    reject "unsafe subdir: $path" example/source-fixture HEAD go fixture "$TEMP/reject-path" --allow-build --subdir "$path"
done
reject 'unsafe binary name' example/source-fixture HEAD go '../fixture' "$TEMP/reject-bin" --allow-build
reject 'unsafe repository path' '../example/repo' HEAD go fixture "$TEMP/reject-repo" --allow-build
reject 'unknown argument is not ignored' example/source-fixture HEAD go fixture "$TEMP/reject-opt" --allow-build --wat
reject 'missing flag value is rejected' example/source-fixture HEAD go fixture "$TEMP/reject-opt" --allow-build --timeout
reject 'zero timeout rejected' example/source-fixture HEAD go fixture "$TEMP/reject-timeout" --allow-build --timeout 0
reject 'shell expression timeout rejected' example/source-fixture HEAD go fixture "$TEMP/reject-timeout" --allow-build --timeout '1+1'
reject 'existing destination is not overwritten' example/source-fixture HEAD go fixture "$TEMP/tag-build" --allow-build
ln -s "$TEMP/tag-build" "$TEMP/linked"
reject 'linked destination refused' example/source-fixture HEAD go fixture "$TEMP/linked" --allow-build
# Native Go output is not accidentally cross-compiled by ambient settings.
GOOS=windows GOARCH=arm64 GOFLAGS='-buildmode=archive' run_build env HEAD go fixture "$TEMP/env-build" --allow-build --timeout 60
check 'ambient cross-compile target cannot produce a foreign executable' equal "$status" 0
check 'ambient override build runs on this host' equal "$("$(jq -r .path "$TEMP/results/env.json")")" source-main-v2
# git -C alone is insufficient when GIT_DIR/GIT_WORK_TREE are inherited.
git_environment_build() {
    local GIT_DIR="$TEMP/upstream/.git" GIT_WORK_TREE="$TEMP/upstream" GIT_INDEX_FILE="$TEMP/unwanted-index"
    local GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.worktree GIT_CONFIG_VALUE_0="$TEMP/upstream"
    export GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0
    run_build git-env refs/tags/v1.0.0 go fixture "$TEMP/git-env-build" --allow-build --timeout 60
    check 'source build preserves caller Git directory environment' equal "$GIT_DIR" "$TEMP/upstream/.git"
    check 'source build preserves caller Git worktree environment' equal "$GIT_WORK_TREE" "$TEMP/upstream"
    check 'source build preserves caller Git index environment' equal "$GIT_INDEX_FILE" "$TEMP/unwanted-index"
    check 'source build preserves caller process-local Git configuration' equal \
        "$GIT_CONFIG_COUNT:$GIT_CONFIG_KEY_0:$GIT_CONFIG_VALUE_0" "1:core.worktree:$TEMP/upstream"
}
git_environment_build
check 'ambient Git plumbing does not redirect source operations' equal "$status" 0
GIT_ENV_PAYLOAD=$(jq -r .path "$TEMP/results/git-env.json")
go version -m "$GIT_ENV_PAYLOAD" > "$TEMP/results/git-env.buildinfo" 2> "$TEMP/results/git-env.buildinfo.err"
check 'real Go executable embeds the requested tag revision, not caller HEAD' \
    grep -Fq $'\tbuild\tvcs.revision='"$PIN" "$TEMP/results/git-env.buildinfo"
check 'real Go executable records a clean pinned checkout with caller Git selectors present' \
    grep -Fq $'\tbuild\tvcs.modified=false' "$TEMP/results/git-env.buildinfo"
check 'source receipt agrees with the real executable VCS revision' equal \
    "$(jq -r .source_commit "$TEMP/results/git-env.json")" "$PIN"
check 'original checkout HEAD is preserved' equal "$(git -C "$TEMP/upstream" rev-parse HEAD)" "$HEAD_PIN"
check 'original checkout remains on main' equal "$(git -C "$TEMP/upstream" symbolic-ref --short HEAD)" main
check 'foreign index path was never created' test ! -e "$TEMP/unwanted-index"
# Git's global worktree setting also affects compiler-invoked Git. Acquisition
# must persist its private worktree in local configuration for those subprocesses.
git config --file "$GIT_CONFIG_GLOBAL" core.worktree "$TEMP/upstream"
run_build git-global-worktree refs/tags/v1.0.0 go fixture "$TEMP/git-global-worktree-build" --allow-build --timeout 60
check 'global Git worktree cannot redirect the source compiler' equal "$status" 0
GIT_GLOBAL_PAYLOAD=$(jq -r .path "$TEMP/results/git-global-worktree.json")
go version -m "$GIT_GLOBAL_PAYLOAD" > "$TEMP/results/git-global-worktree.buildinfo" \
    2> "$TEMP/results/git-global-worktree.buildinfo.err"
check 'real Go executable embeds the source tag despite global core.worktree' \
    grep -Fq $'\tbuild\tvcs.revision='"$PIN" "$TEMP/results/git-global-worktree.buildinfo"
check 'real Go executable stays clean despite global core.worktree' \
    grep -Fq $'\tbuild\tvcs.modified=false' "$TEMP/results/git-global-worktree.buildinfo"
check 'global caller Git configuration remains unchanged' equal \
    "$(git config --file "$GIT_CONFIG_GLOBAL" --get core.worktree)" "$TEMP/upstream"
git config --file "$GIT_CONFIG_GLOBAL" --unset core.worktree
# Nested Go commands use a native argv entry and real compiler.
mkdir -p "$TEMP/upstream/cmd/fixture"
cat > "$TEMP/upstream/cmd/fixture/main.go" <<'GO'
package main
import "fmt"
func main() { fmt.Println("nested-command") }
GO
git -C "$TEMP/upstream" add cmd && git -C "$TEMP/upstream" commit -qm nested
run_build nested HEAD go fixture "$TEMP/nested-build" --allow-build --timeout 60
check 'cmd/binary layout detected' equal "$status" 0
check 'nested command selected instead of root command' equal "$("$(jq -r .path "$TEMP/results/nested.json")")" nested-command
run_build explicit HEAD go fixture "$TEMP/explicit-build" --allow-build --entry . --timeout 60
check 'explicit source entry overrides command layout' equal "$status" 0
check 'explicit root command selected' equal "$("$(jq -r .path "$TEMP/results/explicit.json")")" source-main-v2
# A library may make go build exit zero with an archive at -o. It is not an executable.
mkdir "$TEMP/upstream/library"
printf 'package library\nconst Value = 1\n' > "$TEMP/upstream/library/lib.go"
ln -s . "$TEMP/upstream/linked-source"
git -C "$TEMP/upstream" add library linked-source && git -C "$TEMP/upstream" commit -qm library
run_build library HEAD go fixture "$TEMP/library-build" --allow-build --entry library --timeout 60
check 'Go library is rejected before install' equal "$status" 6
check 'non-executable build has no success receipt' test ! -e "$TEMP/library-build/receipt.json"
run_build symlink HEAD go fixture "$TEMP/symlink-build" --allow-build --subdir linked-source --timeout 60
check 'linked build root cannot escape pinned source selection' equal "$status" 4
# Watchdog tests use real process groups, not a fake timeout executable.
status=0
_isb_run 1 "$TEMP/watchdog.log" bash -c 'sleep 20 & wait' 2> "$TEMP/watchdog.err" || status=$?
check 'portable watchdog reports timeout' equal "$status" 5
check 'portable watchdog leaves a timeout diagnostic' test -f "$TEMP/watchdog.log.timeout"
status=0
_isb_run 5 "$TEMP/fail.log" bash -c 'printf "intentional diagnostic\n"; exit 23' 2> "$TEMP/fail.err" || status=$?
check 'command status survives watchdog' equal "$status" 23
check 'failed command diagnostics retained' grep -q 'intentional diagnostic' "$TEMP/fail.log"
status=0
_isb_run 5 "$TEMP/fail.log" true || status=$?
check 'command log cannot overwrite prior evidence' equal "$status" 4

# Compiler-boundary fixtures cover argv contracts where this test host has
# no Rust or Bun installation. They do not substitute for native builds.
compiler_contracts() (
    local kind="$1" fault="${2:-}" base="$TEMP/$1-${2:-ok}"
    mkdir -p "$base/tree" "$base/output"
    printf '[package]\nname="fixture"\nversion="1.0.0"\n' > "$base/tree/Cargo.toml"
    printf '{"bin":{"fixture":"src/cli.ts"}}\n' > "$base/tree/package.json"
    mkdir "$base/tree/src"
    printf 'console.log("fixture");\n' > "$base/tree/src/cli.ts"
    printf '{}\n' > "$base/tree/bun.lock"
    rustc() { printf 'rustc fixture\nhost: x86_64-test-linux-gnu\n'; }
    cargo() {
        printf '%s\n' "$@" > "$base/cargo.args"
        mkdir -p "$base/output/target/x86_64-test-linux-gnu/release"
        case "$fault" in
            missing) return 0 ;;
            empty) : > "$base/output/target/x86_64-test-linux-gnu/release/fixture" ;;
            link) ln -s "$base/tree/Cargo.toml" "$base/output/target/x86_64-test-linux-gnu/release/fixture" ;;
            *) printf 'fixture executable\n' > "$base/output/target/x86_64-test-linux-gnu/release/fixture" ;;
        esac
        jq -nc --arg path "$base/output/target/x86_64-test-linux-gnu/release/fixture" \
            '{reason:"compiler-artifact",package_id:"fixture-package",target:{name:"fixture",kind:["bin"]},executable:$path}'
    }
    bun() {
        printf '%s\n' "$@" >> "$base/bun.args"
        if [[ "$1" == --version ]]; then printf 'bun fixture\n'
        elif [[ "$1 ${2:-}" == 'pm bin' ]]; then printf '%s/node_modules/.bin\n' "$PWD"
        elif [[ "$1" == build ]]; then printf 'fixture executable\n' > "$base/output/bin/fixture"; fi
    }
    local output code=0
    if [[ "$kind" == rust ]]; then
        output=$(_isb_compile rust "$base/tree" "$base/output" fixture '' app-package 5) || code=$?
    else
        output=$(_isb_compile bun "$base/tree" "$base/output" fixture '' '' 5) || code=$?
    fi
    printf '%s:%s\n' "$code" "$output"
)
result=$(compiler_contracts rust)
check 'Rust compiler boundary returns its selected payload' equal "$result" "0:$TEMP/rust-ok/output/target/x86_64-test-linux-gnu/release/fixture"
check 'Cargo lockfile is enforced' grep -qx -- --locked "$TEMP/rust-ok/cargo.args"
check 'Cargo receives an explicit native target' grep -qx x86_64-test-linux-gnu "$TEMP/rust-ok/cargo.args"
check 'Cargo selects the requested package' grep -qx app-package "$TEMP/rust-ok/cargo.args"
check 'Cargo target directory is private to this build' grep -qx "$TEMP/rust-ok/output/target" "$TEMP/rust-ok/cargo.args"
for fault in missing empty link; do
    check "Cargo success without a usable output is rejected: $fault" equal "$(compiler_contracts rust "$fault" 2>/dev/null)" '6:'
done
result=$(compiler_contracts bun)
check 'Bun resolves the package bin entry' equal "$result" "0:$TEMP/bun-ok/output/bin/fixture"
check 'Bun dependency lockfile is enforced' grep -qx -- --frozen-lockfile "$TEMP/bun-ok/bun.args"
check 'Bun compiles an executable rather than JS output' grep -qx -- --compile "$TEMP/bun-ok/bun.args"
check 'Bun uses its literal selected entry' grep -qx './src/cli.ts' "$TEMP/bun-ok/bun.args"
reject 'irrelevant Rust entry cannot be silently ignored' example/source-fixture HEAD rust fixture "$TEMP/rust-entry" --allow-build --entry ignored
reject 'irrelevant Go package cannot be silently ignored' example/source-fixture HEAD go fixture "$TEMP/go-package" --allow-build --package ignored

# A compiler changing the pinned checkout must not produce a success receipt.
mutated_build() (
    _isb_compile() {
        printf 'changed\n' >> "$2/go.mod"
        printf 'payload\n' > "$3/fixture"
        printf 'fixture\n' > "$3/compiler.log"
        printf '%s/fixture\n' "$3"
    }
    install_source_build example/source-fixture HEAD go fixture "$TEMP/mutated" --allow-build --timeout 10
)
status=0
mutated_build > "$TEMP/mutated.json" 2> "$TEMP/mutated.err" || status=$?
check 'tracked source drift blocks successful attestation' equal "$status" 6
check 'source drift emits no receipt' test ! -s "$TEMP/mutated.json"

# TERM must cancel a running command without altering the caller's traps.
( _isb_run 30 "$TEMP/term.log" bash -c 'echo "$$"; exec sleep 30' ) > "$TEMP/term.out" 2> "$TEMP/term.err" &
runner=$!
for _attempt in {1..50}; do [[ ! -f "$TEMP/term.log" ]] || break; sleep 0.02; done
kill -TERM "$runner"
status=0
wait "$runner" || status=$?
check 'TERM cancellation does not report success' bash -c '[[ "$1" != 0 ]]' _ "$status"
sleep 3
command_pid=$(head -1 "$TEMP/term.log")
check 'a killed calling shell does not orphan its compiler' bash -c '! kill -0 "$1" 2>/dev/null' _ "$command_pid"
check 'watchdog does not replace caller EXIT trap' bash -c '[[ "$1" == *"rm -rf"* ]]' _ "$(trap -p EXIT)"
printf 'Source build tests: %s passed, %s failed\n' "$passed" "$failed"
[[ $failed -eq 0 ]]
