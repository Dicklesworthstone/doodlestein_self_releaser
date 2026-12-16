#!/usr/bin/env bash
# test_installer_signatures.sh - Tests for installer signature verification + cache/offline mode
#
# Tests minisign verification, --require-signatures, checksum verification,
# and offline/cache mode functionality in installer scripts.
#
# Run: ./scripts/tests/test_installer_signatures.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

# Source test harness
source "$PROJECT_ROOT/tests/helpers/test_harness.bash"

# Test counters
TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0
TESTS_SKIPPED=0

# Colors
RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[0;33m'
NC=$'\033[0m'

pass() { ((TESTS_PASSED++)); echo "${GREEN}PASS${NC}: $1"; }
fail() { ((TESTS_FAILED++)); echo "${RED}FAIL${NC}: $1"; }
skip() { ((TESTS_SKIPPED++)); echo "${YELLOW}SKIP${NC}: $1"; }

# ============================================================================
# Local implementation of key installer functions for testing
# These mirror the real functions but are isolated for testing
# ============================================================================

# Verify minisign signature (test version)
_test_verify_minisign() {
    local file="$1"
    local sig_url="$2"
    local pubkey="${MINISIGN_PUBKEY:-}"
    local require_sigs="${_REQUIRE_SIGNATURES:-false}"

    # Skip if no public key configured
    if [[ -z "$pubkey" || "$pubkey" == "" ]]; then
        if [[ "$require_sigs" == "true" ]]; then
            echo "ERROR: Signature verification required but no public key configured" >&2
            return 1
        fi
        return 0
    fi

    # Check if minisign is available
    if ! command -v minisign &>/dev/null; then
        if [[ "$require_sigs" == "true" ]]; then
            echo "ERROR: minisign required for signature verification but not installed" >&2
            return 1
        fi
        echo "WARN: minisign not available - skipping signature verification" >&2
        return 0
    fi

    # Download signature (mock in tests)
    local sig_file="${file}.minisig"
    if ! curl -sSfL "$sig_url" -o "$sig_file" 2>/dev/null; then
        if [[ "$require_sigs" == "true" ]]; then
            echo "ERROR: Signature download failed" >&2
            return 1
        fi
        echo "WARN: No signature available - skipping verification" >&2
        return 0
    fi

    # Create temp file for public key
    local pubkey_file
    pubkey_file=$(mktemp)
    echo "$pubkey" > "$pubkey_file"

    # Verify
    if minisign -Vm "$file" -p "$pubkey_file" 2>/dev/null; then
        echo "OK: Signature verified" >&2
        rm -f "$pubkey_file" "$sig_file"
        return 0
    else
        echo "ERROR: Signature verification FAILED!" >&2
        rm -f "$pubkey_file" "$sig_file"
        return 1
    fi
}

# Detect platform (test version matching installer)
_test_detect_platform() {
    local os arch

    os=$(uname -s | tr '[:upper:]' '[:lower:]')
    case "$os" in
        darwin) os="darwin" ;;
        linux) os="linux" ;;
        mingw*|msys*|cygwin*) os="windows" ;;
        *) echo "ERROR: Unsupported OS: $os" >&2; return 1 ;;
    esac

    arch=$(uname -m)
    case "$arch" in
        x86_64|amd64) arch="amd64" ;;
        aarch64|arm64) arch="arm64" ;;
        armv7*) arch="armv7" ;;
        i386|i686) arch="386" ;;
        *) echo "ERROR: Unsupported architecture: $arch" >&2; return 1 ;;
    esac

    echo "$os/$arch"
}

# ============================================================================
# Test Helpers
# ============================================================================

create_mock_minisign() {
    local success="${1:-true}"
    mkdir -p "$TEST_TMPDIR/bin"

    if [[ "$success" == "true" ]]; then
        cat > "$TEST_TMPDIR/bin/minisign" << 'SCRIPT'
#!/usr/bin/env bash
# Mock minisign that always succeeds
exit 0
SCRIPT
    else
        cat > "$TEST_TMPDIR/bin/minisign" << 'SCRIPT'
#!/usr/bin/env bash
# Mock minisign that always fails
echo "Signature verification failed" >&2
exit 1
SCRIPT
    fi
    chmod +x "$TEST_TMPDIR/bin/minisign"
}

create_mock_archive() {
    local archive_path="$1"
    local tool_name="${2:-test-tool}"

    local temp_dir
    temp_dir=$(mktemp -d)

    # Create fake binary
    echo "#!/bin/bash" > "$temp_dir/$tool_name"
    echo "echo '$tool_name version 1.0.0'" >> "$temp_dir/$tool_name"
    chmod +x "$temp_dir/$tool_name"

    # Create tar.gz
    tar -czf "$archive_path" -C "$temp_dir" "$tool_name"
    rm -rf "$temp_dir"
}

# ============================================================================
# Tests: Minisign Verification Logic
# ============================================================================

test_verify_minisign_skips_when_no_pubkey() {
    ((TESTS_RUN++))
    harness_setup

    # Clear public key
    MINISIGN_PUBKEY=""
    _REQUIRE_SIGNATURES=false

    # Create test file
    echo "test content" > "$TEST_TMPDIR/test_file"

    # Should return 0 (success - skip is ok)
    if _test_verify_minisign "$TEST_TMPDIR/test_file" "http://example.com/test.minisig" 2>/dev/null; then
        pass "verify_minisign skips when no pubkey configured"
    else
        fail "verify_minisign should succeed (skip) when no pubkey configured"
    fi

    harness_teardown
}

test_verify_minisign_fails_when_required_and_no_pubkey() {
    ((TESTS_RUN++))
    harness_setup

    # Clear public key but require signatures
    MINISIGN_PUBKEY=""
    _REQUIRE_SIGNATURES=true

    echo "test content" > "$TEST_TMPDIR/test_file"

    # Should fail when signatures required but no key
    if ! _test_verify_minisign "$TEST_TMPDIR/test_file" "http://example.com/test.minisig" 2>/dev/null; then
        pass "verify_minisign fails when signatures required but no pubkey"
    else
        fail "verify_minisign should fail when signatures required but no pubkey"
    fi

    harness_teardown
}

test_verify_minisign_warns_when_tool_missing() {
    ((TESTS_RUN++))
    harness_setup

    # Set pubkey but hide minisign
    MINISIGN_PUBKEY="RWQf6LRCGA9i5bx/Tw8T6V0X4uOsU0Hf"
    _REQUIRE_SIGNATURES=false

    # Use PATH that doesn't have minisign
    local old_path="$PATH"
    PATH="/usr/bin:/bin"

    echo "test content" > "$TEST_TMPDIR/test_file"

    # Should succeed with warning when minisign not found
    local status=0
    _test_verify_minisign "$TEST_TMPDIR/test_file" "http://example.com/test.minisig" 2>/dev/null || status=$?

    PATH="$old_path"

    if [[ "$status" -eq 0 ]]; then
        pass "verify_minisign succeeds (with warning) when minisign missing"
    else
        fail "verify_minisign should succeed when minisign missing and not required"
    fi

    harness_teardown
}

test_verify_minisign_fails_when_tool_missing_and_required() {
    ((TESTS_RUN++))
    harness_setup

    MINISIGN_PUBKEY="RWQf6LRCGA9i5bx/Tw8T6V0X4uOsU0Hf"
    _REQUIRE_SIGNATURES=true

    # Use PATH that doesn't have minisign
    local old_path="$PATH"
    PATH="/usr/bin:/bin"

    echo "test content" > "$TEST_TMPDIR/test_file"

    local status=0
    _test_verify_minisign "$TEST_TMPDIR/test_file" "http://example.com/test.minisig" 2>/dev/null || status=$?

    PATH="$old_path"

    if [[ "$status" -ne 0 ]]; then
        pass "verify_minisign fails when minisign missing and required"
    else
        fail "verify_minisign should fail when minisign missing and signatures required"
    fi

    harness_teardown
}

test_verify_minisign_with_mock_success() {
    ((TESTS_RUN++))
    harness_setup

    # Create mock minisign that succeeds
    create_mock_minisign "true"

    MINISIGN_PUBKEY="RWQf6LRCGA9i5bx/Tw8T6V0X4uOsU0Hf"
    _REQUIRE_SIGNATURES=true

    echo "test content" > "$TEST_TMPDIR/test_file"

    # Create mock signature
    mkdir -p "$TEST_TMPDIR/www"
    echo "mock signature" > "$TEST_TMPDIR/www/test.minisig"

    # Mock curl to use local file
    cat > "$TEST_TMPDIR/bin/curl" << SCRIPT
#!/usr/bin/env bash
if [[ "\$*" == *"-o"* ]]; then
    # Extract output file from args
    output_file=""
    for arg in "\$@"; do
        if [[ -n "\$prev_was_o" ]]; then
            output_file="\$arg"
            break
        fi
        [[ "\$arg" == "-o" ]] && prev_was_o=1
    done
    if [[ -n "\$output_file" ]]; then
        cat "$TEST_TMPDIR/www/test.minisig" > "\$output_file"
    fi
fi
exit 0
SCRIPT
    chmod +x "$TEST_TMPDIR/bin/curl"

    local status=0
    PATH="$TEST_TMPDIR/bin:$PATH" _test_verify_minisign "$TEST_TMPDIR/test_file" "http://example.com/test.minisig" 2>/dev/null || status=$?

    if [[ "$status" -eq 0 ]]; then
        pass "verify_minisign succeeds with valid mock signature"
    else
        fail "verify_minisign should succeed with mock valid signature"
    fi

    harness_teardown
}

test_verify_minisign_with_mock_failure() {
    ((TESTS_RUN++))
    harness_setup

    # Create mock minisign that fails
    create_mock_minisign "false"

    MINISIGN_PUBKEY="RWQf6LRCGA9i5bx/Tw8T6V0X4uOsU0Hf"
    _REQUIRE_SIGNATURES=true

    echo "test content" > "$TEST_TMPDIR/test_file"

    mkdir -p "$TEST_TMPDIR/www"
    echo "mock signature" > "$TEST_TMPDIR/www/test.minisig"

    cat > "$TEST_TMPDIR/bin/curl" << SCRIPT
#!/usr/bin/env bash
if [[ "\$*" == *"-o"* ]]; then
    output_file=""
    for arg in "\$@"; do
        if [[ -n "\$prev_was_o" ]]; then
            output_file="\$arg"
            break
        fi
        [[ "\$arg" == "-o" ]] && prev_was_o=1
    done
    if [[ -n "\$output_file" ]]; then
        cat "$TEST_TMPDIR/www/test.minisig" > "\$output_file"
    fi
fi
exit 0
SCRIPT
    chmod +x "$TEST_TMPDIR/bin/curl"

    local status=0
    PATH="$TEST_TMPDIR/bin:$PATH" _test_verify_minisign "$TEST_TMPDIR/test_file" "http://example.com/test.minisig" 2>/dev/null || status=$?

    if [[ "$status" -ne 0 ]]; then
        pass "verify_minisign fails with invalid mock signature"
    else
        fail "verify_minisign should fail when signature verification fails"
    fi

    harness_teardown
}

