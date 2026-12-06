#!/usr/bin/env bash
# checksum_sync.sh - Sync checksums to downstream flywheel repos
#
# bd-1jt.3.5: Implement checksum auto-sync across flywheel repos
#
# Usage:
#   source checksum_sync.sh
#   checksum_sync <tool> <version>   # Sync checksums after release
#
# This module updates checksum manifests in downstream repos when installers
# change. It always works in /tmp to avoid modifying /data/projects.

set -uo pipefail

# ============================================================================
# Configuration
# ============================================================================

# Never modify these directories
CHECKSUM_SYNC_PROTECTED_PATHS=("/data/projects" "$HOME/projects")

# Colors for output (if not disabled)
if [[ -z "${NO_COLOR:-}" && -t 2 ]]; then
    _CS_RED=$'\033[0;31m'
    _CS_GREEN=$'\033[0;32m'
    _CS_YELLOW=$'\033[0;33m'
    _CS_BLUE=$'\033[0;34m'
    _CS_NC=$'\033[0m'
else
    _CS_RED='' _CS_GREEN='' _CS_YELLOW='' _CS_BLUE='' _CS_NC=''
fi

_cs_log_info()  { echo "${_CS_BLUE}[checksum-sync]${_CS_NC} $*" >&2; }
_cs_log_ok()    { echo "${_CS_GREEN}[checksum-sync]${_CS_NC} $*" >&2; }
_cs_log_warn()  { echo "${_CS_YELLOW}[checksum-sync]${_CS_NC} $*" >&2; }
_cs_log_error() { echo "${_CS_RED}[checksum-sync]${_CS_NC} $*" >&2; }
_cs_log_debug() { [[ "${CS_DEBUG:-}" == "1" ]] && echo "${_CS_BLUE}[checksum-sync:debug]${_CS_NC} $*" >&2 || true; }

# ============================================================================
# Safety Checks
# ============================================================================

# Normalize a path without relying on realpath (resolves ., .., and //)
# Duplicated from guardrails.sh for standalone use
_cs_normalize_path() {
    local path="$1"
    local is_abs=false
    [[ "$path" == /* ]] && is_abs=true

    local IFS='/'
    local -a parts=()
    read -r -a parts <<< "$path"

    local -a stack=()
    local part
    for part in "${parts[@]}"; do
        case "$part" in
            ""|".")
                continue
                ;;
            "..")
                if [[ ${#stack[@]} -gt 0 ]]; then
                    unset 'stack[${#stack[@]}-1]'
                elif ! $is_abs; then
                    stack+=("..")
                fi
                ;;
            *)
                stack+=("$part")
                ;;
        esac
    done

    local normalized=""
    if $is_abs; then
        normalized="/"
    fi
    if [[ ${#stack[@]} -gt 0 ]]; then
        local joined
        joined=$(IFS=/; printf '%s' "${stack[*]}")
        normalized+="$joined"
    fi

    [[ -z "$normalized" ]] && normalized="/"
    printf '%s' "$normalized"
}

# Verify path is safe to modify (not in protected directories)
# Args: path
# Returns: 0 if safe, 1 if protected
_cs_is_safe_path() {
    local path="$1"
    local abs_path

    # Convert to absolute path first
    if [[ "$path" != /* ]]; then
        path="$PWD/$path"
    fi

    # Normalize path to resolve .., ., and //
    # Use realpath if available (handles symlinks), otherwise use pure-bash fallback
    if command -v realpath &>/dev/null && realpath -m / &>/dev/null 2>&1; then
        abs_path=$(realpath -m "$path" 2>/dev/null || _cs_normalize_path "$path")
    else
        abs_path=$(_cs_normalize_path "$path")
    fi

    # The candidate is symlink-resolved above, so compare it with each
    # protected prefix both as written and symlink-resolved: a protected root
    # reached through a symlinked ancestor (macOS /var -> /private/var, a
    # /data -> /Volumes/... mount alias) must still be refused.
    local protected resolved_protected
    for protected in "${CHECKSUM_SYNC_PROTECTED_PATHS[@]}"; do
        resolved_protected="$protected"
        if [[ -d "$protected" ]]; then
            resolved_protected=$(cd "$protected" 2>/dev/null && pwd -P) || resolved_protected="$protected"
        fi
        # Check for exact match OR path is inside protected directory
        if [[ "$abs_path" == "$protected" || "$abs_path" == "$protected/"* ||
              "$abs_path" == "$resolved_protected" || "$abs_path" == "$resolved_protected/"* ]]; then
            _cs_log_error "Refusing to modify protected path: $abs_path"
            _cs_log_error "Protected prefix: $protected"
            return 1
        fi
    done
    return 0
}

# Hash stdin, not a pathname printed by the hash tool. GNU sha256sum escapes
# certain filenames; that escape prefix is not part of the actual digest.
_cs_sha256() {
    local file="${1:-}" digest
    [[ -f "$file" && ! -L "$file" ]] || return 4
    if command -v sha256sum &>/dev/null; then
        digest=$(sha256sum < "$file") || return 1
    elif command -v shasum &>/dev/null; then
        digest=$(shasum -a 256 < "$file") || return 1
    else
        return 3
    fi
    digest="${digest%% *}"
    [[ "$digest" =~ ^[0-9a-fA-F]{64}$ && -f "$file" && ! -L "$file" ]] || return 1
    printf '%s\n' "${digest,,}"
}

# Portable, unescaped sha256sum member names. Spaces are supported; escaped
# filenames, controls, absolute/drive paths, options and traversal are not.
# A single conventional ./ prefix is normalized before duplicate detection.
_cs_member_name() {
    local name="${1:-}"
    name="${name#./}"
    [[ -n "$name" && "$name" != /* && "$name" != -* && "$name" != */ &&
       "$name" != *[[:cntrl:]]* && "$name" != *\\* && "$name" != *:* ]] || return 4
    case "/$name/" in *'/../'*|*'/./'*|*'//'*) return 4 ;; esac
    printf '%s\n' "$name"
}

