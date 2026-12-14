#!/usr/bin/env bash
# src/upgrade_verify.sh - Verify tool upgrade commands work correctly
#
# bd-1jt.5.6: Implement upgrade command verification after release
#
# After releasing binaries, verify that each tool's configured update-check
# command correctly finds the new release assets. The default command is
# `upgrade --check`; repositories with a different CLI contract can set an
# `upgrade_check_args` string array in repos.d/<tool>.yaml.
#
# Usage:
#   source "$SCRIPT_DIR/src/upgrade_verify.sh"
#   upgrade_verify_tool ntm
#   upgrade_verify_all
#
# Required modules:
#   - logging.sh (for log_info, log_error, etc.)
#   - config.sh (for repos config)

# Exported helpers may run in a fresh Bash whose BASH_SOURCE is environment.
# Bind module imports to the actual sourced file, never that child shell cwd.
_DSR_UPGRADE_VERIFY_DIR=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || { return 3 2>/dev/null || exit 3; }
export _DSR_UPGRADE_VERIFY_DIR
# shellcheck source=src/guardrails.sh
source "$_DSR_UPGRADE_VERIFY_DIR/guardrails.sh" || { return 3 2>/dev/null || exit 3; }

# ============================================================================
# Configuration
# ============================================================================

# Default timeout for upgrade check (seconds)
UPGRADE_VERIFY_TIMEOUT=${UPGRADE_VERIFY_TIMEOUT:-30}

# ============================================================================
# Verification Functions
# ============================================================================

# Verify upgrade command works for a tool
# Args: tool_name [--version <ver>] [--build-from-source]
# Returns: 0 on success, 1 on failure
upgrade_verify_tool() (
    local tool_name="${1:-}"
    shift 1 2>/dev/null || true

    local version=""
    local build_from_source=false
    local dry_run=false
    local structured=false installed_only=false

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --version|-V) [[ $# -ge 2 ]] || return 4; version="$2"; shift 2 ;;
            --build-from-source) build_from_source=true; shift ;;
            --dry-run) dry_run=true; shift ;;
            --json) structured=true; shift ;;
            --installed-only) installed_only=true; shift ;;
            *) shift ;;
        esac
    done

    if [[ -z "$tool_name" ]]; then
        log_error "Tool name required"
        return 4
    fi

    log_info "Verifying upgrade command for $tool_name..."

    local binary_name
    binary_name=$(_upgrade_tool_binary_name "$tool_name")
    local built=false build_planned=false output="" exit_code=null latest_version="" platform source_go_tags=null bash_source=null go_source=null bun_source=null
    platform="$(uname -s | tr '[:upper:]' '[:lower:]')/$(uname -m)"

    # Both public output modes report the same attempt. A check that never
    # started has no updater exit code, including planned and failed builds.
    _upgrade_result() {
        local verdict="$1" error="${2:-}"
        $structured || return 0
        # Stream family/linker evidence alongside updater output instead of
        # exceeding a single argv limit for a complete source receipt.
        { printf '%s\n' "$go_source" "$bun_source"; printf '%s' "$output"; } | jq -Rsc --arg tool "$tool_name" --arg binary "$binary_name" \
            --arg platform "$platform" --arg status "$verdict" --arg error "$error" \
            --arg expected "${version#v}" --arg latest "$latest_version" \
            --argjson dry_run "$dry_run" --argjson built "$built" \
            --argjson plan "$build_planned" --argjson code "$exit_code" --argjson go_tags "$source_go_tags" --argjson bash_source "$bash_source" '
            index("\n") as $boundary | . as $payload |
            ($payload[:$boundary] | fromjson) as $go_source | $payload[$boundary+1:] |
            index("\n") as $boundary | . as $payload |
            ($payload[:$boundary] | fromjson) as $bun_source | $payload[$boundary+1:] |
            {tool:$tool, binary:$binary, platform:$platform, status:$status,
             dry_run:$dry_run, built_from_source:$built, build_planned:$plan,
             found_asset:($status == "passed"), exit_code:$code,
             expected_version:(if $expected == "" then null else $expected end),
             latest_version:(if $latest == "" then null else $latest end), output:.}
             + (if $built and $go_tags != null then {go_tags:$go_tags} else {} end)
             + (if $built and $bash_source != null then {bash_source:$bash_source} else {} end)
             + (if $built and $go_source != null then {go_source:$go_source} else {} end)
             + (if $built and $bun_source != null then {bun_source:$bun_source} else {} end)
             + (if $error == "" then {} else {error:$error} end)'
    }

    # Find the tool binary
    local bin_path=""

    # Check if installed in PATH
    if command -v "$binary_name" &>/dev/null; then
        bin_path=$(command -v "$binary_name")
        log_debug "Found $binary_name at: $bin_path"
    elif [[ "$binary_name" != "$tool_name" ]] && command -v "$tool_name" &>/dev/null; then
        bin_path=$(command -v "$tool_name")
        log_debug "Found $tool_name at: $bin_path"
    fi

    # The module's no-argument JSON inventory only inspects installed tools.
    if $installed_only && [[ -z "$bin_path" ]]; then
        _upgrade_result error "Tool not found in PATH"
        return 1
    fi

    # Track if we built from source (for cleanup)
    local built_tmpdir=""

    # Build from source if requested or not found
    if $build_from_source || [[ -z "$bin_path" ]]; then
        local repo_dir
        repo_dir=$(_upgrade_find_repo_dir "$tool_name")

        if [[ -z "$repo_dir" || ! -d "$repo_dir" ]]; then
            log_error "Repository not found for $tool_name"
            _upgrade_result error "Repository not found for $tool_name"
            return 1
        fi

        if $dry_run; then
            # A dry run reports the build; it does not compile anything.
            log_info "[DRY RUN] Would build $binary_name from source in $repo_dir"
            build_planned=true
            bin_path="<$binary_name built from $repo_dir>"
        else
            log_info "Building $binary_name from source for $tool_name..."
            local build_status=0 build_result
            build_result=$(_upgrade_build_tool "$tool_name" "$repo_dir" "$binary_name" --report) || build_status=$?
            if ((build_status == 0)); then
                bin_path=$(jq -er .path <<< "$build_result") &&
                    bash_source=$(jq -c .bash_source <<< "$build_result") &&
                    go_source=$(jq -c .go_source <<< "$build_result") &&
                    bun_source=$(jq -c .bun_source <<< "$build_result") || build_status=6
            fi

            if [[ "$build_status" != 0 || -z "$bin_path" || ! -f "$bin_path" ||
                  ! -x "$bin_path" || -L "$bin_path" ]]; then
                log_error "Failed to build $binary_name for $tool_name"
                if ((build_status == 5 || build_status == 124 || (build_status >= 129 && build_status <= 255))); then
                    _upgrade_result interrupted "Source build interrupted"
                    return 5
                fi
                _upgrade_result failed "Failed to build $binary_name for $tool_name"
                return 1
            fi

            # Track the tmpdir for cleanup (bin_path is like /tmp/xxx/tool)
            built_tmpdir=$(dirname "$bin_path")
            built=true
            # Retain the selection admitted by the build before the updater
            # runs or its private directory is removed. A recipe reread here
            # could describe tags different from those actually compiled.
            if [[ -e "$built_tmpdir/.build/go-tags.json" || -L "$built_tmpdir/.build/go-tags.json" ]]; then
                if [[ ! -f "$built_tmpdir/.build/go-tags.json" || -L "$built_tmpdir/.build/go-tags.json" ]] ||
                   ! source_go_tags=$(jq -cse 'select(length == 1) | .[0] |
                       select(type == "array" and length <= 64 and length == (unique | length) and
                           all(.[]; type == "string" and length > 0 and length <= 128 and
                               test("\\A[A-Za-z0-9_][A-Za-z0-9_.]*\\z")))' "$built_tmpdir/.build/go-tags.json"); then
                    source_go_tags=null
                    _upgrade_result error 'Invalid Go build selection evidence'
                    return 4
                fi
            fi
        fi
    fi

    if [[ -z "$bin_path" ]]; then
        log_error "$binary_name not found in PATH and --build-from-source not specified"
        _upgrade_result error "$binary_name not found"
        return 1
    fi

    local check_args_output
    if ! check_args_output=$(_upgrade_check_args "$tool_name"); then
        log_error "Invalid upgrade_check_args configuration for $tool_name"
        [[ -n "$built_tmpdir" ]] && rm -rf "$built_tmpdir"
        _upgrade_result error "Invalid upgrade_check_args configuration"
        return 4
    fi

    local -a check_args=()
    mapfile -t check_args <<< "$check_args_output"

    local check_command
    printf -v check_command '%q ' "$bin_path" "${check_args[@]}"
    check_command=${check_command% }

    # Run upgrade check
    log_info "Running upgrade check..."
    if $dry_run; then
        log_info "[DRY RUN] Would run: $check_command"
        [[ -n "$built_tmpdir" ]] && rm -rf "$built_tmpdir"
        _upgrade_result planned
        return $?
    fi

    exit_code=0
    local -a command=("$bin_path" "${check_args[@]}")
    if [[ "$bash_source" != null ]]; then
        # Resolve sibling commands as they would be resolved after installing
        # this family. Only the updater receives this private PATH.
        command=(env -u BASH_ENV -u ENV "PATH=$built_tmpdir:$PATH" "$BASH" --noprofile --norc -p -- "$bin_path" "${check_args[@]}")
    elif [[ "$go_source" != null ]]; then
        command=(env "PATH=$built_tmpdir:$PATH" "${command[@]}")
    elif [[ "$bun_source" != null ]]; then
        command=(env -u NODE_OPTIONS -u BUN_OPTIONS "PATH=$built_tmpdir:$PATH" "${command[@]}")
    fi
    output=$(run_with_timeout "$UPGRADE_VERIFY_TIMEOUT" "${command[@]}" 2>&1) || exit_code=$?
    latest_version=$(_upgrade_extract_latest_version "$output")

    if _upgrade_command_cancelled "$exit_code"; then
        log_error "Upgrade check interrupted for $tool_name (exit $exit_code)"
        [[ -z "$built_tmpdir" ]] || rm -rf "$built_tmpdir"
        _upgrade_result interrupted "Upgrade check interrupted"
        return 5
    fi

    # Informational output can precede a failed request or a timeout. Check the
    # actual process result before announcing an update or accepting its version.
    if ! _upgrade_check_succeeded "$exit_code" "$output"; then
        log_error "Upgrade verification FAILED for $tool_name"
        log_error "Exit code: $exit_code"
        log_error "Output: $output"
        [[ -n "$built_tmpdir" ]] && rm -rf "$built_tmpdir"
        _upgrade_result failed
        return 1
    fi

    local current_version=""

    # Check for common success patterns
    # Here-strings keep `grep -q` from SIGPIPE-ing a writer of large output,
    # which pipefail would turn into a missed match.
    if grep -qi "found.*asset\|download.*available\|update.*available" <<< "$output"; then
        log_ok "$tool_name update check: Found update"
    elif grep -qi "up.to.date\|no update\|already.*latest" <<< "$output"; then
        log_ok "$tool_name update check: Up to date"
    else
        log_ok "$tool_name update check: Completed successfully"
    fi

    # Extract versions if present (using portable grep -oE)
    current_version=$(echo "$output" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)

    if [[ -n "$current_version" ]]; then
        log_debug "Current version: $current_version"
    fi
    if [[ -n "$latest_version" ]]; then
        log_debug "Latest version: $latest_version"
    fi

    if [[ -n "$version" ]]; then
        local expected_version="${version#v}"
        if [[ "$latest_version" != "$expected_version" ]]; then
            log_error "$tool_name update check did not resolve the released version"
            log_error "Expected latest version: $expected_version"
            log_error "Observed latest version: ${latest_version:-<none>}"
            [[ -n "$built_tmpdir" ]] && rm -rf "$built_tmpdir"
            _upgrade_result failed
            return 1
        fi
        log_ok "$tool_name update check resolved exact version $expected_version"
    fi

    # Build result
    # Preserve the reported uname platform; normalize the human-facing label.
    local display_platform="$platform"
    case "$platform" in
        linux/x86_64) display_platform="linux/amd64" ;;
        linux/aarch64) display_platform="linux/arm64" ;;
        darwin/x86_64) display_platform="darwin/amd64" ;;
    esac

    # Cleanup built binary tmpdir
    [[ -n "$built_tmpdir" ]] && rm -rf "$built_tmpdir"

    log_ok "Upgrade verification PASSED for $tool_name on $display_platform"
    _upgrade_result passed
)

