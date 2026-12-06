#!/usr/bin/env bash
# signing.sh - Minisign key management and artifact signing for dsr
#
# Usage:
#   source signing.sh
#   signing_init           # Generate new keypair (interactive)
#   signing_check          # Verify keypair is configured
#   signing_sign <file>    # Sign a file
#   signing_verify <file>  # Verify a signature
#
# Storage:
#   Private key: ~/.config/dsr/secrets/minisign.key (chmod 600)
#   Public key:  ~/.config/dsr/minisign.pub

set -uo pipefail

# Key paths (relative to DSR_CONFIG_DIR)
SIGNING_SECRETS_DIR="${DSR_CONFIG_DIR:-$HOME/.config/dsr}/secrets"
SIGNING_PRIVATE_KEY="${DSR_MINISIGN_KEY:-$SIGNING_SECRETS_DIR/minisign.key}"
SIGNING_PUBLIC_KEY="${DSR_CONFIG_DIR:-$HOME/.config/dsr}/minisign.pub"

# Colors for output (if not disabled)
if [[ -z "${NO_COLOR:-}" && -t 2 ]]; then
    _SIGN_RED=$'\033[0;31m'
    _SIGN_GREEN=$'\033[0;32m'
    _SIGN_YELLOW=$'\033[0;33m'
    _SIGN_BLUE=$'\033[0;34m'
    _SIGN_NC=$'\033[0m'
else
    _SIGN_RED='' _SIGN_GREEN='' _SIGN_YELLOW='' _SIGN_BLUE='' _SIGN_NC=''
fi

_sign_log_info()  { echo "${_SIGN_BLUE}[signing]${_SIGN_NC} $*" >&2; }
_sign_log_ok()    { echo "${_SIGN_GREEN}[signing]${_SIGN_NC} $*" >&2; }
_sign_log_warn()  { echo "${_SIGN_YELLOW}[signing]${_SIGN_NC} $*" >&2; }
_sign_log_error() { echo "${_SIGN_RED}[signing]${_SIGN_NC} $*" >&2; }

# Check if minisign is installed
# Returns: 0 if installed, 3 if not
signing_require_minisign() {
    if ! command -v minisign &>/dev/null; then
        _sign_log_error "minisign not found."
        _sign_log_info "Install: brew install minisign (macOS) or apt install minisign (Ubuntu)"
        _sign_log_info "Or: cargo install minisign"
        return 3
    fi
    return 0
}

# Check if signing is properly configured
# Usage: signing_check [--json]
# Returns: 0 if valid keypair exists, 3 if not
# shellcheck disable=SC2120  # CLI dispatcher passes optional --json from dsr.
signing_check() {
    local json_mode=false
    [[ "${1:-}" == "--json" ]] && json_mode=true

    signing_require_minisign || return 3

    local private_exists=false
    local public_exists=false
    local private_perms=""
    local valid=false

    # Check private key
    if [[ -f "$SIGNING_PRIVATE_KEY" ]]; then
        private_exists=true
        private_perms=$(stat -c '%a' "$SIGNING_PRIVATE_KEY" 2>/dev/null || stat -f '%Lp' "$SIGNING_PRIVATE_KEY" 2>/dev/null)
    fi

    # Check public key
    if [[ -f "$SIGNING_PUBLIC_KEY" ]]; then
        public_exists=true
    fi

    local public_valid=false
    if $public_exists && signing_public_key_token "$SIGNING_PUBLIC_KEY" >/dev/null; then
        public_valid=true
    fi
    if $private_exists && $public_valid && [[ "$private_perms" == "600" &&
        -s "$SIGNING_PRIVATE_KEY" && ! -L "$SIGNING_PRIVATE_KEY" &&
        ! "$SIGNING_PRIVATE_KEY" -ef "$SIGNING_PUBLIC_KEY" ]]; then
        valid=true
    fi

    if $json_mode; then
        jq -nc \
            --argjson valid "$valid" \
            --arg private_path "$SIGNING_PRIVATE_KEY" \
            --argjson private_exists "$private_exists" \
            --arg private_perms "$private_perms" \
            --arg public_path "$SIGNING_PUBLIC_KEY" \
            --argjson public_exists "$public_exists" \
            '{
                valid: $valid,
                private_key: {
                    path: $private_path,
                    exists: $private_exists,
                    permissions: $private_perms
                },
                public_key: {
                    path: $public_path,
                    exists: $public_exists
                }
            }'
    else
        _sign_log_info "Private key: $SIGNING_PRIVATE_KEY"
        if $private_exists; then
            if [[ "$private_perms" == "600" ]]; then
                _sign_log_ok "  Status: exists (permissions: $private_perms)"
            else
                _sign_log_warn "  Status: exists (permissions: $private_perms - should be 600)"
            fi
        else
            _sign_log_warn "  Status: not found"
        fi

        _sign_log_info "Public key: $SIGNING_PUBLIC_KEY"
        if $public_valid; then
            _sign_log_ok "  Status: exists"
        elif $public_exists; then
            _sign_log_warn "  Status: invalid public key"
        else
            _sign_log_warn "  Status: not found"
        fi
    fi

    $valid && return 0 || return 3
}

_signing_init_error() {
    _SIGNING_INIT_ERROR="${_SIGNING_INIT_ERROR:+$_SIGNING_INIT_ERROR; }$*"
    _sign_log_error "$*"
}

# Resolve existing parent aliases without creating anything, including when a
# preview names a not-yet-created configuration tree. The leaf is never followed.
_signing_init_path() {
    local path="$1" parent leaf part suffix="" resolved
    [[ -n "$path" && "$path" != */ && "$path" != *[[:cntrl:]]* ]] || return 4
    leaf=$(basename -- "$path") || return 4
    [[ "$leaf" != . && "$leaf" != .. ]] || return 4
    parent=$(dirname -- "$path") || return 4
    while [[ ! -d "$parent" ]]; do
        [[ ! -e "$parent" && ! -L "$parent" ]] || return 4
        part=$(basename -- "$parent") || return 4
        [[ "$part" != .. && "$part" != / ]] || return 4
        [[ "$part" == . ]] || suffix="/$part$suffix"
        parent=$(dirname -- "$parent") || return 4
    done
    resolved=$(CDPATH='' cd -P -- "$parent" && pwd -P) || return 4
    printf '%s%s/%s\n' "${resolved%/}" "$suffix" "$leaf"
}

_signing_init_stat() {
    stat -c '%d:%i:%u:%g:%a' -- "$1" 2>/dev/null || stat -f '%d:%i:%u:%g:%Lp' "$1"
}

# These helpers share signing_init's local transaction arrays. Each destination
# has its own lease, so custom private-key paths cannot evade mutual exclusion.
_signing_init_original_matches() {
    local index="$1" path="${sign_paths[$1]}"
    if [[ -n "${sign_before[index]}" ]]; then
        [[ -f "$path" && ! -L "$path" &&
           "$(_signing_init_stat "$path")" == "${sign_before[index]}" ]] &&
            cmp -s "$path" "${sign_stages[index]}/original"
    else
        [[ ! -e "$path" && ! -L "$path" ]]
    fi
}

_signing_init_candidate_matches() {
    local index="$1" path="${sign_paths[$1]}"
    [[ -f "$path" && ! -L "$path" &&
       "$(_signing_init_stat "$path")" == "${sign_candidates[index]}" ]] &&
        cmp -s "$path" "${sign_stages[index]}/expected"
}

