#!/usr/bin/env bash
# Verify real Go packages through the public CLI and the complete host workers.
set -euo pipefail
root=${DSR_TEST_ROOT:-$(cd "$(dirname "$0")/../.." && pwd -P)}
work=$(mktemp -d "${TMPDIR:-/tmp}/dsr-verify-go-family.XXXXXXXX")
export DSR_CONFIG_DIR="$work/config" ACT_REPOS_DIR="$work/config/repos.d"
export DSR_HOSTS_FILE="$work/config/hosts.yaml" DSR_REPOS_FILE="$work/config/repos.yaml"
export DSR_STATE_DIR="$work/state" DSR_CACHE_DIR="$work/cache" NO_COLOR=1
export GOENV=off GOTOOLCHAIN=local GOSUMDB=off GOPROXY=off
mkdir -p "$ACT_REPOS_DIR" "$work/transport"
printf '{}\n' > "$DSR_CONFIG_DIR/config.yaml"
printf '{"tools":{}}\n' > "$DSR_REPOS_FILE"
# shellcheck source=../../src/upgrade_verify_remote.sh
source "$root/src/upgrade_verify_remote.sh"
platform=$(_upgrade_host_platform)
jq -n --arg p "$platform" '{hosts:{worker:{platform:$p,connection:"ssh",ssh_host:"fixture"}}}' > "$DSR_HOSTS_FILE"
cat > "$work/transport/ssh" <<'SSH'
#!/usr/bin/env bash
set -eu
case "${*: -2:1}" in
    fixture)
        [[ "${*: -1}" == 'env -u BASH_ENV -u ENV bash --noprofile --norc -s' ]]
        out=$(env -u BASH_ENV -u ENV bash --noprofile --norc -s) || { status=$?; printf '%s\n' "$out"; exit "$status"; }
        ;;
    windows-fixture)
        read -r -a command <<< "${*: -1}"
        [[ ${#command[@]} == 6 && "${command[*]:0:5}" == 'pwsh -NoLogo -NoProfile -NonInteractive -EncodedCommand' &&
           "${command[5]}" =~ ^[A-Za-z0-9+/]+=*$ ]] || exit 92
        out=$(sed "/^if (Get-Variable DsrUpgradeRequest /r $GO_WINDOWS_SHIM" | "${command[@]}") ||
            { status=$?; printf '%s\n' "$out"; exit "$status"; }
        ;;
    *) exit 93 ;;
esac
case "${GO_CHECK_FAULT:-}" in
    entry) jq '.go_source.entries[0].entry="module/cmd/desk"' <<< "$out" ;;
    missing) jq 'del(.go_source)' <<< "$out" ;;
    hash) jq '.go_source.entries[0].sha256="truncated"' <<< "$out" ;;
    linker) jq '.go_source.go_ldflags=["-s"]' <<< "$out" ;;
    resolved) jq '.go_source.go_resolved_ldflags=["-X=main.Version=stale"]' <<< "$out" ;;
    commit) jq '.go_source.source_commit="0000000000000000000000000000000000000000"' <<< "$out" ;;
    missing-linker) jq 'del(.go_source.go_ldflags,.go_source.go_resolved_ldflags)' <<< "$out" ;;
    *) printf '%s\n' "$out" ;;
esac
SSH
chmod +x "$work/transport/ssh"
export PATH="$work/transport:$PATH"
for who in local worker; do
    mod="$work/$who/module"
    mkdir -p "$mod/apps/desk" "$mod/services/helper" "$mod/cmd/desk"
    printf 'module example.org/tools\n\ngo 1.20\n' > "$mod/go.mod"
    cat > "$mod/apps/desk/main.go" <<'GO'
package main
import ("crypto/sha256"; "fmt"; "os"; "os/exec"; "path/filepath"; "strings")
var Version = "unstamped"
var Commit = "uncommitted"
func main() {
    if len(os.Args) != 2 || os.Args[1] != "check" { os.Exit(2) }
    primary, err := os.Executable()
    if err != nil { panic(err) }
    helper := "release-companion"
    if strings.EqualFold(filepath.Ext(primary), ".exe") { helper += ".exe" }
    companion, err := exec.LookPath(helper)
    if err != nil { panic(err) }
    output, err := exec.Command(companion).Output()
    if err != nil { os.Exit(3) }
    fmt.Print(string(output))
    fmt.Printf("primary-stamp %s %s\n", Version, Commit)
    for _, path := range []string{companion, primary} {
        executable, err := os.ReadFile(path)
        if err != nil { panic(err) }
        fmt.Printf("sha256 %x\n", sha256.Sum256(executable))
    }
}
GO
    printf 'package main\nimport "fmt"\nvar Version="unstamped"\nvar Commit="uncommitted"\nfunc main() { fmt.Println("%s updater: latest version: 1.2.3"); fmt.Printf("helper-stamp %%s %%s\\n",Version,Commit) }\n' "$who" > "$mod/services/helper/main.go"
    printf 'package main\nimport "fmt"\nfunc main() { fmt.Println("Latest version: 9.9.9") }\n' > "$mod/cmd/desk/main.go"
    git init -q "$work/$who"
    git -C "$work/$who" add module
    git -C "$work/$who" -c user.name='DSR fixture' -c user.email='fixture@example.invalid' commit -qm 'Updater fixture'
