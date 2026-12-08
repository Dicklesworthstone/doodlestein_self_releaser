#!/usr/bin/env bash
# Real committed Bash commands and the production generated Unix worker. Only
# SSH transport is adapted to run that worker in a second local process.
set -euo pipefail
ROOT=${DSR_TEST_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)}
for dependency in bash jq yq git; do command -v "$dependency" >/dev/null || exit 3; done
work=$(mktemp -d "${TMPDIR:-/tmp}/dsr-upgrade-bash.XXXXXXXX")
export DSR_CONFIG_DIR="$work/config" ACT_REPOS_DIR="$work/config/repos.d"
export DSR_HOSTS_FILE="$work/config/hosts.yaml" DSR_REPOS_FILE="$work/config/repos.yaml"
export DSR_STATE_DIR="$work/state" DSR_CACHE_DIR="$work/cache" NO_COLOR=1
mkdir -p "$ACT_REPOS_DIR" "$work/adapters"
printf '{}\n' > "$DSR_CONFIG_DIR/config.yaml"
printf '{"tools":{}}\n' > "$DSR_REPOS_FILE"
# shellcheck source=../../src/upgrade_verify_remote.sh
source "$ROOT/src/upgrade_verify_remote.sh"
# shellcheck source=../../src/install_source.sh
source "$ROOT/src/install_source.sh"
platform=$(_upgrade_host_platform)
jq -n --arg p "$platform" '{hosts:{worker:{connection:"ssh",ssh_host:"loopback-fixture",platform:$p},
    windows:{connection:"ssh",ssh_host:"unused-windows",platform:"windows/amd64"}}}' > "$DSR_HOSTS_FILE"
export BASH_VERIFY_CALLS="$work/calls"
export BASH_VERIFY_TRANSPORT_LOG="$work/ssh.log"
cat > "$work/adapters/ssh" <<'WORKER'
#!/usr/bin/env bash
set -eu
[[ "${*: -2:1}" == loopback-fixture && "${*: -1}" == 'env -u BASH_ENV -u ENV bash --noprofile --norc -s' ]] || exit 64
printf 'worker\n' >> "$BASH_VERIFY_TRANSPORT_LOG"
if [[ -z "${BASH_VERIFY_FAULT:-}" ]]; then exec env -u BASH_ENV -u ENV bash --noprofile --norc -s; fi
result=$(env -u BASH_ENV -u ENV bash --noprofile --norc -s) || exit $?
case "$BASH_VERIFY_FAULT" in
    omitted) jq -c 'del(.bash_source)' <<< "$result" ;;
    wrong-provider) jq -c '.bash_source.entries[0].entry="decoy"' <<< "$result" ;;
    installed) jq -c '.built_from_source=false | del(.bash_source)' <<< "$result" ;;
esac
WORKER
chmod +x "$work/adapters/ssh"
export PATH="$work/adapters:$PATH"
for flavor in controller worker; do
    checkout="$work/$flavor"
    git init -q "$checkout"
    mkdir "$checkout/commands"
    cat > "$checkout/commands/repository-updater" <<'SCRIPT'
#!/usr/bin/env bash
set -eu
[[ "$#" == 2 && "$1" == self-update && "$2" == --check ]]
ru-release-check
SCRIPT
    cat > "$checkout/commands/ru-release-check" <<SCRIPT
#!/usr/bin/env bash
printf '%s\n' $flavor >> "\$BASH_VERIFY_CALLS"
printf 'Update available: v1.2.2 -> v1.2.3\n'
SCRIPT
    chmod +x "$checkout/commands/"*
    git -C "$checkout" add commands
    git -C "$checkout" -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm "$flavor"
done
jq -n --arg c "$work/controller" --arg w "$work/worker" --arg p "$platform" '{
    repo:"example/repo_updater",binary_name:"ru",language:"bash",local_path:$c,
    upgrade_source_paths:{worker:$w},source_subdir:"commands",source_entry:"repository-updater",
    workspace_binaries:["ru","default-helper"],workspace_binaries_by_target:{($p):["ru-release-check","ru"]},
    upgrade_check_args:["self-update","--check"]}' > "$ACT_REPOS_DIR/repo_updater.yaml"
