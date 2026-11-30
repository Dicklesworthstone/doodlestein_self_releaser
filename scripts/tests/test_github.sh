#!/usr/bin/env bash
# test_github.sh - Tests for github.sh module
#
# Tests GitHub API adapter: caching, rate limiting, token validation.
# Uses isolated temp directories; skips tests requiring network/auth.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_DIR="$(cd "$SCRIPT_DIR/../../src" && pwd)"
GITHUB_MODULE="${DSR_TEST_GITHUB_MODULE:-$SRC_DIR/github.sh}"

# Source the module under test
# shellcheck source=../../src/logging.sh
source "$SRC_DIR/logging.sh"
# shellcheck source=../../src/github.sh
source "$GITHUB_MODULE"

# Test state
TEMP_DIR=""
TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0
TESTS_SKIPPED=0

# Initialize logging silently
log_init 2>/dev/null || true

# Suppress colors for consistent output
export NO_COLOR=1

# ============================================================================
# Test Infrastructure
# ============================================================================

setup() {
  TEMP_DIR=$(mktemp -d)

  # Set up isolated cache directory
  export GH_CACHE_DIR="$TEMP_DIR/github_cache"
  export DSR_CACHE_DIR="$TEMP_DIR/dsr_cache"
  mkdir -p "$GH_CACHE_DIR"

  # Clear any existing token for isolation
  unset GITHUB_TOKEN 2>/dev/null || true
}