# Verify upgrade command for all tools
# Args: [--version <ver>] [--build-from-source] [--dry-run]
upgrade_verify_all() (
    local build_from_source=false
    local dry_run=false
    local version=""
    local structured=false

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --version|-V)
                [[ $# -ge 2 ]] || return 4
                version="$2"; shift 2 ;;
            --build-from-source) build_from_source=true; shift ;;
            --dry-run) dry_run=true; shift ;;
            --json) structured=true; shift ;;
            *) shift ;;
        esac
    done

    local -a args=()
    [[ -z "$version" ]] || args+=(--version "$version")
    $build_from_source && args+=(--build-from-source)
    $dry_run && args+=(--dry-run)

    local repos_dir="${ACT_REPOS_DIR:-${DSR_CONFIG_DIR:-$HOME/.config/dsr}/repos.d}"
    local -a results=()
    local passed=0 failed=0 skipped=0
    local row verify_status interrupted=false
    _upgrade_all_report() {
        $structured || return 0
        printf '%s\n' ${results[@]+"${results[@]}"} |
            jq -sc --argjson dry "$dry_run" --arg error "${1:-}" '
                {mode:"all", dry_run:$dry, tools:., summary:{
                    passed:map(select(.status == "passed"))|length,
                    planned:map(select(.status == "planned"))|length,
                    failed:map(select(.status == "failed" or .status == "error"))|length,
                    interrupted:map(select(.status == "interrupted"))|length,
                    skipped:map(select(.status == "skipped"))|length
                }} + (if $error == "" then {} else {error:$error} end)'
    }

    if [[ ! -d "$repos_dir" ]]; then
        log_error "repos.d directory not found: $repos_dir"
        _upgrade_all_report "repos.d directory not found: $repos_dir"
        return 4
    fi

    log_info "Verifying upgrade commands for all tools..."

    local config_file tool_name
    for config_file in "$repos_dir"/*.yaml; do
        [[ -f "$config_file" ]] || continue
        [[ "$(basename "$config_file")" == _* ]] && continue

        tool_name=$(basename "$config_file" .yaml)

        # Explicit selection does not depend on an installed executable. The
        # single-tool verifier builds a missing binary or honors a requested
        # source build, then validates the configured command and its result.
        local has_upgrade=false
        local binary_name bin_path=""
        if $build_from_source || _upgrade_has_explicit_check_args "$tool_name"; then
            has_upgrade=true
        else
            binary_name=$(_upgrade_tool_binary_name "$tool_name")
            bin_path=$(command -v "$binary_name" 2>/dev/null || true)
            if [[ -z "$bin_path" && "$binary_name" != "$tool_name" ]]; then
                bin_path=$(command -v "$tool_name" 2>/dev/null || true)
            fi
            # Capture --help before searching it: `--help | grep -q` lets a
            # long help text SIGPIPE the tool and pipefail hides the match.
            if [[ -n "$bin_path" ]]; then
                local help_output help_status=0
                help_output=$(run_with_timeout "$UPGRADE_VERIFY_TIMEOUT" "$bin_path" --help 2>&1) || help_status=$?
                verify_status=0
                if _upgrade_command_cancelled "$help_status"; then
                    verify_status=5
                    interrupted=true
                elif [[ "$help_status" == 124 || "$help_status" == 137 ]]; then
                    verify_status=1
                fi
                if ((verify_status != 0)); then
                    log_error "Upgrade capability discovery stopped for $tool_name (exit $help_status)"
                    if $structured; then
                        row=$(printf '%s' "$help_output" | jq -Rsc --arg tool "$tool_name" \
                            --argjson probe "$help_status" --argjson code "$verify_status" '
                            {tool:$tool, phase:"discovery", exit_code:null, discovery_exit_code:$probe,
                             verification_exit_code:$code, output:.,
                             status:(if $code == 5 then "interrupted" else "error" end)}') || return "$verify_status"
                        results+=("$row")
                    fi
                    $interrupted && break
                    ((failed++))
                    continue
                fi
                # Some CLIs print complete help with an ordinary nonzero exit.
                grep -q "upgrade" <<< "$help_output" && has_upgrade=true
            fi
        fi

        if ! $has_upgrade; then
            log_debug "Skipping $tool_name: no update-check command"
            ((skipped++))
            if $structured; then
                row=$(jq -nc --arg tool "$tool_name" '{tool:$tool, status:"skipped", reason:"no update-check command"}') || return 1
                results+=("$row")
            fi
            continue
        fi

        verify_status=0
        if $structured; then
            row=$(upgrade_verify_tool "$tool_name" --json ${args[@]+"${args[@]}"}) || verify_status=$?
            if ! row=$(jq -ces --arg tool "$tool_name" --argjson code "$verify_status" '
                select(length == 1) | .[0] | select(type == "object" and .tool == $tool) |
                .verification_exit_code = $code |
                if $code == 5 then .status = "interrupted" else . end' <<< "$row"); then
                # A missing receipt must never count as a passed check. Keep
                # cancellation terminal even if formatting its evidence failed.
                ((verify_status != 0)) || verify_status=1
                row=$(jq -nc --arg tool "$tool_name" --argjson code "$verify_status" '
                    {tool:$tool, status:(if $code == 5 then "interrupted" else "error" end),
                     verification_exit_code:$code, error:"Could not read the verification result"}') || return "$verify_status"
            fi
            results+=("$row")
        else
            upgrade_verify_tool "$tool_name" ${args[@]+"${args[@]}"} || verify_status=$?
        fi
        if [[ "$verify_status" == 0 ]]; then
            ((passed++))
        else
            if [[ "$verify_status" == 5 ]]; then
                log_error "Upgrade verification interrupted; later tools were not started"
                interrupted=true
                break
            fi
            ((failed++))
        fi
    done

    if $interrupted; then
        _upgrade_all_report
        return 5
    fi

    # Summary
    if $dry_run; then
        log_info "Upgrade verification complete: $passed planned, $failed failed, $skipped skipped"
    else
        log_info "Upgrade verification complete: $passed passed, $failed failed, $skipped skipped"
    fi

    if ((passed == 0 && failed == 0)); then
        log_error "No upgrade checks were selected"
        _upgrade_all_report "No upgrade checks were selected"
        return 1
    fi
    _upgrade_all_report || return 1
    [[ $failed -eq 0 ]]
)

# Get upgrade verification results as JSON
upgrade_verify_json() {
    local tool_name="${1:-}"
    shift || true
    if [[ -n "$tool_name" ]]; then
        upgrade_verify_tool "$tool_name" --json "$@"
    else
        # All tools
        echo '{"tools": ['
        local first=true platform config_file
        platform="$(uname -s | tr '[:upper:]' '[:lower:]')/$(uname -m)"
        local repos_dir="${ACT_REPOS_DIR:-${DSR_CONFIG_DIR:-$HOME/.config/dsr}/repos.d}"

        for config_file in "$repos_dir"/*.yaml; do
            [[ -f "$config_file" ]] || continue
            [[ "$(basename "$config_file")" == _* ]] && continue

            tool_name=$(basename "$config_file" .yaml)
            $first || echo ","
            first=false

            upgrade_verify_tool "$tool_name" --json --installed-only 2>/dev/null || true
        done

        echo '], "platform": "'"$platform"'"}'
    fi
}

# ============================================================================
# Internal Helpers
# ============================================================================

# These are the cancellation signals trapped by the shared command supervisor.
# A per-tool timeout (124, or 137 after escalation) is a failed check.
_upgrade_command_cancelled() {
    case "$1" in 129|130|141|143) return 0 ;; *) return 1 ;; esac
}

# Both output modes use the updater's process result as a prerequisite. Keep
# the established zero-exit generic/no-update behavior, but an explicit asset
# lookup failure must win over any earlier positive informational output.
_upgrade_check_succeeded() {
    local exit_code="$1" output="$2" match_status=0
    [[ "$exit_code" == 0 ]] || return 1
    grep -qi "no suitable release asset\|asset not found\|failed to find" <<< "$output" || match_status=$?
    [[ "$match_status" == 1 ]]
}

# Exact release checks consume updater output from many independent CLIs.
# Prefer an explicitly labelled latest version. For an update transition use
# its destination. Conflicting observations at the same priority are ambiguous.
_upgrade_extract_latest_version() {
    LC_ALL=C awk '
        BEGIN {
            core = "[0-9]+[.][0-9]+[.][0-9]+"
            ids = "[0-9A-Za-z-]+([.][0-9A-Za-z-]+)*"
            version = "[vV]?" core "(-" ids ")?([+]" ids ")?"
            # Require a complete token, including prerelease and build metadata.
            token = "^" version "($|[^[:alnum:]_.+-]|[.]([[:space:]]|$))"
            latest = "(^|[^[:alnum:]_])latest([[:space:]_-]+(release|version|tag))*"
            update = "(^|[^[:alnum:]_])((update|upgrade)( is)? available|available (update|upgrade))"
            separator = "\"?([[:space:]]+is)?[[:space:]]*[:=!-]?[[:space:]]*\"?"
        }
        function read_version(text,    value) {
            if (!match(text, token)) return ""
            match(text, "^" version)
            value = substr(text, 1, RLENGTH)
            sub(/^[vV]/, "", value)
            return value
        }
        function record(rank, value) {
            if (!length(value)) return
            if (rank in seen && seen[rank] != value) conflict[rank] = 1
            seen[rank] = value
        }
        {
            clean = $0
            gsub(/\033\[[0-9;]*m/, "", clean)
            line = clean
            while (match(tolower(line), latest separator)) {
                line = substr(line, RSTART + RLENGTH)
                record(2, read_version(line))
            }
            line = clean
            if (match(tolower(line), update separator)) {
                text = substr(line, RSTART + RLENGTH)
                # Examples include "Update available: 1.0.0 -> 2.0.0" and
                # "Update available from v1.0.0 to v2.0.0".
                lower = tolower(text)
                if (match(lower, "^((from[[:space:]]+)?" version ")[[:space:]]*(->|=>|→|[[:space:]]to[[:space:]])[[:space:]]*"))
                    text = substr(text, RSTART + RLENGTH)
                record(1, read_version(text))
            }
        }
        END {
            rank = (2 in seen) ? 2 : 1
            if (rank in seen && !(rank in conflict)) print seen[rank]
        }
    ' <<< "$1"
}

# Print the update-check argv, one argument per line. Arguments are read as a
# YAML string array and passed directly to the binary; they are never evaluated
# as shell source. Repositories without an override retain the established
# `upgrade --check` default.
_upgrade_check_args() {
    local tool_name="$1"
    local repos_dir="${ACT_REPOS_DIR:-${DSR_CONFIG_DIR:-$HOME/.config/dsr}/repos.d}"
    local config_file="$repos_dir/$tool_name.yaml"

    if [[ ! -f "$config_file" ]]; then
        printf '%s\n' upgrade --check
        return 0
    fi

    if ! command -v yq &>/dev/null || ! command -v jq &>/dev/null; then
        log_error "yq and jq are required to read upgrade_check_args"
        return 3
    fi

    local args_json
    if ! args_json=$(yq -o=json -I=0 \
            '.upgrade_check_args // ["upgrade", "--check"]' \
            "$config_file" 2>/dev/null); then
        return 4
    fi

    jq -er '
        if type == "array" and length > 0 and
           all(.[]; type == "string" and length > 0 and
                    (contains("\n") | not) and (contains("\r") | not))
        then .[]
        else error("upgrade_check_args must be a non-empty array of non-empty single-line strings")
        end
    ' <<< "$args_json"
}

# Return success when the repository explicitly declares its update-check
# command. This lets `upgrade verify --all` discover nonstandard verbs such as
# `update --check` without guessing from help text.
_upgrade_has_explicit_check_args() {
    local tool_name="$1"
    local repos_dir="${ACT_REPOS_DIR:-${DSR_CONFIG_DIR:-$HOME/.config/dsr}/repos.d}"
    local config_file="$repos_dir/$tool_name.yaml"

    [[ -f "$config_file" ]] || return 1
    command -v yq &>/dev/null || return 1
    yq -e 'has("upgrade_check_args")' "$config_file" >/dev/null 2>&1
}

# Resolve the executable/Cargo binary name for a DSR config key. Config files
# are often keyed by repo name while the distributed executable is shorter
# (for example, beads_rust -> br).
_upgrade_tool_binary_name() {
    local tool_name="$1"
    local binary_name=""

    if ! declare -F config_get_tool_field &>/dev/null; then
        local script_dir
        script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
        # shellcheck source=SCRIPTDIR/config.sh
        source "$script_dir/config.sh" 2>/dev/null || true
    fi

    if declare -F config_get_tool_field &>/dev/null; then
        binary_name=$(config_get_tool_field "$tool_name" "binary_name" "" 2>/dev/null || echo "")
        if [[ -z "$binary_name" ]]; then
            binary_name=$(config_get_tool_field "$tool_name" "tool_name" "" 2>/dev/null || echo "")
        fi
    fi

    echo "${binary_name:-$tool_name}"
}

# Find repository directory for a tool
_upgrade_find_repo_dir() {
    local tool_name="$1"
    local repos_dir="${ACT_REPOS_DIR:-${DSR_CONFIG_DIR:-$HOME/.config/dsr}/repos.d}"
    local config_file="$repos_dir/$tool_name.yaml"

    if [[ ! -f "$config_file" ]]; then
        # Try standard location
        local default_path="/data/projects/$tool_name"
        if [[ -d "$default_path" ]]; then
            echo "$default_path"
            return 0
        fi
        return 1
    fi

    # Get local_path from config
    local local_path
    if command -v yq &>/dev/null; then
        local_path=$(yq -r '.local_path // ""' "$config_file" 2>/dev/null)
    else
        local_path=$(grep '^local_path:' "$config_file" 2>/dev/null | \
                    sed 's/local_path:\s*//' | tr -d '"' | tr -d "'")
    fi

    if [[ -n "$local_path" && -d "$local_path" ]]; then
        echo "$local_path"
        return 0
    fi

    return 1
}

