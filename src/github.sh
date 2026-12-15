#!/usr/bin/env bash
# github.sh - GitHub API adapter with caching and rate-limit handling for dsr
#
# Usage:
#   source github.sh
#   gh_api <endpoint>                    # GET request
#   gh_api <endpoint> --post <data>      # POST request
#   gh_workflow_runs <owner/repo>        # List workflow runs
#   gh_releases <owner/repo>             # List releases
#   gh_create_release <owner/repo> <tag> # Create a release
#
# Caching:
#   Responses cached in ~/.cache/dsr/github/ with ETag validation
#   Default TTL: 60 seconds (configurable via GH_CACHE_TTL)

set -uo pipefail

# Exported adapter functions and sourceable consumers share one credential
# policy. Load its exported helpers here so child shells need no source-path
# reconstruction; secrets.sh has no dependency on this adapter.
if ! declare -F secrets_get_gh_token >/dev/null || ! declare -F secrets_run_gh >/dev/null; then
    # shellcheck source=src/secrets.sh
    source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/secrets.sh" || { return 3 2>/dev/null || exit 3; }
fi

# Resolve source-relative dependencies before exported functions enter child
# shells, where BASH_SOURCE is "environment" and the working directory varies.
if ! declare -F run_with_timeout >/dev/null || ! declare -F _gh_operation_interrupted >/dev/null; then
    # shellcheck source=src/guardrails.sh
    source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/guardrails.sh" || { return 3 2>/dev/null || exit 3; }
fi

# Cache configuration
GH_CACHE_DIR="${DSR_CACHE_DIR:-$HOME/.cache/dsr}/github"
GH_CACHE_TTL="${GH_CACHE_TTL:-60}"  # seconds
GH_MAX_RETRIES="${GH_MAX_RETRIES:-3}"
GH_RETRY_DELAY="${GH_RETRY_DELAY:-5}"  # seconds

# Last HTTP response metadata (shared by gh and curl)
_GH_LAST_HTTP_CODE=""
_GH_LAST_ETAG=""
_GH_LAST_RETRY_AFTER=""
_GH_LAST_RATE_REMAINING=""
_GH_LAST_RATE_RESET=""

# Colors for output (if not disabled)
if [[ -z "${NO_COLOR:-}" && -t 2 ]]; then
    _GH_RED=$'\033[0;31m'
    _GH_GREEN=$'\033[0;32m'
    _GH_YELLOW=$'\033[0;33m'
    _GH_BLUE=$'\033[0;34m'
    _GH_NC=$'\033[0m'
else
    _GH_RED='' _GH_GREEN='' _GH_YELLOW='' _GH_BLUE='' _GH_NC=''
fi

_gh_log_info()  { echo "${_GH_BLUE:-}[github]${_GH_NC:-} $*" >&2; }
_gh_log_ok()    { echo "${_GH_GREEN}[github]${_GH_NC} $*" >&2; }
_gh_log_warn()  { echo "${_GH_YELLOW:-}[github]${_GH_NC:-} $*" >&2; }
_gh_log_error() { echo "${_GH_RED:-}[github]${_GH_NC:-} $*" >&2; }
_gh_log_debug() { [[ "${GH_DEBUG:-}" == "1" ]] && echo "${_GH_BLUE:-}[github:debug]${_GH_NC:-} $*" >&2; }

# Initialize cache directory
gh_init_cache() {
    mkdir -p "$GH_CACHE_DIR"
}

# JSON requests and standalone credential checks use a positive finite bound.
_gh_api_timeout() {
    local seconds="${GH_API_TIMEOUT:-60}"
    if [[ ! "$seconds" =~ ^[1-9][0-9]{0,5}$ ]]; then
        _gh_log_error "GH_API_TIMEOUT requires a positive integer number of seconds"
        return 4
    fi
    printf '%s\n' "$seconds"
}

_gh_check_cli_auth() {
    local status=0
    if ! command -v gh &>/dev/null; then
        _gh_log_warn "gh CLI not found, falling back to curl"
        return 1
    fi

    secrets_run_gh auth status --hostname github.com &>/dev/null 2>&1 || status=$?
    if ((status != 0)); then
        # Cancellation is not evidence that another credential transport
        # should be tried. Preserve gh's explicit cancellation/auth statuses.
        if ((status == 2 || status == 3 || status == 4 || status >= 124)); then
            return "$status"
        fi
        _gh_log_warn "gh CLI not authenticated, falling back to curl"
        return 1
    fi

    return 0
}

# Public preflight callers need the same bound even outside gh_api. Attempts
# already own an outer deadline and call the internal probe directly.
gh_check() {
    local timeout
    timeout=$(_gh_api_timeout) || return $?
    run_with_timeout "$timeout" _gh_check_cli_auth
}

# Resolve the canonical DSR_GH_TOKEN / GITHUB_TOKEN / GH_TOKEN / public-GitHub
# stored credential cascade. Keep precedence in secrets.sh for every transport.
# Emits the resolved token on stdout. Returns 0 with a non-empty token on
# success, 3 on missing credentials, or the original explicit cancellation.
_gh_resolve_token() {
    local token="" status=0
    token=$(secrets_get_gh_token 2>/dev/null) || status=$?
    case "$status" in
        0) ;;
        2|129|130|131|143) return "$status" ;;
        *) return 3 ;;
    esac
    if [[ -z "$token" ]]; then
        return 3
    fi
    printf '%s' "$token"
    return 0
}

# Check if a GitHub token can be resolved from any supported source.
# Previously this only inspected $GITHUB_TOKEN directly, so setups that
# provided the token via DSR_GH_TOKEN or `gh auth login` (as documented
# in secrets.sh) were rejected even though the upload path could have
# used them.
gh_check_token() {
    local timeout status=0
    timeout=$(_gh_api_timeout) || return $?
    run_with_timeout "$timeout" _gh_resolve_token >/dev/null || status=$?
    if ((status != 0)); then
        if ((status != 3)); then
            return "$status"
        fi
        _gh_log_error "No GitHub token available (DSR_GH_TOKEN / GITHUB_TOKEN / GH_TOKEN unset and gh CLI not authenticated)"
        _gh_log_info "Either run: gh auth login"
        _gh_log_info "Or set: export DSR_GH_TOKEN=<your-token>"
        return 3
    fi
    return 0
}

# Admission for commands that can mutate release/build state. Only ordinary
# CLI unavailability or unauthenticated status authorizes token fallback.
# Cancellation and a stalled credential helper are terminal: retrying another
# transport could publish after the caller already cancelled authentication.
# Returns DSR's public status codes: 3 auth, 4 invalid deadline, 5 interrupted,
# 8 deadline/supervision failure. No credential bytes are emitted.
gh_require_auth() {
    local status=0
    _gh_api_timeout >/dev/null || return $?
    gh_check >/dev/null || status=$?
    if ((status == 1)); then
        status=0
        gh_check_token >/dev/null || status=$?
    fi
    case "$status" in
        0) return 0 ;;
        2|5|129|130|131|143)
            _gh_log_error "GitHub authentication was interrupted"
            return 5 ;;
        124|125|137)
            _gh_log_error "GitHub authentication could not complete within its deadline"
            return 8 ;;
        *)
            _gh_log_error "GitHub authentication required"
            return 3 ;;
    esac
}

# Keep this heredoc outside a conditional in exported gh_api: Bash's function
# serializer can otherwise import it successfully but move shell statements
# into the Python input when a child shell executes response retention.
_gh_response_retention_directory() {
    python3 -I - "$1" <<'PY'
import os
import stat
import sys

if not __debug__:
    raise SystemExit(4)
directory = os.path.abspath(sys.argv[1])
try:
    assert os.path.realpath(directory) == directory
    fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        parent = os.fstat(fd)
        assert stat.S_ISDIR(parent.st_mode) and parent.st_uid == os.geteuid()
        assert stat.S_IMODE(parent.st_mode) & 0o777 == 0o700
    finally:
        os.close(fd)
except (OSError, AssertionError):
    raise SystemExit(4)
PY
}

# One complete attempt runs under the supervisor. Transport metadata crosses
# its subshell through a private file; the original response bytes stay in
# their existing mktemp file for strict draft-creation custody.
_gh_api_attempt() {
    local endpoint="$1" method="$2" data="$3" no_cache="$4"
    local response_file="$5" metadata_file="$6" status=0 transport=auth
    _gh_check_cli_auth 2>/dev/null || status=$?
    if ((status == 0)); then
        transport=gh
        _gh_api_with_gh "$endpoint" "$method" "$data" "$no_cache" > "$response_file" || status=$?
    elif ((status == 1)); then
        transport=curl
        status=0
        _gh_api_with_curl "$endpoint" "$method" "$data" "$no_cache" > "$response_file" || status=$?
    fi
    jq -nc --arg transport "$transport" --arg http_code "${_GH_LAST_HTTP_CODE:-}" \
        --arg etag "${_GH_LAST_ETAG:-}" --arg retry_after "${_GH_LAST_RETRY_AFTER:-}" \
        --arg remaining "${_GH_LAST_RATE_REMAINING:-}" --arg reset "${_GH_LAST_RATE_RESET:-}" \
        '{transport:$transport,http_code:$http_code,etag:$etag,retry_after:$retry_after,
          remaining:$remaining,reset:$reset}' > "$metadata_file" || return 8
    return "$status"
}

