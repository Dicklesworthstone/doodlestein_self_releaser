#!/usr/bin/env bash
# install.sh - Install cass
#
# Usage:
#   curl -sSfL https://raw.githubusercontent.com/Dicklesworthstone/coding_agent_session_search/main/install.sh | bash
#   curl -sSfL https://raw.githubusercontent.com/Dicklesworthstone/coding_agent_session_search/main/install.sh | bash -s -- -v 1.2.3
#   curl -sSfL https://raw.githubusercontent.com/Dicklesworthstone/coding_agent_session_search/main/install.sh | bash -s -- --json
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
TOOL_NAME='cass'
REPO='Dicklesworthstone/coding_agent_session_search'
BINARY_NAME='cass'
ARCHIVE_FORMAT_LINUX="tar.gz"
ARCHIVE_FORMAT_DARWIN="tar.gz"
ARCHIVE_FORMAT_WINDOWS="zip"
ARCHIVE_FORMAT_FREEBSD="tar.gz"
SUPPORTED_PLATFORM_PATTERN="^(linux/amd64|linux/arm64|linux/386|linux/armv7|darwin/amd64|darwin/arm64|windows/amd64|windows/arm64|windows/386|freebsd/amd64)$"
# The template is data, not shell code. Expand its variables only in the renderer.
ARTIFACT_NAMING='${name}-${os}-${arch}'
LINUX_LIBC_FALLBACK='none'
STRICT_RELEASE_CONTRACT=false

# Minisign public key for signature verification (embedded from dsr config)
# If empty, signature verification is skipped
MINISIGN_PUBKEY=""

# Validated source selection, embedded as data by the generator. The source
# engine below is embedded too: installed clients need no DSR checkout.
SOURCE_LANGUAGE='rust'
SOURCE_SUBDIR='.'
SOURCE_ENTRY=''
SOURCE_PACKAGE=''
SOURCE_CARGO_FEATURES=()
SOURCE_CARGO_NO_DEFAULT_FEATURES=false
SOURCE_GO_TAGS=()
SOURCE_GO_PACKAGES_B64=''

#!/usr/bin/env bash
# toolchain_detect.sh - Toolchain detection and installation for dsr installers
#
# This module is designed to be embedded in or sourced by curl-bash installers.
# It detects toolchain availability, version compatibility, and offers safe
# installation without breaking existing setups.
#
# Usage:
#   source toolchain_detect.sh
#   toolchain_detect_all          # Detect all toolchains
#   toolchain_detect rust         # Detect specific toolchain
#   toolchain_ensure rust         # Ensure toolchain is available
#   toolchain_install rust        # Install if missing (with consent)
#
# Safety rules:
#   - NEVER overwrites existing toolchain installations
#   - NEVER auto-deletes user installations
#   - Always asks for consent before installing
#   - Respects --non-interactive mode

set -uo pipefail

# Version requirements (minimum supported)
TOOLCHAIN_RUST_MIN_VERSION="1.70.0"
TOOLCHAIN_GO_MIN_VERSION="1.21.0"
TOOLCHAIN_BUN_MIN_VERSION="1.0.0"
TOOLCHAIN_NODE_MIN_VERSION="18.0.0"

# Installation URLs
TOOLCHAIN_RUST_INSTALL_URL="https://sh.rustup.rs"
TOOLCHAIN_GO_DOWNLOAD_URL="https://go.dev/dl/"
TOOLCHAIN_BUN_INSTALL_URL="https://bun.sh/install"
TOOLCHAIN_NODE_DOWNLOAD_URL="https://nodejs.org/en/download/"

# State
_TC_NON_INTERACTIVE="${NON_INTERACTIVE:-false}"
_TC_VERBOSE="${VERBOSE:-false}"

# Colors (disable if NO_COLOR set or not a terminal)
if [[ -z "${NO_COLOR:-}" && -t 2 ]]; then
    _TC_RED=$'\033[0;31m'
    _TC_GREEN=$'\033[0;32m'
    _TC_YELLOW=$'\033[0;33m'
    _TC_BLUE=$'\033[0;34m'
    _TC_NC=$'\033[0m'
else
    _TC_RED='' _TC_GREEN='' _TC_YELLOW='' _TC_BLUE='' _TC_NC=''
fi

_tc_log_info()  { echo "${_TC_BLUE}[toolchain]${_TC_NC} $*" >&2; }
_tc_log_ok()    { echo "${_TC_GREEN}[toolchain]${_TC_NC} $*" >&2; }
_tc_log_warn()  { echo "${_TC_YELLOW}[toolchain]${_TC_NC} $*" >&2; }
_tc_log_error() { echo "${_TC_RED}[toolchain]${_TC_NC} $*" >&2; }

# Determine non-interactive mode (supports installers + dsr globals)
_tc_is_non_interactive() {
    [[ "${_TC_NON_INTERACTIVE:-false}" == "true" ]] || \
    [[ "${NON_INTERACTIVE:-}" == "true" ]] || \
    [[ "${_NON_INTERACTIVE:-}" == "true" ]] || \
    [[ "${DSR_NON_INTERACTIVE:-}" == "true" ]]
}

# Check for required dependencies
_tc_require_jq() {
    if ! command -v jq &>/dev/null; then
        _tc_log_error "jq is required but not installed"
        _tc_log_info "Install: apt install jq (Debian/Ubuntu) or brew install jq (macOS)"
        return 3
    fi
    return 0
}

_tc_require_curl() {
    if ! command -v curl &>/dev/null; then
        _tc_log_error "curl is required but not installed"
        return 3
    fi
    return 0
}

# Compare semver versions (pure bash - works on macOS/Linux/BSD)
# Returns: 0 if v1 >= v2, 1 if v1 < v2
_tc_version_ge() {
    local v1="$1"
    local v2="$2"

    # Extract numeric parts only
    v1=$(echo "$v1" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
    v2=$(echo "$v2" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)

    # Handle missing versions
    [[ -z "$v1" ]] && return 1
    [[ -z "$v2" ]] && return 0

    # Pure bash version comparison (portable - works without sort -V)
    local v1_parts v2_parts
    IFS='.' read -ra v1_parts <<< "$v1"
    IFS='.' read -ra v2_parts <<< "$v2"

    local i
    for ((i=0; i<3; i++)); do
        # Prefix segments with 10# so bash arithmetic uses base-10
        # explicitly. Without it, a version segment with a leading zero
        # (e.g. the "08" in a hypothetical 1.08.0 tag, or "09" in a
        # zero-padded build identifier) is parsed as octal and the
        # comparison aborts with "value too great for base" the moment
        # the digit is 8 or 9. The 10# prefix is safe for any pure-digit
        # string and standard practice for set -u shells.
        local n1=$((10#${v1_parts[i]:-0}))
        local n2=$((10#${v2_parts[i]:-0}))
        if ((n1 > n2)); then
            return 0
        elif ((n1 < n2)); then
            return 1
        fi
    done
    return 0  # Equal versions
}

# Detect OS and architecture
_tc_detect_platform() {
    local os arch

    os=$(uname -s | tr '[:upper:]' '[:lower:]')
    case "$os" in
        darwin) os="darwin" ;;
        linux) os="linux" ;;
        mingw*|msys*|cygwin*) os="windows" ;;
        *) os="unknown" ;;
    esac

    arch=$(uname -m)
    case "$arch" in
        x86_64|amd64) arch="amd64" ;;
        aarch64|arm64) arch="arm64" ;;
        armv7*) arch="armv7" ;;
        i386|i686) arch="386" ;;
        *) arch="unknown" ;;
    esac

    echo "$os/$arch"
}

# Prompt user for yes/no
# Usage: _tc_prompt "Question?" [default]
# Returns: 0 for yes, 1 for no
_tc_prompt() {
    local question="$1"
    local default="${2:-n}"

    if _tc_is_non_interactive; then
        _tc_log_error "Cannot prompt in non-interactive mode"
        _tc_log_info "Run interactively or use --yes to auto-approve"
        return 1
    fi

    local yn_prompt
    if [[ "$default" == "y" ]]; then
        yn_prompt="[Y/n]"
    else
        yn_prompt="[y/N]"
    fi

    local response
    read -rp "${_TC_BLUE}[toolchain]${_TC_NC} $question $yn_prompt " response
    response=${response:-$default}

    case "$response" in
        [yY]|[yY][eE][sS]) return 0 ;;
        *) return 1 ;;
    esac
}

# ============================================================================
# RUST DETECTION
# ============================================================================

# Detect Rust installation
# Returns: JSON object with detection results
toolchain_detect_rust() {
    local installed=false
    local version=""
    local path=""
    local meets_minimum=false
    local install_method=""

    # Check for rustc
    if command -v rustc &>/dev/null; then
        installed=true
        version=$(rustc --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
        path=$(command -v rustc)

        if _tc_version_ge "$version" "$TOOLCHAIN_RUST_MIN_VERSION"; then
            meets_minimum=true
        fi

        # Detect installation method
        if command -v rustup &>/dev/null; then
            install_method="rustup"
        elif [[ "$path" == *"/usr/bin/"* ]]; then
            install_method="system"
        elif [[ "$path" == *".cargo/bin/"* ]]; then
            install_method="cargo"
        else
            install_method="unknown"
        fi
    fi

    # Use jq for safe JSON construction
    jq -nc \
        --argjson installed "$installed" \
        --arg version "$version" \
        --arg path "$path" \
        --arg minimum_version "$TOOLCHAIN_RUST_MIN_VERSION" \
        --argjson meets_minimum "$meets_minimum" \
        --arg install_method "$install_method" \
        '{
            toolchain: "rust",
            installed: $installed,
            version: $version,
            path: $path,
            minimum_version: $minimum_version,
            meets_minimum: $meets_minimum,
            install_method: $install_method
        }'
}

# Install Rust via rustup
# Returns: 0 on success, 1 on failure
# shellcheck disable=SC2120  # Optional nightly parameter for future use
_tc_install_rust() {
    local nightly="${1:-false}"

    _tc_require_curl || return $?
    _tc_log_info "Installing Rust via rustup..."

    # Check if already installed
    if command -v rustc &>/dev/null; then
        _tc_log_warn "Rust is already installed at $(command -v rustc)"
        _tc_log_warn "Use 'rustup update' to update existing installation"
        return 1
    fi

    # Download and run rustup installer
    local rustup_args=("-y")
    if [[ "$nightly" == "true" ]]; then
        rustup_args+=("--default-toolchain" "nightly")
    fi

    if ! curl --proto '=https' --tlsv1.2 -sSf "$TOOLCHAIN_RUST_INSTALL_URL" | sh -s -- "${rustup_args[@]}"; then
        _tc_log_error "Failed to install Rust"
        return 1
    fi

    # Source cargo environment
    if [[ -f "$HOME/.cargo/env" ]]; then
        # shellcheck source=/dev/null
        source "$HOME/.cargo/env"
    fi

    _tc_log_ok "Rust installed successfully"
    _tc_log_info "Version: $(rustc --version 2>/dev/null)"
    return 0
}

# ============================================================================
# GO DETECTION
# ============================================================================

# Detect Go installation
toolchain_detect_go() {
    local installed=false
    local version=""
    local path=""
    local meets_minimum=false
    local goroot=""

    if command -v go &>/dev/null; then
        installed=true
        version=$(go version 2>/dev/null | grep -oE 'go[0-9]+\.[0-9]+(\.[0-9]+)?' | sed 's/go//')
        path=$(command -v go)
        goroot=$(go env GOROOT 2>/dev/null || echo "")

        if _tc_version_ge "$version" "$TOOLCHAIN_GO_MIN_VERSION"; then
            meets_minimum=true
        fi
    fi

    # Use jq for safe JSON construction
    jq -nc \
        --argjson installed "$installed" \
        --arg version "$version" \
        --arg path "$path" \
        --arg goroot "$goroot" \
        --arg minimum_version "$TOOLCHAIN_GO_MIN_VERSION" \
        --argjson meets_minimum "$meets_minimum" \
        '{
            toolchain: "go",
            installed: $installed,
            version: $version,
            path: $path,
            goroot: $goroot,
            minimum_version: $minimum_version,
            meets_minimum: $meets_minimum
        }'
}

# Install Go
# shellcheck disable=SC2120  # Optional version parameter for future use
_tc_install_go() {
    local go_version="${1:-1.23.0}"

    _tc_require_curl || return $?
    _tc_log_info "Installing Go $go_version..."

    if command -v go &>/dev/null; then
        _tc_log_warn "Go is already installed at $(command -v go)"
        _tc_log_info "Manual upgrade instructions:"
        _tc_log_info "  1. Download from $TOOLCHAIN_GO_DOWNLOAD_URL"
        _tc_log_info "  2. Remove existing: sudo rm -rf /usr/local/go"
        _tc_log_info "  3. Extract: sudo tar -C /usr/local -xzf go*.tar.gz"
        return 1
    fi

    local platform
    platform=$(_tc_detect_platform)
    local os="${platform%/*}"
    local arch="${platform#*/}"

    local download_url="${TOOLCHAIN_GO_DOWNLOAD_URL}go${go_version}.${os}-${arch}.tar.gz"

    _tc_log_info "Downloading from: $download_url"

    # Download to temp
    local temp_file
    temp_file=$(mktemp)
    if ! curl -sSL "$download_url" -o "$temp_file"; then
        _tc_log_error "Failed to download Go"
        rm -f "$temp_file"
        return 1
    fi

    # Check if we can write to /usr/local
    local extract_ok=false
    if [[ -w /usr/local ]]; then
        if tar -C /usr/local -xzf "$temp_file"; then
            extract_ok=true
        fi
    else
        _tc_log_info "Need sudo to install to /usr/local/go"
        if sudo tar -C /usr/local -xzf "$temp_file"; then
            extract_ok=true
        fi
    fi

    rm -f "$temp_file"

    if [[ "$extract_ok" != "true" ]]; then
        _tc_log_error "Failed to extract Go archive"
        return 1
    fi

    # Add to PATH hint
    _tc_log_ok "Go installed to /usr/local/go"
    _tc_log_info "Add to PATH: export PATH=\$PATH:/usr/local/go/bin"

    return 0
}

# ============================================================================
# BUN DETECTION
# ============================================================================

# Detect Bun installation
toolchain_detect_bun() {
    local installed=false
    local version=""
    local path=""
    local meets_minimum=false

    if command -v bun &>/dev/null; then
        installed=true
        version=$(bun --version 2>/dev/null | head -1)
        path=$(command -v bun)

        if _tc_version_ge "$version" "$TOOLCHAIN_BUN_MIN_VERSION"; then
            meets_minimum=true
        fi
    fi

    # Use jq for safe JSON construction
    jq -nc \
        --argjson installed "$installed" \
        --arg version "$version" \
        --arg path "$path" \
        --arg minimum_version "$TOOLCHAIN_BUN_MIN_VERSION" \
        --argjson meets_minimum "$meets_minimum" \
        '{
            toolchain: "bun",
            installed: $installed,
            version: $version,
            path: $path,
            minimum_version: $minimum_version,
            meets_minimum: $meets_minimum
        }'
}

# Install Bun
_tc_install_bun() {
    _tc_require_curl || return $?
    _tc_log_info "Installing Bun..."

    if command -v bun &>/dev/null; then
        _tc_log_warn "Bun is already installed at $(command -v bun)"
        _tc_log_info "Upgrade with: bun upgrade"
        return 1
    fi

    if ! curl -fsSL "$TOOLCHAIN_BUN_INSTALL_URL" | bash; then
        _tc_log_error "Failed to install Bun"
        return 1
    fi

    # Source bun if available
    if [[ -f "$HOME/.bun/bin/bun" ]]; then
        export BUN_INSTALL="$HOME/.bun"
        export PATH="$BUN_INSTALL/bin:$PATH"
    fi

    _tc_log_ok "Bun installed successfully"
    return 0
}

# ============================================================================
# NODE DETECTION
# ============================================================================

# Detect Node.js installation
toolchain_detect_node() {
    local installed=false
    local version=""
    local path=""
    local meets_minimum=false
    local npm_version=""

    if command -v node &>/dev/null; then
        installed=true
        version=$(node --version 2>/dev/null | sed 's/^v//')
        path=$(command -v node)

        if _tc_version_ge "$version" "$TOOLCHAIN_NODE_MIN_VERSION"; then
            meets_minimum=true
        fi

        if command -v npm &>/dev/null; then
            npm_version=$(npm --version 2>/dev/null)
        fi
    fi

    # Use jq for safe JSON construction
    jq -nc \
        --argjson installed "$installed" \
        --arg version "$version" \
        --arg path "$path" \
        --arg npm_version "$npm_version" \
        --arg minimum_version "$TOOLCHAIN_NODE_MIN_VERSION" \
        --argjson meets_minimum "$meets_minimum" \
        '{
            toolchain: "node",
            installed: $installed,
            version: $version,
            path: $path,
            npm_version: $npm_version,
            minimum_version: $minimum_version,
            meets_minimum: $meets_minimum
        }'
}

# ============================================================================
# UNIFIED INTERFACE
# ============================================================================

# Detect a specific toolchain
# Usage: toolchain_detect <toolchain>
# Returns: JSON detection result
toolchain_detect() {
    local toolchain="${1:-}"

    case "$toolchain" in
        rust|rustc|cargo)
            toolchain_detect_rust
            ;;
        go|golang)
            toolchain_detect_go
            ;;
        bun)
            toolchain_detect_bun
            ;;
        node|nodejs|npm)
            toolchain_detect_node
            ;;
        *)
            _tc_log_error "Unknown toolchain: $toolchain"
            _tc_log_info "Supported: rust, go, bun, node"
            return 4
            ;;
    esac
}

# Detect all toolchains
# Returns: JSON array of all detection results
toolchain_detect_all() {
    local rust_json go_json bun_json node_json platform
    rust_json=$(toolchain_detect_rust)
    go_json=$(toolchain_detect_go)
    bun_json=$(toolchain_detect_bun)
    node_json=$(toolchain_detect_node)
    platform=$(_tc_detect_platform)

    # Use jq to safely combine JSON objects
    jq -nc \
        --arg platform "$platform" \
        --argjson rust "$rust_json" \
        --argjson go "$go_json" \
        --argjson bun "$bun_json" \
        --argjson node "$node_json" \
        '{
            platform: $platform,
            toolchains: [$rust, $go, $bun, $node]
        }'
}

# Ensure a toolchain is available (detect + optionally install)
# Usage: toolchain_ensure <toolchain> [--install]
# Returns: 0 if available, 1 if not
toolchain_ensure() {
    local toolchain="${1:-}"
    local auto_install=false
    [[ "${2:-}" == "--install" ]] && auto_install=true

    _tc_require_jq || return $?

    local result
    result=$(toolchain_detect "$toolchain")

    local installed meets_minimum
    installed=$(echo "$result" | jq -r '.installed')
    meets_minimum=$(echo "$result" | jq -r '.meets_minimum')

    if [[ "$installed" == "true" && "$meets_minimum" == "true" ]]; then
        _tc_log_ok "$toolchain: OK ($(echo "$result" | jq -r '.version'))"
        return 0
    elif [[ "$installed" == "true" && "$meets_minimum" == "false" ]]; then
        local version min_version
        version=$(echo "$result" | jq -r '.version')
        min_version=$(echo "$result" | jq -r '.minimum_version')
        _tc_log_warn "$toolchain: Installed ($version) but below minimum ($min_version)"
        _tc_log_info "Manual upgrade recommended - existing install preserved"
        return 1
    else
        _tc_log_warn "$toolchain: Not installed"

        if $auto_install; then
            if _tc_prompt "Install $toolchain?" "y"; then
                toolchain_install "$toolchain"
                return $?
            fi
        fi

        return 1
    fi
}

# Install a toolchain (with user consent)
# Usage: toolchain_install <toolchain> [--yes]
# Returns: 0 on success, 1 on failure
toolchain_install() {
    local toolchain="${1:-}"
    local auto_yes=false
    [[ "${2:-}" == "--yes" ]] && auto_yes=true

    _tc_require_jq || return $?
    _tc_require_curl || return $?

    # Check if already installed
    local result
    result=$(toolchain_detect "$toolchain")
    local installed
    installed=$(echo "$result" | jq -r '.installed')

    if [[ "$installed" == "true" ]]; then
        local path version
        path=$(echo "$result" | jq -r '.path')
        version=$(echo "$result" | jq -r '.version')
        _tc_log_warn "$toolchain is already installed"
        _tc_log_info "  Path: $path"
        _tc_log_info "  Version: $version"
        _tc_log_info "Existing installation preserved - use native tools to upgrade"
        return 1
    fi

    # Confirm installation
    if ! $auto_yes && ! _tc_prompt "Install $toolchain?"; then
        _tc_log_info "Installation cancelled"
        return 1
    fi

    # Perform installation
    case "$toolchain" in
        rust|rustc|cargo)
            _tc_install_rust
            ;;
        go|golang)
            _tc_install_go
            ;;
        bun)
            _tc_install_bun
            ;;
        node|nodejs)
            _tc_log_error "Node.js installation not automated"
            _tc_log_info "Please install from: $TOOLCHAIN_NODE_DOWNLOAD_URL"
            _tc_log_info "Or use a version manager like nvm, fnm, or volta"
            return 1
            ;;
        *)
            _tc_log_error "Unknown toolchain: $toolchain"
            return 4
            ;;
    esac
}