_signing_init_apply() {
    local index path lock stage stamp generation="" backup metadata
    stamp=$(date -u +%Y%m%dT%H%M%SZ) || {
        _signing_init_error "Could not timestamp signing backups"; return 1;
    }
    for index in 0 1; do
        path="${sign_paths[index]}"
        lock="$path.init.lock"
        if ! (umask 077; mkdir -- "$lock"); then
            _signing_init_error "Cannot acquire $lock; inspect any active or interrupted initialization before retrying"
            [[ -e "$lock" || -L "$lock" ]] && return 2
            return 1
        fi
        sign_locks[index]="$lock"
        if ! (umask 077; printf '%s\n' "${BASHPID:-$$}" > "$lock/owner") ||
           ! sign_stages[index]=$(mktemp -d "$lock/stage.XXXXXXXX"); then
            _signing_init_error "Could not prepare private key staging for $path"; return 1
        fi
        [[ -n "$generation" ]] || generation="${sign_stages[index]##*/}"
    done

    # Preserve both originals before generation or replacement. A complete
    # copied inode is published with an exclusive link, never cp to a backup
    # pathname: an occupied name (including a symlink) cannot be overwritten.
    for index in 0 1; do
        path="${sign_paths[index]}" stage="${sign_stages[index]}"
        if [[ -L "$path" || ( -e "$path" && ! -f "$path" ) ]] ||
           [[ "${sign_paths[0]}" -ef "${sign_paths[1]}" ]]; then
            _signing_init_error "Signing destinations changed or alias one another"; return 4
        fi
        [[ -f "$path" ]] || continue
        if ! $force; then
            _signing_init_error "Signing key appeared during initialization: $path"; return 2
        fi
        if ! sign_before[index]=$(_signing_init_stat "$path") ||
           ! cp -p -- "$path" "$stage/original" ||
           ! _signing_init_original_matches "$index"; then
            _signing_init_error "Could not preserve a stable original for $path; live keys unchanged"; return 1
        fi
        metadata=$(_signing_init_stat "$stage/original") || return 1
        if [[ "${metadata#*:*:}" != "${sign_before[index]#*:*:}" ]]; then
            _signing_init_error "Could not preserve key ownership and permissions: $path"; return 1
        fi
        # Even a previously over-permissive secret must not be exposed by its
        # backup. Preserve its original mode separately for handled rollback.
        if [[ $index == 0 ]] && ! chmod 600 "$stage/original"; then
            _signing_init_error "Could not protect private-key backup: $path"; return 1
        fi
        backup="$path.bak.$stamp.$generation"
        if [[ -e "$backup" || -L "$backup" ]] || ! ln -- "$stage/original" "$backup" ||
           [[ ! -f "$backup" || -L "$backup" || ! "$backup" -ef "$stage/original" ]]; then
            _signing_init_error "Could not publish preserved key $backup; live keys unchanged"; return 1
        fi
        sign_backups[index]="$backup"
        _SIGNING_INIT_BACKUP_PATHS+=("$backup")
        _sign_log_info "Preserved $path in $backup"
        if ! (umask 077; printf '%s\n' "$backup" > "$stage/backup-path"); then
            _signing_init_error "Could not record recovery path; original retained in $backup"; return 1
        fi
    done

    local -a minisign_args=(-G -s "${sign_stages[0]}/new" -p "${sign_stages[1]}/new")
    if $no_password; then
        _sign_log_warn "WARNING: Creating unprotected key (--no-password)"
        minisign_args+=(-W)
    else
        _sign_log_info "Enter a password to protect the new private key."
    fi
    _sign_log_info "Generating minisign keypair in private staging..."
    if ! (umask 077; minisign "${minisign_args[@]}" >&2); then
        _signing_init_error "Failed to generate keypair; live keys unchanged"; return 1
    fi
    for index in 0 1; do
        stage="${sign_stages[index]}"
        if [[ ! -s "$stage/new" || ! -f "$stage/new" || -L "$stage/new" ]]; then
            _signing_init_error "Minisign did not create a complete regular key file"; return 1
        fi
        local mode=644
        [[ $index != 0 ]] || mode=600
        if ! chmod "$mode" "$stage/new" || ! cp -p -- "$stage/new" "$stage/expected" ||
           ! sign_candidates[index]=$(_signing_init_stat "$stage/new"); then
            _signing_init_error "Could not finish staging new signing keys"; return 1
        fi
    done
    sign_generated_public=$(_signing_read_public_key "${sign_stages[1]}/new" file) || {
        _signing_init_error "Generated public key is invalid; live keys unchanged"; return 1;
    }
    for index in 0 1; do
        _signing_init_original_matches "$index" || {
            _signing_init_error "Signing key changed during preparation: ${sign_paths[index]}"; return 2;
        }
    done
    for index in 0 1; do
        path="${sign_paths[index]}" stage="${sign_stages[index]}"
        _signing_init_original_matches "$index" || {
            _signing_init_error "Signing key changed before replacement: $path"; return 2;
        }
        # Record intent first: an operation may change the file and then fail.
        sign_attempted[index]=true
        if [[ -n "${sign_before[index]}" ]]; then
            if ! mv -f -- "$stage/new" "$path"; then
                _signing_init_error "Could not replace signing key: $path"; return 1
            fi
        elif ! ln -- "$stage/new" "$path"; then
            _signing_init_error "Could not create signing key without overwriting another file: $path"; return 1
        fi
        _signing_init_candidate_matches "$index" || {
            _signing_init_error "Published signing key differs from its staged file: $path"; return 1;
        }
    done
}

_signing_init_rollback() {
    local index path stage failed=false restored=false
    for index in 1 0; do
        ${sign_attempted[index]} || continue
        path="${sign_paths[index]}" stage="${sign_stages[index]}"
        if ! _signing_init_candidate_matches "$index"; then
            _signing_init_original_matches "$index" && continue
            _signing_init_error "Refusing to overwrite a changed key during rollback: $path; inspect $stage"
            failed=true
            continue
        fi
        if [[ -n "${sign_backups[index]}" ]]; then
            if ! cp -p -- "${sign_backups[index]}" "$stage/restore" ||
               ! chmod "${sign_before[index]##*:}" "$stage/restore" ||
               ! cmp -s "${sign_backups[index]}" "$stage/restore" ||
               ! _signing_init_candidate_matches "$index" ||
               ! mv -f -- "$stage/restore" "$path" ||
               ! cmp -s "${sign_backups[index]}" "$path"; then
                _signing_init_error "Could not restore $path; original retained in ${sign_backups[index]}"
                failed=true
                continue
            fi
        elif ! mv -- "$path" "$stage/retracted"; then
            _signing_init_error "Could not retract new key $path; inspect $stage"
            failed=true
            continue
        fi
        restored=true
    done
    _SIGNING_INIT_ROLLED_BACK="$restored"
    _SIGNING_INIT_RECOVERY_REQUIRED="$failed"
    ! $failed
}

_signing_init_cleanup() {
    local index stage lock failed=false
    for index in 1 0; do
        lock="${sign_locks[index]}"
        [[ -n "$lock" ]] || continue
        stage="${sign_stages[index]}"
        if [[ -n "$stage" ]]; then
            if ! rm -f -- "$stage/new" "$stage/expected" "$stage/original" \
                "$stage/restore" "$stage/retracted" "$stage/backup-path" || ! rmdir -- "$stage"; then
                _signing_init_error "Could not clean private staging $stage; lock retained"
                failed=true
                continue
            fi
        fi
        if ! rm -f -- "$lock/owner" || ! rmdir -- "$lock"; then
            _signing_init_error "Could not release signing initialization lock $lock"
            failed=true
        fi
    done
    ! $failed
}

# Initialize signing keys. No traps replace a sourcing caller's signal handlers.
# Interruption retains private staging, original backups and leases for recovery;
# later initializers refuse those leases instead of accepting a mixed key pair.
# Usage: signing_init [--force] [--no-password] [--dry-run]
# Returns: 0 success, 1 I/O failure, 2 conflict, 3 dependency, 4 invalid arguments.
signing_init() {
    local force=false
    local no_password=false
    local dry_run="${DRY_RUN:-false}"
    local arg index path status=0 secrets_path sign_generated_public=""
    local -a sign_paths=("" "") sign_locks=("" "") sign_stages=("" "")
    local -a sign_before=("" "") sign_backups=("" "") sign_candidates=("" "")
    local -a sign_attempted=(false false)
    _SIGNING_INIT_BACKUP_PATHS=()
    _SIGNING_INIT_ERROR=""
    _SIGNING_INIT_ROLLED_BACK=false
    _SIGNING_INIT_RECOVERY_REQUIRED=false

    for arg in "$@"; do
        case "$arg" in
            --force) force=true ;;
            --no-password) no_password=true ;;
            --dry-run|-n) dry_run=true ;;
            --help|-h)
                cat << 'EOF'
Usage: signing_init [--force] [--no-password] [--dry-run]

Generate a new minisign keypair for artifact signing.

Options:
  --force        Replace existing keys (keep unique, verified *.bak.* originals)
  --no-password  Create unprotected key (NOT RECOMMENDED)
  --dry-run      Show what would be created or replaced; change nothing

The private key will be stored in:
  ~/.config/dsr/secrets/minisign.key (chmod 600)

The public key will be stored in:
  ~/.config/dsr/minisign.pub
