#!/usr/bin/env bash
# Command-level release recovery tests. GitHub's network boundary is replaced;
# the production release command, upload reconciler, and byte hashing are real.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
# shellcheck source=../../src/github.sh
source "${DSR_TEST_GITHUB_MODULE:-$PROJECT_ROOT/src/github.sh}"
source "$PROJECT_ROOT/src/config.sh"
source "$PROJECT_ROOT/src/artifact_naming.sh"
# cmd_release uses the runner's retained native inventory admission. Keep
# that production gate available even though lazy module loading is replaced
# below; only the existing network and configuration boundaries are fixtures.
source "$PROJECT_ROOT/src/act_runner.sh"
source "$PROJECT_ROOT/src/signing.sh"
source "$PROJECT_ROOT/src/sbom.sh"
# Publication custody uses the real inherited kernel leases. The lazy loader
# below is a fixture, so load their implementation explicitly as the CLI does.
source "$PROJECT_ROOT/src/build_state.sh"
# Exercise the production outbox even though lazy module loading below is a
# fixture. Only its HTTP boundary is replaced, alongside release asset uploads.
# shellcheck source=/dev/null
source "${DISPATCH_TEST_MODULE:-$PROJECT_ROOT/src/dispatch.sh}"
# Formula delivery exercises the real renderer, Git clones/commits/pushes and
# publication binding. Only GitHub HTTP and the clone URL are local fixtures.
source "$PROJECT_ROOT/src/release_formulas.sh"
source "$PROJECT_ROOT/src/upgrade_verify_remote.sh"
# Load the real command without dispatching the CLI or contacting build hosts.
# shellcheck source=/dev/null
source <(awk '/^cmd_release\(\) \{/{copy=1} copy{print} copy && /^\}/{exit}' "${DSR_TEST_COMMAND_FILE:-$PROJECT_ROOT/dsr}")
# shellcheck source=/dev/null
source <(awk '/^_source_release_read_private_receipt\(\) \{/{copy=1} copy{print} copy && /^\}/{exit}' "${DSR_TEST_COMMAND_FILE:-$PROJECT_ROOT/dsr}")
# shellcheck source=/dev/null
source <(awk '/^_release_prepare_ordinary_checksums\(\) \(/{copy=1} copy{print} copy && /^\)/{exit}' "${DSR_TEST_COMMAND_FILE:-$PROJECT_ROOT/dsr}")
# shellcheck source=/dev/null
source <(awk '/^_release_prepare_ordinary_sbom\(\) \(/{copy=1} copy{print} copy && /^\)/{exit}' "${DSR_TEST_HELPERS_FILE:-$PROJECT_ROOT/dsr}")
# shellcheck source=/dev/null
source <(awk '/^_release_sbom_policy\(\) \{/{copy=1} copy{print} copy && /^\}/{exit}' "${DSR_TEST_HELPERS_FILE:-$PROJECT_ROOT/dsr}")
# shellcheck source=/dev/null
source <(awk '/^(_release_file_size|_release_contract_report_interruption)\(\) \{/{copy=1} copy{print} copy && /^\}/{copy=0}' "${DSR_TEST_COMMAND_FILE:-$PROJECT_ROOT/dsr}")
# shellcheck source=/dev/null
source <(awk '/^_release_upgrade_[a-z_]+\(\) \{/{copy=1} copy{print} copy && /^\}/{copy=0}' "${DSR_TEST_HELPERS_FILE:-$PROJECT_ROOT/dsr}")
# shellcheck source=/dev/null
source <(awk '/^_dispatch_[a-z_]+\(\) \{/{copy=1} copy{print} copy && /^\}/{copy=0}' "${DSR_TEST_COMMAND_FILE:-$PROJECT_ROOT/dsr}")
# shellcheck source=/dev/null
source <(awk '/^cmd_release_dispatch\(\) \{/{copy=1} copy{print} copy && /^\}/{exit}' "${DSR_TEST_COMMAND_FILE:-$PROJECT_ROOT/dsr}")
# Large release results must pass through the actual public envelope as well.
# shellcheck source=/dev/null
source <(awk '/^json_envelope\(\) \{/{copy=1} copy{print} copy && /^# ====/{exit}' "${DSR_TEST_COMMAND_FILE:-$PROJECT_ROOT/dsr}")

TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/dsr-release-resume-tests.XXXXXXXX") || exit 4
# Retain the isolated fixtures and request logs for failure diagnosis.
printf 'Fixtures: %s\n' "$TEST_ROOT"
PASS=0 FAIL=0
log_info() { printf 'INFO: %s\n' "$*" >&2; }
log_ok() { log_info "$@"; }
log_warn() { printf 'WARN: %s\n' "$*" >&2; }
log_error() { printf 'ERROR: %s\n' "$*" >&2; }
log_debug() { :; }
log_set_tool() { :; }
_dsr_require() { :; }
act_load_repo_config() { return 0; }
act_get_repo() { printf 'owner/repo\n'; }
act_get_local_path() { printf '\n'; }
config_validate_release_contract() { return 0; }
config_get_release_contract_json() { printf '%s\n' "${STRICT_CONTRACT:-null}"; }
git_ops_version_to_tag() { printf 'v%s\n' "${1#v}"; }
gh_check() { return 0; }
gh_check_token() { return 0; }
_gh_resolve_token() { printf 'fixture-token\n'; }
_gh_response_header() { :; }
_gh_retry_pause() {
    printf 'PAUSE\n' >> "$CALLS"
    if [[ "${UPLOAD_STOP_STATUS:-0}" == 5 ]]; then
        printf 'UPLOAD-STOP 5\n' >> "$CALLS"
        return 5
    fi
}
_gh_is_rate_limited() { return 1; }
_release_require_publishable_artifacts() { return 0; }
_release_contract_create_nonce() { printf '%064d\n' 1; }
_release_contract_preflight() { printf 'STRICT-PREFLIGHT\n' >> "$CALLS"; return 4; }
gh_resolve_tag_sha() {
    printf 'TAG-RESOLVE %s %s\n' "$1" "$2" >> "$CALLS"
    if early_fixture_should_stop source; then
        if $EARLY_STOP_BODY; then printf '%s\n' "${STAGED_SOURCE_SHA:-0000000000000000000000000000000000000001}"; fi
        early_fixture_stop source
        return $?
    fi
    if [[ "${LATE_STOP_PHASE:-}" == source && "${LATE_STOP_STATUS:-0}" != 0 && ! -e "$CASE/late-stop" ]] &&
       late_fixture_uploads_verified; then
        late_fixture_stop verification "$LATE_STOP_STATUS"
        return $?
    fi
    if [[ -n "${STAGED_SOURCE_SHA:-}" ]]; then
        case "$STAGED_REMOTE_MODE" in
            unavailable) return 8 ;;
            moved) printf '%040d\n' 1; return 0 ;;
            after-publish)
                if [[ -f "$CASE/create-request.json" &&
                      "$(jq -r '.draft' "$CASE/release.json")" == false ]]; then
                    printf '%040d\n' 1; return 0
                fi ;;
            absent-*)
                # The fixture release record also serves as the POST template.
                # Until a POST really created/published it, the tag is absent.
                [[ -f "$CASE/create-request.json" &&
                   "$(jq -r '.draft' "$CASE/release.json")" == false ]] || return 8
                if [[ "$STAGED_REMOTE_MODE" == absent-wrong-created ]]; then
                    printf '%040d\n' 1; return 0
                fi ;;
        esac
        printf '%s\n' "$STAGED_SOURCE_SHA"
    else
        printf '%040d\n' 1
    fi
}
upgrade_verify_release_report() {
    printf 'UPGRADE\n' >> "$CALLS"
    jq -nc --arg tool "$1" --arg version "${2#v}" --slurpfile plan /dev/fd/3 '
        {mode:"hosts",status:"passed",verification_exit_code:0,dry_run:false,
         checks:[$plan[0].checks[] | {tool:$tool,binary:.request.config.binary_name,
             host,connection:.host_config.connection,expected_platform:.host_config.platform,
             platform:.host_config.platform,observed_hostname:"fixture",status:"passed",
             expected_version:$version,latest_version:$version,found_asset:true,dry_run:false,
             verification_exit_code:0,exit_code:0,output:""}],
         summary:{passed:($plan[0].checks|length),planned:0,failed:0,skipped:0,interrupted:0}}
    ' 3<<< "$3"
}
artifact_naming_generate_dual_for_tool() {
    local arch="$4"
    [[ "${COLLIDE_NAMES:-false}" == true ]] && arch=amd64
    jq -nc --arg versioned "tool-${2#v}-$3-$arch.$5" --arg compat "tool-$3-$arch.$5" \
        '{versioned:$versioned,compat:$compat,same:($versioned==$compat)}'
}

setup() {
    CASE="$TEST_ROOT/$1"
    mkdir -p "$CASE/artifacts" "$CASE/remote" "$CASE/state/releases" "$CASE/tmp" "$CASE/config/repos.d" "$CASE/dispatch"
    export DSR_STATE_DIR="$CASE/state" TMPDIR="$CASE/tmp" NO_COLOR=1
    export DSR_CONFIG_DIR="$CASE/config" DSR_REPOS_FILE="$CASE/config/repos.yaml"
    export DSR_CONFIG_FILE="$CASE/config/config.yaml"
    export ACT_REPOS_DIR="$CASE/config/repos.d"
    # The real retained-inventory gate consults the configured execution
    # lane. These fixtures describe local native artifacts, not an act job.
    printf 'targets: [linux/amd64]\n' > "$ACT_REPOS_DIR/tool.yaml"
    CALLS="$CASE/calls"
    : > "$CALLS"
    : > "$CASE/dispatch-calls.jsonl"
    printf '[]\n' > "$CASE/inventory.json"
    jq -nc '{id:9,tag_name:"v1.2.3",draft:false,prerelease:false,
      upload_url:"https://uploads.github.com/repos/owner/repo/releases/9/assets{?name,label}",
      html_url:"https://github.com/owner/repo/releases/tag/v1.2.3",assets:[]}' > "$CASE/release.json"
    printf 'real payload\n' > "$CASE/artifacts/payload.bin"
    export JSON_MODE=true DRY_RUN=false DSR_VERSION=fixture
    export DSR_GH_TOKEN=fixture-token DSR_RUN_ID=fixture-process
    export DSR_DISPATCH_ENABLED=true DSR_DISPATCH_EVENT=release-ready DSR_DISPATCH_REPOS=owner/downstream
    export DISPATCH_MAX_RETRIES=2 DISPATCH_RETRY_DELAY=0 DISPATCH_MAX_WAIT=0 DISPATCH_TIMEOUT=2
    unset DISPATCH_STATE_DIR
    DISPATCH_MODE=success DISPATCH_FAILURE_REPO=owner/b RELEASE_TEST_VERSION=1.2.3
    # Read by config_get and the command functions sourced dynamically above.
    # shellcheck disable=SC2034
    DSR_CONFIG=()
    STRICT_CONTRACT=null COLLIDE_NAMES=false
    LOOKUP_FAIL=false INVENTORY_FAIL=false UPLOAD_FAIL=false LOST_RESPONSE=false
    UPLOAD_STOP_STATUS=0 UPLOAD_STOP_COMMITTED=false
    CREATE_FAIL=true FINAL_DRIFT=false VISIBILITY_DRIFT=false FAIL_NAME=""
    CREATE_STOP_STATUS=0
    EARLY_STOP_BOUNDARY="" EARLY_STOP_STATUS=0 EARLY_STOP_BODY=false EARLY_STOP_OCCURRENCE=1
    LOST_CREATE_RESPONSE=false PUBLISH_FAIL=false LOST_PUBLISH_RESPONSE=false
    PUBLISH_STOP_STATUS=0 PUBLISH_STOP_COMMITTED=false
    RESTORE_STOP_STATUS=0 RESTORE_STOP_COMMITTED=false
    LATE_STOP_PHASE="" LATE_STOP_STATUS=0 LATE_EXPECT_UPLOADS=1 LATE_DIGESTLESS=false
    PUBLIC_VERIFY_UNAVAILABLE=false
    PUBLISH_ASSET_DRIFT=false PUBLISH_METADATA_DRIFT=false UPLOAD_METADATA_DRIFT=false
    UPLOAD_DESTINATION_DRIFT=false PUBLISH_DESTINATION_DRIFT=false
    EXTRA_ASSET=false DROP_SIDECAR="" CREATE_INTENT_DRIFT=false
    CONCURRENT_PUBLISH=false STAGED_SOURCE_SHA="" STAGED_REMOTE_MODE=valid
    API_ASSET_LABEL_SIZE=0 API_INVENTORY_FAIL_PAGE=0
    export DSR_RELEASE_STATE_RETRY_DELAY_SECONDS=0
    export GH_MAX_RETRIES=2 GH_RETRY_DELAY=0
}

# Admission faults can return complete-looking bytes before their nonzero
# status. Only the network boundary is adapted: the release caller must honor
# both halves of that result before it can upload or dispatch anything.
early_fixture_should_stop() {
    local boundary="$1" count=0
    [[ "${EARLY_STOP_BOUNDARY:-}" == "$boundary" && "${EARLY_STOP_STATUS:-0}" != 0 &&
       ! -e "$CASE/early-stop" ]] || return 1
    if [[ -f "$CASE/early-count" ]]; then count=$(< "$CASE/early-count"); fi
    count=$((count + 1))
    printf '%s\n' "$count" > "$CASE/early-count" || return 1
    [[ "$count" == "$EARLY_STOP_OCCURRENCE" ]]
}

early_fixture_stop() {
    : > "$CASE/early-stop" || return 4
    printf 'EARLY-STOP %s %s\n' "$1" "$EARLY_STOP_STATUS" >> "$CALLS"
    return "$EARLY_STOP_STATUS"
}

remote_put() {
    local name="$1" file="$2" digest="${3:-true}" id sha size
    id=$(jq 'length + 100' "$CASE/inventory.json") || return 1
    sha=$(_gh_asset_sha256 "$file") || return 1
    size=$(wc -c < "$file")
    cp "$file" "$CASE/remote/$id" || return 1
    jq --arg name "$name" --argjson id "$id" --argjson size "$size" \
        --arg sha "$sha" --argjson digest "$digest" \
        '. + [{id:$id,name:$name,state:"uploaded",size:$size,
               digest:(if $digest then "sha256:"+$sha else null end)}]' \
        "$CASE/inventory.json" > "$CASE/inventory.next" && \
        mv "$CASE/inventory.next" "$CASE/inventory.json"
}

# Faults begin only after real upload verification persisted its receipt.
# This keeps the interrupted read in the finalization phase rather than the
# shared uploader's earlier inventory lookup.
late_fixture_uploads_verified() {
    local receipt="$DSR_STATE_DIR/releases/tool-v1.2.3-upload.json"
    [[ -f "$receipt" ]] && jq -e --argjson count "$LATE_EXPECT_UPLOADS" \
        '(.uploaded|length) >= $count' "$receipt" >/dev/null
}

late_fixture_stop() {
    printf 'LATE-STOP %s %s\n' "$1" "$2" >> "$CALLS"
    : > "$CASE/late-stop"
    return "$2"
}

journal() {
    jq -nc --arg name "$1" '{uploaded:[{name:$name,status:"uploaded"}]}' > \
        "$DSR_STATE_DIR/releases/tool-v1.2.3-upload.json"
}

manifest() {
    local name="$1" target="${2:-}" format="${3:-none}" sha size
    sha=$(_gh_asset_sha256 "$CASE/artifacts/$name") || return 1
    size=$(wc -c < "$CASE/artifacts/$name") || return 1
    jq -nc --arg name "$name" --arg sha "$sha" --arg target "$target" --arg format "$format" \
        --argjson size "$size" \
        '{tool:"tool",version:"v1.2.3",status:"success",
          artifacts:[{name:$name,sha256:$sha,size_bytes:$size,target:$target,archive_format:$format}]}' > \
        "$CASE/artifacts/tool-v1.2.3-manifest.json"
}

# Build packaging materializes every final alias before the manifest is
# frozen. Preserve the owning artifact's bytes, size and target identity.
manifest_alias() {
    local original="$1" alias="$2" manifest_file="$CASE/artifacts/tool-v1.2.3-manifest.json"
    cp "$CASE/artifacts/$original" "$CASE/artifacts/$alias" || return 1
    jq --arg original "$original" --arg alias "$alias" \
        '.artifacts += [.artifacts[] | select(.name == $original) | .name=$alias]' \
        "$manifest_file" > "$CASE/manifest.next" &&
        mv "$CASE/manifest.next" "$manifest_file"
}

_release_contract_scan_release_by_tag() {
    printf 'SCAN %s %s\n' "$1" "$2" >> "$CALLS"
    if early_fixture_should_stop scan; then
        if $EARLY_STOP_BODY; then jq -nc --slurpfile release "$CASE/release.json" '{count:1,release:$release[0]}'; fi
        early_fixture_stop scan
        return $?
    fi
    $LOOKUP_FAIL && return 8
    jq -nc --slurpfile release "$CASE/release.json" '{count:1,release:$release[0]}'
}

gh_create_release() (
    { printf 'CREATE'; printf ' %q' "$@"; printf '\n'; } >> "$CALLS"
    $CREATE_FAIL && return 22
    # Exercise the real POST builder, transport response file and private
    # retention validator. Only GitHub's actual network boundary is replaced.
    source "$PROJECT_ROOT/src/github.sh"
    gh_check() { return 0; }
    _gh_check_cli_auth() { return 0; }
    _gh_api_with_gh() {
        [[ "$1" == repos/owner/repo/releases && "$2" == POST ]] || return 8
        printf '%s\n' "$3" > "$CASE/create-request.json"
        jq --slurpfile request "$CASE/create-request.json" '. + $request[0] | .assets=[] |
            .html_url="https://github.com/owner/repo/releases/tag/untagged-0123456789abcdef0123"' \
            "$CASE/release.json" > "$CASE/release.next" || return 8
        mv "$CASE/release.next" "$CASE/release.json" || return 8
        if [[ -n "$DROP_SIDECAR" ]]; then
            mv "$CASE/artifacts/$DROP_SIDECAR" "$CASE/dropped-sidecar" || return 8
        fi
        if $CREATE_INTENT_DRIFT; then
            jq '.publish=(.publish|not)' "$TMPDIR/intent.json" > "$TMPDIR/intent.next" || return 8
            chmod 600 "$TMPDIR/intent.next" || return 8
            mv "$TMPDIR/intent.next" "$TMPDIR/intent.json" || return 8
        fi
        $LOST_CREATE_RESPONSE && return 8
        cat "$CASE/release.json"
        if [[ "$CREATE_STOP_STATUS" != 0 ]]; then
            printf 'CREATE-STOP %s\n' "$CREATE_STOP_STATUS" >> "$CALLS"
            return "$CREATE_STOP_STATUS"
        fi
    }
    gh_create_release "$@"
)

gh_api() {
    printf 'API %s\n' "$*" >> "$CALLS"
    local endpoint="$1" method=GET data=""
    shift
    while (($#)); do
        case "$1" in
            --method) method="$2"; shift 2 ;;
            --data) data="$2"; shift 2 ;;
            --post) method=POST; data="$2"; shift 2 ;;
            *) shift ;;
        esac
    done
    if [[ "$method" == GET && "$endpoint" == repos/owner/repo/releases/tags/v1.2.3 ]] &&
       early_fixture_should_stop lookup; then
        if $EARLY_STOP_BODY; then cat "$CASE/release.json"; fi
        early_fixture_stop lookup
        return $?
    fi
    if [[ "$method" == PATCH ]]; then
        [[ "$endpoint" == repos/owner/repo/releases/9 ]] || return 8
        if [[ "$data" == '{"draft":false}' ]]; then
            printf 'PUBLISH\n' >> "$CALLS"
            if [[ "${FORMULAS_MUTATE_CONFIG:-false}" == true ]]; then
                printf 'formulas: {managers: [homebrew], scoop_bucket: other/unselected}\n' \
                    > "$DSR_CONFIG_FILE" || return 8
            fi
            if [[ "${UPGRADE_HOST_DRIFT_ON_PUBLISH:-false}" == true ]]; then
                printf '{"hosts":{}}\n' > "$DSR_HOSTS_FILE" || return 8
                printf 'binary_name: changed-after-publication\nupgrade_check_args: [wrong]\n' \
                    > "$ACT_REPOS_DIR/tool.yaml" || return 8
            fi
            $PUBLISH_FAIL && return 8
            if [[ "$PUBLISH_STOP_STATUS" != 0 ]] && ! $PUBLISH_STOP_COMMITTED; then
                late_fixture_stop publish "$PUBLISH_STOP_STATUS"
                return $?
            fi
        else
            [[ "$data" == '{"draft":true}' ]] || return 8
            printf 'RESTORE-DRAFT\n' >> "$CALLS"
            if [[ "$RESTORE_STOP_STATUS" != 0 ]] && ! $RESTORE_STOP_COMMITTED; then
                late_fixture_stop restore "$RESTORE_STOP_STATUS"
                return $?
            fi
        fi
        jq --argjson patch "$data" '. + $patch |
            .html_url=(if .draft then "https://github.com/owner/repo/releases/tag/untagged-fedcba9876543210"
                       else "https://github.com/owner/repo/releases/tag/v1.2.3" end)' \
            "$CASE/release.json" > "$CASE/release.next" &&
            mv "$CASE/release.next" "$CASE/release.json" || return 8
        if [[ "$data" == '{"draft":false}' ]]; then
            if $PUBLISH_ASSET_DRIFT; then
                jq 'map(.digest="sha256:"+("0"*64))' "$CASE/inventory.json" > "$CASE/inventory.next" &&
                    mv "$CASE/inventory.next" "$CASE/inventory.json" || return 8
            fi
            if $PUBLISH_METADATA_DRIFT; then
                jq '.body="Another publisher changed these notes"' "$CASE/release.json" > "$CASE/release.next" &&
                    mv "$CASE/release.next" "$CASE/release.json" || return 8
            fi
            if $PUBLISH_DESTINATION_DRIFT; then
                jq '.html_url="https://github.com/another/repo/releases/tag/v1.2.3"' \
                    "$CASE/release.json" > "$CASE/release.next" &&
                    mv "$CASE/release.next" "$CASE/release.json" || return 8
            fi
            if [[ "$PUBLISH_STOP_STATUS" != 0 ]]; then
                late_fixture_stop publish "$PUBLISH_STOP_STATUS"
                return $?
            fi
            $LOST_PUBLISH_RESPONSE && return 8
        elif [[ "$RESTORE_STOP_STATUS" != 0 ]]; then
            late_fixture_stop restore "$RESTORE_STOP_STATUS"
            return $?
        fi
        cat "$CASE/release.json"
        return 0
    fi
    if [[ "$method" == GET ]] && { [[ "$LATE_STOP_STATUS" != 0 ]] || $PUBLIC_VERIFY_UNAVAILABLE; } &&
       late_fixture_uploads_verified; then
        local visible_draft stop_read=false stop_stage=verification
        visible_draft=$(jq -r '.draft' "$CASE/release.json") || return 4
        if $PUBLIC_VERIFY_UNAVAILABLE && [[ "$visible_draft" == false &&
           "$endpoint" == repos/owner/repo/releases/9 && ! -e "$CASE/public-verify-unavailable" ]]; then
            : > "$CASE/public-verify-unavailable"
            printf 'PUBLIC-VERIFY-UNAVAILABLE\n' >> "$CALLS"
            return 8
        fi
        if [[ "$LATE_STOP_STATUS" != 0 && ! -e "$CASE/late-stop" ]]; then
            case "$LATE_STOP_PHASE" in
                metadata) [[ "$endpoint" == repos/owner/repo/releases/9 && "$visible_draft" == true ]] && stop_read=true ;;
                inventory) [[ "$endpoint" == repos/owner/repo/releases/9/assets\?* && "$visible_draft" == true ]] && stop_read=true ;;
                public-metadata) [[ "$endpoint" == repos/owner/repo/releases/9 && "$visible_draft" == false ]] && stop_read=true ;;
                public-inventory) [[ "$endpoint" == repos/owner/repo/releases/9/assets\?* && "$visible_draft" == false ]] && stop_read=true ;;
                existing-recheck) [[ "$endpoint" == repos/owner/repo/releases/9/assets\?* ]] && stop_read=true ;;
                restore-read)
                    if [[ "$endpoint" == repos/owner/repo/releases/9 && -e "$CASE/public-verify-unavailable" ]]; then
                        stop_read=true stop_stage=restore
                    fi ;;
            esac
            if $stop_read; then
                late_fixture_stop "$stop_stage" "$LATE_STOP_STATUS"
                return $?
            fi
        fi
    fi
    case "$endpoint" in
        repos/*/dispatches)
            # Keep the old network boundary usable as a negative control: an
            # adapter which still sends statelessly must expose real repeats.
            [[ "$method" == POST ]] || return 8
            local destination="${endpoint#repos/}" code
            destination="${destination%/dispatches}"
            code=$(dispatch_fixture_response "$destination" "$data") || return $?
            [[ "$code" == 204 ]] || return 7
            ;;
        repos/owner/repo/git/matching-refs/tags/v1.2.3)
            printf 'TAG-ABSENCE\n' >> "$CALLS"
            if early_fixture_should_stop absence; then
                if $EARLY_STOP_BODY; then printf '[]\n'; fi
                early_fixture_stop absence
                return $?
            fi
            case "$STAGED_REMOTE_MODE" in
                absent-unavailable) return 8 ;;
                absent-malformed) printf '[{"ref":"refs/tags/v1.2.3-rc.1","object":{"sha":"short"}}]\n' ;;
                absent-nonarray) printf '{}\n' ;;
                absent-prefix|absent-exact|absent-wrong-realm)
                    local suffix='-rc.1' remote_repo='owner/repo'
                    [[ "$STAGED_REMOTE_MODE" != absent-exact ]] || suffix=''
                    [[ "$STAGED_REMOTE_MODE" != absent-wrong-realm ]] || remote_repo='another/repo'
                    jq -nc --arg ref "refs/tags/v1.2.3$suffix" --arg repo "$remote_repo" --arg sha "$STAGED_SOURCE_SHA" \
                        '[{ref:$ref,url:("https://api.github.com/repos/"+$repo+"/git/"+$ref),
                           object:{type:"commit",sha:$sha,url:("https://api.github.com/repos/"+$repo+"/git/commits/"+$sha)}}]' ;;
                absent-empty|absent-wrong-created) printf '[]\n' ;;
                *) return 8 ;;
            esac
            ;;
        repos/owner/repo/releases/9/assets\?per_page=100\&page=*)
            $INVENTORY_FAIL && return 8
            local page="${endpoint##*page=}"
            [[ "$page" != "$API_INVENTORY_FAIL_PAGE" ]] || return 8
            if $FINAL_DRIFT && [[ -f "$CASE/post-complete" ]]; then
                jq 'map(.digest="sha256:"+("0"*64))' "$CASE/inventory.json" > "$CASE/inventory.next"
                mv "$CASE/inventory.next" "$CASE/inventory.json"
            fi
            jq --argjson page "$page" --argjson padding "$API_ASSET_LABEL_SIZE" --argjson digestless "$LATE_DIGESTLESS" '
                .[(($page-1)*100):($page*100)] |
                map((if $padding > 0 then . + {label:("x" * $padding)} else . end) |
                    if $digestless then .digest=null else . end)
            ' "$CASE/inventory.json"
            ;;
        repos/owner/repo/releases/tags/v1.2.3|repos/owner/repo/releases/9)
            if $VISIBILITY_DRIFT && [[ -f "$CASE/post-complete" ]]; then
                jq '.draft=true' "$CASE/release.json"
            else
                cat "$CASE/release.json"
            fi
            ;;
        repos/owner/repo/releases/assets/*)
            # Negative-control behavior: old cmd_release deletes valid assets.
            local id="${endpoint##*/}"
            if [[ "$method" == DELETE ]]; then
                jq --argjson id "$id" '[.[] | select(.id != $id)]' "$CASE/inventory.json" > "$CASE/inventory.next" &&
                    mv "$CASE/inventory.next" "$CASE/inventory.json"
            else
                jq -ce --argjson id "$id" '.[] | select(.id == $id)' "$CASE/inventory.json"
            fi
            ;;
        *) return 8 ;;
    esac
}

gh_download_release_asset() {
    printf 'DOWNLOAD %s %s\n' "$1" "$2" >> "$CALLS"
    if [[ "$LATE_STOP_PHASE" == download && "$LATE_STOP_STATUS" != 0 && ! -e "$CASE/late-stop" ]] &&
       late_fixture_uploads_verified; then
        late_fixture_stop verification "$LATE_STOP_STATUS"
        return $?
    fi
    [[ ! -e "$3" ]] && cp "$CASE/remote/$2" "$3"
}

dispatch_fixture_response() {
    local destination="$1" body="$2" code=204 rc=0
    printf 'DISPATCH\nDISPATCH-URL %s\n' "$(jq -r '.client_payload.release_url' <<< "$body")" >> "$CALLS"
    jq -c --arg destination "$destination" '. + {destination:$destination}' <<< "$body" >> "$CASE/dispatch-calls.jsonl" || return 4
    printf '%s' "$body" > "$CASE/dispatch/${destination//\//_}.json" || return 4
    if [[ "$destination" == "$DISPATCH_FAILURE_REPO" ]]; then
        case "$DISPATCH_MODE" in
            reject) code=422 ;;
            uncertain) code=000; rc=28 ;;
            interrupted) code=204; rc="${DISPATCH_STOP_STATUS:-130}" ;;
        esac
    fi
    if [[ "$DISPATCH_MODE" == draft-after-first && "$destination" == owner/a ]]; then
        jq '.draft=true' "$CASE/release.json" > "$CASE/dispatch-release.next" &&
            mv "$CASE/dispatch-release.next" "$CASE/release.json" || return 4
    fi
    printf '%s' "$code"
    return "$rc"
}

curl() {
    local response="" headers="" payload="" url="" arg name
    while (($#)); do
        arg="$1"; shift
        case "$arg" in
            -o|--output) response="$1"; shift ;;
            -D|--dump-header) headers="$1"; shift ;;
            --data-binary) payload="${1#@}"; shift ;;
            https://uploads.github.com/*) url="$arg" ;;
            https://api.github.com/repos/*/dispatches) url="$arg" ;;
        esac
    done
    [[ -n "$response" && -n "$headers" && -n "$payload" && -n "$url" ]] || return 4
    if [[ "$url" == https://api.github.com/repos/*/dispatches ]]; then
        local destination="${url#https://api.github.com/repos/}" body code rc=0
        destination="${destination%/dispatches}"
        # Dispatch passes private curl configuration on stdin. Consume it
        # without persisting credentials in request logs or assertion output.
        cat >/dev/null
        body=$(cat "$payload") || return 4
        code=$(dispatch_fixture_response "$destination" "$body") || rc=$?
        printf 'HTTP/2 %s\r\n\r\n' "$code" > "$headers"
        printf '{}' > "$response"
        printf '%s' "$code"
        return "$rc"
    fi
    name="${url##*?name=}"
    name="${name//%2B/+}"
    printf 'POST %s\n' "$name" >> "$CALLS"
    printf 'UPLOAD-VISIBILITY %s %s\n' "$name" "$(jq -r '.draft' "$CASE/release.json")" >> "$CALLS"
    printf 'HTTP/1.1 201 Created\r\n\r\n' > "$headers"
    if [[ "$UPLOAD_STOP_STATUS" == 5 ]]; then printf '503'; return 0; fi
    if [[ "$UPLOAD_STOP_STATUS" != 0 ]] && ! $UPLOAD_STOP_COMMITTED; then
        printf 'UPLOAD-STOP %s\n' "$UPLOAD_STOP_STATUS" >> "$CALLS"
        return "$UPLOAD_STOP_STATUS"
    fi
    if $UPLOAD_FAIL || [[ "$name" == "$FAIL_NAME" ]]; then printf '503'; return 0; fi
    remote_put "$name" "$payload" || return 4
    if [[ -n "${DRIFT_MANIFEST_AFTER_UPLOAD:-}" ]]; then
        printf '\n' >> "$DRIFT_MANIFEST_AFTER_UPLOAD" || return 4
    fi
    jq -c '.[-1]' "$CASE/inventory.json" > "$response"
    if $EXTRA_ASSET && ! jq -e 'any(.[]; .name=="unexpected.bin")' "$CASE/inventory.json" >/dev/null; then
        remote_put unexpected.bin "$payload" || return 4
    fi
    if $UPLOAD_METADATA_DRIFT; then
        jq '.body="Another publisher changed these notes"' "$CASE/release.json" > "$CASE/release.next" &&
            mv "$CASE/release.next" "$CASE/release.json" || return 4
    fi
    if $UPLOAD_DESTINATION_DRIFT; then
        jq '.html_url="https://github.com/another/repo/releases/tag/v1.2.3"' \
            "$CASE/release.json" > "$CASE/release.next" &&
            mv "$CASE/release.next" "$CASE/release.json" || return 4
    fi
    if $CONCURRENT_PUBLISH; then
        jq '.draft=false | .html_url="https://github.com/owner/repo/releases/tag/v1.2.3"' \
            "$CASE/release.json" > "$CASE/release.next" &&
            mv "$CASE/release.next" "$CASE/release.json" || return 4
    fi
    : > "$CASE/post-complete"
    if [[ "$UPLOAD_STOP_STATUS" != 0 ]]; then
        printf 'UPLOAD-STOP %s\n' "$UPLOAD_STOP_STATUS" >> "$CALLS"
        return "$UPLOAD_STOP_STATUS"
    fi
    if $LOST_RESPONSE; then printf '000'; return 28; fi
    printf '201'
}

run_release() {
    STATUS=0
    # Cases without a build manifest exercise the explicit --no-manifest
    # upload of a directory as-is.
    local -a manifest_args=()
    [[ -f "$CASE/artifacts/tool-v1.2.3-manifest.json" ]] || manifest_args=(--no-manifest)
    cmd_release tool "$RELEASE_TEST_VERSION" --artifacts "$CASE/artifacts" ${manifest_args[@]+"${manifest_args[@]}"} "$@" \
        > "$CASE/stdout" 2> "$CASE/stderr" || STATUS=$?
}

run_dispatch_recovery() {
    STATUS=0
    cmd_release_dispatch "$@" > "$CASE/stdout" 2> "$CASE/stderr" || STATUS=$?
}

run_test() {
    local name="$1"
    if ( "$name" ); then
        PASS=$((PASS+1)); printf 'PASS: %s\n' "$name"
    else
        FAIL=$((FAIL+1)); printf 'FAIL: %s\n' "$name"
    fi
}

# Exercise the real credential resolution and owned deadline, with only the
# external gh executable replaced. The existing GitHub transport fixture stays
# in place so a bad admission decision exposes CREATE/upload/PUBLISH calls.
release_auth_setup() {
    local phase="$1"
    setup "release_auth_$phase" || return 1
    # The ordinary recovery cases replace these functions with always-success
    # fixtures. Restore their complete production implementations for admission.
    # shellcheck source=/dev/null
    source <(awk '/^(gh_check|gh_check_token|gh_require_auth|_gh_resolve_token|_gh_check_cli_auth)\(\) \{/{copy=1}
        copy{print} copy && /^\}/{copy=0}' "${DSR_TEST_GITHUB_MODULE:-$PROJECT_ROOT/src/github.sh}") || return 1
    mkdir "$CASE/auth-bin" || return 1
    cat > "$CASE/auth-bin/gh" <<'SH'
#!/usr/bin/env bash
set -uo pipefail
printf '%s\n' "$*" >> "$DSR_RELEASE_AUTH_CASE/auth-calls"
case "$*" in
    'auth token --hostname github.com')
        case "$DSR_RELEASE_AUTH_PHASE" in
            token-cancel-*) exit "${DSR_RELEASE_AUTH_PHASE##*-}" ;;
            token-timeout) command sleep 10; exit 0 ;;
            missing-token) exit 1 ;;
            fallback-cancel|fallback-timeout)
                if [[ -f "$DSR_RELEASE_AUTH_CASE/token-served" ]]; then
                    [[ "$DSR_RELEASE_AUTH_PHASE" != fallback-cancel ]] || exit 130
                    command sleep 10
                    exit 0
                fi
                : > "$DSR_RELEASE_AUTH_CASE/token-served"
                ;;
        esac
        printf 'release-fixture-token\n'
        ;;
    'auth status --hostname github.com')
        [[ "${GH_HOST:-}" == github.com && "${GH_TOKEN:-}" == release-fixture-token ]] || exit 9
        case "$DSR_RELEASE_AUTH_PHASE" in
            auth-cancel-*) exit "${DSR_RELEASE_AUTH_PHASE##*-}" ;;
            auth-timeout) command sleep 10 ;;
            auth-required) exit 4 ;;
            fallback|fallback-cancel|fallback-timeout) exit 1 ;;
            healthy) exit 0 ;;
            *) exit 9 ;;
        esac
        ;;
    *) exit 9 ;;
esac
SH
    chmod 700 "$CASE/auth-bin/gh" || return 1
    : > "$CASE/auth-calls"
    export DSR_RELEASE_AUTH_PHASE="$phase" DSR_RELEASE_AUTH_CASE="$CASE"
    export PATH="$CASE/auth-bin:$PATH" GH_API_TIMEOUT=10
    # Real stored-token lookup makes forbidden fallback visible as a second
    # credential request, while never reading the operator's real credentials.
    export DSR_GH_TOKEN='' GITHUB_TOKEN='' GH_TOKEN=''
    export DSR_DISPATCH_ENABLED=false
    CREATE_FAIL=false
    cp "$CASE/artifacts/payload.bin" "$CASE/payload.before" || return 1
}

release_auth_refused() {
    local expected="$1"
    [[ "$STATUS" -eq "$expected" && ! -s "$CALLS" &&
       ! -e "$DSR_STATE_DIR/builds" && ! -e "$CASE/create-request.json" &&
       ! -e "$CASE/artifacts/SHA256SUMS" ]] || return 1
    cmp -s "$CASE/payload.before" "$CASE/artifacts/payload.bin" || return 1
    [[ -z "$(find "$DSR_STATE_DIR/releases" -mindepth 1 -print -quit)" ]] || return 1
    jq -es --argjson expected "$expected" '
        length == 1 and (.[0] | .command == "release" and .status == "error" and
            .exit_code == $expected and .details.stage == "authentication" and
            .details.repo == "" and .details.version == "1.2.3" and .details.tag == "" and
            (.details.error | type == "string" and length > 0))
    ' "$CASE/stdout" >/dev/null
}

test_release_auth_cancellation_never_falls_back_or_publishes() {
    local phase status
    for phase in auth-cancel token-cancel; do
        for status in 2 129 130 131 143; do
            release_auth_setup "$phase-$status" || return 1
            run_release
            release_auth_refused 5 || return 1
            [[ $(grep -c '^auth token ' "$CASE/auth-calls") -eq 1 ]] || return 1
            if [[ "$phase" == auth-cancel ]]; then
                [[ $(grep -c '^auth status ' "$CASE/auth-calls") -eq 1 ]] || return 1
            else
                ! grep -q '^auth status ' "$CASE/auth-calls" || return 1
            fi
            printf '  preserved %s cancellation %s before release state\n' "$phase" "$status"
        done
    done
}

