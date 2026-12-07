#!/usr/bin/env bash
# Exercise release guards and saved-outbox admission across interrupted jq reads.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
work=$(mktemp -d)
download_log="$work/downloads"
trap 'rm -rf -- "$work"' EXIT
# shellcheck source=src/dispatch.sh
source "$ROOT/src/dispatch.sh"
# shellcheck source=src/github.sh
source "$ROOT/src/github.sh"
for fn in _dispatch_inventory _dispatch_release_binding _dispatch_saved_plan; do
    # The monolithic CLI owns these functions. Load their current definitions.
    sed -n "/^${fn}() {$/,/^}$/p" "${DSR_TEST_COMMAND_FILE:-$ROOT/dsr}" >> "$work/functions.sh"
done
# shellcheck source=/dev/null
source "$work/functions.sh"
log_error() { printf '%s\n' "$*" >&2; }

source_sha=1111111111111111111111111111111111111111
url=https://github.com/owner/app/releases/tag/v1.0.0
expected=$(for asset in one two; do
    digest=$(_dp_digest_text "$asset")
    jq -nc --arg name "$asset" --arg sha "$digest" '{name:$name,sha256:$sha,size_bytes:3}'
done | jq -sc .)
gh_api() {
    if [[ "$1" == */assets\?* ]]; then
        printf '%s\n' '[{"id":1,"name":"one","size":3,"state":"uploaded","digest":null},{"id":2,"name":"two","size":3,"state":"uploaded","digest":null}]'
    else
        jq -nc --arg url "$url" '{id:9,tag_name:"v1.0.0",draft:false,prerelease:false,html_url:$url}'
    fi
}
gh_resolve_tag_sha() { printf '%s\n' "$source_sha"; }
gh_download_release_asset() {
    printf '%s\n' "$2" >> "$download_log"
    case "$2" in
        1) printf 'one' > "$3" ;;
        2) printf 'two' > "$3" ;;
        *) return 1 ;;
    esac
}
binding_args=(owner/app 9 v1.0.0 "$source_sha" "$url" "$expected")
binding=$(_dispatch_release_binding "${binding_args[@]}")
[[ "$(cat "$work/downloads")" == $'1\n2' ]]
jq -e '.assets | length==2' <<< "$binding" > /dev/null

payload=$(jq -nc --arg sha "$source_sha" --arg url "$url" '
    {tool:"app",version:"1.0.0",tag:"v1.0.0",repo:"owner/app",sha:$sha,run_id:"release-9",release_url:$url}')
_dp_release_plan owner/app $'dest/a\ndest/b' "$payload" dsr_release 9 |
    jq --argjson binding "$binding" '.release_binding=$binding |
        {schema_version:1,kind:"dsr-dispatch-outbox",plan:.,
         deliveries:[.requests[]|{repo,delivery_id,history:[]}]}' > "$work/state.json"
_dispatch_saved_plan "$work/state.json" > /dev/null

# Simulate a producer which writes a valid prefix before it fails. A valid
# row alone cannot establish that all legacy assets or destinations were read.
jq() {
    if [[ "$1" == -c && "$2" == "$failed_filter" ]]; then
        command jq "$@" | head -n 1
        return 1
    fi
    command jq "$@"
}
failed_filter='.[] | select(.digest == null)'
rc=0
_dispatch_release_binding "${binding_args[@]}" > "$work/binding" || rc=$?
[[ "$rc" == 7 && ! -s "$work/binding" ]]
[[ "$(cat "$work/downloads")" == $'1\n2' ]]
failed_filter='.requests[]'
rc=0
_dispatch_saved_plan "$work/state.json" > "$work/plan" || rc=$?
[[ "$rc" == 2 && ! -s "$work/plan" ]]
printf '%s\n' 'Release binding and saved-plan validation both require complete enumeration.'
