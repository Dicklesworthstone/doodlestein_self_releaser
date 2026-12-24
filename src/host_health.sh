#!/usr/bin/env bash
# host_health.sh - Pre-build host health checking for dsr
#
# Usage:
#   source host_health.sh
#   host_health_check <hostname>        # Check specific host
#   host_health_check_all               # Check all configured hosts
#   host_health_get_healthy_hosts       # Get list of healthy hosts
#
# Checks performed:
#   - SSH connectivity (short timeout + BatchMode for remote hosts)
#   - Disk space threshold
#   - Toolchain availability (rust/go/bun per host capabilities)
#   - Docker/Colima availability (for act runners)
#   - Clock drift detection (optional warning)
#
# Output:
#   - JSON summary to stdout (when --json)
#   - Human-readable to stderr
#   - Cache results for 5 minutes

set -uo pipefail

# Resolve dependencies relative to this module, independent of caller globals.
_HH_PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Health admission must remain bounded before the build runner is loaded.
# shellcheck source=src/guardrails.sh
source "$_HH_PROJECT_ROOT/src/guardrails.sh" || { return 3 2>/dev/null || exit 3; }

# Source config if not already loaded
if ! declare -p DSR_CONFIG &>/dev/null 2>&1; then
    source "$_HH_PROJECT_ROOT/src/config.sh"
fi

# Reuse the numeric-safe millisecond clock used by structured logging. The main
# dsr entrypoint loads logging first; source it here as well for standalone use.
if ! declare -F _get_ms_timestamp &>/dev/null; then
    source "$_HH_PROJECT_ROOT/src/logging.sh"
fi

