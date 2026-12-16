#!/usr/bin/env bash
# install_gen.sh - Generate per-tool install scripts from templates
#
# Usage:
#   source install_gen.sh
#   install_gen_create <tool> [--config-dir DIR] [--dry-run]
#   install_gen_all                     # Generate for all tools in repos.d
#   install_gen_validate <tool>         # Validate generated script
#
# Template requirements enforced:
#   - Shebang: #!/usr/bin/env bash
#   - set -uo pipefail (no set -e)
#   - Explicit error handling
#   - stderr for human logs, stdout for JSON/paths if --json

set -uo pipefail

# Get script directory for sourcing dependencies
_IG_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=SCRIPTDIR/platforms.sh
source "$_IG_SCRIPT_DIR/platforms.sh" || { return 3 2>/dev/null || exit 3; }

# Source dependencies if not already loaded
if ! declare -f log_info &>/dev/null; then
    # Try to source logging from dsr's src directory
    if [[ -f "$_IG_SCRIPT_DIR/logging.sh" ]]; then
        # shellcheck source=SCRIPTDIR/logging.sh
        source "$_IG_SCRIPT_DIR/logging.sh"
    else
        # Fallback minimal logging
        log_info()  { echo "[install_gen] $*" >&2; }
        log_ok()    { echo "[install_gen] ✓ $*" >&2; }
        log_warn()  { echo "[install_gen] ⚠ $*" >&2; }
        log_error() { echo "[install_gen] ✗ $*" >&2; }
    fi
fi

# Default config directory
_IG_CONFIG_DIR="${DSR_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/dsr}"
_IG_REPOS_D="${_IG_CONFIG_DIR}/repos.d"

# Output directory for generated installers
_IG_OUTPUT_DIR="${DSR_INSTALLER_DIR:-./installers}"

# ============================================================================
# INSTALLER TEMPLATE
# ============================================================================

# Generate the install.sh script for a tool
# The template is embedded here for easy maintenance
_install_gen_template() {
    # Parameters passed to template - used via placeholder substitution
    # $1=tool_name, $2=repo, $3=binary_name, $4=archive_linux, $5=archive_darwin
    # $6=archive_windows, $7=artifact_naming, $8=language

    cat << 'TEMPLATE_START'
#!/usr/bin/env bash
# install.sh - Install __TOOL_NAME__
#
# Usage:
#   curl -sSfL https://raw.githubusercontent.com/__REPO__/main/install.sh | bash
#   curl -sSfL https://raw.githubusercontent.com/__REPO__/main/install.sh | bash -s -- -v 1.2.3
#   curl -sSfL https://raw.githubusercontent.com/__REPO__/main/install.sh | bash -s -- --json
#
# Options:
#   -v, --version VERSION    Install a version (1.2.3 selects v1.2.3; default: latest)
#   --release-tag TAG        Use the exact published tag, including an unprefixed 1.2.3
#   -d, --dir DIR            Installation directory (default: ~/.local/bin)
#   -y, --yes                Replace an existing binary without asking
#   --recover               With --yes: recover a stopped installation (Python 3 required)
#   --mode vibe|safe         vibe (default) also installs agent skills; safe installs
#                            only the verified release binary (no skills, no source builds)
#   --verify                 Verify checksums (always enabled)
#   --require-signatures     Require a configured key and valid minisign signature
#   --json                   Output JSON for automation
#   --non-interactive        No prompts, fail on missing consent
#   --cache-dir DIR          Cache directory (default: ~/.cache/dsr/installers)
#   --offline [ARCHIVE]      No network; requires --version or --release-tag and local checksum evidence
#   --prefer-gh              Prefer gh release download for private repos
#   --from-source            Build source instead of downloading (explicit code-execution consent)
#   --allow-source-build     Allow source fallback when discovery/download is unavailable
#   --install-toolchain      With source consent: bootstrap a missing compiler for this build
#   --source-ref REF         With --from-source: HEAD, full SHA, refs/heads/* or refs/tags/*
#   --source-timeout SECONDS  Per-command source-build limit (default: 3600)
#   --source-if-stale N       With --allow-source-build: build head if latest is >N commits behind
#   --allow-build            Alias for --allow-source-build
#   --build-timeout SECONDS   Alias for --source-timeout
#   --prefer-source-if-stale  Use --source-if-stale with a default threshold of 10
#   --stale-threshold N       Threshold for --prefer-source-if-stale (0 through 999999)
#   --no-skills              Skip AI coding agent skill installation
#   --libc gnu|musl          Linux build variant to install (default: this system's C library)
#   --help                   Show this help
#
# AI Coding Agent Skills:
#   The installer automatically installs skills for Claude Code and Codex CLI.
#   Skills teach AI agents about the tool's commands, workflows, and best practices.
#   Use --no-skills to skip skill installation.
#
# Safety:
#   - Never overwrites without asking (unless --yes)
#   - Verifies checksums by default
#   - Supports offline installation from cached archives
#   - Caches downloads for future offline use
#   - Source builds are opt-in, never signed releases, and never cached as releases
#   - --yes permits replacement only; it does not authorize source execution

set -uo pipefail

# Configuration
TOOL_NAME='__TOOL_NAME__'
REPO='__REPO__'
BINARY_NAME='__BINARY_NAME__'
ARCHIVE_FORMAT_LINUX="__ARCHIVE_FORMAT_LINUX__"
ARCHIVE_FORMAT_DARWIN="__ARCHIVE_FORMAT_DARWIN__"
ARCHIVE_FORMAT_WINDOWS="__ARCHIVE_FORMAT_WINDOWS__"
ARCHIVE_FORMAT_FREEBSD="__ARCHIVE_FORMAT_FREEBSD__"
SUPPORTED_PLATFORM_PATTERN="__SUPPORTED_PLATFORM_PATTERN__"
# The template is data, not shell code. Expand its variables only in the renderer.
ARTIFACT_NAMING='__ARTIFACT_NAMING__'
LINUX_LIBC_FALLBACK='__LINUX_LIBC_FALLBACK__'
STRICT_RELEASE_CONTRACT=__STRICT_RELEASE_CONTRACT__

# Minisign public key for signature verification (embedded from dsr config)
# If empty, signature verification is skipped
MINISIGN_PUBKEY="__MINISIGN_PUBKEY__"

# Validated source selection, embedded as data by the generator. The source
# engine below is embedded too: installed clients need no DSR checkout.
SOURCE_LANGUAGE='__SOURCE_LANGUAGE__'
SOURCE_SUBDIR='__SOURCE_SUBDIR__'
SOURCE_ENTRY='__SOURCE_ENTRY__'
SOURCE_PACKAGE='__SOURCE_PACKAGE__'
SOURCE_CARGO_FEATURES=(__SOURCE_CARGO_FEATURES__)
SOURCE_CARGO_NO_DEFAULT_FEATURES=__SOURCE_CARGO_NO_DEFAULT_FEATURES__
SOURCE_GO_TAGS=(__SOURCE_GO_TAGS__)
SOURCE_GO_PACKAGES_B64='__SOURCE_GO_PACKAGES_B64__'
SOURCE_GO_LDFLAGS_B64='__SOURCE_GO_LDFLAGS_B64__'

__SOURCE_BUILD_ENGINE__

# Runtime state
_VERSION=""
_INSTALL_DIR="${HOME}/.local/bin"
_JSON_MODE=false
_JSON_EMITTED=false
_VERIFY=true
_REQUIRE_SIGNATURES=false
_NON_INTERACTIVE=false
_AUTO_YES=false
_RECOVER=false
_OFFLINE_ARCHIVE=""
_CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/dsr/installers"
_OFFLINE_MODE=false
_PREFER_GH=false
_SKIP_SKILLS=false
_FROM_SOURCE=false
_ALLOW_SOURCE_BUILD=false
_INSTALL_TOOLCHAIN=false
_SOURCE_REF=""
_SOURCE_TIMEOUT=3600
_SOURCE_RECEIPT=null
_SOURCE_IF_STALE=""
_RELEASE_FRESHNESS=null
_KEEP_SOURCE_LOGS=false
_LIBC=""
_TARGET_TRIPLE=""
_INSTALL_PLATFORM=""
_PRIMARY_INSTALL_NAME="$BINARY_NAME"
_INSTALL_NAMES=()
_INSTALL_PATHS=()
_INSTALL_APPROVALS=()
_INSTALLED_BINARIES_JSON='[]'
_GITHUB_ASSET_INDEX=""
_GITHUB_ASSET_REPO=""
_GITHUB_ASSET_TAG=""
# Working directory created by main(). Declared at script scope so the
# EXIT trap (which fires AFTER main returns and its locals have been
# popped) can still see it and clean up. Leaving this as `local temp_dir`
# inside main() made the trap fire with an empty expansion and leak the
# tmpdir under /tmp on every install.
_TEMP_DIR=""
_cleanup_temp_dir() {
    if [[ -n "${_TEMP_DIR:-}" && -d "$_TEMP_DIR" ]]; then
        if $_KEEP_SOURCE_LOGS && [[ -d "$_TEMP_DIR/source-build" ]]; then
            _log_warn "Source build diagnostics retained at: $_TEMP_DIR/source-build"
        else
            rm -rf "$_TEMP_DIR"
        fi
    fi
}

# Colors (disable if NO_COLOR set or not a terminal)
if [[ -z "${NO_COLOR:-}" && -t 2 ]]; then
    _RED=$'\033[0;31m'
    _GREEN=$'\033[0;32m'
    _YELLOW=$'\033[0;33m'
    _BLUE=$'\033[0;34m'
    _NC=$'\033[0m'
else
    _RED='' _GREEN='' _YELLOW='' _BLUE='' _NC=''
fi

_log_info()  { echo "${_BLUE}[$TOOL_NAME]${_NC} $*" >&2; }
_log_ok()    { echo "${_GREEN}[$TOOL_NAME]${_NC} $*" >&2; }
_log_warn()  { echo "${_YELLOW}[$TOOL_NAME]${_NC} $*" >&2; }
_log_error() { echo "${_RED}[$TOOL_NAME]${_NC} $*" >&2; }

# Shared by success receipts and the jq-free installer path. Work bytewise so
# UTF-8 remains unchanged while every JSON control character is escaped.
_json_escape_str() {
    local value="$1" char code index=0 LC_ALL=C
    while ((index < ${#value})); do
        char="${value:$index:1}"
        case "$char" in
            '"') printf '\\"' ;;
            '\') printf '\\\\' ;;
            *)
                printf -v code '%d' "'$char"
                if ((code < 32)); then printf '\\u%04x' "$code"
                else printf '%s' "$char"; fi ;;
        esac
        index=$((index + 1))
    done
}

# JSON output helper
_json_result() {
    local status="$1"
    local message="$2"
    local version="${3:-}"
    local path="${4:-}"

    if $_JSON_MODE; then
        _JSON_EMITTED=true
        if command -v jq &>/dev/null; then
            # A legal Go recipe carries both requested and resolved linker
            # words. Stream the complete receipt instead of exceeding the
            # operating system's per-argument limit with --argjson.
            jq -cs \
                --arg tool "$TOOL_NAME" \
                --arg status "$status" \
                --arg message "$message" \
                --arg version "$version" \
                --arg path "$path" \
                --argjson freshness "$_RELEASE_FRESHNESS" \
                --argjson binaries "$_INSTALLED_BINARIES_JSON" \
                'if length == 1 then .[0] else error("invalid source receipt") end |
                 . as $source_receipt |
                 {tool: $tool, status: $status, message: $message, version: $version, path: $path}
                 + if $status == "success" then {binaries:$binaries} else {} end
                 + if $status == "success" and $source_receipt != null
                   then {method:"source", signed_release:false, source:$source_receipt} else {} end
                 + if $freshness != null then {freshness:$freshness} else {} end' <<< "$_SOURCE_RECEIPT"
        else
            local esc_tool esc_status esc_msg esc_ver esc_path
            esc_tool=$(_json_escape_str "$TOOL_NAME")
            esc_status=$(_json_escape_str "$status")
            esc_msg=$(_json_escape_str "$message")
            esc_ver=$(_json_escape_str "$version")
            esc_path=$(_json_escape_str "$path")
            printf '{"tool":"%s","status":"%s","message":"%s","version":"%s","path":"%s"' \
                "$esc_tool" "$esc_status" "$esc_msg" "$esc_ver" "$esc_path"
            [[ "$status" != success ]] || printf ',"binaries":%s' "$_INSTALLED_BINARIES_JSON"
            printf '}\n'
        fi
    fi
}

# Validated at generation time; no YAML or jq is needed on release clients.
_workspace_binary_names() {
    case "$1" in
__WORKSPACE_BINARY_CASES__
    esac
}

_select_install_family() {
    local platform="$1" names name normalized seen_keys='' primary_key key
    names=$(_workspace_binary_names "$platform${2:+@$2}") || return 4
    _INSTALL_PLATFORM="$platform"
    _INSTALL_NAMES=()
    _PRIMARY_INSTALL_NAME="$BINARY_NAME"
    primary_key="$BINARY_NAME"
    if [[ "$platform" == windows/* ]]; then
        primary_key=$(printf '%s' "$primary_key" | tr '[:upper:]' '[:lower:]') || return 4
        primary_key="${primary_key%.exe}.exe"
    fi
    local primary_found=false
    while IFS= read -r name; do
        [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ && "$name" != *..* ]] || return 4
        normalized="$name"; key="$name"
        if [[ "$platform" == windows/* ]]; then
            key=$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]') || return 4
            if [[ "$key" == *.exe ]]; then normalized="${name:0:${#name}-4}.exe"
            else normalized="$name.exe"; fi
            key="${key%.exe}.exe"
        fi
        case "$seen_keys" in *"|$key|"*) return 4 ;; esac
        seen_keys+="|$key|"
        if [[ "$key" == "$primary_key" ]]; then
            primary_found=true
            _PRIMARY_INSTALL_NAME="$normalized"
        fi
        _INSTALL_NAMES+=("$normalized")
    done <<< "$names"
    $primary_found || { _log_error "Executable family omits primary $BINARY_NAME"; return 4; }
}

# Detect platform (OS and architecture)
_detect_platform() {
    local os arch

    os=$(uname -s | tr '[:upper:]' '[:lower:]')
    case "$os" in
        darwin) os="darwin" ;;
        linux) os="linux" ;;
        freebsd) os="freebsd" ;;
        mingw*|msys*|cygwin*) os="windows" ;;
        *) _log_error "Unsupported OS: $os"; return 1 ;;
    esac

    arch=$(uname -m)
    case "$arch" in
        x86_64|amd64) arch="amd64" ;;
        aarch64|arm64) arch="arm64" ;;
        armv7*) arch="armv7" ;;
        i386|i686) arch="386" ;;
        *) _log_error "Unsupported architecture: $arch"; return 1 ;;
    esac

    if [[ ! "$os/$arch" =~ $SUPPORTED_PLATFORM_PATTERN ]]; then
        _log_error "Unsupported platform: $os/$arch"
        return 1
    fi
    echo "$os/$arch"
}

# Get archive format for platform
_get_archive_format() {
    local platform="$1"
    local os="${platform%/*}"

    case "$os" in
        linux) echo "$ARCHIVE_FORMAT_LINUX" ;;
        darwin) echo "$ARCHIVE_FORMAT_DARWIN" ;;
        windows) echo "$ARCHIVE_FORMAT_WINDOWS" ;;
        freebsd) echo "$ARCHIVE_FORMAT_FREEBSD" ;;
        *) echo "tar.gz" ;;
    esac
}

# ============================================================================
# CACHE FUNCTIONS
# ============================================================================

# A checksum proves the cached bytes match their sidecar, not which repository
# supplied them. Bind cache selection to the exact repository, release asset,
# platform/ABI and interpretation before consulting any locally saved evidence.
# Each asset owns its sidecars, so another asset ending in .sha256 or .minisig
# cannot overwrite its evidence. Unscoped older entries are not adopted.
_cache_path() {
    local version="$1"
    local platform="$2"
    local format="$3"
    local asset="${4:-}"
    [[ "$asset" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ && "$asset" != *..* ]] || return 4
    echo "${_CACHE_DIR}/${TOOL_NAME}/${REPO}/${version}/${platform//\//-}/${format}/${asset}/payload"
}

# Check if cached archive exists
_cache_get() {
    local version="$1"
    local platform="$2"
    local format="$3"
    local asset="$4"
    local cache_file
    cache_file=$(_cache_path "$version" "$platform" "$format" "$asset") || return $?

    if [[ -f "$cache_file" && ! -L "$cache_file" && -s "$cache_file" ]]; then
        _log_info "Using cached archive: $cache_file"
        echo "$cache_file"
        return 0
    fi
    return 1
}

# Save only verified bytes and their evidence. Each file is atomically replaced;
# interrupted or concurrent updates can cause a verification failure, not a bypass.
_cache_put() (
    local src_file="$1"
    local version="$2"
    local platform="$3"
    local format="$4"
    local asset="$5"
    local cache_file
    cache_file=$(_cache_path "$version" "$platform" "$format" "$asset") || return $?
    local cache_dir
    cache_dir=$(dirname "$cache_file")

    mkdir -p "$cache_dir" || return 1
    [[ ! -L "$cache_dir" ]] || return 1
    local stage suffix cleanup
    stage=$(mktemp -d "$cache_dir/.verified.XXXXXXXX") || return 1
    printf -v cleanup 'rm -rf -- %q' "$stage"
    # shellcheck disable=SC2064 # expand now: $cleanup is a %q-quoted command for this stage
    trap "$cleanup" EXIT
    for suffix in '' .sha256 .minisig; do
        if [[ "$suffix" == .minisig && ! -f "$src_file$suffix" ]]; then
            continue
        fi
        [[ -f "$src_file$suffix" && ! -L "$src_file$suffix" ]] || return 1
        cp -- "$src_file$suffix" "$stage/payload$suffix" || return 1
    done
    for suffix in .sha256 .minisig ''; do
        [[ -f "$stage/payload$suffix" ]] || continue
        [[ ! -L "$cache_file$suffix" && ( ! -e "$cache_file$suffix" || -f "$cache_file$suffix" ) ]] || return 1
        mv -f -- "$stage/payload$suffix" "$cache_file$suffix" || return 1
    done
    _log_info "Cached verified archive: $cache_file"
)

# Copy evidence alongside staged bytes; never follow a supplied sidecar symlink.
_copy_local_archive() {
    local source="$1" destination="$2" suffix
    if [[ -L "$source" ]]; then
        _log_error "Refusing symlink local archive: $source"
        return 1
    fi
    if [[ ! -e "$source" ]]; then
        _log_error "Local archive not found: $source"
        return 1
    fi
    if [[ ! -f "$source" ]]; then
        _log_error "Local archive is not a regular file: $source"
        return 1
    fi
    if [[ ! -s "$source" ]]; then
        _log_error "Local archive is empty: $source"
        return 1
    fi
    cp -- "$source" "$destination" || {
        _log_error "Failed to stage local archive: $source"
        return 1
    }
    for suffix in .sha256 .minisig; do
        if [[ -e "$source$suffix" || -L "$source$suffix" ]]; then
            if [[ -L "$source$suffix" || ! -f "$source$suffix" ]]; then
                _log_error "Refusing non-regular or symlink archive sidecar: $source$suffix"
                return 1
            fi
            cp -- "$source$suffix" "$destination$suffix" || {
                _log_error "Failed to stage local archive sidecar: $source$suffix"
                return 1
            }
        fi
    done
}

# ============================================================================
# ARTIFACT NAMING
# ============================================================================

_has_known_ext() {
    local name="$1"
    case "$name" in
        *.tar.gz|*.tgz|*.tar.xz|*.zip|*.exe) return 0 ;;
        *) return 1 ;;
    esac
}

_resolve_arch_alias() {
    local arch="$1"

    case "$arch" in
__ARCH_ALIAS_CASES__
    esac

    echo "$arch"
}

# Configured targets are distinct from the default table: their cache entries
# are qualified by the actual selected triple, including scalar overrides.
_configured_target_triples() {
    local os="$1"
    local arch="$2"
    case "${os}/${arch}" in
__TARGET_TRIPLE_CASES__
    esac
    return 1
}

# Generic Go releases built with CGO disabled do not select a C-library ABI.
# This table comes from the effective build configuration, never client env.
# Explicit compiler targets and strict release contracts are not included.
_libc_independent_go_platform() {
    case "$1" in
__LIBC_INDEPENDENT_GO_CASES__
    esac
    return 1
}

# Generated from the explicit raw Bash release recipe. A target outside its
# configured matrix is unavailable even if it would have a native ABI match.
_portable_bash_release() {
    case "$1" in
__PORTABLE_BASH_CASES__
    esac
    return 1
}

# Target triples released for a platform, primary first.
_target_triple_candidates() {
    local os="$1" arch="$2"
    if [[ "$SOURCE_LANGUAGE" == bash && -z "$_LIBC" ]] && _portable_bash_release "$os/$arch"; then
        echo portable-bash
        return 0
    fi
    _configured_target_triples "$os" "$arch" && return 0

    case "${os}/${arch}" in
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

# Inspect ldd itself, never a downloaded executable. musl's version command
# writes to stderr and may exit nonzero; capture the text independently of rc.
# An installed alternate musl loader must not override a recognized GNU host.
_detect_linux_libc() {
    local version="" loader
    if command -v ldd >/dev/null 2>&1; then
        version=$(ldd --version 2>&1) || true
        version=$(printf '%s' "$version" | LC_ALL=C tr '[:upper:]' '[:lower:]') || return 1
        case "$version" in
            *musl*) echo musl; return 0 ;;
            *"gnu libc"*|*"gnu c library"*|*glibc*) echo gnu; return 0 ;;
        esac
    fi
    if command -v getconf >/dev/null 2>&1; then
        version=$(getconf GNU_LIBC_VERSION 2>/dev/null) || true
        version=$(printf '%s' "$version" | LC_ALL=C tr '[:upper:]' '[:lower:]') || return 1
        [[ "$version" != *glibc* ]] || { echo gnu; return 0; }
    fi
    for loader in /lib/ld-musl-*.so.1 /usr/lib/ld-musl-*.so.1; do
        if [[ -e "$loader" ]]; then
            echo musl
            return 0
        fi
    done
    return 1
}

# The variant to install: the --libc request, else this Linux system's C
# library. Explicit requests are exact. An automatic GNU -> musl fallback is
# allowed only by linux_libc_fallback: musl; musl never falls back to GNU.
_select_target_triple() {
    local os="$1" arch="$2" candidates libc="$_LIBC" triple disposition=0
    if [[ "$SOURCE_LANGUAGE" == bash ]]; then
        _portable_bash_release "$os/$arch" || disposition=$?
        if ((disposition == 4)); then
            _log_error "No Bash release configured for $os/$arch"
            return 4
        fi
        if ((disposition == 0)); then
            if [[ -n "$libc" ]]; then
                _log_error "The portable Bash release for $os/$arch has no configured --libc variant"
                return 4
            fi
            echo portable-bash
            return 0
        fi
    fi
    candidates=$(_target_triple_candidates "$os" "$arch")
    if [[ "$os" != linux ]]; then
        [[ -z "$libc" ]] || { _log_error "--libc is supported only on Linux"; return 4; }
        echo "${candidates%% *}"
        return 0
    fi
    if [[ -z "$libc" ]] && _libc_independent_go_platform "$os/$arch"; then
        _log_info "Using the Go release built with CGO disabled for $os/$arch"
        echo "${candidates%% *}"
        return 0
    fi
    if [[ -z "$libc" ]] && ! libc=$(_detect_linux_libc); then
        _log_error "Cannot identify Linux libc; use --libc gnu or --libc musl to select a known variant"
        return 4
    fi
    for triple in $candidates; do
        if [[ -n "$libc" && "${triple##*-}" == "$libc"* ]]; then
            echo "$triple"
            return 0
        fi
    done
    if [[ -z "$_LIBC" && "$libc" == gnu && "$LINUX_LIBC_FALLBACK" == musl ]]; then
        for triple in $candidates; do
            if [[ "${triple##*-}" == musl* ]]; then
                _log_warn "No GNU variant configured; using the explicit GNU-to-musl fallback: $triple"
                echo "$triple"
                return 0
            fi
        done
    fi
    # A known host with no compatible release is an acquisition absence.
    # Only explicit source consent may select this internal status; unknown
    # libc and an unsatisfied --libc request keep their original refusals.
    # The caller must still resolve the release tag before invoking source.
    if [[ -z "$_LIBC" ]] && $_ALLOW_SOURCE_BUILD; then
        _log_warn "No $libc release build of $TOOL_NAME is configured for ${os}/${arch}; source fallback is permitted"
        return 1
    fi
    _log_error "No $libc build of $TOOL_NAME is configured for ${os}/${arch}"
    return 4
}

# A second acquisition candidate is permitted only for automatic GNU selection.
# The caller never consults it after checksum/signature/extraction failure.
_fallback_target_triple() {
    local os="$1" arch="$2" selected="$3" triple candidates
    [[ "$os" == linux && "${selected##*-}" == gnu* &&
       -z "$_LIBC" && "$LINUX_LIBC_FALLBACK" == musl ]] || return 0
    candidates=$(_target_triple_candidates "$os" "$arch")
    for triple in $candidates; do
        if [[ "${triple##*-}" == musl* ]]; then echo "$triple"; return 0; fi
    done
}

_target_cache_platform() {
    local platform="$1"
    if [[ "$_TARGET_TRIPLE" == portable-bash && -z "$_LIBC" ]] && _portable_bash_release "$platform"; then
        printf '%s/portable-bash\n' "$platform"
    elif [[ -z "$_LIBC" ]] && _libc_independent_go_platform "$platform"; then
        # Do not adopt a generic cache made before the no-CGO build policy was
        # embedded: those bytes may have required the original host's libc.
        printf '%s/cgo-disabled\n' "$platform"
    elif _configured_target_triples "${platform%/*}" "${platform#*/}" >/dev/null || [[ -n "$_LIBC" ]]; then
        printf '%s/%s\n' "$platform" "$_TARGET_TRIPLE"
    else
        printf '%s\n' "$platform"
    fi
}

_resolve_target_triple() {
    if [[ -n "$_TARGET_TRIPLE" ]]; then
        echo "$_TARGET_TRIPLE"
        return 0
    fi
    local candidates
    candidates=$(_target_triple_candidates "$1" "$2")
    echo "${candidates%% *}"
}

# Strict releases own literal asset names and formats for each compiler target.
# Keep this table separate from generic naming: even an arbitrary Full/Lite
# name must select the exact variant, without aliases or extension guesses.
_contract_asset_plan() {
    case "$1@$_TARGET_TRIPLE" in
__CONTRACT_ASSET_CASES__
    esac
    _log_error "No exact release asset is configured for $1 ($_TARGET_TRIPLE)"
    return 4
}

# Ordinary native Rust matrices publish colliding secondary names with the
# full compiler triple. Workflow jobs do not own that naming rule. This table
# is frozen from the same per-platform act_job_map routing used by the build.
_native_variant_platform() {
    case "$1" in
__NATIVE_VARIANT_CASES__
    esac
    return 1
}

# Match _act_native_variant_artifact_name's suffix placement, including raw
# names and sidecars. The caller has already established native ownership,
# a configured nonprimary target, and a collision with the primary name.
_qualified_native_asset_name() {
    local name="$1" base="$1" ext=""
    case "$name" in
        *.tar.gz) ext=.tar.gz; base="${name%.tar.gz}" ;;
        *.tar.xz) ext=.tar.xz; base="${name%.tar.xz}" ;;
        *.tgz) ext=.tgz; base="${name%.tgz}" ;;
        *.zip) ext=.zip; base="${name%.zip}" ;;
        *.exe) ext=.exe; base="${name%.exe}" ;;
        *.minisig|*.sha256|*.sha512|*.sig)
            ext=".${name##*.}"
            base=$(_qualified_native_asset_name "${name%.*}") || return $?
            printf '%s%s\n' "$base" "$ext"
            return 0 ;;
    esac
    printf '%s-%s%s\n' "$base" "$_TARGET_TRIPLE" "$ext"
}

_apply_artifact_pattern() {
    local pattern="$1"
    local os="$2"
    local arch="$3"
    local version_num="$4"
    local format="$5"
    [[ "$format" != none ]] || format=""

    local name="$pattern"
    local arch_alias
    arch_alias=$(_resolve_arch_alias "$arch")
    local target="${os}-${arch_alias}"
    local target_triple
    target_triple=$(_resolve_target_triple "$os" "$arch")

    name="${name//\$\{name\}/$TOOL_NAME}"
    name="${name//\$\{binary\}/$BINARY_NAME}"
    name="${name//\$\{version\}/$version_num}"
    name="${name//\$\{os\}/$os}"
    name="${name//\$\{arch\}/$arch_alias}"
    name="${name//\$\{target\}/$target}"
    name="${name//\$\{TARGET\}/$target}"
    name="${name//\$\{target_triple\}/$target_triple}"
    name="${name//\$\{TARGET_TRIPLE\}/$target_triple}"

    if [[ "$pattern" == *'${ext}'* || "$pattern" == *'${EXT}'* ]]; then
        if [[ -z "$format" ]]; then
            name="${name//\.\$\{ext\}/}"
            name="${name//\.\$\{EXT\}/}"
        fi
        name="${name//\$\{ext\}/$format}"
        name="${name//\$\{EXT\}/$format}"
        echo "$name"
        return 0
    fi

    if _has_known_ext "$name"; then
        echo "$name"
        return 0
    fi

    if [[ -n "$format" ]]; then echo "${name}.${format}"; else echo "$name"; fi
}

# Generic aliases belong to the configured primary. A nonprimary variant must
# have a distinct download name; otherwise a musl request could fetch GNU bytes
# even with separate cache entries and a valid checksum.
_variant_asset_name() {
    local os="$1" arch="$2" version="$3" format="$4" name candidates primary primary_name
    if $STRICT_RELEASE_CONTRACT; then
        local plan
        plan=$(_contract_asset_plan "$os/$arch") || return $?
        printf '%s\n' "${plan%%$'\t'*}"
        return 0
    fi
    name=$(_apply_artifact_pattern "$ARTIFACT_NAMING" "$os" "$arch" "$version" "$format") || return $?
    [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ && "$name" != *..* ]] || {
        _log_error "Unresolved or unsafe release asset name: $name"; return 4;
    }
    if [[ "$os" == linux ]]; then
        local words=" ${name//[-_.]/ } " libc="${_TARGET_TRIPLE##*-}" token
        for token in gnu musl gnueabi gnueabihf musleabi musleabihf gnux32 gnullvm uclibc; do
            if [[ "$words" == *" $token "* && "$libc" != "$token" ]]; then
                _log_error "Asset name $name contradicts selected target $_TARGET_TRIPLE"
                return 4
            fi
        done
    fi
    candidates=$(_target_triple_candidates "$os" "$arch")
    primary="${candidates%% *}"
    if [[ "$_TARGET_TRIPLE" != "$primary" ]]; then
        primary_name=$(_TARGET_TRIPLE="$primary" _apply_artifact_pattern "$ARTIFACT_NAMING" "$os" "$arch" "$version" "$format") || return $?
        if [[ "$name" == "$primary_name" ]]; then
            if _native_variant_platform "$os/$arch"; then
                name=$(_qualified_native_asset_name "$name") || return $?
            else
                _log_error "Artifact naming does not distinguish $_TARGET_TRIPLE from primary $primary; use a target-qualified pattern"
                return 4
            fi
        fi
    fi
    printf '%s\n' "$name"
}