test_release_auth_token_fallback_preserves_cancellation() {
    release_auth_setup fallback-cancel || return 1
    run_release
    release_auth_refused 5 && [[ $(grep -c '^auth token ' "$CASE/auth-calls") -eq 2 ]]
}

test_release_auth_deadlines_never_publish() {
    local phase tokens
    for phase in auth-timeout token-timeout fallback-timeout; do
        release_auth_setup "$phase" || return 1
        GH_API_TIMEOUT=1
        run_release
        release_auth_refused 8 || return 1
        tokens=1
        [[ "$phase" != fallback-timeout ]] || tokens=2
        [[ $(grep -c '^auth token ' "$CASE/auth-calls") -eq "$tokens" ]] || return 1
        printf '  bounded %s before release state\n' "$phase"
    done
}

test_release_auth_invalid_deadline_never_launches_credentials() {
    local deadline
    for deadline in 0 -1 1.5 invalid 1000000; do
        release_auth_setup "invalid-deadline-$deadline" || return 1
        GH_API_TIMEOUT="$deadline"
        run_release
        release_auth_refused 4 && [[ ! -s "$CASE/auth-calls" ]] || return 1
    done
}

test_release_auth_refusal_never_tries_another_transport() {
    local phase
    for phase in auth-required missing-token; do
        release_auth_setup "$phase" || return 1
        run_release
        release_auth_refused 3 && [[ $(grep -c '^auth token ' "$CASE/auth-calls") -eq 1 ]] || return 1
    done
}

test_release_auth_healthy_and_token_fallback_still_publish() {
    local phase tokens
    for phase in healthy fallback; do
        release_auth_setup "$phase" || return 1
        run_release
        [[ "$STATUS" -eq 0 ]] && grep -q '^CREATE ' "$CALLS" &&
            grep -Fxq 'POST payload.bin' "$CALLS" && grep -Fxq PUBLISH "$CALLS" || return 1
        jq -es 'length == 1 and (.[0] | .status == "success" and .exit_code == 0 and
            .details.verification == "ok" and .details.draft == false)' "$CASE/stdout" >/dev/null || return 1
        # The upload fixture uses the real named-upload adapter, which
        # independently resolves the stored token once more before POST.
        tokens=2
        [[ "$phase" != fallback ]] || tokens=3
        [[ $(grep -c '^auth token ' "$CASE/auth-calls") -eq "$tokens" ]] || return 1
        printf '  preserved successful %s publication\n' "$phase"
    done
}

# Exercise the first remote observations separately from upload/finalization
# interruption: a JSON-looking response with a failed status grants no release
# authority. Retained fixtures make forbidden requests and mutations visible.
early_admission_case() {
    local scenario="$1" stop_status="$2" response_body="$3" expected_status="${4:-5}"
    local identity_before identity_after original_intent="" original_response="" boundary
    local expected_stage=verification
    local -a options=() selected_inputs=() retained_custody=()
    case "$scenario" in
        source-before|source-after|absence)
            manifest_source_setup "early_${scenario}_${stop_status}_${response_body}" || return 1
            ;;
        *) setup "early_${scenario}_${stop_status}_${response_body}" || return 1 ;;
    esac
    case "$scenario" in
        lookup) boundary=lookup ;;
        scan) boundary=scan; options=(--resume) ;;
        origin)
            boundary=origin expected_stage=origin_tag
            command git init -q "$CASE/checkout" &&
                command git -C "$CASE/checkout" -c user.name=fixture -c user.email=fixture@example.invalid \
                    commit -q --allow-empty -m tagged &&
                command git -C "$CASE/checkout" tag v1.2.3 || return 1
            STAGED_SOURCE_SHA=$(command git -C "$CASE/checkout" rev-parse HEAD) || return 1
            act_get_local_path() { printf '%s\n' "$CASE/checkout"; }
            git_ops_tag_exists() { command git -C "$1" rev-parse -q --verify "refs/tags/$2" >/dev/null; }
            git_ops_tag_sha() { command git -C "$1" rev-parse --verify "$2^{commit}"; }
            git() {
                if [[ "${1:-}" == -C && "${2:-}" == "$CASE/checkout" && "${3:-}" == ls-remote ]]; then
                    printf 'ORIGIN-LOOKUP\n' >> "$CALLS"
                    if early_fixture_should_stop origin; then
                        if $EARLY_STOP_BODY; then printf '%s\trefs/tags/v1.2.3\n' "$STAGED_SOURCE_SHA"; fi
                        early_fixture_stop origin
                        return $?
                    fi
                    printf '%s\trefs/tags/v1.2.3\n' "$STAGED_SOURCE_SHA"
                    return 0
                fi
                command git "$@"
            }
            ;;
        verify-tag) boundary=source; options=(--verify-tag) ;;
        source-before) boundary=source ;;
        source-after) boundary=source; EARLY_STOP_OCCURRENCE=2 ;;
        absence) boundary=absence; STAGED_REMOTE_MODE=absent-empty ;;
        *) return 1 ;;
    esac
    EARLY_STOP_BOUNDARY="$boundary" EARLY_STOP_STATUS="$stop_status" EARLY_STOP_BODY="$response_body"
    selected_inputs=("$CASE/artifacts/payload.bin")
    if [[ -f "$CASE/artifacts/tool-v1.2.3-manifest.json" ]]; then
        selected_inputs+=("$CASE/artifacts/tool-v1.2.3-manifest.json")
    fi
    identity_before=$(release_custody_inventory "${selected_inputs[@]}") || return 1
    cp "$CASE/inventory.json" "$CASE/inventory.before" || return 1
    run_release ${options[@]+"${options[@]}"} --verify-upgrade
    cp "$CASE/stdout" "$CASE/stopped.stdout" && cp "$CASE/stderr" "$CASE/stopped.stderr" &&
        cp "$CALLS" "$CASE/stopped.calls" || return 1
    [[ $STATUS -eq $expected_status && -f "$CASE/early-stop" &&
       "$(tail -n 1 "$CALLS")" == "EARLY-STOP $boundary $stop_status" ]] || {
        printf 'Admission %s/%s returned %s; expected %s with no request after EARLY-STOP\n' \
            "$scenario" "$stop_status" "$STATUS" "$expected_status" >&2
        return 1
    }
    ! grep -Eq '^POST |^PUBLISH|^RESTORE-DRAFT|^DISPATCH|^UPGRADE' "$CALLS" || return 1
    cmp -s "$CASE/inventory.before" "$CASE/inventory.json" || return 1
    identity_after=$(release_custody_inventory "${selected_inputs[@]}") || return 1
    [[ "$identity_after" == "$identity_before" ]] || return 1
    if [[ "$scenario" == origin ]]; then
        [[ ! -e "$DSR_STATE_DIR/builds" &&
           -z "$(find "$DSR_STATE_DIR/releases" -mindepth 1 -print -quit)" ]] || return 1
    fi
    release_custody_try_acquire v1.2.3 && release_custody_try_acquire 1.2.3 || return 1
    if [[ "$expected_status" == 5 ]]; then
        jq -es --argjson code "$stop_status" --arg stage "$expected_stage" '
            length==1 and (.[0]|.command=="release" and .status=="error" and .exit_code==5 and
                .details.verification=="interrupted" and
                .details.interruption=={stage:$stage,exit_code:$code,outcome:"unconfirmed"})
        ' "$CASE/stdout" >/dev/null || return 1
    else
        # A transient incomplete lookup is still a refusal, but it is not a
        # cancellation. Complete-looking bytes cannot turn either into success.
        ! jq -e '.status=="success" or .exit_code==0 or .details.verification=="interrupted"' \
            "$CASE/stdout" >/dev/null 2>&1 || return 1
    fi
    if [[ "$scenario" == source-after ]]; then
        [[ $(grep -c '^CREATE ' "$CALLS") -eq 1 ]] || return 1
        jq -e '.draft==true and .assets==[]' "$CASE/release.json" >/dev/null || return 1
        retained_custody=("$DSR_STATE_DIR"/releases/dsr-publication.*/intent.json)
        [[ ${#retained_custody[@]} -eq 1 && -f "${retained_custody[0]}" ]] || return 1
        original_intent=${retained_custody[0]}
        retained_custody=("${original_intent%/*}"/dsr-api-response.????????)
        [[ ${#retained_custody[@]} -eq 1 && -f "${retained_custody[0]}" ]] || return 1
        original_response=${retained_custody[0]}
        identity_before=$(release_custody_inventory "${selected_inputs[@]}" "$original_intent" "$original_response") || return 1
    elif [[ "$scenario" != lookup ]]; then
        ! grep -q '^CREATE ' "$CALLS" || return 1
    fi

    # An explicit retry re-observes the same release. It must still complete
    # after the refusal without another create, replacing payload bytes, or
    # acquiring publication authority from a failed observation.
    EARLY_STOP_STATUS=0 STAGED_REMOTE_MODE=valid
    : > "$CALLS"
    run_release --resume --verify-upgrade
    [[ $STATUS -eq 0 ]] && ! grep -q '^CREATE ' "$CALLS" &&
        grep -Fxq 'POST payload.bin' "$CALLS" && grep -Fxq DISPATCH "$CALLS" &&
        grep -Fxq UPGRADE "$CALLS" || return 1
    jq -es 'length==1 and (.[0]|.status=="success" and .exit_code==0 and
        .details.verification=="ok" and .details.draft==false)' "$CASE/stdout" >/dev/null || return 1
    if [[ -n "$original_intent" ]]; then
        identity_after=$(release_custody_inventory "${selected_inputs[@]}" "$original_intent" "$original_response") || return 1
        [[ "$identity_after" == "$identity_before" ]] && grep -Fxq PUBLISH "$CALLS" || return 1
    else
        identity_after=$(release_custody_inventory "${selected_inputs[@]}") || return 1
        [[ "$identity_after" == "$identity_before" ]] && ! grep -q '^PUBLISH$' "$CALLS" || return 1
    fi
    return 0
}

test_ordinary_admission_cancelled_lookup_with_body() { early_admission_case lookup 130 true; }
test_ordinary_admission_cancelled_lookup_without_body() { early_admission_case lookup 130 false; }
test_ordinary_admission_timed_out_lookup_with_body() { early_admission_case lookup 124 true; }
test_ordinary_admission_incomplete_lookup_with_body() { early_admission_case lookup 8 true 7; }
test_ordinary_admission_cancelled_resume_scan() { early_admission_case scan 5 true; }
test_ordinary_admission_cancelled_origin_read() { early_admission_case origin 130 true; }
test_ordinary_admission_cancelled_verify_tag() { early_admission_case verify-tag 130 true; }
test_ordinary_admission_cancelled_source_before_create() { early_admission_case source-before 130 true; }
test_ordinary_admission_cancelled_absence_probe() { early_admission_case absence 124 true; }
test_ordinary_admission_cancelled_source_after_create() { early_admission_case source-after 130 true; }

# Keep the output old without regenerating checksum files during publication.
# The actual prune command must be able to select it by age when no lease is
# held. The fixture alias is only for existing network helpers; cmd_release
# receives the real canonical directory, never that alias.
release_custody_setup() {
    setup "$1"
    export DSR_CACHE_DIR="$CASE/cache"
    RELEASE_CUSTODY_ARTIFACTS="$DSR_STATE_DIR/artifacts/tool-v1.2.3"
    mkdir -p "$DSR_STATE_DIR/artifacts" "$DSR_CACHE_DIR" || return 1
    mv "$CASE/artifacts" "$RELEASE_CUSTODY_ARTIFACTS" || return 1
    ln -s "$RELEASE_CUSTODY_ARTIFACTS" "$CASE/artifacts" || return 1
    manifest payload.bin || return 1
    cp "$CASE/artifacts/tool-v1.2.3-manifest.json" "$RELEASE_CUSTODY_ARTIFACTS-manifest.json" || return 1
    local digest
    digest=$(_gh_asset_sha256 "$CASE/artifacts/payload.bin") || return 1
    printf '%s  payload.bin\n' "$digest" > "$CASE/artifacts/SHA256SUMS" || return 1
    printf '%s  payload.bin\n' "$digest" > "$CASE/artifacts/payload.bin.sha256" || return 1
    python3 - "$RELEASE_CUSTODY_ARTIFACTS" "$RELEASE_CUSTODY_ARTIFACTS-manifest.json" <<'PY'
import os, sys, time
old = time.time() - 60 * 86400
for path in sys.argv[1:]:
    os.utime(path, (old, old))
PY
}

release_custody_inventory() {
    python3 - "$@" <<'PY'
import hashlib, json, os, pathlib, sys
rows = []
for name in sys.argv[1:]:
    root = pathlib.Path(name)
    paths = [root] + (sorted(root.rglob('*')) if root.is_dir() else [])
    for path in paths:
        if not path.exists() and not path.is_symlink():
            rows.append([str(path), None])
            continue
        info = path.lstat()
        content = (os.readlink(path) if path.is_symlink() else
                   hashlib.sha256(path.read_bytes()).hexdigest() if path.is_file() else '')
        rows.append([str(path), info.st_dev, info.st_ino, info.st_mode,
                     info.st_uid, info.st_gid, info.st_mtime_ns, content])
print(json.dumps(rows, sort_keys=True))
PY
}

release_custody_wait_for() {
    local marker="$1" attempt
    for ((attempt=0; attempt<200; attempt++)); do
        [[ ! -f "$marker" ]] || return 0
        sleep 0.025
    done
    printf 'Timed out waiting for %s\n' "$marker" >&2
    return 1
}

release_custody_open_gate() {
    # Nonblocking open also makes a failed observer bounded: no test can hang
    # trying to release a worker that has already exited.
    python3 - "$1" <<'PY'
import os, sys
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_NONBLOCK)
try:
    os.write(fd, b'continue\n')
finally:
    os.close(fd)
PY
}

release_custody_try_acquire() (
    local version="$1" result=0
    build_state_init || return 1
    build_lock_acquire tool "$version" || result=$?
    if [[ "$result" == 0 ]]; then
        build_lock_release tool "$version" || return 1
    fi
    return "$result"
)

release_custody_start_holder() {
    local version="$1" mode="$2"
    mkfifo "$CASE/holder-gate" || return 1
    (
        build_state_init || exit 1
        build_lock_acquire tool "$version" || exit 1
        if [[ "$mode" == inherited ]]; then
            (
                exec 8<> "$CASE/holder-gate"
                : > "$CASE/holder-ready"
                IFS= read -r -t 30 _release_gate <&8
            ) &
            # Closing only this coordinator's descriptor leaves the worker's
            # inherited open description locked after the coordinator exits.
            build_lock_release tool "$version" || exit 1
        else
            exec 8<> "$CASE/holder-gate"
            : > "$CASE/holder-ready"
            IFS= read -r -t 30 _release_gate <&8 || exit 1
            build_lock_release tool "$version" || exit 1
        fi
    ) > "$CASE/holder.log" 2>&1 &
    RELEASE_CUSTODY_HOLDER_PID=$!
    if [[ "$mode" == inherited ]]; then
        wait "$RELEASE_CUSTODY_HOLDER_PID" || return 1
    fi
    release_custody_wait_for "$CASE/holder-ready"
}

release_custody_stop_holder() {
    local version="$1" mode="$2" attempt
    release_custody_open_gate "$CASE/holder-gate" || return 1
    if [[ "$mode" != inherited ]]; then
        wait "$RELEASE_CUSTODY_HOLDER_PID" || return 1
    fi
    for ((attempt=0; attempt<200; attempt++)); do
        if _build_lock_probe "$DSR_STATE_DIR/builds/tool/$version/.lock"; then return 0; fi
        sleep 0.025
    done
    return 1
}

release_custody_result() {
    (($# == 0)) && return 0
    printf 'Custody regression: %s\n' "$@" >&2
    return 1
}

test_release_keeps_artifacts_during_publication() {
    release_custody_setup custody_prune || return 1
    local publisher status=0 probe_status=0 prune_status=0 before after problems=()
    mkfifo "$CASE/scan-gate" || return 1
    # Pause only the existing GitHub boundary, after real local admission and
    # checksum validation. No network request or lease operation is mocked.
    _release_contract_scan_release_by_tag() {
        printf 'SCAN %s %s\n' "$1" "$2" >> "$CALLS"
        if [[ ! -e "$CASE/scan-ready" ]]; then
            exec 8<> "$CASE/scan-gate"
            : > "$CASE/scan-ready"
            IFS= read -r -t 30 _release_gate <&8 || return 8
            exec 8>&-
        fi
        jq -nc --slurpfile release "$CASE/release.json" '{count:1,release:$release[0]}'
    }
    cmd_release tool 1.2.3 --artifacts "$RELEASE_CUSTODY_ARTIFACTS" --resume --no-dispatch \
        > "$CASE/stdout" 2> "$CASE/stderr" &
    publisher=$!
    if release_custody_wait_for "$CASE/scan-ready"; then
        release_custody_try_acquire v1.2.3 > "$CASE/canonical.log" 2>&1 || probe_status=$?
        [[ "$probe_status" == 2 ]] || problems+=("canonical lease available during publication: $probe_status")
        probe_status=0
        release_custody_try_acquire 1.2.3 > "$CASE/bare.log" 2>&1 || probe_status=$?
        [[ "$probe_status" == 2 ]] || problems+=("bare lease available during publication: $probe_status")
        before=$(release_custody_inventory "$RELEASE_CUSTODY_ARTIFACTS" "$RELEASE_CUSTODY_ARTIFACTS-manifest.json")
        "$PROJECT_ROOT/dsr" --json --state-dir "$DSR_STATE_DIR" --cache-dir "$DSR_CACHE_DIR" \
            prune --max-age 30 --keep-last 0 --no-keep-releases --force \
            > "$CASE/prune.stdout" 2> "$CASE/prune.stderr" || prune_status=$?
        after=$(release_custody_inventory "$RELEASE_CUSTODY_ARTIFACTS" "$RELEASE_CUSTODY_ARTIFACTS-manifest.json")
        [[ "$prune_status" == 0 && "$before" == "$after" ]] || problems+=("prune changed active publication inputs")
        jq -e --arg path "$RELEASE_CUSTODY_ARTIFACTS" '
            any(.details.retained_artifact_paths[]?; .path==$path and .reason=="build_custody") and
            all(.details.pruned_paths[]?; .path!=$path and .path!=($path+"-manifest.json"))
        ' "$CASE/prune.stdout" >/dev/null || problems+=("prune did not report complete artifact retention")
        release_custody_open_gate "$CASE/scan-gate" || problems+=("could not release publication observer")
    else
        problems+=("publication never reached its network boundary")
    fi
    wait "$publisher" || status=$?
    [[ "$status" == 0 ]] && jq -es 'length==1 and .[0].command=="release" and
        .[0].exit_code==0 and .[0].details.success==4' "$CASE/stdout" >/dev/null ||
        problems+=("publication failed after retained inputs were released")
    release_custody_try_acquire v1.2.3 > "$CASE/canonical-after.log" 2>&1 || problems+=("canonical lease remained held")
    release_custody_try_acquire 1.2.3 > "$CASE/bare-after.log" 2>&1 || problems+=("bare lease remained held")
    release_custody_result "${problems[@]}"
}

release_custody_busy_case() {
    local version="$1" mode="$2" forged_flag="$3" status=0 probe_status=0 before after problems=()
    release_custody_setup "custody_busy_${version}_${mode}_${forged_flag}" || return 1
    release_custody_start_holder "$version" "$mode" || return 1
    if [[ "$forged_flag" == true ]]; then export DSR_BUILD_LOCK_HELD_BY_CALLER=1;
    else unset DSR_BUILD_LOCK_HELD_BY_CALLER; fi
    before=$(release_custody_inventory "$RELEASE_CUSTODY_ARTIFACTS" "$RELEASE_CUSTODY_ARTIFACTS-manifest.json")
    cmd_release tool 1.2.3 --artifacts "$RELEASE_CUSTODY_ARTIFACTS" --resume --no-dispatch \
        > "$CASE/stdout" 2> "$CASE/stderr" || status=$?
    after=$(release_custody_inventory "$RELEASE_CUSTODY_ARTIFACTS" "$RELEASE_CUSTODY_ARTIFACTS-manifest.json")
    [[ "$status" == 2 ]] || problems+=("busy $version $mode custody returned $status")
    [[ ! -s "$CALLS" && "$before" == "$after" ]] || problems+=("busy publication reached the API or changed inputs")
    if [[ "$version" == 1.2.3 ]]; then
        _build_lock_probe "$DSR_STATE_DIR/builds/tool/v1.2.3/.lock" || probe_status=$?
        [[ "$probe_status" == 0 ]] || problems+=("partial acquisition leaked the canonical lease")
    fi
    release_custody_stop_holder "$version" "$mode" || problems+=("fixture custody did not release")
    release_custody_try_acquire v1.2.3 > "$CASE/canonical-after.log" 2>&1 || problems+=("canonical lease remained held")
    release_custody_try_acquire 1.2.3 > "$CASE/bare-after.log" 2>&1 || problems+=("bare lease remained held")
    release_custody_result "${problems[@]}"
}

test_release_refuses_busy_canonical_custody() { release_custody_busy_case v1.2.3 coordinator false; }
test_release_refuses_busy_bare_custody() { release_custody_busy_case 1.2.3 coordinator false; }
test_release_refuses_inherited_worker_custody() { release_custody_busy_case v1.2.3 inherited false; }
test_release_caller_flag_cannot_bypass_custody() { release_custody_busy_case v1.2.3 coordinator true; }

test_release_borrows_fallback_custody_without_releasing_it() {
    release_custody_setup custody_fallback || return 1
    build_state_init || return 1
    build_lock_acquire tool v1.2.3 || return 1
    local before after output status=0 probe_status=0 problems=()
    before=$(release_custody_inventory "$DSR_STATE_DIR/builds/tool/v1.2.3")
    trap 'printf "caller exit\n" >> "$CASE/caller-exit"' EXIT
    trap -p EXIT > "$CASE/caller-trap.before"
    export DSR_BUILD_LOCK_HELD_BY_CALLER=1
    # This is fallback's actual call form: the registered lease descriptor is
    # inherited by a command substitution, while its acquiring shell survives.
    output=$(cmd_release tool 1.2.3 --artifacts "$RELEASE_CUSTODY_ARTIFACTS" --resume --no-dispatch \
        2> "$CASE/stderr") || status=$?
    printf '%s\n' "$output" > "$CASE/stdout"
    trap -p EXIT > "$CASE/caller-trap.after"
    cmp -s "$CASE/caller-trap.before" "$CASE/caller-trap.after" && [[ ! -e "$CASE/caller-exit" ]] ||
        problems+=("release replaced or ran its caller's exit trap")
    after=$(release_custody_inventory "$DSR_STATE_DIR/builds/tool/v1.2.3")
    [[ "$status" == 0 && "$before" == "$after" ]] || problems+=("borrowed publication failed or rewrote ancestor custody")
    jq -es 'length==1 and .[0].command=="release" and .[0].exit_code==0 and
        .[0].details.success==4' "$CASE/stdout" >/dev/null || problems+=("borrowed release did not emit one successful result")
    _build_lock_probe "$DSR_STATE_DIR/builds/tool/v1.2.3/.lock" || probe_status=$?
    [[ "$probe_status" == 2 ]] || problems+=("release dropped the ancestor lease")
    probe_status=0
    _build_lock_probe "$DSR_STATE_DIR/builds/tool/1.2.3/.lock" || probe_status=$?
    [[ "$probe_status" == 0 ]] || problems+=("release leaked its newly acquired bare lease")
    build_lock_release tool v1.2.3 || problems+=("ancestor could not release its own lease")
    release_custody_result "${problems[@]}"
}

test_release_cleanup_failure_emits_one_error() {
    release_custody_setup custody_cleanup_failure || return 1
    # Change real custody metadata at the existing API boundary. The original
    # kernel lease remains held; cleanup must refuse to close an unverified
    # descriptor and report that failure before emitting its final result.
    _release_contract_scan_release_by_tag() {
        printf 'SCAN %s %s\n' "$1" "$2" >> "$CALLS"
        local lock_file="$DSR_STATE_DIR/builds/tool/v1.2.3/.lock"
        if [[ -f "$lock_file" && ! -e "$CASE/original-custody" ]]; then
            cp "$lock_file" "$CASE/original-custody" || return 8
            printf 'changed fixture custody record\n' > "$lock_file" || return 8
        fi
        jq -nc --slurpfile release "$CASE/release.json" '{count:1,release:$release[0]}'
    }
    local status=0 probe_status=0 problems=()
    cmd_release tool 1.2.3 --artifacts "$RELEASE_CUSTODY_ARTIFACTS" --resume --no-dispatch \
        > "$CASE/stdout" 2> "$CASE/stderr" || status=$?
    [[ "$status" == 4 ]] || problems+=("unverifiable cleanup returned $status")
    jq -es 'length==1 and .[0].command=="release" and .[0].status=="error" and
        .[0].exit_code==4 and .[0].details.success==4 and .[0].details.stage=="build_custody" and
        (.[0].details.error | type=="string" and length>0)' "$CASE/stdout" >/dev/null ||
        problems+=("cleanup failure did not emit one accurate error result")
    if [[ -f "$CASE/original-custody" ]] &&
       [[ "$(cat "$DSR_STATE_DIR/builds/tool/v1.2.3/.lock")" == 'changed fixture custody record' ]]; then
        # Restore only this test's original metadata so the real probe can
        # check that exiting the private release shell closed its lease.
        cp "$CASE/original-custody" "$DSR_STATE_DIR/builds/tool/v1.2.3/.lock" || return 1
        _build_lock_probe "$DSR_STATE_DIR/builds/tool/v1.2.3/.lock" || probe_status=$?
        [[ "$probe_status" == 0 ]] || problems+=("cleanup failure leaked a live descriptor")
    else
        problems+=("release rewrote changed custody metadata")
    fi
    release_custody_result "${problems[@]}"
}

test_release_early_failure_releases_owned_custody() {
    release_custody_setup custody_failed_input || return 1
    printf 'changed after manifest creation\n' >> "$CASE/artifacts/payload.bin"
    local status=0 version probe_status problems=()
    cmd_release tool 1.2.3 --artifacts "$RELEASE_CUSTODY_ARTIFACTS" --resume --no-dispatch \
        > "$CASE/stdout" 2> "$CASE/stderr" || status=$?
    [[ "$status" == 4 && ! -s "$CALLS" ]] || problems+=("invalid input was not refused before the API")
    for version in v1.2.3 1.2.3; do
        [[ -f "$DSR_STATE_DIR/builds/tool/$version/.lock.lease" ]] || problems+=("input was read without $version custody")
        probe_status=0
        _build_lock_probe "$DSR_STATE_DIR/builds/tool/$version/.lock" || probe_status=$?
        [[ "$probe_status" == 0 ]] || problems+=("failed admission left $version custody held")
    done
    release_custody_result "${problems[@]}"
}

test_release_dry_run_creates_no_build_custody() {
    release_custody_setup custody_dry_run || return 1
    local before after status=0
    before=$(release_custody_inventory "$DSR_STATE_DIR" "$DSR_CACHE_DIR")
    DRY_RUN=true cmd_release tool 1.2.3 --artifacts "$RELEASE_CUSTODY_ARTIFACTS" --resume --no-dispatch \
        > "$CASE/stdout" 2> "$CASE/stderr" || status=$?
    after=$(release_custody_inventory "$DSR_STATE_DIR" "$DSR_CACHE_DIR")
    [[ "$status" == 0 && "$before" == "$after" && ! -s "$CALLS" ]] &&
        jq -es 'length==1 and .[0].command=="release" and .[0].status=="dry_run" and .[0].exit_code==0' \
            "$CASE/stdout" >/dev/null
}

release_retention_receipt_is_private() {
    local receipt="$DSR_STATE_DIR/releases/tool-v1.2.3-upload.json" mode
    [[ -f "$receipt" && ! -L "$receipt" ]] || return 1
    mode=$(stat -c '%a' "$receipt" 2>/dev/null || stat -f '%Lp' "$receipt") || return 1
    [[ "$mode" == 600 ]] && jq -e '
        .schema=="dsr.release_upload_receipt.v1" and .repo=="owner/repo" and
        .tag=="v1.2.3" and .release_id==9 and (.uploaded|length)==4 and
        all(.uploaded[]; (.sha256|test("^[0-9a-f]{64}$")) and (.remote_id|type=="number"))
    ' "$receipt" >/dev/null
}

release_retention_newer_sets() {
    # Make the completed release older than the five sets kept by default.
    # These are ordinary owned fixtures; no publication marker is fabricated.
    python3 - "$RELEASE_CUSTODY_ARTIFACTS" <<'PY'
import json, pathlib, shutil, sys
original = pathlib.Path(sys.argv[1])
manifest = json.loads((original / 'tool-v1.2.3-manifest.json').read_text())
for patch in range(4, 9):
    tag = 'v1.2.' + str(patch)
    directory = original.with_name('tool-' + tag)
    directory.mkdir()
    for name in ('payload.bin', 'payload.bin.sha256', 'SHA256SUMS'):
        shutil.copy2(original / name, directory / name)
    content = json.dumps(dict(manifest, version=tag)) + '\n'
    (directory / ('tool-' + tag + '-manifest.json')).write_text(content)
    directory.with_name(directory.name + '-manifest.json').write_text(content)
PY
}

release_retention_completed_case() {
    local draft="$1" status=0 before after phase receipt problems=()
    release_custody_setup "retention_completed_$draft" || return 1
    jq --argjson draft "$draft" '.draft=$draft' "$CASE/release.json" > "$CASE/release.next" &&
        mv "$CASE/release.next" "$CASE/release.json" || return 1
    cmd_release tool 1.2.3 --artifacts "$RELEASE_CUSTODY_ARTIFACTS" --resume --no-dispatch \
        > "$CASE/stdout" 2> "$CASE/stderr" || status=$?
    [[ "$status" == 0 ]] && jq -e --argjson draft "$draft" '
        .exit_code==0 and .details.draft==$draft and .details.success==4 and .details.failed==0
    ' "$CASE/stdout" >/dev/null || return 1
    release_retention_receipt_is_private || problems+=("completed publication lost its private upload receipt")
    release_retention_newer_sets || return 1
    receipt="$DSR_STATE_DIR/releases/tool-v1.2.3-upload.json"
    before=$(release_custody_inventory "$RELEASE_CUSTODY_ARTIFACTS" \
        "$RELEASE_CUSTODY_ARTIFACTS-manifest.json" "$receipt")
    for phase in dry-run force; do
        status=0
        # Keep the real defaults: thirty days, five newest sets, and retention
        # for release uploads. The old completed set must survive both passes.
        "$PROJECT_ROOT/dsr" --json --state-dir "$DSR_STATE_DIR" --cache-dir "$DSR_CACHE_DIR" \
            prune "--$phase" > "$CASE/prune-$phase.stdout" 2> "$CASE/prune-$phase.stderr" || status=$?
        after=$(release_custody_inventory "$RELEASE_CUSTODY_ARTIFACTS" \
            "$RELEASE_CUSTODY_ARTIFACTS-manifest.json" "$receipt")
        [[ "$status" == 0 && "$before" == "$after" ]] || problems+=("$phase changed completed publication inputs")
        jq -e '.details.keep_last==5 and .details.keep_releases==true and
            .details.kept_for_releases==1 and .details.pruned_count==0' \
            "$CASE/prune-$phase.stdout" >/dev/null || problems+=("$phase did not apply default release retention")
    done
    status=0
    "$PROJECT_ROOT/dsr" --json --state-dir "$DSR_STATE_DIR" --cache-dir "$DSR_CACHE_DIR" \
        prune --no-keep-releases --force > "$CASE/prune-explicit.stdout" 2> "$CASE/prune-explicit.stderr" || status=$?
    [[ "$status" == 0 && ! -e "$RELEASE_CUSTODY_ARTIFACTS" &&
        ! -e "$RELEASE_CUSTODY_ARTIFACTS-manifest.json" ]] || problems+=("explicit release pruning did not remove the old set")
    jq -e --arg path "$RELEASE_CUSTODY_ARTIFACTS" '
        .details.keep_releases==false and .details.pruned_count==2 and
        ([.details.pruned_paths[].path]|sort)==([$path,($path+"-manifest.json")]|sort)
    ' "$CASE/prune-explicit.stdout" >/dev/null || problems+=("explicit pruning did not remove exactly the old artifact set")
    release_custody_result "${problems[@]}"
}

test_release_retains_completed_publication_for_default_prune() { release_retention_completed_case false; }
test_release_retains_completed_draft_for_default_prune() { release_retention_completed_case true; }

test_release_retained_receipt_never_authorizes_resume() {
    release_custody_setup retention_resume || return 1
    local status=0 remote_id problems=()
    cmd_release tool 1.2.3 --artifacts "$RELEASE_CUSTODY_ARTIFACTS" --resume --no-dispatch \
        > "$CASE/stdout" 2> "$CASE/stderr" || status=$?
    [[ "$status" == 0 ]] || return 1
    release_retention_receipt_is_private || problems+=("completed publication did not retain its receipt")
    : > "$CALLS"
    status=0
    cmd_release tool 1.2.3 --artifacts "$RELEASE_CUSTODY_ARTIFACTS" --resume --no-dispatch \
        > "$CASE/repeated.stdout" 2> "$CASE/repeated.stderr" || status=$?
    [[ "$status" == 0 ]] && ! grep -q '^POST\|^CREATE\|--method DELETE' "$CALLS" &&
        grep -q 'assets?per_page=100&page=1 --no-cache' "$CALLS" &&
        jq -e '.details.success==4 and .details.failed==0' "$CASE/repeated.stdout" >/dev/null ||
        problems+=("resume did not freshly verify and reuse the completed remote inventory")
    release_retention_receipt_is_private || problems+=("verified resume lost the private retention receipt")
    remote_id=$(jq -er '.[] | select(.name=="payload.bin") | .id' "$CASE/inventory.json") || return 1
    # Corrupt only the mock remote copy and omit its digest, forcing real
    # download hashing even though the completed upload receipt still exists.
    chmod u+w "$CASE/remote/$remote_id" || return 1
    printf 'fake payload\n' > "$CASE/remote/$remote_id" || return 1
    jq 'map(if .name=="payload.bin" then .digest=null else . end)' "$CASE/inventory.json" > "$CASE/inventory.next" &&
        mv "$CASE/inventory.next" "$CASE/inventory.json" || return 1
    : > "$CALLS"
    status=0
    cmd_release tool 1.2.3 --artifacts "$RELEASE_CUSTODY_ARTIFACTS" --resume --no-dispatch \
        > "$CASE/changed.stdout" 2> "$CASE/changed.stderr" || status=$?
    [[ "$status" == 1 ]] && grep -Fxq "DOWNLOAD owner/repo $remote_id" "$CALLS" &&
        ! grep -q '^POST\|^CREATE\|^PUBLISH\|--method DELETE' "$CALLS" &&
        jq -e '.exit_code==1 and .details.failed>0' "$CASE/changed.stdout" >/dev/null ||
        problems+=("retained receipt hid changed remote bytes or permitted destructive repair")
    release_custody_result "${problems[@]}"
}

test_saved_name_missing_remotely_is_uploaded() {
    setup missing
    journal payload.bin
    run_release --resume
    [[ $STATUS -eq 0 ]] && grep -Fxq 'POST payload.bin' "$CALLS" &&
        ! grep -q '^CREATE' "$CALLS" &&
        jq -es 'length == 1 and .[0].details.success == 1' "$CASE/stdout" >/dev/null
}

test_identical_remote_is_reused_without_deletion() {
    setup identical
    remote_put payload.bin "$CASE/artifacts/payload.bin"
    jq --slurpfile assets "$CASE/inventory.json" '.assets=$assets[0]' "$CASE/release.json" > "$CASE/release.next"
    mv "$CASE/release.next" "$CASE/release.json"
    run_release --resume
    [[ $STATUS -eq 0 ]] && ! grep -q '^POST\|--method DELETE' "$CALLS" &&
        grep -q 'assets?per_page=100&page=1 --no-cache' "$CALLS"
}

test_saved_name_with_changed_remote_fails_closed() {
    setup changed
    journal payload.bin
    printf 'fake payload\n' > "$CASE/different"
    remote_put payload.bin "$CASE/different"
    run_release --resume
    [[ $STATUS -eq 1 ]] && ! grep -q '^POST\|^DISPATCH\|--method DELETE' "$CALLS" &&
        [[ -s "$DSR_STATE_DIR/releases/tool-v1.2.3-upload.json" ]] &&
        jq -e '.status=="partial" and .details.failed==1' "$CASE/stdout" >/dev/null
}

test_legacy_digestless_assets_are_hashed() {
    setup digestless
    remote_put payload.bin "$CASE/artifacts/payload.bin" false
    journal payload.bin
    run_release --resume
    [[ $STATUS -eq 0 ]] && grep -q '^DOWNLOAD owner/repo 100$' "$CALLS" && ! grep -q '^POST' "$CALLS"
}

test_unavailable_inventory_is_not_success() {
    setup inventory
    journal payload.bin
    INVENTORY_FAIL=true
    run_release --resume
    [[ $STATUS -eq 1 ]] && ! grep -q '^POST\|^DISPATCH' "$CALLS"
}

test_failed_resume_lookup_never_creates() {
    setup lookup
    LOOKUP_FAIL=true
    run_release --resume
    [[ $STATUS -eq 7 ]] && ! grep -q '^CREATE\|^POST\|^DISPATCH' "$CALLS"
}

# The public command, verifier, configured argv and updater process are real.
# The surrounding suite provides local release/upload/dispatch adapters.
release_upgrade_receipt_case() {
    local mode="$1" expected_rc=0
    setup "release_upgrade_$mode" || return 1
    # shellcheck source=../../src/upgrade_verify_remote.sh
    source "$PROJECT_ROOT/src/upgrade_verify_remote.sh" || return 1
    mkdir "$CASE/bin" || return 1
    printf '%s\n' 'upgrade_check_args: ["probe", "--latest"]' >> "$ACT_REPOS_DIR/tool.yaml"
    export UPGRADE_TEST_MODE="$mode" UPGRADE_TEST_CALLS="$CASE/updater-calls"
    export PATH="$CASE/bin:$PATH"
    cat > "$CASE/bin/tool" <<'UPDATER'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$UPGRADE_TEST_CALLS"
[[ "$#" == 2 && "$1" == probe && "$2" == --latest ]] || exit 4
case "$UPGRADE_TEST_MODE" in
    failed) printf 'Updater refused the request\n'; exit 17 ;;
    interrupted) printf 'Partial updater output\n'; kill -TERM "$$" ;;
    wrong-version) printf 'Latest version: 9.9.9\n' ;;
    large) awk 'BEGIN {for (i=0; i<10000; ++i) printf "0123456789abcdef"; print ""}'
           printf 'Latest version: 1.2.3\n' ;;
    *) printf 'Latest version: 1.2.3\n' ;;
esac
UPDATER
    chmod 700 "$CASE/bin/tool" || return 1
    local -a options=(--resume --no-dispatch --verify-upgrade)
    case "$mode" in
        draft) jq '.draft=true' "$CASE/release.json" > "$CASE/draft.json" &&
                   mv "$CASE/draft.json" "$CASE/release.json" || return 1 ;;
        upload-failed) UPLOAD_FAIL=true; expected_rc=1 ;;
        dry-run) DRY_RUN=true ;;
        human) JSON_MODE=false ;;
        invalid)
            upgrade_verify_release_report() {
                printf 'adapter\n' >> "$UPGRADE_TEST_CALLS"
                printf '%s\n' '{"status":"passed"}' '{"status":"passed"}'
            } ;;
    esac
    run_release "${options[@]}"
    [[ "$STATUS" == "$expected_rc" ]] || return 1
    if [[ "$mode" == human ]]; then
        [[ "$(cat "$UPGRADE_TEST_CALLS")" == 'probe --latest' ]] &&
            grep -q 'Upgrade verification passed for tool' "$CASE/stderr" &&
            ! grep -q 'upgrade_verification' "$CASE/stdout"
        return $?
    fi
    # jq alone would accept trailing blank records or two separate documents.
    [[ "$(tail -c 2 "$CASE/stdout")" == '}' ]] &&
        jq -es --argjson code "$expected_rc" 'length == 1 and .[0].exit_code == $code' \
            "$CASE/stdout" >/dev/null || return 1
    case "$mode" in
        draft|upload-failed|dry-run)
            local reason="$mode"
            [[ "$mode" != upload-failed ]] || reason=release_failed
            [[ "$mode" != dry-run ]] || reason=dry_run
            [[ ! -e "$UPGRADE_TEST_CALLS" ]] &&
                jq -e --arg reason "$reason" '.details.upgrade_verification ==
                    {status:"skipped",reason:$reason}' "$CASE/stdout" >/dev/null
            return $? ;;
        invalid)
            [[ "$(cat "$UPGRADE_TEST_CALLS")" == adapter ]] &&
                jq -e '.status=="success" and .details.upgrade_verification.status=="error" and
                       .details.upgrade_verification.verification_exit_code==0' "$CASE/stdout" >/dev/null
            return $? ;;
    esac
    [[ "$(cat "$UPGRADE_TEST_CALLS")" == 'probe --latest' ]] || return 1
    jq -e --arg mode "$mode" '
        .status=="success" and .details.draft==false and .details.release_id==9 and
        (.details.upgrade_verification | .tool=="tool" and .binary=="tool" and .expected_version=="1.2.3" and
          (if $mode=="failed" then .status=="failed" and .verification_exit_code==1 and
                .exit_code==17 and .output=="Updater refused the request"
           elif $mode=="interrupted" then .status=="interrupted" and .verification_exit_code==5 and
                .exit_code==143 and (.output|contains("Partial updater output")) and .found_asset==false
           elif $mode=="wrong-version" then .status=="failed" and .verification_exit_code==1 and
                .exit_code==0 and .latest_version=="9.9.9"
           else .status=="passed" and .verification_exit_code==0 and .exit_code==0 and
                .latest_version=="1.2.3" and
                (if $mode=="large" then (.output|length)>150000 and (.output|endswith("Latest version: 1.2.3"))
                 else .output=="Latest version: 1.2.3" end)
           end))' "$CASE/stdout" >/dev/null
}