# Download only from the official distribution endpoints selected below. A
# bootstrap is private and fresh: never let a retained file or symlink redirect
# an upstream download, and never execute an unverified partial response.
_tc_bootstrap_fetch() {
    local url="$1" output="$2" maximum="${3:-1073741824}"
    [[ "$url" == https://* && ! -e "$output" && ! -L "$output" ]] || return 4
    # This distribution and its checksum share the HTTPS trust boundary. An
    # ambient curlrc must not disable certificate verification, add requests,
    # or write outside the private bootstrap. -q must be curl's first option.
    curl -q -fsSL --globoff --proto '=https' --proto-redir '=https' --connect-timeout 15 \
        --max-time 300 --retry 2 --max-filesize "$maximum" "$url" -o "$output" || return 8
    [[ -f "$output" && ! -L "$output" && -s "$output" ]] || return 8
}

_tc_bootstrap_sha256() {
    local hash
    [[ -f "$1" && ! -L "$1" && -s "$1" ]] || return 1
    if command -v sha256sum >/dev/null 2>&1; then hash=$(sha256sum < "$1") || return 1
    elif command -v shasum >/dev/null 2>&1; then hash=$(shasum -a 256 < "$1") || return 1
    else return 3; fi
    hash="${hash%% *}"
    [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || return 1
    printf '%s\n' "$hash"
}

_tc_bootstrap_checksum() {
    local file="$1" selected="$2"
    LC_ALL=C awk -v name="$selected" '
        { sub(/\r$/, "") }
        NF == 0 { next }
        {
            hash=substr($0,1,64); sep=substr($0,65,2); entry=substr($0,67)
            if ((sep == "  " || sep == " *") && entry == name) {
                count++; value=hash
                if (length(hash) != 64 || hash !~ /^[0-9a-fA-F]+$/) bad=1
            }
        }
        END { if (count == 1 && !bad) print tolower(value); else exit 1 }
    ' "$file"
}

_tc_bootstrap_linux_libc() {
    local value=''
    if command -v getconf >/dev/null 2>&1; then
        value=$(getconf GNU_LIBC_VERSION 2>/dev/null) || true
        [[ "$value" != glibc\ * ]] || { printf 'gnu\n'; return 0; }
    fi
    if command -v ldd >/dev/null 2>&1; then
        value=$(ldd --version 2>&1) || true
        case "${value,,}" in
            *musl*) printf 'musl\n'; return 0 ;;
            *glibc*|*'gnu libc'*|*'gnu c library'*) printf 'gnu\n'; return 0 ;;
        esac
    fi
    _tc_log_error 'Cannot identify the Linux C library for toolchain bootstrap'
    return 3
}

# Go's official archive has one go/ root and regular files/directories. Inspect
# the complete member list before extraction, retaining no links, duplicate
# paths, special files or paths outside that root. No system prefix is touched.
_tc_bootstrap_extract_go() {
    local archive="$1" destination="$2" members listing member normalized='' duplicate line
    local count=0 types=0
    members=$(tar -tzf "$archive") || return 7
    listing=$(LC_ALL=C tar -tvzf "$archive") || return 7
    [[ -n "$members" ]] || return 7
    while IFS= read -r member; do
        count=$((count + 1))
        [[ "$member" != *[[:cntrl:]]* && "$member" != *\\* && "$member" == go/* ]] || return 7
        member="${member%/}"
        case "/$member/" in *'/../'*|*'/./'*|*'//'*) return 7 ;; esac
        normalized+="$member"$'\n'
    done <<< "$members"
    duplicate=$(printf '%s' "$normalized" | LC_ALL=C sort | LC_ALL=C uniq -d) || return 7
    [[ -z "$duplicate" ]] || return 7
    while IFS= read -r line; do
        case "${line:0:1}" in -|d) types=$((types + 1)) ;; *) return 7 ;; esac
    done <<< "$listing"
    [[ "$count" -eq "$types" ]] || return 7
    tar --no-same-owner --no-same-permissions -xzf "$archive" -C "$destination" || return 7
    [[ -f "$destination/go/bin/go" && ! -L "$destination/go/bin/go" ]] || return 7
}

_tc_go_required_version() {
    local requirements="$1" requested implicit=1.16
    local version_pattern='^go[1-9][0-9]*\.[0-9]+(\.[0-9]+)?$'
    [[ -f "$requirements" && ! -L "$requirements" ]] || return 4
    [[ "${requirements##*/}" != go.work ]] || implicit=1.18
    # The go directive is the minimum; toolchain may suggest a newer compiler.
    # Use the higher numeric requirement. A major.minor selects its newest
    # published patch, never a different minor. Missing go directives use Go's
    # documented module/workspace defaults. The source engine admits this file
    # from its pinned checkout; the same selection drives installed-Go admission
    # and private bootstrap. Go parses the full file after compiler selection.
    requested=$(awk -v implicit="$implicit" '
        function at_least(selected, minimum, a, b, n, m, i, left, right) {
            n=split(selected,a,"."); m=split(minimum,b,".")
            for (i=1; i<=3; i++) {
                left=(i<=n ? a[i]+0 : 0); right=(i<=m ? b[i]+0 : 0)
                if (left > right) return 1
                if (left < right) return 0
            }
            return 1
        }
        { sub(/\r$/, ""); sub(/\/\/.*/, "") }
        $1 == "go" {
            if (NF != 2 || ++g != 1 || $2 !~ /^[1-9][0-9]*\.[0-9]+(\.[0-9]+)?$/) bad=1
            version=$2
        }
        $1 == "toolchain" {
            if (NF != 2 || ++t != 1 || ($2 != "default" && $2 !~ /^go[1-9][0-9]*\.[0-9]+(\.[0-9]+)?$/)) bad=1
            selected=$2
        }
        END {
            if (bad) exit 1
            if (!g) version=implicit
            if (selected != "" && selected != "default") {
                if (at_least(substr(selected,3),version)) print selected
                else print "go" version
            }
            else print "go" version
        }' "$requirements") || {
        _tc_log_error 'Go bootstrap requires valid numeric go/toolchain versions without duplicate directives'; return 4;
    }
    [[ "$requested" =~ $version_pattern ]] || {
        _tc_log_error 'Go bootstrap requires a released numeric go/toolchain version'; return 4;
    }
    printf '%s\n' "$requested"
}

_tc_bootstrap_go() {
    local tree="$1" root="$2" platform="$3" requested selection version filename digest size actual
    local requirements="${4:-$tree/go.mod}"
    requested=$(_tc_go_required_version "$requirements") || return $?
    _tc_bootstrap_fetch 'https://go.dev/dl/?mode=json&include=all' "$root/releases.json" 8388608 || return $?
    selection=$(jq -ers --arg requested "$requested" --arg os "${platform%/*}" --arg arch "${platform#*/}" '
        if length != 1 or (.[0]|type) != "array" then error("invalid Go release metadata") else .[0] end |
        [$requested | ltrimstr("go") | split(".")[] | tonumber] as $parts |
        [ .[] | select(.stable == true and (.version|type) == "string") |
          select(.version | test("^go[1-9][0-9]*\\.[0-9]+(\\.[0-9]+)?$")) |
          select(if ($parts|length) == 3 then .version == $requested
                 else .version == $requested or (.version|startswith($requested + ".")) end) ] |
        sort_by(.version | ltrimstr("go") | split(".") | map(tonumber)) |
        if length == 0 or (map(.version) | length != (unique|length)) then error("missing or duplicate Go release") else last end |
        . as $release | [ .files[] | select(.os == $os and .arch == $arch and .kind == "archive") ] |
        if length == 1 and (.[0].sha256 | type == "string" and test("^[0-9a-f]{64}$")) and
           (.[0].size | type == "number" and floor == . and . > 0 and . <= 1073741824) and
           .[0].filename == ($release.version + "." + $os + "-" + $arch + ".tar.gz")
        then [$release.version, .[0].filename, .[0].sha256, (.[0].size|tostring)] | @tsv
        else error("no unambiguous matching Go distribution") end
    ' "$root/releases.json") || return 7
    IFS=$'\t' read -r version filename digest size <<< "$selection" || return 7
    _TC_BOOTSTRAP_URL="https://go.dev/dl/$filename"
    _tc_bootstrap_fetch "$_TC_BOOTSTRAP_URL" "$root/distribution.tar.gz" || return $?
    actual=$(_tc_bootstrap_sha256 "$root/distribution.tar.gz") || return $?
    [[ "$actual" == "$digest" && "$(wc -c < "$root/distribution.tar.gz" | tr -d '[:space:]')" == "$size" ]] || {
        _tc_log_error 'Go distribution checksum or size mismatch'; return 7;
    }
    _tc_bootstrap_extract_go "$root/distribution.tar.gz" "$root" || return $?
    export GOROOT="$root/go" GOENV=off GOTOOLCHAIN=local GOWORK=off
    _TC_BOOTSTRAP_BIN="$root/go/bin"
    _TC_BOOTSTRAP_VERSION=$("$_TC_BOOTSTRAP_BIN/go" version) || return 7
    [[ "$_TC_BOOTSTRAP_VERSION" == "go version $version $platform" ]] || return 7
    _TC_BOOTSTRAP_SHA="$digest"
}

# Reset Rustup's process policy whenever a private compiler is activated.
# Homes alone do not isolate Rustup: FORCE_ARG0 changes executable dispatch,
# TRACE_DIR writes elsewhere, and Unix fallback settings are read separately
# from RUSTUP_HOME. This helper is called only within the source attempt's
# subshell; an existing installed compiler keeps the caller's normal policy.
_tc_private_rust_environment() {
    local root="$1" name fallback="$1/rustup-fallback.toml"
    [[ "$root" == /* && -d "$root" && ! -L "$root" ]] || return 4
    if [[ -e "$fallback" || -L "$fallback" ]]; then
        [[ -f "$fallback" && ! -L "$fallback" && ! -s "$fallback" ]] || {
            _tc_log_error 'Private Rustup fallback settings must remain an empty regular file'
            return 7
        }
    else
        (umask 077; set -C; : > "$fallback") || return 1
    fi
    for name in "${!RUSTUP_@}"; do unset "$name" || return 4; done
    unset RUST_RECURSION_COUNT || return 4
    export CARGO_HOME="$root/cargo" RUSTUP_HOME="$root/rustup" RUSTUP_AUTO_INSTALL=0 || return 4
    export RUSTUP_DIST_SERVER=https://static.rust-lang.org RUSTUP_UPDATE_ROOT=https://static.rust-lang.org/rustup || return 4
    # An empty fallback TOML file has no default_toolchain. Do not let a
    # system/user fallback file select or prevent this isolated compiler.
    export RUSTUP_OVERRIDE_UNIX_FALLBACK_SETTINGS="$fallback" || return 4
}

_tc_bootstrap_rust() {
    local tree="$1" root="$2" platform="$3" host libc expected actual cursor boundary pinned=false
    cursor="$tree"; boundary="$tree"
    case "$platform" in
        linux/amd64|linux/arm64)
            libc=$(_tc_bootstrap_linux_libc) || return $?
            host="x86_64-unknown-linux-$libc"
            [[ "$platform" != linux/arm64 ]] || host="aarch64-unknown-linux-$libc" ;;
        darwin/amd64) host=x86_64-apple-darwin ;;
        darwin/arm64) host=aarch64-apple-darwin ;;
        *) return 3 ;;
    esac
    _TC_BOOTSTRAP_URL="https://static.rust-lang.org/rustup/dist/$host/rustup-init"
    _tc_bootstrap_fetch "$_TC_BOOTSTRAP_URL.sha256" "$root/rustup-init.sha256" 4096 || return $?
    expected=$(awk 'NF { n++; if ($1 !~ /^[0-9a-fA-F]+$/ || length($1) != 64) bad=1; value=$1 }
        END { if (n == 1 && !bad) print tolower(value); else exit 1 }' "$root/rustup-init.sha256") || return 7
    _tc_bootstrap_fetch "$_TC_BOOTSTRAP_URL" "$root/rustup-init" 104857600 || return $?
    actual=$(_tc_bootstrap_sha256 "$root/rustup-init") || return $?
    [[ "$actual" == "$expected" ]] || { _tc_log_error 'Rustup distribution checksum mismatch'; return 7; }
    chmod 700 "$root/rustup-init" || return 1
    _tc_private_rust_environment "$root" || return $?
    export RUSTUP_INIT_SKIP_PATH_CHECK=yes
    export PATH="$CARGO_HOME/bin:$PATH"
    "$root/rustup-init" -y --no-modify-path --profile minimal --default-toolchain none --default-host "$host" >&2 || return 7
    [[ -x "$CARGO_HOME/bin/rustup" ]] &&
        [[ "$(_tc_bootstrap_sha256 "$CARGO_HOME/bin/rustup")" == "$expected" ]] || {
        _tc_log_error 'Private Rustup manager does not match its verified distribution'
        return 7
    }
    "$CARGO_HOME/bin/rustup" set auto-self-update disable >&2 || return 7
    # Let rustup parse the repository's own TOML/legacy toolchain file. Search
    # only up to the isolated Git root, so an ambient parent override cannot
    # become a bootstrap requirement for an otherwise unpinned repository.
    # A standalone caller may supply a non-Git tree; in that case inspect only
    # that directory. Source installers always provide a detached Git checkout.
    while [[ "$cursor" != / ]]; do
        if [[ -e "$cursor/.git" ]]; then boundary="$cursor"; break; fi
        cursor="${cursor%/*}"; cursor="${cursor:-/}"
    done
    cursor="$tree"
    while :; do
        if [[ -e "$cursor/rust-toolchain" || -e "$cursor/rust-toolchain.toml" ||
              -L "$cursor/rust-toolchain" || -L "$cursor/rust-toolchain.toml" ]]; then
            [[ ! -L "$cursor/rust-toolchain" && ! -L "$cursor/rust-toolchain.toml" ]] || return 4
            pinned=true; break
        fi
        [[ "$cursor" != "$boundary" ]] || break
        cursor="${cursor%/*}"; cursor="${cursor:-/}"
    done
    if $pinned; then
        (cd "$tree" && "$CARGO_HOME/bin/rustup" toolchain install --profile minimal --no-self-update) >&2 || return 7
    else
        export RUSTUP_TOOLCHAIN=stable
        _TC_BOOTSTRAP_RUSTUP_TOOLCHAIN=stable
        "$CARGO_HOME/bin/rustup" toolchain install stable --profile minimal --no-self-update >&2 || return 7
    fi
    _TC_BOOTSTRAP_BIN="$CARGO_HOME/bin"
    _TC_BOOTSTRAP_VERSION=$(cd "$tree" && "$_TC_BOOTSTRAP_BIN/rustc" --version) || return 7
    [[ "$_TC_BOOTSTRAP_VERSION" == rustc\ * && -x "$_TC_BOOTSTRAP_BIN/cargo" ]] || return 7
    [[ "$(_tc_bootstrap_sha256 "$CARGO_HOME/bin/rustup")" == "$expected" ]] || {
        _tc_log_error 'Private Rustup manager changed during compiler installation'
        return 7
    }
    _TC_BOOTSTRAP_SHA="$expected"
}

_tc_bun_requirements() {
    local manifest="$1/package.json"
    [[ -f "$manifest" && ! -L "$manifest" ]] || return 4
    jq -ces '
        def text: type == "string" and (test("[[:cntrl:]]") | not);
        def number: "(?:0|[1-9][0-9]{0,8})";
        def release: test("^" + number + "\\." + number + "\\." + number + "$");
        # Bun can treat malformed ranges as an unconstrained wildcard. Admit
        # the same bounded stable numeric grammar as the Windows installer
        # before asking the selected compiler whether its version satisfies it.
        def engine_range:
            if (text | not) or length > 1024 then false
            elif . == "" then true
            else
                (number + "(?:\\." + number + "){0,2}") as $numeric |
                ("(?:[xX*]|" + number + "\\.[xX*]|" + number + "\\." + number + "\\.[xX*])") as $wildcard |
                ("(?:[<>]=?|[=~^])?(?:" + $numeric + "|" + $wildcard + ")") as $term |
                split("||") | all(.[]; gsub("^\\s+|\\s+$"; "") |
                    test("^" + $numeric + " - " + $numeric + "$") or
                    test("^" + $term + "(?: +" + $term + ")*$"))
            end;
        if length != 1 or (.[0]|type) != "object" then error("invalid package.json") else .[0] end |
        if .engines != null and (.engines | type) != "object"
        then error("package.json engines must be an object") else . end |
        (.packageManager | if . == null then "" else . end) as $manager |
        (.engines.bun | if . == null then "" else . end) as $engine |
        if ($manager | text | not) or ($manager | length) > 256 or ($engine | engine_range | not)
        then error("unsupported Bun compiler requirements: use a numeric packageManager pin and stable numeric engines.bun range")
        elif ($manager|startswith("bun@")) then
            ($manager|ltrimstr("bun@")) as $version |
            if ($version|release) then {version:$version, engine:$engine}
            else error("Bun packageManager must pin one released numeric version") end
        else {version:(if ($engine|release) then $engine else "" end), engine:$engine} end
    ' "$manifest" || return 4
}

_tc_bun_check_engine() {
    [[ -n "$2" ]] || return 0
    # Older Bun releases include an extra [eval] argument; pass the range as data.
    DSR_BOOTSTRAP_BUN_RANGE="$2" "$1" --eval \
        'if (!Bun.semver.satisfies(Bun.version, process.env.DSR_BOOTSTRAP_BUN_RANGE)) process.exit(1)'
}

# Resolve the already-admitted stable numeric range without requiring Bun to
# be installed. Numeric triples keep release ordering independent of GitHub's
# publication order. Partial versions, X ranges, caret/tilde bounds and hyphen
# ranges follow npm's range expansion; the downloaded compiler independently
# checks the original expression with Bun.semver before activation.
# https://github.com/npm/node-semver#advanced-range-syntax
_tc_bun_select_version() {
    local engine="$1" inventory="$2"
    jq -ers --arg engine "$engine" '
        def parts: split(".") | map(select(test("^[0-9]+$")) | tonumber);
        def floor_version($p): ($p + [0,0,0])[:3];
        def next_version($p):
            if ($p | length) == 0 then null
            else ($p[:-1] + [($p[-1] + 1)] + [0,0,0])[:3] end;
        def term($version; $text):
            ($text | capture("^(?<op>[<>]=?|[=~^])?(?<value>.+)$")) as $term |
            ($term.op // "") as $op | ($term.value | parts) as $parts |
            ($parts | length) as $length | floor_version($parts) as $low |
            next_version($parts) as $next |
            if $op == ">=" then $version >= $low
            elif $op == ">" then
                if $length == 0 then false
                elif $length < 3 then $version >= $next else $version > $low end
            elif $op == "<" then $version < $low
            elif $op == "<=" then
                if $length == 0 then true
                elif $length < 3 then $version < $next else $version <= $low end
            elif $op == "~" then
                $version >= $low and ($length == 0 or
                    $version < next_version($parts[:2]))
            elif $op == "^" then
                $version >= $low and ($length == 0 or $version <
                    (if $parts[0] > 0 or $length == 1 then next_version($parts[:1])
                     elif $parts[1] > 0 or $length == 2 then next_version($parts[:2])
                     else next_version($parts) end))
            else
                $version >= $low and (if $length == 0 then true
                    elif $length == 3 then $version == $low else $version < $next end)
            end;
        def satisfies($version; $range):
            if $range == "" then true else
                any($range | split("||")[] | gsub("^\\s+|\\s+$"; "");
                    if contains(" - ") then
                        split(" - ") | (.[0] | parts) as $low | (.[1] | parts) as $high |
                        $version >= floor_version($low) and
                        (if ($high | length) == 3 then $version <= $high
                         else $version < next_version($high) end)
                    else all(split(" ")[] | select(length > 0); term($version; .)) end)
            end;
        if any(.[]; type != "string" or
            (test("^(0|[1-9][0-9]{0,8})\\.(0|[1-9][0-9]{0,8})\\.(0|[1-9][0-9]{0,8})$") | not)) or
            length > 1000 or length != (unique | length)
        then error("invalid or repeated stable Bun release") else . end |
        map(select(satisfies((. | parts); $engine))) |
        if length == 0 then error("no compatible stable Bun release")
        else max_by(parts) end
    ' "$inventory" || return 7
}

# An upper-bound engines.bun range can intentionally exclude the current
# latest release. Inspect a bounded complete inventory instead of downloading
# an incompatible compiler and abandoning an otherwise installable project.
# A truncated or changing inventory cannot claim a newest compatible version:
# reject duplicate stable tags and require a terminal page within the cap.
_tc_bun_release_version() {
    local engine="$1" root="$2" page file count inventory="$2/release-versions.jsonl"
    (set -C; : > "$inventory") || return 1
    for ((page=1; page<=10; page++)); do
        file="$root/releases-$page.json"
        _tc_bootstrap_fetch "https://api.github.com/repos/oven-sh/bun/releases?per_page=100&page=$page" \
            "$file" 8388608 || return $?
        count=$(jq -ers '
            if length == 1 and (.[0] | type == "array" and length <= 100 and all(.[];
                type == "object" and (.tag_name | type == "string" and length > 0 and length <= 256 and
                    (test("[[:cntrl:]]") | not)) and
                (.draft | type == "boolean") and (.prerelease | type == "boolean")))
            then .[0] | length else error("invalid Bun release inventory") end
        ' "$file") || return 7
        jq -r '.[] | select(.draft == false and .prerelease == false) | .tag_name |
            select(test("^bun-v(0|[1-9][0-9]{0,8})\\.(0|[1-9][0-9]{0,8})\\.(0|[1-9][0-9]{0,8})$")) |
            ltrimstr("bun-v") | @json' "$file" >> "$inventory" || return 7
        ((count == 100)) || { _tc_bun_select_version "$engine" "$inventory"; return $?; }
    done
    _tc_log_error 'Bun release inventory did not finish within 10 pages; pin an exact packageManager version'
    return 7
}

_tc_bootstrap_bun() {
    local tree="$1" root="$2" platform="$3" version engine requirements target libc checksums expected actual member candidate
    requirements=$(_tc_bun_requirements "$tree") || return $?
    version=$(jq -r '.version' <<< "$requirements") || return 4
    engine=$(jq -r '.engine' <<< "$requirements") || return 4
    if [[ -z "$version" && -n "$engine" ]]; then
        version=$(_tc_bun_release_version "$engine" "$root") || return $?
    elif [[ -z "$version" ]]; then
        _tc_bootstrap_fetch 'https://api.github.com/repos/oven-sh/bun/releases/latest' "$root/release.json" 8388608 || return $?
        version=$(jq -ers 'if length == 1 and (.[0].tag_name|type == "string" and test("^bun-v[0-9]+\\.[0-9]+\\.[0-9]+$"))
            then .[0].tag_name|ltrimstr("bun-v") else error("invalid Bun release identity") end' "$root/release.json") || return 7
    fi
    case "$platform" in
        linux/amd64) target=bun-linux-x64 ;;
        linux/arm64) target=bun-linux-aarch64 ;;
        darwin/amd64) target=bun-darwin-x64 ;;
        darwin/arm64) target=bun-darwin-aarch64 ;;
        *) return 3 ;;
    esac
    if [[ "$platform" == linux/* ]]; then
        libc=$(_tc_bootstrap_linux_libc) || return $?
        [[ "$libc" != musl ]] || target+=-musl
    fi
    checksums="$root/SHASUMS256.txt"
    _tc_bootstrap_fetch "https://github.com/oven-sh/bun/releases/download/bun-v$version/SHASUMS256.txt" "$checksums" 1048576 || return $?
    # Older x64 distributions publish a baseline build for CPUs without AVX2.
    # Use it when present; newer releases use runtime instruction selection.
    candidate="$target"
    if [[ "$platform" == */amd64 ]] && _tc_bootstrap_checksum "$checksums" "$target-baseline.zip" >/dev/null; then
        candidate+="-baseline"
    fi
    expected=$(_tc_bootstrap_checksum "$checksums" "$candidate.zip") || return 7
    _TC_BOOTSTRAP_URL="https://github.com/oven-sh/bun/releases/download/bun-v$version/$candidate.zip"
    _tc_bootstrap_fetch "$_TC_BOOTSTRAP_URL" "$root/distribution.zip" || return $?
    actual=$(_tc_bootstrap_sha256 "$root/distribution.zip") || return $?
    [[ "$actual" == "$expected" ]] || { _tc_log_error 'Bun distribution checksum mismatch'; return 7; }
    command -v unzip >/dev/null 2>&1 || return 3
    member="$candidate/bun"
    [[ "$(unzip -Z1 "$root/distribution.zip" | LC_ALL=C awk -v selected="$member" '$0 == selected { count++ } END { print count+0 }')" == 1 ]] || return 7
    mkdir "$root/bun" "$root/bun/bin" || return 1
    unzip -p "$root/distribution.zip" "$member" > "$root/bun/bin/bun" || return 7
    [[ -s "$root/bun/bin/bun" ]] || return 7
    chmod 700 "$root/bun/bin/bun" || return 1
    export BUN_INSTALL="$root/bun" BUN_INSTALL_CACHE_DIR="$root/bun/cache"
    _TC_BOOTSTRAP_BIN="$root/bun/bin"
    _TC_BOOTSTRAP_VERSION=$("$_TC_BOOTSTRAP_BIN/bun" --version) || return 7
    [[ "$_TC_BOOTSTRAP_VERSION" == "$version" ]] || return 7
    (cd "$root" && _tc_bun_check_engine "$_TC_BOOTSTRAP_BIN/bun" "$engine") || {
        _tc_log_error 'The selected Bun release does not satisfy package.json engines.bun'; return 7;
    }
    _TC_BOOTSTRAP_SHA="$expected"
}

# Prepare a missing compiler for one explicitly authorized source attempt.
# The caller owns timeout/process-group supervision. All distribution bytes,
# metadata and installed tools remain below this new private directory; no
# existing toolchain, profile, system directory or default compiler is changed.
# stdout: receipt JSON; receipt.json appears only after compiler activation was
# verified. Selection/version policy is read from the already pinned source.
# Optional --go-requirements selects a caller-admitted go.work at or above the
# build directory, or its go.mod. Four-argument callers keep their old policy.
toolchain_bootstrap() (
    [[ $# -eq 4 || $# -eq 6 ]] || return 4
    [[ "$4" == --allow-install ]] || return 4
    local language="$1" tree="$2" root="$3" platform parent command go_requirements='' requirements_parent
    local _TC_BOOTSTRAP_URL='' _TC_BOOTSTRAP_SHA='' _TC_BOOTSTRAP_BIN='' _TC_BOOTSTRAP_VERSION='' _TC_BOOTSTRAP_RUSTUP_TOOLCHAIN=''
    [[ "$language" != typescript ]] || language=bun
    case "$language" in rust|go|bun) ;; *) return 4 ;; esac
    [[ -d "$tree" && ! -L "$tree" && -n "$root" && "$root" != */ && ! -e "$root" && ! -L "$root" ]] || return 4
    parent=$(dirname "$root")
    [[ -d "$parent" && ! -L "$parent" ]] || return 4
    tree=$(cd "$tree" && pwd -P) || return 4
    root="$(cd "$parent" && pwd -P)/${root##*/}"
    if [[ $# -eq 6 ]]; then
        [[ "$language" == go && "$5" == --go-requirements ]] || return 4
        go_requirements="$6"
        [[ "$go_requirements" == /* && "$go_requirements" != *[[:cntrl:]]* &&
           -f "$go_requirements" && ! -L "$go_requirements" ]] || return 4
        requirements_parent=$(cd "$(dirname "$go_requirements")" && pwd -P) || return 4
        go_requirements="$requirements_parent/${go_requirements##*/}"
        case "${go_requirements##*/}" in
            go.work) [[ "$tree" == "$requirements_parent" || "$tree" == "$requirements_parent/"* ]] || return 4 ;;
            go.mod) [[ "$tree" == "$requirements_parent" ]] || return 4 ;;
            *) return 4 ;;
        esac
    fi
    platform=$(_tc_detect_platform)
    case "$platform" in linux/amd64|linux/arm64|darwin/amd64|darwin/arm64) ;; *)
        _tc_log_error "Isolated toolchain bootstrap is not supported on $platform; install the compiler first"; return 3 ;;
    esac
    for command in curl jq; do command -v "$command" >/dev/null 2>&1 || return 3; done
    if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then return 3; fi
    umask 077
    mkdir "$root" || return 1
    _tc_log_info "Preparing an isolated $language compiler for $platform"
    case "$language" in
        rust) _tc_bootstrap_rust "$tree" "$root" "$platform" || return $? ;;
        go) _tc_bootstrap_go "$tree" "$root" "$platform" "$go_requirements" || return $? ;;
        bun) _tc_bootstrap_bun "$tree" "$root" "$platform" || return $? ;;
    esac
    local receipt
    receipt=$(jq -nc --arg language "$language" --arg platform "$platform" --arg root "$root" \
        --arg bin "$_TC_BOOTSTRAP_BIN" --arg version "$_TC_BOOTSTRAP_VERSION" \
        --arg url "$_TC_BOOTSTRAP_URL" --arg sha "$_TC_BOOTSTRAP_SHA" \
        --arg rustup_toolchain "$_TC_BOOTSTRAP_RUSTUP_TOOLCHAIN" \
        '{schema_version:1,method:"isolated-bootstrap",language:$language,platform:$platform,
          root:$root,bin_dir:$bin,version:$version,distribution_url:$url,distribution_sha256:$sha} +
          (if $language == "rust" then {rustup_toolchain:$rustup_toolchain} else {} end)') || return 1
    (set -C; printf '%s\n' "$receipt" > "$root/receipt.json") || return 1
    printf '%s\n' "$receipt"
)

# Print human-readable status for all toolchains
toolchain_status() {
    _tc_require_jq || return $?

    local platform
    platform=$(_tc_detect_platform)

    echo ""
    _tc_log_info "Platform: $platform"
    echo ""

    local toolchains=("rust" "go" "bun" "node")
    for tc in "${toolchains[@]}"; do
        local result installed version min_version meets
        result=$(toolchain_detect "$tc")
        installed=$(echo "$result" | jq -r '.installed')
        version=$(echo "$result" | jq -r '.version')
        min_version=$(echo "$result" | jq -r '.minimum_version')
        meets=$(echo "$result" | jq -r '.meets_minimum')

        if [[ "$installed" == "true" ]]; then
            if [[ "$meets" == "true" ]]; then
                _tc_log_ok "$tc: $version (min: $min_version)"
            else
                _tc_log_warn "$tc: $version (min: $min_version) - UPGRADE RECOMMENDED"
            fi
        else
            _tc_log_warn "$tc: not installed (min: $min_version)"
        fi
    done
    echo ""
}

# Export functions
if [[ "${_DSR_CLI_PRIVATE_FUNCTIONS:-}" != true ]]; then  # private inside the dsr CLI (see dsr)
export -f toolchain_detect toolchain_detect_all toolchain_ensure toolchain_install toolchain_status
export -f toolchain_detect_rust toolchain_detect_go toolchain_detect_bun toolchain_detect_node
export -f toolchain_bootstrap
fi
#!/usr/bin/env bash
# install_source.sh - pinned, opt-in source builds for standalone installers.
# Embedded by install_gen.sh; no DSR installation is needed on the client.
# Source builds execute repository/dependency build code. They are NOT signed
# release artifacts. A missing compiler is installed only with separate
# --install-toolchain consent, inside this source attempt's private directory.
# GitHub source fetches use the same chosen account as release downloads.
# Without a selected GitHub credential, ordinary Git authentication and URL
# policy remain available for anonymous or custom-helper installations.
#
# install_source_build owner/repo ref language binary new_directory --allow-build
#   [--subdir relative/path] [--entry relative/path] [--package cargo_package]
#   [--bin name ...] [--timeout seconds] [--install-toolchain]
#   [--feature cargo_feature ...] [--no-default-features] (Rust only)
#   [--go-tag build_tag ...] (Go only)
# Timeout applies to acquisition, each complete source-verification pass and
# each compiler command, including their children.
# stdout: one receipt JSON after a successful build; stderr: progress/errors.
# Exit: 3 missing dependency, 4 invalid input, 5 timeout/interruption,
#       6 build failure, 7 distribution verification, 8 retrieval failure,
#       1 local I/O failure.

_isb_log() { printf '[source-build] %s\n' "$*" >&2; }

_isb_name() {
    [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]]
}