# ============================================================================
# GH CLI DOWNLOAD
# ============================================================================

# A token-only installation must not require a separately installed GitHub CLI.
# Keep the existing anonymous/gh preference when gh is available. Inspect
# credentials only in an untraced child; even a malformed explicit token selects
# this path so it cannot fall through to an anonymous request.
_installer_token_api_selected() (
    set +x
    ! command -v gh >/dev/null 2>&1 &&
        [[ -n "${DSR_GH_TOKEN:-}" || -n "${GITHUB_TOKEN:-}" || -n "${GH_TOKEN:-}" ]]
)

_installer_token_api_dependencies() {
    if ! command -v curl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
        _log_error "Private release installation without gh requires curl and jq"
        return 3
    fi
}

# Only HTTPS DNS origins on the default port are accepted. Do not let URL
# credentials, fragments, backslashes or control characters change routing.
# curl resolves relative Location values before returning redirect_url.
_installer_api_https_url() {
    local url="$1" authority tail
    local authority_pattern='^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:443)?$'
    [[ "$url" == https://* && "$url" != *[[:space:][:cntrl:]]* &&
       "$url" != *\\* && "$url" != *'#'* && ${#url} -le 16384 ]] || return 1
    tail="${url#https://}"
    [[ "$tail" == */* ]] || return 1
    authority="${tail%%/*}"
    [[ "$authority" =~ $authority_pattern ]]
}

# Scope credentials to this repository's release API, including redirects.
# Refuse encoded or literal traversal even when the raw prefix appears correct.
_installer_api_in_scope() {
    local url="$1" tail authority path
    _installer_api_https_url "$url" || return 1
    tail="${url#https://}"; authority="${tail%%/*}"
    authority=$(printf '%s' "$authority" | tr '[:upper:]' '[:lower:]') || return 1
    [[ "$authority" == api.github.com || "$authority" == api.github.com:443 ]] || return 1
    path="/${tail#*/}"; path="${path%%\?*}"
    path="${path//%2B/+}"; path="${path//%2b/+}"
    [[ "$path" == "/repos/$REPO/releases/"* && "$path" != *%* &&
       "$path" =~ ^[A-Za-z0-9._+/-]+$ ]] || return 1
    case "$path/" in *'/../'*|*'/./'*|*'//'*) return 1 ;; esac
}

# One complete transfer, with manual redirects and a bounded body pipe. Both
# the credential and signed object-store URLs reach curl through stdin, never
# command arguments or a saved curl config. -q ignores an ambient .curlrc.
# The pipe enforces the byte limit even on curl versions whose --max-filesize
# only checks Content-Length. The request deadline covers every redirect.
_installer_api_download() (
    set +x
    set -o pipefail
    local url="$1" destination="$2" kind="$3" maximum="$4" limit="$5"
    local source_fallback="${6:-false}" transfer_status
    local -a transfer_statuses=()
    local token escaped_token escaped_url status reply next authority tail bytes
    local redirects=0 send_credential=true remaining deadline=$((SECONDS + limit))
    local transfer_maximum="$maximum"
    local accept='application/vnd.github+json' response_file="$destination.http"
    _installer_token_api_dependencies || return $?
    token=$(_installer_github_token) || {
        _log_error "Invalid selected GitHub credential"; return 4;
    }
    [[ ${#token} -le 8192 && "$token" != *[[:cntrl:]]* ]] || {
        _log_error "Invalid selected GitHub credential"; return 4;
    }
    [[ "$maximum" =~ ^[1-9][0-9]*$ && "$limit" =~ ^[1-9][0-9]*$ &&
       ( "$kind" == json || "$kind" == asset ) &&
       ( "$source_fallback" == true || "$source_fallback" == false ) ]] || return 4
    # A redirect's small HTML body may exceed a checksum/signature asset's
    # actual size. Bound it independently; a final 200 still obeys maximum.
    ((transfer_maximum >= 65536)) || transfer_maximum=65536
    _installer_api_in_scope "$url" || return 4
    [[ "$kind" != asset ]] || accept='application/octet-stream'
    escaped_token="${token//\\/\\\\}"; escaped_token="${escaped_token//\"/\\\"}"
    while ((redirects <= 5)); do
        _installer_api_https_url "$url" || {
            _log_error "Refusing an unsafe GitHub download redirect"; return 8;
        }
        if ! _installer_api_in_scope "$url"; then
            tail="${url#https://}"; authority="${tail%%/*}"
            authority=$(printf '%s' "$authority" | tr '[:upper:]' '[:lower:]') || return 8
            if [[ "$kind" != asset || "$authority" == api.github.com || "$authority" == api.github.com:443 ]]; then
                _log_error "GitHub API redirect changed the selected repository"; return 8
            fi
            # A later redirect back to GitHub must not regain this credential.
            send_credential=false
        fi
        # Validate an already-observed redirect before considering expiry;
        # elapsed time cannot turn an unsafe destination into availability.
        remaining=$((deadline - SECONDS))
        if ((remaining <= 0)); then
            _log_error "GitHub download exceeded its complete-transfer deadline"
            [[ "$source_fallback" != true ]] || return 1
            return 8
        fi
        escaped_url="${url//\\/\\\\}"; escaped_url="${escaped_url//\"/\\\"}"
        if ! {
            printf 'url = "%s"\n' "$escaped_url"
            if $send_credential; then
                printf 'header = "Authorization: Bearer %s"\n' "$escaped_token"
            fi
        } | curl -q --config - --silent --globoff --proto '=https' --proto-redir '=https' \
            --connect-timeout 15 --max-time "$remaining" --max-filesize "$transfer_maximum" \
            --header "Accept: $accept" --header 'X-GitHub-Api-Version: 2022-11-28' \
            --user-agent 'dsr-installer' --output /dev/fd/3 \
            --write-out '%{http_code}\n%{redirect_url}' 3>&1 > "$response_file" 2>/dev/null |
            head -c "$((transfer_maximum + 1))" > "$destination"; then
            transfer_statuses=("${PIPESTATUS[@]}")
            for transfer_status in "${transfer_statuses[@]}"; do
                case "$transfer_status" in
                    129|130|131|143) _log_error "GitHub acquisition was cancelled"; return 5 ;;
                esac
            done
            if [[ "${transfer_statuses[1]:-0}" == 42 ]]; then
                _log_error "GitHub acquisition was cancelled"; return 5
            fi
            _log_error "GitHub download failed during transfer"
            # Only opted-in discovery/primary callers receive the internal
            # unavailable result. Failed local writes, size limits, TLS trust,
            # malformed options and other client errors never grant consent.
            # Curl exit codes: https://curl.se/docs/manpage.html#EXIT-CODES
            if [[ "$source_fallback" == true && "${transfer_statuses[0]:-1}" == 0 &&
                  "${transfer_statuses[2]:-1}" == 0 ]]; then
                # A transfer can fail after receiving a denial or redirect.
                # Its incomplete body cannot erase that HTTP evidence.
                reply=$(cat -- "$response_file") || return 8
                status="${reply%%$'\n'*}"
                case "$status" in
                    000|200|408|429|5[0-9][0-9])
                        case "${transfer_statuses[1]:-0}" in
                            5|6|7|16|18|28|52|55|56|92|95) return 1 ;;
                        esac
                        ;;
                esac
            fi
            return 8
        fi
        bytes=$(wc -c < "$destination" | tr -d '[:space:]') || return 8
        [[ "$bytes" =~ ^[0-9]+$ ]] && ((bytes <= transfer_maximum)) || {
            _log_error "GitHub download exceeds its size limit"; return 7;
        }
        reply=$(cat -- "$response_file") || return 8
        status="${reply%%$'\n'*}"
        if [[ "$status" == 200 ]]; then
            ((bytes <= maximum)) || {
                _log_error "GitHub download exceeds its size limit"; return 7;
            }
            return 0
        fi
        case "$status" in
            301|302|303|307|308)
                next="${reply#*$'\n'}"
                [[ "$reply" == *$'\n'* && -n "$next" && $redirects -lt 5 ]] || {
                    _log_error "Invalid or excessive GitHub download redirects"; return 8;
                }
                url="$next"; redirects=$((redirects + 1))
                ;;
            *)
                [[ "$status" =~ ^[0-9]{3}$ ]] || status=unknown
                _log_error "GitHub download failed with HTTP $status"
                if [[ "$source_fallback" == true ]]; then
                    case "$status" in 408|429|5[0-9][0-9]) return 1 ;; esac
                fi
                return 8
                ;;
        esac
    done
    return 8
)

# Validate exactly one published release object. A singleton array, boolean
# string, absent draft marker or mismatched tag is not a release identity.
_installer_api_release_id() {
    local file="$1" tag="$2"
    jq -er -s --arg tag "$tag" '
        def positive_id: type == "number" and . > 0 and . <= 9007199254740991 and floor == .;
        if length == 1 and (.[0] | type == "object" and
            (.id | positive_id) and (.tag_name | type == "string") and
            .tag_name == $tag and .draft == false)
        then .[0].id else error("invalid published release identity") end
    ' "$file" 2>/dev/null
}

_installer_api_latest() (
    local source_fallback="${1:-false}" directory tag
    _installer_token_api_dependencies || return $?
    directory=$(mktemp -d) || return 8
    trap 'rm -rf -- "$directory"' EXIT
    _installer_api_download "https://api.github.com/repos/$REPO/releases/latest" \
        "$directory/release.json" json 8388608 30 "$source_fallback" || return $?
    tag=$(jq -er -s 'if length == 1 and (.[0] | type == "object") and
        (.[0].tag_name | type == "string") then .[0].tag_name else error("invalid tag") end' \
        "$directory/release.json" 2>/dev/null) || {
        _log_error "Malformed GitHub release tag"; return 7;
    }
    _valid_release_version "$tag" &&
        _installer_api_release_id "$directory/release.json" "$tag" >/dev/null || {
        _log_error "GitHub release identity does not select a published tag"; return 7;
    }
    printf '%s\n' "$tag"
)

# Discover every page before selecting any asset. Build our own endpoint URLs;
# neither browser_download_url nor Link headers control repository selection.
# Keep the normalized inventory in private staging, not argv or a token cache.
_installer_api_prepare_assets() {
    local source_fallback="${1:-false}"
    if [[ "$_GITHUB_ASSET_REPO" == "$REPO" && "$_GITHUB_ASSET_TAG" == "$_VERSION" &&
          -f "$_GITHUB_ASSET_INDEX" && ! -L "$_GITHUB_ASSET_INDEX" ]]; then return 0; fi
    _installer_token_api_dependencies || return $?
    [[ -n "$_TEMP_DIR" && -d "$_TEMP_DIR" && ! -L "$_TEMP_DIR" ]] || return 8
    local directory release_id page=1 count
    directory=$(mktemp -d "$_TEMP_DIR/github-release.XXXXXXXX") || return 8
    _installer_api_download "https://api.github.com/repos/$REPO/releases/tags/${_VERSION//+/%2B}" \
        "$directory/release.json" json 8388608 30 "$source_fallback" || return $?
    release_id=$(_installer_api_release_id "$directory/release.json" "$_VERSION") || {
        _log_error "GitHub release identity does not match the selected published tag"; return 7;
    }
    printf '[]\n' > "$directory/assets.json" || return 8
    while ((page <= 101)); do
        _installer_api_download "https://api.github.com/repos/$REPO/releases/$release_id/assets?per_page=100&page=$page" \
            "$directory/page.json" json 8388608 30 "$source_fallback" || return $?
        if ! jq -e -s '
            def integer: type == "number" and . >= 0 and . <= 9007199254740991 and floor == .;
            if length == 1 and (.[0] | type == "array" and length <= 100) and
                all(.[0][]; type == "object" and (.id | integer and . > 0) and
                    (.name | type == "string" and length > 0 and length <= 1024 and
                        (test("[\u0000-\u001f\u007f]") | not)) and
                    (.size | integer) and (.state | type == "string"))
            then .[0] | map({id, name, size, state})
            else error("invalid release asset page") end
        ' "$directory/page.json" > "$directory/selected-page.json" 2>/dev/null; then
            _log_error "Malformed GitHub release asset page"; return 7
        fi
        count=$(jq -er 'length' "$directory/selected-page.json") || return 7
        if ! jq -e --slurpfile page "$directory/selected-page.json" '
            (. + $page[0]) as $assets |
            if ($assets | length <= 10000) and
                ($assets | group_by(.id) | all(.[]; length == 1)) and
                ($assets | group_by(.name) | all(.[]; length == 1))
            then $assets else error("duplicate or excessive release assets") end
        ' "$directory/assets.json" > "$directory/next-assets.json" 2>/dev/null; then
            _log_error "Duplicate GitHub release asset identity or inventory exceeds 10000 entries"; return 7
        fi
        mv -- "$directory/next-assets.json" "$directory/assets.json" || return 8
        if ((count < 100)); then
            _GITHUB_ASSET_REPO="$REPO"
            _GITHUB_ASSET_TAG="$_VERSION"
            _GITHUB_ASSET_INDEX="$directory/assets.json"
            return 0
        fi
        page=$((page + 1))
    done
    _log_error "GitHub release asset inventory exceeds 10000 entries"
    return 7
}

_installer_api_fetch_asset() {
    local asset="$1" destination="$2" maximum="$3" selection asset_id size actual
    local source_fallback="${4:-false}"
    _installer_api_prepare_assets "$source_fallback" || return $?
    selection=$(jq -r --arg name "$asset" --argjson maximum "$maximum" '
        map(select(.name == $name)) |
        if length == 0 then "missing"
        elif length == 1 and (.[0] | .state == "uploaded" and .size > 0 and .size <= $maximum)
        then .[0] | [.id, .size] | @tsv else "invalid" end
    ' "$_GITHUB_ASSET_INDEX") || return 7
    [[ "$selection" != missing ]] || return 1
    if [[ "$selection" == invalid ]]; then
        _log_error "Selected release asset is incomplete or exceeds its size limit: $asset"; return 7
    fi
    IFS=$'\t' read -r asset_id size <<< "$selection"
    # Presence in the inventory is authoritative. Auth failures, deleted
    # members or changed bytes are never optional misses. Only primary-payload
    # acquisition explicitly opts into classified source fallback; proof
    # downloads keep every discovered-member transport failure terminal.
    _installer_api_download "https://api.github.com/repos/$REPO/releases/assets/$asset_id" \
        "$destination" asset "$size" 300 "$source_fallback" || return $?
    actual=$(wc -c < "$destination" | tr -d '[:space:]') || return 8
    if [[ "$actual" != "$size" ]]; then
        _log_error "Release asset size changed after discovery: $asset"; return 7
    fi
}

# Anonymous requests distinguish proven absence from refusals before source
# fallback. Bound every response and the complete redirect chain, ignore curl
# configuration, and retain HTTP evidence when a transfer subsequently fails.
# Status 9 is internal: a denied anonymous API request may still resolve a
# public tag, or a denied public asset may use gh, but neither authorizes source.
_installer_public_download() (
    set +x
    local url="$1" destination="$2" maximum="$3" limit="$4" kind="$5"
    local status reply next remaining bytes part code escaped_url
    local redirects=0 deadline=$((SECONDS + limit))
    local response_file="$destination.http" transfer_maximum="$maximum"
    local -a transfer_statuses=() method=()
    [[ "$maximum" =~ ^[1-9][0-9]*$ && "$limit" =~ ^[1-9][0-9]*$ &&
       ( "$kind" == json || "$kind" == asset || "$kind" == head ) ]] || return 4
    command -v curl >/dev/null 2>&1 || return 3
    ((transfer_maximum >= 65536)) || transfer_maximum=65536
    [[ "$kind" != head ]] || method=(--head)
    while ((redirects <= 5)); do
        _installer_api_https_url "$url" || {
            _log_error "Refusing an unsafe public release redirect"; return 8;
        }
        if [[ "$kind" == json ]]; then
            _installer_api_in_scope "$url" || {
                _log_error "Public release API redirect changed the selected repository"; return 8;
            }
        elif [[ "$kind" == head && "$url" != "https://github.com/$REPO/releases/latest" ]]; then
            part="${url#"https://github.com/$REPO/releases/tag/"}"
            part="${part//%2B/+}"; part="${part//%2b/+}"
            [[ "$url" == "https://github.com/$REPO/releases/tag/"* ]] && _valid_release_version "$part" || {
                _log_error "Public release discovery left the selected repository tag route"; return 8;
            }
        fi
        remaining=$((deadline - SECONDS))
        if ((remaining <= 0)); then
            _log_error "Public release request exceeded its complete-transfer deadline"
            return 1
        fi
        escaped_url="${url//\\/\\\\}"; escaped_url="${escaped_url//\"/\\\"}"
        if ! printf 'url = "%s"\n' "$escaped_url" |
            curl -q --config - --silent --globoff --proto '=https' --proto-redir '=https' \
            --connect-timeout 15 --max-time "$remaining" --max-filesize "$transfer_maximum" \
            --user-agent 'dsr-installer' ${method[@]+"${method[@]}"} \
            --output /dev/fd/3 --write-out '%{http_code}\n%{redirect_url}' \
            3>&1 > "$response_file" 2>/dev/null | head -c "$((transfer_maximum + 1))" > "$destination"; then
            transfer_statuses=("${PIPESTATUS[@]}")
            for code in "${transfer_statuses[@]}"; do
                case "$code" in 129|130|131|143) _log_error "Release acquisition was cancelled"; return 5 ;; esac
            done
            [[ "${transfer_statuses[1]:-0}" != 42 ]] || return 5
            reply=$(cat -- "$response_file") || return 8
            status="${reply%%$'\n'*}"
            if [[ "${transfer_statuses[0]:-1}" == 0 && "${transfer_statuses[2]:-1}" == 0 ]]; then
                case "$status" in
                    000|200|408|429|5[0-9][0-9])
                        case "${transfer_statuses[1]:-0}" in
                            5|6|7|16|18|28|52|55|56|92|95) return 1 ;;
                        esac
                        ;;
                esac
            fi
            _log_error "Public release transfer failed without availability evidence"
            return 8
        fi
        bytes=$(wc -c < "$destination" | tr -d '[:space:]') || return 8
        [[ "$bytes" =~ ^[0-9]+$ ]] && ((bytes <= transfer_maximum)) || return 7
        reply=$(cat -- "$response_file") || return 8
        status="${reply%%$'\n'*}"
        if [[ "$status" == 200 ]]; then
            ((bytes <= maximum)) || return 7
            [[ "$kind" != head ]] || printf '%s\n' "$url"
            return 0
        fi
        case "$status" in
            301|302|303|307|308)
                next="${reply#*$'\n'}"
                [[ "$reply" == *$'\n'* && -n "$next" && $redirects -lt 5 ]] || return 8
                url="$next"; redirects=$((redirects + 1))
                ;;
            404|410|408|429|5[0-9][0-9]) return 1 ;;
            403) [[ "$kind" != json && "$kind" != asset ]] || return 9; return 8 ;;
            401) [[ "$kind" != asset ]] || return 9; return 8 ;;
            *) _log_error "Public release request failed with HTTP ${status:-unknown}"; return 8 ;;
        esac
    done
    return 8
)

# Fetch one exact asset for payloads AND their checksum/signature sidecars.
# Transport fallback happens here, before verification, never after it fails.
_fetch_release_asset() {
    local asset="$1" dest="$2" maximum="${3:-2147483648}" url status=0 failure=3
    local source_fallback="${4:-false}" gh_ambiguous=false
    $_OFFLINE_MODE && return 1
    [[ "$asset" =~ ^[A-Za-z0-9._+-]+$ && "$asset" != . && "$asset" != .. ]] || return 4
    if _installer_token_api_selected; then
        _installer_api_fetch_asset "$asset" "$dest" "$maximum" "$source_fallback"
        return $?
    fi
    url="https://github.com/$REPO/releases/download/$_VERSION/${asset//+/%2B}"
    if $_PREFER_GH && command -v gh &>/dev/null; then
        _installer_run_gh --bounded-output "$dest" "$maximum" release download "$_VERSION" --repo "github.com/$REPO" --pattern "$asset" --output - 2>/dev/null || status=$?
        if ((status == 0)); then
            [[ -f "$dest" && ! -L "$dest" && -s "$dest" ]] || return 7
            return 0
        fi
        case "$status" in 5|4|7) return "$status" ;; 1) gh_ambiguous=true ;; 3) ;; *) failure=8 ;; esac
    fi
    if command -v curl &>/dev/null; then
        status=0
        _installer_public_download "$url" "$dest" "$maximum" 300 asset || status=$?
        if ((status == 0)); then
            [[ -f "$dest" && ! -L "$dest" && -s "$dest" ]] || return 7
            return 0
        fi
        case "$status" in
            1) [[ "$failure" == 8 ]] || failure=1 ;;
            9) failure=8 ;;
            *) return "$status" ;;
        esac
    fi
    if ! $_PREFER_GH && command -v gh &>/dev/null; then
        status=0
        _installer_run_gh --bounded-output "$dest" "$maximum" release download "$_VERSION" --repo "github.com/$REPO" --pattern "$asset" --output - 2>/dev/null || status=$?
        if ((status == 0)); then
            [[ -f "$dest" && ! -L "$dest" && -s "$dest" ]] || return 7
            return 0
        fi
        case "$status" in 5|4|7) return "$status" ;; 1) gh_ambiguous=true ;; 3) ;; *) failure=8 ;; esac
    fi
    # A missing optional sidecar may proceed to another checksum filename
    # after curl independently proves availability failure. An ambiguous gh
    # failure cannot supply that evidence, or permit compiling the payload.
    if $gh_ambiguous && { [[ "$source_fallback" == true ]] || [[ "$failure" == 3 ]]; }; then
        return 8
    fi
    return "$failure"
}

# A tag becomes one URL and cache-path component; never accept API null,
# multiple results, redirects to other repositories, or path/query syntax.
_valid_release_version() {
    [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ && "$1" != null ]]
}

# Use authenticated discovery for private repos and an API-independent public
# redirect when the releases API is throttled. Never guess a tag from a date.
_get_latest_version() (
    local api_url="https://api.github.com/repos/$REPO/releases/latest"
    local version="" effective prefix="https://github.com/$REPO/releases/tag/"
    local status=0 failure=3 directory
    $_OFFLINE_MODE && return 4
    if _installer_token_api_selected; then
        _installer_api_latest "$_ALLOW_SOURCE_BUILD"
        return $?
    fi
    if $_PREFER_GH && command -v gh &>/dev/null; then
        version=$(_installer_run_gh release view --repo "github.com/$REPO" --json tagName --jq '.tagName' 2>/dev/null) || status=$?
        if ((status == 0)); then
            _valid_release_version "$version" || return 7
            printf '%s\n' "$version"; return 0
        fi
        case "$status" in 5|4) return "$status" ;; 3) ;; *) failure=8 ;; esac
    fi
    if command -v curl &>/dev/null; then
        directory=$(mktemp -d) || return 8
        trap 'rm -rf -- "$directory"' EXIT
        if command -v jq &>/dev/null; then
            status=0
            _installer_public_download "$api_url" "$directory/release.json" 8388608 30 json || status=$?
            if ((status == 0)); then
                version=$(jq -er -s 'if length == 1 and (.[0] | type == "object") and
                    (.[0].tag_name | type == "string") then .[0].tag_name else error("invalid release") end' \
                    "$directory/release.json" 2>/dev/null) && _valid_release_version "$version" &&
                    _installer_api_release_id "$directory/release.json" "$version" >/dev/null || {
                    _log_error "Malformed public release metadata"; return 7;
                }
                printf '%s\n' "$version"; return 0
            fi
            case "$status" in 1) [[ "$failure" == 8 ]] || failure=1 ;; 9) failure=8 ;; *) return "$status" ;; esac
        fi
        # HEAD follows only HTTPS redirects. Pin the final owner/repo and tag
        # route rather than accepting a login page, another repo, or /latest.
        status=0
        effective=$(_installer_public_download "https://github.com/$REPO/releases/latest" \
            "$directory/latest" 8388608 30 head) || status=$?
        if ((status == 0)) && [[ "$effective" == "$prefix"* ]]; then
            version="${effective#"$prefix"}"
            version="${version//%2B/+}"; version="${version//%2b/+}"
            if _valid_release_version "$version"; then
                _log_info "Resolved latest release without the GitHub API: $version"
                printf '%s\n' "$version"; return 0
            fi
        fi
        if ((status == 1)); then
            [[ "$failure" == 8 ]] || failure=1
        elif ((status == 0)); then
            return 8
        else
            return "$status"
        fi
    fi
    if ! $_PREFER_GH && command -v gh &>/dev/null; then
        status=0
        version=$(_installer_run_gh release view --repo "github.com/$REPO" --json tagName --jq '.tagName' 2>/dev/null) || status=$?
        if ((status == 0)); then
            _valid_release_version "$version" || return 7
            printf '%s\n' "$version"; return 0
        fi
        case "$status" in 5|4) return "$status" ;; 3) ;; *) failure=8 ;; esac
    fi
    _log_error "Cannot resolve latest release; use --version with an existing release tag"
    return "$failure"
)

# Accept exactly one SHA256 record for the RELEASE name, not the staging name.
# Hash-only sidecars are allowed only when fetched as <asset>.sha256.
_checksum_expected() {
    local manifest="$1" asset="$2" hash_only="${3:-false}"
    [[ -f "$manifest" && ! -L "$manifest" && -s "$manifest" ]] || return 1
    LC_ALL=C awk -v name="$asset" -v bare="$hash_only" '
        { sub(/\r$/, "") }
        /^[[:space:]]*$/ || /^#/ { next }
        {
            records++
            hash=substr($0,1,64); sep=substr($0,65,2); file=substr($0,67)
            if ((sep == "  " || sep == " *") && file == name) {
                count++; value=hash
                if (length(hash) != 64 || hash !~ /^[0-9a-fA-F]+$/) bad=1
            }
            if (bare == "true" && length($0) == 64 && $0 ~ /^[0-9a-fA-F]+$/) {
                raw++; value=$0
            }
        }
        END {
            if (!bad && ((count == 1 && raw == 0) || (count == 0 && raw == 1 && records == 1)))
                print tolower(value)
            else exit 1
        }' "$manifest"
}

# Hash stdin so filename quoting from sha256sum/shasum cannot alter the digest.
_file_sha256() {
    local result
    if command -v sha256sum &>/dev/null; then
        result=$(sha256sum < "$1") || return 1
    elif command -v shasum &>/dev/null; then
        result=$(shasum -a 256 < "$1") || return 1
    else
        _log_error "sha256sum or shasum is required"
        return 3
    fi
    result="${result%% *}"
    [[ "$result" =~ ^[0-9a-f]{64}$ ]] || return 1
    printf '%s\n' "$result"
}

# Check every acquisition path; write normalized evidence only after a match.
_verify_checksum() {
    local file="$1" asset="$2" expected actual candidate manifest hash_only=false
    manifest="$file.sha256"
    if [[ -e "$manifest" || -L "$manifest" ]]; then
        expected=$(_checksum_expected "$manifest" "$asset" true) || {
            _log_error "Invalid local checksum evidence for $asset"; return 1;
        }
    else
        if $_OFFLINE_MODE; then
            _log_error "Offline archive requires a .sha256 sidecar for $asset"
            return 1
        fi
        manifest="$file.checksums.download"
        local found=false fetch_status
        for candidate in "$asset.sha256" checksums.sha256 SHA256SUMS \
            "${TOOL_NAME}-${_VERSION#v}-SHA256SUMS.txt" SHA256SUMS.txt checksums.txt; do
            fetch_status=0
            _fetch_release_asset "$candidate" "$manifest" 8388608 || fetch_status=$?
            if ((fetch_status == 0)); then
                found=true
                [[ "$candidate" != "$asset.sha256" ]] || hash_only=true
                break
            fi
            # Only an absent inventory name can select the next checksum.
            ((fetch_status == 1)) || return "$fetch_status"
        done
        if ! $found; then
            _log_error "No release checksums available for $asset"
            return 1
        fi
        expected=$(_checksum_expected "$manifest" "$asset" "$hash_only") || {
            _log_error "Checksum manifest must contain exactly one valid entry for $asset"; return 1;
        }
    fi
    actual=$(_file_sha256 "$file") || return $?
    if [[ "$actual" != "$expected" ]]; then
        _log_error "Checksum mismatch for $asset"
        return 1
    fi
    printf '%s  %s\n' "$expected" "$asset" > "$file.sha256" || return 1
    _log_ok "Checksum verified: $asset"
}

# A configured key is a trust requirement, including cached and offline bytes.
# Missing signatures/tools never silently downgrade a signed installer.
_verify_minisign() {
    local file="$1"
    local asset="$2"

    # Skip if no public key configured
    # Do not repeat the full placeholder here: generation would replace both
    # sides of that comparison and silently disable every configured key.
    if [[ -z "$MINISIGN_PUBKEY" || "$MINISIGN_PUBKEY" == __MINISIGN_* ]]; then
        if $_REQUIRE_SIGNATURES; then
            _log_error "Signature verification required but no public key configured"
            return 1
        fi
        return 0
    fi

    if ! command -v minisign &>/dev/null; then
        _log_error "minisign required for the configured signing key but not installed"
        return 3
    fi

    local sig_file="${file}.minisig" fetch_status=0
    if [[ ! -e "$sig_file" && ! -L "$sig_file" ]]; then
        _fetch_release_asset "$asset.minisig" "$sig_file" 1048576 || fetch_status=$?
        if ((fetch_status != 0)); then
            _log_error "Signature unavailable for $asset"
            ((fetch_status != 5)) || return 5
            return 1
        fi
    fi
    [[ -f "$sig_file" && ! -L "$sig_file" && -s "$sig_file" ]] || return 1

    # Create temp file for public key
    local pubkey_file
    pubkey_file="${file}.pubkey"
    printf '%s\n' "$MINISIGN_PUBKEY" > "$pubkey_file" || return 1

    # Verify
    _log_info "Verifying signature..."
    local key_args=(-p "$pubkey_file")
    [[ "$MINISIGN_PUBKEY" == *$'\n'* ]] || key_args=(-P "$MINISIGN_PUBKEY")
    if minisign -Vm "$file" "${key_args[@]}" -x "$sig_file" >/dev/null 2>&1; then
        _log_ok "Signature verified"
        return 0
    else
        _log_error "Signature verification FAILED!"
        _log_error "The file may have been tampered with."
        return 1
    fi
}

