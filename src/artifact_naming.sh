#!/usr/bin/env bash
# artifact_naming.sh - Artifact naming pattern detection and generation for dsr
#
# Usage:
#   source artifact_naming.sh
#   artifact_naming_parse_install_script /path/to/install.sh
#   artifact_naming_generate_dual "tool" "v1.0.0" "linux" "amd64" "tar.gz"
#
# This module centralizes all artifact naming logic:
# - Parsing install.sh to extract expected naming patterns
# - Parsing workflow files to extract artifact names
# - Validating consistency across all naming sources
# - Generating both versioned and install.sh-compatible names

# Model the same module-relative config imports used at runtime.
# shellcheck source-path=SCRIPTDIR
set -uo pipefail

# Colors for output (if not disabled)
if [[ -z "${NO_COLOR:-}" && -t 2 ]]; then
    _AN_RED=$'\033[0;31m'
    _AN_GREEN=$'\033[0;32m'
    _AN_YELLOW=$'\033[0;33m'
    _AN_BLUE=$'\033[0;34m'
    _AN_NC=$'\033[0m'
else
    _AN_RED='' _AN_GREEN='' _AN_YELLOW='' _AN_BLUE='' _AN_NC=''
fi

# Logging with timestamps for debugging
_an_timestamp() {
    local timestamp
    if command -v date >/dev/null 2>&1 && \
       timestamp=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null); then
        printf '%s\n' "$timestamp"
    else
        printf '%s\n' "unknown-time"
    fi
}

_an_verbose() {
    [[ "${QUIET:-false}" != true && "${QUIET:-0}" != 1 ]] &&
        [[ "${ARTIFACT_NAMING_DEBUG:-0}" == 1 ||
           "${VERBOSE:-false}" =~ ^(true|1|2)$ ||
           "${LOG_LEVEL:-${DSR_LOG_LEVEL:-info}}" == debug ]]
}

# Keep diagnostic decisions separate from naming results, including with set -e.
# Use the CLI's structured logger when loaded; standalone library callers retain
# timestamped stderr diagnostics without initializing files or global logging.
_an_log() {
    local level="$1" logger color="$_AN_BLUE"
    shift
    case "$level" in
        debug) _an_verbose || return 0 ;;
        info) _an_verbose || return 0; color=$_AN_GREEN ;;
        warn)
            [[ "${QUIET:-false}" != true && "${QUIET:-0}" != 1 ]] || return 0
            color=$_AN_YELLOW ;;
        error) color=$_AN_RED ;;
    esac
    logger="log_$level"
    if declare -F "$logger" >/dev/null; then
        "$logger" "[artifact_naming] $*" >&2 || return 0
    else
        printf '[%s] %s[artifact_naming]%s %s: %s\n' \
            "$(_an_timestamp)" "$color" "$_AN_NC" "${level^^}" "$*" >&2 || return 0
    fi
    return 0
}

_an_log_debug() { _an_log debug "$@"; }
_an_log_info()  { _an_log info "$@"; }
_an_log_ok()    { _an_log info "$@"; }
_an_log_warn()  { _an_log warn "$@"; }
_an_log_error() { _an_log error "$@"; }

# Known archive extensions
_an_has_known_ext() {
    local name="$1"
    case "$name" in
        *.tar.gz|*.tgz|*.tar.xz|*.zip|*.exe) return 0 ;;
        *) return 1 ;;
    esac
}

# Append extension if missing (and ext is not empty)
_an_append_ext_if_missing() {
    local name="$1"
    local ext="$2"

    if [[ -z "$ext" || "$ext" == "none" ]]; then
        # Avoid trailing dot if ext is empty
        echo "${name%.}"
        return 0
    fi

    if _an_has_known_ext "$name"; then
        echo "$name"
        return 0
    fi

    echo "${name}.${ext}"
}

# Default target triple mapping (override via config target_triples)
_an_default_target_triple() {
    local os="$1"
    local arch="$2"

    case "$os/$arch" in
        linux/amd64) echo "x86_64-unknown-linux-gnu" ;;
        linux/arm64) echo "aarch64-unknown-linux-gnu" ;;
        linux/386) echo "i686-unknown-linux-gnu" ;;
        linux/armv7) echo "armv7-unknown-linux-gnueabihf" ;;
        darwin/amd64) echo "x86_64-apple-darwin" ;;
        darwin/arm64) echo "aarch64-apple-darwin" ;;
        windows/amd64) echo "x86_64-pc-windows-msvc" ;;
        windows/arm64) echo "aarch64-pc-windows-msvc" ;;
        windows/386) echo "i686-pc-windows-msvc" ;;
        freebsd/amd64) echo "x86_64-unknown-freebsd" ;;
        *) echo "${os}-${arch}" ;;
    esac
}

# Normalize variable names to canonical form
# Input: Pattern with various variable syntaxes
# Output: Pattern with normalized ${name}, ${version}, ${os}, ${arch} variables
#
# Read whole variable tokens, not prefixes: $TARGET_TRIPLE is not $TARGET.
# Unknown variables/expressions remain literal for the renderer to reject;
# neither workflow expressions nor shell substitutions are ever evaluated.
_an_normalize_pattern() {
    local pattern="$1"
    local rest="$pattern" result="" token key canonical
    local workflow_re='^\$\{\{[[:space:]]*([^}]+)\}\}'
    local braced_re='^\$\{([a-zA-Z_][a-zA-Z0-9_]*)\}'
    local bare_re='^\$([a-zA-Z_][a-zA-Z0-9_]*)'

    _an_log_debug "Normalizing pattern: $pattern"
    while [[ -n "$rest" ]]; do
        canonical=""
        if [[ "$rest" =~ $workflow_re ]]; then
            token="${BASH_REMATCH[0]}" key="${BASH_REMATCH[1]}"
            key="${key#"${key%%[![:space:]]*}"}"
            key="${key%"${key##*[![:space:]]}"}"
            case "$key" in
                matrix.os|matrix.goos) canonical='${os}' ;;
                matrix.arch|matrix.goarch) canonical='${arch}' ;;
                matrix.target|matrix.target_triple) canonical='${target_triple}' ;;
                github.ref_name|env.VERSION) canonical='${version}' ;;
            esac
        elif [[ "$rest" =~ $braced_re || "$rest" =~ $bare_re ]]; then
            token="${BASH_REMATCH[0]}" key="${BASH_REMATCH[1]}"
            case "$key" in
                name|NAME|tool|TOOL|app|APP) canonical='${name}' ;;
                version|VERSION) canonical='${version}' ;;
                os|OS|goos|GOOS) canonical='${os}' ;;
                arch|ARCH|goarch|GOARCH) canonical='${arch}' ;;
                target|TARGET) canonical='${target}' ;;
                target_triple|TARGET_TRIPLE) canonical='${target_triple}' ;;
                platform|PLATFORM) canonical='${os}_${arch}' ;;
                ext|EXT) canonical='${ext}' ;;
            esac
        else
            token="${rest:0:1}"
        fi
        result+="${canonical:-$token}"
        rest="${rest:${#token}}"
    done

    _an_log_debug "Normalized to: $result"
    printf '%s' "$result"
}

# Match the release uploader's filename contract before returning a plan.
_an_safe_asset_name() {
    [[ "$1" =~ ^[a-zA-Z0-9._+-]+$ && "$1" != "." && "$1" != ".." ]]
}

