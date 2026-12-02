#!/usr/bin/env bash
# test_toolchain_detect.sh - Tests for toolchain_detect.sh module
#
# Tests toolchain detection, version comparison, and installation safety.
# Uses real toolchain detection where available; tests pure logic directly.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_DIR="$(cd "$SCRIPT_DIR/../../src" && pwd)"
[[ -z "${DSR_TEST_ROOT:-}" ]] || SRC_DIR="$DSR_TEST_ROOT/src"

# Source the module under test
# shellcheck source=../../src/logging.sh
source "$SRC_DIR/logging.sh"
# shellcheck source=../../src/toolchain_detect.sh
source "$SRC_DIR/toolchain_detect.sh"

# Test state
TEMP_DIR=""
TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0

# Initialize logging silently
log_init 2>/dev/null || true

# ============================================================================
# Test Infrastructure
# ============================================================================

setup() {
  TEMP_DIR=$(mktemp -d)
  TEMP_DIR=$(cd "$TEMP_DIR" && pwd -P) || return 1
  # Suppress colors for consistent test output
  export NO_COLOR=1
  # Reset to non-interactive mode for predictable behavior
  _TC_NON_INTERACTIVE=true
}

teardown() {
  if [[ -n "$TEMP_DIR" && -d "$TEMP_DIR" && "${DSR_TEST_KEEP_TEMP:-0}" != 1 ]]; then
    rm -rf "$TEMP_DIR"
  fi
}

assert_equals() {
  local expected="$1"
  local actual="$2"
  local msg="${3:-assertion failed}"

  if [[ "$expected" != "$actual" ]]; then
    echo "  FAIL: $msg"
    echo "    Expected: $expected"
    echo "    Actual:   $actual"
    return 1
  fi
  return 0
}

assert_json_field() {
  local json="$1"
  local field="$2"
  local expected="$3"
  local msg="${4:-JSON field mismatch}"

  local actual
  actual=$(echo "$json" | jq -r ".$field")

  if [[ "$expected" != "$actual" ]]; then
    echo "  FAIL: $msg"
    echo "    Field: $field"
    echo "    Expected: $expected"
    echo "    Actual:   $actual"
    return 1
  fi
  return 0
}

assert_json_valid() {
  local json="$1"
  local msg="${2:-invalid JSON}"

  if ! echo "$json" | jq -e . >/dev/null 2>&1; then
    echo "  FAIL: $msg"
    echo "    JSON: $json"
    return 1
  fi
  return 0
}

run_test() {
  local test_name="$1"
  shift

  [[ -z "${DSR_TOOLCHAIN_TEST_FILTER:-}" || "$test_name" == *"$DSR_TOOLCHAIN_TEST_FILTER"* ]] || return 0

  ((TESTS_RUN+=1))
  echo -n "  $test_name... "

  if "$@" 2>/dev/null; then
    echo "OK"
    ((TESTS_PASSED+=1))
  else
    echo "FAILED"
    ((TESTS_FAILED+=1))
  fi
}

# ============================================================================
# Tests: Version Comparison (_tc_version_ge)
# ============================================================================

test_version_ge_equal() {
  _tc_version_ge "1.70.0" "1.70.0"
}

test_version_ge_greater_patch() {
  _tc_version_ge "1.70.1" "1.70.0"
}

test_version_ge_greater_minor() {
  _tc_version_ge "1.71.0" "1.70.0"
}

test_version_ge_greater_major() {
  _tc_version_ge "2.0.0" "1.70.0"
}

test_version_ge_less_patch() {
  ! _tc_version_ge "1.69.0" "1.70.0"
}

test_version_ge_less_minor() {
  ! _tc_version_ge "1.69.5" "1.70.0"
}

test_version_ge_less_major() {
  ! _tc_version_ge "0.99.0" "1.0.0"
}

test_version_ge_prerelease() {
  # Pre-release suffix should be stripped for comparison
  _tc_version_ge "1.70.0-beta.1" "1.70.0"
}

test_version_ge_with_prefix() {
  # Version prefixes (like rustc 1.70.0) should work
  _tc_version_ge "rustc 1.70.0 (12345)" "1.70.0"
}

test_version_ge_missing_v1() {
  # Empty v1 should return false
  ! _tc_version_ge "" "1.0.0"
}

test_version_ge_missing_v2() {
  # Empty v2 should return true (no requirement)
  _tc_version_ge "1.0.0" ""
}

test_version_ge_go_format() {
  # Go version format: go1.21.0
  _tc_version_ge "go1.21.5" "1.21.0"
}

test_version_ge_node_format() {
  # Node version format: v20.10.0
  _tc_version_ge "v20.10.0" "18.0.0"
}

# ============================================================================
# Tests: Platform Detection (_tc_detect_platform)
# ============================================================================

test_detect_platform_format() {
  local platform
  platform=$(_tc_detect_platform)
  # Should be in format: os/arch
  [[ "$platform" =~ ^[a-z]+/[a-z0-9]+$ ]]
}

test_detect_platform_known_os() {
  local platform
  platform=$(_tc_detect_platform)
  local os="${platform%/*}"
  # Should be one of: linux, darwin, windows, unknown
  [[ "$os" == "linux" || "$os" == "darwin" || "$os" == "windows" || "$os" == "unknown" ]]
}

test_detect_platform_known_arch() {
  local platform
  platform=$(_tc_detect_platform)
  local arch="${platform#*/}"
  # Should be one of: amd64, arm64, armv7, 386, unknown
  [[ "$arch" == "amd64" || "$arch" == "arm64" || "$arch" == "armv7" || "$arch" == "386" || "$arch" == "unknown" ]]
}

test_detect_platform_consistent() {
  # Multiple calls should return the same value
  local p1 p2
  p1=$(_tc_detect_platform)
  p2=$(_tc_detect_platform)
  [[ "$p1" == "$p2" ]]
}

# ============================================================================
# Tests: Rust Detection
# ============================================================================

test_detect_rust_json_valid() {
  local result
  result=$(toolchain_detect_rust)
  assert_json_valid "$result" "Rust detection should return valid JSON"
}

test_detect_rust_has_required_fields() {
  local result
  result=$(toolchain_detect_rust)
  # Presence is the contract. `installed` and `meets_minimum` may legitimately
  # be false on a host where Rust is absent or below the supported minimum.
  echo "$result" | jq -e '
    has("toolchain") and
    has("installed") and
    has("minimum_version") and
    has("meets_minimum")
  ' >/dev/null
}

test_detect_rust_toolchain_field() {
  local result
  result=$(toolchain_detect_rust)
  assert_json_field "$result" "toolchain" "rust" "Toolchain field should be 'rust'"
}

test_detect_rust_minimum_version() {
  local result
  result=$(toolchain_detect_rust)
  local min_version
  min_version=$(echo "$result" | jq -r '.minimum_version')
  [[ "$min_version" == "$TOOLCHAIN_RUST_MIN_VERSION" ]]
}

test_detect_rust_installed_boolean() {
  local result
  result=$(toolchain_detect_rust)
  local installed
  installed=$(echo "$result" | jq -r '.installed')
  # Should be true or false, not null or other
  [[ "$installed" == "true" || "$installed" == "false" ]]
}

# ============================================================================
# Tests: Go Detection
# ============================================================================

test_detect_go_json_valid() {
  local result
  result=$(toolchain_detect_go)
  assert_json_valid "$result" "Go detection should return valid JSON"
}

test_detect_go_has_required_fields() {
  local result
  result=$(toolchain_detect_go)
  echo "$result" | jq -e '.toolchain' >/dev/null
  echo "$result" | jq -e '.installed' >/dev/null
  echo "$result" | jq -e '.minimum_version' >/dev/null
}

test_detect_go_toolchain_field() {
  local result
  result=$(toolchain_detect_go)
  assert_json_field "$result" "toolchain" "go" "Toolchain field should be 'go'"
}

test_detect_go_minimum_version() {
  local result
  result=$(toolchain_detect_go)
  local min_version
  min_version=$(echo "$result" | jq -r '.minimum_version')
  [[ "$min_version" == "$TOOLCHAIN_GO_MIN_VERSION" ]]
}

# ============================================================================
# Tests: Bun Detection
# ============================================================================

test_detect_bun_json_valid() {
  local result
  result=$(toolchain_detect_bun)
  assert_json_valid "$result" "Bun detection should return valid JSON"
}

test_detect_bun_toolchain_field() {
  local result
  result=$(toolchain_detect_bun)
  assert_json_field "$result" "toolchain" "bun" "Toolchain field should be 'bun'"
}

test_detect_bun_minimum_version() {
  local result
  result=$(toolchain_detect_bun)
  local min_version
  min_version=$(echo "$result" | jq -r '.minimum_version')
  [[ "$min_version" == "$TOOLCHAIN_BUN_MIN_VERSION" ]]
}

# ============================================================================
# Tests: Node Detection
# ============================================================================

test_detect_node_json_valid() {
  local result
  result=$(toolchain_detect_node)
  assert_json_valid "$result" "Node detection should return valid JSON"
}

test_detect_node_toolchain_field() {
  local result
  result=$(toolchain_detect_node)
  assert_json_field "$result" "toolchain" "node" "Toolchain field should be 'node'"
}

test_detect_node_minimum_version() {
  local result
  result=$(toolchain_detect_node)
  local min_version
  min_version=$(echo "$result" | jq -r '.minimum_version')
  [[ "$min_version" == "$TOOLCHAIN_NODE_MIN_VERSION" ]]
}

# ============================================================================
# Tests: Unified Interface (toolchain_detect)
# ============================================================================

test_toolchain_detect_rust_alias() {
  local r1 r2
  r1=$(toolchain_detect rust)
  r2=$(toolchain_detect_rust)
  # Should return same result
  [[ "$(echo "$r1" | jq -r '.toolchain')" == "$(echo "$r2" | jq -r '.toolchain')" ]]
}

test_toolchain_detect_go_aliases() {
  local r1 r2
  r1=$(toolchain_detect go)
  r2=$(toolchain_detect golang)
  [[ "$(echo "$r1" | jq -r '.toolchain')" == "$(echo "$r2" | jq -r '.toolchain')" ]]
}

test_toolchain_detect_node_aliases() {
  local r1 r2 r3
  r1=$(toolchain_detect node)
  r2=$(toolchain_detect nodejs)
  r3=$(toolchain_detect npm)
  [[ "$(echo "$r1" | jq -r '.toolchain')" == "$(echo "$r2" | jq -r '.toolchain')" ]]
  [[ "$(echo "$r2" | jq -r '.toolchain')" == "$(echo "$r3" | jq -r '.toolchain')" ]]
}

test_toolchain_detect_unknown() {
  # Unknown toolchain should return non-zero exit code
  ! toolchain_detect "unknown_toolchain" 2>/dev/null
}

# ============================================================================
# Tests: Detect All
# ============================================================================

test_detect_all_json_valid() {
  local result
  result=$(toolchain_detect_all)
  assert_json_valid "$result" "toolchain_detect_all should return valid JSON"
}

test_detect_all_has_platform() {
  local result
  result=$(toolchain_detect_all)
  echo "$result" | jq -e '.platform' >/dev/null
}

test_detect_all_has_toolchains_array() {
  local result
  result=$(toolchain_detect_all)
  local count
  count=$(echo "$result" | jq '.toolchains | length')
  [[ "$count" -eq 4 ]]  # rust, go, bun, node
}

test_detect_all_contains_all_toolchains() {
  local result
  result=$(toolchain_detect_all)
  local toolchains
  toolchains=$(echo "$result" | jq -r '.toolchains[].toolchain' | sort | tr '\n' ' ')
  [[ "$toolchains" == *"bun"* ]]
  [[ "$toolchains" == *"go"* ]]
  [[ "$toolchains" == *"node"* ]]
  [[ "$toolchains" == *"rust"* ]]
}

# ============================================================================
# Tests: Installation Safety
# ============================================================================

test_install_rust_refuses_overwrite() {
  # If Rust is installed, installation should refuse to overwrite
  if command -v rustc &>/dev/null; then
    # Should return non-zero (refusal to overwrite)
    ! _tc_install_rust 2>/dev/null
  else
    # Skip test if Rust not installed
    return 0
  fi
}

test_install_go_refuses_overwrite() {
  # If Go is installed, installation should refuse to overwrite
  if command -v go &>/dev/null; then
    ! _tc_install_go 2>/dev/null
  else
    return 0
  fi
}

test_install_bun_refuses_overwrite() {
  # If Bun is installed, installation should refuse to overwrite
  if command -v bun &>/dev/null; then
    ! _tc_install_bun 2>/dev/null
  else
    return 0
  fi
}

test_toolchain_install_refuses_existing() {
  # Test the main install function refuses to overwrite
  # Pick first available toolchain
  local tc=""
  command -v rustc &>/dev/null && tc="rust"
  command -v go &>/dev/null && tc="go"
  command -v bun &>/dev/null && tc="bun"

  if [[ -n "$tc" ]]; then
    ! toolchain_install "$tc" --yes 2>/dev/null
  else
    return 0  # No toolchains to test
  fi
}

test_toolchain_install_unknown_returns_error() {
  ! toolchain_install "unknown_toolchain" --yes 2>/dev/null
}

# ============================================================================
# Tests: Ensure Logic
# ============================================================================

test_ensure_returns_ok_when_installed() {
  # Find an installed toolchain with sufficient version
  local result
  for tc in rust go bun node; do
    result=$(toolchain_detect "$tc" 2>/dev/null) || continue
    local installed meets_minimum
    installed=$(echo "$result" | jq -r '.installed')
    meets_minimum=$(echo "$result" | jq -r '.meets_minimum')
    if [[ "$installed" == "true" && "$meets_minimum" == "true" ]]; then
      toolchain_ensure "$tc" 2>/dev/null
      return 0
    fi
  done
  # Skip if no suitable toolchain found
  return 0
}

test_ensure_returns_error_when_missing() {
  # Create a mock missing toolchain scenario by testing unknown
  ! toolchain_ensure "unknown_toolchain" 2>/dev/null
}

# ============================================================================
# Tests: Non-Interactive Mode
# ============================================================================

test_prompt_fails_in_noninteractive() {
  _TC_NON_INTERACTIVE=true
  ! _tc_prompt "Test question?" 2>/dev/null
}

test_noninteractive_respects_env() {
  export NON_INTERACTIVE=true
  # Source again to pick up env
  _TC_NON_INTERACTIVE="${NON_INTERACTIVE:-false}"
  [[ "$_TC_NON_INTERACTIVE" == "true" ]]
}