_cs_regular_member() {
    local root="$1" name="$2" part cursor="$1"
    [[ -d "$root" && ! -L "$root" ]] || return 4
    while [[ "$name" == */* ]]; do
        part="${name%%/*}"; name="${name#*/}"
        cursor="$cursor/$part"
        [[ -d "$cursor" && ! -L "$cursor" ]] || return 4
    done
    [[ -f "$cursor/$name" && ! -L "$cursor/$name" ]]
}

# Validate a WHOLE manifest before emitting any records. No empty success,
# duplicate names (including ./ aliases), malformed rows or ignored HTML.
# Args: manifest_file
# stdout: normalized text-mode SHA256 records, sorted by filename in C locale.
# Both sha256sum text/binary modes, uppercase digests, CRLF, comments, and a
# final record without a newline are accepted. This validates syntax, NOT trust.
checksum_manifest_normalize() (
    [[ $# -eq 1 && -f "$1" && ! -L "$1" && -s "$1" ]] || return 4
    local manifest="$1" line hash sep name key rows='' count=0
    local -A seen=()
    # Bash read would silently remove NUL bytes. Reject them before parsing.
    LC_ALL=C tr -d '\000' < "$manifest" | cmp -s - "$manifest" || return 4
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        [[ -n "$line" && "$line" != \#* ]] || continue
        [[ "$line" == *[![:space:]]* ]] || continue
        hash="${line:0:64}"; sep="${line:64:2}"; name="${line:66}"
        if [[ ! "$hash" =~ ^[0-9a-fA-F]{64}$ || ( "$sep" != '  ' && "$sep" != ' *' ) ]]; then
            _cs_log_error "Malformed checksum record"
            return 4
        fi
        name=$(_cs_member_name "$name") || { _cs_log_error "Unsafe checksum member"; return 4; }
        # Prefix the associative key to keep even unusual literal names data.
        key="member:$name"
        [[ -z "${seen[$key]:-}" ]] || { _cs_log_error "Duplicate checksum member: $name"; return 4; }
        seen["$key"]=1
        rows+="${hash,,}  $name"$'\n'
        count=$((count + 1))
    done < "$manifest"
    ((count > 0)) || { _cs_log_error "Checksum manifest has no records"; return 4; }
    # Fixed 66-byte hash/separator prefix. sort's key includes the complete
    # filename, including its spaces, not just a whitespace-delimited word.
    printf '%s' "$rows" | LC_ALL=C sort -k1.67
)

# Directory releases are flat. Preserve existing metadata exclusion by default;
# --include-metadata covers README/text, SBOM and provenance payloads as well.
# Integrity manifests/signatures never hash themselves or form signature cycles.
_cs_skip_member() {
    case "$1" in
        *.sha256|*.sha512|*.md5|*.minisig|*.sig|*.asc|*SHA256SUMS*|checksums.txt) return 0 ;;
    esac
    if [[ "$2" != true ]]; then
        case "$1" in *.txt|*.intoto.jsonl|*.sbom.*) return 0 ;; esac
    fi
    return 1
}

# Record selection with checked find output and NUL-delimited pathname reads.
# Linked/special candidates must fail, not silently disappear from the set.
_cs_select_members() (
    local root="$1" include="$2" exclude="$3" metadata="$4" output="$5" inventory="$6"
    local file name members=''
    find "$root" -mindepth 1 -maxdepth 1 -print0 > "$inventory" || return 1
    while IFS= read -r -d '' file; do
        [[ ! -d "$file" || -L "$file" ]] || continue
        name="${file##*/}"
        # shellcheck disable=SC2053 # $include is a glob pattern by design
        [[ "$name" == $include ]] || continue
        [[ -z "$exclude" || ! "$name" =~ $exclude ]] || continue
        [[ "$file" != "$output" ]] || continue
        _cs_skip_member "$name" "$metadata" && continue
        _cs_member_name "$name" >/dev/null || return 4
        [[ -f "$file" && ! -L "$file" ]] || { _cs_log_error "Unsafe checksum candidate: $name"; return 4; }
        [[ -z "$output" || ! "$file" -ef "$output" ]] || {
            _cs_log_error "Checksum output aliases an artifact: $name"; return 4;
        }
        members+="$name"$'\n'
    done < "$inventory"
    [[ -n "$members" ]] || { _cs_log_error "No artifacts selected for checksums"; return 7; }
    printf '%s' "$members" | LC_ALL=C sort
)

# Generate a complete deterministic manifest, including separate versioned and
# compatibility names even when their bytes/inodes match. No partial stdout or
# truncated old output after hashing, selection or publication failures.
# Args: dir [--output file] [--include glob] [--exclude regex] [--include-metadata]
checksum_generate() (
    local dir='' output='' include='*' exclude='' metadata=false option
    while (($#)); do
        case "$1" in
            --output|-o|--include|-i|--exclude|-e)
                [[ $# -ge 2 && -n "$2" ]] || return 4
                option="$1"
                case "$option" in
                    --output|-o) output="$2" ;;
                    --include|-i) include="$2" ;;
                    *) exclude="$2" ;;
                esac
                shift 2 ;;
            --include-metadata) metadata=true; shift ;;
            --) shift; [[ $# -eq 1 && -z "$dir" ]] || return 4; dir="$1"; shift ;;
            -*) return 4 ;;
            *) [[ -z "$dir" ]] || return 4; dir="$1"; shift ;;
        esac
    done
    [[ -n "$dir" && -d "$dir" && ! -L "$dir" && "$include" != */* ]] || return 4
    # Validate a supplied exclusion regex up front. An empty exclusion means
    # "none" and is never compiled: macOS regcomp rejects the empty pattern
    # ("empty (sub)expression"), which made every default generation fail
    # on macOS dispatchers.
    local regex_status=0
    if [[ -n "$exclude" ]]; then
        # shellcheck disable=SC2319 # the [[ =~ ]] status itself: 2 = invalid regex
        [[ '' =~ $exclude ]] || regex_status=$?
        [[ "$regex_status" != 2 ]] || return 4
    fi
    dir=$(cd "$dir" && pwd -P) || return 4
    local parent="${TMPDIR:-/tmp}" name work cleanup members again member digest hash_status
    if [[ -n "$output" ]]; then
        parent=$(dirname "$output"); name=$(basename "$output")
        _cs_member_name "$name" >/dev/null || return 4
        [[ -d "$parent" && ! -L "$parent" && ! -L "$output" &&
           ( ! -e "$output" || -f "$output" ) ]] || return 4
        parent=$(cd "$parent" && pwd -P) || return 4
        output="$parent/$name"
    fi
    work=$(mktemp -d "$parent/.dsr-checksums.XXXXXXXX") || return 1
    printf -v cleanup 'rm -f -- %q %q %q %q; rmdir -- %q 2>/dev/null || true' \
        "$work/inventory" "$work/manifest" "$work/normalized" "$work/verify.log" "$work"
    # shellcheck disable=SC2064 # expand now: $cleanup is a %q-quoted command
    trap "$cleanup" EXIT
    trap 'exit 5' HUP INT TERM
    members=$(_cs_select_members "$dir" "$include" "$exclude" "$metadata" "$output" "$work/inventory") || return $?
    : > "$work/manifest" || return 1
    while IFS= read -r member; do
        digest=$(_cs_sha256 "$dir/$member") || {
            hash_status=$?; _cs_log_error "Cannot hash artifact: $member"; return "$hash_status";
        }
        printf '%s  %s\n' "$digest" "$member" >> "$work/manifest" || return 1
    done <<< "$members"
    checksum_manifest_normalize "$work/manifest" > "$work/normalized" || return $?
    # Rehash the entire selection after collecting it; a late producer must
    # not silently change an earlier artifact or add/remove a release name.
    checksum_verify "$work/normalized" "$dir" >/dev/null 2> "$work/verify.log" || {
        hash_status=$?; cat "$work/verify.log" >&2; return "$hash_status";
    }
    again=$(_cs_select_members "$dir" "$include" "$exclude" "$metadata" "$output" "$work/inventory") || return $?
    [[ "$members" == "$again" ]] || { _cs_log_error "Artifact selection changed while hashing"; return 1; }
    if [[ -n "$output" ]]; then
        [[ ! -L "$output" && ( ! -e "$output" || -f "$output" ) ]] || return 4
        if [[ -f "$output" ]] && cmp -s "$work/normalized" "$output"; then
            _cs_log_info "Retaining identical checksum manifest: $output"
            return 0
        fi
        mv -f -- "$work/normalized" "$output" || return 1
    else
        cat "$work/normalized" || return 1
    fi
)

# Verify every record; --strict also enforces complete flat-directory coverage
# under the same selection policy as generation. Syntax errors are exit 4,
# missing/mismatching payloads exit 1, unavailable hash tools exit 3.
# Args: manifest dir [--strict] [--include-metadata]
checksum_verify() (
    [[ $# -ge 2 ]] || return 4
    local manifest="$1" dir="$2" strict=false metadata=false
    shift 2
    while (($#)); do
        case "$1" in --strict) strict=true ;; --include-metadata) metadata=true ;; *) return 4 ;; esac
        shift
    done
    [[ -d "$dir" && ! -L "$dir" ]] || return 4
    dir=$(cd "$dir" && pwd -P) || return 4
    local normalized line expected name actual verified=0 listed='' selected work cleanup canonical_manifest
    normalized=$(checksum_manifest_normalize "$manifest") || return $?
    while IFS= read -r line; do
        expected="${line:0:64}"; name="${line:66}"
        _cs_regular_member "$dir" "$name" || { _cs_log_error "Missing or unsafe artifact: $name"; return 1; }
        actual=$(_cs_sha256 "$dir/$name") || return $?
        [[ "$actual" == "$expected" ]] || { _cs_log_error "Checksum mismatch: $name"; return 1; }
        listed+="$name"$'\n'
        verified=$((verified + 1))
    done <<< "$normalized"
    if $strict; then
        canonical_manifest="$(cd "$(dirname "$manifest")" && pwd -P)/$(basename "$manifest")" || return 4
        work=$(mktemp -d "${TMPDIR:-/tmp}/dsr-checksum-verify.XXXXXXXX") || return 1
        printf -v cleanup 'rm -f -- %q; rmdir -- %q 2>/dev/null || true' "$work/inventory" "$work"
        # shellcheck disable=SC2064 # expand now: $cleanup is a %q-quoted command
        trap "$cleanup" EXIT
        trap 'exit 5' HUP INT TERM
        selected=$(_cs_select_members "$dir" '*' '' "$metadata" "$canonical_manifest" "$work/inventory") || return $?
        [[ "${listed%$'\n'}" == "$selected" ]] || { _cs_log_error "Manifest does not cover the exact release asset set"; return 1; }
    fi
    _cs_log_ok "Verified $verified file(s)"
)

# ============================================================================
# Repository Sync
# ============================================================================

_cs_repo_name() { [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; }

_cs_repo_member() {
    local name
    name=$(_cs_member_name "${1:-}") || return 4
    case "/${name,,}/" in *'/.git/'*) return 4 ;; esac
    printf '%s\n' "$name"
}

# Preserve credential helpers and operator URL mappings, but never let ambient
# Git plumbing redirect writes into another worktree/index. Paths stay literal.
_cs_git() (
    unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE
    unset GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
    unset GIT_CONFIG GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT
    unset GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS
    export GIT_TERMINAL_PROMPT=0 GIT_NO_REPLACE_OBJECTS=1 GIT_LITERAL_PATHSPECS=1
    git -c core.fsmonitor=false -c submodule.recurse=false "$@"
)

# New private checkout owned by this sync invocation. Keep it on failure and
# after an unpushed commit: deleting it would discard the only completed work.
_cs_clone_repo() {
    local repo="$1" destination="$2"
    _cs_repo_name "$repo" && [[ ! -e "$destination" && ! -L "$destination" ]] || return 4
    _cs_is_safe_path "$destination" || return 4
    _cs_git clone --depth 1 --no-recurse-submodules "https://github.com/$repo.git" "$destination" >&2 || return 8
    printf '%s\n' "$destination"
}

# Atomic manifest update, commit ONLY its literal path, and explicitly push
# the current branch when requested (also on an unchanged retry). No force.
# Reject user edits to the target; unrelated staged work is never committed.
# Args: repo_path checksums_content [--commit] [--push] [--checksums-file path]
#       [--release-guard function] (internal audited-sync handoff)
# stdout: one update receipt, including known effects after an admitted failure.
_cs_update_repo_checksums() (
    [[ $# -ge 2 ]] || return 4
    local repo_path="$1" content="$2" commit=false push=false member=SHA256SUMS.txt guard=''
    shift 2
    while (($#)); do
        case "$1" in
            --commit) commit=true; shift ;;
            --push) push=true; shift ;;
            --checksums-file) [[ $# -ge 2 && -n "$2" ]] || return 4; member="$2"; shift 2 ;;
            --release-guard)
                [[ $# -ge 2 && "$2" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]] || return 4
                guard="$2"; declare -F "$guard" >/dev/null || return 4; shift 2 ;;
            *) return 4 ;;
        esac
    done
    if $push && ! $commit; then return 4; fi
    command -v jq >/dev/null || return 3
    [[ -d "$repo_path" && ! -L "$repo_path" ]] || return 4
    repo_path=$(cd "$repo_path" && pwd -P) || return 4
    _cs_is_safe_path "$repo_path" || return 4
    member=$(_cs_repo_member "$member") || return 4
    local top branch='' head='' stage='' normalized full_path parent cursor rest part tracked=false changed=false
    local publish_stage=''
    local committed=false pushed=false push_attempted=false push_status=not-attempted push_code=null
    local commit_attempted=false commit_status=not-attempted commit_code=null previous_head=''
    local commit_candidate='' commit_parents=''
    local update_phase=admission guard_failed=false blocked_phase=''
    # A nonzero Git exit does not erase a completed local write/commit. In
    # particular, a transport failure is not proof the server rejected a push.
    # Report acknowledged effects and uncertain delivery separately; never
    # retry, reset a branch or infer success from a failed transport.
    _cs_update_finish() {
        local code=$?
        trap - EXIT
        trap '' HUP INT TERM
        if [[ -n "$publish_stage" ]]; then
            rm -f -- "$publish_stage/manifest"
            rmdir -- "$publish_stage" 2>/dev/null || true
        fi
        if [[ -n "$stage" ]]; then
            rm -f -- "$stage/input" "$stage/manifest"
            rmdir -- "$stage" 2>/dev/null || true
        fi
        jq -nc --arg path "$repo_path" --arg file "$member" --arg sha "$head" --arg branch "$branch" \
            --arg phase "$update_phase" --arg blocked "$blocked_phase" --arg push_status "$push_status" \
            --arg previous "$previous_head" --arg commit_status "$commit_status" \
            --argjson commit_attempted "$commit_attempted" --argjson commit_code "$commit_code" \
            --argjson code "$code" --argjson changed "$changed" --argjson committed "$committed" \
            --argjson pushed "$pushed" --argjson attempted "$push_attempted" --argjson push_code "$push_code" \
            --argjson guarded "$guard_failed" '
            {checkout:$path,checksums_file:$file,changed:$changed,committed:$committed,pushed:$pushed,
             commit:(if $sha=="" then null else $sha end),branch:$branch,exit_code:$code,
             previous_commit:(if $previous=="" then null else $previous end),
             commit_attempted:$commit_attempted,commit_outcome:$commit_status,commit_exit_code:$commit_code,
             push_attempted:$attempted,push_outcome:$push_status,push_exit_code:$push_code} +
            (if $code==0 then {} else {failed_phase:$phase} end) +
            (if $guarded then {guard_failed:true,blocked_phase:$blocked} else {} end)' || exit 1
        exit "$code"
    }
    trap _cs_update_finish EXIT
    trap 'exit 5' HUP INT TERM
    _cs_update_gate() {
        local phase="$1" gate_rc=0
        update_phase="$phase"
        [[ -z "$guard" ]] || "$guard" "$phase" "$stage/manifest" || gate_rc=$?
        ((gate_rc != 0)) || return 0
        guard_failed=true; blocked_phase="$phase"
        return "$gate_rc"
    }
    top=$(_cs_git -C "$repo_path" rev-parse --show-toplevel) || return 4
    [[ "$top" == "$repo_path" ]] || return 4
    if $commit; then
        head=$(_cs_git -C "$repo_path" rev-parse --verify HEAD) || return 4
        previous_head="$head"
        branch=$(_cs_git -C "$repo_path" symbolic-ref -q HEAD) || return 4
    fi
    # Resolve only directory components, refusing links before creating/writing
    # anything under the requested repository-relative path.
    cursor="$repo_path"; rest="$member"
    while [[ "$rest" == */* ]]; do
        part="${rest%%/*}"; rest="${rest#*/}"; cursor="$cursor/$part"
        [[ ! -L "$cursor" && ( ! -e "$cursor" || -d "$cursor" ) ]] || return 4
    done
    full_path="$repo_path/$member"; parent="$cursor"
    [[ ! -L "$full_path" && ( ! -e "$full_path" || -f "$full_path" ) ]] || return 4
    if _cs_git -C "$repo_path" ls-files --error-unmatch -- "$member" >/dev/null 2>&1; then tracked=true; fi
    if $tracked; then
        _cs_git -C "$repo_path" diff --quiet -- "$member" &&
        _cs_git -C "$repo_path" diff --cached --quiet -- "$member" || {
            _cs_log_error "Checksum destination has uncommitted changes: $member"; return 2;
        }
    elif [[ -e "$full_path" ]]; then
        _cs_log_error "Refusing to replace an untracked checksum file: $member"; return 2
    fi
    # Syntax is checked before even creating missing target directories.
    update_phase=prepare
    stage=$(mktemp -d "$repo_path/.dsr-checksum-update.XXXXXXXX") || return 1
    printf '%s\n' "$content" > "$stage/input" || return 1
    checksum_manifest_normalize "$stage/input" > "$stage/manifest" || return $?
    if [[ ! -f "$full_path" ]] || ! cmp -s "$stage/manifest" "$full_path"; then
        mkdir -p -- "$parent" || return 1
        [[ ! -L "$full_path" && ( ! -e "$full_path" || -f "$full_path" ) ]] || return 4
        # The target subdirectory can be a different mounted filesystem. Stage
        # beside the final path so mv is a rename, not a cross-device copy.
        publish_stage=$(mktemp -d "$parent/.dsr-checksum-output.XXXXXXXX") || return 1
        cp -- "$stage/manifest" "$publish_stage/manifest" || return 1
        cmp -s "$stage/manifest" "$publish_stage/manifest" || return 1
        chmod 644 "$publish_stage/manifest" || return 1
        _cs_update_gate before-write || return $?
        update_phase='write'
        mv -f -- "$publish_stage/manifest" "$full_path" || return 1
        changed=true
    fi
    if $commit && $changed; then
        _cs_update_gate before-commit || return $?
        update_phase='commit-preflight'
        [[ "$(_cs_git -C "$repo_path" rev-parse --verify HEAD)" == "$previous_head" &&
           "$(_cs_git -C "$repo_path" symbolic-ref -q HEAD)" == "$branch" ]] || return 2
        update_phase=stage
        _cs_git -C "$repo_path" add -- "$member" || return 1
        # --only explicitly excludes unrelated staged changes. Do not suppress
        # commit failures (missing identity, rejected hooks, signing failures).
        update_phase=commit
        commit_attempted=true; committed=null; commit_status=uncertain; head=''
        if _cs_git -C "$repo_path" commit --only -m "Update checksums" -- "$member" >&2; then
            commit_code=0
        else
            commit_code=$?; return 1
        fi
        # --only selects Git's temporary index, but a pre-commit hook can add
        # other paths to it. A post-commit hook or another writer can also move
        # HEAD before Git returns. Exit zero alone does not identify our commit.
        # Admit only the exact parent, branch and single literal changed path;
        # preserve unexpected local history rather than pushing or resetting it.
        update_phase='commit-scope'
        commit_candidate=$(_cs_git -C "$repo_path" rev-parse --verify HEAD) || return 1
        commit_parents=$(_cs_git -C "$repo_path" rev-list --parents -n 1 "$commit_candidate") || return 1
        if [[ "$commit_parents" != "$commit_candidate $previous_head" ||
              "$(_cs_git -C "$repo_path" symbolic-ref -q HEAD)" != "$branch" ]]; then
            _cs_log_error 'Git commit ancestry or branch changed; local history retained, no push attempted'
            return 2
        fi
        if ! _cs_git -C "$repo_path" diff-tree --no-commit-id --name-only --no-renames -r -z \
                "$previous_head" "$commit_candidate" -- | (
            changed_path='' trailing_path=''
            IFS= read -r -d '' changed_path && [[ "$changed_path" == "$member" ]] || exit 1
            if IFS= read -r -d '' trailing_path; then exit 1; fi
            [[ -z "$trailing_path" ]]
        ); then
            _cs_log_error 'Git commit changes more than the selected checksum file; local history retained, no push attempted'
            return 2
        fi
        head="$commit_candidate"
        committed=true
        commit_status=acknowledged
    fi
    if $commit; then
        update_phase=verify-commit
        normalized=$(checksum_manifest_normalize "$stage/input") || return 1
        [[ "$(_cs_git -C "$repo_path" show "$head:$member")" == "$normalized" ]] || return 1
    fi
    if $push; then
        _cs_update_gate before-push || return $?
        update_phase='push-preflight'
        [[ "$(_cs_git -C "$repo_path" rev-parse --verify HEAD)" == "$head" &&
           "$(_cs_git -C "$repo_path" symbolic-ref -q HEAD)" == "$branch" ]] || return 2
        # Pin the source commit even if an unrelated local writer moves HEAD
        # during transport. Do not let push.followTags add unselected refs.
        update_phase=push; push_attempted=true; pushed=null; push_status=uncertain
        if _cs_git -C "$repo_path" push --porcelain --no-follow-tags origin "$head:$branch" >&2; then
            push_code=0
        else
            push_code=$?; return 8
        fi
        pushed=true
        push_status=acknowledged
    fi
    return 0
)

# Load shared authentication only for an actual gh operation. Sourceable local
# checksum operations and anonymous HTTP downloads require no credential setup.
# Keep dependency loading and the selected child identity inside this call.
_cs_run_gh() (
    if ! declare -F secrets_run_gh >/dev/null; then
        local module_dir
        module_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || return 3
        # shellcheck source=src/secrets.sh
        source "$module_dir/secrets.sh" || return 3
    fi
    secrets_run_gh "$@"
)

# Only transport failures try another source. A downloaded but malformed
# manifest is fatal, never a reason to select a different set of checksums.
_cs_fetch_manifest() {
    local repo="$1" tag="$2" tool="$3" output="$4" prefer="$5" transport candidate
    local transports=(curl gh)
    [[ "$prefer" != true ]] || transports=(gh curl)
    for candidate in checksums.sha256 SHA256SUMS.txt "${tool}-${tag#v}-SHA256SUMS.txt" checksums.txt; do
        for transport in "${transports[@]}"; do
            command -v "$transport" >/dev/null || continue
            if [[ "$transport" == curl ]]; then
                curl -sSfL --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 60 \
                    "https://github.com/$repo/releases/download/${tag//+/%2B}/$candidate" -o "$output" 2>/dev/null || continue
            else
                _cs_run_gh release download "$tag" --repo "github.com/$repo" --pattern "$candidate" \
                    --output "$output" --clobber 2>/dev/null || continue
            fi
            checksum_manifest_normalize "$output" >/dev/null || return 4
            printf '%s\n' "$candidate"
            return 0
        done
    done
    _cs_log_error "No checksum manifest available for $repo $tag"
    return 7
}

# ============================================================================
# Main Sync Command
# ============================================================================

# Admit the selected audit policy and its retained proof bytes, not merely a
# green count. All filesystem reads stay in the caller-owned audit directory;
# downloaded JSON cannot redirect them to a path of its choosing.
_cs_admit_release_audit() {
    local receipt="$1" root="$2" repo="$3" tag="$4" metadata="$5" mode="$6" aggregate="$7"
    local before records row name hash
    before=$(_cs_sha256 "$receipt") || return 7
    jq -es --arg repo "$repo" --arg tag "$tag" --arg root "$root" --argjson metadata "$metadata" \
        --arg mode "$mode" --arg aggregate "$aggregate" '
        def hash: type=="string" and length==64 and test("^[0-9a-f]{64}$");
        def name: type=="string" and length>0 and .!="." and .!=".." and
            (startswith("-")|not) and (test("[/\\\\:\u0000-\u001f\u007f]")|not);
        length==1 and (.[0]|.kind=="dsr-release-checksum-verification" and .status=="verified" and .exit_code==0 and
            .repository==$repo and .tag==$tag and .output_dir==$root and .checksum_mode==$mode and
            .verification_policy=="sha256-all-eligible-release-assets" and .include_metadata==$metadata and
            .authenticated==false and .source_verified==false and .inventory_stable==true and
            (.eligible_count|type=="number" and floor==. and .>0) and
            .eligible_count==.verified_count and .eligible_count==(.verified_checksums|length) and
            (.verified_checksums|type=="array" and all(.[];name) and (unique|length)==length) and
            .eligible_assets==.verified_checksums and .checksum_errors==[] and .coverage_errors==[] and
            .normalized_manifest==($root+"/checksums.normalized") and (.normalized_manifest_sha256|hash) and
            (.checksum_assets|type=="array" and length>0 and all(.[];
                type=="object" and (.name|name) and (.sha256|hash) and
                (.id|type=="number" and floor==. and .>0) and .path==($root+"/evidence/"+.name) and
                (.scope=="aggregate" or .scope=="sidecar")) and
                (map(.name)|unique|length)==length and (map(.id)|unique|length)==length) and
            (if $mode=="sidecars" then
                $aggregate=="" and
                ([.checksum_assets[]|select(.scope=="sidecar")|.payload]|sort)==(.verified_checksums|sort) and
                all(.checksum_assets[]|select(.scope=="sidecar"); .name==(.payload+".sha256"))
             elif $mode=="aggregate" then
                all(.checksum_assets[];.scope=="aggregate") and
                ($aggregate=="" or [.checksum_assets[].name]==[$aggregate])
             else false end))
    ' "$receipt" >/dev/null || return 7
    [[ ! -L "$root" && ! -L "$root/evidence" ]] || return 7
    records=$(jq -c '.checksum_assets[]' "$receipt") || return 7
    while IFS= read -r row; do
        name=$(jq -r '.name' <<< "$row") || return 7
        hash=$(jq -r '.sha256' <<< "$row") || return 7
        [[ "$(_cs_sha256 "$root/evidence/$name")" == "$hash" ]] || return 7
    done <<< "$records"
    [[ "$(_cs_sha256 "$receipt")" == "$before" ]] || return 7
}

# Scoped only by checksum_sync, never supplied by environment or inferred from
# downloaded paths. Inventory reads cannot be atomic with a later Git/HTTP write;
# recheck at each effect and after delivery, stopping fan-out on any uncertainty.
# The original audit already checked payload bytes. This gate rehashes its small
# proof/selection/export files, not every binary once per downstream effect.
_cs_sync_release_gate() (
    local phase="$1" candidate="${2:-}" check_dir worker='' rc=0
    [[ -n "${_CS_SYNC_AUDIT_PIN:-}" && -d "${_CS_SYNC_WORK:-}/freshness" ]] || return 7
    check_dir=$(mktemp -d "$_CS_SYNC_WORK/freshness/check.XXXXXXXX") || return 1
    _cs_gate_finish() {
        local code=$?
        trap - EXIT
        [[ ! -L "$_CS_SYNC_WORK/freshness.jsonl" &&
           ( ! -e "$_CS_SYNC_WORK/freshness.jsonl" || -f "$_CS_SYNC_WORK/freshness.jsonl" ) ]] || exit 1
        jq -nc --arg phase "$phase" --arg repo "$_CS_SYNC_TARGET" --arg dir "$check_dir" --argjson code "$code" \
            '{phase:$phase,destination:$repo,exit_code:$code,inventory_stable:($code==0),evidence_dir:$dir,
              payloads_reverified:false}' >> "$_CS_SYNC_WORK/freshness.jsonl" || exit 1
        exit "$code"
    }
    _cs_gate_cancel() {
        trap '' HUP INT TERM
        if [[ -n "$worker" ]]; then
            kill -TERM "$worker" 2>/dev/null || true
            wait "$worker" 2>/dev/null || true
        fi
        exit 5
    }
    trap _cs_gate_finish EXIT
    trap _cs_gate_cancel HUP INT TERM
    _cs_gate_local() {
        [[ -z "$candidate" ]] || [[ "$(_cs_sha256 "$candidate")" == "$_CS_SYNC_MANIFEST_PIN" ]] || return 7
        [[ "$(_cs_sha256 "$_CS_SYNC_AUDIT")" == "$_CS_SYNC_AUDIT_PIN" &&
           "$(_cs_sha256 "$_CS_SYNC_WORK/audit/result.json")" == "$_CS_SYNC_AUDIT_PIN" &&
           "$(_cs_sha256 "$_CS_SYNC_WORK/manifest")" == "$_CS_SYNC_MANIFEST_PIN" &&
           "$(_cs_sha256 "$_CS_SYNC_WORK/audit/checksums.normalized")" == "$_CS_SYNC_MANIFEST_PIN" ]] || return 7
        _cs_admit_release_audit "$_CS_SYNC_AUDIT" "$_CS_SYNC_WORK/audit" \
            "$_CS_SYNC_REPO" "$_CS_SYNC_TAG" "$_CS_SYNC_METADATA" "$_CS_SYNC_MODE" "$_CS_SYNC_ASSET" || return 7
    }
    _cs_gate_local || return $?
    bash "$_CS_SYNC_MODULE/release_checksums.sh" --repo "$_CS_SYNC_REPO" --tag "$_CS_SYNC_TAG" \
        --release-id "$_CS_SYNC_RELEASE_ID" --recheck-from "$_CS_SYNC_WORK/audit" \
        --audit-sha256 "$_CS_SYNC_AUDIT_PIN" --output-dir "$check_dir/evidence" \
        "${_CS_SYNC_RECHECK_ARGS[@]}" > "$check_dir/result.json" 2> "$check_dir/diagnostics" &
    worker=$!
    wait "$worker" || rc=$?
    worker=''
    ((rc == 0)) || return "$rc"
    [[ ! -L "$check_dir/result.json" && ! -L "$check_dir/evidence/result.json" ]] || return 7
    cmp -s "$check_dir/result.json" "$check_dir/evidence/result.json" || return 7
    jq -es --slurpfile audit "$_CS_SYNC_AUDIT" --arg pin "$_CS_SYNC_AUDIT_PIN" \
        --arg root "$_CS_SYNC_WORK/audit" --arg output "$check_dir/evidence" '
        length==1 and ($audit|length)==1 and (.[0]|
          .kind=="dsr-release-checksum-inventory-check" and .status=="unchanged" and .exit_code==0 and
          .verification_policy=="unchanged-audited-release-inventory" and .inventory_stable==true and
          .payloads_reverified==false and .authenticated==false and .source_verified==false and
          .audit_sha256==$pin and .audited_output_dir==$root and .output_dir==$output and
          .selection_sha256==$audit[0].selection_sha256 and .repository==$audit[0].repository and
          .tag==$audit[0].tag and .release==$audit[0].release and .expected_release_id==$audit[0].release.id and
          .checksum_mode==$audit[0].checksum_mode and .include_metadata==$audit[0].include_metadata)
    ' "$check_dir/result.json" >/dev/null || return 7
    _cs_gate_local
)