# Hash the exact endpoint, including its query. Replacing punctuation with an
# underscore aliases valid repositories, tags and branch filters. A bounded
# digest also supports endpoints longer than the filesystem's filename limit.
# Do not read the old lossy keys: their response/ETag identity is ambiguous.
_gh_cache_key() {
    local endpoint="$1" digest
    if command -v sha256sum >/dev/null 2>&1; then
        digest=$(printf '%s' "$endpoint" | sha256sum) || return 8
    elif command -v shasum >/dev/null 2>&1; then
        digest=$(printf '%s' "$endpoint" | shasum -a 256) || return 8
    else
        _gh_log_error "sha256sum or shasum is required for GitHub cache identities"
        return 3
    fi
    digest="${digest%% *}"
    [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || return 8
    printf 'v2-%s\n' "$digest"
}

# Get cached response if valid
# Usage: _gh_get_cache <endpoint>
# Returns: cached response on stdout if valid, empty if expired/missing
_gh_get_cache() {
    local endpoint="$1"
    local cache_key
    cache_key=$(_gh_cache_key "$endpoint") || return $?
    local cache_file="$GH_CACHE_DIR/${cache_key}.json"
    local meta_file="$GH_CACHE_DIR/${cache_key}.meta"

    if [[ ! -f "$cache_file" ]] || [[ ! -f "$meta_file" ]]; then
        return 1
    fi

    # Check TTL
    local cached_at
    cached_at=$(head -1 "$meta_file" 2>/dev/null || echo "0")
    local now
    now=$(date +%s)
    local age=$((now - cached_at))

    if [[ $age -gt $GH_CACHE_TTL ]]; then
        _gh_log_debug "Cache expired for $endpoint (age: ${age}s)"
        return 1
    fi

    _gh_log_debug "Cache hit for $endpoint (age: ${age}s)"
    cat "$cache_file"
    return 0
}

# Get cached response without TTL check (raw)
# Usage: _gh_get_cache_raw <endpoint>
_gh_get_cache_raw() {
    local endpoint="$1"
    local cache_key
    cache_key=$(_gh_cache_key "$endpoint") || return $?
    local cache_file="$GH_CACHE_DIR/${cache_key}.json"

    if [[ -f "$cache_file" ]]; then
        cat "$cache_file"
        return 0
    fi

    return 1
}
# Save response to cache
# Usage: _gh_set_cache <endpoint> <etag>
# Reads response from stdin
_gh_set_cache() {
    local endpoint="$1"
    local etag="${2:-}"
    local cache_key
    cache_key=$(_gh_cache_key "$endpoint") || return $?
    local cache_file="$GH_CACHE_DIR/${cache_key}.json"
    local meta_file="$GH_CACHE_DIR/${cache_key}.meta"

    gh_init_cache || return $?

    # Save response
    cat > "$cache_file" || return $?

    # Save metadata
    {
        date +%s
        echo "$etag"
    } > "$meta_file"
}

# Get ETag for cached response
_gh_get_etag() {
    local endpoint="$1"
    local cache_key
    cache_key=$(_gh_cache_key "$endpoint") || return $?
    local meta_file="$GH_CACHE_DIR/${cache_key}.meta"

    if [[ -f "$meta_file" ]]; then
        sed -n '2p' "$meta_file"
    fi
}

# Make GitHub API request
# Usage: gh_api <endpoint> [--method GET|POST|PATCH|DELETE] [--data <json>] [--no-cache] [--retain-response]
# Returns: JSON response on stdout, sets exit code
gh_api() (
    local endpoint=""
    local method="GET"
    local data=""
    local no_cache=false
    local retain_response=false

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --method|-X)
                [[ $# -ge 2 && -n "$2" ]] || return 4
                method="$2"
                shift 2
                ;;
            --data|-d)
                [[ $# -ge 2 ]] || return 4
                data="$2"
                shift 2
                ;;
            --post)
                [[ $# -ge 2 ]] || return 4
                method="POST"
                data="$2"
                shift 2
                ;;
            --no-cache)
                no_cache=true
                shift
                ;;
            --retain-response)
                retain_response=true
                shift
                ;;
            -*)
                _gh_log_error "Unknown option: $1"
                return 4
                ;;
            *)
                endpoint="$1"
                shift
                ;;
        esac
    done

    if [[ -z "$endpoint" ]]; then
        _gh_log_error "Usage: gh_api <endpoint>"
        return 4
    fi
    # gh accepts absolute endpoint URLs, which override --hostname. This
    # adapter's contract is a relative path under the public GitHub API, just
    # as in the curl transport; never let a URL change the credential audience.
    if [[ "$endpoint" == /* || "$endpoint" == *://* || "$endpoint" == *[[:cntrl:]]* ]]; then
        _gh_log_error "GitHub API endpoint must be a relative public-GitHub path"
        return 4
    fi
    local max_attempts="${GH_MAX_RETRIES:-3}" retry_delay="${GH_RETRY_DELAY:-5}" api_timeout
    api_timeout=$(_gh_api_timeout) || return $?
    if [[ ! "$max_attempts" =~ ^([1-9]|10)$ || ! "$retry_delay" =~ ^[0-9]{1,4}$ ]]; then
        _gh_log_error "Invalid API retry configuration"
        return 4
    fi
    retry_delay=$((10#$retry_delay))
    if ! command -v jq &>/dev/null; then
        _gh_log_error "jq is required for GitHub JSON responses"
        return 3
    fi

    # Strict draft finalization needs the original POST bytes, not a later
    # GET or reserialized stdout. Only this explicit draft-create operation
    # may retain its response, and its caller must supply an owner-only TMPDIR.
    if $retain_response; then
        if [[ "$method" != POST || ! "$endpoint" =~ ^repos/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/releases$ ]] ||
           ! jq -e 'type == "object" and .draft == true and
               (.tag_name | type == "string" and length > 0) and
               (.name | type == "string") and (.body | type == "string") and
               (.prerelease | type == "boolean")' <<< "$data" >/dev/null; then
            _gh_log_error "Response retention requires a draft release POST"
            return 4
        fi
        command -v python3 >/dev/null 2>&1 || return 3
        if ! _gh_response_retention_directory "${TMPDIR:-/tmp}"; then
            _gh_log_error "Response retention requires an owner-only, unlinked TMPDIR"
            return 4
        fi
    fi

    # Reset last response metadata before selecting either transport.
    _GH_LAST_HTTP_CODE=""
    _GH_LAST_ETAG=""

    # Check cache for GET requests
    if [[ "$method" == "GET" ]] && ! $no_cache; then
        local cached
        if cached=$(_gh_get_cache "$endpoint") &&
           jq -es 'length == 1' <<< "$cached" >/dev/null 2>&1; then
            echo "$cached"
            return 0
        fi
    fi

    # Try gh CLI first, then curl
    local response="" response_file metadata_file cleanup_command
    local exit_code using_curl rate_limited
    local retries=0
    response_file=$(mktemp "${TMPDIR:-/tmp}/dsr-api-response.XXXXXXXX") || return 8
    metadata_file=""
    printf -v cleanup_command 'rm -f -- %q' "$response_file"
    # Freeze the safely quoted local path before the subshell EXIT trap runs.
    # shellcheck disable=SC2064
    trap "$cleanup_command" EXIT
    trap 'exit 5' INT TERM
    metadata_file=$(mktemp "${TMPDIR:-/tmp}/dsr-api-metadata.XXXXXXXX") || return 8
    printf -v cleanup_command 'rm -f -- %q %q' "$response_file" "$metadata_file"
    # shellcheck disable=SC2064
    trap "$cleanup_command" EXIT

    while [[ $retries -lt $max_attempts ]]; do
        _GH_LAST_HTTP_CODE=""
        _GH_LAST_ETAG=""
        _GH_LAST_RETRY_AFTER=""
        _GH_LAST_RATE_REMAINING=""
        _GH_LAST_RATE_RESET=""
        # Clear both files before an attempt so an interrupted retry cannot
        # reuse a prior response or rejection status to repeat a mutation.
        : > "$response_file" || return 8
        : > "$metadata_file" || return 8
        exit_code=0
        using_curl=false
        run_with_timeout "$api_timeout" _gh_api_attempt "$endpoint" "$method" "$data" \
            "$no_cache" "$response_file" "$metadata_file" || exit_code=$?
        # Cancellation and supervisor failures are terminal even if partial
        # response text resembles a rate limit or a successful draft creation.
        if ((exit_code == 2 || exit_code == 3 || exit_code == 4 || exit_code >= 124)); then
            cat -- "$response_file"
            return "$exit_code"
        fi
        if ! jq -es 'length == 1 and (.[0] | type == "object" and
            (.transport | IN("auth","gh","curl")) and
            ([.http_code,.etag,.retry_after,.remaining,.reset] | all(.[]; type == "string")))' \
            "$metadata_file" >/dev/null; then
            _gh_log_error "GitHub attempt ended without complete transport metadata"
            return 8
        fi
        [[ "$(jq -r .transport "$metadata_file")" != curl ]] || using_curl=true
        _GH_LAST_HTTP_CODE=$(jq -r .http_code "$metadata_file") || return 8
        _GH_LAST_ETAG=$(jq -r .etag "$metadata_file") || return 8
        _GH_LAST_RETRY_AFTER=$(jq -r .retry_after "$metadata_file") || return 8
        _GH_LAST_RATE_REMAINING=$(jq -r .remaining "$metadata_file") || return 8
        _GH_LAST_RATE_RESET=$(jq -r .reset "$metadata_file") || return 8
        response=$(cat "$response_file") || return 8

        # A failed write may already have reached GitHub. Only an explicit
        # 403/429 rejection can authorize another attempt; arbitrary release
        # text mentioning rate limits is never evidence that a POST failed.
        rate_limited=false
        if ((exit_code != 0)); then
            if [[ "${_GH_LAST_HTTP_CODE:-}" == 429 ]] ||
               { [[ "${_GH_LAST_HTTP_CODE:-}" == 403 ]] &&
                 { [[ -n "${_GH_LAST_RETRY_AFTER:-}" || "${_GH_LAST_RATE_REMAINING:-}" == 0 ]] ||
                   _gh_is_rate_limited "$response"; }; }; then
                rate_limited=true
            elif [[ "$method" == GET && -z "${_GH_LAST_HTTP_CODE:-}" ]] &&
                 _gh_is_rate_limited "$response"; then
                # A failed read with no complete HTTP response may still report
                # a rate limit. Never apply this fallback to a mutation whose
                # rejection status and server cooldown cannot be established.
                rate_limited=true
            fi
        fi

        # Check for rate limit
        if [[ $exit_code -eq 0 ]]; then
            # Both transports can revalidate an expired cache with a 304.
            if [[ "${_GH_LAST_HTTP_CODE:-}" == "304" ]]; then
                local cached_raw
                if [[ "$method" == "GET" ]] && ! $no_cache &&
                   cached_raw=$(_gh_get_cache_raw "$endpoint") &&
                   jq -es 'length == 1' <<< "$cached_raw" >/dev/null 2>&1; then
                    local etag="${_GH_LAST_ETAG:-}"
                    [[ -n "$etag" ]] || etag=$(_gh_get_etag "$endpoint")
                    printf '%s\n' "$cached_raw" | _gh_set_cache "$endpoint" "$etag"
                    echo "$cached_raw"
                    return 0
                fi
                _gh_log_error "Unexpected 304 without a usable cached response for $endpoint"
                return 8
            fi
            if [[ "$method" == "GET" ]] &&
               ! jq -es 'length == 1' <<< "$response" >/dev/null 2>&1; then
                _gh_log_error "GitHub returned an invalid JSON response for $endpoint"
                return 8
            fi

            # Cache GET responses
            if [[ "$method" == "GET" ]] && ! $no_cache; then
                echo "$response" | _gh_set_cache "$endpoint" "${_GH_LAST_ETAG:-}"
            fi
            if $retain_response; then
                if ! jq -es --slurpfile request /dev/fd/3 '
                    ($request | length) == 1 and length == 1 and ($request[0] as $request | .[0] | type == "object" and
                    (.id | type == "number" and floor == . and . > 0 and . <= 9007199254740991) and
                    .draft == true and .assets == [] and
                    .tag_name == $request.tag_name and .name == $request.name and
                    .body == $request.body and .prerelease == $request.prerelease and
                    ($request.target_commitish == null or .target_commitish == $request.target_commitish))' \
                    3<<< "$data" "$response_file" >/dev/null; then
                    _gh_log_error "Draft POST did not return a valid original creation response"
                    return 8
                fi
                # Keep the exact mktemp file and its private descriptor identity.
                rm -f -- "$metadata_file" || return 8
                trap - EXIT
                _gh_log_debug "Retained draft creation response for $endpoint"
            fi
            echo "$response"
            return 0
        elif $rate_limited ||
             { [[ "$method" == "GET" ]] &&
               { [[ "${_GH_LAST_HTTP_CODE:-}" =~ ^(408|429|5[0-9][0-9])$ ]] ||
                 { $using_curl && [[ -z "${_GH_LAST_HTTP_CODE:-}" && $exit_code -ne 3 ]]; }; }; }; then
            retries=$((retries + 1))
            if [[ $retries -lt $max_attempts ]]; then
                _gh_retry_pause "$retry_delay" "$retries" "$rate_limited" || return $?
            fi
        else
            # Non-rate-limit error
            echo "$response"
            return $exit_code
        fi
    done

    _gh_log_error "API request failed after $max_attempts attempts"
    echo "$response"
    return 8
)

# Download one release asset by immutable GitHub asset ID into an explicit,
# previously absent destination. The response is binary, so it deliberately
# bypasses JSON caching while retaining the adapter's authenticated gh/curl
# transport cascade. A same-directory staging file plus hard link prevents a
# failed transfer from leaving partial destination bytes or clobbering a caller.
# One bounded download attempt includes authentication and token lookup, not
# just the binary transfer. Transport metadata never shares the binary stream.
_gh_download_asset_attempt() {
    local repo="$1" asset_id="$2" staged_file="$3" connect_timeout="$4" timeout="$5" maximum="${6:-}"
    local status=0 token=""
    local -a transfer_status=()
    printf 'auth\n' > "$staged_file.transport" || return 4
    _gh_check_cli_auth 2>/dev/null || status=$?
    if ((status == 0)); then
        printf 'gh\n' > "$staged_file.transport" || return 4
        (
            # A binary artifact is always a machine stream, even when the
            # operator normally forces gh colors, terminal output, or a pager.
            unset GH_FORCE_TTY || exit 4
            NO_COLOR=1 CLICOLOR=0 CLICOLOR_FORCE=0 GH_PAGER=cat \
                secrets_run_gh api "repos/$repo/releases/assets/$asset_id" --hostname github.com --include \
                -H "Accept: application/octet-stream" \
                -H "Cache-Control: no-cache, no-store, max-age=0" \
                -H "Pragma: no-cache" </dev/null
        ) 2>/dev/null | _gh_copy_download_body "$staged_file" "$maximum" true
        transfer_status=("${PIPESTATUS[@]}")
        # A bounded reader can close the pipe on overflow or malformed headers.
        # Only that expected SIGPIPE may yield to its result. Preserve real
        # cancellation/authentication even if EOF made the parser fail too.
        if ((transfer_status[0] != 0 && transfer_status[0] != 1 && transfer_status[0] != 141)); then
            return "${transfer_status[0]}"
        fi
        ((transfer_status[1] == 0)) || return "${transfer_status[1]}"
        return "${transfer_status[0]}"
    elif ((status == 1)); then
        printf 'curl\n' > "$staged_file.transport" || return 4
        token=$(_gh_resolve_token) || return $?
        local curl_status=0
        if [[ -z "$maximum" ]]; then
            curl -fLsS --connect-timeout "$connect_timeout" --max-time "$timeout" \
                -H "Accept: application/octet-stream" \
                -H "Authorization: Bearer $token" \
                -H "X-GitHub-Api-Version: 2022-11-28" \
                -H "Cache-Control: no-cache, no-store, max-age=0" \
                -H "Pragma: no-cache" \
                -D "$staged_file.headers" -w '%{http_code}' -o "$staged_file" \
                "https://api.github.com/repos/$repo/releases/assets/$asset_id" > "$staged_file.http" || curl_status=$?
        else
            # FD3 carries only body bytes. Curl's HTTP status and headers keep
            # their original channels, including after a failed/redirected read.
            curl -fLsS --connect-timeout "$connect_timeout" --max-time "$timeout" \
                -H "Accept: application/octet-stream" \
                -H "Authorization: Bearer $token" \
                -H "X-GitHub-Api-Version: 2022-11-28" \
                -H "Cache-Control: no-cache, no-store, max-age=0" \
                -H "Pragma: no-cache" \
                -D "$staged_file.headers" -w '%{http_code}' -o /dev/fd/3 \
                "https://api.github.com/repos/$repo/releases/assets/$asset_id" \
                3>&1 > "$staged_file.http" |
                _gh_copy_download_body "$staged_file" "$maximum"
            transfer_status=("${PIPESTATUS[@]}")
            ((transfer_status[1] == 0)) || return "${transfer_status[1]}"
            curl_status="${transfer_status[0]}"
        fi
        # Only classify curl's status here. A credential lookup above can
        # genuinely be cancelled with the same numeric exit.
        ((curl_status != 2)) || return 3
        return "$curl_status"
    else
        return "$status"
    fi
}

# Bound real bytes even when a response is chunked or advertises a false length.
# gh --include emits its one final status/header block before the body. Split
# that block without ever interpreting artifact bytes, including a body starting
# with HTTP/. HTTP errors have separate bounded evidence; they cannot consume a
# small checksum/signature payload budget and become a false size refusal.
# Closing the pipe on payload overflow stops the producer. Exit 63 remains a
# definitive payload size refusal, never a retryable transport failure.
_gh_copy_download_body() {
    python3 -I -c '
import os
import re
import sys

class BodyTooLarge(Exception):
    pass

class InvalidResponse(Exception):
    pass

def create(path):
    return os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600), "wb")

def header_line(value):
    if not value.endswith(b"\n"):
        raise InvalidResponse()
    value = value[:-2] if value.endswith(b"\r\n") else value[:-1]
    if any(c < 32 and c != 9 or c == 127 for c in value):
        raise InvalidResponse()
    return value

try:
    remaining = int(sys.argv[2]) if sys.argv[2] else None
    stream = sys.stdin.buffer
    if sys.argv[3] == "true":
        # gh prints the response after following redirects. Do not search for
        # additional status lines in its body: those may be literal file bytes.
        first = stream.readline(65537)
        if not first:
            # A failed CLI can have no HTTP response. Its raw exit status
            # decides whether to retry; success without headers is refused.
            sys.exit(0)
        if len(first) > 65536:
            raise InvalidResponse()
        match = re.fullmatch(rb"HTTP/[0-9]+(?:\.[0-9]+)?[ \t]+([1-5][0-9]{2})(?:[ \t]+([^\r\n]*))?", header_line(first))
        if match is None or match[1].startswith(b"1") or (match[2] or b"").lower() == b"connection established":
            raise InvalidResponse()
        code = match[1]
        headers = bytearray(first)
        while True:
            line = stream.readline(65537 - len(headers))
            if not line or len(headers) + len(line) > 65536:
                raise InvalidResponse()
            headers.extend(line)
            value = header_line(line)
            if not value:
                break
            field, separator, value = value.partition(b":")
            if not separator or re.fullmatch(rb"[!#$%&\x27*+\-.^_\x60|~0-9A-Za-z]+", field) is None:
                raise InvalidResponse()
        with create(sys.argv[1] + ".headers") as output:
            output.write(headers)
        with create(sys.argv[1] + ".http") as output:
            output.write(code + b"\n")
        if not code.startswith(b"2"):
            # Keep at most 64 KiB for structured secondary-rate-limit evidence.
            # Drain the request inside its existing owned deadline, without
            # retaining an unbounded error page or charging it to payload size.
            retained = 0
            truncated = False
            with create(sys.argv[1] + ".error") as output:
                while True:
                    block = stream.read1(65536)
                    if not block:
                        break
                    selected = block[:65536 - retained]
                    truncated = truncated or len(selected) != len(block)
                    output.write(selected)
                    retained += len(selected)
                if truncated:
                    # A valid JSON prefix is not the complete server error.
                    output.truncate(0)
            sys.exit(0)
    with create(sys.argv[1]) as output:
        while True:
            block = stream.read1(65536 if remaining is None else min(65536, remaining + 1))
            if not block:
                break
            output.write(block if remaining is None else block[:remaining])
            if remaining is not None:
                if len(block) > remaining:
                    raise BodyTooLarge()
                remaining -= len(block)
except InvalidResponse:
    print("[github] Missing or invalid GitHub asset HTTP response", file=sys.stderr)
    sys.exit(8)
except BodyTooLarge:
    print("[github] Release asset body exceeds the selected byte limit", file=sys.stderr)
    sys.exit(63)
except (OSError, ValueError):
    print("[github] Cannot retain bounded release asset body", file=sys.stderr)
    sys.exit(23)
' "$1" "$2" "${3:-false}"
}

# Keep publication in a separate helper so Bash can safely serialize the
# exported downloader without a heredoc nested in a conditional command.
_gh_publish_download() {
    python3 - "$1" "$2" <<'PY'
import os
import sys

try:
    os.link(sys.argv[1], sys.argv[2], follow_symlinks=False)
except OSError as error:
    print(f"[github] Cannot publish downloaded asset: {error}", file=sys.stderr)
    raise SystemExit(1)
PY
}

# Download exact binary bytes without exposing partial files at destination.
# GH_DOWNLOAD_TIMEOUT bounds each complete auth/transfer attempt (default 900s),
# with a separate curl connection bound (GH_DOWNLOAD_CONNECT_TIMEOUT, 15s).
# An optional fourth argument bounds the actual body bytes, independently of
# HTTP framing. Final exact size/hash verification remains the caller's duty.
# Python 3 is required for literal, atomic no-clobber publication via os.link.
gh_download_release_asset() {
    local repo="${1:-}"
    local asset_id="${2:-}"
    local destination="${3:-}"
    local maximum="${4:-}"
    local destination_parent staging_dir staged_file
    local status=0 attempt=0 transport http_code headers retryable rate_limited
    local max_attempts="${GH_MAX_RETRIES:-3}"
    local retry_delay="${GH_RETRY_DELAY:-5}"
    local timeout="${GH_DOWNLOAD_TIMEOUT:-900}" connect_timeout="${GH_DOWNLOAD_CONNECT_TIMEOUT:-15}"
    local _GH_LAST_RETRY_AFTER="" _GH_LAST_RATE_REMAINING="" _GH_LAST_RATE_RESET=""

    if [[ ! "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ || \
          ! "$asset_id" =~ ^[1-9][0-9]*$ || -z "$destination" || $# -gt 4 ]]; then
        _gh_log_error "Invalid release asset download arguments"
        return 4
    fi
    if [[ $# -eq 4 ]] && { [[ ! "$maximum" =~ ^(0|[1-9][0-9]{0,15})$ ]] ||
                            ((maximum > 9007199254740991)); }; then
        _gh_log_error "Invalid release asset byte limit"
        return 4
    fi
    [[ "$destination" == /* ]] || destination="./$destination"
    destination_parent="${destination%/*}"
    [[ "$destination_parent" == "$destination" ]] && destination_parent="."
    if [[ ! -d "$destination_parent" || -L "$destination_parent" || \
          -e "$destination" || -L "$destination" ]]; then
        _gh_log_error "Release asset destination must be absent in a regular directory: $destination"
        return 4
    fi

    if [[ ! "$max_attempts" =~ ^([1-9]|10)$ || ! "$retry_delay" =~ ^[0-9]{1,4}$ ||
          ! "$timeout" =~ ^[1-9][0-9]{0,5}$ || ! "$connect_timeout" =~ ^[1-9][0-9]{0,4}$ ]]; then
        _gh_log_error "Invalid download retry/timeout configuration"
        return 4
    fi
    retry_delay=$((10#$retry_delay))
    if ! command -v python3 >/dev/null 2>&1; then
        _gh_log_error "Python 3 is required for atomic release asset downloads"
        return 3
    fi

    while ((attempt < max_attempts)); do
        attempt=$((attempt + 1))
        status=0
        staging_dir=$(mktemp -d \
            "$destination_parent/.dsr-asset-download.XXXXXX") || return 4
        staged_file="$staging_dir/asset"

        run_with_timeout "$timeout" _gh_download_asset_attempt "$repo" "$asset_id" \
            "$staged_file" "$connect_timeout" "$timeout" "$maximum" || status=$?
        transport=$(cat "$staged_file.transport" 2>/dev/null) || transport=""
        http_code="" headers=""
        _GH_LAST_RETRY_AFTER="" _GH_LAST_RATE_REMAINING="" _GH_LAST_RATE_RESET=""
        if [[ "$transport" == curl || "$transport" == gh ]]; then
            http_code=$(cat "$staged_file.http" 2>/dev/null) || http_code=""
            headers=$(cat "$staged_file.headers" 2>/dev/null) || headers=""
            _GH_LAST_RETRY_AFTER=$(_gh_response_header retry-after "$headers")
            _GH_LAST_RATE_REMAINING=$(_gh_response_header x-ratelimit-remaining "$headers")
            _GH_LAST_RATE_RESET=$(_gh_response_header x-ratelimit-reset "$headers")
            if ((status == 0)) && [[ ! "$http_code" =~ ^2[0-9][0-9]$ ]]; then
                status=22
                [[ "$http_code" =~ ^[1-5][0-9][0-9]$ ]] || status=8
            fi
        fi

        if [[ $status -eq 0 && ( ! -f "$staged_file" || -L "$staged_file" ) ]]; then
            status=1
        fi
        if [[ $status -eq 0 ]]; then
            break
        fi

        # Classify completed HTTP evidence before discarding private staging.
        # A generic gh exit 1 does not distinguish 404/authorization failures
        # from throttling or a broken connection. Preserve terminal statuses,
        # and apply the same cooldown policy used by the JSON/curl adapters.
        retryable=false rate_limited=false
        if [[ "$transport" == gh && ( "$status" == 1 || "$status" == 22 ) ]]; then
            if [[ "$http_code" == 429 ]] ||
               { [[ "$http_code" == 403 ]] &&
                 { [[ -n "$_GH_LAST_RETRY_AFTER" || "$_GH_LAST_RATE_REMAINING" == 0 ]] ||
                   _gh_is_rate_limited --file "$staged_file.error"; }; }; then
                retryable=true rate_limited=true
            elif [[ "$http_code" =~ ^(408|5[0-9][0-9])$ ]] ||
                 { [[ "$status" == 1 && ( -z "$http_code" || "$http_code" == 2* ) ]]; }; then
                retryable=true
            fi
        elif [[ "$transport" == curl ]]; then
            case "$status" in
                5|6|7|16|18|28|35|52|55|56|92|95) retryable=true ;;
                22)
                    if [[ "$http_code" == 429 ]] ||
                       { [[ "$http_code" == 403 ]] &&
                         [[ -n "$_GH_LAST_RETRY_AFTER" || "$_GH_LAST_RATE_REMAINING" == 0 ]]; }; then
                        retryable=true rate_limited=true
                    elif [[ "$http_code" =~ ^(408|5[0-9][0-9])$ ]]; then
                        retryable=true
                    fi
                    ;;
            esac
        fi
        rm -f -- "$staged_file" "$staged_file.headers" "$staged_file.http" "$staged_file.transport" "$staged_file.error"
        rmdir -- "$staging_dir" 2>/dev/null || true
        $retryable || break
        if ((attempt < max_attempts)); then
            # Staging was already removed. Preserve a cancelled wait without
            # confusing its typed exit 5 with curl's proxy lookup failure.
            _gh_retry_pause "$retry_delay" "$attempt" "$rate_limited" || return $?
        fi
    done

    if [[ $status -eq 0 ]]; then
        # os.link treats the destination literally. ln (and some BSD link
        # implementations) can descend into a directory created during a race.
        if ! _gh_publish_download "$staged_file" "$destination"; then
            status=1
        fi
    fi

    rm -f -- "$staged_file" "$staged_file.headers" "$staged_file.http" "$staged_file.transport" "$staged_file.error"
    rmdir -- "$staging_dir" 2>/dev/null || true
    if [[ $status -eq 0 ]]; then
        return 0
    fi

    _gh_log_error "Failed to download GitHub release asset ID $asset_id after $attempt attempt(s)"
    [[ "$transport" != curl || "$status" != 5 ]] || return 8
    return "$status"
}

# Fetch and normalize one repository-owned immutable-tag ruleset. Repository
# and ruleset numeric IDs prevent redirects or transfers from being accepted.
# The current history version prevents an edit-and-revert from satisfying an
# older frozen receipt. Missing bypass fields are redaction, not evidence that
# bypass is impossible.
# Usage: gh_get_immutable_tag_ruleset_receipt <owner/repo> <repository-id> <ruleset-id> <tag>
gh_get_immutable_tag_ruleset_receipt() {
    local repo="${1:-}"
    local repository_id="${2:-}"
    local ruleset_id="${3:-}"
    local tag="${4:-}"
    local ruleset_endpoint history_endpoint expected_self
    local repository_json ruleset_before history_list history_version_id
    local history_version ruleset_after receipt request_status

    if [[ ! "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ || \
          ! "$repository_id" =~ ^[1-9][0-9]*$ || \
          ! "$ruleset_id" =~ ^[1-9][0-9]*$ || \
          ! "$tag" =~ ^v[A-Za-z0-9._+-]+$ ]]; then
        _gh_log_error "Invalid immutable tag-ruleset arguments"
        return 4
    fi
    if ! command -v jq &>/dev/null; then
        _gh_log_error "jq is required for immutable tag-ruleset verification"
        return 3
    fi

    ruleset_endpoint="repos/$repo/rulesets/$ruleset_id?includes_parents=false"
    history_endpoint="repos/$repo/rulesets/$ruleset_id/history"
    expected_self="https://api.github.com/repos/$repo/rulesets/$ruleset_id"
    repository_json=$(gh_api "repos/$repo" --no-cache 2>/dev/null) || {
        request_status=$?
        _gh_log_error "Could not bind GitHub repository identity for $repo"
        if _gh_operation_interrupted "$request_status"; then return "$request_status"; fi
        return 1
    }
    ruleset_before=$(gh_api "$ruleset_endpoint" --no-cache 2>/dev/null) || {
        request_status=$?
        _gh_log_error "Could not fetch immutable tag ruleset $ruleset_id for $repo"
        if _gh_operation_interrupted "$request_status"; then return "$request_status"; fi
        return 1
    }
    history_list=$(gh_api "$history_endpoint?per_page=100&page=1" \
        --no-cache 2>/dev/null) || {
        request_status=$?
        _gh_log_error "Could not fetch immutable tag-ruleset history"
        if _gh_operation_interrupted "$request_status"; then return "$request_status"; fi
        return 1
    }
    history_version_id=$(jq -er '
        if type == "array" and length > 0 and
           (.[0].version_id | type == "number" and floor == . and . > 0)
        then .[0].version_id
        else error("missing current ruleset history version")
        end
    ' <<< "$history_list" 2>/dev/null) || {
        _gh_log_error "GitHub returned no unambiguous current tag-ruleset history version"
        return 1
    }
    history_version=$(gh_api "$history_endpoint/$history_version_id" \
        --no-cache 2>/dev/null) || {
        request_status=$?
        _gh_log_error "Could not fetch current immutable tag-ruleset history state"
        if _gh_operation_interrupted "$request_status"; then return "$request_status"; fi
        return 1
    }
    ruleset_after=$(gh_api "$ruleset_endpoint" --no-cache 2>/dev/null) || {
        request_status=$?
        _gh_log_error "Could not re-fetch immutable tag ruleset $ruleset_id for $repo"
        if _gh_operation_interrupted "$request_status"; then return "$request_status"; fi
        return 1
    }

    if ! receipt=$(jq -nceS \
        --arg repo "$repo" \
        --arg tag "$tag" \
        --argjson repository_id "$repository_id" \
        --argjson ruleset_id "$ruleset_id" \
        --argjson history_version_id "$history_version_id" \
        --arg expected_self "$expected_self" \
        --argjson repository "$repository_json" \
        --argjson before "$ruleset_before" \
        --argjson history_list "$history_list" \
        --argjson history "$history_version" \
        --argjson after "$ruleset_after" '
        def timestamp:
            type == "string" and
            test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]+)?(Z|[+-][0-9]{2}:[0-9]{2})$");
        def nonempty_string:
            type == "string" and length > 0;
        def policy:
            {
                id,
                name,
                source,
                source_type,
                target,
                enforcement,
                bypass_actors,
                conditions: {
                    ref_name: {
                        include: (.conditions.ref_name.include | sort),
                        exclude: (.conditions.ref_name.exclude | sort)
                    }
                },
                rules: (.rules | sort_by(.type))
            };
        def live_policy:
            policy + {current_user_can_bypass};
        def valid_policy:
            type == "object" and
            .id == $ruleset_id and
            .source == $repo and
            .source_type == "Repository" and
            .target == "tag" and
            .enforcement == "active" and
            .bypass_actors == [] and
            (.conditions | type) == "object" and
            (.conditions.ref_name | type) == "object" and
            (.conditions.ref_name.include | type) == "array" and
            ((.conditions.ref_name.include | sort) == ["refs/tags/v*"]) and
            .conditions.ref_name.exclude == [] and
            (.rules | type) == "array" and
            all(.rules[]; type == "object" and (.type | type == "string")) and
            (([.rules[].type] | unique | length) == (.rules | length)) and
            (([.rules[] | select(.type == "update")] | length) == 1) and
            (([.rules[] | select(.type == "deletion")] | length) == 1);
        def valid_live_policy:
            valid_policy and .current_user_can_bypass == "never";
        def direct_identity:
            {
                node_id,
                created_at,
                updated_at,
                self: ._links.self.href,
                policy: live_policy
            };

        if ($repository | type) != "object" or
           $repository.id != $repository_id or
           $repository.full_name != $repo or
           (($repository.node_id | nonempty_string) | not) or
           (($before | valid_live_policy) | not) or
           (($after | valid_live_policy) | not) or
           (($before.node_id | nonempty_string) | not) or
           (($before.created_at | timestamp) | not) or
           (($before.updated_at | timestamp) | not) or
           $before._links.self.href != $expected_self or
           (($before | direct_identity) != ($after | direct_identity)) or
           ($history_list | type) != "array" or
           ($history_list | length) == 0 or
           (($history_list | map(.version_id) | unique | length) != ($history_list | length)) or
           $history_list[0].version_id != $history_version_id or
           (($history_list[0].updated_at | timestamp) | not) or
           ($history | type) != "object" or
           $history.version_id != $history_version_id or
           $history.updated_at != $history_list[0].updated_at or
           (($history.state | valid_policy) | not) or
           (($history.state | policy) != ($before | policy))
        then error("ruleset does not prove immutable release tags")
        else {
            schema: "dsr.github_tag_ruleset_receipt.v1",
            tag: $tag,
            repository: {
                id: $repository.id,
                node_id: $repository.node_id,
                full_name: $repository.full_name
            },
            ruleset: {
                node_id: $before.node_id,
                created_at: $before.created_at,
                updated_at: $before.updated_at,
                self: $before._links.self.href,
                history: {
                    version_id: $history.version_id,
                    updated_at: $history.updated_at
                },
                policy: ($before | live_policy)
            }
        }
        end
    ' 2>/dev/null); then
        _gh_log_error "GitHub ruleset $ruleset_id does not prove immutable refs/tags/v* for $repo"
        return 1
    fi

    printf '%s\n' "$receipt"
}

# Make API request using gh CLI
_gh_api_with_gh() {
    local endpoint="$1"
    local method="$2"
    local data="$3"
    local no_cache="${4:-false}"

    # Keep HTTP status and cooldown headers for the common retry policy. Body
    # text alone cannot establish that GitHub rejected a release mutation, and
    # dropping Retry-After would repeat throttled reads before their deadline.
    local gh_args=(api "$endpoint" --hostname github.com -X "$method" --include)
    if $no_cache; then
        gh_args+=(
            -H "Cache-Control: no-cache, no-store, max-age=0"
            -H "Pragma: no-cache"
        )
    elif [[ "$method" == GET ]]; then
        local etag
        etag=$(_gh_get_etag "$endpoint")
        [[ -z "$etag" ]] || gh_args+=(-H "If-None-Match: $etag")
    fi

    if [[ -n "$data" ]]; then
        gh_args+=(--input -)
    fi
    local raw status=0 response_status=0
    # The sentinel preserves trailing body bytes, including empty 204/304
    # responses and the exact original draft response retained by gh_api.
    raw=$(
        # Machine-readable headers and exact response bytes must not inherit
        # the operator's terminal colors, JSON pretty printing, or pager.
        unset GH_FORCE_TTY || exit 4
        NO_COLOR=1 CLICOLOR=0 CLICOLOR_FORCE=0 GH_PAGER=cat \
            secrets_run_gh "${gh_args[@]}" < <(printf '%s' "$data") 2>/dev/null
        status=$?; printf '\034'; exit "$status") || status=$?
    raw="${raw%$'\034'}"
    if ((status != 0 && status != 1)); then
        # Cancellation/authentication/supervisor errors stay terminal even if
        # stdout happens to contain a complete, retryable HTTP error response.
        printf '%s' "$raw"
        return "$status"
    fi
    if [[ "$raw" != HTTP/* ]]; then
        printf '%s' "$raw"
        # A transport failure may have no response. A successful --include
        # invocation without headers cannot establish a successful API call.
        ((status != 0)) || return 8
        return "$status"
    fi
    _gh_api_parse_response "$raw" || response_status=$?
    # gh reports HTTP errors as 1. Preserve that public status while passing
    # the parsed HTTP code to gh_api, which alone decides whether to retry.
    # A failed CLI with a 2xx body still has an uncertain outcome.
    ((status == 0)) || return "$status"
    return "$response_status"
}

# Make API request using curl
_gh_api_with_curl() {
    local endpoint="$1"
    local method="$2"
    local data="$3"
    local no_cache="${4:-false}"

    local url="https://api.github.com/$endpoint"
    # Resolve via the shared cascade so DSR_GH_TOKEN and `gh auth token`
    # work on this path too, not just bare $GITHUB_TOKEN. The callers
    # own the entire authentication/transfer deadline. Resolve once within
    # that attempt and refuse an empty token before sending a request.
    local gh_token auth_status
    if gh_token=$(_gh_resolve_token); then :; else
        auth_status=$?
        _GH_LAST_HTTP_CODE=""
        _GH_LAST_ETAG=""
        if _gh_operation_interrupted "$auth_status"; then return "$auth_status"; fi
        return 3
    fi
    local curl_args=(
        -s
        -S
        --connect-timeout 15
        --max-time "${GH_API_TIMEOUT:-60}"
        -X "$method"
        -H "Accept: application/vnd.github+json"
        -H "Authorization: Bearer $gh_token"
        -H "X-GitHub-Api-Version: 2022-11-28"
    )
    if $no_cache; then
        curl_args+=(
            -H "Cache-Control: no-cache, no-store, max-age=0"
            -H "Pragma: no-cache"
        )
    fi

    # Add ETag if available
    local etag=""
    if [[ "$method" == "GET" ]] && ! $no_cache; then
        etag=$(_gh_get_etag "$endpoint")
        if [[ -n "$etag" ]]; then
            curl_args+=(-H "If-None-Match: $etag")
        fi
    fi

    if [[ -n "$data" ]]; then
        # JSON may contain large release notes. Stream the exact request bytes
        # rather than exposing them to exec's per-argument size limit. Binary
        # stdin preserves newlines and literal leading @ characters as data.
        curl_args+=(--data-binary @-)
    fi

    local raw
    local curl_status=0
    # Preserve trailing header separators on body-less 204/304 responses.
    # Command substitution otherwise strips the final newline in CRLFCRLF.
    raw=$(curl -D - "${curl_args[@]}" "$url" < <(printf '%s' "$data"); curl_status=$?; printf '\034'; exit "$curl_status") || curl_status=$?
    raw="${raw%$'\034'}"
    if [[ $curl_status -ne 0 ]]; then
        _GH_LAST_HTTP_CODE=""
        _GH_LAST_ETAG=""
        # curl 2 is a local initialization error; gh 2 means cancelled.
        ((curl_status != 2)) || return 3
        return "$curl_status"
    fi

    _gh_api_parse_response "$raw"
}

# Both transports expose a final HTTP response followed by untouched JSON
# bytes. curl can also include proxy CONNECT and interim 1xx responses. Only
# the final complete header block supplies cache and retry metadata; never
# search a JSON body for an HTTP status or strip its trailing newlines.
_gh_api_parse_response() {
    local body="$1" headers status_line http_code etag
    http_code=""
    while [[ "$body" == HTTP/* ]]; do
        if [[ "$body" == *$'\r\n\r\n'* ]]; then
            headers="${body%%$'\r\n\r\n'*}"
            body="${body#*$'\r\n\r\n'}"
        elif [[ "$body" == *$'\n\r\n'* ]]; then
            # gh prints its status line with LF, then a CRLF separator. With
            # no header fields (for example a 204), that is the whole block.
            headers="${body%%$'\n\r\n'*}"
            body="${body#*$'\n\r\n'}"
        elif [[ "$body" == *$'\n\n'* ]]; then
            headers="${body%%$'\n\n'*}"
            body="${body#*$'\n\n'}"
        else
            _gh_log_error "Incomplete GitHub HTTP response"
            return 8
        fi
        status_line="${headers%%$'\n'*}"
        if [[ ! "$status_line" =~ ^HTTP/[0-9.]+[[:space:]]([1-5][0-9][0-9])([[:space:]]|$) ]]; then
            _gh_log_error "Invalid GitHub HTTP status line"
            return 8
        fi
        http_code="${BASH_REMATCH[1]}"
        etag=$(_gh_response_header etag "$headers")
    done
    if [[ -z "$http_code" || "$http_code" == 1* ||
          "$status_line" == *"Connection established"* ]]; then
        _gh_log_error "Missing final GitHub HTTP response"
        return 8
    fi

    _GH_LAST_HTTP_CODE="${http_code:-}"
    _GH_LAST_ETAG="${etag:-}"
    _GH_LAST_RETRY_AFTER=$(_gh_response_header retry-after "$headers")
    _GH_LAST_RATE_REMAINING=$(_gh_response_header x-ratelimit-remaining "$headers")
    _GH_LAST_RATE_RESET=$(_gh_response_header x-ratelimit-reset "$headers")

    printf '%s' "$body"
    [[ "$http_code" == 2* || "$http_code" == "304" ]] && return 0
    return 22
}

# Read the last occurrence of a response header, accepting case and optional
# whitespace variations. Called only on headers, never the JSON body.
_gh_response_header() {
    printf '%s\n' "$2" | awk -v wanted="$1" '
        index($0, ":") > 0 && tolower(substr($0, 1, index($0, ":") - 1)) == wanted {
            sub(/^[^:]*:[ \t]*/, ""); sub(/[ \t\r]+$/, ""); value=$0
        }
        END {if (value != "") print value}
    '
}