# Check normalized discovery candidates without loading a user's config or
# executing any part of the candidate. A glob or intermediate shell variable
# is not an artifact naming template, even when it scores well heuristically.
_an_resolvable_pattern() {
    local probe="$1" token
    for token in '${name}' '${version}' '${os}' '${arch}' '${target}' '${target_triple}' '${ext}'; do
        probe="${probe//"$token"/value}"
    done
    _an_safe_asset_name "$probe"
}

# Parse install.sh and extract expected artifact naming pattern
# Args: install_path [tool_name [artifact_extension]]
# Output: Normalized stem, or the full download template when checking an
# artifact extension. Multiple formats of the same stem prefer a matching one.
# Exit: 0 on success, 1 on not found/error
artifact_naming_parse_install_script() {
    local install_path="$1"
    local tool_name="${2:-}"

    if [[ "$install_path" == - ]]; then
        install_path=/dev/stdin
    elif [[ ! -f "$install_path" ]]; then
        _an_log_debug "Install script not found: $install_path"
        echo ""
        return 1
    fi

    _an_log_debug "Parsing install script: $install_path"

    local content
    content=$(sed '/^[[:space:]]*#/d' "$install_path") || return 1
    local -a candidates=()

    # Pattern 1: TAR variable assignment
    # TAR="cass-${TARGET}.${EXT}"
    # TAR="${name}-${TARGET}.tar.gz"
    # Avoid non-portable grep -P (not available on macOS/BSD)
    while IFS= read -r pattern; do
        [[ -z "$pattern" ]] && continue
        candidates+=("$pattern")
        _an_log_debug "Found TAR pattern: $pattern"
    done < <(echo "$content" | sed -n 's/.*TAR="\([^"]*\$[^"]*\)".*/\1/p' || true)

    # Pattern 2: asset_name variable
    # asset_name="rch-${TARGET}.tar.gz"
    # Avoid non-portable grep -P (not available on macOS/BSD)
    while IFS= read -r pattern; do
        [[ -z "$pattern" ]] && continue
        candidates+=("$pattern")
        _an_log_debug "Found asset_name pattern: $pattern"
    done < <(echo "$content" | sed -n 's/.*[Aa][Ss][Ss][Ee][Tt]_[Nn][Aa][Mm][Ee]="\([^"]*\$[^"]*\)".*/\1/p' || true)

    # Pattern 2b: archive_name variable
    # archive_name="tool-${VERSION}-${platform}.tar.gz"
    while IFS= read -r pattern; do
        [[ -z "$pattern" ]] && continue
        candidates+=("$pattern")
        _an_log_debug "Found archive_name pattern: $pattern"
    done < <(echo "$content" | sed -n 's/.*[Aa][Rr][Cc][Hh][Ii][Vv][Ee]_[Nn][Aa][Mm][Ee]="\([^"]*\$[^"]*\)".*/\1/p' || true)

    # Pattern 3: Download URL with filename
    # URL="https://...releases/download/${VERSION}/${name}-${TARGET}.tar.gz"
    # Avoid non-portable grep -P (not available on macOS/BSD)
    while IFS= read -r url_match; do
        [[ -z "$url_match" ]] && continue
        local pattern="${url_match##*/}"
        candidates+=("$pattern")
        _an_log_debug "Extracted from URL: $pattern"
    done < <(echo "$content" | sed -n 's/.*\(https:\/\/[^"]*releases\/download\/[^"]*\).*/\1/p' || true)

    # Pattern 4: Direct curl/wget with asset pattern
    # curl ... "https://.../${name}-${os}-${arch}.tar.gz"
    # Avoid non-portable grep -P (not available on macOS/BSD)
    while IFS= read -r curl_match; do
        [[ -z "$curl_match" ]] && continue
        local pattern="${curl_match##*/}"
        candidates+=("$pattern")
        _an_log_debug "Extracted from curl: $pattern"
    done < <(echo "$content" | sed -n 's/.*\(curl[^|]*\$[^"]*\.tar\.gz\).*/\1/p' || true)

    if [[ ${#candidates[@]} -eq 0 ]]; then
        _an_log_debug "No pattern found in install script"
        echo ""
        return 1
    fi

    local best="" best_template="" best_score=-1 candidate_template normalized cand score
    for cand in "${candidates[@]}"; do
        candidate_template=$(_an_normalize_pattern "$cand")
        normalized="$candidate_template"
        case "$candidate_template" in
            *.tar.gz|*.tar.xz) normalized="${candidate_template%.tar.*}" ;;
            *.tgz|*.zip|*'.${ext}') normalized="${candidate_template%.*}" ;;
        esac
        if ! _an_resolvable_pattern "$normalized"; then
            _an_log_debug "Skipping unresolved install pattern: $cand"
            continue
        fi
        score=0
        if [[ -n "$tool_name" ]]; then
            [[ "$normalized" == *'${name}'* ]] && score=$((score + 5))
            [[ "$normalized" == *'${version}'* ]] && score=$((score + 2))
            [[ "$normalized" == *'${os}'* ]] && score=$((score + 1))
            [[ "$normalized" == *'${arch}'* ]] && score=$((score + 1))
            [[ "$normalized" == *"$tool_name"* ]] && score=$((score + 4))
        fi
        if (( score > best_score )); then
            best="$normalized" best_template="$candidate_template" best_score="$score"
        elif [[ $# -ge 3 && "$normalized" == "$best" && "$candidate_template" == "$best.${3:-}" ]]; then
            best_template="$candidate_template"
        fi
    done

    if [[ -z "$best" ]]; then
        _an_log_debug "No resolvable artifact pattern found in install script"
        return 1
    fi

    if [[ $# -ge 3 ]]; then best="$best_template"; fi
    _an_log_info "Extracted pattern from install.sh: $best"
    echo "$best"
    return 0
}

# Parse workflow file and extract artifact names
# Args: workflow_path [release-patterns]
# Output: JSON array of normalized patterns (stdout)
# Exit: 0 on success, 1 on error
artifact_naming_parse_workflow() {
    local workflow_path="$1"
    local mode="${2:-all}"
    local -a patterns=() published=() staged=() fallback=() release_inputs=()
    local name normalized

    if [[ ! -f "$workflow_path" ]]; then
        _an_log_debug "Workflow not found: $workflow_path"
        echo "[]"
        return 1
    fi

    _an_log_debug "Parsing workflow: $workflow_path"

    # Check for yq
    if ! command -v yq &>/dev/null; then
        _an_log_warn "yq not installed, skipping workflow parsing"
        echo "[]"
        return 1
    fi

    # Pattern 1: actions/upload-artifact with name field
    local upload_names
    upload_names=$(yq -r '
        .jobs[].steps[] | select(has("uses")) | select(.uses | test("upload-artifact")) | .with.name
    ' "$workflow_path" 2>/dev/null | grep -v '^$' | grep -v '^null$' || true)

    while IFS= read -r name; do
        if [[ -n "$name" ]]; then
            normalized=$(_an_normalize_pattern "$name")
            patterns+=("$normalized")
            fallback+=("$normalized")
            _an_log_debug "Found upload-artifact name: $normalized"
        fi
    done <<< "$upload_names"

    # Inspect the release inputs and the files inside workflow artifacts.
    local source files line basename selector selected
    for source in published staged; do
        if [[ "$source" == published ]]; then
            files=$(yq -r '.jobs[].steps[] | select(has("uses")) |
                select(.uses | test("action-gh-release")) | .with.files' "$workflow_path" 2>/dev/null) || files=""
        else
            files=$(yq -r '.jobs[].steps[] | select(has("uses")) |
                select(.uses | test("upload-artifact")) | .with.path' "$workflow_path" 2>/dev/null) || files=""
        fi
        while IFS= read -r line; do
            line="${line#"${line%%[![:space:]]*}"}"
            line="${line%"${line##*[![:space:]]}"}"
            [[ -n "$line" && "$line" != null && "$line" != '!'* ]] || continue
            basename=$(_an_normalize_pattern "${line##*/}")
            if [[ "$source" == published ]]; then
                release_inputs+=("$basename")
            elif (( ${#release_inputs[@]} )); then
                # Workflow transport can also carry test reports and debug
                # packages. Only infer a staged name admitted by the release
                # step's basename selection, even after a directory move.
                selected=false
                for selector in "${release_inputs[@]}"; do
                    # Release file selectors intentionally carry wildcard patterns.
                    # shellcheck disable=SC2254
                    case "$basename" in $selector) selected=true; break ;; esac
                done
                "$selected" || continue
            fi
            case "$basename" in
                *.tar.gz|*.tar.xz) normalized="${basename%.tar.*}" ;;
                *.tgz|*.zip) normalized="${basename%.*}" ;;
                *)
                    [[ "$source" == published ]] || continue
                    patterns+=("$basename")
                    # Standalone binaries may be extensionless or carry .exe.
                    # Auxiliary files are useful for inspection only.
                    case "${basename,,}" in
                        *.exe) ;;
                        *.*|checksums|sha1sums|sha256sums|sha512sums|md5sums) continue ;;
                    esac
                    normalized="$basename"
                    ;;
            esac
            patterns+=("$normalized")
            _an_resolvable_pattern "$normalized" || continue
            if [[ "$source" == published ]]; then fallback+=("$normalized"); fi
            # The same discovered pattern is rendered for every platform. A
            # literal per-platform filename cannot describe the other builds.
            case "$normalized" in
                *'${target}'*|*'${target_triple}'*) ;;
                *) [[ "$normalized" == *'${os}'* && "$normalized" == *'${arch}'* ]] || continue ;;
            esac
            if [[ "$source" == published ]]; then published+=("$normalized"); else staged+=("$normalized"); fi
        done <<< "$files"
    done

    # Pattern 3: gh release upload in run steps
    local run_steps
    run_steps=$(yq -r '.jobs[].steps[] | select(has("run")) | .run' "$workflow_path" 2>/dev/null || true)

    while IFS= read -r line; do
        if [[ "$line" =~ gh\ release\ upload.*([a-zA-Z0-9_-]+(\$\{\{[^}]+\}\}|[.-])+\.(tar\.gz|tar\.xz|zip)) ]]; then
            local match="${BASH_REMATCH[1]}"
            normalized=$(_an_normalize_pattern "$match")
            normalized="${normalized%.tar.gz}"
            normalized="${normalized%.tar.xz}"
            normalized="${normalized%.zip}"
            patterns+=("$normalized")
            fallback+=("$normalized")
            _an_log_debug "Found gh release upload: $normalized"
        fi
    done <<< "$run_steps"

    # A complete, simple gh command identifies the published archive just
    # like an action-gh-release input. Restrict preferred discovery to one
    # standalone command, so text inside shell programs or heredocs keeps the
    # existing fallback priority. Workflow text is never evaluated.
    local static_uploads word index tag asset
    local -a upload_words=()
    static_uploads=$(yq -o=json '.jobs[].steps[] | select(has("run")) | .run' "$workflow_path" 2>/dev/null |
        jq -r 'select(type == "string") | split("\n") |
            map(select(test("^[[:space:]]*$") | not)) |
            select(length == 1) | .[0]' 2>/dev/null) || static_uploads=""
    while IFS= read -r line; do
        # Single quotes preserve shell variable bytes. Keep those commands
        # in fallback discovery instead of applying shell-variable aliases.
        [[ "$line" != *\'* ]] || continue
        line=$(_an_normalize_pattern "$line")
        case "$line" in
            *'$('*) continue ;;
            *'`'*|*\\*|*';'*|*'|'*|*'&'*|*'<'*|*'>'*|*'#'*) continue ;;
        esac
        read -r -a upload_words <<< "$line"
        if [[ ${#upload_words[@]} -eq 6 ]]; then
            [[ "${upload_words[5]}" == --clobber ]] || continue
        else
            [[ ${#upload_words[@]} -eq 5 ]] || continue
        fi
        [[ "${upload_words[0]}" == gh && "${upload_words[1]}" == release &&
           "${upload_words[2]}" == upload ]] || continue
        for index in 3 4; do
            word="${upload_words[$index]}"
            case "$word" in
                \"*\") word="${word:1:${#word}-2}" ;;
            esac
            upload_words[$index]="$word"
        done
        tag="${upload_words[3]}" asset="${upload_words[4]}"
        [[ -n "$tag" && "$tag" != -* && "$tag" != *\"* && "$tag" != *\'* &&
           -n "$asset" && "$asset" != -* && "$asset" != *\"* && "$asset" != *\'* ]] || continue
        basename="${asset##*/}"
        case "$basename" in
            *.tar.gz|*.tar.xz) normalized="${basename%.tar.*}" ;;
            *.tgz|*.zip) normalized="${basename%.*}" ;;
            *) continue ;;
        esac
        _an_resolvable_pattern "$normalized" || continue
        case "$normalized" in
            *'${target}'*|*'${target_triple}'*) ;;
            *) [[ "$normalized" == *'${os}'* && "$normalized" == *'${arch}'* ]] || continue ;;
        esac
        patterns+=("$normalized")
        published+=("$normalized")
    done <<< "$static_uploads"

    # Release inputs own their filenames. A staged archive is stronger
    # evidence than its transport label when the release step uses a glob.
    if [[ "$mode" == release-patterns ]]; then
        if (( ${#published[@]} )); then patterns=("${published[@]}")
        elif (( ${#staged[@]} )); then patterns=("${staged[@]}")
        else patterns=("${fallback[@]}")
        fi
    fi

    # Deduplicate and output as JSON array
    local unique_patterns
    unique_patterns=$(printf '%s\n' "${patterns[@]}" 2>/dev/null | sort -u | grep -v '^$' || true)

    if [[ -z "$unique_patterns" ]]; then
        echo "[]"
        return 0
    fi

    # Build JSON array using jq for proper escaping of special characters
    local json_array
    json_array=$(printf '%s\n' "$unique_patterns" | jq -R -s 'split("\n") | map(select(length > 0))')

    _an_log_info "Extracted $(echo "$unique_patterns" | wc -l | xargs) patterns from workflow"
    echo "$json_array"
    return 0
}

# Parse GoReleaser config and extract archive name_template
# Args: goreleaser_path
# Output: Normalized pattern (stdout) or empty on failure
artifact_naming_parse_goreleaser() {
    local goreleaser_path="$1"

    if [[ ! -f "$goreleaser_path" ]]; then
        _an_log_debug "GoReleaser config not found: $goreleaser_path"
        echo ""
        return 1
    fi

    if ! command -v yq &>/dev/null; then
        _an_log_warn "yq not installed, skipping goreleaser parsing"
        echo ""
        return 1
    fi

    local template
    # yq v4 has neither jq's `empty` keyword nor its `index` builtin — both
    # fail at the lexer and the 2>/dev/null makes that silent. Use yq-native
    # `contains`/`select` instead.
    template=$(yq -r '
        .archives[]? |
        select((.formats // []) | contains(["binary"]) | not) |
        .name_template | select(. != null)
    ' "$goreleaser_path" 2>/dev/null | head -1)

    if [[ -z "$template" || "$template" == "null" ]]; then
        template=$(yq -r '.archives[]?.name_template | select(. != null)' "$goreleaser_path" 2>/dev/null | head -1)
    fi

    if [[ -z "$template" || "$template" == "null" ]]; then
        _an_log_debug "No name_template found in goreleaser config"
        echo ""
        return 1
    fi

    # Collapse whitespace/newlines
    local normalized
    normalized=$(printf '%s' "$template" | tr -d '\r' | tr '\n' ' ' | sed -E 's/[[:space:]]+//g')

    # Replace GoReleaser template variables with dsr placeholders
    normalized=$(printf '%s' "$normalized" | sed -E 's/\{\{[- ]*\.ProjectName[- ]*\}\}/\${name}/g')
    normalized=$(printf '%s' "$normalized" | sed -E 's/\{\{[- ]*\.Version[- ]*\}\}/\${version}/g')
    normalized=$(printf '%s' "$normalized" | sed -E 's/\{\{[- ]*\.Os[- ]*\}\}/\${os}/g')
    normalized=$(printf '%s' "$normalized" | sed -E 's/\{\{[- ]*\.Arch[- ]*\}\}/\${arch}/g')
    normalized=$(printf '%s' "$normalized" | sed -E 's/\{\{[- ]*\.Tag[- ]*\}\}/v\${version}/g')
    # Drop arm suffix blocks (dsr does not model arm variants yet)
    normalized=$(printf '%s' "$normalized" | sed -E 's/\{\{[- ]*if\.Arm[- ]*\}\}v\{\{[- ]*\.Arm[- ]*\}\}\{\{[- ]*end[- ]*\}\}//g')
    # Remove any remaining template fragments
    normalized=$(printf '%s' "$normalized" | sed -E 's/\{\{[^}]*\}\}//g')

    normalized=$(_an_normalize_pattern "$normalized")

    # Strip archive extensions (GoReleaser adds these based on format)
    normalized="${normalized%.tar.gz}"
    normalized="${normalized%.tar.xz}"
    normalized="${normalized%.zip}"
    normalized="${normalized%.tgz}"

    _an_log_info "Extracted pattern from goreleaser: $normalized"
    echo "$normalized"
    return 0
}

# Generate both versioned and install.sh-compatible names
# Args: tool_name version os arch ext [compat_pattern]
# Output: JSON object with both names (stdout)
# Exit: 0 on success
artifact_naming_generate_dual() {
    [[ $# -ge 4 ]] || return 4
    local tool="$1" version="$2" os="$3" arch="$4"
    local ext="${5-tar.gz}"
    local compat_pattern="${6:-}"  # Optional explicit compat pattern
    local versioned_pattern="${7:-}"  # Optional explicit versioned pattern
    local config_tool="${8:-$tool}"  # Config tool name for arch alias / target triple lookups
    local _AN_TARGET_TRIPLE_OVERRIDE="${9:-${_AN_TARGET_TRIPLE_OVERRIDE:-}}"

    _an_log_debug "Generating dual names: tool=$tool version=$version os=$os arch=$arch ext=$ext"

    if ! command -v jq &>/dev/null; then
        _an_log_error "jq is required to generate an artifact naming plan"
        return 3
    fi
    local ext_value="$ext" versioned compat
    [[ "$ext_value" == "none" ]] && ext_value=""
    [[ -n "$versioned_pattern" ]] || versioned_pattern='${name}-${version}-${os}-${arch}'
    [[ -n "$compat_pattern" ]] || compat_pattern='${name}-${os}-${arch}'
    versioned_pattern=$(_an_normalize_pattern "$versioned_pattern") || return $?
    compat_pattern=$(_an_normalize_pattern "$compat_pattern") || return $?

    versioned=$(artifact_naming_substitute "$versioned_pattern" "$tool" "$version" "$os" "$arch" "$ext_value" "$config_tool") || return $?
    compat=$(artifact_naming_substitute "$compat_pattern" "$tool" "$version" "$os" "$arch" "$ext_value" "$config_tool") || return $?
    # An explicit extension token owns the suffix, including an empty suffix
    # for raw binaries. Never add an archive extension to that result.
    if [[ "$versioned_pattern" != *'${ext}'* ]]; then
        versioned=$(_an_append_ext_if_missing "$versioned" "$ext_value") || return $?
    fi
    if [[ "$compat_pattern" != *'${ext}'* ]]; then
        compat=$(_an_append_ext_if_missing "$compat" "$ext_value") || return $?
    fi
    if ! _an_safe_asset_name "$versioned" || ! _an_safe_asset_name "$compat"; then
        _an_log_error "Artifact patterns must produce safe, nonempty release filenames"
        return 4
    fi

    _an_log_debug "Versioned: $versioned"
    _an_log_debug "Compat: $compat"

    jq -cn --arg versioned "$versioned" --arg compat "$compat" \
        '{versioned: $versioned, compat: $compat, same: ($versioned == $compat)}'
}

# Validate that all naming sources are consistent
# Args: tool_name config_pattern install_pattern workflow_patterns_json
# Output: JSON validation result (stdout)
# Exit: 0 if consistent, 1 if mismatches found
artifact_naming_validate() {
    local tool="$1"
    local config_pattern="${2:-}"
    local install_pattern="${3:-}"
    local workflow_json="${4:-[]}"

    _an_log_info "Validating naming consistency for: $tool"

    local status="ok"
    local mismatches=()
    local recommendations=()

    # Normalize all patterns for comparison
    local config_norm=""
    local install_norm=""

    if [[ -n "$config_pattern" ]]; then
        config_norm=$(_an_normalize_pattern "$config_pattern")
        config_norm="${config_norm%.tar.gz}"
        config_norm="${config_norm%.zip}"
        case "$config_norm" in
            *'.${ext}') config_norm="${config_norm%'.${ext}'}" ;;
            *'.${EXT}') config_norm="${config_norm%'.${EXT}'}" ;;
        esac
        _an_log_debug "Config pattern normalized: $config_norm"
    fi

    if [[ -n "$install_pattern" ]]; then
        install_norm="$install_pattern"  # Already normalized
        _an_log_debug "Install pattern: $install_norm"
    fi

    # Check for version in patterns
    local config_has_version=false
    local install_has_version=false

    # shellcheck disable=SC2016 # Matching literal ${version} text, not bash variable
    [[ "$config_norm" == *'${version}'* ]] && config_has_version=true
    # shellcheck disable=SC2016 # Matching literal ${version} text, not bash variable
    [[ "$install_norm" == *'${version}'* ]] && install_has_version=true

    # Detect mismatches
    if [[ -n "$config_norm" && -n "$install_norm" ]]; then
        # Check if config has version but install doesn't
        if [[ "$config_has_version" == "true" && "$install_has_version" == "false" ]]; then
            status="warning"
            mismatches+=("{\"field\":\"version\",\"config_has\":true,\"install_expects\":false}")
            recommendations+=("Add install_script_compat field to repos.d config")
            _an_log_warn "Config includes version but install.sh doesn't expect it"
        fi

        # Check separator differences (underscore vs hyphen)
        local config_sep=""
        local install_sep=""
        [[ "$config_norm" == *'_'* ]] && config_sep="underscore"
        [[ "$config_norm" == *'-'* ]] && config_sep="hyphen"
        [[ "$install_norm" == *'_'* ]] && install_sep="underscore"
        [[ "$install_norm" == *'-'* ]] && install_sep="hyphen"

        if [[ -n "$config_sep" && -n "$install_sep" && "$config_sep" != "$install_sep" ]]; then
            status="warning"
            mismatches+=("{\"field\":\"separator\",\"config_uses\":\"$config_sep\",\"install_uses\":\"$install_sep\"}")
            recommendations+=("Ensure separator consistency in artifact_naming")
            _an_log_warn "Separator mismatch: config uses $config_sep, install uses $install_sep"
        fi
    fi

    # Build result JSON
    local mismatches_json="["
    local first=true
    for m in "${mismatches[@]}"; do
        if [[ "$first" == "true" ]]; then
            first=false
        else
            mismatches_json+=","
        fi
        mismatches_json+="$m"
    done
    mismatches_json+="]"

    local recs_json="["
    first=true
    for r in "${recommendations[@]}"; do
        if [[ "$first" == "true" ]]; then
            first=false
        else
            recs_json+=","
        fi
        recs_json+="\"$r\""
    done
    recs_json+="]"

    printf '{"tool":"%s","status":"%s","sources":{"config":"%s","install":"%s","workflow":%s},"mismatches":%s,"recommendations":%s}\n' \
        "$tool" "$status" "${config_norm:-}" "${install_norm:-}" "$workflow_json" "$mismatches_json" "$recs_json"

    if [[ "$status" != "ok" ]]; then
        return 1
    fi
    return 0
}

# Derive compat pattern from versioned pattern by stripping version
# Args: versioned_pattern
# Output: Compat pattern (stdout)
_an_derive_compat_from_versioned() {
    local versioned="$1"
    local compat
    compat=$(_an_normalize_pattern "$versioned") || return $?

    # Remove the version component together with ONE adjacent separator and
    # any literal v/V glued to it, longest forms first. The old ordering
    # stripped "${version}-" before "v${version}-", which turned
    # ${name}-v${version}-${target_triple} into ${name}-v${target_triple}
    # (the sbh-vx86_64-unknown-linux-gnu.tar.xz release asset).
    compat=$(printf '%s' "$compat" | sed -E \
        -e 's/([-_.])[vV]?\$\{version\}([-_.])/\1/g' \
        -e 's/^[vV]?\$\{version\}[-_.]//' \
        -e 's/[-_.][vV]?\$\{version\}$//' \
        -e 's/[vV]?\$\{version\}//g') || return $?

    # Do not collapse separators inside literal tool names (my__tool).
    printf '%s\n' "$compat"
}

# Score a pattern for selection (higher is better)
_an_score_pattern() {
    local pattern="$1"
    local score=0

    # Prefer patterns that include version and target dimensions
    [[ "$pattern" == *'${version}'* ]] && score=$((score + 4))
    [[ "$pattern" == *'${os}'* ]] && score=$((score + 2))
    [[ "$pattern" == *'${arch}'* ]] && score=$((score + 2))
    [[ "$pattern" == *'${target}'* ]] && score=$((score + 1))
    [[ "$pattern" == *'${target_triple}'* ]] && score=$((score + 2))
    [[ "$pattern" == *'${name}'* ]] && score=$((score + 1))

    echo "$score"
}

# Choose best pattern from a JSON array of patterns
_an_choose_workflow_pattern() {
    local patterns_json="$1"
    local best=""
    local best_score=-1

    if ! jq -es 'length == 1 and (.[0] | type == "array" and
        all(.[]; type == "string" and (test("[\u0000-\u001f\u007f]") | not)))' \
        <<< "$patterns_json" >/dev/null 2>&1; then
        _an_log_warn "Workflow artifact patterns must be a JSON array of strings"
        return 1
    fi

    while IFS= read -r pattern; do
        [[ -z "$pattern" ]] && continue
        pattern=$(_an_normalize_pattern "$pattern") || return $?
        _an_resolvable_pattern "$pattern" || continue
        local score
        score=$(_an_score_pattern "$pattern")
        if [[ "$score" -gt "$best_score" ]]; then
            best="$pattern"
            best_score="$score"
        fi
    done < <(echo "$patterns_json" | jq -r '.[]?' 2>/dev/null)

    [[ -n "$best" ]] && echo "$best"
}

# Get the versioned naming pattern for a tool using precedence:
# 1. Explicit artifact_naming from config
# 2. Workflow-derived patterns (choose best)
# 3. Default ${name}-${version}-${os}-${arch}
#
# Args: tool_name local_repo_path [workflow_path]
# Output: Pattern (stdout) or empty
# Exit: 0 on success
artifact_naming_get_versioned_pattern() {
    local tool="$1"
    local repo_path="${2:-}"
    local workflow_path="${3:-}"

    _an_log_debug "Getting versioned pattern for: $tool"

    local pattern
    pattern=$(config_get_artifact_naming "$tool" 2>/dev/null || echo "")
    if [[ -n "$pattern" ]]; then
        # config_get_artifact_naming returns empty for an absent field. An
        # explicitly configured default-looking pattern is still an override.
        _an_log_info "Using artifact_naming from config: $pattern"
        printf '%s\n' "$pattern"
        return 0
    fi

    if [[ -z "$workflow_path" ]]; then
        workflow_path=$(config_get_tool_field "$tool" "workflow" "" 2>/dev/null || echo "")
    fi

    if [[ -n "$workflow_path" && -n "$repo_path" ]]; then
        local full_path="$repo_path/$workflow_path"
        if [[ -f "$full_path" ]]; then
            local patterns_json
            # Parsers can emit a fallback value on failure. Do not concatenate
            # that output with another JSON document ("[]\n[]").
            if ! patterns_json=$(artifact_naming_parse_workflow "$full_path" release-patterns 2>/dev/null); then
                patterns_json='[]'
            fi
            local chosen
            chosen=$(_an_choose_workflow_pattern "$patterns_json")
            if [[ -n "$chosen" ]]; then
                _an_log_info "Using workflow-derived pattern: $chosen"
                echo "$chosen"
                return 0
            fi
        else
            _an_log_debug "Workflow file not found for pattern resolution: $full_path"
        fi
    fi

    # Fallback: GoReleaser config (common for Go projects)
    if [[ -n "$repo_path" ]]; then
        local goreleaser_path=""
        for candidate in ".goreleaser.yml" ".goreleaser.yaml" "goreleaser.yml" "goreleaser.yaml"; do
            if [[ -f "$repo_path/$candidate" ]]; then
                goreleaser_path="$repo_path/$candidate"
                break
            fi
        done
        if [[ -n "$goreleaser_path" ]]; then
            local goreleaser_pattern
            if ! goreleaser_pattern=$(artifact_naming_parse_goreleaser "$goreleaser_path" 2>/dev/null); then
                goreleaser_pattern=""
            fi
            if [[ -n "$goreleaser_pattern" ]] && _an_resolvable_pattern "$goreleaser_pattern"; then
                _an_log_info "Using goreleaser-derived pattern: $goreleaser_pattern"
                echo "$goreleaser_pattern"
                return 0
            fi
        fi
    fi

    _an_log_debug "No versioned pattern found for $tool, using default"
    echo ""
    return 0
}

# Substitute variables in a naming pattern
# Args: pattern tool version os arch ext [config_tool] [target_triple]
# Output: Substituted string (stdout)
artifact_naming_substitute() {
    [[ $# -ge 5 ]] || return 4
    local pattern="$1"
    local tool="$2"
    local version="$3"
    local os="$4"
    local arch="$5"
    local ext="${6-tar.gz}"
    local config_tool="${7:-$tool}"  # Config tool name for arch alias / target triple lookups

    local result
    local version_stripped="${version#v}"
    [[ "$ext" == "none" ]] && ext=""
    if ! _an_safe_asset_name "$tool" || ! _an_safe_asset_name "$version_stripped" ||
       ! _an_safe_asset_name "$os" || ! _an_safe_asset_name "$arch" ||
       { [[ -n "$ext" ]] && ! _an_safe_asset_name "$ext"; }; then
        _an_log_error "Invalid artifact naming input"
        return 4
    fi
    result=$(_an_normalize_pattern "$pattern") || return $?

    # Ensure config helpers are available (for arch alias + target triple)
    if ! declare -F config_get_arch_alias &>/dev/null; then
        local script_dir
        script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
        # shellcheck source=SCRIPTDIR/config.sh
        source "$script_dir/config.sh" 2>/dev/null || true
    fi

    local arch_resolved="$arch"
    if declare -F config_get_arch_alias &>/dev/null; then
        local arch_alias
        arch_alias=$(config_get_arch_alias "$config_tool" "$arch" 2>/dev/null || echo "")
        [[ -n "$arch_alias" ]] && arch_resolved="$arch_alias"
    fi

    # A caller naming one variant of a multi-variant platform (bd-cdcz) sets
    # _AN_TARGET_TRIPLE_OVERRIDE; otherwise the platform's primary triple.
    local target_triple="${8:-${_AN_TARGET_TRIPLE_OVERRIDE:-}}"
    if [[ -z "$target_triple" ]] && declare -F config_get_target_triple &>/dev/null; then
        if ! target_triple=$(config_get_target_triple "$config_tool" "${os}/${arch}" 2>/dev/null); then
            _an_log_error "Invalid target_triples for $config_tool ${os}/${arch}"
            return 4
        fi
    fi
    [[ -z "$target_triple" ]] && target_triple=$(_an_default_target_triple "$os" "$arch")

    if ! _an_safe_asset_name "$arch_resolved" || ! _an_safe_asset_name "$target_triple"; then
        _an_log_error "Invalid configured architecture alias or target triple"
        return 4
    fi

    local target="${os}-${arch_resolved}"

    result="${result//\$\{name\}/$tool}"
    result="${result//\$\{NAME\}/$tool}"
    result="${result//\$\{tool\}/$tool}"
    result="${result//\$\{TOOL\}/$tool}"
    result="${result//\$\{app\}/$tool}"
    result="${result//\$\{APP\}/$tool}"

    result="${result//\$\{version\}/$version_stripped}"
    result="${result//\$\{VERSION\}/$version_stripped}"

    result="${result//\$\{os\}/$os}"
    result="${result//\$\{OS\}/$os}"
    result="${result//\$\{goos\}/$os}"
    result="${result//\$\{GOOS\}/$os}"
    result="${result//\$\{arch\}/$arch_resolved}"
    result="${result//\$\{ARCH\}/$arch_resolved}"
    result="${result//\$\{goarch\}/$arch_resolved}"
    result="${result//\$\{GOARCH\}/$arch_resolved}"

    result="${result//\$\{target\}/$target}"
    result="${result//\$\{TARGET\}/$target}"
    result="${result//\$\{target_triple\}/$target_triple}"
    result="${result//\$\{TARGET_TRIPLE\}/$target_triple}"

    # Replace extension placeholders; handle ".${ext}" before bare "${ext}"
    local ext_suffix=""
    [[ -z "$ext" ]] || ext_suffix=".$ext"
    result="${result//\.\$\{ext\}/$ext_suffix}"
    result="${result//\.\$\{EXT\}/$ext_suffix}"
    result="${result//\$\{ext\}/$ext}"
    result="${result//\$\{EXT\}/$ext}"

    if ! _an_safe_asset_name "$result"; then
        _an_log_error "Unresolved or unsafe artifact naming pattern: $pattern"
        return 4
    fi
    printf '%s\n' "$result"
}

# Get the compat pattern for a tool using precedence:
# 1. Explicit install_script_compat from config (highest priority)
# 2. Auto-detect from install_script_path if set
# 3. Derive from the selected versioned pattern by stripping version (fallback)
#
# Args: tool_name local_repo_path
# Output: Compat pattern (stdout) or empty
# Exit: 0 on success
artifact_naming_get_compat_pattern() {
    local tool="$1"
    local repo_path="${2:-}"
    # Optional resolved versioned pattern avoids reading discovery sources
    # twice during one release plan. Empty explicitly means the default.
    local versioned_pattern="${3:-}"

    _an_log_debug "Getting compat pattern for: $tool"

    # Source config.sh if not already loaded
    if ! declare -F config_get_install_script_compat &>/dev/null; then
        local script_dir
        script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
        # shellcheck source=SCRIPTDIR/config.sh
        source "$script_dir/config.sh" 2>/dev/null || true
    fi

    # Explicit install_script_compat (highest priority)
    local explicit_compat
    explicit_compat=$(config_get_install_script_compat "$tool" 2>/dev/null || echo "")

    local detected_pattern=""
    local install_path
    install_path=$(config_get_install_script_path "$tool" 2>/dev/null || echo "")
    if [[ -n "$install_path" && -n "$repo_path" ]]; then
        local full_path="$repo_path/$install_path"
        if [[ -f "$full_path" ]]; then
            if ! detected_pattern=$(artifact_naming_parse_install_script "$full_path" "$tool"); then
                detected_pattern=""
            fi
            if [[ -n "$detected_pattern" ]]; then
                if [[ -n "$explicit_compat" && "$explicit_compat" != "$detected_pattern" ]]; then
                    _an_log_warn "install_script_compat differs from install.sh; using explicit override: $explicit_compat"
                else
                    _an_log_info "Auto-detected pattern from install.sh: $detected_pattern"
                fi
            fi
        else
            _an_log_debug "Install script not found at: $full_path"
        fi
    fi

    if [[ -n "$explicit_compat" ]]; then
        _an_log_info "Using explicit install_script_compat: $explicit_compat"
        echo "$explicit_compat"
        return 0
    fi

    # Auto-detect from install_script_path (fallback)
    if [[ -n "$detected_pattern" ]]; then
        echo "$detected_pattern"
        return 0
    fi

    # Both names must share the selected source: workflow/GoReleaser discovery
    # must not silently switch back to generic names for installer aliases.
    if [[ $# -lt 3 ]]; then
        versioned_pattern=$(artifact_naming_get_versioned_pattern "$tool" "$repo_path") || return $?
    fi
    if [[ -n "$versioned_pattern" ]]; then
        local derived
        derived=$(_an_derive_compat_from_versioned "$versioned_pattern") || return $?
        _an_log_info "Derived compat pattern from selected versioned pattern: $derived"
        echo "$derived"
        return 0
    fi

    # No pattern found - caller should use default
    _an_log_debug "No compat pattern found for $tool, using default"
    echo ""
    return 0
}

# A closed release contract owns the primary namespace. In particular, a
# Full/Lite matrix need not share a global artifact_naming family (GH #26).
# Consume canonical JSON from the configuration layer, not an inferred pattern.
# Return no plan on malformed/missing target names or a compression mismatch.
_an_contract_primary_plan() {
    local contract="$1" target="$2" ext="$3" selected_triple="${4:-}" primary format
    command -v jq &>/dev/null || return 3
    if ! primary=$(jq -ers --arg target "$target" --arg triple "$selected_triple" '
        def name:
            type == "string" and length > 0 and length <= 255 and
            test("^[A-Za-z0-9][A-Za-z0-9._+-]*$") and
            (test("[\u0000-\u001f\u007f]") | not) and (contains("..") | not);
        def primary:
            name and (ascii_downcase | test("\\.(sha256|minisig)$") | not);
        if length != 1 then error("expected one release contract") else .[0] end |
        if type != "object" or .checksum_sidecar != "sha256" or
           (.exact_primary_assets | type != "object" or length == 0 or
               (all(.[]; primary) | not)) or
           (if has("exact_additional_assets") then
                (.exact_additional_assets | type != "array" or (all(.[]; name) | not))
            else false end)
        then error("invalid release naming contract") else . end |
        [.exact_primary_assets[]] as $p |
        ($p + ($p | map(. + ".sha256")) +
            (if has("minisign_public_key_file") then ($p | map(. + ".minisig")) else [] end) +
            (.exact_additional_assets // []) + (.build_manifest_assets // [])) as $names |
        if ($names | map(ascii_downcase) | unique | length) != ($names | length)
        then error("colliding release asset names") else . end |
        .exact_primary_assets as $assets |
        (if ($target | contains("@")) then
            if $triple == "" or ($target | endswith("@" + $triple)) then $target
            else error("canonical target contradicts selected triple") end
         elif ([$assets | keys[] | select(startswith($target + "@"))] | length) > 0 then
            if $triple == "" or ($assets | has($target)) then
                error("ambiguous exact release target")
            else $target + "@" + $triple end
         else $target end) as $key |
        $assets[$key] | if primary then . else error("missing primary target") end
    ' <<< "$contract" 2>/dev/null); then
        _an_log_error "Invalid or missing exact release primary for $target"
        return 4
    fi
    case "$primary" in
        *.tar.gz|*.tgz) format=tar.gz ;;
        *.tar.xz) format=tar.xz ;;
        *.zip) format=zip ;;
        *) format=none ;;
    esac
    case "$ext" in
        tgz) ext=tar.gz ;;
        ''|binary) ext=none ;;
        exe)
            [[ "$primary" == *.exe ]] || return 4
            ext=none
            ;;
        tar.gz|tar.xz|zip|none) ;;
        *) _an_log_error "Unsupported release archive format: $ext"; return 4 ;;
    esac
    if [[ "$format" != "$ext" ]]; then
        _an_log_error "Exact release primary $primary requires $format, not $ext"
        return 4
    fi
    # A closed contract does not authorize an inferred installer alias. Using
    # the same name prevents dual-name consumers from manufacturing extra assets.
    jq -cn --arg primary "$primary" '{versioned:$primary,compat:$primary,same:true}'
}

# An absent configuration keeps the unconfigured naming API dependency-light.
# A present configuration must be successfully parsed; never interpret a parser
# failure as permission to fall back to a different archive family.
_an_release_contract_for_tool() {
    local tool="$1" config_dir="${DSR_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/dsr}"
    local registry="${DSR_REPOS_FILE:-$config_dir/repos.yaml}" file present=false
    for file in "$config_dir/repos.d/$tool.yaml" "$registry"; do
        if [[ -e "$file" || -L "$file" ]]; then
            [[ -f "$file" ]] || { _an_log_error "Unreadable repository configuration: $file"; return 4; }
            present=true
            break
        fi
    done
    if ! $present; then
        printf 'null\n'
        return 0
    fi
    if ! declare -F config_get_release_contract_json &>/dev/null; then
        local script_dir
        script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || return 3
        # shellcheck source=SCRIPTDIR/config.sh
        source "$script_dir/config.sh" || return 3
    fi
    config_get_release_contract_json "$tool"
}

# Generate dual names for a tool using config-aware precedence
# This is the main entry point for the release workflow
#
# Args: tool_name version os arch ext repo_path [build_purpose] [target_triple]
# Output: JSON object with versioned and compat names
# Exit: 0 on success
artifact_naming_generate_dual_for_tool() {
    [[ $# -ge 4 ]] || return 4
    local tool="$1"
    local version="$2"
    local os="$3"
    local arch="$4"
    local ext="${5-tar.gz}"
    local repo_path="${6:-}"
    # Native orchestration dynamically scopes build_purpose into its workers.
    # Preserve diagnostic naming; standalone callers can select it explicitly.
    local purpose="${7-${build_purpose:-release}}"
    local _AN_TARGET_TRIPLE_OVERRIDE="${8:-${_AN_TARGET_TRIPLE_OVERRIDE:-}}"
    case "$purpose" in release|diagnostic-native) ;; *) return 4 ;; esac
    if ! _an_safe_asset_name "$tool" || ! _an_safe_asset_name "${version#v}" ||
       ! _an_safe_asset_name "$os" || ! _an_safe_asset_name "$arch"; then
        _an_log_error "Invalid artifact naming input"
        return 4
    fi
    if [[ "$purpose" == release ]]; then
        local contract target_key
        contract=$(_an_release_contract_for_tool "$tool") || return $?
        if [[ "$contract" != null ]]; then
            if ! declare -F config_get_release_contract_target_key &>/dev/null; then
                local config_module_dir
                config_module_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || return 3
                # shellcheck source=SCRIPTDIR/config.sh
                source "$config_module_dir/config.sh" || return 3
            fi
            target_key=$(config_get_release_contract_target_key "$tool" "$os/$arch" \
                "$_AN_TARGET_TRIPLE_OVERRIDE") || return $?
            _an_contract_primary_plan "$contract" "$target_key" "$ext" "$_AN_TARGET_TRIPLE_OVERRIDE"
            return $?
        fi
    fi

    # Ensure config helpers are available
    if ! declare -F config_get_tool_field &>/dev/null; then
        local script_dir
        script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
        # shellcheck source=SCRIPTDIR/config.sh
        source "$script_dir/config.sh" 2>/dev/null || true
    fi

    # Resolve naming base (prefer tool_name or binary_name from config)
    local naming_name
    naming_name=$(config_get_tool_field "$tool" "tool_name" "" 2>/dev/null || echo "")
    if [[ -z "$naming_name" ]]; then
        naming_name=$(config_get_tool_field "$tool" "binary_name" "" 2>/dev/null || echo "")
    fi
    [[ -z "$naming_name" ]] && naming_name="$tool"

    # Resolve discovery once; absent an explicit installer override, use the
    # same naming family for both versioned and installer-compatible assets.
    local versioned_pattern compat_pattern
    versioned_pattern=$(artifact_naming_get_versioned_pattern "$tool" "$repo_path") || return $?
    compat_pattern=$(artifact_naming_get_compat_pattern "$tool" "$repo_path" "$versioned_pattern") || return $?

    # Generate dual names; pass config tool name ($tool) for config lookups
    artifact_naming_generate_dual "$naming_name" "$version" "$os" "$arch" "$ext" "$compat_pattern" "$versioned_pattern" "$tool"
}

# Dual names of one variant (target triple) of a platform (bd-cdcz), e.g. the
# musl build of linux/amd64. ${target_triple} renders as this variant.
# Args: tool_name version os arch ext repo_path target_triple
artifact_naming_generate_dual_for_variant() {
    [[ $# -ge 7 ]] || return 4
    _an_safe_asset_name "$7" || return 4
    local _AN_TARGET_TRIPLE_OVERRIDE="$7"
    artifact_naming_generate_dual_for_tool "$1" "$2" "$3" "$4" "$5" "$6"
}

# Variant (target triple) a produced artifact belongs to (bd-cdcz). An
# artifact names its variant by the full triple, or by the triple's last
# component (gnu, musl, msvc, ...) as a separate word of its name. A name that
# identifies no configured variant belongs to the primary one, unless it
# carries a libc token no configured variant uses: then it is an unknown
# variant, which never claims a shared name over a known one.
# Args: tool os arch filename
# Output: "<triple>\t<how>"; how is triple|libc|primary|unknown
artifact_naming_artifact_variant() {
    [[ $# -ge 4 ]] || return 4
    local tool="$1" os="$2" arch="$3" filename="$4"
    local -a triples=()
    local triple listed
    if declare -F config_get_target_triples &>/dev/null; then
        listed=$(config_get_target_triples "$tool" "$os/$arch" 2>/dev/null) || return 4
        while IFS= read -r triple; do
            [[ -n "$triple" ]] && triples+=("$triple")
        done <<< "$listed"
    fi
    [[ ${#triples[@]} -gt 0 ]] || triples=("$(_an_default_target_triple "$os" "$arch")")

    # Match complete tokens: ...-gnueabihf must not become ...-gnu. More than
    # one full triple is contradictory, not a license to choose the longest.
    local best="" triple_re
    for triple in "${triples[@]}"; do
        triple_re="${triple//./\\.}"
        if [[ "$filename" =~ (^|[-_.])$triple_re([-_.]|$) ]]; then
            if [[ -n "$best" && "$best" != "$triple" ]]; then
                _an_log_error "Artifact names conflicting target triples: $filename"
                return 4
            fi
            best="$triple"
        fi
    done

    local words=" ${filename//[-_.]/ } " env matched="" matches=0 token indicated_env=""
    for token in gnu musl gnueabi gnueabihf musleabi musleabihf gnux32 gnullvm msvc uclibc; do
        if [[ "$words" == *" $token "* ]]; then
            if [[ -n "$indicated_env" && "$indicated_env" != "$token" ]]; then
                _an_log_error "Artifact names conflicting libc variants: $filename"
                return 4
            fi
            indicated_env="$token"
        fi
    done
    if [[ -n "$best" ]]; then
        if [[ -n "$indicated_env" && "$indicated_env" != "${best##*-}" ]]; then
            _an_log_error "Artifact libc disagrees with its target triple: $filename"
            return 4
        fi
        printf '%s\ttriple\n' "$best"
        return 0
    fi
    for triple in "${triples[@]}"; do
        env="${triple##*-}"
        if [[ "$words" == *" $env "* ]]; then
            matched="$triple"
            matches=$((matches + 1))
        fi
    done
    if [[ $matches -eq 1 ]]; then
        printf '%s\tlibc\n' "$matched"
        return 0
    fi

    if [[ -n "$indicated_env" ]]; then
        printf '%s\tunknown\n' "${triples[0]}"
        return 0
    fi
    printf '%s\tprimary\n' "${triples[0]}"
}

# Name of the release asset a project's own curl|bash installer downloads for
# one target, computed independently of install_script_compat so a release can
# be checked against what the installer actually requests (bd-1tv.10). The
# installer is install_script_path from the tool config, else <repo>/install.sh.
# A literal suffix belongs to the selected download template. Mentions of
# unrelated archives elsewhere in the installer cannot satisfy the check.
# Args: tool version os arch ext repo_path [target_triple [release_commit]]
# Output: {"script","pattern","name","ext","ext_mismatch"} JSON (stdout)
# Exit: 0 on success, 1 when no installer pattern can be resolved, 4 bad input
artifact_naming_installer_expected_name() {
    [[ $# -ge 6 ]] || return 4
    local tool="$1" version="$2" os="$3" arch="$4" ext="$5" repo_path="$6"
    local _AN_TARGET_TRIPLE_OVERRIDE="${7:-${_AN_TARGET_TRIPLE_OVERRIDE:-}}"
    [[ -z "$_AN_TARGET_TRIPLE_OVERRIDE" ]] || _an_safe_asset_name "$_AN_TARGET_TRIPLE_OVERRIDE" || return 4
    command -v jq &>/dev/null || return 3
    [[ -n "$repo_path" && -d "$repo_path" ]] || return 1

    if ! declare -F config_get_install_script_path &>/dev/null; then
        local script_dir
        script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
        # shellcheck source=SCRIPTDIR/config.sh
        source "$script_dir/config.sh" 2>/dev/null || true
    fi
    local install_path=""
    install_path=$(config_get_install_script_path "$tool" 2>/dev/null || echo "")
    [[ -n "$install_path" ]] || install_path="install.sh"
    [[ "$install_path" != /* && "$install_path" != *..* ]] || return 1
    local full_path="$repo_path/$install_path" release_commit="${8:-}" entry pattern
    [[ "$ext" != none && "$ext" != binary ]] || ext=""
    if [[ -n "$release_commit" ]]; then
        # A release can run with a dirty worktree or an unrelated HEAD.
        # Read the regular blob at the admitted commit, including its mode.
        [[ "$release_commit" =~ ^[0-9a-f]{40}$ ]] || return 4
        entry=$(_git_ops_build_git --literal-pathspecs -C "$repo_path" ls-tree --full-tree \
            "$release_commit" -- "$install_path") || return 1
        [[ "${entry%%$'\t'*}" =~ ^100(644|755)\ blob\ ([0-9a-f]{40})$ ]] || return 1
        pattern=$(set -o pipefail
            _git_ops_build_git -C "$repo_path" cat-file blob "${BASH_REMATCH[2]}" |
                artifact_naming_parse_install_script - "$tool" "$ext") || return 1
    else
        [[ -f "$full_path" && ! -L "$full_path" ]] || return 1
        pattern=$(artifact_naming_parse_install_script "$full_path" "$tool" "$ext" 2>/dev/null) || return 1
    fi
    [[ -n "$pattern" ]] || return 1

    local naming_name=""
    if declare -F config_get_tool_field &>/dev/null; then
        naming_name=$(config_get_tool_field "$tool" "tool_name" "" 2>/dev/null || echo "")
        [[ -n "$naming_name" ]] || naming_name=$(config_get_tool_field "$tool" "binary_name" "" 2>/dev/null || echo "")
    fi
    [[ -n "$naming_name" ]] || naming_name="$tool"

    local expected_ext="" ext_mismatch=false
    case "$pattern" in
        *.tar.gz) expected_ext=tar.gz ;;
        *.tar.xz) expected_ext=tar.xz ;;
        *.zip|*.tgz|*.exe) expected_ext="${pattern##*.}" ;;
        *'${ext}'*) expected_ext="$ext" ;;
    esac
    [[ "$expected_ext" == "$ext" ]] || ext_mismatch=true

    local name
    name=$(artifact_naming_substitute "$pattern" "$naming_name" "$version" "$os" "$arch" "$expected_ext" "$tool" 2>/dev/null) || return 1
    _an_safe_asset_name "$name" || return 1
    # Keep the reported naming pattern in the same stem form as discovery.
    case "$pattern" in
        *.tar.gz|*.tar.xz) pattern="${pattern%.tar.*}" ;;
        *.tgz|*.zip|*'.${ext}') pattern="${pattern%.*}" ;;
    esac
    jq -cn --arg script "$install_path" --arg pattern "$pattern" --arg name "$name" \
        --arg ext "$expected_ext" --argjson ext_mismatch "$ext_mismatch" \
        '{script: $script, pattern: $pattern, name: $name, ext: $ext, ext_mismatch: $ext_mismatch}'
}

# Export functions
if [[ "${_DSR_CLI_PRIVATE_FUNCTIONS:-}" != true ]]; then  # private inside the dsr CLI (see dsr)
export -f artifact_naming_parse_install_script artifact_naming_parse_workflow artifact_naming_parse_goreleaser
export -f artifact_naming_installer_expected_name
export -f artifact_naming_generate_dual artifact_naming_validate
export -f artifact_naming_substitute
export -f artifact_naming_get_compat_pattern artifact_naming_get_versioned_pattern artifact_naming_generate_dual_for_tool
export -f artifact_naming_generate_dual_for_variant artifact_naming_artifact_variant
fi