# Validate both paths and entry types before extracting any bytes. The private
# extraction directory is new, so no pre-existing links can redirect writes.
_extract_archive() {
    local archive="$1"
    local dest_dir="$2"
    local format="$3" members listing member line count=0 types=0 untyped=false
    [[ -f "$archive" && ! -L "$archive" && -s "$archive" && ! -e "$dest_dir" && ! -L "$dest_dir" ]] || return 1
    local tar_args=()
    case "$format" in
        none|exe)
            mkdir -- "$dest_dir" || return 1
            cp -- "$archive" "$dest_dir/$_PRIMARY_INSTALL_NAME" || return 1
            return 0 ;;
        tar.gz|tgz) tar_args=(-z) ;;
        tar.xz) tar_args=(-J) ;;
        tar) ;;
        zip) command -v unzip &>/dev/null || return 3 ;;
        *) return 4 ;;
    esac
    if [[ "$format" == zip ]]; then
        members=$(unzip -Z1 "$archive" 2>/dev/null) || return 1
        listing=$(LC_ALL=C unzip -Z -l "$archive" 2>/dev/null) || return 1
    else
        # ${a[@]+"${a[@]}"}: plain tar has no flag, and an empty "${a[@]}"
        # is an unbound-variable abort under set -u before Bash 4.4.
        members=$(tar ${tar_args[@]+"${tar_args[@]}"} -tf "$archive" 2>/dev/null) || return 1
        listing=$(LC_ALL=C tar ${tar_args[@]+"${tar_args[@]}"} -tvf "$archive" 2>/dev/null) || return 1
    fi
    [[ -n "$members" ]] || return 1
    # Runs under `curl | bash`, which is Bash 3.2 on stock macOS: no
    # associative arrays. Collect normalized names, then look for repeats.
    local normalized="" duplicate
    while IFS= read -r member; do
        count=$((count + 1))
        [[ "$member" != /* && "$member" != *[[:cntrl:]]* && "$member" != *\\* && "$member" != *:* ]] || return 1
        while [[ "$member" == ./* ]]; do member="${member#./}"; done
        member="${member%/}"
        [[ -n "$member" && "$member" != . ]] || continue
        [[ "$member" != -* ]] || return 1
        case "/$member/" in *'/../'*|*'/./'*|*'//'*) return 1 ;; esac
        if [[ "$_INSTALL_PLATFORM" == windows/* ]]; then
            # A case-insensitive filesystem would overwrite these members
            # during extraction, hiding the duplicate from binary selection.
            member=$(printf '%s' "$member" | LC_ALL=C tr '[:upper:]' '[:lower:]') || return 1
        fi
        normalized+="$member"$'\n'
    done <<< "$members"
    # A failed sort/uniq must not read as "no duplicates" (pipefail is on).
    duplicate=$(printf '%s' "$normalized" | LC_ALL=C sort | LC_ALL=C uniq -d) || return 1
    duplicate="${duplicate%%$'\n'*}"
    [[ -z "$duplicate" ]] || { _log_error "Duplicate archive member: $duplicate"; return 1; }
    while IFS= read -r line; do
        if [[ "$format" == zip ]]; then
            case "$line" in 'Archive: '*|'Zip file size: '*) continue ;; esac
            [[ "$line" =~ ^[0-9]+[[:space:]]files?, ]] && continue
        fi
        case "${line:0:1}" in
            -|d) types=$((types + 1)) ;;
            '?')
                [[ "$format" == zip ]] || return 1
                untyped=true; types=$((types + 1)) ;;
            *) _log_error "Archive contains a link, special file, or unrecognized entry"; return 1 ;;
        esac
    done <<< "$listing"
    [[ "$count" -eq "$types" ]] || return 1
    if $untyped; then
        # ZIP writers may record permissions but omit S_IFREG (Python's
        # writestr does this). Accept zero type bits, not arbitrary unknown
        # types, and require an attribute record for every entry.
        local attributes=0 mode attribute_pattern='^[[:space:]]+Unix file attributes \(([0-7]{6}) octal\)'
        listing=$(LC_ALL=C unzip -Z -v "$archive" 2>/dev/null) || return 1
        while IFS= read -r line; do
            if [[ "$line" =~ $attribute_pattern ]]; then
                mode=$((8#${BASH_REMATCH[1]} & 0170000))
                ((mode == 0 || mode == 0100000 || mode == 0040000)) || return 1
                attributes=$((attributes + 1))
            fi
        done <<< "$listing"
        [[ "$attributes" -eq "$count" ]] || return 1
    fi
    mkdir -- "$dest_dir" || return 1
    if [[ "$format" == zip ]]; then
        unzip -q "$archive" -d "$dest_dir" || return 1
    else
        tar ${tar_args[@]+"${tar_args[@]}"} --no-same-owner --no-same-permissions -xf "$archive" -C "$dest_dir" || return 1
    fi
}

# Inspect bounded native headers without executing a downloaded program or
# requiring Python/file on the installer host. Bash 3.2 and BSD/GNU od work.
# These checks bind executable format and CPU, not every runtime dependency,
# minimum OS release, CPU extension, or libc symbol version.
_installer_header_bytes() {
    local path="$1" offset="$2" count="$3" data
    local -a bytes=()
    data=$(LC_ALL=C od -An -v -tu1 -j "$offset" -N "$count" "$path" 2>/dev/null) || return 1
    data="${data//$'\n'/ }"
    read -r -a bytes <<< "$data"
    (( ${#bytes[@]} == count )) || return 1
    printf '%s\n' "${bytes[*]}"
}

# Decode at most eight header bytes, refusing offsets outside a 32-bit file
# extent before multiplication can overflow shell arithmetic. Payloads larger
# than 4 GiB require a different admission policy, not a truncated offset.
_installer_header_uint() {
    local endian="$1" value=0 index byte
    shift
    local -a digits=("$@")
    (( ${#digits[@]} > 0 && ${#digits[@]} <= 8 )) || return 1
    for ((index=0; index<${#digits[@]}; index++)); do
        if [[ "$endian" == le ]]; then byte="${digits[${#digits[@]}-index-1]}"
        else byte="${digits[index]}"; fi
        [[ "$byte" =~ ^[0-9]+$ ]] && (( byte <= 255 && value <= 16777215 )) || return 1
        value=$((value * 256 + byte))
    done
    printf '%s\n' "$value"
}

_installer_macho_slice() {
    local path="$1" offset="$2" length="$3" expected_cpu="$4" expected_subtype="${5:-}"
    local data endian header_size cpu subtype kind commands command_bytes magic
    local -a header=()
    (( length >= 32 )) || return 1
    data=$(_installer_header_bytes "$path" "$offset" 32) || return 1
    read -r -a header <<< "$data"
    magic="${header[0]} ${header[1]} ${header[2]} ${header[3]}"
    case "$magic" in
        '207 250 237 254') endian=le; header_size=32 ;;
        '254 237 250 207') endian=be; header_size=32 ;;
        '206 250 237 254') endian=le; header_size=28 ;;
        '254 237 250 206') endian=be; header_size=28 ;;
        *) return 1 ;;
    esac
    cpu=$(_installer_header_uint "$endian" "${header[@]:4:4}") || return 1
    subtype=$(_installer_header_uint "$endian" "${header[@]:8:4}") || return 1
    kind=$(_installer_header_uint "$endian" "${header[@]:12:4}") || return 1
    commands=$(_installer_header_uint "$endian" "${header[@]:16:4}") || return 1
    command_bytes=$(_installer_header_uint "$endian" "${header[@]:20:4}") || return 1
    [[ "$cpu" == "$expected_cpu" && ( -z "$expected_subtype" || "$subtype" == "$expected_subtype" ) ]] || return 1
    # Current Intel/ARM macOS slices are little-endian, even inside a fat
    # container whose table is big-endian. Legacy extra slices may differ.
    case "$cpu" in 16777223|16777228) [[ "$endian" == le ]] || return 1 ;; esac
    (( kind == 2 && commands > 0 && commands <= command_bytes / 8 &&
       command_bytes <= length - header_size )) || return 1
    if (( cpu & 16777216 )); then (( header_size == 32 )) || return 1
    else (( header_size == 28 )) || return 1; fi
}

_installer_native_payload() {
    local path="$1" size="$3" data magic os="${2%/*}" arch="${2#*/}"
    local class machine expected_class expected_machine kind version offset width entry
    local header_size ph_size ph_count expected_ph_size cpu subtype count table_size stride
    local length align index prior found=false endian=be optional_size optional_magic sections flags subsystem
    local -a header=() row=() starts=() ends=()
    data=$(_installer_header_bytes "$path" 0 4) || return 1
    read -r -a header <<< "$data"
    magic="${header[*]}"
    case "$magic" in
        '127 69 76 70')
            [[ "$os" == linux || "$os" == freebsd ]] || return 1
            (( size >= 52 )) || return 1
            data=$(_installer_header_bytes "$path" 0 52) || return 1
            read -r -a header <<< "$data"
            class="${header[4]}"
            [[ "${header[5]}" == 1 && "${header[6]}" == 1 ]] || return 1
            case "$os:${header[7]}" in linux:0|linux:3|freebsd:0|freebsd:9) ;; *) return 1 ;; esac
            case "$arch" in
                amd64) expected_class=2; expected_machine=62 ;;
                arm64) expected_class=2; expected_machine=183 ;;
                386) expected_class=1; expected_machine=3 ;;
                armv7) expected_class=1; expected_machine=40 ;;
                *) return 1 ;;
            esac
            machine=$(_installer_header_uint le "${header[@]:18:2}") || return 1
            kind=$(_installer_header_uint le "${header[@]:16:2}") || return 1
            version=$(_installer_header_uint le "${header[@]:20:4}") || return 1
            (( class == expected_class && machine == expected_machine &&
               (kind == 2 || kind == 3) && version == 1 )) || return 1
            if (( class == 2 )); then
                data=$(_installer_header_bytes "$path" 0 64) || return 1
                read -r -a header <<< "$data"
                header_size=64; width=8; expected_ph_size=56
                offset=$(_installer_header_uint le "${header[@]:32:8}") || return 1
                ph_size=$(_installer_header_uint le "${header[@]:54:2}") || return 1
                ph_count=$(_installer_header_uint le "${header[@]:56:2}") || return 1
                length=$(_installer_header_uint le "${header[@]:52:2}") || return 1
            else
                header_size=52; width=4; expected_ph_size=32
                offset=$(_installer_header_uint le "${header[@]:28:4}") || return 1
                ph_size=$(_installer_header_uint le "${header[@]:42:2}") || return 1
                ph_count=$(_installer_header_uint le "${header[@]:44:2}") || return 1
                length=$(_installer_header_uint le "${header[@]:40:2}") || return 1
            fi
            entry="${header[*]:24:width}"
            [[ "$entry" == *[1-9]* ]] || return 1
            (( length == header_size && offset >= header_size && ph_size == expected_ph_size &&
               ph_count > 0 && ph_count < 65535 && offset + ph_size * ph_count <= size ))
            ;;
        '207 250 237 254'|'254 237 250 207'|'206 250 237 254'|'254 237 250 206')
            [[ "$os" == darwin ]] || return 1
            case "$arch" in amd64) cpu=16777223 ;; arm64) cpu=16777228 ;; *) return 1 ;; esac
            _installer_macho_slice "$path" 0 "$size" "$cpu"
            ;;
        '202 254 186 190'|'190 186 254 202'|'202 254 186 191'|'191 186 254 202')
            [[ "$os" == darwin ]] || return 1
            case "$arch" in amd64) expected_machine=16777223 ;; arm64) expected_machine=16777228 ;; *) return 1 ;; esac
            case "$magic" in
                '202 254 186 190') stride=20; endian=be ;;
                '190 186 254 202') stride=20; endian=le ;;
                '202 254 186 191') stride=32; endian=be ;;
                *) stride=32; endian=le ;;
            esac
            data=$(_installer_header_bytes "$path" 4 4) || return 1
            read -r -a header <<< "$data"
            count=$(_installer_header_uint "$endian" "${header[@]}") || return 1
            table_size=$((8 + count * stride))
            (( count > 0 && count <= 64 && table_size <= size )) || return 1
            for ((index=0; index<count; index++)); do
                data=$(_installer_header_bytes "$path" "$((8 + index * stride))" "$stride") || return 1
                read -r -a row <<< "$data"
                cpu=$(_installer_header_uint "$endian" "${row[@]:0:4}") || return 1
                subtype=$(_installer_header_uint "$endian" "${row[@]:4:4}") || return 1
                if (( stride == 32 )); then
                    offset=$(_installer_header_uint "$endian" "${row[@]:8:8}") || return 1
                    length=$(_installer_header_uint "$endian" "${row[@]:16:8}") || return 1
                    align=$(_installer_header_uint "$endian" "${row[@]:24:4}") || return 1
                    [[ "${row[*]:28:4}" == '0 0 0 0' ]] || return 1
                else
                    offset=$(_installer_header_uint "$endian" "${row[@]:8:4}") || return 1
                    length=$(_installer_header_uint "$endian" "${row[@]:12:4}") || return 1
                    align=$(_installer_header_uint "$endian" "${row[@]:16:4}") || return 1
                fi
                (( offset >= table_size && length >= 32 && offset + length <= size &&
                   align <= 31 && offset % (1 << align) == 0 )) || return 1
                for ((prior=0; prior<index; prior++)); do
                    (( offset >= ends[prior] || offset + length <= starts[prior] )) || return 1
                done
                starts+=("$offset"); ends+=("$((offset + length))")
                _installer_macho_slice "$path" "$offset" "$length" "$cpu" "$subtype" || return 1
                [[ "$cpu" != "$expected_machine" ]] || found=true
            done
            $found
            ;;
        *)
            [[ "${header[0]} ${header[1]}" == '77 90' && "$os" == windows && $size -ge 64 ]] || return 1
            data=$(_installer_header_bytes "$path" 60 4) || return 1
            read -r -a header <<< "$data"
            offset=$(_installer_header_uint le "${header[@]}") || return 1
            (( offset >= 64 && offset + 24 <= size )) || return 1
            data=$(_installer_header_bytes "$path" "$offset" 24) || return 1
            read -r -a header <<< "$data"
            [[ "${header[*]:0:4}" == '80 69 0 0' ]] || return 1
            machine=$(_installer_header_uint le "${header[@]:4:2}") || return 1
            sections=$(_installer_header_uint le "${header[@]:6:2}") || return 1
            optional_size=$(_installer_header_uint le "${header[@]:20:2}") || return 1
            flags=$(_installer_header_uint le "${header[@]:22:2}") || return 1
            case "$arch" in
                amd64) expected_machine=34404; optional_magic=523; width=112 ;;
                arm64) expected_machine=43620; optional_magic=523; width=112 ;;
                386) expected_machine=332; optional_magic=267; width=96 ;;
                *) return 1 ;;
            esac
            (( machine == expected_machine && sections > 0 && sections <= 96 &&
               (flags & 2) != 0 && (flags & 8192) == 0 && optional_size >= width &&
               offset + 24 + optional_size + sections * 40 <= size )) || return 1
            data=$(_installer_header_bytes "$path" "$((offset + 24))" "$width") || return 1
            read -r -a header <<< "$data"
            kind=$(_installer_header_uint le "${header[@]:0:2}") || return 1
            entry=$(_installer_header_uint le "${header[@]:16:4}") || return 1
            subsystem=$(_installer_header_uint le "${header[@]:68:2}") || return 1
            (( kind == optional_magic && entry > 0 && (subsystem == 2 || subsystem == 3) ))
            ;;
    esac
}