test_release_upgrade_receipt_passed() { release_upgrade_receipt_case passed; }
test_release_upgrade_receipt_failed() { release_upgrade_receipt_case failed; }
test_release_upgrade_receipt_wrong_version() { release_upgrade_receipt_case wrong-version; }
test_release_upgrade_receipt_interrupted() { release_upgrade_receipt_case interrupted; }
test_release_upgrade_receipt_large() { release_upgrade_receipt_case large; }
test_release_upgrade_receipt_draft() { release_upgrade_receipt_case draft; }
test_release_upgrade_receipt_upload_failure() { release_upgrade_receipt_case upload-failed; }
test_release_upgrade_receipt_dry_run() { release_upgrade_receipt_case dry-run; }
test_release_upgrade_receipt_human() { release_upgrade_receipt_case human; }
test_release_upgrade_receipt_invalid() { release_upgrade_receipt_case invalid; }

# Post-release host checks use the real controller, bundled worker, configured
# argv, updater processes and report validator. Only GitHub and SSH transports
# are fixtures; an SSH fixture executes the actual received worker program.
release_upgrade_hosts_setup() {
    local mode="$1" platform
    setup "release_upgrade_hosts_$mode" || return 1
    # shellcheck source=../../src/upgrade_verify_remote.sh
    source "$PROJECT_ROOT/src/upgrade_verify_remote.sh" || return 1
    platform=$(_upgrade_host_platform) || return 1
    export DSR_HOSTS_FILE="$CASE/config/hosts.yaml"
    jq -nc --arg platform "$platform" '{hosts:{
        local:{platform:$platform,connection:"local"},
        remote:{platform:$platform,connection:"ssh",ssh_host:"fixture-remote"},
        disabled:{platform:$platform,connection:"ssh",ssh_host:"fixture-disabled",enabled:false}
    }}' > "$DSR_HOSTS_FILE" || return 1
    printf 'binary_name: tool\nupgrade_check_args: [probe, "--latest", "literal ; argument"]\n' \
        >> "$ACT_REPOS_DIR/tool.yaml" || return 1
    mkdir "$CASE/upgrade-bin" || return 1
    export PATH="$CASE/upgrade-bin:$PATH" UPGRADE_HOST_TEST_MODE="$mode"
    export UPGRADE_HOST_TEST_CALLS="$CASE/updater-calls" UPGRADE_HOST_SSH_CALLS="$CASE/ssh-calls"
    export UPGRADE_HOST_RELEASE_CALLS="$CALLS" UPGRADE_HOST_TEST_DEST=local
    export UPGRADE_HOST_DRIFT_ON_PUBLISH=false
    export DSR_UPGRADE_HOST_TIMEOUT=20 DSR_BUILD_TIMEOUT=10 UPGRADE_VERIFY_TIMEOUT=5
    cat > "$CASE/upgrade-bin/tool" <<'UPDATER'
#!/usr/bin/env bash
[[ $# == 3 && $1 == probe && $2 == --latest && $3 == 'literal ; argument' ]] || exit 4
printf '%s\n' "$UPGRADE_HOST_TEST_DEST" >> "$UPGRADE_HOST_TEST_CALLS"
printf 'UPGRADE-HOST %s\n' "$UPGRADE_HOST_TEST_DEST" >> "$UPGRADE_HOST_RELEASE_CALLS"
case "$UPGRADE_HOST_TEST_MODE" in
    wrong-version) printf 'Latest version: 9.9.9\n' ;;
    interrupted) printf 'Partial updater output\n'; kill -TERM "$$" ;;
    large) awk 'BEGIN {for (i=0; i<10000; ++i) printf "0123456789abcdef"; print ""}'
           printf 'Latest version: 1.2.3\n' ;;
    *) printf 'Latest version: 1.2.3\n' ;;
esac
UPDATER
    cat > "$CASE/upgrade-bin/ssh" <<'SSH'
#!/usr/bin/env bash
set -uo pipefail
while (($#)); do
    case "$1" in -o) shift 2 ;; -T) shift ;; *) break ;; esac
done
[[ $# == 2 && $1 == fixture-remote && $2 == 'env -u BASH_ENV -u ENV bash --noprofile --norc -s' ]] || exit 64
printf '%s\n' "$1" >> "$UPGRADE_HOST_SSH_CALLS"
[[ $UPGRADE_HOST_TEST_MODE != unavailable ]] || exit 255
if [[ $UPGRADE_HOST_TEST_MODE == transport-interrupted ]]; then
    exec python3 -c 'import os,signal;signal.signal(signal.SIGINT,signal.SIG_DFL);os.kill(os.getpid(),signal.SIGINT)'
fi
export UPGRADE_HOST_TEST_DEST="$1"
exec env -u BASH_ENV -u ENV bash --noprofile --norc -s
SSH
    chmod 700 "$CASE/upgrade-bin/tool" "$CASE/upgrade-bin/ssh" || return 1
    CREATE_FAIL=false
}

release_upgrade_hosts_case() {
    local mode="$1" expected_rc=0 platform
    release_upgrade_hosts_setup "$mode" || return 1
    local -a options=(--no-dispatch --verify-upgrade-host 'remote,local')
    case "$mode" in
        all-hosts) options=(--no-dispatch --verify-upgrade-all-hosts) ;;
        platform)
            platform=$(_upgrade_host_platform) || return 1
            jq '.hosts.other={platform:"windows/amd64",connection:"ssh",ssh_host:"not-selected"}' \
                "$DSR_HOSTS_FILE" > "$CASE/hosts.next" && mv "$CASE/hosts.next" "$DSR_HOSTS_FILE" || return 1
            options=(--no-dispatch '--verify-upgrade-host=remote,other' --verify-upgrade-host 'local,remote'
                "--verify-upgrade-platform=$platform") ;;
        frozen) export UPGRADE_HOST_DRIFT_ON_PUBLISH=true ;;
        draft) options+=(--draft) ;;
        dry-run) DRY_RUN=true ;;
        upload-failed) UPLOAD_FAIL=true; expected_rc=1 ;;
        human) JSON_MODE=false ;;
    esac
    run_release "${options[@]}"
    [[ "$STATUS" == "$expected_rc" ]] || return 1
    case "$mode" in
        draft|dry-run|upload-failed)
            [[ ! -e "$UPGRADE_HOST_TEST_CALLS" && ! -e "$UPGRADE_HOST_SSH_CALLS" ]] || return 1
            local reason="$mode"
            [[ "$mode" != upload-failed ]] || reason=release_failed
            [[ "$mode" != dry-run ]] || reason=dry_run
            jq -e --arg reason "$reason" '.details.upgrade_verification.status=="skipped" and
                .details.upgrade_verification.reason==$reason' "$CASE/stdout" >/dev/null || return 1
            if [[ "$mode" == dry-run ]]; then
                [[ ! -s "$CALLS" && ! -e "$DSR_STATE_DIR/builds" ]] || return 1
                jq -e '.details.upgrade_verification.mode=="hosts" and
                    .details.upgrade_verification.plan.summary.planned==2 and
                    [.details.upgrade_verification.plan.checks[].host]==["remote","local"]' "$CASE/stdout" >/dev/null || return 1
            fi
            return 0 ;;
    esac
    # No worker can execute until the exact ordinary release is public.
    if [[ "$mode" == transport-interrupted ]]; then
        grep -Fxq PUBLISH "$CALLS" && ! grep -q '^UPGRADE-HOST ' "$CALLS" || return 1
    else
        awk '/^PUBLISH$/{published=1} /^UPGRADE-HOST /{if(!published) exit 1; seen=1} END{if(!seen) exit 1}' \
            "$CALLS" || return 1
    fi
    [[ "$(cat "$UPGRADE_HOST_SSH_CALLS")" == fixture-remote ]] || return 1
    if [[ "$mode" == human ]]; then
        [[ $(wc -l < "$UPGRADE_HOST_TEST_CALLS") -eq 2 ]] &&
            grep -q 'Upgrade verification passed for tool' "$CASE/stderr"
        return $?
    fi
    jq -es 'length==1 and .[0].status=="success" and .[0].exit_code==0 and
        .[0].details.draft==false and .[0].details.release_id==9' "$CASE/stdout" >/dev/null || return 1
    case "$mode" in
        interrupted|transport-interrupted)
            jq -e '.details.upgrade_verification | .mode=="hosts" and .status=="interrupted" and
                .verification_exit_code==5 and .summary.interrupted==1 and .summary.passed==0 and
                (.checks|length)==1 and .checks[0].host=="remote"' "$CASE/stdout" >/dev/null || return 1
            if [[ "$mode" == interrupted ]]; then [[ $(wc -l < "$UPGRADE_HOST_TEST_CALLS") -eq 1 ]]
            else [[ ! -e "$UPGRADE_HOST_TEST_CALLS" ]]; fi
            return $? ;;
        unavailable)
            [[ "$(cat "$UPGRADE_HOST_TEST_CALLS")" == local ]] &&
                jq -e '.details.upgrade_verification | .status=="failed" and .verification_exit_code==1 and
                    .summary.failed==1 and .summary.passed==1 and .checks[0].verification_exit_code==8 and
                    .checks[0].platform==null and .checks[1].status=="passed"' "$CASE/stdout" >/dev/null
            return $? ;;
        wrong-version)
            [[ $(wc -l < "$UPGRADE_HOST_TEST_CALLS") -eq 2 ]] &&
                jq -e '.details.upgrade_verification | .status=="failed" and .verification_exit_code==1 and
                    .summary.failed==2 and all(.checks[]; .expected_version=="1.2.3" and
                        .latest_version=="9.9.9" and .exit_code==0)' "$CASE/stdout" >/dev/null
            return $? ;;
    esac
    [[ $(wc -l < "$UPGRADE_HOST_TEST_CALLS") -eq 2 ]] || return 1
    jq -e --arg mode "$mode" '.details.upgrade_verification | .mode=="hosts" and .status=="passed" and
        .verification_exit_code==0 and .summary.passed==2 and (.checks|length)==2 and
        ([.checks[].host]|sort)==["local","remote"] and all(.checks[]; .expected_version=="1.2.3" and
            .latest_version=="1.2.3" and .platform==.expected_platform and .status=="passed" and
            (if $mode=="large" then (.output|length)>150000 else true end))' "$CASE/stdout" >/dev/null || return 1
    if [[ "$mode" == frozen ]]; then
        jq -e '.hosts=={}' "$DSR_HOSTS_FILE" >/dev/null &&
            grep -q changed-after-publication "$ACT_REPOS_DIR/tool.yaml"
    fi
}

test_release_upgrade_hosts_passed() { release_upgrade_hosts_case passed; }
test_release_upgrade_hosts_all() { release_upgrade_hosts_case all-hosts; }
test_release_upgrade_hosts_platform() { release_upgrade_hosts_case platform; }
test_release_upgrade_hosts_frozen() { release_upgrade_hosts_case frozen; }
test_release_upgrade_hosts_wrong_version() { release_upgrade_hosts_case wrong-version; }
test_release_upgrade_hosts_unavailable() { release_upgrade_hosts_case unavailable; }
test_release_upgrade_hosts_interrupted() { release_upgrade_hosts_case interrupted; }
test_release_upgrade_hosts_transport_interrupted() { release_upgrade_hosts_case transport-interrupted; }
test_release_upgrade_hosts_large() { release_upgrade_hosts_case large; }
test_release_upgrade_hosts_human() { release_upgrade_hosts_case human; }
test_release_upgrade_hosts_draft() { release_upgrade_hosts_case draft; }
test_release_upgrade_hosts_dry_run() { release_upgrade_hosts_case dry-run; }
test_release_upgrade_hosts_upload_failure() { release_upgrade_hosts_case upload-failed; }

test_release_upgrade_local_frozen() {
    release_upgrade_hosts_setup local-frozen || return 1
    # A local request neither needs nor consults a configured host route.
    mv "$DSR_HOSTS_FILE" "$CASE/original-hosts.yaml" || return 1
    export UPGRADE_HOST_DRIFT_ON_PUBLISH=true
    cat > "$CASE/upgrade-bin/changed-after-publication" <<'UPDATER'
#!/usr/bin/env bash
printf 'unselected updater\n' >> "$UPGRADE_HOST_TEST_CALLS"
printf 'Latest version: 1.2.3\n'
UPDATER
    chmod 700 "$CASE/upgrade-bin/changed-after-publication" || return 1
    run_release --no-dispatch --verify-upgrade
    [[ "$STATUS" == 0 && "$(cat "$UPGRADE_HOST_TEST_CALLS")" == local &&
       ! -e "$UPGRADE_HOST_SSH_CALLS" ]] &&
        grep -q '^PUBLISH$' "$CALLS" &&
        grep -q changed-after-publication "$ACT_REPOS_DIR/tool.yaml" &&
        jq -e '.details.upgrade_verification | .mode == null and .binary == "tool" and
            .status == "passed" and .verification_exit_code == 0 and
            .expected_version == "1.2.3" and .latest_version == "1.2.3"' "$CASE/stdout" >/dev/null
}

test_release_upgrade_local_invalid_plan() {
    local mode
    for mode in scalar empty multiline timeout; do
        (
            release_upgrade_hosts_setup "local-invalid-$mode" || exit 1
            case "$mode" in
                scalar) printf 'upgrade_check_args: broken\n' > "$ACT_REPOS_DIR/tool.yaml" ;;
                empty) printf 'upgrade_check_args: []\n' > "$ACT_REPOS_DIR/tool.yaml" ;;
                multiline) printf 'upgrade_check_args: ["probe\\nmutated"]\n' > "$ACT_REPOS_DIR/tool.yaml" ;;
                timeout) UPGRADE_VERIFY_TIMEOUT=0 ;;
            esac
            run_release --no-dispatch --verify-upgrade
            [[ "$STATUS" == 4 && ! -s "$CALLS" && ! -e "$UPGRADE_HOST_TEST_CALLS" &&
                ! -e "$UPGRADE_HOST_SSH_CALLS" && ! -e "$DSR_STATE_DIR/builds" ]] &&
                jq -e '.details.stage == "upgrade_verification" and .exit_code == 4' "$CASE/stdout" >/dev/null
        ) || return 1
    done
}

test_release_upgrade_hosts_invalid_selection() {
    local mode
    for mode in missing empty unknown conflicting recipe; do
        (
            release_upgrade_hosts_setup "invalid-$mode" || exit 1
            case "$mode" in
                missing) run_release --verify-upgrade-host ;;
                empty) run_release --verify-upgrade-platform= ;;
                unknown) run_release --verify-upgrade-host absent ;;
                conflicting) run_release --verify-upgrade-host local --verify-upgrade-all-hosts ;;
                recipe)
                    printf 'upgrade_check_args: not-an-argv-array\n' > "$ACT_REPOS_DIR/tool.yaml"
                    run_release --verify-upgrade-host local ;;
            esac
            [[ "$STATUS" == 4 && ! -s "$CALLS" && ! -e "$UPGRADE_HOST_TEST_CALLS" &&
                ! -e "$UPGRADE_HOST_SSH_CALLS" && ! -e "$DSR_STATE_DIR/builds" ]]
        ) || return 1
    done
}

test_draft_resume_does_not_dispatch_or_verify_upgrade() {
    setup draft
    jq '.draft=true | .prerelease=true' "$CASE/release.json" > "$CASE/release.next"
    mv "$CASE/release.next" "$CASE/release.json"
    run_release --resume --verify-upgrade
    [[ $STATUS -eq 0 && ! -e "$DSR_STATE_DIR/dispatch" ]] && ! grep -q '^DISPATCH\|^UPGRADE' "$CALLS" &&
        jq -e '.details.draft==true and .details.prerelease==true and
            .details.dispatch.status=="skipped"' "$CASE/stdout" >/dev/null
}

test_prerelease_request_refuses_existing_stable_release() {
    local mode visibility
    for mode in create resume; do
        for visibility in false true; do
            setup "prerelease-conflict-$mode-$visibility"
            jq --argjson draft "$visibility" '.draft=$draft' "$CASE/release.json" > "$CASE/release.next"
            mv "$CASE/release.next" "$CASE/release.json"
            cp "$CASE/release.json" "$CASE/release.before"
            if [[ "$mode" == resume ]]; then
                run_release --prerelease --resume
            else
                run_release --prerelease
            fi
            [[ $STATUS -eq 7 ]] && ! grep -Eq '^POST|^PUBLISH|^DISPATCH|^UPGRADE|--method (PATCH|DELETE)' "$CALLS" &&
                cmp -s "$CASE/release.before" "$CASE/release.json" &&
                jq -es 'length == 1 and (.[0] | .status == "error" and .exit_code == 7 and
                    .details.repo == "owner/repo" and .details.version == "1.2.3" and .details.tag == "v1.2.3" and
                    .details.prerelease_requested == true and .details.prerelease == false)' \
                    "$CASE/stdout" >/dev/null || return 1
        done
    done
}

test_prerelease_resume_preserves_matching_public_mode() {
    local selection
    for selection in explicit observed; do
        setup "prerelease-matching-$selection"
        jq '.prerelease=true' "$CASE/release.json" > "$CASE/release.next"
        mv "$CASE/release.next" "$CASE/release.json"
        if [[ "$selection" == explicit ]]; then
            run_release --resume --prerelease
        else
            run_release --resume
        fi
        [[ $STATUS -eq 0 ]] && grep -Fxq 'POST payload.bin' "$CALLS" &&
            ! grep -Eq '^CREATE|^PUBLISH|--method (PATCH|DELETE)' "$CALLS" &&
            jq -e '.status == "success" and .details.draft == false and .details.prerelease == true' \
                "$CASE/stdout" >/dev/null || return 1
    done
}

test_prerelease_new_release_preserves_mode_through_promotion() {
    setup prerelease-new
    CREATE_FAIL=false
    run_release --prerelease
    [[ $STATUS -eq 0 ]] && grep -Fxq 'POST payload.bin' "$CALLS" && grep -Fxq PUBLISH "$CALLS" &&
        jq -e '.prerelease == true and .draft == true' "$CASE/create-request.json" >/dev/null &&
        jq -e '.prerelease == true and .draft == false' "$CASE/release.json" >/dev/null &&
        jq -e '.status == "success" and .details.prerelease == true and .details.draft == false' \
            "$CASE/stdout" >/dev/null
}

test_named_upload_emits_one_json_envelope() {
    setup aliases
    mv "$CASE/artifacts/payload.bin" "$CASE/artifacts/tool-linux-amd64.tar.gz"
    manifest tool-linux-amd64.tar.gz linux/amd64 tar.gz
    manifest_alias tool-linux-amd64.tar.gz tool-1.2.3-linux-amd64.tar.gz || return 1
    manifest_alias tool-linux-amd64.tar.gz tool-linux-x86_64.tar.gz || return 1
    run_release --resume
    [[ $STATUS -eq 0 ]] && jq -es 'length==1 and .[0].command=="release"' "$CASE/stdout" >/dev/null &&
        grep -Fxq 'POST tool-1.2.3-linux-amd64.tar.gz' "$CALLS" &&
        grep -Fxq 'POST tool-linux-x86_64.tar.gz' "$CALLS"
}

test_missing_manifest_artifact_blocks_creation() {
    setup absent_local
    manifest missing.bin 2>/dev/null || true
    printf '{"artifacts":[{"name":"missing.bin","sha256":"%064d"}]}\n' 0 > "$CASE/artifacts/tool-v1.2.3-manifest.json"
    run_release
    [[ $STATUS -eq 4 ]] && [[ ! -s "$CALLS" ]]
}

test_changed_local_manifest_artifact_blocks_creation() {
    setup changed_local
    manifest payload.bin
    printf 'different\n' > "$CASE/artifacts/payload.bin"
    run_release
    [[ $STATUS -eq 4 ]] && [[ ! -s "$CALLS" ]]
}

test_wrong_release_identity_cannot_upload() {
    setup wrong_release
    jq '.tag_name="v9.9.9"' "$CASE/release.json" > "$CASE/release.next"
    mv "$CASE/release.next" "$CASE/release.json"
    run_release --resume
    [[ $STATUS -eq 7 ]] && ! grep -q '^POST\|^DISPATCH' "$CALLS"
}

test_lost_upload_response_reconciles_real_bytes() {
    setup lost
    LOST_RESPONSE=true
    run_release --resume
    [[ $STATUS -eq 0 ]] && [[ $(grep -c '^POST' "$CALLS") -eq 1 ]] &&
        jq -e '.details.success==1' "$CASE/stdout" >/dev/null
}

test_strict_preflight_remains_required() {
    setup strict
    STRICT_CONTRACT='{}'
    manifest payload.bin
    run_release --resume
    [[ $STATUS -eq 4 ]] && grep -Fxq 'STRICT-PREFLIGHT' "$CALLS" && ! grep -q '^SCAN\|^CREATE\|^POST' "$CALLS"
}

test_dry_run_has_no_network_or_checkpoint_writes() {
    setup dryrun
    manifest payload.bin
    DRY_RUN=true
    run_release --resume
    [[ $STATUS -eq 0 && ! -s "$CALLS" && ! -e "$CASE/artifacts/SHA256SUMS" ]] &&
        jq -e '.status=="dry_run"' "$CASE/stdout" >/dev/null
}

# bd-1tv.3.5: the plan lists every name each artifact is published under,
# the same list the upload loop uses, without touching GitHub or the disk.
test_dry_run_plans_every_upload_name() {
    setup dryrun_plan
    mv "$CASE/artifacts/payload.bin" "$CASE/artifacts/tool-linux-amd64.tar.gz"
    manifest tool-linux-amd64.tar.gz linux/amd64 tar.gz
    manifest_alias tool-linux-amd64.tar.gz tool-1.2.3-linux-amd64.tar.gz || return 1
    manifest_alias tool-linux-amd64.tar.gz tool-linux-x86_64.tar.gz || return 1
    DRY_RUN=true
    run_release --resume
    [[ $STATUS -eq 0 && ! -s "$CALLS" && ! -e "$CASE/artifacts/SHA256SUMS" ]] &&
        jq -e '.status=="dry_run" and .details.dry_run and .details.plan.strict==false and
            .details.plan.artifacts[0].upload_names ==
                ["tool-linux-amd64.tar.gz","tool-1.2.3-linux-amd64.tar.gz","tool-linux-x86_64.tar.gz"] and
            .details.plan.artifacts[0].target=="linux/amd64" and
            (.details.plan.artifacts[0].sha256 | test("^[0-9a-f]{64}$")) and
            (.details.plan.additional_files | index("tool-v1.2.3-manifest.json")) != null and
            .details.installer_check.status=="skipped"' "$CASE/stdout" >/dev/null &&
        grep -q 'also as: tool-1.2.3-linux-amd64.tar.gz, tool-linux-x86_64.tar.gz' "$CASE/stderr"
}

# bd-1tv.10: names the project's installer downloads are checked against
# the plan and, after upload, against the verified release. A mismatch warns
# with guidance but never turns a verified release into a failure.
installer_fixture() {
    local download="$1"
    source "$PROJECT_ROOT/src/git_ops.sh" || return 1
    source "$PROJECT_ROOT/src/guardrails.sh" || return 1
    git init -q "$CASE/checkout" &&
        printf '# Optional tools are installed from bootstrap.tar.gz\nasset_name="%s"\n' \
            "$download" > "$CASE/checkout/install.sh" &&
        git -C "$CASE/checkout" add install.sh &&
        git -C "$CASE/checkout" -c user.name=t -c user.email=t@example.invalid \
            commit -qm 'Track the release installer' &&
        git -C "$CASE/checkout" tag v1.2.3 || return 1
    git clone -q --bare "$CASE/checkout" "$CASE/origin.git" &&
        git -C "$CASE/checkout" remote add origin "$CASE/origin.git" || return 1
    STAGED_SOURCE_SHA=$(git_ops_tag_sha "$CASE/checkout" v1.2.3) || return 1
    printf 'arch_aliases: {amd64: x86_64}\n' >> "$ACT_REPOS_DIR/tool.yaml"
    act_get_local_path() { printf '%s\n' "$CASE/checkout"; }
    mv "$CASE/artifacts/payload.bin" "$CASE/artifacts/tool-linux-amd64.tar.gz"
    manifest tool-linux-amd64.tar.gz linux/amd64 tar.gz
    manifest_alias tool-linux-amd64.tar.gz tool-1.2.3-linux-amd64.tar.gz || return 1
    manifest_alias tool-linux-amd64.tar.gz tool-linux-x86_64.tar.gz || return 1
}

test_dry_run_reports_installer_mismatch() {
    setup installer_dry
    installer_fixture 'tool-${TARGET_TRIPLE}.tar.gz' || return 1
    # The checkout has an unreleased fix. People using the release tag
    # still request the missing archive, so the preview must report it.
    printf '%s\n' 'asset_name="tool-${TARGET}.tar.gz"' > "$CASE/checkout/install.sh" || return 1
    DRY_RUN=true
    run_release --resume
    [[ $STATUS -eq 0 && ! -s "$CALLS" ]] &&
        jq -e '.details.installer_check.status=="mismatch" and
            .details.installer_check.missing==["tool-x86_64-unknown-linux-gnu.tar.gz"]' \
            "$CASE/stdout" >/dev/null &&
        grep -q 'downloads tool-x86_64-unknown-linux-gnu.tar.gz, which this release does not publish' "$CASE/stderr" &&
        grep -q 'install_script_compat' "$CASE/stderr"
}

test_release_records_installer_check_after_upload() {
    setup installer_upload
    installer_fixture 'tool-${TARGET}.tar.gz' || return 1
    # A newer checkout can move the installer without changing the tag.
    git -C "$CASE/checkout" mv install.sh next-install.sh &&
        git -C "$CASE/checkout" -c user.name=t -c user.email=t@example.invalid \
            commit -qm 'Move installer for next release' || return 1
    run_release --resume
    [[ $STATUS -eq 0 ]] && grep -Fxq 'POST tool-linux-x86_64.tar.gz' "$CALLS" &&
        jq -e '.details.installer_check.status=="ok" and
            .details.installer_check.expected==[{target:"linux/amd64",name:"tool-linux-x86_64.tar.gz",
                target_triple:"x86_64-unknown-linux-gnu",present:true,ext_mismatch:false}]' "$CASE/stdout" >/dev/null
}

test_installer_mismatch_does_not_fail_verified_release() {
    setup installer_mismatch
    installer_fixture 'tool-${TARGET}.tar.xz' || return 1
    run_release --resume
    [[ $STATUS -eq 0 ]] &&
        jq -e '.status=="success" and .details.installer_check.status=="mismatch" and
            .details.installer_check.expected[0].ext_mismatch' "$CASE/stdout" >/dev/null &&
        grep -q 'downloads tool-linux-x86_64.tar.xz' "$CASE/stderr"
}

# bd-cdcz: gnu and musl builds of one platform. Each is published under the
# names of its own variant; a name both derive (naming without
# ${target_triple}) goes to the artifact it already names, else to the
# primary variant -- never to manifest order or a same-name upload failure.
variant_fixture() {
    artifact_naming_artifact_variant() {
        case "$4" in
            *musl*) printf 'x86_64-unknown-linux-musl\tlibc\n' ;;
            *) printf 'x86_64-unknown-linux-gnu\tprimary\n' ;;
        esac
    }
    config_get_target_triple() { printf 'x86_64-unknown-linux-gnu\n'; }
    config_get_target_triples_json() {
        printf '["x86_64-unknown-linux-gnu","x86_64-unknown-linux-musl"]\n'
    }
    artifact_naming_generate_dual_for_variant() {
        local platform="$3-$4"
        [[ "$TRIPLE_NAMING" == true ]] && platform="$7"
        jq -nc --arg versioned "tool-${2#v}-$platform.$5" --arg compat "tool-$platform.$5" \
            '{versioned:$versioned,compat:$compat,same:($versioned==$compat)}'
    }
    local name rows='[]' sha size triple primary=""
    mv "$CASE/artifacts/payload.bin" "$CASE/unselected-payload.bin" || return 1
    for name in "$@"; do
        printf '%s payload\n' "$name" > "$CASE/artifacts/$name"
        sha=$(_gh_asset_sha256 "$CASE/artifacts/$name") || return 1
        size=$(wc -c < "$CASE/artifacts/$name") || return 1
        triple=$(artifact_naming_artifact_variant tool linux amd64 "$name") || return 1
        triple="${triple%%$'\t'*}"
        [[ "$triple" != x86_64-unknown-linux-gnu ]] || primary="$name"
        rows=$(jq -c --arg name "$name" --arg sha "$sha" --arg triple "$triple" --argjson size "$size" \
            '. + [{name:$name,sha256:$sha,size_bytes:$size,target:"linux/amd64",target_triple:$triple,
                   archive_format:"tar.gz"}]' <<< "$rows")
    done
    jq -nc --argjson rows "$rows" '{tool:"tool",version:"v1.2.3",status:"success",artifacts:$rows}' > \
        "$CASE/artifacts/tool-v1.2.3-manifest.json" || return 1
    if [[ "$TRIPLE_NAMING" == true ]]; then
        for name in "$@"; do
            manifest_alias "$name" "${name/tool-1.2.3-/tool-}" || return 1
        done
    else
        [[ -n "$primary" ]] || return 1
        manifest_alias "$primary" tool-linux-amd64.tar.gz || return 1
        manifest_alias "$primary" tool-linux-x86_64.tar.gz || return 1
    fi
}

# One act job owns a GNU/musl platform, so worker counts alone cannot prove
# that both compiler variants reached publication. These exercise the actual
# release command with real YAML policy, byte-bound files and remote-call logs;
# they are inventory fixtures, not compiler or native-host qualification.
workflow_variant_fixture() {
    local mode="$1"
    source "$PROJECT_ROOT/src/artifact_naming.sh" || return 1
    python3 - "$CASE" "$mode" <<'PY'
import hashlib
import json
from pathlib import Path
import sys

case, mode = Path(sys.argv[1]), sys.argv[2]
gnu, musl = 'x86_64-unknown-linux-gnu', 'x86_64-unknown-linux-musl'
platform = 'linux/amd64'
config = dict(tool_name='tool', binary_name='tool', language='rust',
              targets=[platform], act_job_map={platform: 'build'},
              target_triples={platform: [gnu, musl]})
rows = []
artifacts = case / 'artifacts'

def add(name, triple, role=None, filename=False):
    data = ('variant fixture: ' + name + '\n').encode()
    (artifacts / name).write_bytes(data)
    row = dict(target=platform, target_triple=triple, archive_format='none',
               sha256=hashlib.sha256(data).hexdigest(), size_bytes=len(data))
    row['filename' if filename else 'name'] = name
    if role:
        row['role'] = role
    rows.append(row)

add('payload.bin', gnu)
if mode in ('complete', 'subset'):
    add('tool-musl.bin', musl)
elif mode == 'metadata-prefix':
    add('sha256sums-helper-musl.bin', musl)
elif mode == 'metadata':
    for name in ('tool-musl.bin.sha256', 'tool-musl.bin.minisig',
                 'tool-musl.sbom.spdx.json', 'tool-musl.intoto.jsonl',
                 'tool-musl-manifest.json', 'SHA256SUMS.txt', 'tool-musl.spdx.json',
                 'tool-musl.CDX.JSON', 'tool-musl.cdx.xml', 'tool-musl.bin.asc',
                 'tool-musl.bin.md5', 'SHA512SUMS'):
        add(name, musl)
elif mode in ('companion', 'companion-filename'):
    config['workspace_additional_artifacts'] = {
        platform: [dict(name='notes.json', format='json', target_triple=musl)]}
    add('notes.json', musl, filename=(mode == 'companion-filename'))
elif mode == 'role-only':
    add('notes.json', musl, role='additional')
elif mode not in ('missing', 'legacy-untyped'):
    raise AssertionError(mode)

manifest = dict(tool='tool', version='v1.2.3', status='success',
                summary=dict(total=1, success=1, failed=0),
                requested_targets=[platform],
                build_environments=[dict(target=platform, method='act', host='act-local')],
                artifacts=rows)
if mode == 'legacy-untyped':
    manifest.pop('requested_targets')
    manifest.pop('build_environments')
    for row in rows:
        row.pop('target')
        row.pop('target_triple')
if mode == 'subset':
    config['targets'].append('linux/arm64')
    config['act_job_map']['linux/arm64'] = 'build-arm'
    config['target_triples']['linux/arm64'] = [
        'aarch64-unknown-linux-gnu', 'aarch64-unknown-linux-musl']
(case / 'config/repos.d/tool.yaml').write_text(json.dumps(config))
(artifacts / 'tool-v1.2.3-manifest.json').write_text(json.dumps(manifest) + '\n')
PY
}

test_workflow_variant_missing_primary_is_refused() {
    local mode before after
    for mode in missing metadata companion companion-filename role-only legacy-untyped; do
        setup "workflow-variant-$mode"
        workflow_variant_fixture "$mode" || return 1
        before=$(_gh_asset_sha256 "$CASE/artifacts/tool-v1.2.3-manifest.json") || return 1
        run_release --resume
        after=$(_gh_asset_sha256 "$CASE/artifacts/tool-v1.2.3-manifest.json") || return 1
        [[ $STATUS -eq 4 && ! -s "$CALLS" && "$before" == "$after" &&
           ! -e "$CASE/artifacts/SHA256SUMS" &&
           ! -e "$DSR_STATE_DIR/releases/tool-v1.2.3-upload.json" ]] || return 1
        if [[ "$mode" == legacy-untyped ]]; then
            grep -q 'Multi-variant release requires explicit payload platform identities' "$CASE/stderr" || return 1
        else
            grep -q 'Missing configured primary variant.*x86_64-unknown-linux-musl' "$CASE/stderr" || return 1
        fi
        DRY_RUN=true
        run_release --resume
        [[ $STATUS -eq 4 && ! -s "$CALLS" ]] || return 1
    done
}

test_workflow_variant_complete_and_selected_subset_are_publishable() {
    local mode before
    for mode in complete subset metadata-prefix; do
        setup "workflow-variant-$mode"
        workflow_variant_fixture "$mode" || return 1
        before=$(_gh_asset_sha256 "$CASE/artifacts/tool-v1.2.3-manifest.json") || return 1
        DRY_RUN=true
        run_release --resume
        [[ $STATUS -eq 0 && ! -s "$CALLS" &&
           "$(_gh_asset_sha256 "$CASE/artifacts/tool-v1.2.3-manifest.json")" == "$before" &&
           ! -e "$CASE/artifacts/SHA256SUMS" ]] || return 1
        jq -e '.status == "dry_run" and
            ([.details.plan.artifacts[].target_triple] | unique | sort) ==
                ["x86_64-unknown-linux-gnu", "x86_64-unknown-linux-musl"]
        ' "$CASE/stdout" >/dev/null || return 1
    done
}

planned_names() {
    jq -c --arg name "$1" '.details.plan.artifacts[] | select(.name == $name) | .upload_names' "$CASE/stdout"
}