# Honor GitHub backoff before another request, including reconciliation GETs.
# Long server cooldowns return NETWORK_ERROR rather than sleeping indefinitely
# or retrying early. GH_MAX_RETRY_WAIT (seconds, default 300) bounds the pause.
_gh_retry_pause() {
    local base="$1" attempt="$2" rate_limited="${3:-false}"
    local ceiling="${GH_MAX_RETRY_WAIT:-300}" floor=0 now
    [[ "$ceiling" =~ ^[0-9]{1,5}$ ]] || return 4
    ceiling=$((10#$ceiling))
    local wait_time=$((base * (1 << (attempt - 1))))
    if [[ -n "${_GH_LAST_RETRY_AFTER:-}" ]]; then
        [[ "$_GH_LAST_RETRY_AFTER" =~ ^[0-9]{1,9}$ ]] || {
            _gh_log_error "Unusable Retry-After header; refusing an early retry"
            return 8
        }
        floor=$((10#$_GH_LAST_RETRY_AFTER))
    elif [[ "${_GH_LAST_RATE_REMAINING:-}" == "0" ]]; then
        [[ "${_GH_LAST_RATE_RESET:-}" =~ ^[0-9]{1,12}$ ]] || return 8
        now=$(date +%s) || return 8
        floor=$((10#$_GH_LAST_RATE_RESET - now))
        ((floor > 0)) || floor=0
    elif $rate_limited; then
        floor=$((60 * (1 << (attempt - 1))))
    fi
    ((wait_time >= floor)) || wait_time="$floor"
    if ((wait_time > ceiling)); then
        _gh_log_warn "GitHub retry requires ${wait_time}s; exceeds GH_MAX_RETRY_WAIT=${ceiling}s"
        return 8
    fi
    _gh_log_warn "Retrying after ${wait_time}s (attempt $attempt)"
    sleep "$wait_time" || return 5
}

# Recognize GitHub's top-level rate-limit error, not arbitrary payload text.
# This classifies the body only; mutation retries also require an HTTP status.
# --file reads bounded download error evidence without putting arbitrary body
# bytes in Bash (which cannot preserve NULs).
_gh_is_rate_limited() {
    local response="${1:-}"
    local -a inputs=()
    if [[ $# == 2 && "$response" == --file ]]; then
        inputs=("$2")
    elif [[ $# != 1 ]]; then
        return 4
    fi
    jq -es 'length == 1 and (.[0] | type == "object" and
        any(.message, .error; type == "string" and
            test("^(API rate limit exceeded|rate limit exceeded|You have exceeded (a secondary|the) rate limit)([[:space:][:punct:]]|$)"; "i")))' \
        ${inputs[@]+"${inputs[@]}"} <<< "$response" >/dev/null 2>&1
}

# ============================================================================
# HIGH-LEVEL API HELPERS
# ============================================================================

# List workflow runs for a repository
# Usage: gh_workflow_runs <owner/repo> [--workflow <name>] [--status <status>] [--limit <n>]
gh_workflow_runs() {
    local repo=""
    local workflow=""
    local status=""
    local limit=20

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --workflow|-w)
                workflow="$2"
                shift 2
                ;;
            --status|-s)
                status="$2"
                shift 2
                ;;
            --limit|-l)
                limit="$2"
                shift 2
                ;;
            *)
                repo="$1"
                shift
                ;;
        esac
    done

    if [[ -z "$repo" ]]; then
        _gh_log_error "Usage: gh_workflow_runs <owner/repo>"
        return 4
    fi

    # Validate status parameter (GitHub API enum)
    if [[ -n "$status" ]]; then
        case "$status" in
            queued|in_progress|completed)
                ;;
            *)
                _gh_log_error "Invalid status: $status"
                return 4
                ;;
        esac
    fi

    # Validate limit is numeric
    if [[ ! "$limit" =~ ^[0-9]+$ ]]; then
        _gh_log_error "Invalid limit: $limit (must be numeric)"
        return 4
    fi

    local endpoint=""
    if [[ -n "$workflow" ]]; then
        # Validate workflow contains only safe filename characters
        if [[ ! "$workflow" =~ ^[a-zA-Z0-9._/-]+$ ]]; then
            _gh_log_error "Invalid workflow name: $workflow"
            return 4
        fi
        endpoint="repos/$repo/actions/workflows/$workflow/runs?per_page=$limit"
    else
        endpoint="repos/$repo/actions/runs?per_page=$limit"
    fi
    [[ -n "$status" ]] && endpoint+="&status=$status"

    gh_api "$endpoint"
}

# Monitoring may retry ordinary unavailable reads, but an interrupted
# inspection withdraws every candidate from that poll. The timeout supervisor
# reserves 124/125/137 for deadlines or supervision failures; unlike an
# unsupervised fallback child, status 137 here does not identify cancellation.
# Use only on adapter statuses, never raw curl errors (curl 5 is DNS).
_gh_monitoring_interrupted() {
    local status="${1:-0}"
    [[ "$status" =~ ^(0|[1-9][0-9]{0,2})$ ]] || return 1
    ((status == 2 || status == 5 ||
      (status >= 129 && status <= 255 && status != 137)))
}

# Workflow JSON parsers run outside the transport deadline. jq's semantic
# error (5) is unavailable evidence, while even SIGKILL (137) here withdraws
# the entire poll. Buffer stdout so a stopped parser cannot leak a prefix.
_gh_workflow_jq() {
    local output status=0
    output=$(jq "$@") || status=$?
    if ((status >= 129 && status <= 255)); then return 5; fi
    ((status == 0)) || return 8
    printf '%s\n' "$output"
}

# Enumerate active runs for throttle detection. Filter before paginating so
# completed runs cannot hide an older queue. GitHub limits filtered searches
# to 1,000 results per search. Split a larger status inventory by creation
# time, requiring complete, disjoint results before returning any records.
# Usage: gh_workflow_active_runs <owner/repo> [--workflow <name>] [--recent-completed <now-epoch>]
gh_workflow_active_runs() {
    local repo="${1:-}" workflow="" recent_completed=""
    [[ $# -gt 0 ]] && shift
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --workflow|-w)
                [[ $# -ge 2 && -n "$2" ]] || return 4
                workflow="$2"
                shift 2
                ;;
            --recent-completed)
                [[ "${2:-}" =~ ^[1-9][0-9]{3,10}$ ]] || return 4
                recent_completed="$2"
                shift 2
                ;;
            *) _gh_log_error "Unknown active-run option: $1"; return 4 ;;
        esac
    done
    if [[ ! "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] ||
       { [[ -n "$workflow" ]] && [[ ! "$workflow" =~ ^[a-zA-Z0-9._/-]+$ ]]; }; then
        _gh_log_error "Invalid repository or workflow for active-run listing"
        return 4
    fi

    local endpoint="repos/$repo/actions/runs"
    [[ -n "$workflow" ]] && endpoint="repos/$repo/actions/workflows/$workflow/runs"
    local runs='[]' status window_runs window_requests
    for status in queued in_progress; do
        window_requests=0
        _gh_workflow_active_window "$endpoint" "$status" "" "" || return $?
        # A queued run may start between queries. Prefer its later
        # in_progress record and start time, retaining one record per run ID.
        runs=$(printf '%s\n' "$runs" "$window_runs" | _gh_workflow_jq -sc '
            add | reduce .[] as $run ({}; .[$run.id | tostring] = $run) | [.[]]') || return $?
    done
    if [[ -z "$recent_completed" ]]; then
        _gh_workflow_jq -c '{total_count: length, workflow_runs: .}' <<< "$runs"
        return
    fi
    # The workflow-runs API accepts the completed status filter, but not a
    # startup_failure conclusion filter. Bound discovery to newly created
    # runs, and admit only the exact conclusion from the complete inventory.
    local bounds lower upper completed_status=0
    bounds=$(_gh_workflow_jq -nr --argjson now "$recent_completed" \
        '[$now - 3600,$now] | map(todateiso8601) | @tsv') || return $?
    IFS=$'\t' read -r lower upper <<< "$bounds"
    window_requests=0
    _gh_workflow_active_window "$endpoint" completed "$lower" "$upper" || completed_status=$?
    if ((completed_status != 0)); then
        ((completed_status != 5)) || return 5
        _gh_workflow_jq -c '{total_count:length,workflow_runs:.,startup_failures:[],
            startup_failure_error:"failed to inspect recent completed workflows"}' <<< "$runs"
        return
    fi
    printf '%s\n' "$runs" "$window_runs" | _gh_workflow_jq -cs '
        .[1] as $completed | INDEX($completed[]; .id | tostring) as $finished |
        (.[0] | map(select(.id as $id | $finished[$id | tostring] == null))) as $active |
        {total_count:($active|length),workflow_runs:$active,
         startup_failures:(($active + $completed) |
            group_by([.workflow_id,.event,.head_branch]) |
            map(select(all(.[]; .status == "completed")) | max_by([.created_at,.id]) |
                select(.conclusion == "startup_failure" and
                    (.head_branch | type == "string" and test("^v[0-9]+\\.[0-9]+\\.[0-9]+([.+-][0-9A-Za-z.+-]*)?$"))) |
                {id,run_attempt,workflow_id,path,head_branch,head_sha,event,status,conclusion,created_at,html_url}))}'
}

# Write one admitted array to the caller's window_runs. Direct calls share a
# request budget even across splits. An ordinary small search uses the same
# endpoint and pages as before, without additional GitHub requests.
_gh_workflow_active_window() {
    local endpoint="$1" status="$2" lower="$3" upper="$4"
    local range="" page request_status response total_count expected_count=0
    local status_runs='[]' page_runs page_count unique_count
    if [[ -n "$lower$upper" ]]; then range="&created=${lower:-*}..${upper:-*}"; fi
    for ((page = 1; page <= 10; page++)); do
        if ((++window_requests > 256)); then
            _gh_log_error "Cannot complete the $status run inventory for $endpoint within 256 page requests"
            return 8
        fi
        request_status=0
        response=$(gh_api "$endpoint?per_page=100&status=$status&page=$page$range" --no-cache) || request_status=$?
        if ((request_status != 0)); then
            if _gh_monitoring_interrupted "$request_status"; then
                _gh_log_error "Workflow-run inspection interrupted for $endpoint"
                return 5
            fi
            _gh_log_error "Cannot read $status workflow runs for $endpoint (page $page)"
            return 8
        fi
        _gh_workflow_jq -es --arg status "$status" --arg lower "$lower" --arg upper "$upper" 'length == 1 and (.[0] |
            type == "object" and
            (.total_count | type == "number" and . >= 0 and floor == . and . <= 9007199254740991) and
            (.workflow_runs | type == "array" and length <= 100) and
            .total_count >= (.workflow_runs | length) and
            all(.workflow_runs[]; type == "object" and .status == $status and
                (if $status == "completed" then (.conclusion | type == "string" and length > 0)
                 else true end) and
                (.id | type == "number" and . > 0 and floor == . and . <= 9007199254740991) and
                (.created_at | type == "string" and
                    (if $lower == "" and $upper == "" then true else
                        (fromdateiso8601 | todateiso8601) == . and
                        ($lower == "" or . >= $lower) and ($upper == "" or . <= $upper) end)) and
                (.run_started_at | type == "null" or type == "string") and
                all([.name, .path, .head_branch, .event, .html_url][];
                    type == "null" or type == "string") and
                (.run_attempt | type == "null" or
                    (type == "number" and . >= 1 and floor == . and . <= 9007199254740991)) and
                (.workflow_id | type == "null" or
                    (type == "number" and . > 0 and floor == . and . <= 9007199254740991))))' \
                <<< "$response" >/dev/null 2>&1 || {
            request_status=$?
            _gh_log_error "Invalid $status workflow-run listing for $endpoint (page $page)"
            return "$request_status"
        }
        total_count=$(_gh_workflow_jq -r '.total_count' <<< "$response") || return $?
        if ((total_count > 1000)); then
            if ((page != 1 || total_count > (256 - window_requests) * 100)) ||
               [[ -n "$lower" && "$lower" == "$upper" ]]; then
                _gh_log_error "Cannot partition the $status run inventory for $endpoint within the available timestamps and request budget"
                return 8
            fi
            _gh_workflow_split_window "$endpoint" "$status" "$lower" "$upper" "$response"
            return $?
        fi
        ((total_count > expected_count)) && expected_count=$total_count
        page_runs=$(_gh_workflow_jq -c '.workflow_runs' <<< "$response") || return $?
        page_count=$(_gh_workflow_jq -r 'length' <<< "$page_runs") || return $?
        # Stream full API records: a single page can exceed the operating
        # system's argument-size limit. A repeated ID cannot fill a gap.
        status_runs=$(printf '%s\n' "$status_runs" "$page_runs" | _gh_workflow_jq -sc '
            add | reduce .[] as $run ({}; .[$run.id | tostring] = $run) | [.[]]') || return $?
        unique_count=$(_gh_workflow_jq -r 'length' <<< "$status_runs") || return $?
        if ((unique_count >= expected_count)); then
            window_runs=$status_runs
            return 0
        fi
        if ((page_count < 100)); then
            _gh_log_error "Incomplete $status workflow-run listing for $endpoint: found $unique_count of $expected_count"
            return 8
        fi
    done
    _gh_log_error "$status workflow-run listing for $endpoint exceeded ten pages within one creation range"
    return 8
}

_gh_workflow_split_window() {
    local endpoint="$1" status="$2" lower="$3" upper="$4" sample="$5" bounds pivot next left
    # Split immediately before the oldest sampled second, separating recent
    # bursts from older work without assuming API ordering. If that second
    # is the lower bound, isolate it in its own inclusive window.
    bounds=$(_gh_workflow_jq -er --arg lower "$lower" --arg upper "$upper" '
        .workflow_runs | select(length == 100) |
        map(.created_at | fromdateiso8601) | min as $first |
        (if $lower != "" and ($lower | fromdateiso8601) == $first
         then $first else $first - 1 end) as $split |
        [$split, $split + 1] | map(todateiso8601) |
        select(($lower == "" or .[0] >= $lower) and ($upper == "" or .[1] <= $upper)) | @tsv
    ' <<< "$sample") || return $?
    IFS=$'\t' read -r pivot next <<< "$bounds"
    _gh_workflow_active_window "$endpoint" "$status" "$lower" "$pivot" || return $?
    left=$window_runs
    _gh_workflow_active_window "$endpoint" "$status" "$next" "$upper" || return $?

    # A status or its listing may change between requests. Require the
    # parent's count and sampled identities as well as both complete children.
    local merge_status=0
    window_runs=$(printf '%s\n' "$left" "$window_runs" "$sample" | _gh_workflow_jq -ecs '
        .[2] as $parent | (.[0] + .[1]) as $runs |
        INDEX($runs[]; .id | tostring) as $index |
        select(($runs | length) == $parent.total_count and ($index | length) == $parent.total_count and
            all($parent.workflow_runs[]; . as $sample |
                $index[$sample.id | tostring].created_at == $sample.created_at)) | $runs') || merge_status=$?
    if ((merge_status != 0)); then
        _gh_log_error "Creation ranges did not reproduce the $status workflow-run inventory for $endpoint"
    fi
    return "$merge_status"
}

# Read every job in one observed workflow attempt. A running workflow may be
# doing useful work for hours; its duration alone is not queue evidence.
# Pin the attempt when available so a rerun cannot mix old and new job pages.
# A latest-only response can supply that pin, but paginating without an
# unambiguous attempt identity must never combine two workflow attempts.
# Usage: gh_workflow_jobs <owner/repo> <run_id> [attempt_number]
gh_workflow_jobs() {
    local repo="${1:-}" run_id="${2:-}" attempt="${3:-}"
    if [[ ! "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ||
          ! "$run_id" =~ ^[1-9][0-9]{0,15}$ ]] ||
       { [[ -n "$attempt" ]] && [[ ! "$attempt" =~ ^[1-9][0-9]{0,15}$ ]]; }; then
        _gh_log_error "Invalid repository, run or attempt for workflow-job listing"
        return 4
    fi
    local endpoint="repos/$repo/actions/runs/$run_id" query='filter=latest&'
    if [[ -n "$attempt" ]]; then
        endpoint+="/attempts/$attempt"
        query=''
    fi
    endpoint+='/jobs'
    local jobs='[]' response page page_jobs count expected=0 total unique inferred_attempt request_status
    for ((page = 1; page <= 10; page++)); do
        request_status=0
        response=$(gh_api "$endpoint?${query}per_page=100&page=$page" --no-cache) || request_status=$?
        if ((request_status != 0)); then
            if _gh_monitoring_interrupted "$request_status"; then
                _gh_log_error "Workflow-job inspection interrupted for $repo run $run_id"
                return 5
            fi
            _gh_log_error "Cannot read workflow jobs for $repo run $run_id (page $page)"
            return 8
        fi
        _gh_workflow_jq -es --arg run "$run_id" --arg attempt "$attempt" '
            def identifier: type == "number" and . > 0 and floor == . and . <= 9007199254740991;
            length == 1 and (.[0] | type == "object" and
                (.total_count | type == "number" and . >= 0 and floor == . and . <= 1000) and
                (.jobs | type == "array" and length <= 100) and
                .total_count >= (.jobs | length) and
                ([.jobs[].run_attempt | select(. != null)] | unique | length) <= 1 and
                all(.jobs[]; type == "object" and (.id | identifier) and
                    (.run_id | identifier and tostring == $run) and
                    (.status | IN("queued","in_progress","completed","waiting","pending","requested")) and
                    (.head_sha | type == "string" and test("^[0-9a-fA-F]{40}$")) and
                    (.run_attempt == null or (.run_attempt | identifier and
                        ($attempt == "" or tostring == $attempt))) and
                    all([.created_at,.started_at,.completed_at][]; type == "null" or type == "string")))
            ' <<< "$response" >/dev/null 2>&1 || {
            request_status=$?
            _gh_log_error "Invalid or oversized workflow-job listing for $repo run $run_id (page $page)"
            return "$request_status"
        }
        total=$(_gh_workflow_jq -r '.total_count' <<< "$response") || return $?
        ((total > expected)) && expected=$total
        page_jobs=$(_gh_workflow_jq -c '.jobs' <<< "$response") || return $?
        count=$(_gh_workflow_jq -r 'length' <<< "$page_jobs") || return $?
        jobs=$(printf '%s\n' "$jobs" "$page_jobs" | _gh_workflow_jq -sc '
            add | reduce .[] as $job ({}; .[$job.id | tostring] = $job) | [.[]]') || return $?
        unique=$(_gh_workflow_jq -r 'length' <<< "$jobs") || return $?
        if ((unique >= expected)); then
            _gh_workflow_jq -c '{total_count:length,jobs:.}' <<< "$jobs"
            return $?
        fi
        if ((count < 100)); then
            _gh_log_error "Incomplete workflow-job listing for $repo run $run_id: found $unique of $expected"
            return 8
        fi
        if [[ -z "$attempt" ]]; then
            # The latest attempt may change between requests. Require the
            # first complete page to identify its attempt before requesting
            # another, then use the stable attempt endpoint for every page.
            inferred_attempt=$(_gh_workflow_jq -er '
                [.jobs[].run_attempt] |
                select(length > 0 and all(.[]; . != null)) | unique |
                select(length == 1) | .[0]
            ' <<< "$response") || {
                request_status=$?
                _gh_log_error "Cannot paginate workflow jobs without an unambiguous attempt for $repo run $run_id"
                return "$request_status"
            }
            attempt="$inferred_attempt"
            endpoint="repos/$repo/actions/runs/$run_id/attempts/$attempt/jobs"
            query=''
        fi
    done
    _gh_log_error "Workflow-job listing for $repo run $run_id exceeded the 1,000-job safety limit"
    return 8
}

# Get a specific workflow run
# Usage: gh_workflow_run <owner/repo> <run_id>
gh_workflow_run() {
    local repo="$1"
    local run_id="$2"

    if [[ -z "$repo" ]] || [[ -z "$run_id" ]]; then
        _gh_log_error "Usage: gh_workflow_run <owner/repo> <run_id>"
        return 4
    fi

    gh_api "repos/$repo/actions/runs/$run_id"
}

# List releases for a repository
# Usage: gh_releases <owner/repo> [--limit <n>]
gh_releases() {
    local repo="$1"
    local limit="${2:-10}"

    if [[ -z "$repo" ]]; then
        _gh_log_error "Usage: gh_releases <owner/repo>"
        return 4
    fi

    gh_api "repos/$repo/releases?per_page=$limit"
}

# Get latest release
# Usage: gh_latest_release <owner/repo>
gh_latest_release() {
    local repo="$1"

    if [[ -z "$repo" ]]; then
        _gh_log_error "Usage: gh_latest_release <owner/repo>"
        return 4
    fi

    gh_api "repos/$repo/releases/latest"
}

# Create a release
# Usage: gh_create_release <owner/repo> <tag> [--name <name>] [--body <body>] [--draft] [--prerelease] [--retain-response]
gh_create_release() {
    local repo=""
    local tag=""
    local name=""
    local body=""
    local draft=false
    local prerelease=false
    local target_commitish=""
    local retain_response=false

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --name|-n)
                name="$2"
                shift 2
                ;;
            --body|-b)
                body="$2"
                shift 2
                ;;
            --draft)
                draft=true
                shift
                ;;
            --prerelease)
                prerelease=true
                shift
                ;;
            --target-commitish)
                target_commitish="$2"
                shift 2
                ;;
            --retain-response)
                retain_response=true
                shift
                ;;
            *)
                if [[ -z "$repo" ]]; then
                    repo="$1"
                else
                    tag="$1"
                fi
                shift
                ;;
        esac
    done

    if [[ -z "$repo" ]] || [[ -z "$tag" ]]; then
        _gh_log_error "Usage: gh_create_release <owner/repo> <tag>"
        return 4
    fi

    [[ -z "$name" ]] && name="$tag"

    local data
    data=$(jq -n \
        --arg tag "$tag" \
        --arg name "$name" \
        --rawfile body /dev/fd/3 \
        --argjson draft "$draft" \
        --argjson prerelease "$prerelease" \
        --arg target_commitish "$target_commitish" \
        '{tag_name: $tag, name: $name, body: $body, draft: $draft, prerelease: $prerelease}
         + if $target_commitish == "" then {} else {target_commitish: $target_commitish} end' \
        3< <(printf '%s' "$body")) || {
        _gh_log_error "Could not serialize the release creation request"
        return 4
    }

    if $retain_response; then
        gh_api "repos/$repo/releases" --post "$data" --retain-response
    else
        gh_api "repos/$repo/releases" --post "$data"
    fi
}