# Cargo accepts one feature or a package/feature selector per argument. Keep
# the configured list explicit: separators, option syntax and shell code are
# not feature names, and a repeated selection is an ambiguous recipe.
_isb_cargo_features_valid() {
    local feature LC_ALL=C
    local pattern='^[A-Za-z0-9_][A-Za-z0-9_.+-]*(/[A-Za-z0-9_][A-Za-z0-9_.+-]*)?$'
    local -A cargo_features_seen=()
    (($# <= 64)) || return 1
    for feature in "$@"; do
        [[ ${#feature} -le 128 && "$feature" =~ $pattern && -z "${cargo_features_seen[$feature]:-}" ]] || return 1
        cargo_features_seen[$feature]=1
    done
}

# Go's comma-separated -tags value is assembled only from individually admitted
# names. Keep the declared order and reject duplicates instead of normalizing a
# recipe whose recorded feature selection would differ from its input.
_isb_go_tags_valid() {
    local tag LC_ALL=C
    local pattern='^[A-Za-z0-9_][A-Za-z0-9_.]*$'
    local -A go_tags_seen=()
    (($# <= 64)) || return 1
    for tag in "$@"; do
        [[ ${#tag} -le 128 && "$tag" =~ $pattern && -z "${go_tags_seen[$tag]:-}" ]] || return 1
        go_tags_seen[$tag]=1
    done
}

_isb_binary_name() {
    local name="$1"
    case "$(uname -s)" in
        MINGW*|MSYS*|CYGWIN*)
            [[ "${name,,}" != *.exe ]] || name="${name%????}"
            name+=.exe ;;
    esac
    printf '%s\n' "$name"
}

_isb_relative_path() {
    [[ "$1" == . ]] && return 0
    [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9._+/-]*$ && "$1" != */ ]] || return 1
    case "/$1/" in *'/../'*|*'/./'*|*'//'*|*'/.git/'*) return 1 ;; esac
}

# Ref names are not revspecs, refspecs, options, or shell expressions. Tags
# requested by --version are passed as refs/tags/<version>, never as HEAD.
_isb_ref() {
    # The embedded engine must parse before the installer can require Bash 4
    # for source execution. Early Bash 3.2 parsers need grouped EREs in variables.
    local reference_pattern='^refs/(heads|tags)/[A-Za-z0-9_][A-Za-z0-9._+/-]*$'
    [[ "$1" == HEAD || "$1" =~ ^[0-9a-fA-F]{40}$ || "$1" =~ ^[0-9a-fA-F]{64}$ ]] && return 0
    case "$1" in refs/heads/*|refs/tags/*) ;; *) return 1 ;; esac
    [[ "$1" =~ $reference_pattern ]] &&
        git check-ref-format "$1" >/dev/null 2>&1
}

_isb_path_in_tree() {
    local root="$1" path="$2" part cursor="$1"
    _isb_relative_path "$path" || return 1
    [[ -d "$root" && ! -L "$root" ]] || return 1
    [[ "$path" == . ]] && return 0
    while [[ -n "$path" ]]; do
        part="${path%%/*}"
        cursor="$cursor/$part"
        [[ ! -L "$cursor" ]] || return 1
        if [[ "$path" == */* ]]; then
            [[ -d "$cursor" ]] || return 1
            path="${path#*/}"
        else
            [[ -e "$cursor" ]] || return 1
            break
        fi
    done
}

_isb_sha256() {
    local hash
    [[ -s "$1" && -f "$1" && ! -L "$1" ]] || return 1
    if command -v sha256sum >/dev/null 2>&1; then
        hash=$(sha256sum < "$1") || return 1
    elif command -v shasum >/dev/null 2>&1; then
        hash=$(shasum -a 256 < "$1") || return 1
    else
        return 3
    fi
    hash="${hash%% *}"
    [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || return 1
    printf '%s\n' "$hash"
}

# A portable Bash watchdog, including on macOS without GNU timeout. Job
# control gives BOTH children their own process groups. Killing the group
# also stops compiler children; killing only cargo/go would orphan them.
# Each call owns a fresh log path and leaves diagnostics for the caller.
_isb_run() (
    local limit="$1" log="$2" child guard requester supervisor="$BASHPID" status=0
    shift 2
    [[ "$limit" =~ ^[1-9][0-9]{0,4}$ && ! -e "$log" && ! -L "$log" &&
       ! -e "$log.timeout" && ! -L "$log.timeout" ]] || return 4
    requester=$(ps -o ppid= -p "$supervisor") || return 3
    requester="${requester//[[:space:]]/}"
    [[ "$requester" =~ ^[1-9][0-9]*$ ]] || return 3
    set -m
    "$@" </dev/null > "$log" 2>&1 &
    child=$!
    (
        set +m
        timer=''
        _isb_timer_stop() {
            trap '' HUP INT TERM
            [[ -z "$timer" ]] || kill "$timer" 2>/dev/null || true
            [[ -z "$timer" ]] || wait "$timer" 2>/dev/null || true
            exit 0
        }
        trap _isb_timer_stop HUP INT TERM
        deadline=$((SECONDS + limit))
        # A caller killed by PID (rather than by foreground process group)
        # cannot forward signals through Bash command substitutions. Notice
        # its disappearance here instead of leaving an orphaned compiler.
        while ((SECONDS < deadline)) && kill -0 "$requester" 2>/dev/null && kill -0 "$$" 2>/dev/null; do
            sleep 1 & timer=$!
            wait "$timer" || exit 5
        done
        printf 'timeout-or-caller-exit\n' > "$log.timeout"
        kill -TERM -- "-$child" 2>/dev/null || true
        sleep 2 & timer=$!
        wait "$timer" || exit 5
        kill -KILL -- "-$child" 2>/dev/null || true
    ) &
    guard=$!
    _isb_cancel() {
        trap '' HUP INT TERM
        kill -TERM -- "-$child" "-$guard" 2>/dev/null || true
        wait "$guard" 2>/dev/null || true
        sleep 1
        kill -KILL -- "-$child" 2>/dev/null || true
        wait "$child" 2>/dev/null || true
        exit 5
    }
    trap _isb_cancel HUP INT TERM
    wait "$child" 2>/dev/null || status=$?
    # A timed-out process can exit while one of its descendants ignores TERM.
    # Always dispose of that process group before stopping the watchdog.
    kill -TERM -- "-$child" "-$guard" 2>/dev/null || true
    kill -KILL -- "-$child" 2>/dev/null || true
    wait "$guard" 2>/dev/null || true
    trap - HUP INT TERM
    if [[ -f "$log.timeout" ]]; then
        _isb_log "Command interrupted or exceeded ${limit}s; log: $log"
        return 5
    fi
    if ((status != 0)); then
        tail -n 40 "$log" >&2
        _isb_log "Command failed (exit $status); log: $log"
    fi
    # A tool can receive a signal independently of the supervisor (for
    # example, a compiler cancelled by its worker). Use the same installer
    # status as a caught signal so no caller retries or reports build failure.
    case "$status" in 130|131|141|143) return 5 ;; esac
    return "$status"
)

_isb_git() (
    # Ambient repository plumbing must not redirect writes into a caller's
    # checkout. User credential helpers and URL policy remain available.
    unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE
    unset GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
    unset GIT_CONFIG GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT
    unset GIT_IMPLICIT_WORK_TREE GIT_PREFIX GIT_SHALLOW_FILE GIT_GRAFT_FILE
    unset GIT_NAMESPACE GIT_REPLACE_REF_BASE GIT_TEMPLATE_DIR
    export GIT_TERMINAL_PROMPT=0 GIT_NO_REPLACE_OBJECTS=1
    git -c core.hooksPath=/dev/null -c core.fsmonitor=false -c submodule.recurse=false "$@"
)

# Git transport and repository admission have different ordinary failure
# codes. Preserve interruption before either boundary classifies the failure.
_isb_acquisition_git() {
    local refusal="$1" status
    shift
    _isb_git "$@" && return 0
    status=$?
    # Git also uses 129 for ordinary usage/configuration failures.
    case "$status" in 130|131|141|143) return 5 ;; esac
    return "$refusal"
}

_isb_checkout() (
    set +x
    local repo="$1" ref="$2" dir="$3" token='' token_status=0 trace_name authorization
    # A global core.worktree or template must not redirect this checkout into
    # another directory, even when ordinary user credentials remain enabled.
    local -a git_options=(-c "core.worktree=$dir")
    token=$(_installer_github_token) || token_status=$?
    # With no selected GitHub credential, retain the existing Git-only path:
    # anonymous HTTPS, user credential helpers and configured URL policy.
    # A malformed explicit credential must not fall through to that path.
    ((token_status != 5)) || return 5
    ((token_status == 0 || token_status == 3)) || return 8
    if [[ -n "$token" ]]; then
        # A header supplied before the first request also prevents libcurl's
        # ~/.netrc from authenticating as another account before a reactive
        # Git credential helper runs. jq is already a source-build dependency;
        # secret input reaches it only on stdin. Git reads the scoped header
        # from this process's environment, never an argv, URL or stored file.
        command -v jq >/dev/null 2>&1 || return 3
        authorization=$(printf 'x-access-token:%s' "$token" | jq -Rrs '@base64') || return 8
        export DSR_INSTALLER_GIT_AUTHORIZATION="Authorization: Basic $authorization"
        # A chosen account cannot be redirected by global/system insteadOf
        # rules, extra Authorization headers or another credential helper.
        # The fresh repository gets no ambient template/configuration either.
        export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=https
        unset GIT_TEMPLATE_DIR GIT_ASKPASS SSH_ASKPASS GIT_CURL_VERBOSE GIT_SSL_NO_VERIFY
        for trace_name in "${!GIT_TRACE@}"; do unset "$trace_name"; done
        # --config-env is supported by Git 2.31+. An older Git refuses this
        # command before network access rather than ignoring the credential
        # policy as an unknown -c option could.
        git_options+=(-c credential.helper= -c credential.interactive=false -c core.askPass=
            -c http.extraHeader= "--config-env=http.https://github.com/$repo.git.extraHeader=DSR_INSTALLER_GIT_AUTHORIZATION"
            -c http.followRedirects=false -c http.sslVerify=true)
    fi
    _isb_acquisition_git 8 "${git_options[@]}" init -q --template= "$dir" || return $?
    # Compiler subprocesses (including Go's VCS stamping) invoke Git directly,
    # without this helper's -c override. Bind every acquired repository's own
    # worktree so a global core.worktree cannot select an unrelated checkout.
    _isb_acquisition_git 8 "${git_options[@]}" -C "$dir" config --local core.worktree "$dir" || return $?
    _isb_acquisition_git 8 ${git_options[@]+"${git_options[@]}"} -C "$dir" remote add origin "https://github.com/$repo.git" || return $?
    _isb_acquisition_git 8 ${git_options[@]+"${git_options[@]}"} -C "$dir" fetch -q --depth=1 --no-tags --recurse-submodules=no origin "$ref" || return $?
    local commit checked_out
    commit=$(_isb_acquisition_git 8 ${git_options[@]+"${git_options[@]}"} -C "$dir" rev-parse --verify 'FETCH_HEAD^{commit}') || return $?
    [[ "$commit" =~ ^[0-9a-f]{40}$ || "$commit" =~ ^[0-9a-f]{64}$ ]] || return 8
    if [[ "$ref" =~ ^[0-9a-fA-F]{40}$ || "$ref" =~ ^[0-9a-fA-F]{64}$ ]]; then
        [[ "$commit" == "${ref,,}" ]] || return 8
    fi
    _isb_acquisition_git 8 ${git_options[@]+"${git_options[@]}"} -C "$dir" -c advice.detachedHead=false checkout -q --detach "$commit" || return $?
    checked_out=$(_isb_acquisition_git 8 ${git_options[@]+"${git_options[@]}"} -C "$dir" rev-parse --verify 'HEAD^{commit}') || return $?
    [[ "$checked_out" == "$commit" ]] || return 8
)

# Resolve only GitHub repository identities, never arbitrary submodule URLs.
# A relative URL is relative to the parent repository, as in Git's .gitmodules
# convention. Acquisition always uses the existing scoped HTTPS/account path.
_isb_submodule_repo() {
    local parent="$1" url="$2" repo
    case "$url" in
        https://github.com/*) repo="${url#https://github.com/}" ;;
        ../../*) repo="${url#../../}" ;;
        ../*) repo="${parent%%/*}/${url#../}" ;;
        *) _isb_log "Submodule URL must select a GitHub HTTPS repository: $url"; return 4 ;;
    esac
    repo="${repo%.git}"
    [[ "$repo" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || {
        _isb_log "Unsafe or unsupported submodule repository: $url"; return 4;
    }
    printf '%s\n' "$repo"
}

_isb_submodule_path() {
    local path="$1"
    [[ "$path" != . && ${#path} -le 4096 ]] && _isb_relative_path "$path" || return 4
    case "/${path,,}/" in *'/.git/'*) return 4 ;; esac
}

# All graph scratch files live outside source. Fetch each child by its parent
# gitlink, with an independent .git directory: no submodule update procedures,
# branch selectors, inherited child checkouts or submodule URL fetching by Git.
# The outer _isb_run deadline covers the complete recursive acquisition.
_isb_acquire_submodules() {
    local repo="$1" tree="$2" prefix="$3" depth="$4" number="$_ISB_SOURCE_REPO_COUNT"
    local record mode type oid path metadata key field name value child_repo full_path
    local commit entries_file="$_ISB_SOURCE_GRAPH_DIR/tree-$number" config_file="$_ISB_SOURCE_GRAPH_DIR/modules-$number"
    local -a paths=() pins=() context=(-C "$tree" -c "core.worktree=$tree")
    local -A declarations=() urls=() names_by_path=() folded_paths=()
    commit=$(_isb_acquisition_git 8 "${context[@]}" rev-parse --verify 'HEAD^{commit}') || return $?
    jq -nc --arg path "$prefix" --arg repo "$repo" --arg commit "$commit" \
        '{path:$path,repository:$repo,source_commit:$commit}' >> "$_ISB_SOURCE_GRAPH_DIR/repositories.jsonl" || return 1
    _isb_acquisition_git 8 "${context[@]}" ls-tree -r -z --full-tree "$commit" > "$entries_file" || return $?
    while IFS= read -r -d '' record; do
        _ISB_SOURCE_ENTRY_COUNT=$((_ISB_SOURCE_ENTRY_COUNT + 1))
        ((_ISB_SOURCE_ENTRY_COUNT <= 100000)) || { _isb_log 'Source graph exceeds 100000 tracked entries'; return 4; }
        [[ "$record" == *$'\t'* ]] || return 4
        metadata="${record%%$'\t'*}"; path="${record#*$'\t'}"
        IFS=' ' read -r mode type oid <<< "$metadata"
        [[ "$mode" == 160000 ]] || continue
        [[ "$type" == commit && ( "$oid" =~ ^[0-9a-f]{40}$ || "$oid" =~ ^[0-9a-f]{64}$ ) ]] &&
            _isb_submodule_path "$path" || { _isb_log "Unsafe source submodule path: $path"; return 4; }
        paths+=("$path"); pins+=("$oid")
    done < "$entries_file"
    ((${#paths[@]})) || return 0
    ((depth < 16 && _ISB_SOURCE_REPO_COUNT + ${#paths[@]} <= 256)) || {
        _isb_log 'Source submodules exceed 16 levels or 256 repositories'; return 4;
    }
    _isb_source_committed_file "$tree" "$tree/.gitmodules" >/dev/null || {
        _isb_log "Submodules require an unchanged committed regular .gitmodules: ${prefix:-.}"; return 4;
    }
    # --no-includes prevents local/global files named by .gitmodules from
    # becoming dependency authority. Other fields (update, branch, ignore)
    # are never executed or used to relax commit/content verification.
    _isb_acquisition_git 4 "${context[@]}" config --no-includes --null --file "$tree/.gitmodules" \
        --get-regexp '^submodule\..*\.(path|url)$' > "$config_file" || return $?
    while IFS= read -r -d '' record; do
        [[ "$record" == *$'\n'* ]] || return 4
        key="${record%%$'\n'*}"; value="${record#*$'\n'}"
        field="${key##*.}"; name="${key#submodule.}"; name="${name%.*}"
        [[ "$name" =~ ^[A-Za-z0-9_][A-Za-z0-9._/-]*$ ]] || {
            _isb_log 'Unsafe or unsupported submodule name'; return 4;
        }
        case "$field" in
            path)
                _isb_submodule_path "$value" && [[ -z "${declarations[$name]:-}" &&
                    -z "${folded_paths[${value,,}]:-}" ]] || {
                    _isb_log "Duplicate or unsafe submodule path: $value"; return 4;
                }
                declarations[$name]="$value"; names_by_path[$value]="$name"; folded_paths[${value,,}]=1
                ;;
            url)
                [[ -z "${urls[$name]:-}" ]] || { _isb_log "Repeated submodule URL: $name"; return 4; }
                child_repo=$(_isb_submodule_repo "$repo" "$value") || return 4
                urls[$name]="$child_repo"
                ;;
            *) return 4 ;;
        esac
    done < "$config_file"
    [[ ${#declarations[@]} -eq ${#paths[@]} && ${#urls[@]} -eq ${#paths[@]} ]] || {
        _isb_log 'Submodule declarations must match every pinned gitlink exactly'; return 4;
    }
    local index
    # Validate the entire parent's declaration set before fetching any child.
    for path in "${paths[@]}"; do
        name="${names_by_path[$path]:-}"
        [[ -n "$name" && -n "${urls[$name]:-}" ]] &&
            _isb_path_in_tree "$tree" "$path" && [[ -d "$tree/$path" && ! -e "$tree/$path/.git" && ! -L "$tree/$path/.git" ]] || {
            _isb_log "Missing, linked or ambiguous submodule declaration: $path"; return 4;
        }
    done
    for index in "${!paths[@]}"; do
        path="${paths[$index]}"; name="${names_by_path[$path]}"; child_repo="${urls[$name]}"
        _ISB_SOURCE_REPO_COUNT=$((_ISB_SOURCE_REPO_COUNT + 1))
        ((_ISB_SOURCE_REPO_COUNT <= 256)) || { _isb_log 'Source graph exceeds 256 repositories'; return 4; }
        full_path="${prefix:+$prefix/}$path"
        _isb_log "Fetching submodule $full_path at ${pins[$index]} ($child_repo)"
        _isb_checkout "$child_repo" "${pins[$index]}" "$tree/$path" || return $?
        commit=$(_isb_acquisition_git 8 -C "$tree/$path" -c "core.worktree=$tree/$path" rev-parse --verify 'HEAD^{commit}') || return $?
        [[ "$commit" == "${pins[$index]}" ]] || return 8
        _isb_acquire_submodules "$child_repo" "$tree/$path" "$full_path" "$((depth + 1))" || return $?
    done
}

_isb_checkout_source() {
    local repo="$1" ref="$2" tree="$3" _ISB_SOURCE_GRAPH_DIR="$4"
    local _ISB_SOURCE_REPO_COUNT=1 _ISB_SOURCE_ENTRY_COUNT=0
    mkdir -- "$_ISB_SOURCE_GRAPH_DIR" || return 1
    _isb_checkout "$repo" "$ref" "$tree" || return $?
    _isb_acquire_submodules "$repo" "$tree" '' 0 || return $?
    jq -s '.' "$_ISB_SOURCE_GRAPH_DIR/repositories.jsonl" > "$_ISB_SOURCE_GRAPH_DIR/repositories.json" || return 1
}

# Authenticate the acquired bytes against the pinned Git tree before retaining
# their raw fingerprint across compilation. Git EOL/encoding conversion is
# allowed, but an external filter cannot supply the authenticated content.
# Batching raw hashes avoids a subprocess for every ordinary source file.
_isb_verify_source_repository() (
    local tree="$1" commit="$2" inventory="$3" record metadata mode type oid path
    local phase="${4:-verify}" cursor remaining component target executable actual
    local -a files=() oids=() modes=()
    [[ "$phase" == initial || "$phase" == verify ]] || return 6
    [[ ! -e "$inventory" && ! -L "$inventory" && -d "$tree/.git" && ! -L "$tree/.git" &&
       -f "$tree/.git/index" && ! -L "$tree/.git/index" ]] || return 6
    unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE
    unset GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_CONFIG GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT
    unset GIT_IMPLICIT_WORK_TREE GIT_PREFIX GIT_SHALLOW_FILE GIT_GRAFT_FILE
    unset GIT_NAMESPACE GIT_REPLACE_REF_BASE GIT_TEMPLATE_DIR
    export GIT_DIR="$tree/.git" GIT_WORK_TREE="$tree" GIT_COMMON_DIR="$tree/.git"
    export GIT_INDEX_FILE="$tree/.git/index" GIT_OBJECT_DIRECTORY="$tree/.git/objects"
    export GIT_NO_REPLACE_OBJECTS=1 GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
    local -a git_options=(-C "$tree" -c core.hooksPath=/dev/null -c core.fsmonitor=false -c submodule.recurse=false
        --git-dir="$tree/.git" --work-tree="$tree")
    [[ "$(git "${git_options[@]}" rev-parse --verify 'HEAD^{commit}')" == "$commit" ]] || return 6
    git "${git_options[@]}" diff-index --cached --quiet --no-ext-diff --no-textconv \
        --ignore-submodules=none "$commit" -- || return 6
    if [[ "$phase" == initial ]]; then
        # A checkout filter can leave extra compiler inputs without changing
        # any tracked blob. Include ignored files here. Later compiler output
        # and dependency materialization are allowed by the post-build pass.
        [[ ! -e "$inventory.untracked" && ! -L "$inventory.untracked" ]] || return 6
        git "${git_options[@]}" -c core.ignorecase=false ls-files --others -z > "$inventory.untracked" || return 6
        if [[ -s "$inventory.untracked" ]]; then
            _isb_log 'Fetched source contains untracked files, including ignored compiler inputs'
            return 6
        fi
    fi
    [[ ! -e "$inventory.attributes" && ! -L "$inventory.attributes" &&
       ! -e "$inventory.expected" && ! -L "$inventory.expected" ]] || return 6
    _isb_verify_source_batch() {
        local hashes index=0 observed relative attribute filter conversion matched
        local -a attributes=()
        hashes=$(git "${git_options[@]}" hash-object --no-filters -- "${files[@]}") || return 6
        while IFS= read -r observed; do
            ((index < ${#files[@]})) &&
                [[ "$observed" =~ ^[0-9a-f]{40}$ || "$observed" =~ ^[0-9a-f]{64}$ ]] || return 6
            if [[ "$observed" != "${oids[index]}" ]]; then
                # Link stubs contain literal link text, never normalized text.
                [[ "${modes[index]}" != 120000 ]] || return 6
                relative="${files[index]#"$tree"/}"
                git "${git_options[@]}" --literal-pathspecs check-attr -z filter -- "$relative" \
                    > "$inventory.attributes" || return 6
                attributes=()
                while IFS= read -r -d '' attribute; do attributes+=("$attribute"); done < "$inventory.attributes"
                [[ ${#attributes[@]} -eq 3 && "${attributes[0]}" == "$relative" &&
                   "${attributes[1]}" == filter ]] || return 6
                filter="${attributes[2]}"
                [[ "$filter" =~ ^[A-Za-z0-9_/-][A-Za-z0-9._/-]*$ ]] || return 6
                # Compare the actual bytes with a forward checkout of the
                # pinned blob. Reverse cleaning is not proof: for example,
                # ident cleaning discards arbitrary text inside an Id marker.
                # Admit normal LF/CRLF checkouts while retaining tracked
                # text, encoding and canonical ident expansion. Never execute
                # an external filter to manufacture the expected content.
                matched=false
                for conversion in false true; do
                    git "${git_options[@]}" -c core.autocrlf="$conversion" -c core.eol=lf \
                        -c core.safecrlf=false -c "filter.$filter.clean=" \
                        -c "filter.$filter.smudge=" -c "filter.$filter.process=" \
                        -c "filter.$filter.required=false" cat-file --filters \
                        --path="$relative" "${oids[index]}" > "$inventory.expected" || return 6
                    if cmp -s "${files[index]}" "$inventory.expected"; then
                        matched=true
                        break
                    fi
                done
                $matched || return 6
            fi
            index=$((index + 1))
        done <<< "$hashes"
        [[ $index -eq ${#files[@]} ]] || return 6
        # Keep the actual acquired bytes in the before/after fingerprint.
        printf '%s\n' "$hashes"
    }
    git "${git_options[@]}" ls-tree -r -z --full-tree "$commit" > "$inventory" || return 6
    while IFS= read -r -d '' record; do
        [[ "$record" == *$'\t'* ]] || return 6
        metadata="${record%%$'\t'*}"; path="${record#*$'\t'}"
        IFS=' ' read -r mode type oid <<< "$metadata"
        [[ "$oid" =~ ^[0-9a-f]{40}$ || "$oid" =~ ^[0-9a-f]{64}$ ]] || return 6
        [[ -n "$path" && "$path" != /* ]] || return 6
        # Ordinary tracked filenames may contain spaces, tabs or newlines.
        # Only directory boundaries need validation; NUL frames the records.
        cursor="$tree"; remaining="$path"
        while [[ "$remaining" == */* ]]; do
            component="${remaining%%/*}"; remaining="${remaining#*/}"
            case "${component,,}" in ''|.|..|.git) return 6 ;; esac
            cursor="$cursor/$component"
            [[ -d "$cursor" && ! -L "$cursor" ]] || return 6
        done
        case "${remaining,,}" in ''|.|..|.git) return 6 ;; esac
        cursor="$cursor/$remaining"
        printf '%s\0%s\0' "$metadata" "$path" || return 6
        case "$mode:$type" in
            100644:blob|100755:blob|120000:blob)
                if [[ "$mode" == 120000 && -L "$cursor" ]]; then
                    # Preserve target newlines, then remove exactly the one
                    # newline emitted by readlink rather than stored in Git.
                    target=$(readlink "$cursor" && printf '.') || return 6
                    target="${target%.}"
                    [[ "$target" == *$'\n' ]] || return 6
                    target="${target%$'\n'}"
                    actual=$(printf '%s' "$target" | git "${git_options[@]}" hash-object --stdin) || return 6
                    [[ "$actual" == "$oid" ]] || return 6
                    printf 'symlink\0%s\0' "$target" || return 6
                else
                    # core.symlinks=false materializes tracked links as regular
                    # target-text files. Preserve that initial representation;
                    # a later link/file conversion changes this fingerprint.
                    [[ -f "$cursor" && ! -L "$cursor" ]] || return 6
                    executable=0; [[ ! -x "$cursor" ]] || executable=1
                    printf 'regular:%s\0' "$executable" || return 6
                    files+=("$cursor"); oids+=("$oid"); modes+=("$mode")
                    if ((${#files[@]} == 128)); then
                        _isb_verify_source_batch || return 6
                        files=(); oids=(); modes=()
                    fi
                fi
                ;;
            160000:commit)
                [[ -d "$cursor" && ! -L "$cursor" ]] || return 6
                printf 'submodule\0' || return 6
                ;;
            *) return 6 ;;
        esac
    done < "$inventory"
    if ((${#files[@]})); then
        _isb_verify_source_batch || return 6
    fi
)

_isb_verify_source_graph() {
    local tree="$1" graph="$2" directory="$3" rows path commit index=0 manifest
    local phase="${4:-verify}"
    [[ "$phase" == initial || "$phase" == verify ]] || return 6
    [[ -d "$directory" && ! -L "$directory" ]] || return 6
    directory=$(umask 077; mktemp -d "$directory/verify.XXXXXXXX") || return 6
    manifest="$directory/source-state"
    rows=$(jq -r '.[] | [(if .path == "" then "." else .path end),.source_commit] | @tsv' <<< "$graph") || return 6
    : > "$manifest" || return 6
    while IFS=$'\t' read -r path commit; do
        printf '%s\0%s\0' "$path" "$commit" >> "$manifest" || return 6
        _isb_path_in_tree "$tree" "$path" &&
            _isb_verify_source_repository "$tree/$path" "$commit" "$directory/tree-$index" "$phase" >> "$manifest" || {
            _isb_log "Source does not match its pinned Git content or identity: $path"; return 6;
        }
        index=$((index + 1))
    done <<< "$rows"
    _isb_sha256 "$manifest"
}

# _isb_run combines command output and diagnostics in its retained log. The
# caller reserves descriptor 9 for the fingerprint's command-substitution pipe;
# keep this authenticated value in memory rather than a build-writable file.
# Only a successful whole verification may supply the before/after identity.
_isb_capture_source_graph() (
    # Keep every Git/hash subprocess in the watchdog's owned process group.
    set +m
    _isb_verify_source_graph "$@" >&9
)

_isb_in_dir() ( cd "$1" && shift && "$@" )

# Keep compiler protocol output separate from download notices and warnings.
# _isb_run owns stderr, deadlines and the complete command process group; this
# adapter changes only stdout and preserves the command's exit status.
_isb_capture_stdout() (
    local destination="$1"
    shift
    [[ ! -e "$destination" && ! -L "$destination" ]] || return 4
    set -o noclobber
    "$@" > "$destination"
)

# Shared by Git source checkout, release acquisition and freshness in generated
# installers, and usable when this source module is loaded alone. Match DSR's token order;
# gh otherwise prefers GH_TOKEN and may inherit an unrelated enterprise host.
# Resolve only one account. An invalid explicit token must not try a stored
# login. Keep credentials and tracing changes confined to this child process.
_installer_github_token() (
    set +x
    local token='' status=0
    if [[ -n "${DSR_GH_TOKEN:-}" ]]; then
        token="$DSR_GH_TOKEN"
    elif [[ -n "${GITHUB_TOKEN:-}" ]]; then
        token="$GITHUB_TOKEN"
    elif [[ -n "${GH_TOKEN:-}" ]]; then
        token="$GH_TOKEN"
    else
        command -v gh >/dev/null 2>&1 || return 3
        token=$(GH_HOST=github.com gh auth token --hostname github.com 2>/dev/null) || status=$?
        case "$status" in
            0) ;;
            2|129|130|131|143) return 5 ;;
            *) return 3 ;;
        esac
    fi
    [[ -n "$token" ]] || return 3
    [[ "$token" != *$'\r'* && "$token" != *$'\n'* ]] || return 4
    printf '%s\n' "$token"
)

# Bound the whole GitHub CLI request, including stored-token lookup. Curl's
# network timeout does not cover a blocked gh credential helper. Keep stdout
# streaming to the caller and credentials off disk; only the timeout marker is
# stored. Job control gives this request and watchdog separate owned groups,
# using syntax supported by release installers on stock macOS Bash 3.2.
# Match the curl acquisition budgets: 30s metadata, 300s release payloads.
_installer_run_gh() (
    set +x
    local limit="${DSR_INSTALLER_GH_TIMEOUT:-}" directory child='' guard='' status=0 interrupted=false
    local destination='' maximum=''
    if [[ "${1:-}" == --bounded-output ]]; then
        [[ $# -ge 4 && -n "$2" && "$3" =~ ^[1-9][0-9]{0,9}$ ]] || return 4
        destination="$2"; maximum="$3"; shift 3
        ((maximum <= 2147483648)) || return 4
        [[ ! -L "$destination" && ( ! -e "$destination" || -f "$destination" ) ]] || return 8
        command -v head >/dev/null 2>&1 && command -v ps >/dev/null 2>&1 || return 3
    fi
    if [[ -z "$limit" ]]; then
        if [[ "${1:-} ${2:-}" == 'release download' ]]; then limit=300
        else limit=30; fi
    fi
    [[ "$limit" =~ ^[1-9][0-9]{0,2}$ ]] && ((limit <= 300)) || {
        printf '[installer] DSR_INSTALLER_GH_TIMEOUT must be 1 through 300 seconds\n' >&2
        return 4
    }
    command -v gh >/dev/null 2>&1 || return 3
    directory=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/dsr-gh.XXXXXXXX") || return 8
    _installer_gh_dispose() {
        trap '' HUP INT TERM
        [[ -z "$child" ]] || kill -TERM -- "-$child" 2>/dev/null || true
        [[ -z "$guard" ]] || kill -TERM -- "-$guard" 2>/dev/null || true
        [[ -z "$child" ]] || kill -KILL -- "-$child" 2>/dev/null || true
        [[ -z "$child" ]] || wait "$child" 2>/dev/null || true
        [[ -z "$guard" ]] || wait "$guard" 2>/dev/null || true
        rm -f -- "$directory/timeout" "$directory/output-limit" "$directory/output-error" 2>/dev/null || true
        rmdir -- "$directory" 2>/dev/null || true
    }
    _installer_gh_cancel() {
        _installer_gh_dispose
        exit 5
    }
    # Record setup signals until both launched process IDs are available.
    # A trap between starting a job and reading $! must not lose that child.
    trap 'interrupted=true' HUP INT TERM
    set -m
    (
        set +m
        token=$(_installer_github_token) || exit $?
        request_status=0
        if [[ -n "$maximum" ]]; then
            # An external shell observes this worker's actual process group
            # on Bash 3.2 too, where BASHPID is unavailable. The reader can
            # stop the entire owned request as soon as its byte bound is hit;
            # it must not wait for a CLI that ignores SIGPIPE or holds stdout.
            request_group=$(sh -c 'ps -o pgid= -p "$$"') || exit 3
            request_group="${request_group//[[:space:]]/}"
            [[ "$request_group" =~ ^[1-9][0-9]*$ ]] || exit 3
            local -a output_statuses=()
            GH_HOST=github.com GH_TOKEN="$token" gh "$@" | (
                bytes=''
                if head -c "$((maximum + 1))" > "$destination" &&
                   bytes=$(wc -c < "$destination") && [[ "$bytes" =~ ^[[:space:]]*[0-9]+[[:space:]]*$ ]]; then
                    if ((bytes <= maximum)); then exit 0; fi
                    printf 'limit\n' > "$directory/output-limit"
                else
                    printf 'write\n' > "$directory/output-error"
                fi
                kill -TERM -- "-$request_group" 2>/dev/null || true
                exit 8
            )
            output_statuses=("${PIPESTATUS[@]}")
            request_status=${output_statuses[0]}
            [[ "${output_statuses[1]}" == 0 ]] || request_status=8
        else
            GH_HOST=github.com GH_TOKEN="$token" gh "$@" || request_status=$?
        fi
        case "$request_status" in
            0) exit 0 ;;
            # gh uses 1 for both unavailable assets and other request failures.
            # Only the acquisition caller can combine it with independent HTTP
            # evidence; it must never authorize source execution by itself.
            1) exit 1 ;;
            2|129|130|131|143) exit 5 ;;
            *) exit 8 ;;
        esac
    ) </dev/null &
    child=$!
    $interrupted && _installer_gh_cancel
    (
        set +m
        timer=''
        _installer_gh_stop_timer() {
            trap '' HUP INT TERM
            [[ -z "$timer" ]] || kill "$timer" 2>/dev/null || true
            [[ -z "$timer" ]] || wait "$timer" 2>/dev/null || true
            exit 0
        }
        trap _installer_gh_stop_timer HUP INT TERM
        sleep "$limit" & timer=$!
        wait "$timer" || exit 0
        printf 'timeout\n' > "$directory/timeout"
        kill -TERM -- "-$child" 2>/dev/null || true
        sleep 2 & timer=$!
        wait "$timer" || exit 0
        kill -KILL -- "-$child" 2>/dev/null || true
    ) &
    guard=$!
    trap _installer_gh_cancel HUP INT TERM
    $interrupted && _installer_gh_cancel
    wait "$child" 2>/dev/null || status=$?
    if [[ -f "$directory/output-limit" ]]; then
        # Observed oversized bytes stay an integrity refusal even if the
        # deadline fires concurrently; another transport must not retry them.
        printf '[installer] GitHub CLI asset exceeds its %s-byte limit\n' "$maximum" >&2
        status=7
    elif [[ -f "$directory/timeout" ]]; then
        printf '[installer] GitHub CLI request exceeded %ss\n' "$limit" >&2
        # A credential/CLI timeout is ambiguous, never proof that a release
        # is absent and therefore never permission to compile source.
        status=8
    elif [[ -f "$directory/output-error" ]]; then
        printf '[installer] Cannot retain the bounded GitHub CLI asset\n' >&2
        status=8
    fi
    _installer_gh_dispose
    return "$status"
)