# These are byte-bound command-planning fixtures, not compiler receipts. Use
# the real declaration normalizer, ABI parser, naming policy and inventory
# validator; only the existing command harness's remote boundary is replaced.
literal_companion_fixture() {
    local name="$1" triples="$2" format="${3:-json}"
    # Restore real name generation rather than the global archive-name stub.
    # shellcheck source=../../src/artifact_naming.sh
    source "$PROJECT_ROOT/src/artifact_naming.sh" || return 1
    python3 - "$CASE" "$name" "$triples" "$format" <<'PY'
import hashlib
import io
import json
from pathlib import Path
import sys
import tarfile

case, name, triples, kind = Path(sys.argv[1]), sys.argv[2], json.loads(sys.argv[3]), sys.argv[4]
config = dict(tool_name='tool', binary_name='tool', targets=['linux/amd64'],
              language='rust' if triples else 'go',
              artifact_naming='${name}-${version}-${os}-${arch}',
              install_script_compat='${name}-${os}-${arch}',
              workspace_additional_artifacts={'linux/amd64': [dict(name=name, format=kind)]})
if triples:
    config['target_triples'] = {'linux/amd64': triples}
(case / 'config/repos.d/tool.yaml').write_text(json.dumps(config))
artifacts = case / 'artifacts'
rows = []

def add(asset, triple, archive_format='none'):
    data = (artifacts / asset).read_bytes()
    row = dict(name=asset, target='linux/amd64', sha256=hashlib.sha256(data).hexdigest(),
               size_bytes=len(data), archive_format=archive_format)
    if triple:
        row['target_triple'] = triple
    rows.append(row)

for index, triple in enumerate(triples or [None]):
    asset = 'payload.bin' if index == 0 else 'tool-' + triple + '.bin'
    (artifacts / asset).write_text('Release planning data for ' + asset + '\n')
    add(asset, triple)
primary = triples[0] if triples else None
if kind == 'tar.gz':
    with tarfile.open(artifacts / name, 'w:gz') as archive:
        data = b'Literal companion archive content\n'
        entry = tarfile.TarInfo('README.txt')
        entry.size = len(data)
        archive.addfile(entry, io.BytesIO(data))
    # Equal bytes make the old alias planner incorrectly assign the primary
    # archive's name to this companion too, independently of ABI inference.
    (artifacts / 'tool-linux-amd64.tar.gz').write_bytes((artifacts / name).read_bytes())
    add('tool-linux-amd64.tar.gz', primary, 'tar.gz')
else:
    (artifacts / name).write_text('{"compatibility_notes":["gnu","musl"]}\n')
add(name, primary, 'tar.gz' if kind == 'tar.gz' else 'none')
(artifacts / 'tool-v1.2.3-manifest.json').write_text(json.dumps(
    dict(tool='tool', version='v1.2.3', status='success', artifacts=rows)))
PY
    [[ $? -eq 0 ]] || return 1
    DRY_RUN=true
}

literal_companion_plan_is_read_only() {
    [[ ! -s "$CALLS" && ! -e "$CASE/artifacts/SHA256SUMS" &&
       ! -e "$DSR_STATE_DIR/releases/tool-v1.2.3-upload.json" ]] &&
        [[ "$(_gh_asset_sha256 "$CASE/artifacts/tool-v1.2.3-manifest.json")" == "$LITERAL_MANIFEST_SHA" ]]
}

literal_companion_run_plan() {
    LITERAL_MANIFEST_SHA=$(_gh_asset_sha256 "$CASE/artifacts/tool-v1.2.3-manifest.json") || return 1
    run_release --resume
    literal_companion_plan_is_read_only
}

test_literal_companion_unknown_abi_word_keeps_owner() {
    setup literal_companion_unknown
    literal_companion_fixture abi-musl-notes.json '["x86_64-unknown-linux-gnu"]' || return 1
    literal_companion_run_plan || return 1
    [[ $STATUS -eq 0 && "$(planned_names abi-musl-notes.json)" == '["abi-musl-notes.json"]' ]] &&
        jq -e '.status == "dry_run" and any(.details.plan.artifacts[];
            .name == "abi-musl-notes.json" and .target == "linux/amd64" and
            .target_triple == "x86_64-unknown-linux-gnu")' "$CASE/stdout" >/dev/null
}

test_literal_companion_conflicting_abi_words_keep_primary_variant() {
    setup literal_companion_variants
    literal_companion_fixture abi-gnu-vs-musl.json \
        '["x86_64-unknown-linux-gnu","x86_64-unknown-linux-musl"]' || return 1
    literal_companion_run_plan || return 1
    [[ $STATUS -eq 0 && "$(planned_names abi-gnu-vs-musl.json)" == '["abi-gnu-vs-musl.json"]' ]] &&
        jq -e 'any(.details.plan.artifacts[]; .name == "abi-gnu-vs-musl.json" and
            .target_triple == "x86_64-unknown-linux-gnu") and
            any(.details.plan.artifacts[]; .name == "tool-x86_64-unknown-linux-musl.bin" and
            .target_triple == "x86_64-unknown-linux-musl")' "$CASE/stdout" >/dev/null
}

test_literal_companion_explicit_secondary_variant_is_published() {
    setup literal_companion_explicit_secondary
    literal_companion_fixture runtime-gnu.zip \
        '["x86_64-unknown-linux-gnu","x86_64-unknown-linux-musl"]' || return 1
    # Publication uses the configured selector, never the misleading literal
    # basename. Byte/format admission belongs to the producer fixture; this
    # command test exercises real ownership and upload-name planning.
    jq '(.workspace_additional_artifacts["linux/amd64"][0]).target_triple="x86_64-unknown-linux-musl"' \
        "$ACT_REPOS_DIR/tool.yaml" > "$CASE/config.next" &&
        mv "$CASE/config.next" "$ACT_REPOS_DIR/tool.yaml" || return 1
    jq '(.artifacts[] | select(.name == "runtime-gnu.zip")).target_triple="x86_64-unknown-linux-musl"' \
        "$CASE/artifacts/tool-v1.2.3-manifest.json" > "$CASE/manifest.next" &&
        mv "$CASE/manifest.next" "$CASE/artifacts/tool-v1.2.3-manifest.json" || return 1
    literal_companion_run_plan || return 1
    [[ $STATUS -eq 0 && "$(planned_names runtime-gnu.zip)" == '["runtime-gnu.zip"]' ]] &&
        jq -e 'any(.details.plan.artifacts[]; .name == "runtime-gnu.zip" and
            .target == "linux/amd64" and .target_triple == "x86_64-unknown-linux-musl")' \
            "$CASE/stdout" >/dev/null
}

test_literal_companion_explicit_variant_drift_is_rejected() {
    local observed
    for observed in x86_64-unknown-linux-gnu absent; do
        setup "literal_companion_explicit_drift_$observed"
        literal_companion_fixture runtime.json '["x86_64-unknown-linux-musl"]' || return 1
        jq '(.workspace_additional_artifacts["linux/amd64"][0]).target_triple="x86_64-unknown-linux-musl"' \
            "$ACT_REPOS_DIR/tool.yaml" > "$CASE/config.next" &&
            mv "$CASE/config.next" "$ACT_REPOS_DIR/tool.yaml" || return 1
        jq --arg observed "$observed" '(.artifacts[] | select(.name == "runtime.json")) |=
            (if $observed == "absent" then del(.target_triple) else .target_triple=$observed end)' \
            "$CASE/artifacts/tool-v1.2.3-manifest.json" > "$CASE/manifest.next" &&
            mv "$CASE/manifest.next" "$CASE/artifacts/tool-v1.2.3-manifest.json" || return 1
        literal_companion_run_plan || return 1
        [[ $STATUS -eq 4 ]] && grep -q 'target_triple' "$CASE/stderr" || return 1
    done
}

test_literal_companion_go_singleton_needs_no_triple() {
    setup literal_companion_go
    literal_companion_fixture abi-gnu-vs-musl.json '[]' || return 1
    literal_companion_run_plan || return 1
    [[ $STATUS -eq 0 && "$(planned_names abi-gnu-vs-musl.json)" == '["abi-gnu-vs-musl.json"]' ]] &&
        jq -e 'any(.details.plan.artifacts[]; .name == "abi-gnu-vs-musl.json" and
            .target == "linux/amd64" and (.target_triple == null or .target_triple == ""))' \
            "$CASE/stdout" >/dev/null
}

test_literal_companion_archive_never_derives_primary_aliases() {
    setup literal_companion_archive
    literal_companion_fixture support.tar.gz '["x86_64-unknown-linux-gnu"]' tar.gz || return 1
    literal_companion_run_plan || return 1
    [[ $STATUS -eq 0 && "$(planned_names support.tar.gz)" == '["support.tar.gz"]' ]] &&
        jq -e '[.details.plan.artifacts[] | select(.upload_names | index("tool-linux-amd64.tar.gz")) | .name]
            == ["tool-linux-amd64.tar.gz"]' "$CASE/stdout" >/dev/null
}

test_literal_companion_wrong_platform_is_rejected() {
    setup literal_companion_wrong_platform
    literal_companion_fixture notes.json '["x86_64-unknown-linux-gnu"]' || return 1
    jq '(.artifacts[] | select(.name == "notes.json")) |=
        (.target="darwin/amd64" | del(.target_triple))' \
        "$CASE/artifacts/tool-v1.2.3-manifest.json" > "$CASE/manifest.next" &&
        mv "$CASE/manifest.next" "$CASE/artifacts/tool-v1.2.3-manifest.json" || return 1
    literal_companion_run_plan || return 1
    [[ $STATUS -eq 4 ]] && grep -q 'notes.json.*linux/amd64.*darwin/amd64' "$CASE/stderr"
}

test_literal_companion_nonprimary_configured_variant_is_rejected() {
    setup literal_companion_secondary
    literal_companion_fixture notes.json \
        '["x86_64-unknown-linux-gnu","x86_64-unknown-linux-musl"]' || return 1
    jq '(.artifacts[] | select(.name == "notes.json")).target_triple="x86_64-unknown-linux-musl"' \
        "$CASE/artifacts/tool-v1.2.3-manifest.json" > "$CASE/manifest.next" &&
        mv "$CASE/manifest.next" "$CASE/artifacts/tool-v1.2.3-manifest.json" || return 1
    literal_companion_run_plan || return 1
    [[ $STATUS -eq 4 ]] && grep -q 'notes.json.*primary.*x86_64-unknown-linux-gnu' "$CASE/stderr"
}

test_literal_companion_unconfigured_variant_is_rejected() {
    setup literal_companion_unconfigured
    literal_companion_fixture notes.json '["x86_64-unknown-linux-gnu"]' || return 1
    jq '(.artifacts[] | select(.name == "notes.json")).target_triple="x86_64-unknown-linux-musl"' \
        "$CASE/artifacts/tool-v1.2.3-manifest.json" > "$CASE/manifest.next" &&
        mv "$CASE/manifest.next" "$CASE/artifacts/tool-v1.2.3-manifest.json" || return 1
    literal_companion_run_plan || return 1
    [[ $STATUS -eq 4 ]] && grep -q 'notes.json.*not configured' "$CASE/stderr"
}

test_literal_companion_multivariant_missing_triple_is_rejected() {
    setup literal_companion_missing_triple
    literal_companion_fixture notes.json \
        '["x86_64-unknown-linux-gnu","x86_64-unknown-linux-musl"]' || return 1
    jq '(.artifacts[] | select(.name == "notes.json")) |= del(.target_triple)' \
        "$CASE/artifacts/tool-v1.2.3-manifest.json" > "$CASE/manifest.next" &&
        mv "$CASE/manifest.next" "$CASE/artifacts/tool-v1.2.3-manifest.json" || return 1
    literal_companion_run_plan || return 1
    [[ $STATUS -eq 4 ]] && grep -Eq 'target_triple|lacks the configured native variants' "$CASE/stderr"
}

test_literal_companion_registry_shadow_cannot_exempt_undeclared_name() {
    setup literal_companion_undeclared
    literal_companion_fixture abi-musl-notes.json '["x86_64-unknown-linux-gnu"]' || return 1
    jq '{tools:{tool:.}}' "$ACT_REPOS_DIR/tool.yaml" > "$DSR_REPOS_FILE" || return 1
    jq 'del(.workspace_additional_artifacts)' "$ACT_REPOS_DIR/tool.yaml" > "$CASE/config.next" &&
        mv "$CASE/config.next" "$ACT_REPOS_DIR/tool.yaml" || return 1
    literal_companion_run_plan || return 1
    [[ $STATUS -eq 4 ]] && grep -q 'Cannot identify.*abi-musl-notes.json' "$CASE/stderr"
}

test_literal_companion_does_not_exempt_primary_name_contradiction() {
    setup literal_companion_primary_contradiction
    literal_companion_fixture notes.json \
        '["x86_64-unknown-linux-gnu","x86_64-unknown-linux-musl"]' || return 1
    mv "$CASE/artifacts/payload.bin" "$CASE/artifacts/tool-gnu-musl.bin" || return 1
    jq '(.artifacts[] | select(.name == "payload.bin")).name="tool-gnu-musl.bin"' \
        "$CASE/artifacts/tool-v1.2.3-manifest.json" > "$CASE/manifest.next" &&
        mv "$CASE/manifest.next" "$CASE/artifacts/tool-v1.2.3-manifest.json" || return 1
    literal_companion_run_plan || return 1
    [[ $STATUS -eq 4 ]] && grep -q 'Cannot reconcile target_triple.*tool-gnu-musl.bin' "$CASE/stderr"
}

test_literal_companion_still_requires_manifest_bound_bytes() {
    setup literal_companion_changed_bytes
    literal_companion_fixture abi-gnu-vs-musl.json '["x86_64-unknown-linux-gnu"]' || return 1
    printf '{"changed":true}\n' > "$CASE/artifacts/abi-gnu-vs-musl.json"
    literal_companion_run_plan || return 1
    [[ $STATUS -eq 4 ]] && grep -q 'differs from the manifest: abi-gnu-vs-musl.json' "$CASE/stderr"
}

test_variants_publish_under_their_own_triple_names() {
    setup variant_triples
    TRIPLE_NAMING=true
    variant_fixture tool-1.2.3-x86_64-unknown-linux-musl.tar.gz tool-1.2.3-x86_64-unknown-linux-gnu.tar.gz
    DRY_RUN=true
    run_release --resume
    [[ $STATUS -eq 0 ]] &&
        [[ "$(planned_names tool-1.2.3-x86_64-unknown-linux-musl.tar.gz)" == \
            '["tool-1.2.3-x86_64-unknown-linux-musl.tar.gz","tool-x86_64-unknown-linux-musl.tar.gz"]' ]] &&
        [[ "$(planned_names tool-1.2.3-x86_64-unknown-linux-gnu.tar.gz)" == \
            '["tool-1.2.3-x86_64-unknown-linux-gnu.tar.gz","tool-x86_64-unknown-linux-gnu.tar.gz"]' ]]
}

test_shared_variant_names_go_to_the_primary_build() {
    setup variant_shared
    TRIPLE_NAMING=false
    # The musl row comes first: manifest order must not pick the bytes.
    variant_fixture tool-1.2.3-linux-amd64-musl.tar.gz tool-1.2.3-linux-amd64.tar.gz
    DRY_RUN=true
    run_release --resume
    local gnu_sha musl_sha alias
    gnu_sha=$(_gh_asset_sha256 "$CASE/artifacts/tool-1.2.3-linux-amd64.tar.gz") || return 1
    musl_sha=$(_gh_asset_sha256 "$CASE/artifacts/tool-1.2.3-linux-amd64-musl.tar.gz") || return 1
    [[ $STATUS -eq 0 ]] &&
        [[ "$gnu_sha" != "$musl_sha" ]] &&
        [[ "$(planned_names tool-1.2.3-linux-amd64-musl.tar.gz)" == '["tool-1.2.3-linux-amd64-musl.tar.gz"]' ]] || return 1
    # A frozen manifest has a real row for each final alias. The exact name
    # therefore owns itself; byte and target ownership must still be GNU,
    # irrespective of manifest order or which primary row derived the name.
    for alias in tool-linux-amd64.tar.gz tool-linux-x86_64.tar.gz; do
        [[ "$(_gh_asset_sha256 "$CASE/artifacts/$alias")" == "$gnu_sha" ]] || return 1
        jq -e --arg alias "$alias" --arg sha "$gnu_sha" --arg musl "$musl_sha" '
            [.details.plan.artifacts[] | select(.upload_names | index($alias))] as $owners |
            ($owners | length) == 1 and
            ($owners[0] | .name == $alias and .sha256 == $sha and .sha256 != $musl and
                .target_triple == "x86_64-unknown-linux-gnu" and
                ([.upload_names[] | select(. == $alias)] | length) == 1)
        ' "$CASE/stdout" >/dev/null || return 1
    done
}

test_shared_variant_names_upload_without_collision() {
    setup variant_upload
    TRIPLE_NAMING=false
    variant_fixture tool-1.2.3-linux-amd64-musl.tar.gz tool-1.2.3-linux-amd64.tar.gz
    run_release --resume
    local gnu_sha compat_sha alias remote_id
    gnu_sha=$(_gh_asset_sha256 "$CASE/artifacts/tool-1.2.3-linux-amd64.tar.gz")
    compat_sha=$(jq -r '.[] | select(.name == "tool-linux-amd64.tar.gz") | .digest' "$CASE/inventory.json")
    [[ $STATUS -eq 0 && "$compat_sha" == "sha256:$gnu_sha" ]] &&
        [[ "$(grep -c '^POST tool-linux-amd64.tar.gz$' "$CALLS")" == 1 ]] &&
        grep -Fxq 'POST tool-1.2.3-linux-amd64-musl.tar.gz' "$CALLS" &&
        grep -q "^$gnu_sha  tool-linux-amd64.tar.gz\$" "$CASE/artifacts/SHA256SUMS" &&
        ! grep -q 'Different artifact contents' "$CASE/stderr" || return 1
    for alias in tool-linux-amd64.tar.gz tool-linux-x86_64.tar.gz; do
        remote_id=$(jq -er --arg alias "$alias" '.[] | select(.name == $alias) | .id' "$CASE/inventory.json") || return 1
        [[ "$(grep -Fxc "POST $alias" "$CALLS")" == 1 ]] &&
            cmp -s "$CASE/remote/$remote_id" "$CASE/artifacts/tool-1.2.3-linux-amd64.tar.gz" &&
            ! cmp -s "$CASE/remote/$remote_id" "$CASE/artifacts/tool-1.2.3-linux-amd64-musl.tar.gz" || return 1
    done
    # An alias mentioned in the manifest but no longer materialized cannot be
    # claimed as verified GNU on retry. Retain the successful request evidence.
    mv "$CALLS" "$CASE/verified-upload.calls" &&
        mv "$CASE/stdout" "$CASE/verified-upload.stdout" &&
        mv "$CASE/stderr" "$CASE/verified-upload.stderr" &&
        mv "$CASE/artifacts/tool-linux-amd64.tar.gz" "$CASE/retained-gnu-alias.tar.gz" || return 1
    : > "$CALLS"
    run_release --resume
    [[ $STATUS -eq 4 && ! -s "$CALLS" ]]
}

test_remote_drift_after_upload_prevents_success() {
    setup final_drift
    FINAL_DRIFT=true
    run_release --resume
    [[ $STATUS -eq 1 && ! -e "$DSR_STATE_DIR/dispatch" ]] && ! grep -q '^DISPATCH' "$CALLS" &&
        jq -e '.details.verification=="incomplete" and .details.failed>0' "$CASE/stdout" >/dev/null
}

test_release_visibility_drift_prevents_dispatch() {
    setup visibility_drift
    VISIBILITY_DRIFT=true
    run_release --resume
    [[ $STATUS -eq 1 && ! -e "$DSR_STATE_DIR/dispatch" ]] && ! grep -q '^DISPATCH' "$CALLS" &&
        jq -e '.details.verification=="incomplete"' "$CASE/stdout" >/dev/null
}

test_checkpoint_symlink_failure_preserves_foreign_file() {
    setup journal_symlink
    printf 'foreign state\n' > "$CASE/sentinel"
    ln -s "$CASE/sentinel" "$DSR_STATE_DIR/releases/tool-v1.2.3-upload.json"
    run_release --resume
    [[ $STATUS -eq 1 && "$(cat "$CASE/sentinel")" == 'foreign state' ]] &&
        [[ -L "$DSR_STATE_DIR/releases/tool-v1.2.3-upload.json" ]] && ! grep -q '^DISPATCH' "$CALLS"
}

test_checkpoint_receipt_is_bound_and_private() {
    setup journal_receipt
    printf 'second payload\n' > "$CASE/artifacts/second.bin"
    FAIL_NAME=second.bin
    local old_umask mode
    old_umask=$(umask)
    umask 000
    run_release --resume
    umask "$old_umask"
    mode=$(stat -c '%a' "$DSR_STATE_DIR/releases/tool-v1.2.3-upload.json" 2>/dev/null ||
        stat -f '%Lp' "$DSR_STATE_DIR/releases/tool-v1.2.3-upload.json")
    [[ $STATUS -eq 1 && "$mode" == 600 ]] &&
        jq -e '.schema=="dsr.release_upload_receipt.v1" and .repo=="owner/repo" and
          .tag=="v1.2.3" and .release_id==9 and (.uploaded|length)==1 and
          (.uploaded[0].sha256|test("^[0-9a-f]{64}$")) and .uploaded[0].remote_id==100' \
          "$DSR_STATE_DIR/releases/tool-v1.2.3-upload.json" >/dev/null
}

test_partial_release_resumes_only_missing_upload() {
    setup partial_retry
    printf 'second payload\n' > "$CASE/artifacts/second.bin"
    FAIL_NAME=second.bin
    run_release --resume
    [[ $STATUS -eq 1 ]] || return 1
    FAIL_NAME=""
    : > "$CALLS"
    run_release --resume
    [[ $STATUS -eq 0 ]] && ! grep -Fxq 'POST payload.bin' "$CALLS" &&
        [[ "$(grep -c '^POST ' "$CALLS")" == 1 ]] && grep -Fxq 'POST second.bin' "$CALLS" &&
        jq -e '.details.success==2 and .details.failed==0' "$CASE/stdout" >/dev/null
}

test_completed_release_resume_does_not_reupload() {
    setup repeat
    run_release --resume
    [[ $STATUS -eq 0 ]] || return 1
    : > "$CALLS"
    run_release --resume
    [[ $STATUS -eq 0 ]] && ! grep -q '^POST\|^CREATE\|--method DELETE' "$CALLS" &&
        jq -e '.details.success==1' "$CASE/stdout" >/dev/null
}

test_release_dispatch_accepted_outbox_survives_new_process_ids() {
    setup dispatch_stable_identity
    export DSR_DISPATCH_REPOS=owner/a,owner/b DSR_RUN_ID=first-process
    run_release --resume
    [[ $STATUS -eq 0 ]] || return 1
    local outbox
    outbox=$(jq -r '.details.dispatch.outbox_file // empty' "$CASE/stdout")
    if [[ -n "$outbox" && -f "$outbox" ]]; then
        cp "$outbox" "$CASE/outbox.before" || return 1
    fi
    cp "$CASE/dispatch/owner_a.json" "$CASE/a.before" || return 1
    cp "$CASE/dispatch/owner_b.json" "$CASE/b.before" || return 1
    export DSR_RUN_ID=another-process
    run_release --resume
    [[ $STATUS -eq 0 && -n "$outbox" && -f "$outbox" ]] &&
        jq -e -s 'length==2 and ([.[].destination]|sort)==["owner/a","owner/b"]' "$CASE/dispatch-calls.jsonl" >/dev/null &&
        cmp -s "$outbox" "$CASE/outbox.before" &&
        cmp -s "$CASE/a.before" "$CASE/dispatch/owner_a.json" &&
        cmp -s "$CASE/b.before" "$CASE/dispatch/owner_b.json" &&
        jq -e 'all(.deliveries[]; (.history|length)==1 and .history[0].outcome=="accepted")' "$outbox" >/dev/null &&
        jq -e --arg outbox "$outbox" '.details.dispatch.status=="completed" and
            .details.dispatch.exit_code==0 and .details.dispatch.outbox_file==$outbox and
            (.details.dispatch.results|length)==2 and
            all(.details.dispatch.results[]; .outcome=="accepted")' "$CASE/stdout" >/dev/null
}

test_release_dispatch_retries_only_rejected_destination() {
    setup dispatch_rejected
    export DSR_DISPATCH_REPOS=owner/a,owner/b DSR_RUN_ID=first-process
    DISPATCH_MODE=reject
    run_release --resume
    [[ $STATUS -eq 0 ]] || return 1
    cp "$CASE/stdout" "$CASE/first-result.json" || return 1
    cp "$CASE/dispatch/owner_b.json" "$CASE/b.before" || return 1
    DISPATCH_MODE=success
    export DSR_RUN_ID=retry-process
    run_release --resume
    local outbox
    outbox=$(jq -r '.details.dispatch.outbox_file // empty' "$CASE/stdout")
    [[ $STATUS -eq 0 && -f "$outbox" ]] &&
        jq -e '.status=="success" and .exit_code==0 and
            .details.dispatch.status=="failed" and .details.dispatch.exit_code==1 and
            [.details.dispatch.results[].outcome]==["accepted","rejected"]' "$CASE/first-result.json" >/dev/null &&
        jq -e -s 'length==3 and ([.[]|select(.destination=="owner/a")]|length)==1 and
            ([.[]|select(.destination=="owner/b")]|length)==2' "$CASE/dispatch-calls.jsonl" >/dev/null &&
        cmp -s "$CASE/b.before" "$CASE/dispatch/owner_b.json" &&
        jq -e '[.deliveries[].history|length]==[1,2] and
            .deliveries[1].history[1].resend_uncertain==false' "$outbox" >/dev/null &&
        jq -e '.details.dispatch.status=="completed" and .details.dispatch.exit_code==0' "$CASE/stdout" >/dev/null
}

test_release_dispatch_uncertain_requires_explicit_retry() {
    setup dispatch_uncertain
    export DSR_DISPATCH_REPOS=owner/a,owner/b
    DISPATCH_MODE=uncertain
    run_release --resume
    [[ $STATUS -eq 0 ]] || return 1
    cp "$CASE/dispatch/owner_b.json" "$CASE/b.before" || return 1
    DISPATCH_MODE=success
    export DSR_RUN_ID=retry-process
    run_release --resume
    [[ $STATUS -eq 0 ]] &&
        jq -e -s 'length==2' "$CASE/dispatch-calls.jsonl" >/dev/null &&
        jq -e '.details.dispatch.status=="failed" and .details.dispatch.exit_code==8 and
            [.details.dispatch.results[].outcome]==["accepted","uncertain"]' "$CASE/stdout" >/dev/null || return 1
    run_release --resume --dispatch-retry-uncertain
    local outbox
    outbox=$(jq -r '.details.dispatch.outbox_file // empty' "$CASE/stdout")
    [[ $STATUS -eq 0 && -f "$outbox" ]] &&
        jq -e -s 'length==3 and ([.[]|select(.destination=="owner/a")]|length)==1' "$CASE/dispatch-calls.jsonl" >/dev/null &&
        cmp -s "$CASE/b.before" "$CASE/dispatch/owner_b.json" &&
        jq -e '.deliveries[1].history[1].resend_uncertain==true and
            .deliveries[1].history[1].outcome=="accepted"' "$outbox" >/dev/null &&
        jq -e '.details.dispatch.status=="completed" and .details.dispatch.exit_code==0' "$CASE/stdout" >/dev/null
}

test_release_dispatch_custom_event_and_canonical_payload() {
    setup dispatch_custom_payload
    RELEASE_TEST_VERSION=v1.2.3
    run_release --resume --dispatch-event release.custom-ready
    [[ $STATUS -eq 0 ]] || return 1
    cp "$CASE/dispatch/owner_downstream.json" "$CASE/request.before" || return 1
    RELEASE_TEST_VERSION=1.2.3
    export DSR_RUN_ID=another-process
    run_release --resume --dispatch-event release.custom-ready
    local pin outbox
    printf -v pin '%040d' 1
    outbox=$(jq -r '.details.dispatch.outbox_file // empty' "$CASE/stdout")
    [[ $STATUS -eq 0 && -f "$outbox" ]] &&
        jq -e -s 'length==1' "$CASE/dispatch-calls.jsonl" >/dev/null &&
        cmp -s "$CASE/request.before" "$CASE/dispatch/owner_downstream.json" &&
        jq -e --arg pin "$pin" '.event_type=="release.custom-ready" and
            (.client_payload|type)=="object" and (.client_payload|length)<=10 and
            .client_payload.tool=="tool" and .client_payload.version=="1.2.3" and
            .client_payload.tag=="v1.2.3" and .client_payload.repo=="owner/repo" and
            .client_payload.source_repo=="owner/repo" and .client_payload.sha==$pin and
            .client_payload.run_id=="release-9" and
            .client_payload.release_url=="https://github.com/owner/repo/releases/tag/v1.2.3" and
            (.client_payload.delivery_id|test("^[0-9a-f]{64}$"))' "$CASE/dispatch/owner_downstream.json" >/dev/null &&
        jq -e 'all(.deliveries[]; .history[-1].receipt.event_type=="release.custom-ready")' "$outbox" >/dev/null &&
        jq -e '.details.dispatch.event=="release.custom-ready" and .details.dispatch.status=="completed"' "$CASE/stdout" >/dev/null
}

test_release_dispatch_plan_drift_preserves_original_work() {
    setup dispatch_plan_drift
    export DSR_DISPATCH_REPOS=owner/a,owner/b
    DISPATCH_MODE=reject
    run_release --resume
    local outbox
    outbox=$(jq -r '.details.dispatch.outbox_file // empty' "$CASE/stdout")
    [[ $STATUS -eq 0 && -f "$outbox" ]] || return 1
    cp "$outbox" "$CASE/outbox.before" || return 1
    DISPATCH_MODE=success
    local change
    for change in destination event; do
        case "$change" in
            destination) run_release --resume --dispatch-repos owner/a ;;
            event) run_release --resume --dispatch-event changed-event ;;
        esac
        [[ $STATUS -eq 0 ]] &&
            jq -e '.details.dispatch.status=="failed" and .details.dispatch.exit_code==2' "$CASE/stdout" >/dev/null &&
            jq -e -s 'length==2' "$CASE/dispatch-calls.jsonl" >/dev/null &&
            cmp -s "$outbox" "$CASE/outbox.before" || return 1
    done
    run_release --resume --dispatch-repos Owner/B,owner/A,owner/b
    [[ $STATUS -eq 0 ]] &&
        jq -e '.details.dispatch.status=="completed" and .details.dispatch.exit_code==0' "$CASE/stdout" >/dev/null &&
        jq -e -s 'length==3 and ([.[]|select(.destination=="owner/a")]|length)==1' "$CASE/dispatch-calls.jsonl" >/dev/null
}

test_release_dispatch_refuses_unresolved_source_without_sending() {
    setup dispatch_invalid_source
    STAGED_SOURCE_SHA=short
    run_release --resume
    [[ $STATUS -eq 0 && ! -s "$CASE/dispatch-calls.jsonl" && ! -e "$DSR_STATE_DIR/dispatch" ]] &&
        jq -e '.details.dispatch.status=="failed" and .details.dispatch.exit_code==4' "$CASE/stdout" >/dev/null
}

test_release_dispatch_explicit_config_false_prevents_delivery() {
    local scope config_file
    for scope in repo global; do
        setup "dispatch_disabled_$scope"
        unset DSR_DISPATCH_ENABLED DSR_DISPATCH_REPOS
        if [[ "$scope" == repo ]]; then config_file="$ACT_REPOS_DIR/tool.yaml"
        else config_file="$DSR_CONFIG_FILE"; fi
        printf 'targets: [linux/amd64]\ndispatch:\n  enabled: false\n  repos: [owner/downstream]\n' > "$config_file"
        run_release --resume
        [[ $STATUS -eq 0 && ! -s "$CASE/dispatch-calls.jsonl" && ! -e "$DSR_STATE_DIR/dispatch" ]] &&
            jq -e '.details.dispatch.status=="skipped"' "$CASE/stdout" >/dev/null || return 1
        # A real configuration reader must also enable the otherwise identical
        # positive case; missing yq cannot turn this into a false passing skip.
        printf 'targets: [linux/amd64]\ndispatch:\n  enabled: true\n  repos: [owner/downstream]\n' > "$config_file"
        run_release --resume
        [[ $STATUS -eq 0 ]] && jq -e -s 'length==1' "$CASE/dispatch-calls.jsonl" >/dev/null &&
            jq -e '.details.dispatch.status=="completed"' "$CASE/stdout" >/dev/null || return 1
    done
}

dispatch_config_setup() {
    setup "dispatch_config_$1"
    unset DSR_DISPATCH_ENABLED DSR_DISPATCH_EVENT DSR_DISPATCH_REPOS
    # The global receiver must never substitute for an explicit per-tool
    # opt-out, empty list, unreadable selection, or interrupted parser.
    printf 'dispatch:\n  enabled: true\n  event_type: global-ready\n  repos: [owner/global]\n' > "$DSR_CONFIG_FILE"
}

test_release_dispatch_config_selected_registry_opt_out() {
    dispatch_config_setup selected_opt_out
    printf 'dispatch:\n  enabled: true\n  repos: [owner/shadow]\n' > "$ACT_REPOS_DIR/tool.yaml"
    export ACT_REPOS_DIR="$CASE/selected-repos"
    mkdir "$ACT_REPOS_DIR" || return 1
    printf 'dispatch:\n  enabled: false\n' > "$ACT_REPOS_DIR/tool.yaml"
    run_release --resume
    [[ $STATUS -eq 0 && ! -s "$CASE/dispatch-calls.jsonl" && ! -e "$DSR_STATE_DIR/dispatch" ]] &&
        jq -e '.details.dispatch.status=="skipped" and .details.dispatch.exit_code==0' "$CASE/stdout" >/dev/null
}

test_release_dispatch_config_selected_registry_routes() {
    dispatch_config_setup selected_routes
    printf 'dispatch:\n  enabled: false\n' > "$ACT_REPOS_DIR/tool.yaml"
    export ACT_REPOS_DIR="$CASE/selected-repos"
    mkdir "$ACT_REPOS_DIR" || return 1
    printf 'dispatch:\n  repos: [owner/selected]\n' > "$ACT_REPOS_DIR/tool.yaml"
    run_release --resume
    [[ $STATUS -eq 0 ]] &&
        jq -es 'length==1 and .[0].destination=="owner/selected"' "$CASE/dispatch-calls.jsonl" >/dev/null &&
        jq -e '.event_type=="global-ready"' "$CASE/dispatch/owner_selected.json" >/dev/null &&
        jq -e '.details.dispatch.status=="completed" and .details.dispatch.repos==["owner/selected"]' "$CASE/stdout" >/dev/null
}

test_release_dispatch_config_empty_repos_stay_empty() {
    dispatch_config_setup empty_repos
    printf 'dispatch:\n  repos: []\n' > "$ACT_REPOS_DIR/tool.yaml"
    run_release --resume
    [[ $STATUS -eq 0 && ! -s "$CASE/dispatch-calls.jsonl" && ! -e "$DSR_STATE_DIR/dispatch" ]] &&
        jq -e '.details.dispatch.status=="skipped" and .details.dispatch.repos==[]' "$CASE/stdout" >/dev/null
}

test_release_dispatch_config_event_keeps_literal_separator() {
    dispatch_config_setup event_separator
    printf 'dispatch:\n  enabled: true\n  event_type: "release|ready"\n  repos: [owner/selected]\n' > "$ACT_REPOS_DIR/tool.yaml"
    run_release --resume
    [[ $STATUS -eq 0 ]] &&
        jq -es 'length==1 and .[0].destination=="owner/selected"' "$CASE/dispatch-calls.jsonl" >/dev/null &&
        jq -e '.event_type=="release|ready"' "$CASE/dispatch/owner_selected.json" >/dev/null &&
        jq -e '.details.dispatch.event=="release|ready" and .details.dispatch.status=="completed"' "$CASE/stdout" >/dev/null
}

test_release_dispatch_config_override_precedence() {
    local mode
    for mode in environment cli opt_out; do
        dispatch_config_setup "precedence_$mode"
        printf 'dispatch:\n  enabled: false\n  repos: [owner/selected]\n' > "$ACT_REPOS_DIR/tool.yaml"
        export DSR_DISPATCH_ENABLED=true DSR_DISPATCH_EVENT=environment-ready DSR_DISPATCH_REPOS=owner/environment
        case "$mode" in
            environment) run_release --resume ;;
            cli)
                export DSR_DISPATCH_ENABLED=false
                run_release --resume --dispatch --dispatch-event cli-ready --dispatch-repos owner/cli ;;
            opt_out) run_release --resume --no-dispatch ;;
        esac
        [[ $STATUS -eq 0 ]] || return 1
        if [[ "$mode" == opt_out ]]; then
            [[ ! -s "$CASE/dispatch-calls.jsonl" && ! -e "$DSR_STATE_DIR/dispatch" ]] &&
                jq -e '.details.dispatch.status=="skipped"' "$CASE/stdout" >/dev/null || return 1
        else
            jq -es --arg repo "owner/$mode" 'length==1 and .[0].destination==$repo' "$CASE/dispatch-calls.jsonl" >/dev/null &&
                jq -e --arg event "$mode-ready" '.event_type==$event' "$CASE/dispatch/owner_$mode.json" >/dev/null || return 1
        fi
    done
}

test_release_dispatch_config_invalid_selection_never_inherits_receivers() {
    local document index=0
    for document in 'dispatch: [unterminated' \
        $'dispatch:\n  repos: owner/wrong-type' \
        $'dispatch:\n  enabled: perhaps\n  repos: [owner/selected]' \
        $'dispatch:\n  repos: [owner/one, "owner/two,owner/three"]' \
        $'dispatch:\n  enabled: false\n  enabled: true\n  repos: [owner/selected]' \
        $'dispatch:\n  enabled: true\n  repos: [owner/selected]\n---\ndispatch:\n  enabled: false'; do
        index=$((index + 1))
        dispatch_config_setup "invalid_$index"
        printf '%s\n' "$document" > "$ACT_REPOS_DIR/tool.yaml"
        run_release --resume
        [[ $STATUS -eq 0 && ! -s "$CASE/dispatch-calls.jsonl" && ! -e "$DSR_STATE_DIR/dispatch" ]] &&
            jq -e '.status=="success" and .details.draft==false and
                .details.dispatch.status=="failed" and .details.dispatch.exit_code==4 and
                .details.dispatch.outbox_file==null and .details.dispatch.results==[]' "$CASE/stdout" >/dev/null || return 1
    done
}

test_release_dispatch_config_failed_read_keeps_status() {
    local stopped_status expected
    for stopped_status in 1 2 5 124 125 130 143; do
        dispatch_config_setup "read_status_$stopped_status"
        printf 'dispatch:\n  enabled: true\n  repos: [owner/selected]\n' > "$ACT_REPOS_DIR/tool.yaml"
        # Only the parser boundary is adapted. A complete-looking response
        # emitted before failure must not authorize inherited receivers.
        yq() {
            if [[ "${!#}" == "$ACT_REPOS_DIR/tool.yaml" ]]; then
                printf 'read\n' >> "$CASE/dispatch-config-reads"
                printf '{"dispatch":{"enabled":true,"repos":["owner/selected"]}}\n'
                return "$stopped_status"
            fi
            command yq "$@"
        }
        expected=4
        ((stopped_status < 124)) || expected=5
        run_release --resume
        [[ $STATUS -eq 0 && ! -s "$CASE/dispatch-calls.jsonl" && ! -e "$DSR_STATE_DIR/dispatch" &&
           "$(wc -l < "$CASE/dispatch-config-reads")" -eq 1 ]] &&
            jq -e --argjson code "$expected" '.details.dispatch.status=="failed" and
                .details.dispatch.exit_code==$code and .details.dispatch.results==[]' "$CASE/stdout" >/dev/null || return 1
    done
}