# Upload under the local filename. Named and unnamed uploads share the same
# content-verified retry path; stdout contains exactly one GitHub asset object.
# Usage: gh_upload_asset <upload_url> <file_path> [content_type]
gh_upload_asset() {
    local upload_url="${1:-}"
    local file_path="${2:-}"
    local content_type="${3:-application/octet-stream}"
    gh_upload_asset_named "$upload_url" "$file_path" "${file_path##*/}" "$content_type" "${@:4}"
}

# Hash file contents rather than hash-tool filename output (paths may contain
# spaces or backslashes). Both Linux and macOS have a supported implementation.
_gh_asset_sha256() {
    local hash
    if command -v sha256sum &>/dev/null; then
        hash=$(sha256sum < "$1") || return 4
    elif command -v shasum &>/dev/null; then
        hash=$(shasum -a 256 < "$1") || return 4
    else
        _gh_log_error "sha256sum or shasum is required for verified asset uploads"
        return 3
    fi
    hash="${hash%% *}"
    [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || return 4
    printf '%s\n' "$hash"
}

# Read a complete, uncached release asset inventory. Page records stream to one
# validator, so neither a large API response nor the aggregate occupies an
# external-process argument. A failed later page never exposes a partial list.
# The 100-page bound includes the required empty page after an exact multiple
# of 100 assets. Returned rows retain stable identities and an API-provided
# browser download URL when present; unrelated uploader metadata is omitted.
# Returns: 0 complete, 3 dependency/auth, 4 invalid arguments,
# 7 duplicate identities, 8 unavailable/malformed/incomplete inventory.
# Terminal adapter and validator signal statuses are preserved unchanged.
gh_release_asset_inventory() (
    local repo="${1:-}" release_id="${2:-}" inventory status=0
    # A named lookup needs every identity to establish uniqueness, but only
    # its selected row's complete, original GitHub receipt for verification.
    local wanted="${3:-}"
    if [[ ! "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ||
          ! "$release_id" =~ ^[1-9][0-9]{0,15}$ ]]; then
        _gh_log_error "Invalid repository or release ID for asset inventory"
        return 4
    fi
    command -v jq >/dev/null || return 3
    jq -en --argjson id "$release_id" '$id <= 9007199254740991' >/dev/null || return 4
    inventory=$(
        set -o pipefail
        local -a inventory_status=()
        (
            local page=1 response count request_status
            while ((page <= 100)); do
                request_status=0
                response=$(gh_api "repos/$repo/releases/$release_id/assets?per_page=100&page=$page" \
                    --no-cache) || request_status=$?
                if ((request_status != 0)); then
                    _gh_log_error "Cannot read release asset inventory for $repo/$release_id (page $page)"
                    if _gh_operation_interrupted "$request_status"; then return "$request_status"; fi
                    case "$request_status" in 3) return 3 ;; *) return 8 ;; esac
                fi
                if jq -es --arg wanted "$wanted" '
                    def id: type == "number" and floor == . and . > 0 and . <= 9007199254740991;
                    def name: type == "string" and length > 0 and . != "." and . != ".." and
                        (test("[/\\\\\\x00-\\x1f\\x7f]") | not);
                    length == 1 and (.[0] | type == "array" and length <= 100 and all(.[];
                        type == "object" and (.id | id) and (.name | name) and
                        ($wanted != "" or ((.state == "uploaded" or .state == "starter") and
                        (.size | type == "number" and floor == . and . >= 0 and . <= 9007199254740991) and
                        (.digest == null or (.digest | type == "string")) and
                        (.browser_download_url == null or (.browser_download_url | type == "string"))))))
                ' <<< "$response" >/dev/null 2>&1; then :; else
                    request_status=$?
                    if ((request_status >= 129)); then return "$request_status"; fi
                    _gh_log_error "Invalid release asset inventory for $repo/$release_id (page $page)"
                    return 8
                fi
                jq -c --arg wanted "$wanted" '.[] |
                    if $wanted == "" then {id,name,state,size,digest} +
                        (if has("browser_download_url") then {browser_download_url} else {} end)
                    elif .name == $wanted then .
                    else {id,name} end' <<< "$response" || {
                    request_status=$?
                    if ((request_status >= 129)); then return "$request_status"; fi
                    return 8
                }
                count=$(jq -r 'length' <<< "$response") || {
                    request_status=$?
                    if ((request_status >= 129)); then return "$request_status"; fi
                    return 8
                }
                ((count == 100)) || return 0
                page=$((page + 1))
            done
            _gh_log_error "Release inventory exceeded the 100-page safety limit"
            return 8
        ) | jq -cs --arg wanted "$wanted" '
            if (map(.id) | unique | length) != length or
               (map(.name | ascii_downcase) | unique | length) != length
            then error("duplicate release asset name or ID")
            elif $wanted == "" then sort_by(.id)
            else map(select((.name | ascii_downcase) == ($wanted | ascii_downcase))) | .[0] |
                if . == null or .name == $wanted then .
                else error("release asset name differs only by case") end
            end'
        inventory_status=("${PIPESTATUS[@]}")
        # A parser refusal on an incomplete page cannot replace a terminal
        # transport status with an ordinary inventory failure.
        if ((inventory_status[0] >= 129)) || _gh_operation_interrupted "${inventory_status[0]}"; then
            return "${inventory_status[0]}"
        fi
        if ((inventory_status[1] >= 129 && inventory_status[1] <= 255)); then
            return "${inventory_status[1]}"
        fi
        ((inventory_status[1] == 0)) || return 7
        return "${inventory_status[0]}"
    ) || status=$?
    [[ "$status" -eq 0 ]] || return "$status"
    printf '%s\n' "$inventory"
)