EOF
                return 0
                ;;
            *)
                _signing_init_error "Unknown option: $arg"
                return 4
                ;;
        esac
    done

    if ! sign_paths[0]=$(_signing_init_path "$SIGNING_PRIVATE_KEY") ||
       ! sign_paths[1]=$(_signing_init_path "$SIGNING_PUBLIC_KEY"); then
        _signing_init_error "Invalid or unresolvable signing key destination"; return 4
    fi
    # Resolve the managed directory as a leaf. Resolving a key beneath it
    # follows the directory symlink and could chmod an unrelated directory.
    secrets_path=$(_signing_init_path "$SIGNING_SECRETS_DIR") || return 4
    if [[ -L "$secrets_path" ]]; then
        local parent
        parent=$(dirname -- "$SIGNING_PRIVATE_KEY") || return 4
        while [[ "$parent" != / && "$parent" != . ]]; do
            if [[ -L "$parent" && "$(_signing_init_path "$parent")" == "$secrets_path" ]]; then
                _signing_init_error "The selected secrets directory is a symlink: $secrets_path"; return 4
            fi
            parent=$(dirname -- "$parent") || return 4
        done
    fi
    if [[ "${sign_paths[0]}" == "${sign_paths[1]}" || "${sign_paths[0]}" -ef "${sign_paths[1]}" ||
          "${sign_paths[0]}" == "${sign_paths[1]}"/* || "${sign_paths[1]}" == "${sign_paths[0]}"/* ||
          "${sign_paths[0]}" == "${sign_paths[1]}.init.lock"* ||
          "${sign_paths[1]}" == "${sign_paths[0]}.init.lock"* ]]; then
        _signing_init_error "Signing key destinations alias or overlap one another"; return 4
    fi
    for path in "${sign_paths[@]}"; do
        if [[ -L "$path" || ( -e "$path" && ! -f "$path" ) ]]; then
            _signing_init_error "Signing destination must be a regular non-symlink file: $path"; return 4
        fi
        if [[ -e "$path.init.lock" || -L "$path.init.lock" ]]; then
            _SIGNING_INIT_RECOVERY_REQUIRED=true
            _signing_init_error "Signing initialization is active or interrupted; inspect $path.init.lock before retrying"; return 2
        fi
        if [[ -f "$path" ]] && ! $force; then
            _signing_init_error "Signing key already exists: $path; use --force to preserve and replace it"; return 1
        fi
    done
    signing_require_minisign || { _signing_init_error "Minisign is required to initialize signing"; return 3; }
    if [[ "$dry_run" == true ]]; then
        _sign_log_info "[dry-run] Would generate a minisign keypair:"
        _sign_log_info "  private key: $SIGNING_PRIVATE_KEY (mode 600)"
        _sign_log_info "  public key:  $SIGNING_PUBLIC_KEY"
        for path in "${sign_paths[@]}"; do
            [[ ! -f "$path" ]] || _sign_log_info "[dry-run] Would preserve $path in a unique adjacent *.bak.* file"
        done
        return 0
    fi

    if ! (umask 077; mkdir -p -- "${sign_paths[0]%/*}" "${sign_paths[1]%/*}"); then
        _signing_init_error "Could not create signing key directories"; return 1
    fi
    # Tighten the managed secrets directory, but never chmod an arbitrary
    # existing parent selected with DSR_MINISIGN_KEY.
    if [[ "${sign_paths[0]%/*}" == "$secrets_path" ]] &&
       { [[ -L "$secrets_path" ]] || ! chmod 700 "$secrets_path"; }; then
        _signing_init_error "Could not protect signing secrets directory"; return 1
    fi
    _signing_init_apply || status=$?
    if [[ $status -ne 0 ]]; then
        _signing_init_rollback || true
    fi
    if ! $_SIGNING_INIT_RECOVERY_REQUIRED; then
        if ! _signing_init_cleanup; then
            _SIGNING_INIT_RECOVERY_REQUIRED=true
            [[ $status -ne 0 ]] || status=1
        fi
    fi
    [[ $status -eq 0 ]] || return "$status"

    _sign_log_ok "Private key created: $SIGNING_PRIVATE_KEY (mode 600)"

    _sign_log_ok "Public key created: $SIGNING_PUBLIC_KEY"

    # Show public key for embedding
    _sign_log_info "Public key (for embedding in installers and docs):"
    printf '%s\n' "$sign_generated_public" >&2 || return 1

    _sign_log_ok "Keypair generation complete!"
    _sign_log_info "Remember to:"
    _sign_log_info "  1. Back up your private key securely"
    _sign_log_info "  2. Add the public key to your README"
    _sign_log_info "  3. Never commit the private key to version control"

    return 0
}

# Fix permissions on private key
# Usage: signing_fix_permissions [--dry-run]
signing_fix_permissions() {
    local dry_run="${DRY_RUN:-false}" arg
    for arg in "$@"; do
        case "$arg" in
            --dry-run|-n) dry_run=true ;;
            --help|-h) printf 'Usage: dsr signing fix [--dry-run|-n]\n' >&2; return 0 ;;
            *) _sign_log_error "Unknown signing fix argument: $arg"; return 4 ;;
        esac
    done
    command -v python3 >/dev/null 2>&1 || { _sign_log_error "python3 is required for safe permission repair"; return 3; }
    python3 -I - "$SIGNING_PRIVATE_KEY" "$SIGNING_SECRETS_DIR" "$dry_run" <<'PY'
import os
import stat
import sys

key, directory, dry_run = sys.argv[1:]
targets = []
try:
    # Inspect both destinations before touching either. A configured key can
    # live outside the default secrets directory, which need not exist.
    for path, mode in ((directory, 0o700), (key, 0o600)):
        path = path.rstrip(os.sep)
        if os.path.basename(path) in ("", ".", ".."):
            raise ValueError("permission repair requires a named key or secrets directory: " + path)
        try:
            before = os.lstat(path)
        except FileNotFoundError:
            if mode == 0o700:
                continue
            raise
        is_key = mode == 0o600
        if not (stat.S_ISREG(before.st_mode) and before.st_nlink == 1 if is_key
                else stat.S_ISDIR(before.st_mode)):
            raise ValueError("expected a single-link regular private key or a non-symlink secrets directory: " + path)
        flags = os.O_NOFOLLOW | os.O_NONBLOCK
        proc_fd = False
        try:
            fd = os.open(path, flags | os.O_RDONLY)
        except PermissionError:
            # An owner may repair a file whose current mode denies reading.
            # Linux O_PATH pins the inode but chmod needs its proc descriptor
            # path. Darwin offers metadata-only O_EVTONLY descriptors.
            if hasattr(os, "O_PATH"):
                fd = os.open(path, flags | os.O_PATH)
                proc_fd = True
            elif hasattr(os, "O_EVTONLY"):
                fd = os.open(path, flags | os.O_EVTONLY)
            else:
                raise
        targets.append((path, mode, fd, proc_fd))
        if not os.path.samestat(before, os.fstat(fd)):
            raise ValueError("destination changed while opening: " + path)

    for path, mode, fd, proc_fd in targets:
        info = os.fstat(fd)
        if not os.path.samestat(info, os.lstat(path)) or (mode == 0o600 and info.st_nlink != 1):
            raise ValueError("destination changed during permission repair: " + path)
        if dry_run == "true":
            print(f"[signing] [dry-run] Would set {path} to {mode:o}", file=sys.stderr)
            continue
        if stat.S_IMODE(info.st_mode) != mode:
            if proc_fd:
                os.chmod(f"/proc/self/fd/{fd}", mode)
            else:
                os.fchmod(fd, mode)
        info = os.fstat(fd)
        if (stat.S_IMODE(info.st_mode) != mode or not os.path.samestat(info, os.lstat(path))
                or (mode == 0o600 and info.st_nlink != 1)):
            raise ValueError("permission repair could not be verified: " + path)
        print(f"[signing] Verified {path} mode {mode:o}", file=sys.stderr)
except ValueError as error:
    print("[signing] " + str(error), file=sys.stderr)
    sys.exit(4)
except OSError as error:
    print("[signing] Permission repair failed: " + str(error), file=sys.stderr)
    sys.exit(1)
finally:
    for _, _, fd, _ in targets:
        os.close(fd)
PY
}

# Sign a file with minisign
# Usage: signing_sign <file> [--trusted-comment "comment"]
# Creates: <file>.minisig
signing_sign() {
    local file=""
    local trusted_comment=""
    local untrusted_comment=""
    local dry_run="${DRY_RUN:-false}"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run|-n)
                dry_run=true
                shift
                ;;
            --trusted-comment|-t)
                [[ $# -ge 2 && -n "$2" ]] || return 4
                trusted_comment="$2"
                shift 2
                ;;
            --untrusted-comment|-c)
                [[ $# -ge 2 && -n "$2" ]] || return 4
                untrusted_comment="$2"
                shift 2
                ;;
            --help|-h)
                cat << 'EOF'
Usage: signing_sign <file> [options]

Sign a file with minisign. Creates <file>.minisig alongside the original.

Options:
  -n, --dry-run            Check the artifact and plan signing without creating a signature
  -t, --trusted-comment    Trusted comment (verified with signature)
  -c, --untrusted-comment  Untrusted comment (not verified)

Example:
  signing_sign ntm-v1.2.3-linux-amd64.tar.gz -t "ntm v1.2.3 linux/amd64"
EOF
                return 0
                ;;
            -*)
                _sign_log_error "Unknown option: $1"
                return 4
                ;;
            *)
                if [[ -n "$file" ]]; then
                    _sign_log_error "Multiple files specified. Use signing_sign_batch for multiple files."
                    return 4
                fi
                file="$1"
                shift
                ;;
        esac
    done

    if [[ -z "$file" ]]; then
        _sign_log_error "Usage: signing_sign <file>"
        return 4
    fi

    if [[ ! -f "$file" || -L "$file" || "$file" == *[[:cntrl:]]* ||
          "$trusted_comment" == *[[:cntrl:]]* || "$untrusted_comment" == *[[:cntrl:]]* ]]; then
        _sign_log_error "Signing requires a regular file and single-line comments: $file"
        return 4
    fi

    local inventory_snapshot
    inventory_snapshot=$(_signing_release_manifest_snapshot "$file") || return $?
    signing_require_minisign || return 3

    # Freeze the configured trust key before invoking the signer. A successful
    # minisign exit alone is not proof that the correct key or bytes were used.
    local token digest signature="${file}.minisig"
    token=$(signing_public_key_token "$SIGNING_PUBLIC_KEY") || return 3
    digest=$(_signing_sha256 "$file") || return $?
    if [[ -e "$signature" || -L "$signature" ]]; then
        _signing_reuse "$file" "$signature" "$token" "$digest" \
            "$trusted_comment" "$untrusted_comment" || return $?
        _signing_release_snapshot_matches "$inventory_snapshot" "$file" || return $?
        _sign_log_ok "Retained verified signature: $signature"
        return 0
    fi
    [[ -n "$trusted_comment" ]] || trusted_comment="dsr artifact ${file##*/} sha256:$digest"
    if [[ "$dry_run" == true ]]; then
        signing_sign_exact "$file" "$signature" "$SIGNING_PRIVATE_KEY" "$token" \
            "$trusted_comment" "$digest" "$untrusted_comment" --dry-run || return $?
        _signing_release_snapshot_matches "$inventory_snapshot" "$file" || return $?
        _sign_log_info "[dry-run] Would sign $file (sha256:$digest) and create $signature"
        return 0
    fi
    _sign_log_info "Signing and verifying: $file"
    signing_sign_exact "$file" "$signature" "$SIGNING_PRIVATE_KEY" "$token" \
        "$trusted_comment" "$digest" "$untrusted_comment" || return $?
    _signing_release_snapshot_matches "$inventory_snapshot" "$file" || return $?
    _sign_log_ok "Verified signature created: $signature"
    return 0
}