_installer_validate_executable() {
    local path="$1" platform="$2" size data line interpreter syntax_status
    [[ -f "$path" && ! -L "$path" && -s "$path" ]] || return 7
    if [[ "$_TARGET_TRIPLE" == portable-bash && -z "$_LIBC" ]] && _portable_bash_release "$platform"; then
        for interpreter in '/usr/bin/env bash' /bin/bash /usr/bin/bash; do
            if head -c "$((3 + ${#interpreter}))" "$path" | cmp -s - <(printf '#!%s\n' "$interpreter"); then
                if LC_ALL=C tr -d '\000' < "$path" | cmp -s - "$path"; then
                    "$BASH" --noprofile --norc -p -n -- "$path" && return 0
                    syntax_status=$?
                    ((syntax_status < 129)) || return 5
                fi
                break
            fi
        done
        _log_error "Invalid standalone Bash release command: ${path##*/}"
        return 7
    fi
    command -v od >/dev/null 2>&1 || { _log_error 'od is required to inspect executable headers'; return 3; }
    size=$(wc -c < "$path" | tr -d '[:space:]') || return 1
    [[ "$size" =~ ^[1-9][0-9]*$ && ${#size} -le 10 ]] && (( size <= 4294967295 )) || return 7
    data=$(_installer_header_bytes "$path" 0 2) || return 7
    if [[ "$data" == '35 33' ]]; then
        # Script launchers are intentional release payloads even for compiled
        # projects. Recognize their interpreter declaration, never run it.
        line=$(LC_ALL=C head -c 4096 "$path") || return 1
        line="${line%%$'\n'*}"
        line="${line%$'\r'}"
        [[ "$line" =~ ^#![[:blank:]]*/[^[:space:][:cntrl:]]+ ]] && return 0
    elif _installer_native_payload "$path" "$platform" "$size"; then
        return 0
    fi
    _log_error "Executable format or architecture does not match $platform: ${path##*/}"
    return 7
}

# GNU and BSD stat use different format switches. This identity check is also
# used for the private owner file, so cleanup cannot remove a replacement lock.
_install_lock_identity() {
    local value
    value=$(stat -c '%d:%i' -- "$1" 2>/dev/null) ||
        value=$(stat -f '%d:%i' "$1" 2>/dev/null) || return 1
    [[ "$value" =~ ^[0-9]+:[0-9]+$ ]] || return 1
    printf '%s\n' "$value"
}

_install_lock_owned() {
    local directory="$1" directory_identity="$2" owner_identity="$3" owner="$4" observed
    [[ -d "$directory" && ! -L "$directory" && -f "$directory/owner" && ! -L "$directory/owner" ]] || return 1
    [[ "$(_install_lock_identity "$directory")" == "$directory_identity" &&
       "$(_install_lock_identity "$directory/owner")" == "$owner_identity" ]] || return 1
    observed=$(cat -- "$directory/owner") || return 1
    [[ "$observed" == "$owner" ]]
}

# File identities distinguish our renamed payloads from a later user's edit.
# Keep this producer in Bash: ordinary release installation needs no Python.
_install_file_record() {
    local path="$1" before after hash mode value
    local fields=()
    [[ -f "$path" && ! -L "$path" ]] || return 1
    before=$(stat -c '%d %i %a %u %g %h %s' -- "$path" 2>/dev/null) ||
        before=$(stat -f '%d %i %Lp %u %g %l %z' "$path" 2>/dev/null) || return 1
    read -r -a fields <<< "$before"
    [[ ${#fields[@]} -eq 7 && "${fields[2]}" =~ ^[0-7]{1,4}$ ]] || return 1
    for value in "${fields[@]}"; do [[ "$value" =~ ^[0-9]+$ ]] || return 1; done
    mode=$((8#${fields[2]}))
    hash=$(_file_sha256 "$path") || return $?
    after=$(stat -c '%d %i %a %u %g %h %s' -- "$path" 2>/dev/null) ||
        after=$(stat -f '%d %i %Lp %u %g %l %z' "$path" 2>/dev/null) || return 1
    [[ -f "$path" && ! -L "$path" && "$before" == "$after" ]] || return 1
    printf '{"identity":"%s:%s","nlink":%s,"mode":%s,"uid":%s,"gid":%s,"size":%s,"sha256":"%s"}' \
        "${fields[0]}" "${fields[1]}" "${fields[5]}" "$mode" "${fields[3]}" "${fields[4]}" "${fields[6]}" "$hash"
}

_install_destination_record() {
    if [[ -e "$1" || -L "$1" ]]; then _install_file_record "$1"
    else printf 'null'; fi
}

# Stage the complete family and backups on the destination filesystem before
# replacing its first member. On failure, restore every touched destination;
# unrelated executables are never moved or removed.
# This function is launched only as a background job by _install_binaries.
# A second function-body subshell would hide the actual writer behind $! and
# leave it running when the parent forwards a signal to its tracked child.
_install_family_transaction() {
    # Job control in the foreground parent gives this writer its own group.
    # All its utility children remain in that group after the writer dies.
    set +m
    local dest_dir="$1" startup="$2"; shift 2
    local sources=("$@") hashes=() sizes=() previous=() originals=() candidates=() backups=() restorations=()
    local name path hash size previous_hash backup_hash index=0 stage='' committed=false touched=0
    local receipt='[' separator='' original_dir="$dest_dir"
    local install_lock='' lock_identity='' owner_identity='' lock_owner='' lock_held=false lock_setup_interrupted=false
    local writer_pid='' writer_group='' writer_host='' writer_host_hex='' directory_hex='' process_scope=global startup_deadline=$((SECONDS + 5))
    local directory_identity='' stage_identity='' journal='' journal_hash='' original_record backup_record rollback_record candidate_record
    local original_identity='' original_identities='|'
    while ((SECONDS < startup_deadline)); do
        if [[ -f "$startup" && ! -L "$startup" ]] && IFS= read -r writer_pid < "$startup"; then break; fi
        sleep 0.01
    done
    [[ "$writer_pid" =~ ^[1-9][0-9]*$ ]] || exit 3
    writer_group=$(ps -o pgid= -p "$writer_pid") || exit 3
    writer_group="${writer_group//[[:space:]]/}"
    [[ "$writer_group" == "$writer_pid" ]] || { _log_error 'Cannot isolate the installation writer'; exit 3; }
    writer_host=$(uname -n) || exit 3
    writer_host_hex=$(printf '%s' "$writer_host" | od -An -tx1 | tr -d '[:space:]') || exit 3
    if [[ "$_INSTALL_PLATFORM" == linux/* ]]; then
        process_scope=$(readlink /proc/self/ns/pid) || {
            _log_error 'Linux installation custody requires procfs PID namespace identity'; exit 3;
        }
        [[ "$process_scope" =~ ^pid:\[[0-9]+\]$ ]] || exit 3
    fi
    [[ ${#sources[@]} -eq ${#_INSTALL_NAMES[@]} && ${#sources[@]} -gt 0 ]] || exit 1
    for path in "${sources[@]}"; do
        [[ -f "$path" && ! -L "$path" && -s "$path" ]] || exit 1
        hash=$(_file_sha256 "$path") || exit 1
        [[ "$hash" =~ ^[0-9a-fA-F]{64}$ ]] || exit 1
        size=$(wc -c < "$path" | tr -d '[:space:]') || exit 1
        [[ "$size" =~ ^[1-9][0-9]*$ ]] || exit 1
        hashes+=("$hash"); sizes+=("$size")
    done
    if [[ -L "$dest_dir" ]]; then
        # A symlinked bin dir (dotfile managers) is the user's choice: install
        # into the directory it resolves to rather than through the link.
        # Empty CDPATH: a relative --dir must not be resolved via CDPATH,
        # which also makes cd print the directory into this capture.
        dest_dir=$(CDPATH='' cd -P -- "$dest_dir" 2>/dev/null && pwd -P) || {
            _log_error "Install directory is a dangling or unusable symlink: $original_dir"; exit 1;
        }
    fi
    mkdir -p -- "$dest_dir" || exit 1
    dest_dir=$(CDPATH='' cd -P -- "$dest_dir" && pwd -P) || exit 1
    if ! directory_identity=$(_install_lock_identity "$dest_dir"); then
        _log_error "stat cannot identify the installation directory; refusing unprotected replacement: $dest_dir"
        exit 3
    fi
    install_lock="$dest_dir/.dsr-install.lock"
    lock_owner="pid=$writer_pid tool=$TOOL_NAME token=$RANDOM-$RANDOM-$RANDOM"
    _finish_family_transaction() {
        local status=$? restore_index restore_name current_record failed=false outcome=rolled-back
        trap - EXIT
        # Keep ownership through restoration even if the caller repeats TERM.
        trap '' HUP INT TERM
        if $lock_held; then
            if [[ -z "$owner_identity" ]]; then
                # Setup failed before a complete owner record. Remove only an
                # empty directory whose identity is still ours; never recurse.
                if [[ -n "$lock_identity" && ! -L "$install_lock" &&
                      "$(_install_lock_identity "$install_lock")" == "$lock_identity" ]]; then
                    rmdir -- "$install_lock" 2>/dev/null ||
                        _log_error "Incomplete installation lock retained for inspection: $install_lock"
                fi
                exit "$status"
            fi
            if ! _install_lock_owned "$install_lock" "$lock_identity" "$owner_identity" "$lock_owner"; then
                _log_error "Installation lock ownership changed; refusing uncoordinated rollback or cleanup"
                [[ -z "$stage" ]] || _log_error "Recovery files retained at: $stage"
                exit 1
            fi
        fi
        if ! $committed; then
            # Inspect the complete family before restoring its first member.
            # An independent edit must not be overwritten by our error handler.
            restore_index=0
            while ((touched > 0 && restore_index < ${#originals[@]})); do
                restore_name="${_INSTALL_NAMES[$restore_index]}"
                current_record=$(_install_destination_record "$dest_dir/$restore_name") || failed=true
                if [[ "$current_record" != "${originals[$restore_index]}" &&
                      "$current_record" != "${candidates[$restore_index]}" &&
                      "$current_record" != "${restorations[$restore_index]}" ]]; then failed=true; fi
                if [[ "${originals[$restore_index]}" != null ]]; then
                    [[ "$(_install_file_record "$stage/old/$restore_name")" == "${backups[$restore_index]}" &&
                       "$(_install_file_record "$stage/restore/$restore_name")" == "${restorations[$restore_index]}" ]] || failed=true
                fi
                restore_index=$((restore_index + 1))
            done
            if $failed; then
                _log_error "Install destination changed outside this transaction; preserving family and recovery evidence: $stage"
                exit 1
            fi
            restore_index=$((touched - 1))
            while ((restore_index >= 0)); do
                restore_name="${_INSTALL_NAMES[$restore_index]}"
                current_record=$(_install_destination_record "$dest_dir/$restore_name") || { failed=true; break; }
                if [[ "$current_record" == "${originals[$restore_index]}" ||
                      "$current_record" == "${restorations[$restore_index]}" ]]; then
                    restore_index=$((restore_index - 1))
                    continue
                elif [[ "$current_record" != "${candidates[$restore_index]}" ]]; then
                    failed=true
                    break
                elif [[ "${previous[$restore_index]}" == true ]]; then
                    [[ "$(_install_file_record "$stage/restore/$restore_name")" == "${restorations[$restore_index]}" ]] || { failed=true; break; }
                    mv -f -- "$stage/restore/$restore_name" "$dest_dir/$restore_name" || { failed=true; break; }
                else
                    rm -f -- "$dest_dir/$restore_name" || { failed=true; break; }
                fi
                restore_index=$((restore_index - 1))
            done
        else
            outcome=committed
        fi
        if $failed; then
            _log_error "Could not restore every previous binary; recovery files and installation lock retained: $stage"
            exit 1
        fi
        if [[ -n "$journal_hash" ]]; then
            # A complete marker is written only after all replacements or all
            # restorations finished. It makes cleanup interruption recoverable.
            if ! (umask 077; printf '%s\n%s\n' "$outcome" "$journal_hash" > "$install_lock/completion.pending") ||
               ! mv -- "$install_lock/completion.pending" "$install_lock/completion"; then
                _log_error "Cannot record completed installation; recovery evidence retained: $stage"
                exit 1
            fi
        fi
        if $lock_held; then
            if ! _install_lock_owned "$install_lock" "$lock_identity" "$owner_identity" "$lock_owner"; then
                _log_error "Could not release the owned installation lock; inspect before retrying: $install_lock"
                exit 1
            fi
            if [[ -n "$stage" ]]; then
                # Retire the common lock atomically before deleting backups.
                # A killed cleanup cannot strand an active lock with no journal.
                if [[ "$(_install_lock_identity "$stage")" != "$stage_identity" || -e "$stage/lock" || -L "$stage/lock" ]] ||
                   ! mv -- "$install_lock" "$stage/lock" ||
                   ! _install_lock_owned "$stage/lock" "$lock_identity" "$owner_identity" "$lock_owner"; then
                    _log_error "Cannot retire installation custody; evidence retained: $stage"
                    exit 1
                fi
            elif ! rm -- "$install_lock/owner" || ! rmdir -- "$install_lock"; then
                _log_error "Could not release the owned installation lock; inspect before retrying: $install_lock"
                exit 1
            fi
        fi
        [[ -z "$stage" ]] || rm -rf -- "$stage"
        exit "$status"
    }
    trap _finish_family_transaction EXIT
    # Record signals during the few setup commands, then handle cancellation
    # once ownership can be released safely. Do not silently ignore a signal.
    trap 'lock_setup_interrupted=true' HUP INT TERM
    # One backend for every installer/PATH. Portable mkdir provides exclusion
    # on macOS and FreeBSD too; a flock fallback would split the writer set.
    if ! (umask 077; mkdir -- "$install_lock") 2>/dev/null; then
        if [[ ! -e "$install_lock" && ! -L "$install_lock" ]]; then
            _log_error "Cannot create the installation lock; check directory permissions and free space: $dest_dir"
            exit 1
        fi
        _log_error "Installation directory is busy or its lock needs inspection: $install_lock"
        _log_info 'Wait for the active installer to finish, then retry.'
        _log_info 'If it stopped unexpectedly, run this installer with --recover --yes and the same --dir; --yes alone does not steal locks.'
        exit 2
    fi
    lock_held=true
    lock_identity=$(_install_lock_identity "$install_lock") || {
        _log_error "Cannot identify the new installation lock; inspect before retrying: $install_lock"
        exit 1
    }
    (umask 077; printf '%s\n' "$lock_owner" > "$install_lock/owner") || exit 1
    owner_identity=$(_install_lock_identity "$install_lock/owner") || {
        _log_error "Cannot identify the installation lock owner; inspect before retrying: $install_lock"
        exit 1
    }
    trap 'exit 5' HUP INT TERM
    $lock_setup_interrupted && exit 5
    _install_lock_owned "$install_lock" "$lock_identity" "$owner_identity" "$lock_owner" || exit 1
    # Foreground consent is bound to the exact observed files. Recheck it
    # under the common writer lock before staging any replacement.
    for name in "${_INSTALL_NAMES[@]}"; do
        path="$dest_dir/$name"
        [[ ! -L "$path" && ( ! -e "$path" || -f "$path" ) ]] || {
            _log_error "Refusing a linked or non-regular install destination: $path"; exit 1;
        }
        if [[ -f "$path" ]]; then
            original_identity=$(_install_lock_identity "$path") || exit 1
            case "$original_identities" in
                *"|$original_identity|"*) _log_error 'Two installed family members share an inode; separate them before replacement'; exit 4 ;;
            esac
            original_identities+="$original_identity|"
        fi
        if [[ -f "$path" ]] && ! $_AUTO_YES; then
            if [[ "${_INSTALL_APPROVALS[$index]:-}" != "$(_install_file_record "$path")" ]]; then
                _log_error "Install destination changed after overwrite consent; retry: $path"
                exit 1
            fi
        elif ! $_AUTO_YES && [[ "${_INSTALL_APPROVALS[$index]:-absent}" != absent ]]; then
            _log_error "Install destination disappeared after overwrite consent; retry: $path"
            exit 1
        fi
        index=$((index + 1))
    done
    stage=$(umask 077; mktemp -d "$dest_dir/.${BINARY_NAME}.install.XXXXXXXX") || exit 1
    stage_identity=$(_install_lock_identity "$stage") || exit 1
    (umask 077; mkdir -- "$stage/new" "$stage/old" "$stage/restore") || exit 1
    # Unix paths are bytes and need not be UTF-8. Hex keeps journal JSON valid
    # and binds their exact spelling without requiring Python during install.
    directory_hex=$(printf '%s' "$dest_dir" | od -An -tx1 | tr -d '[:space:]') || exit 1
    journal='{"schema_version":1,"tool":"'"$(_json_escape_str "$TOOL_NAME")"'","repository":"'"$(_json_escape_str "$REPO")"'","platform":"'"$(_json_escape_str "$_INSTALL_PLATFORM")"'","directory_hex":"'"$directory_hex"'","directory_identity":"'"$directory_identity"'","lock_identity":"'"$lock_identity"'","owner_identity":"'"$owner_identity"'","owner":"'"$(_json_escape_str "$lock_owner")"'","process_group":'"$writer_pid"',"process_scope":"'"$process_scope"'","hostname_hex":"'"$writer_host_hex"'","stage":"'"${stage##*/}"'","stage_identity":"'"$stage_identity"'","members":['
    index=0
    for name in "${_INSTALL_NAMES[@]}"; do
        cp -- "${sources[$index]}" "$stage/new/$name" || exit 1
        chmod 755 "$stage/new/$name" || exit 1
        [[ "$(_file_sha256 "$stage/new/$name")" == "${hashes[$index]}" ]] || exit 1
        _installer_validate_executable "$stage/new/$name" "$_INSTALL_PLATFORM" || exit $?
        candidate_record=$(_install_file_record "$stage/new/$name") || exit 1
        path="$dest_dir/$name"
        if [[ -f "$path" && ! -L "$path" ]]; then
            original_record=$(_install_file_record "$path") || exit 1
            cp -p -- "$path" "$stage/old/$name" || exit 1
            previous_hash=$(_file_sha256 "$path") || exit 1
            backup_hash=$(_file_sha256 "$stage/old/$name") || exit 1
            [[ "$previous_hash" == "$backup_hash" ]] || exit 1
            backup_record=$(_install_file_record "$stage/old/$name") || exit 1
            cp -p -- "$stage/old/$name" "$stage/restore/$name" || exit 1
            rollback_record=$(_install_file_record "$stage/restore/$name") || exit 1
            [[ "$(_install_file_record "$path")" == "$original_record" &&
               "${original_record#*,\"mode\":}" == "${backup_record#*,\"mode\":}" &&
               "${original_record#*,\"mode\":}" == "${rollback_record#*,\"mode\":}" ]] || exit 1
            previous+=(true)
        elif [[ ! -e "$path" && ! -L "$path" ]]; then
            original_record=null; backup_record=null; rollback_record=null
            previous+=(false)
        else
            exit 1
        fi
        receipt+="$separator"'{"name":"'"$(_json_escape_str "$name")"'","path":"'"$(_json_escape_str "$original_dir/$name")"'","sha256":"'"${hashes[$index]}"'","size_bytes":'"${sizes[$index]}"'}'
        journal+="$separator"'{"name":"'"$name"'","original":'"$original_record"',"backup":'"$backup_record"',"rollback":'"$rollback_record"',"candidate":'"$candidate_record"'}'
        originals+=("$original_record"); candidates+=("$candidate_record"); backups+=("$backup_record"); restorations+=("$rollback_record")
        separator=,
        index=$((index + 1))
    done
    receipt+=']'
    journal+=']}'
    (umask 077; printf '%s\n' "$journal" > "$install_lock/journal.pending") || exit 1
    mv -- "$install_lock/journal.pending" "$install_lock/journal.json" || exit 1
    journal_hash=$(_file_sha256 "$install_lock/journal.json") || exit 1
    index=0
    for name in "${_INSTALL_NAMES[@]}"; do
        [[ "$(_install_destination_record "$dest_dir/$name")" == "${originals[$index]}" ]] || {
            _log_error "Install destination changed during staging; preserving it: $name"; exit 1;
        }
        index=$((index + 1))
    done
    index=0
    for name in "${_INSTALL_NAMES[@]}"; do
        _install_lock_owned "$install_lock" "$lock_identity" "$owner_identity" "$lock_owner" || exit 1
        path="$dest_dir/$name"
        [[ "$(_install_destination_record "$path")" == "${originals[$index]}" ]] || {
            _log_error "Install destination changed before replacement; preserving it: $name"; exit 1;
        }
        touched=$((index + 1))
        mv -f -- "$stage/new/$name" "$path" || exit 1
        index=$((index + 1))
    done
    index=0
    for name in "${_INSTALL_NAMES[@]}"; do
        path="$dest_dir/$name"
        [[ -f "$path" && ! -L "$path" && -x "$path" ]] || exit 1
        [[ "$(_file_sha256 "$path")" == "${hashes[$index]}" ]] || exit 1
        index=$((index + 1))
    done
    committed=true
    for name in "${_INSTALL_NAMES[@]}"; do _log_ok "Installed to: $original_dir/$name"; done
    if [[ ":$PATH:" != *":$dest_dir:"* && ":$PATH:" != *":$original_dir:"* ]]; then
        _log_warn "$dest_dir is not in your PATH"
        _log_info "Add to your shell config:"
        _log_info "  export PATH=\"\$PATH:$dest_dir\""
    fi

    printf '%s\n' "$receipt"
    exit $?
}

_install_binaries() {
    local receipt receipt_file family_pid='' previous_traps interrupted=false status=0 monitor=false cancel_guard=''
    local name path approval response
    _INSTALL_APPROVALS=()
    # A job-control process group must not read a foreground terminal. Obtain
    # consent here, then let the writer validate the exact files under lock.
    if ! $_AUTO_YES; then
        for name in "${_INSTALL_NAMES[@]}"; do
            path="$_INSTALL_DIR/$name"
            if [[ -f "$path" && ! -L "$path" ]]; then
                if $_NON_INTERACTIVE; then
                    _log_error "Binary already exists at $path"
                    _log_info 'Use --yes to overwrite or remove it manually'
                    return 1
                fi
                approval=$(_install_file_record "$path") || return 1
                _log_warn "Binary already exists: $path"
                response=''
                printf 'Overwrite? [y/N] ' >&2
                if ! read -r response < /dev/tty 2>/dev/null; then
                    _log_error "No terminal to confirm replacing $path; re-run with --yes"
                    return 1
                fi
                [[ "$response" =~ ^[yY] ]] || { _log_info 'Installation cancelled'; return 1; }
                _INSTALL_APPROVALS+=("$approval")
            elif [[ ! -e "$path" && ! -L "$path" ]]; then
                _INSTALL_APPROVALS+=(absent)
            else
                _log_error "Refusing a linked or non-regular install destination: $path"
                return 1
            fi
        done
    fi
    receipt_file=$(mktemp "$_TEMP_DIR/install-family.XXXXXXXX") || return 1
    previous_traps=$(trap -p HUP INT TERM)
    # Sending TERM to only this installer PID must also stop its transaction.
    # Wait for the child's rollback before restoring the caller's handlers.
    trap 'interrupted=true; if [[ -n "$family_pid" ]]; then kill -TERM -- "-$family_pid" 2>/dev/null || true; fi' HUP INT TERM
    case $- in *m*) monitor=true ;; esac
    set -m
    _install_family_transaction "$_INSTALL_DIR" "$receipt_file.writer" "${_INSTALL_PATHS[@]}" > "$receipt_file" &
    family_pid=$!
    $monitor || set +m
    if ! (umask 077; set -C; printf '%s\n' "$family_pid" > "$receipt_file.writer"); then
        kill -TERM -- "-$family_pid" 2>/dev/null || true
        interrupted=true
    fi
    if $interrupted; then kill -TERM -- "-$family_pid" 2>/dev/null || true; fi
    wait "$family_pid" || status=$?
    if $interrupted; then
        trap '' HUP INT TERM
        # Give ordinary rollback time to finish, but do not let a utility
        # that ignores TERM defer the writer's trap indefinitely. A forced
        # stop leaves the immutable journal for explicit recovery.
        set -m
        (
            set +m
            timer=''
            _install_stop_cancel_guard() {
                trap '' HUP INT TERM
                [[ -z "$timer" ]] || kill "$timer" 2>/dev/null || true
                [[ -z "$timer" ]] || wait "$timer" 2>/dev/null || true
                exit 0
            }
            trap _install_stop_cancel_guard HUP INT TERM
            sleep 5 & timer=$!
            wait "$timer" || exit 0
            if kill -0 "$family_pid" 2>/dev/null; then
                kill -KILL -- "-$family_pid" 2>/dev/null || true
            fi
        ) &
        cancel_guard=$!
        $monitor || set +m
        wait "$family_pid" 2>/dev/null || true
        kill -TERM "$cancel_guard" 2>/dev/null || true
        wait "$cancel_guard" 2>/dev/null || true
        status=5
    fi
    trap - HUP INT TERM
    if [[ -n "$previous_traps" ]]; then eval "$previous_traps"; fi
    ((status == 0)) || return "$status"
    receipt=$(cat -- "$receipt_file") || return 1
    _INSTALLED_BINARIES_JSON="$receipt"
}

# Recovery is an explicit local operation, before release discovery or source
# execution. Python supplies directory-relative, no-follow operations and a
# kernel lease between recoverers; ordinary installation remains Bash-only.
_recover_installation() {
    command -v python3 >/dev/null 2>&1 || { _log_error 'Python 3 is required for --recover'; return 3; }
    local result status=0 platform="$_INSTALL_PLATFORM" candidates triple
    local -a families=()
    # A previous install may have acquired a different variant (including an
    # authorized libc fallback). Admit complete configured families, never
    # arbitrary combinations of members drawn from different variants.
    candidates=$(_target_triple_candidates "${platform%/*}" "${platform#*/}") || return 4
    for triple in '' $candidates; do
        _select_install_family "$platform" "$triple" || return 4
        families+=("$(printf '%s\n' "${_INSTALL_NAMES[@]}")")
    done
    result=$(python3 -I - "$_INSTALL_DIR" "$TOOL_NAME" "$REPO" "$_INSTALL_PLATFORM" "$BINARY_NAME" "$_JSON_MODE" "${families[@]}" <<'DSR_INSTALL_RECOVERY_PY'
import hashlib
import json
import os
import re
import signal
import socket
import stat
import subprocess
import sys
import uuid

os.umask(0o077)
directory, tool, repository, platform, primary, json_mode = sys.argv[1:7]
families = [family.splitlines() for family in sys.argv[7:]]
descriptors = []
chain = []
leases = []
changed = []
evidence = ''
outcome = 'refused'
recovered = False


class Refusal(Exception):
    def __init__(self, message, code=4):
        super().__init__(message)
        self.code = code


def need(condition, message, code=4):
    if not condition:
        raise Refusal(message, code)


def stop(signum, frame):
    raise Refusal('Recovery interrupted; retained evidence permits another --recover --yes', 5)


def held(fd):
    descriptors.append(fd)
    return fd


def identity(info):
    return '%s:%s' % (info.st_dev, info.st_ino)


def fingerprint(info):
    return (info.st_dev, info.st_ino, info.st_mode, info.st_uid, info.st_gid,
            info.st_nlink, info.st_size, info.st_mtime_ns, info.st_ctime_ns)


def entry(parent, name):
    try:
        return os.stat(name, dir_fd=parent, follow_symlinks=False)
    except FileNotFoundError:
        return None


def open_directory(parent, name, expected=None, private=False):
    fd = held(os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent))
    info = os.fstat(fd)
    need(expected is None or identity(info) == expected, 'Directory identity changed: ' + name)
    if private:
        need(info.st_uid == os.geteuid() and not stat.S_IMODE(info.st_mode) & 0o022,
             'Recovery directory has unsafe ownership or permissions: ' + name)
    chain.append((parent, name, fd, identity(info)))
    return fd


def custody():
    for parent, name, fd, expected in chain:
        info = entry(parent, name)
        need(info is not None and stat.S_ISDIR(info.st_mode) and
             identity(info) == expected == identity(os.fstat(fd)),
             'Recovery directory moved or was replaced: ' + name)
    for parent, name, fd, expected in leases:
        info = entry(parent, name)
        need(info is not None and stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and
             info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o600 and
             identity(info) == expected == identity(os.fstat(fd)),
             'Recovery lease owner was replaced or changed')


def read_file(parent, name, limit, private=False):
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
    try:
        before = os.fstat(fd)
        need(stat.S_ISREG(before.st_mode) and before.st_nlink == 1 and before.st_size <= limit,
             'Invalid recovery metadata: ' + name)
        if private:
            need(before.st_uid == os.geteuid() and stat.S_IMODE(before.st_mode) == 0o600,
                 'Recovery metadata has unsafe ownership or permissions: ' + name)
        chunks = []
        remaining = limit + 1
        while remaining:
            chunk = os.read(fd, min(65536, remaining))
            if not chunk:
                break
            chunks.append(chunk)
            remaining -= len(chunk)
        value = b''.join(chunks)
        need(len(value) <= limit and fingerprint(before) == fingerprint(os.fstat(fd)) and
             fingerprint(before) == fingerprint(os.stat(name, dir_fd=parent, follow_symlinks=False)),
             'Recovery metadata changed during inspection: ' + name)
        return value, identity(before)
    finally:
        os.close(fd)


def file_record(parent, name):
    if entry(parent, name) is None:
        return None
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
    try:
        before = os.fstat(fd)
        need(stat.S_ISREG(before.st_mode), 'Linked or non-regular family member: ' + name)
        digest = hashlib.sha256()
        while True:
            chunk = os.read(fd, 1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
        need(fingerprint(before) == fingerprint(os.fstat(fd)) and
             fingerprint(before) == fingerprint(os.stat(name, dir_fd=parent, follow_symlinks=False)),
             'Family member changed during inspection: ' + name)
        return {'identity': identity(before), 'nlink': before.st_nlink, 'mode': stat.S_IMODE(before.st_mode),
                'uid': before.st_uid, 'gid': before.st_gid, 'size': before.st_size, 'sha256': digest.hexdigest()}
    finally:
        os.close(fd)


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        need(key not in result, 'Duplicate recovery journal field')
        result[key] = value
    return result


def record_valid(value):
    return (isinstance(value, dict) and set(value) == {'identity', 'nlink', 'mode', 'uid', 'gid', 'size', 'sha256'} and
            isinstance(value['identity'], str) and re.fullmatch(r'[0-9]+:[0-9]+', value['identity']) and
            isinstance(value['sha256'], str) and re.fullmatch(r'[0-9a-f]{64}', value['sha256']) and
            all(type(value[key]) is int and value[key] >= 0 for key in ('nlink', 'mode', 'uid', 'gid', 'size')) and
            value['nlink'] > 0 and value['mode'] <= 0o7777)


def contents(value):
    return {key: value[key] for key in ('mode', 'uid', 'gid', 'size', 'sha256')}


def inactive_group(group):
    try:
        os.killpg(group, 0)
    except ProcessLookupError:
        return
    except PermissionError:
        raise Refusal('The original installation process group is still active or inaccessible', 2)
    # Zombies cannot perform a delayed rename. A complete ps census lets
    # recovery work even when an init process is slow to reap killed children.
    observed = subprocess.run(['ps', '-axo', 'pid=,pgid=,stat='], stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True, timeout=5)
    need(observed.returncode == 0, 'Cannot inspect the original installation process group', 2)
    members = []
    for line in observed.stdout.splitlines():
        fields = line.split()
        need(len(fields) == 3 and fields[0].isdigit() and fields[1].isdigit() and fields[2],
             'Incomplete process observation; installation recovery withheld', 2)
        if int(fields[1]) == group:
            members.append(fields[2])
    need(members and all(value.startswith('Z') for value in members),
         'The original installation writer or a descendant is still active; wait before recovery', 2)


def run():
    global directory, evidence, outcome, recovered
    try:
        import fcntl
    except ImportError:
        raise Refusal('Installation recovery requires Unix Python 3 with fcntl', 3)
    directory = os.path.realpath(directory)
    need(os.path.isabs(directory) and os.path.isdir(directory), 'Recovery requires an existing installation directory')
    parent = held(os.open('/', os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW))
    for component in directory.split('/')[1:]:
        if component:
            parent = open_directory(parent, component)
    prefix = parent
    guard_name = '.dsr-install.lock'
    if entry(prefix, guard_name) is None:
        outcome = 'nothing-to-recover'
        return []
    guard = open_directory(prefix, guard_name, private=True)
    guard_identity = identity(os.fstat(guard))
    evidence = directory + '/' + guard_name
    owner, owner_identity = read_file(guard, 'owner', 4096, private=True)
    raw, journal_identity = read_file(guard, 'journal.json', 64 * 1024 * 1024, private=True)
    journal = json.loads(raw, object_pairs_hook=unique_object)
    journal_hash = hashlib.sha256(raw).hexdigest()
    keys = {'schema_version', 'tool', 'repository', 'platform', 'directory_hex', 'directory_identity', 'lock_identity',
            'owner_identity', 'owner', 'process_group', 'process_scope', 'hostname_hex', 'stage', 'stage_identity', 'members'}
    need(isinstance(journal, dict) and set(journal) == keys and type(journal['schema_version']) is int and
         journal['schema_version'] == 1, 'Unsupported or incomplete installation journal')
    need(all(isinstance(journal[key], str) and re.fullmatch(r'[0-9]+:[0-9]+', journal[key])
             for key in ('directory_identity', 'lock_identity', 'owner_identity', 'stage_identity')),
         'Invalid installation directory or owner identity')
    need(journal['tool'] == tool and journal['repository'] == repository and journal['platform'] == platform and
         journal['directory_hex'] == os.fsencode(directory).hex() and journal['directory_identity'] == identity(os.fstat(prefix)) and
         journal['lock_identity'] == guard_identity and journal['owner_identity'] == owner_identity and
         isinstance(journal['owner'], str) and owner == (journal['owner'] + '\n').encode() and
         journal['hostname_hex'] == os.fsencode(socket.gethostname()).hex(), 'Installation journal belongs to another directory, tool, platform, host or owner')
    group = journal['process_group']
    need(type(group) is int and 1 < group <= 2147483647 and
         re.fullmatch(r'pid=' + str(group) + r' tool=' + re.escape(tool) + r' token=[0-9]+-[0-9]+-[0-9]+', journal['owner']),
         'Invalid installation writer identity')
    scope = os.readlink('/proc/self/ns/pid') if platform.startswith('linux/') else 'global'
    need(journal['process_scope'] == scope, 'Recovery must run in the original installation PID namespace')
    inactive_group(group)
    stage_name = journal['stage']
    need(isinstance(stage_name, str) and re.fullmatch(r'\.' + re.escape(primary) + r'\.install\.[A-Za-z0-9]{8}', stage_name),
         'Unsafe installation stage name')
    completed = None
    completion_record = None
    if entry(guard, 'completion') is not None:
        completion_record = read_file(guard, 'completion', 256, private=True)
        value = completion_record[0]
        for phase in ('committed', 'rolled-back'):
            if value == (phase + '\n' + journal_hash + '\n').encode():
                completed = phase
        need(completed is not None, 'Completion marker contradicts the installation journal')
    original_stage = entry(prefix, stage_name)
    archived_stage = entry(guard, 'evidence')
    need((original_stage is None) != (archived_stage is None), 'Installation evidence is missing or ambiguous')
    stage_parent, stage_entry = (prefix, stage_name) if original_stage is not None else (guard, 'evidence')
    stage = open_directory(stage_parent, stage_entry, journal['stage_identity'], private=True)
    need(set(os.listdir(stage)) == {'new', 'old', 'restore'}, 'Installation stage contains unrecognized resources')
    new = open_directory(stage, 'new', private=True)
    old = open_directory(stage, 'old', private=True)
    restore = open_directory(stage, 'restore', private=True)
    members = journal['members']
    need(isinstance(members, list) and
         all(isinstance(member, dict) and set(member) == {'name', 'original', 'backup', 'rollback', 'candidate'} for member in members),
         'Invalid installation journal members')
    names = [member['name'] for member in members]
    need(names in families,
         'Journal executable family differs from this installer')
    pins = set()
    for member in members:
        need(re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._+-]*', member['name']) and '..' not in member['name'], 'Unsafe executable name')
        candidate = member['candidate']
        need(record_valid(candidate) and candidate['nlink'] == 1 and candidate['mode'] == 0o755,
             'Invalid candidate executable record')
        if member['original'] is None:
            need(member['backup'] is None and member['rollback'] is None, 'Absent executable has unexpected backup records')
        else:
            need(all(record_valid(member[key]) for key in ('original', 'backup', 'rollback')) and
                 member['backup']['nlink'] == member['rollback']['nlink'] == 1 and
                 contents(member['original']) == contents(member['backup']) == contents(member['rollback']),
                 'Backup records contradict the original executable')
        for key in ('original', 'candidate', 'backup', 'rollback'):
            value = member[key]
            if value is not None:
                need(value['identity'] not in pins, 'Two staged executable records share an identity')
                pins.add(value['identity'])

    recovery_receipt = json.dumps({'schema_version': 1, 'outcome': 'committed' if completed == 'committed' else 'rolled-back',
                                  'journal_sha256': journal_hash}, sort_keys=True).encode() + b'\n'

    def inspect():
        custody()
        need(set(os.listdir(guard)) <= {'owner', 'journal.json', 'completion', 'completion.pending',
                                       'evidence', 'recovery-result.json', 'recovery-result.pending'},
             'Installation lock contains unrecognized resources')
        need(read_file(guard, 'owner', 4096, private=True) == (owner, owner_identity) and
             read_file(guard, 'journal.json', 64 * 1024 * 1024, private=True) == (raw, journal_identity),
             'Installation owner or journal changed during recovery')
        observed_completion = read_file(guard, 'completion', 256, private=True) if entry(guard, 'completion') is not None else None
        need(observed_completion == completion_record, 'Installation completion marker changed during recovery')
        if entry(guard, 'completion.pending') is not None:
            pending, _ = read_file(guard, 'completion.pending', 256, private=True)
            need(any((phase + '\n' + journal_hash + '\n').encode().startswith(pending) for phase in ('committed', 'rolled-back')),
                 'Unexpected pending installation completion record')
        if entry(guard, 'recovery-result.json') is not None:
            need(read_file(guard, 'recovery-result.json', 4096, private=True)[0] == recovery_receipt,
                 'Conflicting prior recovery receipt')
        if entry(guard, 'recovery-result.pending') is not None:
            pending, _ = read_file(guard, 'recovery-result.pending', 4096, private=True)
            need(recovery_receipt.startswith(pending), 'Unexpected pending recovery receipt')
        for fd in (new, old, restore):
            need(set(os.listdir(fd)) <= set(names), 'Staged family contains unrelated files')
        states = []
        for member in members:
            name = member['name']
            current = file_record(prefix, name)
            if current == member['original']:
                state = 'original'
            elif current == member['candidate']:
                state = 'candidate'
            elif member['rollback'] is not None and current == member['rollback']:
                state = 'rollback'
            else:
                raise Refusal('Installed file changed outside this transaction; preserved: ' + name)
            staged = file_record(new, name)
            need(staged is None or staged == member['candidate'], 'Candidate evidence changed: ' + name)
            need(not (state == 'original' and current is not None and staged is None), 'Untouched member lost its candidate evidence: ' + name)
            need(file_record(old, name) == member['backup'], 'Original backup changed or disappeared: ' + name)
            replacement = file_record(restore, name)
            need(replacement == member['rollback'] or
                 (replacement is None and state == 'rollback'), 'Restoration copy changed or disappeared: ' + name)
            if completed == 'committed':
                need(state == 'candidate', 'Completed installation no longer matches its verified family')
            elif completed == 'rolled-back':
                need(state != 'candidate', 'Completed rollback no longer matches its previous family')
            states.append(state)
        inactive_group(group)
        return states

    inspect()
    # The journal pins this immutable file's inode. Recoverers cannot split
    # their exclusion by replacing a separate, unbound lease pathname.
    lease = held(os.open('owner', os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=guard))
    info = os.fstat(lease)
    need(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_uid == os.geteuid() and
         stat.S_IMODE(info.st_mode) == 0o600 and identity(info) == owner_identity, 'Invalid installation recovery lease')
    try:
        fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        raise Refusal('Another recovery is active for this installation directory', 2)
    leases.append((guard, 'owner', lease, owner_identity))
    states = inspect()
    if completed != 'committed':
        for member, state in zip(members, states):
            if state != 'candidate':
                continue
            custody()
            inactive_group(group)
            name = member['name']
            need(file_record(prefix, name) == member['candidate'] and file_record(old, name) == member['backup'],
                 'Recovery inputs changed before restoring ' + name)
            if member['original'] is None:
                os.unlink(name, dir_fd=prefix)
            else:
                need(file_record(restore, name) == member['rollback'], 'Restoration copy changed: ' + name)
                os.replace(name, name, src_dir_fd=restore, dst_dir_fd=prefix)
            changed.append(name)
        outcome = 'rolled-back'
    else:
        outcome = 'committed'
    final_states = inspect()
    need(completed == 'committed' or all(state != 'candidate' for state in final_states), 'Recovery did not restore the complete family')
    receipt = recovery_receipt
    if entry(guard, 'recovery-result.json') is not None:
        need(read_file(guard, 'recovery-result.json', 4096, private=True)[0] == receipt, 'Conflicting prior recovery receipt')
    else:
        prior_pending = None
        if entry(guard, 'recovery-result.pending') is not None:
            prior_pending = read_file(guard, 'recovery-result.pending', 4096, private=True)
            need(receipt.startswith(prior_pending[0]), 'Unexpected interrupted recovery receipt')
        flags = os.O_WRONLY | os.O_NOFOLLOW
        if prior_pending is None:
            flags |= os.O_CREAT | os.O_EXCL
        pending = os.open('recovery-result.pending', flags, 0o600, dir_fd=guard)
        try:
            need(prior_pending is None or identity(os.fstat(pending)) == prior_pending[1], 'Pending recovery receipt changed')
            with os.fdopen(pending, 'wb') as stream:
                stream.write(receipt)
                stream.flush()
                os.fsync(stream.fileno())
        except BaseException:
            raise
        os.rename('recovery-result.pending', 'recovery-result.json', src_dir_fd=guard, dst_dir_fd=guard)
    if stage_parent == prefix:
        inspect()
        os.rename(stage_name, 'evidence', src_dir_fd=prefix, dst_dir_fd=guard)
        chain[:] = [(guard, 'evidence', fd, pin) if fd == stage else (parent_fd, name, fd, pin)
                    for parent_fd, name, fd, pin in chain]
    inspect()
    inactive_group(group)
    archive_name = '.dsr-recovered-' + uuid.uuid4().hex
    os.mkdir(archive_name, 0o700, dir_fd=prefix)
    archive = open_directory(prefix, archive_name, private=True)
    custody()
    # The new private archive owns its empty destination. Retiring the common
    # guard is the final operation that touches the installation namespace.
    os.rename(guard_name, 'transaction', src_dir_fd=prefix, dst_dir_fd=archive)
    need(identity(os.stat('transaction', dir_fd=archive, follow_symlinks=False)) == guard_identity,
         'Retired installation lock changed unexpectedly')
    evidence = directory + '/' + archive_name + '/transaction'
    recovered = True
    result = []
    for member in members:
        current = member['candidate'] if outcome == 'committed' else member['original']
        if current is not None:
            result.append({'name': member['name'], 'path': directory + '/' + member['name'],
                           'sha256': current['sha256'], 'size_bytes': current['size']})
    return result


for number in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
    signal.signal(number, stop)
code = 0
binaries = []
try:
    binaries = run()
    message = 'No active installation transaction' if outcome == 'nothing-to-recover' else 'Installation recovery complete: ' + outcome
except Refusal as error:
    code, message = error.code, str(error)
except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
    code, message = 4, 'Installation recovery refused; retained evidence requires inspection: ' + str(error)
finally:
    for fd in reversed(descriptors):
        os.close(fd)
print('[' + tool + '] ' + message, file=sys.stderr)
if evidence:
    print('[' + tool + '] Recovery evidence: ' + evidence, file=sys.stderr)
if json_mode == 'true':
    print(json.dumps({'tool': tool, 'status': 'success' if code == 0 else 'error', 'message': message,
                      'version': '', 'path': directory, 'action': 'recover', 'binaries': binaries,
                      'recovery': {'outcome': outcome, 'recovered': recovered, 'changed_names': changed, 'evidence_path': evidence}}))
raise SystemExit(code)
DSR_INSTALL_RECOVERY_PY
) || status=$?
    if [[ -n "$result" ]]; then
        printf '%s\n' "$result"
        _JSON_EMITTED=true
    fi
    return "$status"
}

_select_archive_binaries() {
    local directory="$1" name candidates alternate path other use_alternate
    _INSTALL_PATHS=()
    for name in "${_INSTALL_NAMES[@]}"; do
        alternate="$name.exe"
        [[ "$name" != *.exe ]] || alternate="${name%.exe}"
        use_alternate=true
        # Unix permits two explicitly configured binaries named app and
        # app.exe. Neither may borrow the other's exact family member.
        for other in "${_INSTALL_NAMES[@]}"; do
            [[ "$other" != "$alternate" ]] || use_alternate=false
        done
        if [[ "$_INSTALL_PLATFORM" == windows/* ]]; then
            candidates=$(find "$directory" -type f \( -iname "$name" -o -iname "$alternate" \) -print) || return 1
        elif $use_alternate; then
            candidates=$(find "$directory" -type f \( -name "$name" -o -name "$alternate" \) -print) || return 1
        else
            candidates=$(find "$directory" -type f -name "$name" -print) || return 1
        fi
        if [[ -z "$candidates" || "$candidates" == *$'\n'* ]]; then
            _log_error "Archive must contain exactly one matching binary for $name"
            return 1
        fi
        [[ -f "$candidates" && ! -L "$candidates" && -s "$candidates" ]] || return 1
        _installer_validate_executable "$candidates" "$_INSTALL_PLATFORM" || return $?
        for path in ${_INSTALL_PATHS[@]+"${_INSTALL_PATHS[@]}"}; do
            [[ "$path" != "$candidates" ]] || { _log_error "Two executable names select the same archive member"; return 1; }
        done
        _INSTALL_PATHS+=("$candidates")
    done
}

# ============================================================================
# SKILL INSTALLATION
# ============================================================================

# Skill archive is embedded at generation time as a gzip-compressed tarball
# encoded in base64 so multi-file skill trees can be restored on install.
# If this placeholder was not replaced, skill installation is skipped.
_SKILL_ARCHIVE_B64='__SKILL_ARCHIVE_B64__'

# Decode skill archive at runtime
_decode_skill_archive() {
    # Skip if placeholder wasn't replaced (check for literal __ prefix)
    if [[ "$_SKILL_ARCHIVE_B64" == _* ]]; then
        return 1
    fi
    if [[ -n "$_SKILL_ARCHIVE_B64" ]] && command -v base64 &>/dev/null; then
        # macOS uses -D, Linux uses -d
        base64 -d 2>/dev/null <<< "$_SKILL_ARCHIVE_B64" || base64 -D 2>/dev/null <<< "$_SKILL_ARCHIVE_B64"
    fi
}

_install_skill_archive_to_dir() {
    # Skills are optional. Python supplies portable no-follow, directory-relative
    # filesystem operations; its absence must never fail the binary install.
    if ! command -v python3 >/dev/null 2>&1; then
        _log_warn 'Skipping optional skill installation: Python 3 is required for safe publication'
        return 1
    fi
    python3 -I - "$1" 3<<< "$_SKILL_ARCHIVE_B64" <<'DSR_SKILL_PUBLISH_PY'
# DSR optional skill publication: never merge into a live destination tree.
import base64
import contextlib
import fcntl
import gzip
import hashlib
import io
import os
import secrets
import stat
import sys
import tarfile

LIMIT = 64 * 1024 * 1024
COUNT = 10000
stack = contextlib.ExitStack()
chain = []
stage = None
saved = False
published = False
destination = os.path.abspath(sys.argv[1])


def need(condition, message):
    if not condition:
        raise ValueError(message)


@contextlib.contextmanager
def opened(name, flags, parent=None, mode=0o600):
    fd = os.open(name, flags | os.O_NOFOLLOW, mode, dir_fd=parent)
    try:
        yield fd
    finally:
        os.close(fd)


def keep(name, flags, parent=None):
    return stack.enter_context(opened(name, flags, parent))


def identity(value):
    return (value.st_dev, value.st_ino, value.st_mode, value.st_uid)


def fingerprint(value):
    return identity(value) + (value.st_nlink, value.st_size, value.st_mtime_ns, value.st_ctime_ns)


def entry(directory, name):
    try:
        return os.stat(name, dir_fd=directory, follow_symlinks=False)
    except FileNotFoundError:
        return None


def write_all(fd, data):
    while data:
        count = os.write(fd, data)
        need(count > 0, 'Incomplete skill copy')
        data = data[count:]


def tree(directory, copy=None):
    records = {}
    total = 0

    def visit(source, target, prefix, depth):
        nonlocal total
        need(depth <= 64 and len(records) < COUNT, 'Skill tree exceeds the depth or entry limit')
        original = os.fstat(source)
        need(original.st_uid == os.geteuid(), 'Skill directory is owned by another user')
        records[prefix] = (fingerprint(original), None)
        for name in sorted(os.listdir(source)):
            path = prefix + '/' + name if prefix else name
            need(len(records) < COUNT, 'Skill tree exceeds the entry limit')
            before = os.stat(name, dir_fd=source, follow_symlinks=False)
            need(before.st_uid == os.geteuid(), 'Skill entry is owned by another user: ' + path)
            if stat.S_ISDIR(before.st_mode):
                with opened(name, os.O_RDONLY | os.O_DIRECTORY, source) as child:
                    need(fingerprint(os.fstat(child)) == fingerprint(before), 'Skill directory changed: ' + path)
                    if target is None:
                        visit(child, None, path, depth + 1)
                    else:
                        os.mkdir(name, 0o700, dir_fd=target)
                        with opened(name, os.O_RDONLY | os.O_DIRECTORY, target) as output:
                            visit(child, output, path, depth + 1)
            else:
                need(stat.S_ISREG(before.st_mode) and before.st_nlink == 1,
                     'Refusing linked or special skill entry: ' + path)
                total += before.st_size
                need(total <= LIMIT, 'Skill tree exceeds the byte limit')
                with opened(name, os.O_RDONLY | os.O_NONBLOCK, source) as child, contextlib.ExitStack() as files:
                    need(fingerprint(os.fstat(child)) == fingerprint(before), 'Skill file changed: ' + path)
                    output = files.enter_context(opened(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL, target)) if target is not None else None
                    digest = hashlib.sha256()
                    remaining = before.st_size
                    while remaining:
                        data = os.read(child, min(remaining, 65536))
                        need(data, 'Skill file shortened during copy: ' + path)
                        remaining -= len(data)
                        digest.update(data)
                        if output is not None:
                            write_all(output, data)
                    need(not os.read(child, 1) and fingerprint(os.fstat(child)) == fingerprint(before),
                         'Skill file changed during copy: ' + path)
                    if output is not None:
                        os.fchmod(output, stat.S_IMODE(before.st_mode))
                        os.utime(output, ns=(before.st_atime_ns, before.st_mtime_ns))
                    records[path] = (fingerprint(before), digest.hexdigest())
        need(fingerprint(os.fstat(source)) == fingerprint(original), 'Skill directory changed during copy')

    visit(directory, copy, '', 0)
    return records


try:
    # Validate every archive entry before creating any skill destination.
    with os.fdopen(3, 'rb') as encoded:
        data = encoded.read(LIMIT + 1)
    need(len(data) <= LIMIT, 'Embedded skill archive exceeds the byte limit')
    with gzip.GzipFile(fileobj=io.BytesIO(base64.b64decode(data.strip(), validate=True))) as compressed:
        decoded = compressed.read(LIMIT + 1)
    need(len(decoded) <= LIMIT, 'Expanded skill archive exceeds the byte limit')
    archive = tarfile.open(fileobj=io.BytesIO(decoded), mode='r:')
    members = {}
    total = 0
    for member_index, member in enumerate(archive):
        need(member_index < COUNT, 'Skill archive exceeds the entry limit')
        parts = [part for part in member.name.split('/') if part and part != '.']
        need(not member.name.startswith('/') and '..' not in parts and '\x00' not in member.name and len(parts) <= 64,
             'Unsafe path in skill archive')
        need(member.isdir() or member.isfile(), 'Linked or special entry in skill archive')
        need(not member.isdir() or member.size == 0, 'Nonempty directory entry in skill archive')
        if not parts:
            need(member.isdir(), 'Invalid skill archive root')
            continue
        path = '/'.join(parts)
        need(path not in members and len(members) < COUNT, 'Duplicate or excessive skill archive entries')
        total += member.size
        need(0 <= member.size <= LIMIT and total <= LIMIT, 'Skill archive exceeds the byte limit')
        members[path] = member
    need('SKILL.md' in members and members['SKILL.md'].isfile(), 'Skill archive is missing SKILL.md')

    parts = destination.split('/')[1:]
    need(parts and all(part not in ('', '.', '..') for part in parts), 'Invalid skill destination')
    parent_fd = keep('/', os.O_RDONLY | os.O_DIRECTORY)
    for component in parts[:-1]:
        if entry(parent_fd, component) is None:
            os.mkdir(component, 0o755, dir_fd=parent_fd)
        child = keep(component, os.O_RDONLY | os.O_DIRECTORY, parent_fd)
        chain.append((parent_fd, component, identity(os.fstat(child))))
        parent_fd = child
    name = parts[-1]
    lock_name = '.' + name + '.dsr-skill.lock'
    lock = keep(lock_name, os.O_RDWR | os.O_CREAT | os.O_NONBLOCK, parent_fd)
    lock_stat = os.fstat(lock)
    need(stat.S_ISREG(lock_stat.st_mode) and lock_stat.st_nlink == 1 and lock_stat.st_uid == os.geteuid(),
         'Unsafe skill publication lock')
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    # An uncatchable stop between the two directory renames leaves the original
    # in a private recovery directory. A retry must not silently abandon it.
    for retained in os.listdir(parent_fd):
        if retained.startswith('.' + name + '.skill-update.'):
            with opened(retained, os.O_RDONLY | os.O_DIRECTORY, parent_fd) as recovery:
                need(entry(recovery, 'previous') is None or entry(recovery, 'completed') is not None,
                     'Unfinished skill publication requires inspection: ' + retained)
    original = entry(parent_fd, name)
    old_fd = None
    before = None
    if original is not None:
        need(stat.S_ISDIR(original.st_mode), 'Refusing linked or non-directory skill destination')
        old_fd = keep(name, os.O_RDONLY | os.O_DIRECTORY, parent_fd)
        need(fingerprint(os.fstat(old_fd)) == fingerprint(original), 'Skill destination changed')
        before = tree(old_fd)
    # File/directory conflicts must never discard custom nested content.
    for path, member in members.items():
        components = path.split('/')
        for index in range(1, len(components) + 1):
            selected = '/'.join(components[:index])
            expected_dir = index < len(components) or member.isdir()
            if selected in members:
                need(members[selected].isdir() == expected_dir, 'Conflicting skill archive path: ' + selected)
            if before is not None and selected in before:
                need(stat.S_ISDIR(before[selected][0][2]) == expected_dir,
                     'Skill file/directory conflict: ' + selected)

    stage = '.' + name + '.skill-update.' + secrets.token_hex(12)
    os.mkdir(stage, 0o700, dir_fd=parent_fd)
    stage_fd = keep(stage, os.O_RDONLY | os.O_DIRECTORY, parent_fd)
    os.mkdir('candidate', 0o700, dir_fd=stage_fd)
    candidate = keep('candidate', os.O_RDONLY | os.O_DIRECTORY, stage_fd)
    if old_fd is not None:
        need(tree(old_fd, candidate) == before, 'Skill tree changed before staging')
    # All writes below target the private candidate, never existing user files.
    for path, member in sorted(members.items(), key=lambda item: (item[0].count('/'), item[0])):
        components = path.split('/')
        with contextlib.ExitStack() as directories:
            target = candidate
            for component in components[:-1]:
                if entry(target, component) is None:
                    os.mkdir(component, 0o755, dir_fd=target)
                target = directories.enter_context(opened(component, os.O_RDONLY | os.O_DIRECTORY, target))
            leaf = components[-1]
            if member.isdir():
                if entry(target, leaf) is None:
                    os.mkdir(leaf, 0o755, dir_fd=target)
            else:
                if entry(target, leaf) is not None:
                    with opened(leaf, os.O_RDONLY, target) as copied:
                        os.fchmod(copied, 0o600)
                with opened(leaf, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, target) as output:
                    source = archive.extractfile(member)
                    remaining = member.size
                    while remaining:
                        chunk = source.read(min(remaining, 65536))
                        need(chunk, 'Incomplete skill archive file: ' + path)
                        write_all(output, chunk)
                        remaining -= len(chunk)
                    source.close()
                    os.fchmod(output, 0o755 if member.mode & 0o111 else 0o644)
    # Restore custom directory modes after all private candidate writes finish.
    for path, record in sorted((before or {}).items(), key=lambda item: -item[0].count('/')):
        if path and stat.S_ISDIR(record[0][2]):
            with opened(path, os.O_RDONLY | os.O_DIRECTORY, candidate) as directory:
                os.fchmod(directory, stat.S_IMODE(record[0][2]))
    os.fchmod(candidate, stat.S_IMODE(original.st_mode) if original is not None else 0o755)
    for directory, component, expected in chain:
        current = entry(directory, component)
        need(current is not None and identity(current) == expected, 'Skill parent directory changed')
    current_lock = entry(parent_fd, lock_name)
    need(current_lock is not None and identity(current_lock) == identity(lock_stat), 'Skill publication lock changed')
    current = entry(parent_fd, name)
    if original is None:
        need(current is None, 'Skill destination appeared during installation')
    else:
        need(current is not None and fingerprint(current) == fingerprint(original) and tree(old_fd) == before,
             'Skill destination changed during installation')
        os.rename(name, 'previous', src_dir_fd=parent_fd, dst_dir_fd=stage_fd)
        saved = True
    try:
        os.rename('candidate', name, src_dir_fd=stage_fd, dst_dir_fd=parent_fd)
        published = True
    except OSError:
        # Do not overwrite an independent writer while restoring our original.
        if saved and entry(parent_fd, name) is None:
            os.rename('previous', name, src_dir_fd=stage_fd, dst_dir_fd=parent_fd)
            saved = False
        raise
    if saved:
        with opened('completed', os.O_WRONLY | os.O_CREAT | os.O_EXCL, stage_fd) as completed:
            write_all(completed, b'published\n')
        print('[skills] Previous skill tree retained: ' + os.path.join(os.path.dirname(destination), stage, 'previous'), file=sys.stderr)
except (OSError, ValueError, tarfile.TarError, EOFError) as error:
    print('[skills] Warning: optional skill installation skipped: ' + str(error), file=sys.stderr)
    if stage is not None:
        print('[skills] Staging/recovery files retained: ' + os.path.join(os.path.dirname(destination), stage), file=sys.stderr)
    if saved and not published:
        print('[skills] Original skill tree is retained as previous; destination needs inspection before retry', file=sys.stderr)
    sys.exit(1)
finally:
    stack.close()
DSR_SKILL_PUBLISH_PY
}

# Install skill for Claude Code
# Returns 0 if skill was installed, 1 if skipped
_install_claude_skill() {
    local skill_dir="${HOME}/.claude/skills/${TOOL_NAME}"

    # Check if Claude Code is installed
    if [[ ! -d "${HOME}/.claude" ]] && ! command -v claude &>/dev/null; then
        return 1  # Claude Code not installed, skip silently
    fi

    if [[ "$_SKILL_ARCHIVE_B64" != _* ]] && [[ -n "$_SKILL_ARCHIVE_B64" ]]; then
        _log_info "Installing Claude Code skill..."
        if _install_skill_archive_to_dir "$skill_dir"; then
            _log_ok "Claude Code skill installed: $skill_dir/SKILL.md"
            return 0
        fi
    fi

    return 1  # No skill archive, skip
}

# Install skill for Codex CLI
# Returns 0 if skill was installed, 1 if skipped
_install_codex_skill() {
    local skill_dir="${HOME}/.codex/skills/${TOOL_NAME}"

    # Check if Codex CLI is installed
    if [[ ! -d "${HOME}/.codex" ]] && ! command -v codex &>/dev/null; then
        return 1  # Codex CLI not installed, skip silently
    fi

    if [[ "$_SKILL_ARCHIVE_B64" != _* ]] && [[ -n "$_SKILL_ARCHIVE_B64" ]]; then
        _log_info "Installing Codex CLI skill..."
        if _install_skill_archive_to_dir "$skill_dir"; then
            _log_ok "Codex CLI skill installed: $skill_dir/SKILL.md"
            return 0
        fi
    fi

    return 1  # No skill archive, skip
}

# Install skills for all detected AI coding agents
_install_skills() {
    if $_SKIP_SKILLS; then
        _log_info "Skipping skill installation (--no-skills)"
        return 0
    fi

    # Check if skill archive is available before announcing anything
    if [[ "$_SKILL_ARCHIVE_B64" == _* ]] || [[ -z "$_SKILL_ARCHIVE_B64" ]]; then
        return 0  # No skill archive embedded, skip silently
    fi

    local installed_any=false

    # Try Claude Code
    if _install_claude_skill; then
        installed_any=true
    fi

    # Try Codex CLI
    if _install_codex_skill; then
        installed_any=true
    fi

    if $installed_any; then
        echo "" >&2
        _log_info "AI coding agent skills installed for ${TOOL_NAME}"
        _log_info ""
        _log_info "Skills teach AI agents about ${TOOL_NAME}'s commands and workflows."
        _log_info "To use: type /${TOOL_NAME} in Claude Code or Codex CLI conversations."
        echo "" >&2
    fi

    return 0
}

# Source fallback is deliberately separate from artifact verification. Only
# discovery/acquisition failures may call this path; a bad checksum, signature,
# archive, cache entry, or install must terminate the original release path.
_install_from_source() {
    local reason="$1" ref="${_SOURCE_REF:-}" receipt payload actual installed_path name expected_names member
    if ! $_ALLOW_SOURCE_BUILD || $_OFFLINE_MODE || $_REQUIRE_SIGNATURES; then
        _log_error "Source fallback requires --allow-source-build (or --from-source), online mode, and no --require-signatures"
        return 4
    fi
    # The embedded source engine needs Bash 4 ($BASHPID, ${var,,}); stock
    # macOS /bin/bash is 3.2. Refuse clearly instead of failing mid-build.
    if ((BASH_VERSINFO[0] < 4)); then
        _log_error "Source builds need Bash 4+ (this is $BASH_VERSION); rerun the installer under a newer bash (e.g. Homebrew's bash)"
        return 3
    fi
    # The source engine builds for the native host. An explicit release ABI
    # request remains exact when acquisition or freshness selects this path;
    # it must not silently become a different native build. Check before any
    # checkout, toolchain bootstrap, compiler execution or installation writes.
    if [[ -n "$_LIBC" ]]; then
        local source_libc
        if [[ "$_INSTALL_PLATFORM" != linux/* ]]; then
            _log_error "--libc is supported only on Linux"
            return 4
        fi
        if ! source_libc=$(_detect_linux_libc); then
            _log_error "Cannot identify native Linux libc for the requested source build (--libc $_LIBC)"
            return 4
        fi
        if [[ "$source_libc" != "$_LIBC" ]]; then
            _log_error "Native source builds use $source_libc and cannot satisfy --libc $_LIBC; install a matching release or build on the requested libc"
            return 4
        fi
    fi
    # A fallback release ABI does not describe a native source compiler. An
    # unmatched native host uses the platform family, as before.
    local native_triple
    native_triple=$(LINUX_LIBC_FALLBACK=none _select_target_triple \
        "${_INSTALL_PLATFORM%/*}" "${_INSTALL_PLATFORM#*/}" 2>/dev/null) || native_triple=''
    _select_install_family "$_INSTALL_PLATFORM" "$native_triple" || return 4
    if [[ -z "$ref" ]]; then
        if [[ -n "$_VERSION" ]]; then ref="refs/tags/$_VERSION"; else ref=HEAD; fi
    fi
    _log_warn "$reason; source builds execute repository and dependency code"
    _log_warn "Building $REPO at $ref locally; this is NOT a signed release"
    if [[ -z "$_TEMP_DIR" ]]; then
        _TEMP_DIR=$(mktemp -d) || return 1
        # macOS /var and user TMPDIR aliases may be symlinks. Match the source
        # engine's physical paths rather than rejecting its valid receipt.
        _TEMP_DIR=$(cd "$_TEMP_DIR" && pwd -P) || return 1
        trap _cleanup_temp_dir EXIT
    fi
    local args=(--allow-build --subdir "$SOURCE_SUBDIR" --timeout "$_SOURCE_TIMEOUT")
    $_INSTALL_TOOLCHAIN && args+=(--install-toolchain)
    [[ -z "$SOURCE_ENTRY" ]] || args+=(--entry "$SOURCE_ENTRY")
    [[ -z "$SOURCE_PACKAGE" ]] || args+=(--package "$SOURCE_PACKAGE")
    local feature tag expected_go_tags='[]' expected_go_ldflags='[]' go_ldflags_text go_ldflag
    local -a source_go_ldflags=()
    for feature in ${SOURCE_CARGO_FEATURES[@]+"${SOURCE_CARGO_FEATURES[@]}"}; do args+=(--feature "$feature"); done
    $SOURCE_CARGO_NO_DEFAULT_FEATURES && args+=(--no-default-features)
    for tag in ${SOURCE_GO_TAGS[@]+"${SOURCE_GO_TAGS[@]}"}; do args+=(--go-tag "$tag"); done
    expected_go_ldflags=$(jq -ncer --arg data "$SOURCE_GO_LDFLAGS_B64" '$data | @base64d | fromjson') || return 4
    go_ldflags_text=$(jq -er 'select(type == "array") | .[]' <<< "$expected_go_ldflags") || {
        [[ "$expected_go_ldflags" == '[]' ]] || return 4
    }
    if [[ -n "$go_ldflags_text" ]]; then
        while IFS= read -r go_ldflag; do
            source_go_ldflags+=("$go_ldflag")
            args+=(--go-ldflag "$go_ldflag")
        done <<< "$go_ldflags_text"
    fi
    if [[ -n "$SOURCE_GO_PACKAGES_B64" ]]; then
        local go_packages
        go_packages=$(jq -ncer --arg data "$SOURCE_GO_PACKAGES_B64" '$data | @base64d | fromjson') || return 4
        args+=(--go-packages "$go_packages")
    fi
    if ((${#SOURCE_GO_TAGS[@]})); then
        expected_go_tags=$(printf '%s\n' "${SOURCE_GO_TAGS[@]}" | jq -Rsc 'split("\n")[:-1]') || return 6
    fi
    for name in "${_INSTALL_NAMES[@]}"; do args+=(--bin "$name"); done
    _KEEP_SOURCE_LOGS=true
    receipt=$(install_source_build "$REPO" "$ref" "$SOURCE_LANGUAGE" "$BINARY_NAME" \
        "$_TEMP_DIR/source-build" "${args[@]}") || return $?
    # Require exactly the selected family and bind the retained primary fields
    # to its member. Compiler output cannot select a different installation set.
    expected_names=$(printf '%s\n' "${_INSTALL_NAMES[@]}" | jq -Rsc 'split("\n")[:-1]') || return 6
    if ! jq -es --arg repo "$REPO" --arg ref "$ref" --arg language "$SOURCE_LANGUAGE" \
        --arg primary "$_PRIMARY_INSTALL_NAME" --argjson expected "$expected_names" --argjson go_tags "$expected_go_tags" \
        --argjson go_ldflags "$expected_go_ldflags" '
        length == 1 and (.[0] | type == "object" and .schema_version == 1 and
        .method == "source" and .signed_release == false and
        .repository == $repo and .requested_ref == $ref and .language == $language and
        (if $language == "go" then .go_tags == $go_tags and (.go_ldflags // []) == $go_ldflags else true end) and
        (.source_commit | type == "string" and test("^([0-9a-f]{40}|[0-9a-f]{64})$")) and
        (.sha256 | type == "string" and test("^[0-9a-f]{64}$")) and
        (.size_bytes | type == "number" and floor == . and . > 0) and
        (.compiler | type == "string" and length > 0) and (.path | type == "string") and
        (.binaries | type == "array" and length == ($expected | length) and
            (map(.name) | sort) == ($expected | sort) and
            all(.[]; (.path | type == "string" and length > 0) and
                (.sha256 | type == "string" and test("^[0-9a-f]{64}$")) and
                (.size_bytes | type == "number" and floor == . and . > 0))) and
        (. as $receipt | any(.binaries[]; .name == $primary and
            .path == $receipt.path and .sha256 == $receipt.sha256 and
            .size_bytes == $receipt.size_bytes)))
    ' <<< "$receipt" >/dev/null 2>&1; then
        _log_error "Invalid source build receipt"
        return 6
    fi
    if [[ "$SOURCE_LANGUAGE" == go ]]; then
        local expected_resolved_ldflags='[]'
        if ((${#source_go_ldflags[@]})); then
            go_ldflags_text=$(_isb_go_ldflags_resolve "$ref" "$(jq -r '.source_commit' <<< "$receipt")" \
                "${source_go_ldflags[@]}") || return 6
            expected_resolved_ldflags=$(printf '%s' "$go_ldflags_text" |
                jq -Rsc 'split("\n")') || return 6
        fi
        jq -e --argjson expected "$expected_resolved_ldflags" '(.go_resolved_ldflags // []) == $expected' \
            <<< "$receipt" >/dev/null || {
            _log_error 'Source receipt does not match the pinned Go linker selection'; return 6;
        }
    fi
    _INSTALL_PATHS=()
    for name in "${_INSTALL_NAMES[@]}"; do
        member=$(jq -c --arg name "$name" '.binaries[] | select(.name == $name)' <<< "$receipt") || return 6
        payload=$(jq -r '.path' <<< "$member") || return 6
        [[ "$payload" == "$_TEMP_DIR/source-build/output/"* ]] || return 6
        _isb_path_in_tree "$_TEMP_DIR/source-build/output" "${payload#"$_TEMP_DIR/source-build/output/"}" || return 6
        [[ -f "$payload" && ! -L "$payload" && -s "$payload" && "${payload##*/}" == "$name" ]] || return 6
        actual=$(_file_sha256 "$payload") || return $?
        [[ "$actual" == "$(jq -r '.sha256' <<< "$member")" ]] || return 6
        [[ "$(wc -c < "$payload" | tr -d '[:space:]')" == "$(jq -r '.size_bytes' <<< "$member")" ]] || return 6
        _INSTALL_PATHS+=("$payload")
    done
    # The public receipt must not point at a temporary payload removed on exit.
    _SOURCE_RECEIPT=$(jq -c 'del(.path) | .binaries |= map(del(.path))' <<< "$receipt") || return 6
    _install_binaries || return $?
    installed_path="$_INSTALL_DIR/$_PRIMARY_INSTALL_NAME"
    _KEEP_SOURCE_LOGS=false
    _install_skills
    _log_ok "Installed local source build at commit $(jq -r '.source_commit' <<< "$receipt")"
    _json_result success "Installed from source (not a signed release)" "$_VERSION" "$installed_path"
}

# The header comment is the help text. Run as `curl ... | bash` the script
# has no file to read it back from, so the generator embeds a copy here.
_usage() {
    cat << 'DSR_INSTALLER_HELP'
__HELP_TEXT__
DSR_INSTALLER_HELP
}

# Main installation function
main() {
    local prefer_stale=false stale_threshold=10 stale_threshold_set=false
    local install_mode=vibe exact_tag=false
    local stale_threshold_pattern='^(0|[1-9][0-9]{0,5})$'
    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -v|--version|--release-tag)
                [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || { _log_error "$1 requires a version or tag"; return 4; }
                if $exact_tag || { [[ "$1" == --release-tag ]] && [[ -n "$_VERSION" ]]; }; then
                    _log_error "Choose one release selector: --version or --release-tag"
                    return 4
                fi
                [[ "$1" != --release-tag ]] || exact_tag=true
                _VERSION="$2"
                shift 2
                ;;
            -d|--dir)
                [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || { _log_error "$1 requires a directory"; return 4; }
                _INSTALL_DIR="$2"
                shift 2
                ;;
            --verify)
                _VERIFY=true
                shift
                ;;
            --require-signatures)
                _REQUIRE_SIGNATURES=true
                _VERIFY=true
                shift
                ;;
            --json)
                _JSON_MODE=true
                shift
                ;;
            --non-interactive)
                _NON_INTERACTIVE=true
                shift
                ;;
            -y|--yes)
                _AUTO_YES=true
                shift
                ;;
            --recover)
                _RECOVER=true
                shift
                ;;
            --mode)
                [[ $# -ge 2 && ( "$2" == vibe || "$2" == safe ) ]] || {
                    _log_error "--mode requires vibe or safe"
                    return 4
                }
                install_mode="$2"
                shift 2
                ;;
            --offline)
                _OFFLINE_MODE=true
                # --offline alone means cache-only mode
                # --offline <path> means use explicit archive
                if [[ "${2:-}" =~ ^- ]] || [[ -z "${2:-}" ]]; then
                    _OFFLINE_MODE=true
                    shift
                else
                    _OFFLINE_ARCHIVE="$2"
                    shift 2
                fi
                ;;
            --cache-dir)
                [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || { _log_error "$1 requires a directory"; return 4; }
                _CACHE_DIR="$2"
                shift 2
                ;;
            --prefer-gh)
                _PREFER_GH=true
                shift
                ;;
            --from-source)
                _FROM_SOURCE=true
                _ALLOW_SOURCE_BUILD=true
                shift
                ;;
            --allow-source-build|--allow-build)
                _ALLOW_SOURCE_BUILD=true
                shift
                ;;
            --install-toolchain)
                _INSTALL_TOOLCHAIN=true
                shift
                ;;
            --prefer-source-if-stale)
                prefer_stale=true
                shift
                ;;
            --stale-threshold)
                [[ $# -ge 2 && -n "$2" ]] || { _log_error "$1 requires a number"; return 4; }
                stale_threshold="$2"
                stale_threshold_set=true
                shift 2
                ;;
            --source-ref|--source-timeout|--build-timeout|--source-if-stale)
                [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || { _log_error "$1 requires a value"; return 4; }
                case "$1" in
                    --source-ref) _SOURCE_REF="$2" ;;
                    --source-timeout|--build-timeout) _SOURCE_TIMEOUT="$2" ;;
                    --source-if-stale) _SOURCE_IF_STALE="$2" ;;
                esac
                shift 2
                ;;
            --no-skills)
                _SKIP_SKILLS=true
                shift
                ;;
            --libc)
                [[ $# -ge 2 && ( "$2" == gnu || "$2" == musl ) ]] || {
                    _log_error "--libc requires gnu or musl"
                    return 4
                }
                _LIBC="$2"
                shift 2
                ;;
            --help|-h)
                _usage
                return 0
                ;;
            *)
                _log_error "Unknown option: $1"
                return 4
                ;;
        esac
    done

    if $_RECOVER; then
        if ! $_AUTO_YES || $_FROM_SOURCE || $_ALLOW_SOURCE_BUILD || $_INSTALL_TOOLCHAIN || $_OFFLINE_MODE ||
           $_REQUIRE_SIGNATURES || $_PREFER_GH || $prefer_stale || $stale_threshold_set ||
           [[ -n "$_VERSION$_SOURCE_REF$_SOURCE_IF_STALE$_LIBC" || "$_SOURCE_TIMEOUT" != 3600 ]]; then
            _log_error '--recover requires --yes and cannot be combined with release or source selection'
            return 4
        fi
        # Bash 3.2 uses temporary files for here strings/documents. Establish
        # private readable permissions before family selection and Python's
        # program input, even when the caller's umask removes owner access.
        umask 077 || return 1
    fi

    # Both CLI spellings use the same post-verification freshness path. Never
    # silently resolve conflicting thresholds by whichever flag appeared last.
    if $prefer_stale; then
        [[ "$stale_threshold" =~ $stale_threshold_pattern && -z "$_SOURCE_IF_STALE" ]] || {
            _log_error "--stale-threshold must be 0 through 999999, and not combined with --source-if-stale"
            return 4
        }
        _SOURCE_IF_STALE="$stale_threshold"
    elif $stale_threshold_set; then
        _log_error "--stale-threshold requires --prefer-source-if-stale"
        return 4
    fi
    [[ "$_SOURCE_TIMEOUT" =~ ^[1-9][0-9]{0,4}$ ]] || {
        _log_error "--source-timeout must be 1 through 99999 seconds"
        return 4
    }
    if [[ -n "$_SOURCE_IF_STALE" ]]; then
        if [[ ! "$_SOURCE_IF_STALE" =~ $stale_threshold_pattern || -n "$_VERSION" ]] ||
           ! $_ALLOW_SOURCE_BUILD || $_FROM_SOURCE; then
            _log_error "--source-if-stale needs --allow-source-build, a nonnegative integer, and latest-release mode (no --version or --from-source)"
            return 4
        fi
        command -v jq >/dev/null 2>&1 || return 3
    fi
    if [[ -n "$_SOURCE_REF" ]] && { ! $_FROM_SOURCE || [[ -n "$_VERSION" ]]; }; then
        _log_error "--source-ref requires --from-source and cannot be combined with --version"
        return 4
    fi
    if $_ALLOW_SOURCE_BUILD && { $_OFFLINE_MODE || $_REQUIRE_SIGNATURES; }; then
        _log_error "Source builds cannot satisfy --offline or --require-signatures"
        return 4
    fi
    if $_INSTALL_TOOLCHAIN && ! $_ALLOW_SOURCE_BUILD; then
        _log_error "--install-toolchain requires --from-source or --allow-source-build"
        return 4
    fi
    if [[ -n "$_VERSION" ]] && ! _valid_release_version "$_VERSION"; then
        _log_error "Invalid release version"
        return 4
    fi
    # Release tags are v-prefixed; `-v 1.2.3` names the same release as
    # `-v v1.2.3` (download URL, gh download and offline cache key alike).
    if ! $exact_tag && [[ "$_VERSION" =~ ^[0-9] ]]; then
        _VERSION="v$_VERSION"
    fi
    # Safe mode installs only the verified release binary.
    if [[ "$install_mode" == safe ]]; then
        if $_ALLOW_SOURCE_BUILD; then
            _log_error "--mode safe installs verified releases only; source builds are not allowed"
            return 4
        fi
        _SKIP_SKILLS=true
    fi

    # Detect platform
    local platform
    platform=$(_detect_platform) || return $?
    _log_info "Platform: $platform"

    if [[ ! "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ||
          ! "$TOOL_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ||
          ! "$BINARY_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]]; then
        _log_error "Invalid installer identity"
        return 4
    fi
    _INSTALL_PLATFORM="$platform"
    if $_RECOVER; then
        _recover_installation
        return $?
    fi
    if $_FROM_SOURCE; then
        _install_from_source "Explicit --from-source request"
        return $?
    fi
    local install_targets='' fallback_triple target_status=0
    _TARGET_TRIPLE=$(_select_target_triple "${platform%/*}" "${platform#*/}") || target_status=$?
    if ((target_status != 0)); then
        # Status 1 is reserved for an auto-detected, known libc without a
        # compatible configured release and with explicit source consent.
        # Keep version discovery below: a resolved release builds its tag,
        # while unavailable latest discovery follows the existing HEAD policy.
        ((target_status == 1)) && $_ALLOW_SOURCE_BUILD && [[ -z "$_LIBC" ]] || return "$target_status"
    else
        if [[ ! "$_TARGET_TRIPLE" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
            _log_error "Unresolved target triple for $platform"
            return 4
        fi
        install_targets="$_TARGET_TRIPLE"
        fallback_triple=$(_fallback_target_triple "${platform%/*}" "${platform#*/}" "$_TARGET_TRIPLE") || return $?
        [[ -z "$fallback_triple" ]] || install_targets+=$'\n'"$fallback_triple"
    fi
    # Get version
    if [[ -z "$_VERSION" ]]; then
        if $_OFFLINE_MODE; then
            _log_error "Offline installation requires --version or --release-tag; latest cannot be resolved without network"
            return 4
        fi
        _log_info "Fetching latest version..."
        local discovery_status=0
        _VERSION=$(_get_latest_version) || discovery_status=$?
        if ((discovery_status != 0)); then
            _VERSION=""
            ((discovery_status == 1)) || return "$discovery_status"
            if $_ALLOW_SOURCE_BUILD; then
                _install_from_source "Latest release could not be resolved"
                return $?
            fi
            return "$discovery_status"
        fi
    fi
    # These values become URL/path components, never shell or glob patterns.
    if ! _valid_release_version "$_VERSION"; then
        _log_error "Invalid release version"
        return 4
    fi
    _log_info "Version: $_VERSION"

    if ((target_status == 1)); then
        _install_from_source "No compatible release target is configured for $platform"
        return $?
    fi

    local format asset_name asset_plan

    # Create temp directory. _TEMP_DIR is a script-scope global so the
    # EXIT trap can still see it after main() returns and locals are
    # popped.
    _TEMP_DIR=$(mktemp -d) || return 1
    _TEMP_DIR=$(cd "$_TEMP_DIR" && pwd -P) || return 1
    trap _cleanup_temp_dir EXIT
    local temp_dir="$_TEMP_DIR"

    local archive_file="" cache_platform="$platform" cached_file acquired=false acquisition_status
    local extract_dir="$temp_dir/extracted"

    # Select the target before cache lookup. Each candidate has its own bytes
    # and sidecars; a failed acquisition cannot leave evidence for another ABI.
    while IFS= read -r _TARGET_TRIPLE; do
        [[ -n "$_TARGET_TRIPLE" ]] || continue
        _log_info "Target: $_TARGET_TRIPLE"
        if $STRICT_RELEASE_CONTRACT; then
            asset_plan=$(_contract_asset_plan "$platform") || return $?
            IFS=$'\t' read -r asset_name format <<< "$asset_plan"
        else
            format=$(_get_archive_format "$platform") || return $?
            asset_name=$(_variant_asset_name "${platform%/*}" "${platform#*/}" "${_VERSION#v}" "$format") || return $?
        fi
        case "$format" in tar.gz|tgz|tar.xz|zip|tar|none|exe) ;; *) return 4 ;; esac
        cache_platform=$(_target_cache_platform "$platform") || return $?
        archive_file="$temp_dir/${_TARGET_TRIPLE}-${TOOL_NAME}.${format}"
        if [[ -n "$_OFFLINE_ARCHIVE" ]]; then
            _copy_local_archive "$_OFFLINE_ARCHIVE" "$archive_file" || return $?
            _log_info "Using offline archive: $_OFFLINE_ARCHIVE"
        elif cached_file=$(_cache_get "$_VERSION" "$cache_platform" "$format" "$asset_name"); then
            _copy_local_archive "$cached_file" "$archive_file" || return $?
        elif $_OFFLINE_MODE; then
            _log_warn "Offline mode: no cached archive for $TOOL_NAME $_VERSION ($_TARGET_TRIPLE)"
            continue
        else
            acquisition_status=0
            _fetch_release_asset "$asset_name" "$archive_file" 2147483648 "$_ALLOW_SOURCE_BUILD" || acquisition_status=$?
            if ((acquisition_status != 0)); then
                ((acquisition_status == 1)) || return "$acquisition_status"
                _log_warn "Release payload unavailable: $asset_name"
                continue
            fi
        fi
        # Integrity failure is final. The fallback policy grants another
        # acquisition attempt only; it never launders rejected release bytes.
        _verify_checksum "$archive_file" "$asset_name" || return $?
        _verify_minisign "$archive_file" "$asset_name" || return $?
        acquired=true
        break
    done <<< "$install_targets"
    if ! $acquired; then
        if $_ALLOW_SOURCE_BUILD; then
            _install_from_source "Release payload unavailable for $platform"
            return $?
        fi
        _log_error "No release payload available for $platform under the configured libc policy"
        _json_result "error" "No release payload available" "$_VERSION" ""
        return 1
    fi
    _select_install_family "$platform" "$_TARGET_TRIPLE" || return 4
    # Extract
    _log_info "Extracting..."
    _extract_archive "$archive_file" "$extract_dir" "$format" || return $?

    _select_archive_binaries "$extract_dir" || return $?
    # A stale-release policy must NEVER launder a bad artifact into a source
    # build. Check it only after integrity, extraction and binary selection.
    if [[ -n "$_SOURCE_IF_STALE" ]]; then
        local freshness_args=() freshness_status=0
        $_PREFER_GH && freshness_args+=(--prefer-gh)
        _RELEASE_FRESHNESS=$(install_source_freshness "$REPO" "$_VERSION" "$_SOURCE_IF_STALE" \
            "$temp_dir/freshness" ${freshness_args[@]+"${freshness_args[@]}"}) || freshness_status=$?
        [[ "$freshness_status" != 5 ]] || return 5
        if ((freshness_status != 0)); then
            _RELEASE_FRESHNESS=$(jq -nc --arg tag "$_VERSION" \
                '{status:"unknown", release_version:$tag, reason:"freshness check unavailable"}') || return 1
        fi
        case "$(jq -r '.status' <<< "$_RELEASE_FRESHNESS")" in
            stale)
                _SOURCE_REF=$(jq -r '.head_commit' <<< "$_RELEASE_FRESHNESS") || return 1
                _log_warn "Release $_VERSION is $(jq -r '.commits_behind' <<< "$_RELEASE_FRESHNESS") commits behind the observed default branch"
                # The selected head is newer than the release; do not label it
                # with the old version or resolve a moving branch a second time.
                _VERSION=""
                _install_from_source "Explicit stale-release policy selected pinned revision $_SOURCE_REF"
                return $?
                ;;
            unknown) _log_warn "Freshness unknown; keeping the verified release" ;;
            fresh) _log_info "Latest release is within the requested commit-distance threshold" ;;
            *) return 1 ;;
        esac
    fi
    if ! $_OFFLINE_MODE; then
        _cache_put "$archive_file" "$_VERSION" "$cache_platform" "$format" "$asset_name" || \
            _log_warn "Could not cache verified archive"
    fi

    # Install
    _install_binaries || return $?

    # Install AI coding agent skills
    _install_skills

    # Verify installation
    local installed_path="$_INSTALL_DIR/$_PRIMARY_INSTALL_NAME"
    if [[ -f "$installed_path" ]]; then
        local installed_version="unknown" timeout_cmd=""
        if command -v timeout &>/dev/null; then timeout_cmd=timeout
        elif command -v gtimeout &>/dev/null; then timeout_cmd=gtimeout; fi
        if [[ -n "$timeout_cmd" ]]; then
            # Capture, then keep the first line: `| head -1` can SIGPIPE a
            # multi-line --version under pipefail and discard a good answer.
            if installed_version=$("$timeout_cmd" 10 "$installed_path" --version 2>/dev/null) && \
               [[ -n "$installed_version" ]]; then
                installed_version="${installed_version%%$'\n'*}"
            else
                installed_version="unknown"
            fi
        fi
        _log_ok "Installation complete!"
        _log_info "Version: $installed_version"

        _json_result "success" "Installation complete" "$_VERSION" "$installed_path"
        return 0
    else
        _log_error "Installation verification failed"
        _json_result "error" "Installation verification failed" "$_VERSION" ""
        return 1
    fi
}

# Emit one machine-readable result on every failure, including preflight.
for arg in "$@"; do [[ "$arg" != --json ]] || _JSON_MODE=true; done
if main "$@"; then
    :
else
    status=$?
    if ! $_JSON_EMITTED; then
        _json_result "error" "Installation failed (exit $status)" "$_VERSION" ""
    fi
    exit "$status"
fi
TEMPLATE_START
}