# Search the complete, uncached release inventory, not the truncated embedded
# .assets array. Return 0 + one asset, 1 for absence, 7 for ambiguity, 8 for an
# unavailable/incomplete inventory. Never interpret a failed GET as absence.
_gh_find_release_asset() {
    local repo="$1" release_id="$2" name="$3" asset
    [[ -n "$name" ]] || return 4
    asset=$(gh_release_asset_inventory "$repo" "$release_id" "$name") || return $?
    [[ "$asset" != null ]] || return 1
    printf '%s\n' "$asset"
}

# An HTTP success, matching name, or matching size alone is NOT upload proof.
# Older GitHub assets can lack a digest: read their bytes by immutable asset ID
# and hash those, rather than accepting name/size or following an untrusted URL.
_gh_verify_uploaded_asset() {
    local repo="$1" name="$2" size="$3" sha="$4" asset="$5" workdir="$6"
    local asset_id digest downloaded_sha downloaded_size download_status=0
    if ! jq -es --arg name "$name" --argjson size "$size" '
        length == 1 and (.[0] | type == "object" and
        .name == $name and .state == "uploaded" and .size == $size and
        (.id | type == "number" and floor == . and . > 0 and . <= 9007199254740991))
    ' <<< "$asset" >/dev/null 2>&1; then
        _gh_log_error "Asset receipt does not match the complete upload: $name"
        _gh_log_error "An interrupted upload can leave an incomplete asset; after checking it, remove it (gh release delete-asset <tag> $name -R $repo) and re-run"
        return 7
    fi
    digest=$(jq -r 'if .digest == null then "" else .digest end' <<< "$asset") || return 7
    if [[ -n "$digest" ]]; then
        if [[ "$digest" != "sha256:$sha" ]]; then
            _gh_log_error "Release asset SHA256 mismatch: $name (existing bytes left untouched)"
            _gh_log_error "dsr never replaces published assets: if the existing one is stale, remove it (gh release delete-asset <tag> $name -R $repo) and re-run, or release a new version"
            return 7
        fi
    else
        asset_id=$(jq -r '.id' <<< "$asset") || return 7
        if gh_download_release_asset "$repo" "$asset_id" "$workdir/verified" "$size"; then :; else
            download_status=$?
            _gh_log_error "Cannot verify digest-less release asset: $name"
            ((download_status != 63)) || return 7
            if _gh_operation_interrupted "$download_status"; then return "$download_status"; fi
            return 8
        fi
        downloaded_sha=$(_gh_asset_sha256 "$workdir/verified") || return $?
        downloaded_size=$(wc -c < "$workdir/verified") || return 4
        downloaded_size="${downloaded_size//[[:space:]]/}"
        if [[ "$downloaded_sha" != "$sha" || "$downloaded_size" != "$size" ]]; then
            _gh_log_error "Downloaded release asset differs from upload source: $name"
            return 7
        fi
    fi
    jq -c '.' <<< "$asset"
}