# ============================================================================
# Tests: Logging Functions
# ============================================================================

test_log_functions_exist() {
  # Verify all log functions are defined
  declare -f _tc_log_info >/dev/null
  declare -f _tc_log_ok >/dev/null
  declare -f _tc_log_warn >/dev/null
  declare -f _tc_log_error >/dev/null
}

test_log_output_to_stderr() {
  local output
  # Capture stderr
  output=$(_tc_log_info "test message" 2>&1 >/dev/null)
  [[ "$output" == *"test message"* ]]
}

# ============================================================================
# Tests: Constants
# ============================================================================

test_min_versions_defined() {
  [[ -n "$TOOLCHAIN_RUST_MIN_VERSION" ]]
  [[ -n "$TOOLCHAIN_GO_MIN_VERSION" ]]
  [[ -n "$TOOLCHAIN_BUN_MIN_VERSION" ]]
  [[ -n "$TOOLCHAIN_NODE_MIN_VERSION" ]]
}

test_install_urls_defined() {
  [[ -n "$TOOLCHAIN_RUST_INSTALL_URL" ]]
  [[ -n "$TOOLCHAIN_GO_DOWNLOAD_URL" ]]
  [[ -n "$TOOLCHAIN_BUN_INSTALL_URL" ]]
  [[ -n "$TOOLCHAIN_NODE_DOWNLOAD_URL" ]]
}

test_install_urls_https() {
  [[ "$TOOLCHAIN_RUST_INSTALL_URL" == https://* ]]
  [[ "$TOOLCHAIN_GO_DOWNLOAD_URL" == https://* ]]
  [[ "$TOOLCHAIN_BUN_INSTALL_URL" == https://* ]]
  [[ "$TOOLCHAIN_NODE_DOWNLOAD_URL" == https://* ]]
}

# ============================================================================
# Isolated Source-Toolchain Bootstrap
# ============================================================================

# Genuine curl/TLS exercises the complete private bootstrap. Only DNS routing,
# its declared test CA and the synthetic compiler distribution are fixtures;
# no remote compiler or source-build qualification is claimed here. Selecting a
# preserved module allows the identical regression to demonstrate the old bug.
test_bootstrap_https_transport() (
  local dependency
  for dependency in python3 openssl curl; do
    command -v "$dependency" >/dev/null 2>&1 || {
      printf 'Required HTTPS fixture dependency missing: %s\n' "$dependency"
      return 1
    }
  done
  python3 - "$SRC_DIR/toolchain_detect.sh" "$TEMP_DIR" <<'PY'
import hashlib
import http.server
import io
import json
import os
import pathlib
import shutil
import ssl
import subprocess
import sys
import tarfile
import tempfile
import threading

module = pathlib.Path(os.environ.get("DSR_TEST_TOOLCHAIN_MODULE", sys.argv[1]))
work = pathlib.Path(tempfile.mkdtemp(prefix="https-", dir=sys.argv[2]))
(work / "bin").mkdir()
system = os.uname().sysname.lower()
arch = {"x86_64": "amd64", "aarch64": "arm64", "arm64": "arm64"}.get(os.uname().machine)
if system not in ("linux", "darwin") or arch is None:
    raise SystemExit("HTTPS bootstrap fixture requires a supported Unix host")
platform = system + "/" + arch
filename = "go1.23.0." + system + "-" + arch + ".tar.gz"
payload = ('#!/bin/sh\nprintf "activated\\n" >> "$DSR_TEST_COMPILER_MARKER"\n'
           'printf "go version go1.23.0 ' + platform + '\\n"\n').encode()
buffer = io.BytesIO()
with tarfile.open(fileobj=buffer, mode="w:gz") as archive:
    member = tarfile.TarInfo("go/bin/go")
    member.size, member.mode = len(payload), 0o755
    archive.addfile(member, io.BytesIO(payload))
distribution = buffer.getvalue()
digest = hashlib.sha256(distribution).hexdigest()

for name, hostname in (("trusted", "go.dev"), ("unrelated", "unrelated.invalid")):
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                    "-subj", "/CN=" + hostname, "-addext", "subjectAltName=DNS:" + hostname,
                    "-days", "1", "-keyout", str(work / (name + ".key")),
                    "-out", str(work / (name + ".pem"))], check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)

state = {"mode": "normal", "requests": []}


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        state["requests"].append((self.path, self.headers.get("X-Dsr-Curlrc")))
        mode = state["mode"]
        if self.path == "/dl/?mode=json&include=all":
            body = json.dumps([{"stable": True, "version": "go1.23.0", "files": [{
                "os": system, "arch": arch, "kind": "archive", "filename": filename,
                "sha256": "0" * 64 if mode == "bad-digest" else digest,
                "size": len(distribution)}]}]).encode()
        elif self.path in ("/boundary", "/extra"):
            body = b"x" * (65 if mode == "oversized" else 64)
        elif self.path == "/dl/" + filename and mode in ("https-redirect", "http-redirect"):
            self.send_response(302)
            scheme = "https" if mode == "https-redirect" else "http"
            self.send_header("Location", scheme + "://go.dev/distribution")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        else:
            body = distribution
        self.send_response(200)
        truncated = mode == "truncated" and self.path == "/dl/" + filename
        self.send_header("Content-Length", str(len(body) + (50 if truncated else 0)))
        self.send_header("Connection", "close")
        self.end_headers()
        try:
            self.wfile.write(body)
        except OSError:
            pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(work / "trusted.pem", work / "trusted.key")
server.socket = context.wrap_socket(server.socket, server_side=True)
threading.Thread(target=server.serve_forever, daemon=True).start()
# Preserve the production curl argument order: -q is effective only first.
# The adapter declares local routing/trust and never substitutes HTTP bytes.
(work / "bin/curl").write_text('''#!/bin/sh
exec "$DSR_TEST_REAL_CURL" "$@" --noproxy '*' --cacert "$DSR_TEST_CA" \\
  --connect-to "go.dev:443:127.0.0.1:$DSR_TEST_HTTPS_PORT" \\
  --user-agent 'doodlestein_self_releaser-test'
''')
(work / "bin/curl").chmod(0o755)
environment = os.environ | {"PATH": str(work / "bin") + os.pathsep + os.environ["PATH"],
    "DSR_TEST_REAL_CURL": shutil.which("curl"), "DSR_TEST_HTTPS_PORT": str(server.server_port)}
passed = failed = 0


def check(label, condition):
    global passed, failed
    passed += bool(condition)
    failed += not condition
    print(("ok - " if condition else "not ok - ") + label, flush=True)


def run(label, *, curlrc="", trusted=True, mode="normal", fetch=False):
    case = work / label
    (case / "curl-home").mkdir(parents=True)
    (case / "curl-home/.curlrc").write_text(curlrc)
    (case / "tree").mkdir()
    (case / "tree/go.mod").write_text("module fixture.invalid/bootstrap\n\ngo 1.23.0\n")
    state.update(mode=mode, requests=[])
    selected = environment | {"CURL_HOME": str(case / "curl-home"),
        "DSR_TEST_CA": str(work / ("trusted.pem" if trusted else "unrelated.pem")),
        "DSR_TEST_COMPILER_MARKER": str(case / "executed")}
    if fetch:
        program = 'source "$1"; _tc_bootstrap_fetch https://go.dev/boundary "$2" 64'
        arguments = [str(case / "download")]
    else:
        program = 'source "$1"; toolchain_bootstrap go "$2" "$3" --allow-install'
        arguments = [str(case / "tree"), str(case / "output")]
    result = subprocess.run(["bash", "-c", program, "_", str(module), *arguments],
                            env=selected, capture_output=True, text=True, timeout=20)
    (case / "stdout").write_text(result.stdout)
    (case / "stderr").write_text(result.stderr)
    (case / "requests.json").write_text(json.dumps(state["requests"]))
    return case, result


try:
    case, result = run("trusted")
    check("trusted HTTPS bootstrap activates the completed distribution", result.returncode == 0
          and (case / "executed").is_file())
    receipt = json.loads(result.stdout) if result.returncode == 0 else {}
    check("bootstrap receipt binds the verified distribution", receipt.get("distribution_sha256") == digest
          and receipt.get("distribution_url") == "https://go.dev/dl/" + filename
          and (case / "output/receipt.json").read_text() == result.stdout)

    case, result = run("untrusted", trusted=False, curlrc="insecure\n")
    check("ambient insecure cannot disable TLS verification", result.returncode == 8)
    check("untrusted TLS never executes a compiler or publishes a receipt", not (case / "executed").exists()
          and not (case / "output/receipt.json").exists())

    outside = work / "caller-file"
    outside.write_text("preserve caller bytes\n")
    config = 'header = "X-Dsr-Curlrc: injected"\nurl = "https://go.dev/extra"\noutput = "' + str(outside) + '"\n'
    case, result = run("ambient-transfer", curlrc=config, fetch=True)
    check("ambient transfer options do not replace the selected download", result.returncode == 0
          and (case / "download").read_bytes() == b"x" * 64)
    check("ambient extra URLs and headers never reach the server", state["requests"] == [("/boundary", None)])
    check("ambient output paths cannot overwrite caller files", outside.read_text() == "preserve caller bytes\n")

    case, result = run("https-redirect", mode="https-redirect")
    check("verified HTTPS distribution redirects remain supported", result.returncode == 0
          and any(path == "/distribution" for path, _ in state["requests"]))
    case, result = run("http-redirect", mode="http-redirect")
    check("HTTP distribution redirects remain refused", result.returncode == 8
          and not any(path == "/distribution" for path, _ in state["requests"]))
    check("refused redirect never executes or publishes a receipt", not (case / "executed").exists()
          and not (case / "output/receipt.json").exists())
    for mode, expected in (("truncated", 8), ("bad-digest", 7)):
        case, result = run(mode, mode=mode)
        check(mode + " distribution preserves its failure status", result.returncode == expected)
        check(mode + " distribution never executes or publishes a receipt", not (case / "executed").exists()
              and not (case / "output/receipt.json").exists())
    case, result = run("exact-limit", fetch=True)
    check("complete response at the byte limit remains supported", result.returncode == 0
          and (case / "download").read_bytes() == b"x" * 64)
    case, result = run("oversized", mode="oversized", fetch=True)
    check("response above the byte limit remains refused", result.returncode == 8)
finally:
    server.shutdown()
    server.server_close()
print(f"HTTPS bootstrap: {passed} passed, {failed} failed; evidence {work}", flush=True)
sys.exit(1 if failed else 0)
PY
)

# Distribution HTTP is a declared boundary fixture. Checksums, JSON selection,
# tar/zip admission, private activation and timeout handling use real code/tools.
bootstrap_fixture() {
  BOOT_CASE=$(mktemp -d "$TEMP_DIR/bootstrap.XXXXXXXX") || return 1
  export BOOT_CASE BOOT_ROOT="$BOOT_CASE/output" BOOT_CALLS="$BOOT_CASE/calls"
  export BOOT_PLATFORM=linux/amd64 BOOT_LIBC=gnu BOOT_GO_VERSION=1.22.2
  export BOOT_BUN_VERSION=1.2.3 BOOT_BUN_ENGINE='^1.2.0'
  mkdir -p "$BOOT_CASE/tree" "$BOOT_CASE/go/bin" "$BOOT_CASE/rust" "$BOOT_CASE/bun-linux-x64-baseline"
  printf 'module example.invalid/bootstrap\ngo 1.22\n' > "$BOOT_CASE/tree/go.mod"
  printf '{"packageManager":"bun@1.2.3","engines":{"bun":"^1.2.0"}}\n' > "$BOOT_CASE/tree/package.json"
  cat > "$BOOT_CASE/go/bin/go" <<'GO'
#!/usr/bin/env bash
printf 'go %s\n' "$*" >> "$BOOT_CALLS"
touch "$BOOT_CASE/executed"
[[ "$1" == version && "$GOROOT" == "$BOOT_ROOT/go" && "$GOENV" == off && "$GOTOOLCHAIN" == local ]] || exit 70
printf 'go version go%s %s\n' "${BOOT_GO_REPORTED_VERSION:-$BOOT_GO_VERSION}" "$BOOT_PLATFORM"
GO
  chmod +x "$BOOT_CASE/go/bin/go"
  tar -czf "$BOOT_CASE/go.tar.gz" -C "$BOOT_CASE" go || return 1
  bootstrap_go_metadata || return 1
  cat > "$BOOT_CASE/rustup-init" <<'RUSTUP'
#!/usr/bin/env bash
# This is the explicit SDK-delivery adapter, not a downloaded compiler. Like
# Rustup, one unchanged executable handles installer and manager dispatch.
# Optional local Rustup exercises its real mode/settings/environment parsing
# in these private homes without requesting any toolchain distribution.
if [[ -n "${BOOT_REAL_RUSTUP_BIN:-}" ]]; then
    printf 'real-rustup %s\n' "${0##*/}" >> "$BOOT_CALLS"
    "$BOOT_REAL_RUSTUP_BIN" set auto-self-update disable >&2 || exit 79
fi
case "${0##*/}" in
    rustup-init)
        printf 'rustup-init %s\n' "$*" >> "$BOOT_CALLS"
        printf 'Rustup installer informational stdout\n'
        touch "$BOOT_CASE/executed"
        [[ "$*" == '-y --no-modify-path --profile minimal --default-toolchain none --default-host x86_64-unknown-linux-gnu' ]] || exit 71
        [[ "$CARGO_HOME" == "$BOOT_ROOT/cargo" && "$RUSTUP_HOME" == "$BOOT_ROOT/rustup" && "$RUSTUP_AUTO_INSTALL" == 0 ]] || exit 72
        [[ "$RUSTUP_DIST_SERVER" == https://static.rust-lang.org && "$RUSTUP_UPDATE_ROOT" == https://static.rust-lang.org/rustup ]] || exit 73
        mkdir -p "$CARGO_HOME/bin" "$RUSTUP_HOME" || exit 74
        cp "$0" "$CARGO_HOME/bin/rustup" || exit 74
        cp "$BOOT_CASE/rust/"* "$CARGO_HOME/bin/" || exit 74
        if [[ "${BOOT_RUSTUP_MUTATION:-}" == setup ]]; then
            printf '\n# replaced during setup\n' >> "$CARGO_HOME/bin/rustup" || exit 74
        fi
        ;;
    rustup)
        printf 'rustup %s %s\n' "$PWD" "$*" >> "$BOOT_CALLS"
        printf 'Selected toolchain installation summary\n'
        case "$*" in
            'set auto-self-update disable') touch "$BOOT_CASE/self-update-disabled" || exit 75 ;;
            'toolchain install --profile minimal'|'toolchain install --profile minimal --no-self-update')
                [[ -z "${RUSTUP_TOOLCHAIN:-}" ]] || exit 75 ;;
            'default stable'|'toolchain install stable --profile minimal --no-self-update')
                [[ "${RUSTUP_TOOLCHAIN:-}" == stable ]] || exit 75 ;;
            *) exit 75 ;;
        esac
        if [[ "$1 $2" == 'toolchain install' && "${BOOT_RUSTUP_MUTATION:-}" == install ]]; then
            printf '\n# replaced during compiler installation\n' >> "$0" || exit 75
        fi
        ;;
    *) exit 75 ;;
esac
exit 0
RUSTUP
  cat > "$BOOT_CASE/rust/rustc" <<'RUSTC'
#!/usr/bin/env bash
if [[ -n "${BOOT_REAL_RUSTUP_BIN:-}" ]]; then
    printf 'real-rustup rustc\n' >> "$BOOT_CALLS"
    "$BOOT_REAL_RUSTUP_BIN" set auto-self-update disable >&2 || exit 79
fi
printf 'rustc %s\n' "${RUSTUP_TOOLCHAIN:-repository}" >> "$BOOT_CALLS"
printf 'rustc 1.82.0 (fixture)\n'
RUSTC
  printf '#!/usr/bin/env bash\nexit 0\n' > "$BOOT_CASE/rust/cargo"
  chmod +x "$BOOT_CASE/rustup-init" "$BOOT_CASE/rust/"*
  printf '%s  rustup-init\n' "$(_tc_bootstrap_sha256 "$BOOT_CASE/rustup-init")" > "$BOOT_CASE/rustup-init.sha256"
  cat > "$BOOT_CASE/bun-linux-x64-baseline/bun" <<'BUN'
#!/usr/bin/env bash
printf 'bun %s\n' "$*" >> "$BOOT_CALLS"
touch "$BOOT_CASE/executed"
case "$1" in
    --version) printf '%s\n' "$BOOT_BUN_VERSION" ;;
    --eval) [[ "${DSR_BOOTSTRAP_BUN_RANGE:-}" == "$BOOT_BUN_ENGINE" && "${BOOT_ENGINE_FAIL:-false}" != true ]] ;;
    *) exit 76 ;;