test_release_dispatch_config_missing_parser_is_visible() {
    dispatch_config_setup missing_parser
    printf 'dispatch:\n  enabled: true\n  repos: [owner/selected]\n' > "$ACT_REPOS_DIR/tool.yaml"
    command() {
        # Keep the earlier global configuration admission real and healthy.
        # The parser disappears only after the upload has been verified.
        if [[ "${1:-}" == -v && "${2:-}" == yq ]] && late_fixture_uploads_verified; then return 1; fi
        builtin command "$@"
    }
    run_release --resume
    [[ $STATUS -eq 0 && ! -s "$CASE/dispatch-calls.jsonl" && ! -e "$DSR_STATE_DIR/dispatch" ]] &&
        jq -e '.details.dispatch.status=="failed" and .details.dispatch.exit_code==3' "$CASE/stdout" >/dev/null
}

test_release_dispatch_config_explicit_override_needs_no_lower_file() {
    local mode
    for mode in disabled selected; do
        dispatch_config_setup "unused_$mode"
        printf 'dispatch: [unterminated\n' > "$ACT_REPOS_DIR/tool.yaml"
        if [[ "$mode" == disabled ]]; then
            run_release --resume --no-dispatch
            [[ $STATUS -eq 0 && ! -s "$CASE/dispatch-calls.jsonl" ]] &&
                jq -e '.details.dispatch.status=="skipped"' "$CASE/stdout" >/dev/null || return 1
        else
            run_release --resume --dispatch --dispatch-event chosen --dispatch-repos owner/chosen
            [[ $STATUS -eq 0 ]] &&
                jq -es 'length==1 and .[0].destination=="owner/chosen"' "$CASE/dispatch-calls.jsonl" >/dev/null &&
                jq -e '.event_type=="chosen"' "$CASE/dispatch/owner_chosen.json" >/dev/null || return 1
        fi
    done
}

test_release_dispatch_config_stopped_publication_skips_reads() {
    local mode
    for mode in interrupted failed draft; do
        dispatch_config_setup "publication_$mode"
        yq() {
            if [[ "${!#}" == "$ACT_REPOS_DIR/tool.yaml" ]]; then
                printf 'read\n' >> "$CASE/dispatch-config-reads"
            fi
            command yq "$@"
        }
        case "$mode" in
            interrupted) UPLOAD_STOP_STATUS=130; run_release --resume; [[ $STATUS -eq 5 ]] || return 1 ;;
            failed) UPLOAD_FAIL=true; run_release --resume; [[ $STATUS -ne 0 ]] || return 1 ;;
            draft)
                jq '.draft=true' "$CASE/release.json" > "$CASE/release.next" &&
                    mv "$CASE/release.next" "$CASE/release.json" || return 1
                run_release --resume; [[ $STATUS -eq 0 ]] || return 1 ;;
        esac
        [[ ! -e "$CASE/dispatch-config-reads" && ! -s "$CASE/dispatch-calls.jsonl" ]] &&
            jq -e '.details.dispatch.status=="skipped" and .details.dispatch.exit_code==0' "$CASE/stdout" >/dev/null || return 1
    done
}

test_release_dispatch_rechecks_publication_between_destinations() {
    setup dispatch_between_destinations
    export DSR_DISPATCH_REPOS=owner/a,owner/b
    DISPATCH_MODE='draft-after-first'
    run_release --resume
    local outbox
    outbox=$(jq -r '.details.dispatch.outbox_file // empty' "$CASE/stdout")
    [[ $STATUS -eq 0 && -f "$outbox" ]] &&
        jq -e -s 'length==1 and .[0].destination=="owner/a"' "$CASE/dispatch-calls.jsonl" >/dev/null &&
        jq -e '.details.dispatch.status=="failed" and .details.dispatch.exit_code==7 and
            [.details.dispatch.results[].outcome]==["accepted","pending"]' "$CASE/stdout" >/dev/null &&
        jq -e '[.deliveries[].history|length]==[1,0]' "$outbox" >/dev/null || return 1
    DISPATCH_MODE=success
    jq '.draft=false' "$CASE/release.json" > "$CASE/restored-release.json" &&
        mv "$CASE/restored-release.json" "$CASE/release.json" || return 1
    run_dispatch_recovery --outbox "$outbox"
    [[ $STATUS -eq 0 ]] &&
        jq -e -s 'length==2 and [.[].destination]==["owner/a","owner/b"]' "$CASE/dispatch-calls.jsonl" >/dev/null
}

test_release_dispatch_saved_outbox_recovers_without_local_artifacts() {
    setup dispatch_saved_recovery
    export DSR_DISPATCH_REPOS=owner/a,owner/b
    DISPATCH_MODE=reject
    # An older GitHub asset has no server digest. Recovery must prove its
    # actual remote bytes even after the producer's local artifacts disappear.
    remote_put payload.bin "$CASE/artifacts/payload.bin" false || return 1
    run_release --resume
    local outbox downloads_before remote_id
    outbox=$(jq -r '.details.dispatch.outbox_file // empty' "$CASE/stdout")
    [[ $STATUS -eq 0 && -f "$outbox" ]] || return 1
    cp "$CASE/dispatch/owner_b.json" "$CASE/b.before" || return 1
    cp "$outbox" "$CASE/outbox.before" || return 1
    mv "$CASE/artifacts" "$CASE/retained-artifacts" || return 1
    DISPATCH_MODE=success
    export DSR_RUN_ID=changed-process DSR_DISPATCH_REPOS=owner/unrelated DSR_DISPATCH_EVENT=changed-event
    remote_id=$(jq -r '.[]|select(.name=="payload.bin")|.id' "$CASE/inventory.json")
    cp "$CASE/remote/$remote_id" "$CASE/remote.before" || return 1
    printf 'evil payload\n' > "$CASE/remote/$remote_id"
    run_dispatch_recovery --outbox "$outbox"
    [[ $STATUS -eq 7 ]] &&
        jq -e -s 'length==2' "$CASE/dispatch-calls.jsonl" >/dev/null &&
        cmp -s "$outbox" "$CASE/outbox.before" || return 1
    cp "$CASE/remote.before" "$CASE/remote/$remote_id" || return 1
    downloads_before=$(grep -c '^DOWNLOAD ' "$CALLS")
    run_dispatch_recovery --outbox "$outbox"
    [[ $STATUS -eq 0 && $(grep -c '^DOWNLOAD ' "$CALLS") -gt "$downloads_before" ]] &&
        jq -e -s 'length==3 and ([.[]|select(.destination=="owner/a")]|length)==1 and
            ([.[]|select(.destination=="owner/b")]|length)==2' "$CASE/dispatch-calls.jsonl" >/dev/null &&
        cmp -s "$CASE/b.before" "$CASE/dispatch/owner_b.json" &&
        jq -e --arg outbox "$outbox" '.command=="release-dispatch" and .exit_code==0 and
            .details.status=="accepted" and .details.outbox_file==$outbox and
            all(.details.results[]; .outcome=="accepted")' "$CASE/stdout" >/dev/null
}

test_release_dispatch_saved_status_is_read_only_without_auth() {
    setup dispatch_saved_status
    export DSR_DISPATCH_REPOS=owner/a,owner/b
    DISPATCH_MODE=reject
    run_release --resume
    local outbox
    outbox=$(jq -r '.details.dispatch.outbox_file // empty' "$CASE/stdout")
    [[ $STATUS -eq 0 && -f "$outbox" ]] || return 1
    cp "$outbox" "$CASE/outbox.before" || return 1
    cp "$CALLS" "$CASE/calls.before" || return 1
    # A failed auth lookup is itself observable, even if it never sends HTTP.
    _dp_get_token() { printf 'AUTH-ATTEMPT\n' >> "$CALLS"; return 3; }
    unset DSR_GH_TOKEN GITHUB_TOKEN GH_TOKEN
    run_dispatch_recovery --outbox "$outbox" --status
    [[ $STATUS -eq 1 ]] &&
        cmp -s "$outbox" "$CASE/outbox.before" && cmp -s "$CALLS" "$CASE/calls.before" &&
        jq -e '.command=="release-dispatch" and .exit_code==1 and .details.status=="incomplete" and
            [.details.results[].outcome]==["accepted","rejected"]' "$CASE/stdout" >/dev/null || return 1
    run_dispatch_recovery --outbox "$outbox" --dry-run
    [[ $STATUS -eq 0 ]] &&
        cmp -s "$outbox" "$CASE/outbox.before" && cmp -s "$CALLS" "$CASE/calls.before" &&
        jq -e '.command=="release-dispatch" and .status=="dry_run" and .exit_code==0 and
            .details.mode=="dry_run" and [.details.results[].outcome]==["accepted","rejected"]' "$CASE/stdout" >/dev/null
}

test_release_dispatch_saved_uncertain_requires_explicit_retry() {
    setup dispatch_saved_uncertain
    export DSR_DISPATCH_REPOS=owner/a,owner/b
    DISPATCH_MODE=uncertain
    run_release --resume
    local outbox
    outbox=$(jq -r '.details.dispatch.outbox_file // empty' "$CASE/stdout")
    [[ $STATUS -eq 0 && -f "$outbox" ]] || return 1
    cp "$CASE/dispatch/owner_b.json" "$CASE/b.before" || return 1
    DISPATCH_MODE=success
    run_dispatch_recovery --outbox "$outbox"
    [[ $STATUS -eq 8 ]] && jq -e -s 'length==2' "$CASE/dispatch-calls.jsonl" >/dev/null || return 1
    run_dispatch_recovery --outbox "$outbox" --retry-uncertain
    [[ $STATUS -eq 0 ]] &&
        jq -e -s 'length==3 and ([.[]|select(.destination=="owner/a")]|length)==1' "$CASE/dispatch-calls.jsonl" >/dev/null &&
        cmp -s "$CASE/b.before" "$CASE/dispatch/owner_b.json" &&
        jq -e '.deliveries[1].history[1].resend_uncertain==true and
            .deliveries[1].history[1].outcome=="accepted"' "$outbox" >/dev/null &&
        jq -e '.command=="release-dispatch" and .exit_code==0 and .details.status=="accepted"' "$CASE/stdout" >/dev/null
}

test_release_dispatch_saved_recovery_refuses_remote_drift() {
    setup dispatch_saved_drift
    export DSR_DISPATCH_REPOS=owner/a,owner/b
    DISPATCH_MODE=reject
    run_release --resume
    local outbox change
    outbox=$(jq -r '.details.dispatch.outbox_file // empty' "$CASE/stdout")
    [[ $STATUS -eq 0 && -f "$outbox" ]] || return 1
    cp "$outbox" "$CASE/outbox.before" || return 1
    cp "$CASE/release.json" "$CASE/release.before" || return 1
    cp "$CASE/inventory.json" "$CASE/inventory.before" || return 1
    DISPATCH_MODE=success
    for change in draft tag assets identity; do
        cp "$CASE/release.before" "$CASE/release.json" || return 1
        cp "$CASE/inventory.before" "$CASE/inventory.json" || return 1
        STAGED_SOURCE_SHA=""
        case "$change" in
            draft) jq '.draft=true' "$CASE/release.before" > "$CASE/release.json" || return 1 ;;
            tag) STAGED_SOURCE_SHA=2222222222222222222222222222222222222222 ;;
            assets) jq 'map(.digest="sha256:"+("0"*64))' "$CASE/inventory.before" > "$CASE/inventory.json" || return 1 ;;
            identity) jq '.id=10' "$CASE/release.before" > "$CASE/release.json" || return 1 ;;
        esac
        run_dispatch_recovery --outbox "$outbox"
        [[ $STATUS -ne 0 ]] &&
            jq -e -s 'length==2' "$CASE/dispatch-calls.jsonl" >/dev/null &&
            cmp -s "$outbox" "$CASE/outbox.before" || return 1
    done
    # Prove the preceding refusals came from changed remote evidence, not an
    # unrelated failure to admit every saved plan or dispatch destination.
    cp "$CASE/release.before" "$CASE/release.json" || return 1
    cp "$CASE/inventory.before" "$CASE/inventory.json" || return 1
    STAGED_SOURCE_SHA=""
    run_dispatch_recovery --outbox "$outbox"
    [[ $STATUS -eq 0 ]] && jq -e -s 'length==3' "$CASE/dispatch-calls.jsonl" >/dev/null
}

test_release_dispatch_saved_state_is_validated_before_network() {
    setup dispatch_saved_invalid
    export DSR_DISPATCH_REPOS=owner/a,owner/b
    DISPATCH_MODE=reject
    run_release --resume
    local outbox filter
    outbox=$(jq -r '.details.dispatch.outbox_file // empty' "$CASE/stdout")
    [[ $STATUS -eq 0 && -f "$outbox" ]] || return 1
    cp "$outbox" "$CASE/outbox.before" || return 1
    cp "$CALLS" "$CASE/calls.before" || return 1
    DISPATCH_MODE=success
    run_dispatch_recovery --outbox "$outbox" --status
    [[ $STATUS -eq 1 ]] && cmp -s "$CALLS" "$CASE/calls.before" &&
        jq -e '.details.status=="incomplete" and
            [.details.results[].outcome]==["accepted","rejected"]' "$CASE/stdout" >/dev/null || return 1
    for filter in '.schema_version=99' '.plan.requests[1].request_sha256=("0"*64)' \
        '.plan.requests[1].body|=(fromjson|.event_type="changed-event"|tojson)' \
        '.deliveries[1].history[0].request_sha256=("0"*64)'; do
        jq "$filter" "$CASE/outbox.before" > "$outbox" || return 1
        cp "$outbox" "$CASE/tampered.before" || return 1
        run_dispatch_recovery --outbox "$outbox"
        [[ $STATUS -ne 0 ]] && cmp -s "$outbox" "$CASE/tampered.before" &&
            cmp -s "$CALLS" "$CASE/calls.before" || return 1
    done
    cp "$CASE/outbox.before" "$outbox" || return 1
    chmod 644 "$outbox" || return 1
    run_dispatch_recovery --outbox "$outbox"
    [[ $STATUS -ne 0 ]] && cmp -s "$outbox" "$CASE/outbox.before" &&
        cmp -s "$CALLS" "$CASE/calls.before"
}

test_dispatch_guard_distinguishes_curl_setup_from_auth_cancellation() {
    setup dispatch_read_transport || return 1
    # Use the actual authenticated read adapters. Only the credential and
    # curl boundaries change between the two cases.
    source "${DSR_TEST_GITHUB_MODULE:-$PROJECT_ROOT/src/github.sh}" || return 1
    _gh_check_cli_auth() { return 1; }
    _gh_resolve_token() { [[ $credential_status == 0 ]] || return "$credential_status"; printf fixture; }
    curl() { printf 'curl\n' >> "$CALLS"; return 2; }
    local credential_status expected observed
    export CALLS credential_status
    export -f curl _gh_check_cli_auth _gh_resolve_token
    for credential_status in 0 2; do
        expected=7
        [[ $credential_status == 0 ]] || expected=5
        observed=0
        _dp_read_public_release gh_api repos/owner/repo/releases/9 --no-cache || observed=$?
        [[ $observed == "$expected" ]] || return 1
        observed=0
        _dp_read_public_release gh_download_release_asset owner/repo 11 "$CASE/payload" 1 || observed=$?
        [[ $observed == "$expected" && ! -e "$CASE/payload" ]] || return 1
    done
    [[ $(grep -cx curl "$CALLS") == 2 ]]
}

test_release_dispatch_interrupt_preserves_publication() {
    local stopped outbox
    for stopped in 130 124; do
        setup "dispatch_interrupted_$stopped"
        export DSR_DISPATCH_REPOS=owner/a,owner/b,owner/c
        DISPATCH_MODE=interrupted DISPATCH_STOP_STATUS="$stopped"
        run_release --resume
        outbox=$(jq -r '.details.dispatch.outbox_file // empty' "$CASE/stdout")
        [[ $STATUS -eq 0 && -f "$outbox" && ! -e "$CASE/dispatch/owner_c.json" ]] &&
            jq -e '.draft==false' "$CASE/release.json" >/dev/null &&
            jq -e -s 'length==2 and [.[].destination]==["owner/a","owner/b"]' \
                "$CASE/dispatch-calls.jsonl" >/dev/null &&
            jq -e -s 'length==1 and (.[0] | .status=="success" and .exit_code==0 and
                .details.dispatch.status=="failed" and .details.dispatch.exit_code==5 and
                [.details.dispatch.results[].outcome]==["accepted","uncertain","pending"])' \
                "$CASE/stdout" >/dev/null &&
            jq -e --argjson stopped "$stopped" '
                [.deliveries[].history|length]==[1,1,0] and
                .deliveries[0].history[0].outcome=="accepted" and
                (.deliveries[1].history[0].receipt |
                    .outcome=="uncertain" and .exit_code==5 and .http_status=="204" and
                    .interruption=={stage:"transport",exit_code:$stopped,outcome:"unconfirmed"})
            ' "$outbox" >/dev/null || return 1
    done
}

test_release_dispatch_saved_interrupt_propagates_and_recovers() {
    local stopped outbox inspect_status accepted_history
    for stopped in 130 124; do
        setup "dispatch_saved_interrupted_$stopped"
        export DSR_DISPATCH_REPOS=owner/a,owner/b,owner/c
        # Save a valid plan with one accepted destination and two pending.
        # The real publication guard stops delivery when the fixture becomes
        # draft after its first POST; no outbox state is fabricated.
        DISPATCH_MODE='draft-after-first'
        run_release --resume
        outbox=$(jq -r '.details.dispatch.outbox_file // empty' "$CASE/stdout")
        [[ $STATUS -eq 0 && -f "$outbox" ]] &&
            jq -e '.details.dispatch.exit_code==7 and
                [.details.dispatch.results[].outcome]==["accepted","pending","pending"]' \
                "$CASE/stdout" >/dev/null || return 1
        accepted_history=$(jq -Sc '.deliveries[0]' "$outbox") || return 1
        jq '.draft=false' "$CASE/release.json" > "$CASE/restored-release.json" &&
            mv "$CASE/restored-release.json" "$CASE/release.json" || return 1
        DISPATCH_MODE=interrupted DISPATCH_STOP_STATUS="$stopped"
        run_dispatch_recovery --outbox "$outbox"
        [[ $STATUS -eq 5 && ! -e "$CASE/dispatch/owner_c.json" ]] &&
            jq -e -s 'length==2 and [.[].destination]==["owner/a","owner/b"]' \
                "$CASE/dispatch-calls.jsonl" >/dev/null &&
            jq -e -s --argjson stopped "$stopped" 'length==1 and (.[0] |
                .command=="release-dispatch" and .exit_code==5 and .details.exit_code==5 and
                [.details.results[].outcome]==["accepted","uncertain","pending"] and
                .details.results[1].receipt.interruption.exit_code==$stopped)' \
                "$CASE/stdout" >/dev/null || return 1
        cp "$outbox" "$CASE/stopped-outbox.json" &&
            cp "$CALLS" "$CASE/stopped-calls" &&
            cp "$CASE/dispatch/owner_b.json" "$CASE/stopped-request.json" || return 1
        inspect_status=0
        (
            _dp_get_token() { printf 'AUTH-ATTEMPT\n' >> "$CALLS"; return 3; }
            unset DSR_GH_TOKEN GITHUB_TOKEN GH_TOKEN
            run_dispatch_recovery --outbox "$outbox" --status
            exit "$STATUS"
        ) || inspect_status=$?
        [[ $inspect_status -eq 8 ]] &&
            cmp -s "$outbox" "$CASE/stopped-outbox.json" &&
            cmp -s "$CALLS" "$CASE/stopped-calls" &&
            jq -e '.command=="release-dispatch" and .exit_code==8' "$CASE/stdout" >/dev/null || return 1
        DISPATCH_MODE=success
        run_dispatch_recovery --outbox "$outbox"
        [[ $STATUS -eq 8 ]] &&
            jq -e -s 'length==3 and [.[].destination]==["owner/a","owner/b","owner/c"]' \
                "$CASE/dispatch-calls.jsonl" >/dev/null &&
            jq -e '.deliveries[1].history|length==1' "$outbox" >/dev/null || return 1
        run_dispatch_recovery --outbox "$outbox" --retry-uncertain
        [[ $STATUS -eq 0 && "$(jq -Sc '.deliveries[0]' "$outbox")" == "$accepted_history" ]] &&
            cmp -s "$CASE/dispatch/owner_b.json" "$CASE/stopped-request.json" &&
            jq -e -s 'length==4 and [.[].destination]==["owner/a","owner/b","owner/c","owner/b"]' \
                "$CASE/dispatch-calls.jsonl" >/dev/null &&
            jq -e --argjson stopped "$stopped" '.deliveries[1].history | length==2 and
                .[0].receipt.interruption.exit_code==$stopped and
                .[1].outcome=="accepted" and .[1].resend_uncertain==true' "$outbox" >/dev/null &&
            jq -e '.command=="release-dispatch" and .exit_code==0 and
                .details.status=="accepted" and .details.exit_code==0' "$CASE/stdout" >/dev/null || return 1
    done
}

test_invalid_journal_is_not_upload_authority() {
    setup invalid_journal
    printf 'not json' > "$DSR_STATE_DIR/releases/tool-v1.2.3-upload.json"
    run_release --resume
    [[ $STATUS -eq 0 ]] && grep -Fxq 'POST payload.bin' "$CALLS"
}

test_empty_artifacts_are_not_a_release() {
    setup empty
    mkdir "$CASE/empty"
    STATUS=0
    cmd_release tool 1.2.3 --artifacts "$CASE/empty" --no-manifest > "$CASE/stdout" 2> "$CASE/stderr" || STATUS=$?
    [[ $STATUS -eq 4 && ! -s "$CALLS" ]] && grep -q 'No release artifacts were selected' "$CASE/stderr"
}

# --draft cannot be honored by a release that is already public: nothing is
# uploaded into it.
test_draft_request_refuses_published_release() {
    setup draft_on_public
    manifest payload.bin
    run_release --resume --draft
    [[ $STATUS -eq 7 ]] && ! grep -q '^POST ' "$CALLS" &&
        grep -q 'already a published release; nothing uploaded' "$CASE/stderr"
}

# dsr build withholds the manifest after a partial build; a directory without
# one is published only on explicit request.
test_unmanifested_directory_is_refused() {
    setup no_manifest
    STATUS=0
    cmd_release tool 1.2.3 --artifacts "$CASE/artifacts" > "$CASE/stdout" 2> "$CASE/stderr" || STATUS=$?
    [[ $STATUS -eq 4 && ! -s "$CALLS" ]] && grep -q 'pass --no-manifest' "$CASE/stderr"
}

# Artifacts built from another commit than the tag are refused; a tag not yet
# on GitHub is created at the tagged commit, not the default branch head.
test_artifacts_must_come_from_the_tagged_commit() {
    setup tag_binding
    local tagged head
    git init -q "$CASE/checkout" &&
        git -C "$CASE/checkout" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m tagged &&
        git -C "$CASE/checkout" tag v1.2.3 &&
        git -C "$CASE/checkout" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m later ||
        return 1
    tagged=$(git -C "$CASE/checkout" rev-parse 'v1.2.3^{commit}')
    head=$(git -C "$CASE/checkout" rev-parse HEAD)
    act_get_local_path() { printf '%s\n' "$CASE/checkout"; }
    git_ops_tag_exists() { git -C "$1" rev-parse -q --verify "refs/tags/$2" >/dev/null; }
    git_ops_tag_sha() { git -C "$1" rev-parse --verify "$2^{commit}"; }
    manifest payload.bin
    local manifest_file="$CASE/artifacts/tool-v1.2.3-manifest.json"
    jq --arg sha "$head" '. + {source: {git_sha: $sha}}' "$manifest_file" > "$manifest_file.new" &&
        mv "$manifest_file.new" "$manifest_file"
    run_release
    [[ $STATUS -eq 4 && ! -s "$CALLS" ]] && grep -q "built from $head, but v1.2.3 is $tagged" "$CASE/stderr" ||
        return 1

    jq --arg sha "$tagged" '.source.git_sha = $sha' "$manifest_file" > "$manifest_file.new" &&
        mv "$manifest_file.new" "$manifest_file"
    CREATE_FAIL=false
    gh_resolve_tag_sha() { printf '%s\n' "$tagged"; }
    run_release
    [[ $STATUS -eq 0 ]] && grep -q -- "^CREATE .*--target-commitish $tagged" "$CALLS"
}

manifest_source_setup() {
    setup "$1"
    CREATE_FAIL=false
    printf -v STAGED_SOURCE_SHA '%040d' 2
    manifest payload.bin || return 1
    jq --arg sha "$STAGED_SOURCE_SHA" '.source={git_sha:$sha,git_ref:"main",dependencies:[]}' \
        "$CASE/artifacts/tool-v1.2.3-manifest.json" > "$CASE/source-manifest" &&
        mv "$CASE/source-manifest" "$CASE/artifacts/tool-v1.2.3-manifest.json"
}

release_formulas_fixture() {
    manifest_source_setup "$1" || return 1
    mkdir -p "$CASE/scoop-source/bucket" || return 1
    printf 'formulas: {managers: [scoop], scoop_bucket: owner/scoop-bucket}\n' > "$DSR_CONFIG_FILE"
    printf '%s\n' '{"version":"1.2.2","url":"https://github.com/owner/repo/releases/download/v1.2.2/payload.bin","hash":"old","bin":"payload.bin"}' \
        > "$CASE/scoop-source/bucket/tool.json"
    export GIT_AUTHOR_NAME=Fixture GIT_AUTHOR_EMAIL=fixture@example.invalid
    export GIT_COMMITTER_NAME=Fixture GIT_COMMITTER_EMAIL=fixture@example.invalid
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
    command git init -q -b main "$CASE/scoop-source" &&
        command git -C "$CASE/scoop-source" add . &&
        command git -C "$CASE/scoop-source" commit -qm seed &&
        command git clone -q --bare "$CASE/scoop-source" "$CASE/scoop.git" || return 1
    FORMULAS_PUSH_MODE=success FORMULAS_MUTATE_CONFIG=false
    git() {
        local arg operation=""; local -a args=()
        for arg in "$@"; do
            case "$arg" in
                https://github.com/owner/scoop-bucket.git) arg="$CASE/scoop.git" ;;
                https://*) printf 'Unexpected formula repository: %s\n' "$arg" >&2; return 4 ;;
                clone|commit|push) operation="$arg" ;;
            esac
            args+=("$arg")
        done
        printf 'FORMULAS-GIT %s\n' "$operation" >> "$CALLS"
        if [[ "$operation" == push ]]; then
            [[ "$(jq -r '.draft' "$CASE/release.json")" == false ]] || return 4
            [[ "$FORMULAS_PUSH_MODE" != reject ]] || return 1
        fi
        command git "${args[@]}" || return $?
        if [[ "$operation" == push && "$FORMULAS_PUSH_MODE" == interrupted ]]; then return 130; fi
    }
}

test_release_formulas_publish_and_resume() {
    release_formulas_fixture formulas_publish || return 1
    run_release --update-formulas --no-dispatch
    [[ "$STATUS" == 0 ]] && jq -e '.status=="success" and .details.draft==false and
        .details.formulas.status=="completed" and .details.formulas.result.scoop.status=="pushed" and
        .details.formulas.release.id==.details.release_id' "$CASE/stdout" >/dev/null || return 1
    local published count
    published=$(command git --git-dir="$CASE/scoop.git" rev-parse main)
    command git --git-dir="$CASE/scoop.git" show main:bucket/tool.json | \
        jq -e --arg sha "$(_gh_asset_sha256 "$CASE/artifacts/payload.bin")" \
            '.version=="1.2.3" and .hash==$sha and (.url | contains("/v1.2.3/"))' >/dev/null || return 1
    count=$(grep -c '^POST\|^PUBLISH\|^CREATE' "$CALLS")
    run_release --update-formulas --no-dispatch --resume
    [[ "$STATUS" == 0 && "$(command git --git-dir="$CASE/scoop.git" rev-parse main)" == "$published" &&
       "$(grep -c '^POST\|^PUBLISH\|^CREATE' "$CALLS")" == "$count" &&
       "$(grep -c '^FORMULAS-GIT push$' "$CALLS")" == 1 ]] &&
        jq -e '.details.formulas.status=="completed" and .details.formulas.result.scoop.status=="unchanged"' \
            "$CASE/stdout" >/dev/null
}

test_release_formulas_failure_and_bound_retry() {
    release_formulas_fixture formulas_retry || return 1
    FORMULAS_PUSH_MODE=reject
    run_release --update-formulas --no-dispatch
    [[ "$STATUS" == 0 ]] && jq -e '.status=="success" and .details.draft==false and
        .details.formulas.status=="failed" and .details.formulas.exit_code==1 and
        (.details.formulas.recovery_command | contains("--expected-release-id 9"))' "$CASE/stdout" >/dev/null || return 1
    local before
    before=$(grep -c '^POST\|^PUBLISH\|^CREATE' "$CALLS")
    FORMULAS_PUSH_MODE=success
    # Run the documented bound standalone retry with the actual command. It
    # must complete package delivery without calling publication at all.
    JSON_MODE=true cmd_release_formulas tool 1.2.3 --push --skip-homebrew \
        --scoop-bucket owner/scoop-bucket --expected-repo owner/repo --expected-release-id 9 \
        --expected-sha "$STAGED_SOURCE_SHA" > "$CASE/retry.json" 2> "$CASE/retry.log" || return 1
    [[ "$(grep -c '^POST\|^PUBLISH\|^CREATE' "$CALLS")" == "$before" ]] &&
        jq -e '.status=="success" and .details.scoop.status=="pushed"' "$CASE/retry.json" >/dev/null
}

test_release_formulas_frozen_selection() {
    release_formulas_fixture formulas_frozen || return 1
    FORMULAS_MUTATE_CONFIG=true
    run_release --update-formulas --no-dispatch
    [[ "$STATUS" == 0 ]] && jq -e '.details.formulas.status=="completed" and
        .details.formulas.plan.managers==["scoop"] and .details.formulas.result.scoop.repo=="owner/scoop-bucket" and
        .details.formulas.result.homebrew.status=="skipped"' "$CASE/stdout" >/dev/null
}

test_release_formulas_skips_unpublished_and_unrequested() {
    local mode
    for mode in disabled draft failed plan; do
        release_formulas_fixture "formulas_skip_$mode" || return 1
        local -a args=(--no-dispatch)
        [[ "$mode" == disabled ]] || args+=(--update-formulas)
        case "$mode" in
            draft) args+=(--draft) ;;
            failed) PUBLISH_FAIL=true ;;
            plan) DRY_RUN=true ;;
        esac
        run_release "${args[@]}"
        ! grep -q '^FORMULAS-GIT ' "$CALLS" || return 1
        case "$mode" in
            disabled) [[ "$STATUS" == 0 ]] && jq -e '.status=="success" and (.details | has("formulas") | not)' "$CASE/stdout" >/dev/null || return 1 ;;
            draft) [[ "$STATUS" == 0 ]] && jq -e '.details.formulas.reason=="draft"' "$CASE/stdout" >/dev/null || return 1 ;;
            failed) [[ "$STATUS" != 0 ]] && jq -e '.details.formulas.status=="skipped"' "$CASE/stdout" >/dev/null || return 1 ;;
            plan) [[ "$STATUS" == 0 ]] && jq -e '.status=="dry_run" and .details.formulas.status=="planned" and
                .details.formulas.plan.managers==["scoop"]' "$CASE/stdout" >/dev/null || return 1 ;;
        esac
    done
}

test_release_formulas_interruption_stops_optional_checks() {
    release_formulas_fixture formulas_interrupted || return 1
    FORMULAS_PUSH_MODE=interrupted
    run_release --update-formulas --verify-upgrade --no-dispatch
    [[ "$STATUS" == 0 ]] && ! grep -q '^UPGRADE' "$CALLS" &&
        jq -e '.status=="success" and .details.draft==false and .details.formulas.status=="interrupted" and
            .details.formulas.result.operation_exit_code==130 and
            .details.upgrade_verification.reason=="formula_delivery_interrupted"' "$CASE/stdout" >/dev/null
}

test_dispatch_interruption_stops_package_and_updater() {
    release_formulas_fixture formulas_dispatch_stopped || return 1
    export DSR_DISPATCH_REPOS=owner/a,owner/b,owner/c
    DISPATCH_MODE=interrupted DISPATCH_STOP_STATUS=143
    run_release --dispatch --update-formulas --verify-upgrade
    [[ "$STATUS" == 0 ]] && ! grep -Eq '^FORMULAS-GIT (clone|commit|push)|^UPGRADE' "$CALLS" &&
        jq -e '.status=="success" and .details.draft==false and .details.dispatch.exit_code==5 and
            [.details.dispatch.results[].outcome]==["accepted","uncertain","pending"] and
            .details.formulas.reason=="dispatch_interrupted" and
            .details.upgrade_verification.reason=="dispatch_interrupted"' "$CASE/stdout" >/dev/null
}

test_manifest_source_without_checkout_pins_creation_and_dispatch() {
    manifest_source_setup source_no_checkout || return 1
    run_release
    [[ $STATUS -eq 0 ]] &&
        jq -e --arg sha "$STAGED_SOURCE_SHA" '.target_commitish==$sha and .draft==true' \
            "$CASE/create-request.json" >/dev/null &&
        jq -e '.draft==false' "$CASE/release.json" >/dev/null &&
        grep -Fxq PUBLISH "$CALLS" && grep -Fxq DISPATCH "$CALLS" &&
        [[ $(grep -c '^TAG-RESOLVE ' "$CALLS") -ge 3 ]] &&
        jq -e --arg sha "$STAGED_SOURCE_SHA" '.request.target_commitish==$sha' \
            "$(jq -r '.details.staging_receipt' "$CASE/stdout")" >/dev/null
}

test_manifest_source_without_checkout_rejects_wrong_remote_before_create() {
    manifest_source_setup source_wrong_remote || return 1
    STAGED_REMOTE_MODE=moved
    run_release
    [[ $STATUS -eq 7 ]] && ! grep -Eq '^CREATE|^POST |^PUBLISH|^DISPATCH' "$CALLS" &&
        grep -q "differs from the release's pinned source commit" "$CASE/stderr"
}

test_manifest_source_without_checkout_rejects_unknown_remote_before_create() {
    manifest_source_setup source_unknown_remote || return 1
    STAGED_REMOTE_MODE=unavailable
    run_release
    [[ $STATUS -eq 7 ]] && ! grep -Eq '^CREATE|^POST |^PUBLISH|^DISPATCH' "$CALLS"
}

test_manifest_source_without_checkout_creates_absent_tag_at_build_commit() {
    manifest_source_setup source_absent_remote || return 1
    STAGED_REMOTE_MODE=absent-empty
    run_release
    [[ $STATUS -eq 0 ]] && grep -Fxq TAG-ABSENCE "$CALLS" &&
        jq -e --arg sha "$STAGED_SOURCE_SHA" '.target_commitish==$sha' "$CASE/create-request.json" >/dev/null &&
        grep -Fxq PUBLISH "$CALLS" && grep -Fxq DISPATCH "$CALLS"
}

test_manifest_source_without_checkout_refuses_ambiguous_declared_evidence() {
    local source index=0
    for source in null false 42 '[]' '"source"' \
        '{"git_sha":null}' '{"git_sha":false}' '{"git_sha":42}' \
        '{"git_sha":[]}' '{"git_sha":{}}' '{"git_sha":""}' \
        '{"git_sha":"2222222"}' '{"git_sha":"0000000000000000000000000000000000000000"}' \
        '{"git_sha":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}'; do
        index=$((index+1))
        manifest_source_setup "source_invalid_$index" || return 1
        jq --argjson source "$source" '.source=$source' "$CASE/artifacts/tool-v1.2.3-manifest.json" > "$CASE/invalid-manifest" &&
            mv "$CASE/invalid-manifest" "$CASE/artifacts/tool-v1.2.3-manifest.json" || return 1
        run_release
        [[ $STATUS -eq 4 && ! -s "$CALLS" ]] || {
            printf 'Invalid source was not refused before publication: %s (exit %s)\n' "$source" "$STATUS" >&2
            return 1
        }
    done
}

test_manifest_source_without_checkout_dry_run_keeps_source_and_state_unchanged() {
    manifest_source_setup source_dry_run || return 1
    cp "$CASE/artifacts/tool-v1.2.3-manifest.json" "$CASE/original-manifest" || return 1
    DRY_RUN=true
    run_release
    [[ $STATUS -eq 0 && ! -s "$CALLS" && ! -e "$CASE/artifacts/SHA256SUMS" ]] &&
        cmp -s "$CASE/original-manifest" "$CASE/artifacts/tool-v1.2.3-manifest.json" &&
        [[ -z "$(find "$DSR_STATE_DIR/releases" -mindepth 1 -print -quit)" ]]
}

test_manifest_source_unowned_resume_checks_actual_tag_not_target_branch() {
    manifest_source_setup source_unowned_resume || return 1
    jq '.target_commitish="main"' "$CASE/release.json" > "$CASE/release.next" &&
        mv "$CASE/release.next" "$CASE/release.json" || return 1
    run_release --resume
    [[ $STATUS -eq 0 ]] && ! grep -Eq '^CREATE|^PUBLISH|^RESTORE-DRAFT' "$CALLS" &&
        grep -Fxq DISPATCH "$CALLS" &&
        jq -e '.target_commitish=="main" and .draft==false' "$CASE/release.json" >/dev/null
}

test_manifest_source_unowned_resume_rejects_wrong_or_unknown_tag_before_upload() {
    local mode
    for mode in moved unavailable absent-empty; do
        manifest_source_setup "source_unowned_$mode" || return 1
        STAGED_REMOTE_MODE="$mode"
        run_release --resume
        [[ $STATUS -eq 7 ]] && ! grep -Eq '^CREATE|^POST |^PUBLISH|^DISPATCH|^RESTORE-DRAFT' "$CALLS" || return 1
    done
}

test_manifest_source_legacy_unowned_draft_cannot_create_a_tag() {
    manifest_source_setup source_unowned_draft || return 1
    STAGED_REMOTE_MODE=absent-empty
    jq '.draft=true' "$CASE/release.json" > "$CASE/release.next" &&
        mv "$CASE/release.next" "$CASE/release.json" || return 1
    run_release --resume
    [[ $STATUS -eq 7 ]] && ! grep -Eq '^CREATE|^POST |^PUBLISH|^DISPATCH|^RESTORE-DRAFT' "$CALLS"
}

test_manifest_source_owned_resume_retains_pin_without_checkout() {
    manifest_source_setup source_owned_resume || return 1
    PUBLISH_FAIL=true
    run_release
    [[ $STATUS -eq 1 ]] || return 1
    local intent
    intent=$(jq -r '.details.staging_receipt' "$CASE/stdout") || return 1
    cp "$intent" "$CASE/original-intent" || return 1
    : > "$CALLS"
    PUBLISH_FAIL=false
    run_release --resume
    [[ $STATUS -eq 0 ]] && ! grep -Eq '^CREATE|^POST ' "$CALLS" &&
        grep -Fxq PUBLISH "$CALLS" && cmp -s "$intent" "$CASE/original-intent" &&
        jq -e --arg sha "$STAGED_SOURCE_SHA" '.request.target_commitish==$sha' "$intent" >/dev/null
}