# Build the selected Bun family with the same entries, lockfile and workspace
# admission used by generated source installers. This checks a local checkout;
# it does not install a compiler, replace an installed tool or attest a release.
_upgrade_build_bun_tool() (
    local configuration="$1" root="$2" tree="$3" binary_name="$4" entry="$5" work="$6" limit="$7"
    local language platform libc='' family names selected output built status=0 index name path digest relative
    local _ISB_CHECKOUT_ROOT="$root" _ISB_INSTALL_TOOLCHAIN=false
    local -a binaries=() entries=() outputs=()
    command -v jq >/dev/null &&
        command -v git >/dev/null && command -v ps >/dev/null || return 3
    [[ "$limit" =~ ^[1-9][0-9]{0,4}$ ]] || return 4
    language=$(jq -er '.language | select(. == "bun" or . == "typescript")' <<< "$configuration") || return 4
    platform=$(_upgrade_host_platform) || return 4
    if [[ "$platform" == linux/* ]] &&
       jq -e '.workspace_binaries_by_target | type == "object"' <<< "$configuration" >/dev/null; then
        # shellcheck source=SCRIPTDIR/toolchain_detect.sh
        source "$_DSR_UPGRADE_VERIFY_DIR/toolchain_detect.sh" || return 3
        libc=$(_tc_bootstrap_linux_libc 2>/dev/null) || status=$?
        if ((status == 5 || status == 124 || status >= 129)); then return 5; fi
        ((status == 0)) || libc=''
    fi
    family=$(_upgrade_source_family "$platform" "$libc" "$binary_name" <<< "$configuration") || return 4
    names=$(jq -er '.[]' <<< "$family") || return 4
    mapfile -t binaries <<< "$names"
    selected=$(_isb_source_entries "$language" "$tree" "$binary_name" "$entry" "${binaries[@]}") || return $?
    mapfile -t entries <<< "$selected"
    [[ "${#entries[@]}" == "${#binaries[@]}" ]] || return 4
    output="$work/.build"
    mkdir "$output" || return 1
    status=0
    built=$(_isb_compile "$language" "$tree" "$output" "$binary_name" "$entry" '' "$limit" "${binaries[@]}") || status=$?
    if ((status != 0)); then
        log_error "Bun source verification build failed; diagnostics: $output"
        local log
        for log in "$output/compiler.log" "$output/bun-project.log" "$output/dependencies.log" "$output/build.log" "$output"/build-*.log; do
            [[ ! -f "$log" || -L "$log" ]] || tail -n 20 "$log" >&2
        done
        return "$status"
    fi
    mapfile -t outputs <<< "$built"
    [[ "${#outputs[@]}" == "${#binaries[@]}" ]] || return 6
    for index in "${!binaries[@]}"; do
        name=${binaries[index]}
        path="$output/bin/$(_isb_binary_name "$name")" || return 4
        [[ "${outputs[index]}" == "$path" && -f "$path" && -s "$path" &&
           -x "$path" && ! -L "$path" ]] || return 6
        # Keep every command at the public verifier's existing cleanup
        # boundary so the updater can resolve its fresh companions by name.
        mv -- "$path" "$work/$name" || return 1
        digest=$(_isb_sha256 "$work/$name") || return 6
        relative=${entries[index]}
        [[ "$tree" == "$root" ]] || relative="${tree#"$root"/}/$relative"
        jq -nc --arg name "$name" --arg entry "$relative" --arg sha "$digest" \
            '{name:$name,entry:$entry,sha256:$sha}' >> "$output/providers.jsonl" || return 1
    done
    jq -nc --arg libc "$libc" --slurpfile entries "$output/providers.jsonl" \
        '{libc:$libc,entries:$entries}'
)

# Read Cargo feature options without evaluating configuration as shell source.
# The installer engine owns feature-name grammar, bounds and uniqueness; this
# local verification caller shares that admission and the strict YAML parser.
# Print one argument per line, with no output when the recipe has no opt-in.
_upgrade_source_cargo_arguments() (
    local tool_name="$1" language="$2" config_file source_dir configuration selection feature
    config_file="${ACT_REPOS_DIR:-${DSR_CONFIG_DIR:-$HOME/.config/dsr}/repos.d}/$tool_name.yaml"
    [[ ! -L "$config_file" ]] || return 4
    [[ -f "$config_file" ]] || return 0
    command -v jq >/dev/null && command -v yq >/dev/null || return 3
    source_dir="${_DSR_UPGRADE_VERIFY_DIR:-}"
    [[ "$source_dir" == /* && -d "$source_dir" && ! -L "$source_dir" ]] || return 3
    if ! declare -F _config_read_single_mapping_json >/dev/null; then
        # shellcheck source=SCRIPTDIR/config.sh
        source "$source_dir/config.sh" || return 3
    fi
    configuration=$(_config_read_single_mapping_json "$config_file") || return $?
    jq -e 'has("source_features") or has("source_no_default_features")' \
        <<< "$configuration" >/dev/null || return 0
    if [[ "$language" != rust ]] || ! jq -e \
            '(has("language") | not) or .language == "rust"' <<< "$configuration" >/dev/null; then
        log_error 'Cargo feature selection is only supported for Rust'
        return 4
    fi
    selection=$(jq -ce '
        {features:(if has("source_features") then .source_features else [] end),
         no_default_features:(if has("source_no_default_features") then .source_no_default_features else false end)} |
        select((.features | type == "array" and all(.[];
            type == "string" and (test("[[:cntrl:]]") | not))) and
            (.no_default_features | type == "boolean"))
    ' <<< "$configuration") || return 4
    if ! declare -F _isb_cargo_features_valid >/dev/null; then
        # shellcheck source=SCRIPTDIR/install_source.sh
        source "$source_dir/install_source.sh" || return 3
    fi
    local -a features=()
    mapfile -t features < <(jq -r '.features[]' <<< "$selection")
    _isb_cargo_features_valid ${features[@]+"${features[@]}"} || return 4
    for feature in ${features[@]+"${features[@]}"}; do
        printf '%s\n' --features "$feature"
    done
    if jq -e '.no_default_features' <<< "$selection" >/dev/null; then
        printf '%s\n' --no-default-features
    fi
    return 0
)

# Admit the same literal linker recipe used by source installation. With an
# observed commit, return the complete HEAD selection for the build receipt;
# local upgrade verification never selects a release tag or claims clean inputs.
_upgrade_go_linker_selection() (
    local configuration="$1" commit="${2:-}" selected values resolved status=0
    local -a flags=()
    selected=$(jq -ce '
        if has("source_go_ldflags") then
            select(.language == "go") | .source_go_ldflags
        else [] end |
        select(type == "array" and length <= 64 and all(.[];
            type == "string" and length > 0 and length <= 1024 and (test("[[:cntrl:]]") | not)))
    ' <<< "$configuration") || {
        status=$?
        if ((status == 124 || status >= 129)); then return "$status"; fi
        return 4
    }
    if [[ "$selected" == '[]' && $# -eq 1 ]]; then printf '[]\n'; return 0; fi
    if ! declare -F _isb_go_ldflags_valid >/dev/null; then
        # shellcheck source=SCRIPTDIR/install_source.sh
        source "$_DSR_UPGRADE_VERIFY_DIR/install_source.sh" || return 3
    fi
    values=$(jq -r '.[]' <<< "$selected") || {
        status=$?
        if ((status == 124 || status >= 129)); then return "$status"; fi
        return 4
    }
    [[ -z "$values" ]] || mapfile -t flags <<< "$values"
    _isb_go_ldflags_valid ${flags[@]+"${flags[@]}"} || return 4
    if (($# == 1)); then printf '%s\n' "$selected"; return 0; fi
    resolved=$(_isb_go_ldflags_resolve HEAD "$commit" ${flags[@]+"${flags[@]}"}) || return $?
    resolved=$(printf '%s' "$resolved" | jq -Rsc 'if . == "" then [] else split("\n") end') || return 4
    jq -nc --arg commit "$commit" --argjson requested "$selected" --argjson resolved "$resolved" '
        {source_ref:"HEAD",source_commit:$commit,go_ldflags:$requested,go_resolved_ldflags:$resolved}'
)

_upgrade_host_platform() {
    local os arch
    os=$(uname -s) && arch=$(uname -m) || return 3
    case "$os" in Linux) os=linux ;; Darwin) os=darwin ;; FreeBSD) os=freebsd ;; *) return 3 ;; esac
    case "$arch" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; i386|i486|i586|i686) arch=386 ;; armv7l) arch=armv7 ;; *) return 3 ;; esac
    dsr_platform_is_supported "$os/$arch" || return 3
    printf '%s/%s\n' "$os" "$arch"
}

# Select the native source family, never a fallback release ABI. Helpers in
# this list share the primary's installed directory and checkout subdirectory.
_upgrade_source_family() {
    jq -ce --arg platform "$1" --arg libc "$2" --arg primary "$3" '
        def name: type == "string" and length <= 255 and test("\\A[A-Za-z0-9][A-Za-z0-9._+-]*\\z") and
            (contains("..") | not) and (ascii_downcase | endswith(".sha256") | not);
        def identity: if $platform | startswith("windows/") then ascii_downcase | sub("\\.exe$"; "") else . end;
        def family: type == "array" and all(.[]; name) and (map(identity) |
            length == (unique | length) and (length == 0 or index($primary | identity) != null));
        def path: type == "string" and test("\\A[A-Za-z0-9_][A-Za-z0-9._+/-]*\\z") and
            (split("/") | all(.[]; . != "" and . != "." and . != ".." and . != ".git"));
        def triples: if type == "array" then . else [.] end;
        . as $c |
        (if has("workspace_binaries") then .workspace_binaries else [] end) as $base |
        (if has("workspace_binaries_by_target") then .workspace_binaries_by_target else {} end) as $overrides |
        select(($primary | name) and ($base | family) and
            ((has("source_subdir") | not) or (.source_subdir | . == "." or path)) and
            ((has("source_entry") | not) or (.source_entry | . == "" or path or (. == "." and $c.language == "go"))) and
            ((has("source_package") | not) or .source_package == "") and
            ((has("source_features") or has("source_no_default_features")) | not) and
            (((has("source_go_tags") or has("source_go_ldflags")) | not) or .language == "go") and
            ($overrides | type == "object" and all(to_entries[];
                (.value | family) and (.key | split("@") as $parts |
                    ($parts[0] | test("\\A[a-z0-9]+/[a-z0-9_]+\\z")) and
                    (($parts|length)==1 or (($parts|length)==2 and
                        ($c.target_triples[$parts[0]] | triples | index($parts[1]) != null))))))) |
        (.target_triples[$platform] // [] | triples) as $triples |
        select($triples | all(.[]; type == "string" and test("\\A[A-Za-z0-9][A-Za-z0-9._-]*\\z"))) |
        (if $platform | startswith("linux/") then
            ([$triples[] | select($libc != "" and (split("-")[-1] | startswith($libc)))][0] // "")
         else ($triples[0] // "") end) as $triple |
        ($overrides[$platform + "@" + $triple] // $overrides[$platform] // $base) |
        if length == 0 then [$primary] else . end'
}

_upgrade_bash_entries() {
    local config names
    config=$(cat) || return 4
    names=$(_upgrade_source_family "$@" <<< "$config") || return 4
    jq -ce --argjson names "$names" --arg primary "$3" '. as $c | $names |
        map(. as $name | ($c.source_subdir // ".") as $dir |
            {name:$name,entry:((if $dir == "." then "" else $dir + "/" end) +
                (if $name == $primary and ($c.source_entry // "") != "" then $c.source_entry else $name end))})' <<< "$config"
}

# Candidate directories are checkout-relative. A primary with no explicit
# source selector may use the module root when its conventional cmd/ is absent.
_upgrade_go_providers() {
    local platform="$1" libc="$2" primary="$3" config="$4" names settings
    names=$(_upgrade_source_family "$platform" "$libc" "$primary" <<< "$config") || return 4
    settings=$(_config_generated_go_packages_json "$primary" selected "$platform" <<< "$config") || return 4
    jq -ce --arg platform "$platform" --arg primary "$primary" --argjson names "$names" --argjson settings "$settings" '
        def below($base; $p): if $base == "." then $p elif $p == "." then $base else $base + "/" + $p end;
        def key: if $platform | startswith("windows/") then sub("\\.exe$"; ""; "i") else . end;
        def identity: key | if $platform | startswith("windows/") then ascii_downcase else . end;
        . as $c | (.source_subdir // ".") as $base |
        [$names[] as $name | ($name | key) as $key | (($name | identity) == ($primary | identity)) as $is_primary |
         ($settings.packages[$key] // (if $is_primary then $settings.main else null end)) as $mapped |
         (if $is_primary and ($c.source_entry // "") != "" then [below($base; $c.source_entry)]
          elif $mapped != null then [($mapped | ltrimstr("./") | if . == "" then "." else . end)]
          else [below($base; "cmd/" + $key)] + (if $is_primary then [$base] else [] end) end) as $paths |
         if all($paths[]; $base == "." or . == $base or startswith($base + "/")) then {name:$name,paths:$paths}
         else error("Go package outside source_subdir") end] as $providers |
        {providers:$providers,settings:$settings}' <<< "$config"
}

_upgrade_build_bash_tool() (
    local config="$1" primary="$2" root="$3" tree="$4" entry="$5" work="$6" limit="$7"
    local platform libc='' commit providers names name path digest evidence
    local _ISB_CHECKOUT_ROOT="$root" _ISB_SOURCE_GRAPH
    local -a binaries=()
    platform=$(_upgrade_host_platform) || return 4
    if [[ "$platform" == linux/* ]]; then
        # shellcheck source=SCRIPTDIR/toolchain_detect.sh
        source "$_DSR_UPGRADE_VERIFY_DIR/toolchain_detect.sh" || return 3
        libc=$(_tc_bootstrap_linux_libc 2>/dev/null) || libc=''
    fi
    providers=$(_upgrade_bash_entries "$platform" "$libc" "$primary" <<< "$config") || return 4
    names=$(jq -er '.[].name' <<< "$providers") || return 4
    mapfile -t binaries <<< "$names"
    [[ "$(_isb_git -C "$root" rev-parse --show-toplevel)" == "$root" ]] || return 4
    commit=$(_isb_acquisition_git 4 -C "$root" rev-parse --verify 'HEAD^{commit}') || return $?
    [[ "$commit" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || return 4
    _ISB_SOURCE_GRAPH=$(jq -nc --arg commit "$commit" '[{path:"",source_commit:$commit}]') || return 1
    mkdir "$work/.build" || return 1
    _isb_compile bash "$tree" "$work/.build" "$primary" "$entry" '' "$limit" "${binaries[@]}" >/dev/null || return $?
    evidence=$(jq -ces --argjson providers "$providers" --arg commit "$commit" --arg libc "$libc" '
        select(map({name,entry}) == $providers and
            all(.[]; .mode == "100755" and (.sha256 | test("\\A[0-9a-f]{64}\\z")))) |
        {source_commit:$commit,libc:$libc,entries:.}' "$work/.build/bash-entries.jsonl") || return 4
    for name in "${binaries[@]}"; do
        path="$work/.build/bin/$name"
        digest=$(_isb_sha256 "$path") && [[ -x "$path" ]] || return 6
        jq -e --arg name "$name" --arg hash "$digest" 'any(.entries[]; .name==$name and .sha256==$hash)' \
            <<< "$evidence" >/dev/null || return 6
        mv -- "$path" "$work/$name" || return 1
    done
    printf '%s\n' "$evidence"
)

_upgrade_build_go_family() (
    local config="$1" root="$2" tree="$3" subdir="$4" primary="$5" entry="$6" work="$7" limit="$8"
    shift 8
    local platform libc='' policy names settings selected i dir name output digest relative status=0
    local linker='{}' requested commit='' current resolved joined
    local -a commands=() entries=() linker_options=() flags=()
    if ! declare -F _config_generated_go_packages_json >/dev/null; then
        # shellcheck source=SCRIPTDIR/config.sh
        source "$_DSR_UPGRADE_VERIFY_DIR/config.sh" || return 3
    fi
    config=$(jq -ce '.language = "go"' <<< "$config") || return 4
    platform=$(_upgrade_host_platform) || return 4
    if [[ "$platform" == linux/* ]] && jq -e '.workspace_binaries_by_target | type == "object"' <<< "$config" >/dev/null; then
        # shellcheck source=SCRIPTDIR/toolchain_detect.sh
        source "$_DSR_UPGRADE_VERIFY_DIR/toolchain_detect.sh" || return 3
        libc=$(_tc_bootstrap_linux_libc 2>/dev/null) || status=$?
        if ((status == 5 || status == 124 || status >= 129)); then return 5; fi
        ((status == 0)) || libc=''
    fi
    policy=$(_upgrade_go_providers "$platform" "$libc" "$primary" "$config") || return $?
    names=$(jq -er '.providers[].name' <<< "$policy") || return 4
    settings=$(jq -ce '.settings' <<< "$policy") || return 4
    mapfile -t commands <<< "$names"
    selected=$(_isb_source_entries go "$tree" "$primary" "$entry" --go-packages "$settings" "$subdir" "${commands[@]}") || return $?
    mapfile -t entries <<< "$selected"
    [[ "${#commands[@]}" == "${#entries[@]}" ]] || return 4
    requested=$(_upgrade_go_linker_selection "$config") || return $?
    mkdir "$work/.build" || return 1
    if [[ "$requested" != '[]' ]]; then
        command -v git >/dev/null || return 3
        _isb_run "$limit" "$work/.build/git-root.log" _upgrade_capture_stdout "$work/.build/source-root" \
            _isb_acquisition_git 4 -C "$root" rev-parse --show-toplevel || return $?
        current=$(cat "$work/.build/source-root") || return 4
        [[ "$current" == "$root" ]] || return 4
        _isb_run "$limit" "$work/.build/git-head-before.log" _upgrade_capture_stdout "$work/.build/source-head-before" \
            _isb_acquisition_git 4 -C "$root" rev-parse --verify 'HEAD^{commit}' || return $?
        commit=$(cat "$work/.build/source-head-before") || return 4
        linker=$(_upgrade_go_linker_selection "$config" "$commit") || return $?
        resolved=$(jq -er '.go_resolved_ldflags[]' <<< "$linker") || return 4
        mapfile -t flags <<< "$resolved"
        joined=$(IFS=' '; printf '%s' "${flags[*]}") || return 4
        linker_options=(-ldflags "$joined")
    fi
    # Check the entire family before compiling. Each go list must name one
    # executable package under the same module/workspace and build tags.
    for i in "${!commands[@]}"; do
        dir=${entries[i]}
        _isb_run "$limit" "$work/.build/list-$i.log" _upgrade_capture_stdout \
            "$work/.build/package-$i" _isb_in_dir "$tree" go list "$@" -f '{{.Name}}' "./$dir/" || return $?
        [[ "$(cat "$work/.build/package-$i")" == main ]] || { log_error "Go package is not executable: $dir"; return 6; }
    done
    for i in "${!commands[@]}"; do
        name=${commands[i]}
        dir=${entries[i]}
        output="$work/$name"
        _isb_run "$limit" "$work/.build/compile-$i.log" _isb_in_dir "$tree" go build "$@" \
            ${linker_options[@]+"${linker_options[@]}"} -o "$output" "./$dir/" || return $?
        [[ -f "$output" && ! -L "$output" && -s "$output" && -x "$output" ]] || return 6
        digest=$(_isb_sha256 "$output") || return 6
        relative="$dir"
        if [[ "$subdir" != . ]]; then
            relative="$subdir"
            [[ "$dir" == . ]] || relative+="/$dir"
        fi
        jq -nc --arg name "$name" --arg entry "$relative" --arg sha "$digest" \
            '{name:$name,entry:$entry,sha256:$sha}' >> "$work/.build/providers.jsonl" || return 1
    done
    if [[ -n "$commit" ]]; then
        _isb_run "$limit" "$work/.build/git-head-after.log" _upgrade_capture_stdout "$work/.build/source-head-after" \
            _isb_acquisition_git 4 -C "$root" rev-parse --verify 'HEAD^{commit}' || return $?
        current=$(cat "$work/.build/source-head-after") || return 4
        [[ "$current" == "$commit" ]] || { log_error 'Go source HEAD changed during the verification build'; return 4; }
    fi
    printf '%s\n' "$linker" | jq -c --arg libc "$libc" --slurpfile entries "$work/.build/providers.jsonl" \
        '{libc:$libc,entries:$entries} + .'
)

# Build the configured primary updater from a local checkout. Share installer
# recipe/path admission and command supervision, but retain local verification
# semantics: Go/Rust inputs need not be committed or have a pre-existing lock.
# This is not a pinned-source build receipt or a release artifact attestation.
_upgrade_build_tool() (
    # Compilers and build scripts must discover the selected local checkout,
    # not a repository selected by the caller (for example, a Git hook). Go
    # otherwise stamps this binary with the caller's HEAD and may refresh its
    # index. Match source installation's scoped Git isolation while retaining
    # ordinary user credential and global configuration for dependencies.
    unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE
    unset GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
    unset GIT_CONFIG GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT
    unset GIT_IMPLICIT_WORK_TREE GIT_PREFIX GIT_SHALLOW_FILE GIT_GRAFT_FILE
    unset GIT_NAMESPACE GIT_REPLACE_REF_BASE GIT_TEMPLATE_DIR
    local tool_name="$1"
    local repo_dir="$2"
    local binary_name="${3:-$tool_name}"
    local source_dir configuration='{}' selection config_file root tree subdir entry package language
    local cargo_arguments limit="${DSR_BUILD_TIMEOUT:-3600}" status=0 log_file selected go_tags_json go_tags_text go_tag_list
    local bash_evidence=null go_evidence=null bun_evidence=null
    local -a cargo_options=() go_tags=() go_options=()
    command -v jq >/dev/null && command -v ps >/dev/null || return 3
    [[ "$limit" =~ ^[1-9][0-9]{0,4}$ ]] || return 4
    source_dir="${_DSR_UPGRADE_VERIFY_DIR:-}"
    [[ "$source_dir" == /* && -d "$source_dir" && ! -L "$source_dir" ]] || return 3
    # shellcheck source=SCRIPTDIR/install_source.sh
    source "$source_dir/install_source.sh" || return 3
    _isb_name "$tool_name" && _isb_name "$binary_name" || return 4
    config_file="${ACT_REPOS_DIR:-${DSR_CONFIG_DIR:-$HOME/.config/dsr}/repos.d}/$tool_name.yaml"
    [[ ! -L "$config_file" ]] || return 4
    if [[ -e "$config_file" ]]; then
        [[ -f "$config_file" ]] || return 4
        command -v yq >/dev/null || return 3
        if ! declare -F _config_read_single_mapping_json >/dev/null; then
            # shellcheck source=SCRIPTDIR/config.sh
            source "$source_dir/config.sh" || return 3
        fi
        configuration=$(_config_read_single_mapping_json "$config_file") || return $?
    fi
    selection=$(jq -ce '
        {language:(if has("language") then .language else "" end),
         subdir:(if has("source_subdir") then .source_subdir else "." end),
         entry:(if has("source_entry") then .source_entry else "" end),
         package:(if has("source_package") then .source_package else "" end)} |
        select((.language | type == "string") and
               (.subdir | type == "string" and length > 0) and
               (.entry | type == "string") and (.package | type == "string"))
    ' <<< "$configuration") || return 4
    language=$(jq -r .language <<< "$selection") || return 4
    subdir=$(jq -r .subdir <<< "$selection") || return 4
    entry=$(jq -r .entry <<< "$selection") || return 4
    package=$(jq -r .package <<< "$selection") || return 4
    root=$(cd "$repo_dir" && pwd -P) || return 4
    _isb_path_in_tree "$root" "$subdir" || return 4
    tree="$root"
    [[ "$subdir" == . ]] || tree+="/$subdir"
    [[ -d "$tree" ]] || return 4
    [[ -z "$entry" ]] || _isb_relative_path "$entry" || return 4
    [[ -z "$package" ]] || _isb_name "$package" || return 4
    # Go searches parents for a workspace even when the current directory
    # has its own module. Limit both searches to this configured local_path.
    local cursor="$tree" go_work="" go_mod=""
    if [[ -z "$language" || "$language" == go ]]; then
        while :; do
            if [[ -z "$go_work" && ( -e "$cursor/go.work" || -L "$cursor/go.work" ) ]]; then
                go_work="$cursor/go.work"
            fi
            if [[ -z "$go_mod" && ( -e "$cursor/go.mod" || -L "$cursor/go.mod" ) ]]; then
                go_mod="$cursor/go.mod"
            fi
            [[ "$cursor" != "$root" && "$cursor" != / ]] || break
            cursor="${cursor%/*}"
            [[ -n "$cursor" ]] || cursor=/
        done
    fi
    if [[ -z "$language" ]]; then
        if [[ -f "$tree/go.mod" ]]; then language=go
        elif [[ -f "$tree/Cargo.toml" ]]; then language=rust
        elif [[ -n "$go_work" || -n "$go_mod" ]]; then language=go
        fi
    fi
    case "$language" in bash|go|rust|bun|typescript) ;; *) return 4 ;; esac
    [[ "$language" != rust || -z "$entry" ]] || return 4
    [[ "$language" == rust || -z "$package" ]] || return 4
    cargo_arguments=$(_upgrade_source_cargo_arguments "$tool_name" "$language") || return $?
    [[ -z "$cargo_arguments" ]] || mapfile -t cargo_options <<< "$cargo_arguments"
    go_tags_json=$(jq -ce --arg language "$language" '
        if has("source_go_tags") and (.language != "go" or $language != "go")
        then error("Go build tags require an explicit Go language") else . end |
        (if has("source_go_tags") then .source_go_tags else [] end) |
        select(type == "array" and all(.[]; type == "string" and length > 0 and (test("[[:cntrl:]]") | not)))
    ' <<< "$configuration") || {
        status=$?
        if ((status == 124 || status >= 129)); then return "$status"; fi
        return 4
    }
    # A process substitution hides its producer's status. Capture the complete
    # selection before constructing argv so interrupted jq output cannot build
    # fewer tags than the receipt records. Nonempty names were admitted above;
    # command substitution may safely remove their trailing line delimiters.
    go_tags_text=$(jq -r '.[]' <<< "$go_tags_json") || {
        status=$?
        if ((status == 124 || status >= 129)); then return "$status"; fi
        return 4
    }
    [[ -z "$go_tags_text" ]] || mapfile -t go_tags <<< "$go_tags_text"
    _isb_go_tags_valid ${go_tags[@]+"${go_tags[@]}"} || return 4
    if ((${#go_tags[@]})); then
        go_tag_list=$(IFS=,; printf '%s' "${go_tags[*]}") || return 4
        go_options=(-tags "$go_tag_list")
    fi
    _upgrade_go_linker_selection "$configuration" >/dev/null || return $?
    local tmpdir
    umask 077
    tmpdir=$(mktemp -d) || return 1
    tmpdir=$(cd "$tmpdir" && pwd -P) || return 1
    local bin_path="$tmpdir/$binary_name"
    # Compiler stdout is protocol data. Keep warnings/download diagnostics on
    # stderr in the watchdog log instead of mixing them into names or JSON.
    _upgrade_capture_stdout() {
        local destination="$1"
        shift
        "$@" > "$destination"
    }

    if [[ "$language" == bash ]]; then
        bash_evidence=$(_upgrade_build_bash_tool "$configuration" "$binary_name" "$root" "$tree" "$entry" "$tmpdir" "$limit") || return $?
    elif [[ "$language" == bun || "$language" == typescript ]]; then
        log_debug "Building Bun/TypeScript project..."
        bun_evidence=$(_upgrade_build_bun_tool "$configuration" "$root" "$tree" "$binary_name" "$entry" "$tmpdir" "$limit") || return $?
    elif [[ "$language" == go ]]; then
        command -v go >/dev/null || return 3
        if [[ -z "$go_work" && -z "$go_mod" ]]; then
            log_error "No Go workspace or module within the configured checkout: $tree"
            return 4
        fi
        local metadata
        for metadata in "$go_work" "$go_mod"; do
            [[ -z "$metadata" || ( -f "$metadata" && ! -L "$metadata" ) ]] || {
                log_error "Go source metadata must be a regular file: $metadata"
                return 4
            }
        done
        # Run the local updater for this host. Caller build flags (including
        # -overlay and -modfile), cross targets and external workfiles can
        # otherwise change the program being verified.
        export GOENV=off GOWORK="${go_work:-off}" GOFLAGS='' GO111MODULE=on
        export GOTOOLCHAIN=local GOOS='' GOARCH=''
        go_evidence=$(_upgrade_build_go_family "$configuration" "$root" "$tree" "$subdir" "$binary_name" \
            "$entry" "$tmpdir" "$limit" ${go_options[@]+"${go_options[@]}"}) || status=$?
        if ((status == 0)); then
            (set -C; printf '%s\n' "$go_tags_json" > "$tmpdir/.build/go-tags.json") || status=$?
        fi
    else
        command -v cargo >/dev/null || return 3
        [[ -f "$tree/Cargo.toml" && ! -L "$tree/Cargo.toml" ]] || return 4
        mkdir "$tmpdir/.build" || return 1
        local -a build_args=(build --release --message-format=json-render-diagnostics
            --manifest-path "$tree/Cargo.toml" --target-dir "$tmpdir/.build/target" --bin "$binary_name")
        [[ -z "$package" ]] || build_args+=(--package "$package")
        build_args+=(${cargo_options[@]+"${cargo_options[@]}"})
        log_debug "Building Rust project..."
        log_file="$tmpdir/.build/compile.log"
        _isb_run "$limit" "$log_file" _upgrade_capture_stdout "$tmpdir/.build/artifacts.jsonl" \
            _isb_in_dir "$tree" cargo "${build_args[@]}" || status=$?
        if ((status == 0)); then
            # Cargo's actual artifact record owns the output path, including
            # .cargo/config.toml build.target and Windows executable suffixes.
            # Never execute a guessed or stale shared target/release binary.
            selected=$(jq -erRs --arg name "$binary_name" '
                [split("\n")[] | fromjson?] as $messages |
                [$messages[] | select(.reason == "compiler-artifact" and
                    .target.name == $name and (.target.kind | index("bin") != null))] as $binaries |
                select(($binaries | length) == 1 and
                    ([$messages[] | select(.reason == "build-finished")] | length == 1) and
                    any($messages[]; .reason == "build-finished" and .success == true)) |
                $binaries[0].executable | select(type == "string" and length > 0 and
                    (test("[[:cntrl:]]") | not))
            ' "$tmpdir/.build/artifacts.jsonl") || {
                status=$?
                # jq uses 5 for an empty/invalid artifact selection, not the
                # watchdog interruption code. Preserve actual signal statuses.
                if ((status != 124 && status < 129)); then status=6; fi
            }
            if ((status == 0)); then
                [[ "$selected" == "$tmpdir/.build/target/"* && -f "$selected" &&
                   -s "$selected" && -x "$selected" && ! -L "$selected" ]] &&
                    _isb_path_in_tree "$tmpdir/.build/target" "${selected#"$tmpdir/.build/target/"}" || status=6
            fi
            if ((status == 0)); then
                cp -p -- "$selected" "$bin_path" || status=$?
            fi
        fi
    fi

    if ((status == 0)) && [[ -f "$bin_path" && -s "$bin_path" && -x "$bin_path" && ! -L "$bin_path" ]]; then
        if [[ "${4:-}" == --report ]]; then
            printf '%s\n' "$go_evidence" "$bun_evidence" | jq -cs --arg path "$bin_path" --argjson bash_source "$bash_evidence" \
                '{path:$path,bash_source:$bash_source,go_source:.[0],bun_source:.[1]}' || return 1
        else
            printf '%s\n' "$bin_path"
        fi
        return 0
    fi

    log_error "Source verification build failed; diagnostics: $tmpdir"
    if ((status == 5 || status == 124 || (status >= 129 && status <= 255))); then return 5; fi
    return 6
)

# Export functions
if [[ "${_DSR_CLI_PRIVATE_FUNCTIONS:-}" != true ]]; then  # private inside the dsr CLI (see dsr)
export -f upgrade_verify_tool upgrade_verify_all upgrade_verify_json
export -f _upgrade_command_cancelled _upgrade_check_succeeded _upgrade_extract_latest_version _upgrade_check_args _upgrade_has_explicit_check_args
export -f _upgrade_tool_binary_name _upgrade_find_repo_dir _upgrade_build_tool _upgrade_source_cargo_arguments _upgrade_go_linker_selection
export -f _upgrade_build_bun_tool
export -f _upgrade_host_platform _upgrade_source_family _upgrade_bash_entries _upgrade_build_bash_tool _upgrade_go_providers _upgrade_build_go_family
fi