# Freshness is advisory release metadata, NOT artifact or commit-signature
# verification. Query only GitHub's API and do not inherit a GH_HOST override.
# Separate API bytes from diagnostic logs so warnings cannot become JSON.
_isb_freshness_request() (
    set +x
    local transport="$1" endpoint="$2" destination="$3"
    local maximum=8388608 bytes status token='' escaped_token='' header header_bytes=0 headers_complete=false
    local status_pattern='^HTTP/[0-9]+(\.[0-9]+)? 200( .*)?$'
    local LC_ALL=C
    local -a transfer_statuses=()
    set -o pipefail
    if [[ "$transport" == gh ]]; then
        # The CLI's successful exit includes responses other than HTTP 200.
        # Bound its complete response before parsing, then admit exactly one
        # bounded header block and a separately bounded JSON body. The extra
        # 64 KiB is solely for headers, never a larger metadata allowance.
        _installer_run_gh --bounded-output "$destination.response" "$((maximum + 65536))" \
            api --hostname github.com --method GET --include \
            -H 'Accept: application/vnd.github+json' -H 'Cache-Control: no-cache' \
            "$endpoint" || return $?
        {
            IFS= read -r header || return 8
            header_bytes=$((${#header} + 1))
            header="${header%$'\r'}"
            [[ "$header" =~ $status_pattern ]] || return 8
            while IFS= read -r header; do
                header_bytes=$((header_bytes + ${#header} + 1))
                ((header_bytes <= 65536)) || return 8
                header="${header%$'\r'}"
                if [[ -z "$header" ]]; then headers_complete=true; break; fi
            done
            $headers_complete || return 8
            head -c "$((maximum + 1))" > "$destination" || return 8
        } < "$destination.response"
        bytes=$(wc -c < "$destination") || return 8
        [[ "$bytes" =~ ^[[:space:]]*[0-9]+[[:space:]]*$ ]] && ((bytes <= maximum)) || return 8
    elif [[ "$transport" == curl ]]; then
        # Keep the same selected-account rule as release acquisition. A
        # token-only installation authenticates without requiring the CLI;
        # anonymous metadata uses exactly the same status and byte limits.
        if ! command -v gh >/dev/null 2>&1 &&
           [[ -n "${DSR_GH_TOKEN:-}" || -n "${GITHUB_TOKEN:-}" || -n "${GH_TOKEN:-}" ]]; then
            token=$(_installer_github_token) || return $?
            [[ ${#token} -le 8192 && "$token" != *[[:cntrl:]]* ]] || return 4
            escaped_token="${token//\\/\\\\}"; escaped_token="${escaped_token//\"/\\\"}"
        fi
        # Do not trust Content-Length as the only bound: older curl versions
        # cannot enforce --max-filesize for unknown-length/chunked bodies.
        # Ignore .curlrc, do not follow redirects, and never put credentials
        # in argv. An unavailable advisory response cannot authorize source.
        if ! {
            [[ -z "$token" ]] || printf 'header = "Authorization: Bearer %s"\n' "$escaped_token"
        } |
            curl -q --config - --silent --globoff --proto '=https' \
                --connect-timeout 10 --max-time 30 --max-filesize "$maximum" \
                -H 'Accept: application/vnd.github+json' -H 'Cache-Control: no-cache' \
                -H 'X-GitHub-Api-Version: 2022-11-28' \
                --user-agent 'dsr-installer' \
                "https://api.github.com/$endpoint" --output /dev/fd/3 \
                --write-out '%{http_code}' 3>&1 > "$destination.http" 2>/dev/null |
            head -c "$((maximum + 1))" > "$destination"; then
            transfer_statuses=("${PIPESTATUS[@]}")
            case "${transfer_statuses[1]:-0}" in 42|129|130|131|143) return 5 ;; esac
            return 8
        fi
        bytes=$(wc -c < "$destination" | tr -d '[:space:]') || return 1
        status=$(cat -- "$destination.http") || return 1
        [[ "$status" == 200 && "$bytes" =~ ^[0-9]+$ ]] && ((bytes <= maximum)) || return 8
    else
        return 4
    fi
)

_isb_freshness_get() {
    local endpoint="$1" destination="$2" prefer="$3" transport status
    local transports=(curl gh)
    [[ "$prefer" != true ]] || transports=(gh curl)
    for transport in "${transports[@]}"; do
        command -v "$transport" >/dev/null 2>&1 || continue
        status=0
        _isb_run 35 "$destination.$transport.log" _isb_freshness_request \
            "$transport" "$endpoint" "$destination" 2>/dev/null || status=$?
        if ((status == 0)) && [[ -f "$destination" && ! -L "$destination" ]] &&
           jq -es 'length == 1' "$destination" >/dev/null 2>&1; then
            return 0
        fi
        # An actual cancellation is not an unavailable API. Watchdog timeouts
        # do count as unavailable; their marker distinguishes the two cases.
        if ((status == 5)) && [[ ! -e "$destination.$transport.log.timeout" ]]; then
            return 5
        fi
    done
    return 8
}

# Print one decision about the latest release's distance from the default
# branch. Resolve tag and head to immutable commits BEFORE comparing, and use
# ahead_by/total_commits, never the length/last entry of a paginated commit list.
# API docs: https://docs.github.com/en/rest/commits/commits#compare-two-commits
# Usage: install_source_freshness owner/repo tag threshold new_dir [--prefer-gh]
# Stale means strictly MORE than threshold commits behind an ancestral head.
# Unavailable, malformed or divergent history is "unknown", never permission
# to compile. This helper does not fetch Git objects or execute repository code.
install_source_freshness() (
    local repo="${1:-}" tag="${2:-}" threshold="${3:-}" directory="${4:-}" prefer=false
    local threshold_pattern='^(0|[1-9][0-9]{0,5})$'
    [[ $# -eq 4 || ( $# -eq 5 && "$5" == --prefer-gh ) ]] || return 4
    [[ $# -ne 5 ]] || prefer=true
    [[ "$repo" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*$ &&
       "$tag" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ && "$tag" != null &&
       "$threshold" =~ $threshold_pattern ]] || return 4
    command -v jq >/dev/null 2>&1 || return 3
    _isb_freshness_unknown() {
        jq -nc --arg repo "$repo" --arg tag "$tag" --argjson threshold "$threshold" --arg reason "$1" \
            '{status:"unknown", repository:$repo, release_version:$tag, threshold:$threshold, reason:$reason}'
    }
    command -v ps >/dev/null 2>&1 || { _isb_freshness_unknown 'process watchdog unavailable'; return; }
    [[ -n "$directory" && ! -e "$directory" && ! -L "$directory" && "$directory" != */ ]] || return 4
    local parent name status=0 head base encoded_tag decision
    parent=$(dirname "$directory"); name=$(basename "$directory")
    _isb_name "$name" && [[ -d "$parent" && ! -L "$parent" ]] || return 4
    parent=$(cd "$parent" && pwd -P) || return 4
    directory="$parent/$name"
    umask 077
    mkdir "$directory" || return 1
    trap 'exit 5' HUP INT TERM
    # Omitted sha on list-commits means the repository's default branch, not
    # a hard-coded branch name or the default branch of a different repo.
    _isb_freshness_get "repos/$repo/commits?per_page=1" "$directory/head.json" "$prefer" || status=$?
    [[ "$status" != 5 ]] || return 5
    if ((status != 0)) || ! head=$(jq -er -s '
        if length == 1 and (.[0] | type == "array" and length == 1)
        then .[0][0].sha | select(type == "string" and (length == 40 or length == 64)
            and (test("[^0-9a-f]") | not))
        else empty end' "$directory/head.json" 2>/dev/null); then
        _isb_freshness_unknown 'default branch revision unavailable'; return
    fi
    # tags/ disambiguates a same-named branch; Get a commit peels annotated tags.
    encoded_tag=$(jq -nr --arg tag "tags/$tag" '$tag | @uri') || return 1
    status=0
    _isb_freshness_get "repos/$repo/commits/$encoded_tag" "$directory/base.json" "$prefer" || status=$?
    [[ "$status" != 5 ]] || return 5
    if ((status != 0)) || ! base=$(jq -er -s '
        if length == 1 then .[0].sha | select(type == "string" and (length == 40 or length == 64)
            and (test("[^0-9a-f]") | not))
        else empty end' "$directory/base.json" 2>/dev/null); then
        _isb_freshness_unknown 'release tag revision unavailable'; return
    fi
    status=0
    _isb_freshness_get "repos/$repo/compare/$base...$head?per_page=1" "$directory/compare.json" "$prefer" || status=$?
    [[ "$status" != 5 ]] || return 5
    if ((status != 0)); then
        _isb_freshness_unknown 'commit comparison unavailable'; return
    fi
    if ! decision=$(jq -ce -s --arg repo "$repo" --arg tag "$tag" --arg base "$base" --arg head "$head" \
        --argjson threshold "$threshold" '
        def count: type == "number" and floor == . and . >= 0 and . <= 1000000000;
        if length != 1 then error("multiple comparisons") else .[0] end |
        if type != "object" or .base_commit.sha != $base or
           (.ahead_by | count | not) or (.behind_by | count | not) or
           (.total_commits | count | not) or .total_commits != .ahead_by or
           .behind_by != 0 or .merge_base_commit.sha != $base or
           (if $head == $base then .status != "identical" or .ahead_by != 0
            else .status != "ahead" or .ahead_by <= 0 end)
        then error("incomplete, inconsistent or non-ancestral comparison")
        else {status:(if .ahead_by > $threshold then "stale" else "fresh" end),
              repository:$repo, release_version:$tag, release_commit:$base,
              head_commit:$head, commits_behind:.ahead_by, threshold:$threshold}
        end' "$directory/compare.json" 2>/dev/null); then
        _isb_freshness_unknown 'comparison is invalid or history is not ancestral'; return
    fi
    printf '%s\n' "$decision"
)

# A rustup proxy can exist without its selected compiler. Probe that compiler
# without granting rustup permission to install into the user's existing home.
_isb_probe_rust() (
    export RUSTUP_AUTO_INSTALL=0
    cd "$1" || return 4
    rustc -vV && cargo --version
)

# Read only the nearest repository-owned Rustup selector. Rustup gives the
# legacy filename precedence when both files exist. A small, deliberately
# conservative reader recognizes ordinary channel files; other TOML is left
# to private Rustup, never mistaken for an absent requirement.
_isb_rust_toolchain_requirement() (
    local tree="$1" root="${_ISB_CHECKOUT_ROOT:-$1}" cursor="$1" file='' channel='' kind=none status=0 candidate
    [[ "$tree" == "$root" || "$tree" == "$root/"* ]] || return 4
    while :; do
        for candidate in rust-toolchain rust-toolchain.toml; do
            if [[ -e "$cursor/$candidate" || -L "$cursor/$candidate" ]]; then
                [[ -f "$cursor/$candidate" && ! -L "$cursor/$candidate" ]] || return 4
                [[ -n "$file" ]] || file="$cursor/$candidate"
            fi
        done
        [[ -z "$file" && "$cursor" != "$root" ]] || break
        cursor="${cursor%/*}"; cursor="${cursor:-/}"
    done
    if [[ -n "$file" ]]; then
        if [[ -n "${_ISB_CHECKOUT_ROOT:-}" ]]; then
            _isb_source_committed_file "$root" "$file" >/dev/null || return 4
        fi
        channel=$(LC_ALL=C awk -v legacy="${file##*/}" '
            function trim(s) { sub(/^[ \t\r]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
            function clean(s,    i,c,q,out) {
                q=""; out=""
                if (index(s,"\"\"\"") || index(s,sq sq sq)) opaque=1
                for (i=1;i<=length(s);i++) {
                    c=substr(s,i,1)
                    if (q!="") {
                        if (c=="\\" && q=="\"") opaque=1
                        if (c==q) q=""
                    } else if (c=="#") break
                    else if (c=="\"" || c==sq) q=c
                    out=out c
                }
                if (q!="") opaque=1
                return trim(out)
            }
            function string(s,    q) {
                s=trim(s); q=substr(s,1,1)
                if ((q!="\"" && q!=sq) || length(s)<2 || substr(s,length(s),1)!=q) return ""
                s=substr(s,2,length(s)-2)
                if (s !~ /^[A-Za-z0-9][A-Za-z0-9._-]*$/) return ""
                return s
            }
            function strings(s,    q,n,value) {
                s=trim(s)
                if (substr(s,1,1)!="[" || substr(s,length(s),1)!="]") return 0
                s=trim(substr(s,2,length(s)-2))
                while (s!="") {
                    q=substr(s,1,1)
                    if (q!="\"" && q!=sq) return 0
                    n=index(substr(s,2),q)
                    if (!n) return 0
                    value=substr(s,1,n+1)
                    if (string(value)=="") return 0
                    s=trim(substr(s,n+2))
                    if (s=="") break
                    if (substr(s,1,1)!=",") return 0
                    s=trim(substr(s,2))
                }
                return 1
            }
            BEGIN { sq=sprintf("%c",39) }
            {
                if (index($0,"#")) comments=1
                line=clean($0); if (line=="") next
                lines++
                if (lines==1 && legacy=="rust-toolchain" && line ~ /^[A-Za-z0-9][A-Za-z0-9._-]*$/) {
                    old=line; next
                }
                if (old!="") { opaque=1; next }
                if (line=="[toolchain]") { if (section++) bad=1; next }
                if (section!=1) { opaque=1; next }
                if (line ~ /^channel[ \t]*=/) {
                    if (seen++) bad=1
                    sub(/^channel[ \t]*=[ \t]*/,"",line)
                    selected=string(line); if (selected=="") opaque=1
                } else if (line ~ /^path[ \t]*=/) bad=1
                else if (line ~ /^profile[ \t]*=/) {
                    if (profile_seen++) bad=1
                    sub(/^profile[ \t]*=[ \t]*/,"",line)
                    value=string(line); if (value!="minimal" && value!="default" && value!="complete") opaque=1
                } else if (line ~ /^(components|targets)[ \t]*=/) {
                    key=line; sub(/[ \t]*=.*/,"",key)
                    if (properties[key]++) bad=1
                    sub(/^[^=]*=[ \t]*/,"",line)
                    # Rustup must satisfy additional component/target requests;
                    # compiler version alone cannot establish their presence.
                    if (!strings(line) || line !~ /^\[[ \t]*\]$/) opaque=1
                } else opaque=1
            }
            END {
                if (bad || (old!="" && comments)) exit 4
                if (opaque) exit 1
                if (old!="") print old
                else if (seen==1) print selected
                else exit 1
            }
        ' "$file") || status=$?
        case "$status" in
            0)
                if [[ "$channel" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then kind=exact
                elif [[ "$channel" =~ ^(stable|beta|nightly)(-[0-9]{4}-[0-9]{2}-[0-9]{2})?$ ||
                        "$channel" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?(-beta(\.[0-9]+)?)?$ ]]; then kind=named
                else kind=opaque; fi ;;
            1) kind=opaque ;;
            *) _isb_log 'Unsupported or ambiguous committed Rust toolchain requirement'; return 4 ;;
        esac
    fi
    jq -nc --arg file "$file" --arg channel "$channel" --arg kind "$kind" \
        '{file:$file,channel:$channel,kind:$kind}'
)

# Selecting a named/dated channel requires Rustup dispatch, not a guess based
# on rustc commit-date (which is not the nightly distribution date). `which`
# does not install tools; activate the exact returned compiler directory only
# inside this source attempt. No Rustup settings or homes are modified.
_isb_rust_select_installed() (
    local channel="$1" output="$2" private_root="${3:-}" compiler cargo_path directory
    local -a arguments=(which)
    export RUSTUP_AUTO_INSTALL=0
    if [[ -n "$channel" ]]; then
        export RUSTUP_TOOLCHAIN="$channel"
        arguments+=(--toolchain "$channel")
    fi
    compiler=$(rustup "${arguments[@]}" rustc) || return $?
    cargo_path=$(rustup "${arguments[@]}" cargo) || return $?
    case "$(uname -s)" in
        MINGW*|MSYS*|CYGWIN*)
            compiler=$(cygpath -au -- "$compiler") || return 1
            cargo_path=$(cygpath -au -- "$cargo_path") || return 1 ;;
    esac
    [[ "$compiler" == /* && "$cargo_path" == /* && "$compiler" != *$'\n'* && "$cargo_path" != *$'\n'* &&
       -f "$compiler" && -x "$compiler" && -f "$cargo_path" && -x "$cargo_path" ]] || return 1
    directory="${compiler%/*}"
    [[ "${cargo_path%/*}" == "$directory" ]] || return 1
    [[ -z "$private_root" || "$directory" == "$private_root/toolchains/"* ]] || return 1
    printf '%s\n' "$directory" > "$output"
)

_isb_cargo_metadata_capture() {
    local -a arguments=(metadata --format-version=1 --no-deps --locked)
    [[ "${3:-false}" != true ]] || arguments+=(--offline)
    cargo "${arguments[@]}" --manifest-path "$1" > "$2"
}

# Return 0 for a compatible compiler, 1 when a private replacement can help,
# and a terminal/configuration status for an unsafe source or cancelled probe.
# Cargo resolves package/workspace inheritance. Reuse the same selected
# executable providers as compilation, ignoring unrelated workspace packages.
_isb_rust_compatible() (
    local tree="$1" output="$2" limit="$3" requirement="$4" selection="$5" private="$6" selected="$7"
    local kind channel version minimum package windows names manifest metadata status=0 path
    local compiler_log="${8:-$output/compiler.log}"
    export RUSTUP_AUTO_INSTALL=0
    kind=$(jq -r '.kind' <<< "$requirement") || return 4
    channel=$(jq -r '.channel' <<< "$requirement") || return 4
    [[ "$private" == true || "$kind" != opaque ]] || return 1
    [[ "$private" == true || "$kind" != named || "$selected" == true ]] || return 1
    mkdir "$output" || return 1
    if [[ "$private" == true && "$kind" == opaque ]]; then
        _isb_private_rust_selection() {
            cd "$tree" || return 4
            _isb_rust_select_installed '' "$output/private-selection.path" "$RUSTUP_HOME"
        }
        _isb_run "$limit" "$output/private-selection.log" _isb_private_rust_selection || status=$?
        ((status != 5 && status < 128)) || return 5
        ((status == 0)) || return 1
    fi
    _isb_run "$limit" "$compiler_log" _isb_probe_rust "$tree" || status=$?
    ((status != 5 && status < 128)) || return 5
    ((status == 0)) || return 1
    version=$(sed -n 's/^rustc \([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)\([-+ ][^[:cntrl:]]*\)\{0,1\}$/\1/p' "$compiler_log")
    if [[ "$kind" == exact ]]; then
        # An exact stable pin cannot be satisfied by a nightly/beta compiler
        # with the same numeric version, nor by a newer stable release.
        [[ "$version" == "$channel" ]] && grep -Eq "^rustc ${channel//./\\.}( |$)" "$compiler_log" || return 1
    fi
    [[ -n "$selection" ]] || return 0
    jq -e 'type == "object" and (.package | type == "string") and
        (.windows | type == "boolean") and (.names | type == "array" and length > 0 and
        all(.[]; type == "string" and length > 0))' <<< "$selection" >/dev/null || return 4
    package=$(jq -r '.package' <<< "$selection") || return 4
    windows=$(jq -r '.windows' <<< "$selection") || return 4
    names=$(jq -c '.names' <<< "$selection") || return 4
    manifest="$tree/Cargo.toml"
    if $windows; then manifest=$(cygpath -am "$manifest") || return 4; fi
    metadata="$output/cargo-metadata.json"
    _isb_run "$limit" "$output/cargo-metadata.log" _isb_cargo_metadata_capture "$manifest" "$metadata" true || status=$?
    ((status != 5 && status < 128)) || return 5
    # Older Cargo may not understand a committed edition or inherited field.
    # One authorized bootstrap may retry metadata; its result is checked again.
    ((status == 0)) || return 1
    _isb_cargo_source_context "${_ISB_CHECKOUT_ROOT:-$tree}" "$tree" "$output" "$limit" \
        "$package" "$windows" "$names" "$metadata" || return $?
    minimum=$(jq -ers --slurpfile context "$output/cargo-sources.json" '
        if length != 1 then error("invalid Cargo metadata") else .[0] end |
        [$context[0].providers[].package_id] as $ids |
        [.packages[] | select(.id as $id | $ids | index($id) != null)] |
        map(.rust_version // null) |
        if all(.[]; . == null or (type == "string" and test("^(0|[1-9][0-9]*)(\\.(0|[1-9][0-9]*)){0,2}$")))
        then map(select(. != null) | split(".") | map(tonumber) | . + [0,0] | .[0:3]) |
            if length == 0 then "" else max | map(tostring) | join(".") end
        else error("invalid selected Rust version requirement") end
    ' "$metadata") || return 4
    if [[ -z "$minimum" ]]; then
        # Cargo before 1.56 can omit rust_version while ignoring that manifest
        # field. Do not misread an unrecognized declaration as no requirement.
        jq -r --slurpfile context "$output/cargo-sources.json" '
            [$context[0].providers[].package_id] as $ids |
            .packages[] | select(.id as $id | $ids | index($id) != null) |
            select(has("rust_version") | not) | .manifest_path
        ' "$metadata" > "$output/legacy-manifests" || return 4
        while IFS= read -r path; do
            if $windows; then path=$(cygpath -au -- "$path") || return 4; fi
            if LC_ALL=C grep -q 'rust-version' "$path"; then return 1; fi
        done < "$output/legacy-manifests"
        return 0
    fi
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    _tc_version_ge "$version" "$minimum" || {
        _isb_log "Installed Rust $version is older than the selected package requirement $minimum"
        return 1
    }
)

# Inspect the installed Go compiler without letting Go download another one,
# adopt an ambient workspace, or consult a user-written Go environment file.
_isb_probe_go() (
    export GOENV=off GOWORK=off GOTOOLCHAIN=local GOFLAGS='' GO111MODULE=on GOTELEMETRY=off
    cd "$1" || return 4
    go version
)

_isb_probe_bun() (
    local expected="$2" observed
    cd "$1" || return 4
    observed=$(bun --version) || return $?
    [[ "$observed" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && ( -z "$expected" || "$observed" == "$expected" ) ]] || return 1
    _tc_bun_check_engine bun "$3"
)

# Activate an explicitly requested bootstrap when a compiler is unavailable,
# or when an installed compiler cannot satisfy the pinned source requirements.
# This runs inside _isb_compile's subshell, so PATH and language homes never
# escape the source attempt or replace the caller's installed toolchain.
_isb_prepare_toolchain() {
    local language="$1" tree="$2" output="$3" limit="$4" command root bin source_dir status=0
    local go_requirements='' rust_selection='' installed=false required observed version
    local rust_requirement='' rust_kind='' rust_channel='' rust_selected=false
    local go_version_pattern='^go version go([1-9][0-9]*\.[0-9]+\.[0-9]+|1\.([0-9]|1[0-9]|20)) [a-z0-9]+/[a-z0-9]+$'
    local -a bootstrap_options=(--allow-install)
    case "$language" in
        go) go_requirements="${5:-}" ;;
        rust) rust_selection="${5:-}" ;;
        *) [[ -z "${5:-}" ]] || return 4 ;;
    esac
    [[ -z "$go_requirements" ]] || bootstrap_options+=(--go-requirements "$go_requirements")
    case "$language" in rust) command=cargo ;; go) command=go ;; *) command=bun ;; esac
    if [[ "$language" == rust ]]; then
        if ! declare -F _tc_version_ge >/dev/null 2>&1 || ! declare -F toolchain_bootstrap >/dev/null 2>&1; then
            source_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || return 3
            [[ -f "$source_dir/toolchain_detect.sh" && ! -L "$source_dir/toolchain_detect.sh" ]] || return 3
            # shellcheck source=SCRIPTDIR/toolchain_detect.sh
            source "$source_dir/toolchain_detect.sh" || return 3
        fi
        rust_requirement=$(_isb_rust_toolchain_requirement "$tree") || return $?
        rust_kind=$(jq -r '.kind' <<< "$rust_requirement") || return 4
        rust_channel=$(jq -r '.channel' <<< "$rust_requirement") || return 4
        if [[ "$rust_kind" == exact || "$rust_kind" == named ]]; then
            # Source-owned channel selection outranks an ambient Rustup override
            # for the entire attempt, without changing the caller's environment.
            export RUSTUP_TOOLCHAIN="$rust_channel" RUSTUP_AUTO_INSTALL=0
        elif [[ "$rust_kind" == opaque ]]; then
            unset RUSTUP_TOOLCHAIN
        fi
        if [[ "$rust_kind" == named ]] && command -v rustup >/dev/null 2>&1; then
            _isb_run "$limit" "$output/toolchain-selection.log" _isb_rust_select_installed \
                "$rust_channel" "$output/toolchain-selection.path" || status=$?
            ((status != 5 && status < 128)) || return 5
            if ((status == 0)); then
                bin=$(cat "$output/toolchain-selection.path") || return 1
                export PATH="$bin:$PATH"
                hash -r
                rust_selected=true
            fi
            status=0
        fi
    fi
    if command -v "$command" >/dev/null 2>&1 &&
       { [[ "$language" != rust ]] || command -v rustc >/dev/null 2>&1; }; then
        installed=true
        # Compiler-install consent controls replacement. Every installed
        # compiler must satisfy the committed requirements before repository
        # code or dependency installation can run.
        if [[ "$language" == rust ]]; then
            _isb_rust_compatible "$tree" "$output/toolchain-existing" "$limit" "$rust_requirement" \
                "$rust_selection" false "$rust_selected" "$output/toolchain-probe.log" || status=$?
            ((status != 0)) || return 0
            ((status != 5 && status < 128)) || return 5
            ((status == 1)) || return "$status"
            if [[ "${_ISB_INSTALL_TOOLCHAIN:-false}" != true ]]; then
                _isb_log 'The existing Rust commands cannot satisfy the selected source requirements; install a compatible compiler or opt in with --install-toolchain'
                return 3
            fi
            _isb_log 'The existing Rust commands cannot satisfy the selected source requirements; preparing an isolated toolchain'
            status=0
        fi
    fi
    if [[ "${_ISB_INSTALL_TOOLCHAIN:-false}" != true && "$installed" != true ]]; then
        _isb_log "Missing $command; --install-toolchain permits an isolated compiler for this build"
        return 3
    fi
    if ! declare -F toolchain_bootstrap >/dev/null 2>&1 ||
       { [[ "$language" == go ]] && ! declare -F _tc_go_required_version >/dev/null 2>&1; } ||
       { [[ "$command" == bun ]] && ! declare -F _tc_bun_requirements >/dev/null 2>&1; }; then
        source_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || return 3
        [[ -f "$source_dir/toolchain_detect.sh" && ! -L "$source_dir/toolchain_detect.sh" ]] || return 3
        # shellcheck source=SCRIPTDIR/toolchain_detect.sh
        source "$source_dir/toolchain_detect.sh" || return 3
    fi
    if $installed && [[ "$language" == go ]]; then
        # The same committed requirement selects both admission and bootstrap.
        # A toolchain preference is a minimum for an existing installation;
        # preserve a newer compiler rather than downloading a downgrade.
        required=$(_tc_go_required_version "${go_requirements:-$tree/go.mod}") || return $?
        _isb_run "$limit" "$output/toolchain-probe.log" _isb_probe_go "$tree" || status=$?
        ((status != 5 && status < 128)) || return 5
        if ((status == 0)); then
            observed=$(cat "$output/toolchain-probe.log") || return 1
            # Before Go 1.21 initial releases omitted the patch component.
            # A modern two-component version identifies an unreleased compiler.
            if [[ "$observed" =~ $go_version_pattern ]]; then
                version="${BASH_REMATCH[1]}"
                required="${required#go}"
                [[ "$version" == *.*.* ]] || version+=.0
                [[ "$required" == *.*.* ]] || required+=.0
                if _tc_version_ge "$version" "$required"; then
                    return 0
                fi
                _isb_log "Installed Go $version is older than the pinned requirement $required"
            else
                _isb_log 'The existing Go command did not identify a released compiler'
            fi
        else
            _isb_log 'The existing Go command is unavailable'
        fi
        if [[ "${_ISB_INSTALL_TOOLCHAIN:-false}" != true ]]; then
            _isb_log 'The existing Go compiler cannot satisfy the selected source requirements; install a compatible compiler or opt in with --install-toolchain'
            return 3
        fi
    elif $installed && [[ "$command" == bun ]]; then
        local requirements engine
        requirements=$(_tc_bun_requirements "$tree") || return $?
        required=$(jq -r '.version' <<< "$requirements") || return 4
        engine=$(jq -r '.engine' <<< "$requirements") || return 4
        _isb_run "$limit" "$output/toolchain-probe.log" _isb_probe_bun "$output" "$required" "$engine" || status=$?
        ((status != 0)) || return 0
        ((status != 5 && status < 128)) || return 5
        if [[ "${_ISB_INSTALL_TOOLCHAIN:-false}" != true ]]; then
            _isb_log 'The existing Bun compiler cannot satisfy the selected package.json; install a compatible compiler or opt in with --install-toolchain'
            return 3
        fi
        _isb_log 'The existing Bun compiler cannot satisfy the selected package.json; preparing an isolated toolchain'
    fi
    root="$output/toolchain"
    _isb_log "Preparing a private $language toolchain; existing installations and profiles are preserved"
    _isb_run "$limit" "$output/toolchain.log" toolchain_bootstrap \
        "$language" "$tree" "$root" "${bootstrap_options[@]}" || return $?
    [[ "$language" != typescript ]] || language=bun
    case "$language" in rust) bin="$root/cargo/bin" ;; go) bin="$root/go/bin" ;; bun) bin="$root/bun/bin" ;; esac
    [[ -f "$root/receipt.json" && ! -L "$root/receipt.json" && -d "$bin" && ! -L "$bin" ]] || return 7
    jq -es --arg root "$root" --arg bin "$bin" --arg language "$language" '
        length == 1 and (.[0] | .schema_version == 1 and .method == "isolated-bootstrap" and
        .root == $root and .bin_dir == $bin and .language == $language and
        (.version | type == "string" and length > 0) and
        (.distribution_url | type == "string" and startswith("https://")) and
        (.distribution_sha256 | type == "string" and test("^[0-9a-f]{64}$")) and
        ((.rustup_toolchain // "") == "" or .rustup_toolchain == "stable"))
    ' "$root/receipt.json" >/dev/null || return 7
    export PATH="$bin:$PATH"
    hash -r
    case "$language" in
        rust)
            # Bootstrap runs in its own supervised subshell. Reapply its
            # private Rustup policy here before probing/using the installed
            # proxies, rather than restoring inherited mode/trace overrides.
            _tc_private_rust_environment "$root" || return $?
            if [[ "$(jq -r '.rustup_toolchain // ""' "$root/receipt.json")" == stable ]]; then
                export RUSTUP_TOOLCHAIN=stable
            fi
            _isb_rust_compatible "$tree" "$output/toolchain-ready" "$limit" "$rust_requirement" \
                "$rust_selection" true true "$output/toolchain-ready-probe.log" || status=$?
            if ((status != 0)); then
                ((status != 5 && status < 128)) || return 5
                ((status != 1)) || status=7
                _isb_log 'The private Rust compiler does not satisfy the selected source requirements'
                return "$status"
            fi
            ;;
        go)
            export GOROOT="$root/go" GOPATH="$root/go-work" GOCACHE="$root/go-cache"
            ;;
        bun)
            export BUN_INSTALL="$root/bun" BUN_INSTALL_CACHE_DIR="$root/bun/cache"
            ;;
    esac
}

# Resolve every Go/Bun entry before a compiler or dependency install can run.
# An explicit entry selects only the primary. Companions must have their own
# conventional Go command directory or package.json bin declaration; a missing
# companion must never fall back to building the primary a second time.
_isb_source_entries() (
    local language="$1" tree="$2" binary="$3" entry="$4"
    shift 4
    local settings='' subdir=. mapped
    if [[ ${1:-} == --go-packages ]]; then
        [[ "$language" == go && $# -ge 3 ]] || return 4
        settings=$2; subdir=$3; shift 3
        _isb_relative_path "$subdir" || return 4
    fi
    local name source_name selected primary windows=false
    local -a entries=()
    case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) windows=true ;; esac
    binary=$(_isb_binary_name "$binary") || return 4
    for name in "$@"; do
        name=$(_isb_binary_name "$name") || return 4
        primary=false
        if [[ "$name" == "$binary" ]] || { $windows && [[ "${name,,}" == "${binary,,}" ]]; }; then
            primary=true
        fi
        source_name="$name"
        $windows && source_name="${source_name%.exe}"
        selected=''
        $primary && selected="$entry"
        if [[ -n "$settings" && -z "$selected" ]]; then
            mapped=$(jq -er --arg name "$source_name" --argjson primary "$primary" '
                .packages[$name] // (if $primary then .main else null end) // ""
                | select(type == "string")' <<< "$settings") || return 4
            if [[ -n "$mapped" ]]; then
                [[ "$mapped" == . || "$mapped" == ./* ]] || return 4
                selected="${mapped#./}"
                _isb_relative_path "$selected" && [[ "$selected" != *...* ]] || return 4
                if [[ "$subdir" != . ]]; then
                    case "$selected" in
                        "$subdir") selected=. ;;
                        "$subdir/"*) selected="${selected#"$subdir"/}" ;;
                        *) _isb_log "Go package $mapped is outside source_subdir $subdir"; return 4 ;;
                    esac
                fi
            fi
        fi
        if [[ -z "$selected" ]]; then
            case "$language" in
                bash) selected="$source_name" ;;
                go)
                    selected="cmd/$source_name"
                    if $primary && [[ ! -e "$tree/$selected" && ! -L "$tree/$selected" ]]; then
                        selected=.
                    fi
                    ;;
                bun|typescript)
                    selected=$(jq -er --arg binary "$source_name" --argjson primary "$primary" '
                        .bin | if type == "object" then .[$binary]
                        elif type == "string" and $primary then . else empty end |
                        select(type == "string" and length > 0)
                    ' "$tree/package.json") || {
                        _isb_log "Bun source entry is missing for $name; declare package.json bin.$source_name"
                        return 4
                    }
                    selected="${selected#./}"
                    ;;
                *) return 4 ;;
            esac
        fi
        if ! _isb_path_in_tree "$tree" "$selected"; then
            _isb_log "Missing or unsafe source entry for $name: $selected"
            return 4
        fi
        case "$language" in
            go) [[ -d "$tree/$selected" ]] || {
                _isb_log "Go source entry for $name must be a package directory: $selected"; return 4;
            } ;;
            *) [[ -f "$tree/$selected" ]] || {
                _isb_log "Source entry for $name must be a regular file: $selected"; return 4;
            } ;;
        esac
        entries+=("$selected")
    done
    printf '%s\n' "${entries[@]}"
)

# Resolve Go's relative use/replace directories without letting a lexical '..'
# cross the fetched checkout, or a symlink change what that boundary means.
# In particular, checking only realpath's final answer would admit a linked
# ancestor that happened to return to the checkout later in the path.
_isb_go_directory() (
    local root="$1" base="$2" reference="$3" cursor="$1" path part
    [[ -d "$root" && ! -L "$root" && "$root" == /* &&
       ( "$base" == "$root" || "$base" == "$root/"* ) &&
       -n "$reference" && "$reference" != /* && "$reference" != *\\* &&
       "$reference" != *:* && "$reference" != *[[:cntrl:]]* ]] || return 4
    path="${base#"$root"}"
    path="${path#/}"
    for path in "$path" "$reference"; do
        while [[ -n "$path" ]]; do
            part="${path%%/*}"
            if [[ "$path" == */* ]]; then path="${path#*/}"; else path=''; fi
            case "$part" in
                ''|.) continue ;;
                ..) [[ "$cursor" != "$root" ]] || return 4; cursor="${cursor%/*}" ;;
                *)
                    [[ "${part,,}" != .git ]] || return 4
                    cursor="$cursor/$part"
                    [[ -d "$cursor" && ! -L "$cursor" ]] || return 4
                    ;;
            esac
        done
    done
    printf '%s\n' "$cursor"
)

# The compiler supplies syntax and package identity. Git supplies authority:
# source manifests and locks must be unchanged regular blobs from the fetched
# commit, never ambient or generated inputs.
_isb_source_committed_file() {
    local root="$1" path="$2" required_mode="${3:-}" relative row mode type oid rest actual hash attributes filter
    [[ "$path" == "$root/"* && -f "$path" && ! -L "$path" ]] || return 4
    relative="${path#"$root"/}"
    local reference=HEAD owner owner_path
    if [[ -n "${_ISB_SOURCE_GRAPH:-}" && "$root" == "${_ISB_CHECKOUT_ROOT:-}" ]]; then
        # ls-tree cannot walk through a gitlink. Resolve the longest recorded
        # parent path, and read metadata from that child's original commit,
        # never from a new repository or HEAD introduced by a build script.
        owner=$(jq -cer --arg path "$relative" '
            [.[] | .path as $prefix | select($prefix == "" or ($path | startswith($prefix + "/")))] |
            max_by(.path | length)' <<< "$_ISB_SOURCE_GRAPH") || return 4
        owner_path=$(jq -r '.path' <<< "$owner") || return 4
        reference=$(jq -r '.source_commit' <<< "$owner") || return 4
        if [[ -n "$owner_path" ]]; then
            _isb_path_in_tree "$root" "$owner_path" || return 4
            root="$root/$owner_path"; relative="${path#"$root"/}"
        fi
    fi
    local -a context=(-C "$root" -c "core.worktree=$root")
    row=$(_isb_git "${context[@]}" --literal-pathspecs ls-tree "$reference" -- "$relative") || return 4
    [[ -n "$row" && "$row" != *$'\n'* ]] || return 4
    IFS=$' \t' read -r mode type oid rest <<< "$row"
    [[ "$type" == blob && ( "$mode" == 100644 || "$mode" == 100755 ) &&
       ( "$oid" =~ ^[0-9a-f]{40}$ || "$oid" =~ ^[0-9a-f]{64}$ ) ]] || return 4
    [[ -z "$required_mode" || "$mode" == "$required_mode" ]] || return 4
    actual=$(_isb_git "${context[@]}" hash-object --no-filters -- "$path") || return 4
    if [[ "$actual" != "$oid" ]]; then
        # A script is the installed executable itself. Its bytes must match
        # the pinned blob even when Git would normalize an expanded checkout.
        [[ "$required_mode" != 100755 ]] || return 4
        # A normal checkout can apply core.autocrlf or tracked text/eol
        # attributes. Let Git perform that normalization, but disable the
        # selected external filter driver before hashing: metadata admission
        # must not execute a clean/process hook. The receipt still hashes the
        # actual checkout bytes that Go parses, including their line endings.
        attributes=$(_isb_git "${context[@]}" --literal-pathspecs check-attr filter -- "$relative") || return 4
        [[ "$attributes" != *$'\n'* && "$attributes" == *': filter: '* ]] || return 4
        filter="${attributes#*: filter: }"
        [[ "$filter" =~ ^[A-Za-z0-9_/-][A-Za-z0-9._/-]*$ ]] || return 4
        actual=$(_isb_git "${context[@]}" -c "filter.$filter.clean=" -c "filter.$filter.process=" \
            -c "filter.$filter.required=false" hash-object --path="$relative" -- "$path") || return 4
    fi
    [[ "$actual" == "$oid" ]] || return 4
    # Empty committed go.sum files are valid; payload hashing intentionally
    # requires nonempty executables, so use the metadata boundary here.
    if command -v sha256sum >/dev/null 2>&1; then hash=$(sha256sum < "$path") || return 1
    elif command -v shasum >/dev/null 2>&1; then hash=$(shasum -a 256 < "$path") || return 1
    else return 3; fi
    hash="${hash%% *}"
    [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || return 1
    printf '%s\n' "$hash"
}

# Compiler-independent selection is shared with isolated bootstrap: a fresh
# machine must choose its compiler from the same committed workfile that the
# eventual Go invocation will use. Never inspect an ambient parent workspace.
# Go itself still parses the complete file after a compiler is available.
_isb_go_requirements() (
    local root="$1" tree="$2" cursor="$2" relative selected='' module=''
    relative="${tree#"$root"/}"; [[ "$tree" != "$root" ]] || relative=.
    _isb_go_directory "$root" "$root" "$relative" >/dev/null 2>&1 || {
        _isb_log 'Go build directory escapes the fetched checkout'; return 4;
    }
    while :; do
        if [[ -e "$cursor/go.work" || -L "$cursor/go.work" ]]; then
            selected="$cursor/go.work"
            break
        fi
        if [[ -z "$module" && ( -e "$cursor/go.mod" || -L "$cursor/go.mod" ) ]]; then
            module="$cursor/go.mod"
        fi
        [[ "$cursor" != "$root" ]] || break
        cursor="${cursor%/*}"
    done
    [[ -n "$selected" ]] || selected="$module"
    [[ -n "$selected" ]] || { _isb_log 'No go.work or go.mod within the fetched checkout'; return 4; }
    _isb_source_committed_file "$root" "$selected" >/dev/null || {
        _isb_log "The selected ${selected##*/} must be an unchanged committed regular file"; return 4;
    }
    printf '%s\n' "$selected"
)

# Select one committed workspace, or the existing standalone module. Only
# main modules contribute replacement rules: Go ignores replace directives in
# dependency modules, including modules selected by a local replacement.
_isb_go_context() (
    set -o pipefail
    local root="$1" tree="$2" output="$3" limit="$4" requirements work='' work_dir=''
    local work_hash='' parsed paths module_root relative module_path module_hash sum_file status=0
    local index=0 document scope row old version replacement replacement_version key identity hash
    local replacement_module replacement_relative vendor=false vendor_hash='' mod=readonly
    local -a module_roots=() documents=() scopes=()
    local -A seen_paths=() seen_modules=() workspace_replaces=() replacements=()
    export GOENV=off GOFLAGS='' GOWORK=off GOTOOLCHAIN=local GO111MODULE=on GOTELEMETRY=off
    requirements=$(_isb_go_requirements "$root" "$tree") || return $?
    if [[ "${requirements##*/}" == go.work ]]; then
        work="$requirements"; work_dir="${work%/*}"
        work_hash=$(_isb_source_committed_file "$root" "$work") || return 4
        _isb_run "$limit" "$output/go-workspace.log" go work edit -json "$work" || {
            status=$?; [[ "$status" != 5 ]] || return 5; return 4;
        }
        if ! jq -es 'length == 1 and (.[0] | type == "object" and
            (.Use | type == "array" and length > 0 and all(.[];
                type == "object" and (.DiskPath | type == "string" and length > 0 and
                (test("[[:cntrl:]]") | not)))))' "$output/go-workspace.log" >/dev/null; then
            _isb_log 'Go workspace must select at least one literal module directory'; return 4
        fi
        paths=$(jq -r '.Use[].DiskPath' "$output/go-workspace.log") || return 4
        while IFS= read -r relative; do
            module_root=$(_isb_go_directory "$root" "$work_dir" "$relative") || {
                _isb_log "Go workspace module escapes the checkout or traverses a link: $relative"; return 4;
            }
            module_roots+=("$module_root")
        done <<< "$paths"
        documents+=("$output/go-workspace.log"); scopes+=("$work_dir")
    fi
    if [[ -z "$work" ]]; then
        work_dir="${requirements%/*}"
        module_roots=("$work_dir")
    elif [[ -e "$work.sum" || -L "$work.sum" ]]; then
        _isb_source_committed_file "$root" "$work.sum" >/dev/null || {
            _isb_log 'go.work.sum must be an unchanged committed regular file'; return 4;
        }
    fi
    : > "$output/go-modules.jsonl" || return 1
    : > "$output/go-replacements.jsonl" || return 1
    for module_root in "${module_roots[@]}"; do
        relative="${module_root#"$root"/}"; [[ "$module_root" != "$root" ]] || relative=.
        [[ -z "${seen_paths[$relative]:-}" ]] || { _isb_log 'Go workspace repeats a module directory'; return 4; }
        seen_paths[$relative]=1
        module_hash=$(_isb_source_committed_file "$root" "$module_root/go.mod") || {
            _isb_log "Go module requires an unchanged committed regular go.mod: $relative"; return 4;
        }
        sum_file="$module_root/go.sum"
        if [[ -e "$sum_file" || -L "$sum_file" ]]; then
            _isb_source_committed_file "$root" "$sum_file" >/dev/null || {
                _isb_log "Go module checksum file is not an unchanged committed regular file: $relative"; return 4;
            }
        fi
        parsed="$output/go-module-$index.log"; index=$((index + 1))
        _isb_run "$limit" "$parsed" go mod edit -json "$module_root/go.mod" || {
            status=$?; [[ "$status" != 5 ]] || return 5; return 4;
        }
        module_path=$(jq -ers 'if length == 1 then .[0].Module.Path |
            select(type == "string" and length > 0 and (test("[[:cntrl:]]") | not))
            else empty end' "$parsed") || { _isb_log "Invalid Go module identity: $relative"; return 4; }
        [[ -z "${seen_modules[$module_path]:-}" ]] || { _isb_log "Go workspace repeats module identity: $module_path"; return 4; }
        seen_modules[$module_path]=1
        jq -nc --arg path "$relative" --arg module "$module_path" --arg hash "$module_hash" \
            '{path:$path,module_path:$module,go_mod_sha256:$hash}' >> "$output/go-modules.jsonl" || return 1
        documents+=("$parsed"); scopes+=("$module_root")
    done
    if [[ -e "$work_dir/vendor" || -L "$work_dir/vendor" ]]; then
        _isb_go_directory "$root" "$work_dir" vendor >/dev/null || {
            _isb_log 'Selected Go vendor directory must stay inside the checkout without links'; return 4;
        }
        document="$work_dir/vendor/modules.txt"
        [[ ! -L "$document" && ( ! -e "$document" || -f "$document" ) ]] || return 4
        if [[ -z "$work" ]]; then
            # Preserve standalone module vendoring, including legacy vendor
            # directories without a modules.txt when Go itself admits them.
            if [[ -e "$document" ]]; then
                vendor_hash=$(_isb_source_committed_file "$root" "$document") || return 4
            fi
            vendor=true; mod=vendor
        elif [[ -f "$document" ]] && head -c 512 "$document" | jq -eRs '
            split("\n")[0] | if startswith("## ") then .[3:] | split(";") |
            any(.[]; gsub("^[[:space:]]+|[[:space:]]+$"; "") == "workspace")
            else false end' >/dev/null; then
            # Go ignores a member module's vendor tree and a legacy module
            # vendor at the workspace root. Match its workspace annotation
            # before choosing vendor mode, rather than forcing an invalid one.
            vendor_hash=$(_isb_source_committed_file "$root" "$document") || return 4
            vendor=true; mod=vendor
        fi
    fi
    # Explicit vendor mode reads the committed vendor tree, not the original
    # directories named by replace rules. Those originals need not exist in a
    # self-contained clone. Go still checks vendor consistency before building;
    # the caller rechecks all tracked source bytes after the complete family.
    if [[ "$mod" != vendor ]]; then
    for index in "${!documents[@]}"; do
        document="${documents[$index]}"; scope="${scopes[$index]}"
        if ! jq -es 'length == 1 and (.[0] | (.Replace // []) | type == "array" and all(.[];
            (.Old.Path | type == "string" and length > 0 and (test("[[:cntrl:]]") | not)) and
            ((.Old.Version // "") | type == "string" and (test("[[:cntrl:]]") | not)) and
            (.New.Path | type == "string" and length > 0 and (test("[[:cntrl:]]") | not)) and
            ((.New.Version // "") | type == "string" and (test("[[:cntrl:]]") | not))))' "$document" >/dev/null; then
            _isb_log 'Invalid Go replacement selection'; return 4
        fi
        paths=$(jq -c '(.Replace // [])[]' "$document") || return 4
        while IFS= read -r row; do
            [[ -n "$row" ]] || continue
            old=$(jq -r '.Old.Path' <<< "$row") || return 4
            version=$(jq -r '.Old.Version // ""' <<< "$row") || return 4
            replacement=$(jq -r '.New.Path' <<< "$row") || return 4
            replacement_version=$(jq -r '.New.Version // ""' <<< "$row") || return 4
            key="$old@$version"
            if [[ -n "$work" && "$document" == "$output/go-workspace.log" ]]; then
                [[ -z "${workspace_replaces[$key]:-}" ]] || { _isb_log 'Repeated Go workspace replacement'; return 4; }
                workspace_replaces[$key]=1
            elif [[ -n "${workspace_replaces[$old@]:-}" || -n "${workspace_replaces[$key]:-}" ]]; then
                continue
            fi
            # An exact workspace override does not erase a module wildcard:
            # other dependency versions could still select that directory.
            # Keep it confined even when the current graph might not use it;
            # admission does not resolve an external graph to prove absence.
            if [[ -n "$replacement_version" ]]; then
                identity="module:$replacement@$replacement_version"
            else
                replacement=$(_isb_go_directory "$root" "$scope" "$replacement") || {
                    _isb_log "Local Go replacement escapes the checkout or traverses a link: $old"; return 4;
                }
                identity="directory:$replacement"
            fi
            if [[ -n "${replacements[$key]:-}" ]]; then
                [[ "${replacements[$key]}" == "$identity" ]] || { _isb_log "Conflicting Go replacement: $old"; return 4; }
                continue
            fi
            replacements[$key]="$identity"
            [[ -z "$replacement_version" ]] || continue
            hash=$(_isb_source_committed_file "$root" "$replacement/go.mod") || {
                _isb_log "Local Go replacement requires a committed regular go.mod: $old"; return 4;
            }
            if [[ -e "$replacement/go.sum" || -L "$replacement/go.sum" ]]; then
                _isb_source_committed_file "$root" "$replacement/go.sum" >/dev/null || return 4
            fi
            parsed="$output/go-replacement-${#replacements[@]}.log"
            _isb_run "$limit" "$parsed" go mod edit -json "$replacement/go.mod" || {
                status=$?; [[ "$status" != 5 ]] || return 5; return 4;
            }
            replacement_module=$(jq -ers 'if length == 1 then .[0].Module.Path |
                select(type == "string" and length > 0 and (test("[[:cntrl:]]") | not))
                else empty end' "$parsed") || return 4
            replacement_relative="${replacement#"$root"/}"; [[ "$replacement" != "$root" ]] || replacement_relative=.
            jq -nc --arg module "$old" --arg version "$version" --arg path "$replacement_relative" \
                --arg replacement "$replacement_module" --arg hash "$hash" \
                '{module_path:$module,version:$version,path:$path,replacement_module_path:$replacement,go_mod_sha256:$hash}' \
                >> "$output/go-replacements.jsonl" || return 1
        done <<< "$paths"
    done
    fi
    relative="${work#"$root"/}"
    jq -nc --arg work "${work:-off}" --arg path "$relative" --arg hash "$work_hash" --arg mod "$mod" \
        --argjson vendor "$vendor" --arg vendor_hash "$vendor_hash" --slurpfile modules "$output/go-modules.jsonl" \
        --slurpfile replacements "$output/go-replacements.jsonl" \
        '({local_replacements:$replacements,vendor:$vendor} +
          (if $vendor_hash != "" then {vendor_modules_sha256:$vendor_hash} else {} end)) as $evidence |
         {gowork:$work,mod:$mod} +
          (if $work == "off" then {go_module:($modules[0] + $evidence)}
           else {go_workspace:({path:$path,sha256:$hash,modules:$modules} + $evidence)} end)' \
        > "$output/go-context.json"
)

# Select a locked project without walking outside the fetched checkout. Bun
# itself subsequently confirms that the selected package belongs to this root;
# a nearby unrelated lockfile is not sufficient workspace authority.
_isb_bun_dependency_root() (
    local root="$1" tree="$2" cursor="$2" relative lock found=false
    relative="${tree#"$root"/}"; [[ "$tree" != "$root" ]] || relative=.
    _isb_path_in_tree "$root" "$relative" && [[ -d "$tree" ]] || return 4
    while :; do
        found=false
        for lock in bun.lock bun.lockb; do
            if [[ -e "$cursor/$lock" || -L "$cursor/$lock" ]]; then
                [[ -f "$cursor/$lock" && ! -L "$cursor/$lock" ]] || return 4
                [[ -z "${_ISB_CHECKOUT_ROOT:-}" ]] ||
                    _isb_source_committed_file "$root" "$cursor/$lock" >/dev/null || return 4
                found=true
            fi
        done
        if $found; then
            [[ -f "$cursor/package.json" && ! -L "$cursor/package.json" ]] || return 4
            [[ -z "${_ISB_CHECKOUT_ROOT:-}" ]] ||
                _isb_source_committed_file "$root" "$cursor/package.json" >/dev/null || return 4
            if [[ "$cursor" != "$tree" ]]; then
                jq -es 'length == 1 and (.[0].workspaces |
                    (if type == "object" then .packages else . end) |
                    type == "array" and length > 0 and all(.[]; type == "string" and length > 0))' \
                    "$cursor/package.json" >/dev/null || return 4
            fi
            printf '%s\n' "$cursor"
            return 0
        fi
        [[ "$cursor" != "$root" ]] || break
        cursor="${cursor%/*}"
    done
    _isb_log 'A committed bun.lock or bun.lockb is required in the selected package or its workspace'
    return 4
)

_isb_bun_context() (
    local root="$1" tree="$2" dependency_root="$3" output="$4" limit="$5" status=0
    local selected expected="$dependency_root/node_modules/.bin" lock hash size relative
    local package_hash root_hash root_relative member_relative
    local -a locks=()
    _isb_run "$limit" "$output/bun-project.log" bun pm bin || {
        status=$?; [[ "$status" != 5 ]] || return 5; return 4;
    }
    selected=$(cat "$output/bun-project.log") || return 1
    case "$(uname -s)" in
        MINGW*|MSYS*|CYGWIN*)
            command -v cygpath >/dev/null 2>&1 || return 3
            expected=$(cygpath -am "$expected") || return 4
            selected="${selected%$'\r'}"; selected="${selected//\\//}"
            selected="${selected,,}"; expected="${expected,,}"
            ;;
    esac
    [[ "$selected" == "$expected" ]] || {
        _isb_log 'Bun did not select the committed dependency root for this source package'; return 4;
    }
    package_hash=$(_isb_sha256 "$tree/package.json") || return $?
    root_hash=$(_isb_sha256 "$dependency_root/package.json") || return $?
    for lock in bun.lock bun.lockb; do
        [[ -f "$dependency_root/$lock" && ! -L "$dependency_root/$lock" ]] || continue
        hash=$(_isb_sha256 "$dependency_root/$lock") || return $?
        size=$(wc -c < "$dependency_root/$lock") || return 1
        relative="${dependency_root#"$root"/}/$lock"
        [[ "$dependency_root" != "$root" ]] || relative="$lock"
        locks+=("$(jq -nc --arg path "$relative" --arg hash "$hash" --argjson size "$size" \
            '{path:$path,sha256:$hash,size_bytes:$size}')") || return 1
    done
    ((${#locks[@]} > 0)) || return 4
    root_relative="${dependency_root#"$root"/}"; [[ "$dependency_root" != "$root" ]] || root_relative=.
    member_relative="${tree#"$dependency_root"/}"; [[ "$tree" != "$dependency_root" ]] || member_relative=.
    printf '%s\n' "${locks[@]}" | jq -sc --arg package_hash "$package_hash" --arg root_hash "$root_hash" \
        --arg root "$root_relative" --arg member "$member_relative" \
        '{package_json_sha256:$package_hash,bun_lockfiles:.} +
         (if $member == "." then {} else {bun_workspace:{root:$root,member:$member,package_json_sha256:$root_hash}} end)' \
        > "$output/bun-context.json"
)

# RCH's explicit Cargo JSON mode advertises invocation-private delivered copies,
# not the mutable conventional Cargo output. Verify its retained producer records
# and fingerprints before admitting the complete family into our own staging tree.
# This establishes delivery identity, not remote source/compiler attestation.
_isb_rch_cargo_outputs() (
    local tree="$1" output="$2" host="$3" limit="$4" provider_digest="$5"
    shift 5
    python3 -I - "$tree" "${_ISB_CHECKOUT_ROOT:-$tree}" "$output" "$host" "$limit" "$provider_digest" "$@" <<'PY'
import copy
import hashlib
import json
import os
from pathlib import PurePosixPath
import re
import stat
import subprocess
import sys

tree, checkout, output, host, limit, provider_digest, *names = sys.argv[1:]
limit = int(limit)
MAX_RECEIPT = 64 * 1024 * 1024  # RCH MAX_CARGO_OUTPUT_RECEIPT_BYTES
MAX_PAYLOAD = 4 * 1024 * 1024 * 1024
HEX = re.compile(r"[0-9a-f]{64}\Z")
UUID = r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}"
directories = {}
files = []

def require(ok, message):
    if not ok:
        raise ValueError(message)

def path(value):
    require(isinstance(value, str) and value.startswith("/") and
            not any(ord(c) < 32 or ord(c) == 127 for c in value) and
            "\\" not in value, "invalid absolute delivery path")
    parsed = PurePosixPath(value)
    require(str(parsed) == value and ".." not in parsed.parts, "noncanonical delivery path")
    return parsed

def below(value, root):
    relative = path(value).relative_to(path(root))
    require(relative.parts, "delivery path names a root")
    return relative

def identity(info):
    return (info.st_dev, info.st_ino, info.st_mode, info.st_nlink,
            info.st_uid, info.st_gid, info.st_size, info.st_mtime_ns, info.st_ctime_ns)

def directory(value):
    value = str(path(value))
    if value in directories:
        return directories[value][0]
    if value == "/":
        fd = os.open(value, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        parent, name = None, None
    else:
        parent = directory(str(path(value).parent))
        name = path(value).name
        fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
    directories[value] = (fd, parent, name, os.fstat(fd))
    return fd

class File:
    def __init__(self, value, maximum, nonempty=False):
        self.path = path(value)
        self.parent = directory(str(self.path.parent))
        self.fd = os.open(self.path.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK,
                          dir_fd=self.parent)
        self.before = os.fstat(self.fd)
        files.append(self)
        require(stat.S_ISREG(self.before.st_mode) and self.before.st_size <= maximum and
                (not nonempty or self.before.st_size > 0), "invalid retained file size or type")
        self.check()

    def check(self):
        current = os.stat(self.path.name, dir_fd=self.parent, follow_symlinks=False)
        require(identity(current) == identity(self.before) == identity(os.fstat(self.fd)),
                "retained file changed during delivery validation")

    def chunks(self):
        self.check()
        os.lseek(self.fd, 0, os.SEEK_SET)
        remaining = self.before.st_size
        while remaining:
            data = os.read(self.fd, min(1024 * 1024, remaining))
            require(data, "retained file was truncated")
            remaining -= len(data)
            yield data
        require(not os.read(self.fd, 1), "retained file grew")
        self.check()

    def blake3(self, expected):
        require(isinstance(expected, str) and HEX.fullmatch(expected), "invalid BLAKE3 fingerprint")
        self.check()
        os.lseek(self.fd, 0, os.SEEK_SET)
        result = subprocess.run(["b3sum", "--no-names"], stdin=self.fd, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, timeout=limit, check=True)
        require(result.stdout.decode("ascii").strip() == expected, "retained BLAKE3 fingerprint mismatch")
        self.check()

def unique_object(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, "duplicate JSON object key")
        result[key] = value
    return result

def records(source):
    # Cargo diagnostics may share the log. Only complete JSON records are data;
    # duplicate keys and nonfinite numbers are never accepted as producer data.
    pending = b""
    result = []
    telemetry = False
    for chunk in source.chunks():
        pending += chunk
        lines = pending.split(b"\n")
        pending = lines.pop()
        for line in lines:
            if line.rstrip(b"\r") == b"---RCH-TELEMETRY---":
                telemetry = True
            if telemetry:
                continue
            try:
                value = json.loads(line, object_pairs_hook=unique_object,
                                   parse_constant=lambda _: (_ for _ in ()).throw(ValueError("invalid JSON number")))
            except (json.JSONDecodeError, UnicodeDecodeError):
                continue
            if isinstance(value, dict):
                result.append(value)
    if pending.strip() and not telemetry:
        try:
            value = json.loads(pending, object_pairs_hook=unique_object,
                               parse_constant=lambda _: (_ for _ in ()).throw(ValueError("invalid JSON number")))
        except (json.JSONDecodeError, UnicodeDecodeError):
            value = None
        if isinstance(value, dict):
            result.append(value)
    finished = [record for record in result if record.get("reason") == "build-finished"]
    require(len(finished) == 1 and finished[0].get("success") is True and
            result[-1] is finished[0], "Cargo delivery lacks one successful terminal build record")
    return result

def selected(all_records):
    result = []
    for name in names:
        providers = [record for record in all_records if record.get("reason") == "compiler-artifact" and
                     record.get("target", {}).get("name") == name and
                     "bin" in record.get("target", {}).get("kind", [])]
        require(len(providers) == 1, "Cargo delivery has missing or ambiguous executable providers")
        record = providers[0]
        require(record["target"]["kind"] == ["bin"] and
                isinstance(record.get("package_id"), str) and record["package_id"] and
                record.get("profile", {}).get("test") is False, "invalid executable provider record")
        result.append(record)
    return result

def revalidate():
    for value, (fd, parent, name, before) in directories.items():
        current = os.fstat(fd)
        named = os.stat(name, dir_fd=parent, follow_symlinks=False) if parent is not None else os.lstat(value)
        require(stat.S_ISDIR(named.st_mode) and (before.st_dev, before.st_ino) ==
                (current.st_dev, current.st_ino) == (named.st_dev, named.st_ino),
                "delivery directory identity changed")
    for source in files:
        source.check()

try:
    require(names and len(set(names)) == len(names), "invalid requested executable family")
    # Local Cargo package IDs contain local paths; worker IDs contain worker
    # paths. Match the projected manifest and entry to the selected target.
    # Bind the metadata bytes to the admission that preceded remote execution.
    admitted = None
    if provider_digest:
        context = b"".join(File(output + "/cargo-sources.json", MAX_RECEIPT, True).chunks())
        require(hashlib.sha256(context).hexdigest() == provider_digest, "Cargo provider selection changed")
        admitted = {(p["name"], p["manifest_path"], p["src_path"])
                    for p in json.loads(context, object_pairs_hook=unique_object)["providers"]}
    target_root = str(path(output) / "target")
    caller_records = selected(records(File(output + "/build.log", 3 * MAX_RECEIPT)))
    receipt = caller_records[0].get("rch", {}).get("receipt")
    require(isinstance(receipt, dict) and set(receipt) == {
        "path", "blake3", "wrapper_id", "build_id", "published_output_root",
        "caller_output_root", "remote_project_root", "stderr"}, "unrecognized RCH receipt binding")
    wrapper = receipt["wrapper_id"]
    require(isinstance(wrapper, str) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,255}", wrapper),
            "invalid RCH wrapper identity")
    require(type(receipt["build_id"]) is int and receipt["build_id"] > 0, "invalid RCH build identity")
    caller_root = path(receipt["caller_output_root"])
    require(receipt["published_output_root"] == target_root and str(caller_root.parent) == target_root and
            re.fullmatch(r"\.rch-delivered-" + re.escape(wrapper) + "-" + UUID, caller_root.name),
            "RCH delivery is not bound to this invocation's target directory")
    remote_project = str(path(receipt["remote_project_root"]))
    stderr = receipt["stderr"]
    require(isinstance(stderr, dict) and set(stderr) == {"path", "blake3", "bytes", "exit_code"} and
            type(stderr["bytes"]) is int and 0 <= stderr["bytes"] <= MAX_RECEIPT and
            type(stderr["exit_code"]) is int and stderr["exit_code"] == 0, "invalid retained diagnostics receipt")
    stdout_file = File(receipt["path"], MAX_RECEIPT, True)
    stderr_file = File(stderr["path"], MAX_RECEIPT)
    for source, label in [(stdout_file, "stdout"), (stderr_file, "stderr")]:
        require(re.fullmatch(re.escape(wrapper) + r"\.cargo-" + label + "-" + UUID, source.path.name),
                "retained receipt path is not bound to its wrapper")
    require(stdout_file.path.parent == stderr_file.path.parent and
            stderr_file.before.st_size == stderr["bytes"], "retained diagnostics identity mismatch")
    stdout_file.blake3(receipt["blake3"])
    stderr_file.blake3(stderr["blake3"])
    original_records = records(stdout_file)
    original_selected = selected(original_records)
    candidates = []
    cursor = path(tree)
    while True:
        candidates.append(str(cursor))
        if str(cursor) == checkout:
            break
        require(cursor != cursor.parent and path(checkout) in cursor.parents, "source tree escapes checkout")
        cursor = cursor.parent
    projections, outputs, binary_evidence = [], [], []
    remote_output = None
    for name, record, original in zip(names, caller_records, original_selected):
        extension = record.get("rch")
        require(isinstance(extension, dict) and set(extension) == {"worker_record", "receipt", "executable_blake3"} and
                extension["receipt"] == receipt and extension["worker_record"] == original and
                sum(item == original for item in original_records) == 1 and "rch" not in original,
                "RCH executable lacks its exact shared producer record")
        relative = PurePosixPath(host) / "release" / name
        executable = str(caller_root / relative)
        require(record.get("executable") == executable, "RCH executable does not match selected host/name")
        worker_executable = path(original.get("executable"))
        require(worker_executable.parts[-3:] == relative.parts, "worker executable target/name mismatch")
        worker_root = str(worker_executable.parents[2])
        require(remote_output is None or remote_output == worker_root, "mixed worker output roots")
        remote_output = worker_root
        expected = copy.deepcopy(original)
        expected["executable"] = executable
        require(isinstance(original.get("filenames"), list) and original["executable"] in original["filenames"],
                "worker executable is absent from its output set")
        expected["filenames"] = [str(caller_root / below(item, worker_root)) for item in original["filenames"]]
        for old, new in [(original.get("manifest_path"), record.get("manifest_path")),
                         (original["target"].get("src_path"), record["target"].get("src_path"))]:
            path(old)
            below(new, checkout)
            File(new, MAX_PAYLOAD, True)
            projections.append((old, new))
        require(path(record["manifest_path"]).name == "Cargo.toml", "invalid projected Cargo manifest")
        require(admitted is None or (name, record["manifest_path"], record["target"]["src_path"]) in admitted,
                "delivered executable differs from the admitted Cargo provider")
        expected["manifest_path"] = record["manifest_path"]
        expected["target"]["src_path"] = record["target"]["src_path"]
        expected["rch"] = extension
        require(record == expected, "RCH record changed fields outside the producer's path projection")
        payload = File(executable, MAX_PAYLOAD, True)
        payload.blake3(extension["executable_blake3"])
        outputs.append(payload)
        binary_evidence.append({"name": name, "blake3": extension["executable_blake3"],
            "worker_record_sha256": hashlib.sha256(json.dumps(original, sort_keys=True,
                separators=(",", ":"), ensure_ascii=False).encode()).hexdigest()})
    # RCH can retain both a lexical worker source root and its physical root.
    # Its public binding names only the latter. Accept one consistent alias,
    # with all source-relative projections rooted in the pinned local checkout.
    def source_projection(local_root):
        aliases = set()
        for old, new in projections:
            try:
                relative = below(new, local_root)
            except ValueError:
                return False
            old_path = path(old)
            if old_path.parts[-len(relative.parts):] != relative.parts:
                return False
            aliases.add(str(old_path.parents[len(relative.parts) - 1]))
        return len(aliases - {remote_project}) <= 1
    require(any(source_projection(root) for root in candidates), "inconsistent worker-to-checkout source projection")
    revalidate()
    staged = path(output) / "bin"
    os.mkdir(str(staged), 0o700)
    stage_fd = directory(str(staged))
    paths = []
    for name, payload, evidence in zip(names, outputs, binary_evidence):
        fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o700, dir_fd=stage_fd)
        with os.fdopen(fd, "wb") as destination:
            for chunk in payload.chunks():
                destination.write(chunk)
            destination.flush()
            os.fsync(destination.fileno())
        copied = str(staged / name)
        File(copied, MAX_PAYLOAD, True).blake3(evidence["blake3"])
        paths.append(copied)
    revalidate()
    metadata = {"contract": "rch-cargo-json-delivery", "wrapper_id": wrapper, "build_id": receipt["build_id"],
        "compiler_identity_attested": False, "source_content_attested": False,
        "stdout_blake3": receipt["blake3"], "stderr_blake3": stderr["blake3"],
        "stdout_size_bytes": stdout_file.before.st_size, "stderr_size_bytes": stderr["bytes"],
        "binaries": binary_evidence}
    with open(output + "/rch-delivery.json", "x", encoding="utf-8") as destination:
        json.dump(metadata, destination, separators=(",", ":"))
        destination.write("\n")
    print("\n".join(paths))
except (OSError, ValueError, KeyError, TypeError, AttributeError, UnicodeError, subprocess.SubprocessError) as error:
    print("[source-build] RCH Cargo delivery validation failed: " + str(error), file=sys.stderr)
    sys.exit(6)
finally:
    for source in files:
        os.close(source.fd)
    for fd, _, _, _ in directories.values():
        os.close(fd)
PY
)

# Admit local Cargo executable providers before any build script runs. Metadata
# supplies Cargo's workspace/default-member selection; the fetched Git graph
# supplies authority for the workspace lock, package manifests and entry files.
# A --bin name alone can otherwise compile an absolute external source path
# while the resulting receipt still identifies the fetched repository commit.
_isb_cargo_source_context() (
    local root="$1" tree="$2" output="$3" limit="$4" package="$5" windows="$6" names="$7"
    local metadata="${8:-$output/cargo-metadata.json}" cargo_sources="$output/cargo-sources.json"
    local manifest="$tree/Cargo.toml" workspace path status=0
    if $windows; then
        command -v cygpath >/dev/null 2>&1 || return 3
        manifest=$(cygpath -am "$manifest") || return 6
    fi
    # Cargo warnings belong in the retained log, not in the JSON document.
    # --no-deps describes declared targets without resolving features. A bare
    # feature selected by build --package need not belong to the root package.
    # Compiler preflight supplies the already captured metadata from its same
    # bounded command; all provider/source admission below still applies.
    if [[ -z "${8:-}" ]]; then
        _isb_run "$limit" "$output/cargo-metadata.log" _isb_cargo_metadata_capture "$manifest" "$metadata" || {
            status=$?; [[ "$status" == 5 ]] && return 5; return 6;
        }
    fi
    if ! jq -e --arg manifest "$manifest" --arg package "$package" \
        --argjson windows "$windows" --argjson names "$names" '
        def native_path:
            if $windows then gsub("\\\\"; "/") | ascii_downcase else . end;
        def source_path:
            type == "string" and length > 0 and (test("[[:cntrl:]]") | not);
        select(type == "object" and .version == 1 and
            (.workspace_root | source_path) and
            (.workspace_members | type == "array" and length > 0) and
            (.packages | type == "array" and length > 0)) |
        . as $workspace |
        [.packages[] | select(.id as $id | $workspace.workspace_members | index($id) != null)] as $members |
        (if $package != "" then $members | map(select(.name == $package))
         elif ($names | length) > 1 then $members
         elif ($manifest | native_path) == (($workspace.workspace_root + "/Cargo.toml") | native_path) and
             ($workspace.workspace_default_members | type) == "array" then
             $members | map(select(.id as $id | $workspace.workspace_default_members | index($id) != null))
         else [$members[] | select((.manifest_path | native_path) == ($manifest | native_path))] as $current |
             if ($current | length) == 1 then $current
             elif ($workspace.workspace_default_members | type) == "array" then
                 $members | map(select(.id as $id | $workspace.workspace_default_members | index($id) != null))
             else $members end
         end) as $defaults |
        def providing($name): map(select(any(.targets[];
            .name == $name and (.kind | type == "array" and index("bin") != null))));
        # An explicit executable at a workspace root can live outside its
        # default members. Pass the unique fallback package to Cargo explicitly.
        (if $package == "" and ($names | length) == 1 and
            ($manifest | native_path) == (($workspace.workspace_root + "/Cargo.toml") | native_path) and
            ($defaults | providing($names[0]) | length) == 0 then
            $members | providing($names[0]) | select(length == 1) | .[0]
         else null end) as $fallback |
        (if $fallback == null then $defaults else [$fallback] end) as $packages |
        select($package == "" or ($packages | length) == 1) |
        {workspace_root:$workspace.workspace_root,
         providers:[$names[] as $name | $packages[] as $package | $package.targets[] |
             select(.name == $name and (.kind | type == "array" and index("bin") != null)) |
             {name:$name,package_id:$package.id,manifest_path:$package.manifest_path,src_path:.src_path}]} |
        select(all(.providers[]; (.package_id | type == "string" and length > 0) and
            (.manifest_path | source_path) and (.src_path | source_path))) |
        .providers as $providers |
        select(all($names[]; . as $name | any($providers[]; .name == $name))) |
        if $fallback == null then . else . + {selected_package:$fallback.name} end
    ' "$metadata" > "$cargo_sources"; then
        _isb_log 'Cargo did not identify the selected source executable providers'
        return 6
    fi
    _isb_cargo_source_file() {
        local file="$1" relative directory
        if $windows; then file=$(cygpath -au -- "$file") || return 1; fi
        [[ "$file" == "$root/"* ]] || return 1
        relative="${file#"$root"/}"
        directory=.
        [[ "$relative" != */* ]] || directory="${relative%/*}"
        # Reuse the checkout-bounded directory walker. It resolves harmless
        # dot components without following links or crossing the fetched root;
        # filenames themselves may contain spaces or other valid Git bytes.
        directory=$(_isb_go_directory "$root" "$root" "$directory") || return 1
        _isb_source_committed_file "$root" "$directory/${relative##*/}" >/dev/null
    }
    workspace=$(jq -r '.workspace_root' "$cargo_sources") || return 6
    if ! _isb_cargo_source_file "$manifest" ||
       ! _isb_cargo_source_file "$workspace/Cargo.toml" ||
       ! _isb_cargo_source_file "$workspace/Cargo.lock"; then
        _isb_log 'Rust source builds require a committed manifest and workspace Cargo.lock inside the pinned checkout'
        return 4
    fi
    jq -r '[.providers[] | .manifest_path, .src_path] | unique[]' "$cargo_sources" \
        > "$output/cargo-source-paths" || return 6
    while IFS= read -r path; do
        if ! _isb_cargo_source_file "$path"; then
            _isb_log "Cargo executable provider is outside the committed source graph: $path"
            return 6
        fi
    done < "$output/cargo-source-paths"
)

# Build only the requested executable family, into a new private output directory.
# Never run arbitrary command strings from installer configuration.
_isb_compile() (
    local language="$1" tree="$2" output="$3" binary="$4" entry="$5" package="$6" limit="$7"
    shift 7
    local -a binaries=() targets=() entries=() features=() go_tags=() go_options=()
    local no_default_features=false cargo_selection=false go_selection=false feature go_tag_list
    local go_packages='' go_subdir=.
    while (($#)); do
        case "$1" in
            --feature)
                [[ $# -ge 2 ]] || return 4
                features+=("$2"); cargo_selection=true; shift 2 ;;
            --no-default-features)
                no_default_features=true; cargo_selection=true; shift ;;
            --go-tag)
                [[ $# -ge 2 ]] || return 4
                go_tags+=("$2"); go_selection=true; shift 2 ;;
            --go-packages)
                [[ $# -ge 3 && -n "$2" ]] || return 4
                go_packages=$2; go_subdir=$3; go_selection=true; shift 3 ;;
            -*) return 4 ;;
            *) binaries+=("$1"); shift ;;
        esac
    done
    _isb_cargo_features_valid ${features[@]+"${features[@]}"} || return 4
    [[ "$language" == rust || "$cargo_selection" == false ]] || return 4
    _isb_go_tags_valid ${go_tags[@]+"${go_tags[@]}"} || return 4
    [[ "$language" == go || "$go_selection" == false ]] || return 4
    if ((${#go_tags[@]})); then
        go_tag_list=$(IFS=,; printf '%s' "${go_tags[*]}") || return 4
        go_options=(-tags "$go_tag_list")
    fi
    ((${#binaries[@]})) || binaries=("$binary")
    local status=0 host target name mod=readonly resolved_entries selected_entry index log package_output package_name
    cd "$tree" || return 4
    binary=$(_isb_binary_name "$binary") || return 4
    case "$language" in
        bash)
            # Standalone commands such as ru ship their tracked script itself.
            # Parse the staged bytes without loading shell startup files or
            # running a project installer, build hook or the command body.
            local source_digest interpreter valid_header root="${_ISB_CHECKOUT_ROOT:-$tree}" relative
            local -a digests=()
            resolved_entries=$(_isb_source_entries bash "$tree" "$binary" "$entry" "${binaries[@]}") || return $?
            while IFS= read -r selected_entry; do
                source_digest=$(_isb_source_committed_file "$root" "$tree/$selected_entry" 100755) || {
                    _isb_log "Bash command must be a committed executable file: $selected_entry"; return 4;
                }
                entries+=("$selected_entry")
                digests+=("$source_digest")
            done <<< "$resolved_entries"
            printf 'Bash %s (syntax check)\n' "$BASH_VERSION" > "$output/compiler.log" || return 1
            mkdir "$output/bin" || return 1
            for index in "${!entries[@]}"; do
                name="${binaries[$index]}"
                selected_entry="${entries[$index]}"
                target="$output/bin/$name"
                cp -- "$tree/$selected_entry" "$target" || return 1
                [[ "$(_isb_sha256 "$target")" == "${digests[$index]}" ]] || return 7
                # Match the launcher's actual first line, including its LF.
                # Reading bytes with cmp avoids shell variables dropping NULs.
                valid_header=false
                for interpreter in '/usr/bin/env bash' /bin/bash /usr/bin/bash; do
                    if head -c "$((3 + ${#interpreter}))" "$target" |
                        cmp -s - <(printf '#!%s\n' "$interpreter"); then valid_header=true; break; fi
                done
                if ! $valid_header; then
                    _isb_log "Bash command has an unsupported interpreter line: $selected_entry"; return 4
                fi
                _isb_run "$limit" "$output/bash-$index.log" "$BASH" --noprofile --norc -p -n -- "$target" || {
                    status=$?; [[ "$status" == 5 ]] && return 5; return 6;
                }
                relative="$tree/$selected_entry"
                jq -nc --arg name "$name" --arg entry "${relative#"$root"/}" --arg sha "${digests[$index]}" \
                    '{name:$name,entry:$entry,mode:"100755",sha256:$sha}' \
                    >> "$output/bash-entries.jsonl" || return 1
                targets+=("$target")
            done
            ;;
        rust)
            [[ -f Cargo.toml && ! -L Cargo.toml ]] || return 4
            local rustc_command rch_delivery=false dependency delivered_paths
            local -a cargo_command=(cargo)
            if [[ "${RCH_CARGO_JSON_STDOUT:-}" == 1 ]]; then
                rch_delivery=true
                [[ "${RCH_REQUIRE_REMOTE:-}" == 1 ]] || {
                    _isb_log 'Explicit RCH Cargo delivery requires RCH_REQUIRE_REMOTE=1; local fallback is not admitted'
                    return 4
                }
                for dependency in python3 b3sum rch cargo rustc; do
                    command -v "$dependency" >/dev/null 2>&1 || {
                        _isb_log "Explicit RCH Cargo delivery requires $dependency; install it before retrying"
                        case "$dependency" in rch|cargo|rustc)
                            _isb_log 'Prepare the RCH client, Cargo, and local Rust host probe; this mode does not bootstrap a local toolchain'
                            ;;
                        esac
                        return 3
                    }
                done
                export RCH_CARGO_JSON_STDOUT=1 RCH_REQUIRE_REMOTE=1
                # Select the official compiler route explicitly. A plain Cargo
                # installation must not compile locally before output validation
                # discovers that no RCH delivery receipt was produced.
                cargo_command=(rch exec --require-remote -- cargo)
            fi
            # Explicit remote delivery requires an already usable RCH client
            # and local host probe, even when local bootstrap was authorized.
            if ! $rch_delivery; then
                local rust_selection='' rust_windows=false selected_name
                local -a selected_names=()
                case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) rust_windows=true ;; esac
                for selected_name in "${binaries[@]}"; do
                    selected_name=$(_isb_binary_name "$selected_name") || return 4
                    $rust_windows && selected_name="${selected_name%.exe}"
                    selected_names+=("$selected_name")
                done
                rust_selection=$(printf '%s\n' "${selected_names[@]}" | jq -Rsc \
                    --arg package "$package" --argjson windows "$rust_windows" \
                    '{package:$package,windows:$windows,names:(split("\n")[:-1])}') || return 1
                _isb_prepare_toolchain "$language" "$tree" "$output" "$limit" "$rust_selection" || return $?
            fi
            # rustup proxies may auto-install a missing repository-selected
            # toolchain. Any separately authorized bootstrap is already active;
            # never let a proxy modify an existing global installation.
            # https://rust-lang.github.io/rustup/environment-variables.html
            export RUSTUP_AUTO_INSTALL=0
            # Use the compiler whose identity is recorded below, not an
            # inherited Cargo-only RUSTC or build-cache wrapper. Preserve
            # compiler homes and dependency caches, as the Windows source
            # engine does, while keeping this attempt's outputs private.
            rustc_command=$(command -v rustc) || return 3
            # In RCH mode the local probe establishes the requested host, not
            # the remote compiler identity. Preserve caller RUSTC policy;
            # do not export a local absolute compiler path to the worker.
            if ! $rch_delivery; then
                export RUSTC="$rustc_command"
            fi
            export RUSTC_WRAPPER='' RUSTC_WORKSPACE_WRAPPER=''
            # Empty flag variables still suppress .cargo/config.toml. Remove
            # ambient overrides so the pinned project's cfg/link flags apply.
            unset RUSTFLAGS CARGO_ENCODED_RUSTFLAGS CARGO_BUILD_RUSTFLAGS
            _isb_run "$limit" "$output/compiler.log" "$rustc_command" -vV || {
                status=$?; [[ $status == 5 ]] && return 5
                if $rch_delivery; then
                    _isb_log 'RCH delivery requires a usable local Rust host probe; prepare it before retrying (local toolchain bootstrap is disabled in this mode)'
                    return 3
                fi
                return 6
            }
            host=$(sed -n 's/^host: //p' "$output/compiler.log")
            [[ "$host" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || return 6
            export CARGO_BUILD_TARGET="$host" CARGO_TARGET_DIR="$output/target" CARGO_INCREMENTAL=0
            local artifact_path cargo_name windows_paths=false
            case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) windows_paths=true ;; esac
            local message_format=json-render-diagnostics
            if $rch_delivery; then
                $windows_paths && { _isb_log 'RCH Cargo delivery requires a POSIX installer host'; return 4; }
                message_format=json,json-render-diagnostics
            fi
            local -a args=(build --locked --release "--message-format=$message_format"
                --target "$host" --target-dir "$output/target")
            local -a cargo_names=()
            for feature in ${features[@]+"${features[@]}"}; do args+=(--features "$feature"); done
            $no_default_features && args+=(--no-default-features)
            if [[ -n "$package" ]]; then
                args+=(--package "$package")
            elif ((${#binaries[@]} > 1)); then
                # A package-root workspace defaults to building only its root
                # package. Explicit family members can live in other packages.
                args+=(--workspace)
            fi
            for name in "${binaries[@]}"; do
                name=$(_isb_binary_name "$name") || return 4
                cargo_name="$name"
                $windows_paths && cargo_name="${cargo_name%.exe}"
                args+=(--bin "$cargo_name")
                cargo_names+=("$cargo_name")
                targets+=("$output/target/$host/release/$name")
            done
            local source_context=/dev/null requested_names provider_digest=''
            if [[ -n "${_ISB_CHECKOUT_ROOT:-}" ]]; then
                requested_names=$(printf '%s\n' "${cargo_names[@]}" | jq -Rsc 'split("\n")[:-1]') || return 1
                _isb_cargo_source_context "$_ISB_CHECKOUT_ROOT" "$tree" "$output" "$limit" \
                    "$package" "$windows_paths" "$requested_names" || return $?
                source_context="$output/cargo-sources.json"
                local selected_package
                selected_package=$(jq -r '.selected_package // ""' "$source_context") || return 6
                [[ -z "$selected_package" ]] || args+=(--package "$selected_package")
                if $rch_delivery; then
                    provider_digest=$(_isb_sha256 "$source_context") || return 6
                fi
            fi
            _isb_run "$limit" "$output/build.log" "${cargo_command[@]}" "${args[@]}" || { status=$?; [[ $status == 5 ]] && return 5; return 6; }
            if $rch_delivery; then
                delivered_paths=$(_isb_rch_cargo_outputs "$tree" "$output" "$host" "$limit" "$provider_digest" "${binaries[@]}") || return $?
                targets=()
                while IFS= read -r target; do targets+=("$target"); done <<< "$delivered_paths"
            else
            for target in "${targets[@]}"; do
                name="${target##*/}"
                cargo_name="$name"
                artifact_path="$target"
                if $windows_paths; then
                    cargo_name="${cargo_name%.exe}"
                    command -v cygpath >/dev/null 2>&1 || {
                        _isb_log 'cygpath is required to validate native Windows Cargo output paths'; return 3;
                    }
                    artifact_path=$(cygpath -am "$target") || return 6
                fi
                # A workspace can contain several packages providing the same
                # --bin name. Cargo can exit zero after warning that their
                # executable paths collide. Only one actual compiler artifact
                # may provide each requested output, using Cargo's resolved
                # package/default-feature/required-feature selection.
                if ! jq -eRs --arg name "$cargo_name" --arg path "$artifact_path" \
                    --argjson windows "$windows_paths" --slurpfile sources "$source_context" '
                    def native_path:
                        if $windows then gsub("\\\\"; "/") | ascii_downcase else . end;
                    [split("\n")[] | fromjson? |
                        select(.reason == "compiler-artifact" and .target.name == $name and
                            (.target.kind | type == "array" and index("bin") != null))] |
                    length == 1 and (.[0].executable | type == "string") and
                    (.[0].executable | native_path) == ($path | native_path) and
                    (.[0].package_id | type == "string" and length > 0) and
                    (.[0] as $built | ($sources | length) == 0 or
                        any($sources[0].providers[]; .name == $name and .package_id == $built.package_id and
                            (.manifest_path | native_path) == ($built.manifest_path | native_path) and
                            (.src_path | native_path) == ($built.target.src_path | native_path)))
                ' "$output/build.log" >/dev/null; then
                    _isb_log "Cargo did not identify exactly one executable provider for: $name"
                    return 6
                fi
            done
            fi
            ;;
        go)
            resolved_entries=$(_isb_source_entries go "$tree" "$binary" "$entry" --go-packages "$go_packages" "$go_subdir" "${binaries[@]}") || return $?
            while IFS= read -r selected_entry; do entries+=("$selected_entry"); done <<< "$resolved_entries"
            export GOENV=off GOWORK=off GOTOOLCHAIN=local GOFLAGS='' GO111MODULE=on GOTELEMETRY=off
            local go_requirements
            go_requirements=$(_isb_go_requirements "${_ISB_CHECKOUT_ROOT:-$tree}" "$tree") || return $?
            _isb_prepare_toolchain "$language" "${go_requirements%/*}" "$output" "$limit" "$go_requirements" || return $?
            # Build for this installer host, not an inherited cross target.
            export GOOS='' GOARCH=''
            _isb_run "$limit" "$output/compiler.log" go version || { status=$?; [[ $status == 5 ]] && return 5; return 6; }
            _isb_run "$limit" "$output/platform.log" go env GOHOSTOS GOHOSTARCH || { status=$?; [[ $status == 5 ]] && return 5; return 6; }
            local host_os host_arch
            host_os=$(sed -n '1p' "$output/platform.log")
            host_arch=$(sed -n '2p' "$output/platform.log")
            [[ "$host_os" =~ ^[a-z0-9]+$ && "$host_arch" =~ ^[a-z0-9]+$ ]] || return 6
            export GOOS="$host_os" GOARCH="$host_arch"
            _isb_go_context "${_ISB_CHECKOUT_ROOT:-$tree}" "$tree" "$output" "$limit" || return $?
            GOWORK=$(jq -er .gowork "$output/go-context.json") || return 4
            mod=$(jq -er .mod "$output/go-context.json") || return 4
            export GOWORK
            # Check all providers before compiling the first member. A library
            # can make go build succeed with an archive, not an executable.
            for index in "${!entries[@]}"; do
                log="$output/package.log"
                ((${#entries[@]} == 1)) || log="$output/package-$index.log"
                package_output="${log%.log}.stdout"
                _isb_run "$limit" "$log" _isb_capture_stdout "$package_output" \
                    go list "-mod=$mod" ${go_options[@]+"${go_options[@]}"} -f '{{.Name}}' "./${entries[$index]}" || {
                    status=$?; [[ $status == 5 ]] && return 5; return 6;
                }
                package_name=$(cat -- "$package_output") || return 6
                [[ "$package_name" == main ]] || {
                    _isb_log "Requested Go package is not one executable: ${binaries[$index]} (${entries[$index]})"; return 6;
                }
            done
            # Executable names may legally be compiler.log or dependencies.log.
            # Keep payloads separate from retained diagnostics and toolchains.
            mkdir "$output/bin" || return 1
            for index in "${!entries[@]}"; do
                name=$(_isb_binary_name "${binaries[$index]}") || return 4
                _isb_path_in_tree "$tree" "${entries[$index]}" || return 6
                target="$output/bin/$name"
                log="$output/build.log"
                ((${#entries[@]} == 1)) || log="$output/build-$index.log"
                _isb_run "$limit" "$log" go build "-mod=$mod" ${go_options[@]+"${go_options[@]}"} \
                    -trimpath -o "$target" "./${entries[$index]}" || {
                    status=$?; [[ $status == 5 ]] && return 5; return 6;
                }
                targets+=("$target")
                jq -nc --arg name "$name" --arg entry "${entries[$index]}" '{name:$name,entry:$entry}' >> "$output/go-entries.jsonl" || return 1
            done
            ;;
        bun|typescript)
            [[ -f package.json && ! -L package.json ]] || return 4
            resolved_entries=$(_isb_source_entries "$language" "$tree" "$binary" "$entry" "${binaries[@]}") || return $?
            while IFS= read -r selected_entry; do entries+=("$selected_entry"); done <<< "$resolved_entries"
            local bun_root checkout_root="${_ISB_CHECKOUT_ROOT:-$tree}"
            [[ -z "${_ISB_CHECKOUT_ROOT:-}" ]] ||
                _isb_source_committed_file "$checkout_root" "$tree/package.json" >/dev/null || return 4
            bun_root=$(_isb_bun_dependency_root "$checkout_root" "$tree") || return $?
            unset NODE_OPTIONS BUN_OPTIONS
            _isb_prepare_toolchain "$language" "$bun_root" "$output" "$limit" || return $?
            _isb_run "$limit" "$output/compiler.log" bun --version || { status=$?; [[ $status == 5 ]] && return 5; return 6; }
            _isb_bun_context "$checkout_root" "$tree" "$bun_root" "$output" "$limit" || return $?
            _isb_run "$limit" "$output/dependencies.log" _isb_in_dir "$bun_root" bun install --frozen-lockfile || {
                status=$?; [[ $status == 5 ]] && return 5; return 6;
            }
            mkdir "$output/bin" || return 1
            for index in "${!entries[@]}"; do
                name=$(_isb_binary_name "${binaries[$index]}") || return 4
                _isb_path_in_tree "$tree" "${entries[$index]}" && [[ -f "${entries[$index]}" ]] || return 6
                target="$output/bin/$name"
                log="$output/build.log"
                ((${#entries[@]} == 1)) || log="$output/build-$index.log"
                _isb_run "$limit" "$log" bun build --compile --outfile "$target" "./${entries[$index]}" || {
                    status=$?; [[ $status == 5 ]] && return 5; return 6;
                }
                targets+=("$target")
            done
            ;;
        *) return 4 ;;
    esac
    for target in "${targets[@]}"; do
        _isb_path_in_tree "$output" "${target#"$output"/}" && [[ -f "$target" && -s "$target" ]] || {
            _isb_log "Build did not produce a nonempty regular executable: ${target##*/}"; return 6;
        }
        chmod 755 "$target" || return 1
    done
    printf '%s\n' "${targets[@]}"
)

install_source_build() (
    local repo="${1:-}" ref="${2:-}" language="${3:-}" binary="${4:-}" destination="${5:-}"
    [[ $# -ge 5 ]] || return 4
    shift 5
    # Acquisition helpers already isolate their own Git commands. Keep that
    # isolation for compilers and build scripts too: Go, for example, shells
    # out to Git when embedding its VCS revision. Inherited repository selectors
    # must not stamp a pinned build with the caller's HEAD or modify its index.
    # This function is a subshell; the caller's environment stays unchanged.
    # User credential/URL configuration remains available for dependencies.
    unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE
    unset GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
    unset GIT_CONFIG GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT
    unset GIT_IMPLICIT_WORK_TREE GIT_PREFIX GIT_SHALLOW_FILE GIT_GRAFT_FILE
    unset GIT_NAMESPACE GIT_REPLACE_REF_BASE GIT_TEMPLATE_DIR
    local allow=false subdir=. entry='' package='' limit=3600 _ISB_INSTALL_TOOLCHAIN=false
    local no_default_features=false cargo_selection=false cargo_features_json='[]' feature
    local go_selection=false go_tags_json='[]' go_packages='' tag
    local -a binaries=() features=() cargo_options=() go_tags=() go_options=()
    while (($#)); do
        case "$1" in
            --allow-build) allow=true; shift ;;
            --install-toolchain) _ISB_INSTALL_TOOLCHAIN=true; shift ;;
            --no-default-features) no_default_features=true; cargo_selection=true; shift ;;
            --subdir|--entry|--package|--timeout|--bin|--feature|--go-tag|--go-packages)
                [[ $# -ge 2 && -n "$2" ]] || return 4
                case "$1" in
                    --subdir) subdir="$2" ;;
                    --entry) entry="$2" ;;
                    --package) package="$2" ;;
                    --timeout) limit="$2" ;;
                    --bin) binaries+=("$2") ;;
                    --feature) features+=("$2"); cargo_selection=true ;;
                    --go-tag) go_tags+=("$2"); go_selection=true ;;
                    --go-packages) go_packages=$2; go_selection=true ;;
                esac
                shift 2 ;;
            *) return 4 ;;
        esac
    done
    if ! $allow; then
        _isb_log 'Source builds execute repository code; explicit --allow-build consent is required'
        return 4
    fi
    [[ "$repo" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || return 4
    _isb_name "$binary" && _isb_relative_path "$subdir" || return 4
    [[ -z "$entry" ]] || _isb_relative_path "$entry" || return 4
    [[ -z "$package" ]] || _isb_name "$package" || return 4
    [[ "$limit" =~ ^[1-9][0-9]{0,4}$ ]] || return 4
    case "$language" in
        bash)
            case "$(uname -s)" in Linux|Darwin|FreeBSD) ;; *) _isb_log 'Bash source commands require a Unix host'; return 4 ;; esac ;;
        rust|go|bun|typescript) ;;
        *) _isb_log "Unsupported source language: $language"; return 4 ;;
    esac
    [[ "$language" != rust || -z "$entry" ]] || { _isb_log 'Rust selects the configured binary, not --entry'; return 4; }
    [[ "$language" == rust || -z "$package" ]] || { _isb_log '--package is only supported for Rust'; return 4; }
    [[ "$language" == rust || "$cargo_selection" == false ]] || {
        _isb_log 'Cargo feature selection is only supported for Rust'; return 4;
    }
    _isb_cargo_features_valid ${features[@]+"${features[@]}"} || {
        _isb_log 'Cargo features must be at most 64 unique feature or package/feature names, each at most 128 characters'; return 4;
    }
    [[ "$language" == go || "$go_selection" == false ]] || {
        _isb_log 'Go build tags are only supported for Go'; return 4;
    }
    _isb_go_tags_valid ${go_tags[@]+"${go_tags[@]}"} || {
        _isb_log 'Go tags must be at most 64 unique ASCII letters/digits/underscore/dot names, each 1 to 128 characters and not beginning with a dot'; return 4;
    }
    for feature in ${features[@]+"${features[@]}"}; do cargo_options+=(--feature "$feature"); done
    $no_default_features && cargo_options+=(--no-default-features)
    for tag in ${go_tags[@]+"${go_tags[@]}"}; do go_options+=(--go-tag "$tag"); done
    [[ -z "$go_packages" ]] || go_options+=(--go-packages "$go_packages" "$subdir")
    ((${#binaries[@]})) || binaries=("$binary")
    local -A binary_keys=()
    local -a binary_names=()
    local selected key primary_name primary_index=-1 index=0 windows=false
    case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) windows=true ;; esac
    primary_name=$(_isb_binary_name "$binary") || return 4
    for selected in "${binaries[@]}"; do
        _isb_name "$selected" || { _isb_log "Unsafe executable name: $selected"; return 4; }
        key="$selected"
        if $windows; then
            key="${key,,}"
            key="${key%.exe}"
        fi
        if [[ -n "${binary_keys[$key]:-}" ]]; then
            _isb_log "Duplicate or colliding executable name: $selected"
            return 4
        fi
        binary_keys[$key]=1
        selected=$(_isb_binary_name "$selected") || return 4
        binary_names+=("$selected")
        if [[ "$selected" == "$primary_name" ]] ||
           { $windows && [[ "${selected,,}" == "${primary_name,,}" ]]; }; then
            primary_index=$index
        fi
        index=$((index + 1))
    done
    if ((primary_index < 0)); then
        _isb_log "Requested executable family must include primary binary: $binary"
        return 4
    fi
    local tool
    for tool in git jq ps cmp; do
        command -v "$tool" >/dev/null 2>&1 || { _isb_log "Required source-build dependency missing: $tool"; return 3; }
    done
    if ((${#features[@]})); then
        cargo_features_json=$(printf '%s\n' "${features[@]}" | jq -Rsc 'split("\n")[:-1]') || return 1
    fi
    if ((${#go_tags[@]})); then
        go_tags_json=$(printf '%s\n' "${go_tags[@]}" | jq -Rsc 'split("\n")[:-1]') || return 1
    fi
    case "$language" in bash) tool=bash ;; rust) tool=cargo ;; go) tool=go ;; *) tool=bun ;; esac
    if ! $_ISB_INSTALL_TOOLCHAIN; then
        command -v "$tool" >/dev/null 2>&1 || { _isb_log "Install $tool first, or opt in with --install-toolchain"; return 3; }
        [[ "$language" != rust ]] || command -v rustc >/dev/null 2>&1 || return 3
    fi
    if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then return 3; fi
    _isb_ref "$ref" || { _isb_log 'Use HEAD, a full commit SHA, refs/heads/<branch>, or refs/tags/<tag>'; return 4; }
    [[ -n "$destination" && ! -e "$destination" && ! -L "$destination" && "$destination" != */ ]] || return 4
    local parent name
    parent=$(dirname "$destination")
    name=$(basename "$destination")
    _isb_name "$name" && [[ -d "$parent" && ! -L "$parent" ]] || return 4
    parent=$(cd "$parent" && pwd -P) || return 4
    destination="$parent/$name"
    umask 077
    mkdir "$destination" || return 1
    local tree="$destination/source" output="$destination/output" status=0 commit payload sha size receipt payloads
    local _ISB_SOURCE_GRAPH='' graph_dir="$destination/source-graph" source_state final_source_state
    mkdir "$output" || return 1
    _isb_log "Fetching $repo at $ref into an isolated checkout"
    _isb_run "$limit" "$destination/fetch.log" _isb_checkout_source "$repo" "$ref" "$tree" "$graph_dir" || {
        status=$?; case "$status" in 1|3|4|5) return "$status" ;; *) return 8 ;; esac
    }
    _ISB_SOURCE_GRAPH=$(jq -ce '.' "$graph_dir/repositories.json") || return 8
    # Acquisition already records the root commit under its deadline. The
    # bounded initial verification below checks that same commit against HEAD
    # and the actual tracked bytes; do not run another unsupervised Git read.
    commit=$(jq -er '.[0] | select(.path == "") | .source_commit |
        select(type == "string" and test("^([0-9a-f]{40}|[0-9a-f]{64})$"))' \
        <<< "$_ISB_SOURCE_GRAPH") || return 8
    source_state=$(_isb_run "$limit" "$destination/verify-initial.log" \
        _isb_capture_source_graph "$tree" "$_ISB_SOURCE_GRAPH" "$graph_dir" initial 9>&1) || return $?
    [[ "$source_state" =~ ^[0-9a-f]{64}$ ]] || return 6
    _isb_path_in_tree "$tree" "$subdir" && [[ -d "$tree/$subdir" ]] || return 4
    local build_root _ISB_CHECKOUT_ROOT="$tree"
    build_root=$(cd "$tree/$subdir" && pwd -P) || return 4
    _isb_log "Building ${binary_names[*]} from pinned commit $commit ($language)"
    payloads=$(_isb_compile "$language" "$build_root" "$output" "$binary" "$entry" "$package" "$limit" \
        ${cargo_options[@]+"${cargo_options[@]}"} ${go_options[@]+"${go_options[@]}"} "${binaries[@]}") || return $?
    # Preserve the source pin through compilation. Build scripts may not move
    # HEAD or modify tracked inputs and then claim they built the pinned tree.
    final_source_state=$(_isb_run "$limit" "$destination/verify-final.log" \
        _isb_capture_source_graph "$tree" "$_ISB_SOURCE_GRAPH" "$graph_dir" verify 9>&1) || return $?
    [[ "$final_source_state" =~ ^[0-9a-f]{64}$ ]] || return 6
    [[ "$final_source_state" == "$source_state" ]] || {
        _isb_log 'Build changed tracked source bytes, links or executable modes'; return 6;
    }
    local -a binary_receipts=()
    local primary_payload='' primary_sha='' primary_size='' binaries_json
    index=0
    while IFS= read -r payload; do
        [[ $index -lt ${#binary_names[@]} && "$payload" == "$output/"* &&
           "${payload##*/}" == "${binary_names[$index]}" ]] || return 6
        _isb_path_in_tree "$output" "${payload#"$output"/}" || return 6
        sha=$(_isb_sha256 "$payload") || return $?
        size=$(wc -c < "$payload") || return 1
        size="${size//[[:space:]]/}"
        binary_receipts+=("$(jq -nc --arg name "${binary_names[$index]}" --arg path "$payload" \
            --arg sha "$sha" --argjson size "$size" \
            '{name:$name,path:$path,sha256:$sha,size_bytes:$size}')") || return 1
        if ((index == primary_index)); then
            primary_payload="$payload"; primary_sha="$sha"; primary_size="$size"
        fi
        index=$((index + 1))
    done <<< "$payloads"
    [[ $index -eq ${#binary_names[@]} && -n "$primary_payload" ]] || return 6
    payload="$primary_payload"; sha="$primary_sha"; size="$primary_size"
    binaries_json=$(printf '%s\n' "${binary_receipts[@]}" | jq -sc '.') || return 1
    local toolchain_receipt=null go_context_file=/dev/null bun_context_file=/dev/null rch_context_file=/dev/null
    local bash_entries_file=/dev/null go_entries_file=/dev/null
    [[ "$language" != go ]] || go_entries_file="$output/go-entries.jsonl"
    [[ "$language" != bash ]] || bash_entries_file="$output/bash-entries.jsonl"
    if [[ -f "$output/toolchain/receipt.json" ]]; then
        toolchain_receipt=$(jq -ce 'del(.root,.bin_dir)' "$output/toolchain/receipt.json") || return 7
    fi
    if [[ "$language" == go ]]; then
        go_context_file="$output/go-context.json"
        [[ -f "$go_context_file" && ! -L "$go_context_file" ]] || return 7
    fi
    if [[ "$language" == bun || "$language" == typescript ]]; then
        bun_context_file="$output/bun-context.json"
        [[ -f "$bun_context_file" && ! -L "$bun_context_file" ]] || return 7
    fi
    if [[ "$language" == rust && "${RCH_CARGO_JSON_STDOUT:-}" == 1 ]]; then
        rch_context_file="$output/rch-delivery.json"
        [[ -f "$rch_context_file" && ! -L "$rch_context_file" ]] || return 7
    fi
    receipt=$(jq -c --arg repo "$repo" --arg ref "$ref" --arg commit "$commit" \
        --arg language "$language" --arg path "$payload" --arg sha "$sha" --argjson size "$size" \
        --argjson binaries "$binaries_json" \
        --argjson cargo_features "$cargo_features_json" --argjson cargo_no_default_features "$no_default_features" \
        --argjson go_tags "$go_tags_json" \
        --argjson toolchain "$toolchain_receipt" \
        --slurpfile go_context "$go_context_file" \
        --slurpfile bash_entries "$bash_entries_file" \
        --slurpfile go_entries "$go_entries_file" \
        --slurpfile bun_context "$bun_context_file" \
        --slurpfile rch_context "$rch_context_file" \
        --arg compiler "$(cat "$output/compiler.log")" \
        '[.[] | select(.path != "")] as $submodules |
         {schema_version:1,method:"source",repository:$repo,requested_ref:$ref,source_commit:$commit,
          language:$language,path:$path,sha256:$sha,size_bytes:$size,
          compiler:(if $rch_context[0] == null then $compiler else "RCH remote compilation (compiler identity not attested)" end),
          binaries:$binaries,signed_release:false} +
          (if $language == "rust" then {cargo_features:$cargo_features,
            cargo_no_default_features:$cargo_no_default_features} else {} end) +
          (if $language == "go" then {go_tags:$go_tags,source_entries:$go_entries} else {} end) +
          (if $language == "bash" then {source_entries:$bash_entries} else {} end) +
          (if $toolchain == null then {} else {toolchain:$toolchain} end) +
          (if $go_context[0].go_workspace == null then {} else {go_workspace:$go_context[0].go_workspace} end) +
          (if $go_context[0].go_module == null then {} else {go_module:$go_context[0].go_module} end) +
          ($bun_context[0] // {}) +
          (if $rch_context[0] == null then {} else {rch_delivery:($rch_context[0] + {local_rustc_probe:$compiler})} end) +
          (if ($submodules | length) == 0 then {} else {submodules:$submodules} end)' <<< "$_ISB_SOURCE_GRAPH") || return 1
    (set -C; printf '%s\n' "$receipt" > "$destination/receipt.json") || return 1
    _isb_log "Built $binary from source; SHA256 $sha (not a signed release)"
    printf '%s\n' "$receipt"
)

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
            jq -nc \
                --arg tool "$TOOL_NAME" \
                --arg status "$status" \
                --arg message "$message" \
                --arg version "$version" \
                --arg path "$path" \
                --argjson source_receipt "$_SOURCE_RECEIPT" \
                --argjson freshness "$_RELEASE_FRESHNESS" \
                --argjson binaries "$_INSTALLED_BINARIES_JSON" \
                '{tool: $tool, status: $status, message: $message, version: $version, path: $path}
                 + if $status == "success" then {binaries:$binaries} else {} end
                 + if $status == "success" and $source_receipt != null
                   then {method:"source", signed_release:false, source:$source_receipt} else {} end
                 + if $freshness != null then {freshness:$freshness} else {} end'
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
        *) printf '%s\n' 'cass' ;;
    esac
}

_select_install_family() {
    local platform="$1" names name normalized seen='' primary_key key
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
        case "$seen" in *"|$key|"*) return 4 ;; esac
        seen+="|$key|"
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
    [[ -f "$source" && ! -L "$source" && -s "$source" ]] || return 1
    cp -- "$source" "$destination" || return 1
    for suffix in .sha256 .minisig; do
        if [[ -e "$source$suffix" || -L "$source$suffix" ]]; then
            [[ -f "$source$suffix" && ! -L "$source$suffix" ]] || return 1
            cp -- "$source$suffix" "$destination$suffix" || return 1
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

    esac

    echo "$arch"
}

# Configured targets are distinct from the default table: their cache entries
# are qualified by the actual selected triple, including scalar overrides.
_configured_target_triples() {
    local os="$1"
    local arch="$2"
    case "${os}/${arch}" in

    esac
    return 1
}

# Generic Go releases built with CGO disabled do not select a C-library ABI.
# This table comes from the effective build configuration, never client env.
# Explicit compiler targets and strict release contracts are not included.
_libc_independent_go_platform() {
    case "$1" in

    esac
    return 1
}

# Generated from the explicit raw Bash release recipe. A target outside its
# configured matrix is unavailable even if it would have a native ABI match.
_portable_bash_release() {
    case "$1" in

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

    esac
    _log_error "No exact release asset is configured for $1 ($_TARGET_TRIPLE)"
    return 4
}

# Ordinary native Rust matrices publish colliding secondary names with the
# full compiler triple. Workflow jobs do not own that naming rule. This table
# is frozen from the same per-platform act_job_map routing used by the build.
_native_variant_platform() {
    case "$1" in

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
_SKILL_ARCHIVE_B64='H4sIAAAAAAAAA+Rb63bjRnKe33yKXnmdobgESWmkGUexk9VoRrZ2pZEsyXaczR6xCTRJrHAzGpBEr7w/8wB5hbxPHiJPkq+qGiBAUhp7z/GPnNA+Q6JRXd1d90trMHzxq39G+LzZ36fvnTf7o+Z39Xmxs7/75vX+aLS38/rFaAfv37xQ+7/+1l68KG2hc6Ve6JlJimfgPvb+/+hnMLz648np6SAOfr01iMGv9/ae4P/rV6PXO8L/HbB9tAv+7+yNwP/Rr7el5ef/Of89z+skOjYHytfWdgJj/TzMijBNDtTWURqEyUwd0tHVlbEWw/jWuT9XniqTcBqaQB2dngyvvzlRRarCJDAPSieBsgIVpb6OlC94mIRqHtoizRdqmqexOop0GRiFhUyf/33oqy9NHCYhHsvcpnlfHYaBwdfRXBdfXlz31UXo8Y766lj7hKrPK8Zpbgbqosyz1BpvUoZRoaZprg5P3MJ+mtgy5rOp+7CYqzydpAXmBWaw1SFCdD5RR4dXVzjbMyfvdL6Rg/dxlNncy0yOZWKd+OZZUizSMn+GHgMsNsvNTBfGYgqvaIVIvd7OjgDbXu+gIlOLdEIzWp9ehAmGzjOTyMvDOFtSsyajI+uSmrRXR1HVfZenYbA9AElAk8uT65Ojw9MDdckUOwNWdWl+KMMc7Hc0ZiS20+n1Prz/9v2lystETXRu1JgEa9zrgaphobDpxJ/jiDoBiQqTY8HwziimGramJiDRrRVqOTL8ptMZj8cTbedg0HeX5x++BC4HBww4uY46LL7EwPPLy/dH14D4w9X5B5WWRVaKIAgFGbDiydYPpckXW8rzWBaeePcXC+arT5SOQm1pK3TKw+heL6wqLU7opo8VVhkL/FhNIz2zvHCs/TlY4uVGB3oSGbepQa/XcWL3ifq6DP1bEHVqckOStELVTwBykRvvOILIFWCi8W+bVPnK6AgS7dO46poHUHr0xZwHoR47X5RJ/fD5/ii223JUGSSynUxVAyY3pD+BCLGAijx73rSMIqEB7em9tdhgCJk+SmPoQGCbuzrGJHDVKL/Mc5J1x1A+XQHBV/dpfmsz7ZuK9E7uPa+aIuSkLZ5CUbAzv4FI6KuVzYwPnfRVlqd/MX6xhq1eR239tpvdB9s1Xz0vCmOQa5+FB4fAmCjmNErvD9SUzrCy/z4dKlHmIUvzAlIty8mjNy/iiFZ5/kDqUf3lB+Xl6uWggvnT6M+DTBfzl/XmaEvO3LLBakh0W1R1SRsqQl+zdTN5nua1VLeP2MQXmwISWWhITKQza4Kb2PbhCCBGCm6xwMM0N3aeYIfb7RXXluBvjzDSKmewRjGkItOLKNWB6tLB+kosk5A3TaLFCtJJOWuihJGNAqtiwUVovw3NvbIwDWAkbEXNdsIrqO4IYkirDYt06Eg7IGJGykvU3m6DtO8fMrJ58AuFeSiUztMSj7qBzQjE8/iO1H4D6ZHO9CSMwiKEkQtC66d3MCOCzm++W045hkqpw4sTZUH4WFf6VuQpHbClAqdnXgoPFoc/wvIGqV/GICUzXWYJF/DCqlkJA7826ldquvpC1l4fNw86ziKz6UVYePBkxpnEypJ9N1+ob2AVyZOKkTjCQax4GfXHJL2PTDCDxc91YmHuOp3vydY3fSK2CVtZQAgh0LDwOOttNe+g4zVd31LDwkSN/zYc+Pxu6AyBHXc8cZjrgDRacVTg2EWy5BuCuvr6NMQv0hAYNJzTE6dZhzCAiXV+G6T3MGkhEanD8UOvJ7ERvBw4m07Z1sEDgqcpWSscNDJO6tkhsHEdgHSwKvB8L3PSvxKmnIwRGTUAxf1KT7RPBFWHp6fiJjMNwyhKVR8SC7Hlyk1k7jS9SaOS5MQOhCnMIj5Vw2BvnRDcnQnEOk/MlIKqAcKjlp5eLzLzngwAghGdJCmZZSg59olgqFg0dTggJ/lqxJrBYiD7jIApIX5378npzzWO8+H76hA6hBpOYOjUv/7L9nOWrrnS0sTX6lp5AyzO0ucVqVt/Dh1Ip9M27orRsDizfA2/s0YIIcHzBeF8p8NogaOTzRFM0ExD1gPgRYqjV6rbUhDnKZfOXhhyQjIAkrQcKFmGyhlDjt69bUaUT3lncucJNIhtQ6TKLCCB7kLsQJyIhAV6lWw3ZtKU73QBnBQNHyhQOUW4IlhTEW4EFzqZVYagWvCeZrERS8koV3s1d5DkcOqsiqKYjyYH67ulL5rquanso/SUUBU5qRB7KqhdnKUFqLVQtwbx6e7eXF1fn25vRNiA9gh6izF7v+0yIX736fefxp8iBKClmkEir8R+byPWJSeJXVUysGTWW23hihxvuk3EeTNWFgv3m+1nA1HiB+0GhIf9sx/xvS6/EavodO7Ns671GWVpTYP7C/3mRBZr2t41RH3z9khFm1NE7nZHu3veaAf/Y6iEBkf10KudNgJkQEUTwQLPJqd1W2DT8KF1JGNuhW5R4Os82LCr3hK+/nwCs2WAioW+YVr6/Jzm8LRtRL22YWggsuV0IyLz4Jts6aNrRAg8puFsbVOEaGIh/MnsAKbIClgJ+WG6p7dQrUkJV4jcVSfgPem56iJvpyUjFjIECmsitiY27fhKtT4gy8aI7eehdEZyFaUOArKRRQSUOFZuPoIt1g8eR2cw3ZFJZlCI/dGowlYgxfRJoWXRn4GrINpZyF2FZEnxdFpURO3+bY9sXW6HDP8xKrrYWm36fEIhH9TflhFncepCz5CtcpDe9Tnc8MjjBCuLXJ+/O98cXNcL7o464sRvaHiQIIK9EYxSNMCiGbw94qVfjlmyFUK1ZRZ/YP9PMT07CKp5cBJKruoXJSH1TEL2Ndk7ODMdLWxohwGM/2y2EWWviQMBeaQRdjkJzUE6xaYTaUsKxwZLAVkuzAblX99QkC88KlMA1R1ye3YO5AMo8DAPxi/5jBw8SGWGI6uuNTlCepg1GFsfKUPx0dxIV5UdUaR+bX37tCatQNUU7B34kCRGet1YrNjvXODh6dQWfns7u6/29plLV5IdiWXmCItLEBDA0HOFCCAtymx112tmWxAhMSzS7CMHdLAIOVI5D4J730ius5Ad1Bx2xiQLMw6VPkq8glB5HIEMizgbErQMDlY9shQXDp1QNX3ze0nVYUzAOisCihC5it6HX12fnQ7JZTdT+SfzPo8LfsUy+PfSFupBHPwiPFwyWMVBg78IiytnwNtGiANg7NLIfizNBW/IWDjii6Ha/vtyXzBgnt5bDMSABJOr/IFDVj2FOMqSe7sbUvm/L4M/pOIhiVgVeD8bhuNrhsNn3mShoOT5GrAETkvoZly1BixhzZugmci7jAtKHayWqEiAXRXAMWJ5RqbCoKhrAkuRRjBaWvUP6l2oZwkMXOi3xFqqhlK2U90Nlb3G79WCgxXcNtGZnde1Txl0oPWQWauCdmRzoWypBlyfSiOTRWUhMH/NHNU7ChqH5Pk0gOnQiUlqTTuLathk0Id1XqhTl9HbUk0WZmm3ofvk6sV8s4AGIYVcE8mRazdQuCIFW9KpZGOEjYsCB01WHBGqei1IGAvPL3MMQPM///Gf6q8wxg2Ps3UgIwCQn5PSvzUFjf/pr1vIb/BjS4T0hooaW3080m4wvrf/U1/Bgf9Z/UT/sRtn2nPMpBrLPOtuPu7AkNROSC/un8xaqshjJVlZX2JZE2aGP7ZYfcz7flTvlo0q9dh59NY/7THAqDEvPcbsL8kM1ExSxSKDJWyQkKIJbrL4rmtiCn+wrRhJvb0Wonq0yqM4fpYZRKMWsOTj3+PjnZ157945zDEFWDe0mRY0DyPK0eJMzYP2i77LWvoQyh9/XBCCznWaqZ2RctJB+XOZJzBEGQwvs7sv3BmniNPyGxaRMasj/DaCKhLxsDAxVYgqLbtkj+6CCsQ+IjxnLo6QHHi707lqFaba3SvW9Qze26k7WXitrq6+GuZ2kfiDynkjJEHu9iMyN9W9NFSnNMi/ERnXSibi5LbCMYxIyPWc5I5mHnR2BrCVUnS1tAgMvS3cTqjqZ+18KAnVuLM7UBcQPyAz2NoyOWflZqPgygCwY5ELyl4N1DlLHUYW1SsrgBBFiYBsZ28g9ZxmL6/xen8AhXFZnVVjd6ZBkcbRuPN6oK5AGCvb4I4h8q5nqECxNZ/St7bv26C/gHmDpb2qyuPytpG+rcyuA+FW6nIhla3aFrbqP6soyPDFZjX7uZRRbvTlZSZuseYb8f1MJxBsYX/TnB4GFKIIvSrJaa+MZJK6b/nvJUIdSGvV86AYllNjJAReYKaac6+1qYG5+z0rrZTPaSIp7HoFufmmVTKue1IObXuNiN402jjgaC0KKyTEq/WR1Qi84QfJ3HKjD4KcGBcCtTEEKfVxN41twFvt8YKOGessgyWArufmPqf6t2MCEYHrykzo7TbuehYfu5UzrEIQ8eulWS+H8zQ2Q+Jlk+hYaYj8Fml4vGTGEzipYlQh3YBtGC8AObS5PyRDN8it5FwxzIRD1kacy6t6m1mZz+CsFiK3leqK4FArwATLrgK94yRl2FJr1T0Nk/Jhm3vEfxuehpNc54vhYZZFVcZ8VWYU6G+cDHE+v9puWuZlK/6dMRms3p2pTGk09d653hDfYrg4cY2JggwdKYB0WRCvE0Ophx0WFtMO1oPLume1kO7y050soii5HHugpgZhJPSwX4lomluqJcWhlEF+ZsergZEaKVXvqo8cZsans/26zqHsXGfGSoksC32pqyhuVXVbfbPtJ5tiUqRqrMROgBv5T/XLxM7Vm+Cq78daaVIYSrOFR50bMo93qYjAc102zOH4kXsXUV0qWe34Vab3B+KeR5ebCnWvo9tijnhiNt9w9oSSaUgDJhFLyHNiK5sWqNTDnZnNQjUm7cbarh+n+Qx2CdIHy1foB9WVDsxxHsKtU+dXJJI7DVz1oC340n+PYUT0rbEHFP19Rw2iRVpKlOaeeS7SWOy1YEatx4CbYsIqEHSBaa6XUTmFXGN/PVqH7mHhVLk9QnzUEkUVvbJkf7G/xLFSHqRXXWn7Icm0FCE/rGDyLt2E05Ozk2v1NC56RZcLjEoo749YpBuYuO0n1Zz1M7nhLidxJLbc7WtvBKsU7fWX655SY8fOCwNz9/kXuxx39npVR+uQsIJtvV7HU2PayLivxlyf4x/0T5Smt2VGvxDUZ2NOeMayPerBjiPLUJAA+g6TaUrfrqBcgVNeydACxSlq410pL10Di/EE/OV6TA5U3jIaWELekikETFcwFAExCCkAvZubKHPXfQiSfvArAV8qi9ODc+kAHXOJppW7I7wqCpiAnKKjQCxH18Urz9bEJPfGHmNSL5p3qrrI8akz/TtEeUbNwa3MlVueRdUsHUUujUMSU7gWtceljmVZ7Hkkvsyte1fNi3HVTZOff4nEXbNCnhfOEkVU8imLgGzB4wYUj37hmncIa/+pWTtQs5S8GqCA36UX0jV5KwX+s7pr0ulQowQW9c7UZRnxUhygwx9FVQ/PQs/YHh3DHUA33k+n5Klqu/PYMjCrzRXSpnNstIr1byiaEkFPzE1SxhOT02OVobZw1ML/SGEx8gVuobDgUxNlDZwG+9JmsUmYZYZz3qMSkUosmSA4EFHgKMkzzd3caqF511WbJUqpBiJrdL+5PvY+U1ZPzXYTRaPDQnOvnmmrVNNq4/JId2eU0IKa3VUthVJbt4egWt8VOdW4d1O1gYID6giBGlBriqjSvBEtQV9Kn0KSQPHFBfVV5UQ7/AxPnzvvzTmyZuLw3QxkHoWVwIiDkr92VCW5B4oeFJVbAoOnV315vMUWqCjDBuYG3ozUacu9dNVRen/V6OMrukYxpdJsBUgLE9QlMrOXaw3plyTj0mynG3b8qppJrfMFbR7TpzpCyqDUT52fGtf26ILgEd/dARP4Hs2jOjOaawCPXFZt1lWWrrQl5SPicOnD+4NJyB5yisJEN+n1DgZb9xKnOowMFW/oROO1E4kc7+L9N0QgF+1A4cIHyog4iCCa0D2TuzCo3NYrgHCuPXz3Vjlaf2SNPbz/YApK/+pV1jMqBt2nWhPl4eT/S1dvegL56lUGWew174+NYxGSQLkAi84pNzMYEYG+wdhp6t8OJ6Vd0DLER0Xl5JzffyZk5vuWrg75KFc9tFxDpfI0yC8L/yOtkNDFqWTllONaQOSaKqlYrSkik2ciHNfz3NSFVLobYvvOdrBuSD0Jqo83gopN5JkI1GE0S5FBzmP8fksZ2nGabxKq1m/aea8XIe5FlgljX7tEQnK2u89VWI8tNYww1cL4DrBUycB6Kd25LRuha69nEZBTaxIIH9W3nJDAosdhpHPmNFl7atJTLYLilZAOusWhlAPbcpjmi0keBozn0sAl5Vx2uNTJLbIax9e3OiKvRzeiAMKDmjsDVMohYrdrOU9ebSKyKkeK2vu35rgMjlMCw+UQmOlZuJxdHXzz9GVftM4q6ply0Hqe88dfVcf3peBr6/3JxSS3WslaeHl5fMAT8eOG3RKc9n//FyzDUHVfjxCt5KDbTbjdLu1fuNagyFH3aI6cHcSsq408sOTwZEHNRFqvul7MpYqDtZvIdSWOE2NOcVxE7C702uXdWCxQzFMrF7G32GNtfYxdrWioXuxR/TvMb2tqbvharRK0VJFxwFIP8ZqR3ls28drV1A318fKsdBVN7m69lGvUrd0tG1+bN/XPMvWmGhgUDyuiMSnJ2T+s7259YltG6E6Cz2kAwmYEcHkIfaUuKf3twtucbgO7NShiTjSk774ieXVTgibKdcG8uiRHs9tcZOPDun/o+Mf6yiNvl0w0saATsrFhBuMJ3RWFfZXMUMZhXTU8M66DJxLWvKVPtxZOdTIr4aHEl8q1r6/FaJD1E6BHuS9hmqnpY8vKjVnxxux5XcOUIjBXia+CY071vDCxiKtC+lMJFzhlC8inM+yE421a0H0tHt1Shx/e1RgYfPV2hvhizhDFiGbznJzIoztUmkYIB+iPSHIKpfhg1YPMoVJGM2poJuAbAgY5MvbFiaXbPW2zfQLinl1emGtYf5p+fsmzxWKdX6p7uUXKpwipq9HwBc72jz+cXzcm4YmrhWMOLHIr3oPvaCGgFCMCLgQuOm3M9KppV/M0L+ZcGXIIH9uNQKLMg5o4EnL6++xNGaJCtz4TcQaB6na91Vbi9/5BAl+ueMqd401qK7tVHpXT2vOFTLIaVVSeuNlLO/lWR6U8bbVVnCSkumZHVWOQMGEJcb8pa5BizUUjB2xKyIYYoOrR0ZUfIvMFN7iITXRjtct3xhNvluvYOmngm3jMEb54Rz+i9B6n6+ZmZh4qKHfNTgDdxboKljDXwK4hQd022j5OdOlSkDrdaLToONJxx1yGzlfs5aA+dlNuuOnA3M8bc1iSTyAQTnwpeA5ncyN4oDFMDoYLtev+yR0NF3QQtIDKPcQKVJ7IJzrWnJkgLOMK1BFkCV1RaDnhlInK8Nxt5ESU6nbILaKJpr84snwXq7Lf224S752pyuDHNBnslEmdznfyRzRkfVhJXMvSqs9fVZj6qq4Sgioht8LaN4Pvq+ue5G5YelwppieShNGKixSfzmBUJGqtJt5Up3D5o6tfUlhDIS7fcz1J6E9uXMXSp0ARCSPwQCTuEEEahJB0yx+gQ47oxd1K/VJKP0ub2apVrgW+l3z7685wgDn23nAFzdvd42KB92oU8/fO/diFo380Czj/wAp8ImUsdtH0o745W4GfXJ2rz16PdgScL+Du7Hi7+wS8fLre2Tt4NToYjf6tmvfNFWVBxi2zszPc3R8SPM3jKR4/VdAJBI4IZwsc2c158+p/27u23caRJPvuryCMxozUbYmSL1VuL6YHKt/KO761pb5hUJAoibYJU6IgSnapt7p+Y79jv2Hf95s2zonIJGm5ehoDDObFeqiSyLxnZMbtRHh77+232zAM1PSOzeELEeFaWK/+rpcVEYjUoEPTRA5XI69wnLS3oeYzaFCacDF4WmFdD8EOLNPoH2ghL2wFQ81EhX1c6RwsmEKEkVZzB9IrSoxW8ustzsQmTdNPUR6cUSLD6LPpX53m4LSC9bb2Km3RFHIaT4XZpu5i9sRhddaa2K80sc3hcLZETBrkVGj0Zzcavee+V1QB27uOp7Qm54opKLgormJRY8B0RvdTCvvP1CvQhmjUOPHalDAwUfrn2TSDOoIaVJewnlFZvbaqV+nYVb2JoR+v197kbTEWjeRMGJwwbsBS3fWity44bzbVgEmIfD0oiX7NghrUxzoEvx6EhFtiKGW9tuCAYZ8uoKr8zoxhztauKICGIw9ZbWkP6MKpxUGORclbBTUVvz+3m60tDbkAPD34LJRivyci6t3jwU6dzel+UBZDuJ02Wwhmf2FLyhP/0mp+u2VMT77vbxV8TX6+2Qp40crXXRPmUiIpuEqgSTsPFFo2ThA92++acoYlsh//+9/KC/tGI0Jg//c/eGoT72ussAPp2FmTIhQbfs9CWrUilY+Z1JJ5OloZrWRHEN27MELzevWnQCYXaKfziD5qLT90jLe0767lVrPtbAjVZitHgQVbjoZpZ3CmhYqZRH21MhYN0Q1q7TaMCObsrCtuCROjSScyw5FjBi+oBNVVEYWlCHLT4/5CcJs8Vvu/VQE+oShcDXDzZWs3WZpmS5Opv/66iB33Ve/4CHBbV831AL1cjShdtRvepdkQF4LMGkY7EYmi/EHO6ZwLkfgrwoWjax/NTH6OaDWqFHUxd1qn45iHDImogzC/j+ZxGGFc3/ghyA7CneaGSMiWq/d7fnYtOSh6rdGR1HzMR+OhWx2Ll/8j7Y2yCecVJc2R1PJLV3tsB0u5H0bz1cw7EGV2iCX084vwi/WaLiPAZIxZitLVcJgy0KpBjrUNF73vm5klIX0IL+y76stCyA+mr0n9Z/H+vplbff5CK2Wsm3r/LrMF3TK2UsHjdvi4Q3t657grosGbxunhReCnH9Qe4tWIJpxIbcdO26s3g/P4LpJjXF2wCi5aLfU0u8qbimBYsvdDMjgxEILiz98vRQvBuTxnBgKTJKD8iDwyzdTLXz/QG1OkqmEG5Ya63mhpiQ2ix0RhiObh/GEWHsleDA7kIqIpwZwqeHce3y7CG4Q7yOuu9CZ9irDOKNJBLxqG3fvkdvGNfJP3KtzcCvvh62PgpeQxzgyBJV8dH531RPnFyy6xhwfEUDTy0TwGW4wXojUSOo0i74GAOZ6OpdR/LiczDQYVlhmS86hojXLXQioyB/xn8+iO5nI50KRGA4dQiAsksDmf7EgxvdnUJMWHu/LwJ08WpRd74ckbeVeOFlPMebjI6pwOl4GtCt+ZEZrrQuV1pH82vEqpNLo7RAxpiRaLTq3Qnl9YhYTljBoM347DndY4FIJh/4eLefrNUZz6FmGidQBWmT/FTzf3bUwlu0P0LgxLcmO8cY2zsZO3aMYciU9CpNkTHYdBrRtehOfhz+da7FuQjI+3DGqqzoXEMgjZaaE2enNSMMr54b4rhjEU4T9GzPIq5XZ1vWPvT+bGcYOfFJUqhMoWO1h+PsX88RhP3i3TB3OF0Wi69OUdhQKmJxsmwtKyGN6VI10sJV+N8W7FtZmtaJ4NzdnoK/3i3qKSDlCrhQMz/CWeznGO8GoaXsrLS1lsYYnxozJqrAKCCwCbv47SeMHbyfdzzX4UrzDT13jXbmBPzmmdjBAA7c6SEpO+psGQmEj4l1NYVGTFFU13UgTcVNDtdUc77banx7wcowMwRhoqe1NMTflcsJZ1UThtuRfS9ymZb3l6h1L8+2Wy0C41I8lfi50HesGX1S5usL4WvNvQaOBqAT0cN0RVYnNwt5JR6l15pHtyLXsivH9IO5D8rz6VhUpAdv8RFuBkn98zisixM5MoORLhYpXYHU1f4XlhMPj7IAiDwQengXbV763VTUduCJ0A6QTLLj3qKnE8r3oTPbHWD1PV4h04IzSfU7m8pjew8/6Tnvdu8iv9yp/wLabPLWK385yuTQ27f9kPtq6EdkXrSDmez6I6B58MlYcA7mnBxtWko8V2WexI7abB0InMJFstfR7N71QO+7zPwufZ9C5mHgE1Q2uxn0vl2m9Y0G0E5muONgMJUxK4ho5zoUJezUiI3KoOnUuUMxGdEDJvoUVyiH4+r8KLMSUz+Za5Oe/aa71onSnAAG3BG9r0Fw0z9ju7EC9r0iIrP4sYeMES8JwMn+/EkVAbF6OXPayy4BKsHXb5GQ3VY2Awh6L45Gr7amiinnj6mIgeS6yiW328YEOw2DUUfwf4KivAEHWnEVoyyPmXGjmMFrPZcjRKpmzpp0gUWoIJU0Iix0tsebyCP34OSQvO2BTxTS7Phs1JCFM0Qaezz9K4AZmMgCRhRA/G5eRlNpNyiOJ7jFNkeXBv2MylnC620ZnL/TQqVmWUZals85Srchilky0VcmCEg/Ndq9NyeWjrwHYuoo/JZDkJNGNSYnpZh+JiYr+ncUzc34bMzO28C+NEZEsEcH7w02HnNPBrbJKmrmRtt7l30FaEjvTFnERC13WDDImWFDc6T5A27TIKusJl7WzjLU2mOVzGPaQroeXg5WNdpiNgmjnJd0ItjYWiv4pt3xKWnjpdpiPThVCgq3IKWW+9hrvyVrL9EysYrcLJ8sViPdkSFrqaA87/YnOFlktWSG66sUHuZzxrVIZAExX+LRmietAYFkH5DXJ5E1cDTWOnEMLYprKsjub+8nKhBhcVMt0WTaoBB1rXBC0qF1aFIsR/mJ1MnS0btItSgjfeaFx84G8Ne+K5uhM5HdsvF/WSAW86DZg05g+TuZMmCmHDixq0RG+ig9A3sLmxoeLJDDgQIUoI+Itl0lflU5OHPYukKd2FR/QDrrxZ1FBqDKUl6K8S9dYMynZT4+eDsnH0PNHT+WXT6NpNaCBBUtFO5bSqnf0xyWk6d6V/VfsioDTvKuyo6t0TEpZmk2ypXHufd/ZCMUOzgs24hXiXZQ+QAAIlfKPPBFzGiE9Hw6lPEXZDiMJC1DyZ/xmtxwdkKnkwGA4Ip7ImtxikUK1DKi76dHgyoy9F5B2ovhiUsigSXfoHIH9b5cAyyrbSuzTI3EjMsWMAcXQmw3FSbCOPZ9GcV14aDeX6Z4eG+oMJ0Yk8Tt7e6Kql5mDNqqKcQePzGkpFoVuRvDmWJaqpnaRebIKLhRLlwZAfLi8KjF5pA+DMAhVipKngEKQIO7+g7j1Ks+UYujesqi5VCnybkCNmKbQ7CP+AYTlr0apOfw9ugLSZTaeK4yWgQqSuuR4jPNKbqvjNnGFR2lekYn8SzYp3vnq/UmvDAEOK9bJ4j0io5pHP+3we8t8GuEk6aezs7zZHj4/JoGleo3EmtASPLgHvkFqZF43jz/+D+PbJMmdGj2U5tIycjbT3HrjxY6GaMRQ+50XDbUPLuC0nUIRWFRkqFSefg46RZOneoiJi1wxj3mazefaRaRNKW+XBUaW7R1ME4eKAa1S2l9ezLotmGSqjbl7IE6QwHwge8VB4zYiX5Xbg3EG1pyjRXI3DJV3zGcLF5GQ5E/nHACVQaa+oRMxdcJsuZX3GS6pgIPZkupSrxLsbtIlSXiS0QkiuqD0Qp3NshmY0tVxeUHSqnkeGU8iVUqjuybTEOivX9HhZshAucETvVkYM3BDVEtNoFUOsKpWWJWw3CxUowMYTrvK+A2savDiD2hzyxzfuVMu3hXO31QfItDlWfEFaBOMb3QLnhshHXMwlhUo0bFEBCEZHXyQ26Yhmo+DStUIaQsQPNHFGbLhxx7ZoO2hZ74AGjT5cCDTpvLDFXCF2rPwUCopToyIcTs+MT8eTmXA+PyOq8LDSP93LraQhww1jBwCJTuCmrS2naewRDgzjzlR6rdM1bFgfZEsQWnFp5ibmRXKItHKOV6fOWey7B8aoYnEeaZaqakBKFQZj0AaXKooJF2EWDrYb+xMV8Z8XEZkQBXZbjTctK1KAGZyTMNhvNURLtPeWPExPoLDfxk5LX5STg5Xetxp7vm4Ft/tJc4aqjncRT+T2xeF522q0d1sX7wAjIanV9lp/87tTB3g/yXlBfYb2OFzJHoWOkGoKqcDoFdQRIGQXUQz1cvSxhVV1LbbLkZZ/A7qoALM1j9aBAz8BEL1JhLk8a7f408XG7/HXQjhr2jdfJyLmt/lYKIoB9gRUK8pbnpY4Ofp4OUuFobDZsef06H57x79x0fzVuH331ksC2kklirEoRZkDJTpVOJHPtFIUNYEAhSEsK/onGyG6XQ5PPIUvtSgM958UbTX39/zDAvjCxYVnsqih2RrH/Yg9uLRe7b1eu2U4gk0W/U3+/cDlZdKiAj9fpB/lOhmMneeif8+9AzTDHq8BNxzK3d6XUiFxrJrByF4qJN9nNdWECmCXHiu/xd3pG3vheFocuUfQi15WykjwRVJ8nsNho7LznqZK2Rw2XOT0P0rrIEP6beuF0hmDAIpy+3u/WakPfrNK0f9oac/vjJ+fO37Hhd0h+FFuZkC+ed+5H2Y1yPIquOs56A88r3/U6XX6R2cE8F09IqPGOH4m0inE6PB9p3d63esfXx7e/HLdO7u67P/t+BcCBEV2ebPL/H+4wwv/kPM8sf71Wf/w6ujs8rTfOT2+7K316VxmBZC0yNTAkR52Dt8f94Xb3hzJ92ti0ZA35B4OIU2OK9VpPXQKTCB8ub7WRO+q1zl3TfRwz2j1MQK0ypVbu/vl2kfH7344tTYujns3Z4ddIhw1HkVHwEMOrPeds+YMKrPuHnduDt/3L6/6P1zL0h/3r2+uLq6JhOw+JDOXFJIXfF5R+e/jNDUQo2ocVYFuVLwJ8DT4LnimR+BpoygWlmowtHm9nV/ZzOZX/3WLrfh7+8NvYR+FNteL3iauS4u0xoO1Lpp4ul55BiBbzgl+913wlSzJydn58bO8MtdnZosaLYI/AZTnomGr6xDNkoaL5PDhypa9xZ7jSLaau82WHklts1962caLoVyesGb0Lb8CLoIPSNXyxaBo9KIpfBho/EeCoxfEM9rtdboUCUaELkBCGMdh0hWCgjTUONK83clc2DmRjVAr6csuwq2dBsyzOChSoGt66obGyeFPC2hzw/g+ekyAJBZFi9f/QHO4G1iu2IEzGZrlX1XlnTKzyh0iCU1c6LCFAeUicMazJBfhfSTDRSmojfPoyZ/wejOAB/qjBTp//TWiNkQMnVM+9jWWqRMqRSqH5kt/cIHsFamcHSeW2aPcxctpWEXONoFFgeWWi5cJe+OPM0DGp6P4d8HBFtKznnGwzaS6O5yaCIspxXHkIyilALYpB5zaxmjiClZJvifKC672+yxbmHnzLM+J4ela1uAvIFak5KYLudIItODTF6OuuuCyDrJNjA9yjliOWVznGlKk4Fcpr9K+jwJ0sUtruaYGWwipSm5XpWQDpp8YKISUC4QqOo413k9dMYOXY1h1wKruQqOW2/7uLjbgsI2DAy0b7fwwmKsOgdLCYxQaYogkeNC898yv1GKZaAKVeNGwSGacqGceuPIdfVbOSFMi0KuphuzOnQlgQ8SgNGjc5t3z4H6xmOUHYShU27yTY7UcIlzItC+5TSfhUTJ6EDJ4Arw9h9XeTEJ9yiwu5KNvpiFk0gitn6Zcyohy+aQsoYGtQbbGKF9pMBGTl8jaaHAw/GT5RjKf/GsHNcsB+Erij1VyX7tfTtKVCMFxSm8R9MBPlTJfMOmbdfOCxsrqhfTsOtqq3D5rd49zovS0qRv/V0lKf0Ki0F55dxTBReomoDxzESVq2bcrZ3EP90nubMnVv75ikNQfdfTVUBu5q1GPa6PdudzhUu3f/QdrXj+vn9fP6+f18/p5/bx+Xj+vn9fP6+f18099/h+HKgfhAHgAAA=='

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
    local feature tag expected_go_tags='[]'
    for feature in ${SOURCE_CARGO_FEATURES[@]+"${SOURCE_CARGO_FEATURES[@]}"}; do args+=(--feature "$feature"); done
    $SOURCE_CARGO_NO_DEFAULT_FEATURES && args+=(--no-default-features)
    for tag in ${SOURCE_GO_TAGS[@]+"${SOURCE_GO_TAGS[@]}"}; do args+=(--go-tag "$tag"); done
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
        --arg primary "$_PRIMARY_INSTALL_NAME" --argjson expected "$expected_names" --argjson go_tags "$expected_go_tags" '
        length == 1 and (.[0] | type == "object" and .schema_version == 1 and
        .method == "source" and .signed_release == false and
        .repository == $repo and .requested_ref == $ref and .language == $language and
        (if $language == "go" then .go_tags == $go_tags else true end) and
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
install.sh - Install cass

Usage:
  curl -sSfL https://raw.githubusercontent.com/Dicklesworthstone/coding_agent_session_search/main/install.sh | bash
  curl -sSfL https://raw.githubusercontent.com/Dicklesworthstone/coding_agent_session_search/main/install.sh | bash -s -- -v 1.2.3
  curl -sSfL https://raw.githubusercontent.com/Dicklesworthstone/coding_agent_session_search/main/install.sh | bash -s -- --json

Options:
  -v, --version VERSION    Install a version (1.2.3 selects v1.2.3; default: latest)
  --release-tag TAG        Use the exact published tag, including an unprefixed 1.2.3
  -d, --dir DIR            Installation directory (default: ~/.local/bin)
  -y, --yes                Replace an existing binary without asking
  --recover               With --yes: recover a stopped installation (Python 3 required)
  --mode vibe|safe         vibe (default) also installs agent skills; safe installs
                           only the verified release binary (no skills, no source builds)
  --verify                 Verify checksums (always enabled)
  --require-signatures     Require a configured key and valid minisign signature
  --json                   Output JSON for automation
  --non-interactive        No prompts, fail on missing consent
  --cache-dir DIR          Cache directory (default: ~/.cache/dsr/installers)
  --offline [ARCHIVE]      No network; requires --version or --release-tag and local checksum evidence
  --prefer-gh              Prefer gh release download for private repos
  --from-source            Build source instead of downloading (explicit code-execution consent)
  --allow-source-build     Allow source fallback when discovery/download is unavailable
  --install-toolchain      With source consent: bootstrap a missing compiler for this build
  --source-ref REF         With --from-source: HEAD, full SHA, refs/heads/* or refs/tags/*
  --source-timeout SECONDS  Per-command source-build limit (default: 3600)
  --source-if-stale N       With --allow-source-build: build head if latest is >N commits behind
  --allow-build            Alias for --allow-source-build
  --build-timeout SECONDS   Alias for --source-timeout
  --prefer-source-if-stale  Use --source-if-stale with a default threshold of 10
  --stale-threshold N       Threshold for --prefer-source-if-stale (0 through 999999)
  --no-skills              Skip AI coding agent skill installation
  --libc gnu|musl          Linux build variant to install (default: this system's C library)
  --help                   Show this help

AI Coding Agent Skills:
  The installer automatically installs skills for Claude Code and Codex CLI.
  Skills teach AI agents about the tool's commands, workflows, and best practices.
  Use --no-skills to skip skill installation.

Safety:
  - Never overwrites without asking (unless --yes)
  - Verifies checksums by default
  - Supports offline installation from cached archives
  - Caches downloads for future offline use
  - Source builds are opt-in, never signed releases, and never cached as releases
  - --yes permits replacement only; it does not authorize source execution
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