# Verify a file signature
# Usage: signing_verify <file> [--public-key <path>]
signing_verify() {
    local file=""
    local public_key="$SIGNING_PUBLIC_KEY"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --public-key|-p)
                [[ $# -ge 2 && -n "$2" ]] || return 4
                public_key="$2"
                shift 2
                ;;
            --help|-h)
                cat << 'EOF'
Usage: signing_verify <file> [--public-key <path>]

Verify a file's minisign signature. Expects <file>.minisig to exist.

Options:
  -p, --public-key    Path to public key (default: ~/.config/dsr/minisign.pub)
EOF
                return 0
                ;;
            -*)
                _sign_log_error "Unknown option: $1"
                return 4
                ;;
            *)
                if [[ -n "$file" ]]; then
                    _sign_log_error "Multiple files specified. Verify files one at a time."
                    return 4
                fi
                file="$1"
                shift
                ;;
        esac
    done

    if [[ -z "$file" ]]; then
        _sign_log_error "Usage: signing_verify <file>"
        return 4
    fi

    if [[ ! -f "$file" ]]; then
        _sign_log_error "File not found: $file"
        return 4
    fi

    local sig_file="${file}.minisig"
    if [[ ! -f "$sig_file" ]]; then
        _sign_log_error "Signature file not found: $sig_file"
        return 4
    fi

    if [[ ! -f "$public_key" ]]; then
        _sign_log_error "Public key not found: $public_key"
        return 3
    fi

    signing_require_minisign || return 3

    _sign_log_info "Verifying: $file"

    local token status=0
    token=$(signing_public_key_token "$public_key") || return 3
    signing_verify_exact "$file" "$sig_file" "$token" || status=$?
    if [[ "$status" != 0 ]]; then
        _sign_log_error "Signature verification FAILED"
        return "$status"
    fi

    _sign_log_ok "Signature verified successfully"
    return 0
}

# Validate the entire document before emitting any part of it. A Minisign
# public record is 42 bytes: "Ed", the 8-byte key ID and the 32-byte public key.
_signing_read_public_key() {
    local public_key_file="$1" format="$2"
    if [[ ! -f "$public_key_file" || -L "$public_key_file" ]]; then
        _sign_log_error "Public key must be a regular non-symlink file: $public_key_file"
        return 4
    fi

    if ! LC_ALL=C awk -v format="$format" '
        { sub(/\r$/, "") }
        NR == 1 && /^untrusted comment: / && !/[[:cntrl:]]/ { comment = $0; next }
        NR == 2 && length($0) == 56 && /^RW[QRST][A-Za-z0-9+\/]+$/ { token = $0; next }
        { invalid = 1; exit }
        END {
            if (invalid || NR != 2 || !length(token)) exit 1
            if (format == "file") print comment
            print token
        }' < "$public_key_file"; then
        _sign_log_error "Invalid Minisign public key file: $public_key_file"
        return 4
    fi
}

# Freeze a validated public token for release plans and minisign -P.
signing_public_key_token() {
    _signing_read_public_key "$1" token
}