test_manifest_source_owned_resume_rejects_old_unpinned_creation_intent() {
    manifest_source_setup source_old_unpinned_intent || return 1
    PUBLISH_FAIL=true
    run_release
    [[ $STATUS -eq 1 ]] || return 1
    local intent response
    intent=$(jq -r '.details.staging_receipt' "$CASE/stdout") || return 1
    response=$(printf '%s\n' "${intent%/*}"/dsr-api-response.????????)
    # Model the exact old source-present/no-checkout publication: its request,
    # response and release carry no source pin despite a pinned build manifest.
    jq 'del(.request.target_commitish)' "$intent" > "$CASE/unpinned-intent" &&
        cat "$CASE/unpinned-intent" > "$intent" || return 1
    jq 'del(.target_commitish)' "$response" > "$CASE/unpinned-response" &&
        cat "$CASE/unpinned-response" > "$response" || return 1
    jq 'del(.target_commitish)' "$CASE/release.json" > "$CASE/release.next" &&
        mv "$CASE/release.next" "$CASE/release.json" || return 1
    : > "$CALLS"
    PUBLISH_FAIL=false
    run_release --resume
    [[ $STATUS -eq 7 ]] && ! grep -Eq '^CREATE|^POST |^PUBLISH|^DISPATCH|^RESTORE-DRAFT' "$CALLS"
}

test_manifest_source_pin_survives_checkout_loss_for_unmanifested_resume() {
    setup source_intent_without_checkout
    CREATE_FAIL=false PUBLISH_FAIL=true
    git init -q "$CASE/checkout" &&
        git -C "$CASE/checkout" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m tagged &&
        git -C "$CASE/checkout" tag v1.2.3 || return 1
    STAGED_SOURCE_SHA=$(git -C "$CASE/checkout" rev-parse HEAD) || return 1
    act_get_local_path() { printf '%s\n' "$CASE/checkout"; }
    git_ops_tag_exists() { git -C "$1" rev-parse -q --verify "refs/tags/$2" >/dev/null; }
    git_ops_tag_sha() { git -C "$1" rev-parse --verify "$2^{commit}"; }
    run_release
    [[ $STATUS -eq 1 ]] || return 1
    local intent
    intent=$(jq -r '.details.staging_receipt' "$CASE/stdout") || return 1
    cp "$intent" "$CASE/original-intent" || return 1
    mv "$CASE/checkout" "$CASE/retained-checkout" || return 1
    : > "$CALLS"
    PUBLISH_FAIL=false STAGED_REMOTE_MODE=moved
    run_release --resume
    [[ $STATUS -eq 7 ]] && ! grep -Eq '^CREATE|^POST |^PUBLISH|^DISPATCH|^RESTORE-DRAFT' "$CALLS" || return 1
    : > "$CALLS"
    STAGED_REMOTE_MODE=valid
    run_release --resume
    [[ $STATUS -eq 0 ]] && ! grep -Eq '^CREATE|^POST ' "$CALLS" &&
        grep -Fxq PUBLISH "$CALLS" && cmp -s "$intent" "$CASE/original-intent"
}

test_manifest_source_changed_tag_during_unowned_resume_stops_later_uploads() {
    manifest_source_setup source_late_unowned_drift || return 1
    gh_resolve_tag_sha() {
        printf 'TAG-RESOLVE %s %s\n' "$1" "$2" >> "$CALLS"
        if grep -q '^POST ' "$CALLS"; then printf '%040d\n' 1
        else printf '%s\n' "$STAGED_SOURCE_SHA"; fi
    }
    run_release --resume
    [[ $STATUS -eq 1 && $(grep -c '^POST ' "$CALLS") -eq 1 ]] &&
        ! grep -Eq '^CREATE|^PUBLISH|^DISPATCH|^RESTORE-DRAFT' "$CALLS" &&
        jq -e '.details.verification=="incomplete"' "$CASE/stdout" >/dev/null
}

test_manifest_source_verify_tag_without_checkout_resolves_remote() {
    setup source_explicit_verify
    CREATE_FAIL=false
    run_release --verify-tag
    [[ $STATUS -eq 0 ]] && jq -e '.target_commitish==("0"*39+"1")' "$CASE/create-request.json" >/dev/null
}

test_manifest_source_verify_tag_without_checkout_refuses_unresolved_ref() {
    setup source_explicit_verify_unavailable
    CREATE_FAIL=false
    gh_resolve_tag_sha() { return 8; }
    run_release --verify-tag
    [[ $STATUS -eq 7 ]] && ! grep -Eq '^CREATE|^POST |^PUBLISH|^DISPATCH' "$CALLS"
}

test_manifest_source_verify_tag_requires_existing_tag_even_with_manifest_pin() {
    manifest_source_setup source_verify_pinned_absence || return 1
    STAGED_REMOTE_MODE=absent-empty
    run_release --verify-tag
    [[ $STATUS -eq 7 ]] && ! grep -Eq '^CREATE|^POST |^PUBLISH|^DISPATCH' "$CALLS"
}

test_manifest_source_verify_tag_blocks_absence_on_owned_resume() {
    manifest_source_setup source_verify_owned_absence || return 1
    STAGED_REMOTE_MODE=absent-empty PUBLISH_FAIL=true
    run_release
    [[ $STATUS -eq 1 ]] || return 1
    : > "$CALLS"
    PUBLISH_FAIL=false
    run_release --resume --verify-tag
    [[ $STATUS -eq 7 ]] && ! grep -Eq '^CREATE|^POST |^PUBLISH|^DISPATCH|^RESTORE-DRAFT' "$CALLS"
}

test_wrong_repository_upload_url_is_rejected() {
    setup wrong_url
    jq '.upload_url="https://uploads.github.com/repos/owner/other/releases/9/assets{?name,label}"' \
        "$CASE/release.json" > "$CASE/release.next"
    mv "$CASE/release.next" "$CASE/release.json"
    run_release --resume
    [[ $STATUS -eq 7 ]] && ! grep -q '^POST\|^DISPATCH' "$CALLS"
}

staged_manifest() {
    local name sha size rows='[]'
    for name in "$@"; do
        sha=$(_gh_asset_sha256 "$CASE/artifacts/$name") || return 1
        size=$(wc -c < "$CASE/artifacts/$name") || return 1
        rows=$(jq -c --arg name "$name" --arg sha "$sha" --argjson size "$size" \
            '. + [{name:$name,sha256:$sha,size_bytes:$size,target:"",archive_format:"none"}]' <<< "$rows") || return 1
    done
    jq -nc --argjson rows "$rows" '{tool:"tool",version:"v1.2.3",status:"success",artifacts:$rows}' > \
        "$CASE/artifacts/tool-v1.2.3-manifest.json"
}

test_staged_creation_publishes_only_after_private_uploads() {
    setup staged_success
    CREATE_FAIL=false
    run_release --verify-upgrade
    [[ $STATUS -eq 0 ]] && jq -e '.draft==true' "$CASE/create-request.json" >/dev/null &&
        grep -Fxq 'UPLOAD-VISIBILITY payload.bin true' "$CALLS" &&
        [[ $(grep -c '^PUBLISH$' "$CALLS") -eq 1 ]] && grep -Fxq DISPATCH "$CALLS" &&
        grep -Fxq UPGRADE "$CALLS" &&
        grep -Fxq 'DISPATCH-URL https://github.com/owner/repo/releases/tag/v1.2.3' "$CALLS" &&
        jq -e '.details.draft==false and (.details.staging_receipt|length>0) and
            .details.release_url=="https://github.com/owner/repo/releases/tag/v1.2.3"' "$CASE/stdout" >/dev/null &&
        [[ $(stat -c %a "$(jq -r '.details.staging_receipt' "$CASE/stdout")") == 600 ]]
}

# Keep the genuine producer files, checksum generator, creation custody,
# uploads, final observation and dispatch. Only unused API label metadata is
# padded to force a single response beyond Linux's 128 KiB argument limit.
staged_large_inventory_fixture() {
    setup "$1"
    CREATE_FAIL=false API_ASSET_LABEL_SIZE=24000
    printf 'second payload\n' > "$CASE/artifacts/second.bin"
    printf 'third payload\n' > "$CASE/artifacts/third.bin"
    staged_manifest payload.bin second.bin third.bin
}

test_staged_large_inventory_publishes_and_resumes() {
    staged_large_inventory_fixture staged_large_inventory || return 1
    run_release
    [[ $STATUS -eq 0 ]] && grep -Fxq PUBLISH "$CALLS" &&
        jq -e '.status=="success" and .details.draft==false and .details.success==8 and
            .details.verification=="ok" and .details.dispatch.status=="completed"' "$CASE/stdout" >/dev/null || return 1
    gh_api 'repos/owner/repo/releases/9/assets?per_page=100&page=1' > "$CASE/large-page.json" || return 1
    [[ $(wc -c < "$CASE/large-page.json") -gt 131072 ]] || return 1
    local outbox
    outbox=$(jq -r '.details.dispatch.outbox_file' "$CASE/stdout") || return 1
    cp "$outbox" "$CASE/outbox.before" || return 1
    : > "$CALLS"
    run_release --resume
    [[ $STATUS -eq 0 ]] && ! grep -Eq '^CREATE|^POST |^PUBLISH$|^DISPATCH$' "$CALLS" &&
        cmp -s "$outbox" "$CASE/outbox.before" &&
        jq -e '.details.success==8 and .details.draft==false and
            .details.dispatch.status=="completed"' "$CASE/stdout" >/dev/null
}

test_staged_large_inventory_drift_restores_draft() {
    staged_large_inventory_fixture staged_large_inventory_drift || return 1
    PUBLISH_ASSET_DRIFT=true
    run_release
    [[ $STATUS -ne 0 ]] && grep -Fxq PUBLISH "$CALLS" &&
        grep -Fxq RESTORE-DRAFT "$CALLS" && ! grep -Fxq DISPATCH "$CALLS" &&
        jq -e '.draft==true' "$CASE/release.json" >/dev/null &&
        jq -e '.status!="success" and .details.draft==true and
            .details.verification=="incomplete"' "$CASE/stdout" >/dev/null
}

# API observations model 800 already verified assets; each published digest
# names the real fixture payload. This is a GitHub transport fixture, not a
# claim that 800 real artifacts were uploaded. Both a raw API page and the
# canonical inventory/retained outbox exceed the single-argument limit.
large_dispatch_inventory_fixture() {
    setup "$1"
    API_ASSET_LABEL_SIZE=1600
    python3 - "$CASE" <<'PY'
import hashlib, json, pathlib, sys
root = pathlib.Path(sys.argv[1])
data = (root / 'artifacts/payload.bin').read_bytes()
digest = hashlib.sha256(data).hexdigest()
inventory, expected = [], []
for index in range(800):
    name = f'payload-{index:04d}-' + 'component-' * 14 + '.bin'
    inventory.append(dict(id=1000 + index, name=name, size=len(data), state='uploaded', digest='sha256:' + digest))
    expected.append(dict(name=name, size_bytes=len(data), sha256=digest, remote_id=1000 + index))
(root / 'inventory.json').write_text(json.dumps(inventory) + '\n')
(root / 'expected-assets.json').write_text(json.dumps(expected) + '\n')
PY
}

send_large_dispatch_inventory() {
    local expected
    expected=$(cat "$CASE/expected-assets.json") || return 1
    STATUS=0
    _dispatch_send_all tool 1.2.3 v1.2.3 owner/repo "$(printf '%040d' 1)" \
        https://github.com/owner/repo/releases/tag/v1.2.3 release-ready owner/a,owner/b 9 false "$expected" \
        > "$CASE/stdout" 2> "$CASE/stderr" || STATUS=$?
}

test_release_dispatch_large_inventory_recovers_exact_outbox() {
    large_dispatch_inventory_fixture dispatch_large_inventory || return 1
    DISPATCH_MODE=reject
    send_large_dispatch_inventory
    [[ $STATUS -eq 1 && $(wc -l < "$CASE/dispatch-calls.jsonl") -eq 2 ]] || return 1
    local outbox inventory
    outbox=$(jq -r '.outbox_file' "$CASE/stdout") || return 1
    [[ -f "$outbox" && $(wc -c < "$outbox") -gt 131072 ]] || return 1
    jq -e '(.plan.release_binding.assets | length)==800 and
        .deliveries[0].history[-1].outcome=="accepted" and
        .deliveries[1].history[-1].outcome=="rejected"' "$outbox" >/dev/null || return 1
    inventory=$(_dispatch_inventory owner/repo 9) || return 1
    [[ ${#inventory} -gt 131072 ]] || return 1
    gh_api 'repos/owner/repo/releases/9/assets?per_page=100&page=1' > "$CASE/large-page.json" || return 1
    [[ $(wc -c < "$CASE/large-page.json") -gt 131072 ]] || return 1
    # On retry each API page is small, but the accumulated inventory and
    # frozen source binding must still survive through every guard/state write.
    API_ASSET_LABEL_SIZE=0 DISPATCH_MODE=success
    run_dispatch_recovery --outbox "$outbox"
    [[ $STATUS -eq 0 ]] &&
        jq -es 'length==3 and ([.[] | select(.destination=="owner/a")] | length)==1 and
            ([.[] | select(.destination=="owner/b")] | length)==2' "$CASE/dispatch-calls.jsonl" >/dev/null &&
        jq -e '.details.status=="accepted" and (.details.results|length)==2 and
            all(.details.results[]; .outcome=="accepted")' "$CASE/stdout" >/dev/null || return 1
    cp "$outbox" "$CASE/outbox.before" || return 1
    : > "$CALLS"
    INVENTORY_FAIL=true
    run_dispatch_recovery --outbox "$outbox" --status
    [[ $STATUS -eq 0 && ! -s "$CALLS" ]] && cmp -s "$outbox" "$CASE/outbox.before"
}

test_release_dispatch_large_inventory_refuses_late_page_drift() {
    large_dispatch_inventory_fixture dispatch_large_inventory_drift || return 1
    DISPATCH_MODE=reject
    send_large_dispatch_inventory
    [[ $STATUS -eq 1 ]] || return 1
    local outbox filter
    outbox=$(jq -r '.outbox_file' "$CASE/stdout") || return 1
    cp "$outbox" "$CASE/outbox.before" && cp "$CASE/inventory.json" "$CASE/inventory.before" || return 1
    DISPATCH_MODE=success
    for filter in '.[799].digest="sha256:"+("0"*64)' '.[799].id=.[0].id' \
        '.[799].name=.[0].name' '.[799].size+=1' '.[799].state="starter"' '.[0:799]'; do
        jq "$filter" "$CASE/inventory.before" > "$CASE/inventory.json" || return 1
        run_dispatch_recovery --outbox "$outbox"
        [[ $STATUS -eq 7 && $(wc -l < "$CASE/dispatch-calls.jsonl") -eq 2 ]] &&
            jq -e '.status=="error" and .exit_code==7 and .details.status=="incomplete"' "$CASE/stdout" >/dev/null &&
            cmp -s "$outbox" "$CASE/outbox.before" || return 1
    done
    cp "$CASE/inventory.before" "$CASE/inventory.json" || return 1
    API_INVENTORY_FAIL_PAGE=8
    run_dispatch_recovery --outbox "$outbox"
    [[ $STATUS -eq 7 && $(wc -l < "$CASE/dispatch-calls.jsonl") -eq 2 ]] &&
        jq -e '.status=="error" and .exit_code==7 and .details.status=="incomplete"' "$CASE/stdout" >/dev/null &&
        cmp -s "$outbox" "$CASE/outbox.before"
}

test_staged_dry_run_creates_no_custody() {
    setup staged_dry_run
    CREATE_FAIL=false DRY_RUN=true
    staged_manifest payload.bin || return 1
    run_release
    [[ $STATUS -eq 0 && ! -s "$CALLS" && ! -e "$CASE/artifacts/SHA256SUMS" ]] &&
        ! compgen -G "$CASE/state/releases/dsr-publication.*" >/dev/null &&
        jq -e '.status=="dry_run" and .details.dry_run' "$CASE/stdout" >/dev/null
}

test_staged_interrupted_upload_resumes_and_publishes() {
    setup staged_retry
    CREATE_FAIL=false FAIL_NAME=second.bin
    printf 'second payload\n' > "$CASE/artifacts/second.bin"
    run_release
    [[ $STATUS -eq 1 ]] && jq -e '.draft==true' "$CASE/release.json" >/dev/null &&
        jq -e '.details.verification=="incomplete"' "$CASE/stdout" >/dev/null &&
        ! grep -q '^PUBLISH\|^DISPATCH' "$CALLS" || return 1
    FAIL_NAME=""
    : > "$CALLS"
    run_release --resume
    [[ $STATUS -eq 0 ]] && ! grep -q '^CREATE\|^POST payload.bin$' "$CALLS" &&
        grep -Fxq 'POST second.bin' "$CALLS" && grep -Fxq PUBLISH "$CALLS" &&
        jq -e '.details.draft==false and .details.success==2' "$CASE/stdout" >/dev/null
}

test_staged_cancelled_upload_stops_and_requires_explicit_resume() {
    local stop_status intent before committed
    local -a stop_statuses=(2 5 124 125 129 130 131 137 143)
    case "${DSR_TEST_RELEASE_INTERRUPTION_STATUS:-all}" in
        all) ;;
        2|5|124|125|129|130|131|137|143) stop_statuses=("$DSR_TEST_RELEASE_INTERRUPTION_STATUS") ;;
        *) printf 'Unknown upload interruption status selector\n' >&2; return 1 ;;
    esac
    for stop_status in "${stop_statuses[@]}"; do
        printf 'Checking interrupted upload status %s\n' "$stop_status"
        setup "staged_cancel_$stop_status"
        CREATE_FAIL=false UPLOAD_STOP_STATUS="$stop_status"
        # The write may already have committed before its response is stopped.
        # A caller cancellation must never be turned into publication success.
        UPLOAD_STOP_COMMITTED=true
        printf 'second payload\n' > "$CASE/artifacts/second.bin"
        run_release --verify-upgrade
        [[ $STATUS -eq 5 ]] || return 1
        jq -e --argjson rc "$stop_status" '
            .status=="error" and .exit_code==5 and .details.verification=="interrupted" and
            .details.interruption.exit_code==$rc and .details.interruption.stage=="upload" and
            .details.interruption.outcome=="unconfirmed" and .details.draft==true and
            .details.dispatch.status=="skipped"' "$CASE/stdout" >/dev/null || return 1
        [[ $(grep -c '^POST ' "$CALLS") -eq 1 &&
           "$(tail -n 1 "$CALLS")" == "UPLOAD-STOP $stop_status" ]] || return 1
        ! grep -q '^PUBLISH\|^DISPATCH\|^UPGRADE' "$CALLS" || return 1
        jq -e '.draft==true' "$CASE/release.json" >/dev/null || return 1
        intent=$(jq -r '.details.staging_receipt' "$CASE/stdout") || return 1
        [[ -f "$intent" ]] || return 1
        before=$(_gh_asset_sha256 "$intent") || return 1
        committed=$(jq -r '.[0].name // empty' "$CASE/inventory.json") || return 1
        UPLOAD_STOP_STATUS=0
        : > "$CALLS"
        run_release --resume
        [[ $STATUS -eq 0 && "$(_gh_asset_sha256 "$intent")" == "$before" ]] || return 1
        ! grep -q '^CREATE' "$CALLS" && grep -Fxq PUBLISH "$CALLS" || return 1
        [[ -z "$committed" ]] || ! grep -Fxq "POST $committed" "$CALLS" || return 1
    done
}

test_staged_cancelled_alias_upload_stops_remaining_names() {
    setup staged_cancel_alias
    CREATE_FAIL=false UPLOAD_STOP_STATUS=130 UPLOAD_STOP_COMMITTED=true
    cp "$CASE/artifacts/payload.bin" "$CASE/artifacts/tool-1.2.3-linux-amd64.tar.gz" &&
        cp "$CASE/artifacts/payload.bin" "$CASE/artifacts/tool-linux-amd64.tar.gz" &&
        cp "$CASE/artifacts/payload.bin" "$CASE/artifacts/tool-linux-x86_64.tar.gz" &&
        mv "$CASE/artifacts/payload.bin" "$CASE/fixture-payload.bin" || return 1
    staged_manifest tool-linux-amd64.tar.gz tool-1.2.3-linux-amd64.tar.gz tool-linux-x86_64.tar.gz || return 1
    jq '.artifacts |= map(.target="linux/amd64" | .archive_format="tar.gz")' \
        "$CASE/artifacts/tool-v1.2.3-manifest.json" > "$CASE/manifest.next" &&
        mv "$CASE/manifest.next" "$CASE/artifacts/tool-v1.2.3-manifest.json" || return 1
    run_release
    [[ $STATUS -eq 5 && $(grep -c '^POST ' "$CALLS") -eq 1 &&
       "$(tail -n 1 "$CALLS")" == 'UPLOAD-STOP 130' ]] &&
        jq -e '.details.interruption.exit_code==130 and .details.verification=="interrupted"' "$CASE/stdout" >/dev/null &&
        jq -e '.draft==true' "$CASE/release.json" >/dev/null
}

test_staged_cancelled_creation_preserves_uncertain_custody() {
    local stop_status intent
    local -a stop_statuses=(5 124 130)
    case "${DSR_TEST_RELEASE_INTERRUPTION_STATUS:-all}" in
        all) ;;
        5|124|130) stop_statuses=("$DSR_TEST_RELEASE_INTERRUPTION_STATUS") ;;
        *) printf 'Unknown creation interruption status selector\n' >&2; return 1 ;;
    esac
    for stop_status in "${stop_statuses[@]}"; do
        printf 'Checking interrupted creation status %s\n' "$stop_status"
        setup "staged_create_stop_$stop_status"
        CREATE_FAIL=false CREATE_STOP_STATUS="$stop_status"
        run_release
        [[ $STATUS -eq 5 && "$(tail -n 1 "$CALLS")" == "CREATE-STOP $stop_status" ]] || return 1
        ! grep -q '^API\|^POST\|^PUBLISH\|^DISPATCH' "$CALLS" || return 1
        jq -e --argjson rc "$stop_status" '
            .status=="error" and .exit_code==5 and .details.verification=="interrupted" and
            .details.interruption=={stage:"create",exit_code:$rc,outcome:"unconfirmed"}' "$CASE/stdout" >/dev/null || return 1
        intent=$(jq -r '.details.staging_receipt' "$CASE/stdout") || return 1
        [[ -f "$intent" && "${intent%/*}" == "$(jq -r '.details.creation_custody_dir' "$CASE/stdout")" ]] || return 1
        jq -e '.draft==true and .assets==[]' "$CASE/release.json" >/dev/null || return 1
        # A stopped transport's output is not a successful original POST
        # receipt; explicit resume must still refuse to adopt the draft.
        if [[ "$stop_status" == 130 ]]; then
            CREATE_STOP_STATUS=0
            : > "$CALLS"
            run_release --resume
            [[ $STATUS -ne 0 ]] && ! grep -q '^CREATE\|^POST\|^PUBLISH\|^DISPATCH' "$CALLS" || return 1
        fi
    done
}

late_interruption_statuses() {
    case "${DSR_TEST_RELEASE_INTERRUPTION_STATUS:-all}" in
        all) printf '%s\n' 5 124 130 ;;
        5|124|130) printf '%s\n' "$DSR_TEST_RELEASE_INTERRUPTION_STATUS" ;;
        *) printf 'Unknown finalization interruption status selector\n' >&2; return 1 ;;
    esac
}

late_assert_interrupted() {
    local stage="$1" stopped_status="$2" last_draft="$3"
    [[ $STATUS -eq 5 && "$(tail -n 1 "$CALLS")" == "LATE-STOP $stage $stopped_status" ]] || return 1
    ! grep -Eq '^DISPATCH|^UPGRADE' "$CALLS" || return 1
    jq -e --arg stage "$stage" --argjson rc "$stopped_status" --argjson draft "$last_draft" '
        .status=="error" and .exit_code==5 and .details.verification=="interrupted" and
        .details.interruption=={stage:$stage,exit_code:$rc,outcome:"unconfirmed"} and
        .details.draft==$draft and .details.dispatch.status=="skipped" and
        (.details.assets_uploaded|length)>0' "$CASE/stdout" >/dev/null
}

late_capture_custody() {
    LATE_INTENT=$(jq -r '.details.staging_receipt' "$CASE/stdout") || return 1
    local -a responses=("${LATE_INTENT%/*}"/dsr-api-response.????????)
    [[ -f "$LATE_INTENT" && ${#responses[@]} -eq 1 && -f "${responses[0]}" ]] || return 1
    LATE_RESPONSE="${responses[0]}"
    jq -e '.draft==true and .assets==[]' "$LATE_RESPONSE" >/dev/null || return 1
    cp "$LATE_INTENT" "$CASE/late-original-intent.json" &&
        cp "$LATE_RESPONSE" "$CASE/late-original-response.json" || return 1
    LATE_INTENT_INODE=$(stat -c '%d:%i' "$LATE_INTENT") || return 1
    LATE_RESPONSE_INODE=$(stat -c '%d:%i' "$LATE_RESPONSE") || return 1
}

late_assert_custody_unchanged() {
    cmp -s "$LATE_INTENT" "$CASE/late-original-intent.json" &&
        cmp -s "$LATE_RESPONSE" "$CASE/late-original-response.json" &&
        [[ "$(stat -c '%d:%i' "$LATE_INTENT")" == "$LATE_INTENT_INODE" &&
           "$(stat -c '%d:%i' "$LATE_RESPONSE")" == "$LATE_RESPONSE_INODE" ]]
}

late_assert_public_resume() {
    local expected_publish="$1"
    [[ $STATUS -eq 0 ]] && ! grep -Eq '^CREATE|^POST |^RESTORE-DRAFT' "$CALLS" || return 1
    if [[ "$expected_publish" == true ]]; then
        [[ $(grep -c '^PUBLISH$' "$CALLS") -eq 1 ]] || return 1
    else
        ! grep -q '^PUBLISH$' "$CALLS" || return 1
    fi
    grep -Fxq DISPATCH "$CALLS" && grep -Fxq UPGRADE "$CALLS" &&
        jq -e '.details.draft==false and .details.verification=="ok" and
            .details.dispatch.status=="completed"' "$CASE/stdout" >/dev/null &&
        jq -e '.draft==false' "$CASE/release.json" >/dev/null && late_assert_custody_unchanged
}

test_staged_interrupted_publish_preserves_uncertainty_and_resumes() {
    local stop_status committed statuses
    statuses=$(late_interruption_statuses) || return 1
    while IFS= read -r stop_status; do
        for committed in false true; do
            setup "publish_stop_${stop_status}_${committed}"
            CREATE_FAIL=false PUBLISH_STOP_STATUS="$stop_status" PUBLISH_STOP_COMMITTED="$committed"
            run_release --verify-upgrade
            late_assert_interrupted publish "$stop_status" true || return 1
            [[ $(grep -c '^PUBLISH$' "$CALLS") -eq 1 ]] && ! grep -q '^RESTORE-DRAFT' "$CALLS" || return 1
            jq -e --argjson committed "$committed" '.draft==($committed|not)' "$CASE/release.json" >/dev/null || return 1
            late_capture_custody || return 1
            PUBLISH_STOP_STATUS=0
            : > "$CALLS"
            run_release --resume --verify-upgrade
            late_assert_public_resume "$([[ "$committed" == true ]] && echo false || echo true)" || return 1
        done
    done <<< "$statuses"
}

test_staged_interrupted_final_verification_stops_and_resumes() {
    local phase last_draft expected_publish
    for phase in metadata inventory download source public-metadata public-inventory; do
        if [[ "$phase" == source ]]; then
            manifest_source_setup "verify_stop_$phase" || return 1
            LATE_EXPECT_UPLOADS=4
        else
            setup "verify_stop_$phase"
            CREATE_FAIL=false
        fi
        LATE_STOP_PHASE="$phase" LATE_STOP_STATUS=130
        [[ "$phase" != download ]] || LATE_DIGESTLESS=true
        run_release --verify-upgrade
        last_draft=true expected_publish=true
        if [[ "$phase" == public-* ]]; then expected_publish=false; fi
        # A successful metadata GET precedes the stopped public inventory
        # read; retain that visibility without accepting publication success.
        [[ "$phase" != public-inventory ]] || last_draft=false
        late_assert_interrupted verification 130 "$last_draft" || return 1
        ! grep -q '^RESTORE-DRAFT' "$CALLS" || return 1
        if [[ "$phase" != public-* ]]; then ! grep -q '^PUBLISH$' "$CALLS" || return 1; fi
        late_capture_custody || return 1
        LATE_STOP_STATUS=0
        : > "$CALLS"
        run_release --resume --verify-upgrade
        late_assert_public_resume "$expected_publish" || return 1
    done
}

test_existing_public_release_interrupted_recheck_stops() {
    setup existing_verify_stop
    printf 'second payload\n' > "$CASE/artifacts/second.bin"
    LATE_EXPECT_UPLOADS=2 LATE_STOP_PHASE=existing-recheck LATE_STOP_STATUS=130
    run_release --verify-upgrade
    late_assert_interrupted verification 130 false || return 1
    jq -e '.details.staging_receipt==null and .details.success==2' "$CASE/stdout" >/dev/null || return 1
    LATE_STOP_STATUS=0
    : > "$CALLS"
    run_release --resume --verify-upgrade
    [[ $STATUS -eq 0 ]] && ! grep -Eq '^CREATE|^POST |^PUBLISH|^RESTORE-DRAFT' "$CALLS" &&
        grep -Fxq DISPATCH "$CALLS" && grep -Fxq UPGRADE "$CALLS"
}

test_staged_interrupted_restore_preserves_last_visibility_and_resumes() {
    local stop_status committed statuses
    statuses=$(late_interruption_statuses) || return 1
    while IFS= read -r stop_status; do
        for committed in false true; do
            setup "restore_stop_${stop_status}_${committed}"
            CREATE_FAIL=false PUBLIC_VERIFY_UNAVAILABLE=true
            RESTORE_STOP_STATUS="$stop_status" RESTORE_STOP_COMMITTED="$committed"
            run_release --verify-upgrade
            late_assert_interrupted restore "$stop_status" false || return 1
            [[ $(grep -c '^RESTORE-DRAFT$' "$CALLS") -eq 1 ]] || return 1
            jq -e --argjson committed "$committed" '.draft==$committed' "$CASE/release.json" >/dev/null || return 1
            late_capture_custody || return 1
            RESTORE_STOP_STATUS=0 PUBLIC_VERIFY_UNAVAILABLE=false
            : > "$CALLS"
            run_release --resume --verify-upgrade
            late_assert_public_resume "$committed" || return 1
        done
    done <<< "$statuses"

    setup restore_read_stop
    CREATE_FAIL=false PUBLIC_VERIFY_UNAVAILABLE=true LATE_STOP_PHASE=restore-read LATE_STOP_STATUS=130
    run_release --verify-upgrade
    late_assert_interrupted restore 130 true || return 1
    ! grep -q '^RESTORE-DRAFT' "$CALLS" || return 1
    late_capture_custody || return 1
    LATE_STOP_STATUS=0 PUBLIC_VERIFY_UNAVAILABLE=false
    : > "$CALLS"
    run_release --resume --verify-upgrade
    late_assert_public_resume false
}

test_promotion_interrupted_publish_preserves_explicit_intent() {
    local committed
    for committed in false true; do
        promotion_setup "promotion_stop_$committed" || return 1
        PUBLISH_STOP_STATUS=130 PUBLISH_STOP_COMMITTED="$committed"
        run_release --resume --publish-draft --verify-upgrade
        late_assert_interrupted publish 130 true && promotion_custody_unchanged || return 1
        PUBLISH_STOP_STATUS=0
        : > "$CALLS"
        run_release --resume --verify-upgrade
        [[ $STATUS -eq 0 ]] && ! grep -Eq '^CREATE|^POST |^PUBLISH|^RESTORE-DRAFT' "$CALLS" &&
            promotion_custody_unchanged || return 1
        if [[ "$committed" == false ]]; then
            jq -e '.details.draft==true' "$CASE/stdout" >/dev/null &&
                ! grep -Eq '^DISPATCH|^UPGRADE' "$CALLS" || return 1
            : > "$CALLS"
            run_release --resume --publish-draft --verify-upgrade
            [[ $STATUS -eq 0 && $(grep -c '^PUBLISH$' "$CALLS") -eq 1 ]] &&
                ! grep -Eq '^CREATE|^POST |^RESTORE-DRAFT' "$CALLS" || return 1
        fi
        jq -e '.details.draft==false' "$CASE/stdout" >/dev/null &&
            grep -Fxq DISPATCH "$CALLS" && promotion_custody_unchanged || return 1
    done
}

test_sidecar_admission_precedes_draft_creation() {
    local name options
    for name in retired.bin.minisig retired.bin.sha256; do
        sbom_setup "sidecar_admission_$name" || return 1
        printf 'retained evidence\n' > "$CASE/artifacts/$name"
        for options in preview fresh resume; do
            case "$options" in
                preview) DRY_RUN=true; run_release ;;
                fresh) DRY_RUN=false; run_release --sbom ;;
                resume) run_release --resume ;;
            esac
            [[ $STATUS == 4 && ! -e "$CASE/artifacts/SHA256SUMS" &&
               ! -e "$CASE/artifacts/payload.bin.sha256" && ! -s "$SBOM_TEST_LOG" &&
               ! -e "$CASE/artifacts/sbom-plan.spdx.json" ]] &&
                grep -Fq "Release sidecar is not bound to the build manifest: $name" "$CASE/stderr" &&
                ! grep -Eq '^CREATE|^POST |^PUBLISH|^DISPATCH' "$CALLS" || return 1
        done
        # Restore a valid inventory and prove that this same release can succeed.
        mv "$CASE/artifacts/$name" "$CASE/$name" || return 1
        run_release
        [[ $STATUS == 0 ]] && grep -Fxq PUBLISH "$CALLS" || return 1
    done
}

test_dry_run_refuses_orphan_checksum_signature() {
    setup preview_orphan_checksum
    staged_manifest payload.bin || return 1
    printf 'retained signature\n' > "$CASE/artifacts/SHA256SUMS.minisig"
    DRY_RUN=true
    run_release
    [[ $STATUS == 4 && ! -e "$CASE/artifacts/SHA256SUMS" &&
       ! -e "$CASE/artifacts/payload.bin.sha256" && ! -s "$CALLS" ]] &&
        grep -Fq 'orphan signature: SHA256SUMS.minisig' "$CASE/stderr" &&
        grep -Fxq 'retained signature' "$CASE/artifacts/SHA256SUMS.minisig"
}

test_staged_separate_manifest_publishes_and_resumes() {
    setup staged_separate_manifest
    CREATE_FAIL=false
    local name=tool-v1.2.3-manifest.json selected="$CASE/state/artifacts" remote_id
    staged_manifest payload.bin || return 1
    mkdir -p "$selected" || return 1
    mv "$CASE/artifacts/$name" "$selected/$name" || return 1
    printf '{"artifacts":[]}\n' > "$selected/unrelated-build-manifest.json"
    run_release
    [[ $STATUS == 0 ]] && grep -Fxq PUBLISH "$CALLS" || return 1
    remote_id=$(jq -er --arg name "$name" '.[] | select(.name==$name) | .id' "$CASE/inventory.json") || return 1
    cmp -s "$selected/$name" "$CASE/remote/$remote_id" &&
        jq -e 'map(.name)|sort == ["SHA256SUMS","payload.bin","payload.bin.sha256","tool-v1.2.3-manifest.json"]' "$CASE/inventory.json" >/dev/null || return 1
    : > "$CALLS"
    run_release --resume
    [[ $STATUS == 0 && ! -e "$CASE/artifacts/$name" ]] &&
        ! grep -Eq '^CREATE|^POST |^PUBLISH' "$CALLS"
}

test_separate_manifest_preserves_adjacent_and_source_checks() {
    setup separate_manifest_conflicts
    local name=tool-v1.2.3-manifest.json selected="$CASE/state/artifacts" pin status
    local url='https://uploads.github.com/repos/owner/repo/releases/9/assets{?name,label}'
    staged_manifest payload.bin || return 1
    mkdir -p "$selected" || return 1
    mv "$CASE/artifacts/$name" "$selected/$name" || return 1
    pin=$(_gh_asset_sha256 "$selected/$name") || return 1
    cp "$CASE/artifacts/payload.bin" "$CASE/other.bin" || return 1
    status=0
    gh_upload_asset_named "$url" "$CASE/other.bin" payload.bin application/octet-stream \
        "$selected/$name" "$CASE/artifacts" "$pin" > "$CASE/rejected" || status=$?
    [[ $status == 4 && ! -s "$CASE/rejected" && ! -s "$CALLS" ]] || return 1
    status=0
    gh_upload_asset_named "$url" "$selected/$name" renamed-manifest.json application/json \
        "$selected/$name" "$CASE/artifacts" "$pin" > "$CASE/rejected" || status=$?
    [[ $status == 4 && ! -s "$CASE/rejected" && ! -s "$CALLS" ]] || return 1
    # A same-named manifest in the payload root can have a valid inventory
    # and different source metadata. Only the frozen state file may supply
    # the public manifest name, even if an adjacent snapshot also admits it.
    jq '.run_id="different-build"' "$selected/$name" > "$CASE/artifacts/$name" || return 1
    status=0
    gh_upload_asset "$url" "$CASE/artifacts/$name" application/json \
        "$selected/$name" "$CASE/artifacts" "$pin" > "$CASE/rejected" || status=$?
    [[ $status == 4 && ! -s "$CASE/rejected" && ! -s "$CALLS" ]] || return 1
    mv "$CASE/artifacts/$name" "$CASE/other-build.json" || return 1
    printf '{"artifacts":[]}\n' > "$CASE/artifacts/conflicting-manifest.json"
    status=0
    gh_upload_asset "$url" "$selected/$name" application/json \
        "$selected/$name" "$CASE/artifacts" "$pin" > "$CASE/rejected" || status=$?
    [[ $status == 4 && ! -s "$CASE/rejected" && ! -s "$CALLS" ]]
}

test_staged_separate_manifest_drift_blocks_upload_completion() {
    setup staged_separate_manifest_drift
    CREATE_FAIL=false
    local name=tool-v1.2.3-manifest.json selected="$CASE/state/artifacts"
    staged_manifest payload.bin || return 1
    mkdir -p "$selected" || return 1
    mv "$CASE/artifacts/$name" "$selected/$name" || return 1
    cp "$selected/$name" "$CASE/original-manifest" || return 1
    # Inject a harmless JSON whitespace change after the first actual POST.
    # The receipt must still bind the exact manifest bytes admitted up front.
    local DRIFT_MANIFEST_AFTER_UPLOAD="$selected/$name"
    run_release
    [[ $STATUS != 0 && $(grep -c '^POST ' "$CALLS") == 1 ]] &&
        ! grep -Eq '^PUBLISH|^DISPATCH' "$CALLS" &&
        jq -e '.draft==true' "$CASE/release.json" >/dev/null || return 1
    DRIFT_MANIFEST_AFTER_UPLOAD=''
    cp "$CASE/original-manifest" "$selected/$name" || return 1
    : > "$CALLS"
    run_release --resume
    [[ $STATUS == 0 ]] && grep -Fxq PUBLISH "$CALLS" && ! grep -q '^CREATE ' "$CALLS"
}