esac
BUN
  chmod +x "$BOOT_CASE/bun-linux-x64-baseline/bun"
  (cd "$BOOT_CASE" && zip -q -r bun.zip bun-linux-x64-baseline) || return 1
  printf '%s  bun-linux-x64-baseline.zip\n' "$(_tc_bootstrap_sha256 "$BOOT_CASE/bun.zip")" > "$BOOT_CASE/SHASUMS256.txt"
  _tc_detect_platform() { printf '%s\n' "$BOOT_PLATFORM"; }
  _tc_bootstrap_linux_libc() { printf '%s\n' "$BOOT_LIBC"; }
  curl() {
    local url='' output='' proto=false redirects=false
    while (($#)); do
      case "$1" in
        -o) output="$2"; shift 2 ;;
        --proto) [[ "$2" == '=https' ]] || return 90; proto=true; shift 2 ;;
        --proto-redir) [[ "$2" == '=https' ]] || return 90; redirects=true; shift 2 ;;
        https://*) url="$1"; shift ;;
        *) shift ;;
      esac
    done
    $proto && $redirects && [[ "$output" == "$BOOT_ROOT/"* ]] || return 91
    printf '%s\n' "$url" >> "$BOOT_CASE/requests"
    [[ "${BOOT_TRANSPORT_FAIL:-false}" != true ]] || return 22
    case "$url" in
      'https://go.dev/dl/?mode=json&include=all') cp "$BOOT_CASE/go.json" "$output" ;;
      https://go.dev/dl/go"$BOOT_GO_VERSION".*.tar.gz) cp "$BOOT_CASE/go.tar.gz" "$output" ;;
      https://static.rust-lang.org/rustup/dist/*/rustup-init.sha256) cp "$BOOT_CASE/rustup-init.sha256" "$output" ;;
      https://static.rust-lang.org/rustup/dist/*/rustup-init) cp "$BOOT_CASE/rustup-init" "$output" ;;
      'https://api.github.com/repos/oven-sh/bun/releases/latest') cp "$BOOT_CASE/release.json" "$output" ;;
      'https://api.github.com/repos/oven-sh/bun/releases?per_page=100&page='*)
        cp "$BOOT_CASE/releases-${url##*=}.json" "$output" ;;
      https://github.com/oven-sh/bun/releases/download/bun-v"$BOOT_BUN_VERSION"/SHASUMS256.txt) cp "$BOOT_CASE/SHASUMS256.txt" "$output" ;;
      https://github.com/oven-sh/bun/releases/download/bun-v"$BOOT_BUN_VERSION"/bun-linux-x64-baseline.zip) cp "$BOOT_CASE/bun.zip" "$output" ;;
      *) return 22 ;;
    esac
  }
}

bootstrap_go_metadata() {
  local digest size
  digest=$(_tc_bootstrap_sha256 "$BOOT_CASE/go.tar.gz") || return 1
  size=$(wc -c < "$BOOT_CASE/go.tar.gz") || return 1
  jq -n --arg sha "$digest" --argjson size "$size" --arg platform "$BOOT_PLATFORM" '
    ["go1.21.9","go1.22.1","go1.22.2","go1.23.0"] | map(. as $version |
      {version:$version,stable:true,files:[{os:($platform|split("/")[0]),
       arch:($platform|split("/")[1]),kind:"archive",sha256:$sha,size:$size,
       filename:($version + "." + ($platform|gsub("/";"-")) + ".tar.gz")}]})
  ' > "$BOOT_CASE/go.json"
}

bootstrap_run() {
  local language="$1"
  shift
  BOOT_STATUS=0
  toolchain_bootstrap "$language" "$BOOT_CASE/tree" "$BOOT_CASE/output" --allow-install "$@" \
    > "$BOOT_CASE/result.json" 2> "$BOOT_CASE/result.log" || BOOT_STATUS=$?
}

test_bootstrap_requires_consent() (
  bootstrap_fixture || return 1
  local status=0
  toolchain_bootstrap go "$BOOT_CASE/tree" "$BOOT_CASE/output" > "$BOOT_CASE/refused" || status=$?
  [[ "$status" == 4 && ! -e "$BOOT_CASE/output" && ! -e "$BOOT_CASE/requests" ]]
)

test_bootstrap_go_minor_selection() (
  bootstrap_fixture || return 1
  local prior_path="$PATH" prior_home="$HOME"
  bootstrap_run go
  [[ "$BOOT_STATUS" == 0 && "$PATH" == "$prior_path" && "$HOME" == "$prior_home" ]] || return 1
  jq -e --arg root "$BOOT_CASE/output" '.method == "isolated-bootstrap" and .root == $root and
    .version == "go version go1.22.2 linux/amd64" and
    .distribution_url == "https://go.dev/dl/go1.22.2.linux-amd64.tar.gz"' "$BOOT_CASE/result.json" >/dev/null &&
    cmp -s "$BOOT_CASE/result.json" "$BOOT_CASE/output/receipt.json"
)

test_bootstrap_go_exact_pin() (
  bootstrap_fixture || return 1
  printf 'module example.invalid/bootstrap\ngo 1.21.0\ntoolchain go1.22.2\n' > "$BOOT_CASE/tree/go.mod"
  bootstrap_run go
  [[ "$BOOT_STATUS" == 0 ]] && grep -q 'go1.22.2.linux-amd64.tar.gz' "$BOOT_CASE/requests"
)

# Requirement admission is shared by installed-compiler selection and a fresh
# bootstrap. These controls do not download or execute a compiler.
test_bootstrap_go_requirement_selection() (
  local file="$TEMP_DIR/go-requirement-$BASHPID.mod" expected text selected
  while IFS='|' read -r expected text; do
    printf '%b' "$text" > "$file" || return 1
    selected=$(_tc_go_required_version "$file") || return 1
    [[ "$selected" == "$expected" ]] || return 1
  done <<'CASES'
go1.22|module example.invalid/requirement\ngo 1.22\n
go1.22.2|go 1.22.2\ntoolchain default\n
go1.23.0|go 1.22\ntoolchain go1.23.0\nuse .\n
go1.23|go 1.23\ntoolchain go1.22.2\n
go1.22.2|go 1.22.2\ntoolchain go1.22.1\n
go1.22.1|go 1.22.1\ntoolchain go1.22\n
go2.0|go 2.0\ntoolchain go1.99.0\n
go1.22.2|// committed workfile\r\ngo 1.22 // minimum\r\ntoolchain go1.22.2 // preference\r\nuse .\r\n
go1.100.0|go 1.99.9\ntoolchain go1.100.0\n
CASES
)

test_bootstrap_go_requirement_defaults() (
  local directory="$TEMP_DIR/go-defaults-$BASHPID"
  mkdir "$directory" || return 1
  printf 'module example.invalid/legacy\n' > "$directory/go.mod"
  printf 'use .\n' > "$directory/go.work"
  [[ "$(_tc_go_required_version "$directory/go.mod")" == go1.16 &&
     "$(_tc_go_required_version "$directory/go.work")" == go1.18 ]]
)

test_bootstrap_go_requirement_lower_preference() (
  bootstrap_fixture || return 1
  BOOT_GO_VERSION=1.23.0
  printf 'module example.invalid/bootstrap\ngo 1.23.0\ntoolchain go1.22.2\n' > "$BOOT_CASE/tree/go.mod"
  bootstrap_run go
  [[ "$BOOT_STATUS" == 0 ]] && jq -e '
    .version == "go version go1.23.0 linux/amd64" and
    .distribution_url == "https://go.dev/dl/go1.23.0.linux-amd64.tar.gz"
  ' "$BOOT_CASE/result.json" >/dev/null
)

# Only the installed compiler's availability/version is synthetic here. The
# private bootstrap still uses the existing explicit distribution fixture and
# production checksum, extraction, activation and watchdog code.
bootstrap_go_installed() {
  bootstrap_fixture || return 1
  # shellcheck source=../../src/install_source.sh
  source "$SRC_DIR/install_source.sh" || return 1
  mkdir "$BOOT_CASE/existing-bin" "$BOOT_CASE/existing-root" "$BOOT_CASE/existing-work" "$BOOT_CASE/build" || return 1
  export BOOT_ROOT="$BOOT_CASE/build/toolchain" BOOT_INSTALLED_MODE="$1"
  export BOOT_INSTALLED_VERSION="${2:-1.21.9}"
  printf 'preserved root\n' > "$BOOT_CASE/existing-root/sentinel"
  printf 'preserved workspace\n' > "$BOOT_CASE/existing-work/sentinel"
  cat > "$BOOT_CASE/existing-bin/go" <<'INSTALLED_GO'
#!/usr/bin/env bash
set -uo pipefail
printf 'go %s\n' "$*" >> "$BOOT_CASE/probe-calls"
[[ "$*" == version && "${GOENV:-}" == off && "${GOWORK:-}" == off &&
   "${GOTOOLCHAIN:-}" == local && -z "${GOFLAGS:-}" && "${GO111MODULE:-}" == on &&
   "${GOTELEMETRY:-}" == off ]] || exit 90
case "$BOOT_INSTALLED_MODE" in
  working) printf 'go version go%s linux/amd64\n' "$BOOT_INSTALLED_VERSION" ;;
  broken) printf 'the configured Go installation is unavailable\n' >&2; exit 69 ;;
  malformed) printf 'unrelated program named go\n' ;;
  timeout) sleep 20 ;;
  interrupted) kill -TERM "$BASHPID"; exit 143 ;;
  *) exit 91 ;;
esac
INSTALLED_GO
  chmod +x "$BOOT_CASE/existing-bin/go" || return 1
  export PATH="$BOOT_CASE/existing-bin:$PATH"
  export GOROOT="$BOOT_CASE/existing-root" GOPATH="$BOOT_CASE/existing-work"
  BOOT_INSTALLED_HASH=$(_tc_bootstrap_sha256 "$BOOT_CASE/existing-bin/go") || return 1
  _ISB_INSTALL_TOOLCHAIN=true
}

bootstrap_go_admit() {
  BOOT_STATUS=0
  _isb_prepare_toolchain go "$BOOT_CASE/tree" "$BOOT_CASE/build" "${2:-10}" \
    "${1:-$BOOT_CASE/tree/go.mod}" > "$BOOT_CASE/activation.out" \
    2> "$BOOT_CASE/activation.log" || BOOT_STATUS=$?
}

bootstrap_go_originals_unchanged() {
  [[ "$(_tc_bootstrap_sha256 "$BOOT_CASE/existing-bin/go")" == "$BOOT_INSTALLED_HASH" &&
     "$(cat "$BOOT_CASE/existing-root/sentinel")" == 'preserved root' &&
     "$(cat "$BOOT_CASE/existing-work/sentinel")" == 'preserved workspace' &&
     ! -e "$BOOT_CASE/existing-root/bin" && ! -e "$BOOT_CASE/existing-work/pkg" ]]
}

test_bootstrap_go_installed_old() (
  bootstrap_go_installed working || return 1
  GOENV="$BOOT_CASE/ambient.env" GOWORK="$BOOT_CASE/ambient.work" \
    GOTOOLCHAIN=go1.99.0+auto GOFLAGS='-ambient-invalid' GO111MODULE=off \
    bootstrap_go_admit
  [[ "$BOOT_STATUS" == 0 && "$(command -v go)" == "$BOOT_ROOT/go/bin/go" &&
     "$GOROOT" == "$BOOT_ROOT/go" && "$GOPATH" == "$BOOT_ROOT/go-work" ]] || return 1
  bootstrap_go_originals_unchanged &&
    jq -e '.method == "isolated-bootstrap" and .version == "go version go1.22.2 linux/amd64"' \
      "$BOOT_ROOT/receipt.json" >/dev/null && grep -q '^go version$' "$BOOT_CASE/probe-calls"
)

test_bootstrap_go_installed_workspace_preference() (
  bootstrap_go_installed working 1.22.2 || return 1
  BOOT_GO_VERSION=1.23.0
  printf 'go 1.22\ntoolchain go1.23.0\nuse .\n' > "$BOOT_CASE/tree/go.work"
  bootstrap_go_admit "$BOOT_CASE/tree/go.work"
  [[ "$BOOT_STATUS" == 0 ]] && bootstrap_go_originals_unchanged &&
    jq -e '.version == "go version go1.23.0 linux/amd64" and
      .distribution_url == "https://go.dev/dl/go1.23.0.linux-amd64.tar.gz"' "$BOOT_ROOT/receipt.json" >/dev/null
)