# Verify an explicit detached signature with an inline, already-pinned public
# key. `-H` rejects the legacy non-prehashed signature format.
signing_verify_exact() {
    [[ $# -eq 3 ]] || return 4
    local file="$1"
    local signature="$2"
    local public_key_token="$3"

    signing_require_minisign || return 3
    if [[ ! -f "$file" || -L "$file" ]]; then
        _sign_log_error "Signed input must be a regular non-symlink file: $file"
        return 4
    fi
    if [[ ! -f "$signature" || -L "$signature" || ! -s "$signature" ]]; then
        _sign_log_error "Signature must be a regular non-symlink file: $signature"
        return 4
    fi
    if [[ ! "$public_key_token" =~ ^RW[QRST][A-Za-z0-9+/]{53}$ ]]; then
        _sign_log_error "Invalid inline Minisign public key"
        return 4
    fi

    local before signature_before status=0
    before=$(_signing_sha256 "$file") || return $?
    signature_before=$(_signing_sha256 "$signature") || return $?
    minisign -V -H -q -P "$public_key_token" \
        -m "$file" -x "$signature" >/dev/null 2>&1 || status=$?
    [[ "$status" == 0 ]] || return "$status"
    [[ "$(_signing_sha256 "$file")" == "$before" &&
       "$(_signing_sha256 "$signature")" == "$signature_before" ]] || {
        _sign_log_error "Artifact or signature changed during verification: $file"
        return 4
    }
}

_signing_sha256() {
    local file="$1" digest
    [[ -f "$file" && ! -L "$file" ]] || return 4
    if command -v sha256sum &>/dev/null; then
        digest=$(sha256sum < "$file") || return 4
    elif command -v shasum &>/dev/null; then
        digest=$(shasum -a 256 < "$file") || return 4
    else
        return 3
    fi
    digest="${digest%% *}"
    [[ "$digest" =~ ^[0-9a-f]{64}$ && -f "$file" && ! -L "$file" ]] || return 4
    printf '%s\n' "$digest"
}

# A public name for the frozen build manifest itself (release_contract.
# build_manifest_assets, GH #18): a regular, unlinked file beside the payloads
# whose bytes are exactly the manifest's. Strict preflight lists these names in
# the signed SHA256SUMS; they are metadata, so they never count as payloads.
# Configuration admits only .json basenames for them, compared case-insensitively
# (ascii_downcase); so does this check.
_signing_is_manifest_copy() {
    local path="$1" digest="$2" name="${1##*/}"
    [[ "${name,,}" == *.json && -f "$path" && ! -L "$path" ]] || return 1
    [[ "$(_signing_sha256 "$path")" == "$digest" ]]
}

# A signature authenticates JSON bytes, not the truth of their inventory. DSR's
# reserved *-manifest.json signing inputs must describe the adjacent final
# release set. No names, checksums, or existing signatures are rewritten here.
# Generic signature verification remains usable with a downloaded manifest alone.
_signing_manifest_preflight() {
    local manifest="$1" directory name path sha size actual before rows listing line aggregate
    # An explicit root is publication admission, not filename discovery.
    [[ $# -eq 1 || $# -eq 2 ]] || return 4
    [[ $# -eq 2 || "${manifest##*/}" == *-manifest.json ]] || return 0
    [[ -f "$manifest" && ! -L "$manifest" ]] || return 4
    command -v jq >/dev/null || return 3
    directory="${manifest%/*}"
    [[ "$directory" != "$manifest" ]] || directory=.
    [[ $# -eq 1 ]] || directory="$2"
    [[ -d "$directory" && ! -L "$directory" ]] || return 4
    before=$(_signing_sha256 "$manifest") || return $?
    # Slurp avoids accepting concatenated JSON documents; validate before TSV.
    rows=$(jq -cers '
        def name: type == "string" and
            test("^[A-Za-z0-9][A-Za-z0-9._+-]*$") and
            (test("[\\x00-\\x20\\x7f]") | not);
        def hash: type == "string" and length == 64 and test("^[0-9a-f]{64}$");
        if length == 1 and (.[0] | type == "object") then .[0]
        else error("expected one manifest") end |
        if (.status == null or .status == "success") and
           (.publishable == null or .publishable == true) and
           (.build_purpose == null or .build_purpose == "release") and
           (.summary.failed == null or .summary.failed == 0) and
           (.artifacts | type == "array" and length > 0 and all(.[];
               type == "object" and (.name | name) and (.sha256 | hash) and
               (.size_bytes | type == "number" and . > 0 and
                   . <= 9007199254740991 and . == floor))) and
           ((.artifacts | map(.name | ascii_downcase) | unique | length) ==
            (.artifacts | length))
        then .artifacts[] | [.name, .sha256, (.size_bytes | tostring)] | @tsv
        else error("invalid release inventory") end
    ' "$manifest") || { _sign_log_error "Invalid release manifest: $manifest"; return 4; }
    local -A expected=() checksums=()
    while IFS=$'\t' read -r name sha size; do
        [[ "$name" != "${manifest##*/}" && "$name" != SHA256SUMS ]] || return 4
        path="$directory/$name"
        [[ -f "$path" && ! -L "$path" ]] || {
            _sign_log_error "Manifest artifact is missing or linked: $name"; return 4;
        }
        actual=$(_signing_sha256 "$path") || return $?
        [[ "$actual" == "$sha" ]] || {
            _sign_log_error "Manifest artifact checksum mismatch: $name"; return 4;
        }
        actual=$(wc -c < "$path") || return 4
        [[ "${actual//[[:space:]]/}" == "$size" ]] || {
            _sign_log_error "Manifest artifact size mismatch: $name"; return 4;
        }
        expected["$name"]="$sha"
    done <<< "$rows"

    # Enumerate successfully before consuming the list: process substitution
    # would discard find's failure and could authenticate a partial namespace.
    listing=$(mktemp "${TMPDIR:-/tmp}/dsr-sign-inventory.XXXXXXXX") || return 4
    if ! find "$directory" -mindepth 1 -maxdepth 1 -print0 > "$listing"; then
        rm -f -- "$listing"
        return 4
    fi
    local invalid=false
    while IFS= read -r -d '' path; do
        name="${path##*/}"
        [[ "$path" != "$manifest" ]] || continue
        [[ -z "${expected[$name]:-}" ]] || continue
        # Directories are private staging, never flat release assets. Linked
        # directories and special files are not accepted as private staging.
        [[ ! -d "$path" || -L "$path" ]] || continue
        if [[ ! -f "$path" || -L "$path" ]]; then
            _sign_log_error "Unsafe release inventory entry: $name"
            invalid=true; break
        fi
        case "$name" in
            .dsr-*.json|*-manifest.json|*.minisig|*.sig|*.asc|\
            *.sha256|*.sha512|SHA256SUMS|SHA256SUMS.txt|checksums.txt|SHA512SUMS|\
            *.sbom.*|*.intoto.jsonl) ;;
            sbom-manifest.spdx.json|sbom-manifest.cdx.json|sbom-plan.spdx.json|sbom-plan.cdx.json) ;;
            *) _signing_is_manifest_copy "$path" "$before" && continue
               _sign_log_error "Release payload is absent from manifest: $name"
               invalid=true; break ;;
        esac
    done < "$listing"
    rm -f -- "$listing"
    $invalid && return 4

    # Every present conventional aggregate must enumerate exactly the same
    # final names/hashes. A legacy basename explicitly owned by the manifest
    # remains a payload; it is not reinterpreted as its own checksum inventory.
    # SHA256SUMS itself is reserved above. Per-name checksums agree too.
    # Rows naming a present exact copy of this manifest are its public names
    # (GH #18), not payloads; every manifest artifact must still be listed.
    local manifest_copies
    for aggregate in SHA256SUMS SHA256SUMS.txt checksums.txt; do
        [[ -z "${expected[$aggregate]:-}" ]] || continue
        path="$directory/$aggregate"
        [[ -e "$path" || -L "$path" ]] || continue
        [[ -f "$path" && ! -L "$path" ]] || return 4
        checksums=()
        manifest_copies=0
        while IFS= read -r line || [[ -n "$line" ]]; do
            if [[ ! "$line" =~ ^([0-9a-f]{64})[\ ][\ *]([A-Za-z0-9][A-Za-z0-9._+-]*)$ ]]; then
                _sign_log_error "Malformed $aggregate entry"; return 4
            fi
            sha="${BASH_REMATCH[1]}" name="${BASH_REMATCH[2]}"
            if [[ -z "${checksums[$name]:-}" && -z "${expected[$name]:-}" && "$sha" == "$before" ]] && \
               _signing_is_manifest_copy "$directory/$name" "$before"; then
                checksums["$name"]="$sha"
                manifest_copies=$((manifest_copies + 1))
                continue
            fi
            if [[ -n "${checksums[$name]:-}" || "${expected[$name]:-}" != "$sha" ]]; then
                _sign_log_error "$aggregate disagrees with manifest: $name"; return 4
            fi
            checksums["$name"]="$sha"
        done < "$path"
        [[ $(( ${#checksums[@]} - manifest_copies )) -eq ${#expected[@]} ]] || {
            _sign_log_error "$aggregate omits manifest artifacts"; return 4;
        }
    done
    for name in "${!expected[@]}"; do
        path="$directory/$name.sha256"
        if [[ -e "$path" || -L "$path" ]]; then
            [[ -f "$path" && ! -L "$path" ]] || return 4
            # cmp checks the complete file, including extra lines/terminator.
            printf '%s  %s\n' "${expected[$name]}" "$name" | cmp -s - "$path" || {
                _sign_log_error "Per-asset checksum disagrees with manifest: $name"; return 4;
            }
        fi
    done
    [[ "$(_signing_sha256 "$manifest")" == "$before" ]] || return 4
}

# Read-only publication admission also works for unsigned/reused signatures and
# manifests stored separately from their payloads. A supplied digest is the
# caller's frozen selection, not a request to bless whatever JSON exists now.
signing_validate_release_inventory() {
    [[ $# -ge 2 && $# -le 3 ]] || return 4
    local manifest="$1" directory="$2" expected="${3:-}" before
    before=$(_signing_sha256 "$manifest") || return $?
    [[ -z "$expected" || "$expected" == "$before" ]] || {
        _sign_log_error "Release manifest changed after inventory selection"
        return 4
    }
    _signing_manifest_preflight "$manifest" "$directory" || return $?
    [[ "$(_signing_sha256 "$manifest")" == "$before" ]] || return 4
}

# Freeze the entire adjacent manifest set, not just the selected payloads.
# Re-running a predicate alone can accept two different, internally consistent
# manifests, or accept no manifest after the original one disappears. Retain
# exact names and bytes so source/target identity cannot drift during signing.
# Generic non-release signing retains an empty snapshot and needs no jq.
_signing_release_manifest_snapshot() (
    [[ $# -gt 0 ]] || return 4
    local file directory manifest before after work cleanup
    local -A checked=()
    umask 077
    work=$(mktemp -d "${TMPDIR:-/tmp}/dsr-sign-context.XXXXXXXX") || return 4
    printf -v cleanup 'rm -f -- %q %q; rmdir -- %q 2>/dev/null || true' \
        "$work/list" "$work/rows" "$work"
    # shellcheck disable=SC2064 # Freeze only our safely quoted private paths.
    trap "$cleanup" EXIT
    trap 'exit 5' HUP INT TERM
    : > "$work/rows" || return 4
    for file in "$@"; do
        [[ -f "$file" && ! -L "$file" && "$file" != *[[:cntrl:]]* ]] || return 4
        directory="${file%/*}"
        [[ "$directory" != "$file" ]] || directory=.
        directory=$(cd "$directory" && pwd -P) || return 4
        [[ -z "${checked[$directory]:-}" ]] || continue
        checked["$directory"]=1
        # Do not drop traversal errors through a process substitution or hide
        # manifests behind inherited GLOBIGNORE/noglob/failglob settings.
        find "$directory" -mindepth 1 -maxdepth 1 ! -name '.*' \
            -name '*-manifest.json' -print0 > "$work/list" || return 4
        while IFS= read -r -d '' manifest; do
            before=$(_signing_sha256 "$manifest") || return $?
            signing_validate_release_inventory "$manifest" "$directory" "$before" || return $?
            after=$(_signing_sha256 "$manifest") || return $?
            [[ "$before" == "$after" ]] || return 4
            jq -nc --arg manifest "$manifest" --arg sha256 "$before" \
                '{manifest:$manifest,sha256:$sha256}' >> "$work/rows" || return 4
        done < "$work/list"
    done
    if [[ -s "$work/rows" ]]; then
        jq -sc 'sort_by(.manifest)' "$work/rows" || return 4
    else
        printf '[]\n'
    fi
)

_signing_release_snapshot_matches() {
    [[ $# -gt 1 ]] || return 4
    local expected="$1" current
    shift
    current=$(_signing_release_manifest_snapshot "$@") || return $?
    [[ "$current" == "$expected" ]] || {
        _sign_log_error "Release manifest set or bytes changed during signing"
        return 4
    }
}

# Compatibility predicate for read-only callers; signing entry points retain
# the returned snapshot themselves instead of independently reselecting it.
_signing_release_preflight() {
    _signing_release_manifest_snapshot "$@" >/dev/null
}

# Resume is verification, never re-signing. Preserve existing bytes even on a
# conflict: changing a timestamp/comment breaks content-verified upload resume.
_signing_reuse() {
    local file="$1" signature="$2" token="$3" digest="$4"
    local trusted="${5:-}" untrusted="${6:-}" signature_digest
    signature_digest=$(_signing_sha256 "$signature") || return $?
    if [[ -n "$trusted" && "$(sed -n '3{s/\r$//;p;}' "$signature")" != "trusted comment: $trusted" ]] ||
       [[ -n "$untrusted" && "$(sed -n '1{s/\r$//;p;}' "$signature")" != "untrusted comment: $untrusted" ]]; then
        _sign_log_error "Existing signature has different requested comments: $signature"
        return 4
    fi
    signing_verify_exact "$file" "$signature" "$token" || return $?
    [[ "$(_signing_sha256 "$file")" == "$digest" &&
       "$(_signing_sha256 "$signature")" == "$signature_digest" ]] || return 4
}

# Give each Minisign invocation its own password input. Release signers often
# run inside `while read` inventories, so inheriting stdin can consume the next
# artifact instead of a password. Never load the password into a shell variable,
# command argument, environment value, or plaintext temporary file.
_signing_run_minisign() {
    if [[ -n "${DSR_MINISIGN_PASSWORD_FILE:-}" ]]; then
        command -v python3 >/dev/null 2>&1 || {
            _sign_log_error "python3 is required to use DSR_MINISIGN_PASSWORD_FILE"
            return 3
        }
        # The program comes from this heredoc; the enclosing artifact inventory
        # is never read. Freeze validated bytes before executing the real signer.
        python3 -I - "$DSR_MINISIGN_PASSWORD_FILE" "$@" <<'PY'
import os
import stat
import sys

def refuse(message):
    print("[signing] " + message, file=sys.stderr)
    sys.exit(4)

def identity(info):
    return (info.st_dev, info.st_ino, info.st_mode, info.st_uid, info.st_gid,
            info.st_nlink, info.st_size, info.st_mtime_ns, info.st_ctime_ns)

path = sys.argv[1]
if not hasattr(os, "O_NOFOLLOW"):
    refuse("Password-file signing requires no-follow file support")
descriptor = None
try:
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK |
                         getattr(os, "O_CLOEXEC", 0))
    before = os.fstat(descriptor)
    if (not stat.S_ISREG(before.st_mode) or before.st_uid != os.geteuid() or
            before.st_mode & 0o077 or before.st_nlink != 1):
        refuse("DSR_MINISIGN_PASSWORD_FILE must be an owned private regular file with one link")
    if not 1 <= before.st_size <= 1024:
        refuse("Password file must contain one line of at most 1022 password bytes")
    if identity(os.stat(path, follow_symlinks=False)) != identity(before):
        refuse("Password file changed while opening it")
    contents = os.read(descriptor, 1025)
    if (len(contents) != before.st_size or identity(os.fstat(descriptor)) != identity(before) or
            identity(os.stat(path, follow_symlinks=False)) != identity(before)):
        refuse("Password file changed while reading it")
except OSError:
    refuse("Cannot safely read DSR_MINISIGN_PASSWORD_FILE; use a private non-symlink regular file")
finally:
    if descriptor is not None:
        os.close(descriptor)

if contents.endswith(b"\r\n"):
    password = contents[:-2]
elif contents.endswith(b"\n"):
    password = contents[:-1]
else:
    password = contents
if len(password) > 1022 or any(byte in password for byte in (b"\0", b"\n", b"\r")):
    refuse("Password file must contain one line of at most 1022 bytes, without NUL or embedded newlines")

try:
    reader, writer = os.pipe()
    # The bounded password fits in a pipe without a concurrent reader. Only
    # the read end survives as Minisign's stdin; later file changes cannot
    # change the bytes accepted above, and no descriptor cursor is shared.
    payload = password + b"\n"
    if os.write(writer, payload) != len(payload):
        refuse("Could not prepare private Minisign password input")
    os.close(writer)
    os.dup2(reader, 0)
    if reader != 0:
        os.close(reader)
    os.execvp("minisign", ["minisign"] + sys.argv[2:])
except OSError:
    refuse("Could not execute Minisign with private password input")
PY
        return $?
    fi

    local password_fd status=0
    # stderr remains attached to a terminal inside artifact-list loops. stdin
    # is deliberately not an interactivity signal because it holds that list.
    if [[ -t 2 && "${NON_INTERACTIVE:-false}" != true &&
          "${DSR_NON_INTERACTIVE:-false}" != true &&
          "${JSON_MODE:-false}" != true && -z "${CI:-}" ]]; then
        if { exec {password_fd}</dev/tty; } 2>/dev/null; then
            minisign "$@" <&"$password_fd" || status=$?
            exec {password_fd}<&-
            return "$status"
        fi
    fi
    # Unencrypted keys work with EOF. Encrypted keys fail immediately instead
    # of hanging on an unattended job or consuming an unrelated caller stream.
    minisign "$@" </dev/null || status=$?
    if ((status != 0)); then
        _sign_log_error "For encrypted keys without an interactive terminal, set DSR_MINISIGN_PASSWORD_FILE to a private password file"
    fi
    return "$status"
}

# Create one exact detached signature without ever overwriting an existing
# sidecar. The candidate signature is staged beside its destination, verified
# with the pinned public key, and only then published with an atomic hard link.
# Once published, a late failure never unlinks the shared destination pathname;
# Bash cannot atomically prove inode ownership and unlink it without a race.
signing_sign_exact() (
    [[ $# -ge 5 && ( $# -le 7 || ( $# -eq 8 && "$8" == --dry-run ) ) ]] || return 4
    local file="$1"
    local signature="$2"
    local private_key="$3"
    local public_key_token="$4"
    local trusted_comment="$5"
    local expected_file_sha256="${6:-}"
    local untrusted_comment="${7:-}"
    local signature_parent signature_name staging_dir staged_signature snapshot cleanup
    local file_sha256_before="" file_sha256_after=""
    local status=0

    _signing_manifest_preflight "$file" || return $?
    signing_require_minisign || return 3
    if [[ ! -f "$file" || -L "$file" ]]; then
        _sign_log_error "Signed input must be a regular non-symlink file: $file"
        return 4
    fi
    if [[ ! -f "$private_key" || -L "$private_key" || ! -s "$private_key" ]]; then
        _sign_log_error "Private key must be a regular non-symlink file: $private_key"
        return 3
    fi
    if [[ -e "$signature" || -L "$signature" ]]; then
        _sign_log_error "Refusing to overwrite existing signature: $signature"
        return 4
    fi
    if [[ ! "$public_key_token" =~ ^RW[QRST][A-Za-z0-9+/]{53}$ ]]; then
        _sign_log_error "Invalid inline Minisign public key"
        return 4
    fi
    if [[ -z "$trusted_comment" || "$trusted_comment" == *[[:cntrl:]]* ||
          "$untrusted_comment" == *[[:cntrl:]]* ]]; then
        _sign_log_error "Trusted comment must be one non-empty line"
        return 4
    fi
    file_sha256_before=$(_signing_sha256 "$file") || {
        _sign_log_error "Could not hash input before signing: $file"
        return 4
    }
    if [[ ! "$file_sha256_before" =~ ^[0-9a-f]{64}$ || \
          ( -n "$expected_file_sha256" && \
            "$file_sha256_before" != "$expected_file_sha256" ) ]]; then
        _sign_log_error "Input digest does not match the frozen signing plan: $file"
        return 4
    fi

    signature_parent="${signature%/*}"
    [[ "$signature_parent" == "$signature" ]] && signature_parent="."
    signature_name="${signature##*/}"
    [[ -n "$signature_name" && "$signature_name" != . && "$signature_name" != .. &&
       "$signature_name" != *[[:cntrl:]]* && -d "$signature_parent" && ! -L "$signature_parent" ]] || return 4
    # Keep the release publisher's primitive explicit: only this argument can
    # turn its successful preflight into a preview. Never inherit a CLI flag
    # here, where callers depend on success meaning a sidecar was published.
    [[ "${8:-}" != --dry-run ]] || return 0
    umask 077
    staging_dir=$(mktemp -d \
        "$signature_parent/.${signature_name}.dsr-signing.XXXXXX") || {
        _sign_log_error "Could not create an isolated signature staging directory"
        return 4
    }
    staged_signature="$staging_dir/$signature_name"
    snapshot="$staging_dir/payload"
    # The destination basename can be 'payload'; keep snapshot and signature
    # distinct without assuming a particular sidecar suffix.
    [[ "$snapshot" != "$staged_signature" ]] || snapshot="$staging_dir/input"
    printf -v cleanup 'rm -f -- %q %q; rmdir -- %q 2>/dev/null || true' \
        "$snapshot" "$staged_signature" "$staging_dir"
    # shellcheck disable=SC2064 # Freeze safely quoted local paths for EXIT.
    trap "$cleanup" EXIT
    trap 'exit 5' HUP INT TERM
    cp -- "$file" "$snapshot" || return 4
    chmod 400 "$snapshot" || return 4
    if [[ "$(_signing_sha256 "$snapshot")" != "$file_sha256_before" ||
          "$(_signing_sha256 "$file")" != "$file_sha256_before" ]]; then
        _sign_log_error "Input changed while freezing signing bytes: $file"
        return 4
    fi
    local minisign_args=(-S -s "$private_key" -m "$snapshot" -x "$staged_signature" -t "$trusted_comment")
    [[ -z "$untrusted_comment" ]] || minisign_args+=(-c "$untrusted_comment")

    # Keep stderr for password prompts and actionable credential diagnostics,
    # while isolating password input from the enclosing artifact inventory.
    if ! _signing_run_minisign "${minisign_args[@]}" >/dev/null; then
        _sign_log_error "Could not create detached signature: $signature"
        status=4
    elif ! signing_verify_exact "$snapshot" "$staged_signature" "$public_key_token"; then
        _sign_log_error "Private key does not match the pinned public key"
        status=4
    elif ! file_sha256_after=$(_signing_sha256 "$file") || \
         [[ "$file_sha256_after" != "$file_sha256_before" ]]; then
        _sign_log_error "Input changed while its detached signature was staged: $file"
        status=4
    elif ! signing_verify_exact "$file" "$staged_signature" "$public_key_token"; then
        _sign_log_error "Staged signature does not verify against the original artifact"
        status=4
    elif ! _signing_manifest_preflight "$file"; then
        _sign_log_error "Release inventory changed while its signature was staged"
        status=4
    elif ! ln -- "$staged_signature" "$signature"; then
        _sign_log_error "Could not atomically publish signature without clobbering: $signature"
        status=4
    elif [[ -L "$signature" || ! "$signature" -ef "$staged_signature" ]]; then
        _sign_log_error "Published signature path changed before verification: $signature"
        status=4
    elif ! signing_verify_exact "$file" "$signature" "$public_key_token"; then
        _sign_log_error "Published signature failed exact verification: $signature"
        _sign_log_error "Leaving the published path untouched because safe conditional unlink is not atomic"
        status=4
    elif ! file_sha256_after=$(_signing_sha256 "$file") || \
         [[ "$file_sha256_after" != "$file_sha256_before" ]]; then
        _sign_log_error "Input changed while its detached signature was published: $file"
        _sign_log_error "Leaving the published path untouched because safe conditional unlink is not atomic"
        status=4
    elif [[ -L "$signature" || ! "$signature" -ef "$staged_signature" ]]; then
        _sign_log_error "Published signature path changed during verification: $signature"
        status=4
    fi

    if [[ "$status" == 0 ]]; then
        _signing_manifest_preflight "$file" || status=$?
    fi
    return "$status"
)

# Get the public key content for embedding
# Usage: signing_get_public_key [--oneline]
signing_get_public_key() {
    local oneline=false
    [[ "${1:-}" == "--oneline" ]] && oneline=true

    if [[ ! -f "$SIGNING_PUBLIC_KEY" ]]; then
        _sign_log_error "Public key not found: $SIGNING_PUBLIC_KEY"
        return 3
    fi

    if $oneline; then
        signing_public_key_token "$SIGNING_PUBLIC_KEY"
    else
        _signing_read_public_key "$SIGNING_PUBLIC_KEY" file
    fi
}

# Sign a frozen set, not a sequence of independently changing file paths.
# Preflight every input/retained signature before invoking the private key;
# stage every missing signature before publishing any new public sidecar.
# Multi-file publication is not atomic. Late conflicts leave valid completed
# sidecars in place so the same batch can be verified and resumed safely.
# Usage: signing_sign_batch <file1> [file2] [file3] ...
signing_sign_batch() (
    if [[ $# -eq 0 ]]; then
        _sign_log_error "Usage: signing_sign_batch <file1> [file2] ..."
        return 4
    fi

    local inventory_snapshot
    inventory_snapshot=$(_signing_release_manifest_snapshot "$@") || return $?
    signing_require_minisign || return 3

    local token private_key="$SIGNING_PRIVATE_KEY" file parent name canonical prior duplicate
    local digest signature i stage piece cleanup='' pending=0 reused=0
    local -a files=() digests=() signature_digests=() staged=()
    token=$(signing_public_key_token "$SIGNING_PUBLIC_KEY") || return 3
    # Canonicalize path aliases, not hardlink aliases: distinct release names
    # (versioned and installer-compatible) must each get their own signature.
    for file in "$@"; do
        if [[ ! -f "$file" || -L "$file" || "$file" == *[[:cntrl:]]* ]]; then
            _sign_log_error "Invalid batch artifact: $file"
            return 4
        fi
        parent="${file%/*}"
        [[ "$parent" != "$file" ]] || parent=.
        name="${file##*/}"
        parent=$(cd "$parent" && pwd -P) || return 4
        canonical="$parent/$name"
        duplicate=false
        for prior in "${files[@]}"; do
            [[ "$prior" != "$canonical" ]] || duplicate=true
        done
        $duplicate && continue
        digest=$(_signing_sha256 "$canonical") || return $?
        files+=("$canonical")
        digests+=("$digest")
    done
    # Otherwise foo and foo.minisig could be both a planned input and output.
    for file in "${files[@]}"; do
        for prior in "${files[@]}"; do
            if [[ "$prior" == "$file.minisig" ]]; then
                _sign_log_error "Batch input overlaps a signature output: $prior"
                return 4
            fi
        done
    done
    for ((i=0; i<${#files[@]}; i++)); do
        file="${files[i]}" signature="${files[i]}.minisig"
        staged+=("")
        if [[ -e "$signature" || -L "$signature" ]]; then
            digest=$(_signing_sha256 "$signature") || return $?
            _signing_reuse "$file" "$signature" "$token" "${digests[i]}" || return $?
            [[ "$(_signing_sha256 "$signature")" == "$digest" ]] || return 4
            signature_digests+=("$digest")
            reused=$((reused + 1))
        else
            signature_digests+=("")
            pending=$((pending + 1))
        fi
    done
    if ((pending > 0)) && [[ ! -f "$private_key" || -L "$private_key" || ! -s "$private_key" ]]; then
        _sign_log_error "Private key is required for $pending unsigned artifact(s)"
        return 3
    fi
    _sign_log_info "Signing frozen batch: ${#files[@]} artifact(s), $pending new, $reused retained"
    umask 077
    trap 'exit 5' HUP INT TERM
    for ((i=0; i<${#files[@]}; i++)); do
        [[ -z "${signature_digests[i]}" ]] || continue
        file="${files[i]}"
        parent="${file%/*}" name="${file##*/}"
        stage=$(mktemp -d "$parent/.${name}.dsr-batch.XXXXXXXX") || return 4
        printf -v piece 'rm -f -- %q; rmdir -- %q 2>/dev/null || true;' "$stage/signature" "$stage"
        cleanup+="$piece"
        # shellcheck disable=SC2064 # Freeze only our private staging paths.
        trap "$cleanup" EXIT
        staged[i]="$stage/signature"
        signing_sign_exact "$file" "${staged[i]}" "$private_key" "$token" \
            "dsr artifact $name sha256:${digests[i]}" "${digests[i]}" || return $?
        signature_digests[i]=$(_signing_sha256 "${staged[i]}") || return $?
    done
    # The final staged signature could have been produced after an earlier
    # input/sidecar changed. Recheck the whole plan before exposing any output.
    for ((i=0; i<${#files[@]}; i++)); do
        file="${files[i]}" signature="${staged[i]:-${files[i]}.minisig}"
        _signing_reuse "$file" "$signature" "$token" "${digests[i]}" || return $?
        [[ "$(_signing_sha256 "$signature")" == "${signature_digests[i]}" ]] || return 4
    done
    _signing_release_snapshot_matches "$inventory_snapshot" "${files[@]}" || return $?
    for ((i=0; i<${#files[@]}; i++)); do
        [[ -n "${staged[i]}" ]] || continue
        signature="${files[i]}.minisig"
        if ! ln -- "${staged[i]}" "$signature"; then
            _sign_log_error "Signature publication conflict; completed sidecars retained: $signature"
            return 4
        fi
        [[ ! -L "$signature" && "$signature" -ef "${staged[i]}" ]] || return 4
    done
    # Success means complete coverage of the original frozen set, with no
    # changed inputs or replaced sidecars during staged publication.
    for ((i=0; i<${#files[@]}; i++)); do
        file="${files[i]}" signature="${files[i]}.minisig"
        _signing_reuse "$file" "$signature" "$token" "${digests[i]}" || return $?
        [[ "$(_signing_sha256 "$signature")" == "${signature_digests[i]}" ]] || return 4
    done
    _signing_release_snapshot_matches "$inventory_snapshot" "${files[@]}" || return $?
    _sign_log_ok "Verified complete signing batch: ${#files[@]} artifact(s)"
    return 0
)

# Predicate used by orchestrators to decide whether to call into the
# signing pipeline. Honors:
#   - DSR_NO_SIGN=1 / DSR_SIGNING_ENABLED=false to disable explicitly
#   - signing.enabled in DSR_CONFIG (loaded by config.sh) when present
#   - the presence of a usable keypair (signing_check) as the final gate
# Returns 0 if signing should run, 1 otherwise.
# Usage: signing_is_enabled
signing_is_enabled() {
    signing_wanted || return 1
    # Final gate: only enabled if the keypair actually exists and is
    # usable. signing_check writes diagnostic logs to stderr; suppress
    # those here because callers use this as a "should I bother?" check.
    signing_check >/dev/null 2>&1
}

# Whether configuration asks for signing, regardless of the keypair:
# DSR_NO_SIGN / DSR_SIGNING_ENABLED opt out, else config.yaml's
# signing.enabled (default true). Also applies signing.key_path.
# Usage: signing_wanted
signing_wanted() {
    signing_apply_config
    if [[ "${DSR_NO_SIGN:-}" == "1" ]] || [[ "${DSR_NO_SIGN:-}" == "true" ]]; then
        return 1
    fi
    if [[ "${DSR_SIGNING_ENABLED:-}" == "false" ]] || [[ "${DSR_SIGNING_ENABLED:-}" == "0" ]]; then
        return 1
    fi
    if declare -p DSR_CONFIG &>/dev/null; then
        # config_load stores YAML as dotted keys (signing.enabled); the
        # environment override lands in signing_enabled.
        local key cfg_value
        for key in signing.enabled signing_enabled; do
            cfg_value="${DSR_CONFIG[$key]:-true}"
            case "$cfg_value" in
                false|0|no|off) return 1 ;;
            esac
        done
    fi
    return 0
}

# Use config.yaml's signing.key_path as the private key unless DSR_MINISIGN_KEY
# names one. A leading ~ is the home directory.
signing_apply_config() {
    [[ -z "${DSR_MINISIGN_KEY:-}" ]] || return 0
    declare -p DSR_CONFIG &>/dev/null || return 0
    local key_path="${DSR_CONFIG[signing.key_path]:-}"
    [[ -n "$key_path" && "$key_path" != null ]] || return 0
    # shellcheck disable=SC2088  # matching a literal "~/" from YAML
    [[ "$key_path" == "~/"* ]] && key_path="$HOME/${key_path#\~/}"
    SIGNING_PRIVATE_KEY="$key_path"
}

# Sign release payloads AND integrity/provenance documents matching a basename
# glob. Detached signatures themselves are the only excluded regular files.
# An empty selection or unsafe candidate is a failure, not completed signing.
# Usage: signing_sign_files <dir> <glob_pattern>
signing_sign_files() (
    local dir="${1:-}"
    local pattern="${2:-*}"

    if [[ -z "$dir" || ! -d "$dir" || -L "$dir" || -z "$pattern" || "$pattern" == */* ]]; then
        _sign_log_error "signing_sign_files: directory not found: $dir"
        return 4
    fi

    # Scope glob/IFS changes to this subshell and do not inherit exclusions or
    # disabled globbing from the calling shell. Quoted directory, data-only glob.
    local -a files=()
    local f
    local IFS=''
    unset GLOBIGNORE
    set +f
    shopt -s nullglob
    shopt -u failglob dotglob
    for f in "$dir"/$pattern; do
        [[ ! -d "$f" || -L "$f" ]] || continue
        case "${f##*/}" in
            *.minisig|*.sig|*.asc) continue ;;
        esac
        [[ -f "$f" && ! -L "$f" ]] || { _sign_log_error "Unsafe signing candidate: $f"; return 4; }
        files+=("$f")
    done

    if [[ ${#files[@]} -eq 0 ]]; then
        _sign_log_warn "signing_sign_files: no files match $dir/$pattern"
        return 4
    fi

    signing_sign_batch "${files[@]}"
)

# Export functions for use by other scripts
if [[ "${_DSR_CLI_PRIVATE_FUNCTIONS:-}" != true ]]; then  # private inside the dsr CLI (see dsr)
export -f signing_require_minisign signing_check signing_init signing_fix_permissions
export -f signing_sign signing_verify signing_get_public_key signing_sign_batch
export -f _signing_read_public_key signing_public_key_token signing_verify_exact signing_sign_exact
export -f signing_is_enabled signing_wanted signing_apply_config signing_sign_files
export -f signing_validate_release_inventory
fi