# Ordinary release publication must not depend on a signing invocation having
# run. The shared upload path enforces the adjacent manifest even for unsigned
# releases, existing remote assets and ambiguous-POST reconciliation. This is
# local admission, not a replacement for a strict caller's frozen upload plan.
_gh_require_upload_inventory() {
    if ! declare -F _signing_release_manifest_snapshot >/dev/null ||
       ! declare -F _signing_release_snapshot_matches >/dev/null; then
        local module_dir
        module_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || return 3
        # shellcheck source=src/signing.sh
        source "$module_dir/signing.sh" || return 3
    fi
}

# Metadata cannot provide an alternate name for an executable. An evidence
# sidecar is admitted only under its own local name and for a named payload,
# selected manifest (or an exact public copy of it), or the aggregate checksums. Its cryptographic validity is
# separate from membership; the signing/verification APIs remain authoritative.
_gh_manifest_has_upload_name() {
    local manifest="$1" upload_name="$2" file="$3" sha="$4" named
    named=$(jq -c --arg name "$upload_name" '[.artifacts[] | select(.name == $name)]' "$manifest") || return 4
    if [[ "$named" != '[]' ]]; then
        jq -e --arg sha "$sha" 'length == 1 and .[0].sha256 == $sha' <<< "$named" >/dev/null || return 4
        return 0
    fi
    [[ "${file##*/}" == "$upload_name" ]] || return 4
    local base="$upload_name"
    case "$base" in *.minisig|*.sig|*.asc) base="${base%.*}" ;; esac
    if [[ "$base" == SHA256SUMS || "$base" == SHA256SUMS.txt ||
          "$base" == checksums.txt || "$base" == "${manifest##*/}" ]]; then
        return 0
    fi
    # A public name of the manifest itself (release_contract.build_manifest_assets,
    # GH #18) is a regular, unlinked exact copy of it beside the upload; the
    # frozen upload bytes must be the manifest's, and a signature names a copy.
    # Configuration admits only .json basenames for these names, compared
    # case-insensitively (ascii_downcase); so does this check.
    local manifest_sha copy
    copy="$(dirname -- "$file")/$base"
    if [[ "${base,,}" == *.json && -f "$copy" && ! -L "$copy" ]] &&
       manifest_sha=$(_gh_asset_sha256 "$manifest") &&
       [[ "$(_gh_asset_sha256 "$copy")" == "$manifest_sha" ]] &&
       [[ "$base" != "$upload_name" || "$sha" == "$manifest_sha" ]]; then
        return 0
    fi
    case "$base" in
        *.sha256) base="${base%.sha256}" ;;
        *.sbom.*|*.intoto.jsonl|sbom-manifest.spdx.json|sbom-manifest.cdx.json) return 0 ;;
    esac
    jq -e --arg name "$base" 'any(.artifacts[]; .name == $name)' "$manifest" >/dev/null
}

