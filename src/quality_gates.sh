#!/usr/bin/env bash
# quality_gates.sh - Pre-release quality gates for dsr
#
# Runs configured quality checks (lint, test, typecheck) before release,
# FAIL-CLOSED with evidence-complete aggregate receipts (frankensim bead
# oxmp): missing/malformed/unreadable configuration and zero derived
# checks are hard failures, never silent successes; dry-run entries are
# Planned/NotExecuted and can never increment passed counts; every
# executed command retains a complete durable log (argv, cwd, env
# subset, exit status, sha256); the aggregate receipt binds the DSR
# version, config hash, ordered checks, log hashes, and before/after
# source + lock snapshots — a tree that moves during the run
# invalidates the aggregate.
#
# Usage:
#   source quality_gates.sh
#   qg_run_checks <tool_name> [--dry-run] [--skip-checks]
#   qg_get_checks <tool_name>  # list configured checks
#
# Check Configuration (in repos.yaml):
#   tools:
#     ntm:
#       checks:
#         - "cargo clippy --all-targets --locked -- -D warnings"
#         - "cargo test --locked"
#         - "cargo fmt --check"
#       required_checks:              # still run when --skip-checks is requested
#         - "bash scripts/release-gates.sh"
#
# Exit codes (qg_run_checks):
#   0 - every configured check EXECUTED and passed
#   1 - one or more checks failed, or the source moved during the run
#   2 - dry run: checks planned, none executed (never a pass)
#   4 - configuration failure (missing/malformed/unreadable/zero checks)
#   5 - check interrupted; remaining checks were not run

set -uo pipefail

# A stalled release gate must not keep an unattended fallback and its build
# lock alive forever. Sourceable consumers use the same owned process-group
# supervisor as the CLI, including its portable Bash timer on macOS.
if ! declare -F run_with_timeout >/dev/null; then
    # shellcheck source=src/guardrails.sh
    source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/guardrails.sh" || { return 3 2>/dev/null || exit 3; }
fi

# Colors for output
if [[ -z "${NO_COLOR:-}" && -t 2 ]]; then
    _QG_GREEN=$'\033[0;32m'
    _QG_RED=$'\033[0;31m'
    _QG_YELLOW=$'\033[0;33m'
    _QG_BLUE=$'\033[0;34m'
    _QG_GRAY=$'\033[0;90m'
    _QG_NC=$'\033[0m'
else
    _QG_GREEN='' _QG_RED='' _QG_YELLOW='' _QG_BLUE='' _QG_GRAY='' _QG_NC=''
fi

_qg_log_info()  { echo "${_QG_BLUE}[quality]${_QG_NC} $*" >&2; }
_qg_log_ok()    { echo "${_QG_GREEN}[quality]${_QG_NC} $*" >&2; }
_qg_log_warn()  { echo "${_QG_YELLOW}[quality]${_QG_NC} $*" >&2; }
_qg_log_error() { echo "${_QG_RED}[quality]${_QG_NC} $*" >&2; }

_qg_timeout_seconds() {
    local seconds="${1-${DSR_QUALITY_TIMEOUT-3600}}"
    if [[ ! "$seconds" =~ ^[1-9][0-9]{0,4}$ ]] || ((seconds > 86400)); then
        _qg_log_error "Quality check timeout must be an integer from 1 to 86400 seconds"
        return 4
    fi
    printf '%s\n' "$seconds"
}

# Portable sha256 of a file; "-" hashes stdin.
_qg_sha256() {
    if command -v sha256sum &>/dev/null; then
        sha256sum "$1" 2>/dev/null | awk '{print $1}'
    else
        shasum -a 256 "$1" 2>/dev/null | awk '{print $1}'
    fi
}