done
recipe="$ACT_REPOS_DIR/suite.yaml"
jq -n --arg l "$work/local" --arg w "$work/worker" --arg p "$platform" '{
    repo:"example/suite",language:"go",binary_name:"desk",local_path:$l,upgrade_source_paths:{worker:$w},
    source_subdir:"module",main_package:"./module/apps/desk",workspace_binaries:["desk","foreign-only"],
    workspace_binaries_by_target:{($p):["release-companion","desk"]},
    workspace_binary_packages:{"release-companion":"./module/services/helper"}, upgrade_check_args:["check"]
}' > "$recipe"
for who in local worker; do
    args=()
    [[ "$who" == local ]] || args+=(--host worker)
    "$root/dsr" --json verify upgrade suite --build-from-source --version 1.2.3 "${args[@]}" > "$work/$who.json"
    jq -e --arg text "$who updater" '
        (.details.checks[0] // .details) | .status == "passed" and .built_from_source and
        (.output | contains($text)) and (.go_source.entries | map(.entry) == ["module/services/helper","module/apps/desk"] and
            all(.[]; (.sha256 | test("^[0-9a-f]{64}$"))))' "$work/$who.json" >/dev/null
done
for fault in entry missing; do
    if GO_CHECK_FAULT=$fault "$root/dsr" --json verify upgrade suite --host worker --build-from-source --version 1.2.3 > "$work/$fault.json"; then exit 1; fi
    jq -e '.details.summary.passed==0 and .details.checks[0].phase=="transport"' "$work/$fault.json" >/dev/null
done
printf 'Go updater family passed local, selected-worker and altered-receipt checks. Evidence %s\n' "$work"

check_linker_receipt() {
    local file="$1" checkout="$2" commit
    commit=$(git -C "$checkout" rev-parse HEAD)
    jq -e --arg commit "$commit" '
        (.details // .) | (.checks[0] // .) |
        .status == "passed" and .built_from_source and .go_source.source_ref == "HEAD" and
        .go_source.source_commit == $commit and
        .go_source.go_ldflags == ["-s","-w","-X=main.Version=${version}","-X=main.Commit=${commit}"] and
        .go_source.go_resolved_ldflags == ["-s","-w","-X=main.Version=0.0.0-dev+"+$commit,"-X=main.Commit="+$commit] and
        (.output | contains("primary-stamp 0.0.0-dev+"+$commit+" "+$commit) and
                   contains("helper-stamp 0.0.0-dev+"+$commit+" "+$commit))' "$file" >/dev/null
}
jq '.source_go_ldflags=["-s","-w","-X=main.Version=${version}","-X=main.Commit=${commit}"]' \
    "$recipe" > "$work/linker-recipe.json"
cp "$work/linker-recipe.json" "$recipe"
# Local verification admits working edits while clearly identifying the HEAD
# used for development stamps, rather than claiming a clean release snapshot.
printf '\n// Local verification includes working-tree edits.\n' >> "$work/local/module/apps/desk/main.go"
for who in local worker; do
    args=()
    [[ "$who" == local ]] || args+=(--host worker)
    "$root/dsr" --json verify upgrade suite --build-from-source --version 1.2.3 "${args[@]}" > "$work/$who-linker.json"
    check_linker_receipt "$work/$who-linker.json" "$work/$who"
done
plan=$(upgrade_verify_hosts suite --host worker --build-from-source --version 1.2.3 --prepare-plan)
jq -e '.checks[0].request.config.source_go_ldflags ==
    ["-s","-w","-X=main.Version=${version}","-X=main.Commit=${commit}"]' <<< "$plan" >/dev/null
jq '.source_go_ldflags=["-X=main.Version=changed-after-planning"]' "$recipe" > "$work/changed-recipe.json"
cp "$work/changed-recipe.json" "$recipe"
upgrade_verify_hosts_plan "$plan" --json > "$work/frozen-linker.json"
check_linker_receipt "$work/frozen-linker.json" "$work/worker"
for fault in linker resolved commit missing-linker; do
    if GO_CHECK_FAULT=$fault upgrade_verify_hosts_plan "$plan" --json > "$work/linker-$fault.json"; then exit 1; fi
    jq -e '.summary.passed==0 and .checks[0].phase=="transport"' "$work/linker-$fault.json" >/dev/null
done
for invalid in 'null' '"-s"' '["-linkmode=external"]' '["-X=main.Version=bad value"]' \
    '["-X=main.Version=${version}","-X=main.Version=duplicate"]' '["-X=main.Version=$(echo unsafe)"]'; do
    invalid_plan=$(jq -c --argjson flags "$invalid" '.checks[0].request.config.source_go_ldflags=$flags' <<< "$plan")
    status=0
    upgrade_verify_hosts_plan "$invalid_plan" --json > "$work/linker-invalid.json" || status=$?
    [[ "$status" == 4 ]]
    jq -e '.phase=="admission" and .checks==[]' "$work/linker-invalid.json" >/dev/null
done
invalid_plan=$(jq -c '.checks[0].request.config.language="rust" | .checks[0].request.config.source_go_ldflags=[]' <<< "$plan")
status=0
upgrade_verify_hosts_plan "$invalid_plan" --json > "$work/linker-language.json" || status=$?
[[ "$status" == 4 ]]
cp "$work/linker-recipe.json" "$recipe"
printf 'Go linker stamps passed real local/worker family execution, frozen-plan and altered-receipt checks.\n'

# Both admitted arrays together exceed a Linux per-argument limit. Exercise
# the complete CLI receipt path with genuine compilation at the policy bound.
python3 - "$recipe" "$work/maximal-linker-recipe.json" <<'PY'
import json, pathlib, sys
configuration = json.loads(pathlib.Path(sys.argv[1]).read_text())
flags = []
for index in range(64):
    prefix = '-X=main.Padding%d=' % index
    flags.append(prefix + 'x' * (1024 - len(prefix)))
configuration['source_go_ldflags'] = flags
pathlib.Path(sys.argv[2]).write_text(json.dumps(configuration))
PY
cp "$work/maximal-linker-recipe.json" "$recipe"
"$root/dsr" --json verify upgrade suite --build-from-source --version 1.2.3 > "$work/maximal-linker.json"
jq -e '.details | .status=="passed" and .built_from_source and
    (.go_source.go_ldflags | length==64 and all(.[]; length==1024)) and
    .go_source.go_resolved_ldflags==.go_source.go_ldflags' "$work/maximal-linker.json" >/dev/null
cp "$work/linker-recipe.json" "$recipe"
printf 'Maximum admitted linker evidence survived the complete CLI result path.\n'

if [[ $(uname -s) != Linux ]] || ! command -v pwsh >/dev/null ||
   ! pwsh -NoProfile -NonInteractive -Command 'if ($PSVersionTable.PSVersion -lt [version]"7.4") { exit 1 }'; then
    printf 'SKIP Windows controller/worker fixture (requires Linux and PowerShell 7.4+)\n'
    exit 0
fi

# Give the real transported program a Linux checkout corresponding to the
# virtual Windows path, and explicitly substitute its platform observation.
export GO_WINDOWS_SHIM="$work/transport/observe-windows.ps1" GO_WINDOWS_SOURCE="$work/worker"
cat > "$GO_WINDOWS_SHIM" <<'PS'
function Get-DsrUpgradePlatform { return 'windows/amd64' }
if ($DsrUpgradeRequest.config.local_path -cne 'C:/source/suite') { throw 'Wrong Windows checkout requested' }
$DsrUpgradeRequest.config.local_path = $env:GO_WINDOWS_SOURCE
PS
jq '.hosts.windows={platform:"windows/amd64",connection:"ssh",ssh_host:"windows-fixture"}' \
    "$DSR_HOSTS_FILE" > "$work/windows-hosts" && mv "$work/windows-hosts" "$DSR_HOSTS_FILE"
jq '.upgrade_source_paths.windows="C:/source/suite" |
    .workspace_binaries_by_target["windows/amd64"]=["release-companion.exe","desk.EXE"]' \
    "$recipe" > "$work/windows-recipe" && mv "$work/windows-recipe" "$recipe"
windows_args=(--json verify upgrade suite --host windows --build-from-source --version 1.2.3)
"$root/dsr" "${windows_args[@]}" > "$work/windows.json"
check_linker_receipt "$work/windows.json" "$work/worker"
jq -e '.details.checks[0] | .status=="passed" and .built_from_source and .platform=="windows/amd64" and
    (.output | contains("worker updater")) and (.go_source.libc=="") and
    ([.go_source.entries[].name]==["release-companion.exe","desk.EXE"]) and
    ([.go_source.entries[].entry]==["module/services/helper","module/apps/desk"]) and
    ([.output | splits("\\r?\\n") | select(startswith("sha256 ")) | ltrimstr("sha256 ")] ==
        [.go_source.entries[].sha256])' "$work/windows.json" >/dev/null
if GO_CHECK_FAULT='hash' "$root/dsr" "${windows_args[@]}" > "$work/windows-malformed.json"; then exit 1; fi
jq -e '.details.summary.passed==0 and .details.checks[0].phase=="transport"' \
    "$work/windows-malformed.json" >/dev/null
printf 'Windows controller accepted the worker-built Go family and rejected a malformed digest.\n'
for fault in linker resolved commit missing-linker; do
    if GO_CHECK_FAULT=$fault "$root/dsr" "${windows_args[@]}" > "$work/windows-$fault.json"; then exit 1; fi
    jq -e '.details.summary.passed==0 and .details.checks[0].phase=="transport"' "$work/windows-$fault.json" >/dev/null
done
printf 'Windows worker executed the same stamped Go family and rejected changed linker evidence.\n'