# ============================================================================
# GENERATOR FUNCTIONS
# ============================================================================

# Identities become path components and shell literals. Admit them before any
# configuration lookup or rendering (GH #35), not in the generated main().
# Reserve template markers too: a later replacement must not reinterpret an
# otherwise safe name such as app__SOURCE_BUILD_ENGINE__ as another placeholder.
_install_gen_name() {
    local LC_ALL=C
    [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]{0,127}$ && "$1" != *..* &&
       ! "$1" =~ __[A-Z][A-Z0-9_]*__ ]]
}

_install_gen_repo() {
    local LC_ALL=C
    [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}/[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$ &&
       "$1" != *..* && ! "$1" =~ __[A-Z][A-Z0-9_]*__ ]]
}

# Inspect without writes, then publish only against that original observation.
# Template bytes travel on fd 3, never through exec argv. Directory-relative
# operations cannot redirect a write through a substituted symlink. Storage
# and other same-user writers remain trusted, not sandboxed by this helper.
_install_gen_output() (
    command -v python3 >/dev/null || {
        log_error 'Python 3 is required for safe installer publication'; return 3;
    }
    exec python3 -I - "$BASH" "$@" "${_IG_OUTPUT_SHELL:-bash}" 3<&0 <<'DSR_INSTALLER_OUTPUT_PY'
import hashlib
import json
import os
import re
import shutil
import signal
import stat
import subprocess
import sys
import uuid

LIMIT = 64 * 1024 * 1024
descriptors = []
child = None
history = None
activated = False

class Failure(Exception):
    def __init__(self, message, code=4):
        super().__init__(message)
        self.code = code

def need(condition, message, code=4):
    if not condition:
        raise Failure(message, code)

def stop(signum, frame):
    raise Failure('Installer generation interrupted', 5)

def fingerprint(info):
    return [info.st_dev, info.st_ino, info.st_mode, info.st_nlink,
            info.st_uid, info.st_gid, info.st_size, info.st_mtime_ns, info.st_ctime_ns]

def directory_identity(info):
    return [info.st_dev, info.st_ino, info.st_mode, info.st_uid, info.st_gid]

def held(fd):
    descriptors.append(fd)
    return fd

def directories(path, create=False):
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    current = held(os.open('/', flags))
    chain = [(None, '/', current)]
    for name in path[1:].split('/'):
        try:
            nxt = os.open(name, flags, dir_fd=current)
        except FileNotFoundError:
            if not create:
                return chain, False
            try:
                os.mkdir(name, 0o755, dir_fd=current)
            except FileExistsError:
                pass
            nxt = os.open(name, flags, dir_fd=current)
        chain.append((current, name, held(nxt)))
        current = nxt
    return chain, True

def directory_records(chain):
    records = []
    for parent, name, fd in chain:
        info = os.fstat(fd)
        named = os.stat('/', follow_symlinks=False) if parent is None else os.stat(
            name, dir_fd=parent, follow_symlinks=False)
        need(stat.S_ISDIR(named.st_mode) and directory_identity(info) == directory_identity(named),
             'Installer output directory changed', 2)
        records.append(directory_identity(info))
    return records

def read_destination(fd, name=None):
    name = name or script_name
    try:
        opened = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd)
    except FileNotFoundError:
        return None, None
    with os.fdopen(opened, 'rb') as stream:
        before = os.fstat(stream.fileno())
        need(stat.S_ISREG(before.st_mode) and before.st_nlink == 1 and before.st_size <= LIMIT,
             'Installer destination must be a bounded, single-link regular file')
        data = stream.read(LIMIT + 1)
        after = os.fstat(stream.fileno())
        named = os.stat(name, dir_fd=fd, follow_symlinks=False)
    need(len(data) == before.st_size and fingerprint(before) == fingerprint(after) == fingerprint(named),
         'Installer destination changed while reading', 2)
    return dict(identity=fingerprint(before), sha256=hashlib.sha256(data).hexdigest()), data