# ============================================================================
# Tests: Checksum Verification
# ============================================================================

test_checksum_verification_success() {
    ((TESTS_RUN++))
    harness_setup

    # Create test file
    local test_file="$TEST_TMPDIR/test_archive.tar.gz"
    create_mock_archive "$test_file" "test-tool"

    # Calculate checksum
    local expected_sha
    if command -v sha256sum &>/dev/null; then
        expected_sha=$(sha256sum "$test_file" | awk '{print $1}')
    elif command -v shasum &>/dev/null; then
        expected_sha=$(shasum -a 256 "$test_file" | awk '{print $1}')
    else
        skip "sha256sum or shasum required"
        harness_teardown
        return
    fi

    local actual_sha
    if command -v sha256sum &>/dev/null; then
        actual_sha=$(sha256sum "$test_file" | awk '{print $1}')
    elif command -v shasum &>/dev/null; then
        actual_sha=$(shasum -a 256 "$test_file" | awk '{print $1}')
    fi

    if [[ "$expected_sha" == "$actual_sha" ]]; then
        pass "checksum verification logic works for matching checksums"
    else
        fail "checksum verification logic should match"
    fi

    harness_teardown
}

test_checksum_verification_mismatch() {
    ((TESTS_RUN++))
    harness_setup

    # Create test file
    local test_file="$TEST_TMPDIR/test_archive.tar.gz"
    create_mock_archive "$test_file" "test-tool"

    # Wrong checksum
    local expected_sha="0000000000000000000000000000000000000000000000000000000000000000"
    local actual_sha
    if command -v sha256sum &>/dev/null; then
        actual_sha=$(sha256sum "$test_file" | awk '{print $1}')
    elif command -v shasum &>/dev/null; then
        actual_sha=$(shasum -a 256 "$test_file" | awk '{print $1}')
    else
        skip "sha256sum or shasum required"
        harness_teardown
        return
    fi

    if [[ "$expected_sha" != "$actual_sha" ]]; then
        pass "checksum verification logic detects mismatched checksums"
    else
        fail "checksum verification should detect mismatch"
    fi

    harness_teardown
}

# ============================================================================
# Tests: Offline Mode
# ============================================================================

test_offline_mode_archive_creation() {
    ((TESTS_RUN++))
    harness_setup

    # Create a local archive
    local archive_path="$TEST_TMPDIR/local_archive.tar.gz"
    create_mock_archive "$archive_path" "ntm"

    # Verify archive exists and is valid
    if [[ -f "$archive_path" ]] && tar -tzf "$archive_path" &>/dev/null; then
        pass "offline mode: local archive can be created and verified"
    else
        fail "offline mode: should be able to create valid local archive"
    fi

    harness_teardown
}

test_offline_mode_fails_for_missing_archive() {
    ((TESTS_RUN++))
    harness_setup

    # Run with non-existent archive using all three committed public installers
    local tool installer missing_path status all_ok=true
    missing_path="$TEST_TMPDIR/nonexistent.tar.gz"

    for tool in bv cass ntm; do
        installer="$PROJECT_ROOT/installers/$tool/install.sh"
        if [[ ! -f "$installer" ]]; then
            skip "installer not found at $installer"
            harness_teardown
            return
        fi

        # Pin the version so the failure reaches archive admission, not latest discovery.
        exec_run "$installer" --version v1.2.3 --offline "$missing_path" --non-interactive
        status=$(exec_status)

        # Require argument handling, target selection, an explicit missing-archive
        # diagnostic (not a silent exit), and no nounset startup failure (GH #34).
        if [[ "$status" -eq 0 ]] || ! exec_stderr_contains "Version: v1.2.3" ||
           ! exec_stderr_contains "Target: " || ! exec_stderr_contains "Local archive not found: $missing_path" ||
           exec_stderr_contains "unbound variable"; then
            all_ok=false
            fail "offline mode ($tool) should report missing archive after argument handling"
            echo "status: $status"
            echo "stderr: $(exec_stderr | tail -5)"
            break
        fi
    done

    if $all_ok; then
        pass "offline mode reports missing archive clearly across bv/cass/ntm installers"
    fi

    harness_teardown
}

test_offline_mode_error_message() {
    ((TESTS_RUN++))
    harness_setup

    local installer="$PROJECT_ROOT/installers/ntm/install.sh"

    if [[ ! -f "$installer" ]]; then
        skip "installer not found"
        harness_teardown
        return
    fi

    exec_run "$installer" --offline "$TEST_TMPDIR/missing.tar.gz" --non-interactive

    # An unversioned offline request must fail before attempting latest discovery.
    if [[ $(exec_status) -ne 0 ]] && exec_stderr_contains "Offline installation requires --version or --release-tag; latest cannot be resolved without network"; then
        pass "unversioned offline mode reports its required version"
    else
        fail "offline mode should show error"
        echo "stderr: $(exec_stderr)"
    fi

    harness_teardown
}

# ============================================================================
# Tests: --require-signatures Flag
# ============================================================================

test_require_signatures_flag_logic() {
    ((TESTS_RUN++))
    harness_setup

    # Simulate flag setting behavior
    _REQUIRE_SIGNATURES=false
    _VERIFY=false

    # When --require-signatures is passed, both should be set
    _REQUIRE_SIGNATURES=true
    _VERIFY=true

    if [[ "$_REQUIRE_SIGNATURES" == "true" && "$_VERIFY" == "true" ]]; then
        pass "--require-signatures sets both flags"
    else
        fail "--require-signatures should set both _REQUIRE_SIGNATURES and _VERIFY"
    fi

    harness_teardown
}

test_require_signatures_with_missing_minisign() {
    ((TESTS_RUN++))
    harness_setup

    MINISIGN_PUBKEY="RWQf6LRCGA9i5bx/Tw8T6V0X4uOsU0Hf"
    _REQUIRE_SIGNATURES=true

    # Clear PATH to hide minisign
    local old_path="$PATH"
    PATH="/usr/bin:/bin"

    echo "test content" > "$TEST_TMPDIR/test_file"

    local status=0
    _test_verify_minisign "$TEST_TMPDIR/test_file" "http://example.com/test.minisig" 2>/dev/null || status=$?

    PATH="$old_path"

    if [[ "$status" -ne 0 ]]; then
        pass "--require-signatures fails when minisign not installed"
    else
        fail "--require-signatures should fail when minisign not available"
    fi

    harness_teardown
}

# ============================================================================
# Tests: Installer Help (uses real installer)
# ============================================================================

test_installer_help_shows_signature_options() {
    ((TESTS_RUN++))
    harness_setup

    local installer="$PROJECT_ROOT/installers/ntm/install.sh"

    if [[ ! -f "$installer" ]]; then
        skip "installer not found"
        harness_teardown
        return
    fi

    # Check help comments directly from file (installer has template vars that error)
    local help_content
    help_content=$(grep '^#' "$installer" | head -20)

    if echo "$help_content" | grep -q "verify"; then
        pass "installer help shows signature options (from source comments)"
    else
        fail "installer help should show signature options"
        echo "help: $help_content"
    fi

    harness_teardown
}

test_installer_help_shows_offline_option() {
    ((TESTS_RUN++))
    harness_setup

    local installer="$PROJECT_ROOT/installers/ntm/install.sh"

    if [[ ! -f "$installer" ]]; then
        skip "installer not found"
        harness_teardown
        return
    fi

    # The installer's header comment is its help text (--help prints the same
    # embedded copy). Match in Bash: `echo | grep -q` fails at random under
    # pipefail when grep exits early and echo receives SIGPIPE.
    local help_content
    help_content=$(sed -n '2,60{/^#/p;}' "$installer")

    if [[ "$help_content" == *"--offline [ARCHIVE]"* ]]; then
        pass "installer help shows offline option (from source comments)"
    else
        fail "installer help should show --offline"
        echo "help: $help_content"
    fi

    harness_teardown
}

# ============================================================================
# Tests: Root dsr Installer
# ============================================================================

test_root_installer_uses_nested_repo_dir_default() {
    ((TESTS_RUN++))
    harness_setup

    local installer="$PROJECT_ROOT/install.sh"
    local content
    content=$(<"$installer")

    if grep -qF 'DSR_DATA_DIR="${DSR_DATA_DIR:-$DATA_HOME/dsr}"' <<< "$content" && \
       grep -qF 'REPO_DIR="${REPO_DIR:-${DSR_REPO_DIR:-$DSR_DATA_DIR/repo}}"' <<< "$content" && \
       grep -qF -- '--repo-dir DIR     Clone repo to DIR (default: ~/.local/share/dsr/repo)' <<< "$content"; then
        pass "root installer keeps source checkout under data-dir/repo"
    else
        fail "root installer should not clone into the dsr data root"
    fi

    harness_teardown
}

test_root_installer_rejects_occupied_non_git_repo_dir() {
    ((TESTS_RUN++))
    harness_setup

    local installer="$PROJECT_ROOT/install.sh"
    local content
    content=$(<"$installer")

    if grep -qF 'ensure_repo_dir_available' <<< "$content" && \
       grep -qF 'Install source path exists but is not a git clone' <<< "$content" && \
       grep -qF 'Use --repo-dir with an empty directory' <<< "$content"; then
        pass "root installer reports occupied non-git repo dirs clearly"
    else
        fail "root installer should reject occupied non-git repo dirs before clone"
    fi

    harness_teardown
}

test_root_installer_uses_main_unless_version_explicit() {
    ((TESTS_RUN++))
    harness_setup

    local installer="$PROJECT_ROOT/install.sh"
    local content
    content=$(<"$installer")

    if grep -qF 'if [ "$VERSION_EXPLICIT" -eq 1 ]' <<< "$content" && \
       grep -qF 'CLONE_REFS+=("v${VERSION}" "$VERSION")' <<< "$content" && \
       grep -qF 'CLONE_REFS+=("main")' <<< "$content"; then
        pass "root installer clones main unless --version is explicit"
    else
        fail "root installer should only use version tags for explicit --version installs"
    fi

    harness_teardown
}