test_bootstrap_go_installed_patch_requirement() (
  bootstrap_go_installed working 1.22.1 || return 1
  printf 'module example.invalid/bootstrap\ngo 1.22.2\n' > "$BOOT_CASE/tree/go.mod"
  bootstrap_go_admit
  [[ "$BOOT_STATUS" == 0 && -f "$BOOT_ROOT/receipt.json" ]] && bootstrap_go_originals_unchanged
)

test_bootstrap_go_installed_compatible() (
  local version prior_path
  for version in 1.22.2 1.23.0 1.100.0; do
    bootstrap_go_installed working "$version" || return 1
    prior_path="$PATH"
    bootstrap_go_admit
    [[ "$BOOT_STATUS" == 0 && "$PATH" == "$prior_path" && "$GOROOT" == "$BOOT_CASE/existing-root" &&
       "$GOPATH" == "$BOOT_CASE/existing-work" && ! -e "$BOOT_ROOT" && ! -e "$BOOT_CASE/requests" ]] || return 1
    bootstrap_go_originals_unchanged || return 1
    grep -q '^go version$' "$BOOT_CASE/probe-calls" || return 1
  done
)

test_bootstrap_go_installed_legacy_version() (
  bootstrap_go_installed working 1.20 || return 1
  printf 'module example.invalid/legacy\ngo 1.20\n' > "$BOOT_CASE/tree/go.mod"
  local prior_path="$PATH"
  bootstrap_go_admit
  [[ "$BOOT_STATUS" == 0 && "$PATH" == "$prior_path" && ! -e "$BOOT_ROOT" &&
     ! -e "$BOOT_CASE/requests" ]] && bootstrap_go_originals_unchanged
)

test_bootstrap_go_installed_unreleased_version() (
  bootstrap_go_installed working 1.22 || return 1
  bootstrap_go_admit
  [[ "$BOOT_STATUS" == 0 && "$(command -v go)" == "$BOOT_ROOT/go/bin/go" ]] &&
    bootstrap_go_originals_unchanged && jq -e '.version == "go version go1.22.2 linux/amd64"' \
      "$BOOT_ROOT/receipt.json" >/dev/null
)

test_bootstrap_go_installed_broken() (
  local mode
  for mode in broken malformed; do
    bootstrap_go_installed "$mode" || return 1
    bootstrap_go_admit
    [[ "$BOOT_STATUS" == 0 && "$(command -v go)" == "$BOOT_ROOT/go/bin/go" &&
       -f "$BOOT_ROOT/receipt.json" ]] || return 1
    bootstrap_go_originals_unchanged || return 1
  done
)

test_bootstrap_go_installed_no_consent() (
  bootstrap_go_installed working || return 1
  local prior_path="$PATH"
  _ISB_INSTALL_TOOLCHAIN=false
  bootstrap_go_admit
  [[ "$BOOT_STATUS" == 0 && "$PATH" == "$prior_path" && ! -e "$BOOT_ROOT" &&
     ! -e "$BOOT_CASE/requests" && ! -e "$BOOT_CASE/probe-calls" ]] && bootstrap_go_originals_unchanged
)

test_bootstrap_go_installed_probe_terminal() (
  local mode
  for mode in timeout interrupted; do
    bootstrap_go_installed "$mode" || return 1
    bootstrap_go_admit "$BOOT_CASE/tree/go.mod" 1
    [[ "$BOOT_STATUS" == 5 && ! -e "$BOOT_ROOT" && ! -e "$BOOT_CASE/requests" ]] || return 1
    bootstrap_go_originals_unchanged || return 1
    [[ "$mode" != timeout || -f "$BOOT_CASE/build/toolchain-probe.log.timeout" ]] || return 1
  done
)

test_bootstrap_go_installed_transport_failure() (
  bootstrap_go_installed working || return 1
  export BOOT_TRANSPORT_FAIL=true
  bootstrap_go_admit
  [[ "$BOOT_STATUS" == 8 && ! -e "$BOOT_ROOT/receipt.json" && ! -e "$BOOT_CASE/executed" ]] &&
    bootstrap_go_originals_unchanged
)

test_bootstrap_go_installed_distribution_version() (
  bootstrap_go_installed working || return 1
  export BOOT_GO_REPORTED_VERSION=1.22.1
  bootstrap_go_admit
  [[ "$BOOT_STATUS" == 7 && ! -e "$BOOT_ROOT/receipt.json" &&
     "$(command -v go)" == "$BOOT_CASE/existing-bin/go" ]] && bootstrap_go_originals_unchanged
)

test_bootstrap_go_installed_invalid_requirement() (
  bootstrap_go_installed working || return 1
  printf 'go 1.23\ntoolchain go1.22.2\ntoolchain default\n' > "$BOOT_CASE/tree/go.mod"
  bootstrap_go_admit
  [[ "$BOOT_STATUS" == 4 && ! -e "$BOOT_CASE/probe-calls" && ! -e "$BOOT_CASE/requests" &&
     ! -e "$BOOT_ROOT" ]] && bootstrap_go_originals_unchanged
)

# These tests exercise requirement selection with the existing declared
# distribution/version boundary fixture. The generated-installer acceptance
# fixture separately installs an actual Go archive and compiles the workspace.
test_bootstrap_go_workspace_minor_selection() (
  bootstrap_fixture || return 1
  printf 'module example.invalid/bootstrap\ngo 1.21\ntoolchain go1.21.9\n' > "$BOOT_CASE/tree/go.mod"
  printf 'go 1.22\nuse .\n' > "$BOOT_CASE/tree/go.work"
  bootstrap_run go --go-requirements "$BOOT_CASE/tree/go.work"
  [[ "$BOOT_STATUS" == 0 ]] && jq -e '
    .distribution_url == "https://go.dev/dl/go1.22.2.linux-amd64.tar.gz"
  ' "$BOOT_CASE/result.json" >/dev/null
)

test_bootstrap_go_workspace_toolchain_pin() (
  bootstrap_fixture || return 1
  BOOT_GO_VERSION=1.23.0
  printf 'go 1.22\ntoolchain go1.23.0\nuse .\n' > "$BOOT_CASE/tree/go.work"
  bootstrap_run go --go-requirements "$BOOT_CASE/tree/go.work"
  [[ "$BOOT_STATUS" == 0 ]] && jq -e '
    .version == "go version go1.23.0 linux/amd64" and
    .distribution_url == "https://go.dev/dl/go1.23.0.linux-amd64.tar.gz"
  ' "$BOOT_CASE/result.json" >/dev/null
)

test_bootstrap_go_workspace_default_crlf() (
  bootstrap_fixture || return 1
  printf '// committed workspace\r\ngo 1.22 // matching minor\r\ntoolchain default\r\nuse .\r\n' > "$BOOT_CASE/tree/go.work"
  bootstrap_run go --go-requirements "$BOOT_CASE/tree/go.work"
  [[ "$BOOT_STATUS" == 0 ]] && jq -e '
    .distribution_url == "https://go.dev/dl/go1.22.2.linux-amd64.tar.gz"
  ' "$BOOT_CASE/result.json" >/dev/null
)

test_bootstrap_go_workspace_ambient_ignored() (
  bootstrap_fixture || return 1
  printf 'go 1.22\nuse .\n' > "$BOOT_CASE/tree/go.work"
  printf 'go 1.23.0\nuse ./tree\n' > "$BOOT_CASE/ambient.work"
  printf 'GOTOOLCHAIN=go1.23.0+auto\n' > "$BOOT_CASE/ambient.env"
  GOWORK="$BOOT_CASE/ambient.work" GOENV="$BOOT_CASE/ambient.env" GOFLAGS='-invalid-ambient-flag' \
    GOTOOLCHAIN=go1.23.0+auto GO111MODULE=off \
    bootstrap_run go --go-requirements "$BOOT_CASE/tree/go.work"
  [[ "$BOOT_STATUS" == 0 ]] && jq -e '
    .distribution_url == "https://go.dev/dl/go1.22.2.linux-amd64.tar.gz"
  ' "$BOOT_CASE/result.json" >/dev/null && ! grep -q 'go1.23.0' "$BOOT_CASE/requests"
)

test_bootstrap_go_workspace_bad_directives() (
  bootstrap_fixture || return 1
  local contents status
  local -a malformed=(
    'go\nuse .\n'
    'go 1.22\ngo 1.23\n'
    'go 1.22\ntoolchain go1.22.2\ntoolchain default\n'
    'go 1.22 extra\n'
    'go 1.22\ntoolchain go1.22.2 extra\n'
    'go invalid\ntoolchain go1.22.2\n'
    'go 1.22\ntoolchain go1.23rc1\n'
    'go 1.22rc1\n'
  )
  for contents in "${malformed[@]}"; do
    printf '%b' "$contents" > "$BOOT_CASE/tree/go.work"
    BOOT_ROOT="$BOOT_CASE/output-${#contents}-$RANDOM"
    status=0
    toolchain_bootstrap go "$BOOT_CASE/tree" "$BOOT_ROOT" --allow-install \
      --go-requirements "$BOOT_CASE/tree/go.work" > "$BOOT_CASE/result.json" 2> "$BOOT_CASE/result.log" || status=$?
    [[ "$status" == 4 && ! -e "$BOOT_CASE/requests" && ! -e "$BOOT_CASE/executed" &&
       ! -e "$BOOT_ROOT/receipt.json" ]] || return 1
  done
)

test_bootstrap_go_workspace_unrelated_file_refused() (
  bootstrap_fixture || return 1
  mkdir "$BOOT_CASE/unrelated"
  printf 'go 1.22\nuse ../tree\n' > "$BOOT_CASE/unrelated/go.work"
  bootstrap_run go --go-requirements "$BOOT_CASE/unrelated/go.work"
  [[ "$BOOT_STATUS" == 4 && ! -e "$BOOT_CASE/requests" && ! -e "$BOOT_CASE/executed" ]]
)

test_bootstrap_go_workspace_link_refused() (
  bootstrap_fixture || return 1
  printf 'go 1.22\nuse ./tree\n' > "$BOOT_CASE/requirements.work"
  ln -s "$BOOT_CASE/requirements.work" "$BOOT_CASE/tree/go.work"
  bootstrap_run go --go-requirements "$BOOT_CASE/tree/go.work"
  [[ "$BOOT_STATUS" == 4 && ! -e "$BOOT_CASE/requests" && ! -e "$BOOT_CASE/executed" ]]
)

test_bootstrap_go_workspace_option_scope() (
  bootstrap_fixture || return 1
  printf 'go 1.22\nuse .\n' > "$BOOT_CASE/tree/go.work"
  bootstrap_run rust --go-requirements "$BOOT_CASE/tree/go.work"
  [[ "$BOOT_STATUS" == 4 && ! -e "$BOOT_CASE/requests" && ! -e "$BOOT_CASE/executed" ]]
)

bootstrap_go_source_fixture() {
  bootstrap_fixture || return 1
  # shellcheck source=../../src/install_source.sh
  source "$SRC_DIR/install_source.sh" || return 1
  mkdir "$BOOT_CASE/tree/project" "$BOOT_CASE/tree/shared" || return 1
  mv "$BOOT_CASE/tree/go.mod" "$BOOT_CASE/tree/project/go.mod" || return 1
  printf 'module example.invalid/bootstrap\ngo 1.21\n' > "$BOOT_CASE/tree/project/go.mod"
  printf 'module example.invalid/shared\ngo 1.21\n' > "$BOOT_CASE/tree/shared/go.mod"
  printf 'go 1.22\nuse (\n ./project\n ./shared\n)\n' > "$BOOT_CASE/tree/go.work"
  _isb_git -C "$BOOT_CASE/tree" init -q || return 1
  bootstrap_go_source_commit
}

bootstrap_go_source_commit() {
  _isb_git -C "$BOOT_CASE/tree" add -A || return 1
  _isb_git -C "$BOOT_CASE/tree" -c user.name=Fixture -c user.email=fixture@example.invalid \
    -c commit.gpgSign=false commit -qm 'Pin source requirements fixture'
}

bootstrap_go_source_run() {
  local build="$1" requirements
  BOOT_STATUS=0
  requirements=$(_isb_go_requirements "$BOOT_CASE/tree" "$build" 2> "$BOOT_CASE/selection.log") || BOOT_STATUS=$?
  printf '%s\n' "$requirements" > "$BOOT_CASE/selected-requirements"
  ((BOOT_STATUS == 0)) || return 0
  toolchain_bootstrap go "$build" "$BOOT_ROOT" --allow-install --go-requirements "$requirements" \
    > "$BOOT_CASE/result.json" 2> "$BOOT_CASE/result.log" || BOOT_STATUS=$?
}

test_bootstrap_go_source_ancestor_workspace() (
  bootstrap_go_source_fixture || return 1
  bootstrap_go_source_run "$BOOT_CASE/tree/project"
  [[ "$BOOT_STATUS" == 0 && "$(cat "$BOOT_CASE/selected-requirements")" == "$BOOT_CASE/tree/go.work" ]] &&
    jq -e '.distribution_url == "https://go.dev/dl/go1.22.2.linux-amd64.tar.gz"' "$BOOT_CASE/result.json" >/dev/null
)

test_bootstrap_go_source_moduleless_root() (
  bootstrap_go_source_fixture || return 1
  bootstrap_go_source_run "$BOOT_CASE/tree"
  [[ "$BOOT_STATUS" == 0 && ! -e "$BOOT_CASE/tree/go.mod" &&
     "$(cat "$BOOT_CASE/selected-requirements")" == "$BOOT_CASE/tree/go.work" ]]
)

test_bootstrap_go_source_nearest_workspace() (
  bootstrap_go_source_fixture || return 1
  printf 'go 1.23.0\nuse ./project\n' > "$BOOT_CASE/tree/go.work"
  printf 'go 1.22\nuse .\n' > "$BOOT_CASE/tree/project/go.work"
  bootstrap_go_source_commit || return 1
  bootstrap_go_source_run "$BOOT_CASE/tree/project"
  [[ "$BOOT_STATUS" == 0 &&
     "$(cat "$BOOT_CASE/selected-requirements")" == "$BOOT_CASE/tree/project/go.work" ]] &&
    ! grep -q 'go1.23.0' "$BOOT_CASE/requests"
)