_gh_validate_upload_inventory() {
    local snapshot="$1" file="$2" upload_name="$3" sha="$4" manifest rows
    local anchor="${5:-$file}" selected="${6:-}" directory="${7:-}" expected="${8:-}"
    _signing_release_snapshot_matches "$snapshot" "$anchor" || return $?
    if [[ -n "$selected" ]]; then
        signing_validate_release_inventory "$selected" "$directory" "$expected" || return $?
        _gh_manifest_has_upload_name "$selected" "$upload_name" "$file" "$sha" || return 4
        if [[ "$file" == "$selected" || "$upload_name" == "${selected##*/}" ]]; then
            [[ "$file" == "$selected" && "$upload_name" == "${selected##*/}" && "$sha" == "$expected" ]] || return 4
        fi
    fi
    [[ "$snapshot" != '[]' ]] || return 0
    rows=$(jq -r '.[].manifest' <<< "$snapshot") || return 4
    while IFS= read -r manifest; do
        if ! _gh_manifest_has_upload_name "$manifest" "$upload_name" "$file" "$sha"; then
            _gh_log_error "Upload name is not bound to the release manifest: $upload_name"
            return 4
        fi
    done <<< "$rows"
}

# Upload a frozen file snapshot, or reuse an identical complete remote asset.
# On an ambiguous POST failure, reconcile by name AND content before retrying.
# No remote assets are deleted or replaced, including incomplete starter assets.
# GH_MAX_RETRIES bounds POST attempts (1..10); GH_UPLOAD_TIMEOUT bounds each
# POST process and its descendants in seconds (default 900). GH_API_TIMEOUT
# also bounds credential resolution. A subshell scopes cleanup/signal traps.
gh_upload_asset_named() (
    local upload_url="${1:-}" file_path="${2:-}" upload_name="${3:-}"
    local content_type="${4:-application/octet-stream}"
    local max_attempts="${GH_MAX_RETRIES:-3}" retry_delay="${GH_RETRY_DELAY:-5}"
    local timeout="${GH_UPLOAD_TIMEOUT:-900}" auth_timeout
    local repo release_id token workdir sha snapshot_sha size asset response
    local attempt=0 status http_code curl_status retryable headers paused rate_limited

    # Accept only GitHub's documented upload endpoint and optional URI template.
    # In particular, do not forward a token to arbitrary hosts or follow redirects.
    upload_url="${upload_url%\{\?name,label\}}"
    if [[ ! "$upload_url" =~ ^https://uploads\.github\.com/repos/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/releases/([1-9][0-9]*)/assets$ ]]; then
        _gh_log_error "Invalid GitHub release upload URL"
        return 4
    fi
    repo="${BASH_REMATCH[1]}" release_id="${BASH_REMATCH[2]}"
    if [[ ! "$upload_name" =~ ^[A-Za-z0-9._+-]+$ || "$upload_name" == "." || "$upload_name" == ".." ||
          ! -f "$file_path" || -L "$file_path" || ! -s "$file_path" ||
          "$content_type" == *$'\r'* || "$content_type" == *$'\n'* ]]; then
        _gh_log_error "Upload requires a safe name and a nonempty regular file: $upload_name"
        return 4
    fi
    if [[ ! "$max_attempts" =~ ^([1-9]|10)$ || ! "$retry_delay" =~ ^[0-9]{1,4}$ ||
          ! "$timeout" =~ ^[1-9][0-9]{0,5}$ ]]; then
        _gh_log_error "Invalid upload retry/timeout configuration"
        return 4
    fi
    retry_delay=$((10#$retry_delay))
    auth_timeout=$(_gh_api_timeout) || return $?
    if ! command -v curl &>/dev/null || ! command -v jq &>/dev/null; then
        _gh_log_error "curl and jq are required for verified asset uploads"
        return 3
    fi
    _gh_require_upload_inventory || return $?
    local upload_inventory anchor="$file_path" selected='' directory='' expected='' payload_pin='' first file_dir root_dir
    local -a inventory_args
    if [[ ${5:-} == --sha256 ]]; then
        # Contracts can cover proofs and sidecars absent from a build manifest.
        # Bind their private upload snapshot to the digest selected by the caller.
        [[ $# == 6 && ${6:-} =~ ^[0-9a-f]{64}$ ]] || return 4
        payload_pin=$6
    elif (( $# > 4 )); then
        selected=$5 directory=${6:-} expected=${7:-}
        # The ordinary release command can retain its build manifest in state,
        # separately from the release directory. Its state siblings describe
        # different releases. Observe adjacent manifests beside the payloads.
        [[ $# == 7 && -d "$directory" && ! -L "$directory" && -f "$selected" && ! -L "$selected" &&
           "$expected" =~ ^[0-9a-f]{64}$ ]] || return 4
        if [[ "$file_path" == "$selected" ]]; then
            [[ "$(_gh_asset_sha256 "$selected")" == "$expected" ]] || return 4
            first=$(jq -er '.artifacts[0].name' "$selected") || return 4
            [[ "$first" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]] || return 4
            anchor="$directory/$first"
        else
            file_dir=${file_path%/*}
            [[ "$file_dir" != "$file_path" ]] || file_dir=.
            file_dir=$(CDPATH='' cd -- "${file_dir:-/}" && pwd -P) || return 4
            root_dir=$(CDPATH='' cd -- "$directory" && pwd -P) || return 4
            [[ "$file_dir" == "$root_dir" ]] || return 4
        fi
    fi
    upload_inventory=$(_signing_release_manifest_snapshot "$anchor") || return $?
    sha=$(_gh_asset_sha256 "$file_path") || return $?
    if [[ -n "$payload_pin" && "$sha" != "$payload_pin" ]]; then
        _gh_log_error "Asset differs from the frozen publication plan: $upload_name"
        return 4
    fi
    inventory_args=("$upload_inventory" "$file_path" "$upload_name" "$sha" "$anchor" "$selected" "$directory" "$expected")
    _gh_validate_upload_inventory "${inventory_args[@]}" || return $?
    status=0
    token=$(run_with_timeout "$auth_timeout" _gh_resolve_token) || status=$?
    if ((status != 0)); then
        if ((status == 3)); then
            _gh_log_error "No GitHub token available for asset upload"
        fi
        return "$status"
    fi
    umask 077
    workdir=$(mktemp -d "${TMPDIR:-/tmp}/dsr-asset-upload.XXXXXXXX") || return 4
    # A direct function return can pop locals before the subshell EXIT trap.
    # Freeze safely quoted paths now; do not look up workdir during cleanup.
    local cleanup_command
    printf -v cleanup_command 'rm -f -- %q %q %q %q; rmdir -- %q 2>/dev/null || true' \
        "$workdir/payload" "$workdir/response" "$workdir/verified" "$workdir/headers" "$workdir"
    # shellcheck disable=SC2064
    trap "$cleanup_command" EXIT
    trap 'exit 5' INT TERM
    cp -- "$file_path" "$workdir/payload" || return 4
    snapshot_sha=$(_gh_asset_sha256 "$workdir/payload") || return $?
    if [[ "$snapshot_sha" != "$sha" || -L "$file_path" ]] ||
       [[ "$(_gh_asset_sha256 "$file_path")" != "$sha" ]]; then
        _gh_log_error "Upload source changed while being staged: $upload_name"
        return 4
    fi
    chmod 400 "$workdir/payload" || return 4
    size=$(wc -c < "$workdir/payload") || return 4
    size="${size//[[:space:]]/}"
    upload_url+="?name=${upload_name//+/%2B}"

    while ((attempt < max_attempts)); do
        status=0
        asset=$(_gh_find_release_asset "$repo" "$release_id" "$upload_name") || status=$?
        if ((status == 0)); then
            _gh_log_info "Verifying existing release asset: $upload_name"
            asset=$(_gh_verify_uploaded_asset "$repo" "$upload_name" "$size" "$sha" "$asset" "$workdir") || return $?
            _gh_validate_upload_inventory "${inventory_args[@]}" || return $?
            printf '%s\n' "$asset"
            return 0
        elif ((status != 1)); then
            return "$status"
        fi

        attempt=$((attempt + 1))
        curl_status=0
        : > "$workdir/response" || return 4
        : > "$workdir/headers" || return 4
        # A successful lookup is not permission to upload after the source
        # manifest changes. Recheck immediately before every network write.
        _gh_validate_upload_inventory "${inventory_args[@]}" || return $?
        http_code=$(run_with_timeout "$timeout" curl -sS --connect-timeout 15 --max-time "$timeout" \
            -X POST \
            -H "Accept: application/vnd.github+json" \
            -H "Authorization: Bearer $token" \
            -H "X-GitHub-Api-Version: 2022-11-28" \
            -H "Content-Type: $content_type" \
            --data-binary "@$workdir/payload" \
            -D "$workdir/headers" -o "$workdir/response" -w '%{http_code}' \
            "$upload_url") || curl_status=$?
        # A stopped supervisor or cancelled transport is terminal, even when
        # partial output resembles a complete response. A later invocation
        # independently reconciles the remote bytes before attempting a POST.
        if ((curl_status == 2 || curl_status == 3 || curl_status == 4 || curl_status >= 124)); then
            _gh_log_error "Asset upload stopped (exit $curl_status); re-run to reconcile remote bytes: $upload_name"
            return "$curl_status"
        fi
        response=$(cat "$workdir/response" 2>/dev/null) || response=""
        headers=$(cat "$workdir/headers") || return 8
        _GH_LAST_RETRY_AFTER=$(_gh_response_header retry-after "$headers")
        _GH_LAST_RATE_REMAINING=$(_gh_response_header x-ratelimit-remaining "$headers")
        _GH_LAST_RATE_RESET=$(_gh_response_header x-ratelimit-reset "$headers")
        if ((curl_status == 0)) && [[ "$http_code" == "201" ]]; then
            asset=$(_gh_verify_uploaded_asset "$repo" "$upload_name" "$size" "$sha" "$response" "$workdir") || return $?
            _gh_validate_upload_inventory "${inventory_args[@]}" || return $?
            printf '%s\n' "$asset"
            return 0
        fi

        retryable=false paused=false rate_limited=false
        if [[ "$http_code" == "429" ]] ||
           { [[ "$http_code" == "403" ]] &&
             { [[ -n "$_GH_LAST_RETRY_AFTER" || "$_GH_LAST_RATE_REMAINING" == "0" ]] ||
               _gh_is_rate_limited "$response"; }; }; then
            # GitHub's headers establish a rejected, rate-limited write even
            # when its error body has no recognized message. Share the JSON
            # and download adapters' policy before classifying an auth error.
            rate_limited=true
        fi
        if $rate_limited || ((curl_status != 0)) || [[ "$http_code" =~ ^(408|5[0-9][0-9])$ ]]; then
            retryable=true
        elif [[ "$http_code" == "401" || "$http_code" == "403" ]]; then
            _gh_log_error "GitHub rejected upload authorization for $upload_name"
            return 3
        elif [[ "$http_code" != "422" ]]; then
            _gh_log_error "Upload failed for $upload_name (HTTP ${http_code:-unknown}, curl $curl_status)"
            return 7
        fi

        # A rate-limit response applies to reads too: do not immediately send
        # a reconciliation GET while GitHub explicitly asks us to back off.
        if $rate_limited || [[ -n "$_GH_LAST_RETRY_AFTER" || "$_GH_LAST_RATE_REMAINING" == "0" ]]; then
            _gh_retry_pause "$retry_delay" "$attempt" "$rate_limited" || return $?
            paused=true
        fi

        # The server may have stored all bytes before the connection failed.
        # A 422 can likewise mean another publisher won the name race. Only
        # identical uploaded bytes count as recovery; a starter/conflict fails.
        status=0
        asset=$(_gh_find_release_asset "$repo" "$release_id" "$upload_name") || status=$?
        if ((status == 0)); then
            _gh_log_info "Reconciling upload response failure: $upload_name"
            asset=$(_gh_verify_uploaded_asset "$repo" "$upload_name" "$size" "$sha" "$asset" "$workdir") || return $?
            _gh_validate_upload_inventory "${inventory_args[@]}" || return $?
            printf '%s\n' "$asset"
            return 0
        elif ((status != 1)); then
            return "$status"
        fi
        if ! $retryable; then
            _gh_log_error "GitHub rejected asset $upload_name without a matching remote upload"
            return 7
        fi
        if ((attempt < max_attempts)) && ! $paused; then
            _gh_retry_pause "$retry_delay" "$attempt" false || return $?
        fi
    done
    _gh_log_error "Asset upload exhausted $max_attempts attempt(s): $upload_name"
    return 8
)

# Upload release asset with dual naming for install.sh compatibility (bd-1tv.3)
# Usage: gh_upload_asset_dual <upload_url> <file_path> <tool> <version> <os> <arch> <ext> [repo_path]
# Returns: JSON with upload results for both names
gh_upload_asset_dual() {
    local upload_url="$1"
    local file_path="$2"
    local tool="$3"
    local version="$4"
    local os="$5"
    local arch="$6"
    local ext="${7:-tar.gz}"
    local repo_path="${8:-}"

    if [[ -z "$upload_url" ]] || [[ -z "$file_path" ]]; then
        _gh_log_error "Usage: gh_upload_asset_dual <upload_url> <file_path> <tool> <version> <os> <arch>"
        return 4
    fi

    if [[ ! -f "$file_path" ]]; then
        _gh_log_error "File not found: $file_path"
        return 4
    fi

    if ! command -v jq &>/dev/null; then
        _gh_log_error "jq required for dual-name upload"
        return 3
    fi

    # Generate dual names using artifact_naming module
    local names_json
    if command -v artifact_naming_generate_dual_for_tool &>/dev/null; then
        names_json=$(artifact_naming_generate_dual_for_tool "$tool" "$version" "$os" "$arch" "$ext" "$repo_path")
    else
        # Fallback: generate default names
        local version_stripped="${version#v}"
        names_json=$(jq -nc \
            --arg versioned "${tool}-${version_stripped}-${os}-${arch}.${ext}" \
            --arg compat "${tool}-${os}-${arch}.${ext}" \
            '{versioned: $versioned, compat: $compat, same: ($versioned == $compat)}')
    fi

    local versioned_name compat_name same_names
    versioned_name=$(echo "$names_json" | jq -r '.versioned')
    compat_name=$(echo "$names_json" | jq -r '.compat')
    same_names=$(echo "$names_json" | jq -r '.same // false')

    # Ensure same_names is a valid JSON boolean for --argjson
    [[ "$same_names" != "true" && "$same_names" != "false" ]] && same_names="false"

    local content_type="application/octet-stream"
    case "$ext" in
        tar.gz|tgz) content_type="application/gzip" ;;
        tar.xz) content_type="application/x-xz" ;;
        zip) content_type="application/zip" ;;
    esac

    local versioned_result="failed" compat_result="skipped"
    local versioned_error="" compat_error="" upload_status=0 interrupted=false

    # Upload with versioned name
    _gh_log_info "Uploading: $versioned_name"
    if gh_upload_asset_named "$upload_url" "$file_path" "$versioned_name" "$content_type" >/dev/null; then
        versioned_result="uploaded"
        _gh_log_ok "  Uploaded: $versioned_name"
    else
        upload_status=$?
        if _gh_operation_interrupted "$upload_status"; then interrupted=true; fi
        versioned_error="Upload failed for $versioned_name"
        _gh_log_error "  $versioned_error"
    fi

    # Upload with compat name (if different)
    if [[ "$same_names" != "true" && "$versioned_result" == "uploaded" ]]; then
        _gh_log_info "Uploading compat name: $compat_name"
        if gh_upload_asset_named "$upload_url" "$file_path" "$compat_name" "$content_type" >/dev/null; then
            compat_result="uploaded"
            _gh_log_ok "  Uploaded: $compat_name"
        else
            upload_status=$?
            if _gh_operation_interrupted "$upload_status"; then interrupted=true; fi
            compat_result="failed"
            compat_error="Upload failed for $compat_name"
            _gh_log_error "  $compat_error"
        fi
    elif [[ "$same_names" == "true" ]]; then
        compat_result="same_as_versioned"
    fi

    # Build result JSON
    jq -nc \
        --arg versioned_name "$versioned_name" \
        --arg versioned_result "$versioned_result" \
        --arg versioned_error "$versioned_error" \
        --arg compat_name "$compat_name" \
        --arg compat_result "$compat_result" \
        --arg compat_error "$compat_error" \
        --argjson same "$same_names" \
        '{
            versioned: {name: $versioned_name, status: $versioned_result, error: $versioned_error},
            compat: {name: $compat_name, status: $compat_result, error: $compat_error},
            same_names: $same
        }'

    if $interrupted; then return 5; fi
    if [[ "$versioned_result" != "uploaded" ]]; then
        return 7
    fi
    if [[ "$compat_result" == "failed" ]]; then
        return 1
    fi
    return 0
}

# Compare two commits/tags
# Usage: gh_compare <owner/repo> <base> <head>
gh_compare() {
    local repo="$1"
    local base="$2"
    local head="$3"

    if [[ -z "$repo" ]] || [[ -z "$base" ]] || [[ -z "$head" ]]; then
        _gh_log_error "Usage: gh_compare <owner/repo> <base> <head>"
        return 4
    fi

    gh_api "repos/$repo/compare/$base...$head"
}

# List tags
# Usage: gh_tags <owner/repo> [--limit <n>]
gh_tags() {
    local repo="$1"
    local limit="${2:-30}"

    if [[ -z "$repo" ]]; then
        _gh_log_error "Usage: gh_tags <owner/repo>"
        return 4
    fi

    gh_api "repos/$repo/tags?per_page=$limit"
}

# Get repository info
# Usage: gh_repo <owner/repo>
gh_repo() {
    local repo="$1"

    if [[ -z "$repo" ]]; then
        _gh_log_error "Usage: gh_repo <owner/repo>"
        return 4
    fi

    gh_api "repos/$repo"
}

# Resolve a tag to a commit SHA via GitHub API
# Usage: gh_resolve_tag_sha <owner/repo> <tag>
# Returns: commit SHA on stdout
gh_resolve_tag_sha() {
    local repo="$1"
    local tag="$2"

    if [[ -z "$repo" || -z "$tag" ]]; then
        _gh_log_error "Usage: gh_resolve_tag_sha <owner/repo> <tag>"
        return 4
    fi

    if ! command -v jq &>/dev/null; then
        _gh_log_error "jq required for tag resolution"
        return 3
    fi

    local ref_json resolve_status
    ref_json=$(gh_api "repos/$repo/git/ref/tags/$tag" --no-cache 2>/dev/null) || {
        resolve_status=$?
        _gh_log_error "Failed to fetch tag ref: $tag"
        if _gh_operation_interrupted "$resolve_status"; then return "$resolve_status"; fi
        return 4
    }

    local obj_sha obj_type
    obj_sha=$(echo "$ref_json" | jq -r '.object.sha // empty' 2>/dev/null)
    obj_type=$(echo "$ref_json" | jq -r '.object.type // empty' 2>/dev/null)

    if [[ ! "$obj_sha" =~ ^[0-9a-f]{40}$ ]]; then
        _gh_log_error "Tag not found: $tag"
        return 4
    fi

    local depth=0
    while [[ $depth -lt 8 ]]; do
        case "$obj_type" in
            commit)
                printf '%s\n' "$obj_sha"
                return 0
                ;;
            tag)
                local tag_json
                tag_json=$(gh_api "repos/$repo/git/tags/$obj_sha" --no-cache 2>/dev/null) || {
                    resolve_status=$?
                    _gh_log_error "Failed to dereference annotated tag: $tag"
                    if _gh_operation_interrupted "$resolve_status"; then return "$resolve_status"; fi
                    return 4
                }
                obj_sha=$(echo "$tag_json" | jq -r '.object.sha // empty' 2>/dev/null)
                obj_type=$(echo "$tag_json" | jq -r '.object.type // empty' 2>/dev/null)
                if [[ ! "$obj_sha" =~ ^[0-9a-f]{40}$ ]]; then
                    _gh_log_error "Annotated tag $tag does not reference a 40-hex object"
                    return 4
                fi
                ;;
            *)
                _gh_log_error "Tag $tag resolved to unsupported object type: $obj_type"
                return 4
                ;;
        esac
        depth=$((depth + 1))
    done

    _gh_log_error "Annotated tag chain is too deep for $tag"
    return 4
}

# Trigger repository dispatch event
# Usage: gh_repository_dispatch <owner/repo> <event_type> [payload_json]
# Returns: 0 on success, 4 on invalid args, 3 on missing deps
gh_repository_dispatch() {
    local repo="$1"
    local event_type="$2"
    local payload_json="${3:-"{}"}"

    if [[ -z "$repo" || -z "$event_type" ]]; then
        _gh_log_error "Usage: gh_repository_dispatch <owner/repo> <event_type>"
        return 4
    fi

    if ! command -v jq &>/dev/null; then
        _gh_log_error "jq required for dispatch payload"
        return 3
    fi

    if ! echo "$payload_json" | jq -e '.' >/dev/null 2>&1; then
        _gh_log_error "Invalid payload JSON for dispatch"
        return 4
    fi

    local data
    data=$(jq -nc \
        --arg event "$event_type" \
        --argjson payload "$payload_json" \
        '{event_type: $event, client_payload: $payload}')

    local response=""
    local status=0
    response=$(gh_api "repos/$repo/dispatches" --post "$data" --no-cache 2>/dev/null) || status=$?

    if [[ $status -ne 0 ]]; then
        return $status
    fi

    # GitHub returns 204 No Content on success; any body likely indicates error.
    if [[ -n "$response" ]]; then
        local msg=""
        msg=$(echo "$response" | jq -r '.message // empty' 2>/dev/null)
        if [[ -n "$msg" ]]; then
            _gh_log_error "Dispatch failed: $msg"
        else
            _gh_log_error "Dispatch failed: unexpected response"
        fi
        return 7
    fi

    return 0
}

# Clear cache
# Usage: gh_clear_cache [<endpoint>]
gh_clear_cache() {
    local endpoint="${1:-}"

    if [[ -n "$endpoint" ]]; then
        local cache_key
        cache_key=$(_gh_cache_key "$endpoint") || return $?
        rm -f "$GH_CACHE_DIR/${cache_key}.json" "$GH_CACHE_DIR/${cache_key}.meta" || return $?
        _gh_log_ok "Cleared cache for: $endpoint"
    else
        rm -rf "${GH_CACHE_DIR:?}/"*
        _gh_log_ok "Cleared all GitHub API cache"
    fi
}

# Export functions
export GH_CACHE_DIR GH_CACHE_TTL
if [[ "${_DSR_CLI_PRIVATE_FUNCTIONS:-}" != true ]]; then  # private inside the dsr CLI (see dsr)
export -f gh_init_cache gh_check gh_check_token gh_require_auth _gh_resolve_token gh_api
export -f _gh_api_timeout _gh_check_cli_auth _gh_api_attempt _gh_api_with_gh _gh_api_with_curl
export -f _gh_api_parse_response
export -f _gh_response_retention_directory
export -f _gh_cache_key _gh_get_cache _gh_get_cache_raw _gh_get_etag _gh_set_cache _gh_is_rate_limited
export -f _gh_log_info _gh_log_debug
export -f gh_download_release_asset
export -f _gh_download_asset_attempt _gh_copy_download_body _gh_publish_download _gh_response_header _gh_retry_pause
export -f _gh_log_warn _gh_log_error
export -f gh_get_immutable_tag_ruleset_receipt
export -f gh_workflow_runs gh_workflow_active_runs gh_workflow_run gh_releases gh_latest_release
export -f gh_create_release gh_upload_asset gh_upload_asset_named gh_upload_asset_dual
export -f _gh_operation_interrupted _gh_monitoring_interrupted _gh_workflow_jq
export -f _gh_workflow_active_window _gh_workflow_split_window
export -f gh_release_asset_inventory
export -f gh_compare gh_tags gh_repo
export -f gh_resolve_tag_sha gh_repository_dispatch
export -f gh_clear_cache
fi