# Publish complete JSON once without replacing any existing evidence. A private
# candidate remains on failure; only a complete candidate gains the final name.
# stdin carries the document, avoiding exec argument limits. This is retained
# process recovery evidence, not a claim of power-loss durability for Git/HTTP.
_cs_retain_sync_json() {
    python3 -I -S -c '
import json, os, re, sys, uuid
root, name = sys.argv[1:]
directory = None
try:
    if (not os.path.isabs(root) or os.path.realpath(root) != root or
            not re.fullmatch(r"(?:result|sync-plan|continuation|target-[1-9][0-9]*\.(?:intent|result))\.json", name)):
        raise ValueError("invalid receipt location")
    data = sys.stdin.buffer.read(64 * 1024 * 1024 + 1)
    if not data or len(data) > 64 * 1024 * 1024:
        raise ValueError("receipt size limit")
    def pairs(items):
        result = {}
        for key, value in items:
            if key in result: raise ValueError("duplicate JSON member")
            result[key] = value
        return result
    def invalid(value):
        raise ValueError("nonfinite JSON value")
    value = json.loads(data, object_pairs_hook=pairs, parse_constant=invalid)
    if not isinstance(value, dict): raise ValueError("receipt is not an object")
    directory = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    candidate = ".sync-result." + uuid.uuid4().hex + ".json"
    descriptor = os.open(candidate, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                         0o600, dir_fd=directory)
    with os.fdopen(descriptor, "wb") as output:
        output.write(data)
        output.flush()
        os.fsync(output.fileno())
    os.link(candidate, name, src_dir_fd=directory, dst_dir_fd=directory, follow_symlinks=False)
    os.fsync(directory)
except (OSError, ValueError, TypeError) as error:
    print("[checksum-sync] Could not retain complete result: " + str(error), file=sys.stderr)
    sys.exit(1)
finally:
    if directory is not None: os.close(directory)
' "$1" "$2"
}