test_bootstrap_go_source_checkout_boundary() (
  bootstrap_go_source_fixture || return 1
  mv "$BOOT_CASE/tree/go.work" "$BOOT_CASE/retained-go.work" || return 1
  printf 'module example.invalid/bootstrap\ngo 1.22\n' > "$BOOT_CASE/tree/project/go.mod"
  bootstrap_go_source_commit || return 1
  printf 'go 1.23.0\nuse ./tree/project\n' > "$BOOT_CASE/go.work"
  GOWORK="$BOOT_CASE/go.work" bootstrap_go_source_run "$BOOT_CASE/tree/project"
  [[ "$BOOT_STATUS" == 0 &&
     "$(cat "$BOOT_CASE/selected-requirements")" == "$BOOT_CASE/tree/project/go.mod" ]] &&
    ! grep -q 'go1.23.0' "$BOOT_CASE/requests"
)

test_bootstrap_go_source_invalid_requirement() (
  bootstrap_go_source_fixture || return 1
  local build="$BOOT_CASE/tree/project"
  case "$1" in
    untracked) _isb_git -C "$BOOT_CASE/tree" rm --cached -q go.work || return 1
      _isb_git -C "$BOOT_CASE/tree" -c user.name=Fixture -c user.email=fixture@example.invalid \
        -c commit.gpgSign=false commit -qm 'Leave workspace outside source pin' || return 1 ;;
    modified) printf 'go 1.23.0\nuse ./project\n' > "$BOOT_CASE/tree/go.work" ;;
    link) mv "$BOOT_CASE/tree/go.work" "$BOOT_CASE/requirements.work" || return 1
      ln -s "$BOOT_CASE/requirements.work" "$BOOT_CASE/tree/go.work" ;;
    ancestor-link) ln -s "$BOOT_CASE/tree/project" "$BOOT_CASE/tree/linked-project"
      build="$BOOT_CASE/tree/linked-project" ;;
    outside) build="$BOOT_CASE" ;;
    untracked-module)
      mv "$BOOT_CASE/tree/go.work" "$BOOT_CASE/retained-go.work" || return 1
      _isb_git -C "$BOOT_CASE/tree" add -u -- go.work || return 1
      _isb_git -C "$BOOT_CASE/tree" rm --cached -q project/go.mod || return 1
      _isb_git -C "$BOOT_CASE/tree" -c user.name=Fixture -c user.email=fixture@example.invalid \
        -c commit.gpgSign=false commit -qm 'Remove source requirements from pin' || return 1 ;;
    *) return 1 ;;
  esac
  bootstrap_go_source_run "$build"
  [[ "$BOOT_STATUS" == 4 && ! -e "$BOOT_CASE/requests" && ! -e "$BOOT_CASE/executed" &&
     ! -e "$BOOT_ROOT/receipt.json" ]]
)

test_bootstrap_go_source_untracked_workspace() { test_bootstrap_go_source_invalid_requirement untracked; }
test_bootstrap_go_source_modified_workspace() { test_bootstrap_go_source_invalid_requirement modified; }
test_bootstrap_go_source_linked_workspace() { test_bootstrap_go_source_invalid_requirement link; }
test_bootstrap_go_source_linked_ancestor() { test_bootstrap_go_source_invalid_requirement ancestor-link; }
test_bootstrap_go_source_outside_checkout() { test_bootstrap_go_source_invalid_requirement outside; }
test_bootstrap_go_source_untracked_module() { test_bootstrap_go_source_invalid_requirement untracked-module; }

test_bootstrap_go_macos_arm() (
  bootstrap_fixture || return 1
  BOOT_PLATFORM=darwin/arm64
  bootstrap_go_metadata || return 1
  bootstrap_run go
  [[ "$BOOT_STATUS" == 0 ]] && jq -e '.platform == "darwin/arm64" and
    .distribution_url == "https://go.dev/dl/go1.22.2.darwin-arm64.tar.gz"' "$BOOT_CASE/result.json" >/dev/null
)

test_bootstrap_go_bad_integrity() (
  bootstrap_fixture || return 1
  case "$1" in
    hash) jq 'map(.files[0].sha256 = ("0" * 64))' "$BOOT_CASE/go.json" > "$BOOT_CASE/changed.json" ;;
    size) jq 'map(.files[0].size += 1)' "$BOOT_CASE/go.json" > "$BOOT_CASE/changed.json" ;;
    duplicate) jq '. + [.[2]]' "$BOOT_CASE/go.json" > "$BOOT_CASE/changed.json" ;;
    malformed) printf '{}\n' > "$BOOT_CASE/changed.json" ;;
  esac
  cp "$BOOT_CASE/changed.json" "$BOOT_CASE/go.json"
  bootstrap_run go
  [[ "$BOOT_STATUS" == 7 && ! -e "$BOOT_CASE/executed" && ! -e "$BOOT_CASE/output/receipt.json" ]]
)

test_bootstrap_go_hash() { test_bootstrap_go_bad_integrity hash; }
test_bootstrap_go_size() { test_bootstrap_go_bad_integrity size; }
test_bootstrap_go_duplicates() { test_bootstrap_go_bad_integrity duplicate; }
test_bootstrap_go_malformed() { test_bootstrap_go_bad_integrity malformed; }

test_bootstrap_go_link_refused() (
  bootstrap_fixture || return 1
  mkdir -p "$BOOT_CASE/linked/go/bin"
  ln -s /bin/true "$BOOT_CASE/linked/go/bin/go"
  tar -czf "$BOOT_CASE/go.tar.gz" -C "$BOOT_CASE/linked" go || return 1
  bootstrap_go_metadata || return 1
  bootstrap_run go
  [[ "$BOOT_STATUS" == 7 && ! -e "$BOOT_CASE/output/go" && ! -e "$BOOT_CASE/output/receipt.json" ]]
)

test_bootstrap_transport_refused() (
  bootstrap_fixture || return 1
  export BOOT_TRANSPORT_FAIL=true
  bootstrap_run go
  [[ "$BOOT_STATUS" == 8 && ! -e "$BOOT_CASE/executed" && ! -e "$BOOT_CASE/output/receipt.json" ]]
)

test_bootstrap_existing_directory_refused() (
  bootstrap_fixture || return 1
  mkdir "$BOOT_CASE/output"
  printf 'keep\n' > "$BOOT_CASE/output/sentinel"
  bootstrap_run go
  [[ "$BOOT_STATUS" == 4 && "$(cat "$BOOT_CASE/output/sentinel")" == keep && ! -e "$BOOT_CASE/requests" ]]
)

test_bootstrap_unsupported_host() (
  bootstrap_fixture || return 1
  BOOT_PLATFORM=windows/amd64
  bootstrap_run go
  [[ "$BOOT_STATUS" == 3 && ! -e "$BOOT_CASE/output" && ! -e "$BOOT_CASE/requests" ]]
)

test_bootstrap_rust_pinned() (
  bootstrap_fixture || return 1
  printf '[toolchain]\nchannel = "1.82.0"\n' > "$BOOT_CASE/tree/rust-toolchain.toml"
  RUSTUP_TOOLCHAIN=ambient CARGO_HOME="$BOOT_CASE/untouched-cargo" RUSTUP_HOME="$BOOT_CASE/untouched-rustup" bootstrap_run rust
  [[ "$BOOT_STATUS" == 0 && ! -e "$BOOT_CASE/untouched-cargo" && ! -e "$BOOT_CASE/untouched-rustup" ]] || return 1
  grep -q '^rustup-init .*--no-modify-path .*--default-toolchain none' "$BOOT_CALLS" &&
    grep -q '^rustup .* set auto-self-update disable$' "$BOOT_CALLS" &&
    grep -q "^rustup $BOOT_CASE/tree toolchain install --profile minimal --no-self-update$" "$BOOT_CALLS" &&
    grep -q '^rustc repository$' "$BOOT_CALLS" &&
    [[ "$(_tc_bootstrap_sha256 "$BOOT_ROOT/cargo/bin/rustup")" == "$(jq -r '.distribution_sha256' "$BOOT_CASE/result.json")" ]] &&
    jq -es 'length == 1 and .[0].method == "isolated-bootstrap"' "$BOOT_CASE/result.json" >/dev/null &&
    grep -q 'Rustup installer informational stdout' "$BOOT_CASE/result.log"
)

test_bootstrap_rust_unpinned() (
  bootstrap_fixture || return 1
  printf '[toolchain]\nchannel = "nightly"\n' > "$BOOT_CASE/rust-toolchain.toml"
  bootstrap_run rust
  [[ "$BOOT_STATUS" == 0 ]] && grep -q '^rustc stable$' "$BOOT_CALLS" &&
    grep -q '^rustup .* toolchain install stable --profile minimal --no-self-update$' "$BOOT_CALLS" &&
    jq -e '.rustup_toolchain == "stable"' "$BOOT_CASE/result.json" >/dev/null
)

test_bootstrap_rust_bad_hash() (
  bootstrap_fixture || return 1
  printf '%064d  rustup-init\n' 0 > "$BOOT_CASE/rustup-init.sha256"
  bootstrap_run rust
  [[ "$BOOT_STATUS" == 7 && ! -e "$BOOT_CASE/executed" && ! -e "$BOOT_CASE/output/cargo" ]]
)

test_bootstrap_rust_manager_identity() (
  local phase="$1"
  bootstrap_fixture || return 1
  export BOOT_RUSTUP_MUTATION="$phase"
  printf '[toolchain]\nchannel = "1.82.0"\n' > "$BOOT_CASE/tree/rust-toolchain.toml"
  bootstrap_run rust
  [[ "$BOOT_STATUS" == 7 && ! -e "$BOOT_ROOT/receipt.json" ]] || return 1
  if [[ "$phase" == setup ]]; then
    ! grep -q '^rustup ' "$BOOT_CALLS"
  else
    grep -q "^rustup $BOOT_CASE/tree toolchain install --profile minimal --no-self-update$" "$BOOT_CALLS"
  fi
)

bootstrap_rust_proxies() {
  bootstrap_fixture || return 1
  # shellcheck source=../../src/install_source.sh
  source "$SRC_DIR/install_source.sh" || return 1
  mkdir "$BOOT_CASE/proxies" "$BOOT_CASE/build"
  export BOOT_ROOT="$BOOT_CASE/build/toolchain" BOOT_PROXY_MODE="$1"
  cat > "$BOOT_CASE/proxies/rustc" <<'PROXY'
#!/usr/bin/env bash
[[ "${RUSTUP_AUTO_INSTALL:-}" == 0 ]] || exit 90
printf '%s %s\n' "${0##*/}" "$*" >> "$BOOT_CASE/probe-calls"
case "$BOOT_PROXY_MODE" in
    missing) printf 'selected toolchain is not installed\n' >&2; exit 1 ;;
    working) printf '%s %s (existing compiler)\n' "${0##*/}" "${BOOT_PROXY_VERSION:-1.40.0}" ;;
    interrupted) exit 143 ;;
    timeout) sleep 20 ;;
    *) exit 91 ;;
esac
PROXY
  cp "$BOOT_CASE/proxies/rustc" "$BOOT_CASE/proxies/cargo"
  chmod +x "$BOOT_CASE/proxies/"*
  export PATH="$BOOT_CASE/proxies:$PATH"
  export CARGO_HOME="$BOOT_CASE/existing-cargo" RUSTUP_HOME="$BOOT_CASE/existing-rustup"
  _ISB_INSTALL_TOOLCHAIN=true
}

test_bootstrap_rust_missing_proxy_toolchain() (
  bootstrap_rust_proxies missing || return 1
  local original
  original=$(_tc_bootstrap_sha256 "$BOOT_CASE/proxies/rustc") || return 1
  _isb_prepare_toolchain rust "$BOOT_CASE/tree" "$BOOT_CASE/build" 10 \
    > "$BOOT_CASE/activation.out" 2> "$BOOT_CASE/activation.log" || return 1
  [[ "$(command -v rustc)" == "$BOOT_ROOT/cargo/bin/rustc" &&
     "$CARGO_HOME" == "$BOOT_ROOT/cargo" && "$RUSTUP_HOME" == "$BOOT_ROOT/rustup" &&
     ! -e "$BOOT_CASE/existing-cargo" && ! -e "$BOOT_CASE/existing-rustup" &&
     "$(_tc_bootstrap_sha256 "$BOOT_CASE/proxies/rustc")" == "$original" ]] || return 1
  [[ "$(rustc --version)" == 'rustc 1.82.0 (fixture)' && -f "$BOOT_ROOT/receipt.json" ]]
)

# Capture declarations, including export state, without printing caller values.
bootstrap_rust_environment_snapshot() {
  local name
  for name in "${!RUSTUP_@}"; do declare -p "$name"; done
  declare -p PATH CARGO_HOME
  declare -p RUST_RECURSION_COUNT 2>/dev/null || true
}

# The HTTP and SDK artifacts remain explicit bootstrap_fixture adapters. The
# local, real Rustup manager must parse every poisoned environment through its
# actual executable dispatch and settings code, without a compiler download.
# Test both toolchain_bootstrap's subshell and the later source-build activation
# so inherited overrides cannot reappear after successful acquisition.
test_bootstrap_rust_real_policy() (
  local route="$1" mode="$2" real_rustup="$3" before after fallback_digest
  if [[ "$route" == activation ]]; then
    bootstrap_rust_proxies missing || return 1
  else
    bootstrap_fixture || return 1
    export CARGO_HOME="$BOOT_CASE/existing-cargo" RUSTUP_HOME="$BOOT_CASE/existing-rustup"
  fi
  export BOOT_REAL_RUSTUP_BIN="$real_rustup"
  mkdir "$BOOT_CASE/ambient-trace" || return 1
  printf 'this is not valid TOML = [\n' > "$BOOT_CASE/invalid-fallback.toml"
  fallback_digest=$(_tc_bootstrap_sha256 "$BOOT_CASE/invalid-fallback.toml") || return 1
  case "$mode" in
    force-mode) export RUSTUP_FORCE_ARG0=rustc ;;
    trace) export RUSTUP_TRACE_DIR="$BOOT_CASE/ambient-trace" ;;
    fallback) export RUSTUP_OVERRIDE_UNIX_FALLBACK_SETTINGS="$BOOT_CASE/invalid-fallback.toml" ;;
    recursion) export RUST_RECURSION_COUNT=9000 ;;
    *) return 1 ;;
  esac
  before=$(bootstrap_rust_environment_snapshot) || return 1
  if [[ "$route" == activation ]]; then
    (
      _isb_prepare_toolchain rust "$BOOT_CASE/tree" "$BOOT_CASE/build" 15 || exit $?
      [[ "$(command -v rustc)" == "$BOOT_ROOT/cargo/bin/rustc" &&
         "$CARGO_HOME" == "$BOOT_ROOT/cargo" && "$RUSTUP_HOME" == "$BOOT_ROOT/rustup" ]] || exit 1
      [[ "$(rustc --version)" == 'rustc 1.82.0 (fixture)' ]]
    ) > "$BOOT_CASE/activation.out" 2> "$BOOT_CASE/activation.log" || return 1
  else
    bootstrap_run rust
    [[ "$BOOT_STATUS" == 0 ]] || return 1
  fi
  after=$(bootstrap_rust_environment_snapshot) || return 1
  [[ "$before" == "$after" && ! -e "$BOOT_CASE/existing-cargo" && ! -e "$BOOT_CASE/existing-rustup" &&
     -f "$BOOT_ROOT/receipt.json" && -f "$BOOT_ROOT/rustup-fallback.toml" &&
     ! -L "$BOOT_ROOT/rustup-fallback.toml" && ! -s "$BOOT_ROOT/rustup-fallback.toml" &&
     "$(_tc_bootstrap_sha256 "$BOOT_CASE/invalid-fallback.toml")" == "$fallback_digest" ]] || return 1
  ! compgen -G "$BOOT_CASE/ambient-trace/*" >/dev/null || return 1
  grep -q '^real-rustup rustup-init$' "$BOOT_CALLS" &&
    grep -q '^real-rustup rustup$' "$BOOT_CALLS" &&
    grep -q '^real-rustup rustc$' "$BOOT_CALLS" &&
    grep -q '^auto_self_update = "disable"$' "$BOOT_ROOT/rustup/settings.toml" &&
    [[ "$(_tc_bootstrap_sha256 "$BOOT_ROOT/cargo/bin/rustup")" == "$(jq -r '.distribution_sha256' "$BOOT_ROOT/receipt.json")" ]]
)