def observe(path):
    mark = len(descriptors)
    try:
        chain, complete = directories(path)
        target, _ = read_destination(chain[-1][2]) if complete else (None, None)
        return dict(schema_version=1, path=path, script=script_name,
                    directories=directory_records(chain), target=target)
    finally:
        while len(descriptors) > mark:
            os.close(descriptors.pop())

def parse_token(text):
    def pairs(rows):
        result = {}
        for key, value in rows:
            need(key not in result, 'Duplicate output observation field')
            result[key] = value
        return result
    return json.loads(text, object_pairs_hook=pairs)

def check_observation(expected, chain):
    records = directory_records(chain)
    need(records[:len(expected['directories'])] == expected['directories'],
         'Installer output ancestry changed since generation began', 2)
    current, data = read_destination(chain[-1][2])
    need(current == expected['target'], 'Installer changed since generation began; regenerate from current state', 2)
    return current, data

def validate_script(data, bash):
    global child
    need(0 < len(data) <= LIMIT and b'\0' not in data,
         'Generated installer is empty or excessive', 6)
    env = {k:v for k,v in os.environ.items() if not k.startswith('BASH_FUNC_') and k not in
           ('BASH_ENV', 'ENV', 'SHELLOPTS', 'BASHOPTS')}
    if interpreter == 'bash':
        need(data.startswith(b'#!/usr/bin/env bash\n'), 'Generated installer is not a Bash script', 6)
        command = [bash, '--noprofile', '--norc', '-n']
    else:
        need(data.startswith(b'#requires -Version '), 'Generated installer is not a PowerShell script', 6)
        executable = shutil.which('pwsh')
        need(executable is not None, 'PowerShell (pwsh) is required to validate a Windows installer', 3)
        # Parse data, never evaluate generated code or interpolate configuration
        # into the parser program. stdin is the complete bounded UTF-8 script.
        command = [executable, '-NoLogo', '-NoProfile', '-NonInteractive', '-Command',
                   '$tokens=$null; $errors=$null; '
                   '[void][System.Management.Automation.Language.Parser]::ParseInput('
                   '[Console]::In.ReadToEnd(),[ref]$tokens,[ref]$errors); '
                   'if ($errors.Count) { $errors | ForEach-Object { '
                   '[Console]::Error.WriteLine($_.Message) }; exit 1 }']
    child = subprocess.Popen(command, stdin=subprocess.PIPE,
                             stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                             env=env, start_new_session=True)
    try:
        child.communicate(data, timeout=30)
        need(child.returncode == 0, 'Generated installer failed syntax validation; old installer retained', 6)
    except subprocess.TimeoutExpired as error:
        raise Failure('Installer syntax validation exceeded its time limit', 5) from error
    finally:
        if child.poll() is None:
            os.killpg(child.pid, signal.SIGKILL)
        child.wait()
        child = None

def write_new(fd, name, data, mode=0o600):
    out = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, mode, dir_fd=fd)
    with os.fdopen(out, 'wb') as stream:
        need(stream.write(data) == len(data), 'Incomplete installer staging write', 1)
        stream.flush()
        os.fchmod(stream.fileno(), mode)
        os.fsync(stream.fileno())

try:
    import fcntl
    need(os.name == 'posix' and hasattr(os, 'O_NOFOLLOW') and os.open in os.supports_dir_fd,
         'Safe installer publication requires POSIX directory descriptors', 3)
    bash, mode, root, tool = sys.argv[1:5]
    interpreter = sys.argv[-1]
    need(interpreter in ('bash', 'powershell'), 'Invalid installer interpreter')
    script_name = 'install.sh' if interpreter == 'bash' else 'install.ps1'
    extension = 'sh' if interpreter == 'bash' else 'ps1'
    need(mode in ('inspect', 'publish', 'preview', 'validate') and
         len(sys.argv) == (7 if mode in ('preview', 'publish') else 6),
         'Invalid installer output operation')
    need(re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._+-]{0,127}', tool) and '..' not in tool,
         'Invalid installer output identity')
    need(root and not any(ord(c) < 32 or ord(c) == 127 or c == '\\' for c in root),
         'Invalid installer output root')
    need('..' not in root.split('/'), 'Installer output root may not contain parent traversal')
    path = os.path.abspath(os.path.join(root, tool))
    need(len(path.split('/')) <= 128, 'Excessive installer output depth')
    display = root.rstrip('/') + '/' + tool + '/' + script_name
    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, stop)
    if mode == 'inspect':
        print(json.dumps(observe(path), sort_keys=True, separators=(',', ':')))
    elif mode == 'validate':
        chain, complete = directories(path)
        need(complete, 'Installer output directory does not exist')
        current, data = read_destination(chain[-1][2])
        need(current is not None, 'Installer does not exist: ' + script_name)
        validate_script(data, bash)
        directory_records(chain)
        after, _ = read_destination(chain[-1][2])
        need(after == current, 'Installer changed during syntax validation', 2)
    else:
        expected = parse_token(sys.argv[5])
        need(isinstance(expected, dict) and set(expected) == {'schema_version', 'path', 'script', 'directories', 'target'} and
             type(expected['schema_version']) is int and expected['schema_version'] == 1 and expected['path'] == path and
             expected['script'] == script_name and
             isinstance(expected['directories'], list) and 0 < len(expected['directories']) <= 128 and
             all(isinstance(row, list) and len(row) == 5 and all(type(n) is int and n >= 0 for n in row)
                 for row in expected['directories']), 'Invalid installer output observation')
        with os.fdopen(3, 'rb') as incoming:
            data = incoming.read(LIMIT + 1)
        validate_script(data, bash)
        # Inspect before creating even a missing ancestor. Existing ancestors
        # must match the original selection; absent directories may be created.
        observed = observe(path)
        need(observed['directories'][:len(expected['directories'])] == expected['directories'] and
             observed['target'] == expected['target'], 'Installer output changed during generation', 2)
        if mode == 'preview':
            print(display)
            sys.exit(0)
        chain, _ = directories(path, create=True)
        output_fd = chain[-1][2]
        lock = held(os.open('.install-gen.lock', os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK,
                            0o600, dir_fd=output_fd))
        lock_info = os.fstat(lock)
        need(stat.S_ISREG(lock_info.st_mode) and lock_info.st_nlink == 1 and
             lock_info.st_uid == os.geteuid() and not lock_info.st_mode & 0o077,
             'Unsafe installer publication lock', 2)
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise Failure('Another installer publisher is active; regenerate after it completes', 2) from error
        current, previous = check_observation(expected, chain)
        if previous == data and stat.S_IMODE(current['identity'][2]) == 0o755:
            print(display)
        else:
            stage = '.install-gen.' + uuid.uuid4().hex
            os.mkdir(stage, 0o700, dir_fd=output_fd)
            stage_fd = held(os.open(stage, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=output_fd))
            history = path + '/' + stage
            selected = dict(expected=expected, sha256=hashlib.sha256(data).hexdigest(), size_bytes=len(data))
            write_new(stage_fd, 'selection.json', (json.dumps(selected, sort_keys=True) + '\n').encode())
            if previous is not None:
                write_new(stage_fd, 'previous.' + extension, previous)
            write_new(stage_fd, 'candidate.' + extension, data, 0o755)
            candidate, candidate_bytes = read_destination(stage_fd, 'candidate.' + extension)
            need(candidate_bytes == data and stat.S_IMODE(candidate['identity'][2]) == 0o755,
                 'Staged installer changed before publication', 2)
            check_observation(expected, chain)
            need(directory_identity(os.stat(stage, dir_fd=output_fd, follow_symlinks=False)) ==
                 directory_identity(os.fstat(stage_fd)), 'Installer staging directory changed', 2)
            need(fingerprint(os.stat('.install-gen.lock', dir_fd=output_fd, follow_symlinks=False)) ==
                 fingerprint(os.fstat(lock)), 'Installer publication lock changed', 2)
            # A last-component symlink appearing after the check is replaced,
            # never followed. Only cooperating writers share the lock; this is
            # not an atomic compare-and-swap against arbitrary same-user edits.
            os.replace('candidate.' + extension, script_name, src_dir_fd=stage_fd, dst_dir_fd=output_fd)
            activated = True
            directory_records(chain)
            published, actual = read_destination(output_fd)
            need(actual == data and stat.S_IMODE(published['identity'][2]) == 0o755,
                 'Published installer changed before completion', 2)
            write_new(stage_fd, 'completed.json', (json.dumps(dict(sha256=selected['sha256'],
                size_bytes=len(data), status='published'), sort_keys=True) + '\n').encode())
            print(display)
except (Failure, OSError, ValueError, TypeError, KeyError, IndexError, ImportError) as error:
    print('[installer-output] ' + str(error), file=sys.stderr)
    if activated:
        print('[installer-output] Installer was replaced before the later failure; it was not rolled back', file=sys.stderr)
    sys.exit(getattr(error, 'code', 1))
finally:
    if history is not None:
        print('[installer-output] Generation history retained: ' + history, file=sys.stderr)
    for fd in reversed(descriptors):
        os.close(fd)
DSR_INSTALLER_OUTPUT_PY
)

# Emit one validated tool/repository/binary tuple. The full parser preserves
# types and control bytes until validation; command substitution cannot hide
# a trailing newline in an identity. Missing/null/empty optional names retain
# their established defaults. Invalid parser output never selects a default.
_install_gen_identities() {
    local file="$1" requested="$2" identities
    _install_gen_name "$requested" || return 4
    if command -v yq >/dev/null; then
        command -v jq >/dev/null || { log_error 'jq is required to validate installer identities'; return 3; }
        # Entries preserve duplicate top-level YAML keys for rejection instead
        # of allowing a JSON object's last key to silently decide the identity.
        if ! identities=$(yq -o=json -I=0 'to_entries' "$file" 2>/dev/null | jq -ers --arg requested "$requested" '
            def marker: test("__[A-Z][A-Z0-9_]*__");
            def name: type=="string" and test("^[A-Za-z0-9][A-Za-z0-9._+-]{0,127}$") and
                (test("[^A-Za-z0-9._+-]")|not) and (contains("..")|not) and (marker|not);
            def repo: type=="string" and
                test("^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}/[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$") and
                (test("[^A-Za-z0-9_./-]")|not) and (contains("..")|not) and (marker|not);
            def default($value): if .==null or .=="" then $value else . end;
            if length!=1 or (.[0]|type!="array" or
                (all(.[];type=="object" and (.key|type=="string"))|not) or
                (map(.key)|unique|length)!=length)
            then error("expected one unambiguous configuration mapping") else .[0]|from_entries end |
            (.tool_name|default($requested)) as $tool |
            (.binary_name|default($tool)) as $binary |
            if ($tool|name) and (.repo|repo) and ($binary|name)
            then [$tool,.repo,$binary]|@tsv else error("invalid installer identity") end
        ' 2>/dev/null); then
            log_error 'Invalid installer identities or ambiguous repository configuration'
            return 4
        fi
        printf '%s\n' "$identities"
        return 0
    fi

    # Dependency-free support is deliberately limited to simple block YAML:
    # plain or quoted one-line scalar identities, not aliases/flow documents.
    # Complex syntax requires yq; never guess identities from unparsed YAML.
    local line key value quoted tool="$requested" repo='' binary=''
    local seen_tool=false seen_repo=false seen_binary=false content=false ended=false
    LC_ALL=C tr -d '\000' < "$file" | cmp -s - "$file" || return 4
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        [[ -n "$line" && "$line" != \#* ]] || continue
        [[ "$line" == *[![:blank:]]* ]] || continue
        if [[ "$line" == '---' && "$content" == false && "$ended" == false ]]; then
            content=true; continue
        fi
        if [[ "$line" == '...' && "$ended" == false ]]; then ended=true; continue; fi
        if $ended || [[ ! "$line" =~ ^[[:blank:]] && ! "$line" =~ ^[A-Za-z_][A-Za-z0-9_]*: ]]; then
            log_error 'yq is required for complex installer identity configuration'; return 3
        fi
        content=true
        [[ ! "$line" =~ ^[[:blank:]] ]] || continue
        key="${line%%:*}"
        case "$key" in tool_name|repo|binary_name) ;; *) continue ;; esac
        value="${line#*:}"
        value="${value#"${value%%[!$' \t']*}"}"
        value="${value%%[[:blank:]]\#*}"
        value="${value%"${value##*[!$' \t']}"}"
        quoted=false
        case "$value" in
            \"*\") value="${value:1:${#value}-2}"; quoted=true ;;
            \'*\') value="${value:1:${#value}-2}"; quoted=true ;;
        esac
        if ! $quoted; then
            case "$value" in null|~) value='' ;; true|false|True|False|TRUE|FALSE) return 4 ;; esac
            [[ ! "$value" =~ ^[0-9]+$ ]] || return 4
        fi
        case "$key" in
            tool_name) $seen_tool && { log_error 'Duplicate tool_name'; return 4; }; seen_tool=true; tool="$value" ;;
            repo) $seen_repo && { log_error 'Duplicate repo'; return 4; }; seen_repo=true; repo="$value" ;;
            binary_name) $seen_binary && { log_error 'Duplicate binary_name'; return 4; }; seen_binary=true; binary="$value" ;;
        esac
    done < "$file"
    tool="${tool:-$requested}"; binary="${binary:-$tool}"
    _install_gen_name "$tool" && _install_gen_repo "$repo" && _install_gen_name "$binary" || {
        log_error 'Invalid installer identities (tool_name, repo or binary_name)'; return 4;
    }
    printf '%s\t%s\t%s\n' "$tool" "$repo" "$binary"
}

# Load tool config from repos.d. An explicit root never falls back to PWD or
# the user's registry. The selected pathname is logged by the caller.
_install_gen_load_config() {
    local tool_name="$1"
    local config_file="" selected_root="${2:-}"
    _install_gen_name "$tool_name" || { log_error 'Invalid installer tool identifier'; return 4; }

    # Check local config first, then user config
    if [[ -n "$selected_root" ]]; then
        config_file="$selected_root/repos.d/${tool_name}.yaml"
    elif [[ -f "./config/repos.d/${tool_name}.yaml" ]]; then
        config_file="./config/repos.d/${tool_name}.yaml"
    elif [[ -f "$_IG_REPOS_D/${tool_name}.yaml" ]]; then
        config_file="$_IG_REPOS_D/${tool_name}.yaml"
    fi

    if [[ -z "$config_file" || ! -f "$config_file" ]]; then
        log_error "Config not found for tool: $tool_name"
        log_info "Looked in: ./config/repos.d/ and $_IG_REPOS_D/"
        return 4
    fi

    echo "$config_file"
}

# Extract value from YAML using yq or grep fallback
_install_gen_yaml_get() {
    local file="$1"
    local key="$2"
    local default="${3:-}"

    if command -v yq &>/dev/null; then
        local value
        value=$(yq -r ".$key // \"\"" "$file" 2>/dev/null)
        if [[ -n "$value" && "$value" != "null" ]]; then
            echo "$value"
            return 0
        fi
    else
        # Grep fallback for simple keys
        local value
        value=$(grep "^${key}:" "$file" 2>/dev/null | sed 's/^[^:]*:[[:space:]]*//' | sed 's/[[:space:]]*$//')
        if [[ -n "$value" ]]; then
            echo "$value"
            return 0
        fi
    fi

    echo "$default"
}