# The parent shell keeps this open-file-description lock for the whole sync,
# including its terminal receipt. Children inherit custody: a killed parent
# cannot authorize a concurrent resumer while an owned Git operation survives.
# Python acquires the lock on the inherited descriptor, not a separately opened
# file whose lock would disappear when the helper exits.
_cs_sync_lease() {
    python3 -I -S -c '
import fcntl, os, stat, sys
try:
    fd = int(sys.argv[1])
    held, named = os.fstat(fd), os.lstat(sys.argv[2])
    if (not stat.S_ISREG(held.st_mode) or held.st_nlink != 1 or
            held.st_uid != os.geteuid() or
            (held.st_dev, held.st_ino) != (named.st_dev, named.st_ino)):
        raise ValueError("unsafe synchronization lease")
    os.fchmod(fd, 0o600)
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except (OSError, ValueError) as error:
    print("[checksum-sync] Cannot hold synchronization lease: " + str(error), file=sys.stderr)
    sys.exit(2)
' "$1" "$2"
}

# Sync checksums to downstream repos after release
# Usage: checksum_sync <tool> <version> [options]
# Options:
#   --artifacts-dir <dir>  Directory with release artifacts
#   --target-repo <repo>   Target repository to update (can repeat)
#   --checksums-file <file> Checksums file in target repo (default: SHA256SUMS.txt)
#   --push                  Push changes to remote
#   --open-issue            Open security review issue instead of auto-merge
#   --dry-run               Show what would be done
checksum_sync() (
    local tool_name='' version='' repo='' artifacts_dir='' manifest='' checksums_file=SHA256SUMS.txt
    local push_changes=false review=false dry_run=false json=false metadata=false prefer=false
    local workspace='' tag='' source_kind='' source_asset='' manifest_sha='' error='' arg option
    local verify_release=false audit_receipt='' audit_worker='' audit_pin=''
    local audit_mode='aggregate' audit_asset='' audit_resume=''
    local sync_plan_pin='' sync_lease=9 plan_options
    local -a audit_args=()
    local _CS_SYNC_AUDIT_PIN='' _CS_SYNC_MANIFEST_PIN='' _CS_SYNC_WORK='' _CS_SYNC_AUDIT=''
    local _CS_SYNC_REPO='' _CS_SYNC_TAG='' _CS_SYNC_METADATA='' _CS_SYNC_MODE='' _CS_SYNC_ASSET=''
    local _CS_SYNC_MODULE='' _CS_SYNC_RELEASE_ID='' _CS_SYNC_TARGET=''
    local -a _CS_SYNC_RECHECK_ARGS=()
    local start_time=$SECONDS synced=0 failed=0 planned=0 issues_opened=0
    local -a target_repos=() results=()
    for arg in "$@"; do [[ "$arg" != --json ]] || json=true; done
    command -v jq >/dev/null || {
        _cs_log_error 'jq is required for checksum sync'
        if $json; then printf '%s\n' '{"status":"error","exit_code":3,"error":"jq is required"}'; fi
        return 3
    }
    command -v python3 >/dev/null || {
        _cs_log_error 'Python 3 is required to retain recoverable checksum sync results'
        if $json; then printf '%s\n' '{"status":"error","exit_code":3,"error":"Python 3 is required"}'; fi
        return 3
    }
    _cs_sync_finish() {
        local code=$? overall=success entries completion result_pin
        local -a audit_json=(--argjson audit '[null]')
        local -a freshness_json=(--argjson freshness '[]')
        trap - EXIT
        if ((code != 0)); then
            overall=error
            ((synced + issues_opened == 0)) || overall=partial
            [[ -n "$error" ]] || error="Checksum sync failed (exit $code)"
        fi
        entries=$(printf '%s\n' "${results[@]}" | jq -s '.') || exit 1
        if ((code != 0)) && jq -e 'any(.[];.changed==true or .pushed==true or .committed==true)' <<< "$entries" >/dev/null; then
            overall=partial
        fi
        if [[ -n "$audit_receipt" && -f "$audit_receipt" && ! -L "$audit_receipt" ]] &&
           { [[ -z "$audit_pin" ]] || [[ "$(_cs_sha256 "$audit_receipt")" == "$audit_pin" ]]; } &&
           jq -es 'length==1 and (.[0]|type=="object")' "$audit_receipt" >/dev/null 2>&1; then
            audit_json=(--slurpfile audit "$audit_receipt")
        fi
        [[ -z "$workspace" || ! -f "$workspace/freshness.jsonl" ]] || freshness_json=(--slurpfile freshness "$workspace/freshness.jsonl")
        completion=$(jq -nc --arg status "$overall" --argjson code "$code" --arg tool "$tool_name" \
                --arg version "$tag" --arg repo "$repo" --arg workspace "$workspace" --arg error "$error" \
                --arg source "$source_kind" --arg asset "$source_asset" --arg digest "$manifest_sha" \
                --argjson duration "$((SECONDS - start_time))" --argjson results "$entries" \
                --argjson synced "$synced" --argjson failed "$failed" --argjson planned "$planned" \
                --argjson issues "$issues_opened" --argjson dry_run "$dry_run" \
                --argjson verified_release "$verify_release" --arg audit_pin "$audit_pin" \
                --arg plan_pin "$sync_plan_pin" \
                "${audit_json[@]}" "${freshness_json[@]}" \
                '{kind:"dsr-checksum-sync-result",schema_version:1,
                  status:$status,exit_code:$code,tool:$tool,version:$version,repository:$repo,
                  workspace:(if $workspace == "" then null else $workspace end),dry_run:$dry_run,
                  result_file:(if $workspace == "" then null else $workspace+"/result.json" end),
                  sync_plan:(if $plan_pin=="" then null else
                    {path:($workspace+"/sync-plan.json"),sha256:$plan_pin} end),
                  source:{kind:$source,asset:$asset,manifest_sha256:$digest},
                  release_verification:$audit[0],
                  release_verification_sha256:(if $audit_pin=="" then null else $audit_pin end),
                  release_freshness:{requested:$verified_release,
                    status:(if ($verified_release|not) then "not-requested"
                      elif $code==0 and ($freshness|length)>0 and all($freshness[];.exit_code==0)
                      then "unchanged" else "stale-or-unconfirmed" end),
                    inventory_stable:($verified_release and $code==0 and ($freshness|length)>0 and all($freshness[];.exit_code==0)),
                    payloads_reverified:false,checks:$freshness},
                  error:(if $error == "" then null else $error end),duration_seconds:$duration,
                  synced:$synced,failed:$failed,planned:$planned,issues_opened:$issues,results:$results}') || exit 1
        if [[ -n "$workspace" ]]; then
            if printf '%s\n' "$completion" | _cs_retain_sync_json "$workspace" result.json; then
                result_pin=$(_cs_sha256 "$workspace/result.json") || exit 1
                _cs_log_info "Sync result: $workspace/result.json (SHA256 $result_pin)"
            else
                ((code != 0)) || code=1
                completion=$(printf '%s\n' "$completion" | jq -c --argjson code "$code" '
                    .exit_code=$code | .status=(if .status=="partial" then "partial" else "error" end) |
                    .result_file=null | .error="Could not retain final sync result; inspect preserved target receipts and checkouts" |
                    .release_freshness.inventory_stable=false |
                    if .release_freshness.requested then .release_freshness.status="stale-or-unconfirmed" else . end') || exit 1
            fi
        fi
        if $json; then printf '%s\n' "$completion" || exit 1; fi
        [[ -z "$workspace" ]] || _cs_log_info "Checksum sync workspace retained: $workspace"
        exit "$code"
    }
    _cs_sync_cancel() {
        trap '' HUP INT TERM
        error='Sync interrupted'
        if [[ -n "$audit_worker" ]]; then
            kill -TERM "$audit_worker" 2>/dev/null || true
            wait "$audit_worker" 2>/dev/null || true
        fi
        exit 5
    }
    trap _cs_sync_finish EXIT
    trap _cs_sync_cancel HUP INT TERM
    while (($#)); do
        case "$1" in
            --tool|-t|--version|-V|--repo|--artifacts-dir|-a|--manifest|--target-repo|-r|--checksums-file)
                [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || { error="Missing value for $1"; return 4; }
                option="$1"
                case "$option" in
                    --tool|-t) tool_name="$2" ;;
                    --version|-V) version="$2" ;;
                    --repo) repo="$2" ;;
                    --artifacts-dir|-a) artifacts_dir="$2" ;;
                    --manifest) manifest="$2" ;;
                    --target-repo|-r) target_repos+=("$2") ;;
                    --checksums-file) checksums_file="$2" ;;
                esac
                shift 2 ;;
            --push) push_changes=true; shift ;;
            --external|--open-issue) review=true; shift ;;
            --dry-run|-n) dry_run=true; shift ;;
            --json) shift ;;
            --include-metadata) metadata=true; shift ;;
            --prefer-gh) prefer=true; shift ;;
            --verify-release) verify_release=true; shift ;;
            --checksum-mode|--checksum-asset|--audit-timeout|--audit-max-asset-bytes|--audit-max-total-bytes|--audit-resume-from)
                [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || { error="Missing value for $1"; return 4; }
                case "$1" in
                    --checksum-mode) audit_mode="$2" ;;
                    --checksum-asset) audit_asset="$2" ;;
                    --audit-resume-from) audit_resume="$2" ;;
                esac
                option="${1/--audit-/--}"
                [[ "$option" == --resume-from ]] || _CS_SYNC_RECHECK_ARGS+=("$option" "$2")
                audit_args+=("$option" "$2"); shift 2 ;;
            --help|-h)
                cat >&2 <<'EOF'