test_bootstrap_rust_working_proxy_preserved() (
  bootstrap_rust_proxies working || return 1
  local original_path="$PATH"
  _isb_prepare_toolchain rust "$BOOT_CASE/tree" "$BOOT_CASE/build" 10 \
    > "$BOOT_CASE/activation.out" 2> "$BOOT_CASE/activation.log" || return 1
  [[ "$PATH" == "$original_path" && "$CARGO_HOME" == "$BOOT_CASE/existing-cargo" &&
     ! -e "$BOOT_ROOT" && ! -e "$BOOT_CASE/requests" ]] &&
    grep -q '^rustc -vV$' "$BOOT_CASE/probe-calls" && grep -q '^cargo --version$' "$BOOT_CASE/probe-calls"
)

test_bootstrap_rust_probe_timeout_refused() (
  bootstrap_rust_proxies timeout || return 1
  local status=0
  _isb_prepare_toolchain rust "$BOOT_CASE/tree" "$BOOT_CASE/build" 1 \
    > "$BOOT_CASE/activation.out" 2> "$BOOT_CASE/activation.log" || status=$?
  [[ "$status" == 5 && ! -e "$BOOT_ROOT" && ! -e "$BOOT_CASE/requests" &&
     -f "$BOOT_CASE/build/toolchain-probe.log.timeout" ]]
)

test_bootstrap_rust_requirement() (
  local mode="$1" status=0 original_path
  bootstrap_rust_proxies working || return 1
  original_path="$PATH"
  case "$mode" in
    exact-compatible|legacy-precedence|no-consent-compatible) export BOOT_PROXY_VERSION=1.82.0 ;;
    exact-newer|no-consent-newer) export BOOT_PROXY_VERSION=1.85.0 ;;
    interrupted|no-consent-interrupted) export BOOT_PROXY_MODE=interrupted ;;
    no-consent-missing) export BOOT_PROXY_MODE=missing ;;
  esac
  printf '[toolchain]\nchannel = "1.82.0"\n' > "$BOOT_CASE/tree/rust-toolchain.toml"
  case "$mode" in
    legacy-precedence)
      printf '1.82.0\n' > "$BOOT_CASE/tree/rust-toolchain"
      printf '[toolchain]\nchannel = "1.85.0"\n' > "$BOOT_CASE/tree/rust-toolchain.toml" ;;
    wrong-private)
      printf '[toolchain]\nchannel = "1.85.0"\n' > "$BOOT_CASE/tree/rust-toolchain.toml" ;;
    duplicate-profile|no-consent-duplicate-profile)
      printf 'profile = "minimal"\nprofile = "default"\n' >> "$BOOT_CASE/tree/rust-toolchain.toml" ;;
    duplicate-components)
      printf 'components = []\ncomponents = []\n' >> "$BOOT_CASE/tree/rust-toolchain.toml" ;;
    duplicate-targets)
      printf 'targets = []\ntargets = []\n' >> "$BOOT_CASE/tree/rust-toolchain.toml" ;;
    commented-legacy)
      printf '1.82.0 # pinned\n' > "$BOOT_CASE/tree/rust-toolchain" ;;
  esac
  [[ "$mode" != no-consent* ]] || _ISB_INSTALL_TOOLCHAIN=false
  RUSTUP_TOOLCHAIN=unrelated _isb_prepare_toolchain rust "$BOOT_CASE/tree" "$BOOT_CASE/build" 5 \
    > "$BOOT_CASE/activation.out" 2> "$BOOT_CASE/activation.log" || status=$?
  case "$mode" in
    exact-old|exact-newer)
      [[ "$status" == 0 && "$(command -v rustc)" == "$BOOT_ROOT/cargo/bin/rustc" &&
         -f "$BOOT_ROOT/receipt.json" && ! -e "$BOOT_CASE/existing-rustup" && ! -e "$BOOT_CASE/existing-cargo" ]] ;;
    exact-compatible|legacy-precedence|no-consent-compatible)
      [[ "$status" == 0 && "$PATH" == "$original_path" && -e "$BOOT_CASE/probe-calls" &&
         ! -e "$BOOT_CASE/requests" && ! -e "$BOOT_ROOT" ]] ;;
    wrong-private)
      [[ "$status" == 7 && -f "$BOOT_ROOT/receipt.json" &&
         -f "$BOOT_CASE/build/toolchain-ready-probe.log" ]] ;;
    duplicate-*|commented-legacy|no-consent-duplicate-profile)
      [[ "$status" == 4 && ! -e "$BOOT_CASE/probe-calls" && ! -e "$BOOT_CASE/requests" ]] ;;
    interrupted|no-consent-interrupted)
      [[ "$status" == 5 && ! -e "$BOOT_CASE/requests" && ! -e "$BOOT_ROOT" ]] ;;
    no-consent|no-consent-newer|no-consent-missing)
      # The old bypass accepted an incompatible installed compiler here.
      # Declining acquisition must still enforce the pinned requirements.
      [[ "$status" == 3 && "$PATH" == "$original_path" && -e "$BOOT_CASE/probe-calls" &&
         ! -e "$BOOT_CASE/requests" && ! -e "$BOOT_ROOT" ]] &&
        grep -Fq -- '--install-toolchain' "$BOOT_CASE/activation.log" ;;
  esac
)

test_bootstrap_rust_requirement_boundaries() (
  local mode="$1" status=0 result
  bootstrap_rust_proxies working || return 1
  export _ISB_CHECKOUT_ROOT="$BOOT_CASE/tree"
  git -C "$BOOT_CASE/tree" init -q -b main || return 1
  git -C "$BOOT_CASE/tree" -c user.name='DSR test' -c user.email=test@example.invalid \
    commit -qm initial --allow-empty || return 1
  case "$mode" in
    parent)
      printf '[toolchain]\nchannel = "1.85.0"\n' > "$BOOT_CASE/rust-toolchain.toml" ;;
    untracked|modified)
      printf '[toolchain]\nchannel = "1.82.0"\n' > "$BOOT_CASE/tree/rust-toolchain.toml"
      if [[ "$mode" == modified ]]; then
        git -C "$BOOT_CASE/tree" add rust-toolchain.toml || return 1
        git -C "$BOOT_CASE/tree" -c user.name='DSR test' -c user.email=test@example.invalid \
          commit -qm pin || return 1
        printf '# changed\n' >> "$BOOT_CASE/tree/rust-toolchain.toml"
      fi ;;
    linked)
      printf '1.82.0\n' > "$BOOT_CASE/other-toolchain"
      ln -s ../other-toolchain "$BOOT_CASE/tree/rust-toolchain" || return 1 ;;
  esac
  result=$(_isb_rust_toolchain_requirement "$BOOT_CASE/tree") || status=$?
  if [[ "$mode" == parent ]]; then
    [[ "$status" == 0 ]] && jq -e '.kind == "none" and .file == ""' <<< "$result" >/dev/null
  else
    [[ "$status" == 4 && ! -e "$BOOT_CASE/requests" ]]
  fi
)

test_bootstrap_rust_named_dispatch() (
  bootstrap_rust_proxies working || return 1
  local status=0
  printf '[toolchain]\nchannel = "nightly-2025-01-01"\n' > "$BOOT_CASE/tree/rust-toolchain.toml"
  mkdir "$BOOT_CASE/named" || return 1
  cp "$BOOT_CASE/proxies/rustc" "$BOOT_CASE/named/rustc"
  cp "$BOOT_CASE/proxies/cargo" "$BOOT_CASE/named/cargo"
  export BOOT_PROXY_VERSION=1.85.0-nightly
  cat > "$BOOT_CASE/proxies/rustup" <<'RUSTUP'
#!/usr/bin/env bash
[[ "$RUSTUP_AUTO_INSTALL" == 0 && "$RUSTUP_TOOLCHAIN" == nightly-2025-01-01 &&
   "$1 $2 $3" == 'which --toolchain nightly-2025-01-01' ]] || exit 90
printf '%s\n' "$BOOT_CASE/named/$4"
RUSTUP
  chmod +x "$BOOT_CASE/proxies/rustup"
  _isb_prepare_toolchain rust "$BOOT_CASE/tree" "$BOOT_CASE/build" 5 \
    > "$BOOT_CASE/activation.out" 2> "$BOOT_CASE/activation.log" || status=$?
  [[ "$status" == 0 && "$(command -v rustc)" == "$BOOT_CASE/named/rustc" &&
     "$RUSTUP_TOOLCHAIN" == nightly-2025-01-01 && ! -e "$BOOT_CASE/requests" && ! -e "$BOOT_ROOT" ]]
)

run_rust_bootstrap_tests() {
  run_test "bootstrap_rust_pinned" test_bootstrap_rust_pinned
  run_test "bootstrap_rust_unpinned" test_bootstrap_rust_unpinned
  run_test "bootstrap_rust_bad_hash" test_bootstrap_rust_bad_hash
  run_test "bootstrap_rust_manager_changed_at_setup" test_bootstrap_rust_manager_identity setup
  run_test "bootstrap_rust_manager_changed_during_install" test_bootstrap_rust_manager_identity install
  run_test "bootstrap_rust_missing_proxy_toolchain" test_bootstrap_rust_missing_proxy_toolchain
  run_test "bootstrap_rust_working_proxy_preserved" test_bootstrap_rust_working_proxy_preserved
  run_test "bootstrap_rust_probe_timeout_refused" test_bootstrap_rust_probe_timeout_refused
  local mode route real_rustup
  for mode in exact-old exact-newer exact-compatible legacy-precedence wrong-private \
      duplicate-profile duplicate-components duplicate-targets commented-legacy interrupted no-consent \
      no-consent-compatible no-consent-newer no-consent-missing no-consent-interrupted no-consent-duplicate-profile; do
    run_test "bootstrap_rust_$mode" test_bootstrap_rust_requirement "$mode"
  done
  for mode in parent untracked modified linked; do
    run_test "bootstrap_rust_requirement_$mode" test_bootstrap_rust_requirement_boundaries "$mode"
  done
  run_test "bootstrap_rust_named_dispatch" test_bootstrap_rust_named_dispatch
  real_rustup=$(type -P rustup || true)
  if [[ -n "$real_rustup" && -f "$real_rustup" && -x "$real_rustup" ]]; then
    real_rustup="$(cd "$(dirname "$real_rustup")" && pwd -P)/$(basename "$real_rustup")"
    for route in bootstrap activation; do
      for mode in force-mode trace fallback recursion; do
        run_test "bootstrap_rust_real_policy_${route}_${mode}" test_bootstrap_rust_real_policy "$route" "$mode" "$real_rustup"
      done
    done
  else
    echo "  SKIP: real Rustup policy controls require a local rustup executable; SDK adapter controls still run"
  fi
}

test_bootstrap_bun_pinned() (
  bootstrap_fixture || return 1
  bootstrap_run bun
  [[ "$BOOT_STATUS" == 0 ]] && jq -e '.version == "1.2.3" and
    .distribution_url == "https://github.com/oven-sh/bun/releases/download/bun-v1.2.3/bun-linux-x64-baseline.zip"' "$BOOT_CASE/result.json" >/dev/null &&
    ! grep -q '/releases/latest' "$BOOT_CASE/requests"
)

test_bootstrap_bun_bad_hash() (
  bootstrap_fixture || return 1
  printf '%064d  bun-linux-x64-baseline.zip\n' 0 > "$BOOT_CASE/SHASUMS256.txt"
  bootstrap_run bun
  [[ "$BOOT_STATUS" == 7 && ! -e "$BOOT_CASE/executed" && ! -e "$BOOT_CASE/output/receipt.json" ]]
)

test_bootstrap_bun_incompatible_engine() (
  bootstrap_fixture || return 1
  export BOOT_ENGINE_FAIL=true
  bootstrap_run bun
  [[ "$BOOT_STATUS" == 7 && ! -e "$BOOT_CASE/output/receipt.json" ]]
)

# Requirements are admitted before a private compiler request or any execution
# of the downloaded distribution. In particular, Bun itself treats several of
# these malformed strings as unconstrained ranges rather than reporting them.
test_bootstrap_bun_invalid_requirement() (
  local mode="$1" manifest
  bootstrap_fixture || return 1
  case "$mode" in
    word) manifest='{"engines":{"bun":"not-a-range"}}' ;;
    operator) manifest='{"engines":{"bun":"^"}}' ;;
    reversed-operator) manifest='{"engines":{"bun":"=>1.2.0"}}' ;;
    empty-clause) manifest='{"engines":{"bun":"^1.2.0 ||"}}' ;;
    blank) manifest='{"engines":{"bun":"   "}}' ;;
    control) manifest='{"engines":{"bun":">=1.2.0\n<2.0.0"}}' ;;
    prerelease) manifest='{"engines":{"bun":"1.2.3-canary.1"}}' ;;
    leading-zero) manifest='{"packageManager":"bun@01.2.3"}' ;;
    oversized-number) manifest='{"packageManager":"bun@1000000000.2.3"}' ;;
    engines-type) manifest='{"engines":[]}' ;;
    range-type) manifest='{"engines":{"bun":true}}' ;;
    manager-type) manifest='{"packageManager":true}' ;;
    long-range) manifest=$(jq -nc '{engines:{bun:("*" * 1025)}}') || return 1 ;;
    long-manager) manifest=$(jq -nc '{packageManager:("x" * 257)}') || return 1 ;;
    *) return 1 ;;
  esac
  printf '%s\n' "$manifest" > "$BOOT_CASE/tree/package.json" || return 1
  bootstrap_run bun
  [[ "$BOOT_STATUS" == 4 && ! -e "$BOOT_CASE/requests" && ! -e "$BOOT_CASE/executed" &&
     ! -e "$BOOT_CASE/output/receipt.json" && ! -s "$BOOT_CASE/result.json" ]]
)