# Share one typed Rust source policy between the Bash and PowerShell generators.
# A config value is data, never a Cargo command fragment. Absent settings retain
# Cargo's normal defaults; explicitly configured settings belong only to Rust.
_install_gen_cargo_selection() {
    local file="$1" language="$2" selection
    if ! command -v yq >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
        # The dependency-free identity parser admits only plain block keys.
        # Reject quoted, flow, merge and other complex mappings before using
        # a textual absence check; never silently discard configured policy.
        _install_gen_identities "$file" cargo-policy >/dev/null || return $?
        if grep -Eq '^[[:space:]]*(source_features|source_no_default_features):' "$file"; then
            log_error 'yq and jq are required to validate Rust source feature selection'
            return 3
        fi
        printf '%s\n' '{"features":[],"no_default_features":false}'
        return 0
    fi
    if ! selection=$(yq -o=json -I=0 'to_entries' "$file" | jq -ces --arg language "$language" '
        def feature: type == "string" and length > 0 and length <= 128 and
            test("\\A[A-Za-z0-9_][A-Za-z0-9_.+-]*(/[A-Za-z0-9_][A-Za-z0-9_.+-]*)?\\z");
        if length != 1 or (.[0] | type != "array" or
            (all(.[]; type == "object" and (.key | type == "string")) | not) or
            (map(.key) | unique | length) != length)
        then error("expected one unambiguous configuration mapping") else .[0] | from_entries end |
        if $language != "rust" and (has("source_features") or has("source_no_default_features"))
        then error("Cargo feature selection is only supported for Rust") else . end |
        {features:(if has("source_features") then .source_features else [] end),
         no_default_features:(if has("source_no_default_features") then .source_no_default_features else false end)} |
        if (.features | type == "array" and length <= 64 and all(.[]; feature) and
            (unique | length) == length) and (.no_default_features | type == "boolean")
        then . else error("invalid Rust source feature selection") end
    '); then
        log_error 'Invalid Rust source features or default-feature policy'
        return 4
    fi
    printf '%s\n' "$selection"
}

# One explicit, typed Go selection drives both generated runtimes. In
# particular, an empty configured array still requires an explicit Go recipe;
# otherwise a misspelled or omitted language could silently discard policy.
_install_gen_go_packages() (
    local file="$1" tool="$2" language="$3" document
    [[ "$language" == go ]] || { printf 'null\n'; return 0; }
    if ! command -v yq >/dev/null || ! command -v jq >/dev/null; then
        _install_gen_identities "$file" "$tool" >/dev/null || return $?
        if grep -Eq '^[[:space:]]*(main_package|workspace_binary_packages):' "$file"; then
            log_error 'yq and jq are required to validate Go source package selection'
            return 3
        fi
        printf 'null\n'; return 0
    fi
    # shellcheck source=SCRIPTDIR/config.sh
    source "$_IG_SCRIPT_DIR/config.sh" || return 3
    document=$(_config_read_single_mapping_json "$file") || return 4
    if ! jq -e 'has("main_package") or has("workspace_binary_packages")' <<< "$document" >/dev/null; then
        printf 'null\n'; return 0
    fi
    _config_generated_go_packages_json "$tool" selected <<< "$document" | jq -ce '{main,packages}'
)

_install_gen_go_tags() {
    local file="$1" language="$2" selection
    if ! command -v yq >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
        _install_gen_identities "$file" go-policy >/dev/null || return $?
        if grep -Eq '^[[:space:]]*source_go_tags:' "$file"; then
            log_error 'yq and jq are required to validate Go source build tags'
            return 3
        fi
        printf '%s\n' '[]'
        return 0
    fi
    if ! selection=$(yq -o=json -I=0 'to_entries' "$file" | jq -ces --arg language "$language" '
        if length != 1 or (.[0] | type != "array" or
            (all(.[]; type == "object" and (.key | type == "string")) | not) or
            (map(.key) | unique | length) != length)
        then error("expected one unambiguous configuration mapping") else .[0] | from_entries end |
        if has("source_go_tags") and (.language != "go" or $language != "go")
        then error("Go build tags require an explicit Go language") else . end |
        (if has("source_go_tags") then .source_go_tags else [] end) |
        if type == "array" and length <= 64 and (unique | length) == length and
            all(.[]; type == "string" and length > 0 and length <= 128 and
                test("\\A[A-Za-z0-9_][A-Za-z0-9_.]*\\z"))
        then . else error("invalid Go source build tags") end
    '); then
        log_error 'Invalid Go source build tags'
        return 4
    fi
    printf '%s\n' "$selection"
}

# The source recipe uses explicit linker words, independently of native
# build_cmd. Reuse the embedded engine's grammar so generated Bash and Windows
# policies cannot accept a different linker surface from direct source builds.
_install_gen_go_ldflags() {
    local file="$1" language="$2" selection words flag
    local -a flags=()
    if ! command -v yq >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
        _install_gen_identities "$file" go-linker-policy >/dev/null || return $?
        if grep -Eq '^[[:space:]]*source_go_ldflags:' "$file"; then
            log_error 'yq and jq are required to validate Go source linker flags'
            return 3
        fi
        printf '[]\n'; return 0
    fi
    if ! selection=$(yq -o=json -I=0 'to_entries' "$file" | jq -ces --arg language "$language" '
        if length != 1 or (.[0] | type != "array" or
            (all(.[]; type == "object" and (.key | type == "string")) | not) or
            (map(.key) | unique | length) != length)
        then error("expected one unambiguous configuration mapping") else .[0] | from_entries end |
        if has("source_go_ldflags") and (.language != "go" or $language != "go")
        then error("Go linker flags require an explicit Go language") else . end |
        (if has("source_go_ldflags") then .source_go_ldflags else [] end) |
        if type == "array" and length <= 64 and
            all(.[]; type == "string" and length > 0 and length <= 1024 and (test("[[:cntrl:]]") | not))
        then . else error("invalid Go source linker flags") end
    '); then
        log_error 'Invalid Go source linker flags'; return 4
    fi
    if ! declare -F _isb_go_ldflags_valid >/dev/null; then
        # shellcheck source=SCRIPTDIR/install_source.sh
        source "$_IG_SCRIPT_DIR/install_source.sh" || return 3
    fi
    words=$(jq -r '.[]' <<< "$selection") || return 4
    if [[ -n "$words" ]]; then
        while IFS= read -r flag; do flags+=("$flag"); done <<< "$words"
    fi
    _isb_go_ldflags_valid ${flags[@]+"${flags[@]}"} || {
        log_error 'Go source linker flags support only unique -s, -w and -X=package.Variable=value words'
        return 4
    }
    printf '%s\n' "$selection"
}

# The key line of a minisign public key: the line itself, or the second line
# of a minisign.pub file. Prints nothing (status 4) for anything else.
_install_gen_pubkey_line() {
    local text="$1" line key=''
    while IFS= read -r line; do
        line="${line%$'\r'}"
        if [[ "$line" =~ ^RW[A-Za-z0-9+/]{54}$ ]]; then
            [[ -z "$key" ]] || return 4
            key="$line"
        fi
    done <<< "$text"
    [[ -n "$key" ]] || return 4
    printf '%s\n' "$key"
}

# Trust selection must distinguish an absent key from an unreadable document,
# duplicate mappings, or a value of the wrong type. The permissive scalar
# reader used for presentation defaults cannot make this distinction.
_install_gen_signing_setting() (
    local file="$1" field="$2" document count
    if ! command -v yq >/dev/null; then
        if [[ "$field" == signing.minisign_pubkey ]]; then
            log_error "yq is required to read the registry signing policy in $file"
            return 3
        fi
        # The Bash recipe has already passed scalar identity admission. Exact
        # release contracts require yq earlier in generation.
        [[ "$field" == minisign_pubkey ]] || return 0
        count=$(grep -c '^minisign_pubkey:' "$file") || [[ "$count" == 0 ]] || return 4
        [[ "$count" -le 1 ]] || { log_error 'Duplicate minisign_pubkey in tool recipe'; return 4; }
        _install_gen_yaml_get "$file" minisign_pubkey ''
        return $?
    fi
    command -v jq >/dev/null || return 3
    if ! declare -F _config_read_single_mapping_json >/dev/null; then
        # shellcheck source=SCRIPTDIR/config.sh
        source "$_IG_SCRIPT_DIR/config.sh" || return 3
    fi
    document=$(_config_read_single_mapping_json "$file") || return $?
    jq -er --arg field "$field" '
       reduce ($field | split(".")[]) as $key (.;
           if . == null then null elif type == "object" then .[$key]
           else error("invalid installer signing policy in " + $field) end) |
       if . == null then "" elif type == "string" and (index("\u0000") == null) then .
       else error("invalid installer signing value for " + $field) end
    ' <<< "$document" || return 4
)

# Resolve the installer's minisign public key, first match wins:
#   1. minisign_pubkey in the tool config
#   2. release_contract.minisign_public_key_file (relative to local_path)
#   3. signing.minisign_pubkey in config.yaml
#   4. minisign.pub written by `dsr signing init`
# Prints "<source>\t<key>" (an empty key when none is configured); an
# unreadable or malformed configured key is an error, never a silent skip.
_install_gen_resolve_pubkey() {
    local config_file="$1" local_path="$2"
    local value="" source="" key_file="" key=""

    value=$(_install_gen_signing_setting "$config_file" minisign_pubkey) || return $?
    [[ -n "$value" ]] && source="minisign_pubkey in $(basename "$config_file")"

    if [[ -z "$value" ]]; then
        key_file=$(_install_gen_signing_setting "$config_file" release_contract.minisign_public_key_file) || return $?
        if [[ -n "$key_file" ]]; then
            if [[ -z "$local_path" || "$key_file" == /* || "$key_file" == *..* || ! -f "$local_path/$key_file" ]]; then
                log_error "release_contract.minisign_public_key_file is not a readable file under local_path: $key_file"
                return 4
            fi
            value=$(cat -- "$local_path/$key_file") || return 4
            source="$key_file"
        fi
    fi

    if [[ -z "$source" && ( -e "$_IG_CONFIG_DIR/config.yaml" || -L "$_IG_CONFIG_DIR/config.yaml" ) ]]; then
        [[ -f "$_IG_CONFIG_DIR/config.yaml" ]] || { log_error 'Invalid registry config.yaml'; return 4; }
        value=$(_install_gen_signing_setting "$_IG_CONFIG_DIR/config.yaml" signing.minisign_pubkey) || return $?
        [[ -n "$value" ]] && source="signing.minisign_pubkey in config.yaml"
    fi

    if [[ -z "$source" && ( -e "$_IG_CONFIG_DIR/minisign.pub" || -L "$_IG_CONFIG_DIR/minisign.pub" ) ]]; then
        [[ -f "$_IG_CONFIG_DIR/minisign.pub" ]] || { log_error 'Invalid registry minisign.pub'; return 4; }
        value=$(cat -- "$_IG_CONFIG_DIR/minisign.pub") || return 4
        source="$_IG_CONFIG_DIR/minisign.pub"
    fi

    if [[ -n "$source" ]] && ! key=$(_install_gen_pubkey_line "$value"); then
        log_error "Not a minisign public key ($source)"
        return 4
    fi
    printf '%s\t%s\n' "$source" "$key"
}

# Emit only validated shell literals. Empty lists select the primary; target
# overrides replace the global family rather than extending it. Unlike build
# collection, an installer needs its primary for --version and source receipts.
_install_gen_workspace_cases() {
    local config_file="$1" primary="$2" model platform names name
    [[ "$primary" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ && "$primary" != *..* &&
       "${primary,,}" != *.sha256 ]] || { log_error "Unsafe primary binary_name"; return 4; }
    if ! command -v yq &>/dev/null || ! command -v jq &>/dev/null; then
        if grep -Eq '^[[:space:]]*(workspace_binaries|workspace_binaries_by_target):' "$config_file"; then
            log_error "yq and jq are required to validate workspace executable families"
            return 3
        fi
        printf '        *) printf '\''%%s\\n'\'' '\''%s'\'' ;;\n' "$primary"
        return 0
    fi
    if ! model=$(yq -o=json -I=0 '.' "$config_file" | jq -ces --arg primary "$primary" '
        def names: type == "array" and all(.[];
            type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._+-]*\\z") and
            (contains("..") | not) and (ascii_downcase | endswith(".sha256") | not));
        def effective: if length == 0 then [$primary] else . end;
        def key($platform): if ($platform | startswith("windows/"))
            then ascii_downcase | sub("\\.exe$"; "") + ".exe" else . end;
        def family($platform):
            effective | map(key($platform)) as $keys |
            ($keys | unique | length) == ($keys | length) and
            ($keys | index($primary | key($platform))) != null;
        def override_key($config):
            split("@") as $parts |
            ($parts[0] | test("^[a-z0-9]+/[a-z0-9_]+\\z")) and
            (if ($parts | length) == 1 then true
             elif ($parts | length) == 2 then
               ($parts[1] | test("^[A-Za-z0-9][A-Za-z0-9._-]*\\z")) and
               ($config.target_triples[$parts[0]] | if type == "array" then . else [.] end |
                index($parts[1]) != null)
             else false end);
        if length != 1 or (.[0] | type != "object") then error("invalid repo config") else .[0] end |
        . as $config |
        if (has("workspace_binaries") and (.workspace_binaries | names | not)) or
           (has("workspace_binaries_by_target") and
            (.workspace_binaries_by_target | type != "object" or
                (all(to_entries[]; (.key | override_key($config)) and (.value | names)) | not)))
        then error("invalid workspace executable family") else . end |
        (.workspace_binaries // []) as $base |
        (.workspace_binaries_by_target // {}) as $overrides |
        if ($base | family("linux/amd64") and family("windows/amd64")) and
           all($overrides | to_entries[]; .key as $platform | .value | family($platform))
        then {default:($base | effective), overrides:($overrides | with_entries(.value |= effective))}
        else error("workspace family duplicates a binary or omits the configured primary") end
    '); then
        log_error "Invalid workspace executable family: every nonempty list must contain binary_name; Windows names must also be unique ignoring case and .exe"
        return 4
    fi
    while IFS= read -r platform; do
        names=$(jq -r --arg platform "$platform" '.overrides[$platform][]' <<< "$model") || return 4
        printf '        %s) printf '\''%%s\\n'\''' "$platform"
        while IFS= read -r name; do printf ' '\''%s'\''' "$name"; done <<< "$names"
        printf ' ;;\n'
    done < <(jq -r '.overrides | keys[]' <<< "$model")
    if jq -e '.overrides | length > 0' <<< "$model" >/dev/null; then
        printf '%s\n' '        *@*) _workspace_binary_names "${1%@*}" ;;'
    fi
    names=$(jq -r '.default[]' <<< "$model") || return 4
    printf '        *) printf '\''%%s\\n'\'''
    while IFS= read -r name; do printf ' '\''%s'\''' "$name"; done <<< "$names"
    printf ' ;;\n'
}

# A raw, explicitly named Bash command carries no native ABI. Only the
# configured singleton for each Unix platform can own this representation.
_install_gen_portable_bash_cases() {
    local config_file="$1" language="$2" strict="$3" binary="$4" platforms rows
    [[ "$language" == bash && "$strict" == false ]] || return 0
    command -v yq >/dev/null && command -v jq >/dev/null || return 0
    platforms=$(dsr_platform_list) || return 4
    rows=$(yq -o=json -I=0 '.' "$config_file" | jq -ers --arg primary "$binary" --arg platforms "$platforms" '
        if length == 1 and (.[0] | type == "object") then .[0] else error("invalid Bash recipe") end |
        . as $doc | ($platforms | split("\n")) as $supported |
        if .artifact_naming != "${binary}" or .archive_format == null then "" else
            (.targets // $supported) as $targets |
            if ($targets | type != "array" or length == 0 or
                (all(.[]; . as $p | $supported | index($p) != null) | not))
            then error("invalid portable Bash release targets") else
                [$targets[] as $p | ($p | split("/")[0]) as $os |
                 select($os != "windows") |
                 (if ($doc.archive_format | type) == "object" then $doc.archive_format[$os]
                  else $doc.archive_format end) as $format |
                 select($format == "binary" or $format == "none") |
                 select($doc.target_triples[$p] == null and ($os != "linux" or $doc.linux_libc_fallback == null)) |
                 ($doc.workspace_binaries_by_target[$p] // $doc.workspace_binaries // []) as $family |
                 select($family == [] or $family == [$primary]) | $p] as $portable |
                if ($portable | length) == 0 then "" else
                    [$supported[] as $p |
                     if ($targets | index($p)) == null then "        " + $p + ") return 4 ;;"
                     elif ($portable | index($p)) != null then "        " + $p + ") return 0 ;;"
                     else empty end] | join("\n")
                end
            end
        end') || return 4
    printf '%s\n' "$rows"
}

# A native Go build's global environment is followed by its platform environment.
# Only an exact CGO_ENABLED=0 enables a generic, libc-independent installer.
# An inline environment override or shared build mode makes that inference
# ambiguous; explicit triples and strict asset inventories retain their ABI.
# act workflows own their environment independently of these native settings.
_install_gen_libc_independent_go_cases() {
    local config_file="$1" language="$2" strict_contract="$3" platforms platform
    [[ "$language" == go && "$strict_contract" == false ]] || return 0
    # The scalar-only generator cannot safely infer nested environment policy.
    command -v yq >/dev/null && command -v jq >/dev/null || return 0
    if ! platforms=$(yq -o=json -I=0 '.' "$config_file" | jq -crs '
        if length != 1 or (.[0] | type != "object") then error("invalid repo config") else .[0] end |
        . as $config |
        select((.env // {} | type) == "object" and
               (.cross_compile // {} | type) == "object" and
               (.act_job_map // {} | type) == "object") |
        ["linux/amd64", "linux/arm64", "linux/386", "linux/armv7"][] as $platform |
        ($config.act_job_map[$platform] // "") as $act_job |
        select($act_job == "" or $act_job == "null") |
        ($config.cross_compile[$platform] // {}) as $target |
        select(($target | type) == "object" and ($target.env // {} | type) == "object") |
        (($config.env // {}) + ($target.env // {})) as $env |
        ($target.build_cmd // $config.build_cmd // "") as $command |
        ($env.GOFLAGS // "") as $flags |
        select(($env.CGO_ENABLED == "0" or $env.CGO_ENABLED == 0) and
               ($config.target_triples // {} | has($platform) | not) and
               ($command | type) == "string" and ($flags | type) == "string") |
        select(($command | test("CGO_ENABLED|GOFLAGS|-linkshared|-buildmode") | not) and
               ($flags | test("-linkshared|-buildmode") | not)) |
        $platform
    '); then
        log_error "Cannot resolve the Go installer's effective CGO configuration"
        return 4
    fi
    while IFS= read -r platform; do
        [[ -n "$platform" ]] || continue
        printf '        %s) return 0 ;;\n' "$platform"
    done <<< "$platforms"
}

# Only native Rust builds expand a platform into independently compiled
# variants. Read the selected repository file, not a global same-named entry.
# act_get_job_for_target uses this exact platform key: absent/null/empty and
# the literal string "null" select native; a named job selects the workflow.
_install_gen_native_variant_cases() {
    local config_file="$1" language="$2" strict_contract="$3" platforms platform
    [[ "$language" == rust && "$strict_contract" == false ]] || return 0
    command -v yq >/dev/null && command -v jq >/dev/null || return 0
    if ! platforms=$(yq -o=json -I=0 '.' "$config_file" | jq -crs '
        if length != 1 or (.[0] | type != "object") then error("invalid repo config") else .[0] end |
        . as $config |
        if .act_job_map != null and (.act_job_map | type) != "object"
        then error("act_job_map must be a platform mapping") else . end |
        (.target_triples // {} | to_entries[]) |
        select((.value | type) == "array" and (.value | length) > 1) |
        .key as $platform | $config.act_job_map[$platform] as $job |
        if $job == null or $job == "" or $job == "null" then $platform
        elif ($job | type) == "string" and ($job | test("[\u0000-\u001f\u007f]") | not) then empty
        else error("invalid workflow job selector for " + $platform) end
    '); then
        log_error "Cannot resolve native variant naming from the workflow routing configuration"
        return 4
    fi
    while IFS= read -r platform; do
        [[ -n "$platform" ]] || continue
        [[ "$platform" =~ ^[a-z0-9]+/[a-z0-9_]+$ ]] || return 4
        printf '        %s) return 0 ;;\n' "$platform"
    done <<< "$platforms"
}

# The build contract accepts one archive format for every OS or an OS map.
# Resolve that shape before embedding shell literals. `binary` describes raw
# release bytes: Unix asset names have no extension, Windows names use .exe.
_install_gen_archive_formats() {
    local config_file="$1" config_json formats
    if ! command -v yq >/dev/null || ! command -v jq >/dev/null; then
        if grep -Eq 'archive_format' "$config_file"; then
            log_error "yq and jq are required to validate configured archive formats"
            return 3
        fi
        printf 'tar.gz\ttar.gz\tzip\ttar.gz\n'
        return 0
    fi
    config_json=$(yq -o=json -I=0 '.' "$config_file" 2>/dev/null) || {
        log_error "Unable to parse archive formats in $config_file"
        return 4
    }
    if ! formats=$(jq -ers '
        def format:
            type == "string" and IN("", "tar.gz", "tgz", "tar.xz", "zip", "tar", "binary", "none", "exe");
        def selected($os):
            (if type == "object" then .[$os] else . end) |
            if . == null or . == "" then
                if $os == "windows" then "zip" else "tar.gz" end
            elif . == "binary" then
                if $os == "windows" then "exe" else "none" end
            else . end;
        if length == 1 and (.[0] | type == "object") then .[0].archive_format
        else error("expected one repository configuration") end |
        if . == null or format or
           (type == "object" and all(to_entries[];
                (.key | IN("linux", "darwin", "windows", "freebsd")) and (.value == null or (.value | format))))
        then [selected("linux"), selected("darwin"), selected("windows"), selected("freebsd")] | @tsv
        else error("archive_format must be a supported format or OS mapping") end
    ' <<< "$config_json"); then
        log_error "Invalid archive_format in $config_file"
        return 4
    fi
    printf '%s\n' "$formats"
}

# Resolve the exact file selected by the generator, rather than a same-named
# registry entry. A strict installer carries a closed compiler-target table;
# unconfigured singleton targets use the same standard naming defaults as the
# native backend. An ambient build-target override must be declared explicitly
# in target_triples so the installer cannot guess a different ABI.
_install_gen_contract_model() (
    local config_file="$1" config_tool config_dir contract rows document row
    local platform triple name format selected_env model='[]'
    if ! command -v yq >/dev/null || ! command -v jq >/dev/null; then
        if grep -Eq "(^|[[:space:]{,])['\"]?release_contract['\"]?[[:space:]]*:" "$config_file"; then
            log_error "yq and jq are required to validate exact release assets"
            return 3
        fi
        printf 'null\n'
        return 0
    fi
    config_tool="${config_file##*/}"
    config_tool="${config_tool%.yaml}"
    config_dir=$(cd "$(dirname "$config_file")/.." && pwd) || return 3
    local DSR_CONFIG_DIR="$config_dir" DSR_REPOS_FILE=''
    if ! declare -F config_get_release_contract_targets_json >/dev/null; then
        # shellcheck source=SCRIPTDIR/config.sh
        source "$_IG_SCRIPT_DIR/config.sh" || return 3
    fi
    export DSR_REPOS_FILE=''
    contract=$(config_get_release_contract_json "$config_tool") || return $?
    if [[ "$contract" == null ]]; then
        printf 'null\n'
        return 0
    fi
    config_validate_release_contract "$config_tool" || return 4
    rows=$(config_get_release_contract_targets_json "$config_tool") || return 4
    document=$(yq -o=json -I=0 '.' "$config_file") || return 4
    if ! declare -F _an_default_target_triple >/dev/null; then
        # shellcheck source=SCRIPTDIR/artifact_naming.sh
        source "$_IG_SCRIPT_DIR/artifact_naming.sh" || return 3
    fi
    while IFS= read -r row; do
        platform=$(jq -er '.platform' <<< "$row") || return 4
        triple=$(jq -er '.target_triple | strings' <<< "$row") || return 4
        if [[ -z "$triple" ]]; then
            dsr_platform_is_supported "$platform" || {
                log_error "Unsupported strict installer platform $platform"
                return 4
            }
            triple=$(_an_default_target_triple "${platform%/*}" "${platform#*/}") || return 4
        fi
        # Native matrix workers already reject fixed conflicting targets. Do
        # the same for installers, including singleton defaults: a configured
        # compiler override is never permission to select another asset.
        if ! selected_env=$(jq -ce --arg platform "$platform" --arg triple "$triple" '
            if .language == "rust" then
                [.env.CARGO_BUILD_TARGET, .cross_compile[$platform].env.CARGO_BUILD_TARGET] |
                all(.[]; . == null or . == "" or . == $triple)
            else true end
        ' <<< "$document") || [[ "$selected_env" != true ]]; then
            log_error "Strict installer target $platform ($triple) conflicts with CARGO_BUILD_TARGET; declare matching target_triples and remove conflicting overrides"
            return 4
        fi
        name=$(jq -er --arg key "$(jq -r '.key' <<< "$row")" '.exact_primary_assets[$key]' <<< "$contract") || return 4
        # Match strict native packaging, whose exact basename owns the format.
        case "$name" in
            *.tar.gz|*.tgz) format=tar.gz ;;
            *.tar.xz) format=tar.xz ;;
            *.zip) format=zip ;;
            *) format=none ;;
        esac
        if [[ "$format" != none ]] && ! jq -e --arg os "${platform%/*}" --arg required "$format" '
            (if .archive_format == null then ""
             elif (.archive_format | type) == "object" then .archive_format[$os] // ""
             else .archive_format end) |
            if . == "tgz" then "tar.gz" else . end |
            . == "" or . == $required
        ' <<< "$document" >/dev/null; then
            log_error "Configured archive format conflicts with exact strict asset $name"
            return 4
        fi
        if [[ "$format" == none ]] && ! jq -e --arg platform "$platform" --arg triple "$triple" '
            (.workspace_binaries_by_target[$platform + "@" + $triple] // .workspace_binaries_by_target[$platform] // .workspace_binaries // []) | length <= 1
        ' <<< "$document" >/dev/null; then
            log_error "Raw strict asset $name cannot install multiple workspace executables"
            return 4
        fi
        model=$(jq -c --argjson row "$row" --arg triple "$triple" --arg name "$name" --arg format "$format" '
            . + [($row + {target_triple:$triple, name:$name, format:$format})]
        ' <<< "$model") || return 4
    done < <(jq -c '.[]' <<< "$rows")
    printf '%s\n' "$model"
)

# Generate install.sh for a single tool
install_gen_create() {
    local tool_name="${1:-}"

    if ! _install_gen_name "$tool_name"; then
        log_error 'Invalid installer tool identifier'
        log_info 'Usage: install_gen_create <tool> [--config-dir DIR] [--dry-run]'
        return 4
    fi
    local selected_root='' output_mode=publish
    shift
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --config-dir)
                [[ -z "$selected_root" && $# -ge 2 && -d "$2" && "$2" != *[[:cntrl:]]* ]] || return 4
                selected_root=$(CDPATH='' cd -- "$2" && pwd -P) || return 4
                shift 2 ;;
            --dry-run) output_mode=preview; shift ;;
            *) return 4 ;;
        esac
    done
    local _IG_CONFIG_DIR="${selected_root:-$_IG_CONFIG_DIR}"
    local _IG_REPOS_D="$_IG_CONFIG_DIR/repos.d"

    # Load config
    local config_file
    config_file=$(_install_gen_load_config "$tool_name" "$selected_root") || return $?
    log_info "Loading config from: $config_file"

    # Extract values
    local repo binary_name language workflow_path local_path
    local archive_linux archive_darwin archive_windows archive_freebsd archive_formats
    local artifact_naming linux_libc_fallback=none workspace_binary_cases portable_bash_cases libc_independent_go_cases native_variant_cases
    local contract_model strict_release_contract=false contract_asset_cases=''
    local source_subdir source_entry source_package source_engine toolchain_engine field value output_observation
    local cargo_selection source_cargo_features source_cargo_no_default_features go_tags source_go_tags
    local go_packages source_go_packages='' go_ldflags source_go_ldflags

    local identities
    identities=$(_install_gen_identities "$config_file" "$tool_name") || return $?
    IFS=$'\t' read -r tool_name repo binary_name <<< "$identities" || return 4
    output_observation=$(_install_gen_output inspect "$_IG_OUTPUT_DIR" "$tool_name") || return $?
    language=$(_install_gen_yaml_get "$config_file" "language" "go")
    cargo_selection=$(_install_gen_cargo_selection "$config_file" "$language") || return $?
    go_tags=$(_install_gen_go_tags "$config_file" "$language") || return $?
    go_ldflags=$(_install_gen_go_ldflags "$config_file" "$language") || return $?
    source_go_ldflags=$(printf '%s' "$go_ldflags" | base64 | tr -d '\r\n') || return 4
    go_packages=$(_install_gen_go_packages "$config_file" "$tool_name" "$language") || return $?
    if [[ "$go_packages" != null ]]; then
        source_go_packages=$(jq -er '@base64' <<< "$go_packages") || return 4
    fi
    if command -v jq >/dev/null 2>&1; then
        source_cargo_features=$(jq -r '.features[] | @sh' <<< "$cargo_selection") || return 4
        source_cargo_no_default_features=$(jq -r '.no_default_features' <<< "$cargo_selection") || return 4
        source_go_tags=$(jq -r '.[] | @sh' <<< "$go_tags") || return 4
    else
        source_cargo_features=''; source_cargo_no_default_features=false; source_go_tags=''
    fi
    workflow_path=$(_install_gen_yaml_get "$config_file" "workflow" ".github/workflows/release.yml")
    local_path=$(_install_gen_yaml_get "$config_file" "local_path" "")
    workspace_binary_cases=$(_install_gen_workspace_cases "$config_file" "$binary_name") || return $?
    contract_model=$(_install_gen_contract_model "$config_file") || return $?
    [[ "$contract_model" == null ]] || strict_release_contract=true

    # Embed the source engine as code, but source-selection fields as validated
    # literals. Failure must precede creation or replacement of any installer.
    [[ -f "$_IG_SCRIPT_DIR/install_source.sh" && ! -L "$_IG_SCRIPT_DIR/install_source.sh" ]] || return 3
    # shellcheck source=SCRIPTDIR/install_source.sh
    source "$_IG_SCRIPT_DIR/install_source.sh" || return 3
    source_engine=$(cat "$_IG_SCRIPT_DIR/install_source.sh") || return 3
    [[ -f "$_IG_SCRIPT_DIR/toolchain_detect.sh" && ! -L "$_IG_SCRIPT_DIR/toolchain_detect.sh" ]] || return 3
    toolchain_engine=$(cat "$_IG_SCRIPT_DIR/toolchain_detect.sh") || return 3
    source_engine="$toolchain_engine"$'\n'"$source_engine"
    [[ -n "$source_engine" && "$language" =~ ^[a-zA-Z][a-zA-Z0-9_-]*$ ]] || return 4
    for field in source_subdir source_entry source_package; do
        value=$(_install_gen_yaml_get "$config_file" "$field" "") || return 4
        case "$value" in
            \"*\") value="${value#\"}"; value="${value%\"}" ;;
            \'*\') value="${value#\'}"; value="${value%\'}" ;;
        esac
        printf -v "$field" '%s' "$value"
    done
    source_subdir="${source_subdir:-.}"
    _isb_relative_path "$source_subdir" || return 4
    [[ -z "$source_entry" ]] || _isb_relative_path "$source_entry" || return 4
    [[ -z "$source_package" ]] || _isb_name "$source_package" || return 4
    [[ "$language" != rust || -z "$source_entry" ]] || return 4
    [[ "$language" == rust || -z "$source_package" ]] || return 4

    archive_formats=$(_install_gen_archive_formats "$config_file") || return $?
    IFS=$'\t' read -r archive_linux archive_darwin archive_windows archive_freebsd <<< "$archive_formats"

    artifact_naming=$(_install_gen_yaml_get "$config_file" "artifact_naming" "")
    # Strip surrounding quotes if present
    artifact_naming="${artifact_naming#\"}"
    artifact_naming="${artifact_naming%\"}"
    artifact_naming="${artifact_naming#\'}"
    artifact_naming="${artifact_naming%\'}"

    # If no explicit artifact_naming, try to derive from workflow
    if [[ -z "$artifact_naming" && -n "$local_path" && -n "$workflow_path" ]]; then
        if ! declare -F artifact_naming_parse_workflow &>/dev/null; then
            if [[ -f "$_IG_SCRIPT_DIR/artifact_naming.sh" ]]; then
                # shellcheck source=SCRIPTDIR/artifact_naming.sh
                source "$_IG_SCRIPT_DIR/artifact_naming.sh" 2>/dev/null || true
            fi
        fi

        local workflow_file="$local_path/$workflow_path"
        if [[ -f "$workflow_file" ]] && declare -F artifact_naming_parse_workflow &>/dev/null; then
            local patterns_json
            patterns_json=$(artifact_naming_parse_workflow "$workflow_file" 2>/dev/null || echo "[]")
            if declare -F _an_choose_workflow_pattern &>/dev/null; then
                artifact_naming=$(_an_choose_workflow_pattern "$patterns_json")
            fi
        fi
    fi

    # Fallback: GoReleaser config if workflow doesn't yield a pattern
    if [[ -z "$artifact_naming" && -n "$local_path" && -f "$_IG_SCRIPT_DIR/artifact_naming.sh" ]]; then
        if ! declare -F artifact_naming_parse_goreleaser &>/dev/null; then
            # shellcheck source=SCRIPTDIR/artifact_naming.sh
            source "$_IG_SCRIPT_DIR/artifact_naming.sh" 2>/dev/null || true
        fi

        local goreleaser_file=""
        for candidate in ".goreleaser.yml" ".goreleaser.yaml" "goreleaser.yml" "goreleaser.yaml"; do
            if [[ -f "$local_path/$candidate" ]]; then
                goreleaser_file="$local_path/$candidate"
                break
            fi
        done
        if [[ -n "$goreleaser_file" ]] && declare -F artifact_naming_parse_goreleaser &>/dev/null; then
            artifact_naming=$(artifact_naming_parse_goreleaser "$goreleaser_file" 2>/dev/null || echo "")
        fi
    fi

    if [[ -z "$artifact_naming" ]]; then
        artifact_naming='${name}-${version}-${os}-${arch}'
    fi
    # This value is embedded in a shell single-quoted literal. Reject a quote
    # rather than letting configuration create executable installer code.
    if [[ "$artifact_naming" == *\'* || "$artifact_naming" == *[[:cntrl:]]* ]]; then
        log_error "Unsafe artifact_naming template"
        return 4
    fi

    # Target triple + arch alias overrides (optional)
    local target_triple_cases=""
    local arch_alias_cases=""
    local platform triple arch alias
    if command -v yq &>/dev/null; then
        if ! declare -F config_validate_target_triples &>/dev/null; then
            # shellcheck source=SCRIPTDIR/config.sh
            source "$_IG_SCRIPT_DIR/config.sh" || return 3
        fi
        # The generator may prefer a repository-local config. Validate that
        # exact file, not a same-named tool in the user's global registry.
        local target_config_dir config_tool="${config_file##*/}"
        config_tool="${config_tool%.yaml}"
        target_config_dir=$(cd "$(dirname "$config_file")/.." && pwd) || return 3
        DSR_CONFIG_DIR="$target_config_dir" DSR_REPOS_FILE='' \
            config_validate_target_triples "$config_tool" || return 4
        linux_libc_fallback=$(DSR_CONFIG_DIR="$target_config_dir" DSR_REPOS_FILE='' \
            config_get_linux_libc_fallback "$config_tool") || return 4
        # A platform lists one triple or several variants, primary first
        # (bd-cdcz); the installer picks among them at run time. Both sides
        # become installer code, so only plain names are admitted.
        local triples_tsv
        if ! triples_tsv=$(yq -r '.target_triples // {} | to_entries[] |
                [.key, ((.value | select(tag == "!!seq") | join(" ")) // .value)] | @tsv' \
                "$config_file" 2>/dev/null); then
            log_error "Invalid target_triples in $config_file"
            return 4
        fi
        while IFS=$'\t' read -r platform triple; do
            [[ -z "$platform" || -z "$triple" || "$platform" == "null" || "$triple" == "null" ]] && continue
            if [[ ! "$platform" =~ ^[a-z0-9]+/[a-z0-9_]+$ ||
                  ! "$triple" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*( [A-Za-z0-9][A-Za-z0-9._-]*)*$ ]]; then
                log_error "Invalid target_triples entry for $platform: $triple"
                return 4
            fi
            # Return: the template's default table below must not also print.
            target_triple_cases+=$'        '"$platform"$') echo "'"$triple"'"; return 0 ;;'$'\n'
        done <<< "$triples_tsv"

        while IFS=$'\t' read -r arch alias; do
            [[ -z "$arch" || -z "$alias" || "$arch" == "null" || "$alias" == "null" ]] && continue
            if [[ ! "$arch" =~ ^[a-z0-9_]+$ || ! "$alias" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
                log_error "Invalid arch_aliases entry: $arch: $alias"
                return 4
            fi
            arch_alias_cases+=$'        '"$arch"$') echo "'"$alias"'"; return 0 ;;'$'\n'
        done < <(yq -r '.arch_aliases // {} | to_entries[] | [.key, .value] | @tsv' "$config_file" 2>/dev/null)
    elif grep -Eq '^[[:space:]]*(target_triples|linux_libc_fallback):' "$config_file"; then
        log_error "yq is required to validate target triples and libc fallback policy"
        return 3
    fi

    if $strict_release_contract; then
        # These values passed closed contract/name validation. Emit only plain
        # case labels and quoted literals; no policy text becomes shell code.
        local contract_platform contract_triple contract_name contract_format contract_case
        target_triple_cases=''
        while IFS= read -r contract_platform; do
            contract_triple=$(jq -r --arg platform "$contract_platform" '
                [.[] | select(.platform == $platform) | .target_triple] | join(" ")
            ' <<< "$contract_model") || return 4
            target_triple_cases+=$'        '"$contract_platform"$') echo "'"$contract_triple"'"; return 0 ;;'$'\n'
        done < <(jq -r 'map(.platform) | unique[]' <<< "$contract_model")
        while IFS=$'\t' read -r contract_platform contract_triple contract_name contract_format; do
            printf -v contract_case '        %s@%s) printf '\''%%s\\t%%s\\n'\'' '\''%s'\'' '\''%s'\''; return 0 ;;\n' \
                "$contract_platform" "$contract_triple" "$contract_name" "$contract_format"
            contract_asset_cases+="$contract_case"
        done < <(jq -r '.[] | [.platform,.target_triple,.name,.format] | @tsv' <<< "$contract_model")
    fi

    portable_bash_cases=$(_install_gen_portable_bash_cases "$config_file" "$language" "$strict_release_contract" "$binary_name") || return $?
    libc_independent_go_cases=$(_install_gen_libc_independent_go_cases \
        "$config_file" "$language" "$strict_release_contract") || return $?
    native_variant_cases=$(_install_gen_native_variant_cases \
        "$config_file" "$language" "$strict_release_contract") || return $?

    # The minisign public key the installer verifies against. Releases signed
    # by dsr ship .minisig files; an installer generated without the key
    # would skip that verification without saying so.
    local minisign_pubkey="" minisign_pubkey_source=""
    minisign_pubkey=$(_install_gen_resolve_pubkey "$config_file" "$local_path") || return $?
    minisign_pubkey_source="${minisign_pubkey%%$'\t'*}"
    minisign_pubkey="${minisign_pubkey#*$'\t'}"
    if [[ -n "$minisign_pubkey" ]]; then
        log_info "Installer verifies minisign signatures with the key from $minisign_pubkey_source"
    else
        log_warn "No minisign public key for $tool_name: its installer will not verify signatures"
        log_info "Run 'dsr signing init', or set minisign_pubkey in repos.d/${tool_name}.yaml"
    fi

    # Get skill content (prefer full skill directory, then fall back to SKILL.md only)
    local skill_root=""
    local skill_file=""
    local skill_dir_candidates=(
        "./.claude/skills/${tool_name}"
        "./config/skills/${tool_name}"
    )
    local skill_file_candidates=(
        "./SKILL.md"
        "./config/skills/${tool_name}/SKILL.md"
    )
    if [[ -n "$selected_root" ]]; then
        skill_dir_candidates=("$selected_root/skills/$tool_name")
        skill_file_candidates=()
    fi
    if [[ -n "$local_path" ]]; then
        skill_dir_candidates=(
            "$local_path/.claude/skills/${tool_name}"
            "${skill_dir_candidates[@]}"
        )
        skill_file_candidates=(
            "$local_path/SKILL.md"
            "${skill_file_candidates[@]}"
        )
    fi

    local skill_candidate=""
    for skill_candidate in "${skill_dir_candidates[@]}"; do
        if [[ -f "$skill_candidate/SKILL.md" ]]; then
            skill_root="$skill_candidate"
            log_info "  Skill: $skill_candidate"
            break
        fi
    done
    if [[ -z "$skill_root" ]]; then
        for skill_candidate in "${skill_file_candidates[@]}"; do
            if [[ -f "$skill_candidate" ]]; then
                skill_file="$skill_candidate"
                log_info "  Skill: $skill_candidate"
                break
            fi
        done
    fi
    if [[ -z "$skill_root" && -z "$skill_file" ]]; then
        log_info "  Skill: (none found, skills will be skipped)"
    fi

    if [[ -z "$repo" ]]; then
        log_error "No repo defined in config"
        return 4
    fi

    log_info "Generating installer for: $tool_name"
    log_info "  Repo: $repo"
    log_info "  Binary: $binary_name"
    log_info "  Language: $language"

    # Render completely before any destination directory or file is created.
    local output_file
    local template
    template=$(_install_gen_template \
        "$tool_name" \
        "$repo" \
        "$binary_name" \
        "$archive_linux" \
        "$archive_darwin" \
        "$archive_windows" \
        "$artifact_naming" \
        "$language") || return $?

    # --help prints the script's header comment; embed it so it also works
    # when the script is piped into bash. Substituted first, so the help
    # text's own placeholders are filled in below.
    local help_text
    help_text=$(awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' <<< "$template") || return 1
    template="${template//__HELP_TEXT__/"$help_text"}"

    # Replace placeholders
    template="${template//__SOURCE_GO_PACKAGES_B64__/"$source_go_packages"}"
    template="${template//__SOURCE_GO_LDFLAGS_B64__/"$source_go_ldflags"}"
    template="${template//__TOOL_NAME__/$tool_name}"
    template="${template//__REPO__/$repo}"
    template="${template//__BINARY_NAME__/$binary_name}"
    template="${template//__ARCHIVE_FORMAT_LINUX__/$archive_linux}"
    template="${template//__ARCHIVE_FORMAT_DARWIN__/$archive_darwin}"
    template="${template//__ARCHIVE_FORMAT_WINDOWS__/$archive_windows}"
    template="${template//__ARCHIVE_FORMAT_FREEBSD__/$archive_freebsd}"
    template="${template//__SUPPORTED_PLATFORM_PATTERN__/$(dsr_platform_pattern)}"
    template="${template//__ARTIFACT_NAMING__/$artifact_naming}"
    template="${template//__LINUX_LIBC_FALLBACK__/$linux_libc_fallback}"
    template="${template//__STRICT_RELEASE_CONTRACT__/$strict_release_contract}"
    template="${template//__CONTRACT_ASSET_CASES__/"$contract_asset_cases"}"
    template="${template//__MINISIGN_PUBKEY__/$minisign_pubkey}"
    template="${template//__TARGET_TRIPLE_CASES__/$target_triple_cases}"
    template="${template//__PORTABLE_BASH_CASES__/"$portable_bash_cases"}"
    template="${template//__LIBC_INDEPENDENT_GO_CASES__/"$libc_independent_go_cases"}"
    template="${template//__NATIVE_VARIANT_CASES__/"$native_variant_cases"}"
    template="${template//__ARCH_ALIAS_CASES__/$arch_alias_cases}"
    template="${template//__WORKSPACE_BINARY_CASES__/"$workspace_binary_cases"}"
    template="${template//__SOURCE_LANGUAGE__/"$language"}"
    template="${template//__SOURCE_SUBDIR__/"$source_subdir"}"
    template="${template//__SOURCE_ENTRY__/"$source_entry"}"
    template="${template//__SOURCE_PACKAGE__/"$source_package"}"
    # Quoted replacement is essential: Bash 5.2's patsub_replacement otherwise
    # treats every ampersand in the engine as the matched placeholder text.
    template="${template//__SOURCE_BUILD_ENGINE__/"$source_engine"}"

    # Handle skill content - archive the full skill tree when available
    if [[ -n "$skill_root" || -n "$skill_file" ]]; then
        local skill_archive_b64=""
        local archive_root=""
        local archive_member=.
        local -a tar_options=()

        if [[ -n "$skill_root" ]]; then
            archive_root="$skill_root"
        else
            archive_root="${skill_file%/*}"
            archive_member=./SKILL.md
            # The single-file fallback historically copied the file's contents.
            tar_options+=(-h)
        fi

        if [[ -n "$archive_root" ]]; then
            skill_archive_b64=$(COPYFILE_DISABLE=1 tar ${tar_options[@]+"${tar_options[@]}"} -czf - -C "$archive_root" "$archive_member" | base64 | tr -d '\n') || return 1
            [[ -n "$skill_archive_b64" ]] || return 1
        fi
        if [[ -n "$skill_archive_b64" ]]; then
            template="${template//__SKILL_ARCHIVE_B64__/$skill_archive_b64}"
        fi
    fi

    # Substitute the applicable language's literals last. A legal tag or Cargo
    # feature can look like the other language's template marker; clear that
    # inapplicable placeholder before inserting data that must stay literal.
    template="${template//__SOURCE_CARGO_NO_DEFAULT_FEATURES__/"$source_cargo_no_default_features"}"
    if [[ "$language" == go ]]; then
        template="${template//__SOURCE_CARGO_FEATURES__/"$source_cargo_features"}"
        template="${template//__SOURCE_GO_TAGS__/"$source_go_tags"}"
    else
        template="${template//__SOURCE_GO_TAGS__/"$source_go_tags"}"
        template="${template//__SOURCE_CARGO_FEATURES__/"$source_cargo_features"}"
    fi
    output_file=$(printf '%s\n' "$template" | _install_gen_output "$output_mode" \
        "$_IG_OUTPUT_DIR" "$tool_name" "$output_observation") || return $?
    if [[ "$output_mode" == preview ]]; then
        log_info "[dry-run] Validated installer for $output_file"
        printf '%s\n' "$output_file"
        return 0
    fi

    log_ok "Generated: $output_file"

    # Validate with ShellCheck if available
    if command -v shellcheck &>/dev/null; then
        # Findings go to stdout, which must carry only the installer path.
        if shellcheck -S warning "$output_file" >/dev/null 2>&1; then
            log_ok "ShellCheck validation passed"
        else
            log_warn "ShellCheck found issues (run: shellcheck $output_file)"
        fi
    fi

    echo "$output_file"
}

# Build a Windows policy from the same selected recipe and naming functions as
# release publication. The runtime receives JSON data, never interpolated code.
_install_gen_windows_policy() (
    local config_file="$1" requested="$2" identities tool repo binary config_dir config_tool
    local document targets platform triple format archive_formats local_path key contract_model
    local names dll_map dlls row plan name source_policy cargo_selection go_tags go_packages go_ldflags policy='{}' version_marker='0.0.0-DSRINSTALLERVERSION'
    command -v yq >/dev/null && command -v jq >/dev/null || {
        log_error 'yq and jq are required to generate a PowerShell installer'; return 3;
    }
    identities=$(_install_gen_identities "$config_file" "$requested") || return $?
    IFS=$'\t' read -r tool repo binary <<< "$identities" || return 4
    _install_gen_workspace_cases "$config_file" "$binary" >/dev/null || return $?
    config_dir=$(cd "$(dirname "$config_file")/.." && pwd -P) || return 4
    config_tool="${config_file##*/}"; config_tool="${config_tool%.yaml}"
    local DSR_CONFIG_DIR="$config_dir" DSR_REPOS_FILE=''
    # shellcheck source=SCRIPTDIR/config.sh
    source "$_IG_SCRIPT_DIR/config.sh" || return 3
    # shellcheck source=SCRIPTDIR/artifact_naming.sh
    source "$_IG_SCRIPT_DIR/artifact_naming.sh" || return 3
    export DSR_REPOS_FILE=''
    document=$(_config_read_single_mapping_json "$config_file") || return 4
    cargo_selection=$(_install_gen_cargo_selection "$config_file" "$(jq -r '.language // ""' <<< "$document")") || return $?
    go_tags=$(_install_gen_go_tags "$config_file" "$(jq -r '.language // ""' <<< "$document")") || return $?
    go_ldflags=$(_install_gen_go_ldflags "$config_file" "$(jq -r '.language // ""' <<< "$document")") || return $?
    go_packages=$(_install_gen_go_packages "$config_file" "$tool" "$(jq -r '.language // ""' <<< "$document")") || return $?
    source_policy=$(jq -c --argjson cargo "$cargo_selection" --argjson go_tags "$go_tags" \
        --argjson go_ldflags "$go_ldflags" --argjson go_packages "$go_packages" '
        def source_path:
            type == "string" and length > 0 and length <= 1024 and
            (. == "." or (split("/") | length <= 64 and all(.[];
                length > 0 and length <= 240 and . != "." and . != ".." and
                (ascii_downcase != ".git") and (endswith(".") | not) and (endswith(" ") | not) and
                (test("[[:cntrl:]\\\\:<>\"|?*]") | not) and
                (test("(?i)^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\\.|$)") | not))));
        if .language == "go" or .language == "bun" or .language == "typescript" then
            {language:.language, subdir:(.source_subdir // "."), entry:(.source_entry // "")} as $source |
            if ($source.subdir | source_path) and ($source.entry | type == "string" and (. == "" or source_path)) and
                ((.source_package // "") == "")
            then $source + (if .language == "go" then {go_tags:$go_tags} +
                (if ($go_ldflags | length) > 0 then {go_ldflags:$go_ldflags} else {} end) else {} end) +
                (if $go_packages == null then {} else {go_packages:$go_packages} end)
            else error("invalid Windows Go/Bun source selection") end
        elif .language == "rust" then
            {language:"rust", subdir:(.source_subdir // "."), package:(.source_package // "")} as $source |
            if ($source.subdir | source_path) and
                ($source.package | type == "string" and (. == "" or
                    (test("^[A-Za-z0-9][A-Za-z0-9._+-]{0,127}$") and (contains("..") | not)))) and
                ((.source_entry // "") == "")
            then $source + $cargo else error("invalid Windows Rust source selection") end
        else null end
    ' <<< "$document") || return 4
    targets=$(_config_get_tool_targets_json "$config_tool") || return 4
    dsr_platform_validate_targets_json "$targets" "PowerShell installer targets for $tool" || return 4
    config_validate_target_triples "$config_tool" || return 4
    contract_model=$(_install_gen_contract_model "$config_file") || return $?
    archive_formats=$(_install_gen_archive_formats "$config_file") || return $?
    dll_map=$(jq -ce --argjson targets "$targets" '
        if has("windows_runtime_dlls_by_target") then .windows_runtime_dlls_by_target else {} end |
        if type=="object" and all(to_entries[];
            (.key as $platform | ($targets|index($platform)) != null and ($platform|startswith("windows/"))) and
            (.value | type=="array" and length<=64 and
                all(.[]; type=="string" and length<=200 and test("^[A-Za-z0-9][A-Za-z0-9._+-]*\\.dll$"; "i") and
                    (test("[[:cntrl:]]")|not) and (contains("..")|not) and
                    (test("^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\\.|$)"; "i")|not)) and
                (map(ascii_downcase)|unique|length)==length))
        then . else error("invalid per-target Windows runtime DLL list") end' <<< "$document") || return 4
    local_path=$(jq -r '.local_path // ""' <<< "$document") || return 4
    key=$(_install_gen_resolve_pubkey "$config_file" "$local_path") || return $?
    key="${key#*$'\t'}"
    while IFS= read -r platform; do
        [[ -n "$platform" ]] || continue
        if [[ "$contract_model" != null ]]; then
            row=$(jq -ce --arg platform "$platform" '
                [.[] | select(.platform == $platform)] |
                if length == 1 then .[0] else error("ambiguous Windows contract asset") end
            ' <<< "$contract_model") || return 4
            name=$(jq -er .name <<< "$row") || return 4
            format=$(jq -er .format <<< "$row") || return 4
            triple=$(jq -er .target_triple <<< "$row") || return 4
        else
            format=$(printf '%s\n' "$archive_formats" | cut -f3) || return 4
            triple=$(config_get_target_triples "$config_tool" "$platform") || return 4
            [[ "$triple" != *$'\n'* ]] || {
                log_error "PowerShell installers require one compiler target per Windows platform"; return 4;
            }
            [[ -n "$triple" ]] || triple=$(_an_default_target_triple windows "${platform#*/}") || return 4
            plan=$(artifact_naming_generate_dual_for_tool "$config_tool" "$version_marker" \
                windows "${platform#*/}" "$format" "$local_path" release "$triple") || return 4
            name=$(jq -er .versioned <<< "$plan") || return 4
            # A second real naming invocation disambiguates version tokens
            # from a coincidental literal marker in a configured asset name.
            local alternative alternate_name
            alternative=$(artifact_naming_generate_dual_for_tool "$config_tool" '0.0.0-DSRINSTALLERALTERNATE' \
                windows "${platform#*/}" "$format" "$local_path" release "$triple") || return 4
            alternate_name=$(jq -er .versioned <<< "$alternative") || return 4
            [[ "${name//"$version_marker"/0.0.0-DSRINSTALLERALTERNATE}" == "$alternate_name" ]] || {
                log_error 'Ambiguous version placeholder in Windows asset name'; return 4;
            }
            # shellcheck disable=SC2016 # Runtime JSON token, never evaluated by Bash.
            name="${name//"$version_marker"/'${version}'}"
        fi
        case "$format" in zip|tar.gz|tar.xz) ;; none|exe) format=none ;; *)
            log_error "PowerShell installers support ZIP, tar.gz, tar.xz and raw Windows executables: $platform uses $format"
            return 4 ;;
        esac
        names=$(jq -ce --arg platform "$platform" --arg primary "$binary" --arg triple "$triple" '
            (.workspace_binaries_by_target[$platform + "@" + $triple] // .workspace_binaries_by_target[$platform] // .workspace_binaries // []) |
            if length == 0 then [$primary] else . end |
            map(sub("(?i)\\.exe$"; "") + ".exe") |
            if length <= 64 and all(.[]; test("^[A-Za-z0-9][A-Za-z0-9._+-]*$") and
                (test("(?i)^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\\.|$)") | not) and
                (contains("..") | not) and length <= 200) and
                (map(ascii_downcase) | unique | length) == length
            then . else error("invalid Windows executable family") end
        ' <<< "$document") || return 4
        dlls=$(jq -c --arg platform "$platform" '.[$platform] // []' <<< "$dll_map") || return 4
        if ! jq -en --argjson bins "$names" --argjson dlls "$dlls" '($bins + $dlls | length) <= 64' >/dev/null; then
            log_error "Windows release family exceeds 64 files"; return 4
        fi
        if [[ "$format" == none && ( "$(jq length <<< "$names")" != 1 || "$dlls" != '[]' ) ]]; then
            log_error "A raw Windows asset can install only one executable and no runtime DLLs"; return 4
        fi
        policy=$(jq -c --arg platform "$platform" --arg name "$name" --arg format "$format" \
            --arg triple "$triple" --argjson dlls "$dlls" --slurpfile binaries /dev/fd/3 '
            if ($name | gsub("\\$\\{version\\}"; "1.2.3") |
                test("^[A-Za-z0-9][A-Za-z0-9._+-]{0,239}$") and
                (contains("..") | not) and
                (endswith(".") | not) and
                (test("(?i)^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\\.|$)") | not) and
                (test("(?i)^(cache\\.json|SHA256SUMS(?:\\.txt)?|checksums\\.(?:sha256|txt))$|(?i)-SHA256SUMS\\.txt$") | not))
            then .[$platform]=({name:$name,format:$format,binaries:$binaries[0],target_triple:$triple} +
                (if ($dlls|length)>0 then {runtime_dlls:$dlls} else {} end))
            else error("unsafe Windows release basename") end
        ' 3<<< "$names" <<< "$policy") || return 4
    done < <(jq -r '.[] | select(startswith("windows/"))' <<< "$targets")
    jq -ce --arg tool "$tool" --arg repo "$repo" --arg binary "$binary" --arg key "$key" --argjson source "$source_policy" '
        if length == 0 then error("no Windows targets are configured") else
            {schema_version:1,tool:$tool,repo:$repo,
             binary_name:($binary | sub("(?i)\\.exe$"; "") + ".exe"),
             public_key:$key,platforms:.} +
             (if $source == null then {} else {source:$source} end) end
    ' <<< "$policy" || return 4
)

# Generate one standalone native Windows installer; dry-run validates policy
# and existing output custody without creating any destination or lock.
install_gen_create_powershell() (
    local requested="${1:-}" selected_root='' dry_run=false config_file policy tool observation template encoded source_engine
    _install_gen_name "$requested" || return 4
    shift
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --config-dir)
                [[ $# -ge 2 && -d "$2" && "$2" != *[[:cntrl:]]* ]] || return 4
                selected_root=$(CDPATH='' cd -- "$2" && pwd -P) || return 4
                shift 2 ;;
            --dry-run) dry_run=true; shift ;;
            *) return 4 ;;
        esac
    done
    local _IG_OUTPUT_SHELL=powershell
    local _IG_CONFIG_DIR="${selected_root:-$_IG_CONFIG_DIR}"
    local _IG_REPOS_D="$_IG_CONFIG_DIR/repos.d"
    config_file=$(_install_gen_load_config "$requested" "$selected_root") || return $?
    policy=$(_install_gen_windows_policy "$config_file" "$requested") || return $?
    tool=$(jq -er .tool <<< "$policy") || return 4
    observation=$(_install_gen_output inspect "$_IG_OUTPUT_DIR" "$tool") || return $?
    if $dry_run; then
        printf '%s/%s/install.ps1\n' "${_IG_OUTPUT_DIR%/}" "$tool"
        return 0
    fi
    [[ -f "$_IG_SCRIPT_DIR/install_gen_windows.ps1" && ! -L "$_IG_SCRIPT_DIR/install_gen_windows.ps1" ]] || return 3
    template=$(cat "$_IG_SCRIPT_DIR/install_gen_windows.ps1") || return 3
    [[ "$template" == *'__DSR_WINDOWS_INSTALL_POLICY_B64__'* ]] || return 3
    [[ -f "$_IG_SCRIPT_DIR/install_source_windows.ps1" && ! -L "$_IG_SCRIPT_DIR/install_source_windows.ps1" ]] || return 3
    source_engine=$(cat "$_IG_SCRIPT_DIR/install_source_windows.ps1") || return 3
    [[ -n "$source_engine" && "$template" == *'__DSR_WINDOWS_SOURCE_ENGINE__'* ]] || return 3
    template="${template//__DSR_WINDOWS_SOURCE_ENGINE__/"$source_engine"}"
    encoded=$(printf '%s' "$policy" | base64 | tr -d '\r\n') || return 3
    template="${template//__DSR_WINDOWS_INSTALL_POLICY_B64__/"$encoded"}"
    printf '%s\n' "$template" | _install_gen_output publish "$_IG_OUTPUT_DIR" "$tool" "$observation"
)

install_gen_validate_powershell() (
    local tool="${1:-}" _IG_OUTPUT_SHELL=powershell
    [[ $# == 1 ]] && _install_gen_name "$tool" || return 4
    _install_gen_output validate "$_IG_OUTPUT_DIR" "$tool"
)

# Generate installers for all tools in repos.d
install_gen_all() {
    local config_dirs=("./config/repos.d" "$_IG_REPOS_D")
    local count=0
    local errors=0
    local dir config_file
    local -A discovered=()

    for dir in "${config_dirs[@]}"; do
        if [[ ! -d "$dir" ]]; then
            continue
        fi

        for config_file in "$dir"/*.yaml; do
            [[ -f "$config_file" ]] || continue

            # Skip templates
            local filename
            filename=$(basename "$config_file")
            [[ "$filename" == _* ]] && continue

            local tool_name="${filename%.yaml}"
            _install_gen_name "$tool_name" || { errors=$((errors + 1)); continue; }
            [[ -z "${discovered[$tool_name]:-}" ]] || continue
            discovered[$tool_name]=1
            log_info "Processing: $tool_name"

            if install_gen_create "$tool_name" --config-dir "${dir%/repos.d}" >/dev/null; then
                count=$((count + 1))
            else
                errors=$((errors + 1))
                log_warn "Failed: $tool_name"
            fi
        done
    done

    log_info "Generated $count installer(s)"
    [[ $errors -gt 0 ]] && log_warn "$errors failed"

    return $errors
}

# Validate a generated installer
install_gen_validate() {
    local tool_name="${1:-}"

    if ! _install_gen_name "$tool_name"; then
        log_error 'Invalid installer tool identifier'
        return 4
    fi

    local script="$_IG_OUTPUT_DIR/$tool_name/install.sh"

    if [[ ! -f "$script" ]]; then
        log_error "Installer not found: $script"
        log_info "Generate first with: install_gen_create $tool_name"
        return 4
    fi

    log_info "Validating: $script"

    # Check syntax
    if ! bash -n "$script" 2>/dev/null; then
        log_error "Syntax error in generated script"
        return 6
    fi
    log_ok "Syntax check passed"

    # ShellCheck
    if command -v shellcheck &>/dev/null; then
        if shellcheck -S warning "$script"; then
            log_ok "ShellCheck passed"
        else
            log_error "ShellCheck found issues"
            return 1
        fi
    else
        log_warn "ShellCheck not available - skipping"
    fi

    # Check required elements
    if grep -q "set -uo pipefail" "$script"; then
        log_ok "Has set -uo pipefail"
    else
        log_warn "Missing set -uo pipefail"
    fi

    if grep -q "_log_error\|_log_info" "$script"; then
        log_ok "Has logging functions"
    else
        log_warn "Missing logging functions"
    fi

    if grep -q "sha256sum\|shasum" "$script"; then
        log_ok "Has checksum verification"
    else
        log_warn "Missing checksum verification"
    fi

    log_ok "Validation complete"
    return 0
}

# Export functions
if [[ "${_DSR_CLI_PRIVATE_FUNCTIONS:-}" != true ]]; then  # private inside the dsr CLI (see dsr)
export -f install_gen_create install_gen_all install_gen_validate
export -f install_gen_create_powershell install_gen_validate_powershell
fi