check_count=0
check() {
    local label="$1"; shift
    if ! "$@"; then printf 'FAIL: %s; evidence: %s\n' "$label" "$work" >&2; exit 1; fi
    check_count=$((check_count + 1))
    printf 'PASS: %s\n' "$label"
}
cli() {
    status=0
    bash "$ROOT/dsr" --json --non-interactive verify upgrade repo_updater --version 1.2.3 --build-from-source "$@" \
        > "$work/result" 2> "$work/stderr" || status=$?
}
for flavor in controller worker; do
    args=()
    [[ "$flavor" != worker ]] || args=(--host worker)
    cli ${args[@]+"${args[@]}"}
    check "$flavor executes the selected updater" test "$status" -eq 0
    check "$flavor primary launches its private committed companion" grep -Fxq "$flavor" "$BASH_VERIFY_CALLS"
    commit=$(git -C "$work/$flavor" rev-parse HEAD)
    digest=$(_isb_sha256 "$work/$flavor/commands/ru-release-check")
    check "$flavor reports the actual checkout and both admitted providers" jq -e --arg pin "$commit" --arg digest "$digest" '
        (.details.checks[0] // .details) | .built_from_source and .latest_version=="1.2.3" and
        .bash_source.source_commit==$pin and (.bash_source.entries | map([.name,.entry]) ==
        [["ru-release-check","commands/ru-release-check"],["ru","commands/repository-updater"]]) and
        .bash_source.entries[0].sha256==$digest' "$work/result"
done

# The same immutable request is used by release --verify-upgrade-host.
upgrade_verify_hosts repo_updater --host worker --version 1.2.3 --build-from-source --prepare-plan > "$work/plan"
printf 'language: bash\nbinary_name: decoy\n' > "$ACT_REPOS_DIR/repo_updater.yaml"
plan=$(cat "$work/plan")
upgrade_verify_hosts_plan "$plan" --json > "$work/frozen" 2> "$work/stderr"
check 'retained release plan executes the frozen worker family' jq -e '.checks[0].bash_source.entries | length==2' "$work/frozen"
transports=$(wc -l < "$BASH_VERIFY_TRANSPORT_LOG")
bad=$(jq -c '.checks += [(.checks[0] | .host="second" | .request.config.workspace_binaries=["wrong"])]' <<< "$plan")
status=0
upgrade_verify_hosts_plan "$bad" --json > "$work/result" 2> "$work/stderr" || status=$?
check 'an invalid later family rejects the entire retained plan' test "$status" -eq 4
check 'preflight refuses invalid families before any transport' test "$(wc -l < "$BASH_VERIFY_TRANSPORT_LOG")" -eq "$transports"
for fault in omitted wrong-provider installed; do
    status=0
    BASH_VERIFY_FAULT="$fault" upgrade_verify_hosts_plan "$plan" --json > "$work/result" 2> "$work/stderr" || status=$?
    check "source success without matching providers is refused ($fault)" test "$status" -eq 1
    check "invalid worker evidence cannot certify the release ($fault)" jq -e '.summary.passed==0 and .checks[0].phase=="transport"' "$work/result"
done
calls=$(wc -l < "$BASH_VERIFY_CALLS")
printf '#!/bin/bash\necho "Latest version: 1.2.3"\n' > "$work/worker/commands/ru-release-check"
status=0
upgrade_verify_hosts_plan "$plan" --json > "$work/result" 2> "$work/stderr" || status=$?
check 'a locally changed Bash provider fails source admission' test "$status" -ne 0
check 'rejected dirty family never executes the primary or reports a pass' jq -e '
    .summary.passed==0 and .checks[0].built_from_source==false and .checks[0].exit_code==null' "$work/result"
check 'invalid family starts no updater' test "$(wc -l < "$BASH_VERIFY_CALLS")" -eq "$calls"
status=0
upgrade_verify_hosts repo_updater --host windows --version 1.2.3 --build-from-source --prepare-plan \
    > "$work/result" 2> "$work/stderr" || status=$?
check 'native Windows refuses a Bash worker request before transport' test "$status" -eq 4
printf 'Bash upgrade verification: %d checks passed. Evidence: %s\n' "$check_count" "$work"