# The registry can live outside the checked source tree. Bind its bytes before
# reading any check inventory, rather than attributing executed commands to
# whichever registry happens to exist after they finish.
_qg_registry_snapshot() {
    local path="$1" digest
    if [[ ! -e "$path" && ! -L "$path" ]]; then
        printf '%s\n' absent
        return 0
    fi
    [[ -f "$path" && -r "$path" ]] || return 4
    digest=$(_qg_sha256 "$path") || return 4
    [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || return 4
    printf '%s\n' "$digest"
}

_qg_now_ms() {
    if declare -f _get_monotonic_ms &>/dev/null; then
        _get_monotonic_ms
        return
    fi
    # This module is also sourced independently of logging.sh.
    if command -v python3 &>/dev/null; then
        python3 -c 'import time; print(time.monotonic_ns() // 1000000)'
    elif command -v perl &>/dev/null; then
        perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e \
            'printf "%.0f\n", clock_gettime(CLOCK_MONOTONIC) * 1000'
    elif [[ -r /proc/uptime ]]; then
        awk '{printf "%.0f\n", $1 * 1000}' /proc/uptime
    else
        _qg_log_error 'No monotonic clock provider available'
        return 4
    fi
}

# Hash one working-tree entry without Git filters or text normalization.
# Gitlinks need their own source inventory: the parent's -dirty marker does
# not change when an already-dirty child is edited again.
_qg_source_entry() {
    local root="$1" path="${2%/}" mode="$3" depth="$4" child child_root
    local target="$root/$path"
    if [[ "$mode" == 160000 ]]; then
        if [[ ! -d "$target" || -L "$target" ]] ||
           ! child=$(CDPATH='' cd -P -- "$target" 2>/dev/null && pwd -P) ||
           [[ "$child" == "$root" || "$child" != "${root%/}/"* ]]; then
            _qg_log_error "Submodule source is unavailable or outside its parent checkout: $target"
            return 4
        fi
        if ! child_root=$(git -C "$child" rev-parse --show-toplevel 2>/dev/null) ||
           ! child_root=$(CDPATH='' cd -P -- "$child_root" 2>/dev/null && pwd -P) ||
           [[ "$child_root" != "$child" ]]; then
            _qg_log_error "Submodule source is not initialized at its own repository root: $target (initialize it before running quality checks)"
            return 4
        fi
        printf 'submodule\0%s\0' "$child"
        _qg_source_snapshot "$child" "$((depth + 1))" || return 4
    elif [[ -L "$target" ]]; then
        printf 'link\0'
        readlink "$target" || return 4
    elif [[ -f "$target" ]]; then
        if [[ -x "$target" ]]; then printf 'executable\0'; else printf 'file\0'; fi
        _qg_sha256 "$target" || return 4
    elif [[ ! -e "$target" ]]; then
        printf 'missing\0'
    else
        _qg_log_error "Cannot snapshot source entry: $target"
        return 4
    fi
    printf '\0'
}

# Describe every entry of a NUL-separated `git ls-files` listing on stdin, as
# _qg_source_entry would one at a time. Regular files are hashed together: a
# process per file took 8 of the 35 minutes of a gate over 24,654 files.
_qg_source_entries() {
    local root="$1" label="$2" depth="$3" record path mode target i next=0
    local -a records=() paths=() modes=() kinds=() files=() digests=()
    while IFS= read -r -d '' record; do
        path="$record" mode="$label"
        if [[ "$label" == index ]]; then
            [[ "$record" == *$'\t'* ]] || return 4
            path="${record#*$'\t'}"
            mode="${record%% *}"
            [[ "$mode" =~ ^(100644|100755|120000|160000)$ ]] || return 4
        fi
        records+=("$record") paths+=("$path") modes+=("$mode")
        target="$root/${path%/}"
        if [[ "$mode" == 160000 || -L "$target" || ! -f "$target" ]]; then
            kinds+=(other)
        else
            files+=("$target")
            if [[ -x "$target" ]]; then kinds+=(executable); else kinds+=(file); fi
        fi
    done
    if ((${#files[@]} > 0)); then
        # One line a file, in this order. sha256sum and shasum mark a name that
        # has a backslash or a newline with a leading backslash.
        mapfile -t digests < <(
            if command -v sha256sum &>/dev/null; then
                printf '%s\0' "${files[@]}" | xargs -0 sha256sum 2>/dev/null
            else
                printf '%s\0' "${files[@]}" | xargs -0 shasum -a 256 2>/dev/null
            fi | awk '{print $1}'
        )
        # An unreadable or vanished file leaves its line out.
        if ((${#digests[@]} != ${#files[@]})); then
            _qg_log_error "Cannot hash every source file under $root (${#digests[@]} of ${#files[@]})"
            return 4
        fi
    fi
    for ((i = 0; i < ${#records[@]}; i++)); do
        printf '%s\0%s\0' "$label" "${records[i]}"
        if [[ "${kinds[i]}" == other ]]; then
            _qg_source_entry "$root" "${paths[i]}" "${modes[i]}" "$depth" || return 4
        else
            [[ "${digests[next]}" =~ ^\\?[0-9a-f]{64}$ ]] || return 4
            printf '%s\0%s\n\0' "${kinds[i]}" "${digests[next]}"
            next=$((next + 1))
        fi
    done
}

# Bind Git HEAD/index and raw tracked/untracked working-tree bytes. Porcelain
# status and normalized Git diffs can remain identical after source edits.
# Each initialized submodule contributes its own bounded source snapshot;
# ignored build outputs remain excluded at every repository level.
# One line: head|dirt_sha|lock_sha
_qg_source_snapshot() {
    local dir="${1:-.}" depth="${2:-0}"
    local head dirt_sha lock_sha root
    local GIT_OPTIONAL_LOCKS=0
    export GIT_OPTIONAL_LOCKS
    if [[ ! "$depth" =~ ^(0|[1-9][0-9]?)$ ]] || ((depth >= 32)); then
        _qg_log_error "Quality source submodule nesting exceeds 32 levels: $dir"
        return 4
    fi
    if root=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null); then
        root=$(CDPATH='' cd -P -- "$root" 2>/dev/null && pwd -P) || return 4
        if ((depth > 0)) && [[ "$root" != "$dir" ]]; then
            _qg_log_error "Submodule source repository changed while snapshotting: $dir"
            return 4
        fi
        head=$(git -C "$root" rev-parse --verify HEAD 2>/dev/null) || head="unborn"
        dirt_sha=$(
            {
                git -C "$root" ls-files --stage -z |
                    _qg_source_entries "$root" index "$depth" || exit 4
                git -C "$root" ls-files --others --exclude-standard -z |
                    _qg_source_entries "$root" untracked "$depth" || exit 4
            } | _qg_sha256 -
        ) || return 4
    else
        if ((depth > 0)); then
            _qg_log_error "Submodule source became unavailable while snapshotting: $dir"
            return 4
        fi
        head="not-a-git-repo"
        dirt_sha=$(printf '' | _qg_sha256 -) || return 4
    fi
    if [[ -f "$dir/Cargo.lock" ]]; then
        lock_sha=$(_qg_sha256 "$dir/Cargo.lock") || return 4
    else
        lock_sha="no-lockfile"
    fi
    printf '%s|%s|%s\n' "$head" "$dirt_sha" "$lock_sha"
}

# Is <tool> registered in repos.yaml (under tools: or the legacy top level)?
# Returns 0 yes, 1 no (no, empty, or comment-only repos.yaml), 3 no yq, and
# 4 when the file cannot be trusted to answer: invalid YAML, several
# documents, or a top level / tools: that is not a mapping. A registry of the
# wrong shape must not read as "no required checks".
_qg_tool_registered() {
    local tool_name="$1" documents state
    local repos_file="${DSR_REPOS_FILE:-${DSR_CONFIG_DIR:-$HOME/.config/dsr}/repos.yaml}"
    if [[ -L "$repos_file" && ! -e "$repos_file" ]]; then
        _qg_log_error "Repos file is a dangling symlink: $repos_file"
        return 4
    fi
    [[ -s "$repos_file" ]] || return 1
    if ! command -v yq &>/dev/null; then
        _qg_log_error "yq required to read required checks from $repos_file"
        return 3
    fi
    if ! documents=$(yq ea -o=json -I=0 '[.]' "$repos_file" 2>/dev/null); then
        _qg_log_error "Repos file is not valid YAML: $repos_file"
        return 4
    fi
    state=$(jq -r --arg tool "$tool_name" '
        if length == 0 or (length == 1 and .[0] == null) then "absent"
        elif length != 1 or (.[0] | type) != "object" then "invalid"
        elif ((.[0].tools // {}) | type) != "object" then "invalid"
        elif ((.[0].tools // {}) | has($tool)) or (.[0] | has($tool)) then "present"
        else "absent" end' <<< "$documents" 2>/dev/null) || state=invalid
    case "$state" in
        present) return 0 ;;
        absent) return 1 ;;
    esac
    _qg_log_error "Repos file must be one YAML mapping with tools: as a mapping: $repos_file"
    return 4
}

# Get configured checks for a tool — FAIL CLOSED (bead oxmp): a missing
# file, unreadable file, malformed YAML, or absent tool key is a
# CONFIGURATION FAILURE (rc 4), never an empty success.
# Usage: qg_get_checks <tool_name>
# Returns: JSON array of check commands on stdout; rc per header.
qg_get_checks() {
    local tool_name="$1"
    local selection="${2:-all}"
    local selector
    case "$selection" in
        all) selector="((\$tool.required_checks // []) + (\$tool.checks // []))" ;;
        required) selector="(\$tool.required_checks // [])" ;;
        ordinary) selector="(\$tool.checks // [])" ;;
        *) return 4 ;;
    esac

    if ! command -v yq &>/dev/null; then
        _qg_log_error "yq required for reading tool configuration"
        return 3
    fi

    local repos_file="${DSR_REPOS_FILE:-${DSR_CONFIG_DIR:-$HOME/.config/dsr}/repos.yaml}"
    if [[ ! -f "$repos_file" ]]; then
        _qg_log_error "Repos file not found: $repos_file (a release gate cannot vacuously pass)"
        return 4
    fi
    if [[ ! -r "$repos_file" ]]; then
        _qg_log_error "Repos file not readable: $repos_file"
        return 4
    fi

    # Malformed YAML must surface, not silently become [].
    if ! yq -e '.' "$repos_file" >/dev/null 2>&1; then
        _qg_log_error "Repos file is not valid YAML: $repos_file"
        return 4
    fi

    # Use strenv() to bind $tool_name into the yq path safely.
    # $tool_name comes from `dsr quality --tool <name>` (CLI arg) so
    # could in theory carry yq metachars (`.`, `[`, `(`, …); spliced
    # interpolation would silently match the wrong key or evaluate
    # an unintended expression.  Same defense-in-depth class as the
    # round-4 config.sh fix.
    local has_tool
    has_tool=$(DSR_TOOL="$tool_name" yq -r '.tools | has(strenv(DSR_TOOL))' "$repos_file" 2>/dev/null)
    if [[ "$has_tool" != "true" ]]; then
        # Legacy layouts keep tools at the top level; accept either, but
        # an unknown tool is a configuration failure.
        has_tool=$(DSR_TOOL="$tool_name" yq -r 'has(strenv(DSR_TOOL))' "$repos_file" 2>/dev/null)
        if [[ "$has_tool" != "true" ]]; then
            _qg_log_error "Tool '$tool_name' is not configured in $repos_file"
            return 4
        fi
        local checks
        checks=$(DSR_TOOL="$tool_name" yq -o=json \
            ".[strenv(DSR_TOOL)] as \$tool | $selector" \
            "$repos_file" 2>/dev/null) || return 4
        if ! jq -e 'type == "array" and all(.[]; type == "string" and length > 0 and
                (contains("\u0000") | not))' \
            <<< "$checks" >/dev/null 2>&1; then
            _qg_log_error "Tool '$tool_name' has an invalid check inventory"
            return 4
        fi
        printf '%s\n' "$checks"
        return
    fi

    local checks
    checks=$(DSR_TOOL="$tool_name" yq -o=json \
        ".tools[strenv(DSR_TOOL)] as \$tool | $selector" \
        "$repos_file" 2>/dev/null) || return 4
    if ! jq -e 'type == "array" and all(.[]; type == "string" and length > 0 and
            (contains("\u0000") | not))' \
        <<< "$checks" >/dev/null 2>&1; then
        _qg_log_error "Tool '$tool_name' has an invalid check inventory"
        return 4
    fi
    printf '%s\n' "$checks"
}

# Run a single check command
# Usage: _qg_run_single_check <command> <work_dir> <dry_run> <log_file>
# Returns: JSON object with result. Dry-run entries carry
# status="planned", executed=false and MUST NOT be counted as passed.
_qg_run_single_check() {
    if [[ $# -ne 4 || -z "${4:-}" ]]; then
        _qg_log_error "A durable per-check log path is required"
        return 4
    fi

    local cmd="$1"
    local work_dir="$2"
    local dry_run="$3"
    local log_file="$4"
    local timeout_seconds
    timeout_seconds=$(_qg_timeout_seconds) || return 4
    local resolved_cwd
    if ! resolved_cwd=$(CDPATH='' cd -- "${work_dir:-.}" 2>/dev/null && pwd -P); then
        _qg_log_error "Quality check directory is unavailable: ${work_dir:-.}"
        return 4
    fi

    local start_ms end_ms duration_ms exit_code=0
    start_ms=$(_qg_now_ms) || return 4

    if [[ "$dry_run" == "true" ]]; then
        _qg_log_info "(dry-run) Planned, NOT executed: $cmd"
        printf '%s' "$cmd" | jq -Rsc --argjson timeout_seconds "$timeout_seconds" '{
            command: .,
            status: "planned",
            executed: false,
            passed: false,
            exit_code: null,
            duration_ms: 0,
            timeout_seconds: $timeout_seconds,
            output_preview: "dry-run: not executed",
            log_path: null,
            log_sha256: null
        }'
        return 0
    fi

    _qg_log_info "Running: $cmd"
    # Complete durable log: header with exact argv/cwd/env subset, then
    # the FULL command output (no truncation — bead oxmp).
    {
        echo "# dsr quality check"
        echo "# argv: $cmd"
        echo "# cwd: $resolved_cwd"
        echo "# env: PATH=$PATH"
        env | LC_ALL=C grep -E '^(DSR_|CARGO_|RUST)' | sed 's/^/# env: /' || true
        echo "# started_monotonic_ms: $start_ms"
        echo "# timeout_seconds: $timeout_seconds"
        echo "# ----"
    } > "$log_file" || return 4

    # Quality checks are non-interactive release gates.  Isolate their stdin so
    # a command such as `ssh`, `rch`, or `read` cannot consume the caller's
    # control stream (including the list of checks that qg_run_checks is
    # iterating).  A check may still opt into a specific input with its own
    # explicit redirection.
    # A fresh interpreter is necessary: eval in a function/subshell whose
    # caller captures status with || suppresses even the program's explicit
    # set -e. Stream the complete program so long YAML blocks stay out of
    # argv. The shell parses the entire group before replacing program stdin.
    local program completion_file
    printf -v program '{\n%s\n} </dev/null' "$cmd"
    completion_file=$(mktemp "${log_file}.completion.XXXXXXXX") || return 4
    (
        # Exported caller options must not silently enable errexit or POSIX
        # behavior in a check. This changes only the execution subshell;
        # each program can still opt into set -e explicitly.
        export -n SHELLOPTS || exit 4
        # The supervisor itself forks from this shell. POSIX mode makes its
        # deliberate closed-descriptor probes fatal; clearing only the export
        # would protect the fresh program but leave supervision unusable.
        set +e +o posix
        # Record the check's own completion before crossing the timeout
        # boundary. A signal-killed program can return 137, which the
        # supervisor also uses for deadline escalation. Translate the former
        # in this live launcher so those two events remain distinguishable.
        # Only the launcher owns fd 3; configured programs cannot accidentally
        # write status bytes through an inherited descriptor.
        cd -- "$resolved_cwd" && BASH_ENV='' ENV='' run_with_timeout "$timeout_seconds" \
            "$BASH" --noprofile --norc -u -o pipefail -c '
                "$BASH" --noprofile --norc -u -o pipefail -s 3>&-
                check_status=$?
                if (( check_status > 128 )); then
                    printf "%s\n" "$check_status" >&3 || exit 5
                    exit 5
                fi
                printf "%s\n" "$check_status" >&3 || exit 4
                exit "$check_status"
            ' dsr-quality-check <<< "$program"
    ) 3> "$completion_file" >> "$log_file" 2>&1 || exit_code=$?
    local interrupted=false completion_status="" evidence_error=4
    IFS= read -r completion_status < "$completion_file" || true
    if [[ "$exit_code" -eq 5 && "$completion_status" =~ ^[0-9]{1,3}$ ]] &&
       (( 10#$completion_status > 128 && 10#$completion_status <= 255 )); then
        exit_code=$((10#$completion_status))
        interrupted=true
    elif [[ "$exit_code" -eq 5 && "$completion_status" != 5 ]]; then
        # Only a valid completion record can identify an ordinary check exit
        # 5. If recording a known signal failed, retain the stop without
        # inventing a raw signal code or a complete evidence receipt.
        _qg_log_error "Check interrupted, but its completion status could not be retained — full log: $log_file"
        return 5
    elif (( exit_code > 128 && exit_code != 137 )); then
        # External cancellation of the supervisor is terminal too. Its
        # documented 124/137 deadline outcomes remain ordinary failures.
        interrupted=true
    fi
    $interrupted && evidence_error=5
    # The supervisor drains the command group before returning, including
    # descendants left behind by a successful shell. Only now is the log
    # complete and safe to hash; ordinary descendants cannot outlive it.
    # Commands are allowed to finish without a newline. Keep the status
    # trailer on its own line so independent verification can always find it.
    printf '\n# exit_code: %s\n' "$exit_code" >> "$log_file" || return "$evidence_error"

    end_ms=$(_qg_now_ms) || return "$evidence_error"
    duration_ms=$((end_ms - start_ms))

    if [[ $exit_code -eq 0 ]]; then
        _qg_log_ok "  ✓ Passed (${duration_ms}ms)"
    elif $interrupted; then
        _qg_log_error "  Interrupted (exit code: $exit_code) — full log: $log_file"
    else
        _qg_log_error "  ✗ Failed (exit code: $exit_code) — full log: $log_file"
    fi

    local preview log_sha
    preview=$(tail -c 1000 "$log_file" | jq -Rs '.') || return "$evidence_error"
    log_sha=$(_qg_sha256 "$log_file") || return "$evidence_error"

    printf '%s' "$cmd" | jq -Rsc \
        --arg cwd "$resolved_cwd" \
        --argjson exit_code "$exit_code" \
        --argjson interrupted "$interrupted" \
        --argjson duration_ms "$duration_ms" \
        --argjson timeout_seconds "$timeout_seconds" \
        --argjson preview "$preview" \
        --arg log_path "$log_file" \
        --arg log_sha "$log_sha" \
        '{
            command: .,
            status: (if $interrupted then "interrupted" elif $exit_code == 0 then "passed" else "failed" end),
            executed: true,
            passed: ($exit_code == 0),
            exit_code: $exit_code,
            cwd: $cwd,
            duration_ms: $duration_ms,
            timeout_seconds: $timeout_seconds,
            output_preview: $preview,
            log_path: $log_path,
            log_sha256: $log_sha
        }' || return "$evidence_error"
    $interrupted && return 5
    return 0
}

# Run all quality checks for a tool
# Usage: qg_run_checks <tool_name> [options]
# Options:
#   --dry-run       Plan checks without executing (exit 2, never a pass)
#   --skip-checks   Skip ordinary checks; configured required checks still run
#   --work-dir      Directory to run checks in
#   --check-timeout Per-check deadline in seconds (default DSR_QUALITY_TIMEOUT or 3600)
# Returns: evidence-complete aggregate receipt JSON on stdout; also
# retained durably next to the per-check logs. Exit codes per header.
qg_run_checks() {
    local tool_name=""
    local dry_run=false
    local skip_checks=false
    local work_dir=""
    local timeout_seconds="${DSR_QUALITY_TIMEOUT-3600}"

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run|-n)
                dry_run=true
                shift
                ;;
            --skip-checks)
                skip_checks=true
                shift
                ;;
            --work-dir)
                if [[ $# -lt 2 || -z "${2:-}" ]]; then
                    _qg_log_error "--work-dir requires a directory"
                    return 4
                fi
                work_dir="$2"
                shift 2
                ;;
            --check-timeout)
                if [[ $# -lt 2 || -z "${2:-}" ]]; then
                    _qg_log_error "--check-timeout requires seconds"
                    return 4
                fi
                timeout_seconds="$2"
                shift 2
                ;;
            --help|-h)
                cat << 'EOF'
Usage: qg_run_checks <tool_name> [options]

Run quality gate checks before release (fail-closed, evidence-complete).

Options:
  --dry-run       Plan checks without executing (exit 2, never a pass)
  --skip-checks   Skip ordinary checks; configured required checks still run
  --work-dir      Directory to run checks in
  --check-timeout Per-check deadline, 1..86400 seconds (DSR_QUALITY_TIMEOUT or 3600)

Exit Codes:
  0  - All checks EXECUTED and passed
  1  - One or more checks failed, or the source moved during the run
  2  - Dry run: planned only, nothing executed
  4  - Invalid arguments or configuration (missing/malformed/zero checks)
  5  - Check interrupted; remaining checks were not run
EOF
                return 0
                ;;
            -*)
                _qg_log_error "Unknown option: $1"
                return 4
                ;;
            *)
                tool_name="$1"
                shift
                ;;
        esac
    done

    if [[ -z "$tool_name" ]]; then
        _qg_log_error "Tool name required"
        return 4
    fi
    timeout_seconds=$(_qg_timeout_seconds "$timeout_seconds") || return 4

    local requested_work_dir="${work_dir:-.}"
    if ! work_dir=$(CDPATH='' cd -- "$requested_work_dir" 2>/dev/null && pwd -P); then
        _qg_log_error "Quality check directory is unavailable: $requested_work_dir"
        jq -nc --arg tool "$tool_name" --arg path "$requested_work_dir" '{
            tool: $tool, status: "config-error", skipped: false, checks: [],
            passed: 0, failed: 0, planned: 0, total: 0, duration_ms: 0,
            error: "quality check directory is unavailable", work_dir: $path
        }'
        return 4
    fi

    local repos_file="${DSR_REPOS_FILE:-${DSR_CONFIG_DIR:-$HOME/.config/dsr}/repos.yaml}"
    local config_sha config_sha_after
    config_sha=$(_qg_registry_snapshot "$repos_file") || {
        _qg_log_error "Could not snapshot quality configuration: $repos_file"
        return 4
    }

    # A repository may define release-critical checks that are not bypassable.
    # --skip-checks keeps its historic behavior only when that required set is
    # empty; otherwise it suppresses ordinary checks and executes the complete
    # required inventory with normal evidence and moving-source fencing.
    if $skip_checks; then
        local required_checks='[]' required_rc=0 required_count=0 registered_rc=0
        # A tool with no repos.yaml entry (or no repos.yaml) cannot declare a
        # required set, so the historic skip applies. Only a registry that
        # exists but cannot be read stays fatal.
        _qg_tool_registered "$tool_name" || registered_rc=$?
        case "$registered_rc" in
            0) required_checks=$(qg_get_checks "$tool_name" required) || required_rc=$? ;;
            1) ;;
            *) required_rc=$registered_rc ;;
        esac
        if [[ $required_rc -ne 0 ]]; then
            return 4
        fi
        required_count=$(jq -r 'length' <<< "$required_checks" 2>/dev/null) || return 4
        if [[ "$required_count" -eq 0 ]]; then
            config_sha_after=$(_qg_registry_snapshot "$repos_file") || return 4
            if [[ "$config_sha" != "$config_sha_after" ]]; then
                _qg_log_error "Quality configuration changed while reading required checks"
                return 4
            fi
            _qg_log_warn "Skipping quality checks (--skip-checks)"
            jq -nc --arg tool "$tool_name" '{
                tool: $tool,
                status: "skipped",
                skipped: true,
                checks: [],
                passed: 0,
                failed: 0,
                planned: 0,
                total: 0,
                duration_ms: 0
            }'
            return 0
        fi
        _qg_log_warn "--skip-checks cannot bypass $required_count required check(s); ordinary checks are omitted"
    fi

    # Get checks for tool — configuration failures are HARD failures.
    local checks rc=0
    if $skip_checks; then
        checks=$(qg_get_checks "$tool_name" required) || rc=$?
    else
        checks=$(qg_get_checks "$tool_name") || rc=$?
    fi
    if [[ $rc -ne 0 ]]; then
        jq -nc --arg tool "$tool_name" --argjson rc "$rc" '{
            tool: $tool,
            status: "config-error",
            skipped: false,
            checks: [],
            passed: 0,
            failed: 0,
            planned: 0,
            total: 0,
            duration_ms: 0,
            config_rc: $rc
        }'
        return 4
    fi

    local check_count
    check_count=$(echo "$checks" | jq 'length' 2>/dev/null) || check_count=0

    if [[ "$check_count" -eq 0 ]]; then
        # Zero derived checks would make the release gate vacuous —
        # hard failure (bead oxmp), never a silent success.
        _qg_log_error "No quality checks configured for $tool_name — a release gate with zero checks proves nothing"
        jq -nc --arg tool "$tool_name" '{
            tool: $tool,
            status: "config-error",
            skipped: false,
            checks: [],
            passed: 0,
            failed: 0,
            planned: 0,
            total: 0,
            duration_ms: 0
        }'
        return 4
    fi

    config_sha_after=$(_qg_registry_snapshot "$repos_file") || return 4
    if [[ ! "$config_sha" =~ ^[0-9a-f]{64}$ || "$config_sha" != "$config_sha_after" ]]; then
        _qg_log_error "Quality configuration changed while reading the check inventory"
        return 4
    fi
    local run_dir run_parent
    run_parent="${DSR_QUALITY_LOG_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/dsr/quality-logs}/${tool_name}"
    mkdir -p -- "$run_parent" || return 4
    # Multiple calls and subshell workers can share both a timestamp and $$.
    # Keep each invocation's complete logs and receipt in its own directory.
    run_dir=$(mktemp -d "$run_parent/$(date +%Y%m%dT%H%M%S)-XXXXXXXX") || return 4

    local config_snapshot="$run_dir/checks-config.yaml" snapshot_sha
    if ! (umask 077; cp -- "$repos_file" "$config_snapshot") ||
       ! snapshot_sha=$(_qg_registry_snapshot "$config_snapshot") ||
       [[ "$snapshot_sha" != "$config_sha" ]]; then
        _qg_log_error "Could not preserve the selected quality configuration"
        return 4
    fi

    local snapshot_before
    if ! snapshot_before=$(_qg_source_snapshot "$work_dir"); then
        _qg_log_error "Could not snapshot the quality check source before execution"
        return 4
    fi

    _qg_log_info "Running $check_count quality check(s) for $tool_name"
    $dry_run && _qg_log_warn "(dry-run mode: checks are PLANNED, not executed — this cannot pass the gate)"
    echo "" >&2

    # Run each check
    local results=()
    local total_start_ms total_end_ms
    local passed=0 failed=0 planned=0 interrupted=0 not_run=0 idx=0 evidence_error=4
    total_start_ms=$(_qg_now_ms) || return 4

    # Materialize the complete command inventory before executing anything.
    # Executed checks must never share the pipe that carries this control data.
    local check_commands=() cmd
    # NUL is rejected in configured programs above. It is therefore a safe
    # record delimiter, unlike newline: YAML blocks can contain heredocs,
    # functions, compound statements, and significant trailing newlines.
    while IFS= read -r -d '' cmd; do
        check_commands+=("$cmd")
    done < <(jq -j '.[] | ., "\u0000"' <<< "$checks")
    if [[ ${#check_commands[@]} -ne "$check_count" ]]; then
        _qg_log_error "Could not materialize the complete quality check inventory"
        return 4
    fi
    for cmd in "${check_commands[@]}"; do
        [[ -z "$cmd" ]] && continue
        idx=$((idx + 1))

        local result status check_rc=0
        if [[ "$interrupted" -gt 0 ]]; then
            # Keep the full ordered inventory without inventing an execution,
            # exit status, or log for commands never started after a stop.
            result=$(printf '%s' "$cmd" | jq -Rsc --argjson timeout_seconds "$timeout_seconds" '{
                command: ., status: "not_run", executed: false, passed: false,
                exit_code: null, duration_ms: 0, timeout_seconds: $timeout_seconds,
                output_preview: "not run: an earlier check was interrupted",
                log_path: null, log_sha256: null
            }') || return 5
        else
            result=$(DSR_QUALITY_RUN_DIR="$run_dir" DSR_QUALITY_TIMEOUT="$timeout_seconds" \
                _qg_run_single_check "$cmd" "$work_dir" "$dry_run" \
                    "$run_dir/check-$idx.log") || check_rc=$?
            case "$check_rc" in
                0) ;;
                5) evidence_error=5 ;;
                *) return "$check_rc" ;;
            esac
        fi
        results+=("$result")

        status=$(printf '%s' "$result" | jq -er '.status') || return "$evidence_error"
        if [[ "$check_rc" -eq 5 && "$status" != interrupted ]]; then
            return 5
        fi
        case "$status" in
            passed)  passed=$((passed + 1)) ;;
            planned) planned=$((planned + 1)) ;;
            failed) failed=$((failed + 1)) ;;
            interrupted) interrupted=$((interrupted + 1)); evidence_error=5 ;;
            not_run) not_run=$((not_run + 1)) ;;
            *) return "$evidence_error" ;;
        esac
    done

    total_end_ms=$(_qg_now_ms) || return "$evidence_error"
    local total_duration_ms=$((total_end_ms - total_start_ms))
    echo "" >&2

    local snapshot_after
    if ! snapshot_after=$(_qg_source_snapshot "$work_dir"); then
        _qg_log_error "Could not snapshot the quality check source after execution"
        return "$evidence_error"
    fi
    local moving=false
    if ! $dry_run && [[ "$snapshot_before" != "$snapshot_after" ]]; then
        moving=true
        _qg_log_error "Source state moved during the run (before: $snapshot_before, after: $snapshot_after) — the aggregate cannot bind a moving tree"
    fi
    local moving_config=false
    config_sha_after=$(_qg_registry_snapshot "$repos_file") || config_sha_after=unreadable
    if [[ "$config_sha" != "$config_sha_after" ]]; then
        moving_config=true
        _qg_log_error "Quality configuration changed during the run — the aggregate cannot pass"
    fi

    # Build results JSON
    local checks_json
    if [[ ${#results[@]} -gt 0 ]]; then
        checks_json=$(printf '%s\n' "${results[@]}" | jq -s '.') || return "$evidence_error"
    else
        checks_json='[]'
    fi

    local observed executed classified incomplete=false
    observed=${#results[@]}
    executed=$((passed + failed + interrupted))
    classified=$((passed + failed + planned + interrupted + not_run))
    if [[ "$observed" -ne "$check_count" || "$classified" -ne "$check_count" ]]; then
        incomplete=true
        _qg_log_error "Quality gate inventory incomplete: observed=$observed classified=$classified expected=$check_count"
    elif $dry_run && [[ "$planned" -ne "$check_count" ]]; then
        incomplete=true
        _qg_log_error "Dry-run inventory incomplete: planned=$planned expected=$check_count"
    elif ! $dry_run && [[ "$interrupted" -eq 0 && "$executed" -ne "$check_count" ]]; then
        incomplete=true
        _qg_log_error "Executed quality gate inventory incomplete: executed=$executed expected=$check_count"
    fi

    local overall
    if [[ "$interrupted" -gt 0 ]]; then
        overall="interrupted"
    elif $incomplete; then
        overall="incomplete"
    elif $moving_config; then
        overall="invalidated-config"
    elif $dry_run; then
        overall="planned"
    elif $moving; then
        overall="invalidated-moving-source"
    elif [[ $failed -gt 0 ]]; then
        overall="failed"
    else
        overall="passed"
    fi

    local result_json
    result_json=$(jq -c \
        --arg tool "$tool_name" \
        --arg status "$overall" \
        --arg dsr_version "${DSR_VERSION:-unversioned}" \
        --arg config_path "$repos_file" \
        --arg config_snapshot "$config_snapshot" \
        --arg config_sha "$config_sha" \
        --arg config_sha_after "$config_sha_after" \
        --arg snap_before "$snapshot_before" \
        --arg snap_after "$snapshot_after" \
        --arg run_dir "$run_dir" \
        --argjson dry_run "$dry_run" \
        --argjson observed "$observed" \
        --argjson executed "$executed" \
        --argjson passed "$passed" \
        --argjson failed "$failed" \
        --argjson planned "$planned" \
        --argjson interrupted "$interrupted" \
        --argjson not_run "$not_run" \
        --argjson total "$check_count" \
        --argjson duration_ms "$total_duration_ms" \
        --argjson timeout_seconds "$timeout_seconds" \
        '{
            tool: $tool,
            status: $status,
            dry_run: $dry_run,
            skipped: false,
            dsr_version: $dsr_version,
            config_path: $config_path,
            config_snapshot_path: $config_snapshot,
            config_sha256: $config_sha,
            config_sha256_after: $config_sha_after,
            source_before: $snap_before,
            source_after: $snap_after,
            run_dir: $run_dir,
            checks: .,
            observed: $observed,
            executed: $executed,
            passed: $passed,
            failed: $failed,
            planned: $planned,
            interrupted: $interrupted,
            not_run: $not_run,
            total: $total,
            duration_ms: $duration_ms,
            timeout_seconds: $timeout_seconds
        }' <<< "$checks_json") || return "$evidence_error"

    # Durable aggregate receipt next to the per-check logs.
    printf '%s\n' "$result_json" > "$run_dir/receipt.json" || return "$evidence_error"

    # Output result
    echo "$result_json"

    # Log summary + exit per contract
    if [[ "$interrupted" -gt 0 ]]; then
        _qg_log_error "Quality gates INTERRUPTED: $executed/$check_count executed, $not_run not run — receipt: $run_dir/receipt.json"
        return 5
    fi
    if $incomplete; then
        _qg_log_error "Quality gates INCOMPLETE: observed $observed/$check_count, executed $executed/$check_count — receipt: $run_dir/receipt.json"
        return 1
    fi
    if $moving_config; then
        return 1
    fi
    if $dry_run; then
        _qg_log_warn "Dry run: $planned/$check_count planned, 0 executed — not a pass"
        return 2
    fi
    if $moving; then
        return 1
    fi
    if [[ $failed -gt 0 ]]; then
        _qg_log_error "Quality gates FAILED: $passed/$check_count passed — receipt: $run_dir/receipt.json"
        return 1
    fi
    _qg_log_ok "Quality gates passed: $passed/$check_count checks (${total_duration_ms}ms) — receipt: $run_dir/receipt.json"
    return 0
}

# Export functions
if [[ "${_DSR_CLI_PRIVATE_FUNCTIONS:-}" != true ]]; then  # private inside the dsr CLI (see dsr)
export -f qg_get_checks qg_run_checks 2>/dev/null || true
fi
