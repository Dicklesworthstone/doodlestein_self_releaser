#!/usr/bin/env bash
# Exercise both the public local verifier and its complete Unix worker using
# genuine Go packages. Only the SSH transport is replaced.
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
[[ "${*: -2:1}" == fixture && "${*: -1}" == 'env -u BASH_ENV -u ENV bash --noprofile --norc -s' ]]
out=$(env -u BASH_ENV -u ENV bash --noprofile --norc -s) || { status=$?; printf '%s\n' "$out"; exit "$status"; }
case "${GO_CHECK_FAULT:-}" in
    entry) jq '.go_source.entries[0].entry="module/cmd/desk"' <<< "$out" ;;
    missing) jq 'del(.go_source)' <<< "$out" ;;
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
import ("fmt"; "os"; "os/exec")
func main() {
    if len(os.Args) != 2 || os.Args[1] != "check" { os.Exit(2) }
    output, err := exec.Command("release-companion").Output()
    if err != nil { os.Exit(3) }
    fmt.Print(string(output))
}
GO
    printf 'package main\nimport "fmt"\nfunc main() { fmt.Println("%s updater: latest version: 1.2.3") }\n' "$who" > "$mod/services/helper/main.go"
    printf 'package main\nimport "fmt"\nfunc main() { fmt.Println("Latest version: 9.9.9") }\n' > "$mod/cmd/desk/main.go"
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