# Fallback host parsing when yq is unavailable
# Usage: _hh_parse_host_fallback <hostname>
# Returns: simplified JSON with host config
_hh_parse_host_fallback() {
    local hostname="$1"
    local hosts_file="${DSR_HOSTS_FILE:-${DSR_CONFIG_DIR:-$HOME/.config/dsr}/hosts.yaml}"

    # Validate hostname contains only safe characters (prevents regex injection)
    # Hostnames must be alphanumeric with underscores/hyphens only
    if [[ ! "$hostname" =~ ^[a-zA-Z][a-zA-Z0-9_-]*$ ]]; then
        echo "Invalid hostname format: $hostname" >&2
        return 4
    fi

    if [[ ! -f "$hosts_file" ]]; then
        return 1
    fi

    # This is deliberately a small YAML subset, not an alias resolver. Never
    # turn an unresolved alias, flow collection, merge, tag or second document
    # into an empty capability list or a different SSH destination.
    local scan_status=0
    LC_ALL=C grep -Eq '[][{}&*!]|<<:|^---|^\.\.\.|^[[:space:]]*[?%]' "$hosts_file" || scan_status=$?
    case "$scan_status" in
        1) ;;
        0)
            _hh_log_error "Host configuration needs yq v4: $hosts_file"
            return 3
            ;;
        *) return 4 ;;
    esac

    # Simple state-machine parser for YAML host entries
    local in_hosts=false
    local in_target=false
    local in_capabilities=false
    local platform="" connection="" ssh_host="" description="" concurrency="2"
    local enabled="true" build_root=""
    local capabilities=""
    local line

    while IFS= read -r line || [[ -n "$line" ]]; do
        # Track section entry
        if [[ "$line" =~ ^hosts: ]]; then
            in_hosts=true
            continue
        fi

        # Skip if not in hosts section
        $in_hosts || continue

        # Check for our target host (2-space indent)
        if [[ "$line" =~ ^[[:space:]][[:space:]]${hostname}: ]]; then
            in_target=true
            continue
        fi

        # If in target, check for next host (exit target)
        if $in_target && [[ "$line" =~ ^[[:space:]][[:space:]][a-zA-Z_][a-zA-Z0-9_-]*: ]] && [[ ! "$line" =~ ^[[:space:]][[:space:]]${hostname}: ]]; then
            # Another host definition at same level - we're done
            break
        fi

        # Exit hosts section on non-indented line (except comments/blank)
        if [[ "$line" =~ ^[a-zA-Z] ]]; then
            in_hosts=false
            continue
        fi

        # Parse attributes if in target host
        if $in_target; then
            # Check for capabilities list
            if [[ "$line" =~ ^[[:space:]]+capabilities: ]]; then
                [[ "$line" =~ ^[[:space:]]+capabilities:[[:space:]]*$ ]] || return 4
                in_capabilities=true
                continue
            fi

            # Parse capability items
            if $in_capabilities; then
                if [[ "$line" =~ ^[[:space:]]+-[[:space:]]*([a-zA-Z0-9_][a-zA-Z0-9_.+-]*)[[:space:]]*$ ]]; then
                    capabilities+="${BASH_REMATCH[1]} "
                    continue
                elif [[ "$line" =~ ^[[:space:]]+- ]]; then
                    _hh_log_error "Capability syntax needs yq v4: $hostname"
                    return 3
                elif [[ "$line" =~ ^[[:space:]]+[a-zA-Z] ]]; then
                    in_capabilities=false
                fi
            fi

            # Parse simple key: value pairs (4-space indent)
            if [[ "$line" =~ ^[[:space:]]+platform:[[:space:]]*(.+)$ ]]; then
                platform="${BASH_REMATCH[1]}"
                platform="${platform%\"}"
                platform="${platform#\"}"
            elif [[ "$line" =~ ^[[:space:]]+connection:[[:space:]]*(.+)$ ]]; then
                connection="${BASH_REMATCH[1]}"
                connection="${connection%\"}"
                connection="${connection#\"}"
            elif [[ "$line" =~ ^[[:space:]]+ssh_host:[[:space:]]*(.+)$ ]]; then
                ssh_host="${BASH_REMATCH[1]}"
                ssh_host="${ssh_host%\"}"
                ssh_host="${ssh_host#\"}"
            elif [[ "$line" =~ ^[[:space:]]+description:[[:space:]]*(.+)$ ]]; then
                description="${BASH_REMATCH[1]}"
                description="${description%\"}"
                description="${description#\"}"
            elif [[ "$line" =~ ^[[:space:]]+concurrency: ]]; then
                [[ "$line" =~ ^[[:space:]]+concurrency:[[:space:]]*([0-9]+)[[:space:]]*(#.*)?$ ]] || return 4
                concurrency="${BASH_REMATCH[1]}"
            elif [[ "$line" =~ ^[[:space:]]+enabled: ]]; then
                [[ "$line" =~ ^[[:space:]]+enabled:[[:space:]]*(true|false)[[:space:]]*$ ]] || return 4
                enabled="${BASH_REMATCH[1]}"
            elif [[ "$line" =~ ^[[:space:]]+build_root: ]]; then
                [[ "$line" =~ ^[[:space:]]+build_root:[[:space:]]*(.+)$ ]] || return 4
                build_root="${BASH_REMATCH[1]}"
                build_root="${build_root%\"}"; build_root="${build_root#\"}"
                build_root="${build_root%\'}"; build_root="${build_root#\'}"
                [[ -n "$build_root" ]] || return 4
            fi
        fi
    done < "$hosts_file"

    # If we found the host, return JSON
    if [[ -n "$platform" || -n "$connection" ]]; then
        capabilities="${capabilities% }"  # trim trailing space
        jq -nc \
            --arg platform "$platform" \
            --arg connection "${connection:-ssh}" \
            --arg ssh_host "${ssh_host:-$hostname}" \
            --arg description "$description" \
            --argjson concurrency "$concurrency" \
            --argjson enabled "$enabled" \
            --arg capabilities "$capabilities" \
            --arg build_root "$build_root" \
            '{
                platform: $platform,
                connection: $connection,
                ssh_host: $ssh_host,
                description: $description,
                concurrency: $concurrency,
                capabilities: ($capabilities | split(" ") | map(select(length > 0))),
                enabled: $enabled
            } + (if $build_root == "" then {} else {build_root:$build_root} end)' || return 4
        return 0
    fi

    return 1
}

# List hosts using fallback parsing
_hh_list_hosts_fallback() {
    local hosts_file="${DSR_HOSTS_FILE:-${DSR_CONFIG_DIR:-$HOME/.config/dsr}/hosts.yaml}"

    if [[ ! -f "$hosts_file" ]]; then
        return 1
    fi

    local in_hosts=false
    local line

    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" =~ ^hosts: ]]; then
            in_hosts=true
            continue
        fi

        $in_hosts || continue

        # Exit hosts section
        if [[ "$line" =~ ^[a-zA-Z] ]]; then
            break
        fi

        # Host name at 2-space indent
        if [[ "$line" =~ ^[[:space:]][[:space:]]([a-zA-Z_][a-zA-Z0-9_-]*): ]]; then
            local host_name="${BASH_REMATCH[1]}"
            local host_json
            host_json=$(_hh_get_host_config "$host_name") || return $?
            if jq -e '.enabled == true' <<< "$host_json" >/dev/null; then
                echo "$host_name"
            fi
        fi
    done < "$hosts_file"
}

# Resolve the COMPLETE document before selecting a host. Serializing a YAML
# fragment first leaves aliases pointing at anchors that are no longer present
# (GH #21). Reuse the configuration layer's duplicate-key/single-document gate.
_hh_read_hosts_json() {
    local hosts_file="${DSR_HOSTS_FILE:-${DSR_CONFIG_DIR:-$HOME/.config/dsr}/hosts.yaml}"
    local document hosts
    document=$(_config_read_single_mapping_json "$hosts_file") || return 4
    if ! hosts=$(jq -ceS '
        .hosts | if type == "object" and
            all(keys[]; test("^[A-Za-z][A-Za-z0-9_-]*$")) and
            all(.[]; type == "object")
        then . else error("hosts must be a mapping of named host objects") end
    ' <<< "$document" 2>/dev/null); then
        _hh_log_error "Invalid hosts mapping in: $hosts_file"
        return 4
    fi
    printf '%s\n' "$hosts"
}

# Both parsers feed exactly one typed JSON object to health admission. Defaults
# apply only to absent/null optional fields, never to malformed values. In
# particular false is not the same as an absent enabled flag, and capabilities
# must remain a list until explicitly joined for the toolchain probe.
_hh_normalize_host_config() {
    local hostname="$1" raw="$2" normalized
    if ! normalized=$(jq -cSe --slurp --arg hostname "$hostname" '
        if length == 1 then .[0] else error("expected one host object") end |
        if type == "object" and
            (.platform | type == "string" and test("^[A-Za-z0-9_-]+/[A-Za-z0-9_-]+$")) and
            (.connection == null or .connection == "local" or .connection == "ssh") and
            (.ssh_host == null or .ssh_host == "" or
                (.ssh_host | type == "string" and test("^[^[:space:][:cntrl:]-][^[:space:][:cntrl:]]*$"))) and
            (.description == null or (.description | type == "string")) and
            (.enabled == null or (.enabled | type == "boolean")) and
            (.concurrency == null or (.concurrency | type == "number" and
                . == floor and . > 0 and . <= 9007199254740991)) and
            (.capabilities == null or (.capabilities | type == "array" and
                all(.[]; type == "string" and test("^[A-Za-z0-9_][A-Za-z0-9_.+-]*$"))))
        then . + {
            connection: (.connection // "ssh"),
            ssh_host: (if .ssh_host == null or .ssh_host == "" then $hostname else .ssh_host end),
            description: (.description // ""),
            capabilities: (.capabilities // []),
            concurrency: (if .concurrency == null then 2 else .concurrency end),
            enabled: (if .enabled == null then true else .enabled end)
        } else error("invalid host configuration fields") end
    ' <<< "$raw" 2>/dev/null); then
        _hh_log_error "Invalid host configuration for: $hostname"
        return 4
    fi
    printf '%s\n' "$normalized"
}

# Return self-contained JSON, 1 for a missing host, 3 for a missing parser, or
# 4 for invalid configuration. A parser failure must never select a fallback.
_hh_get_host_config() {
    local hostname="$1"
    local hosts raw
    [[ "$hostname" =~ ^[A-Za-z][A-Za-z0-9_-]*$ ]] || return 4

    if command -v yq &>/dev/null; then
        hosts=$(_hh_read_hosts_json) || return $?
        jq -e --arg host "$hostname" 'has($host)' <<< "$hosts" >/dev/null || return 1
        raw=$(jq -c --arg host "$hostname" '.[$host]' <<< "$hosts") || return 4
    else
        raw=$(_hh_parse_host_fallback "$hostname") || return $?
    fi
    _hh_normalize_host_config "$hostname" "$raw"
}

# List enabled hosts, optionally restricted to an OS, capability and platform.
# Validate every configured host before returning any names, including hosts
# outside the requested scope. Selection must avoid irrelevant remote probes
# without hiding an invalid inventory or losing YAML capability aliases.
# Usage: _hh_list_hosts [os] [capability] [platform]
_hh_list_hosts() {
    local os="${1:-}" capability="${2:-}" platform="${3:-}"
    local hosts="" names name host_config result=""
    [[ $# -le 3 && ( -z "$os" || "$os" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]*$ ) &&
       ( -z "$platform" || "$platform" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]*/[A-Za-z0-9_][A-Za-z0-9_-]*$ ) &&
       ( -z "$capability" || "$capability" =~ ^[A-Za-z0-9_][A-Za-z0-9_.+-]*$ ) ]] || return 4
    if command -v yq &>/dev/null; then
        hosts=$(_hh_read_hosts_json) || return $?
        names=$(jq -r 'keys[]' <<< "$hosts") || return 4
    else
        names=$(_hh_list_hosts_fallback) || return $?
    fi
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        if [[ -n "$hosts" ]]; then
            host_config=$(jq -c --arg name "$name" '.[$name]' <<< "$hosts") || return 4
            host_config=$(_hh_normalize_host_config "$name" "$host_config") || return $?
        else
            host_config=$(_hh_get_host_config "$name") || return $?
        fi
        if jq -e --arg os "$os" --arg platform "$platform" --arg capability "$capability" '
            .enabled == true and
            ($os == "" or (.platform | split("/")[0]) == $os) and
            ($platform == "" or .platform == $platform) and
            ($capability == "" or (.capabilities | index($capability)) != null)
        ' <<< "$host_config" >/dev/null; then
            result+="$name"$'\n'
        fi
    done <<< "$names"
    [[ -z "$result" ]] || printf '%s\n' "${result%$'\n'}"
    return 0
}

# Health check cache directory and TTL
_HH_CACHE_DIR="${DSR_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/dsr}/health"
_HH_CACHE_TTL=300  # 5 minutes

# Thresholds
_HH_DISK_WARN_THRESHOLD=90   # Warn if disk usage > 90%
_HH_DISK_MIN_FREE_BYTES=21474836480  # 20 GiB per configured build slot; percentage alone only warns
_HH_CLOCK_DRIFT_WARN=30      # Warn if clock drift > 30 seconds
_HH_SSH_TIMEOUT=10           # SSH connect timeout (seconds)
_HH_CMD_TIMEOUT=30           # Command execution timeout (seconds)

_hh_run_with_timeout() {
    run_with_timeout "$@"
}

# Colors for output (if not disabled)
if [[ -z "${NO_COLOR:-}" && -t 2 ]]; then
    _HH_RED=$'\033[0;31m'
    _HH_GREEN=$'\033[0;32m'
    _HH_YELLOW=$'\033[0;33m'
    _HH_BLUE=$'\033[0;34m'
    _HH_NC=$'\033[0m'
else
    _HH_RED='' _HH_GREEN='' _HH_YELLOW='' _HH_BLUE='' _HH_NC=''
fi

_hh_log_info()  { echo "${_HH_BLUE}[health]${_HH_NC} $*" >&2; }
_hh_log_ok()    { echo "${_HH_GREEN}[health]${_HH_NC} $*" >&2; }
_hh_log_warn()  { echo "${_HH_YELLOW}[health]${_HH_NC} $*" >&2; }
_hh_log_error() { echo "${_HH_RED}[health]${_HH_NC} $*" >&2; }

# Initialize cache directory
_hh_init_cache() {
    mkdir -p "$_HH_CACHE_DIR"
}

# Get cache file path for a host
_hh_cache_file() {
    local hostname="$1"
    [[ "$hostname" =~ ^[A-Za-z][A-Za-z0-9_-]*$ ]] || return 4
    echo "$_HH_CACHE_DIR/${hostname}.json"
}

# Normalize the actual writable locations selected by a native operation. A
# role can name several paths; only exact role/path duplicates are collapsed.
# These paths are data for the receiving host, never remote shell fragments.
_hh_writable_paths_json() {
    jq -ces '
        if length != 1 then error("expected one writable-path request") else .[0] end |
        if type != "array" or length > 128 or
           (all(.[]; type == "object" and (keys | sort) == ["path","role"] and
                (.role | type == "string" and test("^[a-z][a-z0-9_]{0,63}$")) and
                (.path | type == "string" and length <= 4096 and startswith("/") and
                    (test("[\\x00-\\x1f\\x7f]|(^|/)\\.\\.?(/|$)|//") | not))) | not)
        then error("invalid writable-path request")
        else unique_by([.role,.path]) end
    ' <<< "${1-[]}" 2>/dev/null
}

# Bind cached admission to the normalized host and the policy that produced it.
# Retain only the digest, not arbitrary host fields (which may be private).
# Bump the schema whenever probe/admission semantics change incompatibly.
_hh_admission_fingerprint() {
    local host_config="$1" requested_paths="${2-[]}" contract digest
    contract=$(jq -ncS --argjson host "$host_config" \
        --argjson requested_paths "$requested_paths" \
        --arg disk_warn "$_HH_DISK_WARN_THRESHOLD" \
        --arg disk_min_free "$_HH_DISK_MIN_FREE_BYTES" \
        --arg clock_warn "$_HH_CLOCK_DRIFT_WARN" \
        --arg ssh_timeout "$_HH_SSH_TIMEOUT" \
        --arg command_timeout "$_HH_CMD_TIMEOUT" \
        --arg storage_metadata_timeout "${DSR_STORAGE_METADATA_TIMEOUT:-60}" \
        '{schema:"dsr-host-admission-v11",host:$host,writable_paths:$requested_paths,policy:{
            disk_warn:$disk_warn,clock_warn:$clock_warn,
            disk_min_free_bytes:$disk_min_free,
            ssh_timeout:$ssh_timeout,command_timeout:$command_timeout,
            storage_metadata_timeout:$storage_metadata_timeout}}') || return 4
    if command -v sha256sum >/dev/null 2>&1; then
        digest=$(printf '%s\n' "$contract" | sha256sum) || return 3
    elif command -v shasum >/dev/null 2>&1; then
        digest=$(printf '%s\n' "$contract" | shasum -a 256) || return 3
    else
        return 3
    fi
    digest="${digest%% *}"
    [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || return 4
    printf '%s\n' "$digest"
}

# Read one snapshot and validate THAT result, not a pathname which another
# health checker might replace between validation and consumption. The expected
# fingerprint is mandatory at build admission; the optional form supports
# existing low-level cache inspection without authorizing a build.
_hh_cache_get() {
    local hostname="$1"
    local expected_fingerprint="${2:-}"
    local host_config="${3:-}" cache_file result
    cache_file=$(_hh_cache_file "$hostname") || return 1

    if [[ ! -f "$cache_file" || -L "$cache_file" ]]; then
        return 1
    fi
    result=$(_hh_cache_read "$hostname") || return 1

    # A hostname can switch between local and split storage, or change its
    # mapping/budgets. A fresh timestamp does not authorize the new contract.
    local storage storage_status=0
    storage=$(config_windows_storage_json "$hostname") || storage_status=$?
    case "$storage_status" in
        0)
            jq -e --argjson storage "$storage" \
                '.checks.disk_space.storage_contract == $storage' \
                <<< "$result" >/dev/null 2>&1 || return 1
            ;;
        1)
            jq -e '.checks.disk_space | .storage_contract == null and
                .admission != "split-storage-role-budgets-v1" and .path != "split-storage"' \
                <<< "$result" >/dev/null 2>&1 || return 1
            ;;
        *) return 1 ;;
    esac

    if ! jq -se --arg hostname "$hostname" --arg fingerprint "$expected_fingerprint" '
        length == 1 and (.[0] |
        type == "object" and
        .hostname == $hostname and
        ($fingerprint == "" or .admission_fingerprint == $fingerprint) and
        (.platform | type == "string") and
        (.description | type == "string") and
        (.connection | type == "string") and
        ((.status == "ok" or .status == "warning") and .healthy == true or
         .status == "error" and .healthy == false) and
        (.errors | type == "number" and . >= 0 and . == floor) and
        (.warnings | type == "number" and . >= 0 and . == floor) and
        (if .healthy then .errors == 0 and .checks.connectivity.reachable == true and
            (if .status == "ok" then .warnings == 0 else .warnings > 0 end)
         else .errors > 0 end) and
        (.checks | type == "object") and
        (.checks.connectivity | type == "object") and
        (.checks.disk_space | type == "object") and
        (.checks.disk_space.admission != "split-storage-role-budgets-v1" or
         .checks.disk_space.lock_range == "cargo-win32-whole-u64-v1") and
        (.checks.toolchains | type == "object") and
        (.checks.docker | type == "object") and
        (.checks.clock_drift | type == "object") and
        (.checked_at | type == "string"))
    ' <<< "$result" >/dev/null 2>&1; then
        return 1
    fi

    # A configuration fingerprint is not evidence that the nested disk result
    # is complete or agrees with its outer healthy flag. Re-admit successful
    # cached observations with the same policy used for fresh disk probes.
    # Failed observations remain useful diagnostics and cannot admit a host.
    if jq -e '.healthy' <<< "$result" >/dev/null; then
        if [[ -n "$expected_fingerprint" ]]; then
            local requested current_fingerprint
            [[ -n "$host_config" ]] || host_config=$(_hh_get_host_config "$hostname") || return 1
            requested=$(jq -c '.checks.disk_space.requested_paths // []' <<< "$result") || return 1
            requested=$(_hh_writable_paths_json "$requested") || return 1
            current_fingerprint=$(_hh_admission_fingerprint "$host_config" "$requested") || return 1
            [[ "$current_fingerprint" == "$expected_fingerprint" ]] || return 1
        fi
        _hh_cached_disk_evidence_valid "$result" "$host_config" || return 1
    fi

    local cache_age file_mtime now
    now=$(date +%s) || return 1
    if [[ "$(uname)" == "Darwin" ]]; then
        file_mtime=$(stat -f %m "$cache_file") || return 1
    else
        file_mtime=$(stat -c %Y "$cache_file") || return 1
    fi
    [[ "$now" =~ ^[0-9]+$ && "$file_mtime" =~ ^[0-9]+$ ]] || return 1
    cache_age=$((now - file_mtime))

    [[ $cache_age -ge 0 && $cache_age -lt $_HH_CACHE_TTL ]] || return 1
    printf '%s\n' "$result"
}

# Check cache validity without emitting its contents.
_hh_cache_valid() {
    _hh_cache_get "$@" >/dev/null
}

# Read cached result
_hh_cache_read() {
    local hostname="$1"
    local cache_file
    cache_file=$(_hh_cache_file "$hostname") || return 4
    cat "$cache_file" 2>/dev/null
}

# Write cache result
_hh_cache_write() (
    local hostname="$1"
    local result="$2"
    local cache_file staged
    cache_file=$(_hh_cache_file "$hostname") || return 4
    # Never truncate a visible receipt or follow a linked destination. Stage
    # privately in the same directory and publish through one atomic rename.
    [[ ! -L "$cache_file" && ( ! -e "$cache_file" || -f "$cache_file" ) ]] || return 1
    jq -se 'length == 1' <<< "$result" >/dev/null 2>&1 || return 1
    staged=$(mktemp "$_HH_CACHE_DIR/.${hostname}.XXXXXXXX") || return 1
    trap 'rm -f -- "$staged"' EXIT
    trap 'exit 1' HUP INT TERM
    printf '%s\n' "$result" > "$staged" || return 1
    [[ ! -L "$cache_file" && ( ! -e "$cache_file" || -f "$cache_file" ) ]] || return 1
    mv -f -- "$staged" "$cache_file"
)

# Clear cache for a host or all hosts
host_health_clear_cache() {
    local hostname="${1:-}"
    if [[ -n "$hostname" ]]; then
        local cache_file
        cache_file=$(_hh_cache_file "$hostname") || return 4
        rm -f -- "$cache_file"
    else
        rm -f "$_HH_CACHE_DIR"/*.json 2>/dev/null
    fi
}

# Execute command on host (local or SSH)
# Usage: _hh_exec_on_host <hostname> <connection_type> <ssh_host> <command>
# Returns: command output
_hh_exec_on_host() {
    local hostname="$1"
    local connection="$2"
    local ssh_host="$3"
    local cmd="$4"

    if [[ "$connection" == "local" ]]; then
        _hh_run_with_timeout "$_HH_CMD_TIMEOUT" bash -c "$cmd" 2>/dev/null
    else
        _hh_run_with_timeout "$_HH_CMD_TIMEOUT" ssh -n "${_DSR_SSH_OPTIONS[@]}" \
            -o ConnectTimeout="$_HH_SSH_TIMEOUT" \
            -o BatchMode=yes \
            -o StrictHostKeyChecking=accept-new \
            "$ssh_host" "$cmd" 2>/dev/null
    fi
}

# A terminal native signal must stop admission, not become an unavailable
# host that the selector can replace. Owned supervisor outcomes (124, 125,
# 137) and SSH transport failure (255) retain their ordinary failure policy.
_hh_interrupted() {
    [[ "$1" =~ ^(0|[1-9][0-9]{0,2})$ ]] || return 1
    (( $1 >= 129 && $1 <= 192 && $1 != 137 ))
}

_hh_interruption_result() {
    local hostname="$1" phase="$2" status="$3"
    _hh_log_error "Host readiness interrupted for $hostname during $phase (exit $status)"
    [[ "${4:-true}" == true ]] || return 0
    jq -nc --arg hostname "$hostname" --arg phase "$phase" --argjson code "$status" \
        '{hostname:$hostname,status:"interrupted",healthy:false,
          interruption:{stage:$phase,exit_code:$code}}'
}

# Check SSH connectivity
# Returns: JSON object { "reachable": bool, "latency_ms": int, "error": string }
_hh_check_connectivity() {
    local hostname="$1"
    local connection="$2"
    local ssh_host="$3"

    if [[ "$connection" == "local" ]]; then
        echo '{"reachable": true, "latency_ms": 0, "method": "local"}'
        return 0
    fi

    # SSH connectivity test with timing
    local start_ms end_ms latency_ms
    start_ms=$(_get_ms_timestamp)

    if _hh_run_with_timeout "$_HH_SSH_TIMEOUT" ssh -n "${_DSR_SSH_OPTIONS[@]}" \
        -o ConnectTimeout="$_HH_SSH_TIMEOUT" \
        -o BatchMode=yes \
        -o StrictHostKeyChecking=accept-new \
        "$ssh_host" "echo ok" &>/dev/null; then

        end_ms=$(_get_ms_timestamp)
        latency_ms=$((end_ms - start_ms))
        [[ $latency_ms -lt 0 ]] && latency_ms=0

        echo "{\"reachable\": true, \"latency_ms\": $latency_ms, \"method\": \"ssh\"}"
        return 0
    else
        local probe_status=$?
        _hh_interrupted "$probe_status" && return "$probe_status"
        echo '{"reachable": false, "latency_ms": null, "method": "ssh", "error": "SSH connection failed"}'
        return 1
    fi
}

# Encode only the split-storage probe. The outer command is trusted ASCII:
# payload text (including Unicode, quotes and shell metacharacters) exists only
# inside gzip/base64, never as shell syntax. Avoid wrapping that base64 again
# in UTF-16/base64, which exceeds Windows' command limit for the Win32 probe.
_hh_windows_storage_command() {
    local payload wrapper command
    payload=$(gzip -n -c | base64 | tr -d '\r\n') || return 4
    [[ "$payload" =~ ^[A-Za-z0-9+/=]+$ ]] || return 4
    wrapper="& ([ScriptBlock]::Create([IO.StreamReader]::new([IO.Compression.GZipStream]::new([IO.MemoryStream]::new([Convert]::FromBase64String('$payload')),[IO.Compression.CompressionMode]::Decompress),[Text.Encoding]::UTF8).ReadToEnd()))"
    case "$wrapper" in *'$'*|*'`'*|*'"'*|*'\\'*) return 4 ;; esac
    command="powershell -NoProfile -NonInteractive -Command \"$wrapper\""
    [[ ${#command} -lt 7000 ]] || return 4
    printf '%s\n' "$command"
}

# Default capacity is budgeted for every configured simultaneous build. This
# is a conservative observation, not a disk reservation: roles on the same
# filesystem/container compare against one budget, never a sum of role copies.
# Validate operands BEFORE arithmetic and keep the result exactly representable
# in the JSON numbers used by every admission path.
_hh_disk_minimum_bytes() {
    local minimum="${1:-}" concurrent_builds="${2-1}"
    [[ "$minimum" =~ ^[0-9]{1,16}$ && "$concurrent_builds" =~ ^[0-9]{1,16}$ ]] || return 4
    minimum=$((10#$minimum))
    concurrent_builds=$((10#$concurrent_builds))
    [[ $minimum -gt 0 && $minimum -le 9007199254740991 && $concurrent_builds -gt 0 ]] || return 4
    (( concurrent_builds <= 9007199254740991 / minimum )) || return 4
    printf '%s\n' "$((minimum * concurrent_builds))"
}

_hh_disk_concurrency() {
    # Keep omitted host limits aligned with host_selector.sh, which admits two
    # simultaneous builds by default. Explicit floor-only helpers still use
    # one budget so the configured split-root reserve is never multiplied.
    jq -ers '
        if length == 1 and (.[0]|type == "object") then .[0]
        else error("invalid host for disk admission") end |
        (if .concurrency == null then 2 else .concurrency end) |
        if type == "number" and . == floor and . > 0 and . <= 9007199254740991
        then . else error("invalid disk concurrency") end
    ' <<< "$1" 2>/dev/null
}

# Check disk space
# Returns: JSON object { "path": str, "usage_percent": int, "available_gb": float, "status": str }
# Classify raw counts, never rounded GiB. APFS can report a modest usage
# percentage for the sealed System volume while its shared container is full.
# Bound decimal input before Bash arithmetic so malformed probes cannot wrap
# integers or be interpreted as shell arithmetic expressions.
_hh_disk_status() {
    local usage="${1:-}" available_kb="${2:-}" minimum_bytes="${3:-}"
    local warning="${_HH_DISK_WARN_THRESHOLD:-}"
    [[ "$usage" =~ ^[0-9]{1,3}$ && "$available_kb" =~ ^[0-9]{1,13}$ &&
       "$minimum_bytes" =~ ^[0-9]{1,16}$ && "$warning" =~ ^[0-9]{1,3}$ ]] || return 4
    usage=$((10#$usage))
    available_kb=$((10#$available_kb))
    minimum_bytes=$(_hh_disk_minimum_bytes "$minimum_bytes" "${4-1}") || return 4
    warning=$((10#$warning))
    [[ $usage -le 100 && $available_kb -le 8796093022207 &&
       $minimum_bytes -gt 0 && $minimum_bytes -le 9007199254740991 && $warning -le 100 ]] || return 4
    if (( available_kb < (minimum_bytes + 1023) / 1024 )); then
        printf 'error\n'
    elif (( usage > warning )); then
        printf 'warning\n'
    else
        printf 'ok\n'
    fi
}

# Classify an original df/Windows scalar observation retained in the cache.
# These probes transport whole KiB; do not round an inconsistent byte count
# into admission. The existing classifier owns the actual floor/warning rule.
_hh_cached_scalar_disk_status() {
    local observation="$1" minimum="$2" concurrent_builds="${3-1}"
    local counts usage available_kb
    counts=$(jq -er '
        if (.usage_percent | type == "number" and . >= 0 and . <= 100 and . == floor) and
           (.available_bytes | type == "number" and . >= 0 and . <= 9007199254740991 and
                . == floor and . % 1024 == 0) and
           (.available_gb | type == "number" and . >= 0)
        then "\(.usage_percent) \(.available_bytes / 1024)"
        else error("invalid cached scalar disk observation") end
    ' <<< "$observation" 2>/dev/null) || return 1
    read -r usage available_kb <<< "$counts"
    _hh_disk_status "$usage" "$available_kb" "$minimum" "$concurrent_builds"
}

# Cached success must retain the raw observations needed to reproduce its disk
# verdict. In particular, neither an empty disk object nor a forged role status
# may inherit the outer healthy flag. Reuse the production Unix role policy so
# APFS quotas, shared containers, split allowances and concurrency cannot drift.
_hh_cached_disk_evidence_valid() {
    local result="$1" host_config="${2:-}" disk platform profile concurrent_builds minimum expected
    disk=$(jq -ce '.checks.disk_space' <<< "$result") || return 1
    platform=$(jq -er '.platform' <<< "$result") || return 1
    profile=$(jq -r '.admission // ""' <<< "$disk") || return 1
    if ! jq -e '
        (.checks.disk_space.status == "ok" or .checks.disk_space.status == "warning") and
        .checks.disk_space.error == null and .checks.disk_space.probe_error == null and
        (if .checks.disk_space.status == "warning" then .status == "warning" and .warnings > 0 else true end)
    ' <<< "$result" >/dev/null; then return 1; fi
    concurrent_builds=$(jq -er '.concurrent_builds |
        select(type == "number" and . > 0 and . == floor and . <= 9007199254740991)' <<< "$disk") || return 1
    minimum=$(_hh_disk_minimum_bytes "$_HH_DISK_MIN_FREE_BYTES" "$concurrent_builds") || return 1
    if [[ -n "$host_config" ]]; then
        local configured_builds configured_storage storage_status=0 hostname
        configured_builds=$(_hh_disk_concurrency "$host_config") || return 1
        [[ "$concurrent_builds" == "$configured_builds" ]] || return 1
        jq -e --arg platform "$platform" '.platform == $platform' <<< "$host_config" >/dev/null || return 1
        if [[ "$platform" != windows/* ]]; then
            hostname=$(jq -er '.hostname' <<< "$result") || return 1
            configured_storage=$(config_unix_storage_json "$hostname") || storage_status=$?
            case "$storage_status" in
                0)
                    [[ "$profile" == unix-split-storage-v2 ]] || return 1
                    jq -e --argjson contract "$configured_storage" \
                        '.unix_storage_contract == $contract' <<< "$disk" >/dev/null || return 1
                    ;;
                1)
                    local configured_root
                    [[ "$profile" == unix-writable-roles-v2 ]] || return 1
                    configured_root=$(_hh_unix_build_root "$host_config") || return 1
                    jq -e --arg root "$configured_root" '
                        [.roles[] | select(.role == "build_root" and .requested != true) | .path] == [$root]
                    ' <<< "$disk" >/dev/null || return 1
                    ;;
                *) return 1 ;;
            esac
        fi
    fi

    case "$profile" in
        unix-writable-roles-v2|unix-split-storage-v2)
            [[ "$platform" != windows/* ]] || return 1
            local split=null requested root build root_status root_admitted build_status root_minimum
            requested=$(jq -ce '.requested_paths' <<< "$disk") || return 1
            if [[ "$profile" == unix-split-storage-v2 ]]; then
                split=$(jq -ce '.unix_storage_contract' <<< "$disk") || return 1
            fi
            expected=$(_hh_writable_storage_verdict "$split" "$requested" "$concurrent_builds" <<< "$disk" 2>/dev/null) || return 1
            if [[ "$profile" == unix-split-storage-v2 ]]; then
                root=$(jq -ce '.root' <<< "$disk") || return 1
                build=$(jq -ce '.build_root' <<< "$disk") || return 1
                root_minimum=$(jq -er '.root_min_free_bytes' <<< "$split") || return 1
                root_status=$(_hh_cached_scalar_disk_status "$root" "$_HH_DISK_MIN_FREE_BYTES" "$concurrent_builds") || return 1
                root_admitted=$(_hh_cached_scalar_disk_status "$root" "$root_minimum") || return 1
                build_status=$(_hh_cached_scalar_disk_status "$build" "$_HH_DISK_MIN_FREE_BYTES" "$concurrent_builds") || return 1
                [[ "$root_admitted" != error && "$build_status" != error ]] || return 1
                jq -e --argjson split "$split" --argjson minimum "$minimum" \
                    --arg root_status "$root_status" --arg admitted "$root_admitted" --arg build_status "$build_status" '
                    .root.path == "/" and .root.status == $root_status and .root.admitted_as == $admitted and
                    .root.min_free_bytes == $split.root_min_free_bytes and
                    .build_root.path == $split.build_root and .build_root.status == $build_status and
                    .build_root.min_free_bytes == $minimum
                ' <<< "$disk" >/dev/null || return 1
                expected=$(jq -c --argjson disk "$disk" --argjson split "$split" '
                    . + {admission:"unix-split-storage-v2",unix_storage_contract:$split,
                         root:$disk.root,build_root:$disk.build_root} |
                    .status = (if .status == "error" then "error"
                               elif .status == "warning" or .root.admitted_as == "warning" or .build_root.status == "warning"
                               then "warning" else "ok" end)
                ' <<< "$expected") || return 1
            fi
            jq -ne --argjson expected "$expected" --argjson disk "$disk" \
                '$expected == $disk and ($expected.status == "ok" or $expected.status == "warning")' >/dev/null
            ;;
        "")
            [[ "$platform" == windows/* ]] || return 1
            expected=$(_hh_cached_scalar_disk_status "$disk" "$_HH_DISK_MIN_FREE_BYTES" "$concurrent_builds") || return 1
            jq -e --arg expected "$expected" --argjson minimum "$minimum" '
                .path == "/" and .min_free_bytes == $minimum and .status == $expected and
                (.status == "ok" or .status == "warning")
            ' <<< "$disk" >/dev/null
            ;;
        split-storage-role-budgets-v1)
            [[ "$platform" == windows/* ]] || return 1
            # Windows split storage reports byte counts rather than the scalar
            # probe's KiB. Preserve exact source reserve and target boundaries;
            # reproduce PowerShell Math.Round (ties to even) only for pressure.
            jq -e --argjson minimum "$minimum" '
                def whole: type == "number" and . >= 0 and . <= 9007199254740991 and . == floor;
                def volume: (.free_bytes|whole) and (.size_bytes|whole) and
                    .size_bytes > 0 and .free_bytes <= .size_bytes;
                def usage:
                    (100 - (.free_bytes/.size_bytes*100)) |
                    floor as $lower |
                    if . - $lower < 0.5 then $lower
                    elif . - $lower > 0.5 then $lower+1
                    elif $lower % 2 == 0 then $lower else $lower+1 end;
                .storage_contract as $contract |
                ([ $minimum, $contract.target_min_free_bytes ] | max) as $target_minimum |
                (.source|volume) and (.target|volume) and
                .source.path == ($contract.source_drive + ":") and .path == .source.path and
                .target.path == ($contract.drive + ":") and
                .target.provider == ("\\\\" + $contract.server + ($contract.export | gsub("/"; "\\"))) and
                .source.free_bytes >= ($contract.source_budget_bytes + $contract.source_reserve_bytes) and
                .target.free_bytes >= $target_minimum and .target.min_free_bytes == $target_minimum and
                .lock_probe == "independent-process-exclusion-and-reacquisition" and
                .lock_range == "cargo-win32-whole-u64-v1" and
                .usage_percent == (.source|usage) and
                .status == (if (.source|usage) > 90 or (.target|usage) > 90 then "warning" else "ok" end)
            ' <<< "$disk" >/dev/null 2>&1
            ;;
        *) return 1 ;;
    esac
}

# Probe default writable roles in the actual host process environment. Only
# the selected build root travels from the controller; HOME/CARGO_HOME/TMPDIR
# belong to the receiving host. Paths are data, not shell programs. This is a
# read-only capacity observation, not a reservation or a compiler attestation.
_hh_unix_writable_probe_script() {
    cat <<'DSR_WRITABLE_PROBE'
import base64
import json
import os
import plistlib
import re
import subprocess
import sys
import time
import uuid

MAX_BYTES = 9007199254740991

def whole(value, positive=False):
    if type(value) is not int or not int(positive) <= value <= MAX_BYTES:
        raise ValueError('invalid APFS byte count')
    return value

def device(value):
    if not isinstance(value, str) or not re.fullmatch(r'disk[0-9]+(?:s[0-9]+)*', value):
        raise ValueError('invalid APFS device identity')
    return value

def identifier(value):
    if not isinstance(value, str):
        raise ValueError('invalid APFS container UUID')
    parsed = uuid.UUID(value)
    if parsed.int == 0 or str(parsed) != value.lower():
        raise ValueError('invalid APFS container UUID')
    return str(parsed)

class UniqueDict(dict):
    def __setitem__(self, key, value):
        if key in self:
            raise ValueError('duplicate diskutil plist key')
        super().__setitem__(key, value)

def plist(data):
    if not 0 < len(data) <= 16 * 1024 * 1024:
        raise ValueError('missing or excessive diskutil plist')
    result = plistlib.loads(data, dict_type=UniqueDict)
    if not isinstance(result, dict):
        raise ValueError('diskutil plist must be a dictionary')
    return result

def apfs_inventory(data):
    """Read one authoritative container observation, never sum volume free space."""
    values = plist(data).get('Containers')
    if not isinstance(values, list):
        raise ValueError('missing APFS container inventory')
    containers, volumes = {}, {}
    for value in values:
        ref = device(value['ContainerReference'])
        uid = identifier(value['APFSContainerUUID'])
        total, available = whole(value['CapacityCeiling'], True), whole(value['CapacityFree'])
        if ref in containers or available > total:
            raise ValueError('duplicate or inconsistent APFS container')
        containers[ref] = dict(container_id=ref, container_uuid=uid,
                               available_bytes=available, total_bytes=total)
        if not isinstance(value['Volumes'], list):
            raise ValueError('missing APFS volume inventory')
        for volume in value['Volumes']:
            volume_id = device(volume['DeviceIdentifier'])
            used = whole(volume['CapacityInUse'])
            quota = whole(volume['CapacityQuota'])
            reserve = whole(volume['CapacityReserve'])
            if volume_id in volumes or used > total or reserve > total or (quota and reserve > quota):
                raise ValueError('duplicate or inconsistent APFS volume')
            volumes[volume_id] = dict(container_id=ref, used_bytes=used,
                                      quota_bytes=quota, reserve_bytes=reserve)
    return containers, volumes

def bind_apfs(rows, infos, inventory):
    containers, volumes = inventory
    result = []
    for original in rows:
        row = dict(original)
        row['capacity_group'] = 'filesystem:' + row['filesystem_id']
        info = infos.get(row['filesystem_id'])
        if info is not None:
            if not isinstance(info, dict) or not isinstance(info.get('FilesystemType'), str):
                raise ValueError('missing disk filesystem identity')
            if info['FilesystemType'].lower() == 'apfs':
                volume_id = device(info['DeviceIdentifier'])
                ref = device(info['APFSContainerReference'])
                volume, container = volumes.get(volume_id), containers.get(ref)
                if volume is None or container is None or volume['container_id'] != ref:
                    raise ValueError('APFS volume is absent from its selected container')
                # Unrelated attached clones can share a UUID. Only a selected
                # pool enters the capacity verdict, and its UUID must still be
                # unique across the complete inventory to identify that pool.
                if sum(c['container_uuid'] == container['container_uuid']
                       for c in containers.values()) != 1:
                    raise ValueError('selected APFS container UUID is ambiguous')
                available = min(row['available_bytes'], container['available_bytes'])
                total = min(row['total_bytes'], container['total_bytes'])
                quota = volume['quota_bytes']
                if quota:
                    available = min(available, max(0, quota - volume['used_bytes']))
                    total = min(total, quota)
                row['filesystem_available_bytes'] = row['available_bytes']
                row['filesystem_total_bytes'] = row['total_bytes']
                row['available_bytes'], row['total_bytes'] = available, total
                row['usage_percent'] = max(row['usage_percent'],
                    ((total - available) * 100 + total - 1) // total,
                    ((container['total_bytes'] - container['available_bytes']) * 100 +
                     container['total_bytes'] - 1) // container['total_bytes'])
                row['capacity_group'] = 'apfs:' + container['container_uuid']
                row['apfs'] = dict(container, volume_id=volume_id, **{
                    key: volume[key] for key in ('used_bytes', 'quota_bytes', 'reserve_bytes')})
        result.append(row)
    return result

def macos_capacities(rows):
    # The host's native diskutil is read-only here. Bound the whole metadata
    # phase, not one full timeout per role. No shell parsing or PATH-selected
    # replacement tool participates in selecting devices or containers. The
    # bound is argv[3] (DSR_STORAGE_METADATA_TIMEOUT, default 60 seconds).
    deadline = time.monotonic() + (int(sys.argv[3]) if len(sys.argv) > 3 else 60)
    def read(*arguments):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise ValueError('APFS metadata deadline exceeded')
        return subprocess.run(arguments, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              check=True, timeout=remaining, env=dict(os.environ, LC_ALL='C')).stdout
    infos = {}
    for row in rows:
        fsid = row['filesystem_id']
        if fsid in infos:
            continue
        # df identifies the mounted device even for Data-volume firmlinks
        # (e.g. /Users); diskutil takes that device, not an arbitrary subfolder.
        lines = read('/bin/df', '-Pk', row['probe_path']).decode('utf-8').splitlines()
        if len(lines) != 2 or len(lines[1].split()) < 6:
            raise ValueError('ambiguous macOS filesystem observation')
        mounted = lines[1].split()[0]
        if not mounted.startswith('/dev/'):
            infos[fsid] = None  # Network filesystems retain their statvfs limit.
            continue
        selected = device(mounted[5:])
        info = plist(read('/usr/sbin/diskutil', 'info', '-plist', mounted))
        if info.get('DeviceIdentifier') != selected:
            raise ValueError('mounted device changed during diskutil observation')
        infos[fsid] = info
    inventory = ({}, {})
    if any(info is not None and str(info.get('FilesystemType', '')).lower() == 'apfs'
           for info in infos.values()):
        inventory = apfs_inventory(read('/usr/sbin/diskutil', 'apfs', 'list', '-plist'))
    return bind_apfs(rows, infos, inventory)

def safe_path(value):
    if not isinstance(value, str) or not value.startswith('/') or any(ord(c) < 32 or ord(c) == 127 for c in value):
        raise ValueError('writable role requires an absolute path without controls')
    return value

def observe(role, selected, allow_missing=False):
    selected = safe_path(selected)
    actual = selected.rstrip('/') or '/'
    while allow_missing:
        try:
            os.stat(actual)
            break
        except FileNotFoundError:
            # Resolve only after finding an existing directory. Resolving a
            # dangling symlink first would silently admit its unrelated parent.
            if os.path.lexists(actual):
                raise ValueError('writable role contains a dangling symlink: ' + role)
            parent = os.path.dirname(actual.rstrip('/'))
            if not parent or parent == actual:
                raise ValueError('writable role has no existing parent: ' + role)
            actual = parent
    if not os.path.isdir(actual):
        raise ValueError('required writable role is not an existing directory: ' + role + ': ' + selected)
    actual = os.path.realpath(actual)
    info = os.statvfs(actual)
    block = info.f_frsize or info.f_bsize
    available, total = info.f_bavail * block, info.f_blocks * block
    if block <= 0 or not 0 <= available <= total <= 9007199254740991 or total == 0:
        raise ValueError('invalid filesystem capacity: ' + role)
    # APFS System used-block counts exclude other volumes in the container.
    # Use actual available/total counts, not System used/(used+available).
    used = ((total - available) * 100 + total - 1) // total
    return dict(role=role, path=selected, probe_path=actual,
                filesystem_id=str(os.stat(actual).st_dev), usage_percent=used,
                available_bytes=available, total_bytes=total)

def main():
    home = safe_path(os.environ.get('HOME'))
    cargo = os.environ.get('CARGO_HOME')
    temp = os.environ.get('TMPDIR') or '/tmp'
    root = '/System/Volumes/Data' if sys.platform == 'darwin' and os.path.isdir('/System/Volumes/Data') else '/'
    rows = [observe('root', root), observe('home', home),
            observe('build_root', sys.argv[1]),
            observe('cargo_home', cargo or os.path.join(home, '.cargo'), allow_missing=not cargo),
            observe('temp', temp)]
    target = os.environ.get('CARGO_TARGET_DIR')
    if target:
        rows.append(observe('cargo_target', target))
    requested = json.loads(base64.b64decode(sys.argv[2], validate=True)) if len(sys.argv) > 2 else []
    if not isinstance(requested, list) or len(requested) > 128:
        raise ValueError('invalid requested writable roles')
    for entry in requested:
        if not isinstance(entry, dict) or set(entry) != {'role', 'path'} or not isinstance(entry['role'], str) or not re.fullmatch(r'[a-z][a-z0-9_]{0,63}', entry['role']):
            raise ValueError('invalid requested writable role')
        row = observe(entry['role'], entry['path'], allow_missing=True)
        row['requested'] = True
        rows.append(row)
    rows = macos_capacities(rows) if sys.platform == 'darwin' else bind_apfs(rows, {}, ({}, {}))
    for row in rows:
        if str(os.stat(row['probe_path']).st_dev) != row['filesystem_id']:
            raise ValueError('writable filesystem changed during capacity observation')
    print(json.dumps(dict(roles=rows, requested_paths=requested), sort_keys=True, separators=(',', ':')))

if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, TypeError, IndexError, KeyError, AttributeError,
            plistlib.InvalidFileException, subprocess.SubprocessError) as error:
        print('writable storage probe: ' + str(error), file=sys.stderr)
        sys.exit(1)
DSR_WRITABLE_PROBE
}

_hh_unix_build_root() {
    jq -ers 'if length == 1 and (.[0]|type == "object") then .[0] else error("invalid host") end |
        if .build_root == null then "/var/tmp"
        elif (.build_root|type == "string" and test("^/[A-Za-z0-9_./:+-]+$") and
             (test("(^|/)\\.\\.?(/|$)|//")|not)) then .build_root
        else error("invalid build root") end' <<< "$1" 2>/dev/null
}

_hh_default_unix_storage_admission() {
    local hostname="$1" connection="$2" ssh_host="$3" host_config="${4:-}"
    local split_storage="${5-null}"
    local requested_paths="${6-[]}" encoded_paths
    local config_status=0 build_root script result concurrent_builds
    if ! requested_paths=$(_hh_writable_paths_json "$requested_paths") || \
       ! encoded_paths=$(printf '%s' "$requested_paths" | base64 | tr -d '\r\n') || \
       [[ ! "$encoded_paths" =~ ^[A-Za-z0-9+/=]+$ ]]; then
        echo '{"path":"writable-storage","status":"error","error":"Invalid requested writable paths"}'
        return 1
    fi
    if [[ -z "$host_config" ]]; then
        host_config=$(_hh_get_host_config "$hostname") || config_status=$?
        if [[ $config_status -ne 0 ]]; then
            echo '{"path":"writable-storage","status":"error","error":"Cannot select configured writable storage"}'
            return 1
        fi
    fi
    if ! concurrent_builds=$(_hh_disk_concurrency "$host_config") ||
       ! _hh_disk_minimum_bytes "$_HH_DISK_MIN_FREE_BYTES" "$concurrent_builds" >/dev/null; then
        echo '{"path":"writable-storage","status":"error","error":"Invalid disk concurrency or overflowing free-space requirement"}'
        return 1
    fi
    build_root=$(_hh_unix_build_root "$host_config") || {
        echo '{"path":"writable-storage","status":"error","error":"Invalid Unix build root"}'
        return 1
    }
    # macOS diskutil can take longer than the default APFS metadata deadline
    # on a heavily loaded host. The probe's command bound stays 10 s above it,
    # and never below the usual command timeout.
    local metadata_timeout="${DSR_STORAGE_METADATA_TIMEOUT:-60}" probe_timeout
    if [[ ! "$metadata_timeout" =~ ^[1-9][0-9]{0,2}$ ]] || (( metadata_timeout > 600 )); then
        echo '{"path":"writable-storage","status":"error","error":"Invalid DSR_STORAGE_METADATA_TIMEOUT (whole seconds, 1 to 600)"}'
        return 1
    fi
    probe_timeout=$(( metadata_timeout + 10 > _HH_CMD_TIMEOUT ? metadata_timeout + 10 : _HH_CMD_TIMEOUT ))
    script="python3 -I - '$build_root' '$encoded_paths' '$metadata_timeout' <<'DSR_UNIX_WRITABLE_PY'"$'\n'
    script+="$(_hh_unix_writable_probe_script)"$'\nDSR_UNIX_WRITABLE_PY'
    local probe_status=0 _HH_CMD_TIMEOUT="$probe_timeout"
    result=$(_hh_exec_on_host "$hostname" "$connection" "$ssh_host" "$script") || probe_status=$?
    if [[ $probe_status -ne 0 ]]; then
        _hh_interrupted "$probe_status" && return "$probe_status"
        jq -nc --argjson requested "$requested_paths" '
            {path:"writable-storage",status:"error",requested_paths:$requested,
             error:("Required writable storage probe failed (Python 3, native diskutil, directory, or filesystem unavailable)" +
                (if $requested == [] then "" else "; requested: " +
                    ($requested | map(.role + " " + .path) | join("; ")) end))}'
        return 1
    fi
    if ! _hh_writable_storage_verdict "$split_storage" "$requested_paths" "$concurrent_builds" <<< "$result"; then
        echo '{"path":"writable-storage","status":"error","error":"Invalid writable storage inventory or free-space policy"}'
        return 1
    fi
}

# Pure admission of the complete probe result. Capacity groups preserve the
# distinction between filesystem IDs and APFS containers shared by volumes.
_hh_writable_storage_verdict() {
    local split_storage="${1-null}"
    local requested_paths minimum concurrent_builds="${3-1}"
    minimum=$(_hh_disk_minimum_bytes "$_HH_DISK_MIN_FREE_BYTES" "$concurrent_builds") || return 4
    concurrent_builds=$((10#$concurrent_builds))
    requested_paths=$(_hh_writable_paths_json "${2-[]}") || return 4
    jq -ces --argjson split "$split_storage" --argjson minimum "$minimum" \
            --argjson concurrent_builds "$concurrent_builds" \
            --argjson requested "$requested_paths" \
            --argjson warning "$_HH_DISK_WARN_THRESHOLD" '
        def whole: type == "number" and . >= 0 and . <= 9007199254740991 and . == floor;
        def path: type == "string" and startswith("/") and (test("[\\x00-\\x1f\\x7f]")|not);
        def pressure($floor):
            if .available_bytes < $floor then "error"
            elif .usage_percent > $warning then "warning" else "ok" end;
        def apfs:
            (.container_id|type == "string" and test("^disk[0-9]+$")) and
            (.container_uuid|type == "string" and test("^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$")) and
            (.volume_id|type == "string" and test("^disk[0-9]+(s[0-9]+)+$")) and
            (.available_bytes|whole) and (.total_bytes|whole) and
            .total_bytes > 0 and .available_bytes <= .total_bytes and
            (.used_bytes|whole) and (.quota_bytes|whole) and (.reserve_bytes|whole);
        if length != 1 or ($minimum|whole|not) or $minimum == 0 or
           ($warning|whole|not) or $warning > 100
        then error("invalid probe/policy") else .[0] end |
        if (.roles|type != "array") or
           ((.roles|map(select(.requested != true)|.role)|sort) != ["build_root","cargo_home","home","root","temp"] and
            (.roles|map(select(.requested != true)|.role)|sort) != ["build_root","cargo_home","cargo_target","home","root","temp"]) or
           (.requested_paths // []) != $requested or
           (.roles|map(select(.requested == true)|{role,path})|sort_by([.role,.path])) != $requested or
           (all(.roles[]; ((has("requested")|not) or .requested == true) and
                 (.path|path) and (.probe_path|path) and
                (.filesystem_id|type == "string" and test("^[0-9]+$")) and
                (if has("apfs") then (.apfs|apfs) and
                     .capacity_group == ("apfs:" + .apfs.container_uuid) and
                     .available_bytes <= .apfs.available_bytes and
                     (.filesystem_available_bytes|whole) and (.filesystem_total_bytes|whole) and
                     .available_bytes <= .filesystem_available_bytes and
                     .usage_percent >= (((.apfs.total_bytes - .apfs.available_bytes) * 100 / .apfs.total_bytes)|ceil) and
                     (if .apfs.quota_bytes > 0 then
                        .available_bytes <= ([0, .apfs.quota_bytes - .apfs.used_bytes]|max)
                      else true end)
                 else .capacity_group == ("filesystem:" + .filesystem_id) end) and
                (.usage_percent|whole) and .usage_percent <= 100 and
                (.available_bytes|whole) and (.total_bytes|whole) and
                .total_bytes > 0 and .available_bytes <= .total_bytes)|not)
        then error("incomplete writable role inventory") else . end |
        if (all(.roles|group_by(.capacity_group)[];
                (map(.apfs | if . == null then null else
                    {container_id,container_uuid,available_bytes,total_bytes} end)|unique|length) == 1)|not)
        then error("conflicting shared capacity observations") else . end |
        if $split != null and (($split | type) != "object" or
             ($split | keys | sort) != ["build_root","root_min_free_bytes"] or
             ($split.root_min_free_bytes | whole | not) or $split.root_min_free_bytes < 1073741824 or
             ($split.build_root | path | not) or
             ([.roles[] | select(.role == "build_root" and .requested != true) | .path] != [$split.build_root]))
        then error("invalid or mismatched split-storage contract") else . end |
        (.roles | map(select(.role == "root" and .requested != true))[0].capacity_group) as $root_group |
        .roles |= map(
            ($split != null and .requested != true and .capacity_group == $root_group and
             .role != "build_root" and .role != "cargo_target") as $root_policy |
            (if $root_policy then $split.root_min_free_bytes else $minimum end) as $floor |
            . + {min_free_bytes:$floor,
            available_gb:((.available_bytes/1073741824*100|floor)/100),
            status:pressure($floor)} |
            if $split == null then . else
                . + {pressure_status:pressure($minimum),
                     capacity_policy:(if $root_policy then "split-root" else "build-default" end)}
            end) |
        .roles as $roles | ($roles|map(select(.role == "root" and .requested != true))[0]) as $root |
        {path:$root.path,usage_percent:$root.usage_percent,available_bytes:$root.available_bytes,
         available_gb:$root.available_gb,min_free_bytes:$root.min_free_bytes,admission:"unix-writable-roles-v2",roles:$roles,
         concurrent_builds:$concurrent_builds,
         requested_paths:$requested,
         filesystems:($roles|group_by(.filesystem_id)|map({filesystem_id:.[0].filesystem_id,
             roles:map(.role),paths:map(.probe_path)|unique,available_bytes:(map(.available_bytes)|min)})),
         capacity_groups:($roles|group_by(.capacity_group)|map({id:.[0].capacity_group,
             filesystem_ids:map(.filesystem_id)|unique,roles:map(.role),paths:map(.probe_path)|unique,
             available_bytes:(map(.available_bytes)|min),
             apfs_container:(if .[0].apfs != null then .[0].apfs |
                 {container_id,container_uuid,available_bytes,total_bytes} else null end)})),
         status:(if any($roles[];.status == "error") then "error"
                 elif any($roles[];.status == "warning") then "warning" else "ok" end)} |
        if .status == "error" then . + {error:("Writable storage pressure: " +
            ($roles|map(select(.status == "error")|(.role + " " + .path + " (" +
                (.available_gb|tostring) + " GiB free, " + (.min_free_bytes/1073741824|tostring) +
                " GiB required, " + (.usage_percent|tostring) + "% used)"))|join("; ")))} else . end
    '
}

_hh_check_disk_space() {
    local hostname="$1"
    local connection="$2"
    local ssh_host="$3"
    local platform="${4:-}"
    local requested_paths
    requested_paths=$(_hh_writable_paths_json "${6-[]}") || {
        echo '{"path":"writable-storage","status":"error","error":"Invalid requested writable paths"}'
        return 1
    }
    local unix_storage="" unix_status=1

    if [[ "$platform" == windows/* && "$requested_paths" != '[]' ]]; then
        echo '{"path":"writable-storage","status":"error","error":"Requested Unix writable paths cannot authorize Windows storage"}'
        return 1
    fi

    local host_config="${5:-}" concurrent_builds minimum_bytes
    if [[ "$platform" != windows/* ]]; then
        if declare -F config_unix_storage_json >/dev/null; then
            unix_status=0
            unix_storage=$(config_unix_storage_json "$hostname") || unix_status=$?
        fi
        if [[ $unix_status -eq 1 ]]; then
            _hh_default_unix_storage_admission "$hostname" "$connection" "$ssh_host" "$host_config" null "$requested_paths"
            return $?
        elif [[ $unix_status -ne 0 ]]; then
            echo '{"path":"/","status":"error","error":"Invalid Unix split-storage contract"}'
            return 1
        fi
    fi

    if [[ -z "$host_config" ]]; then
        host_config=$(_hh_get_host_config "$hostname") || {
            echo '{"path":"/","status":"error","error":"Cannot select configured disk concurrency"}'
            return 1
        }
    fi
    if ! concurrent_builds=$(_hh_disk_concurrency "$host_config") ||
       ! minimum_bytes=$(_hh_disk_minimum_bytes "$_HH_DISK_MIN_FREE_BYTES" "$concurrent_builds"); then
        echo '{"path":"/","status":"error","error":"Invalid disk concurrency or overflowing free-space requirement"}'
        return 1
    fi

    if [[ "$platform" == windows/* ]]; then
        local storage storage_status=0 storage_script storage_probe storage_result target_minimum probe_status=0
        storage=$(config_windows_storage_json "$hostname") || storage_status=$?
        if [[ $storage_status -eq 0 ]]; then
            target_minimum=$(jq -er '.target_min_free_bytes' <<< "$storage") &&
                target_minimum=$(_hh_disk_minimum_bytes "$target_minimum") || return 4
            (( target_minimum >= minimum_bytes )) || target_minimum=$minimum_bytes
            storage_script=$(config_windows_storage_session_script "$hostname") || return 4
            # The explicit target budget is aggregate, not per slot. Retain it
            # when stronger; otherwise require the same concurrent-build floor
            # as ordinary storage, without changing source reserve accounting.
            storage_script+=$'\n'"if (\$null -eq \$dsrTargetDisk -or \$dsrTargetDisk.FreeSpace -lt [long]$target_minimum) { throw 'DSR concurrent target capacity admission failed' };"
            storage_script+=$'\n'"$(config_windows_storage_lock_script "$hostname")" || return 4
            # Preserve the source volume's actual pressure. A split layout is
            # admitted by BOTH role budgets, never by substituting NFS free
            # space for the system disk or suppressing its warning.
            storage_script+=$'\n''$sourceUsage=[math]::Round(100-($dsrSourceDisk.FreeSpace/$dsrSourceDisk.Size*100)); $targetUsage=[math]::Round(100-($dsrTargetDisk.FreeSpace/$dsrTargetDisk.Size*100)); $status=if($sourceUsage -gt 90 -or $targetUsage -gt 90){"warning"}else{"ok"}; @{path=$dsrSourceDisk.DeviceID; usage_percent=$sourceUsage; available_gb=[math]::Round($dsrSourceDisk.FreeSpace/1GB,2); status=$status; admission="split-storage-role-budgets-v1"; source=@{path=$dsrSourceDisk.DeviceID; free_bytes=$dsrSourceDisk.FreeSpace; size_bytes=$dsrSourceDisk.Size}; target=@{path=$dsrTargetDisk.DeviceID; provider=$dsrTargetDisk.ProviderName; free_bytes=$dsrTargetDisk.FreeSpace; size_bytes=$dsrTargetDisk.Size}; lock_probe="independent-process-exclusion-and-reacquisition"; lock_range="cargo-win32-whole-u64-v1"} | ConvertTo-Json -Depth 4 -Compress'
            storage_probe=$(printf '%s' "$storage_script" | _hh_windows_storage_command) || return 4
            storage_result=$(_hh_exec_on_host "$hostname" "$connection" "$ssh_host" \
                "$storage_probe") || probe_status=$?
            _hh_interrupted "$probe_status" && return "$probe_status"
            if [[ $probe_status -eq 0 ]] && \
               jq -e --argjson minimum "$target_minimum" '
                   .admission == "split-storage-role-budgets-v1" and .lock_range == "cargo-win32-whole-u64-v1" and
                   (.status == "ok" or .status == "warning") and
                   (.target.free_bytes | type == "number" and . == floor and . >= $minimum and . <= 9007199254740991)
               ' <<< "$storage_result" >/dev/null; then
                jq --argjson contract "$storage" --argjson minimum "$target_minimum" \
                    --argjson concurrent_builds "$concurrent_builds" '
                    . + {storage_contract:$contract,concurrent_builds:$concurrent_builds} |
                    .target.min_free_bytes=$minimum' <<< "$storage_result"
                return 0
            fi
            echo '{"path":"split-storage","status":"error","available_gb":null,"error":"Windows source/target capacity, mapping identity, or lock admission failed"}'
            return 1
        elif [[ $storage_status -ne 1 ]]; then
            echo '{"path":"split-storage","status":"error","available_gb":null,"error":"Invalid Windows split-storage contract"}'
            return 1
        fi
    fi

    local df_output df_status=0
    if [[ "$platform" == windows/* ]]; then
        # Windows SSH may launch Bash, which expands $d inside a quoted
        # -Command before PowerShell sees it. Encode the script so either
        # shell passes the exact program through, including the drive filter.
        local disk_probe
        if disk_probe=$(printf '%s' '$ErrorActionPreference="Stop"; $d=Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='"'"'C:'"'"'"; [math]::Round(100-($d.FreeSpace/$d.Size*100)); [math]::Floor($d.FreeSpace/1KB)' \
            | iconv -f UTF-8 -t UTF-16LE | base64 | tr -d '\r\n'); then
            df_output=$(_hh_exec_on_host "$hostname" "$connection" "$ssh_host" \
                "powershell -NoProfile -NonInteractive -EncodedCommand $disk_probe") || df_status=$?
        else
            df_status=$?
        fi
    else
        df_output=$(_hh_exec_on_host "$hostname" "$connection" "$ssh_host" \
            "LC_ALL=C df -Pk /") || df_status=$?
    fi

    _hh_interrupted "$df_status" && return "$df_status"
    if [[ $df_status -ne 0 || -z "$df_output" ]]; then
        echo '{"path": "/", "usage_percent": null, "available_gb": null, "status": "error", "error": "Failed to get disk info"}'
        return 1
    fi

    if [[ "$platform" == windows/* ]]; then
        # Strip Windows CRLF and flatten the two PowerShell output lines.
        df_output=$(printf '%s\n' "$df_output" | tr -d '\r' | tr '\n' ' ')
    else
        # Parse locally so the remote command status above belongs to df itself.
        df_output=$(printf '%s\n' "$df_output" | awk 'END {print $5, $4}')
    fi

    local usage_token usage_percent available_kb extra available_gb status
    read -r usage_token available_kb extra <<< "$df_output"
    usage_percent="${usage_token%\%}"

    if [[ -n "${extra:-}" || ! "$usage_percent" =~ ^[0-9]{1,3}$ ||
          ! "$available_kb" =~ ^[0-9]{1,13}$ ]]; then
        echo '{"path": "/", "usage_percent": null, "available_gb": null, "status": "error", "error": "Invalid disk info"}'
        return 1
    fi

    usage_percent=$((10#$usage_percent))
    available_kb=$((10#$available_kb))
    if [[ $usage_percent -gt 100 || $available_kb -gt 8796093022207 ]]; then
        echo '{"path": "/", "usage_percent": null, "available_gb": null, "status": "error", "error": "Invalid disk info"}'
        return 1
    fi

    # Use awk for division (more portable than bc which may not be installed)
    available_gb=$(awk -v kb="$available_kb" 'BEGIN {printf "%.2f", kb / 1048576}')

    status=$(_hh_disk_status "$usage_percent" "$available_kb" "$_HH_DISK_MIN_FREE_BYTES" "$concurrent_builds") || {
        echo '{"path":"/","usage_percent":null,"available_gb":null,"status":"error","error":"Invalid disk metrics or free-space floor"}'
        return 1
    }

    if [[ "$platform" != windows/* ]]; then
        _hh_unix_split_storage_admission "$hostname" "$connection" "$ssh_host" "$unix_storage" \
            "$usage_percent" "$available_kb" "$status" "$requested_paths" "$concurrent_builds"
    else
        jq -nc --argjson usage "$usage_percent" --argjson available_kb "$available_kb" \
            --argjson available_gb "$available_gb" --argjson minimum "$minimum_bytes" \
            --argjson concurrent_builds "$concurrent_builds" \
            --arg status "$status" '
            {path:"/",usage_percent:$usage,available_bytes:($available_kb*1024),
             available_gb:$available_gb,min_free_bytes:$minimum,concurrent_builds:$concurrent_builds,status:$status} |
            if .status == "error" then . + {error:("Available disk space is below the required " +
                ($minimum/1073741824|tostring) + " GiB floor")} else . end'
    fi
}

# Keep every writable role visible in warnings, including roles sharing the
# same filesystem. The explicit split contract retains its original report.
_hh_split_storage_lines() {
    jq -r '.checks.disk_space |
        if .admission == "unix-split-storage-v2" then
            "initial root \(.root.path) \(.root.usage_percent)% used, \(.root.available_gb) GiB free: \(.root.admitted_as)",
            "initial build root \(.build_root.path) \(.build_root.usage_percent)% used, \(.build_root.available_gb) GiB free: \(.build_root.status)",
            (.roles[] | "\(.role) \(.path) \(.usage_percent)% used, \(.available_gb) GiB free: \(.status)" +
                (if .pressure_status != .status then " (split-root capacity policy)" else "" end)),
            (if .probe_error != null then "writable storage: \(.probe_error)" else empty end)
        elif .admission == "unix-writable-roles-v1" or .admission == "unix-writable-roles-v2" then
            .roles[] | "\(.role) \(.path) \(.usage_percent)% used, \(.available_gb) GiB free: \(.status)"
        elif .admission == "unix-split-storage-v1" then
        ("root / \(.root.usage_percent)% used, \(.root.available_gb) GB free: \(.root.admitted_as)" +
            (if .root.admitted_as == "warning" and .root.status == "error" then " (above its \(.root.min_free_bytes / 1073741824 | floor) GiB free floor)"
             elif (.root.available_bytes // (.root.available_gb * 1073741824)) < .root.min_free_bytes then " (below its free-space floor)" else "" end)),
        ("build root \(.build_root.path) \(.build_root.usage_percent)% used, \(.build_root.available_gb) GB free: \(.build_root.status)" +
            (if .build_root.available_bytes != null and .build_root.available_bytes < .build_root.min_free_bytes
             then " (below its free-space floor)" else "" end))
        else empty end' \
        <<< "$1" 2>/dev/null || true
}

# Unix split storage (#38): the build root requires the default absolute floor.
# Root requires its configured floor. Percentages remain visible as warnings;
# neither path can borrow capacity from another filesystem.
_hh_unix_split_storage_admission() {
    local hostname="$1" connection="$2" ssh_host="$3" storage="$4"
    local root_usage="$5" root_available_kb="$6" root_status="$7"
    local requested_paths="${8-[]}"
    local concurrent_builds="${9-1}" build_minimum
    build_minimum=$(_hh_disk_minimum_bytes "$_HH_DISK_MIN_FREE_BYTES" "$concurrent_builds") || {
        echo '{"path":"/","status":"error","error":"Invalid disk concurrency or overflowing free-space requirement"}'
        return 1
    }
    local build_root min_free_bytes df_output df_status=0
    # Validate before either remote command. Sourceable callers must not be
    # able to interpolate an unchecked build path into the retained df probe.
    storage=$(jq -ces '
        if length == 1 then .[0] else error("expected one storage contract") end |
        if type == "object" and (keys | sort) == ["build_root","root_min_free_bytes"] and
            (.build_root | type == "string" and test("^/[A-Za-z0-9._/-]+$") and
                (test("(^|/)\\.\\.?(/|$)|//") | not) and . != "/") and
            (.root_min_free_bytes | type == "number" and . == floor and
                . >= 1073741824 and . <= 9007199254740991)
        then . else error("invalid split-storage contract") end
    ' <<< "$storage" 2>/dev/null) || {
        echo '{"path":"/","status":"error","error":"Invalid Unix split-storage contract"}'
        return 1
    }
    build_root=$(jq -r '.build_root' <<< "$storage") || return 1
    min_free_bytes=$(jq -r '.root_min_free_bytes' <<< "$storage") || return 1

    # build_root matches ^/[A-Za-z0-9._/-]+$ (config_unix_storage_json), so it is
    # safe inside single quotes on the remote shell.
    df_output=$(_hh_exec_on_host "$hostname" "$connection" "$ssh_host" \
        "LC_ALL=C df -Pk '$build_root'") || df_status=$?
    _hh_interrupted "$df_status" && return "$df_status"

    local build_usage="" build_available_kb="" extra=""
    if [[ $df_status -eq 0 && -n "$df_output" ]]; then
        read -r build_usage build_available_kb extra <<< "$(printf '%s\n' "$df_output" | awk 'END {print $5, $4}')"
        build_usage="${build_usage%\%}"
    fi
    if [[ $df_status -ne 0 || -n "$extra" || ! "$build_usage" =~ ^[0-9]{1,3}$ ||
          ! "$build_available_kb" =~ ^[0-9]{1,13}$ || $((10#$build_usage)) -gt 100 ]]; then
        jq -nc --arg build_root "$build_root" \
            '{path: "/", usage_percent: null, available_gb: null, status: "error",
              admission: "unix-split-storage-v1",
              error: ("Failed to get disk info for build root " + $build_root)}'
        return 1
    fi
    build_usage=$((10#$build_usage))
    build_available_kb=$((10#$build_available_kb))

    local build_status
    build_status=$(_hh_disk_status "$build_usage" "$build_available_kb" "$_HH_DISK_MIN_FREE_BYTES" "$concurrent_builds") || {
        echo '{"path":"/","status":"error","error":"Invalid build-root disk metrics"}'
        return 1
    }

    local root_admitted
    root_admitted=$(_hh_disk_status "$root_usage" "$root_available_kb" "$min_free_bytes") || {
        echo '{"path":"/","status":"error","error":"Invalid root disk metrics or free-space floor"}'
        return 1
    }
    min_free_bytes=$((10#$min_free_bytes))

    local overall="ok"
    if [[ "$root_admitted" == "error" || "$build_status" == "error" ]]; then
        overall="error"
    elif [[ "$root_admitted" == "warning" || "$build_status" == "warning" ]]; then
        overall="warning"
    fi

    local summary role_config writable writable_status=0
    summary=$(jq -nc \
        --argjson root_usage "$root_usage" \
        --argjson root_kb "$root_available_kb" \
        --arg root_status "$root_status" \
        --arg root_admitted "$root_admitted" \
        --argjson min_free "$min_free_bytes" \
        --arg build_root "$build_root" \
        --argjson build_usage "$build_usage" \
        --argjson build_kb "$build_available_kb" \
        --arg build_status "$build_status" \
        --argjson build_min_free "$build_minimum" \
        --arg overall "$overall" \
        'def gb: (. / 1048576 * 100 | floor) / 100;
         {path: "/", usage_percent: $root_usage, available_gb: ($root_kb | gb), status: $overall,
          admission: "unix-split-storage-v1",
          root: {path: "/", usage_percent: $root_usage, available_gb: ($root_kb | gb),
                 available_bytes: ($root_kb*1024),
                 status: $root_status, admitted_as: $root_admitted, min_free_bytes: $min_free},
          build_root: {path: $build_root, usage_percent: $build_usage,
                       available_gb: ($build_kb | gb), available_bytes: ($build_kb*1024),
                       min_free_bytes: $build_min_free, status: $build_status}}') || return 1

    # A split contract is not permission to omit ambient Cargo/temp storage or
    # APFS quotas. Keep BOTH original df decisions, then strengthen them with
    # the complete receiving-host observation used by the default path.
    role_config=$(jq -c --argjson concurrent_builds "$concurrent_builds" \
        '{build_root,concurrency:$concurrent_builds}' <<< "$storage") || return 1
    writable=$(_hh_default_unix_storage_admission "$hostname" "$connection" "$ssh_host" \
        "$role_config" "$storage" "$requested_paths") || writable_status=$?
    _hh_interrupted "$writable_status" && return "$writable_status"
    if [[ $writable_status -ne 0 ]]; then
        jq -nc --argjson summary "$summary" \
            '$summary + {admission:"unix-split-storage-v2",status:"error",roles:[],
             probe_error:"Required complete writable-storage inspection failed",
             error:"Required complete writable-storage inspection failed"}'
        return 1
    fi
    jq -ce --argjson summary "$summary" --argjson storage "$storage" '
        . + {admission:"unix-split-storage-v2",unix_storage_contract:$storage,
             root:$summary.root,build_root:$summary.build_root} |
        .status = (if .status == "error" or $summary.status == "error" then "error"
                   elif .status == "warning" or $summary.status == "warning" then "warning"
                   else "ok" end) |
        if .status == "error" and .error == null
        then .error = "Initial split-storage root/build-root capacity admission failed"
        else . end
    ' <<< "$writable"
}

# Check toolchain availability
# Returns: JSON object { "rust": {...}, "go": {...}, "bun": {...}, ... }
_hh_check_toolchains() {
    local hostname="$1"
    local connection="$2"
    local ssh_host="$3"
    local capabilities="$4"
    local platform="${5:-}"

    local result="{"
    local first=true
    local is_windows=false
    [[ "$platform" == windows/* ]] && is_windows=true

    # Check each toolchain based on host capabilities
    for capability in $capabilities; do
        local check_cmd version status probe_status=0

        if $is_windows; then
            # Windows commands (no Unix shell redirection/pipes)
            case "$capability" in
                rust)   check_cmd='cmd /d /s /c "cargo --version >nul 2>&1 && rustc --version"' ;;
                go)     check_cmd="go version" ;;
                bun)    check_cmd="bun --version" ;;
                node)   check_cmd="node --version" ;;
                docker) check_cmd="docker --version" ;;
                act)    check_cmd="act --version" ;;
                *)      continue ;;
            esac
        else
            # Unix commands
            case "$capability" in
                rust)   check_cmd="cargo --version >/dev/null 2>&1 && rustc --version 2>/dev/null" ;;
                go)     check_cmd="go version 2>/dev/null" ;;
                bun)    check_cmd="bun --version 2>/dev/null" ;;
                node)   check_cmd="node --version 2>/dev/null" ;;
                docker) check_cmd="docker --version 2>/dev/null" ;;
                act)    check_cmd="act --version 2>/dev/null" ;;
                *)      continue ;;
            esac
        fi

        # A diagnostic written before a failed probe is not compiler health.
        # Rust recipes also need Cargo; rustc alone cannot run a Cargo build.
        version=$(_hh_exec_on_host "$hostname" "$connection" "$ssh_host" "$check_cmd") || probe_status=$?
        _hh_interrupted "$probe_status" && return "$probe_status"
        if [[ $probe_status -eq 0 && -n "$version" ]]; then
            status="ok"
            version="${version%%$'\n'*}"
            # Clean version output (remove CRLF/newlines, escape quotes)
            version=$(echo "$version" | tr -d '\r\n' | sed 's/"/\\"/g')
        else
            status="missing"
            version=""
        fi

        $first || result+=","
        first=false
        result+="\"$capability\": {\"status\": \"$status\", \"version\": \"$version\"}"
    done

    result+="}"
    echo "$result"
}

# Check Docker daemon status (for act hosts)
_hh_check_docker_status() {
    local hostname="$1"
    local connection="$2"
    local ssh_host="$3"

    local docker_info probe_status=0
    docker_info=$(_hh_exec_on_host "$hostname" "$connection" "$ssh_host" \
        "docker version --format '{{.Server.Version}}' 2>/dev/null") || probe_status=$?
    _hh_interrupted "$probe_status" && return "$probe_status"
    if [[ $probe_status -ne 0 ]]; then
        probe_status=0
        docker_info=$(_hh_exec_on_host "$hostname" "$connection" "$ssh_host" \
            "docker info --format '{{.ServerVersion}}' 2>/dev/null") || probe_status=$?
        _hh_interrupted "$probe_status" && return "$probe_status"
    fi

    if [[ $probe_status -eq 0 && -n "$docker_info" ]]; then
        jq -nc --arg version "$docker_info" '{running:true,version:$version}'
        return 0
    else
        # Check if docker exists but daemon is not running
        local docker_exists
        probe_status=0
        docker_exists=$(_hh_exec_on_host "$hostname" "$connection" "$ssh_host" \
            "command -v docker &>/dev/null && echo yes || echo no") || probe_status=$?
        _hh_interrupted "$probe_status" && return "$probe_status"

        if [[ $probe_status -eq 0 && "$docker_exists" == "yes" ]]; then
            echo '{"running": false, "version": null, "error": "Docker daemon not running"}'
        else
            echo '{"running": false, "version": null, "error": "Docker not installed"}'
        fi
        return 1
    fi
}

# Check clock drift
_hh_check_clock_drift() {
    local hostname="$1"
    local connection="$2"
    local ssh_host="$3"
    local platform="${4:-}"

    local local_time remote_time drift_seconds probe_status=0

    if [[ "$connection" == "local" ]]; then
        echo '{"drift_seconds": 0, "status": "ok"}'
        return 0
    fi

    local_time=$(date +%s)

    # Use PowerShell for Windows hosts, date +%s for Unix hosts
    if [[ "$platform" == windows/* ]]; then
        remote_time=$(_hh_exec_on_host "$hostname" "$connection" "$ssh_host" \
            "powershell -NoProfile -Command \"[DateTimeOffset]::UtcNow.ToUnixTimeSeconds()\"") || probe_status=$?
        # Strip Windows CRLF line endings
        remote_time=$(echo "$remote_time" | tr -d '\r\n')
    else
        remote_time=$(_hh_exec_on_host "$hostname" "$connection" "$ssh_host" "date +%s") || probe_status=$?
    fi

    _hh_interrupted "$probe_status" && return "$probe_status"
    if [[ $probe_status -ne 0 || -z "$remote_time" ]]; then
        echo '{"drift_seconds": null, "status": "error", "error": "Failed to get remote time"}'
        return 1
    fi

    # Validate the remote time is a positive integer before doing
    # arithmetic on it. The earlier code went straight into
    # `$((remote_time - local_time))`, which under `set -uo pipefail`
    # aborts the function with a "syntax error" the moment the SSH/
    # PowerShell call returns something non-numeric (a PowerShell warn
    # banner, a partial line, an SSH MOTD that leaked through, etc.) —
    # the caller would then see the function exit with no JSON on
    # stdout and treat the host as silently broken. Use jq to safely
    # encode the (possibly multi-line / quote-containing) error value.
    if [[ ! "$remote_time" =~ ^[0-9]+$ ]]; then
        local _hh_truncated="${remote_time:0:200}"
        local _hh_err
        _hh_err=$(jq -nc --arg msg "Non-numeric remote time: $_hh_truncated" '{drift_seconds: null, status: "error", error: $msg}')
        echo "$_hh_err"
        return 1
    fi

    drift_seconds=$((remote_time - local_time))
    [[ $drift_seconds -lt 0 ]] && drift_seconds=$((-drift_seconds))

    local status
    if [[ $drift_seconds -gt $_HH_CLOCK_DRIFT_WARN ]]; then
        status="warning"
    else
        status="ok"
    fi

    echo "{\"drift_seconds\": $drift_seconds, \"status\": \"$status\"}"
}

# Main health check function for a single host
# Usage: host_health_check <hostname> [--no-cache] [--json] [--writable-paths <json>]
# Returns: JSON object with all health checks
host_health_check() {
    local hostname="$1"
    shift
    local use_cache=true
    local json_mode=false
    local requested_paths='[]'

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --no-cache) use_cache=false; shift ;;
            --json) json_mode=true; shift ;;
            --writable-paths)
                if [[ $# -lt 2 ]]; then
                    echo '{"status":"error","healthy":false,"error":"Missing writable-path request"}'
                    return 4
                fi
                requested_paths="$2"
                # A target's source/recipe choices are not covered by a recent
                # ambient host check. Observe these exact paths for this call.
                use_cache=false
                shift 2
                ;;
            *) shift ;;
        esac
    done
    if ! requested_paths=$(_hh_writable_paths_json "$requested_paths"); then
        echo '{"status":"error","healthy":false,"error":"Invalid requested writable paths"}'
        return 4
    fi

    # Validate configuration before considering cached health or invoking SSH.
    config_load 2>/dev/null || true
    local host_config config_status=0
    host_config=$(_hh_get_host_config "$hostname") || config_status=$?
    if [[ $config_status -ne 0 ]]; then
        local error_result message="Invalid host configuration"
        [[ $config_status -ne 1 ]] || message="Host not configured"
        [[ $config_status -ne 3 ]] || message="Host configuration requires yq v4"
        error_result=$(jq -nc --arg hostname "$hostname" --arg error "$message" \
            '{hostname:$hostname,status:"error",error:$error,healthy:false}')
        if $json_mode; then
            echo "$error_result"
        else
            _hh_log_error "$hostname: $message"
        fi
        [[ $config_status -ne 3 ]] || return 3
        return 4
    fi

    # The admission boundary produces typed, normalized JSON in both modes.
    local connection ssh_host capabilities platform description enabled
    connection=$(jq -r '.connection' <<< "$host_config")
    ssh_host=$(jq -r '.ssh_host' <<< "$host_config")
    capabilities=$(jq -r '.capabilities | join(" ")' <<< "$host_config")
    platform=$(jq -r '.platform' <<< "$host_config")
    description=$(jq -r '.description' <<< "$host_config")
    enabled=$(jq -r '.enabled' <<< "$host_config")

    if [[ "$enabled" != "true" ]]; then
        local checked_at
        checked_at=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
        local disabled_result
        disabled_result=$(jq -nc             --arg hostname "$hostname"             --arg platform "$platform"             --arg description "$description"             --arg connection "$connection"             --arg checked_at "$checked_at"             '{
                hostname: $hostname,
                platform: $platform,
                description: $description,
                connection: $connection,
                status: "disabled",
                healthy: false,
                errors: 0,
                warnings: 0,
                checks: {},
                checked_at: $checked_at
            }')
        if $json_mode; then
            echo "$disabled_result"
        else
            _hh_log_info "$hostname ($platform): disabled"
        fi
        return 0
    fi

    local fingerprint="" cache_available=true cached cached_healthy
    if ! fingerprint=$(_hh_admission_fingerprint "$host_config" "$requested_paths") || ! _hh_init_cache; then
        # Health probes still work without a writable cache or a hash utility;
        # an unbound or unwritable receipt is never used for admission.
        cache_available=false
        use_cache=false
        _hh_log_warn "Health cache unavailable for $hostname; running fresh checks"
    fi
    if $use_cache && cached=$(_hh_cache_get "$hostname" "$fingerprint" "$host_config"); then
        cached_healthy=$(jq -r '.healthy' <<< "$cached")
        if $json_mode; then
            echo "$cached"
        else
            _hh_print_result "$hostname" "$cached"
        fi
        [[ "$cached_healthy" == "true" ]] && return 0 || return 1
    fi

    # Perform health checks
    _hh_log_info "Checking $hostname ($platform)..."

    local connectivity disk_space toolchains docker_status clock_drift probe_status=0
    local overall_status="ok"
    local errors=0
    local warnings=0

    # 1. Check connectivity
    connectivity=$(_hh_check_connectivity "$hostname" "$connection" "$ssh_host") || probe_status=$?
    if _hh_interrupted "$probe_status"; then
        _hh_interruption_result "$hostname" connectivity "$probe_status" "$json_mode" || true
        return "$probe_status"
    fi
    if ! echo "$connectivity" | jq -e '.reachable' &>/dev/null; then
        overall_status="error"
        ((errors++))
    fi

    # Only continue with other checks if host is reachable
    if echo "$connectivity" | jq -e '.reachable' &>/dev/null; then
        # 2. Check disk space (pass platform for Windows compatibility)
        local disk_status disk_exit=0
        disk_space=$(_hh_check_disk_space "$hostname" "$connection" "$ssh_host" "$platform" "$host_config" "$requested_paths") || disk_exit=$?
        if _hh_interrupted "$disk_exit"; then
            _hh_interruption_result "$hostname" disk_space "$disk_exit" "$json_mode" || true
            return "$disk_exit"
        fi
        if ! disk_status=$(jq -ers 'if length == 1 and (.[0] | type == "object" and
                (.status == "ok" or .status == "warning" or .status == "error"))
            then .[0].status else error("invalid disk result") end' <<< "$disk_space" 2>/dev/null); then
            disk_space='{"status":"error","error":"Disk probe returned no valid verdict"}'
            disk_status=error
        elif [[ $disk_exit -ne 0 && "$disk_status" != error ]]; then
            disk_space='{"status":"error","error":"Disk probe failed without an error verdict"}'
            disk_status=error
        fi
        [[ "$disk_status" == "error" ]] && overall_status="error" && ((errors++))
        [[ "$disk_status" == "warning" ]] && [[ "$overall_status" != "error" ]] && overall_status="warning" && ((warnings++))

        # 3. Check toolchains (pass platform for Windows compatibility)
        probe_status=0
        toolchains=$(_hh_check_toolchains "$hostname" "$connection" "$ssh_host" "$capabilities" "$platform") || probe_status=$?
        if _hh_interrupted "$probe_status"; then
            _hh_interruption_result "$hostname" toolchains "$probe_status" "$json_mode" || true
            return "$probe_status"
        fi

        # 4. Check Docker (if host has docker/act capability)
        if [[ "$capabilities" == *"docker"* ]] || [[ "$capabilities" == *"act"* ]]; then
            probe_status=0
            docker_status=$(_hh_check_docker_status "$hostname" "$connection" "$ssh_host") || probe_status=$?
            if _hh_interrupted "$probe_status"; then
                _hh_interruption_result "$hostname" docker "$probe_status" "$json_mode" || true
                return "$probe_status"
            fi
            if ! echo "$docker_status" | jq -e '.running' &>/dev/null; then
                [[ "$overall_status" != "error" ]] && overall_status="warning"
                ((warnings++))
            fi
        else
            docker_status='{"running": null, "required": false}'
        fi

        # 5. Check clock drift (pass platform for Windows compatibility)
        probe_status=0
        clock_drift=$(_hh_check_clock_drift "$hostname" "$connection" "$ssh_host" "$platform") || probe_status=$?
        if _hh_interrupted "$probe_status"; then
            _hh_interruption_result "$hostname" clock_drift "$probe_status" "$json_mode" || true
            return "$probe_status"
        fi
        local drift_status
        drift_status=$(echo "$clock_drift" | jq -r '.status')
        [[ "$drift_status" == "warning" ]] && [[ "$overall_status" != "error" ]] && overall_status="warning" && ((warnings++))
    else
        disk_space='{"status": "unknown", "error": "Host unreachable"}'
        toolchains='{}'
        docker_status='{"running": null, "error": "Host unreachable"}'
        clock_drift='{"status": "unknown", "error": "Host unreachable"}'
    fi

    # Build result
    local healthy=true
    [[ "$overall_status" == "error" ]] && healthy=false

    local checked_at
    checked_at=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

    local result
    result=$(jq -nc \
        --arg hostname "$hostname" \
        --arg platform "$platform" \
        --arg description "$description" \
        --arg connection "$connection" \
        --arg status "$overall_status" \
        --argjson healthy "$healthy" \
        --argjson errors "$errors" \
        --argjson warnings "$warnings" \
        --argjson connectivity "$connectivity" \
        --argjson disk_space "$disk_space" \
        --argjson toolchains "$toolchains" \
        --argjson docker "$docker_status" \
        --argjson clock_drift "$clock_drift" \
        --arg checked_at "$checked_at" \
        --arg fingerprint "$fingerprint" \
        '{
            hostname: $hostname,
            platform: $platform,
            description: $description,
            connection: $connection,
            admission_fingerprint: $fingerprint,
            status: $status,
            healthy: $healthy,
            errors: $errors,
            warnings: $warnings,
            checks: {
                connectivity: $connectivity,
                disk_space: $disk_space,
                toolchains: $toolchains,
                docker: $docker,
                clock_drift: $clock_drift
            },
            checked_at: $checked_at
        }')

    # Cache the result
    if $cache_available; then
        _hh_cache_write "$hostname" "$result" || _hh_log_warn "Could not cache health for $hostname"
    fi

    if $json_mode; then
        echo "$result"
    else
        _hh_print_result "$hostname" "$result"
    fi

    [[ "$overall_status" == "error" ]] && return 1 || return 0
}

# Print human-readable result
_hh_print_result() {
    local hostname="$1"
    local result="$2"

    local status healthy platform
    status=$(echo "$result" | jq -r '.status')
    healthy=$(echo "$result" | jq -r '.healthy')
    platform=$(echo "$result" | jq -r '.platform')

    [[ "$platform" == "null" ]] && platform="unknown platform"
    case "$status" in
        ok)
            _hh_log_ok "$hostname ($platform): healthy"
            ;;
        disabled)
            _hh_log_info "$hostname ($platform): disabled"
            return 0
            ;;
        warning)
            _hh_log_warn "$hostname ($platform): warnings present"
            # Print specific warnings
            local disk_status docker_running clock_status
            disk_status=$(echo "$result" | jq -r '.checks.disk_space.status')
            docker_running=$(echo "$result" | jq -r '.checks.docker.running')
            clock_status=$(echo "$result" | jq -r '.checks.clock_drift.status')

            if [[ "$disk_status" == "warning" ]]; then
                local split_lines split_line
                split_lines=$(_hh_split_storage_lines "$result")
                if [[ -n "$split_lines" ]]; then
                    while IFS= read -r split_line; do _hh_log_warn "  - $split_line"; done <<< "$split_lines"
                else
                    _hh_log_warn "  - Disk usage > ${_HH_DISK_WARN_THRESHOLD}%"
                fi
            fi
            [[ "$docker_running" == "false" ]] && \
                _hh_log_warn "  - Docker daemon not running"
            [[ "$clock_status" == "warning" ]] && \
                _hh_log_warn "  - Clock drift > ${_HH_CLOCK_DRIFT_WARN}s"
            ;;
        error)
            _hh_log_error "$hostname ($platform): unhealthy"
            local result_error
            result_error=$(jq -r '.error // empty' <<< "$result")
            [[ -n "$result_error" ]] && _hh_log_error "  - $result_error"
            local reachable disk_status disk_usage disk_error
            reachable=$(echo "$result" | jq -r '.checks.connectivity.reachable')
            disk_status=$(echo "$result" | jq -r '.checks.disk_space.status')
            disk_usage=$(echo "$result" | jq -r '.checks.disk_space.usage_percent')

            [[ "$reachable" == "false" ]] && \
                _hh_log_error "  - Host unreachable"
            if [[ "$disk_status" == "error" ]]; then
                disk_error=$(echo "$result" | jq -r '.checks.disk_space.error // empty')
                local split_lines split_line
                split_lines=$(_hh_split_storage_lines "$result")
                if [[ -n "$split_lines" ]]; then
                    [[ -z "$disk_error" ]] || _hh_log_error "  - $disk_error"
                    while IFS= read -r split_line; do _hh_log_error "  - $split_line"; done <<< "$split_lines"
                elif [[ -n "$disk_error" ]]; then
                    _hh_log_error "  - $disk_error"
                elif [[ "$disk_usage" == "null" ]]; then
                    disk_error=$(echo "$result" | jq -r '.checks.disk_space.error // "Disk check failed"')
                    _hh_log_error "  - $disk_error"
                else
                    _hh_log_error "  - Disk capacity admission failed"
                fi
            fi
            ;;
    esac

    # Show toolchain status
    local toolchains
    toolchains=$(echo "$result" | jq -r '.checks.toolchains // {}')
    if [[ "$toolchains" != "{}" ]]; then
        local missing
        missing=$(echo "$toolchains" | jq -r 'to_entries | map(select(.value.status == "missing")) | map(.key) | join(", ")')
        if [[ -n "$missing" ]]; then
            _hh_log_warn "  - Missing toolchains: $missing"
        fi
    fi
}

# Check all configured hosts
# Usage: host_health_check_all [--no-cache] [--json] [--fail-unhealthy]
#        [--for-os <os>] [--for-platform <os/arch>] [--for-capability <capability>]
# Returns 4 for an invalid host configuration. With --fail-unhealthy, also 1
# when an enabled host is unhealthy (the report is still printed); without
# it, unhealthy hosts are data, not a failure of the check.
host_health_check_all() {
    local use_cache=true
    local json_mode=false
    local fail_unhealthy=false
    local os="" capability="" platform=""

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --no-cache) use_cache=false; shift ;;
            --json) json_mode=true; shift ;;
            --fail-unhealthy) fail_unhealthy=true; shift ;;
            --for-os)
                [[ $# -ge 2 && "$2" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]*$ ]] || return 4
                os="$2"; shift 2 ;;
            --for-platform)
                [[ $# -ge 2 && "$2" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]*/[A-Za-z0-9_][A-Za-z0-9_-]*$ ]] || return 4
                platform="$2"; shift 2 ;;
            --for-capability)
                [[ $# -ge 2 && "$2" =~ ^[A-Za-z0-9_][A-Za-z0-9_.+-]*$ ]] || return 4
                capability="$2"; shift 2 ;;
            *) _hh_log_error "Unknown health selection option: $1"; return 4 ;;
        esac
    done

    config_load 2>/dev/null || true

    local hosts hosts_status=0
    hosts=$(_hh_list_hosts "$os" "$capability" "$platform") || hosts_status=$?

    if [[ $hosts_status -ne 0 || ( -z "$hosts" && -z "$os" && -z "$capability" && -z "$platform" ) ]]; then
        local message="No hosts configured"
        [[ $hosts_status -eq 0 ]] || message="Invalid host configuration or missing YAML parser"
        if $json_mode; then
            jq -nc --arg error "$message" '{hosts:[],error:$error}'
        else
            _hh_log_error "$message"
        fi
        return 4
    fi

    local results=()
    local total_healthy=0
    local total_unhealthy=0
    local total_warnings=0
    local total_disabled=0

    for hostname in $hosts; do
        local result health_status=0
        local cache_flag=""
        $use_cache || cache_flag="--no-cache"

        result=$(host_health_check "$hostname" $cache_flag --json 2>/dev/null) || health_status=$?
        if _hh_interrupted "$health_status"; then
            if $json_mode; then
                result=$(_hh_interruption_result "$hostname" host_readiness "$health_status") || true
                results+=("$result")
                printf '%s\n' "${results[@]}" | jq -sc --arg hostname "$hostname" --argjson code "$health_status" \
                    '{hosts:.,status:"interrupted",interruption:{host:$hostname,exit_code:$code}}' || true
            else
                _hh_interruption_result "$hostname" host_readiness "$health_status" false
            fi
            return "$health_status"
        fi
        if ! jq -e 'type == "object"' <<< "$result" >/dev/null 2>&1; then
            result=$(jq -nc --arg hostname "$hostname" \
                '{hostname: $hostname, status: "error", healthy: false, error: "health check produced no result"}')
        fi
        results+=("$result")

        local healthy status
        healthy=$(echo "$result" | jq -r '.healthy')
        status=$(echo "$result" | jq -r '.status')

        # A host disabled in config is deliberately out of rotation, not a
        # failure of the fleet.
        if [[ "$status" == "disabled" ]]; then
            ((total_disabled++))
        elif [[ "$healthy" == "true" ]]; then
            ((total_healthy++))
        else
            ((total_unhealthy++))
        fi
        [[ "$status" == "warning" ]] && ((total_warnings++))
        $json_mode || _hh_print_result "$hostname" "$result"
    done

    local checked_at
    checked_at=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

    if $json_mode; then
        local hosts_json
        hosts_json=$(printf '%s\n' "${results[@]}" | jq -sc '.')
        jq -nc \
            --argjson hosts "$hosts_json" \
            --argjson healthy "$total_healthy" \
            --argjson unhealthy "$total_unhealthy" \
            --argjson warnings "$total_warnings" \
            --argjson disabled "$total_disabled" \
            --arg checked_at "$checked_at" \
            '{
                hosts: $hosts,
                summary: {
                    total: ($healthy + $unhealthy + $disabled),
                    healthy: $healthy,
                    unhealthy: $unhealthy,
                    disabled: $disabled,
                    warnings: $warnings
                },
                checked_at: $checked_at
            }'
    else
        echo "" >&2
        _hh_log_info "Summary: $total_healthy healthy, $total_unhealthy unhealthy, $total_disabled disabled, $total_warnings with warnings"
    fi

    if $fail_unhealthy && [[ $total_unhealthy -gt 0 ]]; then
        return 1
    fi
    return 0
}