test_staged_generated_checksums_remain_bound_across_retry() {
    setup staged_checksums
    CREATE_FAIL=false FAIL_NAME=payload.bin
    staged_manifest payload.bin || return 1
    run_release
    [[ $STATUS -eq 1 ]] || return 1
    local intent before
    intent=$(jq -r '.details.staging_receipt' "$CASE/stdout") || return 1
    before=$(_gh_asset_sha256 "$intent") || return 1
    FAIL_NAME=""
    : > "$CALLS"
    run_release --resume
    [[ $STATUS -eq 0 && "$(_gh_asset_sha256 "$intent")" == "$before" ]] &&
        [[ $(grep -c '^POST ' "$CALLS") -eq 1 ]] && grep -Fxq 'POST payload.bin' "$CALLS" &&
        jq -e '.assets | map(.name) == ["SHA256SUMS","payload.bin","payload.bin.sha256","tool-v1.2.3-manifest.json"]' "$intent" >/dev/null
}

test_staged_manifest_aliases_are_all_verified() {
    setup staged_aliases
    CREATE_FAIL=false
    cp "$CASE/artifacts/payload.bin" "$CASE/artifacts/tool-1.2.3-linux-amd64.tar.gz" &&
        cp "$CASE/artifacts/payload.bin" "$CASE/artifacts/tool-linux-amd64.tar.gz" &&
        cp "$CASE/artifacts/payload.bin" "$CASE/artifacts/tool-linux-x86_64.tar.gz" &&
        mv "$CASE/artifacts/payload.bin" "$CASE/fixture-payload.bin" || return 1
    staged_manifest tool-linux-amd64.tar.gz tool-1.2.3-linux-amd64.tar.gz tool-linux-x86_64.tar.gz || return 1
    jq '.artifacts |= map(.target="linux/amd64" | .archive_format="tar.gz")' \
        "$CASE/artifacts/tool-v1.2.3-manifest.json" > "$CASE/manifest.next" &&
        mv "$CASE/manifest.next" "$CASE/artifacts/tool-v1.2.3-manifest.json" || return 1
    run_release
    [[ $STATUS -eq 0 ]] && grep -Fxq PUBLISH "$CALLS" &&
        jq -e '.details.success==8 and .details.draft==false' "$CASE/stdout" >/dev/null &&
        [[ $(grep -c '^POST tool-linux-x86_64.tar.gz$' "$CALLS") -eq 1 ]]
}

test_staged_explicit_draft_stays_private_on_resume() {
    setup staged_explicit_draft
    CREATE_FAIL=false
    run_release --draft
    [[ $STATUS -eq 0 ]] && ! grep -q '^PUBLISH\|^DISPATCH' "$CALLS" || return 1
    : > "$CALLS"
    run_release --resume --verify-upgrade
    [[ $STATUS -eq 0 ]] && ! grep -q '^PUBLISH\|^DISPATCH\|^UPGRADE\|^CREATE\|^POST ' "$CALLS" &&
        jq -e '.details.draft==true' "$CASE/stdout" >/dev/null
}

promotion_setup() {
    setup "$1"
    CREATE_FAIL=false
    [[ "${2:-}" != manifest ]] || staged_manifest payload.bin || return 1
    run_release --draft
    [[ $STATUS -eq 0 ]] && jq -e '.draft==true' "$CASE/release.json" >/dev/null || return 1
    PROMOTION_INTENT=$(jq -r '.details.staging_receipt' "$CASE/stdout") || return 1
    local -a responses=("${PROMOTION_INTENT%/*}"/dsr-api-response.????????)
    [[ ${#responses[@]} -eq 1 ]] || return 1
    PROMOTION_RESPONSE="${responses[0]}"
    cp "$PROMOTION_INTENT" "$CASE/original-intent.json" &&
        cp "$PROMOTION_RESPONSE" "$CASE/original-response.json" || return 1
    PROMOTION_INTENT_INODE=$(stat -c '%d:%i' "$PROMOTION_INTENT") || return 1
    PROMOTION_RESPONSE_INODE=$(stat -c '%d:%i' "$PROMOTION_RESPONSE") || return 1
    : > "$CALLS"
}

promotion_custody_unchanged() {
    cmp -s "$PROMOTION_INTENT" "$CASE/original-intent.json" &&
        cmp -s "$PROMOTION_RESPONSE" "$CASE/original-response.json" &&
        [[ "$(stat -c '%d:%i' "$PROMOTION_INTENT")" == "$PROMOTION_INTENT_INODE" &&
           "$(stat -c '%d:%i' "$PROMOTION_RESPONSE")" == "$PROMOTION_RESPONSE_INODE" ]] &&
        jq -e '.publish==false' "$PROMOTION_INTENT" >/dev/null
}

test_promotion_requires_resume_and_refuses_draft_flag() {
    setup promotion_invalid_options
    run_release --publish-draft
    [[ $STATUS -eq 4 && ! -s "$CALLS" ]] && grep -q 'requires --resume' "$CASE/stderr" || return 1
    run_release --resume --publish-draft --draft
    [[ $STATUS -eq 4 && ! -s "$CALLS" ]] && grep -q 'combined with --draft' "$CASE/stderr"
}

test_promotion_keeps_strict_finalization_separate() {
    setup promotion_strict
    STRICT_CONTRACT='{}'
    run_release --resume --publish-draft
    [[ $STATUS -eq 4 && ! -s "$CALLS" ]] && grep -q "dsr release finalize" "$CASE/stderr"
}

test_promotion_requires_original_creation_custody() {
    setup promotion_unowned
    jq '.draft=true' "$CASE/release.json" > "$CASE/release.next" &&
        mv "$CASE/release.next" "$CASE/release.json" || return 1
    run_release --resume --publish-draft
    [[ $STATUS -eq 7 ]] && ! grep -q '^CREATE\|^POST \|^PUBLISH\|^RESTORE-DRAFT\|^DISPATCH' "$CALLS" &&
        grep -q 'original private creation custody' "$CASE/stderr" &&
        jq -e '.draft==true' "$CASE/release.json" >/dev/null
}

test_promotion_verifies_complete_draft_and_preserves_original_custody() {
    promotion_setup promotion_complete manifest || return 1
    jq 'map(.digest=null)' "$CASE/inventory.json" > "$CASE/inventory.next" &&
        mv "$CASE/inventory.next" "$CASE/inventory.json" || return 1
    run_release --resume --publish-draft --verify-upgrade
    [[ $STATUS -eq 0 && $(grep -c '^PUBLISH$' "$CALLS") -eq 1 ]] &&
        ! grep -q '^CREATE\|^POST \|^RESTORE-DRAFT' "$CALLS" &&
        grep -q '^DOWNLOAD ' "$CALLS" && grep -Fxq DISPATCH "$CALLS" && grep -Fxq UPGRADE "$CALLS" &&
        jq -e '.details.draft==false and .details.promotion_requested and .details.success==4 and
            .details.verification=="ok"' "$CASE/stdout" >/dev/null && promotion_custody_unchanged
}

test_promotion_finishes_only_missing_assets() {
    setup promotion_incomplete
    CREATE_FAIL=false FAIL_NAME=second.bin
    printf 'second payload\n' > "$CASE/artifacts/second.bin"
    run_release --draft
    [[ $STATUS -eq 1 ]] && jq -e '.draft==true' "$CASE/release.json" >/dev/null || return 1
    FAIL_NAME=""
    : > "$CALLS"
    run_release --resume --publish-draft
    [[ $STATUS -eq 0 && $(grep -c '^POST ' "$CALLS") -eq 1 && $(grep -c '^PUBLISH$' "$CALLS") -eq 1 ]] &&
        grep -Fxq 'POST second.bin' "$CALLS" && ! grep -q '^CREATE' "$CALLS" &&
        jq -e '.details.draft==false and .details.success==2' "$CASE/stdout" >/dev/null
}

test_promotion_lost_response_reconciles_and_repeats_without_mutation() {
    promotion_setup promotion_lost_response || return 1
    LOST_PUBLISH_RESPONSE=true
    run_release --resume --publish-draft
    [[ $STATUS -eq 0 && $(grep -c '^PUBLISH$' "$CALLS") -eq 1 ]] &&
        ! grep -q '^CREATE\|^POST \|^RESTORE-DRAFT' "$CALLS" && promotion_custody_unchanged || return 1
    : > "$CALLS"
    run_release --resume --publish-draft
    [[ $STATUS -eq 0 ]] && ! grep -q '^CREATE\|^POST \|^PUBLISH\|^RESTORE-DRAFT\|^DISPATCH' "$CALLS" &&
        jq -e '.details.draft==false and .details.promotion_requested' "$CASE/stdout" >/dev/null &&
        promotion_custody_unchanged
}

test_promotion_failure_needs_explicit_retry_and_keeps_original_intent() {
    promotion_setup promotion_retry || return 1
    PUBLISH_FAIL=true
    run_release --resume --publish-draft
    [[ $STATUS -eq 1 && $(grep -c '^PUBLISH$' "$CALLS") -eq 1 ]] &&
        ! grep -q '^DISPATCH' "$CALLS" && promotion_custody_unchanged || return 1
    PUBLISH_FAIL=false
    : > "$CALLS"
    run_release --resume
    [[ $STATUS -eq 0 ]] && ! grep -q '^CREATE\|^POST \|^PUBLISH\|^DISPATCH' "$CALLS" &&
        jq -e '.details.draft==true and (.details.promotion_requested|not)' "$CASE/stdout" >/dev/null || return 1
    : > "$CALLS"
    run_release --resume --publish-draft
    [[ $STATUS -eq 0 && $(grep -c '^PUBLISH$' "$CALLS") -eq 1 ]] &&
        ! grep -q '^CREATE\|^POST ' "$CALLS" && promotion_custody_unchanged
}

test_promotion_rejects_digestless_remote_byte_drift() {
    promotion_setup promotion_changed_remote || return 1
    jq 'map(.digest=null)' "$CASE/inventory.json" > "$CASE/inventory.next" &&
        mv "$CASE/inventory.next" "$CASE/inventory.json" || return 1
    # The mock remote copied the frozen upload's read-only mode. Make only
    # these remote fixture bytes writable before injecting the intended drift.
    chmod u+w "$CASE/remote/100" || return 1
    printf 'fake payload\n' > "$CASE/remote/100" || return 1
    run_release --resume --publish-draft
    [[ $STATUS -eq 1 ]] && grep -q '^DOWNLOAD ' "$CALLS" &&
        ! grep -q '^CREATE\|^POST \|^PUBLISH\|^DISPATCH' "$CALLS" &&
        jq -e '.draft==true' "$CASE/release.json" >/dev/null && promotion_custody_unchanged
}

test_promotion_refuses_unexpected_remote_assets() {
    promotion_setup promotion_extra_asset || return 1
    remote_put unexpected.bin "$CASE/artifacts/payload.bin" || return 1
    run_release --resume --publish-draft
    [[ $STATUS -eq 1 ]] && ! grep -q '^CREATE\|^POST \|^PUBLISH\|^DISPATCH' "$CALLS" &&
        jq -e '.draft==true' "$CASE/release.json" >/dev/null && promotion_custody_unchanged
}

test_promotion_refuses_changed_id_nonce_and_metadata() {
    local mutation field
    for field in id nonce notes; do
        promotion_setup "promotion_changed_$field" || return 1
        case "$field" in
            id) mutation='.id=10 | .upload_url="https://uploads.github.com/repos/owner/repo/releases/10/assets{?name,label}"' ;;
            nonce) mutation='.body |= sub("dsr-publication-nonce:[0-9a-f]+";"dsr-publication-nonce:"+("f"*64))' ;;
            notes) mutation='.body="Changed release notes\n\n<!-- dsr-publication-nonce:"+("0"*63)+"1 -->"' ;;
        esac
        jq "$mutation" "$CASE/release.json" > "$CASE/release.next" &&
            mv "$CASE/release.next" "$CASE/release.json" || return 1
        run_release --resume --publish-draft
        [[ $STATUS -eq 7 ]] && ! grep -q '^CREATE\|^POST \|^PUBLISH\|^RESTORE-DRAFT\|^DISPATCH' "$CALLS" &&
            promotion_custody_unchanged || return 1
    done
}

test_promotion_refuses_changed_local_inputs_or_missing_response() {
    promotion_setup promotion_changed_local || return 1
    printf 'different payload\n' > "$CASE/artifacts/payload.bin"
    run_release --resume --publish-draft
    [[ $STATUS -eq 7 ]] && ! grep -q '^CREATE\|^POST \|^PUBLISH\|^DISPATCH' "$CALLS" &&
        promotion_custody_unchanged || return 1
    promotion_setup promotion_lost_custody || return 1
    mv "$PROMOTION_RESPONSE" "$CASE/retained-but-unavailable-response" || return 1
    run_release --resume --publish-draft
    [[ $STATUS -eq 7 ]] && ! grep -q '^CREATE\|^POST \|^PUBLISH\|^DISPATCH' "$CALLS" &&
        jq -e '.draft==true' "$CASE/release.json" >/dev/null
}

test_promotion_rechecks_pinned_tag_before_publication() {
    setup promotion_moved_tag
    CREATE_FAIL=false
    git init -q "$CASE/checkout" &&
        git -C "$CASE/checkout" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m tagged &&
        git -C "$CASE/checkout" tag v1.2.3 || return 1
    STAGED_SOURCE_SHA=$(git -C "$CASE/checkout" rev-parse HEAD) || return 1
    act_get_local_path() { printf '%s\n' "$CASE/checkout"; }
    git_ops_tag_exists() { git -C "$1" rev-parse -q --verify "refs/tags/$2" >/dev/null; }
    git_ops_tag_sha() { git -C "$1" rev-parse --verify "$2^{commit}"; }
    run_release --draft
    [[ $STATUS -eq 0 ]] || return 1
    STAGED_REMOTE_MODE=moved
    : > "$CALLS"
    run_release --resume --publish-draft
    [[ $STATUS -eq 7 ]] && ! grep -q '^CREATE\|^POST \|^PUBLISH\|^DISPATCH' "$CALLS" &&
        jq -e '.draft==true' "$CASE/release.json" >/dev/null
}

test_promotion_restores_owned_draft_after_failed_public_verification() {
    promotion_setup promotion_postpublish_drift || return 1
    PUBLISH_ASSET_DRIFT=true
    run_release --resume --publish-draft
    [[ $STATUS -eq 1 ]] && grep -Fxq PUBLISH "$CALLS" && grep -Fxq RESTORE-DRAFT "$CALLS" &&
        ! grep -q '^DISPATCH' "$CALLS" && jq -e '.draft==true' "$CASE/release.json" >/dev/null &&
        promotion_custody_unchanged
}

test_promotion_dry_run_has_no_network_or_state_changes() {
    promotion_setup promotion_dry_run manifest || return 1
    DRY_RUN=true
    run_release --resume --publish-draft
    [[ $STATUS -eq 0 && ! -s "$CALLS" ]] &&
        jq -e '.status=="dry_run" and .details.promotion_requested' "$CASE/stdout" >/dev/null &&
        jq -e '.draft==true' "$CASE/release.json" >/dev/null && promotion_custody_unchanged
}

staged_publish_explicit_draft() {
    setup "$1"
    CREATE_FAIL=false
    run_release --draft
    [[ $STATUS -eq 0 ]] || return 1
    jq '.draft=false | .html_url="https://github.com/owner/repo/releases/tag/v1.2.3"' \
        "$CASE/release.json" > "$CASE/release.next" &&
        mv "$CASE/release.next" "$CASE/release.json" || return 1
    : > "$CALLS"
}

test_staged_explicit_draft_published_manually_resumes() {
    staged_publish_explicit_draft staged_manual_public || return 1
    run_release --resume --verify-upgrade
    [[ $STATUS -eq 0 ]] && ! grep -q '^CREATE\|^POST \|^PUBLISH\|^RESTORE-DRAFT' "$CALLS" &&
        grep -Fxq DISPATCH "$CALLS" && grep -Fxq UPGRADE "$CALLS" &&
        jq -e '.details.draft==false and .details.release_url=="https://github.com/owner/repo/releases/tag/v1.2.3"' \
            "$CASE/stdout" >/dev/null
}

test_staged_manual_publication_drift_is_not_redrafted() {
    staged_publish_explicit_draft staged_manual_public_drift || return 1
    jq 'map(.digest="sha256:"+("0"*64))' "$CASE/inventory.json" > "$CASE/inventory.next" &&
        mv "$CASE/inventory.next" "$CASE/inventory.json" || return 1
    run_release --resume
    [[ $STATUS -eq 1 ]] && ! grep -q '^CREATE\|^POST \|^PUBLISH\|^RESTORE-DRAFT\|^DISPATCH' "$CALLS" &&
        jq -e '.draft==false' "$CASE/release.json" >/dev/null
}

test_promotion_never_redrafts_release_public_on_entry() {
    staged_publish_explicit_draft promotion_existing_public || return 1
    jq 'map(.digest="sha256:"+("0"*64))' "$CASE/inventory.json" > "$CASE/inventory.next" &&
        mv "$CASE/inventory.next" "$CASE/inventory.json" || return 1
    run_release --resume --publish-draft
    [[ $STATUS -eq 1 ]] && ! grep -q '^CREATE\|^POST \|^PUBLISH\|^RESTORE-DRAFT\|^DISPATCH' "$CALLS" &&
        jq -e '.draft==false' "$CASE/release.json" >/dev/null || return 1
    setup promotion_existing_public_intent
    CREATE_FAIL=false
    run_release
    [[ $STATUS -eq 0 ]] || return 1
    jq 'map(.digest="sha256:"+("0"*64))' "$CASE/inventory.json" > "$CASE/inventory.next" &&
        mv "$CASE/inventory.next" "$CASE/inventory.json" || return 1
    : > "$CALLS"
    run_release --resume --publish-draft
    [[ $STATUS -eq 1 ]] && ! grep -q '^CREATE\|^POST \|^PUBLISH\|^RESTORE-DRAFT\|^DISPATCH' "$CALLS" &&
        jq -e '.draft==false' "$CASE/release.json" >/dev/null
}

test_staged_manual_publication_rejects_draft_request() {
    staged_publish_explicit_draft staged_manual_public_draft_request || return 1
    run_release --resume --draft
    [[ $STATUS -eq 7 ]] && ! grep -q '^CREATE\|^POST \|^PUBLISH\|^RESTORE-DRAFT\|^DISPATCH' "$CALLS" &&
        jq -e '.draft==false' "$CASE/release.json" >/dev/null
}

test_staged_lost_publish_response_requires_public_proof() {
    setup staged_lost_publish
    CREATE_FAIL=false LOST_PUBLISH_RESPONSE=true
    run_release
    [[ $STATUS -eq 0 ]] && [[ $(grep -c '^PUBLISH$' "$CALLS") -eq 1 ]] &&
        [[ $(grep -c '^DISPATCH$' "$CALLS") -eq 1 ]] && ! grep -q '^RESTORE-DRAFT' "$CALLS" &&
        grep -Fxq 'DISPATCH-URL https://github.com/owner/repo/releases/tag/v1.2.3' "$CALLS" &&
        jq -e '.details.draft==false and .details.release_url=="https://github.com/owner/repo/releases/tag/v1.2.3"' \
            "$CASE/stdout" >/dev/null
}

test_staged_failed_publish_retries_without_reupload() {
    setup staged_publish_retry
    CREATE_FAIL=false PUBLISH_FAIL=true
    run_release
    [[ $STATUS -eq 1 ]] && jq -e '.draft==true' "$CASE/release.json" >/dev/null &&
        ! grep -q '^DISPATCH' "$CALLS" || return 1
    PUBLISH_FAIL=false
    : > "$CALLS"
    run_release --resume
    [[ $STATUS -eq 0 ]] && ! grep -q '^CREATE\|^POST ' "$CALLS" && grep -Fxq PUBLISH "$CALLS"
}

test_staged_already_public_retry_verifies_original_plan() {
    setup staged_public_retry
    CREATE_FAIL=false PUBLISH_FAIL=true
    run_release
    [[ $STATUS -eq 1 ]] || return 1
    # Model a PATCH committed just before the old controller stopped.
    jq '.draft=false | .html_url="https://github.com/owner/repo/releases/tag/v1.2.3"' \
        "$CASE/release.json" > "$CASE/release.next" &&
        mv "$CASE/release.next" "$CASE/release.json" || return 1
    PUBLISH_FAIL=false
    : > "$CALLS"
    run_release --resume
    [[ $STATUS -eq 0 ]] && ! grep -q '^CREATE\|^POST \|^PUBLISH\|^RESTORE-DRAFT' "$CALLS" &&
        grep -Fxq 'DISPATCH-URL https://github.com/owner/repo/releases/tag/v1.2.3' "$CALLS" &&
        jq -e '.details.staging_receipt!=null and .details.release_url=="https://github.com/owner/repo/releases/tag/v1.2.3"' \
            "$CASE/stdout" >/dev/null
}

test_staged_already_public_retry_refuses_extra_asset() {
    setup staged_public_extra
    CREATE_FAIL=false PUBLISH_FAIL=true
    run_release
    [[ $STATUS -eq 1 ]] || return 1
    jq '.draft=false | .html_url="https://github.com/owner/repo/releases/tag/v1.2.3"' \
        "$CASE/release.json" > "$CASE/release.next" &&
        mv "$CASE/release.next" "$CASE/release.json" || return 1
    remote_put unexpected.bin "$CASE/artifacts/payload.bin" || return 1
    PUBLISH_FAIL=false
    : > "$CALLS"
    run_release --resume
    [[ $STATUS -eq 1 ]] && ! grep -q '^PUBLISH\|^DISPATCH' "$CALLS" &&
        grep -Fxq RESTORE-DRAFT "$CALLS" && jq -e '.draft==true' "$CASE/release.json" >/dev/null
}

test_staged_extra_asset_blocks_first_publication() {
    setup staged_extra
    CREATE_FAIL=false EXTRA_ASSET=true
    run_release
    [[ $STATUS -eq 1 ]] && ! grep -q '^PUBLISH\|^DISPATCH' "$CALLS" &&
        jq -e '.draft==true' "$CASE/release.json" >/dev/null
}

test_staged_missing_selected_sidecar_blocks_publication() {
    setup staged_missing_sidecar
    CREATE_FAIL=false DROP_SIDECAR=payload.bin.sbom.json
    staged_manifest payload.bin || return 1
    printf '{"name":"payload"}\n' > "$CASE/artifacts/payload.bin.sbom.json"
    run_release
    [[ $STATUS -eq 1 ]] && ! grep -q '^PUBLISH\|^DISPATCH' "$CALLS" &&
        jq -e '.draft==true' "$CASE/release.json" >/dev/null
}

test_staged_changed_notes_are_not_published_or_overwritten() {
    setup staged_notes
    CREATE_FAIL=false UPLOAD_METADATA_DRIFT=true
    run_release
    [[ $STATUS -eq 1 ]] && ! grep -q '^PUBLISH\|^RESTORE-DRAFT\|^DISPATCH' "$CALLS" &&
        jq -e '.body=="Another publisher changed these notes"' "$CASE/release.json" >/dev/null
}

staged_large_notes_setup() {
    setup "$1"
    CREATE_FAIL=false
    git init -q "$CASE/checkout" &&
        git -C "$CASE/checkout" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m baseline &&
        git -C "$CASE/checkout" tag v1.2.2 || return 1
    # A real Git subject generates more than one exec argument can carry.
    # No production command, note generator or custody validator is replaced.
    python3 - "$CASE/commit-message" <<'PY'
from pathlib import Path
import sys
Path(sys.argv[1]).write_text('Reviewed λ change ' * 9000 + 'literal "quote" \\ @file $HOME\n')
PY
    [[ $? -eq 0 ]] || return 1
    git -C "$CASE/checkout" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -F "$CASE/commit-message" &&
        git -C "$CASE/checkout" tag v1.2.3 || return 1
    STAGED_SOURCE_SHA=$(git -C "$CASE/checkout" rev-parse HEAD) || return 1
    act_get_local_path() { printf '%s\n' "$CASE/checkout"; }
    git_ops_tag_exists() { git -C "$1" rev-parse -q --verify "refs/tags/$2" >/dev/null; }
    git_ops_tag_sha() { git -C "$1" rev-parse --verify "$2^{commit}"; }
}

test_staged_large_notes_survive_publication_and_resume() {
    staged_large_notes_setup staged_large_notes || return 1
    run_release --generate-notes --draft
    [[ $STATUS -eq 0 ]] || return 1
    local intent response
    intent=$(jq -er '.details.staging_receipt' "$CASE/stdout") || return 1
    local -a responses=("${intent%/*}"/dsr-api-response.????????)
    [[ ${#responses[@]} -eq 1 ]] || return 1
    response="${responses[0]}"
    cp "$intent" "$CASE/original-intent.json" &&
        cp "$response" "$CASE/original-response.json" || return 1
    python3 - "$CASE" "$intent" "$response" <<'PY'
import json
from pathlib import Path
import subprocess
import sys
case, intent, response = map(Path, sys.argv[1:])
commits = subprocess.check_output(['git', '-C', str(case / 'checkout'), 'log', '--oneline',
                                   'v1.2.2..v1.2.3']).decode().rstrip('\n')
notes = '## Changes since v1.2.2\n\n' + commits + '\n\n<!-- dsr-publication-nonce:' + '1'.zfill(64) + ' -->'
assert len(notes.encode()) > 131072
assert json.loads(intent.read_text())['request']['body'] == notes
assert json.loads(response.read_text())['body'] == notes
assert json.loads((case / 'release.json').read_text())['body'] == notes
PY
    [[ $? -eq 0 ]] || return 1
    : > "$CALLS"
    run_release --resume --publish-draft
    [[ $STATUS -eq 0 ]] && grep -Fxq PUBLISH "$CALLS" && grep -Fxq DISPATCH "$CALLS" &&
        ! grep -q '^CREATE\|^POST ' "$CALLS" &&
        cmp "$intent" "$CASE/original-intent.json" &&
        cmp "$response" "$CASE/original-response.json" || return 1
    : > "$CALLS"
    run_release --resume
    [[ $STATUS -eq 0 ]] && ! grep -q '^CREATE\|^POST \|^PUBLISH\|^RESTORE-DRAFT\|^DISPATCH$' "$CALLS" &&
        jq -e --slurpfile original "$response" '.body == $original[0].body and .draft == false' \
            "$CASE/release.json" >/dev/null
}

test_staged_large_notes_drift_blocks_publication() {
    staged_large_notes_setup staged_large_notes_drift || return 1
    UPLOAD_METADATA_DRIFT=true
    run_release --generate-notes
    [[ $STATUS -eq 1 ]] && ! grep -q '^PUBLISH\|^RESTORE-DRAFT\|^DISPATCH' "$CALLS" &&
        jq -e '.body=="Another publisher changed these notes" and .draft==true' "$CASE/release.json" >/dev/null
}

test_staged_changed_destination_is_not_published() {
    setup staged_wrong_destination
    CREATE_FAIL=false UPLOAD_DESTINATION_DRIFT=true
    run_release
    [[ $STATUS -eq 1 ]] && ! grep -q '^PUBLISH\|^RESTORE-DRAFT\|^DISPATCH' "$CALLS" &&
        jq -e '.draft==true' "$CASE/release.json" >/dev/null
}

test_staged_postpublish_destination_drift_is_not_overwritten() {
    setup staged_postpublish_destination
    CREATE_FAIL=false PUBLISH_DESTINATION_DRIFT=true
    run_release
    [[ $STATUS -eq 1 ]] && grep -Fxq PUBLISH "$CALLS" &&
        ! grep -q '^RESTORE-DRAFT\|^DISPATCH' "$CALLS" &&
        jq -e '.draft==false and .html_url=="https://github.com/another/repo/releases/tag/v1.2.3"' \
            "$CASE/release.json" >/dev/null
}

test_staged_postpublish_asset_drift_restores_owned_draft() {
    setup staged_postpublish_asset
    CREATE_FAIL=false PUBLISH_ASSET_DRIFT=true
    run_release
    [[ $STATUS -eq 1 ]] && grep -Fxq PUBLISH "$CALLS" && grep -Fxq RESTORE-DRAFT "$CALLS" &&
        ! grep -q '^DISPATCH' "$CALLS" && jq -e '.draft==true' "$CASE/release.json" >/dev/null &&
        jq -e '.details.draft==true and
            .details.release_url=="https://github.com/owner/repo/releases/tag/untagged-fedcba9876543210"' \
            "$CASE/stdout" >/dev/null
}

test_staged_postpublish_metadata_drift_is_not_overwritten() {
    setup staged_postpublish_metadata
    CREATE_FAIL=false PUBLISH_METADATA_DRIFT=true
    run_release
    [[ $STATUS -eq 1 ]] && grep -Fxq PUBLISH "$CALLS" &&
        ! grep -q '^RESTORE-DRAFT\|^DISPATCH' "$CALLS" &&
        jq -e '.draft==false and .body=="Another publisher changed these notes"' "$CASE/release.json" >/dev/null
}

test_staged_lost_original_post_is_never_adopted() {
    setup staged_lost_creation
    CREATE_FAIL=false LOST_CREATE_RESPONSE=true
    run_release
    [[ $STATUS -eq 7 ]] && ! grep -q '^POST \|^PUBLISH' "$CALLS" || return 1
    LOST_CREATE_RESPONSE=false
    : > "$CALLS"
    run_release --resume
    [[ $STATUS -eq 7 ]] && ! grep -q '^CREATE\|^POST \|^PUBLISH\|^DISPATCH' "$CALLS" &&
        jq -e '.draft==true' "$CASE/release.json" >/dev/null
}

test_staged_changed_inputs_are_not_adopted_on_resume() {
    setup staged_changed_inputs
    CREATE_FAIL=false UPLOAD_FAIL=true
    run_release
    [[ $STATUS -eq 1 ]] || return 1
    printf 'different bytes\n' > "$CASE/artifacts/payload.bin"
    UPLOAD_FAIL=false
    : > "$CALLS"
    run_release --resume
    [[ $STATUS -eq 7 ]] && ! grep -q '^POST \|^PUBLISH\|^DISPATCH' "$CALLS"
}

test_staged_nonprivate_receipt_cannot_authorize_resume() {
    setup staged_nonprivate
    CREATE_FAIL=false UPLOAD_FAIL=true
    run_release
    [[ $STATUS -eq 1 ]] || return 1
    chmod 644 "$(jq -r '.details.staging_receipt' "$CASE/stdout")" || return 1
    UPLOAD_FAIL=false
    : > "$CALLS"
    run_release --resume
    [[ $STATUS -eq 7 ]] && ! grep -q '^POST \|^PUBLISH\|^DISPATCH' "$CALLS"
}

test_staged_ambiguous_receipts_cannot_authorize_resume() {
    setup staged_ambiguous
    CREATE_FAIL=false UPLOAD_FAIL=true
    run_release
    [[ $STATUS -eq 1 ]] || return 1
    local intent directory duplicate
    intent=$(jq -r '.details.staging_receipt' "$CASE/stdout") || return 1
    directory="${intent%/*}"
    duplicate="${directory%.*}.duplicate"
    mkdir -m 700 "$duplicate" && cp "$directory/intent.json" "$directory"/dsr-api-response.???????? "$duplicate/" || return 1
    UPLOAD_FAIL=false
    : > "$CALLS"
    run_release --resume
    [[ $STATUS -eq 7 ]] && ! grep -q '^POST \|^PUBLISH\|^DISPATCH' "$CALLS"
}

test_staged_intent_drift_during_create_blocks_upload() {
    setup staged_intent_drift
    CREATE_FAIL=false CREATE_INTENT_DRIFT=true
    run_release
    [[ $STATUS -eq 7 ]] && ! grep -q '^POST \|^PUBLISH\|^DISPATCH' "$CALLS"
}

test_staged_storage_refusal_precedes_creation() {
    setup staged_storage
    CREATE_FAIL=false
    mv "$CASE/state/releases" "$CASE/original-releases" &&
        ln -s "$CASE/original-releases" "$CASE/state/releases" || return 1
    run_release
    [[ $STATUS -eq 4 ]] && ! grep -q '^CREATE\|^POST \|^PUBLISH' "$CALLS"
}

test_staged_concurrent_complete_publication_is_preserved() {
    setup staged_concurrent_publication
    CREATE_FAIL=false CONCURRENT_PUBLISH=true
    run_release
    [[ $STATUS -eq 0 ]] && ! grep -q '^PUBLISH\|^RESTORE-DRAFT' "$CALLS" &&
        grep -Fxq DISPATCH "$CALLS" && jq -e '.details.draft==false' "$CASE/stdout" >/dev/null
}

staged_tag_case() {
    setup "staged_tag_$1"
    CREATE_FAIL=false STAGED_REMOTE_MODE="$1"
    git init -q "$CASE/checkout" &&
        git -C "$CASE/checkout" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m tagged &&
        git -C "$CASE/checkout" tag v1.2.3 || return 1
    STAGED_SOURCE_SHA=$(git -C "$CASE/checkout" rev-parse HEAD) || return 1
    act_get_local_path() { printf '%s\n' "$CASE/checkout"; }
    git_ops_tag_exists() { git -C "$1" rev-parse -q --verify "refs/tags/$2" >/dev/null; }
    git_ops_tag_sha() { git -C "$1" rev-parse --verify "$2^{commit}"; }
    run_release
    if [[ "$1" == valid || "$1" == absent-empty || "$1" == absent-prefix ]]; then
        [[ $STATUS -eq 0 ]] && grep -Fxq PUBLISH "$CALLS" && grep -Fxq DISPATCH "$CALLS" || return 1
    elif [[ "$1" == after-publish || "$1" == absent-wrong-created ]]; then
        [[ $STATUS -eq 1 ]] && grep -Fxq PUBLISH "$CALLS" && grep -Fxq RESTORE-DRAFT "$CALLS" &&
            ! grep -q '^DISPATCH' "$CALLS" && jq -e '.draft==true' "$CASE/release.json" >/dev/null || return 1
    else
        # Source conflicts and unverifiable absence are rejected before POST,
        # so no draft or asset mutation is needed to contain the failure.
        [[ $STATUS -eq 7 ]] && ! grep -Eq '^CREATE|^POST |^PUBLISH|^DISPATCH' "$CALLS" || return 1
    fi
    [[ "$1" != absent-* ]] || grep -Fxq TAG-ABSENCE "$CALLS"
}
test_staged_pinned_tag_is_verified() { staged_tag_case valid; }
test_staged_moved_tag_blocks_publication() { staged_tag_case moved; }
test_staged_unavailable_tag_blocks_publication() { staged_tag_case unavailable; }
test_staged_postpublish_tag_drift_restores_draft() { staged_tag_case after-publish; }

# Git's optional origin observation is still an operation that can be stopped.
# Use the actual release command and a real local commit/tag and manifest.
# The origin transport returns the selected outcome; a downstream sentinel
# observes admission to publication custody without creating a real release.
release_origin_boundary_case() {
    local observation_status="$1" expected_status="$2"
    setup "origin_observation_$observation_status"
    CREATE_FAIL=false
    git init -q -b main "$CASE/checkout" &&
        git -C "$CASE/checkout" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m tagged &&
        git -C "$CASE/checkout" tag v1.2.3 || return 1
    STAGED_SOURCE_SHA=$(git -C "$CASE/checkout" rev-parse HEAD) || return 1
    act_get_local_path() { printf '%s\n' "$CASE/checkout"; }
    git_ops_tag_exists() { command git -C "$1" rev-parse -q --verify "refs/tags/$2" >/dev/null; }
    git_ops_tag_sha() { command git -C "$1" rev-parse --verify "$2^{commit}"; }
    git() {
        if [[ "${1:-}" == -C && "${2:-}" == "$CASE/checkout" && "${3:-}" == ls-remote ]]; then
            printf 'ORIGIN-OBSERVE %s\n' "$observation_status" >> "$CALLS"
            if [[ "$observation_status" == 0 ]]; then
                printf '%s\trefs/tags/v1.2.3\n' "$STAGED_SOURCE_SHA"
            fi
            return "$observation_status"
        fi
        command git "$@"
    }
    _dsr_require() {
        if [[ "$1" == build_state ]]; then
            printf 'CUSTODY-BOUNDARY\n' >> "$CALLS"
            return 3
        fi
        return 0
    }
    manifest payload.bin || return 1
    local payload="$CASE/artifacts/payload.bin" manifest_file="$CASE/artifacts/tool-v1.2.3-manifest.json"
    local payload_identity manifest_identity
    payload_identity=$(_act_file_identity "$payload") || return 1
    manifest_identity=$(_act_file_identity "$manifest_file") || return 1
    cp "$payload" "$CASE/payload.before" && cp "$manifest_file" "$CASE/manifest.before" || return 1
    run_release --no-dispatch
    if [[ "$STATUS" != "$expected_status" ]]; then
        printf 'origin status %s: release returned %s, expected %s\n' \
            "$observation_status" "$STATUS" "$expected_status" >&2
        cat "$CASE/stderr" >&2
        return 1
    fi
    if [[ "$expected_status" == 5 ]]; then
        [[ "$(cat "$CALLS")" == "ORIGIN-OBSERVE $observation_status" ]] &&
            jq -e --argjson code "$observation_status" '.status=="error" and .exit_code==5 and
                .details.repo=="owner/repo" and .details.version=="1.2.3" and .details.tag=="v1.2.3" and
                .details.interruption.stage=="origin_tag" and
                .details.interruption.exit_code==$code' "$CASE/stdout" >/dev/null &&
            [[ ! -e "$CASE/create-request.json" && ! -e "$DSR_STATE_DIR/builds" ]] || return 1
    else
        [[ "$(cat "$CALLS")" == $'ORIGIN-OBSERVE '"$observation_status"$'\nCUSTODY-BOUNDARY' ]] || return 1
    fi
    [[ ! -e "$CASE/create-request.json" && ! -e "$DSR_STATE_DIR/builds" &&
       "$(_act_file_identity "$payload")" == "$payload_identity" &&
       "$(_act_file_identity "$manifest_file")" == "$manifest_identity" ]] &&
        cmp -s "$payload" "$CASE/payload.before" &&
        cmp -s "$manifest_file" "$CASE/manifest.before"
}

test_release_origin_boundary_sigint() { release_origin_boundary_case 130 5; }
test_release_origin_boundary_sigterm() { release_origin_boundary_case 143 5; }
test_release_origin_boundary_sighup() { release_origin_boundary_case 129 5; }
test_release_origin_boundary_sigquit() { release_origin_boundary_case 131 5; }
test_release_origin_boundary_sigkill() { release_origin_boundary_case 137 5; }
test_release_origin_boundary_sigsegv() { release_origin_boundary_case 139 5; }
test_release_origin_boundary_sigpipe() { release_origin_boundary_case 141 5; }
test_release_origin_boundary_signal_ceiling() { release_origin_boundary_case 192 5; }
test_release_origin_boundary_deadline() { release_origin_boundary_case 124 5; }
test_release_origin_boundary_supervisor() { release_origin_boundary_case 125 5; }
test_release_origin_boundary_transport() { release_origin_boundary_case 128 3; }
test_release_origin_boundary_ssh() { release_origin_boundary_case 255 3; }
test_release_origin_boundary_success() { release_origin_boundary_case 0 3; }

# Exercise the real deadline supervisor against an external Git transport,
# rather than returning a synthetic timeout status. The selected input and
# local Git tag are real; the custody sentinel proves no publication began.
release_origin_transport_case() {
    local mode="$1" input_after="" process_state pid started
    setup "origin_transport_$mode" || return 1
    command git init -q -b main "$CASE/checkout" &&
        command git -C "$CASE/checkout" -c user.name=t -c user.email=t@example.invalid \
            commit -q --allow-empty -m tagged &&
        command git -C "$CASE/checkout" tag v1.2.3 || return 1
    STAGED_SOURCE_SHA=$(command git -C "$CASE/checkout" rev-parse HEAD) || return 1
    act_get_local_path() { printf '%s\n' "$CASE/checkout"; }
    git_ops_tag_exists() { command git -C "$1" rev-parse -q --verify "refs/tags/$2" >/dev/null; }
    git_ops_tag_sha() { command git -C "$1" rev-parse --verify "$2^{commit}"; }
    _dsr_require() {
        [[ "$1" != build_state ]] || { printf 'CUSTODY-BOUNDARY\n' >> "$CALLS"; return 3; }
    }
    manifest payload.bin || return 1
    cp "$CASE/artifacts/payload.bin" "$CASE/payload.before" &&
        cp "$CASE/artifacts/tool-v1.2.3-manifest.json" "$CASE/manifest.before" || return 1
    mkdir -p "$CASE/bin" || return 1
    export DSR_TEST_ORIGIN_GIT DSR_TEST_ORIGIN_CASE="$CASE" DSR_TEST_ORIGIN_MODE="$mode"
    export DSR_TEST_ORIGIN_SHA="$STAGED_SOURCE_SHA" GH_API_TIMEOUT=1
    DSR_TEST_ORIGIN_GIT=$(command -v git) || return 1
    cat > "$CASE/bin/git" <<'GIT'
#!/usr/bin/env bash
set -uo pipefail
if [[ "${1:-}" == -C && "${2:-}" == "$DSR_TEST_ORIGIN_CASE/checkout" && "${3:-}" == ls-remote ]]; then
    printf 'ORIGIN-TRANSPORT\n' >> "$DSR_TEST_ORIGIN_CASE/calls"
    printf '%s\n' "$BASHPID" > "$DSR_TEST_ORIGIN_CASE/origin.pid"
    if IFS= read -r input; then
        printf 'ORIGIN-READ-INPUT\n' >> "$DSR_TEST_ORIGIN_CASE/calls"
    fi
    if [[ "$DSR_TEST_ORIGIN_MODE" == deadline ]]; then
        sleep 30 &
        child=$!
        printf '%s\n' "$child" > "$DSR_TEST_ORIGIN_CASE/origin-child.pid"
        wait "$child"
    fi
    printf '%s\trefs/tags/v1.2.3\n' "$DSR_TEST_ORIGIN_SHA"
    exit 0
fi
exec "$DSR_TEST_ORIGIN_GIT" "$@"
GIT
    chmod +x "$CASE/bin/git" || return 1
    export PATH="$CASE/bin:$PATH"
    if [[ "$mode" == invalid ]]; then
        # Authentication has its own deadline validation. Isolate the origin
        # boundary too, so an unchecked helper invocation cannot pass this case.
        gh_require_auth() { return 0; }
        GH_API_TIMEOUT=0
    fi
    printf 'retained caller input\n' > "$CASE/input"
    exec 9< "$CASE/input"
    started=$SECONDS
    run_release --no-dispatch <&9
    IFS= read -r input_after <&9 || true
    exec 9<&-
    [[ "$input_after" == 'retained caller input' ]] || return 1
    if [[ "$mode" == deadline ]]; then
        [[ "$STATUS" == 5 && $((SECONDS - started)) -lt 10 &&
           "$(cat "$CALLS")" == ORIGIN-TRANSPORT ]] || return 1
        jq -es 'length == 1 and (.[0] | .exit_code == 5 and .status == "error" and
            .details.interruption.stage == "origin_tag" and
            (.details.interruption.exit_code == 124 or .details.interruption.exit_code == 137))' \
            "$CASE/stdout" >/dev/null || return 1
        for pid in "$CASE/origin.pid" "$CASE/origin-child.pid"; do
            [[ -s "$pid" ]] || return 1
            process_state=$(ps -o stat= -p "$(cat "$pid")" 2>/dev/null) || process_state=""
            [[ -z "$process_state" || "$process_state" == Z* ]] || return 1
        done
    elif [[ "$mode" == invalid ]]; then
        [[ "$STATUS" == 4 && ! -s "$CALLS" && ! -e "$CASE/origin.pid" ]] || return 1
    else
        [[ "$STATUS" == 3 && "$(cat "$CALLS")" == $'ORIGIN-TRANSPORT\nCUSTODY-BOUNDARY' ]] || return 1
    fi
    [[ ! -e "$DSR_STATE_DIR/builds" && ! -e "$CASE/create-request.json" &&
       ! -e "$CASE/artifacts/SHA256SUMS" ]] &&
        cmp -s "$CASE/artifacts/payload.bin" "$CASE/payload.before" &&
        cmp -s "$CASE/artifacts/tool-v1.2.3-manifest.json" "$CASE/manifest.before"
}

test_release_origin_boundary_real_deadline() { release_origin_transport_case deadline; }
test_release_origin_boundary_retains_stdin() { release_origin_transport_case healthy; }
test_release_origin_boundary_invalid_deadline() { release_origin_transport_case invalid; }

test_staged_absent_tag_is_created_at_pinned_commit() { staged_tag_case absent-empty; }
test_staged_absent_tag_with_prefix_sibling_can_publish() { staged_tag_case absent-prefix; }
test_staged_absent_tag_probe_unavailable_is_refused() { staged_tag_case absent-unavailable; }
test_staged_absent_tag_probe_malformed_is_refused() { staged_tag_case absent-malformed; }
test_staged_absent_tag_probe_nonarray_is_refused() { staged_tag_case absent-nonarray; }
test_staged_absent_tag_probe_exact_ref_is_refused() { staged_tag_case absent-exact; }
test_staged_absent_tag_probe_wrong_repository_is_refused() { staged_tag_case absent-wrong-realm; }
test_staged_absent_tag_created_at_wrong_commit_is_redrafted() { staged_tag_case absent-wrong-created; }

sbom_setup() {
    setup "$1"
    CREATE_FAIL=false
    staged_manifest payload.bin || return 1
    mkdir -p "$CASE/bin"
    export PATH="$CASE/bin:$PATH" SBOM_TEST_LOG="$CASE/scans" SBOM_TEST_CALLS="$CALLS"
    export SBOM_TEST_FAIL="" SBOM_TEST_CHANGE_SOURCE="" SBOM_TEST_CHANGE_MANIFEST=""
    : > "$SBOM_TEST_LOG"
    cat > "$CASE/bin/syft" <<'SH'
#!/usr/bin/env bash
set -uo pipefail
source_path="" format=spdx
for arg in "$@"; do
    case "$arg" in file:*) source_path="${arg#file:}" ;; cyclonedx-json) format=cyclonedx ;; esac
done
[[ -f "$source_path" ]] || exit 4
name="${source_path##*/}"
printf '%s\n' "$name" >> "$SBOM_TEST_LOG"
printf 'SCAN-SBOM %s\n' "$name" >> "$SBOM_TEST_CALLS"
if [[ "$name" == "$SBOM_TEST_FAIL" ]]; then
    printf '{"incomplete":'; exit 17
fi
[[ -z "$SBOM_TEST_CHANGE_SOURCE" ]] || printf 'changed by scanner\n' >> "$SBOM_TEST_CHANGE_SOURCE"
[[ -z "$SBOM_TEST_CHANGE_MANIFEST" ]] || printf ' ' >> "$SBOM_TEST_CHANGE_MANIFEST"
digest=$(sha256sum "$source_path"); digest="${digest%% *}"
if [[ "$format" == spdx ]]; then
    jq -nc --arg name "$name" --arg digest "$digest" '
      {spdxVersion:"SPDX-2.3",dataLicense:"CC0-1.0",SPDXID:"SPDXRef-DOCUMENT",name:$name,
       documentNamespace:("https://example.test/"+$digest),
       creationInfo:{creators:["Tool: controlled-syft"],created:"2026-10-23T00:00:00Z"},packages:[]}'
else
    jq -nc --arg name "$name" '{bomFormat:"CycloneDX",specVersion:"1.6",version:1,
      components:[{type:"application",name:$name}]}'