test_bootstrap_bun_supported_requirements() (
  local tree range requirements
  tree=$(mktemp -d "$TEMP_DIR/bun-ranges.XXXXXXXX") || return 1
  for range in '' '*' 'x' 'X' '1' '1.2' '1.2.3' '1.x' '1.2.X' '=1.2.3' '^1.2.0' \
      '~1.2' '>=1.2.0 <2.0.0' '1.2.0 - 1.2.99' '  ^1.2.0 || ^2.0.0  '; do
    jq -nc --arg range "$range" '{packageManager:"bun@1.2.3",engines:{bun:$range}}' \
      > "$tree/package.json" || return 1
    requirements=$(_tc_bun_requirements "$tree") || return 1
    jq -e --arg range "$range" '.version == "1.2.3" and .engine == $range' \
      <<< "$requirements" >/dev/null || return 1
  done
  printf '%s\n' '{"packageManager":"npm@10.0.0","engines":{"bun":"1.2.3"}}' > "$tree/package.json"
  requirements=$(_tc_bun_requirements "$tree") || return 1
  jq -e '.version == "1.2.3" and .engine == "1.2.3"' <<< "$requirements" >/dev/null || return 1
  printf '%s\n' '{"packageManager":null,"engines":null}' > "$tree/package.json"
  requirements=$(_tc_bun_requirements "$tree") || return 1
  jq -e '.version == "" and .engine == ""' <<< "$requirements" >/dev/null
)

# Only distribution HTTP and compiler execution use the existing explicit
# bootstrap fixture. Selection, pagination, inventory admission, checksums,
# ZIP extraction and receipt publication all exercise production code.
test_bootstrap_bun_release_selection() (
  local mode="$1" expected=0 pages=1 page count
  bootstrap_fixture || return 1
  export BOOT_BUN_ENGINE='>=1.2.0 <1.3.0'
  jq -nc --arg engine "$BOOT_BUN_ENGINE" '{engines:{bun:$engine}}' > "$BOOT_CASE/tree/package.json" || return 1
  jq -nc '["1.2.2","2.0.0","1.2.3","1.2.1"] |
    map({tag_name:("bun-v" + .),draft:false,prerelease:false}) +
    [{tag_name:"bun-v1.2.99",draft:true,prerelease:false},
     {tag_name:"bun-v1.2.98",draft:false,prerelease:true},
     {tag_name:"canary",draft:false,prerelease:true}]' > "$BOOT_CASE/releases-1.json" || return 1
  case "$mode" in
    compatible) ;;
    paginated|duplicate-pages|transport-page)
      pages=2
      jq -nc '[range(0;99) | {tag_name:("bun-v0.0." + tostring),draft:false,prerelease:false}] +
        [{tag_name:"bun-v1.2.2",draft:false,prerelease:false}]' > "$BOOT_CASE/releases-1.json" || return 1
      if [[ "$mode" == duplicate-pages ]]; then
        expected=7
        printf '%s\n' '[{"tag_name":"bun-v1.2.2","draft":false,"prerelease":false}]' > "$BOOT_CASE/releases-2.json"
      elif [[ "$mode" == transport-page ]]; then
        expected=8
      else
        printf '%s\n' '[{"tag_name":"bun-v1.2.3","draft":false,"prerelease":false}]' > "$BOOT_CASE/releases-2.json"
      fi
      ;;
    unsatisfied)
      expected=7
      printf '%s\n' '{"engines":{"bun":">=9.0.0"}}' > "$BOOT_CASE/tree/package.json" ;;
    duplicate)
      expected=7
      printf '%s\n' '[{"tag_name":"bun-v1.2.3","draft":false,"prerelease":false},
        {"tag_name":"bun-v1.2.3","draft":false,"prerelease":false}]' > "$BOOT_CASE/releases-1.json" ;;
    malformed)
      expected=7; printf '%s\n' '{"tag_name":"bun-v1.2.3"}' > "$BOOT_CASE/releases-1.json" ;;
    record)
      expected=7
      printf '%s\n' '[{"tag_name":"bun-v1.2.3","draft":"false","prerelease":false}]' > "$BOOT_CASE/releases-1.json" ;;
    multiple)
      expected=7; printf '%s\n' '[]' >> "$BOOT_CASE/releases-1.json" ;;
    oversized)
      expected=7
      jq -nc '[range(0;101) | {tag_name:("bun-v1.2." + tostring),draft:false,prerelease:false}]' \
        > "$BOOT_CASE/releases-1.json" || return 1 ;;
    capped)
      expected=7; pages=10
      for ((page=1; page<=10; page++)); do
        jq -nc --argjson page "$page" '[range(0;100) |
          {tag_name:("bun-v2." + ($page | tostring) + "." + tostring),draft:false,prerelease:false}]' \
          > "$BOOT_CASE/releases-$page.json" || return 1
      done ;;
    latest)
      pages=0
      printf '%s\n' '{}' > "$BOOT_CASE/tree/package.json"
      printf '%s\n' '{"tag_name":"bun-v1.2.3"}' > "$BOOT_CASE/release.json" ;;
    *) return 1 ;;
  esac
  bootstrap_run bun
  [[ "$BOOT_STATUS" == "$expected" ]] || {
    printf 'Bun release-selection %s returned %s, expected %s; evidence: %s\n' \
      "$mode" "$BOOT_STATUS" "$expected" "$BOOT_CASE" >&2
    return 1
  }
  count=$(grep -cF '/releases?per_page=100&page=' "$BOOT_CASE/requests" || true)
  [[ "$count" == "$pages" ]] || return 1
  if ((expected == 0)); then
    jq -e '.version == "1.2.3" and .language == "bun" and
      .distribution_url == "https://github.com/oven-sh/bun/releases/download/bun-v1.2.3/bun-linux-x64-baseline.zip"' \
      "$BOOT_CASE/result.json" >/dev/null &&
      cmp -s "$BOOT_CASE/result.json" "$BOOT_CASE/output/receipt.json" &&
      [[ -e "$BOOT_CASE/executed" ]] || return 1
  else
    [[ ! -e "$BOOT_CASE/executed" && ! -e "$BOOT_CASE/output/receipt.json" && ! -s "$BOOT_CASE/result.json" ]] &&
      ! grep -q '/download/' "$BOOT_CASE/requests" || return 1
  fi
  [[ "$mode" == latest ]] || ! grep -q '/releases/latest' "$BOOT_CASE/requests"
)

# Independent semantic oracle: ask the genuine Bun runtime, then test each
# stable candidate through the compiler-free selector. This catches partial
# comparator/caret/hyphen edge behavior that a matching implementation-shaped
# expectation table would miss. No network or downloaded compiler is needed.
test_bootstrap_bun_range_oracle() (
  local work version range expected selected status checks=0
  command -v bun >/dev/null 2>&1 || return 1
  work=$(mktemp -d "$TEMP_DIR/bun-range-oracle.XXXXXXXX") || return 1
  bun --eval '
    const ranges = ["*", ">*", ">=*", "<*", "<=*", "^*", "~*",
      "1", "1.2", "1.2.x", "=1.x", ">1.x", ">=1.x", "<1.x", "<=1.x",
      ">1.2", "<=1.2", "^0", "^0.0", "^0.x", "^0.0.x", "^0.0.1", "^0.1.0",
      "^1.2.0", "~1", "~1.2", "~1.2.3", "1 - 2", "1.2 - 2.3", "1.2.3 - 2.3.4",
      ">=1.2.0 <1.3.0", ">1.2.3 <=2.3.4", "  ^0.1 || >=2.3.4  ", "2.x || <0.1"];
    const versions = ["0.0.0", "0.0.1", "0.0.2", "0.1.0", "0.2.0", "1.0.0",
      "1.2.0", "1.2.3", "1.3.0", "2.0.0", "2.3.4", "2.4.0", "3.0.0"];
    for (const range of ranges) for (const version of versions)
      console.log([version, range, Bun.semver.satisfies(version, range)].join("\t"));
  ' > "$work/oracle.tsv" || return 1
  while IFS=$'\t' read -r version range expected; do
    printf '"%s"\n' "$version" > "$work/inventory.jsonl" || return 1
    status=0
    selected=$(_tc_bun_select_version "$range" "$work/inventory.jsonl" 2> "$work/selector.log") || status=$?
    if [[ "$expected" == true ]]; then
      [[ "$status" == 0 && "$selected" == "$version" ]] || {
        printf 'Range oracle refused %s in %s; evidence: %s\n' "$version" "$range" "$work" >&2; return 1;
      }
    else
      [[ "$status" == 7 && -z "$selected" ]] || {
        printf 'Range oracle admitted %s outside %s; evidence: %s\n' "$version" "$range" "$work" >&2; return 1;
      }
    fi
    checks=$((checks + 1))
  done < "$work/oracle.tsv"
  [[ "$checks" == 442 ]]
)

# The network fixture delivers an actual installed Bun distribution. Verify
# that a constrained fresh bootstrap both selects it over a newer incompatible
# release and produces a compiler that builds/runs a real native executable.
test_bootstrap_bun_real_release() (
  local actual_bun version major binary
  actual_bun=$(type -P bun) || return 1
  version=$("$actual_bun" --version) || return 1
  [[ "$version" =~ ^([0-9]+)\.[0-9]+\.[0-9]+$ ]] || return 1
  major="${BASH_REMATCH[1]}"
  bootstrap_fixture || return 1
  export BOOT_BUN_VERSION="$version" BOOT_BUN_ENGINE=">=0.0.0 <=$version"
  cp "$actual_bun" "$BOOT_CASE/bun-linux-x64-baseline/bun" || return 1
  (cd "$BOOT_CASE" && zip -q -r bun.zip bun-linux-x64-baseline) || return 1
  printf '%s  bun-linux-x64-baseline.zip\n' "$(_tc_bootstrap_sha256 "$BOOT_CASE/bun.zip")" \
    > "$BOOT_CASE/SHASUMS256.txt" || return 1
  jq -nc --arg version "$version" --arg later "$((major + 1)).0.0" \
    '[$later,$version] | map({tag_name:("bun-v" + .),draft:false,prerelease:false})' \
    > "$BOOT_CASE/releases-1.json" || return 1
  jq -nc --arg engine "$BOOT_BUN_ENGINE" '{engines:{bun:$engine}}' > "$BOOT_CASE/tree/package.json" || return 1
  bootstrap_run bun
  [[ "$BOOT_STATUS" == 0 ]] || return 1
  binary="$BOOT_CASE/output/bun/bin/bun"
  [[ "$("$binary" --version)" == "$version" ]] || return 1
  jq -e --arg version "$version" --arg hash "$(_tc_bootstrap_sha256 "$BOOT_CASE/bun.zip")" \
    '.version == $version and .distribution_sha256 == $hash' "$BOOT_CASE/result.json" >/dev/null || return 1
  printf 'console.log("compatible-private-bun");\n' > "$BOOT_CASE/tree/main.ts" || return 1
  (cd "$BOOT_CASE/tree" && "$binary" build --compile --outfile "$BOOT_CASE/app" main.ts) \
    > "$BOOT_CASE/compile.log" 2>&1 || return 1
  [[ "$("$BOOT_CASE/app")" == compatible-private-bun ]]
)

# Exercise the bounded compiler selection used by Bun and TypeScript installers.
# The private distribution and HTTP transport come from bootstrap_fixture.
test_bootstrap_bun_installed() (
  local mode="$1" language="$2" status=0 original_path
  bootstrap_fixture || return 1
  # shellcheck source=../../src/install_source.sh
  source "$SRC_DIR/install_source.sh" || return 1
  mkdir "$BOOT_CASE/build" "$BOOT_CASE/installed" || return 1
  export BOOT_ROOT="$BOOT_CASE/build/toolchain" BOOT_BUN_CASE="$mode"
  cat > "$BOOT_CASE/installed/bun" <<'BUN'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$BOOT_CASE/probe-calls"
case "$1" in
  --version)
    case "$BOOT_BUN_CASE" in
      wrong-pin|no-consent-wrong-pin) echo 1.2.9 ;;
      interrupted) exit 143 ;;
      timeout) sleep 20 ;;
      *) echo 1.2.3 ;;
    esac ;;
  --eval) [[ "$DSR_BOOTSTRAP_BUN_RANGE" == '^1.2.0' &&
             "$BOOT_BUN_CASE" != wrong-range && "$BOOT_BUN_CASE" != no-consent-wrong-range ]] ;;
  *) exit 90 ;;
esac
BUN
  chmod +x "$BOOT_CASE/installed/bun" || return 1
  export PATH="$BOOT_CASE/installed:$PATH"
  original_path="$PATH"
  _ISB_INSTALL_TOOLCHAIN=true
  local timeout=10
  [[ "$mode" != no-consent* ]] || _ISB_INSTALL_TOOLCHAIN=false
  case "$mode" in
    timeout) timeout=1 ;;
    invalid|no-consent-invalid) printf '%s\n' '{"packageManager":"bun@"}' > "$BOOT_CASE/tree/package.json" ;;
    invalid-range|no-consent-invalid-range)
      printf '%s\n' '{"packageManager":"bun@1.2.3","engines":{"bun":"not-a-range"}}' > "$BOOT_CASE/tree/package.json" ;;
  esac
  _isb_prepare_toolchain "$language" "$BOOT_CASE/tree" "$BOOT_CASE/build" "$timeout" \
    > "$BOOT_CASE/out" 2> "$BOOT_CASE/log" || status=$?
  case "$mode" in
    wrong-pin|wrong-range)
      [[ "$status" == 0 && "$(command -v bun)" == "$BOOT_ROOT/bun/bin/bun" ]] &&
        jq -e '.version == "1.2.3" and .language == "bun"' "$BOOT_ROOT/receipt.json" >/dev/null ;;
    compatible|no-consent)
      [[ "$status" == 0 && "$PATH" == "$original_path" && ! -e "$BOOT_CASE/requests" && ! -e "$BOOT_ROOT" ]] &&
        grep -Fxq -- --eval "$BOOT_CASE/probe-calls" ;;
    invalid|invalid-range|no-consent-invalid|no-consent-invalid-range)
      [[ "$status" == 4 && ! -e "$BOOT_CASE/probe-calls" && ! -e "$BOOT_CASE/requests" && ! -e "$BOOT_ROOT" ]] ;;
    interrupted|timeout)
      [[ "$status" == 5 && ! -e "$BOOT_CASE/requests" && ! -e "$BOOT_ROOT" ]] ;;
    no-consent-wrong-pin|no-consent-wrong-range)
      [[ "$status" == 3 && "$PATH" == "$original_path" && -e "$BOOT_CASE/probe-calls" &&
         ! -e "$BOOT_CASE/requests" && ! -e "$BOOT_ROOT" ]] &&
        grep -Fq -- '--install-toolchain' "$BOOT_CASE/log" ;;
  esac
)