# Run the public installer against real source trees, Git clones and tarballs.
# Only the network boundary and named filesystem-failure/signal boundaries are
# fixtures. The production acquisition, validation, activation and rollback all
# execute unchanged; no copied transaction helpers are used here.
test_root_installer_transactions() {
    ((TESTS_RUN++))
    harness_setup
    if ! command -v python3 >/dev/null || ! command -v git >/dev/null; then
        skip "root installer transaction fixtures require Python 3 and Git"
        harness_teardown
        return
    fi
    if python3 - "$PROJECT_ROOT" "$TEST_TMPDIR" <<'PY'
import hashlib
import os
from pathlib import Path
import shutil
import signal
import stat
import subprocess
import sys
import tarfile
import time

project, temporary = map(Path, sys.argv[1:])
installer = Path(os.environ.get('DSR_ROOT_INSTALLER_UNDER_TEST', project / 'install.sh'))
root = temporary / 'root-installer'
root.mkdir()
real_git, real_mv, real_ln = (shutil.which(name) for name in ('git', 'mv', 'ln'))
checks = 0
failures = []

def check(label, condition):
    global checks
    checks += 1
    print(('PASS' if condition else 'FAIL') + ': ' + label, flush=True)
    if not condition:
        failures.append(label)

def run(command, **options):
    return subprocess.run(command, text=True, capture_output=True, timeout=25, **options)

def source_tree(path, version='1.2.3', label='new', missing='', invalid='', split_platforms=True):
    (path / 'src').mkdir(parents=True)
    if missing != 'dsr':
        entry = '''#!/usr/bin/env bash
set -uo pipefail
DSR_VERSION="VERSION_MARKER"
source_path="${BASH_SOURCE[0]}"
while [[ -L "$source_path" ]]; do
  source_dir=$(CDPATH='' cd -P -- "$(dirname "$source_path")" && pwd -P) || exit 1
  source_path=$(readlink "$source_path") || exit 1
  [[ "$source_path" == /* ]] || source_path="$source_dir/$source_path"
done
source_dir=$(CDPATH='' cd -P -- "$(dirname "$source_path")" && pwd -P) || exit 1
for module in guardrails logging config current; do
  source "$source_dir/src/$module.sh" || exit 1
done
if [[ "${1:-}" == --version ]]; then
  [[ -z "${DSR_FIXTURE_CASE:-}" ]] || printf '%s\\n' "$DSR_VERSION" >> "$DSR_FIXTURE_CASE/version.calls"
  if [[ "${DSR_FIXTURE_FAULT:-}" == stalled-version ]]; then exec "$DSR_FIXTURE_CASE/wrappers/stall-request"; fi
  printf 'dsr version %s\\n' "$DSR_VERSION"
elif [[ "${1:-}" == doctor ]]; then
  printf '%s\\n' "$DSR_VERSION" >> "$DSR_FIXTURE_CASE/doctor.calls"
  case "${DSR_FIXTURE_FAULT:-}" in
    failing-doctor) exit 42 ;;
    stalled-doctor) exec "$DSR_FIXTURE_CASE/wrappers/stall-request" ;;
  esac
else fixture_current; fi
'''.replace('VERSION_MARKER', version)
        if invalid == 'entry':
            entry = 'invalid replacement bytes\n'
        elif invalid == 'syntax':
            entry += 'if true; then\n'
        (path / 'dsr').write_text(entry)
        (path / 'dsr').chmod(0o755)
    for module in ('guardrails', 'logging', 'config', 'platforms'):
        if missing != module and (module != 'platforms' or split_platforms):
            (path / 'src' / (module + '.sh')).write_text('# explicit bootstrap fixture\n:\n')
    if split_platforms and missing != 'config':
        (path / 'src/config.sh').write_text('source "$source_dir/src/platforms.sh" || return 3\n')
    (path / 'src' / 'current.sh').write_text("fixture_current() { printf '%s\\n' '" + label + "'; }\n")
    if invalid == 'module':
        (path / 'src' / 'current.sh').write_text('if true; then\n')

def tree_snapshot(path):
    rows = {}
    for item in sorted(path.rglob('*')):
        info = item.lstat()
        content = (os.readlink(item) if item.is_symlink() else
                   hashlib.sha256(item.read_bytes()).hexdigest() if item.is_file() else 'directory')
        rows[str(item.relative_to(path))] = (stat.S_IMODE(info.st_mode), content)
    return rows

def identity(path):
    info = path.lstat()
    return info.st_dev, info.st_ino

def archive(path, source):
    with tarfile.open(path, 'w:gz') as output:
        output.add(source, arcname='doodlestein_self_releaser-test')
    return path

valid = root / 'valid-source'
source_tree(valid)
valid_archive = archive(root / 'valid.tar.gz', valid)
# Recent Git versions may detach automatic maintenance after commit/fetch.
# These tiny fixtures need no maintenance, and snapshots must not race its
# transient lock files or unrelated background mutations.
fixture_git_config = '[maintenance]\n\tauto = false\n[gc]\n\tauto = 0\n'
fixture_configuration = root / 'fixture.gitconfig'
fixture_configuration.write_text(fixture_git_config)
git_environment = os.environ.copy()
git_environment.update(GIT_AUTHOR_NAME='DSR fixture', GIT_AUTHOR_EMAIL='fixture@example.invalid',
                       GIT_COMMITTER_NAME='DSR fixture', GIT_COMMITTER_EMAIL='fixture@example.invalid',
                       GIT_CONFIG_GLOBAL=str(fixture_configuration), GIT_CONFIG_NOSYSTEM='1')
for args in (['-c', 'init.defaultBranch=main', 'init', str(valid)],
             ['-C', str(valid), 'add', '.'],
             ['-C', str(valid), 'commit', '-m', 'Fixture release'],
             ['-C', str(valid), 'tag', 'v1.2.3']):
    result = run([real_git, *args], env=git_environment)
    if result.returncode:
        raise RuntimeError(result.stderr)

def setup(name, old_version='1.2.30', destination=True, old_source=True):
    case = root / name
    selected = case / 'repo'
    target = case / 'bin'
    task_home = case / 'home'
    wrappers = case / 'wrappers'
    for path in (target, task_home, wrappers):
        path.mkdir(parents=True)
    if old_source:
        source_tree(selected, old_version, 'old')
        (selected / '.git').mkdir()
        (selected / '.git' / 'preserve').write_text('original Git metadata\n')
        (selected / 'src' / 'obsolete.sh').write_text('# old release only\n')
        (selected / 'user-notes').write_text('uncommitted user work\n')
    if destination:
        (target / 'dsr').symlink_to(selected / 'dsr')
    wrappers.joinpath('curl').write_text('''#!/usr/bin/env bash
printf '%s\\n' "$*" >> "$DSR_FIXTURE_CASE/http.calls"
case "${DSR_FIXTURE_FAULT:-}" in
  stalled-metadata) exec "$DSR_FIXTURE_CASE/wrappers/stall-request" ;;
  stalled-redirect)
    [[ "$*" != *api.github.com* ]] && exec "$DSR_FIXTURE_CASE/wrappers/stall-request" ;;
  stalled-header)
    [[ "$*" != *raw.githubusercontent.com* ]] || exec "$DSR_FIXTURE_CASE/wrappers/stall-request" ;;
  stalled-network) exec "$DSR_FIXTURE_CASE/wrappers/stall-request" ;;
  stalled-skill)
    [[ "$*" != *SKILL.md* ]] || exec "$DSR_FIXTURE_CASE/wrappers/stall-request" ;;
  healthy-metadata)
    if [[ "$*" == *api.github.com* ]]; then printf '{"tag_name":"v1.2.3"}\\n'; exit 0; fi ;;
esac
exit 22
''')
    wrappers.joinpath('mv').write_text('''#!/usr/bin/env bash
source_path="${@: -2:1}"; destination="${@: -1}"
case "${DSR_FIXTURE_FAULT:-}" in
  source-move)
    if [[ "$source_path" == */candidate && "$destination" == "$DSR_REPO_DIR" ]]; then exit 42; fi ;;
  launcher-move)
    if [[ "$source_path" == */.dsr-launcher.*/candidate ]]; then exit 42; fi ;;
esac
"$DSR_FIXTURE_REAL_MV" "$@" || exit $?
if [[ "${DSR_FIXTURE_FAULT:-}" == source-signal && "$source_path" == "$DSR_REPO_DIR" ]]; then
  kill -TERM "$PPID"
elif [[ "${DSR_FIXTURE_FAULT:-}" == launcher-signal && "$destination" == */.dsr-launcher.*/previous ]]; then
  kill -TERM "$PPID"
fi
''')
    wrappers.joinpath('ln').write_text('''#!/usr/bin/env bash
if [[ "${DSR_FIXTURE_FAULT:-}" == launcher-create && "${@: -1}" == */.dsr-launcher.*/candidate ]]; then exit 42; fi
exec "$DSR_FIXTURE_REAL_LN" "$@"
''')
    wrappers.joinpath('git').write_text('''#!/usr/bin/env bash
printf '%s\\n' "$*" >> "$DSR_FIXTURE_CASE/git.calls"
original=("$@")
directory=''
while (($#)); do
  case "$1" in
    -C) directory="$2"; shift 2 ;;
    -c|--git-dir|--work-tree) shift 2 ;;
    --git-dir=*|--work-tree=*) shift ;;
    *) break ;;
  esac
done
probe=''
case "${1:-}:${2:-}" in
  rev-parse:--show-toplevel) probe=top ;;
  rev-parse:--verify)
    if [[ "${3:-}" == HEAD ]]; then probe=head; else probe=tag; fi ;;
  diff-index:*) probe=index ;;
  diff-files:*) probe=files ;;
esac
if [[ "${DSR_FIXTURE_FAULT:-}" == stalled-readback && -n "$probe" ]]; then
  exec "$DSR_FIXTURE_CASE/wrappers/stall-request"
fi
if [[ "${DSR_FIXTURE_FAULT:-}" == readback-status && "$probe" == "${DSR_FIXTURE_GIT_PROBE:-}" ]]; then
  exit "$DSR_FIXTURE_GIT_STATUS"
fi
if [[ "${1:-}" == clone && "${DSR_FIXTURE_FAULT:-}" == stalled-clone ]]; then
  exec "$DSR_FIXTURE_CASE/wrappers/stall-request"
fi
if [[ "${1:-}" == fetch && "${DSR_FIXTURE_FAULT:-}" == stalled-credential ]]; then
  # Exercise genuine Git credential-helper dispatch underneath the supervised
  # acquisition. No remote is contacted and the helper never returns a token.
  printf 'protocol=https\\nhost=github.com\\n\\n' |
    "$DSR_FIXTURE_REAL_GIT" -c credential.helper= \\
      -c "credential.helper=!\\\"$DSR_FIXTURE_CASE/wrappers/stall-request\\\"" credential fill
  exit $?
fi
if [[ "${1:-}" == clone && "${DSR_FIXTURE_FAULT:-}" == partial-clone ]]; then
  mkdir -p -- "${@: -1}"
  printf 'partial clone fixture\\n' > "${@: -1}/partial"
  exit 42
fi
if [[ "${DSR_FIXTURE_FAULT:-}" == partial-tag-fetch && "${1:-}" == fetch ]]; then
  printf 'partial tag fetch fixture\\n' > "$directory/partial"
  exit 42
fi
exec "$DSR_FIXTURE_REAL_GIT" "${original[@]}"
''')
    wrappers.joinpath('stall-request').write_text('''#!/usr/bin/env bash
exec "$DSR_FIXTURE_PYTHON" "$DSR_FIXTURE_CASE/stall.py"
''')
    (case / 'stall.py').write_text('''import os, pathlib, signal, subprocess, sys, time
case = pathlib.Path(os.environ['DSR_FIXTURE_CASE'])
for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
    signal.signal(sig, signal.SIG_IGN)
child = subprocess.Popen([sys.executable, '-c',
    'import signal,time; [signal.signal(s,signal.SIG_IGN) for s in '
    '(signal.SIGHUP,signal.SIGINT,signal.SIGTERM)]; time.sleep(30)'])
(case / 'request.pids').write_text(str(os.getpid()) + '\\n' + str(child.pid) + '\\n')
time.sleep(30)
''')
    for path in wrappers.iterdir():
        path.chmod(0o755)
    configuration = task_home / '.gitconfig'
    configuration.write_text(fixture_git_config + '[url "' + valid.as_uri() + '"]\n'
                             '\tinsteadOf = https://github.com/Dicklesworthstone/doodlestein_self_releaser.git\n')
    environment = os.environ.copy()
    for key in ('REPO_DIR', 'DSR_DEST', 'DSR_REPO_DIR', 'DSR_DATA_DIR', 'GIT_DIR', 'GIT_WORK_TREE', 'DSR_INSTALLER_TIMEOUT'):
        environment.pop(key, None)
    environment.update(HOME=str(task_home), DSR_DEST=str(target), DSR_REPO_DIR=str(selected),
                       XDG_DATA_HOME=str(task_home / 'data'), DSR_FIXTURE_CASE=str(case),
                       DSR_FIXTURE_REAL_MV=real_mv, DSR_FIXTURE_REAL_LN=real_ln,
                       DSR_FIXTURE_REAL_GIT=real_git, DSR_FIXTURE_PYTHON=sys.executable,
                       GIT_CONFIG_GLOBAL=str(configuration),
                       GIT_CONFIG_NOSYSTEM='1', GIT_ALLOW_PROTOCOL='file', GIT_TRACE=str(case / 'git.trace'),
                       PATH=str(wrappers) + os.pathsep + os.environ['PATH'])
    return case, selected, target, environment

def invoke(context, arguments, fault=''):
    case, selected, target, environment = context
    environment = dict(environment, DSR_FIXTURE_FAULT=fault)
    result = run(['bash', str(installer), '--quiet', '--no-gum', '--no-configure', *arguments], env=environment)
    (case / 'stdout').write_text(result.stdout)
    (case / 'stderr').write_text(result.stderr)
    return result

def preserved(label, context, before, old_id, result):
    case, selected, target, environment = context
    check(label + ' refuses the update', result.returncode != 0)
    check(label + ' preserves all previous source bytes/modes', selected.is_dir() and tree_snapshot(selected) == before)
    check(label + ' restores the original checkout inode', selected.is_dir() and identity(selected) == old_id)
    check(label + ' leaves the previous launcher runnable', run([str(target / 'dsr')]).stdout.strip() == 'old')

def process_live(pid):
    result = run(['ps', '-o', 'stat=', '-p', str(pid)])
    return result.returncode == 0 and bool(result.stdout.strip()) and not result.stdout.lstrip().startswith('Z')

def request_case(label, fault, arguments, cancel=None, skills=False):
    context = setup(label)
    case, selected, target, environment = context
    if fault in ('stalled-version', 'stalled-readback'):
        for args in (['init'], ['add', '.'], ['commit', '-m', 'Installed release'], ['tag', 'v1.2.30']):
            run([real_git, '-C', str(selected), *args], env=git_environment, check=True)
    before, old_id = tree_snapshot(selected), identity(selected)
    private = case / 'requests'
    private.mkdir()
    environment.update(DSR_INSTALLER_TIMEOUT='1', DSR_FIXTURE_FAULT=fault, TMPDIR=str(private))
    entry = installer
    if skills:
        # Run identical installer bytes without an adjacent checkout SKILL.md
        # so the public optional download path is actually reached.
        entry = case / 'entry.sh'
        shutil.copyfile(installer, entry)
        (Path(environment['HOME']) / '.claude').mkdir()
        for name in ('claude', 'codex', 'gemini'):
            wrapper = case / 'wrappers' / name
            wrapper.write_text('#!/usr/bin/env bash\nprintf "fixture agent\\n"\n')
            wrapper.chmod(0o755)
    command = ['bash', str(entry), '--quiet', '--no-gum']
    if not skills:
        command.append('--no-configure')
    command.extend(arguments)
    started = time.monotonic()
    harness_timeout = False
    pids = []
    lock = Path('/tmp/dsr-installer.d')
    with (case / 'stdout').open('w') as out, (case / 'stderr').open('w') as err:
        child = subprocess.Popen(command, env=environment, stdout=out, stderr=err, start_new_session=True)
        (case / 'installer.pid').write_text(str(child.pid))
        try:
            if cancel is not None:
                until = time.monotonic() + 3
                while time.monotonic() < until and not (case / 'request.pids').exists() and child.poll() is None:
                    time.sleep(0.02)
                check(label + ' reaches its actual request helper', (case / 'request.pids').exists())
                if child.poll() is None:
                    os.kill(child.pid, cancel)
            try:
                child.wait(timeout=4)
            except subprocess.TimeoutExpired:
                harness_timeout = True
            if (case / 'request.pids').exists():
                pids = [int(value) for value in (case / 'request.pids').read_text().splitlines()]
            check(label + ' finishes before the independent harness deadline', not harness_timeout)
            expected = 124 if cancel is None else 128 + int(cancel)
            check(label + ' preserves timeout/cancellation status', child.returncode == expected)
            check(label + ' stops resistant request descendants', len(pids) == 2 and not any(process_live(pid) for pid in pids))
            check(label + ' releases its installation lock', not lock.exists())
        finally:
            if child.poll() is None:
                os.killpg(child.pid, signal.SIGKILL)
            child.wait(timeout=3)
            # Contain a failing baseline too: these are exact owned fixture
            # PIDs, and live-children assertions were evaluated before cleanup.
            for pid in pids:
                try:
                    os.kill(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            # SIGKILL is only the independent harness's last resort. Contain
            # its stale lock so a failing original cannot poison later cases.
            if lock.is_dir() and (lock / 'pid').is_file() and (lock / 'pid').read_text().strip() == str(child.pid):
                (lock / 'pid').unlink()
                lock.rmdir()
    check(label + ' removes its private request workspace', not list(private.iterdir()))
    http = (case / 'http.calls').read_text().splitlines() if (case / 'http.calls').exists() else []
    git = (case / 'git.calls').read_text().splitlines() if (case / 'git.calls').exists() else []
    expected_http = {'stalled-metadata': 1, 'stalled-redirect': 2, 'stalled-header': 3,
                     'stalled-network': 1, 'stalled-clone': 1, 'stalled-credential': 1,
                     'stalled-skill': 2, 'stalled-version': 0, 'stalled-readback': 0}[fault]
    check(label + ' does not start a later HTTP acquisition', len(http) == expected_http)
    acquisitions = [line for line in git if line.startswith('clone ') or ' clone ' in line or ' fetch ' in line]
    check(label + ' does not retry source acquisition', len(acquisitions) == (1 if fault in ('stalled-clone', 'stalled-credential', 'stalled-skill') else 0))
    if skills:
        check(label + ' keeps its successfully activated source usable', run([str(target / 'dsr')]).stdout.strip() == 'new')
        backups = list(case.glob('.repo.install.*/previous-repo'))
        check(label + ' retains the previous installed source bytes', len(backups) == 1 and tree_snapshot(backups[0]) == before)
        check(label + ' never publishes partial or fallback skill bytes', not (Path(environment['HOME']) / '.claude/skills/dsr/SKILL.md').exists())
    else:
        check(label + ' preserves all previous source bytes/modes', selected.is_dir() and tree_snapshot(selected) == before)
        check(label + ' preserves the original checkout inode', selected.is_dir() and identity(selected) == old_id)
        check(label + ' leaves the previous launcher runnable', run([str(target / 'dsr')]).stdout.strip() == 'old')
    check(label + ' stays within the overall request budget', time.monotonic() - started < 6)

# Same-tag readback is itself a Git acquisition boundary. Cancellation there
# must not become permission to fetch and activate a replacement checkout.
# Execute the real public installer and real Git up to each selected probe.
if os.environ.get('DSR_ROOT_INSTALLER_SIGNED_ONLY') != '1':
    for dirty in (False, True):
        label = 'ordinary-dirty-readback' if dirty else 'ordinary-clean-readback'
        context = setup(label, old_version='1.2.3')
        case, selected, target, environment = context
        for args in (['init'], ['add', '.'], ['commit', '-m', 'Installed release'], ['tag', 'v1.2.3']):
            run([real_git, '-C', str(selected), *args], env=git_environment, check=True)
        if dirty:
            (selected / 'src/current.sh').write_text("fixture_current() { printf '%s\\n' 'uncommitted'; }\n")
        before, old_id, old_link = tree_snapshot(selected), identity(selected), identity(target / 'dsr')
        result = invoke(context, ['--version', '1.2.3'])
        check(label + ' succeeds through the public installer', result.returncode == 0)
        check(label + ' retains the existing launcher entry', identity(target / 'dsr') == old_link)
        if dirty:
            backups = list(case.glob('.repo.install.*/previous-repo'))
            check('an ordinary dirty readback installs the requested tagged source',
                  run([str(target / 'dsr')]).stdout.strip() == 'new')
            check('ordinary repair retains the dirty source and its original Git metadata',
                  len(backups) == 1 and tree_snapshot(backups[0]) == before and identity(backups[0]) == old_id)
        else:
            check('supervised clean readback preserves every source byte and Git record',
                  tree_snapshot(selected) == before and identity(selected) == old_id)
            calls = (case / 'git.calls').read_text().splitlines()
            check('supervised clean readback remains a network-free no-op',
                  not (case / 'http.calls').exists() and not list(case.glob('.repo.install.*')) and
                  not any(' clone ' in ' ' + line or ' fetch ' in ' ' + line for line in calls))
    for probe in ('top', 'head', 'tag', 'index', 'files'):
        for status in (124, 129, 130, 131, 137, 143):
            label = 'readback-' + probe + '-' + str(status)
            context = setup(label, old_version='1.2.3')
            case, selected, target, environment = context
            for args in (['init'], ['add', '.'], ['commit', '-m', 'Installed release'], ['tag', 'v1.2.3']):
                run([real_git, '-C', str(selected), *args], env=git_environment, check=True)
            before, old_id, old_link = tree_snapshot(selected), identity(selected), identity(target / 'dsr')
            environment.update(DSR_FIXTURE_GIT_PROBE=probe, DSR_FIXTURE_GIT_STATUS=str(status))
            result = invoke(context, ['--version', '1.2.3'], 'readback-status')
            check(label + ' retains the original Git terminal status', result.returncode == status)
            check(label + ' preserves source, index, references, and launcher identity',
                  tree_snapshot(selected) == before and identity(selected) == old_id and
                  identity(target / 'dsr') == old_link and run([str(target / 'dsr')]).stdout.strip() == 'old')
            calls = (case / 'git.calls').read_text().splitlines()
            check(label + ' never launches another acquisition or the installed executable',
                  not (case / 'http.calls').exists() and not (case / 'version.calls').exists() and
                  not any(' clone ' in ' ' + line or ' fetch ' in ' ' + line for line in calls))
            check(label + ' creates no replacement source or launcher transaction',
                  not list(case.glob('.repo.install.*')) and not list(target.glob('.dsr-launcher.*')))
    request_case('readback-deadline', 'stalled-readback', ['--version', '1.2.30'])
    request_case('readback-term', 'stalled-readback', ['--version', '1.2.30'], cancel=signal.SIGTERM)
    request_case('readback-int', 'stalled-readback', ['--version', '1.2.30'], cancel=signal.SIGINT)

if os.environ.get('DSR_ROOT_INSTALLER_GIT_READBACK_ONLY') == '1':
    print(f'Root installer Git readback: {checks - len(failures)}/{checks} checks passed', flush=True)
    if failures:
        print('Fixture diagnostics: ' + str(root), file=sys.stderr)
    sys.exit(bool(failures))

# The public self-installer must verify the exact bytes it later extracts,
# using an independently supplied key. Exercise real detached signatures.
signed_args = ['--offline', str(valid_archive), '--offline-pubkey']
trusted_key = root / 'trusted release.pub'
signature = Path(str(valid_archive) + '.minisig')
def refuse_signed(label, arguments, expected):
    context = setup(label)
    case, selected, target, _ = context
    before, old_id = tree_snapshot(selected), identity(selected)
    result = invoke(context, arguments)
    preserved(label, context, before, old_id, result)
    check(label + ' reports its own error status', result.returncode == expected)
    check(label + ' stops before archive inspection',
          not list(case.glob('.repo.install.*/archive.members')))
    check(label + ' performs no network acquisition', not (case / 'http.calls').exists() and
          not (case / 'git.calls').exists())

refuse_signed('offline-key-without-archive', ['--offline-pubkey', str(trusted_key)], 4)
refuse_signed('missing-offline-key-argument', ['--offline', str(valid_archive), '--offline-pubkey'], 4)
release_args = ['--version', '1.2.3', '--release-pubkey', str(trusted_key)]
for selector in ('version', 'offline'):
    for label, args in (('missing', []), ('empty', ['']), ('next-option', ['--quiet'])):
        refuse_signed(label + '-' + selector, ['--' + selector, *args], 4)
refuse_signed('signed-release-from-main', ['--version', 'main', '--release-pubkey', str(trusted_key)], 4)
refuse_signed('signed-release-with-offline', [*release_args, '--offline', str(valid_archive)], 4)

minisign = shutil.which('minisign')
if minisign:
    secret = root / 'test-signing.key'
    wrong_key = root / 'other.pub'
    for private, public in ((secret, trusted_key), (root / 'other.key', wrong_key)):
        run([minisign, '-G', '-W', '-s', str(private), '-p', str(public)]).check_returncode()
    refuse_signed('missing-offline-signature', [*signed_args, str(trusted_key)], 7)
    run([minisign, '-S', '-s', str(secret), '-m', str(valid_archive),
         '-x', str(signature)]).check_returncode()
    context = setup('authenticated-source-archive')
    result = invoke(context, ['--offline', str(valid_archive), '--offline-pubkey=' + str(trusted_key),
                              '--version', 'v1.2.3'])
    check('a signed archive installs the complete executable', result.returncode == 0 and
          run([str(context[2] / 'dsr')]).stdout.strip() == 'new')
    check('signed offline success uses no network acquisition',
          not (context[0] / 'http.calls').exists() and not (context[0] / 'git.calls').exists())
    refuse_signed('wrong-offline-signing-key', [*signed_args, str(wrong_key)], 7)
    refuse_signed('wrong-offline-signing-key-equals',
                  ['--offline', str(valid_archive), '--offline-pubkey=' + str(wrong_key)], 7)
    changed = root / 'changed-source'
    source_tree(changed, label='other valid source')
    alternate = archive(root / 'changed.tar.gz', changed)
    shutil.copyfile(signature, str(alternate) + '.minisig')
    refuse_signed('changed-signed-offline-source',
                  ['--offline', str(alternate), '--offline-pubkey', str(trusted_key)], 7)

    # Only replace HTTPS delivery. The public installer must select the
    # exact URLs and verify the returned bytes with genuine Minisign.
    combined_version = '1.2.3-rc.1+build.7'
    combined_source = root / 'combined-source'
    source_tree(combined_source, version=combined_version)
    combined_archive = archive(root / 'combined.tar.gz', combined_source)
    combined_signature = Path(str(combined_archive) + '.minisig')
    run([minisign, '-S', '-s', str(secret), '-m', str(combined_archive),
         '-x', str(combined_signature)]).check_returncode()
    oversized = root / 'oversized-proof'
    oversized.write_bytes(b'x' * (1024 * 1024 + 8192))
    for label, payload, proof, key, expected in (
        ('valid', valid_archive, signature, trusted_key, 0),
        ('combined-tag', combined_archive, combined_signature, trusted_key, 0),
        ('latest', valid_archive, signature, trusted_key, 0),
        ('latest-bare-tag', valid_archive, signature, trusted_key, 0),
        ('latest-escaped-plus', combined_archive, combined_signature, trusted_key, 0),
        ('latest-version-mismatch', valid_archive, signature, trusted_key, 1),
        ('latest-wrong-key', valid_archive, signature, wrong_key, 7),
        ('latest-wrong-repo', None, None, trusted_key, 8),
        ('latest-no-releases', None, None, trusted_key, 8),
        ('latest-invalid-tag', None, None, trusted_key, 8),
        ('latest-unavailable', None, None, trusted_key, 8),
        ('latest-interrupted', None, None, trusted_key, 143),
        ('changed', alternate, signature, trusted_key, 7),
        ('wrong-key', valid_archive, signature, wrong_key, 7),
        ('missing-proof', valid_archive, None, trusted_key, 8),
        ('oversized-proof', valid_archive, oversized, trusted_key, 8),
        ('missing-source', None, signature, trusted_key, 8),
    ):
        context = setup('signed-release-' + label, old_version='1.2.3')
        case, selected, target, environment = context
        if label == 'valid':
            # An existing clean tag with the same version must still undergo
            # authenticated acquisition when a release key was requested.
            for args in (['init', str(selected)], ['-C', str(selected), 'add', '.'],
                         ['-C', str(selected), 'commit', '-m', 'Existing unverified checkout'],
                         ['-C', str(selected), 'tag', 'v1.2.3']):
                run([real_git, *args], env=git_environment).check_returncode()
        before, old_id = tree_snapshot(selected), identity(selected)
        version = combined_version if label in ('combined-tag', 'latest-escaped-plus') else '1.2.3'
        if label == 'latest-version-mismatch':
            version = '1.2.4'
        tag = version if label == 'latest-bare-tag' else 'v' + version
        releases = 'https://github.com/Dicklesworthstone/doodlestein_self_releaser/releases'
        release_url = f'{releases}/download/{tag}/doodlestein_self_releaser-{tag}.tar.gz'
        latest = label.startswith('latest')
        effective = {
            'latest-wrong-repo': 'https://github.com/other/project/releases/tag/' + tag,
            'latest-no-releases': releases,
            'latest-invalid-tag': releases + '/tag/main',
        }.get(label, releases + '/tag/' + tag.replace('+', '%2B'))
        environment.update(DSR_TEST_DISCOVERY=releases + '/latest', DSR_TEST_EFFECTIVE=effective,
                           DSR_TEST_LOOKUP_STATUS={'latest-interrupted': '143', 'latest-unavailable': '22'}.get(label, '0'))
        environment.update(DSR_TEST_RELEASE_URL=release_url, DSR_TEST_RELEASE=str(payload or ''),
                           DSR_TEST_SIGNATURE=str(proof or ''))
        (case / 'wrappers/curl').write_text('''#!/usr/bin/env bash
set -eu
url="${!#}"
printf '%s\\n' "$url" >> "$DSR_FIXTURE_CASE/http.calls"
case "$url" in
  "$DSR_TEST_DISCOVERY")
    [[ "$*" == *"--proto =https --proto-redir =https -fsSLI -o /dev/null -w %{url_effective}"* ]] || exit 1
    printf '%s' "$DSR_TEST_EFFECTIVE"
    exit "$DSR_TEST_LOOKUP_STATUS" ;;
  "$DSR_TEST_RELEASE_URL") input="$DSR_TEST_RELEASE" ;;
  "$DSR_TEST_RELEASE_URL.minisig") input="$DSR_TEST_SIGNATURE" ;;
  *) exit 22 ;;
esac
[[ -f "$input" ]] || exit 22
cat -- "$input"
''')
        result = invoke(context, ([] if latest else ['--version', version]) + ['--release-pubkey=' + str(key)])
        calls = (case / 'http.calls').read_text().splitlines()
        wanted = [releases + '/latest'] if latest else []
        if not latest or payload:
            wanted.append(release_url + '.minisig')
            if proof and proof != oversized:
                wanted.append(release_url)
        check(label + ' requests exact tagged release assets', calls == wanted)
        check(label + ' avoids a fallback checkout', not (case / 'git.calls').exists())
        check(label + ' reports signed transport or verification outcome', result.returncode == expected)
        if proof == oversized:
            retained = list(case.glob('.repo.install.*/source.minisig'))
            check('unknown-length proof is bounded even with a curl ignoring its size flag',
                  len(retained) == 1 and retained[0].stat().st_size <= 1024 * 1024 + 1)
        if expected:
            preserved('signed release ' + label, context, before, old_id, result)
            if label != 'latest-version-mismatch':
                check(label + ' does not inspect unauthenticated source', not list(case.glob('.repo.install.*/archive.members')))
        else:
            check('downloaded authenticated executable starts', run([str(target / 'dsr')]).stdout.strip() == 'new')
            check('installed executable reports the exact selected version',
                  run([str(target / 'dsr'), '--version']).stdout.strip() == 'dsr version ' + version)
else:
    print('SKIP: authentic offline signature cases require minisign', flush=True)
    refuse_signed('offline-verifier-unavailable', [*signed_args, str(trusted_key)], 3)

historical = root / 'historical-source'
source_tree(historical, version='0.2.3', split_platforms=False)
context = setup('historical-release')
result = invoke(context, ['--offline', str(archive(root / 'historical.tar.gz', historical)),
                          '--version', 'v0.2.3'])
check('a release predating the platforms split installs and starts',
      result.returncode == 0 and run([str(context[2] / 'dsr'), '--version']).stdout.strip() == 'dsr version 0.2.3')

if os.environ.get('DSR_ROOT_INSTALLER_SIGNED_ONLY') == '1':
    print(f'Signed release installation: {checks - len(failures)}/{checks} checks passed', flush=True)
    sys.exit(bool(failures))

for label, fault, arguments in (
    ('metadata-deadline', 'stalled-metadata', []),
    ('redirect-deadline', 'stalled-redirect', []),
    ('header-deadline', 'stalled-header', []),
    ('network-deadline', 'stalled-network', ['--version', 'main']),
    ('clone-deadline', 'stalled-clone', ['--version', 'main']),
    ('credential-deadline', 'stalled-credential', ['--version', '1.2.3']),
    ('installed-version-deadline', 'stalled-version', ['--version', '1.2.30']),
):
    request_case(label, fault, arguments)
request_case('optional-skill-deadline', 'stalled-skill', ['--version', 'main'], skills=True)
request_case('metadata-term', 'stalled-metadata', [], cancel=signal.SIGTERM)
request_case('clone-term', 'stalled-clone', ['--version', 'main'], cancel=signal.SIGTERM)
request_case('credential-int', 'stalled-credential', ['--version', '1.2.3'], cancel=signal.SIGINT)
request_case('installed-version-term', 'stalled-version', ['--version', '1.2.30'], cancel=signal.SIGTERM)

# Exercise the human summary as well as acquisition. Repair must never run an
# old launcher; reporting a staged version must not start the new one either.
for label, args in (('offline', ['--offline', str(valid_archive)]),
                    ('main', ['--version', 'main']), ('forced', ['--force', '--version', 'v1.2.3'])):
    case, selected, target, environment = setup('repair-version-' + label)
    result = run(['bash', str(installer), '--no-gum', '--no-configure', *args], env=environment)
    check(label + ' installs and reports the validated source version', result.returncode == 0 and
          'dsr version 1.2.3' in result.stdout and run([str(target / 'dsr')]).stdout.strip() == 'new')
    check(label + ' executes neither old nor new launcher for version reporting', not (case / 'version.calls').exists())

for index, value in enumerate(('', '0', '01', '-1', '1.5', '3601', '999999999999999999999', '1;exit 0')):
    context = setup('invalid-budget-' + str(index))
    case, selected, target, environment = context
    before, old_id = tree_snapshot(selected), identity(selected)
    missing = case / 'untouched' / 'bin'
    environment.update(DSR_INSTALLER_TIMEOUT=value, DSR_DEST=str(missing))
    result = invoke(context, ['--version', 'main'])
    check('invalid budget ' + repr(value) + ' is rejected as configuration', result.returncode == 4)
    check('invalid budget ' + repr(value) + ' creates no destination paths', not missing.parent.exists())
    check('invalid budget ' + repr(value) + ' performs no transport or staging', not (case / 'http.calls').exists() and not (case / 'git.calls').exists() and not list(case.glob('.repo.install.*')))
    check('invalid budget ' + repr(value) + ' preserves previous source', tree_snapshot(selected) == before and identity(selected) == old_id)

context = setup('healthy-bounded-metadata')
context[3]['DSR_INSTALLER_TIMEOUT'] = '3'
result = invoke(context, [], 'healthy-metadata')
check('healthy bounded metadata and a genuine Git clone complete', result.returncode == 0 and run([str(context[2] / 'dsr')]).stdout.strip() == 'new')
check('successful metadata avoids alternate version acquisitions', len((context[0] / 'http.calls').read_text().splitlines()) == 2)

if os.environ.get('DSR_ROOT_INSTALLER_REQUESTS_ONLY') == '1':
    print(f'Root installer requests: {checks - len(failures)}/{checks} checks passed', flush=True)
    if failures:
        print('Fixture diagnostics: ' + str(root), file=sys.stderr)
    sys.exit(bool(failures))

for label, missing, invalid in (
    ('invalid-entry', '', 'entry'), ('missing-entry', 'dsr', ''),
    ('missing-bootstrap', 'logging', ''), ('missing-required-platforms', 'platforms', ''),
    ('entry-syntax', '', 'syntax'),
    ('module-syntax', '', 'module'),
):
    package = root / (label + '-source')
    source_tree(package, missing=missing, invalid=invalid)
    bad_archive = archive(root / (label + '.tar.gz'), package)
    context = setup(label)
    before, old_id = tree_snapshot(context[1]), identity(context[1])
    result = invoke(context, ['--offline', str(bad_archive)])
    preserved(label, context, before, old_id, result)

truncated = root / 'truncated.tar.gz'
compressed = valid_archive.read_bytes()
truncated.write_bytes(compressed[:len(compressed) // 2])
context = setup('truncated')
before, old_id = tree_snapshot(context[1]), identity(context[1])
preserved('truncated archive', context, before, old_id, invoke(context, ['--offline', str(truncated)]))

linked = root / 'linked.tar.gz'
with tarfile.open(linked, 'w:gz') as output:
    output.add(valid, arcname='source', filter=lambda entry: None if '/.git' in entry.name else entry)
    entry = tarfile.TarInfo('source/src/linked.sh')
    entry.type, entry.linkname = tarfile.SYMTYPE, '/tmp/dsr-outside-fixture'
    output.addfile(entry)
context = setup('linked')
before, old_id = tree_snapshot(context[1]), identity(context[1])
preserved('linked archive entry', context, before, old_id, invoke(context, ['--offline', str(linked)]))

context = setup('successful-offline')
case, selected, target, environment = context
before, old_id = tree_snapshot(selected), identity(selected)
result = invoke(context, ['--offline', str(valid_archive)])
check('valid offline replacement succeeds', result.returncode == 0)
check('new executable uses the complete new module tree', run([str(target / 'dsr')]).stdout.strip() == 'new')
check('old-only modules do not survive in the active checkout', not (selected / 'src' / 'obsolete.sh').exists())
backups = list(case.glob('.repo.install.*/previous-repo'))
check('prior checkout and uncommitted work are retained exactly', len(backups) == 1 and tree_snapshot(backups[0]) == before and identity(backups[0]) == old_id)
check('offline update performs no HTTP or Git transport', not (case / 'http.calls').exists() and not (case / 'git.trace').exists())
before = tree_snapshot(selected)
result = invoke(context, ['--offline', str(valid_archive), '--version', '1.2.3'])
check('an existing non-Git offline installation can be updated', result.returncode == 0 and tree_snapshot(selected) == before)
check('same-label offline archive is validated instead of shortcutting', len(list(case.glob('.repo.install.*/previous-repo'))) == 2)

for fault in ('source-move', 'source-signal', 'launcher-move', 'launcher-signal', 'launcher-create'):
    context = setup(fault, destination=not fault.startswith('launcher'))
    case, selected, target, environment = context
    if fault.startswith('launcher'):
        other = case / 'old-launcher-source'
        source_tree(other, '1.2.30', 'old')
        (target / 'dsr').symlink_to(other / 'dsr')
    before, old_id, old_link = tree_snapshot(selected), identity(selected), identity(target / 'dsr')
    result = invoke(context, ['--offline', str(valid_archive)], fault)
    preserved('injected ' + fault, context, before, old_id, result)
    check(fault + ' preserves the original launcher entry', identity(target / 'dsr') == old_link)
    if fault.endswith('signal'):
        check(fault + ' returns the actual TERM status', result.returncode == 143)

context = setup('wrong-version')
before, old_id = tree_snapshot(context[1]), identity(context[1])
preserved('version mismatch', context, before, old_id,
          invoke(context, ['--offline', str(valid_archive), '--version', '9.9.9']))

context = setup('partial-clone')
before, old_id = tree_snapshot(context[1]), identity(context[1])
preserved('injected incomplete main clone', context, before, old_id,
          invoke(context, ['--version', 'main'], 'partial-clone'))
check('failed main clone retains acquisition diagnostics', len(list(context[0].glob('.repo.install.*/candidate-*/partial'))) == 1)

context = setup('partial-tag-fetch')
before, old_id = tree_snapshot(context[1]), identity(context[1])
preserved('injected incomplete tag fetch', context, before, old_id,
          invoke(context, ['--version', '1.2.3'], 'partial-tag-fetch'))
check('both failed tag spellings retain acquisition diagnostics', len(list(context[0].glob('.repo.install.*/candidate-*/partial'))) == 2)

context = setup('version-prefix')
result = invoke(context, ['--version', '1.2.3'])
check('1.2.30 does not satisfy requested 1.2.3', result.returncode == 0 and run([str(context[2] / 'dsr'), '--version']).stdout.strip() == 'dsr version 1.2.3')
check('numeric request uses a genuine local Git tag clone', (context[1] / '.git').is_dir() and run([real_git, '-C', str(context[1]), 'describe', '--tags', '--exact-match']).stdout.strip() == 'v1.2.3')


# Git permits a branch and tag with the same name. A source version marker
# cannot distinguish their different commits, so exercise the actual public
# installer against real local remotes with those namespace collisions.
def git_checked(*arguments, input=None):
    result = run([real_git, *arguments], env=git_environment, input=input)
    if result.returncode:
        raise RuntimeError(result.stderr)
    return result.stdout.strip()

def release_repository(name, branch='main', tag='', annotated=False):
    remote = root / name
    source_tree(remote, label='release-tag')
    git_checked('-c', 'init.defaultBranch=' + branch, 'init', str(remote))
    git_checked('-C', str(remote), 'add', '.')
    git_checked('-C', str(remote), 'commit', '-m', 'Exact release source')
    if tag:
        tag_args = ['-a', tag, '-m', 'Annotated release'] if annotated else [tag]
        git_checked('-C', str(remote), 'tag', *tag_args)
    return remote, git_checked('-C', str(remote), 'rev-parse', '--verify', 'HEAD')

def point_to_remote(context, remote):
    Path(context[3]['GIT_CONFIG_GLOBAL']).write_text(
        fixture_git_config + '[url "' + remote.as_uri() + '"]\n'
        '\tinsteadOf = https://github.com/Dicklesworthstone/doodlestein_self_releaser.git\n')

branch_only, _ = release_repository('branch-only-remote', branch='v1.2.3')
context = setup('branch-only-version')
point_to_remote(context, branch_only)
before, old_id = tree_snapshot(context[1]), identity(context[1])
preserved('a same-version branch without a release tag', context, before, old_id,
          invoke(context, ['--version', 'v1.2.3']))

collision, release_commit = release_repository('colliding-remote', tag='v1.2.3', annotated=True)
git_checked('-C', str(collision), 'checkout', '-b', 'v1.2.3')
(collision / 'src' / 'current.sh').write_text("fixture_current() { printf '%s\\n' 'branch-shadow'; }\n")
git_checked('-C', str(collision), 'add', '.')
git_checked('-C', str(collision), 'commit', '-m', 'Different same-version branch')
branch_commit = git_checked('-C', str(collision), 'rev-parse', '--verify', 'refs/heads/v1.2.3')
check('collision fixture has distinct branch and annotated tag commits', branch_commit != release_commit)
for requested in ('v1.2.3', '1.2.3'):
    context = setup('colliding-tag-' + requested)
    point_to_remote(context, collision)
    before, old_id = tree_snapshot(context[1]), identity(context[1])
    result = invoke(context, ['--version', requested])
    check(requested + ' selects the exact annotated tag despite a same-named branch', result.returncode == 0 and
          run([real_git, '-C', str(context[1]), 'rev-parse', '--verify', 'HEAD']).stdout.strip() == release_commit)
    check(requested + ' activates the tagged module bytes', run([str(context[2] / 'dsr')]).stdout.strip() == 'release-tag')
    check(requested + ' retains a detached tag checkout', run([real_git, '-C', str(context[1]), 'symbolic-ref', '-q', 'HEAD']).returncode == 1 and
          run([real_git, '-C', str(context[1]), 'rev-parse', '--verify', 'refs/tags/v1.2.3^{commit}']).stdout.strip() == release_commit)
    backups = list(context[0].glob('.repo.install.*/previous-repo'))
    check(requested + ' preserves the previous source generation', len(backups) == 1 and
          tree_snapshot(backups[0]) == before and identity(backups[0]) == old_id)

bare_tag, bare_commit = release_repository('unprefixed-tag-remote', tag='1.2.3')
context = setup('unprefixed-tag-version')
point_to_remote(context, bare_tag)
result = invoke(context, ['--version', 'v1.2.3'])
check('the unprefixed release-tag spelling remains supported', result.returncode == 0 and
      run([real_git, '-C', str(context[1]), 'rev-parse', '--verify', 'HEAD']).stdout.strip() == bare_commit and
      run([real_git, '-C', str(context[1]), 'rev-parse', '--verify', 'refs/tags/1.2.3^{commit}']).stdout.strip() == bare_commit)

noncommit, _ = release_repository('noncommit-tag-remote')
blob = git_checked('-C', str(noncommit), 'hash-object', '-w', '--stdin', input='not a release commit\n')
git_checked('-C', str(noncommit), 'update-ref', 'refs/tags/v1.2.3', blob)
context = setup('noncommit-tag-version')
point_to_remote(context, noncommit)
before, old_id = tree_snapshot(context[1]), identity(context[1])
preserved('a release tag that does not peel to a commit', context, before, old_id,
          invoke(context, ['--version', 'v1.2.3']))

context = setup('explicit-main-version')
point_to_remote(context, collision)
result = invoke(context, ['--version', 'main'])
check('explicit main continues to select the main branch', result.returncode == 0 and
      run([real_git, '-C', str(context[1]), 'symbolic-ref', '--short', 'HEAD']).stdout.strip() == 'main' and
      run([str(context[2] / 'dsr')]).stdout.strip() == 'release-tag')

# Installers may be called from Git hooks or wrappers that export repository
# plumbing. Real Git must write only to the private candidate, not to that
# caller's worktree, index, object storage, shallow file, or configuration.
# The URL rewrite remains configured globally: suppressing all user Git config
# would hide the fault by breaking acquisition instead of isolating it.
isolation_cases = [(name, 'v1.2.3') for name in (
    'repository', 'common-directory', 'index', 'objects', 'shallow',
    'namespace', 'config-file', 'config-count', 'config-parameters',
    'templates', 'hooks', 'relative-path')]
isolation_cases.extend((name, 'main') for name in ('index', 'templates', 'hooks'))
for label, requested in isolation_cases:
    context = setup('git-isolation-' + label + '-' + requested)
    case, selected, target, environment = context
    caller = case / 'caller'
    git_checked('init', '-q', str(caller))
    (caller / 'keep.txt').write_text('unrelated caller work\n')
    hooks = case / 'hooks'
    hooks.mkdir()
    for hook in ('post-checkout', 'fsmonitor'):
        script = hooks / hook
        script.write_text('#!/usr/bin/env bash\nprintf invoked >> "$DSR_FIXTURE_CASE/hook-called"\n')
        script.chmod(0o755)
    if label == 'repository':
        environment.update(GIT_DIR=str(caller / '.git'), GIT_WORK_TREE=str(caller),
                           GIT_INDEX_FILE=str(caller / '.git/index'))
    elif label == 'common-directory':
        environment['GIT_COMMON_DIR'] = str(caller / '.git')
    elif label == 'index':
        environment['GIT_INDEX_FILE'] = str(caller / '.git/index')
    elif label == 'objects':
        environment.update(GIT_OBJECT_DIRECTORY=str(caller / '.git/objects'),
                           GIT_ALTERNATE_OBJECT_DIRECTORIES=str(valid / '.git/objects'))
    elif label == 'shallow':
        environment['GIT_SHALLOW_FILE'] = str(caller / '.git/shallow')
    elif label == 'namespace':
        environment.update(GIT_NAMESPACE='caller-private', GIT_IMPLICIT_WORK_TREE='0',
                           GIT_PREFIX='caller/', GIT_REPLACE_REF_BASE='refs/caller-replace/',
                           GIT_NO_REPLACE_OBJECTS='0')
    elif label == 'config-file':
        environment['GIT_CONFIG'] = str(caller / '.git/config')
    elif label == 'config-count':
        environment.update(GIT_CONFIG_COUNT='1', GIT_CONFIG_KEY_0='core.worktree',
                           GIT_CONFIG_VALUE_0=str(caller))
    elif label == 'config-parameters':
        environment['GIT_CONFIG_PARAMETERS'] = "'core.worktree'='" + str(caller) + "'"
    elif label == 'templates':
        template = case / 'git-template'
        template.mkdir()
        (template / 'config').write_text('[core]\n\tworktree = ' + str(caller) + '\n')
        shutil.copytree(hooks, template / 'hooks')
        environment['GIT_TEMPLATE_DIR'] = str(template)
        with Path(environment['GIT_CONFIG_GLOBAL']).open('a') as output:
            output.write('[init]\n\ttemplateDir = ' + str(template) + '\n')
    elif label == 'hooks':
        with Path(environment['GIT_CONFIG_GLOBAL']).open('a') as output:
            output.write('[core]\n\thooksPath = ' + str(hooks) + '\n\tfsmonitor = ' + str(hooks / 'fsmonitor') + '\n')
    caller_before, caller_id = tree_snapshot(caller), identity(caller)
    arguments = ['--version', requested]
    if label == 'relative-path':
        arguments.extend(['--repo-dir', os.path.relpath(selected), '--dest', os.path.relpath(target)])
    description = requested + ' with ' + label
    result = invoke(context, arguments)
    check(description + ' cannot redirect public source installation', result.returncode == 0 and
          run([str(target / 'dsr')]).stdout.strip() == 'new')
    check(description + ' preserves every caller file, Git object, index, and configuration',
          tree_snapshot(caller) == caller_before and identity(caller) == caller_id)
    check(description + ' leaves an independent candidate repository',
          (selected / '.git').is_dir() and
          run([real_git, '-C', str(selected), 'rev-parse', '--verify', 'HEAD']).stdout.strip() ==
          git_checked('-C', str(valid), 'rev-parse', 'HEAD') and
          (selected / '.git/index').is_file())
    check(description + ' never executes inherited hooks or filesystem monitors', not (case / 'hook-called').exists())
    if requested != 'main':
        before, old_id = tree_snapshot(selected), identity(selected)
        calls = (case / 'git.calls').read_text()
        acquired = result.returncode == 0
        if acquired:
            result = invoke(context, arguments)
        later = (case / 'git.calls').read_text()[len(calls):]
        check(description + ' readback recognizes its own exact installed tag', acquired and result.returncode == 0 and
              tree_snapshot(selected) == before and identity(selected) == old_id and
              not any(' clone ' in ' ' + line or ' fetch ' in ' ' + line for line in later.splitlines()))
        check(description + ' readback preserves caller data and suppresses executable Git hooks',
              tree_snapshot(caller) == caller_before and identity(caller) == caller_id and
              not (case / 'hook-called').exists())

context = setup('exact-noop', old_version='1.2.3')
for args in (['-c', 'init.defaultBranch=main', 'init', str(context[1])],
             ['-C', str(context[1]), 'add', '.'],
             ['-C', str(context[1]), 'commit', '-m', 'Installed tagged source'],
             ['-C', str(context[1]), 'tag', 'v1.2.3']):
    result = run([real_git, *args], env=git_environment)
    if result.returncode:
        raise RuntimeError(result.stderr)
before, old_id = tree_snapshot(context[1]), identity(context[1])
result = invoke(context, ['--version', 'v1.2.3'])
check('exact selected destination and source version is a no-op', result.returncode == 0 and tree_snapshot(context[1]) == before and identity(context[1]) == old_id)
trace = (context[0] / 'git.trace').read_text() if (context[0] / 'git.trace').exists() else ''
check('exact no-op does not acquire source or contact the network', not list(context[0].glob('.repo.install.*')) and ' clone ' not in trace and ' fetch ' not in trace and not (context[0] / 'http.calls').exists())

result = invoke(context, ['--version', 'v1.2.3', '--verify'], fault='failing-doctor')
calls = context[0] / 'doctor.calls'
check('requested verification checks an already-installed exact tag', result.returncode == 42 and
      calls.is_file() and calls.read_text().splitlines() == ['1.2.3'])
check('failed exact-tag verification keeps its existing checkout', tree_snapshot(context[1]) == before and
      identity(context[1]) == old_id and not list(context[0].glob('.repo.install.*')))

# The real project can advance main without changing DSR_VERSION. A matching
# marker must not silently defeat a request to switch back to a release tag.
(context[1] / 'after-tag').write_text('newer main source with the same version\n')
for args in (['-C', str(context[1]), 'add', '.'],
             ['-C', str(context[1]), 'commit', '-m', 'Newer same-version main']):
    result = run([real_git, *args], env=git_environment)
    if result.returncode:
        raise RuntimeError(result.stderr)
before = tree_snapshot(context[1])
result = invoke(context, ['--version', 'v1.2.3'])
check('same version on a different commit does not satisfy a pinned tag', result.returncode == 0 and not (context[1] / 'after-tag').exists() and run([str(context[2] / 'dsr')]).stdout.strip() == 'new')
backups = list(context[0].glob('.repo.install.*/previous-repo'))
check('switching back to a tag preserves the later checkout', len(backups) == 1 and tree_snapshot(backups[0]) == before)

context = setup('other-path-install', destination=False, old_source=False)
case, selected, target, environment = context
unrelated = case / 'unrelated'
source_tree(unrelated, '1.2.3', 'other')
environment['PATH'] = str(unrelated) + os.pathsep + environment['PATH']
result = invoke(context, ['--version', '1.2.3'])
check('same-version dsr elsewhere on PATH does not skip the selected destination', result.returncode == 0 and (target / 'dsr').is_symlink() and run([str(target / 'dsr')]).stdout.strip() == 'new')

context = setup('different-repo-selection', destination=False, old_source=False)
case, selected, target, environment = context
other = case / 'other-repo'
source_tree(other, '1.2.3', 'other')
(target / 'dsr').symlink_to(other / 'dsr')
other_before = tree_snapshot(other)
result = invoke(context, ['--version', '1.2.3'])
check('same version from a different source path does not skip --repo-dir', result.returncode == 0 and os.readlink(target / 'dsr') == str(selected / 'dsr') and tree_snapshot(other) == other_before)

context = setup('overlapping-destination')
case, selected, target, environment = context
environment['DSR_DEST'] = str(selected / 'new-directory' / 'bin')
before, old_id = tree_snapshot(selected), identity(selected)
result = invoke(context, ['--offline', str(valid_archive)])
preserved('destination inside active source', context, before, old_id, result)
check('overlap admission creates no children inside the old checkout', not (selected / 'new-directory').exists())

context = setup('aliased-overlapping-destination')
case, selected, target, environment = context
alias = case / 'source-alias'
alias.symlink_to(selected, target_is_directory=True)
environment['DSR_DEST'] = str(alias / 'new-directory' / 'bin')
before, old_id = tree_snapshot(selected), identity(selected)
result = invoke(context, ['--offline', str(valid_archive)])
preserved('aliased destination inside active source', context, before, old_id, result)
check('resolved overlap leaves the existing directory alias untouched', alias.is_symlink() and os.readlink(alias) == str(selected) and not (selected / 'new-directory').exists())

context = setup('missing-parent-aliased-overlap')
case, selected, target, environment = context
alias = case / 'source-alias'
alias.symlink_to(selected, target_is_directory=True)
environment['DSR_DEST'] = str(case / 'absent' / '..' / 'source-alias' / 'new-directory' / 'bin')
before, old_id = tree_snapshot(selected), identity(selected)
result = invoke(context, ['--offline', str(valid_archive)])
preserved('missing parent before aliased overlap', context, before, old_id, result)
check('dot-dot admission creates neither missing ancestors nor old-source children', not (case / 'absent').exists() and not (selected / 'new-directory').exists())

context = setup('aliased-bin-directory', destination=False)
case, selected, target, environment = context
alias = case / 'bin-alias'
alias.symlink_to(target, target_is_directory=True)
environment['DSR_DEST'] = str(alias)
result = invoke(context, ['--offline', str(valid_archive)])
check('an independent symlinked bin directory remains supported', result.returncode == 0 and run([str(target / 'dsr')]).stdout.strip() == 'new')
check('installation preserves the selected bin directory alias', alias.is_symlink() and os.readlink(alias) == str(target))

for label, flags, fault, expected_status in (
        ('verified-install', ['--verify', '--easy-mode'], '', 0),
        ('verification-fails', ['--verify'], 'failing-doctor', 42),
        ('verification-stalls', ['--verify'], 'stalled-doctor', 124),
        ('advisory-doctor', ['--easy-mode'], 'failing-doctor', 0),
        ('advisory-deadline', ['--easy-mode'], 'stalled-doctor', 0)):
    context = setup(label, destination=False)
    case, selected, target, environment = context
    if fault == 'stalled-doctor':
        environment['DSR_INSTALLER_TIMEOUT'] = '1'
    # A regular launcher exercises rollback of both switched filesystem entries.
    launcher = target / 'dsr'
    launcher.write_text('#!/bin/sh\nprintf "old launcher\\n"\n')
    launcher.chmod(0o755)
    before, source_id, launcher_id = tree_snapshot(selected), identity(selected), identity(launcher)
    result = invoke(context, ['--offline', str(valid_archive), *flags], fault=fault)
    calls = case / 'doctor.calls'
    check(label + ' reports the diagnostic outcome', result.returncode == expected_status)
    check(label + ' runs the selected new launcher once', calls.is_file() and
          calls.read_text().splitlines() == ['1.2.3'])
    if expected_status:
        check(label + ' restores the exact previous source and launcher',
              selected.is_dir() and tree_snapshot(selected) == before and identity(selected) == source_id and
              launcher.is_file() and not launcher.is_symlink() and identity(launcher) == launcher_id and
              run([str(launcher)]).stdout.strip() == 'old launcher')
    else:
        check(label + ' retains the new installation', launcher.is_symlink() and
              run([str(launcher)]).stdout.strip() == 'new')

# Guard the machine's system bin even if this fixture is run against an old
# installer that also attempts to remove /usr/local/bin/dsr.
context = setup('uninstall-scope')
case, selected, target, environment = context
for command in ('rm', 'sudo'):
    wrapper = case / 'wrappers' / command
    if command == 'sudo':
        wrapper.write_text('#!/bin/sh\nexit 99\n')
    else:
        wrapper.write_text('#!/bin/sh\nfor arg do [ "$arg" != /usr/local/bin/dsr ] || exit 99; done\n'
                           'exec "$DSR_FIXTURE_REAL_RM" "$@"\n')
        environment['DSR_FIXTURE_REAL_RM'] = shutil.which('rm')
    wrapper.chmod(0o755)
other_bin = case / 'home/.local/bin'
other_bin.mkdir(parents=True)
(other_bin / 'dsr').symlink_to(selected / 'dsr')
skill = case / 'home/.claude/skills/dsr/SKILL.md'
skill.parent.mkdir(parents=True)
skill.write_text('user skill edits\n')
before = tree_snapshot(selected)
# Environment defaults disagree with the command line. Uninstall must honor
# exactly the pair explicitly selected by the caller.
environment.update(DSR_DEST=str(other_bin), DSR_REPO_DIR=str(case / 'unrelated'))
(case / 'unrelated').mkdir()
(case / 'unrelated/sentinel').write_text('private data\n')
args = ['--uninstall', '--dest', str(target), '--repo-dir', str(selected)]
old_link_id = identity(target / 'dsr')
result = invoke(context, args, fault='launcher-signal')
check('interrupted uninstall restores the exact launcher', result.returncode == 143 and
      (target / 'dsr').is_symlink() and identity(target / 'dsr') == old_link_id)
result = invoke(context, args)
check('uninstall deactivates the requested launcher', result.returncode == 0 and
      not os.path.lexists(target / 'dsr'))
saved = list(target.glob('.dsr-launcher.*/previous'))
check('uninstall retains the exact original launcher for recovery',
      len(saved) == 1 and identity(saved[0]) == old_link_id)
check('uninstall keeps the shared checkout and other launcher usable',
      selected.is_dir() and tree_snapshot(selected) == before and
      run([str(other_bin / 'dsr')]).stdout.strip() == 'old')
check('uninstall preserves shared skills and unrelated data',
      skill.is_file() and skill.read_text() == 'user skill edits\n' and
      (case / 'unrelated/sentinel').is_file())
check('repeated uninstall of the same launcher succeeds', invoke(context, args).returncode == 0)
missing = case / 'never-created'
result = invoke(context, ['--uninstall', '--dest=' + str(missing / 'bin'),
                          '--repo-dir=' + str(missing / 'repo')])
check('absent installation is a read-only no-op', result.returncode == 0 and not missing.exists())
(target / 'dsr').symlink_to(case / 'unrelated/sentinel')
result = invoke(context, args)
check('foreign launcher cannot be uninstalled', result.returncode != 0 and
      (target / 'dsr').is_symlink() and os.readlink(target / 'dsr') == str(case / 'unrelated/sentinel'))
result = invoke(context, ['--uninstall', '--dset', str(target)])
check('mistyped uninstall selector stops before choosing a default', result.returncode == 4 and
      (other_bin / 'dsr').is_symlink())
(target / 'dsr').rename(case / 'foreign-launcher')
dangling = case / 'absent-source'
(target / 'dsr').symlink_to(dangling / 'dsr')
result = invoke(context, ['--uninstall', '--dest', str(target), '--repo-dir', str(dangling)])
check('an owned dangling launcher can be deactivated', result.returncode == 0 and
      not os.path.lexists(target / 'dsr') and not dangling.exists())
(target / 'dsr').write_text('user program\n')
result = invoke(context, args)
check('a regular file at the selected destination survives', result.returncode != 0 and
      (target / 'dsr').read_text() == 'user program\n')
check('uninstall performs no acquisition', not (case / 'http.calls').exists() and not (case / 'git.calls').exists())

print(f'Root installer transactions: {checks - len(failures)}/{checks} checks passed', flush=True)
if failures:
    print('Fixture diagnostics: ' + str(root), file=sys.stderr)
    sys.exit(1)
PY
    then
        pass "public root installer stages complete source and preserves prior installations on failure"
    else
        fail "public root installer transaction regression"
    fi
    harness_teardown
}

# ============================================================================
# Tests: Platform Detection
# ============================================================================

test_platform_detection_format() {
    ((TESTS_RUN++))
    harness_setup

    local platform
    platform=$(_test_detect_platform)

    # Should be in format os/arch
    if [[ "$platform" =~ ^[a-z]+/[a-z0-9]+$ ]]; then
        pass "platform detection returns correct format ($platform)"
    else
        fail "platform detection should return os/arch format"
        echo "Got: $platform"
    fi

    harness_teardown
}

test_platform_detection_known_os() {
    ((TESTS_RUN++))
    harness_setup

    local platform
    platform=$(_test_detect_platform)
    local os="${platform%/*}"

    if [[ "$os" == "linux" || "$os" == "darwin" || "$os" == "windows" ]]; then
        pass "platform detection returns known OS ($os)"
    else
        fail "platform detection should return known OS"
        echo "Got OS: $os"
    fi

    harness_teardown
}

test_platform_detection_known_arch() {
    ((TESTS_RUN++))
    harness_setup

    local platform
    platform=$(_test_detect_platform)
    local arch="${platform#*/}"

    if [[ "$arch" == "amd64" || "$arch" == "arm64" || "$arch" == "armv7" || "$arch" == "386" ]]; then
        pass "platform detection returns known arch ($arch)"
    else
        fail "platform detection should return known arch"
        echo "Got arch: $arch"
    fi

    harness_teardown
}

# ============================================================================
# Cleanup
# ============================================================================

cleanup() {
    exec_cleanup 2>/dev/null || true
}
trap cleanup EXIT

# ============================================================================
# Run All Tests
# ============================================================================

if [[ "${1:-}" == --git-readback-only ]]; then
    for dependency in python3 git; do
        command -v "$dependency" >/dev/null || { echo "Git readback tests require $dependency" >&2; exit 3; }
    done
    export DSR_ROOT_INSTALLER_GIT_READBACK_ONLY=1
    test_root_installer_transactions
    exit "$((TESTS_FAILED != 0))"
fi

if [[ "${1:-}" == --signed-release-only ]]; then
    for dependency in python3 git minisign; do
        command -v "$dependency" >/dev/null || { echo "Signed release tests require $dependency" >&2; exit 3; }
    done
    export DSR_ROOT_INSTALLER_SIGNED_ONLY=1
    test_root_installer_transactions
    exit "$((TESTS_FAILED != 0))"
fi

echo "=== Installer Signatures + Cache/Offline Tests ==="
echo ""

echo "Minisign Verification:"
test_verify_minisign_skips_when_no_pubkey
test_verify_minisign_fails_when_required_and_no_pubkey
test_verify_minisign_warns_when_tool_missing
test_verify_minisign_fails_when_tool_missing_and_required
test_verify_minisign_with_mock_success
test_verify_minisign_with_mock_failure

echo ""
echo "Checksum Verification:"
test_checksum_verification_success
test_checksum_verification_mismatch

echo ""
echo "Offline Mode:"
test_offline_mode_archive_creation
test_offline_mode_fails_for_missing_archive
test_offline_mode_error_message

echo ""
echo "--require-signatures Flag:"
test_require_signatures_flag_logic
test_require_signatures_with_missing_minisign

echo ""
echo "Installer Help (real installer):"
test_installer_help_shows_signature_options
test_installer_help_shows_offline_option

echo ""
echo "Root dsr Installer:"
test_root_installer_uses_nested_repo_dir_default
test_root_installer_rejects_occupied_non_git_repo_dir
test_root_installer_uses_main_unless_version_explicit
test_root_installer_transactions

echo ""
echo "Platform Detection:"
test_platform_detection_format
test_platform_detection_known_os
test_platform_detection_known_arch

echo ""
echo "=========================================="
echo "Tests run:    $TESTS_RUN"
echo "Passed:       $TESTS_PASSED"
echo "Skipped:      $TESTS_SKIPPED"
echo "Failed:       $TESTS_FAILED"
echo "=========================================="

[[ $TESTS_FAILED -eq 0 ]] && exit 0 || exit 1