teardown() {
  [[ "${DSR_TEST_KEEP_TEMP:-0}" != 1 ]] || return 0
  if [[ -n "$TEMP_DIR" && -d "$TEMP_DIR" ]]; then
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

run_test() {
  local test_name="$1"
  local test_func="$2"
  shift 2

  TESTS_RUN=$((TESTS_RUN + 1))
  echo -n "  $test_name... "

  setup

  if "$test_func" "$@" 2>/dev/null; then
    echo "OK"
    TESTS_PASSED=$((TESTS_PASSED + 1))
  else
    echo "FAILED"
    TESTS_FAILED=$((TESTS_FAILED + 1))
  fi

  teardown
}

skip_test() {
  local test_name="$1"
  local reason="$2"

  TESTS_RUN=$((TESTS_RUN + 1))
  TESTS_SKIPPED=$((TESTS_SKIPPED + 1))
  echo "  $test_name... SKIP ($reason)"
}

# ============================================================================
# Tests: Cache Key Generation
# ============================================================================

test_cache_key_simple() {
  local key
  key=$(_gh_cache_key "repos/owner/repo") || return 1
  [[ -n "$key" && "$key" == "$(_gh_cache_key "repos/owner/repo")" ]]
}

test_cache_key_with_query() {
  local key
  key=$(_gh_cache_key "repos/owner/repo/releases?per_page=10") || return 1
  [[ "$key" != "$(_gh_cache_key "repos/owner/repo/releases?per_page=100")" ]]
}

test_cache_key_safe_chars() {
  local key
  key=$(_gh_cache_key "repos/test-org/my_repo-name") || return 1
  [[ "$key" =~ ^[A-Za-z0-9_-]+$ && ${#key} -le 240 ]]
}

test_cache_key_special_chars() {
  local key
  key=$(_gh_cache_key "search/code?q=test&sort=stars")
  # Should not contain question marks, ampersands, or equals signs
  [[ "$key" != *"?"* ]] && [[ "$key" != *"&"* ]] && [[ "$key" != *"="* ]]
}

# ============================================================================
# Tests: Cache Operations
# ============================================================================

test_init_cache_creates_dir() {
  rm -rf "$GH_CACHE_DIR"
  gh_init_cache
  [[ -d "$GH_CACHE_DIR" ]]
}

test_set_cache_creates_files() {
  echo '{"test": true}' | _gh_set_cache "test/endpoint" "etag123"
  local key
  key=$(_gh_cache_key "test/endpoint") || return 1
  [[ -f "$GH_CACHE_DIR/$key.json" ]] && \
  [[ -f "$GH_CACHE_DIR/$key.meta" ]]
}

test_set_cache_stores_content() {
  echo '{"data": "value"}' | _gh_set_cache "test/content" ""
  local content
  content=$(_gh_get_cache_raw "test/content") || return 1
  [[ "$content" == '{"data": "value"}' ]]
}

test_set_cache_stores_timestamp() {
  echo '{}' | _gh_set_cache "test/time" ""
  local timestamp key
  key=$(_gh_cache_key "test/time") || return 1
  timestamp=$(head -1 "$GH_CACHE_DIR/$key.meta")
  # Should be a reasonable epoch timestamp
  [[ "$timestamp" =~ ^[0-9]+$ ]] && [[ "$timestamp" -gt 1700000000 ]]
}

test_set_cache_stores_etag() {
  echo '{}' | _gh_set_cache "test/etag" "W/\"abc123\""
  local etag
  etag=$(_gh_get_etag "test/etag") || return 1
  [[ "$etag" == 'W/"abc123"' ]]
}

test_get_cache_returns_content() {
  echo '{"cached": true}' | _gh_set_cache "test/get" ""
  local result
  result=$(_gh_get_cache "test/get")
  [[ "$result" == '{"cached": true}' ]]
}

test_get_cache_missing_returns_error() {
  ! _gh_get_cache "nonexistent/endpoint"
}

test_get_cache_expired_returns_error() {
  # Create cache with old timestamp
  local key
  key=$(_gh_cache_key "test/expired") || return 1
  mkdir -p "$GH_CACHE_DIR"
  echo '{"old": true}' > "$GH_CACHE_DIR/$key.json"
  echo "1000000000" > "$GH_CACHE_DIR/$key.meta"  # Very old
  echo "" >> "$GH_CACHE_DIR/$key.meta"
  ! _gh_get_cache "test/expired"
}

test_get_cache_ttl_respected() {
  export GH_CACHE_TTL=5
  echo '{"fresh": true}' | _gh_set_cache "test/ttl" ""
  # Should be fresh immediately
  local result
  result=$(_gh_get_cache "test/ttl")
  [[ "$result" == '{"fresh": true}' ]]
}

test_get_etag_returns_stored() {
  echo '{}' | _gh_set_cache "test/etag2" "etag-value-123"
  local etag
  etag=$(_gh_get_etag "test/etag2")
  [[ "$etag" == "etag-value-123" ]]
}

test_get_etag_missing_returns_empty() {
  local etag
  etag=$(_gh_get_etag "nonexistent/etag")
  [[ -z "$etag" ]]
}

# Exercise real cache reads, API cache hits, validators and targeted eviction
# for endpoint pairs that the original punctuation substitution merged.
test_cache_endpoint_isolation() {
  local first="$1" second="$2" response etag
  local original='{"id":41,"body":"first endpoint only"}'
  local other='{"id":82,"body":"second endpoint only"}'
  printf '%s\n' "$original" | _gh_set_cache "$first" 'W/"first"' || return 1
  if _gh_get_cache "$second" >/dev/null || _gh_get_cache_raw "$second" >/dev/null; then
    return 1
  fi
  etag=$(_gh_get_etag "$second")
  [[ -z "$etag" ]] || return 1
  response=$(gh_api "$first") || return 1
  [[ "$response" == "$original" ]] || return 1
  printf '%s\n' "$other" | _gh_set_cache "$second" 'W/"second"' || return 1
  [[ "$(gh_api "$first")" == "$original" && "$(gh_api "$second")" == "$other" &&
     "$(_gh_get_etag "$first")" == 'W/"first"' && "$(_gh_get_etag "$second")" == 'W/"second"' ]] || return 1
  gh_clear_cache "$second" || return 1
  [[ "$(gh_api "$first")" == "$original" && "$(_gh_get_etag "$first")" == 'W/"first"' ]] || return 1
  ! _gh_get_cache "$second" >/dev/null
}

test_cache_long_endpoint() {
  local filter endpoint response
  printf -v filter '%0700d' 1
  endpoint="repos/owner/repo/actions/runs?branch=$filter&status=queued"
  printf '{"workflow_runs":[],"total_count":0}\n' | _gh_set_cache "$endpoint" long-etag || return 1
  response=$(gh_api "$endpoint") || return 1
  [[ "$response" == '{"workflow_runs":[],"total_count":0}' &&
     "$(_gh_get_etag "$endpoint")" == long-etag ]]
}

test_cache_refuses_legacy_alias() {
  printf '{"id":41,"body":"ambiguous legacy response"}\n' > "$GH_CACHE_DIR/repos_owner_app_one_releases_latest.json"
  { date +%s; printf 'legacy-etag\n'; } > "$GH_CACHE_DIR/repos_owner_app_one_releases_latest.meta"
  local endpoint etag
  for endpoint in repos/owner/app.one/releases/latest repos/owner/app_one/releases/latest; do
    if _gh_get_cache "$endpoint" >/dev/null || _gh_get_cache_raw "$endpoint" >/dev/null; then
      return 1
    fi
    etag=$(_gh_get_etag "$endpoint")
    [[ -z "$etag" ]] || return 1
  done
}

test_cache_hash_failure_is_not_an_empty_key() (
  # A failing installed digest tool must not redirect any operation to .json
  # or .meta, and cache eviction must preserve those unrelated files.
  printf '{"unrelated":true}\n' > "$GH_CACHE_DIR/.json"
  printf '1700000000\nunrelated-etag\n' > "$GH_CACHE_DIR/.meta"
  sha256sum() { return 9; }
  local status=0
  _gh_cache_key repos/owner/repo >/dev/null && return 1
  _gh_get_cache repos/owner/repo >/dev/null && return 1
  _gh_get_cache_raw repos/owner/repo >/dev/null && return 1
  _gh_get_etag repos/owner/repo >/dev/null && return 1
  printf '{}\n' | _gh_set_cache repos/owner/repo changed && return 1
  gh_clear_cache repos/owner/repo || status=$?
  [[ "$status" -ne 0 && "$(cat "$GH_CACHE_DIR/.json")" == '{"unrelated":true}' &&
     "$(cat "$GH_CACHE_DIR/.meta")" == $'1700000000\nunrelated-etag' ]]
)

test_cache_hash_fallback() (
  local expected fallback shasum_path status=0
  expected=$(_gh_cache_key 'repos/owner/app.one/releases/tags/v1.2.3?per_page=10') || return 1
  shasum_path=$(type -P shasum) || return 1
  mkdir "$TEMP_DIR/hash-fallback" "$TEMP_DIR/no-hash" || return 1
  ln -s "$shasum_path" "$TEMP_DIR/hash-fallback/shasum" || return 1
  fallback=$(PATH="$TEMP_DIR/hash-fallback" _gh_cache_key \
    'repos/owner/app.one/releases/tags/v1.2.3?per_page=10') || return 1
  [[ "$fallback" == "$expected" ]] || return 1
  PATH="$TEMP_DIR/no-hash" _gh_cache_key repos/owner/app >/dev/null || status=$?
  [[ "$status" -eq 3 ]]
)

run_cache_identity_regressions() {
  run_test cache_isolates_repositories test_cache_endpoint_isolation \
    repos/owner/app.one/releases/latest repos/owner/app_one/releases/latest
  run_test cache_isolates_release_tags test_cache_endpoint_isolation \
    repos/owner/app/releases/tags/v1.2.3 repos/owner/app/releases/tags/v1_2_3
  run_test cache_isolates_query_values test_cache_endpoint_isolation \
    'repos/owner/app/actions/runs?branch=release%2Fnext&status=queued' \
    'repos/owner/app/actions/runs?branch=release_2Fnext&status=queued'
  run_test cache_supports_long_endpoints test_cache_long_endpoint
  run_test cache_refuses_legacy_alias test_cache_refuses_legacy_alias
  run_test cache_hash_failure_is_not_an_empty_key test_cache_hash_failure_is_not_an_empty_key
  run_test cache_hash_fallback test_cache_hash_fallback
}

# ============================================================================
# Tests: Rate Limit Detection
# ============================================================================

test_rate_limit_detected_message() {
  _gh_is_rate_limited '{"message": "API rate limit exceeded"}'
}

test_rate_limit_detected_case_insensitive() {
  _gh_is_rate_limited '{"message": "RATE LIMIT exceeded"}'
}

test_rate_limit_detected_partial() {
  _gh_is_rate_limited '{"error": "You have exceeded the rate limit"}'
}

test_rate_limit_not_detected_normal() {
  ! _gh_is_rate_limited '{"data": "normal response"}'
}

test_rate_limit_not_detected_empty() {
  ! _gh_is_rate_limited ''
}

test_rate_limit_not_detected_unrelated() {
  ! _gh_is_rate_limited '{"message": "Not Found"}'
}

test_rate_limit_errors_are_structured() {
  local response padding
  for response in \
      '{"message":"Forbidden","body":"API rate limit exceeded"}' \
      '{"message":"Resource not accessible: rate limit documentation"}' \
      '{"message":"API rate limit exceededly"}' \
      '{"message":["API rate limit exceeded"]}' \
      '{"error":{"message":"API rate limit exceeded"}}' \
      'not JSON: API rate limit exceeded' \
      $'{"message":"API rate limit exceeded"}\n{}'; do
    ! _gh_is_rate_limited "$response" || return 1
  done
  _gh_is_rate_limited '{"message":"You have exceeded a secondary rate limit. Please wait a few minutes before you try again."}' || return 1
  # Large bodies must not hide a real error behind a pipefail/SIGPIPE result,
  # nor turn unrelated payload text into permission to repeat a mutation.
  printf -v padding '%200000s' ''
  _gh_is_rate_limited "{\"message\":\"API rate limit exceeded\",\"details\":\"$padding\"}" || return 1
  ! _gh_is_rate_limited "{\"message\":\"Forbidden\",\"details\":\"${padding}rate limit\"}"
}

# ============================================================================
# Tests: Token Validation
# ============================================================================

test_check_token_fails_when_unset() {
  unset GITHUB_TOKEN
  gh() { return 1; }
  local status=0
  gh_check_token >/dev/null 2>&1 || status=$?
  unset -f gh
  [[ $status -ne 0 ]]
}

test_check_token_passes_when_set() {
  export GITHUB_TOKEN="test_token_value"
  gh() { return 1; }
  gh_check_token
  local result=$?
  unset -f gh
  unset GITHUB_TOKEN
  [[ $result -eq 0 ]]
}

test_check_token_returns_code_3() {
  unset GITHUB_TOKEN
  gh() { return 1; }
  local result=0
  gh_check_token >/dev/null 2>&1 || result=$?
  unset -f gh
  [[ $result -eq 3 ]]
}

# ============================================================================
# Tests: gh_check (CLI availability)
# ============================================================================

test_gh_check_returns_when_missing() {
  # Save PATH
  local old_path="$PATH"
  # Remove gh from PATH
  # shellcheck disable=SC2123  # Intentional PATH override for testing
  PATH="/nonexistent"
  local result=0
  gh_check 2>/dev/null || result=$?
  PATH="$old_path"
  [[ $result -ne 0 ]]
}

# ============================================================================
# Tests: API Argument Parsing
# ============================================================================

test_api_rejects_empty_endpoint() {
  ! gh_api "" 2>/dev/null
}

test_api_rejects_unknown_option() {
  ! gh_api "test" --invalid-option 2>/dev/null
}

# Observe the real credential resolver, public JSON API, and binary downloader
# at their external CLI/HTTP boundary. All credentials are explicit fixtures;
# no real login, network request, or account setting is inspected or changed.
test_credential_transport_routing() (
  local selected="$1" requested_transport="$2" expected status=0 result before after
  local calls="$TEMP_DIR/credential-calls" destination="$TEMP_DIR/credential-asset"
  local GH_MAX_RETRIES=1 GH_RETRY_DELAY=0
  source "$SRC_DIR/secrets.sh"
  unset DSR_GH_TOKEN GITHUB_TOKEN GH_TOKEN
  export GH_HOST=enterprise.fixture.invalid GH_REPO=enterprise.fixture.invalid/other/repo
  case "$selected" in
    dsr)
      export DSR_GH_TOKEN=fixture-dsr GITHUB_TOKEN=fixture-github GH_TOKEN=fixture-gh
      expected='fixture-dsr' ;;
    github)
      export GITHUB_TOKEN=fixture-github GH_TOKEN=fixture-gh
      expected='fixture-github' ;;
    gh) export GH_TOKEN=fixture-gh; expected='fixture-gh' ;;
    saved) expected='fixture-saved-github' ;;
    none) expected='' ;;
    invalid) export DSR_GH_TOKEN=fixture-invalid GH_TOKEN=fixture-gh; expected='fixture-invalid' ;;
    standalone)
      unset -f secrets_get_gh_token secrets_run_gh
      # shellcheck source=../../src/github.sh
      source "$GITHUB_MODULE"
      export DSR_GH_TOKEN=fixture-dsr
      expected='fixture-dsr' ;;
    *) return 4 ;;
  esac
  before="${DSR_GH_TOKEN-unset}|${GITHUB_TOKEN-unset}|${GH_TOKEN-unset}|$GH_HOST|$GH_REPO"
  : > "$calls"
  gh() {
    local host="${GH_HOST:-github.com}" token="${GH_TOKEN:-${GITHUB_TOKEN:-fixture-saved-github}}" argument previous=''
    for argument in "$@"; do
      [[ "$previous" != --hostname ]] || host="$argument"
      previous="$argument"
    done
    case "$1 ${2:-}" in
      'auth token')
        printf 'TOKEN %s\n' "$host" >> "$calls"
        [[ "$selected" != none ]] || return 1
        if [[ "$host" == github.com ]]; then printf 'fixture-saved-github\n'
        else printf 'fixture-saved-enterprise\n'; fi
        return 0 ;;
      'auth status')
        printf 'STATUS %s %s\n' "$host" "$token" >> "$calls"
        [[ "$selected" != none && "$requested_transport" != curl && "$token" != fixture-invalid ]] ;;
      api\ *)
        printf 'GH %s %s\n' "$host" "$token" >> "$calls"
        if [[ "$2" == */releases/assets/* ]]; then
          [[ " $* " != *' --include '* ]] || printf 'HTTP/2.0 200 OK\r\n\r\n'
          printf 'credential-payload\000\001'
        else printf 'HTTP/2.0 200 OK\r\n\r\n{"authenticated":true}\n'; fi ;;
      *) return 4 ;;
    esac
  }
  curl() {
    local token='' output='' argument previous='' url='' writeout=false
    for argument in "$@"; do
      [[ "$previous" != -o ]] || output="$argument"
      [[ "$previous" != -w ]] || writeout=true
      if [[ "$argument" == 'Authorization: Bearer '* ]]; then token="${argument#Authorization: Bearer }"; fi
      [[ "$argument" != https://* ]] || url="$argument"
      previous="$argument"
    done
    printf 'CURL %s %s\n' "$url" "$token" >> "$calls"
    if [[ "$token" == fixture-invalid ]]; then
      printf 'HTTP/2 401\r\n\r\n{"message":"Bad credentials"}'
    elif [[ -n "$output" ]]; then
      printf 'credential-payload\000\001' > "$output"
      if $writeout; then printf '200'; fi
    else
      printf 'HTTP/2 200\r\n\r\n{"authenticated":true}'
    fi
  }
  result=$(gh_api repos/owner/repo/releases/9 --no-cache) || status=$?
  after="${DSR_GH_TOKEN-unset}|${GITHUB_TOKEN-unset}|${GH_TOKEN-unset}|$GH_HOST|$GH_REPO"
  [[ "$before" == "$after" ]] || return 1
  if [[ "$selected" == none || "$selected" == invalid ]]; then
    if [[ "$selected" == none ]]; then [[ $status -eq 3 ]] || return 1
    else [[ $status -eq 22 ]] || return 1; fi
    ! grep -Eq '^GH |^CURL .*fixture-gh$|^CURL .*fixture-saved-' "$calls" || return 1
    [[ "$selected" != none ]] || ! grep -q '^CURL ' "$calls" || return 1
    return 0
  fi
  [[ $status -eq 0 && "$result" == '{"authenticated":true}' ]] || return 1
  gh_download_release_asset owner/repo 42 "$destination" || return 1
  cmp "$destination" <(printf 'credential-payload\000\001') || return 1
  after="${DSR_GH_TOKEN-unset}|${GITHUB_TOKEN-unset}|${GH_TOKEN-unset}|$GH_HOST|$GH_REPO"
  [[ "$before" == "$after" ]] || return 1
  if [[ "$requested_transport" == gh ]]; then
    [[ $(grep -Fc "GH github.com $expected" "$calls") -eq 2 ]] || return 1
    ! grep -q '^CURL ' "$calls" || return 1
  else
    grep -Fxq "CURL https://api.github.com/repos/owner/repo/releases/9 $expected" "$calls" &&
      grep -Fxq "CURL https://api.github.com/repos/owner/repo/releases/assets/42 $expected" "$calls" || return 1
    ! grep -q '^GH ' "$calls" || return 1
  fi
  ! grep -Eq '^(TOKEN|STATUS) enterprise\.' "$calls" || return 1
  ! grep '^STATUS ' "$calls" | grep -Fv "STATUS github.com $expected" || return 1
)

test_api_rejects_external_endpoints() (
  local endpoint status
  gh() { printf 'unexpected CLI\n' >> "$TEMP_DIR/external-request"; return 1; }
  curl() { printf 'unexpected HTTP\n' >> "$TEMP_DIR/external-request"; return 1; }
  for endpoint in 'https://enterprise.fixture.invalid/api/v3/user' '//enterprise.fixture.invalid/user'; do
    status=0
    gh_api "$endpoint" --no-cache >/dev/null 2>&1 || status=$?
    [[ $status -eq 4 && ! -e "$TEMP_DIR/external-request" ]] || return 1
  done
)

test_exported_credential_helpers() (
  local result
  # shellcheck source=../../src/github.sh
  source "$GITHUB_MODULE"
  export DSR_GH_TOKEN=fixture-dsr GITHUB_TOKEN=fixture-github GH_TOKEN=fixture-gh
  export GH_HOST=enterprise.fixture.invalid
  gh() { printf '%s|%s\n' "$GH_HOST" "$GH_TOKEN"; }
  export -f gh
  result=$(bash -c '_gh_resolve_token') || return 1
  [[ "$result" == fixture-dsr ]] || return 1
  result=$(bash -c 'secrets_run_gh api user --hostname github.com') || return 1
  [[ "$result" == 'github.com|fixture-dsr' && "$GH_HOST" == enterprise.fixture.invalid && "$GH_TOKEN" == fixture-gh ]]
)

run_credential_routing_tests() {
  local selected transport
  for selected in dsr github gh saved standalone; do
    for transport in gh curl; do
      run_test "credential_${selected}_${transport}" test_credential_transport_routing "$selected" "$transport"
    done
  done
  run_test credential_missing test_credential_transport_routing none gh
  run_test credential_invalid_does_not_change_account test_credential_transport_routing invalid gh
  run_test api_rejects_external_endpoints test_api_rejects_external_endpoints
  run_test exported_credential_helpers test_exported_credential_helpers
}

test_api_retains_original_draft_response() (
  local private="$TEMP_DIR/private" result
  local DSR_GH_TOKEN=retention-fixture-token
  local wire_response=$'{\n  "id": 9, "tag_name": "v1.2.3", "name": "v1.2.3",\n  "body": "owned", "draft": true, "prerelease": false, "assets": []\n}\n\n'
  mkdir -m 700 "$private" || return 1
  export TMPDIR="$private"
  export GH_FORCE_TTY=80 NO_COLOR='' CLICOLOR=1 CLICOLOR_FORCE=1 GH_PAGER='fixture-pager'
  gh() {
    [[ "$1 ${2:-}" != 'auth status' ]] || return 0
    [[ " $* " == *' --include '* ]] || return 99
    [[ "${GH_FORCE_TTY-unset}" == unset && "$NO_COLOR" == 1 && "$CLICOLOR" == 0 &&
       "$CLICOLOR_FORCE" == 0 && "$GH_PAGER" == cat ]] || return 98
    printf 'HTTP/2.0 201 Created\r\nContent-Type: application/json\r\n\r\n'
    printf '%s' "$wire_response"
  }
  result=$(gh_create_release owner/app v1.2.3 --body owned --draft --retain-response) || return 1
  [[ "$GH_FORCE_TTY" == 80 && "$NO_COLOR" == '' && "$CLICOLOR" == 1 &&
     "$CLICOLOR_FORCE" == 1 && "$GH_PAGER" == fixture-pager ]] || return 1
  local -a receipts=("$private"/dsr-api-response.????????)
  [[ ${#receipts[@]} -eq 1 && -f "${receipts[0]}" ]] || return 1
  [[ "$(cat "${receipts[0]}")" == "$result" ]] || return 1
  python3 - "${receipts[0]}" "$wire_response" <<'PY'
import os
import stat
import sys
value = os.lstat(sys.argv[1])
assert stat.S_ISREG(value.st_mode) and stat.S_IMODE(value.st_mode) == 0o600
assert value.st_uid == os.geteuid() and value.st_nlink == 1
with open(sys.argv[1], "rb") as response:
    assert response.read() == sys.argv[2].encode()
PY
)

test_api_retention_rejects_unsafe_directories_and_operations() (
  local private="$TEMP_DIR/private" linked="$TEMP_DIR/linked" shared="$TEMP_DIR/shared"
  local DSR_GH_TOKEN=retention-fixture-token
  local data='{"tag_name":"v1.2.3","name":"v1.2.3","body":"owned","draft":true,"prerelease":false}'
  mkdir -m 700 "$private" "$shared" || return 1
  chmod 775 "$shared" || return 1
  ln -s "$private" "$linked" || return 1
  gh() { return 0; }
  _gh_api_with_gh() { printf 'unexpected transport\n' >> "$TEMP_DIR/transport"; return 99; }
  local directory
  for directory in "$linked" "$shared"; do
    if TMPDIR="$directory" gh_api repos/owner/app/releases --post "$data" --retain-response; then return 1; fi
  done
  if TMPDIR="$private" gh_api repos/owner/app/releases --retain-response; then return 1; fi
  if TMPDIR="$private" gh_api repos/owner/app/issues --post "$data" --retain-response; then return 1; fi
  if TMPDIR="$private" gh_create_release owner/app v1.2.3 --retain-response; then return 1; fi
  [[ ! -e "$TEMP_DIR/transport" ]]
)

test_api_retention_rejects_malformed_or_unrelated_responses() (
  local DSR_GH_TOKEN=retention-fixture-token
  local data='{"tag_name":"v1.2.3","name":"v1.2.3","body":"owned","draft":true,"prerelease":false}'
  local wire_response index=0 private
  gh() { return 0; }
  _gh_api_with_gh() { printf '%s\n' "$wire_response"; }
  for wire_response in 'not JSON' '[]' \
      '{"id":9,"tag_name":"wrong","name":"v1.2.3","body":"owned","draft":true,"prerelease":false,"assets":[]}' \
      '{"id":9,"tag_name":"v1.2.3","name":"v1.2.3","body":"owned","draft":true,"prerelease":false,"assets":[{}]}'; do
    index=$((index + 1))
    private="$TEMP_DIR/private-$index"
    mkdir -m 700 "$private" || return 1
    if TMPDIR="$private" gh_api repos/owner/app/releases --post "$data" --retain-response; then return 1; fi
    local -a receipts=("$private"/dsr-api-response.????????)
    [[ ! -e "${receipts[0]}" ]] || return 1
  done
  # Even valid-looking bytes do not establish custody after a failed POST.
  private="$TEMP_DIR/failed-post"
  mkdir -m 700 "$private" || return 1
  wire_response='{"id":9,"tag_name":"v1.2.3","name":"v1.2.3","body":"owned","draft":true,"prerelease":false,"assets":[]}'
  _gh_api_with_gh() { printf '%s\n' "$wire_response"; return 22; }
  local status=0
  TMPDIR="$private" gh_api repos/owner/app/releases --post "$data" --retain-response >/dev/null || status=$?
  local -a receipts=("$private"/dsr-api-response.????????)
  [[ $status -eq 22 && ! -e "${receipts[0]}" ]]
)

# Exercise actual exec boundaries: a Bash function standing in for gh/curl
# would accidentally hide the operating system's per-argument size limit.
# Only HTTP is simulated; serialization, authentication routing, supervision,
# original-response retention and exact metadata comparisons are production.
test_large_release_notes() (
  local transport="$1" entry="$2" response_mode="${3:-valid}" status=0 notes data
  local private="$TEMP_DIR/private" fixture_bin="$TEMP_DIR/bin"
  mkdir -m 700 "$private" "$fixture_bin" || return 1
  export TMPDIR="$private" DSR_LARGE_API_CASE="$TEMP_DIR"
  export DSR_LARGE_API_TRANSPORT="$transport" DSR_LARGE_API_RESPONSE="$response_mode"
  export DSR_GH_TOKEN=large-notes-fixture GITHUB_TOKEN='' GH_TOKEN=''
  local GH_MAX_RETRIES=1 GH_RETRY_DELAY=0 GH_API_TIMEOUT=15
  unset -f gh curl jq
  python3 - "$TEMP_DIR" <<'PY'
import json
from pathlib import Path
import sys
case = Path(sys.argv[1])
notes = '@literal \\ "quoted" $HOME `data`\n' + ('λ' * 70000) + '\r\n\n'
assert len(notes.encode()) > 131072
(case / 'notes').write_bytes(notes.encode())
(case / 'request.json').write_text(json.dumps(dict(tag_name='v1.2.3', name='v1.2.3',
    body=notes, draft=True, prerelease=False, target_commitish='1'.zfill(40)), ensure_ascii=False))
PY
  [[ $? -eq 0 ]] || return 1
  cat > "$TEMP_DIR/api.py" <<'PY'
#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys
case = Path(os.environ['DSR_LARGE_API_CASE'])
transport = Path(sys.argv[0]).name
args = sys.argv[1:]
assert all(len(os.fsencode(arg)) < 131072 for arg in args)
if transport == 'gh' and args[:2] == ['auth', 'status']:
    raise SystemExit(0 if os.environ['DSR_LARGE_API_TRANSPORT'] == 'gh' else 1)
assert transport == os.environ['DSR_LARGE_API_TRANSPORT']
if transport == 'gh':
    assert args[:2] == ['api', 'repos/owner/app/releases']
    assert args[args.index('--input') + 1] == '-'
else:
    assert transport == 'curl' and args[-1] == 'https://api.github.com/repos/owner/app/releases'
    assert args[args.index('--data-binary') + 1] == '@-'
raw = sys.stdin.buffer.read()
(case / 'request.bin').write_bytes(raw)
(case / 'transport-argv.json').write_text(json.dumps(args))
request = json.loads(raw)
assert request == json.loads((case / 'request.json').read_text())
response = dict(request, id=9, assets=[])
if os.environ['DSR_LARGE_API_RESPONSE'] == 'changed-body':
    response['body'] += 'unrelated response'
wire = b' \n' + json.dumps(response, ensure_ascii=False, indent=2).encode() + b'\n\n'
(case / 'wire.json').write_bytes(wire)
if transport == 'gh':
    assert '--include' in args
sys.stdout.buffer.write(b'HTTP/1.1 201 Created\r\nContent-Type: application/json\r\n\r\n')
sys.stdout.buffer.write(wire)
PY
  chmod 755 "$TEMP_DIR/api.py" || return 1
  ln -s ../api.py "$fixture_bin/gh" || return 1
  ln -s ../api.py "$fixture_bin/curl" || return 1
  export PATH="$fixture_bin:$PATH"
  # A sentinel preserves every trailing newline in the Bash input value.
  notes=$(cat "$TEMP_DIR/notes"; printf '.') || return 1
  notes="${notes%.}"
  data=$(cat "$TEMP_DIR/request.json") || return 1
  if [[ "$entry" == builder ]]; then
    gh_create_release owner/app v1.2.3 --body "$notes" --draft --target-commitish "$(printf '%040d' 1)" \
      --retain-response > "$TEMP_DIR/result.json" 2> "$TEMP_DIR/stderr" || status=$?
  else
    gh_api repos/owner/app/releases --post "$data" --retain-response \
      > "$TEMP_DIR/result.json" 2> "$TEMP_DIR/stderr" || status=$?
  fi
  ! grep -q 'Argument list too long' "$TEMP_DIR/stderr" || return 1
  [[ -s "$TEMP_DIR/request.bin" && -s "$TEMP_DIR/wire.json" ]] || return 1
  local -a receipts=("$private"/dsr-api-response.????????)
  if [[ "$response_mode" == changed-body ]]; then
    [[ $status -eq 8 && ! -e "${receipts[0]}" && ! -s "$TEMP_DIR/result.json" ]] &&
      grep -q 'Draft POST did not return a valid original creation response' "$TEMP_DIR/stderr"
    return $?
  fi
  [[ $status -eq 0 && ${#receipts[@]} -eq 1 && -f "${receipts[0]}" ]] || return 1
  cmp "$TEMP_DIR/wire.json" "${receipts[0]}" || return 1
  python3 - "$TEMP_DIR" "${receipts[0]}" <<'PY'
import json
from pathlib import Path
import stat
import sys
case, receipt = map(Path, sys.argv[1:])
expected = (case / 'notes').read_bytes()
assert json.loads((case / 'result.json').read_bytes())['body'].encode() == expected
assert json.loads(receipt.read_bytes())['body'].encode() == expected
assert stat.S_IMODE(receipt.stat().st_mode) == 0o600 and receipt.stat().st_nlink == 1
PY
)

test_release_serializer_failure_never_calls_api() (
  local partial="${1:-false}" status=0
  jq() {
    printf 'Injected release serializer failure\n' >&2
    $partial && printf '{"tag_name":"unrelated"}'
    return 61
  }
  gh_api() { printf 'unexpected mutation\n' > "$TEMP_DIR/api-called"; return 0; }
  gh_create_release owner/app v1.2.3 --body 'reviewed notes' --draft \
    > "$TEMP_DIR/result" 2> "$TEMP_DIR/stderr" || status=$?
  [[ $status -eq 4 && ! -e "$TEMP_DIR/api-called" && ! -s "$TEMP_DIR/result" ]] &&
    grep -q 'Injected release serializer failure' "$TEMP_DIR/stderr"
)

run_release_notes_regressions() {
  local transport entry
  for transport in gh curl; do
    for entry in builder api; do
      run_test "large_notes_${transport}_${entry}" test_large_release_notes "$transport" "$entry"
    done
    run_test "large_notes_${transport}_changed_response" test_large_release_notes "$transport" api changed-body
  done
  run_test release_serializer_failure test_release_serializer_failure_never_calls_api false
  run_test release_serializer_partial_failure test_release_serializer_failure_never_calls_api true
}

test_api_no_cache_omits_stale_etag_on_curl_fallback() {
  local endpoint="repos/owner/repo/releases/123"
  local curl_log="$TEMP_DIR/no-cache-curl.log"
  echo '{"cached":true}' | _gh_set_cache "$endpoint" 'W/"stale-etag"'
  export GITHUB_TOKEN="test-token"

  gh() {
    return 1
  }
  curl() {
    printf '%s\n' "$*" > "$curl_log"
    printf 'HTTP/1.1 200 OK\r\nETag: W/"fresh-etag"\r\n\r\n{"fresh":true}'
  }

  local result status=0 cached
  result=$(gh_api "$endpoint" --no-cache) || status=$?
  cached=$(_gh_get_cache_raw "$endpoint")

  unset -f gh curl
  unset GITHUB_TOKEN

  [[ $status -eq 0 && "$result" == '{"fresh":true}' && "$cached" == '{"cached":true}' ]] &&
    grep -Fq 'Cache-Control: no-cache, no-store, max-age=0' "$curl_log" &&
    grep -Fq 'Pragma: no-cache' "$curl_log" &&
    ! grep -Fq 'If-None-Match' "$curl_log"
}

test_api_no_cache_sends_headers_on_gh_cli() {
  local endpoint="repos/owner/repo/releases/123"
  local gh_log="$TEMP_DIR/no-cache-gh.log"

  gh() {
    if [[ "${1:-}" == "auth" && "${2:-}" == "status" ]]; then
      return 0
    fi
    printf '%s\n' "$*" > "$gh_log"
    printf 'HTTP/2.0 200 OK\r\n\r\n{"fresh":true}\n'
  }

  local result status=0
  result=$(gh_api "$endpoint" --no-cache) || status=$?

  unset -f gh

  [[ $status -eq 0 && "$result" == '{"fresh":true}' ]] &&
    grep -Fq 'Cache-Control: no-cache, no-store, max-age=0' "$gh_log" &&
    grep -Fq 'Pragma: no-cache' "$gh_log"
}

test_api_transport_scenario() (
  local scenario="$1" expected_status="$2" expected_attempts="$3"
  local fixture="$TEMP_DIR/api" endpoint='repos/owner/repo/releases/9'
  local calls="$fixture/calls" attempts="$fixture/attempts" key
  local failure_http='' failure_headers='' failure_body='' expected_sleep=''
  mkdir -p "$fixture/tmp" || return 1
  : > "$calls"; printf '0\n' > "$attempts"
  local TMPDIR="$fixture/tmp" GH_MAX_RETRIES=3 GH_RETRY_DELAY=0 GH_MAX_RETRY_WAIT=300
  local GITHUB_TOKEN='fixture-token'
  unset DSR_GH_TOKEN GH_TOKEN
  gh() { return 1; }
  sleep() { printf 'SLEEP %s\n' "$1" >> "$calls"; }
  case "$scenario" in
    retry-503-rate-text|post-503-rate-text|patch-503-rate-text|delete-503-rate-text)
      failure_http=503
      failure_body='{"message":"Service unavailable","body":"Release adds rate limit recovery"}'
      [[ "$scenario" != retry-503-rate-text ]] || expected_sleep=0 ;;
    post-503-rate-message)
      failure_http=503; failure_body='{"message":"API rate limit exceeded"}' ;;
    post-403-unrelated-rate-text)
      failure_http=403
      failure_body='{"message":"Resource not accessible","body":"API rate limit exceeded"}' ;;
    post-403-unrelated-rate-message)
      failure_http=403; failure_body='{"message":"Resource not accessible: rate limit documentation"}' ;;
    post-403-rate-limit)
      failure_http=403; failure_body='{"message":"API rate limit exceeded"}'; expected_sleep=60 ;;
    post-403-secondary-rate-limit)
      failure_http=403; failure_body='{"message":"You have exceeded a secondary rate limit."}'; expected_sleep=60 ;;
    post-403-retry-after|post-429-retry-after)
      failure_http="${scenario:5:3}"
      failure_headers=$'Retry-After: 7\r\n'; failure_body='{"message":"slow down"}'; expected_sleep=7 ;;
    post-403-rate-reset)
      failure_http=403; failure_body='{"message":"slow down"}'; expected_sleep=7
      failure_headers=$'X-RateLimit-Remaining: 0\r\nX-RateLimit-Reset: 1700000007\r\n'
      date() { if [[ "$*" == +%s ]]; then printf '1700000000\n'; else command date "$@"; fi; } ;;
    post-429-message-free)
      failure_http=429; failure_body='{}'; expected_sleep=60 ;;
    post-429-long-cooldown)
      failure_http=429; failure_headers=$'Retry-After: 3600\r\n'; failure_body='{}' ;;
    post-429-invalid-cooldown)
      failure_http=429; failure_headers=$'Retry-After: invalid\r\n'; failure_body='{}' ;;
  esac
  key=$(_gh_cache_key "$endpoint")
  case "$scenario" in
    conditional-304|uncached-304|corrupt-304|mutation-no-etag)
      printf '{"cached":true}\n' | _gh_set_cache "$endpoint" 'W/"old"'
      printf '0\nW/"old"\n' > "$GH_CACHE_DIR/$key.meta"
      if [[ "$scenario" == corrupt-304 ]]; then printf 'broken-json' > "$GH_CACHE_DIR/$key.json"; fi
      ;;
  esac
  curl() {
    local count
    printf 'CURL %s\n' "$*" >> "$calls"
    read -r count < "$attempts"; count=$((count + 1)); printf '%s\n' "$count" > "$attempts"
    if [[ -n "$failure_http" && "$count" -eq 1 ]]; then
      printf 'HTTP/2 %s\r\n%s\r\n%s' "$failure_http" "$failure_headers" "$failure_body"
      return 0
    fi
    case "$scenario" in
      conditional-304|uncached-304|missing-304|corrupt-304)
        printf 'HTTP/2 304\r\nETag: W/"fresh"\r\n\r\n'; return 0 ;;
      retry-network|post-network)
        if ((count == 1)); then printf 'partial'; return 56; fi ;;
      post-network-rate-text)
        printf 'HTTP/2 429\r\nRetry-After: 7\r\n\r\n{"message":"API rate limit exceeded"}'
        return 56 ;;
      retry-503|post-503)
        if ((count == 1)); then printf 'HTTP/2 503\r\n\r\n{"message":"Unavailable"}'; return 0; fi ;;
      rate-limit)
        if ((count == 1)); then printf 'HTTP/2 429\r\n\r\n{"message":"API rate limit exceeded"}'; return 0; fi ;;
      retry-after)
        if ((count == 1)); then printf 'HTTP/2 429\r\nrEtRy-AfTeR:\t7\r\n\r\n{"message":"slow down"}'; return 0; fi ;;
      long-cooldown)
        printf 'HTTP/2 429\r\nRetry-After: 3600\r\n\r\n{"message":"slow down"}'; return 0 ;;
      invalid-cooldown)
        printf 'HTTP/2 429\r\nRetry-After: invalid\r\n\r\n{}'; return 0 ;;
      exhausted)
        printf 'HTTP/2 503\r\n\r\n{"message":"Unavailable"}'; return 0 ;;
      not-found)
        printf 'HTTP/2 404\r\n\r\n{"message":"Not Found"}'; return 0 ;;
      forbidden)
        printf 'HTTP/2 403\r\n\r\n{"message":"Forbidden"}'; return 0 ;;
      proxy-200)
        printf 'HTTP/1.1 200 Connection established\r\n\r\n' ;;
      interim-200)
        printf 'HTTP/1.1 100 Continue\r\n\r\n' ;;
      proxy-only)
        printf 'HTTP/1.1 200 Connection established\r\n\r\n'; return 0 ;;
      missing-status)
        printf '{"fresh":true}'; return 0 ;;
      invalid-json)
        printf 'HTTP/2 200\r\n\r\nnot-json'; return 0 ;;
      multiple-json)
        printf 'HTTP/2 200\r\n\r\n{}\n{}'; return 0 ;;
      empty-get)
        printf 'HTTP/2 200\r\n\r\n'; return 0 ;;
      delete-204)
        printf 'HTTP/2 204\r\n\r\n'; return 0 ;;
      mutation-no-etag)
        printf 'HTTP/2 201\r\n\r\n{"fresh":true}'; return 0 ;;
    esac
    printf 'HTTP/2 200\r\nETag:W/"fresh"\r\n\r\n{"fresh":true}'
  }
  local -a args=("$endpoint")
  local method=GET
  case "$scenario" in
    uncached-304) args+=(--no-cache) ;;
    post-*|mutation-no-etag) args+=(--post '{}'); method=POST ;;
    patch-*) args+=(--method PATCH --data '{}'); method=PATCH ;;
    delete-*) args+=(--method DELETE); method=DELETE ;;
  esac
  local result status=0 count cached
  result=$(gh_api "${args[@]}" 2> "$fixture/stderr") || status=$?
  read -r count < "$attempts"
  if [[ "$status" != "$expected_status" || "$count" != "$expected_attempts" ]]; then
    printf 'FAIL %s: status=%s requests=%s expected=%s/%s\n' \
      "$scenario" "$status" "$count" "$expected_status" "$expected_attempts"
    cat "$fixture/stderr"
    return 1
  fi
  if [[ "$scenario" == conditional-304 ]]; then
    [[ "$result" == '{"cached":true}' && "$(_gh_get_etag "$endpoint")" == 'W/"fresh"' ]] || return 1
    cached=$(_gh_get_cache "$endpoint") || return 1
    [[ "$cached" == "$result" ]] || return 1
    grep -Fq 'If-None-Match: W/"old"' "$calls" || return 1
  elif [[ "$scenario" == delete-204 ]]; then
    [[ -z "$result" ]] || return 1
  elif ((status == 0)); then
    [[ "$result" == '{"fresh":true}' ]] || return 1
    if [[ "$method" == GET ]]; then
      [[ "$(_gh_get_etag "$endpoint")" == 'W/"fresh"' ]] || return 1
    fi
  elif [[ -n "$failure_body" && "$status" -eq 22 ]]; then
    [[ "$result" == "$failure_body" ]] || return 1
  fi
  if [[ -n "$expected_sleep" ]]; then
    grep -Fxq "SLEEP $expected_sleep" "$calls" || return 1
  elif [[ -n "$failure_http" || "$scenario" == post-network-rate-text ]]; then
    ! grep -q '^SLEEP ' "$calls" || return 1
  fi
  case "$scenario" in
    rate-limit) grep -Fxq 'SLEEP 60' "$calls" || return 1 ;;
    retry-after) grep -Fxq 'SLEEP 7' "$calls" || return 1 ;;
    long-cooldown|invalid-cooldown) ! grep -q '^SLEEP ' "$calls" || return 1 ;;
    mutation-no-etag|uncached-304) ! grep -q 'If-None-Match' "$calls" || return 1 ;;
  esac
  if ((status != 0)) && [[ "$scenario" != *304 ]]; then
    [[ ! -f "$GH_CACHE_DIR/$key.json" ]] || return 1
  fi
  [[ -z "$(find "$fixture/tmp" -mindepth 1 -print -quit)" ]]
)

# gh emits JSON without HTTP status/headers. Exercise its real adapter and
# credential wrapper, replacing only the external CLI. A failed write must
# retain the original status and body, even if that body reports a rate limit.
# Exercise the public adapter through gh's documented --include boundary.
# The fixture deliberately emits only the body when headers were not requested,
# reproducing the lost status/cooldown information in the historical adapter.
test_api_gh_http_scenario() (
  local scenario="$1" expected_status="$2" expected_attempts="$3" expected_wait="${4:-}"
  local endpoint='repos/owner/repo/releases/9' method=POST status=0 count result
  local fixture="$TEMP_DIR/gh-http" code=429 headers=$'Retry-After: 7\r\n'
  local body='{"message":"slow down"}' cli_status=1 expected_body='{"fresh":true}'
  local GH_MAX_RETRIES=3 GH_RETRY_DELAY=0 GH_MAX_RETRY_WAIT=300 DSR_GH_TOKEN=fixture-token
  mkdir -p "$fixture/tmp" || return 1
  local TMPDIR="$fixture/tmp"
  : > "$fixture/calls"
  printf '0\n' > "$fixture/attempts"
  case "$scenario" in
    get-503) method=GET; code=503; headers=''; body='{"message":"Unavailable"}' ;;
    get-429) method=GET ;;
    post-403) code=403 ;;
    post-403-reset) code=403; headers=$'X-RateLimit-Remaining: 0\r\nX-RateLimit-Reset: 1700000011\r\n' ;;
    post-503) code=503; headers=''; body='{"message":"API rate limit exceeded"}' ;;
    post-uncertain) code=201; headers=''; body='{"fresh":true}' ;;
    post-forbidden) code=403; headers=''; body='{"message":"Forbidden"}' ;;
    post-rate-text) code=201; cli_status=0; headers=''; body='{"body":"rate limit improvements"}'; expected_body="$body" ;;
    post-cancel) cli_status=130 ;;
    post-timeout) cli_status=124 ;;
    get-long-wait) method=GET; headers=$'Retry-After: 3600\r\n' ;;
    get-invalid-wait) method=GET; headers=$'Retry-After: invalid\r\n' ;;
    get-missing-header|get-incomplete-header) method=GET; code=200; cli_status=0; body='{"fresh":true}' ;;
    get-etag) method=GET; code=200; cli_status=0; headers=$'ETag: W/"fresh"\r\n'; body='{"fresh":true}' ;;
    get-304)
      method=GET; code=304; cli_status=0; headers=$'ETag: W/"fresh"\r\n'; body=''
      expected_body='{"cached":true}'
      printf '%s\n' "$expected_body" | _gh_set_cache "$endpoint" 'W/"old"' || return 1
      printf '0\nW/"old"\n' > "$GH_CACHE_DIR/$(_gh_cache_key "$endpoint").meta" || return 1 ;;
    post-204) code=204; cli_status=0; headers=''; body=''; expected_body='' ;;
  esac
  date() { if [[ "$*" == +%s ]]; then printf '1700000000\n'; else command date "$@"; fi; }
  sleep() { printf 'WAIT %s\n' "$1" >> "$fixture/calls"; }
  gh() {
    [[ "$1 ${2:-}" != 'auth status' ]] || return 0
    [[ "$1" == api && "$2" == "$endpoint" ]] || return 99
    printf 'REQUEST %s\n' "$*" >> "$fixture/calls"
    local attempt include=false arg
    for arg in "$@"; do [[ "$arg" != --include ]] || include=true; done
    if [[ "$scenario" == get-304 ]]; then
      [[ " $* " == *' If-None-Match: W/"old" '* ]] || return 99
    fi
    read -r attempt < "$fixture/attempts"
    attempt=$((attempt + 1)); printf '%s\n' "$attempt" > "$fixture/attempts"
    if ((attempt == 1)); then
      if $include && [[ "$scenario" != get-missing-header ]]; then
        # gh uses LF after the status line, CRLF for headers and the blank
        # delimiter (cli/cli pkg/cmd/api/api.go processResponse).
        printf 'HTTP/2.0 %s\n%s' "$code" "$headers"
        [[ "$scenario" != get-incomplete-header ]] || return 0
        printf '\r\n'
      fi
      printf '%s' "$body"
      return "$cli_status"
    fi
    $include && printf 'HTTP/2.0 200 OK\nETag: W/"fresh"\r\n\r\n'
    printf '%s' "$expected_body"
  }
  local -a args=("$endpoint")
  [[ "$method" != POST ]] || args+=(--post '{}')
  result=$(gh_api "${args[@]}" 2> "$fixture/stderr") || status=$?
  read -r count < "$fixture/attempts"
  if [[ "$status" != "$expected_status" || "$count" != "$expected_attempts" ]]; then
    printf 'FAIL gh HTTP %s: status=%s requests=%s expected=%s/%s\n' \
      "$scenario" "$status" "$count" "$expected_status" "$expected_attempts"
    cat "$fixture/stderr"
    return 1
  fi
  if [[ -n "$expected_wait" ]]; then
    [[ "$(grep '^WAIT ' "$fixture/calls")" == "WAIT $expected_wait" ]] || return 1
  else
    ! grep -q '^WAIT ' "$fixture/calls" || return 1
  fi
  if ((status == 0)); then
    [[ "$result" == "$expected_body" ]] || return 1
    if [[ "$method" == GET ]]; then
      [[ "$(_gh_get_cache "$endpoint")" == "$expected_body" &&
         "$(_gh_get_etag "$endpoint")" == 'W/"fresh"' ]] || return 1
    fi
  else
    ! _gh_get_cache "$endpoint" >/dev/null || return 1
  fi
  [[ -z "$(find "$fixture/tmp" -mindepth 1 -print -quit)" ]]
)

run_api_gh_http_regressions() {
  local scenario status attempts wait
  while read -r scenario status attempts wait; do
    run_test "api_gh_http_$scenario" test_api_gh_http_scenario "$scenario" "$status" "$attempts" "$wait"
  done <<'GH_HTTP_SCENARIOS'
get-503 0 2 0
get-429 0 2 7
post-429 0 2 7
post-403 0 2 7
post-403-reset 0 2 11
post-503 1 1
post-uncertain 1 1
post-forbidden 1 1
post-rate-text 0 1
post-cancel 130 1
post-timeout 124 1
get-long-wait 8 1
get-invalid-wait 8 1
get-missing-header 8 1
get-incomplete-header 8 1
get-etag 0 1
get-304 0 1
post-204 0 1
GH_HTTP_SCENARIOS
}

test_api_gh_retry_scenario() (
  local scenario="$1" expected_status="$2" expected_attempts="$3"
  local fixture="$TEMP_DIR/gh-api" endpoint='repos/owner/repo/releases/9'
  local failure_body='{"message":"API rate limit exceeded"}' failure_status=1 method=POST
  local result status=0 count
  mkdir -p "$fixture/tmp" || return 1
  printf '0\n' > "$fixture/attempts"
  : > "$fixture/calls"
  local TMPDIR="$fixture/tmp" GH_MAX_RETRIES=3 GH_RETRY_DELAY=0 GH_MAX_RETRY_WAIT=300
  local DSR_GH_TOKEN='fixture-token'
  case "$scenario" in
    get-rate-limit) method=GET ;;
    get-unrelated-rate-text)
      method=GET; failure_body='{"message":"Forbidden","body":"API rate limit exceeded"}' ;;
    post-lost-response)
      failure_body='{"id":9,"body":"Release adds rate limit recovery"}' ;;
    post-cli-interrupted) failure_status=130 ;;
    post-cli-auth) failure_status=4 ;;
  esac
  sleep() { printf 'SLEEP %s\n' "$1" >> "$fixture/calls"; }
  gh() {
    if [[ "$1 ${2:-}" == 'auth status' ]]; then return 0; fi
    [[ "$1" == api && "$2" == "$endpoint" ]] || return 99
    printf 'GH %s\n' "$*" >> "$fixture/calls"
    local attempt
    read -r attempt < "$fixture/attempts"
    attempt=$((attempt + 1)); printf '%s\n' "$attempt" > "$fixture/attempts"
    if ((attempt == 1)); then
      printf '%s\n' "$failure_body"
      return "$failure_status"
    fi
    printf 'HTTP/2.0 200 OK\r\n\r\n{"fresh":true}\n'
  }
  local -a args=("$endpoint")
  [[ "$method" != POST ]] || args+=(--post '{}')
  result=$(gh_api "${args[@]}" 2> "$fixture/stderr") || status=$?
  read -r count < "$fixture/attempts"
  if [[ "$status" != "$expected_status" || "$count" != "$expected_attempts" ]]; then
    printf 'FAIL gh %s: status=%s requests=%s expected=%s/%s\n' \
      "$scenario" "$status" "$count" "$expected_status" "$expected_attempts"
    cat "$fixture/stderr"
    return 1
  fi
  if ((status == 0)); then
    [[ "$result" == '{"fresh":true}' ]] || return 1
    grep -Fxq 'SLEEP 60' "$fixture/calls" || return 1
  else
    [[ "$result" == "$failure_body" ]] || return 1
    ! grep -q '^SLEEP ' "$fixture/calls" || return 1
    ! _gh_get_cache "$endpoint" >/dev/null || return 1
  fi
  [[ -z "$(find "$fixture/tmp" -mindepth 1 -print -quit)" ]]
)

run_api_retry_regressions() {
  run_api_gh_http_regressions
  run_test rate_limit_errors_are_structured test_rate_limit_errors_are_structured
  local scenario status attempts
  while read -r scenario status attempts; do
    run_test "api_$scenario" test_api_transport_scenario "$scenario" "$status" "$attempts"
  done <<'API_RETRY_SCENARIOS'
retry-503-rate-text 0 2
post-503-rate-text 22 1
patch-503-rate-text 22 1
delete-503-rate-text 22 1
post-503-rate-message 22 1
post-403-unrelated-rate-text 22 1
post-403-unrelated-rate-message 22 1
post-403-rate-limit 0 2
post-403-secondary-rate-limit 0 2
post-403-retry-after 0 2
post-403-rate-reset 0 2
post-429-message-free 0 2
post-429-retry-after 0 2
post-429-long-cooldown 8 1
post-429-invalid-cooldown 8 1
post-network-rate-text 56 1
API_RETRY_SCENARIOS
  while read -r scenario status attempts; do
    run_test "api_gh_$scenario" test_api_gh_retry_scenario "$scenario" "$status" "$attempts"
  done <<'API_GH_RETRY_SCENARIOS'
post-rate-limit 1 1
post-lost-response 1 1
post-cli-interrupted 130 1
post-cli-auth 4 1
get-rate-limit 0 2
get-unrelated-rate-text 1 1
API_GH_RETRY_SCENARIOS
}

test_api_rejects_missing_option_values() (
  local flag status
  for flag in --method -X --data -d --post; do
    status=0
    gh_api repos/owner/repo "$flag" >/dev/null 2>&1 || status=$?
    [[ $status -eq 4 ]] || return 1
  done
)

# Exercise real supervised authentication and requests, including the public
# monitoring command. Only the external gh/curl and credential boundary are
# fixtures; original response retention, cache and retry logic remain real.
test_api_enforces_complete_request_deadlines() {
  python3 - "$GITHUB_MODULE" "$SRC_DIR/../dsr" "$TEMP_DIR" <<'PY' 2>&1
import json
import os
from pathlib import Path
import subprocess
import sys
import time

module, cli, root = sys.argv[1], sys.argv[2], Path(sys.argv[3])
driver = r'''
source "$1" || exit $?
export GH_API_TIMEOUT=1 GH_MAX_RETRIES=3 GH_RETRY_DELAY=0
export DSR_GH_TOKEN=fixture-token GITHUB_TOKEN='' GH_TOKEN=''
export DSR_TEST_API_PHASE="$2" DSR_TEST_API_CASE="$3"
export TMPDIR="$3" GH_CACHE_DIR="$3/cache"
mkdir "$GH_CACHE_DIR" || exit 90
stall() {
    printf 'started\n' >> "$DSR_TEST_API_CASE/started"
    command sleep 3
    printf 'escaped\n' >> "$DSR_TEST_API_CASE/escaped"
}
gh() {
    if [[ "${1:-} ${2:-}" == 'auth status' ]]; then
        printf 'auth\n' >> "$DSR_TEST_API_CASE/auth"
        case "$DSR_TEST_API_PHASE" in
            auth|cli-auth) stall; return 0 ;;
            cli-cancel) return 130 ;;
            cli-required) return 4 ;;
            token|curl|preflight-token) return 1 ;;
            *) return 0 ;;
        esac
    fi
    printf 'request\n' >> "$DSR_TEST_API_CASE/requests"
    printf 'HTTP/2.0 201 Created\r\n\r\n'
    printf '{"id":9,"tag_name":"v1.2.3","name":"v1.2.3","body":"owned","draft":true,"prerelease":false,"assets":[]}\n\n'
    [[ "$DSR_TEST_API_PHASE" != gh ]] || stall
}
if [[ "$2" == token || "$2" == preflight-token ]]; then
    secrets_get_gh_token() { stall; printf fixture-token; }
fi
curl() {
    printf 'request\n' >> "$DSR_TEST_API_CASE/requests"
    printf 'HTTP/2 200\r\nETag: fixture\r\n\r\n{"ok":true}\n'
    [[ "$DSR_TEST_API_PHASE" != curl ]] || stall
}
case "$2" in
    cli-*)
        export -f gh stall
        "$5" --json check fixture/project
        ;;
    preflight-auth) DSR_TEST_API_PHASE=auth gh_check ;;
    preflight-token) gh_check_token ;;
    *)
        args=(repos/fixture/project/releases --no-cache)
        if [[ "$4" == POST ]]; then
            args+=(--post '{"tag_name":"v1.2.3","name":"v1.2.3","body":"owned","draft":true,"prerelease":false}' --retain-response)
        elif [[ "$4" != GET ]]; then
            args+=(--method "$4" --data '{}')
        fi
        gh_api "${args[@]}"
        ;;
esac
'''
cases = [(phase, method, 124) for phase in ('auth', 'token', 'gh', 'curl') for method in ('GET', 'POST')]
cases += [('gh', 'PATCH', 124), ('gh', 'DELETE', 124),
          ('preflight-auth', 'GET', 124), ('preflight-token', 'GET', 124),
          ('cli-auth', 'GET', 8), ('cli-cancel', 'GET', 5), ('cli-required', 'GET', 3)]
for phase, method, expected in cases:
    case = root / (phase + '-' + method)
    case.mkdir(mode=0o700)
    env = dict(os.environ, DSR_CONFIG_DIR=str(case / 'config'),
               DSR_STATE_DIR=str(case / 'state'), DSR_CACHE_DIR=str(case / 'cache-root'), NO_COLOR='1')
    started = time.monotonic()
    result = subprocess.run(['bash', '-c', driver, '_', module, phase, str(case), method, cli],
                            env=env, capture_output=True, text=True, timeout=8)
    elapsed = time.monotonic() - started
    (case / 'result.json').write_text(json.dumps({'status': result.returncode, 'elapsed': elapsed}))
    (case / 'stdout').write_text(result.stdout)
    (case / 'stderr').write_text(result.stderr)
    assert result.returncode == expected, (phase, method, result.returncode, result.stderr)
    # The outer eight-second watchdog also covers CLI startup and scheduler
    # delays. The production deadline must supply the exact status and kill
    # the blocked operation before it can continue, even on a busy runner.
    assert not (case / 'escaped').exists(), (phase, method)
    assert not list(case.glob('dsr-api-response.*')), (phase, method, 'retained unknown outcome')
    assert not list(case.glob('dsr-api-metadata.*')), (phase, method, 'leaked transport metadata')
    assert not list((case / 'cache').glob('*.json')), (phase, method, 'cached failed request')
    if phase not in ('cli-cancel', 'cli-required'):
        assert (case / 'started').read_text() == 'started\n', (phase, method, 'repeated attempt')
    if phase in ('gh', 'curl'):
        assert (case / 'requests').read_text() == 'request\n', (phase, method, 'repeated request')
    else:
        assert not (case / 'requests').exists(), (phase, method, 'unexpected credential fallback')
    if phase.startswith('cli-'):
        response = json.loads(result.stdout)
        assert response['status'] == 'error' and response['exit_code'] == expected, response
        assert (case / 'auth').read_text() == 'auth\n', (phase, 'repeated authentication')
print('Complete API deadlines: %d public request/preflight cases passed' % len(cases))
PY
}

test_api_rejects_invalid_deadlines_before_credentials() (
  local value status
  gh() { printf 'unexpected call\n' >> "$TEMP_DIR/auth.calls"; return 0; }
  for value in 0 -1 1s 1.5 1000000 bad; do
    status=0
    GH_API_TIMEOUT="$value" gh_api repos/fixture/project --no-cache >/dev/null 2>&1 || status=$?
    assert_equals 4 "$status" "invalid API deadline $value" || return 1
  done
  [[ ! -e "$TEMP_DIR/auth.calls" ]]
)

# Public exported adapters must carry the complete supervisor, credential,
# cache and metadata dependency graph into an unrelated working directory.
test_exported_api_scenario() (
  local scenario="$1" expected_attempts="$2" status=0 count key
  local endpoint='repos/fixture/project/releases' expected='{"fresh":true}'
  export DSR_TEST_API_EXPORT_CASE="$scenario" DSR_TEST_API_EXPORT_DIR="$TEMP_DIR"
  export DSR_GH_TOKEN=exported-api-fixture GITHUB_TOKEN='' GH_TOKEN=''
  export GH_API_TIMEOUT=5 GH_MAX_RETRIES=3 GH_RETRY_DELAY=0 TMPDIR="$TEMP_DIR"
  : > "$TEMP_DIR/exported.calls"
  if [[ "$scenario" == curl-304 ]]; then
    expected='{"cached":true}'
    key=$(_gh_cache_key "$endpoint")
    printf '%s\n' "$expected" | _gh_set_cache "$endpoint" 'W/"old"'
    printf '0\nW/"old"\n' > "$GH_CACHE_DIR/$key.meta"
  fi
  gh() {
    if [[ "${1:-} ${2:-}" == 'auth status' ]]; then
      [[ "$DSR_TEST_API_EXPORT_CASE" == gh-success || "$DSR_TEST_API_EXPORT_CASE" == retain-post ]]
      return $?
    fi
    printf 'REQUEST\n' >> "$DSR_TEST_API_EXPORT_DIR/exported.calls"
    printf 'HTTP/2.0 200 OK\r\n\r\n'
    if [[ "$DSR_TEST_API_EXPORT_CASE" == retain-post ]]; then
      printf '{\n  "id":9,"tag_name":"v1.2.3","name":"v1.2.3",\n  "body":"owned","draft":true,"prerelease":false,"assets":[]\n}\n\n'
    else
      printf '{"fresh":true}\n'
    fi
  }
  curl() {
    local count
    printf 'REQUEST\n' >> "$DSR_TEST_API_EXPORT_DIR/exported.calls"
    count=$(grep -c '^REQUEST$' "$DSR_TEST_API_EXPORT_DIR/exported.calls")
    if [[ "$DSR_TEST_API_EXPORT_CASE" == curl-304 ]]; then
      [[ "$*" == *'If-None-Match: W/"old"'* ]] || return 91
      printf 'HTTP/2 304\r\nETag: W/"fresh"\r\n\r\n'
    elif [[ "$DSR_TEST_API_EXPORT_CASE" == curl-retry && "$count" == 1 ]]; then
      printf 'HTTP/2 503\r\n\r\n{"message":"unavailable"}'
    else
      printf 'HTTP/2 200\r\nETag: W/"fresh"\r\n\r\n{"fresh":true}'
    fi
  }
  export -f gh curl
  local -a args=("$endpoint")
  if [[ "$scenario" == retain-post ]]; then
    args+=(--post '{"tag_name":"v1.2.3","name":"v1.2.3","body":"owned","draft":true,"prerelease":false}' --retain-response)
  fi
  bash -u -c 'cd "$1" || exit; shift; gh_api "$@"' exported-api "$TEMP_DIR" "${args[@]}" \
    > "$TEMP_DIR/exported.stdout" 2> "$TEMP_DIR/exported.stderr" || status=$?
  assert_equals 0 "$status" "exported API status" || return 1
  count=$(grep -c '^REQUEST$' "$TEMP_DIR/exported.calls") || true
  assert_equals "$expected_attempts" "$count" "exported API attempts" || return 1
  ! grep -Eq 'command not found|unbound variable|No such file or directory' "$TEMP_DIR/exported.stderr" || return 1
  [[ -z "$(find "$TEMP_DIR" -maxdepth 1 -name 'dsr-api-metadata.*' -print -quit)" ]] || return 1
  if [[ "$scenario" == retain-post ]]; then
    local -a originals=("$TEMP_DIR"/dsr-api-response.????????)
    [[ ${#originals[@]} -eq 1 && -f "${originals[0]}" ]] || return 1
    cmp "${originals[0]}" <(printf '{\n  "id":9,"tag_name":"v1.2.3","name":"v1.2.3",\n  "body":"owned","draft":true,"prerelease":false,"assets":[]\n}\n\n')
  else
    assert_equals "$expected" "$(cat "$TEMP_DIR/exported.stdout")" "exported response" || return 1
    assert_equals "$expected" "$(_gh_get_cache "$endpoint")" "exported cached response" || return 1
    if [[ "$scenario" == curl-* ]]; then
      assert_equals 'W/"fresh"' "$(_gh_get_etag "$endpoint")" "exported ETag" || return 1
    fi
    [[ -z "$(find "$TEMP_DIR" -maxdepth 1 -name 'dsr-api-response.*' -print -quit)" ]]
  fi
)

run_exported_api_regressions() {
  run_test api_exported_gh test_exported_api_scenario gh-success 1
  run_test api_exported_curl_304 test_exported_api_scenario curl-304 1
  run_test api_exported_curl_retry test_exported_api_scenario curl-retry 2
  run_test api_exported_original_post test_exported_api_scenario retain-post 1
}

run_api_deadline_regressions() {
  run_test api_complete_request_deadlines test_api_enforces_complete_request_deadlines
  run_test api_rejects_invalid_deadlines_before_credentials test_api_rejects_invalid_deadlines_before_credentials
  run_test api_retains_original_draft_response test_api_retains_original_draft_response
  run_test api_retention_rejects_unsafe_directories_and_operations test_api_retention_rejects_unsafe_directories_and_operations
  run_test api_retention_rejects_malformed_or_unrelated_responses test_api_retention_rejects_malformed_or_unrelated_responses
  run_exported_api_regressions
  run_api_retry_regressions
}

test_download_release_asset_uses_authenticated_gh() {
  local destination="$TEMP_DIR/gh-asset.bin"
  local gh_log="$TEMP_DIR/gh-download.log"

  gh() {
    if [[ "${1:-}" == "auth" && "${2:-}" == "status" ]]; then
      return 0
    fi
    printf '%s\n' "$*" > "$gh_log"
    [[ " $* " != *' --include '* ]] || printf 'HTTP/2.0 200 OK\n\r\n'
    printf 'gh-binary-bytes\001'
  }

  local status=0
  gh_download_release_asset "owner/repo" 42 "$destination" || status=$?
  unset -f gh

  [[ $status -eq 0 && -f "$destination" ]] &&
    [[ "$(cat "$destination")" == $'gh-binary-bytes\001' ]] &&
    grep -Fq 'repos/owner/repo/releases/assets/42' "$gh_log" &&
    grep -Fq 'Accept: application/octet-stream' "$gh_log" &&
    grep -Fq 'Cache-Control: no-cache, no-store, max-age=0' "$gh_log"
}

test_download_release_asset_uses_token_curl_fallback() {
  local destination="$TEMP_DIR/curl-asset.bin"
  local curl_log="$TEMP_DIR/curl-download.log"
  export GITHUB_TOKEN="download-test-token"

  gh() { return 1; }
  curl() {
    local output="" arg writeout=false
    printf '%s\n' "$*" > "$curl_log"
    while [[ $# -gt 0 ]]; do
      arg="$1"
      shift
      if [[ "$arg" == "-o" && $# -gt 0 ]]; then
        output="$1"
        shift
      elif [[ "$arg" == "-w" && $# -gt 0 ]]; then
        writeout=true
        shift
      fi
    done
    [[ -n "$output" ]] || return 4
    printf 'curl-binary-bytes\002' > "$output"
    if $writeout; then printf '200'; fi
  }

  local status=0
  gh_download_release_asset "owner/repo" 43 "$destination" || status=$?
  unset -f gh curl
  unset GITHUB_TOKEN

  [[ $status -eq 0 && -f "$destination" ]] &&
    [[ "$(cat "$destination")" == $'curl-binary-bytes\002' ]] &&
    grep -Fq 'Accept: application/octet-stream' "$curl_log" &&
    grep -Fq 'Authorization: Bearer download-test-token' "$curl_log" &&
    grep -Fq 'https://api.github.com/repos/owner/repo/releases/assets/43' "$curl_log"
}

test_download_release_asset_failure_leaves_no_destination() {
  local destination="$TEMP_DIR/failed-asset.bin"
  local GH_MAX_RETRIES=1
  export GITHUB_TOKEN="download-test-token"

  gh() { return 1; }
  curl() {
    local output="" arg
    while [[ $# -gt 0 ]]; do
      arg="$1"
      shift
      if [[ "$arg" == "-o" && $# -gt 0 ]]; then
        output="$1"
        shift
      fi
    done
    [[ -n "$output" ]] && printf 'partial bytes' > "$output"
    return 22
  }

  local status=0
  gh_download_release_asset "owner/repo" 44 "$destination" || status=$?
  unset -f gh curl
  unset GITHUB_TOKEN

  [[ $status -ne 0 && ! -e "$destination" ]] &&
    [[ -z "$(find "$TEMP_DIR" -maxdepth 1 -name '.dsr-asset-download.*' -print -quit)" ]]
}

test_download_release_asset_retries_with_fresh_staging_bytes() {
  local destination="$TEMP_DIR/retried-asset.bin"
  local attempts_file="$TEMP_DIR/download-attempts"
  local staging_paths_file="$TEMP_DIR/download-staging-paths"
  local GH_MAX_RETRIES=2 GH_RETRY_DELAY=0
  export GITHUB_TOKEN="download-test-token"
  printf '0\n' > "$attempts_file"
  : > "$staging_paths_file"

  gh() { return 1; }
  curl() {
    local output="" arg attempts=0 writeout=false
    while [[ $# -gt 0 ]]; do
      arg="$1"
      shift
      if [[ "$arg" == "-o" && $# -gt 0 ]]; then
        output="$1"
        shift
      elif [[ "$arg" == "-w" && $# -gt 0 ]]; then
        writeout=true
        shift
      fi
    done
    [[ -n "$output" ]] || return 4
    printf '%s\n' "$output" >> "$staging_paths_file"
    read -r attempts < "$attempts_file"
    attempts=$((attempts + 1))
    printf '%s\n' "$attempts" > "$attempts_file"
    if [[ $attempts -eq 1 ]]; then
      printf 'partial first response' > "$output"
      if $writeout; then printf '503'; fi
      return 22
    fi
    printf 'complete second response\003' > "$output"
    if $writeout; then printf '200'; fi
  }

  local status=0
  gh_download_release_asset "owner/repo" 45 "$destination" || status=$?
  unset -f gh curl
  unset GITHUB_TOKEN

  [[ $status -eq 0 && "$(cat "$attempts_file")" -eq 2 ]] &&
    [[ "$(sort -u "$staging_paths_file" | wc -l | tr -d '[:space:]')" -eq 2 ]] &&
    [[ "$(cat "$destination")" == $'complete second response\003' ]] &&
    [[ -z "$(find "$TEMP_DIR" -maxdepth 1 -name '.dsr-asset-download.*' -print -quit)" ]]
}

# ============================================================================
# Tests: Bounded Binary Downloads
# ============================================================================

test_download_transport_scenario() (
  local scenario="$1" expected_status="$2" expected_attempts="$3"
  local destination="$TEMP_DIR/download.bin" calls="$TEMP_DIR/download.calls"
  local paths="$TEMP_DIR/download.paths" status=0 attempts
  local GH_MAX_RETRIES=3 GH_RETRY_DELAY=0 GH_DOWNLOAD_TIMEOUT=5 GH_DOWNLOAD_CONNECT_TIMEOUT=2
  local GH_MAX_RETRY_WAIT=2
  export DSR_GH_TOKEN=download-fixture-token GITHUB_TOKEN='' GH_TOKEN=''
  : > "$calls"
  : > "$paths"
  gh() {
    if [[ "${1:-} ${2:-}" == 'auth status' ]]; then
      printf 'AUTH\n' >> "$calls"
      case "$scenario" in
        auth-cancel) return 130 ;;
        auth-required) return 4 ;;
        cli-*) return 0 ;;
        *) return 1 ;;
      esac
    fi
    printf 'ATTEMPT\n' >> "$calls"
    [[ " $* " != *' --include '* ]] || printf 'HTTP/2.0 200 OK\r\n\r\n'
    printf 'partial\000response'
    case "$scenario" in
      cli-cancel) return 130 ;;
      cli-user-cancel) return 2 ;;
      cli-auth) return 4 ;;
      *) return 1 ;;
    esac
  }
  curl() {
    local output='' headers='' previous='' argument code=200 result=0 count=0 writeout=false
    printf '%s\n' "$*" >> "$TEMP_DIR/download.arguments"
    for argument in "$@"; do
      case "$previous" in
        -o) output="$argument" ;;
        -D) headers="$argument" ;;
        -w) writeout=true ;;
      esac
      previous="$argument"
    done
    [[ -n "$output" ]] || return 4
    printf 'ATTEMPT\n' >> "$calls"
    printf '%s\n' "$output" >> "$paths"
    count=$(grep -c '^ATTEMPT$' "$calls")
    if ((count == 1)); then
      case "$scenario" in
        curl-unauthorized) code=401; result=22 ;;
        curl-forbidden) code=403; result=22 ;;
        curl-not-found) code=404; result=22 ;;
        curl-503|pause-cancel) code=503; result=22 ;;
        curl-network) code=000; result=56 ;;
        curl-partial) code=000; result=18 ;;
        curl-cancel) code=000; result=130 ;;
        curl-write-error) code=200; result=23 ;;
        curl-429|cooldown|invalid-cooldown) code=429; result=22 ;;
        curl-403-rate) code=403; result=22 ;;
        missing-status) code='' ;;
        destination-appeared) mkdir "$destination" || return 4 ;;
      esac
    fi
    # curl's raw status 5 is a retryable proxy DNS error, whereas the shared
    # adapter's status 5 means the caller interrupted its retry wait.
    if [[ "$scenario" == curl-proxy-unavailable ]]; then code=000; result=5; fi
    if [[ -n "$headers" ]]; then
      printf 'HTTP/2 %s\r\n' "$code" > "$headers"
      case "$scenario" in
        curl-429|curl-403-rate) printf 'Retry-After: 0\r\n' >> "$headers" ;;
        cooldown) printf 'Retry-After: 3600\r\n' >> "$headers" ;;
        invalid-cooldown) printf 'Retry-After: tomorrow\r\n' >> "$headers" ;;
      esac
      printf '\r\n' >> "$headers"
    fi
    if ((result == 0)); then printf 'complete\000\377binary\n\n' > "$output"
    else printf 'partial\000response' > "$output"; fi
    if $writeout; then printf '%s' "$code"; fi
    return "$result"
  }
  if [[ "$scenario" == pause-cancel ]]; then
    _gh_retry_pause() { return 5; }
  fi
  gh_download_release_asset owner/repo 48 "$destination" \
    > "$TEMP_DIR/download.stdout" 2> "$TEMP_DIR/download.stderr" || status=$?
  assert_equals "$expected_status" "$status" "download exit status" || return 1
  attempts=$(grep -c '^ATTEMPT$' "$calls") || true
  assert_equals "$expected_attempts" "$attempts" "download attempts" || return 1
  [[ ! -s "$TEMP_DIR/download.stdout" ]] || return 1
  [[ -z "$(find "$TEMP_DIR" -maxdepth 1 -name '.dsr-asset-download.*' -print -quit)" ]] || return 1
  if ((expected_status == 0)); then
    cmp "$destination" <(printf 'complete\000\377binary\n\n') || return 1
  elif [[ "$scenario" == destination-appeared ]]; then
    [[ -d "$destination" && -z "$(find "$destination" -mindepth 1 -print -quit)" ]] || return 1
  else
    [[ ! -e "$destination" && ! -L "$destination" ]] || return 1
  fi
  if [[ "$scenario" == auth-* ]]; then
    assert_equals 1 "$(grep -c '^AUTH$' "$calls")" "authentication attempts" || return 1
  fi
  if [[ -f "$TEMP_DIR/download.arguments" ]]; then
    grep -Fq -- '--connect-timeout 2 --max-time 5' "$TEMP_DIR/download.arguments" || return 1
    assert_equals "$expected_attempts" "$(sort -u "$paths" | wc -l | tr -d '[:space:]')" \
      "fresh private staging for every transfer" || return 1
  fi
)

test_download_publication_race() (
  local collision="$1" destination="$TEMP_DIR/published.bin" python_bin status=0
  local GH_MAX_RETRIES=1 GH_RETRY_DELAY=0
  export DSR_GH_TOKEN=publication-fixture-token
  python_bin=$(type -P python3) || return 1
  mkdir "$TEMP_DIR/other" || return 1
  gh() {
    [[ "${1:-} ${2:-}" != 'auth status' ]] || return 0
    [[ " $* " != *' --include '* ]] || printf 'HTTP/2.0 200 OK\r\n\r\n'
    printf 'downloaded\000payload\377\n'
  }
  python3() {
    if [[ $# -ne 3 || "$1" != - ]]; then
      "$python_bin" "$@"
      return $?
    fi
    printf 'publication\n' > "$TEMP_DIR/publication.calls"
    case "$collision" in
      directory) mkdir "$3" || return 92 ;;
      symlink) ln -s "$TEMP_DIR/other" "$3" || return 92 ;;
      regular) printf 'existing caller bytes\n' > "$3" ;;
      *) return 93 ;;
    esac
    # The real Python interpreter executes production os.link after the race.
    "$python_bin" "$@"
  }
  gh_download_release_asset owner/repo 50 "$destination" \
    > "$TEMP_DIR/publication.stdout" 2> "$TEMP_DIR/publication.stderr" || status=$?
  assert_equals 1 "$status" "atomic publication collision" || return 1
  [[ -s "$TEMP_DIR/publication.calls" && ! -s "$TEMP_DIR/publication.stdout" ]] || return 1
  grep -Fq 'File exists' "$TEMP_DIR/publication.stderr" || return 1
  case "$collision" in
    directory) [[ -d "$destination" && -z "$(find "$destination" -mindepth 1 -print -quit)" ]] || return 1 ;;
    symlink)
      [[ -L "$destination" && "$(readlink "$destination")" == "$TEMP_DIR/other" ]] || return 1
      [[ -z "$(find "$TEMP_DIR/other" -mindepth 1 -print -quit)" ]] || return 1 ;;
    regular) cmp "$destination" <(printf 'existing caller bytes\n') || return 1 ;;
  esac
  [[ -z "$(find "$TEMP_DIR" -maxdepth 1 -name '.dsr-asset-download.*' -print -quit)" ]]
)

test_download_requires_python_before_authentication() (
  local status=0
  command() {
    [[ "${1:-} ${2:-}" != '-v python3' ]] || return 1
    builtin command "$@"
  }
  gh() { printf 'unexpected authentication\n' >> "$TEMP_DIR/auth.calls"; return 0; }
  mktemp() { printf 'unexpected staging\n' >> "$TEMP_DIR/staging.calls"; return 1; }
  gh_download_release_asset owner/repo 51 "$TEMP_DIR/unavailable.bin" \
    > "$TEMP_DIR/unavailable.stdout" 2> "$TEMP_DIR/unavailable.stderr" || status=$?
  assert_equals 3 "$status" "missing publication runtime" || return 1
  grep -Fq 'Python 3 is required' "$TEMP_DIR/unavailable.stderr" || return 1
  [[ ! -e "$TEMP_DIR/auth.calls" && ! -e "$TEMP_DIR/staging.calls" &&
     ! -e "$TEMP_DIR/unavailable.bin" && ! -s "$TEMP_DIR/unavailable.stdout" ]]
)

test_download_supports_relative_hyphen_paths() (
  local destination
  export DSR_GH_TOKEN=relative-path-fixture-token
  cd "$TEMP_DIR" || return 1
  mkdir ./-directory || return 1
  gh() {
    [[ "${1:-} ${2:-}" != 'auth status' ]] || return 0
    [[ " $* " != *' --include '* ]] || printf 'HTTP/2.0 200 OK\r\n\r\n'
    printf 'relative\000payload\377\n\n'
  }
  for destination in relative.bin -leading.bin '-directory/-leading name.bin'; do
    gh_download_release_asset owner/repo 52 "$destination" || return 1
    cmp "./$destination" <(printf 'relative\000payload\377\n\n') || return 1
  done
  [[ -z "$(find . -name '.dsr-asset-download.*' -print -quit)" ]]
)

test_exported_download_scenario() (
  local scenario="$1" expected_status="$2" expected_attempts="$3" status=0 attempts
  local destination="$TEMP_DIR/exported.bin"
  export DSR_TEST_DOWNLOAD_CASE="$scenario" DSR_TEST_DOWNLOAD_DIR="$TEMP_DIR"
  export DSR_GH_TOKEN=exported-download-fixture GITHUB_TOKEN='' GH_TOKEN=''
  export GH_MAX_RETRIES=3 GH_RETRY_DELAY=0 GH_DOWNLOAD_TIMEOUT=5 GH_DOWNLOAD_CONNECT_TIMEOUT=2
  export GH_MAX_RETRY_WAIT=2
  : > "$TEMP_DIR/exported.calls"
  if [[ "$scenario" == invalid-config ]]; then GH_DOWNLOAD_TIMEOUT=0; fi
  gh() {
    if [[ "${1:-} ${2:-}" == 'auth status' ]]; then
      printf 'AUTH\n' >> "$DSR_TEST_DOWNLOAD_DIR/exported.calls"
      case "$DSR_TEST_DOWNLOAD_CASE" in
        gh-success|cli-cancel) return 0 ;;
        cli-auth) return 4 ;;
        *) return 1 ;;
      esac
    fi
    printf 'ATTEMPT\n' >> "$DSR_TEST_DOWNLOAD_DIR/exported.calls"
    [[ " $* " != *' --include '* ]] || printf 'HTTP/2.0 200 OK\r\n\r\n'
    printf 'exported\000payload\377\n\n'
    [[ "$DSR_TEST_DOWNLOAD_CASE" != cli-cancel ]] || return 130
  }
  curl() {
    local output='' headers='' argument previous='' count result=0 code=200
    for argument in "$@"; do
      case "$previous" in
        -o) output="$argument" ;;
        -D) headers="$argument" ;;
      esac
      previous="$argument"
    done
    [[ -n "$output" && -n "$headers" ]] || return 91
    printf 'ATTEMPT\n' >> "$DSR_TEST_DOWNLOAD_DIR/exported.calls"
    count=$(grep -c '^ATTEMPT$' "$DSR_TEST_DOWNLOAD_DIR/exported.calls")
    case "$DSR_TEST_DOWNLOAD_CASE" in
      curl-retry) if ((count == 1)); then code=000; result=56; fi ;;
      curl-auth) code=401; result=22 ;;
      curl-malformed) code='' ;;
      *) return 92 ;;
    esac
    printf 'HTTP/2 %s\r\n\r\n' "$code" > "$headers"
    printf 'exported\000payload\377\n\n' > "$output"
    printf '%s' "$code"
    return "$result"
  }
  export -f gh curl
  bash -u -c 'cd "$1" && gh_download_release_asset owner/repo 53 "$2"' \
    exported-download "$TEMP_DIR" "$destination" \
    > "$TEMP_DIR/exported.stdout" 2> "$TEMP_DIR/exported.stderr" || status=$?
  assert_equals "$expected_status" "$status" "exported download status" || return 1
  attempts=$(grep -c '^ATTEMPT$' "$TEMP_DIR/exported.calls") || true
  assert_equals "$expected_attempts" "$attempts" "exported transfer attempts" || return 1
  [[ ! -s "$TEMP_DIR/exported.stdout" ]] || return 1
  ! grep -Eq 'command not found|unbound variable|No such file or directory' "$TEMP_DIR/exported.stderr" || return 1
  if ((expected_status == 0)); then
    cmp "$destination" <(printf 'exported\000payload\377\n\n') || return 1
  else
    [[ ! -e "$destination" ]] || return 1
  fi
  if [[ "$scenario" == invalid-config ]]; then
    [[ ! -s "$TEMP_DIR/exported.calls" ]] || return 1
  fi
  [[ -z "$(find "$TEMP_DIR" -maxdepth 1 -name '.dsr-asset-download.*' -print -quit)" ]]
)

test_download_rejects_invalid_configuration() (
  local option value status
  gh() { printf 'unexpected authentication\n' >> "$TEMP_DIR/auth.calls"; return 0; }
  while read -r option value; do
    # Dynamic locals configure the sourced adapter; printf -v selects one knob.
    # shellcheck disable=SC2034
    local GH_MAX_RETRIES=3 GH_RETRY_DELAY=0 GH_DOWNLOAD_TIMEOUT=5 GH_DOWNLOAD_CONNECT_TIMEOUT=2
    printf -v "$option" '%s' "$value"
    status=0
    gh_download_release_asset owner/repo 48 "$TEMP_DIR/invalid.bin" >/dev/null 2>&1 || status=$?
    assert_equals 4 "$status" "invalid $option=$value" || return 1
    [[ ! -e "$TEMP_DIR/auth.calls" && ! -e "$TEMP_DIR/invalid.bin" ]] || return 1
  done <<'INVALID_DOWNLOAD_CONFIGURATION'
GH_MAX_RETRIES 0
GH_MAX_RETRIES 11
GH_RETRY_DELAY -1
GH_RETRY_DELAY 10000
GH_DOWNLOAD_TIMEOUT 0
GH_DOWNLOAD_TIMEOUT 1s
GH_DOWNLOAD_TIMEOUT 1000000
GH_DOWNLOAD_CONNECT_TIMEOUT 0
GH_DOWNLOAD_CONNECT_TIMEOUT 1.5
INVALID_DOWNLOAD_CONFIGURATION
)

# ============================================================================
# Tests: Download Deadlines
# ============================================================================

test_download_bounds_authentication_and_transfers() {
  python3 - "$GITHUB_MODULE" "$TEMP_DIR" <<'PY'
import json
import pathlib
import subprocess
import sys
import time

module, root = sys.argv[1], pathlib.Path(sys.argv[2])
script = r'''
source "$1" || exit $?
case_dir="$2" phase="$3"
GH_MAX_RETRIES=3 GH_RETRY_DELAY=0 GH_DOWNLOAD_TIMEOUT=1 GH_DOWNLOAD_CONNECT_TIMEOUT=1
DSR_GH_TOKEN=download-fixture-token
stall() {
  printf 'started\n' >> "$case_dir/started"
  sleep 3
  printf 'escaped\n' >> "$case_dir/escaped"
}
gh() {
  if [[ "${1:-} ${2:-}" == 'auth status' ]]; then
    [[ "$phase" != auth ]] || stall
    [[ "$phase" == auth || "$phase" == gh ]]
  else
    [[ " $* " != *' --include '* ]] || printf 'HTTP/2.0 200 OK\r\n\r\n'
    printf 'partial\000body'
    stall
  fi
}
if [[ "$phase" == token ]]; then
  _gh_resolve_token() { stall; printf 'fixture-token'; }
fi
curl() {
  local output='' argument previous=''
  for argument in "$@"; do
    [[ "$previous" != -o ]] || output="$argument"
    previous="$argument"
  done
  printf 'partial\000body' > "$output"
  [[ "$phase" != curl ]] || stall
  printf '200'
}
gh_download_release_asset owner/repo 49 "$case_dir/destination"
'''
for phase in ('auth', 'gh', 'curl', 'token'):
    case = root / phase
    case.mkdir()
    started = time.monotonic()
    result = subprocess.run(['bash', '-c', script, 'download-deadline', module, str(case), phase],
                            capture_output=True, timeout=8)
    elapsed = time.monotonic() - started
    (case / 'result.json').write_text(json.dumps({'status': result.returncode, 'elapsed': elapsed}))
    (case / 'stdout').write_bytes(result.stdout)
    (case / 'stderr').write_bytes(result.stderr)
    assert result.returncode == 124, (phase, result.returncode, result.stderr)
    assert elapsed < 2.5, (phase, elapsed)
    assert (case / 'started').read_text() == 'started\n', phase
    assert not result.stdout, (phase, result.stdout)
    assert not (case / 'destination').exists(), phase
    assert not (case / 'escaped').exists(), phase
    assert not list(case.glob('.dsr-asset-download.*')), phase
PY
}


# Keep the actual supervisor, bounded stream parser, retry policy and atomic
# publication. Only gh and the retry clock are local protocol fixtures. Header
# output is conditional, so the same cases can compare the unchanged baseline.
test_download_gh_http_scenario() (
  local download_http_case="$1" download_http_expected_status="$2"
  local download_http_expected_attempts="$3" download_http_expected_waits="${4:--}"
  local download_http_root="$TEMP_DIR/http-download" download_http_status=0 download_http_count
  local download_http_destination="$TEMP_DIR/result.bin" download_http_limit
  local GH_MAX_RETRIES=3 GH_RETRY_DELAY=0 GH_MAX_RETRY_WAIT=300
  local GH_DOWNLOAD_TIMEOUT=5 GH_DOWNLOAD_CONNECT_TIMEOUT=2
  export DSR_GH_TOKEN=http-download-fixture GITHUB_TOKEN='' GH_TOKEN=''
  mkdir "$download_http_root" || return 1
  printf '0\n' > "$download_http_root/attempts"
  : > "$download_http_root/waits"
  : > "$download_http_root/auth"
  # NUL, high bytes, escapes, CRLF and trailing newlines must survive exactly.
  # A payload may itself start with a complete-looking HTTP response.
  printf 'HTTP/2 429\r\nRetry-After: 9999\r\n\r\n\000\001\377\033\r\n\n' > "$download_http_root/expected"
  if [[ "$download_http_case" == empty ]]; then : > "$download_http_root/expected"; fi
  download_http_limit=$(wc -c < "$download_http_root/expected") || return 1
  download_http_limit="${download_http_limit//[[:space:]]/}"
  [[ "$download_http_case" != oversized-payload ]] || download_http_limit=3
  if [[ "$download_http_case" == forced-terminal ]]; then
    export GH_FORCE_TTY=120 GH_PAGER=fixture-pager CLICOLOR_FORCE=1
  fi
  sleep() {
    printf '%s\n' "$1" >> "$download_http_root/waits"
    [[ "$download_http_case" != cancelled-wait ]]
  }
  date() {
    if [[ "$*" == '+%s' ]]; then printf '1700000000\n'; else command date "$@"; fi
  }
  gh() {
    if [[ "${1:-} ${2:-}" == 'auth status' ]]; then
      printf 'auth\n' >> "$download_http_root/auth"
      return 0
    fi
    [[ "${1:-}" == api && "${2:-}" == repos/owner/repo/releases/assets/60 ]] || return 91
    local download_http_include=false download_http_argument download_http_request
    local download_http_code=200 download_http_exit=0 download_http_headers=''
    for download_http_argument in "$@"; do
      [[ "$download_http_argument" != --include ]] || download_http_include=true
    done
    read -r download_http_request < "$download_http_root/attempts"
    download_http_request=$((download_http_request + 1))
    printf '%s\n' "$download_http_request" > "$download_http_root/attempts"
    printf '%s\n' "$*" >> "$download_http_root/arguments"
    if [[ "$download_http_case" == forced-terminal ]]; then
      [[ -z "${GH_FORCE_TTY+x}" && "${NO_COLOR:-}" == 1 &&
         "${CLICOLOR:-}" == 0 && "${CLICOLOR_FORCE:-}" == 0 &&
         "${GH_PAGER:-}" == cat ]] || return 92
    fi
    if ((download_http_request == 1)) || [[ "$download_http_case" == exhausted ]]; then
      case "$download_http_case" in
        retry-after|large-error|exhausted|cancelled-wait|cancelled|cancelled-term|deadline-status|auth-status)
          download_http_code=429; download_http_exit=1
          download_http_headers=$'rEtRy-AfTeR: 7\r\n' ;;
        retry-reset)
          download_http_code=403; download_http_exit=1
          download_http_headers=$'X-RateLimit-Remaining: 0\r\nX-RateLimit-Reset: 1700000011\r\n' ;;
        retry-message|forbidden|unrelated-message|oversized-message|forbidden-capacity)
          download_http_code=403; download_http_exit=1 ;;
        unauthorized)
          download_http_code=401; download_http_exit=1
          download_http_headers=$'Retry-After: 7\r\n' ;;
        not-found) download_http_code=404; download_http_exit=1 ;;
        unavailable|request-timeout)
          download_http_code=503; download_http_exit=1
          [[ "$download_http_case" != request-timeout ]] || download_http_code=408 ;;
        transient-with-backoff)
          download_http_code=503; download_http_exit=1
          download_http_headers=$'Retry-After: 3\r\n' ;;
        excessive-wait)
          download_http_code=429; download_http_exit=1
          download_http_headers=$'Retry-After: 3600\r\n' ;;
        invalid-wait)
          download_http_code=429; download_http_exit=1
          download_http_headers=$'Retry-After: tomorrow\r\n' ;;
        error-with-success-exit)
          download_http_code=429
          download_http_headers=$'Retry-After: 7\r\n' ;;
        network-failure) return 1 ;;
        cancelled-empty) return 130 ;;
        partial-transfer) download_http_exit=1 ;;
        cancelled-partial)
          $download_http_include && printf 'HTTP/2.0 429 Too Many Requests\nRetry-After:'
          return 130 ;;
      esac
    fi
    if [[ "$download_http_case" == forbidden-capacity ]]; then
      download_http_headers=$'X-RateLimit-Remaining: 1\r\nX-RateLimit-Reset: 1700000011\r\n'
    fi
    if $download_http_include; then
      case "$download_http_case" in
        missing-header) printf 'raw\000payload\n'; return 0 ;;
        incomplete-header) printf 'HTTP/2.0 200 OK\nContent-Type: application/octet-stream'; return 0 ;;
        invalid-status) printf 'HTTP/2.0 000 Unknown\n\r\n'; return 0 ;;
        interim-only) printf 'HTTP/1.1 100 Continue\r\n\r\n'; return 0 ;;
        proxy-only) printf 'HTTP/1.1 200 Connection established\r\n\r\n'; return 0 ;;
        excessive-header)
          printf 'HTTP/2.0 200 OK\nX-Padding: %65536s\r\n\r\n' ''
          return 0 ;;
        invalid-header) printf 'HTTP/2.0 200 OK\nBad Header: value\r\n\r\n'; return 0 ;;
        lf-headers) printf 'HTTP/2.0 %s OK\nContent-Type: application/octet-stream\n\n' "$download_http_code" ;;
        crlf-headers) printf 'HTTP/1.1 %s OK\r\nContent-Type: application/octet-stream\r\n\r\n' "$download_http_code" ;;
        no-header-fields) printf 'HTTP/2.0 %s OK\n\r\n' "$download_http_code" ;;
        *) printf 'HTTP/2.0 %s Response\n%s\r\n' "$download_http_code" "$download_http_headers" ;;
      esac
    fi
    if [[ "$download_http_code" == 2* ]]; then
      if [[ "$download_http_case" == partial-transfer && "$download_http_request" == 1 ]]; then
        head -c 5 "$download_http_root/expected"
      else
        cat "$download_http_root/expected"
      fi
    else
      # A normal JSON error can be larger than a signature or checksum file.
      case "$download_http_case" in
        retry-message) printf '{"message":"You have exceeded a secondary rate limit."}\n' ;;
        unrelated-message) printf '{"message":"Forbidden","detail":"API rate limit exceeded"}\n' ;;
        oversized-message)
          printf '{"message":"API rate limit exceeded"}'
          printf '%70000s' ''
          printf 'untrusted suffix' ;;
        large-error) printf '{"message":"Unavailable","padding":"%70000s"}\n' '' ;;
        *) printf '{"message":"Unavailable","padding":"%160s"}\n' '' ;;
      esac
    fi
    case "$download_http_case" in
      cancelled) return 130 ;;
      cancelled-term) kill -TERM "$BASHPID"; return 93 ;;
      deadline-status) return 124 ;;
      auth-status) return 4 ;;
    esac
    return "$download_http_exit"
  }
  local -a download_http_args=(owner/repo 60 "$download_http_destination")
  [[ "$download_http_case" == unbounded ]] || download_http_args+=("$download_http_limit")
  gh_download_release_asset "${download_http_args[@]}" > "$download_http_root/stdout" \
    2> "$download_http_root/stderr" || download_http_status=$?
  read -r download_http_count < "$download_http_root/attempts"
  if [[ "$download_http_status" != "$download_http_expected_status" ||
        "$download_http_count" != "$download_http_expected_attempts" ]]; then
    printf 'FAIL download %s: exit=%s attempts=%s expected=%s/%s\n' \
      "$download_http_case" "$download_http_status" "$download_http_count" \
      "$download_http_expected_status" "$download_http_expected_attempts"
    cat "$download_http_root/stderr"
    return 1
  fi
  if [[ "$download_http_expected_waits" == - ]]; then
    [[ ! -s "$download_http_root/waits" ]] || return 1
  else
    cmp "$download_http_root/waits" <(printf '%s\n' "${download_http_expected_waits//,/$'\n'}") || return 1
  fi
  [[ ! -s "$download_http_root/stdout" ]] || return 1
  [[ -z "$(find "$TEMP_DIR" -maxdepth 1 -name '.dsr-asset-download.*' -print -quit)" ]] || return 1
  assert_equals "$download_http_expected_attempts" "$(wc -l < "$download_http_root/auth" | tr -d '[:space:]')" \
    "one credential check per download attempt" || return 1
  if ((download_http_status == 0)); then
    cmp "$download_http_destination" "$download_http_root/expected" || return 1
  else
    [[ ! -e "$download_http_destination" && ! -L "$download_http_destination" ]] || return 1
  fi
  if [[ "$download_http_case" == forced-terminal ]]; then
    [[ "$GH_FORCE_TTY" == 120 && "$GH_PAGER" == fixture-pager && "$CLICOLOR_FORCE" == 1 ]] || return 1
  fi
)

run_download_gh_http_regressions() {
  local scenario status attempts waits
  while read -r scenario status attempts waits; do
    run_test "download_gh_http_$scenario" test_download_gh_http_scenario "$scenario" "$status" "$attempts" "$waits"
  done <<'GH_DOWNLOAD_HTTP_CASES'
exact-binary 0 1 -
unbounded 0 1 -
empty 0 1 -
lf-headers 0 1 -
crlf-headers 0 1 -
no-header-fields 0 1 -
forced-terminal 0 1 -
retry-after 0 2 7
retry-reset 0 2 11
retry-message 0 2 60
large-error 0 2 7
unavailable 0 2 0
request-timeout 0 2 0
transient-with-backoff 0 2 3
error-with-success-exit 0 2 7
network-failure 0 2 0
partial-transfer 0 2 0
unauthorized 1 1 -
forbidden 1 1 -
forbidden-capacity 1 1 -
not-found 1 1 -
unrelated-message 1 1 -
oversized-message 1 1 -
excessive-wait 8 1 -
invalid-wait 8 1 -
exhausted 1 3 7,7
cancelled-wait 5 1 7
cancelled 130 1 -
cancelled-empty 130 1 -
cancelled-term 143 1 -
cancelled-partial 130 1 -
deadline-status 124 1 -
auth-status 4 1 -
oversized-payload 63 1 -
missing-header 8 1 -
incomplete-header 8 1 -
invalid-status 8 1 -
interim-only 8 1 -
proxy-only 8 1 -
excessive-header 8 1 -
invalid-header 8 1 -
GH_DOWNLOAD_HTTP_CASES
}

run_asset_download_regressions() {
  local scenario status attempts
  run_download_gh_http_regressions
  while read -r scenario status attempts; do
    run_test "download_$scenario" test_download_transport_scenario "$scenario" "$status" "$attempts"
  done <<'DOWNLOAD_SCENARIOS'
cli-cancel 130 1
cli-user-cancel 2 1
cli-auth 4 1
auth-cancel 130 0
auth-required 4 0
curl-unauthorized 22 1
curl-forbidden 22 1
curl-not-found 22 1
curl-503 0 2
curl-network 0 2
curl-proxy-unavailable 8 3
curl-partial 0 2
curl-cancel 130 1
curl-write-error 23 1
curl-429 0 2
curl-403-rate 0 2
cooldown 8 1
invalid-cooldown 8 1
pause-cancel 5 1
missing-status 8 1
destination-appeared 1 1
DOWNLOAD_SCENARIOS
  run_test "download_rejects_invalid_configuration" test_download_rejects_invalid_configuration
  run_test "download_bounds_authentication_and_transfers" test_download_bounds_authentication_and_transfers
  run_test "download_publication_directory_race" test_download_publication_race directory
  run_test "download_publication_symlink_race" test_download_publication_race symlink
  run_test "download_publication_regular_file_race" test_download_publication_race regular
  run_test "download_requires_python_before_authentication" test_download_requires_python_before_authentication
  run_test "download_supports_relative_hyphen_paths" test_download_supports_relative_hyphen_paths
  while read -r scenario status attempts; do
    run_test "download_exported_$scenario" test_exported_download_scenario "$scenario" "$status" "$attempts"
  done <<'EXPORTED_DOWNLOAD_SCENARIOS'
gh-success 0 1
curl-retry 0 2
curl-auth 22 1
curl-malformed 8 1
cli-auth 4 0
cli-cancel 130 1
invalid-config 4 0
EXPORTED_DOWNLOAD_SCENARIOS
}

# ============================================================================
# Tests: Clear Cache
# ============================================================================

test_clear_cache_removes_all() {
  echo '{}' | _gh_set_cache "test/a" ""
  echo '{}' | _gh_set_cache "test/b" ""
  gh_clear_cache
  ! _gh_get_cache_raw "test/a" && ! _gh_get_cache_raw "test/b"
}

test_clear_cache_specific_endpoint() {
  echo '{}' | _gh_set_cache "test/keep" ""
  echo '{}' | _gh_set_cache "test/remove" ""
  gh_clear_cache "test/remove"
  [[ "$(_gh_get_cache_raw "test/keep")" == '{}' ]] && \
  ! _gh_get_cache_raw "test/remove"
}

# ============================================================================
# Tests: Configuration
# ============================================================================

test_cache_ttl_default() {
  # Default should be 60 seconds
  unset GH_CACHE_TTL
  # Re-source to get default
  GH_CACHE_TTL="${GH_CACHE_TTL:-60}"
  [[ "$GH_CACHE_TTL" -eq 60 ]]
}

test_cache_ttl_override() {
  export GH_CACHE_TTL=120
  [[ "$GH_CACHE_TTL" -eq 120 ]]
}

test_max_retries_default() {
  unset GH_MAX_RETRIES
  GH_MAX_RETRIES="${GH_MAX_RETRIES:-3}"
  [[ "$GH_MAX_RETRIES" -eq 3 ]]
}

test_retry_delay_default() {
  unset GH_RETRY_DELAY
  GH_RETRY_DELAY="${GH_RETRY_DELAY:-5}"
  [[ "$GH_RETRY_DELAY" -eq 5 ]]
}

# ============================================================================
# Tests: Function Exports
# ============================================================================

test_exports_gh_api() {
  declare -f gh_api >/dev/null
}

test_exports_gh_check() {
  declare -f gh_check >/dev/null
}

test_exports_gh_check_token() {
  declare -f gh_check_token >/dev/null
}

test_exports_gh_download_release_asset() {
  declare -f gh_download_release_asset >/dev/null
}

test_exports_gh_get_immutable_tag_ruleset_receipt() {
  declare -f gh_get_immutable_tag_ruleset_receipt >/dev/null
}

test_exports_gh_workflow_runs() {
  declare -f gh_workflow_runs >/dev/null
}

test_exports_gh_releases() {
  declare -f gh_releases >/dev/null
}

test_exports_gh_create_release() {
  declare -f gh_create_release >/dev/null
}

test_exports_gh_clear_cache() {
  declare -f gh_clear_cache >/dev/null
}

test_exports_gh_resolve_tag_sha() {
  declare -f gh_resolve_tag_sha >/dev/null
}

test_exports_gh_repository_dispatch() {
  declare -f gh_repository_dispatch >/dev/null
}

# ============================================================================
# Tests: High-Level Helpers (Argument Validation)
# ============================================================================

test_workflow_runs_rejects_empty_repo() {
  ! gh_workflow_runs "" 2>/dev/null
}

test_releases_rejects_empty_repo() {
  ! gh_releases "" 2>/dev/null
}

test_latest_release_rejects_empty_repo() {
  ! gh_latest_release "" 2>/dev/null
}

test_create_release_rejects_missing_tag() {
  ! gh_create_release "owner/repo" "" 2>/dev/null
}

test_upload_asset_rejects_missing_url() {
  ! gh_upload_asset "" "file.txt" 2>/dev/null
}

test_upload_asset_rejects_missing_file() {
  ! gh_upload_asset "http://example.com" "" 2>/dev/null
}

test_upload_asset_rejects_nonexistent_file() {
  ! gh_upload_asset "http://example.com" "/nonexistent/file.txt" 2>/dev/null
}

test_upload_asset_encodes_plus_in_filename() {
  test_release_upload_scenario fresh 0 1 0
}

# Only the network boundary is replaced. The production adapter executes all
# hashing, snapshotting, pagination, receipt checks, reconciliation and retries.
# A subshell contains fixture functions/env so subsequent tests use real code.
test_release_inventory_scenario() (
  local scenario="$1" expected_status="$2" expected_pages="$3" status=0 output count=101
  case "$scenario" in
    empty) count=0 ;; short) count=7 ;; exact-100) count=100 ;;
    exact-200) count=200 ;; large) count=601 ;; starter) count=1 ;;
  esac
  python3 - "$TEMP_DIR" "$scenario" "$count" <<'PY'
import json
from pathlib import Path
import sys
root, scenario, count = Path(sys.argv[1]), sys.argv[2], int(sys.argv[3])
records = [dict(id=i + 1, name=('payload-' + 'x' * 180 + '-%04d.bin' % i if scenario == 'large'
                               else 'payload-%04d.bin' % i), state='uploaded', size=i + 1,
                digest='sha256:' + 'a' * 64,
                browser_download_url='https://github.com/owner/repo/releases/download/v1.2.3/payload-%04d.bin'%i,
                uploader={'description': 'large API metadata' * 120})
           for i in range(count)]
if scenario == 'starter':
    records[0].update(state='starter', size=0, digest=None)
if scenario == 'interrupted-conflict-page':
    records[1]['id'] = records[0]['id']
if scenario in ('duplicate-id', 'duplicate-name', 'case-alias', 'unsafe-name', 'invalid-size',
                'invalid-id', 'invalid-state', 'invalid-digest'):
    key, value = {
        'duplicate-id': ('id', records[0]['id']),
        'duplicate-name': ('name', records[0]['name']),
        'case-alias': ('name', records[0]['name'].upper()),
        'unsafe-name': ('name', '../outside'),
        'invalid-size': ('size', -1),
        'invalid-id': ('id', 9007199254740992),
        'invalid-state': ('state', 'unknown'),
        'invalid-digest': ('digest', {'untrusted': True}),
    }[scenario]
    records[100][key] = value
(root / 'expected.json').write_text(json.dumps([
    {key: row[key] for key in ('id', 'name', 'state', 'size', 'digest', 'browser_download_url')} for row in records]))
for page in range(1, count // 100 + 2):
    value = records[(page - 1) * 100:page * 100]
    if page == 2 and scenario == 'malformed-page':
        value = {'message': 'not an asset page'}
    if page == 2 and scenario == 'oversized-page':
        value = records
    (root / ('page-%d.json' % page)).write_text(json.dumps(value))
if scenario == 'multiple-documents':
    with (root / 'page-2.json').open('a') as output:
        output.write('\n[]\n')
PY
  : > "$TEMP_DIR/requests"
  gh_api() {
    local endpoint="$1" page="${1##*page=}"
    [[ $# -eq 2 && "$2" == --no-cache &&
       "$endpoint" == "repos/owner/repo/releases/42/assets?per_page=100&page=$page" &&
       "$page" =~ ^[1-9][0-9]*$ ]] || return 89
    printf '%s\n' "$page" >> "$TEMP_DIR/requests"
    if [[ "$page" == 2 ]]; then
      case "$scenario" in
        failed-page) return 22 ;;
        interrupted-page|interrupted-conflict-page) return "${INVENTORY_STOP_STATUS:-130}" ;;
        auth-page) return 3 ;;
      esac
    fi
    if [[ "$scenario" == unterminated ]]; then
      jq -nc --argjson page "$page" '[range(($page - 1) * 100; $page * 100) |
        {id:(. + 1),name:("payload-" + tostring),state:"uploaded",size:1,digest:null}]'
    else
      cat "$TEMP_DIR/page-$page.json"
    fi
  }
  output=$(gh_release_asset_inventory owner/repo 42) || status=$?
  [[ "$status" == "$expected_status" && "$(wc -l < "$TEMP_DIR/requests" | tr -d '[:space:]')" == "$expected_pages" ]] || return 1
  if [[ "$status" == 0 ]]; then
    jq -e --slurpfile expected "$TEMP_DIR/expected.json" '. == $expected[0]' <<< "$output" >/dev/null || return 1
    if [[ "$scenario" == large ]]; then
      [[ ${#output} -gt 131072 && "$(wc -c < "$TEMP_DIR/page-1.json")" -gt 131072 ]] || return 1
    fi
  else
    [[ -z "$output" ]] || return 1
  fi
)

test_release_inventory_rejects_invalid_identity() (
  local repo id status
  gh_api() { printf 'unexpected request\n' >> "$TEMP_DIR/requests"; return 89; }
  for repo in '' owner 'owner/repo/extra' 'owner/repo?query'; do
    status=0
    gh_release_asset_inventory "$repo" 42 > "$TEMP_DIR/output" || status=$?
    [[ "$status" == 4 && ! -s "$TEMP_DIR/output" ]] || return 1
  done
  for id in '' 0 -1 01 '1/extra' 9007199254740992; do
    status=0
    gh_release_asset_inventory owner/repo "$id" > "$TEMP_DIR/output" || status=$?
    [[ "$status" == 4 && ! -s "$TEMP_DIR/output" ]] || return 1
  done
  [[ ! -e "$TEMP_DIR/requests" ]]
)

run_release_inventory_tests() {
  local scenario status pages
  while read -r scenario status pages; do
    run_test "release_inventory_$scenario" test_release_inventory_scenario "$scenario" "$status" "$pages"
  done <<'INVENTORY_CASES'
empty 0 1
short 0 1
exact-100 0 2
complete-101 0 2
exact-200 0 3
large 0 7
starter 0 1
failed-page 8 2
interrupted-page 130 2
interrupted-conflict-page 130 2
auth-page 3 2
malformed-page 8 2
oversized-page 8 2
multiple-documents 8 2
duplicate-id 7 2
duplicate-name 7 2
case-alias 7 2
unsafe-name 8 2
invalid-size 8 2
invalid-id 8 2
invalid-state 8 2
invalid-digest 8 2
unterminated 8 100
INVENTORY_CASES
  run_test release_inventory_invalid_identity test_release_inventory_rejects_invalid_identity
}

test_release_inventory_terminal_status() (
  local INVENTORY_STOP_STATUS="$1"
  test_release_inventory_scenario interrupted-page "$INVENTORY_STOP_STATUS" 2
)

test_release_upload_scenario() (
  local scenario="$1" expected_status="$2" expected_posts="$3" expected_downloads="${4:-0}"
  local fixture="$TEMP_DIR/upload"
  local source="$fixture/source with spaces/asset+build.tar.gz"
  local expected_payload="$fixture/expected" calls="$fixture/calls" posts="$fixture/posts"
  local downloads="$fixture/downloads" remote="$fixture/remote.json" digest size
  mkdir -p "${source%/*}" "$fixture/tmp" || return 1
  printf 'release-payload\000\001\377\n' > "$source"
  cp "$source" "$expected_payload" || return 1
  if command -v sha256sum &>/dev/null; then
    digest=$(sha256sum < "$expected_payload") || return 1
  else
    digest=$(shasum -a 256 < "$expected_payload") || return 1
  fi
  digest="${digest%% *}"
  size=$(wc -c < "$expected_payload"); size="${size//[[:space:]]/}"
  printf '0\n' > "$posts"; printf '0\n' > "$downloads"; : > "$calls"
  printf '[]\n' > "$remote"
  local TMPDIR="$fixture/tmp" GH_MAX_RETRIES=3 GH_RETRY_DELAY=0
  local -x GH_UPLOAD_TIMEOUT=15 GH_MAX_RETRY_WAIT=300
  unset DSR_GH_TOKEN GITHUB_TOKEN GH_TOKEN
  unset -f artifact_naming_generate_dual_for_tool 2>/dev/null || true
  sleep() { printf 'SLEEP %s\n' "$1" >> "$calls"; }
  date() {
    if [[ "$scenario" == retry-403-reset && "$*" == '+%s' ]]; then
      printf '1700000000\n'
    else
      command date "$@"
    fi
  }

  fixture_asset() {
    jq -nc --arg name "${1:-asset+build.tar.gz}" --arg digest "sha256:$digest" --argjson size "$size" \
      '{id:42,name:$name,state:"uploaded",size:$size,digest:$digest}'
  }
  case "$scenario" in
    existing|paginated|legacy|legacy-corrupt|legacy-download-fails|wrong-existing-digest|wrong-existing-size|starter|duplicate|duplicate-pages|case-only|overlapping-pages|bad-digest-type)
      fixture_asset | jq -sc '.' > "$remote"
      case "$scenario" in
        legacy|legacy-corrupt|legacy-download-fails) fixture_asset | jq -sc 'map(del(.digest))' > "$remote" ;;
        wrong-existing-digest) fixture_asset | jq -sc 'map(.digest = "sha256:wrong")' > "$remote" ;;
        wrong-existing-size) fixture_asset | jq -sc 'map(.size += 1)' > "$remote" ;;
        starter) fixture_asset | jq -sc 'map(.state = "starter")' > "$remote" ;;
        duplicate) fixture_asset | jq -sc '. + [.[0] + {id:43}]' > "$remote" ;;
        case-only) fixture_asset | jq -sc 'map(.name |= ascii_upcase)' > "$remote" ;;
        overlapping-pages) fixture_asset unrelated.bin | jq -sc 'map(.id = 100)' > "$remote" ;;
        bad-digest-type) fixture_asset | jq -sc 'map(.digest = false)' > "$remote" ;;
      esac
      ;;
  esac

  gh() {
    if [[ "${1:-}" == auth ]]; then
      [[ "$scenario" == no-token ]] && return 1
      [[ "${2:-}" == token ]] && printf 'fixture-token\n'
      return 0
    fi
    [[ "${1:-}" == api ]] || return 90
    printf 'GET %s\n' "$*" >> "$calls"
    case "${2:-}" in
      repos/owner/repo/releases/9/assets\?per_page=100\&page=*)
        [[ "$scenario" == inventory-error ]] && return 1
        printf 'HTTP/2.0 200 OK\r\n\r\n'
        if [[ "$scenario" == malformed-inventory ]]; then printf '{}\n'; return 0; fi
        if [[ "$scenario" == multiple-inventories ]]; then printf '[]\n[]\n'; return 0; fi
        if [[ "$scenario" == paginated || "$scenario" == inventory-tail-fails || "$scenario" == overlapping-pages ]]; then
          if [[ "$2" == *page=1 ]]; then
            jq -nc '[range(100;200) | {id:.,name:("other-" + tostring)}]'
          elif [[ "$scenario" == inventory-tail-fails ]]; then
            return 1
          else
            cat "$remote"
          fi
        elif [[ "$scenario" == duplicate-pages && "$2" == *page=1 ]]; then
          jq -nc --argjson asset "$(fixture_asset)" \
            '[$asset] + [range(100;199) | {id:.,name:("other-" + tostring)}]'
        else
          cat "$remote"
        fi
        ;;
      repos/owner/repo/releases/assets/42)
        local count
        read -r count < "$downloads"
        printf '%s\n' "$((count + 1))" > "$downloads"
        if [[ "$scenario" != legacy-download-fails && " $* " == *' --include '* ]]; then
          printf 'HTTP/2.0 200 OK\r\n\r\n'
        fi
        if [[ "$scenario" == legacy-corrupt ]]; then
          # Same byte count: size-only checks would incorrectly pass.
          printf 'RELEASE-payload\000\001\377\n'
        elif [[ "$scenario" == legacy-download-fails ]]; then
          return 1
        else
          cat "$expected_payload"
        fi
        ;;
      *) return 91 ;;
    esac
  }

  curl() {
    local output="" payload="" url="" header_file="" count asset name code=201 rc=0
    printf 'POST %s\n' "$*" >> "$calls"
    while (($#)); do
      case "$1" in
        -o) output="$2"; shift 2 ;;
        -D) header_file="$2"; shift 2 ;;
        --data-binary) payload="${2#@}"; shift 2 ;;
        https://*) url="$1"; shift ;;
        *) shift ;;
      esac
    done
    [[ -n "$output" && -n "$payload" && "$payload" != "$source" ]] || return 92
    cmp -s "$expected_payload" "$payload" || return 93
    read -r count < "$posts"; count=$((count + 1)); printf '%s\n' "$count" > "$posts"
    name="${url##*\?name=}"; name="${name//%2B/+}"
    asset=$(fixture_asset "$name")
    case "$scenario" in
      lost-response) code=000; rc=56 ;;
      raced-match|raced-conflict) code=422 ;;
      raced-case-only) code=503; asset=$(jq -c '.name |= ascii_upcase' <<< "$asset") ;;
      starter-after-502) code=502; asset=$(jq -c '.state = "starter"' <<< "$asset") ;;
      retry-503|retry-429|retry-403|retry-after|long-cooldown|retry-403-after|retry-403-reset|long-403-cooldown|invalid-403-after|invalid-403-reset)
        if ((count == 1)); then
          printf '{"message":"API rate limit exceeded"}\n' > "$output"
          case "$scenario" in
            retry-after) printf 'HTTP/2 429\r\nRetry-After: 7\r\n\r\n' > "$header_file" ;;
            long-cooldown) printf 'HTTP/2 429\r\nRetry-After: 3600\r\n\r\n' > "$header_file" ;;
            retry-403-after|retry-403-reset|long-403-cooldown|invalid-403-after|invalid-403-reset)
              # An HTTP rejection and its headers are authoritative even when
              # GitHub's body has no recognized English rate-limit message.
              printf '{"message":"Forbidden"}\n' > "$output"
              case "$scenario" in
                retry-403-after) printf 'HTTP/2 403\r\nRetry-After: 7\r\n\r\n' > "$header_file" ;;
                retry-403-reset) printf 'HTTP/2 403\r\nX-RateLimit-Remaining: 0\r\nX-RateLimit-Reset: 1700000011\r\n\r\n' > "$header_file" ;;
                long-403-cooldown) printf 'HTTP/2 403\r\nRetry-After: 3600\r\n\r\n' > "$header_file" ;;
                invalid-403-after) printf 'HTTP/2 403\r\nRetry-After: invalid\r\n\r\n' > "$header_file" ;;
                invalid-403-reset) printf 'HTTP/2 403\r\nX-RateLimit-Remaining: 0\r\nX-RateLimit-Reset: invalid\r\n\r\n' > "$header_file" ;;
              esac
              ;;
          esac
          case "$scenario" in
            retry-503) printf 503 ;; retry-429) printf 429 ;; retry-403) printf 403 ;;
            retry-after|long-cooldown) printf 429 ;;
            retry-403-after|retry-403-reset|long-403-cooldown|invalid-403-after|invalid-403-reset) printf 403 ;;
          esac
          return 0
        fi
        ;;
      exhausted) printf '{"message":"temporary failure"}\n' > "$output"; printf 502; return 0 ;;
      unauthorized) printf '{"message":"Bad credentials"}\n' > "$output"; printf 401; return 0 ;;
      forbidden) printf '{"message":"Resource not accessible"}\n' > "$output"; printf 403; return 0 ;;
      unauthorized-with-backoff)
        printf 'HTTP/2 401\r\nRetry-After: 7\r\n\r\n' > "$header_file"
        printf '{"message":"Bad credentials"}\n' > "$output"; printf 401; return 0 ;;
      forbidden-with-capacity)
        printf 'HTTP/2 403\r\nX-RateLimit-Remaining: 1\r\nX-RateLimit-Reset: 1700000011\r\n\r\n' > "$header_file"
        printf '{"message":"Resource not accessible"}\n' > "$output"; printf 403; return 0 ;;
      unconfirmed-422) printf '{}\n' > "$output"; printf 422; return 0 ;;
      empty-204) printf 204; return 0 ;;
      bad-name) asset=$(jq -c '.name = "wrong-name"' <<< "$asset") ;;
      bad-size) asset=$(jq -c '.size += 1' <<< "$asset") ;;
      bad-state) asset=$(jq -c '.state = "starter"' <<< "$asset") ;;
      bad-id) asset=$(jq -c '.id = "42"' <<< "$asset") ;;
      bad-digest) asset=$(jq -c '.digest = "sha256:wrong"' <<< "$asset") ;;
      missing-digest) asset=$(jq -c 'del(.digest)' <<< "$asset") ;;
      malformed-receipt) asset='not-json' ;;
      multiple-receipts) asset="$asset"$'\n'"$asset" ;;
      snapshot) printf 'changed source after staging' > "$source" ;;
      dual-compat-fails)
        if ((count == 2)); then printf '{}\n' > "$output"; printf 400; return 0; fi
        ;;
      dual-primary-fails) printf '{}\n' > "$output"; printf 400; return 0 ;;
    esac
    if [[ "$scenario" == raced-conflict ]]; then asset=$(jq -c '.digest = "sha256:wrong"' <<< "$asset"); fi
    if [[ "$scenario" != malformed-receipt && "$scenario" != multiple-receipts ]]; then
      jq --argjson asset "$asset" '. + [$asset]' "$remote" > "$fixture/next.json" || return 94
      mv "$fixture/next.json" "$remote" || return 95
    fi
    printf '%s\n' "$asset" > "$output"
    printf '%s' "$code"
    return "$rc"
  }

  local result status=0 post_count download_count
  if [[ "$scenario" == dual-* ]]; then
    if [[ "$scenario" == dual-same ]]; then
      artifact_naming_generate_dual_for_tool() { printf '{"versioned":"asset+build.tar.gz","compat":"asset+build.tar.gz","same":true}\n'; }
    fi
    result=$(gh_upload_asset_dual 'https://uploads.github.com/repos/owner/repo/releases/9/assets{?name,label}' \
      "$source" tool v1.2.3 linux amd64 tar.gz 2> "$fixture/stderr") || status=$?
  elif [[ "$scenario" == pinned-* ]]; then
    local pin="$digest"
    case "$scenario" in
      pinned-changed) printf 'RELEASE-payload\000\001\377\n' > "$source" ;;
      pinned-invalid) pin='' ;;
    esac
    result=$(gh_upload_asset 'https://uploads.github.com/repos/owner/repo/releases/9/assets{?name,label}' \
      "$source" application/gzip --sha256 "$pin" 2> "$fixture/stderr") || status=$?
  else
    result=$(gh_upload_asset 'https://uploads.github.com/repos/owner/repo/releases/9/assets{?name,label}' \
      "$source" application/gzip 2> "$fixture/stderr") || status=$?
  fi
  read -r post_count < "$posts"; read -r download_count < "$downloads"
  if [[ "$status" != "$expected_status" || "$post_count" != "$expected_posts" || "$download_count" != "$expected_downloads" ]]; then
    printf 'FAIL %s: status=%s posts=%s downloads=%s expected=%s/%s/%s\n' \
      "$scenario" "$status" "$post_count" "$download_count" "$expected_status" "$expected_posts" "$expected_downloads"
    cat "$fixture/stderr"
    return 1
  fi
  if [[ "$scenario" == dual-* ]]; then
    jq -es 'length == 1 and (.[0] | has("versioned") and has("compat"))' <<< "$result" >/dev/null || return 1
    case "$scenario" in
      dual-compat-fails) jq -e '.compat.status == "failed" and .versioned.status == "uploaded"' <<< "$result" >/dev/null || return 1 ;;
      dual-primary-fails) jq -e '.versioned.status == "failed" and .compat.status == "skipped"' <<< "$result" >/dev/null || return 1 ;;
      dual-same) jq -e '.same_names and .compat.status == "same_as_versioned"' <<< "$result" >/dev/null || return 1 ;;
      dual-ok) jq -e '.compat.status == "uploaded" and .versioned.status == "uploaded"' <<< "$result" >/dev/null || return 1 ;;
    esac
  elif ((status == 0)); then
    jq -es 'length == 1 and .[0].id == 42 and .[0].name == "asset+build.tar.gz"' <<< "$result" >/dev/null || return 1
  else
    [[ -z "$result" ]] || { printf 'FAIL %s: failure contaminated stdout\n' "$scenario"; return 1; }
  fi
  [[ -z "$(find "$fixture/tmp" -mindepth 1 -print -quit)" ]] || { printf 'FAIL %s: staging leaked\n' "$scenario"; return 1; }
  ! grep -qE 'DELETE|PATCH' "$calls" || return 1
  if ((post_count > 0)); then
    grep -Fq -- '--connect-timeout 15 --max-time 15' "$calls" || return 1
    if [[ "$scenario" != dual-* ]]; then
      grep -Fq '?name=asset%2Bbuild.tar.gz' "$calls" || return 1
    fi
  fi
  if [[ "$scenario" == pinned-changed || "$scenario" == pinned-invalid ]]; then
    [[ ! -s "$calls" ]] || return 1
  elif [[ "$scenario" != no-token ]]; then
    grep -Fq 'Cache-Control: no-cache, no-store, max-age=0' "$calls" || return 1
  fi
  case "$scenario" in
    retry-429|retry-403) grep -Fxq 'SLEEP 60' "$calls" || return 1 ;;
    retry-after|retry-403-after) grep -Fxq 'SLEEP 7' "$calls" || return 1 ;;
    retry-403-reset) grep -Fxq 'SLEEP 11' "$calls" || return 1 ;;
    long-cooldown|long-403-cooldown|invalid-403-after|invalid-403-reset)
      ! grep -q '^SLEEP ' "$calls" || return 1
      # Rate limited: no reconciliation GET may bypass the cooldown.
      [[ $(grep -c '^GET ' "$calls") -eq 1 ]] || return 1
      ;;
  esac
  case "$scenario" in
    retry-403-after|retry-403-reset)
      # The cooldown protects reconciliation reads as well as the next POST.
      awk '/^POST / {posts++} /^SLEEP / {paused=1}
           /^GET / && posts == 1 && !paused {exit 1}' "$calls" || return 1
      [[ $(grep -c '^SLEEP ' "$calls") -eq 1 ]] || return 1
      ;;
    forbidden|unauthorized|unauthorized-with-backoff|forbidden-with-capacity)
      ! grep -q '^SLEEP ' "$calls" || return 1
      [[ $(grep -c '^GET ' "$calls") -eq 1 ]] || return 1
      ;;
  esac
  return 0
)

# The production uploader retains the adjacent manifest even when signing is
# disabled. These are byte-inventory/HTTP lifecycle tests, not cryptographic
# signature acceptance; the legacy aggregate integration uses real Minisign.
test_release_aggregate_upload_scenario() (
  local aggregate="$1" scenario="$2" expected_status=0 expected_posts=1
  local fixture="$TEMP_DIR/aggregate" directory="$TEMP_DIR/aggregate/release"
  local manifest="$directory/tool-v1.2.3-manifest.json" file upload_name
  local calls="$fixture/calls" posts="$fixture/posts" remote="$fixture/remote.json"
  local expected="$fixture/expected" app_sha helper_sha digest size name
  mkdir -p "$directory" "$fixture/tmp" || return 1
  printf 'primary payload bytes\n' > "$directory/app"
  printf 'workspace helper bytes\n' > "$directory/helper"
  app_sha=$(_gh_asset_sha256 "$directory/app") || return 1
  helper_sha=$(_gh_asset_sha256 "$directory/helper") || return 1
  jq -nc --arg app "$app_sha" --arg helper "$helper_sha" \
    --argjson app_size "$(wc -c < "$directory/app")" \
    --argjson helper_size "$(wc -c < "$directory/helper")" \
    '{tool:"tool",version:"v1.2.3",status:"success",build_purpose:"release",publishable:true,
      artifacts:[{name:"app",sha256:$app,size_bytes:$app_size},
                 {name:"helper",sha256:$helper,size_bytes:$helper_size}]}' > "$manifest" || return 1
  for name in SHA256SUMS SHA256SUMS.txt checksums.txt; do
    printf '%s  app\n%s  helper\n' "$app_sha" "$helper_sha" > "$directory/$name"
  done
  file="$directory/$aggregate" upload_name="$aggregate"
  case "$scenario" in
    existing) expected_posts=0 ;;
    signature)
      # Membership of all supported detached-proof suffixes is literal. No
      # fixture signer is allowed to claim that these proof bytes authenticate.
      for name in minisig sig asc; do
        printf 'signature membership fixture; no cryptographic claim\n' > "$directory/$aggregate.$name"
        _gh_manifest_has_upload_name "$manifest" "$aggregate.$name" "$directory/$aggregate.$name" \
          "$(_gh_asset_sha256 "$directory/$aggregate.$name")" || return 1
      done
      file="$directory/$aggregate.minisig" upload_name="$aggregate.minisig" ;;
    alias-only)
      for name in SHA256SUMS SHA256SUMS.txt checksums.txt; do
        [[ "$name" == "$aggregate" ]] || mv "$directory/$name" "$fixture/retained-$name" || return 1
      done ;;
    owned-payload)
      [[ "$aggregate" != SHA256SUMS ]] || return 1
      printf 'explicitly selected runtime data\n' > "$file"
      jq --arg name "$aggregate" --arg sha "$(_gh_asset_sha256 "$file")" \
        --argjson size "$(wc -c < "$file")" \
        '.artifacts += [{name:$name,sha256:$sha,size_bytes:$size,target:"additional"}]' \
        "$manifest" > "$fixture/manifest.next" || return 1
      mv "$fixture/manifest.next" "$manifest" || return 1
      for name in SHA256SUMS SHA256SUMS.txt checksums.txt; do
        [[ "$name" == "$aggregate" ]] && continue
        jq -r '.artifacts[] | .sha256 + "  " + .name' "$manifest" > "$directory/$name" || return 1
        [[ "$name" == SHA256SUMS ]] || mv "$directory/$name" "$fixture/retained-$name" || return 1
      done ;;
    metadata-renamed) upload_name='other-checksums.txt'; expected_status=4; expected_posts=0 ;;
    payload-renamed) file="$directory/app"; expected_status=4; expected_posts=0 ;;
    unknown-name)
      file="$directory/$aggregate.extra" upload_name="$aggregate.extra"
      cp "$directory/$aggregate" "$file" || return 1
      expected_status=4; expected_posts=0 ;;
    partial)
      printf '%s  app\n' "$app_sha" > "$directory/$aggregate"
      file="$directory/app" upload_name=app; expected_status=4; expected_posts=0 ;;
    before-post-mutation|existing-mutation)
      file="$directory/app" upload_name=app; expected_status=4; expected_posts=0 ;;
    response-mutation|reconcile-mutation)
      file="$directory/app" upload_name=app; expected_status=4 ;;
    fresh|lost-response) ;;
    *) return 1 ;;
  esac
  cp "$file" "$expected" || return 1
  digest=$(_gh_asset_sha256 "$expected") || return 1
  size=$(wc -c < "$expected"); size="${size//[[:space:]]/}"
  : > "$calls"; printf '0\n' > "$posts"; printf '[]\n' > "$remote"
  local TMPDIR="$fixture/tmp" GH_MAX_RETRIES=2 GH_RETRY_DELAY=0 GH_UPLOAD_TIMEOUT=15
  _gh_resolve_token() { printf 'AUTH\n' >> "$calls"; printf 'fixture-token\n'; }
  aggregate_asset() {
    jq -nc --arg name "$upload_name" --arg digest "sha256:$digest" --argjson size "$size" \
      '{id:42,name:$name,state:"uploaded",size:$size,digest:$digest}'
  }
  case "$scenario" in existing|existing-mutation) aggregate_asset | jq -sc . > "$remote" ;; esac
  gh_api() {
    [[ "$1" == 'repos/owner/repo/releases/9/assets?per_page=100&page=1' && "$2" == --no-cache ]] || return 91
    printf 'READ\n' >> "$calls"
    case "$scenario" in before-post-mutation|existing-mutation)
      printf '%s  app\n' "$app_sha" > "$directory/$aggregate" ;;
    esac
    cat "$remote"
  }
  curl() {
    local output='' payload='' url='' headers='' count asset
    while (($#)); do
      case "$1" in
        -o) output="$2"; shift 2 ;;
        -D) headers="$2"; shift 2 ;;
        --data-binary) payload="${2#@}"; shift 2 ;;
        https://*) url="$1"; shift ;;
        *) shift ;;
      esac
    done
    [[ "$url" == "https://uploads.github.com/repos/owner/repo/releases/9/assets?name=$upload_name" &&
       -n "$output" && -n "$headers" && "$payload" != "$file" ]] || return 92
    cmp -s "$payload" "$expected" || return 93
    read -r count < "$posts"; printf '%s\n' "$((count + 1))" > "$posts"
    printf 'POST\n' >> "$calls"
    asset=$(aggregate_asset) || return 94
    printf '[%s]\n' "$asset" > "$remote"
    printf '%s\n' "$asset" > "$output"
    printf 'HTTP/2 201\r\n\r\n' > "$headers"
    case "$scenario" in response-mutation|reconcile-mutation)
      printf '%s  app\n' "$app_sha" > "$directory/$aggregate" ;;
    esac
    case "$scenario" in lost-response|reconcile-mutation) printf 000; return 56 ;; esac
    printf 201
  }
  local result status=0 post_count
  result=$(gh_upload_asset_named 'https://uploads.github.com/repos/owner/repo/releases/9/assets' \
    "$file" "$upload_name" 2> "$fixture/stderr") || status=$?
  read -r post_count < "$posts"
  if [[ "$status" != "$expected_status" || "$post_count" != "$expected_posts" ]]; then
    printf 'FAIL %s/%s: status=%s posts=%s expected=%s/%s\n' \
      "$aggregate" "$scenario" "$status" "$post_count" "$expected_status" "$expected_posts"
    cat "$fixture/stderr"
    return 1
  fi
  if [[ "$status" == 0 ]]; then
    jq -es --arg name "$upload_name" --arg digest "sha256:$digest" \
      'length==1 and .[0].name==$name and .[0].digest==$digest and .[0].id==42' <<< "$result" >/dev/null || return 1
  else
    [[ -z "$result" ]] || return 1
  fi
  case "$scenario" in metadata-renamed|payload-renamed|unknown-name|partial)
    [[ ! -s "$calls" ]] || return 1 ;;
  esac
  [[ "$(_gh_asset_sha256 "$directory/app")" == "$app_sha" &&
     "$(_gh_asset_sha256 "$directory/helper")" == "$helper_sha" ]] || return 1
  [[ -z "$(find "$fixture/tmp" -mindepth 1 -print -quit)" ]]
)

run_aggregate_upload_tests() {
  local aggregate scenario
  for aggregate in SHA256SUMS SHA256SUMS.txt checksums.txt; do
    for scenario in fresh existing lost-response signature alias-only metadata-renamed payload-renamed \
                    unknown-name partial before-post-mutation existing-mutation response-mutation reconcile-mutation; do
      run_test "aggregate_${aggregate}_${scenario}" test_release_aggregate_upload_scenario "$aggregate" "$scenario"
    done
    if [[ "$aggregate" != SHA256SUMS ]]; then
      run_test "aggregate_${aggregate}_owned_payload" test_release_aggregate_upload_scenario "$aggregate" owned-payload
    fi
  done
}

test_upload_rejects_unsafe_inputs_before_auth() (
  local asset="$TEMP_DIR/asset" url name status result
  local valid_url='https://uploads.github.com/repos/owner/repo/releases/9/assets'
  printf 'payload\n' > "$asset"
  gh() { printf 'auth called\n' >> "$TEMP_DIR/network"; return 1; }
  curl() { printf 'curl called\n' >> "$TEMP_DIR/network"; return 1; }
  for url in '' 'http://uploads.github.com/repos/owner/repo/releases/9/assets' \
    'https://uploads.github.com.evil.invalid/repos/owner/repo/releases/9/assets' \
    'https://fixture-token@uploads.github.com/repos/owner/repo/releases/9/assets' \
    "$valid_url?name=other" "$valid_url#fragment" "${valid_url/9/0}"; do
    status=0
    result=$(gh_upload_asset_named "$url" "$asset" asset 2>/dev/null) || status=$?
    [[ $status -eq 4 && -z "$result" ]] || return 1
  done
  for name in '' '.' '..' '../escape' 'a/b' 'a b' 'a?b' $'a\nb'; do
    status=0
    result=$(gh_upload_asset_named "$valid_url" "$asset" "$name" 2>/dev/null) || status=$?
    [[ $status -eq 4 && -z "$result" ]] || return 1
  done
  local file
  : > "$TEMP_DIR/empty"
  ln -s "$asset" "$TEMP_DIR/link" || return 1
  for file in "$TEMP_DIR/missing" "$TEMP_DIR/empty" "$TEMP_DIR/link" "$TEMP_DIR"; do
    status=0
    gh_upload_asset_named "$valid_url" "$file" asset >/dev/null 2>&1 || status=$?
    [[ $status -eq 4 ]] || return 1
  done
  status=0
  gh_upload_asset_named "$valid_url" "$asset" asset $'text/plain\r\nX-Injected: true' >/dev/null 2>&1 || status=$?
  [[ $status -eq 4 && ! -e "$TEMP_DIR/network" ]]
)

test_upload_rejects_invalid_retry_configuration() (
  local asset="$TEMP_DIR/asset" retries delay timeout status
  printf 'payload\n' > "$asset"
  gh() { printf 'auth called\n' >> "$TEMP_DIR/network"; return 1; }
  while read -r retries delay timeout; do
    status=0
    GH_MAX_RETRIES="$retries" GH_RETRY_DELAY="$delay" GH_UPLOAD_TIMEOUT="$timeout" \
      gh_upload_asset_named 'https://uploads.github.com/repos/owner/repo/releases/9/assets' \
      "$asset" asset >/dev/null 2>&1 || status=$?
    [[ $status -eq 4 ]] || return 1
  done <<'INVALID_CONFIG'
0 0 15
11 0 15
1 -1 15
1 10000 15
1 0 0
1 0 not-a-timeout
INVALID_CONFIG
  [[ ! -e "$TEMP_DIR/network" ]]
)

test_upload_rejects_source_mutation_during_snapshot() (
  local source_to_mutate="$TEMP_DIR/asset" status=0 TMPDIR="$TEMP_DIR/staging"
  mkdir "$TMPDIR" || return 1
  printf 'initial payload\n' > "$source_to_mutate"
  gh() { [[ "${2:-}" == token ]] && printf 'fixture-token\n'; return 0; }
  curl() { printf 'post called\n' > "$TEMP_DIR/network"; return 1; }
  cp() { command cp "$@" || return; printf 'mutated payload\n' > "$source_to_mutate"; }
  gh_upload_asset_named 'https://uploads.github.com/repos/owner/repo/releases/9/assets' \
    "$source_to_mutate" asset >/dev/null 2>&1 || status=$?
  [[ $status -eq 4 && ! -e "$TEMP_DIR/network" ]] && \
    [[ -z "$(find "$TMPDIR" -mindepth 1 -print -quit)" ]]
)

# Keep the real credential cascade, supervisor, upload snapshot and recovery
# checks. Only gh/curl are offline fixtures. A stopped POST may already own a
# complete remote asset; it must not report success or replay until a new call
# independently verifies that retained asset.
test_upload_bounds_credentials_and_transfers() {
  python3 - "$GITHUB_MODULE" "$TEMP_DIR" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

module, root = sys.argv[1], Path(sys.argv[2])
payload = b'release-payload\x00\x01\xff\n'
asset = {'id': 42, 'name': 'asset+build.tar.gz', 'state': 'uploaded',
         'size': len(payload), 'digest': 'sha256:' + hashlib.sha256(payload).hexdigest()}
driver = r'''
source "$1" || exit $?
case_dir="$2" phase="$3"
export GH_API_TIMEOUT=15 GH_UPLOAD_TIMEOUT=1 GH_MAX_RETRIES=3 GH_RETRY_DELAY=0
[[ "$phase" != token ]] || GH_API_TIMEOUT=1
export TMPDIR="$case_dir/staging" GH_CACHE_DIR="$case_dir/cache"
unset DSR_GH_TOKEN GITHUB_TOKEN GH_TOKEN
stall() {
    printf 'started\n' >> "$case_dir/started"
    ( command sleep 30; printf 'descendant escaped\n' >> "$case_dir/escaped" ) &
    command sleep 30
    printf 'worker escaped\n' >> "$case_dir/escaped"
}
gh() {
    case "${1:-} ${2:-}" in
        'auth token')
            printf 'token\n' >> "$case_dir/auth"
            [[ "$phase" != token ]] || stall
            printf 'fixture-token\n'
            ;;
        'auth status') return 0 ;;
        'api repos/owner/repo/releases/9/assets?per_page=100&page=1')
            printf 'GET\n' >> "$case_dir/requests"
            [[ " $* " != *' --include '* ]] || printf 'HTTP/2.0 200 OK\r\n\r\n'
            cat "$case_dir/remote.json"
            ;;
        *) return 90 ;;
    esac
}
curl() {
    local output='' headers='' snapshot='' argument previous=''
    for argument in "$@"; do
        case "$previous" in
            -o) output="$argument" ;;
            -D) headers="$argument" ;;
            --data-binary) snapshot="${argument#@}" ;;
        esac
        previous="$argument"
    done
    printf 'POST\n' >> "$case_dir/requests"
    [[ "$phase" != resume && -n "$output" && -n "$headers" &&
       "$snapshot" != "$case_dir/asset+build.tar.gz" ]] || return 91
    cmp -s "$snapshot" "$case_dir/asset+build.tar.gz" || return 92
    printf 'HTTP/2 201\r\n\r\n' > "$headers"
    if [[ "$phase" == post ]]; then
        printf '{"id":' > "$output"
    else
        cp "$snapshot" "$case_dir/remote.payload" || return 93
        jq -s '.' "$case_dir/receipt.json" > "$case_dir/remote.json" || return 94
        cat "$case_dir/receipt.json" > "$output"
    fi
    printf '201'
    case "$phase" in
        post-cancel) return 130 ;;
        post-supervisor) return 125 ;;
        *) stall ;;
    esac
}
gh_upload_asset_named 'https://uploads.github.com/repos/owner/repo/releases/9/assets{?name,label}' \
    "$case_dir/asset+build.tar.gz" 'asset+build.tar.gz'
'''


def run(case, phase):
    result = subprocess.run(['bash', '-c', driver, 'upload-deadline', module, str(case), phase],
                            capture_output=True, text=True, timeout=60,
                            env=dict(os.environ, NO_COLOR='1'))
    (case / (phase + '.stdout')).write_text(result.stdout)
    (case / (phase + '.stderr')).write_text(result.stderr)
    return result


for phase, status in (('token', 124), ('post', 124), ('post-committed', 124),
                      ('post-cancel', 130), ('post-supervisor', 125)):
    case = root / phase
    case.mkdir(mode=0o700)
    (case / 'staging').mkdir(mode=0o700)
    (case / 'cache').mkdir(mode=0o700)
    (case / 'asset+build.tar.gz').write_bytes(payload)
    (case / 'remote.json').write_text('[]\n')
    (case / 'receipt.json').write_text(json.dumps(asset) + '\n')
    result = run(case, phase)
    assert result.returncode == status, (phase, result.returncode, result.stderr)
    assert not result.stdout, (phase, 'stopped upload emitted a receipt', result.stdout)
    assert not (case / 'escaped').exists(), (phase, 'upload worker survived its deadline')
    assert not list((case / 'staging').iterdir()), (phase, 'private staging leaked')
    assert (case / 'asset+build.tar.gz').read_bytes() == payload, (phase, 'local bytes changed')
    if phase == 'token':
        assert (case / 'auth').read_text() == 'token\n', 'credential lookup retried'
        assert not (case / 'requests').exists(), 'request followed a credential deadline'
    else:
        assert (case / 'requests').read_text() == 'GET\nPOST\n', (phase, 'request was replayed')
    if phase in ('token', 'post'):
        assert json.loads((case / 'remote.json').read_text()) == []
    else:
        retained = (case / 'remote.json').read_bytes()
        assert json.loads(retained) == [asset]
        assert (case / 'remote.payload').read_bytes() == payload
        recovered = run(case, 'resume')
        assert recovered.returncode == 0, (phase, recovered.stderr)
        assert json.loads(recovered.stdout) == asset, (phase, recovered.stdout)
        assert (case / 'remote.json').read_bytes() == retained, (phase, 'remote evidence changed')
        assert (case / 'remote.payload').read_bytes() == payload, (phase, 'remote bytes changed')
        assert (case / 'requests').read_text() == 'GET\nPOST\nGET\n', (phase, 'resume repeated POST')
        assert not list((case / 'staging').iterdir()), (phase, 'resume staging leaked')
    if phase in ('token', 'post', 'post-committed'):
        assert (case / 'started').read_text() == 'started\n', (phase, 'blocked operation repeated')
print('Upload deadlines: five stopped operations and three byte-verified recoveries passed')
PY
}

test_upload_preserves_interrupted_reads() (
  local phase stop_status status receipt name='asset.tar.gz'
  local payload="$TEMP_DIR/asset.tar.gz" calls="$TEMP_DIR/upload-read.calls"
  export DSR_GH_TOKEN=fixture-token GH_MAX_RETRIES=1 GH_RETRY_DELAY=0
  printf 'authenticated release payload\n' > "$payload"
  receipt=$(jq -nc --arg name "$name" --argjson size "$(wc -c < "$payload")" \
    '{id:42,name:$name,state:"uploaded",size:$size,digest:null}') || return 1
  gh_api() {
    printf 'GET\n' >> "$calls"
    [[ "$phase" != inventory ]] || return "$stop_status"
    jq -s '.' <<< "$receipt"
  }
  gh_download_release_asset() {
    printf 'DOWNLOAD\n' >> "$calls"
    return "$stop_status"
  }
  curl() { printf 'UNEXPECTED POST\n' >> "$calls"; return 91; }
  for phase in inventory download; do
    for stop_status in 2 5 124 125 129 130 131 137 143; do
      : > "$calls"
      status=0
      gh_upload_asset_named 'https://uploads.github.com/repos/owner/repo/releases/9/assets' \
        "$payload" "$name" > "$TEMP_DIR/upload-read.stdout" 2> "$TEMP_DIR/upload-read.stderr" || status=$?
      assert_equals "$stop_status" "$status" "$phase interruption survives upload adapter" || return 1
      [[ ! -s "$TEMP_DIR/upload-read.stdout" ]] || return 1
      if [[ "$phase" == inventory ]]; then
        cmp -s "$calls" <(printf 'GET\n') || return 1
      else
        cmp -s "$calls" <(printf 'GET\nDOWNLOAD\n') || return 1
      fi
    done
  done
)

test_dual_upload_preserves_interruption() (
  local status stop_status phase calls="$TEMP_DIR/dual-stop.calls"
  printf 'release payload\n' > "$TEMP_DIR/payload.tar.gz"
  gh_upload_asset_named() {
    printf '%s\n' "$3" >> "$calls"
    [[ "$phase" != compat || "$3" != tool-1.2.3-linux-amd64.tar.gz ]] || return 0
    return "$stop_status"
  }
  for phase in versioned compat; do
    for stop_status in 5 124 130; do
      : > "$calls"
      status=0
      gh_upload_asset_dual 'https://uploads.github.com/repos/owner/repo/releases/9/assets' \
        "$TEMP_DIR/payload.tar.gz" tool 1.2.3 linux amd64 tar.gz \
        > "$TEMP_DIR/dual-stop.stdout" 2> "$TEMP_DIR/dual-stop.stderr" || status=$?
      assert_equals 5 "$status" "dual upload interruption" || return 1
      if [[ "$phase" == versioned ]]; then
        cmp -s "$calls" <(printf 'tool-1.2.3-linux-amd64.tar.gz\n') || return 1
      else
        cmp -s "$calls" <(printf 'tool-1.2.3-linux-amd64.tar.gz\ntool-linux-amd64.tar.gz\n') || return 1
      fi
    done
  done
)

test_upload_rejects_invalid_auth_deadlines() (
  local asset="$TEMP_DIR/asset" value status
  printf 'payload\n' > "$asset"
  gh() { printf 'auth called\n' >> "$TEMP_DIR/network"; return 1; }
  curl() { printf 'post called\n' >> "$TEMP_DIR/network"; return 1; }
  for value in 0 -1 1s 1.5 1000000 bad; do
    status=0
    GH_API_TIMEOUT="$value" gh_upload_asset_named \
      'https://uploads.github.com/repos/owner/repo/releases/9/assets' "$asset" asset \
      >/dev/null 2>&1 || status=$?
    assert_equals 4 "$status" "invalid upload authentication deadline $value" || return 1
  done
  [[ ! -e "$TEMP_DIR/network" ]]
)

run_upload_deadline_regressions() {
  run_test upload_bounds_credentials_and_transfers test_upload_bounds_credentials_and_transfers
  run_test upload_preserves_interrupted_reads test_upload_preserves_interrupted_reads
  run_test dual_upload_preserves_interruption test_dual_upload_preserves_interruption
  run_test upload_rejects_invalid_auth_deadlines test_upload_rejects_invalid_auth_deadlines
  local scenario status posts downloads
  while read -r scenario status posts downloads; do
    run_test "upload_$scenario" test_release_upload_scenario "$scenario" "$status" "$posts" "$downloads"
  done <<'UPLOAD_DEADLINE_COMPATIBILITY'
fresh 0 1 0
pinned-fresh 0 1 0
pinned-changed 4 0 0
pinned-invalid 4 0 0
existing 0 0 0
legacy 0 0 1
lost-response 0 1 0
retry-503 0 2 0
retry-after 0 2 0
long-cooldown 8 1 0
retry-403-after 0 2 0
retry-403-reset 0 2 0
long-403-cooldown 8 1 0
invalid-403-after 8 1 0
invalid-403-reset 8 1 0
forbidden 3 1 0
unauthorized 3 1 0
unauthorized-with-backoff 3 1 0
forbidden-with-capacity 3 1 0
raced-conflict 7 1 0
no-token 3 0 0
UPLOAD_DEADLINE_COMPATIBILITY
}

test_compare_rejects_missing_args() {
  ! gh_compare "owner/repo" "" "head" 2>/dev/null
  ! gh_compare "owner/repo" "base" "" 2>/dev/null
}

test_tags_rejects_empty_repo() {
  ! gh_tags "" 2>/dev/null
}

test_repo_rejects_empty_repo() {
  ! gh_repo "" 2>/dev/null
}

# ============================================================================
# Tests: Immutable Tag Ruleset Receipts
# ============================================================================

run_immutable_tag_ruleset_scenario() {
  IMMUTABLE_RULESET_SCENARIO="$1"
  IMMUTABLE_RULESET_CALL_LOG="$TEMP_DIR/immutable-ruleset-${1}.calls"
  IMMUTABLE_RULESET_GET_COUNT_FILE="$TEMP_DIR/immutable-ruleset-${1}.count"
  : > "$IMMUTABLE_RULESET_CALL_LOG"
  printf '0\n' > "$IMMUTABLE_RULESET_GET_COUNT_FILE"
  export IMMUTABLE_RULESET_SCENARIO IMMUTABLE_RULESET_CALL_LOG
  export IMMUTABLE_RULESET_GET_COUNT_FILE

  IMMUTABLE_RULESET_OUTPUT=""
  IMMUTABLE_RULESET_STATUS=0
  IMMUTABLE_RULESET_OUTPUT=$(
  gh_api() {
    local endpoint="${1:-}" live_json history_state get_count=0
    printf '%s\n' "$*" >> "$IMMUTABLE_RULESET_CALL_LOG"
    if [[ -n "${IMMUTABLE_RULESET_STOP_AT:-}" &&
          "$(wc -l < "$IMMUTABLE_RULESET_CALL_LOG")" -eq "$IMMUTABLE_RULESET_STOP_AT" ]]; then
      printf '{"partial":"untrusted response from a stopped request"}\n'
      return "$IMMUTABLE_RULESET_STOP_STATUS"
    fi
    live_json='{
      "id":42,
      "name":"Immutable release tags",
      "target":"tag",
      "source_type":"Repository",
      "source":"owner/repo",
      "enforcement":"active",
      "bypass_actors":[],
      "current_user_can_bypass":"never",
      "conditions":{"ref_name":{"include":["refs/tags/v*"],"exclude":[]}},
      "rules":[{"type":"update"},{"type":"deletion"}],
      "node_id":"RRS_test",
      "created_at":"2026-08-01T00:00:00Z",
      "updated_at":"2026-08-02T00:00:00Z",
      "_links":{"self":{"href":"https://api.github.com/repos/owner/repo/rulesets/42"}}
    }'
    case "$IMMUTABLE_RULESET_SCENARIO" in
      bypass)
        live_json=$(jq -c '.bypass_actors = [{actor_id: 7, actor_type: "User", bypass_mode: "always"}]' \
          <<< "$live_json")
        ;;
      redacted)
        live_json=$(jq -c 'del(.bypass_actors)' <<< "$live_json")
        ;;
      caller-bypass)
        live_json=$(jq -c '.current_user_can_bypass = "always"' <<< "$live_json")
        ;;
      caller-bypass-redacted)
        live_json=$(jq -c 'del(.current_user_can_bypass)' <<< "$live_json")
        ;;
      missing-update)
        live_json=$(jq -c '.rules = [.rules[] | select(.type != "update")]' \
          <<< "$live_json")
        ;;
      missing-deletion)
        live_json=$(jq -c '.rules = [.rules[] | select(.type != "deletion")]' \
          <<< "$live_json")
        ;;
      inactive)
        live_json=$(jq -c '.enforcement = "evaluate"' <<< "$live_json")
        ;;
      wrong-target)
        live_json=$(jq -c '.target = "branch"' <<< "$live_json")
        ;;
      wrong-source)
        live_json=$(jq -c '.source = "owner/other"' <<< "$live_json")
        ;;
      wrong-include)
        live_json=$(jq -c '.conditions.ref_name.include = ["refs/tags/release-*"]' \
          <<< "$live_json")
        ;;
      nonempty-exclude)
        live_json=$(jq -c '.conditions.ref_name.exclude = ["refs/tags/v0.*"]' \
          <<< "$live_json")
        ;;
    esac
    history_state=$(jq -c \
      'del(.node_id, .created_at, ._links, .current_user_can_bypass) |
       .updated_at = null' <<< "$live_json")
    if [[ "$IMMUTABLE_RULESET_SCENARIO" == "history-mismatch" ]]; then
      history_state=$(jq -c '.rules += [{"type":"creation"}]' <<< "$history_state")
    fi

    case "$endpoint" in
      repos/owner/repo)
        printf '{"id":99,"node_id":"R_repo","full_name":"owner/repo"}\n'
        ;;
      repos/owner/repo/rulesets/42\?includes_parents=false)
        read -r get_count < "$IMMUTABLE_RULESET_GET_COUNT_FILE" || get_count=0
        get_count=$((get_count + 1))
        printf '%s\n' "$get_count" > "$IMMUTABLE_RULESET_GET_COUNT_FILE"
        if [[ "$IMMUTABLE_RULESET_SCENARIO" == "drift" && $get_count -eq 2 ]]; then
          jq -c '.updated_at = "2026-08-03T00:00:00Z"' <<< "$live_json"
        else
          printf '%s\n' "$live_json"
        fi
        ;;
      repos/owner/repo/rulesets/42/history\?per_page=100\&page=1)
        printf '[{"version_id":123,"updated_at":"2026-08-02T00:00:01Z"}]\n'
        ;;
      repos/owner/repo/rulesets/42/history/123)
        jq -nc --argjson state "$history_state" \
          '{version_id:123,updated_at:"2026-08-02T00:00:01Z",state:$state}'
        ;;
      *) return 1 ;;
    esac
  }

  gh_get_immutable_tag_ruleset_receipt owner/repo 99 42 v1.2.3 2>/dev/null
  ) || IMMUTABLE_RULESET_STATUS=$?
}

test_immutable_tag_ruleset_receipt_binds_live_history() {
  run_immutable_tag_ruleset_scenario valid

  [[ $IMMUTABLE_RULESET_STATUS -eq 0 ]] && \
    jq -e '
      .schema == "dsr.github_tag_ruleset_receipt.v1" and
      .repository == {id:99,node_id:"R_repo",full_name:"owner/repo"} and
      .ruleset.history.version_id == 123 and
      .ruleset.policy.conditions.ref_name.include == ["refs/tags/v*"] and
      .ruleset.policy.bypass_actors == [] and
      ([.ruleset.policy.rules[].type] | sort) == ["deletion","update"]
    ' <<< "$IMMUTABLE_RULESET_OUTPUT" >/dev/null 2>&1 && \
    [[ $(wc -l < "$IMMUTABLE_RULESET_CALL_LOG" | tr -d '[:space:]') -eq 5 ]] && \
    ! grep -v -- '--no-cache' "$IMMUTABLE_RULESET_CALL_LOG" | grep -q .
}

test_immutable_tag_ruleset_terminal_status() (
  local IMMUTABLE_RULESET_STOP_AT="$1" IMMUTABLE_RULESET_STOP_STATUS="$2"
  run_immutable_tag_ruleset_scenario valid
  [[ "$IMMUTABLE_RULESET_STATUS" -eq "$IMMUTABLE_RULESET_STOP_STATUS" &&
     -z "$IMMUTABLE_RULESET_OUTPUT" &&
     "$(wc -l < "$IMMUTABLE_RULESET_CALL_LOG")" -eq "$IMMUTABLE_RULESET_STOP_AT" ]]
)

run_strict_verification_interruption_tests() {
  local status phase selected="${1:-all}"
  case "$selected" in all|2|5|124|125|129|130|131|137|143|255) ;; *) return 4 ;; esac
  for status in 2 5 124 125 129 130 131 137 143 255; do
    [[ "$selected" == all || "$selected" == "$status" ]] || continue
    run_test "release_inventory_terminal_$status" test_release_inventory_terminal_status "$status"
    for phase in 1 2 3 4 5; do
      run_test "tag_ruleset_request_${phase}_terminal_$status" \
        test_immutable_tag_ruleset_terminal_status "$phase" "$status"
    done
  done
  run_test release_inventory_interruption_beats_parser_failure \
    test_release_inventory_scenario interrupted-conflict-page 130 2
  run_test tag_ruleset_valid_control test_immutable_tag_ruleset_receipt_binds_live_history
}

test_immutable_tag_ruleset_receipt_rejects_bypass_or_redaction() {
  local scenario
  for scenario in bypass redacted caller-bypass caller-bypass-redacted; do
    run_immutable_tag_ruleset_scenario "$scenario"
    [[ $IMMUTABLE_RULESET_STATUS -ne 0 ]] || return 1
  done
}

test_immutable_tag_ruleset_receipt_rejects_missing_rule_or_drift() {
  local scenario
  for scenario in missing-update missing-deletion inactive wrong-target wrong-source \
    wrong-include nonempty-exclude history-mismatch; do
    run_immutable_tag_ruleset_scenario "$scenario"
    [[ $IMMUTABLE_RULESET_STATUS -ne 0 ]] || return 1
  done
  run_immutable_tag_ruleset_scenario drift
  [[ $IMMUTABLE_RULESET_STATUS -ne 0 ]]
}

test_immutable_tag_ruleset_receipt_rejects_uncovered_tag() {
  local status=0
  gh_get_immutable_tag_ruleset_receipt owner/repo 99 42 v1/foo \
    >/dev/null 2>&1 || status=$?
  [[ $status -eq 4 ]]
}

test_immutable_tag_ruleset_receipt_rejects_identity_mismatch() (
  run_immutable_tag_ruleset_scenario valid
  [[ $IMMUTABLE_RULESET_STATUS -eq 0 ]] || return 1

  gh_api() {
    printf '{"id":100,"node_id":"R_other","full_name":"owner/repo"}\n'
  }
  local status=0
  gh_get_immutable_tag_ruleset_receipt owner/repo 99 42 v1.2.3 \
    >/dev/null 2>&1 || status=$?
  [[ $status -ne 0 ]]
)

# ============================================================================
# Tests: Dispatch Helpers
# ============================================================================

test_resolve_tag_sha_rejects_missing_args() {
  ! gh_resolve_tag_sha "" "v1.2.3" 2>/dev/null
  ! gh_resolve_tag_sha "owner/repo" "" 2>/dev/null
}

test_resolve_tag_sha_commit() (

  gh_api() {
    if [[ "$1" == "repos/owner/repo/git/ref/tags/v1.2.3" ]]; then
      echo '{"object":{"sha":"0123456789abcdef0123456789abcdef01234567","type":"commit"}}'
      return 0
    fi
    echo '{}'
    return 0
  }

  local sha status
  sha=$(gh_resolve_tag_sha "owner/repo" "v1.2.3")
  status=$?

  [[ $status -eq 0 && "$sha" == "0123456789abcdef0123456789abcdef01234567" ]]
)

test_resolve_tag_sha_annotated() (

  gh_api() {
    if [[ "$1" == "repos/owner/repo/git/ref/tags/v1.2.4" ]]; then
      echo '{"object":{"sha":"1111111111111111111111111111111111111111","type":"tag"}}'
      return 0
    fi
    if [[ "$1" == "repos/owner/repo/git/tags/1111111111111111111111111111111111111111" ]]; then
      echo '{"object":{"sha":"2222222222222222222222222222222222222222","type":"commit"}}'
      return 0
    fi
    echo '{}'
    return 0
  }

  local sha status
  sha=$(gh_resolve_tag_sha "owner/repo" "v1.2.4")
  status=$?

  [[ $status -eq 0 && "$sha" == "2222222222222222222222222222222222222222" ]]
)

test_resolve_tag_sha_nested_annotated() (

  gh_api() {
    case "$1" in
      repos/owner/repo/git/ref/tags/v1.2.5)
        echo '{"object":{"sha":"1111111111111111111111111111111111111111","type":"tag"}}'
        ;;
      repos/owner/repo/git/tags/1111111111111111111111111111111111111111)
        echo '{"object":{"sha":"2222222222222222222222222222222222222222","type":"tag"}}'
        ;;
      repos/owner/repo/git/tags/2222222222222222222222222222222222222222)
        echo '{"object":{"sha":"3333333333333333333333333333333333333333","type":"commit"}}'
        ;;
      *) echo '{}' ;;
    esac
  }

  local sha status
  sha=$(gh_resolve_tag_sha "owner/repo" "v1.2.5")
  status=$?

  [[ $status -eq 0 && "$sha" == "3333333333333333333333333333333333333333" ]]
)

test_resolve_tag_sha_rejects_short_sha() (

  gh_api() {
    echo '{"object":{"sha":"abc123","type":"commit"}}'
  }

  ! gh_resolve_tag_sha "owner/repo" "v1.2.6" >/dev/null
  local status=$?

  [[ $status -eq 0 ]]
)

test_resolve_tag_sha_rejects_non_commit_target() (

  gh_api() {
    if [[ "$1" == "repos/owner/repo/git/ref/tags/v1.2.7" ]]; then
      echo '{"object":{"sha":"1111111111111111111111111111111111111111","type":"tag"}}'
    else
      echo '{"object":{"sha":"2222222222222222222222222222222222222222","type":"blob"}}'
    fi
  }

  ! gh_resolve_tag_sha "owner/repo" "v1.2.7" >/dev/null
  local status=$?

  [[ $status -eq 0 ]]
)

test_resolve_tag_sha_read_status() (
  local stopped_status="$1" phase="$2" expected_status="$3"
  local calls="$TEMP_DIR/tag-read-calls" sha status=0 expected_calls=1
  : > "$calls"
  [[ "$phase" != annotated ]] || expected_calls=2

  gh_api() {
    printf '%s\n' "$1" >> "$calls"
    if [[ "$phase" == annotated && "$1" == repos/owner/repo/git/ref/tags/v1.2.3 ]]; then
      printf '{"object":{"sha":"1111111111111111111111111111111111111111","type":"tag"}}\n'
      return 0
    fi
    # A partial but plausible response cannot authorize a commit when the
    # request failed or was interrupted.
    printf '{"object":{"sha":"2222222222222222222222222222222222222222","type":"commit"}}\n'
    return "$stopped_status"
  }

  sha=$(gh_resolve_tag_sha owner/repo v1.2.3) || status=$?
  [[ "$status" -eq "$expected_status" && -z "$sha" &&
     "$(wc -l < "$calls")" -eq "$expected_calls" ]]
)

run_tag_resolution_tests() {
  run_test "resolve_tag_sha_rejects_missing_args" test_resolve_tag_sha_rejects_missing_args
  run_test "resolve_tag_sha_commit" test_resolve_tag_sha_commit
  run_test "resolve_tag_sha_annotated" test_resolve_tag_sha_annotated
  run_test "resolve_tag_sha_nested_annotated" test_resolve_tag_sha_nested_annotated
  run_test "resolve_tag_sha_rejects_short_sha" test_resolve_tag_sha_rejects_short_sha
  run_test "resolve_tag_sha_rejects_non_commit_target" test_resolve_tag_sha_rejects_non_commit_target
  local phase status
  for phase in reference annotated; do
    for status in 2 5 124 125 129 130 131 137 143 255; do
      run_test "resolve_tag_sha_${phase}_interrupted_${status}" \
        test_resolve_tag_sha_read_status "$status" "$phase" "$status"
    done
    for status in 1 8 22 128; do
      run_test "resolve_tag_sha_${phase}_unavailable_${status}" \
        test_resolve_tag_sha_read_status "$status" "$phase" 4
    done
  done
}

test_dispatch_rejects_missing_args() {
  ! gh_repository_dispatch "" "event" 2>/dev/null
  ! gh_repository_dispatch "owner/repo" "" 2>/dev/null
}

test_dispatch_accepts_valid_payload() (

  gh_api() {
    # Stub success for dispatch
    return 0
  }

  local result status
  result=$(gh_repository_dispatch "owner/repo" "dsr_release" '{"tool":"ntm"}' 2>/dev/null)
  status=$?

  [[ $status -eq 0 ]]
)

test_dispatch_fails_on_error_response() (

  gh_api() {
    echo '{"message":"Not Found"}'
    return 0
  }

  local status=0
  gh_repository_dispatch "owner/repo" "dsr_release" '{"tool":"ntm"}' 2>/dev/null || status=$?

  [[ $status -ne 0 ]]
)

test_workflow_reader_stopped_status() (
  local reader="$1" stopped_status="$2" expected_status="$3" result status=0
  gh_api() {
    printf '%s\n' "$1" >> "$TEMP_DIR/workflow.calls"
    # Completed-looking output cannot supersede a failed transport status.
    printf '%s\n' '{"total_count":0,"workflow_runs":[],"jobs":[]}'
    return "$stopped_status"
  }
  if [[ "$reader" == active ]]; then
    result=$(gh_workflow_active_runs owner/repo) || status=$?
  else
    result=$(gh_workflow_jobs owner/repo 123 1) || status=$?
  fi
  [[ "$status" == "$expected_status" && -z "$result" ]] || return 1
  [[ "$(wc -l < "$TEMP_DIR/workflow.calls" | tr -d ' ')" == 1 ]]
)

test_workflow_reader_stopped_later_page() (
  local reader="$1" result status=0
  gh_api() {
    printf '%s\n' "$1" >> "$TEMP_DIR/workflow.calls"
    if [[ "$1" == *'page=1' ]]; then
      if [[ "$reader" == active ]]; then
        jq -nc '{total_count:101,workflow_runs:[range(1;101) |
          {id:.,status:"queued",created_at:"2000-01-01T00:00:00Z"}]}'
      else
        jq -nc '{total_count:101,jobs:[range(1;101) |
          {id:.,run_id:123,run_attempt:1,status:"queued",head_sha:("1"*40)}]}'
      fi
      return 0
    fi
    printf '%s\n' '{"total_count":0,"workflow_runs":[],"jobs":[]}'
    return 139
  }
  if [[ "$reader" == active ]]; then
    result=$(gh_workflow_active_runs owner/repo) || status=$?
  else
    result=$(gh_workflow_jobs owner/repo 123 1) || status=$?
  fi
  [[ "$status" == 5 && -z "$result" ]] || return 1
  [[ "$(wc -l < "$TEMP_DIR/workflow.calls" | tr -d ' ')" == 2 ]] || return 1
  ! grep -q 'status=in_progress\|page=3' "$TEMP_DIR/workflow.calls"
)

test_workflow_inventory_parser_failure() (
  local reader="$1" phase="$2" parser_exit="$3" expected="$4" status=0 output
  gh_api() {
    printf '%s\n' "$1" >> "$TEMP_DIR/workflow.calls"
    printf '%s\n' '{"total_count":0,"workflow_runs":[],"jobs":[]}'
  }
  jq() {
    local filter="${!#}"
    case "$phase:$filter" in
      validation:*'length == 1 and (.[0]'*|merge:*'add | reduce .[]'*|report:*'{total_count:'*)
        # A partial stdout prefix is never an admissible inventory.
        printf '%s\n' '{"total_count":0,"workflow_runs":[],"jobs":[]}'
        return "$parser_exit" ;;
    esac
    command jq "$@"
  }
  if [[ "$reader" == active ]]; then
    output=$(gh_workflow_active_runs owner/repo) || status=$?
  else
    output=$(gh_workflow_jobs owner/repo 123 1) || status=$?
  fi
  [[ "$status" == "$expected" && -z "$output" ]] || return 1
  local requests=1
  [[ "$reader:$phase" != active:report ]] || requests=2
  [[ "$(wc -l < "$TEMP_DIR/workflow.calls")" -eq "$requests" ]]
)

test_exported_workflow_reader_interruption() (
  local status=0
  bash -c 'gh_api() { return 141; }; gh_workflow_active_runs owner/repo' \
    > "$TEMP_DIR/exported.stdout" 2> "$TEMP_DIR/exported.stderr" || status=$?
  [[ "$status" == 5 && ! -s "$TEMP_DIR/exported.stdout" ]]
)

run_workflow_interruption_tests() {
  local reader stopped_status expected_status
  for reader in active jobs; do
    while read -r stopped_status expected_status; do
      run_test "workflow_${reader}_stopped_${stopped_status}" \
        test_workflow_reader_stopped_status "$reader" "$stopped_status" "$expected_status"
    done <<'WORKFLOW_STATUSES'
2 5
5 5
129 5
130 5
131 5
138 5
139 5
141 5
143 5
255 5
8 8
22 8
124 8
125 8
137 8
WORKFLOW_STATUSES
    run_test "workflow_${reader}_stopped_later_page" \
      test_workflow_reader_stopped_later_page "$reader"
    run_test "workflow_${reader}_validator_killed" \
      test_workflow_inventory_parser_failure "$reader" validation 137 5
    run_test "workflow_${reader}_semantic_failure" \
      test_workflow_inventory_parser_failure "$reader" validation 5 8
    run_test "workflow_${reader}_merge_crashed" \
      test_workflow_inventory_parser_failure "$reader" merge 139 5
    run_test "workflow_${reader}_report_interrupted" \
      test_workflow_inventory_parser_failure "$reader" report 141 5
  done
  run_test workflow_exported_interruption test_exported_workflow_reader_interruption
}

# ============================================================================
# Main Test Runner
# ============================================================================

test_publication_authentication_consumers() {
  python3 - "$SRC_DIR/.." "$TEMP_DIR" "$GITHUB_MODULE" <<'PY'
import json
import os
from pathlib import Path
import re
import subprocess
import sys

root, work, module = map(lambda value: Path(value).resolve(), sys.argv[1:])
source = Path(os.environ.get('DSR_TEST_COMMAND_FILE', str(root / 'dsr'))).read_text()
names = ('_release_finalize_execute', 'cmd_release_source_only',
         'cmd_release_verify', 'cmd_repos_sync')
commands = work / 'commands.sh'
commands.write_text('\n'.join(re.search(r'^' + name + r'\(\) \{\n.*?^\}',
                                      source, re.M | re.S).group(0) for name in names))
subprocess.run(['bash', '-n', str(commands)], check=True)
bin_dir = work / 'bin'
bin_dir.mkdir()
(bin_dir / 'gh').write_text('#!' + sys.executable + '\n' + r'''
import json, os, sys
from pathlib import Path
with Path(os.environ['AUTH_CALLS']).open('a') as out:
    out.write(json.dumps(sys.argv[1:]) + '\n')
assert sys.argv[1:] == ['auth', 'status', '--hostname', 'github.com']
sys.exit(int(os.environ['AUTH_STATUS']))
''')
(bin_dir / 'gh').chmod(0o700)

# Only the external credential command is replaced. Each production consumer
# uses the real bounded GitHub adapter and selected-token policy. Unrelated
# lazy modules are unnecessary: these failures must stop before their work.
driver = r'''
set -uo pipefail
source "$AUTH_MODULE"
source "$AUTH_COMMANDS"
source "$AUTH_ROOT/src/release_formulas.sh"
_dsr_require() { :; }
log_info() { printf '%s\n' "$*" >&2; }
log_error() { log_info "$@"; }
JSON_MODE=false
DRY_RUN=false
case "$1" in
  finalize) _release_finalize_execute app 1.2.3 --create-response "$AUTH_CASE/dsr-api-response.ABCDEF12" --no-dispatch ;;
  source) cmd_release_source_only app 1.2.3 --notes-file "$AUTH_CASE/notes.md" --no-dispatch ;;
  repair) cmd_release_verify app 1.2.3 --fix ;;
  formulas) cmd_release_formulas app 1.2.3 --skip-homebrew --push ;;
  repos) cmd_repos_sync ;;
esac
'''
passed = 0
for consumer in ('finalize', 'source', 'repair', 'formulas', 'repos'):
    for label, raw_status, deadline, expected in (
            ('cancel', 2, '10', 5), ('signal', 130, '10', 5),
            ('auth-refusal', 4, '10', 3), ('deadline', 124, '10', 8),
            ('invalid-deadline', 0, '0', 4)):
        case = work / (consumer + '-' + label)
        case.mkdir()
        notes = case / 'notes.md'
        notes.write_text('Reviewed source-only notes.\n')
        registry = case / 'repos.yaml'
        registry.write_text('tools: {}\n')
        calls = case / 'auth.jsonl'
        env = {key: value for key, value in os.environ.items()
               if not key.startswith('BASH_FUNC_') and key not in ('BASH_ENV', 'ENV')}
        env.update(PATH=str(bin_dir) + os.pathsep + env['PATH'],
                   AUTH_MODULE=str(module), AUTH_COMMANDS=str(commands), AUTH_ROOT=str(root),
                   AUTH_CASE=str(case), AUTH_CALLS=str(calls), AUTH_STATUS=str(raw_status),
                   DSR_STATE_DIR=str(case / 'state'), DSR_CACHE_DIR=str(case / 'cache'),
                   DSR_CONFIG_DIR=str(case), DSR_REPOS_FILE=str(registry),
                   DSR_GH_TOKEN='selected-fixture-token', GITHUB_TOKEN='', GH_TOKEN='',
                   GH_API_TIMEOUT=deadline, NO_COLOR='1')
        result = subprocess.run(['bash', '-c', driver, '_', consumer], env=env,
                                capture_output=True, text=True, timeout=20)
        (case / 'stdout').write_text(result.stdout)
        (case / 'stderr').write_text(result.stderr)
        observed = [json.loads(line) for line in calls.read_text().splitlines()] if calls.exists() else []
        expected_calls = [] if label == 'invalid-deadline' else [['auth', 'status', '--hostname', 'github.com']]
        assert result.returncode == expected, (consumer, label, result.returncode, result.stderr)
        assert observed == expected_calls, (consumer, label, observed)
        assert not (case / 'state').exists() and not (case / 'cache').exists(), (consumer, label, 'state created')
        assert registry.read_text() == 'tools: {}\n' and notes.read_text() == 'Reviewed source-only notes.\n'
        assert 'selected-fixture-token' not in result.stdout + result.stderr
        passed += 1
        print('PASS: %s %s refuses before publication/configuration mutation' % (consumer, label), flush=True)
print('Publication authentication consumers: %d passed' % passed, flush=True)
PY
}

main() {
  echo "=== github.sh Tests ==="
  echo ""

  if [[ "${1:-}" == --api-gh-http-only ]]; then
    run_api_gh_http_regressions
    printf 'GitHub CLI HTTP metadata: %s passed, %s failed\n' "$TESTS_PASSED" "$TESTS_FAILED"
    [[ "$TESTS_FAILED" -eq 0 ]]
    exit $?
  fi

  if [[ "${1:-}" == --workflow-interruption-only ]]; then
    run_workflow_interruption_tests
    printf 'Workflow interruptions: %s passed, %s failed\n' "$TESTS_PASSED" "$TESTS_FAILED"
    [[ "$TESTS_FAILED" -eq 0 ]]
    exit $?
  fi

  if [[ "${1:-}" == --tag-resolution-only ]]; then
    run_tag_resolution_tests
    printf 'Tag resolution: %s passed, %s failed\n' "$TESTS_PASSED" "$TESTS_FAILED"
    [[ "$TESTS_FAILED" -eq 0 ]]
    exit $?
  fi

  if [[ "${1:-}" == --publication-auth-only ]]; then
    run_test "publication_authentication_consumers" test_publication_authentication_consumers
    printf 'Publication authentication: %s passed, %s failed\n' "$TESTS_PASSED" "$TESTS_FAILED"
    [[ "$TESTS_FAILED" -eq 0 ]]
    exit $?
  fi

  if [[ "${1:-}" == --cache-identity-only ]]; then
    run_cache_identity_regressions
    printf 'Cache identity: %s passed, %s failed\n' "$TESTS_PASSED" "$TESTS_FAILED"
    [[ "$TESTS_FAILED" -eq 0 ]]
    exit $?
  fi

  if [[ "${1:-}" == --release-notes-only ]]; then
    run_release_notes_regressions
    printf 'Release notes: %s passed, %s failed\n' "$TESTS_PASSED" "$TESTS_FAILED"
    [[ "$TESTS_FAILED" -eq 0 ]]
    exit $?
  fi

  if [[ "${1:-}" == --release-inventory-only ]]; then
    run_release_inventory_tests
    printf 'Release inventories: %s passed, %s failed\n' "$TESTS_PASSED" "$TESTS_FAILED"
    [[ "$TESTS_FAILED" -eq 0 ]]
    exit $?
  fi

  if [[ "${1:-}" == --strict-verification-interruption-only ]]; then
    run_strict_verification_interruption_tests "${2:-all}" || exit $?
    printf 'Strict verification interruptions: %s passed, %s failed\n' "$TESTS_PASSED" "$TESTS_FAILED"
    [[ "$TESTS_FAILED" -eq 0 ]]
    exit $?
  fi

  if [[ "${1:-}" == --api-deadline-only ]]; then
    run_api_deadline_regressions
    printf 'API deadlines and custody: %s passed, %s failed\n' "$TESTS_PASSED" "$TESTS_FAILED"
    [[ "$TESTS_FAILED" -eq 0 ]]
    exit $?
  fi
  if [[ "${1:-}" == --api-retry-only ]]; then
    run_api_retry_regressions
    printf 'API retries: %s passed, %s failed\n' "$TESTS_PASSED" "$TESTS_FAILED"
    [[ "$TESTS_FAILED" -eq 0 ]]
    exit $?
  fi
  if [[ "${1:-}" == --asset-download-http-only ]]; then
    run_download_gh_http_regressions
    run_test "download_bounds_authentication_and_transfers" test_download_bounds_authentication_and_transfers
    printf 'GitHub CLI binary HTTP downloads: %s passed, %s failed\n' "$TESTS_PASSED" "$TESTS_FAILED"
    [[ "$TESTS_FAILED" -eq 0 ]]
    exit $?
  fi
  if [[ "${1:-}" == --asset-download-only ]]; then
    run_test "download_release_asset_uses_authenticated_gh" test_download_release_asset_uses_authenticated_gh
    run_test "download_release_asset_uses_token_curl_fallback" test_download_release_asset_uses_token_curl_fallback
    run_test "download_release_asset_failure_leaves_no_destination" test_download_release_asset_failure_leaves_no_destination
    run_test "download_release_asset_retries_with_fresh_staging_bytes" test_download_release_asset_retries_with_fresh_staging_bytes
    run_asset_download_regressions
    run_test "download_verifies_legacy_uploaded_bytes" test_release_upload_scenario legacy 0 0 1
    run_test "download_rejects_corrupt_legacy_uploaded_bytes" test_release_upload_scenario legacy-corrupt 7 0 1
    run_test "download_exhausts_failed_legacy_verification" test_release_upload_scenario legacy-download-fails 8 0 3
    run_test "download_verifies_receipt_without_digest" test_release_upload_scenario missing-digest 0 1 1
    printf 'Asset downloads: %s passed, %s failed\n' "$TESTS_PASSED" "$TESTS_FAILED"
    [[ "$TESTS_FAILED" -eq 0 ]]
    exit $?
  fi
  if [[ "${1:-}" == --upload-deadline-only ]]; then
    run_upload_deadline_regressions
    printf 'Upload deadlines and recovery: %s passed, %s failed\n' "$TESTS_PASSED" "$TESTS_FAILED"
    [[ "$TESTS_FAILED" -eq 0 ]]
    exit $?
  fi
  if [[ "${1:-}" == --credential-routing-only ]]; then
    run_credential_routing_tests
    printf 'Credential routing: %s passed, %s failed\n' "$TESTS_PASSED" "$TESTS_FAILED"
    [[ "$TESTS_FAILED" -eq 0 ]]
    exit $?
  fi
  if [[ "${1:-}" == --aggregate-upload-only ]]; then
    run_aggregate_upload_tests
    printf 'Aggregate upload: %s passed, %s failed\n' "$TESTS_PASSED" "$TESTS_FAILED"
    [[ "$TESTS_FAILED" -eq 0 ]]
    exit $?
  fi

  echo "Cache Key Generation:"
  run_test "cache_key_simple" test_cache_key_simple
  run_test "cache_key_with_query" test_cache_key_with_query
  run_test "cache_key_safe_chars" test_cache_key_safe_chars
  run_test "cache_key_special_chars" test_cache_key_special_chars

  echo ""
  echo "Cache Operations:"
  run_test "init_cache_creates_dir" test_init_cache_creates_dir
  run_test "set_cache_creates_files" test_set_cache_creates_files
  run_test "set_cache_stores_content" test_set_cache_stores_content
  run_test "set_cache_stores_timestamp" test_set_cache_stores_timestamp
  run_test "set_cache_stores_etag" test_set_cache_stores_etag
  run_test "get_cache_returns_content" test_get_cache_returns_content
  run_test "get_cache_missing_returns_error" test_get_cache_missing_returns_error
  run_test "get_cache_expired_returns_error" test_get_cache_expired_returns_error
  run_test "get_cache_ttl_respected" test_get_cache_ttl_respected
  run_test "get_etag_returns_stored" test_get_etag_returns_stored
  run_test "get_etag_missing_returns_empty" test_get_etag_missing_returns_empty
  run_cache_identity_regressions

  echo ""
  echo "Rate Limit Detection:"
  run_test "rate_limit_detected_message" test_rate_limit_detected_message
  run_test "rate_limit_detected_case_insensitive" test_rate_limit_detected_case_insensitive
  run_test "rate_limit_detected_partial" test_rate_limit_detected_partial
  run_test "rate_limit_not_detected_normal" test_rate_limit_not_detected_normal
  run_test "rate_limit_not_detected_empty" test_rate_limit_not_detected_empty
  run_test "rate_limit_not_detected_unrelated" test_rate_limit_not_detected_unrelated

  echo ""
  echo "Token Validation:"
  run_credential_routing_tests
  run_test "check_token_fails_when_unset" test_check_token_fails_when_unset
  run_test "check_token_passes_when_set" test_check_token_passes_when_set
  run_test "check_token_returns_code_3" test_check_token_returns_code_3

  echo ""
  echo "CLI Check:"
  run_test "gh_check_returns_when_missing" test_gh_check_returns_when_missing

  echo ""
  echo "API Argument Parsing:"
  run_test "api_rejects_empty_endpoint" test_api_rejects_empty_endpoint
  run_test "api_rejects_unknown_option" test_api_rejects_unknown_option
  run_workflow_interruption_tests
  run_test api_complete_request_deadlines test_api_enforces_complete_request_deadlines
  run_test api_rejects_invalid_deadlines_before_credentials test_api_rejects_invalid_deadlines_before_credentials
  run_exported_api_regressions
  run_test "api_retains_original_draft_response" test_api_retains_original_draft_response
  run_test "api_retention_rejects_unsafe_directories_and_operations" test_api_retention_rejects_unsafe_directories_and_operations
  run_test "api_retention_rejects_malformed_or_unrelated_responses" test_api_retention_rejects_malformed_or_unrelated_responses
  run_release_notes_regressions
  run_test "api_no_cache_omits_stale_etag_on_curl_fallback" test_api_no_cache_omits_stale_etag_on_curl_fallback
  run_test "api_no_cache_sends_headers_on_gh_cli" test_api_no_cache_sends_headers_on_gh_cli
  run_test "api_rejects_missing_option_values" test_api_rejects_missing_option_values
  local api_scenario api_status api_attempts
  while read -r api_scenario api_status api_attempts; do
    run_test "api_$api_scenario" test_api_transport_scenario "$api_scenario" "$api_status" "$api_attempts"
  done <<'API_SCENARIOS'
fresh 0 1
conditional-304 0 1
uncached-304 8 1
missing-304 8 1
corrupt-304 8 1
retry-network 0 2
post-network 56 1
retry-503 0 2
post-503 22 1
rate-limit 0 2
retry-after 0 2
long-cooldown 8 1
invalid-cooldown 8 1
exhausted 8 3
not-found 22 1
forbidden 22 1
proxy-200 0 1
interim-200 0 1
proxy-only 8 3
missing-status 8 3
invalid-json 8 1
multiple-json 8 1
empty-get 8 1
delete-204 0 1
mutation-no-etag 0 1
API_SCENARIOS
  run_api_retry_regressions
  run_test "download_release_asset_uses_authenticated_gh" test_download_release_asset_uses_authenticated_gh
  run_test "download_release_asset_uses_token_curl_fallback" test_download_release_asset_uses_token_curl_fallback
  run_test "download_release_asset_failure_leaves_no_destination" test_download_release_asset_failure_leaves_no_destination
  run_test "download_release_asset_retries_with_fresh_staging_bytes" test_download_release_asset_retries_with_fresh_staging_bytes
  run_asset_download_regressions

  echo ""
  echo "Clear Cache:"
  run_test "clear_cache_removes_all" test_clear_cache_removes_all
  run_test "clear_cache_specific_endpoint" test_clear_cache_specific_endpoint

  echo ""
  echo "Configuration:"
  run_test "cache_ttl_default" test_cache_ttl_default
  run_test "cache_ttl_override" test_cache_ttl_override
  run_test "max_retries_default" test_max_retries_default
  run_test "retry_delay_default" test_retry_delay_default

  echo ""
  echo "Function Exports:"
  run_test "exports_gh_api" test_exports_gh_api
  run_test "exports_gh_check" test_exports_gh_check
  run_test "exports_gh_check_token" test_exports_gh_check_token
  run_test "exports_gh_download_release_asset" test_exports_gh_download_release_asset
  run_test "exports_gh_get_immutable_tag_ruleset_receipt" \
    test_exports_gh_get_immutable_tag_ruleset_receipt
  run_test "exports_gh_workflow_runs" test_exports_gh_workflow_runs
  run_test "exports_gh_releases" test_exports_gh_releases
  run_test "exports_gh_create_release" test_exports_gh_create_release
  run_test "exports_gh_clear_cache" test_exports_gh_clear_cache
  run_test "exports_gh_resolve_tag_sha" test_exports_gh_resolve_tag_sha
  run_test "exports_gh_repository_dispatch" test_exports_gh_repository_dispatch

  echo ""
  echo "Argument Validation:"
  run_test "workflow_runs_rejects_empty_repo" test_workflow_runs_rejects_empty_repo
  run_test "releases_rejects_empty_repo" test_releases_rejects_empty_repo
  run_test "latest_release_rejects_empty_repo" test_latest_release_rejects_empty_repo
  run_test "create_release_rejects_missing_tag" test_create_release_rejects_missing_tag
  run_test "upload_asset_rejects_missing_url" test_upload_asset_rejects_missing_url
  run_test "upload_asset_rejects_missing_file" test_upload_asset_rejects_missing_file
  run_test "upload_asset_rejects_nonexistent_file" test_upload_asset_rejects_nonexistent_file
  run_test "upload_asset_encodes_plus_in_filename" test_upload_asset_encodes_plus_in_filename
  run_test "compare_rejects_missing_args" test_compare_rejects_missing_args
  run_test "tags_rejects_empty_repo" test_tags_rejects_empty_repo
  run_test "repo_rejects_empty_repo" test_repo_rejects_empty_repo

  echo ""
  echo "Verified Release Uploads:"
  run_release_inventory_tests
  run_test "upload_rejects_unsafe_inputs_before_auth" test_upload_rejects_unsafe_inputs_before_auth
  run_test "upload_rejects_invalid_retry_configuration" test_upload_rejects_invalid_retry_configuration
  run_test "upload_rejects_source_mutation_during_snapshot" test_upload_rejects_source_mutation_during_snapshot
  run_test "upload_bounds_credentials_and_transfers" test_upload_bounds_credentials_and_transfers
  run_test "upload_preserves_interrupted_reads" test_upload_preserves_interrupted_reads
  run_test "dual_upload_preserves_interruption" test_dual_upload_preserves_interruption
  run_test "upload_rejects_invalid_auth_deadlines" test_upload_rejects_invalid_auth_deadlines
  local scenario expected_status expected_posts expected_downloads
  while read -r scenario expected_status expected_posts expected_downloads; do
    run_test "upload_$scenario" test_release_upload_scenario \
      "$scenario" "$expected_status" "$expected_posts" "$expected_downloads"
  done <<'UPLOAD_SCENARIOS'
fresh 0 1 0
pinned-fresh 0 1 0
pinned-changed 4 0 0
pinned-invalid 4 0 0
existing 0 0 0
paginated 0 0 0
legacy 0 0 1
legacy-corrupt 7 0 1
legacy-download-fails 8 0 3
wrong-existing-digest 7 0 0
wrong-existing-size 7 0 0
starter 7 0 0
duplicate 7 0 0
duplicate-pages 7 0 0
case-only 7 0 0
overlapping-pages 7 0 0
raced-case-only 7 1 0
bad-digest-type 7 0 0
inventory-error 8 0 0
inventory-tail-fails 8 0 0
malformed-inventory 8 0 0
multiple-inventories 8 0 0
lost-response 0 1 0
raced-match 0 1 0
raced-conflict 7 1 0
retry-503 0 2 0
retry-429 0 2 0
retry-403 0 2 0
retry-after 0 2 0
long-cooldown 8 1 0
retry-403-after 0 2 0
retry-403-reset 0 2 0
long-403-cooldown 8 1 0
invalid-403-after 8 1 0
invalid-403-reset 8 1 0
exhausted 8 3 0
starter-after-502 7 1 0
unauthorized 3 1 0
forbidden 3 1 0
unauthorized-with-backoff 3 1 0
forbidden-with-capacity 3 1 0
unconfirmed-422 7 1 0
empty-204 7 1 0
bad-name 7 1 0
bad-size 7 1 0
bad-state 7 1 0
bad-id 7 1 0
bad-digest 7 1 0
missing-digest 0 1 1
malformed-receipt 7 1 0
multiple-receipts 7 1 0
snapshot 0 1 0
no-token 3 0 0
dual-ok 0 2 0
dual-compat-fails 1 2 0
dual-primary-fails 7 1 0
dual-same 0 1 0
UPLOAD_SCENARIOS

  echo ""
  echo "Manifest-bound Aggregate Uploads:"
  run_aggregate_upload_tests

  echo ""
  echo "Immutable Tag Ruleset Receipts:"
  run_strict_verification_interruption_tests
  run_test "immutable_tag_ruleset_receipt_binds_live_history" \
    test_immutable_tag_ruleset_receipt_binds_live_history
  run_test "immutable_tag_ruleset_receipt_rejects_bypass_or_redaction" \
    test_immutable_tag_ruleset_receipt_rejects_bypass_or_redaction
  run_test "immutable_tag_ruleset_receipt_rejects_missing_rule_or_drift" \
    test_immutable_tag_ruleset_receipt_rejects_missing_rule_or_drift
  run_test "immutable_tag_ruleset_receipt_rejects_uncovered_tag" \
    test_immutable_tag_ruleset_receipt_rejects_uncovered_tag
  run_test "immutable_tag_ruleset_receipt_rejects_identity_mismatch" \
    test_immutable_tag_ruleset_receipt_rejects_identity_mismatch

  echo ""
  echo "Dispatch Helpers:"
  run_test "publication_authentication_consumers" test_publication_authentication_consumers
  run_tag_resolution_tests
  run_test "dispatch_rejects_missing_args" test_dispatch_rejects_missing_args
  run_test "dispatch_accepts_valid_payload" test_dispatch_accepts_valid_payload
  run_test "dispatch_fails_on_error_response" test_dispatch_fails_on_error_response

  echo ""
  echo "=== Results ==="
  echo "Tests run:    $TESTS_RUN"
  echo "Tests passed: $TESTS_PASSED"
  echo "Tests skipped: $TESTS_SKIPPED"
  echo "Tests failed: $TESTS_FAILED"

  if [[ $TESTS_FAILED -gt 0 ]]; then
    exit 1
  fi
  exit 0
}

main "$@"