checksum_sync - Sync validated release checksums to downstream repositories
USAGE:
    checksum_sync TOOL VERSION [--repo OWNER/REPO] [options]
    bash src/checksum_sync.sh sync TOOL VERSION [options]
OPTIONS:
    --artifacts-dir DIR      Generate and reverify local release checksums
    --manifest FILE          Use an existing manifest (syntax checked, not authenticated)
    --target-repo OWNER/REPO Downstream destination; repeat for multiple repositories
    --checksums-file PATH    Repository-relative output (default: SHA256SUMS.txt)
    --include-metadata       Include text, SBOM and provenance in local generation
    --prefer-gh              Prefer authenticated GitHub CLI release downloads
    --verify-release         Audit every eligible remote payload before downstream mutation
    --checksum-asset NAME    Exact aggregate for --verify-release (default: conventional aggregates)
    --checksum-mode MODE     aggregate (default) or complete sidecars; requires --verify-release
    --audit-timeout SECONDS  Per-operation audit limit; requires --verify-release
    --audit-max-asset-bytes N Per-payload audit byte limit; requires --verify-release
    --audit-max-total-bytes N Total selected audit byte limit; requires --verify-release
    --audit-resume-from DIR  Recheck retained payloads from an unchanged audit; requires --verify-release
    --push                   Push the checksum commit to the current branch; never force
    --external, --open-issue Open a security review issue instead of committing
    --dry-run                Validate and plan without cloning or writing remote repositories
    --json                   One result with per-target outcomes and retained checkout paths