# Get list of healthy hosts
# Usage: host_health_get_healthy_hosts [--for-os <os>] [--for-platform <os/arch>] [--for-capability <cap>] [--json]
host_health_get_healthy_hosts() {
    local capability=""
    local json_mode=false
    local health_args=(--json)

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --for-capability)
                [[ $# -ge 2 && "$2" =~ ^[A-Za-z0-9_][A-Za-z0-9_.+-]*$ ]] || return 4
                capability="$2"; health_args+=(--for-capability "$capability"); shift 2 ;;
            --for-os)
                [[ $# -ge 2 && "$2" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]*$ ]] || return 4
                health_args+=(--for-os "$2"); shift 2 ;;
            --for-platform)
                [[ $# -ge 2 && "$2" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]*/[A-Za-z0-9_][A-Za-z0-9_-]*$ ]] || return 4
                health_args+=(--for-platform "$2"); shift 2 ;;
            --json) json_mode=true; shift ;;
            *) _hh_log_error "Unknown health selection option: $1"; return 4 ;;
        esac
    done

    local all_results health_status=0
    all_results=$(host_health_check_all "${health_args[@]}") || health_status=$?
    _hh_interrupted "$health_status" && return "$health_status"
    if [[ $health_status -ne 0 ]]; then
        _hh_log_error "Cannot select healthy hosts from an invalid host configuration"
        return 4
    fi

    local healthy_hosts
    if [[ -n "$capability" ]]; then
        # Filter by capability
        healthy_hosts=$(echo "$all_results" | jq -r --arg cap "$capability" \
            '.hosts[] | select(.healthy == true) | select(.checks.toolchains[$cap].status == "ok") | .hostname')
    else
        healthy_hosts=$(echo "$all_results" | jq -r '.hosts[] | select(.healthy == true) | .hostname')
    fi

    if $json_mode; then
        echo "$healthy_hosts" | jq -R -s 'split("\n") | map(select(length > 0))'
    else
        echo "$healthy_hosts"
    fi
}

# Check if a specific host is healthy for a build
# Usage: host_health_is_ready <hostname> [--require <capability1,capability2>] [--writable-paths <json>]
# Returns: 0 if ready, 1 if not, or the raw terminal signal status.
host_health_is_ready() {
    local hostname="$1"
    shift
    local required_capabilities=""
    local requested_paths='[]' check_args=("$hostname" --json)
    local requested_mode=false

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --require)
                [[ $# -ge 2 && -n "$2" ]] || return 1
                required_capabilities="$2"; shift 2
                ;;
            --writable-paths)
                [[ $# -ge 2 ]] || return 1
                requested_paths="$2"; requested_mode=true; shift 2
                ;;
            *) shift ;;
        esac
    done
    if $requested_mode; then
        requested_paths=$(_hh_writable_paths_json "$requested_paths") || return 1
        check_args+=(--writable-paths "$requested_paths")
    fi

    local result health_status=0
    result=$(host_health_check "${check_args[@]}" 2>/dev/null) || health_status=$?
    _hh_interrupted "$health_status" && return "$health_status"

    if [[ $health_status -ne 0 ]] || \
       ! jq -se 'length == 1 and (.[0] | type == "object" and .healthy == true)' <<< "$result" &>/dev/null; then
        if $requested_mode; then
            local reason
            reason=$(jq -er '.checks.disk_space.error // .error // "Native host readiness probe failed" |
                select(type == "string" and length > 0)' <<< "$result" 2>/dev/null) || \
                reason="Native host readiness probe failed"
            _hh_log_error "$hostname: $reason"
        fi
        return 1
    fi
    if $requested_mode && ! jq -e --argjson requested "$requested_paths" '
        .checks.disk_space.requested_paths == $requested and
        (.checks.disk_space.roles | map(select(.requested == true) | {role,path}) |
            sort_by([.role,.path])) == $requested
    ' <<< "$result" >/dev/null 2>&1; then
        _hh_log_error "$hostname: Missing or mismatched requested writable-path evidence"
        return 1
    fi

    if [[ -n "$required_capabilities" ]]; then
        local caps
        IFS=',' read -ra caps <<< "$required_capabilities"
        for cap in "${caps[@]}"; do
            local cap_status
            cap_status=$(echo "$result" | jq -r --arg cap "$cap" '.checks.toolchains[$cap].status // "missing"')
            if [[ "$cap_status" != "ok" ]]; then
                return 1
            fi
        done
    fi

    return 0
}

# Export functions for use by other scripts
if [[ "${_DSR_CLI_PRIVATE_FUNCTIONS:-}" != true ]]; then  # private inside the dsr CLI (see dsr)
export -f host_health_check host_health_check_all host_health_get_healthy_hosts
export -f host_health_is_ready host_health_clear_cache
fi