fi
SH
    chmod +x "$CASE/bin/syft"
}

sbom_remote_matches() {
    local name="$1" id
    id=$(jq -er --arg name "$name" '.[] | select(.name==$name) | .id' "$CASE/inventory.json") || return 1
    cmp -s "$CASE/artifacts/$name" "$CASE/remote/$id"
}

sbom_no_publication() {
    ! grep -Eq '^(CREATE|POST|PUBLISH|DISPATCH)' "$CALLS"
}

test_sbom_complete_release_publishes_exact_documents() {
    sbom_setup sbom_complete || return 1
    run_release --sbom
    [[ $STATUS -eq 0 && $(wc -l < "$SBOM_TEST_LOG") -eq 1 ]] &&
        sbom_remote_matches payload.bin.sbom.spdx.json && sbom_remote_matches sbom-manifest.spdx.json &&
        jq -e --arg sha "$(_gh_asset_sha256 "$CASE/artifacts/sbom-manifest.spdx.json")" '
          .details.sbom | .enabled and .published and .status=="verified" and .format=="spdx" and
          .artifact_count==1 and .manifest_sha256==$sha and
          .files==["payload.bin.sbom.spdx.json","sbom-manifest.spdx.json"] and
          keys==["artifact_count","enabled","filename","files","format","manifest_sha256","published","status"]' \
            "$CASE/stdout" >/dev/null &&
        jq -e 'length==6 and all(.[]; (.name | endswith(".dsr.json") or startswith("sbom-plan.") | not))' \
            "$CASE/inventory.json" >/dev/null
}

test_sbom_manifest_selects_aliases_and_runtime_metadata() {
    sbom_setup sbom_selection || return 1
    cp "$CASE/artifacts/payload.bin" "$CASE/artifacts/payload-compat.bin"
    printf 'license bytes\n' > "$CASE/artifacts/LICENSE"
    printf '{"runtime":"required"}\n' > "$CASE/artifacts/runtime.json"
    staged_manifest payload.bin payload-compat.bin LICENSE runtime.json || return 1
    run_release --sbom
    [[ $STATUS -eq 0 && $(wc -l < "$SBOM_TEST_LOG") -eq 4 ]] &&
        jq -e '[.artifacts[].artifact.name]==["LICENSE","payload-compat.bin","payload.bin","runtime.json"]' \
            "$CASE/artifacts/sbom-manifest.spdx.json" >/dev/null &&
        sbom_remote_matches runtime.json.sbom.spdx.json && sbom_remote_matches LICENSE.sbom.spdx.json
}

test_sbom_cyclonedx_format_implies_generation() {
    sbom_setup sbom_cyclonedx || return 1
    run_release --sbom-format cyclonedx-json
    [[ $STATUS -eq 0 ]] && sbom_remote_matches sbom-manifest.cdx.json &&
        jq -e '.bomFormat=="CycloneDX"' "$CASE/artifacts/payload.bin.sbom.cdx.json" >/dev/null &&
        jq -e '.details.sbom.format=="cyclonedx" and .details.sbom.published' "$CASE/stdout" >/dev/null
}

test_sbom_configured_policy_generates_coverage() {
    sbom_setup sbom_configured || return 1
    printf 'sbom:\n  enabled: true\n  format: spdx-json\n' > "$DSR_CONFIG_FILE"
    run_release
    [[ $STATUS -eq 0 ]] && sbom_remote_matches sbom-manifest.spdx.json
}

test_sbom_explicit_disable_overrides_configuration() {
    sbom_setup sbom_disabled || return 1
    printf 'sbom:\n  enabled: true\n' > "$DSR_CONFIG_FILE"
    run_release --no-sbom
    [[ $STATUS -eq 0 && ! -s "$SBOM_TEST_LOG" && ! -e "$CASE/artifacts/sbom-manifest.spdx.json" ]] &&
        jq -e '.details.sbom=={enabled:false,status:"disabled",published:false}' "$CASE/stdout" >/dev/null
}

test_sbom_scan_failure_resumes_completed_pairs() {
    sbom_setup sbom_failed_scan || return 1
    printf 'second payload\n' > "$CASE/artifacts/z.bin"
    staged_manifest payload.bin z.bin || return 1
    SBOM_TEST_FAIL=z.bin
    run_release --sbom
    [[ $STATUS -ne 0 && ! -e "$CASE/artifacts/sbom-manifest.spdx.json" ]] &&
        sbom_no_publication && [[ $(wc -l < "$SBOM_TEST_LOG") -eq 2 ]] || return 1
    cp "$CASE/artifacts/payload.bin.sbom.spdx.json" "$CASE/completed.before"
    SBOM_TEST_FAIL=""
    run_release --sbom
    [[ $STATUS -eq 0 && $(wc -l < "$SBOM_TEST_LOG") -eq 3 ]] &&
        cmp -s "$CASE/completed.before" "$CASE/artifacts/payload.bin.sbom.spdx.json" &&
        sbom_remote_matches z.bin.sbom.spdx.json
}

test_sbom_missing_scanner_blocks_release() {
    sbom_setup sbom_missing_scanner || return 1
    command() {
        [[ "${1:-}" != -v || "${2:-}" != syft ]] || return 1
        builtin command "$@"
    }
    run_release --sbom
    [[ $STATUS -eq 3 && ! -s "$SBOM_TEST_LOG" ]] && sbom_no_publication
}

test_sbom_changed_payload_blocks_release() {
    sbom_setup sbom_payload_drift || return 1
    SBOM_TEST_CHANGE_SOURCE="$CASE/artifacts/payload.bin"
    run_release --sbom
    [[ $STATUS -ne 0 ]] && sbom_no_publication
}

test_sbom_changed_manifest_blocks_release() {
    sbom_setup sbom_manifest_drift || return 1
    SBOM_TEST_CHANGE_MANIFEST="$CASE/artifacts/tool-v1.2.3-manifest.json"
    run_release --sbom
    [[ $STATUS -ne 0 ]] && sbom_no_publication
}

# Mutate only after the real generation/verification helper has succeeded.
# Publication must retain its complete verified names and digests instead of
# blessing whatever a later directory discovery happens to find.
sbom_handoff_drift_case() {
    local sbom_handoff_name="$1" sbom_handoff_action="$2"
    sbom_setup "sbom_handoff_${sbom_handoff_action}_${sbom_handoff_name//./_}" || return 1
    # shellcheck source=/dev/null
    source <(
        printf 'sbom_prepare_before_handoff_drift() (\n'
        awk '/^_release_prepare_ordinary_sbom\(\) \(/{copy=1; next}
            copy{print} copy && /^\)/{exit}' "${DSR_TEST_HELPERS_FILE:-$PROJECT_ROOT/dsr}"
    ) || return 1
    _release_prepare_ordinary_sbom() {
        local sbom_handoff_report sbom_handoff_path="$CASE/artifacts/$sbom_handoff_name"
        sbom_handoff_report=$(sbom_prepare_before_handoff_drift "$@") || return $?
        case "$sbom_handoff_action" in
            changed)
                cp "$sbom_handoff_path" "$CASE/verified.before" || return 1
                printf ' ' >> "$sbom_handoff_path" || return 1 ;;
            missing)
                mv "$sbom_handoff_path" "$CASE/verified.before" || return 1 ;;
            *) return 1 ;;
        esac
        printf 'SBOM-HANDOFF-MUTATION\n' >> "$CALLS"
        printf '%s\n' "$sbom_handoff_report"
    }
    run_release --sbom
    [[ $STATUS -ne 0 && -s "$CASE/verified.before" && $(wc -l < "$SBOM_TEST_LOG") -eq 1 ]] &&
        grep -Fxq SBOM-HANDOFF-MUTATION "$CALLS" && sbom_no_publication
}

test_sbom_changed_document_at_handoff_blocks_creation() {
    sbom_handoff_drift_case payload.bin.sbom.spdx.json changed
}

test_sbom_missing_document_at_handoff_blocks_creation() {
    sbom_handoff_drift_case payload.bin.sbom.spdx.json missing
}

test_sbom_changed_aggregate_at_handoff_blocks_creation() {
    sbom_handoff_drift_case sbom-manifest.spdx.json changed
}

test_sbom_missing_aggregate_at_handoff_blocks_creation() {
    sbom_handoff_drift_case sbom-manifest.spdx.json missing
}

test_sbom_aggregate_changes_after_verification_blocks_creation() {
    sbom_setup sbom_aggregate_after_verification || return 1
    # Preserve the loaded production verifier body; do not replace validation.
    # shellcheck source=/dev/null
    source <(
        printf 'sbom_verify_before_aggregate_drift()\n'
        declare -f sbom_verify_artifacts | awk 'NR > 1 {print}'
    ) || return 1
    sbom_verify_artifacts() {
        local sbom_verified_output
        sbom_verified_output=$(sbom_verify_before_aggregate_drift "$@") || return $?
        [[ "$sbom_verified_output" == "$CASE/artifacts/sbom-manifest.spdx.json" ]] || return 1
        cp "$sbom_verified_output" "$CASE/verified.before" || return 1
        printf ' ' >> "$sbom_verified_output" || return 1
        printf 'SBOM-VERIFIER-MUTATION\n' >> "$CALLS"
        printf '%s\n' "$sbom_verified_output"
    }
    run_release --sbom
    [[ $STATUS -ne 0 && -s "$CASE/verified.before" && $(wc -l < "$SBOM_TEST_LOG") -eq 1 ]] &&
        grep -Fxq SBOM-VERIFIER-MUTATION "$CALLS" && sbom_no_publication
}

test_sbom_changed_document_cannot_be_regenerated_on_resume() {
    sbom_setup sbom_document_drift || return 1
    run_release --sbom
    [[ $STATUS -eq 0 ]] || return 1
    printf ' ' >> "$CASE/artifacts/payload.bin.sbom.spdx.json"
    cp "$CASE/artifacts/payload.bin.sbom.spdx.json" "$CASE/changed.before"
    : > "$CALLS"
    run_release --resume --sbom
    [[ $STATUS -ne 0 && $(wc -l < "$SBOM_TEST_LOG") -eq 1 ]] && sbom_no_publication &&
        cmp -s "$CASE/changed.before" "$CASE/artifacts/payload.bin.sbom.spdx.json"
}

test_sbom_publication_resume_reuses_verified_scans() {
    sbom_setup sbom_resume || return 1
    PUBLISH_FAIL=true
    run_release --sbom
    [[ $STATUS -ne 0 ]] && jq -e '.draft==true' "$CASE/release.json" >/dev/null || return 1
    cp "$CASE/artifacts/sbom-manifest.spdx.json" "$CASE/aggregate.before"
    mv "$CASE/bin/syft" "$CASE/syft.retained"
    PUBLISH_FAIL=false
    : > "$CALLS"
    run_release --resume --sbom
    [[ $STATUS -eq 0 && $(wc -l < "$SBOM_TEST_LOG") -eq 1 ]] &&
        ! grep -Eq '^POST |^CREATE|^SCAN-SBOM' "$CALLS" && grep -Fxq PUBLISH "$CALLS" &&
        cmp -s "$CASE/aggregate.before" "$CASE/artifacts/sbom-manifest.spdx.json" &&
        jq -e '.details.sbom.published and .details.sbom.status=="verified"' "$CASE/stdout" >/dev/null
}

test_sbom_retained_public_inventory_survives_disabled_generation() {
    sbom_setup sbom_disabled_retry || return 1
    PUBLISH_FAIL=true
    run_release --sbom
    [[ $STATUS -ne 0 ]] || return 1
    PUBLISH_FAIL=false
    : > "$CALLS"
    run_release --resume --no-sbom
    [[ $STATUS -eq 0 && $(wc -l < "$SBOM_TEST_LOG") -eq 1 ]] &&
        ! grep -Eq '^POST |^CREATE|^SCAN-SBOM' "$CALLS" && grep -Fxq PUBLISH "$CALLS" &&
        sbom_remote_matches sbom-manifest.spdx.json && sbom_remote_matches payload.bin.sbom.spdx.json
}

test_sbom_dry_run_has_complete_plan_without_scanning() {
    sbom_setup sbom_dry_run || return 1
    DRY_RUN=true
    run_release --sbom
    [[ $STATUS -eq 0 && ! -s "$CALLS" && ! -s "$SBOM_TEST_LOG" &&
       ! -e "$CASE/artifacts/sbom-plan.spdx.json" && ! -e "$CASE/artifacts/SHA256SUMS" ]] &&
        jq -e '.details | .file_count==6 and .sbom.enabled and (.sbom.published|not) and
          .sbom.status=="planned" and .sbom.manifest_sha256==null and
          (.sbom | keys==["artifact_count","enabled","filename","files","format","manifest_sha256","published","status"]) and
          (.plan.additional_files | index("sbom-manifest.spdx.json")!=null and
              index("payload.bin.sbom.spdx.json")!=null)' "$CASE/stdout" >/dev/null
}

test_sbom_strict_contract_rejects_automatic_extra_assets() {
    sbom_setup sbom_strict || return 1
    STRICT_CONTRACT='{}'
    run_release --sbom
    [[ $STATUS -eq 4 && ! -s "$CALLS" && ! -s "$SBOM_TEST_LOG" ]]
}

test_sbom_requires_manifested_release() {
    sbom_setup sbom_no_manifest || return 1
    mv "$CASE/artifacts/tool-v1.2.3-manifest.json" "$CASE/manifest.saved"
    run_release --sbom
    [[ $STATUS -eq 4 ]] && sbom_no_publication
}

test_sbom_invalid_options_fail_before_scanning() {
    sbom_setup sbom_bad_options || return 1
    local option
    for option in missing invalid contradictory; do
        case "$option" in
            missing) run_release --sbom-format ;;
            invalid) run_release --sbom-format unknown ;;
            contradictory) run_release --no-sbom --sbom-format spdx ;;
        esac
        [[ $STATUS -eq 4 && ! -s "$CALLS" && ! -s "$SBOM_TEST_LOG" ]] || return 1
    done
    printf 'sbom:\n  enabled: sometimes\n' > "$DSR_CONFIG_FILE"
    run_release
    [[ $STATUS -eq 4 && ! -s "$CALLS" ]]
}

test_sbom_derived_name_collision_refuses_before_scanning() {
    sbom_setup sbom_name_collision || return 1
    printf 'payload occupying a metadata name\n' > "$CASE/artifacts/sbom-manifest.spdx.json"
    staged_manifest payload.bin sbom-manifest.spdx.json || return 1
    run_release --sbom
    [[ $STATUS -eq 4 && ! -s "$CALLS" && ! -s "$SBOM_TEST_LOG" ]]
}

test_sbom_linked_document_preserves_external_target() {
    sbom_setup sbom_linked_document || return 1
    printf 'unrelated file\n' > "$CASE/external"
    cp "$CASE/external" "$CASE/external.before"
    ln -s "$CASE/external" "$CASE/artifacts/payload.bin.sbom.spdx.json"
    run_release --sbom
    [[ $STATUS -ne 0 && ! -s "$SBOM_TEST_LOG" ]] && sbom_no_publication &&
        cmp -s "$CASE/external" "$CASE/external.before"
}

test_sbom_missing_aggregate_blocks_publication() {
    sbom_setup sbom_missing_aggregate || return 1
    DROP_SIDECAR=sbom-manifest.spdx.json
    run_release --sbom
    [[ $STATUS -ne 0 ]] && ! grep -Eq '^PUBLISH|^DISPATCH' "$CALLS" &&
        jq -e '.draft==true' "$CASE/release.json" >/dev/null
}

for test in test_release_formulas_publish_and_resume test_release_formulas_failure_and_bound_retry \
    test_release_formulas_frozen_selection test_release_formulas_skips_unpublished_and_unrequested \
    test_release_formulas_interruption_stops_optional_checks \
    test_dispatch_interruption_stops_package_and_updater \
    test_release_auth_cancellation_never_falls_back_or_publishes \
    test_release_auth_token_fallback_preserves_cancellation test_release_auth_deadlines_never_publish \
    test_release_auth_invalid_deadline_never_launches_credentials \
    test_release_auth_refusal_never_tries_another_transport \
    test_release_auth_healthy_and_token_fallback_still_publish \
    test_ordinary_admission_cancelled_lookup_with_body test_ordinary_admission_cancelled_lookup_without_body \
    test_ordinary_admission_timed_out_lookup_with_body test_ordinary_admission_incomplete_lookup_with_body \
    test_ordinary_admission_cancelled_resume_scan test_ordinary_admission_cancelled_origin_read \
    test_ordinary_admission_cancelled_verify_tag \
    test_ordinary_admission_cancelled_source_before_create test_ordinary_admission_cancelled_absence_probe \
    test_ordinary_admission_cancelled_source_after_create \
    test_release_keeps_artifacts_during_publication \
    test_release_refuses_busy_canonical_custody test_release_refuses_busy_bare_custody \
    test_release_refuses_inherited_worker_custody test_release_caller_flag_cannot_bypass_custody \
    test_release_borrows_fallback_custody_without_releasing_it \
    test_release_cleanup_failure_emits_one_error \
    test_release_early_failure_releases_owned_custody test_release_dry_run_creates_no_build_custody \
    test_release_retains_completed_publication_for_default_prune \
    test_release_retains_completed_draft_for_default_prune test_release_retained_receipt_never_authorizes_resume \
    test_saved_name_missing_remotely_is_uploaded test_identical_remote_is_reused_without_deletion \
    test_saved_name_with_changed_remote_fails_closed test_legacy_digestless_assets_are_hashed \
    test_unavailable_inventory_is_not_success test_failed_resume_lookup_never_creates \
    test_release_upgrade_receipt_passed test_release_upgrade_receipt_failed test_release_upgrade_receipt_wrong_version \
    test_release_upgrade_receipt_interrupted test_release_upgrade_receipt_large \
    test_release_upgrade_receipt_draft test_release_upgrade_receipt_upload_failure \
    test_release_upgrade_receipt_dry_run test_release_upgrade_receipt_human test_release_upgrade_receipt_invalid \
    test_release_upgrade_local_frozen test_release_upgrade_local_invalid_plan \
    test_release_upgrade_hosts_passed test_release_upgrade_hosts_all test_release_upgrade_hosts_platform \
    test_release_upgrade_hosts_frozen test_release_upgrade_hosts_wrong_version test_release_upgrade_hosts_unavailable \
    test_release_upgrade_hosts_interrupted test_release_upgrade_hosts_transport_interrupted \
    test_release_upgrade_hosts_large test_release_upgrade_hosts_human test_release_upgrade_hosts_draft \
    test_release_upgrade_hosts_dry_run test_release_upgrade_hosts_upload_failure test_release_upgrade_hosts_invalid_selection \
    test_draft_resume_does_not_dispatch_or_verify_upgrade test_named_upload_emits_one_json_envelope \
    test_prerelease_request_refuses_existing_stable_release \
    test_prerelease_resume_preserves_matching_public_mode test_prerelease_new_release_preserves_mode_through_promotion \
    test_missing_manifest_artifact_blocks_creation test_changed_local_manifest_artifact_blocks_creation \
    test_wrong_release_identity_cannot_upload test_lost_upload_response_reconciles_real_bytes \
    test_strict_preflight_remains_required test_dry_run_has_no_network_or_checkpoint_writes \
    test_dry_run_plans_every_upload_name test_dry_run_reports_installer_mismatch \
    test_release_records_installer_check_after_upload test_installer_mismatch_does_not_fail_verified_release \
    test_variants_publish_under_their_own_triple_names test_shared_variant_names_go_to_the_primary_build \
    test_shared_variant_names_upload_without_collision \
    test_workflow_variant_missing_primary_is_refused \
    test_workflow_variant_complete_and_selected_subset_are_publishable \
    test_literal_companion_unknown_abi_word_keeps_owner \
    test_literal_companion_conflicting_abi_words_keep_primary_variant \
    test_literal_companion_explicit_secondary_variant_is_published test_literal_companion_explicit_variant_drift_is_rejected \
    test_literal_companion_go_singleton_needs_no_triple test_literal_companion_archive_never_derives_primary_aliases \
    test_literal_companion_wrong_platform_is_rejected test_literal_companion_nonprimary_configured_variant_is_rejected \
    test_literal_companion_unconfigured_variant_is_rejected test_literal_companion_multivariant_missing_triple_is_rejected \
    test_literal_companion_registry_shadow_cannot_exempt_undeclared_name \
    test_literal_companion_does_not_exempt_primary_name_contradiction test_literal_companion_still_requires_manifest_bound_bytes \
    test_remote_drift_after_upload_prevents_success test_release_visibility_drift_prevents_dispatch \
    test_checkpoint_symlink_failure_preserves_foreign_file test_checkpoint_receipt_is_bound_and_private \
    test_partial_release_resumes_only_missing_upload test_completed_release_resume_does_not_reupload \
    test_release_dispatch_accepted_outbox_survives_new_process_ids \
    test_release_dispatch_retries_only_rejected_destination \
    test_release_dispatch_uncertain_requires_explicit_retry \
    test_release_dispatch_custom_event_and_canonical_payload \
    test_release_dispatch_plan_drift_preserves_original_work \
    test_release_dispatch_refuses_unresolved_source_without_sending \
    test_release_dispatch_explicit_config_false_prevents_delivery \
    test_release_dispatch_config_selected_registry_opt_out test_release_dispatch_config_selected_registry_routes \
    test_release_dispatch_config_empty_repos_stay_empty test_release_dispatch_config_event_keeps_literal_separator \
    test_release_dispatch_config_override_precedence test_release_dispatch_config_invalid_selection_never_inherits_receivers \
    test_release_dispatch_config_failed_read_keeps_status test_release_dispatch_config_missing_parser_is_visible \
    test_release_dispatch_config_explicit_override_needs_no_lower_file test_release_dispatch_config_stopped_publication_skips_reads \
    test_release_dispatch_rechecks_publication_between_destinations \
    test_release_dispatch_saved_outbox_recovers_without_local_artifacts \
    test_release_dispatch_saved_status_is_read_only_without_auth \
    test_release_dispatch_saved_uncertain_requires_explicit_retry \
    test_release_dispatch_saved_recovery_refuses_remote_drift \
    test_release_dispatch_saved_state_is_validated_before_network \
    test_dispatch_guard_distinguishes_curl_setup_from_auth_cancellation \
    test_release_dispatch_interrupt_preserves_publication \
    test_release_dispatch_saved_interrupt_propagates_and_recovers \
    test_invalid_journal_is_not_upload_authority test_empty_artifacts_are_not_a_release \
    test_unmanifested_directory_is_refused test_artifacts_must_come_from_the_tagged_commit \
    test_manifest_source_without_checkout_pins_creation_and_dispatch \
    test_manifest_source_without_checkout_rejects_wrong_remote_before_create \
    test_manifest_source_without_checkout_rejects_unknown_remote_before_create \
    test_manifest_source_without_checkout_creates_absent_tag_at_build_commit \
    test_manifest_source_without_checkout_refuses_ambiguous_declared_evidence \
    test_manifest_source_without_checkout_dry_run_keeps_source_and_state_unchanged \
    test_manifest_source_unowned_resume_checks_actual_tag_not_target_branch \
    test_manifest_source_unowned_resume_rejects_wrong_or_unknown_tag_before_upload \
    test_manifest_source_legacy_unowned_draft_cannot_create_a_tag \
    test_manifest_source_owned_resume_retains_pin_without_checkout \
    test_manifest_source_owned_resume_rejects_old_unpinned_creation_intent \
    test_manifest_source_pin_survives_checkout_loss_for_unmanifested_resume \
    test_manifest_source_changed_tag_during_unowned_resume_stops_later_uploads \
    test_manifest_source_verify_tag_without_checkout_resolves_remote \
    test_manifest_source_verify_tag_without_checkout_refuses_unresolved_ref \
    test_manifest_source_verify_tag_requires_existing_tag_even_with_manifest_pin \
    test_manifest_source_verify_tag_blocks_absence_on_owned_resume \
    test_draft_request_refuses_published_release test_wrong_repository_upload_url_is_rejected \
    test_staged_creation_publishes_only_after_private_uploads \
    test_staged_large_inventory_publishes_and_resumes test_staged_large_inventory_drift_restores_draft \
    test_release_dispatch_large_inventory_recovers_exact_outbox \
    test_release_dispatch_large_inventory_refuses_late_page_drift test_staged_dry_run_creates_no_custody \
    test_sidecar_admission_precedes_draft_creation test_dry_run_refuses_orphan_checksum_signature \
    test_staged_separate_manifest_publishes_and_resumes test_staged_separate_manifest_drift_blocks_upload_completion \
    test_separate_manifest_preserves_adjacent_and_source_checks \
    test_staged_interrupted_upload_resumes_and_publishes test_staged_generated_checksums_remain_bound_across_retry \
    test_staged_cancelled_upload_stops_and_requires_explicit_resume test_staged_cancelled_alias_upload_stops_remaining_names \
    test_staged_cancelled_creation_preserves_uncertain_custody \
    test_staged_interrupted_publish_preserves_uncertainty_and_resumes \
    test_staged_interrupted_final_verification_stops_and_resumes \
    test_existing_public_release_interrupted_recheck_stops \
    test_staged_interrupted_restore_preserves_last_visibility_and_resumes \
    test_promotion_interrupted_publish_preserves_explicit_intent \
    test_staged_manifest_aliases_are_all_verified test_staged_explicit_draft_stays_private_on_resume \
    test_promotion_requires_resume_and_refuses_draft_flag test_promotion_keeps_strict_finalization_separate \
    test_promotion_requires_original_creation_custody \
    test_promotion_verifies_complete_draft_and_preserves_original_custody test_promotion_finishes_only_missing_assets \
    test_promotion_lost_response_reconciles_and_repeats_without_mutation \
    test_promotion_failure_needs_explicit_retry_and_keeps_original_intent \
    test_promotion_rejects_digestless_remote_byte_drift test_promotion_refuses_unexpected_remote_assets \
    test_promotion_refuses_changed_id_nonce_and_metadata test_promotion_refuses_changed_local_inputs_or_missing_response \
    test_promotion_rechecks_pinned_tag_before_publication \
    test_promotion_restores_owned_draft_after_failed_public_verification \
    test_promotion_dry_run_has_no_network_or_state_changes test_promotion_never_redrafts_release_public_on_entry \
    test_staged_explicit_draft_published_manually_resumes test_staged_manual_publication_drift_is_not_redrafted \
    test_staged_manual_publication_rejects_draft_request \
    test_staged_lost_publish_response_requires_public_proof test_staged_failed_publish_retries_without_reupload \
    test_staged_already_public_retry_verifies_original_plan test_staged_already_public_retry_refuses_extra_asset \
    test_staged_extra_asset_blocks_first_publication test_staged_missing_selected_sidecar_blocks_publication \
    test_staged_changed_notes_are_not_published_or_overwritten test_staged_postpublish_asset_drift_restores_owned_draft \
    test_staged_large_notes_survive_publication_and_resume test_staged_large_notes_drift_blocks_publication \
    test_staged_changed_destination_is_not_published test_staged_postpublish_destination_drift_is_not_overwritten \
    test_staged_postpublish_metadata_drift_is_not_overwritten test_staged_lost_original_post_is_never_adopted \
    test_staged_changed_inputs_are_not_adopted_on_resume test_staged_nonprivate_receipt_cannot_authorize_resume \
    test_staged_ambiguous_receipts_cannot_authorize_resume test_staged_intent_drift_during_create_blocks_upload \
    test_staged_storage_refusal_precedes_creation test_staged_concurrent_complete_publication_is_preserved \
    test_staged_pinned_tag_is_verified test_staged_moved_tag_blocks_publication \
    test_staged_unavailable_tag_blocks_publication test_staged_postpublish_tag_drift_restores_draft \
    test_release_origin_boundary_sigint test_release_origin_boundary_sigterm test_release_origin_boundary_sighup \
    test_release_origin_boundary_sigquit test_release_origin_boundary_sigkill test_release_origin_boundary_deadline \
    test_release_origin_boundary_sigsegv test_release_origin_boundary_sigpipe test_release_origin_boundary_signal_ceiling \
    test_release_origin_boundary_real_deadline test_release_origin_boundary_retains_stdin test_release_origin_boundary_invalid_deadline \
    test_release_origin_boundary_supervisor test_release_origin_boundary_transport test_release_origin_boundary_ssh \
    test_release_origin_boundary_success \
    test_staged_absent_tag_is_created_at_pinned_commit test_staged_absent_tag_with_prefix_sibling_can_publish \
    test_staged_absent_tag_probe_unavailable_is_refused test_staged_absent_tag_probe_malformed_is_refused \
    test_staged_absent_tag_probe_nonarray_is_refused test_staged_absent_tag_probe_exact_ref_is_refused \
    test_staged_absent_tag_probe_wrong_repository_is_refused test_staged_absent_tag_created_at_wrong_commit_is_redrafted \
    test_sbom_complete_release_publishes_exact_documents test_sbom_manifest_selects_aliases_and_runtime_metadata \
    test_sbom_cyclonedx_format_implies_generation test_sbom_configured_policy_generates_coverage \
    test_sbom_explicit_disable_overrides_configuration test_sbom_scan_failure_resumes_completed_pairs \
    test_sbom_missing_scanner_blocks_release test_sbom_changed_payload_blocks_release \
    test_sbom_changed_manifest_blocks_release test_sbom_changed_document_cannot_be_regenerated_on_resume \
    test_sbom_changed_document_at_handoff_blocks_creation test_sbom_missing_document_at_handoff_blocks_creation \
    test_sbom_changed_aggregate_at_handoff_blocks_creation test_sbom_missing_aggregate_at_handoff_blocks_creation \
    test_sbom_aggregate_changes_after_verification_blocks_creation \
    test_sbom_publication_resume_reuses_verified_scans test_sbom_retained_public_inventory_survives_disabled_generation \
    test_sbom_dry_run_has_complete_plan_without_scanning test_sbom_strict_contract_rejects_automatic_extra_assets \
    test_sbom_requires_manifested_release test_sbom_invalid_options_fail_before_scanning \
    test_sbom_derived_name_collision_refuses_before_scanning test_sbom_linked_document_preserves_external_target \
    test_sbom_missing_aggregate_blocks_publication; do
    [[ -z "${DSR_RELEASE_RESUME_TEST_FILTER:-}" || "$test" =~ $DSR_RELEASE_RESUME_TEST_FILTER ]] || continue
    run_test "$test"
done
printf 'Results: %s passed, %s failed\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