Local commits and failed checkouts are retained in the reported private workspace.
Every handled completion also retains result.json, even without --json. Keep its
reported SHA256 for checksum_sync.sh recover; recovery never creates a new commit.
Audited sync also retains a pinned sync-plan.json before any destination starts.
recover --plan FILE --plan-sha256 HASH reconciles the entire fan-out; --execute
can continue its safely unattempted destinations with a new audited sync.
Download-only manifests are syntax-validated, not proof of artifact authenticity.
--verify-release cannot use --manifest or --artifacts-dir, bypasses local cached
artifacts, and retains its full audit. --dry-run audits but never changes downstream repos.
--audit-resume-from always creates a new audit and reacquires checksum evidence;
changed release identities or retained verified bytes fail before downstream writes.
EOF
                return 0 ;;
            -*) error="Unknown option: $1"; return 4 ;;
            *)
                if [[ -z "$tool_name" ]]; then tool_name="$1"
                elif [[ -z "$version" ]]; then version="$1"
                else error='Too many positional arguments'; return 4; fi
                shift ;;
        esac
    done
    error='Invalid checksum sync configuration'
    [[ "$tool_name" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ && "$version" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]] || return 4
    [[ "$version" != null && "$version" != v ]] || return 4
    tag="v${version#v}"
    checksums_file=$(_cs_repo_member "$checksums_file") || return 4
    [[ -z "$manifest" || -z "$artifacts_dir" ]] || return 4
    [[ -z "$manifest" || ( -f "$manifest" && ! -L "$manifest" ) ]] || return 4
    [[ -z "$artifacts_dir" || ( -d "$artifacts_dir" && ! -L "$artifacts_dir" ) ]] || return 4
    if $verify_release; then
        [[ -z "$manifest$artifacts_dir" ]] || { error='Release audit cannot use local manifest/artifact inputs'; return 4; }
    else
        ((${#audit_args[@]} == 0)) || { error='Audit options require --verify-release'; return 4; }
    fi
    if [[ -z "$repo" ]]; then
        if declare -F act_get_repo >/dev/null; then
            repo=$(act_get_repo "$tool_name") || return 4
        fi
        [[ -n "$repo" ]] || repo="Dicklesworthstone/$tool_name"
    fi
    _cs_repo_name "$repo" || return 4
    ((${#target_repos[@]} > 0)) || target_repos=("$repo")
    local target key
    local -A seen=()
    local -a unique_targets=()
    for target in "${target_repos[@]}"; do
        _cs_repo_name "$target" || return 4
        key="${target,,}"
        [[ -z "${seen[$key]:-}" ]] || continue
        seen["$key"]=1; unique_targets+=("$target")
    done
    error=''
    local root="${TMPDIR:-/tmp}"
    root=$(cd "$root" && pwd -P) || return 4
    _cs_is_safe_path "$root" || { error='Protected temporary root'; return 4; }
    if [[ -n "$audit_resume" ]]; then
        local resume_root
        resume_root=$(cd "$audit_resume" && pwd -P) || { error='Resume audit directory is unavailable'; return 4; }
        [[ "$root" != "$resume_root" && "$root" != "$resume_root/"* ]] || {
            error='Sync workspace must be outside retained audit evidence'; return 4;
        }
    fi
    workspace=$(mktemp -d "$root/dsr-checksum-sync.XXXXXXXX") || return 1
    workspace=$(cd "$workspace" && pwd -P) || return 1
    if $verify_release; then
        # The function already owns a subshell, so this descriptor cannot
        # replace the source caller's fd. Fixed allocation also supports Bash
        # 4.0, before the exec {variable} descriptor-allocation syntax.
        exec 9> "$workspace/.sync.lock" || return 1
        _cs_sync_lease "$sync_lease" "$workspace/.sync.lock" || return $?
    fi
    local content='' candidate state_dir="${DSR_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/dsr}"
    if ! $verify_release && [[ -z "$artifacts_dir" && -z "$manifest" ]]; then
        for candidate in "$state_dir/releases/$tool_name/$tag" "$state_dir/artifacts/$tool_name/$tag" "/tmp/dsr-release-$tool_name-$tag"; do
            [[ -d "$candidate" && ! -L "$candidate" ]] || continue
            artifacts_dir="$candidate"; break
        done
    fi
    if $verify_release; then
        source_kind=release_audit
        local module_dir audit_status=0 audited_manifest_sha
        module_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || return 3
        $metadata && audit_args+=(--include-metadata)
        $metadata && _CS_SYNC_RECHECK_ARGS+=(--include-metadata)
        # The child owns its network process group. Keep the PID only in this
        # invocation so cancellation never signals anything restored from disk.
        bash "$module_dir/release_checksums.sh" --repo "$repo" --tag "$tag" \
            --output-dir "$workspace/audit" "${audit_args[@]}" \
            > "$workspace/audit-result.json" 2> "$workspace/audit.log" &
        audit_worker=$!
        wait "$audit_worker" || audit_status=$?
        audit_worker=''
        if ! jq -es --argjson code "$audit_status" '
            length==1 and (.[0]|type=="object" and .kind=="dsr-release-checksum-verification" and
                .exit_code==$code and .status==(if $code==0 then "verified" else "error" end))
        ' "$workspace/audit-result.json" >/dev/null 2>&1; then
            error='Release audit did not return a consistent completion receipt'; return 7
        fi
        audit_receipt="$workspace/audit-result.json"
        ((audit_status == 0)) || { error='Release checksum audit failed; no downstream mutation attempted'; return "$audit_status"; }
        if ! _cs_admit_release_audit "$audit_receipt" "$workspace/audit" "$repo" "$tag" \
            "$metadata" "$audit_mode" "$audit_asset" || ! cmp -s "$audit_receipt" "$workspace/audit/result.json"; then
            error='Release audit does not prove the selected complete checksum coverage'; return 7
        fi
        audited_manifest_sha=$(jq -r '.normalized_manifest_sha256' "$audit_receipt") || return 7
        audit_pin=$(_cs_sha256 "$audit_receipt") || return 7
        [[ "$(_cs_sha256 "$workspace/audit/checksums.normalized")" == "$audited_manifest_sha" ]] || {
            error='Audited checksum export changed'; return 7;
        }
        checksum_manifest_normalize "$workspace/audit/checksums.normalized" > "$workspace/manifest" || return 7
        if [[ "$(_cs_sha256 "$workspace/manifest")" != "$audited_manifest_sha" ]] || \
           ! jq -Rse --slurpfile audit "$audit_receipt" '
                (split("\n")|map(select(length>0)|.[66:]))==$audit[0].verified_checksums
            ' "$workspace/manifest" >/dev/null || \
           ! checksum_verify "$workspace/manifest" "$workspace/audit/artifacts"; then
            error='Audited checksum handoff differs from its verified payloads'; return 7
        fi
        source_asset=$(jq -r '.checksum_assets|map(.name)|join(",")' "$audit_receipt") || return 7
        source_kind=verified_release_assets
    elif [[ -n "$artifacts_dir" ]]; then
        source_kind=local_artifacts
        _cs_log_info "Generating checksums from: $artifacts_dir"
        local -a generate_args=()
        $metadata && generate_args+=(--include-metadata)
        checksum_generate "$artifacts_dir" --output "$workspace/manifest" "${generate_args[@]}" || {
            local rc=$?; error='Local artifact checksum generation failed'; return "$rc";
        }
    elif [[ -n "$manifest" ]]; then
        source_kind=provided_manifest
        checksum_manifest_normalize "$manifest" > "$workspace/manifest" || { error='Invalid provided manifest'; return 4; }
    else
        source_kind=release_manifest
        source_asset=$(_cs_fetch_manifest "$repo" "$tag" "$tool_name" "$workspace/download" "$prefer") || {
            local rc=$?; error='Release checksum download or validation failed'; return "$rc";
        }
        checksum_manifest_normalize "$workspace/download" > "$workspace/manifest" || return 4
    fi
    content=$(cat "$workspace/manifest") || return 1
    manifest_sha=$(_cs_sha256 "$workspace/manifest") || return $?
    if $verify_release && [[ "$manifest_sha" != "$audited_manifest_sha" ]]; then
        error='Audited checksum manifest changed during selection'; return 7
    fi
    if $verify_release; then
        _CS_SYNC_AUDIT_PIN="$audit_pin"; _CS_SYNC_MANIFEST_PIN="$manifest_sha"
        _CS_SYNC_WORK="$workspace"; _CS_SYNC_AUDIT="$audit_receipt"
        _CS_SYNC_REPO="$repo"; _CS_SYNC_TAG="$tag"; _CS_SYNC_METADATA="$metadata"
        _CS_SYNC_MODE="$audit_mode"; _CS_SYNC_ASSET="$audit_asset"; _CS_SYNC_MODULE="$module_dir"
        _CS_SYNC_RELEASE_ID=$(jq -er '.release.id' "$audit_receipt") || return 7
        mkdir "$workspace/freshness" || return 1
        # Freeze the complete fan-out before its first effect. A terminal
        # result may never be written after SIGKILL; absent target intent is
        # now distinguishable from an interrupted, potentially delivered one.
        plan_options=$(printf '%s\n' "${_CS_SYNC_RECHECK_ARGS[@]}" | jq -Rsc 'split("\n")|map(select(length>0))') || return 1
        if ! printf '%s\n' "${unique_targets[@]}" | jq -Rsc \
            --arg root "$workspace" --arg tool "$tool_name" --arg repo "$repo" --arg tag "$tag" \
            --arg member "$checksums_file" --arg audit "$audit_pin" --arg manifest "$manifest_sha" \
            --argjson push "$push_changes" --argjson review "$review" --argjson dry "$dry_run" \
            --argjson options "$plan_options" '
            {kind:"dsr-checksum-sync-plan",schema_version:1,workspace:$root,tool:$tool,
             repository:$repo,tag:$tag,checksums_file:$member,push:$push,review:$review,dry_run:$dry,
             audit_sha256:$audit,manifest_sha256:$manifest,audit_options:$options,
             targets:(split("\n")|map(select(length>0)))}' |
            _cs_retain_sync_json "$workspace" sync-plan.json; then
            error='Could not retain complete sync plan; no downstream destination was attempted'; return 1
        fi
        sync_plan_pin=$(_cs_sha256 "$workspace/sync-plan.json") || return 1
        _cs_log_info "Sync plan retained: $workspace/sync-plan.json (SHA256 $sync_plan_pin)"
    fi
    local index=0 checkout receipt rc action entry issue_url body
    for target in "${unique_targets[@]}"; do
        index=$((index + 1)); rc=0; receipt='{}'; checkout=''; action=update
        _CS_SYNC_TARGET="$target"
        if $verify_release; then
            [[ "$(_cs_sha256 "$workspace/sync-plan.json")" == "$sync_plan_pin" ]] || {
                error='Sync plan changed before downstream intent'; return 7;
            }
            if ! jq -nc --arg pin "$sync_plan_pin" --arg repo "$target" --argjson index "$index" \
                '{kind:"dsr-checksum-sync-target-intent",schema_version:1,plan_sha256:$pin,index:$index,repo:$repo}' |
                _cs_retain_sync_json "$workspace" "target-$index.intent.json"; then
                error='Could not retain downstream intent; destination was not attempted'; return 1
            fi
            _cs_sync_release_gate before-target || rc=$?
            if ((rc != 0)); then
                error='Release freshness could not be confirmed before downstream update'
                entry=$(jq -nc --arg repo "$target" --argjson code "$rc" --arg pin "$sync_plan_pin" --argjson index "$index" \
                    '{repo:$repo,action:"blocked",status:"error",exit_code:$code,checkout:null,blocked_phase:"before-target",
                      plan_sha256:$pin,index:$index}') || return 1
                results+=("$entry"); failed=$((failed + 1))
                printf '%s\n' "$entry" | _cs_retain_sync_json "$workspace" "target-$index.result.json" || return 1
                return "$rc"
            fi
        fi
        if $dry_run; then
            action=planned; planned=$((planned + 1))
            _cs_log_info "[dry-run] Would update $checksums_file in $target"
        elif $review; then
            action=issue_opened
            body=$(printf '## Checksum review: %s %s\n\nManifest SHA256: `%s`\n\nSource: %s\n\nValidate against the official release before accepting.\n\n```text\n%s\n```\n' \
                "$tool_name" "$tag" "$manifest_sha" "$source_kind" "$content") || return 1
            if ! command -v gh >/dev/null; then rc=3
            else
                if $verify_release; then _cs_sync_release_gate before-issue || rc=$?; fi
                if ((rc == 0)); then
                    if issue_url=$(_cs_run_gh issue create --repo "github.com/$target" \
                        --title "Security Review: Update checksums for $tool_name $tag" --body "$body" 2> "$workspace/target-$index.log"); then
                        receipt=$(jq -nc --arg url "$issue_url" '{issue_url:$url}') || return 1
                        issues_opened=$((issues_opened + 1))
                    else rc=$?; fi
                fi
            fi
        else
            checkout="$workspace/target-$index"
            if ! _cs_clone_repo "$target" "$checkout" > "$workspace/target-$index.path" 2> "$workspace/target-$index.log"; then
                rc=8; action=clone
            else
                local -a update_args=(--commit --checksums-file "$checksums_file")
                $push_changes && update_args+=(--push)
                $verify_release && update_args+=(--release-guard _cs_sync_release_gate)
                receipt=$(_cs_update_repo_checksums "$checkout" "$content" "${update_args[@]}" 2>> "$workspace/target-$index.log") || rc=$?
                ((rc != 0)) || synced=$((synced + 1))
            fi
        fi
        if $verify_release && ((rc == 0)); then
            _cs_sync_release_gate after-target || rc=$?
        fi
        if ((rc != 0)); then
            failed=$((failed + 1))
            jq -es 'length==1 and (.[0]|type=="object")' <<< "$receipt" >/dev/null 2>&1 || receipt='{}'
            _cs_log_error "$action failed for $target (exit $rc); checkout/logs retained"
        fi
        entry=$(jq -nc --arg repo "$target" --arg action "$action" --arg path "$checkout" \
            --argjson code "$rc" --argjson receipt "$receipt" --arg pin "$sync_plan_pin" --argjson index "$index" \
            '$receipt + {repo:$repo,action:$action,status:(if $code == 0 then "success" else "error" end),
              exit_code:$code,checkout:(if $path == "" then null else $path end)} +
              (if $pin=="" then {} else {plan_sha256:$pin,index:$index} end)') || return 1
        results+=("$entry")
        if ! printf '%s\n' "$entry" | _cs_retain_sync_json "$workspace" "target-$index.result.json"; then
            error='Could not retain downstream outcome; later destinations were not attempted'
            return 1
        fi
        if $verify_release && ((rc != 0)); then
            error='Audited downstream update failed; later destinations were not attempted'
            return "$rc"
        fi
    done
    _cs_log_info "Checksum sync: $synced updated, $issues_opened review issues, $planned planned, $failed failed"
    ((failed == 0)) || { error='One or more downstream updates failed'; return 1; }
    return 0
)

# JSON output wrapper
checksum_sync_json() (
    command -v jq >/dev/null || { checksum_sync --json "$@"; return $?; }
    local stage cleanup root code=0
    root=$(cd "${TMPDIR:-/tmp}" && pwd -P) || return 4
    if ! _cs_is_safe_path "$root"; then checksum_sync --json "$@"; return $?; fi
    stage=$(mktemp -d "$root/dsr-checksum-json.XXXXXXXX") || return 1
    printf -v cleanup 'rm -f -- %q %q; rmdir -- %q 2>/dev/null || true' "$stage/result" "$stage/log" "$stage"
    # shellcheck disable=SC2064 # expand now: $cleanup is a %q-quoted command
    trap "$cleanup" EXIT
    trap 'exit 5' HUP INT TERM
    checksum_sync --json "$@" > "$stage/result" 2> "$stage/log" || code=$?
    jq -ce -s --rawfile output "$stage/log" '
        if length == 1 and (.[0] | type == "object") then .[0] + {output:$output}
        else error("invalid sync result") end' "$stage/result" || return 1
    return "$code"
)

# The public CLI uses these same engines, including the standalone sync
# process that forwards cancellation to its separately owned audit worker.
# Receipts are read through pipes, never packed into an exec argument.
_cs_cli_execute() {
    local module_dir
    module_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || return 3
    command -v python3 >/dev/null || {
        _cs_log_error 'Python 3 is required for release checksum commands'
        return 3
    }
    exec python3 -I - "$module_dir" "$@" <<'PY'
import datetime
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time
import uuid

module = Path(sys.argv[1])
json_mode, dry_run = sys.argv[2] == 'true', sys.argv[3] == 'true'
version = sys.argv[4]
action = sys.argv[5] if len(sys.argv) > 5 else 'help'
arguments = sys.argv[6:]
started = time.monotonic()
started_at = datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
child = None
interrupted = False
HELP = '''dsr release checksums - Audit, synchronize, and recover release checksums

USAGE:
    dsr release checksums audit --repo OWNER/REPO --tag vVERSION [options]
    dsr release checksums sync TOOL VERSION --repo OWNER/REPO [options]
    dsr release checksums recover --result FILE --result-sha256 SHA256
        --target-repo OWNER/REPO --output-dir NEW_DIRECTORY [--push]
    dsr release checksums recover --plan FILE --plan-sha256 SHA256
        --output-dir NEW_DIRECTORY [--execute [--push]]

audit checks every eligible release payload and retains its complete evidence.
sync accepts local manifests/artifacts, or --verify-release for a complete audit
before downstream commits. Repeat --target-repo for multiple destinations.
Remote writes require explicit --push or --external; without either, sync retains
local commits. --external creates review issues. --repo is required for sync.
recover uses an independently held result/plan digest and preserves prior evidence.
Without --push/--execute it reconciles state; it does not deliver new commits.

Global --dry-run maps audit to local preflight without network or audit output;
sync validates and plans (with --verify-release it still downloads audit evidence).
Recovery has no dry-run: omit --push/--execute for reconciliation with local receipts.
Each action's --help lists its engine options. Plain output is one engine receipt;
--json wraps that exact receipt in details.receipt. Checksums do not authenticate
the publisher or source. Retained result_file and sync_plan paths remain the
authority for recovery; do not pin the outer CLI envelope instead.
'''

class Failure(Exception):
    def __init__(self, message, code=4):
        super().__init__(message)
        self.code = code

def stop(signum, frame):
    global interrupted
    interrupted = True
    if child is not None and child.poll() is None:
        try:
            child.send_signal(signal.SIGTERM)
        except ProcessLookupError:
            pass

for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
    signal.signal(sig, stop)

def pairs(items):
    result = {}
    for key, value in items:
        if key in result:
            raise ValueError('duplicate checksum result member')
        result[key] = value
    return result

def emit(details, code, raw=None):
    if json_mode:
        result = dict(command='release-checksums', status='success' if code == 0 else
                      ('partial' if details.get('receipt', {}).get('status') == 'partial' else 'error'),
                      exit_code=code, run_id=str(uuid.uuid4()), started_at=started_at,
                      duration_ms=int((time.monotonic() - started) * 1000), tool='dsr', version=version,
                      details=dict(details, action=action))
        print(json.dumps(result, sort_keys=True, separators=(',', ':')))
    elif raw is not None:
        sys.stdout.buffer.write(raw)
    else:
        print(json.dumps(dict(details, action=action), sort_keys=True, separators=(',', ':')))

try:
    if action in ('help', '--help', '-h'):
        if json_mode:
            emit(dict(status='help', help=HELP), 0)
        else:
            print(HELP, file=sys.stderr, end='')
        sys.exit(0)
    if action not in ('audit', 'sync', 'recover'):
        raise Failure('Unknown release checksum action: ' + action)
    # This boundary rejects ambiguous public input before any engine can
    # create a workspace or mutate a downstream repository. Preserve exact
    # values; only normalize known spelling aliases and global dry-run.
    values = {
        'audit': {'--repo', '--tag', '--release-id', '--checksum-asset', '--checksum-mode',
                  '--output-dir', '--resume-from', '--recheck-from', '--audit-sha256',
                  '--timeout', '--max-asset-bytes', '--max-total-bytes'},
        'sync': {'--tool', '--version', '--repo', '--artifacts-dir', '--manifest', '--target-repo',
                 '--checksums-file', '--checksum-mode', '--checksum-asset', '--audit-timeout',
                 '--audit-max-asset-bytes', '--audit-max-total-bytes', '--audit-resume-from'},
        'recover': {'--result', '--result-sha256', '--target-repo', '--output-dir', '--timeout',
                    '--plan', '--plan-sha256'},
    }[action]
    flags = {
        'audit': {'--preflight', '--include-metadata'},
        'sync': {'--push', '--external', '--include-metadata', '--prefer-gh', '--verify-release'},
        'recover': {'--push', '--execute'},
    }[action]
    aliases = {'-h': '--help', '-n': '--dry-run'}
    if action == 'sync':
        aliases.update({'-t': '--tool', '-V': '--version', '-a': '--artifacts-dir',
                        '-r': '--target-repo', '--open-issue': '--external'})
    forwarded, seen, positional = [], set(), []
    index = 0
    help_requested = False
    while index < len(arguments):
        argument = arguments[index]
        key, separator, inline = argument.partition('=')
        key = aliases.get(key, key)
        if key.startswith('-'):
            if key not in values | flags | {'--help', '--dry-run'}:
                raise Failure('Unknown option for ' + action + ': ' + key)
            if key in seen and not (action == 'sync' and key == '--target-repo'):
                raise Failure('Duplicate checksum option: ' + key)
            seen.add(key)
            if key in values:
                if not separator:
                    index += 1
                    if index >= len(arguments):
                        raise Failure('Missing value for ' + key)
                    inline = arguments[index]
                if not inline or inline.startswith('-'):
                    raise Failure('Missing value for ' + key)
                forwarded.extend((key, inline))
            else:
                if separator:
                    raise Failure('Flag does not take a value: ' + key)
                if key == '--dry-run':
                    dry_run = True
                elif key == '--help':
                    help_requested = True
                    forwarded.append(key)
                else:
                    forwarded.append(key)
        else:
            if action != 'sync' or len(positional) >= 2:
                raise Failure('Unexpected positional checksum argument')
            positional.append(argument)
            forwarded.append(argument)
        index += 1
    if action == 'sync':
        if positional and ('--tool' in seen or '--version' in seen):
            raise Failure('Use positional TOOL VERSION or --tool/--version, not both')
        if not help_requested and '--repo' not in seen:
            raise Failure('Checksum sync requires an explicit --repo OWNER/REPO')
        forwarded.append('--json')
    if dry_run and not help_requested:
        if action == 'recover':
            raise Failure('Recovery has no dry-run; omit --push/--execute to reconcile without delivery')
        if action == 'audit':
            if '--preflight' not in seen:
                forwarded.append('--preflight')
        else:
            forwarded.append('--dry-run')
    command = ['bash', str(module / {'audit': 'release_checksums.sh',
               'sync': 'checksum_sync.sh', 'recover': 'checksum_sync_recover.sh'}[action])]
    if action == 'sync':
        command.append('sync')
    command.extend(forwarded)
    if interrupted:
        raise Failure('Release checksum command interrupted before launch', 5)
    environment = {key: value for key, value in os.environ.items()
                   if not key.startswith('BASH_FUNC_') and key not in ('BASH_ENV', 'ENV')}
    child = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                             env=environment, start_new_session=True)
    if interrupted:
        stop(signal.SIGTERM, None)
    output, _ = child.communicate()
    code = child.returncode
    if code < 0:
        raise Failure('Release checksum command interrupted before a complete receipt', 5)
    if help_requested and code == 0:
        if json_mode:
            emit(dict(status='help', help=output.decode('utf-8')), 0)
        else:
            sys.stderr.buffer.write(output)
        sys.exit(0)
    try:
        receipt = json.loads(output, object_pairs_hook=pairs,
                            parse_constant=lambda _: (_ for _ in ()).throw(ValueError('nonfinite result')))
    except (ValueError, UnicodeError) as error:
        raise Failure('Checksum engine did not return one complete JSON receipt', code or 7) from error
    expected = {'audit': {'dsr-release-checksum-verification', 'dsr-release-checksum-inventory-check'},
                'sync': {'dsr-checksum-sync-result'},
                'recover': {'dsr-checksum-delivery-recovery', 'dsr-checksum-sync-continuation'}}[action]
    if (not isinstance(receipt, dict) or receipt.get('kind') not in expected or
            type(receipt.get('exit_code')) is not int or receipt['exit_code'] != code):
        raise Failure('Checksum receipt identity or exit code contradicts the selected engine', 7)
    emit(dict(status=receipt['status'], authenticated=False, source_verified=False,
              dry_run=bool(receipt.get('dry_run') or receipt.get('preflight')), receipt=receipt), code, output)
    sys.exit(code)
except (Failure, OSError, ValueError, TypeError, KeyError) as error:
    code = getattr(error, 'code', 7)
    print('[release-checksums] ' + str(error), file=sys.stderr)
    emit(dict(status='error', error=str(error), authenticated=False, source_verified=False), code)
    sys.exit(code)
finally:
    if child is not None and child.poll() is None:
        child.send_signal(signal.SIGTERM)
        child.wait()
PY
}

# ============================================================================
# Exports
# ============================================================================

if [[ "${_DSR_CLI_PRIVATE_FUNCTIONS:-}" != true ]]; then  # private inside the dsr CLI (see dsr)
export -f checksum_manifest_normalize checksum_generate checksum_verify checksum_sync checksum_sync_json
fi

# Standalone entry point as well as a sourceable module. No release or remote
# mutation occurs merely by sourcing this file.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    command="${1:-}"; shift 2>/dev/null || true
    case "$command" in
        _cli) _cs_cli_execute "$@" ;;
        generate) checksum_generate "$@" ;;
        verify) checksum_verify "$@" ;;
        normalize) checksum_manifest_normalize "$@" ;;
        verify-release)
            module_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || exit 3
            exec bash "$module_dir/release_checksums.sh" "$@" ;;
        recover)
            module_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || exit 3
            exec bash "$module_dir/checksum_sync_recover.sh" "$@" ;;
        sync)
            # Forward cancellation from the public CLI PID to its sourceable
            # worker group, including Bash's function-subshell layer. The
            # worker in turn reaps the separately owned audit transport.
            set -m
            checksum_sync "$@" & sync_worker=$!
            trap 'trap "" HUP INT TERM; kill -TERM -- "-$sync_worker" 2>/dev/null || true; wait "$sync_worker" 2>/dev/null || true; exit 5' HUP INT TERM
            sync_status=0
            wait "$sync_worker" || sync_status=$?
            trap - HUP INT TERM
            exit "$sync_status" ;;
        *) printf 'Usage: checksum_sync.sh {generate|verify|verify-release|normalize|sync|recover} [arguments]\n' >&2; exit 4 ;;
    esac
    exit $?
fi