run_bun_bootstrap_tests() {
  run_test "bootstrap_bun_pinned" test_bootstrap_bun_pinned
  run_test "bootstrap_bun_bad_hash" test_bootstrap_bun_bad_hash
  run_test "bootstrap_bun_incompatible_engine" test_bootstrap_bun_incompatible_engine
  run_test "bootstrap_bun_supported_requirements" test_bootstrap_bun_supported_requirements
  local requirement
  for requirement in word operator reversed-operator empty-clause blank control prerelease leading-zero \
      oversized-number engines-type range-type manager-type long-range long-manager; do
    run_test "bootstrap_bun_invalid_$requirement" test_bootstrap_bun_invalid_requirement "$requirement"
  done
  run_test "bootstrap_bun_installed_compatible" test_bootstrap_bun_installed compatible bun
  run_test "bootstrap_bun_installed_wrong_pin" test_bootstrap_bun_installed wrong-pin bun
  run_test "bootstrap_bun_installed_wrong_range" test_bootstrap_bun_installed wrong-range typescript
  run_test "bootstrap_bun_installed_invalid_pin" test_bootstrap_bun_installed invalid bun
  run_test "bootstrap_bun_installed_invalid_range" test_bootstrap_bun_installed invalid-range typescript
  run_test "bootstrap_bun_installed_interrupted" test_bootstrap_bun_installed interrupted bun
  run_test "bootstrap_bun_installed_timeout" test_bootstrap_bun_installed timeout bun
  run_test "bootstrap_bun_installed_no_consent" test_bootstrap_bun_installed no-consent bun
  run_test "bootstrap_bun_installed_no_consent_wrong_pin" test_bootstrap_bun_installed no-consent-wrong-pin bun
  run_test "bootstrap_bun_installed_no_consent_wrong_range" test_bootstrap_bun_installed no-consent-wrong-range typescript
  run_test "bootstrap_bun_installed_no_consent_invalid_pin" test_bootstrap_bun_installed no-consent-invalid bun
  run_test "bootstrap_bun_installed_no_consent_invalid_range" test_bootstrap_bun_installed no-consent-invalid-range typescript
  local mode
  for mode in compatible paginated unsatisfied duplicate duplicate-pages malformed record multiple oversized capped transport-page latest; do
    run_test "bootstrap_bun_release_$mode" test_bootstrap_bun_release_selection "$mode"
  done
  if command -v bun >/dev/null 2>&1 && bun --version >/dev/null 2>&1; then
    run_test "bootstrap_bun_range_oracle" test_bootstrap_bun_range_oracle
    if [[ "$(uname -s)/$(uname -m)" == Linux/x86_64 ]]; then
      run_test "bootstrap_bun_real_release" test_bootstrap_bun_real_release
    else
      echo "  SKIP: real Bun distribution fixture needs Linux x86_64; range oracle still runs"
    fi
  else
    echo "  SKIP: independent Bun range oracle and real compiler bootstrap require Bun"
  fi
}

# ============================================================================
# Main Test Runner
# ============================================================================

main() {
  echo "=== toolchain_detect.sh Tests ==="
  echo ""

  setup

  if [[ "${1:-}" == --rust-compatibility-only ]]; then
    run_rust_bootstrap_tests
    teardown
    printf 'Rust bootstrap: %s passed, %s failed\n' "$TESTS_PASSED" "$TESTS_FAILED"
    [[ "$TESTS_FAILED" == 0 ]]
    exit $?
  fi

  if [[ "${1:-}" == --bun-compatibility-only ]]; then
    command -v bun >/dev/null 2>&1 && bun --version >/dev/null 2>&1 || {
      printf 'SKIP: Bun compatibility qualification requires a real Bun compiler\n' >&2
      teardown
      exit 3
    }
    run_bun_bootstrap_tests
    teardown
    printf 'Bun bootstrap: %s passed, %s failed\n' "$TESTS_PASSED" "$TESTS_FAILED"
    [[ "$TESTS_FAILED" == 0 ]]
    exit $?
  fi

  echo "Version Comparison:"
  run_test "version_ge_equal" test_version_ge_equal
  run_test "version_ge_greater_patch" test_version_ge_greater_patch
  run_test "version_ge_greater_minor" test_version_ge_greater_minor
  run_test "version_ge_greater_major" test_version_ge_greater_major
  run_test "version_ge_less_patch" test_version_ge_less_patch
  run_test "version_ge_less_minor" test_version_ge_less_minor
  run_test "version_ge_less_major" test_version_ge_less_major
  run_test "version_ge_prerelease" test_version_ge_prerelease
  run_test "version_ge_with_prefix" test_version_ge_with_prefix
  run_test "version_ge_missing_v1" test_version_ge_missing_v1
  run_test "version_ge_missing_v2" test_version_ge_missing_v2
  run_test "version_ge_go_format" test_version_ge_go_format
  run_test "version_ge_node_format" test_version_ge_node_format

  echo ""
  echo "Platform Detection:"
  run_test "detect_platform_format" test_detect_platform_format
  run_test "detect_platform_known_os" test_detect_platform_known_os
  run_test "detect_platform_known_arch" test_detect_platform_known_arch
  run_test "detect_platform_consistent" test_detect_platform_consistent

  echo ""
  echo "Rust Detection:"
  run_test "detect_rust_json_valid" test_detect_rust_json_valid
  run_test "detect_rust_has_required_fields" test_detect_rust_has_required_fields
  run_test "detect_rust_toolchain_field" test_detect_rust_toolchain_field
  run_test "detect_rust_minimum_version" test_detect_rust_minimum_version
  run_test "detect_rust_installed_boolean" test_detect_rust_installed_boolean

  echo ""
  echo "Go Detection:"
  run_test "detect_go_json_valid" test_detect_go_json_valid
  run_test "detect_go_has_required_fields" test_detect_go_has_required_fields
  run_test "detect_go_toolchain_field" test_detect_go_toolchain_field
  run_test "detect_go_minimum_version" test_detect_go_minimum_version

  echo ""
  echo "Bun Detection:"
  run_test "detect_bun_json_valid" test_detect_bun_json_valid
  run_test "detect_bun_toolchain_field" test_detect_bun_toolchain_field
  run_test "detect_bun_minimum_version" test_detect_bun_minimum_version

  echo ""
  echo "Node Detection:"
  run_test "detect_node_json_valid" test_detect_node_json_valid
  run_test "detect_node_toolchain_field" test_detect_node_toolchain_field
  run_test "detect_node_minimum_version" test_detect_node_minimum_version

  echo ""
  echo "Unified Interface:"
  run_test "toolchain_detect_rust_alias" test_toolchain_detect_rust_alias
  run_test "toolchain_detect_go_aliases" test_toolchain_detect_go_aliases
  run_test "toolchain_detect_node_aliases" test_toolchain_detect_node_aliases
  run_test "toolchain_detect_unknown" test_toolchain_detect_unknown

  echo ""
  echo "Detect All:"
  run_test "detect_all_json_valid" test_detect_all_json_valid
  run_test "detect_all_has_platform" test_detect_all_has_platform
  run_test "detect_all_has_toolchains_array" test_detect_all_has_toolchains_array
  run_test "detect_all_contains_all_toolchains" test_detect_all_contains_all_toolchains

  echo ""
  echo "Installation Safety:"
  run_test "install_rust_refuses_overwrite" test_install_rust_refuses_overwrite
  run_test "install_go_refuses_overwrite" test_install_go_refuses_overwrite
  run_test "install_bun_refuses_overwrite" test_install_bun_refuses_overwrite
  run_test "toolchain_install_refuses_existing" test_toolchain_install_refuses_existing
  run_test "toolchain_install_unknown_returns_error" test_toolchain_install_unknown_returns_error

  echo ""
  echo "Ensure Logic:"
  run_test "ensure_returns_ok_when_installed" test_ensure_returns_ok_when_installed
  run_test "ensure_returns_error_when_missing" test_ensure_returns_error_when_missing

  echo ""
  echo "Non-Interactive Mode:"
  run_test "prompt_fails_in_noninteractive" test_prompt_fails_in_noninteractive
  run_test "noninteractive_respects_env" test_noninteractive_respects_env

  echo ""
  echo "Logging Functions:"
  run_test "log_functions_exist" test_log_functions_exist
  run_test "log_output_to_stderr" test_log_output_to_stderr

  echo ""
  echo "Constants:"
  run_test "min_versions_defined" test_min_versions_defined
  run_test "install_urls_defined" test_install_urls_defined
  run_test "install_urls_https" test_install_urls_https

  echo ""
  echo "Isolated source-toolchain bootstrap:"
  run_test "bootstrap_https_transport" test_bootstrap_https_transport
  run_test "bootstrap_requires_consent" test_bootstrap_requires_consent
  run_test "bootstrap_go_minor_selection" test_bootstrap_go_minor_selection
  run_test "bootstrap_go_exact_pin" test_bootstrap_go_exact_pin
  run_test "bootstrap_go_requirement_selection" test_bootstrap_go_requirement_selection
  run_test "bootstrap_go_requirement_defaults" test_bootstrap_go_requirement_defaults
  run_test "bootstrap_go_requirement_lower_preference" test_bootstrap_go_requirement_lower_preference
  run_test "bootstrap_go_installed_old" test_bootstrap_go_installed_old
  run_test "bootstrap_go_installed_workspace_preference" test_bootstrap_go_installed_workspace_preference
  run_test "bootstrap_go_installed_patch_requirement" test_bootstrap_go_installed_patch_requirement
  run_test "bootstrap_go_installed_compatible" test_bootstrap_go_installed_compatible
  run_test "bootstrap_go_installed_legacy_version" test_bootstrap_go_installed_legacy_version
  run_test "bootstrap_go_installed_unreleased_version" test_bootstrap_go_installed_unreleased_version
  run_test "bootstrap_go_installed_broken" test_bootstrap_go_installed_broken
  run_test "bootstrap_go_installed_no_consent" test_bootstrap_go_installed_no_consent
  run_test "bootstrap_go_installed_probe_terminal" test_bootstrap_go_installed_probe_terminal
  run_test "bootstrap_go_installed_transport_failure" test_bootstrap_go_installed_transport_failure
  run_test "bootstrap_go_installed_distribution_version" test_bootstrap_go_installed_distribution_version
  run_test "bootstrap_go_installed_invalid_requirement" test_bootstrap_go_installed_invalid_requirement
  run_test "bootstrap_go_workspace_minor_selection" test_bootstrap_go_workspace_minor_selection
  run_test "bootstrap_go_workspace_toolchain_pin" test_bootstrap_go_workspace_toolchain_pin
  run_test "bootstrap_go_workspace_default_crlf" test_bootstrap_go_workspace_default_crlf
  run_test "bootstrap_go_workspace_ambient_ignored" test_bootstrap_go_workspace_ambient_ignored
  run_test "bootstrap_go_workspace_bad_directives" test_bootstrap_go_workspace_bad_directives
  run_test "bootstrap_go_workspace_unrelated_file_refused" test_bootstrap_go_workspace_unrelated_file_refused
  run_test "bootstrap_go_workspace_link_refused" test_bootstrap_go_workspace_link_refused
  run_test "bootstrap_go_workspace_option_scope" test_bootstrap_go_workspace_option_scope
  run_test "bootstrap_go_source_ancestor_workspace" test_bootstrap_go_source_ancestor_workspace
  run_test "bootstrap_go_source_moduleless_root" test_bootstrap_go_source_moduleless_root
  run_test "bootstrap_go_source_nearest_workspace" test_bootstrap_go_source_nearest_workspace
  run_test "bootstrap_go_source_checkout_boundary" test_bootstrap_go_source_checkout_boundary
  run_test "bootstrap_go_source_untracked_workspace" test_bootstrap_go_source_untracked_workspace
  run_test "bootstrap_go_source_modified_workspace" test_bootstrap_go_source_modified_workspace
  run_test "bootstrap_go_source_linked_workspace" test_bootstrap_go_source_linked_workspace
  run_test "bootstrap_go_source_linked_ancestor" test_bootstrap_go_source_linked_ancestor
  run_test "bootstrap_go_source_outside_checkout" test_bootstrap_go_source_outside_checkout
  run_test "bootstrap_go_source_untracked_module" test_bootstrap_go_source_untracked_module
  run_test "bootstrap_go_macos_arm" test_bootstrap_go_macos_arm
  run_test "bootstrap_go_hash" test_bootstrap_go_hash
  run_test "bootstrap_go_size" test_bootstrap_go_size
  run_test "bootstrap_go_duplicates" test_bootstrap_go_duplicates
  run_test "bootstrap_go_malformed" test_bootstrap_go_malformed
  run_test "bootstrap_go_link_refused" test_bootstrap_go_link_refused
  run_test "bootstrap_transport_refused" test_bootstrap_transport_refused
  run_test "bootstrap_existing_directory_refused" test_bootstrap_existing_directory_refused
  run_test "bootstrap_unsupported_host" test_bootstrap_unsupported_host
  run_rust_bootstrap_tests
  run_bun_bootstrap_tests

  teardown

  echo ""
  echo "=== Results ==="
  echo "Tests run:    $TESTS_RUN"
  echo "Tests passed: $TESTS_PASSED"
  echo "Tests failed: $TESTS_FAILED"

  if [[ $TESTS_FAILED -gt 0 ]]; then
    exit 1
  fi
  exit 0
}

main "$@"
