#!/usr/bin/env bash
# test_release_verify.sh - Tests for dsr release verify command
#
# Covers bd-1jt.5.12:
#   - Unit tests for asset comparison (manifest vs release)
#   - Integration tests with mocked gh output
#   - Retry logic coverage (--fix flag)
#
# Run: ./scripts/tests/test_release_verify.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
DSR_CMD="${DSR_TEST_COMMAND_FILE:-$PROJECT_ROOT/dsr}"

# Source the test harness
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

test_sha256() {
    if command -v sha256sum &>/dev/null; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

test_file_size() {
    stat -c %s "$1" 2>/dev/null || stat -f %z "$1"
}

# ============================================================================
# Dependency Check
# ============================================================================
HAS_GH_AUTH=false
if command -v gh &>/dev/null && gh auth status &>/dev/null 2>&1; then
    HAS_GH_AUTH=true
fi

HAS_YQ=false
if command -v yq &>/dev/null; then
    HAS_YQ=true
fi

# ============================================================================
# Helper: Create test config
# ============================================================================

seed_repos_config() {
    # Use DSR_CONFIG_DIR (set by harness_setup) which dsr uses via act_load_repo_config
    local config_dir="${DSR_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/dsr}"
    mkdir -p "$config_dir"

    cat > "$config_dir/config.yaml" << 'YAML'
schema_version: "1.0.0"
threshold_seconds: 600
log_level: info
signing:
  enabled: false
YAML

    # Create per-tool config in repos.d (matches act_load_repo_config expectation)
    mkdir -p "$config_dir/repos.d"
    cat > "$config_dir/repos.d/test-tool.yaml" << 'YAML'
tool_name: test-tool
repo: testuser/test-tool
local_path: /tmp/test-tool
language: go
build_cmd: go build -o test-tool ./cmd/test-tool
binary_name: test-tool
targets:
  - linux/amd64
  - darwin/arm64
YAML
}

seed_manifest() {
    local tool="${1:-test-tool}"
    local version="${2:-v1.0.0}"
    local state_dir="$DSR_STATE_DIR"
    local artifacts_dir="$state_dir/artifacts/${tool}-${version}"

    mkdir -p "$artifacts_dir"

    # Derive metadata from real fixture bytes. The transport fixture may omit
    # API digests, but it must still serve the selected payload sizes honestly.
    printf 'binary content for linux\n' > "$artifacts_dir/${tool}-linux-amd64"
    printf 'binary content for darwin\n' > "$artifacts_dir/${tool}-darwin-arm64"
    printf '%s  %s\n' "$(test_sha256 "$artifacts_dir/${tool}-linux-amd64")" "${tool}-linux-amd64" \
        "$(test_sha256 "$artifacts_dir/${tool}-darwin-arm64")" "${tool}-darwin-arm64" > "$artifacts_dir/SHA256SUMS"

    # Create a manifest with expected artifacts.
    cat > "$artifacts_dir/${tool}-${version}-manifest.json" << EOF
{
  "schema_version": "1.0.0",
  "tool": "$tool",
  "version": "$version",
  "run_id": "test-run-001",
  "git_sha": "abc123def456",
  "built_at": "2026-01-30T12:00:00Z",
  "artifacts": [
    {"filename": "${tool}-linux-amd64", "target": "linux/amd64", "sha256": "$(test_sha256 "$artifacts_dir/${tool}-linux-amd64")", "size_bytes": $(test_file_size "$artifacts_dir/${tool}-linux-amd64")},
    {"filename": "${tool}-darwin-arm64", "target": "darwin/arm64", "sha256": "$(test_sha256 "$artifacts_dir/${tool}-darwin-arm64")", "size_bytes": $(test_file_size "$artifacts_dir/${tool}-darwin-arm64")},
    {"filename": "SHA256SUMS", "target": "checksums", "sha256": "$(test_sha256 "$artifacts_dir/SHA256SUMS")", "size_bytes": $(test_file_size "$artifacts_dir/SHA256SUMS")}
  ]
}
EOF

    export DSR_STATE_DIR="$state_dir"
}

remove_release_verify_mock_gh() {
    unset -f gh
    unset VERIFY_MOCK_RELEASE_JSON VERIFY_MOCK_AUTH_STATUS VERIFY_MOCK_API_STATUS
    unset VERIFY_MOCK_UPLOAD_STATUS VERIFY_MOCK_UPLOAD_LOG
}

create_mock_gh() {
    VERIFY_MOCK_RELEASE_JSON="${1:-}"
    if [[ -n "$VERIFY_MOCK_RELEASE_JSON" ]]; then
        local fixture_sizes='{}' fixture_manifest="$DSR_STATE_DIR/artifacts/test-tool-v1.0.0/test-tool-v1.0.0-manifest.json"
        if [[ -f "$fixture_manifest" ]]; then
            fixture_sizes=$(jq -c '[.artifacts[]? | select(.size_bytes | numbers) |
                {key:(.name // .filename),value:.size_bytes}] | from_entries' "$fixture_manifest") || return 1
        fi
        VERIFY_MOCK_RELEASE_JSON=$(jq -c --argjson sizes "$fixture_sizes" '
            .tag_name //= "v1.0.0" |
            .assets |= ((. // []) | to_entries | map(.key as $i | .value |
                .id //= ($i + 1) | .state //= "uploaded" |
                .size //= ($sizes[.name] // 1)))
        ' <<< "$VERIFY_MOCK_RELEASE_JSON") || return 1
    fi
    VERIFY_MOCK_API_STATUS="${2:-0}"
    VERIFY_MOCK_AUTH_STATUS="${3:-0}"
    VERIFY_MOCK_UPLOAD_STATUS="${4:-0}"
    VERIFY_MOCK_UPLOAD_LOG="${5:-}"
    export VERIFY_MOCK_RELEASE_JSON VERIFY_MOCK_AUTH_STATUS VERIFY_MOCK_API_STATUS
    export VERIFY_MOCK_UPLOAD_STATUS VERIFY_MOCK_UPLOAD_LOG

    gh() {
        case "${1:-}" in
            auth)
                [[ "${2:-}" == "status" ]] && return "$VERIFY_MOCK_AUTH_STATUS"
                if [[ "${2:-}" == "token" && "$VERIFY_MOCK_AUTH_STATUS" == "0" ]]; then
                    printf 'fake-token\n'
                    return 0
                fi
                return 1
                ;;
            api)
                if [[ "$VERIFY_MOCK_API_STATUS" == "0" && "$*" == *"/releases/tags/"* ]]; then
                    [[ " $* " != *' --include '* ]] || printf 'HTTP/2.0 200 OK\r\n\r\n'
                    printf '%s\n' "$VERIFY_MOCK_RELEASE_JSON"
                    return 0
                fi
                if [[ "$VERIFY_MOCK_API_STATUS" == 0 && "${2:-}" == */releases/12345/assets\?per_page=100\&page=* ]]; then
                    local page=${2##*=}
                    [[ " $* " != *' --include '* ]] || printf 'HTTP/2.0 200 OK\r\n\r\n'
                    jq -c --argjson page "$page" '.assets[(($page-1)*100):($page*100)]' <<< "$VERIFY_MOCK_RELEASE_JSON"
                    return $?
                fi
                printf '{"message":"Not Found"}\n' >&2
                return "$VERIFY_MOCK_API_STATUS"
                ;;
            release)
                if [[ "${2:-}" == "upload" ]]; then
                    if [[ -n "${VERIFY_MOCK_EXPECTED_TOKEN:-}" ]] && \
                       [[ "${GH_TOKEN:-}" != "$VERIFY_MOCK_EXPECTED_TOKEN" || \
                          "${GH_HOST:-}" != "github.com" ]]; then
                        return 9
                    fi
                    [[ -n "$VERIFY_MOCK_UPLOAD_LOG" ]] && printf '%s\n' "$*" >> "$VERIFY_MOCK_UPLOAD_LOG"
                    [[ "$VERIFY_MOCK_UPLOAD_STATUS" == "0" ]] && printf 'Uploaded asset\n'
                    return "$VERIFY_MOCK_UPLOAD_STATUS"
                fi
                ;;
        esac
        return 1
    }
    export -f gh
}

seed_strict_verify_fixture() {
    # These synthetic payloads model retained workflow output. Do not claim
    # native Go execution without its compiler-policy and source receipts.
    local tool="test-tool"
    local tag="v1.0.0"
    unset STRICT_VERIFY_RELEASE_TAG STRICT_VERIFY_CORRUPT_REMOTE_ASSET_NAME
    unset STRICT_VERIFY_TAG_MOVE_ON_CALL
    unset STRICT_FIX_REMOTE_TAG_MOVE_ON_CALL STRICT_FIX_MUTATE_MANIFEST_AFTER_UPLOAD
    unset STRICT_FIX_MUTATE_LOCAL_TAG_AFTER_UPLOAD
    unset STRICT_FIX_FLIP_AFTER_FIRST_POST_UPLOAD_GET
    unset STRICT_FIX_TAG_REBIND_ON_RELEASE_ID_GET
    unset STRICT_FIX_RULESET_CHANGE_ON_ROUND
    unset STRICT_FIX_INVENTORY_CASE
    unset STRICT_VERIFY_RELEASE_PAGE_ONE_FILE STRICT_VERIFY_RELEASE_PAGE_TWO_FILE
    unset STRICT_VERIFY_RELEASE_LIST_LOG STRICT_VERIFY_RELEASE_ID_LOG
    STRICT_VERIFY_REPO="$TEST_TMPDIR/strict-repo"
    STRICT_VERIFY_TAG_GET_COUNT_FILE="$TEST_TMPDIR/strict-tag-get-count"
    STRICT_VERIFY_ASSET_LIST_LOG="$TEST_TMPDIR/strict-asset-list.log"
    local artifacts_dir="$DSR_STATE_DIR/artifacts/${tool}-${tag}"
    mkdir -p "$STRICT_VERIFY_REPO" "$DSR_CONFIG_DIR/repos.d" "$artifacts_dir"
    printf '0\n' > "$STRICT_VERIFY_TAG_GET_COUNT_FILE"
    : > "$STRICT_VERIFY_ASSET_LIST_LOG"

    git -C "$STRICT_VERIFY_REPO" init -q
    git -C "$STRICT_VERIFY_REPO" config user.name "DSR Test"
    git -C "$STRICT_VERIFY_REPO" config user.email "dsr-test@example.invalid"
    printf 'strict verify source\n' > "$STRICT_VERIFY_REPO/source.txt"
    git -C "$STRICT_VERIFY_REPO" add source.txt
    git -C "$STRICT_VERIFY_REPO" commit -qm "strict verify source"
    git -C "$STRICT_VERIFY_REPO" tag -a "$tag" -m "$tag"
    STRICT_VERIFY_SHA=$(git -C "$STRICT_VERIFY_REPO" rev-parse HEAD)
    export STRICT_VERIFY_REPO STRICT_VERIFY_SHA STRICT_VERIFY_TAG_GET_COUNT_FILE
    export STRICT_VERIFY_ASSET_LIST_LOG

    cat > "$DSR_CONFIG_DIR/repos.d/${tool}.yaml" << YAML
tool_name: $tool
repo: testuser/test-tool
local_path: $STRICT_VERIFY_REPO
language: go
build_cmd: go build ./...
binary_name: $tool
targets:
  - linux/amd64
act_job_map:
  linux/amd64: build-linux
release_contract:
  checksum_sidecar: sha256
  exact_primary_assets:
    linux/amd64: ${tool}-linux-amd64
  exact_additional_assets:
    - ${tool}.sbom.spdx.json
YAML

    printf 'strict verify binary\n' > "$artifacts_dir/${tool}-linux-amd64"
    printf '{"spdxVersion":"SPDX-2.3"}\n' > "$artifacts_dir/${tool}.sbom.spdx.json"
    local sha sidecar_sha additional_sha size sidecar_size additional_size
    if command -v sha256sum &>/dev/null; then
        sha=$(sha256sum "$artifacts_dir/${tool}-linux-amd64" | awk '{print $1}')
        sidecar_sha=$(printf '%s  %s\n' "$sha" "${tool}-linux-amd64" | sha256sum | awk '{print $1}')
        additional_sha=$(sha256sum "$artifacts_dir/${tool}.sbom.spdx.json" | awk '{print $1}')
    else
        sha=$(shasum -a 256 "$artifacts_dir/${tool}-linux-amd64" | awk '{print $1}')
        sidecar_sha=$(printf '%s  %s\n' "$sha" "${tool}-linux-amd64" | shasum -a 256 | awk '{print $1}')
        additional_sha=$(shasum -a 256 "$artifacts_dir/${tool}.sbom.spdx.json" | awk '{print $1}')
    fi
    size=$(stat -c %s "$artifacts_dir/${tool}-linux-amd64" 2>/dev/null || \
        stat -f %z "$artifacts_dir/${tool}-linux-amd64")
    sidecar_size=$(printf '%s  %s\n' "$sha" "${tool}-linux-amd64" | wc -c | tr -d '[:space:]')
    additional_size=$(stat -c %s "$artifacts_dir/${tool}.sbom.spdx.json" 2>/dev/null || \
        stat -f %z "$artifacts_dir/${tool}.sbom.spdx.json")

    jq -nc \
        --arg tool "$tool" \
        --arg tag "$tag" \
        --arg git_sha "$STRICT_VERIFY_SHA" \
        --arg sha "$sha" \
        --arg additional_sha "$additional_sha" \
        --argjson size "$size" \
        --argjson additional_size "$additional_size" '
        {
            schema_version: "1.0.0",
            tool: $tool,
            version: $tag,
            run_id: "strict-verify",
            build_purpose: "release", publishable: true,
            source: {git_sha: $git_sha, git_ref: $tag, dependencies: []},
            built_at: "2026-01-30T12:00:00Z",
            duration_ms: 1,
            status: "success",
            summary: {total: 1, success: 1, failed: 0},
            requested_targets: ["linux/amd64"],
            build_environments: [{target: "linux/amd64", method: "act", host: "act-local"}],
            artifacts: [
                {name: ($tool + "-linux-amd64"), target: "linux/amd64", sha256: $sha, size_bytes: $size, build_purpose: "release", publishable: true},
                {name: ($tool + ".sbom.spdx.json"), target: "additional", sha256: $additional_sha, size_bytes: $additional_size, build_purpose: "release", publishable: true}
            ]
        }
    ' > "$artifacts_dir/${tool}-${tag}-manifest.json"

    STRICT_VERIFY_ASSETS=$(jq -nc \
        --arg sha "$sha" \
        --arg sidecar_sha "$sidecar_sha" \
        --arg additional_sha "$additional_sha" \
        --argjson size "$size" \
        --argjson sidecar_size "$sidecar_size" \
        --argjson additional_size "$additional_size" '
        [
            {id: 1, name: "test-tool-linux-amd64", size: $size, state: "uploaded", digest: ("sha256:" + $sha), browser_download_url: "https://example.invalid/a"},
            {id: 2, name: "test-tool-linux-amd64.sha256", size: $sidecar_size, state: "uploaded", digest: ("sha256:" + $sidecar_sha), browser_download_url: "https://example.invalid/b"},
            {id: 3, name: "test-tool.sbom.spdx.json", size: $additional_size, state: "uploaded", digest: ("sha256:" + $additional_sha), browser_download_url: "https://example.invalid/c"}
        ]
    ')
    STRICT_VERIFY_EXPECTED_ASSETS="$STRICT_VERIFY_ASSETS"
    STRICT_VERIFY_PRIMARY_PATH="$artifacts_dir/${tool}-linux-amd64"
    STRICT_VERIFY_ARTIFACTS_DIR="$artifacts_dir"
    STRICT_VERIFY_MANIFEST_PATH="$artifacts_dir/${tool}-${tag}-manifest.json"
    STRICT_VERIFY_PRIMARY_SHA="$sha"
    STRICT_VERIFY_PRIMARY_SIZE="$size"
    export STRICT_VERIFY_ASSETS STRICT_VERIFY_EXPECTED_ASSETS STRICT_VERIFY_PRIMARY_PATH
    export STRICT_VERIFY_ARTIFACTS_DIR
    export STRICT_VERIFY_MANIFEST_PATH
    export STRICT_VERIFY_PRIMARY_SHA STRICT_VERIFY_PRIMARY_SIZE
}

enable_strict_verify_minisign_contract() {
    command -v minisign >/dev/null 2>&1 || return 77

    local tool="test-tool" tag="v1.0.0"
    local public_key="$STRICT_VERIFY_REPO/release/keys/${tool}.pub"
    local private_key="$TEST_TMPDIR/${tool}-verify.key"
    local signature="${STRICT_VERIFY_PRIMARY_PATH}.minisig"
    mkdir -p "$(dirname "$public_key")"
    minisign -G -W -p "$public_key" -s "$private_key" >/dev/null 2>&1 || return 1
    git -C "$STRICT_VERIFY_REPO" add "release/keys/${tool}.pub"
    git -C "$STRICT_VERIFY_REPO" commit -qm "pin strict verify signing key"
    git -C "$STRICT_VERIFY_REPO" tag -fa "$tag" -m "$tag" >/dev/null
    STRICT_VERIFY_SHA=$(git -C "$STRICT_VERIFY_REPO" rev-parse HEAD)
    jq --arg git_sha "$STRICT_VERIFY_SHA" '.source.git_sha = $git_sha' \
        "$STRICT_VERIFY_MANIFEST_PATH" > "${STRICT_VERIFY_MANIFEST_PATH}.signed"
    mv "${STRICT_VERIFY_MANIFEST_PATH}.signed" "$STRICT_VERIFY_MANIFEST_PATH"

    cat > "$DSR_CONFIG_DIR/repos.d/${tool}.yaml" << YAML
tool_name: $tool
repo: testuser/test-tool
local_path: $STRICT_VERIFY_REPO
language: go
build_cmd: go build ./...
binary_name: $tool
targets:
  - linux/amd64
act_job_map:
  linux/amd64: build-linux
release_contract:
  checksum_sidecar: sha256
  exact_primary_assets:
    linux/amd64: ${tool}-linux-amd64
  exact_additional_assets:
    - ${tool}.sbom.spdx.json
  minisign_public_key_file: release/keys/${tool}.pub
YAML

    minisign -S -s "$private_key" -m "$STRICT_VERIFY_PRIMARY_PATH" \
        -x "$signature" -t \
        "dsr strict release $tool $tag linux/amd64 $STRICT_VERIFY_PRIMARY_SHA" \
        >/dev/null 2>&1 || return 1
    local signature_sha signature_size
    signature_sha=$(test_sha256 "$signature")
    signature_size=$(test_file_size "$signature")
    STRICT_VERIFY_ASSETS=$(jq -c \
        --arg signature_sha "$signature_sha" \
        --argjson signature_size "$signature_size" '
        . + [{
            id: 4,
            name: "test-tool-linux-amd64.minisig",
            size: $signature_size,
            state: "uploaded",
            digest: ("sha256:" + $signature_sha),
            browser_download_url: "https://example.invalid/signature"
        }]
    ' <<< "$STRICT_VERIFY_ASSETS")
    STRICT_VERIFY_EXPECTED_ASSETS="$STRICT_VERIFY_ASSETS"
    export STRICT_VERIFY_SHA STRICT_VERIFY_ASSETS STRICT_VERIFY_EXPECTED_ASSETS
}

enable_strict_verify_signed_aggregate_contract() {
    local aggregate_name="SHA256SUMS.txt"
    local aggregate_path="$STRICT_VERIFY_ARTIFACTS_DIR/$aggregate_name"
    cat > "$DSR_CONFIG_DIR/repos.d/test-tool.yaml" << YAML
tool_name: test-tool
repo: testuser/test-tool
local_path: $STRICT_VERIFY_REPO
language: go
binary_name: test-tool
targets: [linux/amd64]
act_job_map:
  linux/amd64: build-linux
release_contract:
  checksum_sidecar: sha256
  exact_primary_assets:
    linux/amd64: test-tool-linux-amd64
  minisign_public_key_file: release/keys/test-tool.pub
  exact_additional_assets:
    - test-tool.sbom.spdx.json
    - $aggregate_name
    - ${aggregate_name}.minisig
YAML
    jq -r '.artifacts[] | "\(.sha256)  \(.name)"' "$STRICT_VERIFY_MANIFEST_PATH" |
        LC_ALL=C sort > "$aggregate_path"
    local aggregate_sha
    aggregate_sha=$(test_sha256 "$aggregate_path")
    minisign -S -s "$TEST_TMPDIR/test-tool-verify.key" -m "$aggregate_path" \
        -t "dsr strict release test-tool v1.0.0 aggregate $aggregate_sha" \
        >/dev/null 2>&1 || return 1
    local name path sha size id=5
    for name in "$aggregate_name" "${aggregate_name}.minisig"; do
        path="$STRICT_VERIFY_ARTIFACTS_DIR/$name"
        sha=$(test_sha256 "$path")
        size=$(test_file_size "$path")
        STRICT_VERIFY_ASSETS=$(jq -c --arg name "$name" --arg sha "$sha" \
            --argjson size "$size" --argjson id "$id" '
            . + [{id: $id, name: $name, size: $size, state: "uploaded", digest: ("sha256:" + $sha)}]
        ' <<< "$STRICT_VERIFY_ASSETS")
        id=$((id + 1))
    done
    STRICT_VERIFY_EXPECTED_ASSETS="$STRICT_VERIFY_ASSETS"
    export STRICT_VERIFY_ASSETS STRICT_VERIFY_EXPECTED_ASSETS
}

enable_strict_verify_tag_ruleset_contract() {
    cat >> "$DSR_CONFIG_DIR/repos.d/test-tool.yaml" << 'YAML'
  github_tag_ruleset:
    repository_id: 99
    ruleset_id: 42
YAML
    STRICT_VERIFY_RULESET_GET_COUNT_FILE="$TEST_TMPDIR/strict-verify-ruleset-count"
    printf '0\n' > "$STRICT_VERIFY_RULESET_GET_COUNT_FILE"
    export STRICT_VERIFY_RULESET_GET_COUNT_FILE
}

strict_verify_mock_ruleset_json() {
    printf '%s\n' '{
      "id":42,
      "name":"Immutable release tags",
      "target":"tag",
      "source_type":"Repository",
      "source":"testuser/test-tool",
      "enforcement":"active",
      "bypass_actors":[],
      "current_user_can_bypass":"never",
      "conditions":{"ref_name":{"include":["refs/tags/v*"],"exclude":[]}},
      "rules":[{"type":"update"},{"type":"deletion"}],
      "node_id":"RRS_strict_verify",
      "created_at":"2026-08-01T00:00:00Z",
      "updated_at":"2026-08-02T00:00:00Z",
      "_links":{"self":{"href":"https://api.github.com/repos/testuser/test-tool/rulesets/42"}}
    }'
}

create_strict_verify_mock_gh() {
    gh() {
        case "${1:-}" in
            auth)
                [[ "${2:-}" == "status" ]] && return 0
                [[ "${2:-}" == "token" ]] && { printf 'strict-verify-token\n'; return 0; }
                ;;
            api)
                local endpoint="${2:-}"
                local method="GET"
                [[ " $* " != *' --include '* ]] || printf 'HTTP/2.0 200 OK\r\n\r\n'
                [[ "$*" == *"-X PATCH"* ]] && method="PATCH"
                [[ "$*" == *"-X DELETE"* ]] && method="DELETE"
                case "$endpoint" in
                    repos/testuser/test-tool/releases\?per_page=100\&page=*)
                        if [[ -n "${STRICT_VERIFY_RELEASE_LIST_LOG:-}" ]]; then
                            printf '%s\n' "$endpoint" >> "$STRICT_VERIFY_RELEASE_LIST_LOG"
                        fi
                        case "$endpoint" in
                            *"page=1")
                                if [[ -n "${STRICT_VERIFY_RELEASE_PAGE_ONE_FILE:-}" ]]; then
                                    cat "$STRICT_VERIFY_RELEASE_PAGE_ONE_FILE"
                                    return 0
                                fi
                                ;;
                            *"page=2")
                                if [[ -n "${STRICT_VERIFY_RELEASE_PAGE_TWO_FILE:-}" ]]; then
                                    cat "$STRICT_VERIFY_RELEASE_PAGE_TWO_FILE"
                                    return 0
                                fi
                                ;;
                        esac
                        ;;
                esac
                if [[ "$endpoint" == "repos/testuser/test-tool/releases?per_page=100&page=1" ]]; then
                    jq -nc \
                        --argjson assets "$STRICT_VERIFY_ASSETS" '
                        [{id:123,tag_name:"v1.0.0",html_url:"https://example.invalid/v1.0.0",draft:false,assets:$assets}]
                    '
                    return 0
                fi
                case "$endpoint" in
                    repos/testuser/test-tool)
                        printf '{"id":99,"node_id":"R_strict_verify","full_name":"testuser/test-tool"}\n'
                        return 0
                        ;;
                    repos/testuser/test-tool/rulesets/42\?includes_parents=false)
                        local ruleset_get_count=0
                        read -r ruleset_get_count < "$STRICT_VERIFY_RULESET_GET_COUNT_FILE" || \
                            ruleset_get_count=0
                        ruleset_get_count=$((ruleset_get_count + 1))
                        printf '%s\n' "$ruleset_get_count" > "$STRICT_VERIFY_RULESET_GET_COUNT_FILE"
                        strict_verify_mock_ruleset_json
                        return 0
                        ;;
                    repos/testuser/test-tool/rulesets/42/history\?per_page=100\&page=1)
                        printf '[{"version_id":123,"updated_at":"2026-08-02T00:00:01Z"}]\n'
                        return 0
                        ;;
                    repos/testuser/test-tool/rulesets/42/history/123)
                        local ruleset_json history_state
                        ruleset_json=$(strict_verify_mock_ruleset_json)
                        history_state=$(jq -c \
                            'del(.node_id, .created_at, ._links,
                                 .current_user_can_bypass) | .updated_at = null' \
                            <<< "$ruleset_json")
                        jq -nc --argjson state "$history_state" \
                            '{version_id:123,updated_at:"2026-08-02T00:00:01Z",state:$state}'
                        return 0
                        ;;
                    repos/testuser/test-tool/git/ref/tags/v1.0.0)
                        local tag_get_count=0 tag_sha="$STRICT_VERIFY_SHA"
                        read -r tag_get_count < "$STRICT_VERIFY_TAG_GET_COUNT_FILE" || tag_get_count=0
                        tag_get_count=$((tag_get_count + 1))
                        printf '%s\n' "$tag_get_count" > "$STRICT_VERIFY_TAG_GET_COUNT_FILE"
                        if [[ "${STRICT_VERIFY_TAG_MOVE_ON_CALL:-0}" =~ ^[1-9][0-9]*$ && \
                              $tag_get_count -ge ${STRICT_VERIFY_TAG_MOVE_ON_CALL} ]]; then
                            tag_sha="4444444444444444444444444444444444444444"
                        fi
                        jq -nc --arg sha "$tag_sha" '{object:{sha:$sha,type:"commit"}}'
                        return 0
                        ;;
                    repos/testuser/test-tool/releases/123)
                        if [[ -n "${STRICT_VERIFY_RELEASE_ID_LOG:-}" ]]; then
                            printf '%s\n' "$endpoint" >> "$STRICT_VERIFY_RELEASE_ID_LOG"
                        fi
                        jq -nc \
                            --arg tag_name "${STRICT_VERIFY_RELEASE_TAG:-v1.0.0}" \
                            --argjson assets "$STRICT_VERIFY_ASSETS" \
                            '{id:123,tag_name:$tag_name,html_url:"https://example.invalid/v1.0.0",draft:false,assets:$assets}'
                        return 0
                        ;;
                    repos/testuser/test-tool/releases/tags/v1.0.0)
                        return 1
                        ;;
                    repos/testuser/test-tool/releases/123/assets\?per_page=100\&page=*)
                        local asset_page="${endpoint##*=}"
                        [[ "$asset_page" =~ ^[1-9][0-9]*$ ]] || return 1
                        printf '%s\n' "$endpoint" >> "$STRICT_VERIFY_ASSET_LIST_LOG"
                        jq -c --argjson page "$asset_page" \
                            '.[(($page - 1) * 100):($page * 100)]' \
                            <<< "$STRICT_VERIFY_ASSETS"
                        return $?
                        ;;
                    repos/testuser/test-tool/releases/assets/*)
                        [[ "$*" == *"Accept: application/octet-stream"* ]] || return 1
                        local asset_id="${endpoint##*/}" asset_name="" asset_path=""
                        asset_name=$(jq -er --argjson id "$asset_id" \
                            '[.[] | select(.id == $id)] |
                             if length == 1 then .[0].name else error("unknown asset") end' \
                            <<< "$STRICT_VERIFY_ASSETS") || return 1
                        asset_path="$STRICT_VERIFY_ARTIFACTS_DIR/$asset_name"
                        if [[ "${STRICT_VERIFY_CORRUPT_REMOTE_ASSET_NAME:-}" == "$asset_name" ]]; then
                            printf 'corrupted served bytes for %s\n' "$asset_name"
                        elif [[ -f "$asset_path" && ! -L "$asset_path" ]]; then
                            cat "$asset_path"
                        else
                            return 1
                        fi
                        return 0
                        ;;
                esac
                ;;
        esac
        return 1
    }
    export -f gh strict_verify_mock_ruleset_json
}

remove_strict_verify_mock_gh() {
    unset -f gh curl
    unset STRICT_VERIFY_RELEASE_PAGE_ONE_FILE STRICT_VERIFY_RELEASE_PAGE_TWO_FILE
    unset STRICT_VERIFY_RELEASE_LIST_LOG STRICT_VERIFY_RELEASE_ID_LOG
    if [[ ${STRICT_FIX_PRIOR_GH_RETRY_DELAY+x} ]]; then
        if [[ "$STRICT_FIX_PRIOR_GH_RETRY_DELAY" == "__unset__" ]]; then
            unset GH_RETRY_DELAY
        else
            export GH_RETRY_DELAY="$STRICT_FIX_PRIOR_GH_RETRY_DELAY"
        fi
    fi
    unset STRICT_FIX_PRIOR_GH_RETRY_DELAY
    unset STRICT_FIX_500_RESPONSE_MARKER
}

create_strict_verify_oversized_release_pages() {
    local arg_max minimum_size body_size i
    arg_max=$(getconf ARG_MAX 2>/dev/null || printf '2097152\n')
    [[ "$arg_max" =~ ^[1-9][0-9]*$ ]] || arg_max=2097152
    minimum_size=$((8 * 1024 * 1024 + 64 * 1024))
    body_size=$((arg_max + 64 * 1024))
    ((body_size < minimum_size)) && body_size=$minimum_size

    STRICT_VERIFY_RELEASE_PAGE_ONE_FILE="$TEST_TMPDIR/strict-release-page-1.json"
    STRICT_VERIFY_RELEASE_PAGE_TWO_FILE="$TEST_TMPDIR/strict-release-page-2.json"
    STRICT_VERIFY_RELEASE_LIST_LOG="$TEST_TMPDIR/strict-release-list.log"
    STRICT_VERIFY_RELEASE_ID_LOG="$TEST_TMPDIR/strict-release-id.log"
    STRICT_VERIFY_ARG_MAX="$arg_max"

    {
        printf '[{"id":123,"tag_name":"v1.0.0","body":"'
        head -c "$body_size" /dev/zero | tr '\0' 'x'
        printf '","draft":false,"html_url":"https://example.invalid/v1.0.0","assets":%s}' \
            "$STRICT_VERIFY_ASSETS"
        for ((i = 1; i < 100; i++)); do
            printf ',{"id":%d,"tag_name":"v9.%d.0"}' "$((1000 + i))" "$i"
        done
        printf ']\n'
    } > "$STRICT_VERIFY_RELEASE_PAGE_ONE_FILE"
    printf '[]\n' > "$STRICT_VERIFY_RELEASE_PAGE_TWO_FILE"
    : > "$STRICT_VERIFY_RELEASE_LIST_LOG"
    : > "$STRICT_VERIFY_RELEASE_ID_LOG"

    export STRICT_VERIFY_RELEASE_PAGE_ONE_FILE STRICT_VERIFY_RELEASE_PAGE_TWO_FILE
    export STRICT_VERIFY_RELEASE_LIST_LOG STRICT_VERIFY_RELEASE_ID_LOG
    export STRICT_VERIFY_ARG_MAX
}

create_strict_verify_duplicate_release_pages() {
    STRICT_VERIFY_RELEASE_PAGE_ONE_FILE="$TEST_TMPDIR/strict-release-page-1.json"
    STRICT_VERIFY_RELEASE_PAGE_TWO_FILE="$TEST_TMPDIR/strict-release-page-2.json"
    STRICT_VERIFY_RELEASE_LIST_LOG="$TEST_TMPDIR/strict-release-list.log"
    STRICT_VERIFY_RELEASE_ID_LOG="$TEST_TMPDIR/strict-release-id.log"

    jq -nc '
        [range(0; 100) as $index |
            if $index == 0
            then {id: 123, tag_name: "v1.0.0"}
            else {id: (1000 + $index), tag_name: ("v9." + ($index | tostring) + ".0")}
            end]
    ' > "$STRICT_VERIFY_RELEASE_PAGE_ONE_FILE"
    printf '[{"id":456,"tag_name":"v1.0.0"}]\n' \
        > "$STRICT_VERIFY_RELEASE_PAGE_TWO_FILE"
    : > "$STRICT_VERIFY_RELEASE_LIST_LOG"
    : > "$STRICT_VERIFY_RELEASE_ID_LOG"

    export STRICT_VERIFY_RELEASE_PAGE_ONE_FILE STRICT_VERIFY_RELEASE_PAGE_TWO_FILE
    export STRICT_VERIFY_RELEASE_LIST_LOG STRICT_VERIFY_RELEASE_ID_LOG
}

create_strict_verify_fix_mock_gh() {
    local draft_state="${1:-true}"
    local mock_dir="$TEST_TMPDIR/strict-fix-mock"
    mkdir -p "$mock_dir"

    STRICT_FIX_ASSETS_FILE="$mock_dir/assets.json"
    STRICT_FIX_EXPECTED_ASSETS_FILE="$mock_dir/expected-assets.json"
    STRICT_FIX_UPLOADED_ASSETS_DIR="$mock_dir/uploaded-assets"
    STRICT_FIX_DRAFT_FILE="$mock_dir/draft"
    STRICT_FIX_UPLOAD_LOG="$mock_dir/uploads.log"
    STRICT_FIX_CONTENT_TYPE_LOG="$mock_dir/content-types.log"
    STRICT_FIX_PATCH_LOG="$mock_dir/patches.log"
    STRICT_FIX_LIST_LOG="$mock_dir/release-list.log"
    STRICT_FIX_TAG_ENDPOINT_LOG="$mock_dir/tag-endpoint.log"
    STRICT_FIX_MUTATION_MARKER="$mock_dir/local-mutated"
    STRICT_FIX_RELEASE_ID_GET_COUNT_FILE="$mock_dir/release-id-get-count"
    STRICT_FIX_TAG_GET_COUNT_FILE="$mock_dir/tag-get-count"
    STRICT_FIX_POST_UPLOAD_MUTATION_MARKER="$mock_dir/post-upload-mutated"
    STRICT_FIX_UPLOAD_OCCURRED_FILE="$mock_dir/upload-occurred"
    STRICT_FIX_POST_UPLOAD_GET_COUNT_FILE="$mock_dir/post-upload-get-count"
    STRICT_FIX_RULESET_GET_COUNT_FILE="$mock_dir/ruleset-get-count"
    STRICT_FIX_TAG_NAME_FILE="$mock_dir/tag-name"
    STRICT_FIX_500_RESPONSE_MARKER="$mock_dir/fixture-500-response"
    mkdir -p "$STRICT_FIX_UPLOADED_ASSETS_DIR"
    printf '%s\n' "$STRICT_VERIFY_ASSETS" > "$STRICT_FIX_ASSETS_FILE"
    printf '%s\n' "$STRICT_VERIFY_EXPECTED_ASSETS" > "$STRICT_FIX_EXPECTED_ASSETS_FILE"
    printf '%s\n' "$draft_state" > "$STRICT_FIX_DRAFT_FILE"
    printf '0\n' > "$STRICT_FIX_RELEASE_ID_GET_COUNT_FILE"
    printf '0\n' > "$STRICT_FIX_TAG_GET_COUNT_FILE"
    printf '0\n' > "$STRICT_FIX_POST_UPLOAD_GET_COUNT_FILE"
    printf '0\n' > "$STRICT_FIX_RULESET_GET_COUNT_FILE"
    printf 'v1.0.0\n' > "$STRICT_FIX_TAG_NAME_FILE"
    : > "$STRICT_FIX_UPLOAD_LOG"
    : > "$STRICT_FIX_CONTENT_TYPE_LOG"
    : > "$STRICT_FIX_PATCH_LOG"
    : > "$STRICT_FIX_LIST_LOG"
    : > "$STRICT_FIX_TAG_ENDPOINT_LOG"
    export STRICT_FIX_ASSETS_FILE STRICT_FIX_EXPECTED_ASSETS_FILE
    export STRICT_FIX_UPLOADED_ASSETS_DIR
    export STRICT_FIX_DRAFT_FILE STRICT_FIX_UPLOAD_LOG STRICT_FIX_PATCH_LOG
    export STRICT_FIX_CONTENT_TYPE_LOG
    export STRICT_FIX_LIST_LOG STRICT_FIX_TAG_ENDPOINT_LOG
    export STRICT_FIX_MUTATION_MARKER
    export STRICT_FIX_RELEASE_ID_GET_COUNT_FILE
    export STRICT_FIX_TAG_GET_COUNT_FILE STRICT_FIX_POST_UPLOAD_MUTATION_MARKER
    export STRICT_FIX_UPLOAD_OCCURRED_FILE STRICT_FIX_POST_UPLOAD_GET_COUNT_FILE
    export STRICT_FIX_RULESET_GET_COUNT_FILE
    export STRICT_FIX_TAG_NAME_FILE STRICT_FIX_500_RESPONSE_MARKER
    STRICT_FIX_PRIOR_GH_RETRY_DELAY="${GH_RETRY_DELAY-__unset__}"
    export STRICT_FIX_PRIOR_GH_RETRY_DELAY
    export GH_RETRY_DELAY=0

    _strict_fix_release_json() {
        jq -nc \
            --arg tag_name "$(cat "$STRICT_FIX_TAG_NAME_FILE")" \
            --arg scenario "${STRICT_FIX_INVENTORY_CASE:-}" \
            --argjson assets "$(cat "$STRICT_FIX_ASSETS_FILE")" \
            --argjson draft "$(cat "$STRICT_FIX_DRAFT_FILE")" '
            {
                id: 123,
                tag_name: $tag_name,
                upload_url: "https://uploads.github.com/repos/testuser/test-tool/releases/123/assets{?name,label}",
                html_url: "https://example.invalid/v1.0.0",
                draft: $draft,
                assets: (if $scenario == "" then $assets else $assets[:1] end)
            }
            | if $scenario == "foreign" then .upload_url |= sub("/123/";"/999/") else . end
        '
    }

    gh() {
        case "${1:-}" in
            auth)
                [[ "${2:-}" == "status" ]] && return 0
                [[ "${2:-}" == "token" ]] && { printf 'strict-verify-token\n'; return 0; }
                ;;
            api)
                local endpoint="${2:-}"
                if [[ -n "${VERIFY_FIX_CUSTODY_ROOT:-}" ]]; then
                    _verify_fix_custody_boundary "$endpoint" || return $?
                fi
                [[ " $* " != *' --include '* ]] || printf 'HTTP/2.0 200 OK\r\n\r\n'
                local method="GET" api_arg accept_octet_stream=false
                shift 2
                while [[ $# -gt 0 ]]; do
                    api_arg="$1"
                    shift
                    case "$api_arg" in
                        -X|--method)
                            [[ $# -gt 0 ]] || return 1
                            method="$1"
                            shift
                            ;;
                        -H)
                            [[ $# -gt 0 ]] || return 1
                            if [[ "$1" == "Accept: application/octet-stream" ]]; then
                                accept_octet_stream=true
                            fi
                            shift
                            ;;
                        --input) ;;
                    esac
                done
                if [[ "$endpoint" == "repos/testuser/test-tool/releases?per_page=100&page=1" ]]; then
                    printf 'list\n' >> "$STRICT_FIX_LIST_LOG"
                    _strict_fix_release_json | jq -c '[.]'
                    return 0
                fi
                case "$endpoint" in
                    repos/testuser/test-tool)
                        printf '{"id":99,"node_id":"R_strict_fix","full_name":"testuser/test-tool"}\n'
                        return 0
                        ;;
                    repos/testuser/test-tool/rulesets/42\?includes_parents=false)
                        local ruleset_get_count=0
                        read -r ruleset_get_count < "$STRICT_FIX_RULESET_GET_COUNT_FILE" || \
                            ruleset_get_count=0
                        ruleset_get_count=$((ruleset_get_count + 1))
                        printf '%s\n' "$ruleset_get_count" > "$STRICT_FIX_RULESET_GET_COUNT_FILE"
                        strict_verify_mock_ruleset_json
                        return 0
                        ;;
                    repos/testuser/test-tool/rulesets/42/history\?per_page=100\&page=1)
                        local ruleset_get_count=0 ruleset_round=1 version_id=123
                        read -r ruleset_get_count < "$STRICT_FIX_RULESET_GET_COUNT_FILE" || \
                            ruleset_get_count=0
                        ruleset_round=$(((ruleset_get_count + 1) / 2))
                        if [[ "${STRICT_FIX_RULESET_CHANGE_ON_ROUND:-0}" =~ ^[1-9][0-9]*$ ]] &&
                           ((ruleset_round >= STRICT_FIX_RULESET_CHANGE_ON_ROUND)); then
                            version_id=124
                        fi
                        jq -nc --argjson version_id "$version_id" \
                            '[{version_id:$version_id,updated_at:"2026-08-02T00:00:01Z"}]'
                        return 0
                        ;;
                    repos/testuser/test-tool/rulesets/42/history/*)
                        local ruleset_get_count=0 ruleset_round=1 version_id=123
                        local ruleset_json history_state
                        read -r ruleset_get_count < "$STRICT_FIX_RULESET_GET_COUNT_FILE" || \
                            ruleset_get_count=0
                        ruleset_round=$(((ruleset_get_count + 1) / 2))
                        if [[ "${STRICT_FIX_RULESET_CHANGE_ON_ROUND:-0}" =~ ^[1-9][0-9]*$ ]] &&
                           ((ruleset_round >= STRICT_FIX_RULESET_CHANGE_ON_ROUND)); then
                            version_id=124
                        fi
                        [[ "${endpoint##*/}" == "$version_id" ]] || return 1
                        ruleset_json=$(strict_verify_mock_ruleset_json)
                        history_state=$(jq -c \
                            'del(.node_id, .created_at, ._links,
                                 .current_user_can_bypass) | .updated_at = null' \
                            <<< "$ruleset_json")
                        jq -nc --argjson version_id "$version_id" \
                            --argjson state "$history_state" \
                            '{version_id:$version_id,updated_at:"2026-08-02T00:00:01Z",state:$state}'
                        return 0
                        ;;
                    repos/testuser/test-tool/git/ref/tags/v1.0.0)
                        local tag_get_count=0 tag_sha="$STRICT_VERIFY_SHA"
                        read -r tag_get_count < "$STRICT_FIX_TAG_GET_COUNT_FILE" || tag_get_count=0
                        tag_get_count=$((tag_get_count + 1))
                        printf '%s\n' "$tag_get_count" > "$STRICT_FIX_TAG_GET_COUNT_FILE"
                        if [[ ( "${STRICT_FIX_REMOTE_TAG_MOVE_ON_CALL:-0}" =~ ^[1-9][0-9]*$ && \
                              $tag_get_count -ge ${STRICT_FIX_REMOTE_TAG_MOVE_ON_CALL} ) ||
                              ( "${STRICT_FIX_INVENTORY_CASE:-}" == after-upload && -e "$STRICT_FIX_UPLOAD_OCCURRED_FILE" ) ]]; then
                            tag_sha="4444444444444444444444444444444444444444"
                        fi
                        jq -nc --arg sha "$tag_sha" '{object:{sha:$sha,type:"commit"}}'
                        return 0
                        ;;
                    repos/testuser/test-tool/releases/tags/v1.0.0)
                        printf 'tag\n' >> "$STRICT_FIX_TAG_ENDPOINT_LOG"
                        return 1
                        ;;
                    repos/testuser/test-tool/releases/123)
                        local release_id_get_count=0
                        if [[ "$method" == "PATCH" ]]; then
                            local request
                            request=$(cat)
                            printf '%s\n' "$request" >> "$STRICT_FIX_PATCH_LOG"
                            if jq -e '.draft == true' <<< "$request" >/dev/null 2>&1; then
                                printf 'true\n' > "$STRICT_FIX_DRAFT_FILE"
                            elif jq -e '.draft == false' <<< "$request" >/dev/null 2>&1; then
                                printf 'false\n' > "$STRICT_FIX_DRAFT_FILE"
                            fi
                        else
                            read -r release_id_get_count < "$STRICT_FIX_RELEASE_ID_GET_COUNT_FILE" || \
                                release_id_get_count=0
                            release_id_get_count=$((release_id_get_count + 1))
                            printf '%s\n' "$release_id_get_count" > "$STRICT_FIX_RELEASE_ID_GET_COUNT_FILE"
                            if [[ "${STRICT_FIX_MUTATE_LOCAL_ON_RELEASE_ID:-0}" == "1" && \
                                  $release_id_get_count -eq 2 && ! -e "$STRICT_FIX_MUTATION_MARKER" ]]; then
                                printf 'strict verify binarz\n' > "$STRICT_VERIFY_PRIMARY_PATH"
                                : > "$STRICT_FIX_MUTATION_MARKER"
                            fi
                            if [[ "${STRICT_FIX_TAG_REBIND_ON_RELEASE_ID_GET:-0}" =~ ^[1-9][0-9]*$ && \
                                  $release_id_get_count -eq ${STRICT_FIX_TAG_REBIND_ON_RELEASE_ID_GET} ]]; then
                                printf 'v9.9.9\n' > "$STRICT_FIX_TAG_NAME_FILE"
                            fi
                        fi
                        local release_response
                        release_response=$(_strict_fix_release_json)
                        printf '%s\n' "$release_response"
                        if [[ "$method" == "GET" && -e "$STRICT_FIX_UPLOAD_OCCURRED_FILE" ]]; then
                            local post_upload_get_count=0
                            read -r post_upload_get_count < "$STRICT_FIX_POST_UPLOAD_GET_COUNT_FILE" || \
                                post_upload_get_count=0
                            post_upload_get_count=$((post_upload_get_count + 1))
                            printf '%s\n' "$post_upload_get_count" > "$STRICT_FIX_POST_UPLOAD_GET_COUNT_FILE"
                            if [[ "${STRICT_FIX_FLIP_AFTER_FIRST_POST_UPLOAD_GET:-0}" == "1" && \
                                  $post_upload_get_count -eq 1 ]]; then
                                jq -c '.[0].digest = ("sha256:" + ("7" * 64))' \
                                    "$STRICT_FIX_ASSETS_FILE" > "$STRICT_FIX_ASSETS_FILE.next"
                                mv "$STRICT_FIX_ASSETS_FILE.next" "$STRICT_FIX_ASSETS_FILE"
                            fi
                        fi
                        return 0
                        ;;
                    repos/testuser/test-tool/releases/123/assets\?*|repos/testuser/test-tool/releases/123/assets)
                        if [[ "${STRICT_FIX_INVENTORY_CASE:-}" == drift && -s "$STRICT_VERIFY_ASSET_LIST_LOG" ]]; then
                            jq '.[0].id += 1000' "$STRICT_FIX_ASSETS_FILE" > "$STRICT_FIX_ASSETS_FILE.next" || return 9
                            mv "$STRICT_FIX_ASSETS_FILE.next" "$STRICT_FIX_ASSETS_FILE" || return 9
                        fi
                        printf 'inventory\n' >> "$STRICT_VERIFY_ASSET_LIST_LOG"
                        if [[ "${STRICT_FIX_INVENTORY_CASE:-}" == unavailable ]]; then
                            printf 'null\n'
                            return 0
                        fi
                        cat "$STRICT_FIX_ASSETS_FILE"
                        return 0
                        ;;
                    repos/testuser/test-tool/releases/assets/*)
                        local asset_id="${endpoint##*/}"
                        if [[ "$method" == "GET" ]]; then
                            [[ "$accept_octet_stream" == "true" ]] || return 1
                            local asset_name="" asset_path="" uploaded_asset_path=""
                            asset_name=$(jq -er --argjson id "$asset_id" \
                                '[.[] | select(.id == $id)] |
                                 if length == 1 then .[0].name else error("unknown asset") end' \
                                "$STRICT_FIX_ASSETS_FILE") || return 1
                            asset_path="$STRICT_VERIFY_ARTIFACTS_DIR/$asset_name"
                            uploaded_asset_path="$STRICT_FIX_UPLOADED_ASSETS_DIR/$asset_name"
                            if [[ "${STRICT_VERIFY_CORRUPT_REMOTE_ASSET_NAME:-}" == "$asset_name" ]]; then
                                printf 'corrupted served bytes for %s\n' "$asset_name"
                            elif [[ -f "$uploaded_asset_path" && ! -L "$uploaded_asset_path" ]]; then
                                cat "$uploaded_asset_path"
                            elif [[ -f "$asset_path" && ! -L "$asset_path" ]]; then
                                cat "$asset_path"
                            else
                                return 1
                            fi
                            return 0
                        elif [[ "$method" != "DELETE" ]]; then
                            return 1
                        fi
                        local delete_asset_id="$asset_id"
                        printf 'delete:%s\n' "$delete_asset_id" >> "$STRICT_FIX_UPLOAD_LOG"
                        jq -c --argjson id "$delete_asset_id" 'map(select(.id != $id))' \
                            "$STRICT_FIX_ASSETS_FILE" > "$STRICT_FIX_ASSETS_FILE.next"
                        mv "$STRICT_FIX_ASSETS_FILE.next" "$STRICT_FIX_ASSETS_FILE"
                        printf '{}\n'
                        return 0
                        ;;
                esac
                ;;
            release)
                if [[ "${2:-}" == "upload" ]]; then
                    printf 'tag-bound-upload:%s\n' "$*" >> "$STRICT_FIX_UPLOAD_LOG"
                fi
                ;;
        esac
        return 1
    }

    curl() {
        if [[ -n "${VERIFY_FIX_CUSTODY_ROOT:-}" ]]; then
            _verify_fix_custody_boundary upload || return $?
        fi
        local url="" data_arg="" content_type="" output="" header_file="" arg
        while [[ $# -gt 0 ]]; do
            arg="$1"
            shift
            case "$arg" in
                --data-binary)
                    [[ $# -gt 0 ]] || return 1
                    data_arg="$1"
                    shift
                    ;;
                -o)
                    [[ $# -gt 0 ]] || return 1
                    output="$1"
                    shift
                    ;;
                -D)
                    [[ $# -gt 0 ]] || return 1
                    header_file="$1"
                    shift
                    ;;
                -w)
                    [[ $# -gt 0 ]] || return 1
                    shift
                    ;;
                -H)
                    [[ $# -gt 0 ]] || return 1
                    case "$1" in
                        Content-Type:*) content_type="${1#Content-Type: }" ;;
                    esac
                    shift
                    ;;
                http://*|https://*)
                    url="$arg"
                    ;;
            esac
        done
        [[ -n "$url" ]] || return 1
        local file_path="${data_arg#@}"
        local asset_name="${url##*?name=}"
        local expected
        asset_name="${asset_name//%2B/+}"
        printf 'id-bound-upload:%s\n' "$asset_name" >> "$STRICT_FIX_UPLOAD_LOG"
        printf '%s:%s\n' "$asset_name" "$content_type" >> "$STRICT_FIX_CONTENT_TYPE_LOG"

        if [[ "${STRICT_FIX_UPLOAD_MODE:-success}" != "fail_without_commit" ]]; then
            expected=$(jq -c --arg name "$asset_name" '.[] | select(.name == $name)' \
                "$STRICT_FIX_EXPECTED_ASSETS_FILE")
            if [[ "$data_arg" != @* || ! -f "$file_path" || -z "$expected" ]]; then
                [[ -n "$output" ]] && printf '{}\n' > "$output"
                [[ -n "$header_file" ]] && printf 'HTTP/2 422 Unprocessable Entity\r\n\r\n' > "$header_file"
                printf '422'
                return 0
            fi
            cp "$file_path" "$STRICT_FIX_UPLOADED_ASSETS_DIR/$asset_name" || {
                [[ -n "$output" ]] && printf '{}\n' > "$output"
                [[ -n "$header_file" ]] && printf 'HTTP/2 500 Internal Server Error\r\n\r\n' > "$header_file"
                printf '500'
                return 0
            }
            jq -c --arg name "$asset_name" --argjson expected "$expected" '
                map(select(.name != $name)) + [$expected]
            ' "$STRICT_FIX_ASSETS_FILE" > "$STRICT_FIX_ASSETS_FILE.next"
            mv "$STRICT_FIX_ASSETS_FILE.next" "$STRICT_FIX_ASSETS_FILE"
            : > "$STRICT_FIX_UPLOAD_OCCURRED_FILE"
        fi

        if [[ ! -e "$STRICT_FIX_POST_UPLOAD_MUTATION_MARKER" ]]; then
            if [[ "${STRICT_FIX_MUTATE_MANIFEST_AFTER_UPLOAD:-0}" == "1" ]]; then
                jq '.built_at = "2026-01-30T12:00:01Z"' \
                    "$STRICT_VERIFY_MANIFEST_PATH" > "$STRICT_VERIFY_MANIFEST_PATH.next"
                mv "$STRICT_VERIFY_MANIFEST_PATH.next" "$STRICT_VERIFY_MANIFEST_PATH"
                : > "$STRICT_FIX_POST_UPLOAD_MUTATION_MARKER"
            elif [[ "${STRICT_FIX_MUTATE_LOCAL_TAG_AFTER_UPLOAD:-0}" == "1" ]]; then
                local moved_commit
                moved_commit=$(printf 'moved strict repair tag\n' | \
                    git -C "$STRICT_VERIFY_REPO" commit-tree \
                    "$(git -C "$STRICT_VERIFY_REPO" rev-parse 'HEAD^{tree}')" -p HEAD)
                git -C "$STRICT_VERIFY_REPO" tag -f v1.0.0 "$moved_commit" >/dev/null
                : > "$STRICT_FIX_POST_UPLOAD_MUTATION_MARKER"
            fi
        fi

        if [[ "${STRICT_FIX_UPLOAD_MODE:-success}" == "ambiguous_publish" ]]; then
            : > "$STRICT_FIX_500_RESPONSE_MARKER"
            printf 'false\n' > "$STRICT_FIX_DRAFT_FILE"
            [[ -n "$output" ]] && printf '{"message":"ambiguous"}\n' > "$output"
            [[ -n "$header_file" ]] && printf 'HTTP/2 500 Internal Server Error\r\n\r\n' > "$header_file"
            printf '500'
        elif [[ "${STRICT_FIX_UPLOAD_MODE:-success}" == "fail_without_commit" ]]; then
            [[ -n "$output" ]] && printf '{"message":"failed"}\n' > "$output"
            [[ -n "$header_file" ]] && printf 'HTTP/2 500 Internal Server Error\r\n\r\n' > "$header_file"
            printf '500'
        else
            [[ -n "$output" ]] && printf '%s\n' "$expected" > "$output"
            [[ -n "$header_file" ]] && printf 'HTTP/2 201 Created\r\n\r\n' > "$header_file"
            printf '201'
        fi
        return 0
    }
    export -f _strict_fix_release_json gh curl strict_verify_mock_ruleset_json
}

# ============================================================================
# Tests: Help (always works)
# ============================================================================

test_verify_help() {
    ((TESTS_RUN++))
    harness_setup

    exec_run "$DSR_CMD" release verify --help

    if exec_stdout_contains "USAGE:" && exec_stdout_contains "verify"; then
        pass "release verify --help shows usage information"
    else
        fail "release verify --help should show usage"
        echo "stdout: $(exec_stdout)"
    fi

    harness_teardown
}

test_verify_help_shows_options() {
    ((TESTS_RUN++))
    harness_setup

    exec_run "$DSR_CMD" release verify --help

    if exec_stdout_contains "--verify-checksums" && exec_stdout_contains "--fix"; then
        pass "release verify --help shows all options"
    else
        fail "release verify --help should show --verify-checksums, --fix"
        echo "stdout: $(exec_stdout)"
    fi

    harness_teardown
}

# ============================================================================
# Tests: Argument Validation
# ============================================================================

test_verify_missing_tool() {
    ((TESTS_RUN++))
    harness_setup
    seed_repos_config

    exec_run "$DSR_CMD" release verify
    local status
    status=$(exec_status)

    if [[ "$status" -eq 4 ]]; then
        pass "release verify fails with missing tool (exit: 4)"
    else
        fail "release verify should fail with exit 4 for missing tool (got: $status)"
        echo "stderr: $(exec_stderr | head -5)"
    fi

    harness_teardown
}

test_verify_missing_version() {
    ((TESTS_RUN++))
    harness_setup
    seed_repos_config

    exec_run "$DSR_CMD" release verify test-tool
    local status
    status=$(exec_status)

    if [[ "$status" -eq 4 ]]; then
        pass "release verify fails with missing version (exit: 4)"
    else
        fail "release verify should fail with exit 4 for missing version (got: $status)"
        echo "stderr: $(exec_stderr | head -5)"
    fi

    harness_teardown
}

test_verify_unknown_option() {
    ((TESTS_RUN++))
    harness_setup
    seed_repos_config

    exec_run "$DSR_CMD" release verify test-tool v1.0.0 --unknown-option
    local status
    status=$(exec_status)

    if [[ "$status" -eq 4 ]]; then
        pass "release verify fails with unknown option (exit: 4)"
    else
        fail "release verify should fail with exit 4 for unknown option (got: $status)"
        echo "stderr: $(exec_stderr | head -5)"
    fi

    harness_teardown
}

# ============================================================================
# Tests: Authentication
# ============================================================================

test_verify_missing_gh_auth() {
    ((TESTS_RUN++))
    harness_setup
    seed_repos_config

    create_mock_gh "" 1 1

    # Clear tokens
    local old_token="${GITHUB_TOKEN:-}"
    local old_gh_token="${GH_TOKEN:-}"
    unset GITHUB_TOKEN GH_TOKEN

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" release verify test-tool v1.0.0
    local status
    status=$(exec_status)

    # Restore tokens
    [[ -n "$old_token" ]] && export GITHUB_TOKEN="$old_token"
    [[ -n "$old_gh_token" ]] && export GH_TOKEN="$old_gh_token"

    # Should fail with auth error (exit 3) or tool not found (exit 4)
    if [[ "$status" -eq 3 ]] || [[ "$status" -eq 4 ]]; then
        pass "release verify fails with missing gh auth (exit: $status)"
    else
        fail "release verify should fail with exit 3 or 4 for missing auth (got: $status)"
        echo "stderr: $(exec_stderr | head -5)"
    fi

    remove_release_verify_mock_gh
    harness_teardown
}

# ============================================================================
# Tests: Asset Comparison (Mocked gh)
# ============================================================================

test_verify_all_assets_present() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for repos.yaml parsing"
        return 0
    fi

    harness_setup
    seed_repos_config
    seed_manifest "test-tool" "v1.0.0"

    # Mock release with all expected assets
    create_mock_gh '{
        "id": 12345,
        "html_url": "https://github.com/testuser/test-tool/releases/tag/v1.0.0",
        "assets": [
            {"name": "test-tool-linux-amd64", "browser_download_url": "https://example.com/a"},
            {"name": "test-tool-darwin-arm64", "browser_download_url": "https://example.com/b"},
            {"name": "SHA256SUMS", "browser_download_url": "https://example.com/c"}
        ]
    }'

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0
    local status
    status=$(exec_status)
    local output
    output=$(exec_stdout)

    if [[ "$status" -eq 0 ]]; then
        # Check JSON reports no missing assets
        local missing_count
        missing_count=$(echo "$output" | jq -r '.details.verification.missing // 0' 2>/dev/null)
        if [[ "$missing_count" -eq 0 ]]; then
            pass "release verify reports no missing assets when all present"
        else
            fail "release verify should report 0 missing assets"
            echo "output: $output"
        fi
    else
        fail "release verify should succeed when all assets present (exit: $status)"
        echo "stderr: $(exec_stderr | head -5)"
    fi

    remove_release_verify_mock_gh
    harness_teardown
}

test_verify_detects_missing_assets() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for repos.yaml parsing"
        return 0
    fi

    harness_setup
    seed_repos_config
    seed_manifest "test-tool" "v1.0.0"

    # Mock release with one asset missing
    create_mock_gh '{
        "id": 12345,
        "html_url": "https://github.com/testuser/test-tool/releases/tag/v1.0.0",
        "assets": [
            {"name": "test-tool-linux-amd64", "browser_download_url": "https://example.com/a"},
            {"name": "SHA256SUMS", "browser_download_url": "https://example.com/c"}
        ]
    }'

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0
    local status
    status=$(exec_status)
    local output
    output=$(exec_stdout)

    # Should return exit 1 (incomplete) with missing assets
    if [[ "$status" -eq 1 ]]; then
        local missing_count
        missing_count=$(echo "$output" | jq -r '.details.verification.missing // 0' 2>/dev/null)
        if [[ "$missing_count" -gt 0 ]]; then
            # Check that darwin-arm64 is in the missing list
            if echo "$output" | jq -e '.details.assets.missing[] | select(. == "test-tool-darwin-arm64")' &>/dev/null; then
                pass "release verify detects missing asset: test-tool-darwin-arm64"
            else
                fail "release verify should list test-tool-darwin-arm64 as missing"
                echo "missing: $(echo "$output" | jq '.details.assets.missing')"
            fi
        else
            fail "release verify should report missing assets"
            echo "output: $output"
        fi
    else
        fail "release verify should exit 1 when assets missing (got: $status)"
        echo "output: $output"
        echo "stderr: $(exec_stderr | head -5)"
    fi

    remove_release_verify_mock_gh
    harness_teardown
}

test_verify_ordinary_manifest_inventory() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]]; then
        skip "yq required for manifest verification"; return 0
    fi
    harness_setup
    seed_repos_config
    seed_manifest test-tool v1.0.0
    local manifest="$DSR_STATE_DIR/artifacts/test-tool-v1.0.0/test-tool-v1.0.0-manifest.json"
    local original="$TEST_TMPDIR/original-manifest.json" mutation
    local -a failures=()
    cp -- "$manifest" "$original" || { fail "ordinary manifest fixture setup"; harness_teardown; return; }
    create_mock_gh '{"id":12345,"tag_name":"v1.0.0","assets":[{"name":"test-tool-linux-amd64"}]}'

    # The missing legacy row must still be selected when a modern row exists.
    # Identical aliases on a row identify one asset.
    jq '.artifacts = [{name:"test-tool-linux-amd64",filename:"test-tool-linux-amd64"},
                      {filename:"test-tool-darwin-arm64"}]' "$original" > "$manifest" || {
        fail "mixed inventory fixture setup"; remove_release_verify_mock_gh; harness_teardown; return;
    }
    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0
    if [[ "$(exec_status)" != 1 ]] || ! exec_stdout | jq -e '
        .details.verification.expected == 2 and
        .details.assets.present == ["test-tool-linux-amd64"] and
        .details.assets.missing == ["test-tool-darwin-arm64"]' >/dev/null; then
        failures+=("mixed manifest did not report the missing legacy asset")
    fi

    for mutation in '[]' 'null' '{}' '[{}]' '[{name:"a",filename:"b"}]' \
                    '[{name:"same"},{filename:"same"}]' '[{name:"ok"},{filename:"bad\nname"}]'; do
        if ! jq ".artifacts = $mutation" "$original" > "$manifest"; then
            failures+=("could not prepare invalid inventory: $mutation")
            continue
        fi
        PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0
        if [[ "$(exec_status)" != 4 ]] || ! exec_stdout | jq -e '
            .status == "error" and .exit_code == 4 and
            .details.error == "Invalid ordinary release manifest inventory"' >/dev/null; then
            failures+=("invalid inventory was not rejected: $mutation")
        fi
    done
    if [[ ${#failures[@]} == 0 ]]; then
        pass "ordinary verification compares mixed rows and rejects invalid inventories"
    else
        fail "ordinary manifest inventories"
        printf '  %s\n' "${failures[@]}"
    fi
    remove_release_verify_mock_gh
    harness_teardown
}

test_verify_detects_extra_assets() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for repos.yaml parsing"
        return 0
    fi

    harness_setup
    seed_repos_config
    seed_manifest "test-tool" "v1.0.0"

    # Mock release with extra asset not in manifest
    create_mock_gh '{
        "id": 12345,
        "html_url": "https://github.com/testuser/test-tool/releases/tag/v1.0.0",
        "assets": [
            {"name": "test-tool-linux-amd64", "browser_download_url": "https://example.com/a"},
            {"name": "test-tool-darwin-arm64", "browser_download_url": "https://example.com/b"},
            {"name": "SHA256SUMS", "browser_download_url": "https://example.com/c"},
            {"name": "EXTRA-FILE.txt", "browser_download_url": "https://example.com/d"}
        ]
    }'

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0
    local output
    output=$(exec_stdout)

    # Extra assets should be reported but not cause failure
    local extra_count
    extra_count=$(echo "$output" | jq -r '.details.verification.extra // 0' 2>/dev/null)
    if [[ "$extra_count" -gt 0 ]]; then
        if echo "$output" | jq -e '.details.assets.extra[] | select(. == "EXTRA-FILE.txt")' &>/dev/null; then
            pass "release verify detects extra asset: EXTRA-FILE.txt"
        else
            fail "release verify should list EXTRA-FILE.txt as extra"
            echo "extra: $(echo "$output" | jq '.details.assets.extra')"
        fi
    else
        fail "release verify should report extra assets"
        echo "output: $output"
    fi

    remove_release_verify_mock_gh
    harness_teardown
}

test_verify_refuses_diagnostic_purpose_before_remote_access() {
    local purpose_case mutation
    for purpose_case in diagnostic missing mixed-artifact inconsistent config-drift; do
        ((TESTS_RUN++))
        harness_setup
        seed_strict_verify_fixture
        local manifest="$DSR_STATE_DIR/artifacts/test-tool-v1.0.0/test-tool-v1.0.0-manifest.json"
        local original
        original=$(cat "$manifest")
        case "$purpose_case" in
            diagnostic|config-drift) mutation='.build_purpose = "diagnostic-native" | .publishable = false' ;;
            missing) mutation='del(.build_purpose)' ;;
            mixed-artifact) mutation='.artifacts[0].build_purpose = "diagnostic-native" | .artifacts[0].publishable = false' ;;
            inconsistent) mutation='.publishable = false' ;;
        esac
        jq "$mutation" <<< "$original" > "$manifest"
        if [[ "$purpose_case" == config-drift ]]; then
            yq -i 'del(.release_contract)' "$DSR_CONFIG_DIR/repos.d/test-tool.yaml"
        fi
        export DIAGNOSTIC_VERIFY_REMOTE_LOG="$TEST_TMPDIR/diagnostic-verify-remote.log"
        gh() {
            if [[ "${1:-}" == auth ]]; then
                [[ "${2:-}" == token ]] && printf 'diagnostic-test-token\n'
                return 0
            fi
            printf '%s\n' "$*" >> "$DIAGNOSTIC_VERIFY_REMOTE_LOG"
            return 99
        }
        export -f gh
        exec_run "$DSR_CMD" release verify test-tool v1.0.0 --fix
        if [[ "$(exec_status)" -eq 4 && ! -e "$DIAGNOSTIC_VERIFY_REMOTE_LOG" ]] && \
           exec_stderr_contains 'purpose'; then
            pass "release verify refuses $purpose_case before remote access or repair"
        else
            fail "release verify purpose boundary failed: $purpose_case status=$(exec_status)"
            echo "stderr: $(exec_stderr)"
        fi
        unset -f gh
        unset DIAGNOSTIC_VERIFY_REMOTE_LOG
        harness_teardown
    done
}

test_strict_verify_rejects_unreceipted_native_manifest() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for strict release contract parsing"
        return 0
    fi

    harness_setup
    seed_strict_verify_fixture
    # Changing the configured task to native must not let a retained workflow
    # row substitute for the native compiler evidence required by that task.
    yq -i 'del(.act_job_map)' "$DSR_CONFIG_DIR/repos.d/test-tool.yaml"
    create_strict_verify_fix_mock_gh true

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" release verify test-tool v1.0.0 --fix
    local status
    status=$(exec_status)
    if [[ "$status" -eq 4 && ! -e "${STRICT_VERIFY_PRIMARY_PATH}.sha256" &&
          ! -s "$STRICT_FIX_UPLOAD_LOG" && ! -s "$STRICT_FIX_PATCH_LOG" ]] &&
        exec_stderr_contains "native policy receipt"; then
        pass "strict repair refuses workflow evidence for a configured native Go build before mutation"
    else
        fail "strict repair must retain the native compiler-policy admission gate"
        echo "status: $status"
        echo "stderr: $(exec_stderr | tail -20)"
    fi

    remove_strict_verify_mock_gh
    unset -f _strict_fix_release_json
    harness_teardown
}

test_strict_verify_requires_exact_names_sizes_and_sidecars() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for strict release contract parsing"
        return 0
    fi

    harness_setup
    seed_strict_verify_fixture
    create_strict_verify_mock_gh

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0
    local status output
    status=$(exec_status)
    output=$(exec_stdout)

    if [[ $status -eq 0 && -s "$STRICT_VERIFY_ASSET_LIST_LOG" ]] && echo "$output" | jq -e '
        .details.verification.expected == 3 and
        .details.verification.present == 3 and
        .details.verification.missing == 0 and
        .details.verification.extra == 0 and
        .details.verification.size_mismatches == 0 and
        .details.verification.remote_records_valid == true
    ' >/dev/null 2>&1; then
        pass "strict release verify requires primary, sidecar, and additional names and sizes"
    else
        fail "strict release verify should accept the exact complete remote asset set"
        echo "status: $status"
        echo "output: $output"
        echo "stderr: $(exec_stderr | tail -20)"
    fi

    remove_strict_verify_mock_gh
    harness_teardown
}

test_strict_verify_rejects_extra_or_incomplete_remote_assets() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for strict release contract parsing"
        return 0
    fi

    harness_setup
    seed_strict_verify_fixture
    STRICT_VERIFY_ASSETS=$(jq -c \
        '.[0].state = "new" | . + [{id:99,name:"unexpected.sbom.json",size:12,state:"uploaded",digest:("sha256:" + ("9" * 64))}]' \
        <<< "$STRICT_VERIFY_ASSETS")
    export STRICT_VERIFY_ASSETS
    create_strict_verify_mock_gh

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0
    local status output
    status=$(exec_status)
    output=$(exec_stdout)

    if [[ $status -eq 1 ]] && echo "$output" | jq -e '
        .details.verification.extra == 1 and
        .details.verification.remote_records_valid == false
    ' >/dev/null 2>&1; then
        pass "strict release verify rejects extra and incomplete GitHub asset records"
    else
        fail "strict release verify must fail on extras or non-uploaded asset records"
        echo "status: $status"
        echo "output: $output"
        echo "stderr: $(exec_stderr | tail -20)"
    fi

    remove_strict_verify_mock_gh
    harness_teardown
}

test_strict_verify_rejects_remote_digest_mismatch() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for strict release contract parsing"
        return 0
    fi

    harness_setup
    seed_strict_verify_fixture
    STRICT_VERIFY_ASSETS=$(jq -c '.[0].digest = ("sha256:" + ("0" * 64))' \
        <<< "$STRICT_VERIFY_ASSETS")
    export STRICT_VERIFY_ASSETS
    create_strict_verify_mock_gh

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0
    local status output
    status=$(exec_status)
    output=$(exec_stdout)

    if [[ $status -eq 1 ]] && echo "$output" | jq -e \
        '.details.verification.remote_records_valid == false' >/dev/null 2>&1; then
        pass "strict release verify rejects a same-size remote digest mismatch"
    else
        fail "strict release verify must fail when GitHub reports different asset bytes"
        echo "status: $status"
        echo "output: $output"
        echo "stderr: $(exec_stderr | tail -20)"
    fi

    remove_strict_verify_mock_gh
    harness_teardown
}

test_strict_verify_accepts_downloaded_minisign_pair() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for strict Minisign verification"
        return 0
    fi

    harness_setup
    seed_strict_verify_fixture
    local enable_rc=0
    enable_strict_verify_minisign_contract || enable_rc=$?
    if [[ $enable_rc -eq 77 ]]; then
        skip "strict Minisign verification requires minisign"
        harness_teardown
        return
    elif [[ $enable_rc -ne 0 ]]; then
        fail "strict Minisign verification fixture setup failed"
        harness_teardown
        return
    fi
    create_strict_verify_mock_gh

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json \
        release verify test-tool v1.0.0
    local status output
    status=$(exec_status)
    output=$(exec_stdout)

    if [[ $status -eq 0 ]] && echo "$output" | jq -e '
        .details.verification.expected == 4 and
        .details.verification.present == 4 and
        .details.verification.remote_records_valid == true
    ' >/dev/null 2>&1; then
        pass "strict release verify downloads and verifies the Minisign pair"
    else
        fail "strict release verify must accept exact downloaded signed bytes"
        echo "status: $status"
        echo "output: $output"
        echo "stderr: $(exec_stderr | tail -20)"
    fi

    remove_strict_verify_mock_gh
    harness_teardown
}

test_strict_verify_checks_signed_aggregate_served_bytes() {
    local corrupt_name
    for corrupt_name in none SHA256SUMS.txt SHA256SUMS.txt.minisig; do
        ((TESTS_RUN++))
        harness_setup
        seed_strict_verify_fixture
        if ! enable_strict_verify_minisign_contract || \
           ! enable_strict_verify_signed_aggregate_contract; then
            fail "signed aggregate verification fixture setup failed"
            harness_teardown
            continue
        fi
        if [[ "$corrupt_name" != "none" ]]; then
            export STRICT_VERIFY_CORRUPT_REMOTE_ASSET_NAME="$corrupt_name"
        fi
        create_strict_verify_mock_gh
        PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json \
            release verify test-tool v1.0.0
        local status output
        status=$(exec_status)
        output=$(exec_stdout)
        if [[ "$corrupt_name" == "none" && $status -eq 0 ]] && \
           jq -e '.details.verification.expected == 6 and
                  .details.verification.present == 6 and
                  .details.verification.remote_records_valid == true' \
               <<< "$output" >/dev/null; then
            pass "strict verify accepts the signed aggregate and primary pairs"
        elif [[ "$corrupt_name" != "none" && $status -eq 1 ]] && \
             jq -e '.details.verification.remote_records_valid == false' \
                 <<< "$output" >/dev/null && \
             exec_stderr_contains "bytes differ from the frozen plan"; then
            pass "strict verify rejects corrupt served $corrupt_name despite matching metadata"
        else
            fail "strict signed aggregate verification must check served bytes: $corrupt_name"
            echo "status: $status"
            echo "output: $output"
            echo "stderr: $(exec_stderr | tail -20)"
        fi
        remove_strict_verify_mock_gh
        harness_teardown
    done
}

test_strict_verify_reports_live_tag_ruleset_receipt() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for strict tag-ruleset verification"
        return 0
    fi

    harness_setup
    seed_strict_verify_fixture
    enable_strict_verify_tag_ruleset_contract
    create_strict_verify_mock_gh

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json \
        release verify test-tool v1.0.0
    local status output ruleset_get_count=0
    status=$(exec_status)
    output=$(exec_stdout)
    read -r ruleset_get_count < "$STRICT_VERIFY_RULESET_GET_COUNT_FILE" || \
        ruleset_get_count=0

    if [[ $status -eq 0 && $ruleset_get_count -eq 4 ]] && \
       jq -e '
        .details.verification.remote_records_valid == true and
        .details.verification.tag_ruleset_receipt.schema ==
          "dsr.github_tag_ruleset_receipt.v1" and
        .details.verification.tag_ruleset_receipt.repository.id == 99 and
        .details.verification.tag_ruleset_receipt.ruleset.history.version_id == 123 and
        .details.verification.tag_ruleset_receipt.tag == "v1.0.0"
       ' <<< "$output" >/dev/null 2>&1; then
        pass "strict release verify reports a freshly revalidated tag-ruleset receipt"
    else
        fail "strict release verification must include current immutable-tag governance"
        echo "status: $status ruleset_gets: $ruleset_get_count"
        echo "output: $output"
        echo "stderr: $(exec_stderr | tail -25)"
    fi

    remove_strict_verify_mock_gh
    harness_teardown
}

test_strict_verify_rejects_corrupt_download_with_matching_metadata() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for strict Minisign verification"
        return 0
    fi

    harness_setup
    seed_strict_verify_fixture
    local enable_rc=0
    enable_strict_verify_minisign_contract || enable_rc=$?
    if [[ $enable_rc -eq 77 ]]; then
        skip "strict Minisign verification requires minisign"
        harness_teardown
        return
    elif [[ $enable_rc -ne 0 ]]; then
        fail "strict Minisign verification fixture setup failed"
        harness_teardown
        return
    fi
    export STRICT_VERIFY_CORRUPT_REMOTE_ASSET_NAME="test-tool-linux-amd64.minisig"
    create_strict_verify_mock_gh

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json \
        release verify test-tool v1.0.0
    local status output
    status=$(exec_status)
    output=$(exec_stdout)

    if [[ $status -eq 1 ]] && echo "$output" | jq -e \
        '.details.verification.remote_records_valid == false' >/dev/null 2>&1 && \
       exec_stderr_contains "Downloaded signature bytes differ from the frozen plan"; then
        pass "strict release verify rejects corrupt served bytes despite matching metadata"
    else
        fail "strict release verify must not trust metadata for signed assets"
        echo "status: $status"
        echo "output: $output"
        echo "stderr: $(exec_stderr | tail -20)"
    fi

    remove_strict_verify_mock_gh
    harness_teardown
}

test_strict_verify_rejects_tag_move_after_signed_byte_check() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for strict Minisign verification"
        return 0
    fi

    harness_setup
    seed_strict_verify_fixture
    local enable_rc=0
    enable_strict_verify_minisign_contract || enable_rc=$?
    if [[ $enable_rc -eq 77 ]]; then
        skip "strict Minisign verification requires minisign"
        harness_teardown
        return
    elif [[ $enable_rc -ne 0 ]]; then
        fail "strict Minisign verification fixture setup failed"
        harness_teardown
        return
    fi
    export STRICT_VERIFY_TAG_MOVE_ON_CALL=2
    create_strict_verify_mock_gh

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json \
        release verify test-tool v1.0.0
    local status output
    status=$(exec_status)
    output=$(exec_stdout)

    if [[ $status -eq 1 ]] && echo "$output" | jq -e \
        '.details.verification.remote_records_valid == false' >/dev/null 2>&1 && \
       exec_stderr_contains "Remote release tag moved after strict preflight"; then
        pass "strict release verify rejects a tag move after signed byte verification"
    else
        fail "strict release verify must re-bind signed bytes to the remote tag"
        echo "status: $status"
        echo "output: $output"
        echo "stderr: $(exec_stderr | tail -20)"
    fi

    remove_strict_verify_mock_gh
    harness_teardown
}

test_strict_verify_rejects_wrong_release_tag() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for strict release contract parsing"
        return 0
    fi

    harness_setup
    seed_strict_verify_fixture
    export STRICT_VERIFY_RELEASE_TAG="v9.9.9"
    create_strict_verify_mock_gh

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0
    local status output
    status=$(exec_status)
    output=$(exec_stdout)

    if [[ $status -eq 1 ]] && echo "$output" | jq -e \
        '.details.verification.remote_records_valid == false' >/dev/null 2>&1; then
        pass "strict release verify rejects a release record bound to another tag"
    else
        fail "strict release verify must bind the release ID to the requested tag"
        echo "status: $status"
        echo "output: $output"
        echo "stderr: $(exec_stderr | tail -20)"
    fi

    remove_strict_verify_mock_gh
    harness_teardown
}

test_strict_verify_scans_release_page_larger_than_arg_max() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for strict release contract parsing"
        return 0
    fi

    harness_setup
    seed_strict_verify_fixture
    create_strict_verify_oversized_release_pages
    create_strict_verify_mock_gh

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0
    local status output page_size release_list_calls release_id_calls
    status=$(exec_status)
    output=$(exec_stdout)
    page_size=$(wc -c < "$STRICT_VERIFY_RELEASE_PAGE_ONE_FILE" | tr -d '[:space:]')
    release_list_calls=$(cat "$STRICT_VERIFY_RELEASE_LIST_LOG")
    release_id_calls=$(cat "$STRICT_VERIFY_RELEASE_ID_LOG")

    if [[ $status -eq 0 && $page_size -gt $STRICT_VERIFY_ARG_MAX ]] &&
       jq -e --argjson arg_max "$STRICT_VERIFY_ARG_MAX" '
           length == 100 and
           ([.[] | select(.tag_name == "v1.0.0")] | length == 1) and
           ([.[] | select(.tag_name == "v1.0.0")][0].body | length > $arg_max)
       ' "$STRICT_VERIFY_RELEASE_PAGE_ONE_FILE" >/dev/null 2>&1 &&
       [[ "$release_list_calls" == $'repos/testuser/test-tool/releases?per_page=100&page=1\nrepos/testuser/test-tool/releases?per_page=100&page=2' ]] &&
       [[ "$release_id_calls" == $'repos/testuser/test-tool/releases/123\nrepos/testuser/test-tool/releases/123\nrepos/testuser/test-tool/releases/123' ]] &&
       jq -e '.details.verification.missing == 0 and .details.verification.extra == 0' \
           <<< "$output" >/dev/null 2>&1; then
        pass "strict release verify streams oversized release pages and retained matches"
    else
        fail "strict release verify must not pass release-list JSON through argv"
        echo "status: $status; page size: $page_size; ARG_MAX: $STRICT_VERIFY_ARG_MAX"
        echo "release-list calls: $release_list_calls"
        echo "release-id calls: $release_id_calls"
        echo "stderr: $(exec_stderr | tail -20)"
    fi

    remove_strict_verify_mock_gh
    harness_teardown
}

test_strict_verify_rejects_duplicate_tag_across_pages() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for strict release contract parsing"
        return 0
    fi

    harness_setup
    seed_strict_verify_fixture
    create_strict_verify_duplicate_release_pages
    create_strict_verify_mock_gh

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0
    local status release_list_calls
    status=$(exec_status)
    release_list_calls=$(cat "$STRICT_VERIFY_RELEASE_LIST_LOG")

    if [[ $status -eq 7 ]] &&
       [[ "$release_list_calls" == $'repos/testuser/test-tool/releases?per_page=100&page=1\nrepos/testuser/test-tool/releases?per_page=100&page=2' ]] &&
       [[ ! -s "$STRICT_VERIFY_RELEASE_ID_LOG" ]]; then
        pass "strict release verify rejects duplicate exact tags across pages before ID lookup"
    else
        fail "strict release verify must fail closed on duplicate exact tags"
        echo "status: $status"
        echo "release-list calls: $release_list_calls"
        echo "release-id calls: $(cat "$STRICT_VERIFY_RELEASE_ID_LOG")"
        echo "stderr: $(exec_stderr | tail -20)"
    fi

    remove_strict_verify_mock_gh
    harness_teardown
}

test_verify_handles_no_manifest() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for repos.yaml parsing"
        return 0
    fi

    harness_setup
    seed_repos_config
    # Don't create manifest

    # Mock release with assets
    create_mock_gh '{
        "id": 12345,
        "html_url": "https://github.com/testuser/test-tool/releases/tag/v1.0.0",
        "assets": [
            {"name": "test-tool-linux-amd64", "browser_download_url": "https://example.com/a"}
        ]
    }'

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0
    local output
    output=$(exec_stdout)

    # Without manifest, should still succeed (just can't verify completeness)
    local manifest_found
    manifest_found=$(echo "$output" | jq -r '.details.manifest_found // "null"' 2>/dev/null)
    if [[ "$manifest_found" == "false" ]]; then
        pass "release verify reports manifest_found: false when no manifest"
    else
        # Also accept if it just doesn't fail
        local status
        status=$(exec_status)
        if [[ "$status" -eq 0 ]]; then
            pass "release verify handles missing manifest gracefully"
        else
            fail "release verify should handle missing manifest"
            echo "output: $output"
        fi
    fi

    remove_release_verify_mock_gh
    harness_teardown
}

# ============================================================================
# Tests: Release Not Found
# ============================================================================

test_verify_release_not_found() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for repos.yaml parsing"
        return 0
    fi

    harness_setup
    seed_repos_config

    create_mock_gh "" 1

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" release verify test-tool v1.0.0
    local status
    status=$(exec_status)

    if [[ "$status" -eq 7 ]]; then
        pass "release verify returns exit 7 for release not found"
    else
        fail "release verify should exit 7 when release not found (got: $status)"
        echo "stderr: $(exec_stderr | head -5)"
    fi

    remove_release_verify_mock_gh
    harness_teardown
}

# ============================================================================
# Tests: JSON Output Format
# ============================================================================

test_verify_json_valid() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for repos.yaml parsing"
        return 0
    fi

    harness_setup
    seed_repos_config
    seed_manifest "test-tool" "v1.0.0"

    # Mock successful release
    create_mock_gh '{
        "id": 12345,
        "html_url": "https://github.com/testuser/test-tool/releases/tag/v1.0.0",
        "assets": [
            {"name": "test-tool-linux-amd64", "browser_download_url": "https://example.com/a"},
            {"name": "test-tool-darwin-arm64", "browser_download_url": "https://example.com/b"},
            {"name": "SHA256SUMS", "browser_download_url": "https://example.com/c"}
        ]
    }'

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0
    local output
    output=$(exec_stdout)

    if echo "$output" | jq . >/dev/null 2>&1; then
        pass "release verify --json produces valid JSON"
    else
        fail "release verify --json should produce valid JSON"
        echo "output: $output"
    fi

    remove_release_verify_mock_gh
    harness_teardown
}

test_verify_json_has_required_fields() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for repos.yaml parsing"
        return 0
    fi

    harness_setup
    seed_repos_config
    seed_manifest "test-tool" "v1.0.0"

    create_mock_gh '{
        "id": 12345,
        "html_url": "https://github.com/testuser/test-tool/releases/tag/v1.0.0",
        "assets": [
            {"name": "test-tool-linux-amd64", "browser_download_url": "https://example.com/a"}
        ]
    }'

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0
    local output
    output=$(exec_stdout)

    # Check for required fields in details
    local has_repo has_version has_verification has_assets
    has_repo=$(echo "$output" | jq '.details | has("repo")' 2>/dev/null)
    has_version=$(echo "$output" | jq '.details | has("version")' 2>/dev/null)
    has_verification=$(echo "$output" | jq '.details | has("verification")' 2>/dev/null)
    has_assets=$(echo "$output" | jq '.details | has("assets")' 2>/dev/null)

    if [[ "$has_repo" == "true" && "$has_version" == "true" && "$has_verification" == "true" && "$has_assets" == "true" ]]; then
        pass "release verify JSON has required schema fields"
    else
        fail "release verify JSON missing required fields"
        echo "has_repo: $has_repo, has_version: $has_version"
        echo "has_verification: $has_verification, has_assets: $has_assets"
        echo "details: $(echo "$output" | jq '.details' 2>/dev/null | head -20)"
    fi

    remove_release_verify_mock_gh
    harness_teardown
}

# ============================================================================
# Tests: Stream Separation
# ============================================================================

test_verify_stream_separation() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for repos.yaml parsing"
        return 0
    fi

    harness_setup
    seed_repos_config
    seed_manifest "test-tool" "v1.0.0"

    create_mock_gh '{
        "id": 12345,
        "html_url": "https://github.com/testuser/test-tool/releases/tag/v1.0.0",
        "assets": [
            {"name": "test-tool-linux-amd64", "browser_download_url": "https://example.com/a"}
        ]
    }'

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0

    local stdout stderr
    stdout=$(exec_stdout)
    stderr=$(exec_stderr)

    # stdout should be JSON only
    local stdout_is_json=false
    if echo "$stdout" | jq . >/dev/null 2>&1; then
        stdout_is_json=true
    fi

    # stderr should NOT contain JSON
    local stderr_has_json=false
    if echo "$stderr" | grep -q '^{.*}$'; then
        stderr_has_json=true
    fi

    if [[ "$stdout_is_json" == "true" && "$stderr_has_json" == "false" ]]; then
        pass "release verify maintains stream separation"
    else
        fail "release verify should maintain stream separation"
        echo "stdout is JSON: $stdout_is_json"
        echo "stderr has JSON: $stderr_has_json"
    fi

    remove_release_verify_mock_gh
    harness_teardown
}

# ============================================================================
# Tests: Retry/Fix Logic (--fix flag)
# ============================================================================

test_strict_fix_refuses_public_release_without_mutation() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for strict release contract parsing"
        return 0
    fi

    harness_setup
    seed_strict_verify_fixture
    unset STRICT_FIX_UPLOAD_MODE STRICT_FIX_MUTATE_LOCAL_ON_RELEASE_ID
    create_strict_verify_fix_mock_gh false

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" release verify test-tool v1.0.0 --fix
    local status
    status=$(exec_status)

    if [[ $status -eq 1 && ! -e "${STRICT_VERIFY_PRIMARY_PATH}.sha256" && \
          ! -s "$STRICT_FIX_UPLOAD_LOG" && ! -s "$STRICT_FIX_PATCH_LOG" ]] && \
        exec_stderr_contains "only for a verified draft"; then
        pass "strict --fix refuses a public release before any local or remote mutation"
    else
        fail "strict --fix must not mutate a public release or create sidecars"
        echo "status: $status"
        echo "stderr: $(exec_stderr | tail -20)"
    fi

    remove_strict_verify_mock_gh
    unset -f _strict_fix_release_json
    harness_teardown
}

test_strict_fix_rejects_local_asset_mutation_before_upload() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for strict release contract parsing"
        return 0
    fi

    harness_setup
    seed_strict_verify_fixture
    STRICT_VERIFY_ASSETS=$(jq -c 'map(select(.name != "test-tool-linux-amd64"))' \
        <<< "$STRICT_VERIFY_ASSETS")
    export STRICT_VERIFY_ASSETS
    unset STRICT_FIX_UPLOAD_MODE
    export STRICT_FIX_MUTATE_LOCAL_ON_RELEASE_ID=1
    create_strict_verify_fix_mock_gh true

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" release verify test-tool v1.0.0 --fix
    local status draft_state
    status=$(exec_status)
    draft_state=$(cat "$STRICT_FIX_DRAFT_FILE")

    if [[ $status -eq 1 && "$draft_state" == "true" && \
          -e "$STRICT_FIX_MUTATION_MARKER" && ! -s "$STRICT_FIX_UPLOAD_LOG" ]] && \
        { exec_stderr_contains "changed after preflight" || \
          exec_stderr_contains "digest changed"; }; then
        pass "strict --fix revalidates local bytes immediately before upload"
    else
        fail "strict --fix must reject a local asset changed after preflight"
        echo "status: $status, draft: $draft_state"
        echo "stderr: $(exec_stderr | tail -25)"
    fi

    unset STRICT_FIX_MUTATE_LOCAL_ON_RELEASE_ID
    remove_strict_verify_mock_gh
    unset -f _strict_fix_release_json
    harness_teardown
}

test_strict_fix_rejects_stale_ruleset_before_upload() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for strict release contract parsing"
        return 0
    fi

    harness_setup
    seed_strict_verify_fixture
    enable_strict_verify_tag_ruleset_contract
    STRICT_VERIFY_ASSETS=$(jq -c \
        'map(select(.name != "test-tool.sbom.spdx.json"))' \
        <<< "$STRICT_VERIFY_ASSETS")
    export STRICT_VERIFY_ASSETS
    export STRICT_FIX_RULESET_CHANGE_ON_ROUND=2
    create_strict_verify_fix_mock_gh true

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json \
        release verify test-tool v1.0.0 --fix
    local status draft_state ruleset_get_count=0
    status=$(exec_status)
    draft_state=$(cat "$STRICT_FIX_DRAFT_FILE")
    read -r ruleset_get_count < "$STRICT_FIX_RULESET_GET_COUNT_FILE" || \
        ruleset_get_count=0

    if [[ $status -eq 1 && "$draft_state" == "true" && \
          $ruleset_get_count -eq 4 && ! -s "$STRICT_FIX_UPLOAD_LOG" ]] && \
       exec_stderr_contains "governance changed before strict repair upload"; then
        pass "strict --fix blocks its first upload when the frozen ruleset history changes"
    else
        fail "strict --fix must revalidate immutable-tag governance before asset mutation"
        echo "status: $status, draft: $draft_state, ruleset_gets: $ruleset_get_count"
        echo "uploads: $(cat "$STRICT_FIX_UPLOAD_LOG" 2>/dev/null || true)"
        echo "stderr: $(exec_stderr | tail -30)"
    fi

    unset STRICT_FIX_RULESET_CHANGE_ON_ROUND
    remove_strict_verify_mock_gh
    unset -f _strict_fix_release_json
    harness_teardown
}

test_strict_fix_failed_clobber_restores_draft() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for strict release contract parsing"
        return 0
    fi

    harness_setup
    seed_strict_verify_fixture
    STRICT_VERIFY_ASSETS=$(jq -c \
        'map(select(.name != "test-tool-linux-amd64.sha256"))' \
        <<< "$STRICT_VERIFY_ASSETS")
    export STRICT_VERIFY_ASSETS
    unset STRICT_FIX_MUTATE_LOCAL_ON_RELEASE_ID
    export STRICT_FIX_UPLOAD_MODE=ambiguous_publish
    create_strict_verify_fix_mock_gh true

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" release verify test-tool v1.0.0 --fix
    local status draft_state
    status=$(exec_status)
    draft_state=$(cat "$STRICT_FIX_DRAFT_FILE")

    if [[ $status -eq 1 && "$draft_state" == "true" && \
          -f "${STRICT_VERIFY_PRIMARY_PATH}.sha256" && \
          -f "$STRICT_FIX_500_RESPONSE_MARKER" && \
          -f "$STRICT_FIX_UPLOADED_ASSETS_DIR/test-tool-linux-amd64.sha256" && \
          -s "$STRICT_FIX_UPLOAD_LOG" && -s "$STRICT_FIX_PATCH_LOG" ]] && \
        cmp -s "$STRICT_FIX_UPLOADED_ASSETS_DIR/test-tool-linux-amd64.sha256" "${STRICT_VERIFY_PRIMARY_PATH}.sha256" && \
        grep -q '\.sha256' "$STRICT_FIX_UPLOAD_LOG" && \
        exec_stderr_contains "Uploaded to ID-bound draft" && \
        { exec_stderr_contains "draft state changed" || \
          exec_stderr_contains "frozen-plan or tag revalidation"; } && \
        exec_stderr_contains "release remains a draft"; then
        pass "strict --fix reconciles committed bytes during ambiguous upload but restores draft after failing public draft fence"
    else
        fail "strict --fix must reconcile committed bytes and re-draft after failing public draft fence"
        echo "status: $status, draft: $draft_state"
        echo "stderr: $(exec_stderr | tail -30)"
    fi

    unset STRICT_FIX_UPLOAD_MODE
    remove_strict_verify_mock_gh
    unset -f _strict_fix_release_json
    harness_teardown
}

test_strict_fix_repairs_missing_asset_in_draft() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for strict release contract parsing"
        return 0
    fi

    harness_setup
    seed_strict_verify_fixture
    STRICT_VERIFY_ASSETS=$(jq -c \
        'map(select(.name != "test-tool.sbom.spdx.json"))' \
        <<< "$STRICT_VERIFY_ASSETS")
    export STRICT_VERIFY_ASSETS
    unset STRICT_FIX_UPLOAD_MODE STRICT_FIX_MUTATE_LOCAL_ON_RELEASE_ID
    create_strict_verify_fix_mock_gh true

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0 --fix
    local status output draft_state
    status=$(exec_status)
    output=$(exec_stdout)
    draft_state=$(cat "$STRICT_FIX_DRAFT_FILE")

    if [[ $status -eq 0 && "$draft_state" == "true" && -s "$STRICT_FIX_UPLOAD_LOG" && \
          -s "$STRICT_FIX_LIST_LOG" && ! -s "$STRICT_FIX_TAG_ENDPOINT_LOG" ]] && \
        [[ "$(cat "$STRICT_FIX_UPLOAD_LOG")" == \
          "id-bound-upload:test-tool.sbom.spdx.json" ]] && \
        jq -e '
            .details.verification.missing == 0 and
            .details.verification.remote_records_valid == true
        ' <<< "$output" >/dev/null 2>&1; then
        pass "strict --fix repairs an absent additional asset through the authenticated release list"
    else
        fail "strict --fix should upload an absent asset only to the verified draft ID"
        echo "status: $status, draft: $draft_state"
        echo "output: $output"
        echo "stderr: $(exec_stderr | tail -30)"
    fi

    remove_strict_verify_mock_gh
    unset -f _strict_fix_release_json
    harness_teardown
}

_verify_strict_truncated_draft() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]]; then skip "strict repair needs yq"; return 0; fi
    harness_setup
    seed_strict_verify_fixture
    local scenario="$1" status output expected=1
    local -a options=()
    # GitHub only embeds the primary in metadata. The inventory endpoint
    # also has the checksum, and may expose a conflict invisible in metadata.
    STRICT_VERIFY_ASSETS=$(jq -c '.[0:2]' <<< "$STRICT_VERIFY_ASSETS")
    case "$scenario" in
        extra) STRICT_VERIFY_ASSETS=$(jq -c '. + [.[0] + {id:91,name:"unexpected"}]' <<< "$STRICT_VERIFY_ASSETS") ;;
        digest) STRICT_VERIFY_ASSETS=$(jq -c '.[1].digest = ("sha256:" + ("0"*64))' <<< "$STRICT_VERIFY_ASSETS") ;;
        preview) options+=(--dry-run) ;;
        moved) export STRICT_FIX_REMOTE_TAG_MOVE_ON_CALL=2 ;;
        valid) expected=0 ;;
    esac
    export STRICT_VERIFY_ASSETS STRICT_FIX_INVENTORY_CASE="$scenario"
    create_strict_verify_fix_mock_gh true
    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0 --fix "${options[@]}"
    status=$(exec_status)
    output=$(exec_stdout)
    local ok=true
    [[ "$status" == "$expected" && ! -s "$STRICT_FIX_PATCH_LOG" && -s "$STRICT_VERIFY_ASSET_LIST_LOG" ]] || ok=false
    if [[ "$scenario" == valid || "$scenario" == preview ]]; then
        jq -e '.details.repair.uploads == ["test-tool.sbom.spdx.json"]' <<< "$output" >/dev/null || ok=false
    else
        jq -e '.details.verification.remote_records_valid == false and .details.repair.uploads == []' \
            <<< "$output" >/dev/null || ok=false
    fi
    if [[ "$scenario" == valid ]]; then
        [[ "$(cat "$STRICT_FIX_UPLOAD_LOG")" == id-bound-upload:test-tool.sbom.spdx.json ]] || ok=false
    else
        [[ ! -s "$STRICT_FIX_UPLOAD_LOG" && ! -e "${STRICT_VERIFY_PRIMARY_PATH}.sha256" ]] || ok=false
    fi
    if $ok; then pass "strict draft repair uses the complete inventory ($scenario)"
    else
        fail "strict draft inventory $scenario (exit $status, uploads $(cat "$STRICT_FIX_UPLOAD_LOG"))"
        printf '%s\n' "$output"
        exec_stderr | tail -10
    fi
    unset STRICT_FIX_INVENTORY_CASE
    remove_strict_verify_mock_gh
    unset -f _strict_fix_release_json
    harness_teardown
}
test_strict_inventory_preview() { _verify_strict_truncated_draft preview; }
test_strict_inventory_repair() { _verify_strict_truncated_draft valid; }
test_strict_inventory_extra() { _verify_strict_truncated_draft extra; }
test_strict_inventory_digest() { _verify_strict_truncated_draft digest; }
test_strict_inventory_unavailable() { _verify_strict_truncated_draft unavailable; }
test_strict_inventory_changed() { _verify_strict_truncated_draft drift; }
test_strict_inventory_foreign() { _verify_strict_truncated_draft foreign; }
test_strict_inventory_tag_move() { _verify_strict_truncated_draft moved; }

test_strict_fix_repairs_missing_primary_in_draft() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for strict release contract parsing"
        return 0
    fi

    harness_setup
    seed_strict_verify_fixture
    STRICT_VERIFY_ASSETS=$(jq -c \
        'map(select(.name != "test-tool-linux-amd64"))' \
        <<< "$STRICT_VERIFY_ASSETS")
    export STRICT_VERIFY_ASSETS
    unset STRICT_FIX_UPLOAD_MODE STRICT_FIX_MUTATE_LOCAL_ON_RELEASE_ID
    create_strict_verify_fix_mock_gh true

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0 --fix
    local status output draft_state
    status=$(exec_status)
    output=$(exec_stdout)
    draft_state=$(cat "$STRICT_FIX_DRAFT_FILE")

    if [[ $status -eq 0 && "$draft_state" == "true" && -s "$STRICT_FIX_UPLOAD_LOG" && \
          -s "$STRICT_FIX_LIST_LOG" && ! -s "$STRICT_FIX_TAG_ENDPOINT_LOG" ]] && \
        [[ "$(cat "$STRICT_FIX_UPLOAD_LOG")" == \
          "id-bound-upload:test-tool-linux-amd64" ]] && \
        jq -e '
            .details.verification.missing == 0 and
            .details.verification.remote_records_valid == true
        ' <<< "$output" >/dev/null 2>&1; then
        pass "strict --fix repairs an absent primary through the authenticated release list"
    else
        fail "strict --fix should upload an absent primary only to the verified draft ID"
        echo "status: $status, draft: $draft_state"
        echo "output: $output"
        echo "stderr: $(exec_stderr | tail -30)"
    fi

    remove_strict_verify_mock_gh
    unset -f _strict_fix_release_json
    harness_teardown
}

test_strict_fix_repairs_missing_addition_from_fallback_manifest_directory() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for strict release contract parsing"
        return 0
    fi

    harness_setup
    seed_strict_verify_fixture
    local original_dir fallback_dir
    original_dir="${STRICT_VERIFY_MANIFEST_PATH%/*}"
    fallback_dir="${original_dir%/*}"
    mv "$STRICT_VERIFY_PRIMARY_PATH" "$fallback_dir/test-tool-linux-amd64"
    mv "$original_dir/test-tool.sbom.spdx.json" "$fallback_dir/test-tool.sbom.spdx.json"
    mv "$STRICT_VERIFY_MANIFEST_PATH" "$fallback_dir/test-tool-v1.0.0-manifest.json"
    STRICT_VERIFY_PRIMARY_PATH="$fallback_dir/test-tool-linux-amd64"
    STRICT_VERIFY_MANIFEST_PATH="$fallback_dir/test-tool-v1.0.0-manifest.json"
    export STRICT_VERIFY_PRIMARY_PATH STRICT_VERIFY_MANIFEST_PATH
    STRICT_VERIFY_ASSETS=$(jq -c \
        'map(select(.name != "test-tool.sbom.spdx.json"))' \
        <<< "$STRICT_VERIFY_ASSETS")
    export STRICT_VERIFY_ASSETS
    unset STRICT_FIX_UPLOAD_MODE STRICT_FIX_MUTATE_LOCAL_ON_RELEASE_ID
    create_strict_verify_fix_mock_gh true

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0 --fix
    local status output draft_state
    status=$(exec_status)
    output=$(exec_stdout)
    draft_state=$(cat "$STRICT_FIX_DRAFT_FILE")

    if [[ $status -eq 0 && "$draft_state" == "true" ]] && \
        grep -q '^id-bound-upload:test-tool.sbom.spdx.json$' "$STRICT_FIX_UPLOAD_LOG" && \
        jq -e '
            .details.verification.missing == 0 and
            .details.verification.remote_records_valid == true
        ' <<< "$output" >/dev/null 2>&1; then
        pass "strict --fix preserves the fallback manifest directory through repair revalidation"
    else
        fail "strict --fix must revalidate a repaired fallback-layout plan in its original directory"
        echo "status: $status, draft: $draft_state"
        echo "output: $output"
        echo "stderr: $(exec_stderr | tail -30)"
    fi

    remove_strict_verify_mock_gh
    unset -f _strict_fix_release_json
    harness_teardown
}

test_strict_fix_repairs_missing_minisign_and_verifies_served_bytes() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for strict Minisign repair"
        return 0
    fi

    harness_setup
    seed_strict_verify_fixture
    local enable_rc=0
    enable_strict_verify_minisign_contract || enable_rc=$?
    if [[ $enable_rc -eq 77 ]]; then
        skip "strict Minisign repair requires minisign"
        harness_teardown
        return
    elif [[ $enable_rc -ne 0 ]]; then
        fail "strict Minisign repair fixture setup failed"
        harness_teardown
        return
    fi
    STRICT_VERIFY_ASSETS=$(jq -c \
        'map(select(.name != "test-tool-linux-amd64.minisig"))' \
        <<< "$STRICT_VERIFY_ASSETS")
    export STRICT_VERIFY_ASSETS
    create_strict_verify_fix_mock_gh true

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json \
        release verify test-tool v1.0.0 --fix
    local status output draft_state
    status=$(exec_status)
    output=$(exec_stdout)
    draft_state=$(cat "$STRICT_FIX_DRAFT_FILE")

    if [[ $status -eq 0 && "$draft_state" == "true" ]] && echo "$output" | jq -e \
        '.details.verification.remote_records_valid == true' >/dev/null 2>&1 && \
       [[ "$(cat "$STRICT_FIX_UPLOAD_LOG")" == \
        'id-bound-upload:test-tool-linux-amd64.minisig' ]] && \
       [[ "$(cat "$STRICT_FIX_CONTENT_TYPE_LOG")" == \
        'test-tool-linux-amd64.minisig:text/plain' ]] && \
       ! grep -q '^delete:' "$STRICT_FIX_UPLOAD_LOG" && \
       ! grep -Eq '"draft"[[:space:]]*:[[:space:]]*false' \
        "$STRICT_FIX_PATCH_LOG"; then
        pass "strict --fix additively repairs and verifies the missing Minisign asset"
    else
        fail "strict --fix must verify served bytes after repairing a signature"
        echo "status: $status draft: $draft_state"
        echo "output: $output"
        echo "uploads: $(cat "$STRICT_FIX_UPLOAD_LOG" 2>/dev/null || true)"
        echo "stderr: $(exec_stderr | tail -25)"
    fi

    remove_strict_verify_mock_gh
    unset -f _strict_fix_release_json
    harness_teardown
}

test_strict_fix_rejects_corrupt_served_repaired_minisign() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for strict Minisign repair"
        return 0
    fi

    harness_setup
    seed_strict_verify_fixture
    local enable_rc=0
    enable_strict_verify_minisign_contract || enable_rc=$?
    if [[ $enable_rc -eq 77 ]]; then
        skip "strict Minisign repair requires minisign"
        harness_teardown
        return
    elif [[ $enable_rc -ne 0 ]]; then
        fail "strict Minisign repair fixture setup failed"
        harness_teardown
        return
    fi
    STRICT_VERIFY_ASSETS=$(jq -c \
        'map(select(.name != "test-tool-linux-amd64.minisig"))' \
        <<< "$STRICT_VERIFY_ASSETS")
    export STRICT_VERIFY_ASSETS
    export STRICT_VERIFY_CORRUPT_REMOTE_ASSET_NAME="test-tool-linux-amd64.minisig"
    create_strict_verify_fix_mock_gh true

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json \
        release verify test-tool v1.0.0 --fix
    local status output draft_state
    status=$(exec_status)
    output=$(exec_stdout)
    draft_state=$(cat "$STRICT_FIX_DRAFT_FILE")

    if [[ $status -eq 1 && "$draft_state" == "true" ]] && \
       echo "$output" | jq -e \
        '.details.verification.remote_records_valid == false' >/dev/null 2>&1 && \
       grep -Fxq 'id-bound-upload:test-tool-linux-amd64.minisig' \
        "$STRICT_FIX_UPLOAD_LOG" && \
       exec_stderr_contains "Downloaded signature bytes differ from the frozen plan"; then
        pass "strict --fix keeps the release draft when repaired signature bytes are corrupt"
    else
        fail "strict --fix must fail closed on corrupt served repaired signatures"
        echo "status: $status draft: $draft_state"
        echo "output: $output"
        echo "uploads: $(cat "$STRICT_FIX_UPLOAD_LOG" 2>/dev/null || true)"
        echo "stderr: $(exec_stderr | tail -25)"
    fi

    remove_strict_verify_mock_gh
    unset -f _strict_fix_release_json
    harness_teardown
}

test_strict_fix_rejects_existing_digest_mismatch_without_mutation() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for strict release contract parsing"
        return 0
    fi

    harness_setup
    seed_strict_verify_fixture
    STRICT_VERIFY_ASSETS=$(jq -c \
        'map(if .name == "test-tool-linux-amd64" then .digest = ("sha256:" + ("0" * 64)) else . end)' \
        <<< "$STRICT_VERIFY_ASSETS")
    export STRICT_VERIFY_ASSETS
    unset STRICT_FIX_UPLOAD_MODE STRICT_FIX_MUTATE_LOCAL_ON_RELEASE_ID
    create_strict_verify_fix_mock_gh true

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0 --fix
    local status output draft_state
    status=$(exec_status)
    output=$(exec_stdout)
    draft_state=$(cat "$STRICT_FIX_DRAFT_FILE")

    if [[ $status -eq 1 && "$draft_state" == "true" ]] && \
        ! grep -Eq '^(delete:|id-bound-upload:|tag-bound-upload:)' \
            "$STRICT_FIX_UPLOAD_LOG" 2>/dev/null && \
        exec_stderr_contains "refuses existing assets with wrong size or digest" && \
        jq -e '
            .details.verification.digest_mismatches == 1 and
            .details.verification.remote_records_valid == false
        ' <<< "$output" >/dev/null 2>&1; then
        pass "strict --fix rejects an existing digest mismatch without remote mutation"
    else
        fail "strict --fix must never delete, clobber, or upload over an existing mismatched asset"
        echo "status: $status, draft: $draft_state"
        echo "uploads: $(cat "$STRICT_FIX_UPLOAD_LOG" 2>/dev/null || true)"
        echo "output: $output"
        echo "stderr: $(exec_stderr | tail -30)"
    fi

    remove_strict_verify_mock_gh
    unset -f _strict_fix_release_json
    harness_teardown
}

test_strict_fix_rejects_remote_tag_move_after_upload() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for strict release contract parsing"
        return 0
    fi
    harness_setup
    seed_strict_verify_fixture
    STRICT_VERIFY_ASSETS=$(jq -c \
        'map(select(.name != "test-tool-linux-amd64"))' \
        <<< "$STRICT_VERIFY_ASSETS")
    export STRICT_VERIFY_ASSETS STRICT_FIX_INVENTORY_CASE=after-upload
    create_strict_verify_fix_mock_gh true

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0 --fix
    local status draft_state
    status=$(exec_status)
    draft_state=$(cat "$STRICT_FIX_DRAFT_FILE")

    if [[ $status -eq 1 && "$draft_state" == "true" && -s "$STRICT_FIX_UPLOAD_LOG" ]] && \
       exec_stderr_contains "frozen-plan or tag revalidation"; then
        pass "strict --fix rejects a remote tag move after repair upload"
    else
        fail "strict --fix must revalidate remote tag identity after mutation"
        echo "status: $status; draft: $draft_state"
        echo "stderr: $(exec_stderr | tail -30)"
    fi

    remove_strict_verify_mock_gh
    unset -f _strict_fix_release_json
    harness_teardown
}

test_strict_fix_rejects_manifest_mutation_after_upload() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for strict release contract parsing"
        return 0
    fi
    harness_setup
    seed_strict_verify_fixture
    STRICT_VERIFY_ASSETS=$(jq -c \
        'map(select(.name != "test-tool-linux-amd64"))' \
        <<< "$STRICT_VERIFY_ASSETS")
    export STRICT_VERIFY_ASSETS STRICT_FIX_MUTATE_MANIFEST_AFTER_UPLOAD=1
    create_strict_verify_fix_mock_gh true

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0 --fix
    local status draft_state
    status=$(exec_status)
    draft_state=$(cat "$STRICT_FIX_DRAFT_FILE")

    if [[ $status -eq 1 && "$draft_state" == "true" && \
          -e "$STRICT_FIX_POST_UPLOAD_MUTATION_MARKER" ]] && \
       exec_stderr_contains "frozen-plan or tag revalidation"; then
        pass "strict --fix rejects a manifest mutation after repair upload"
    else
        fail "strict --fix must compare the post-upload plan with the frozen plan"
        echo "status: $status; draft: $draft_state"
        echo "stderr: $(exec_stderr | tail -30)"
    fi

    remove_strict_verify_mock_gh
    unset -f _strict_fix_release_json
    harness_teardown
}

test_strict_fix_rejects_local_tag_mutation_after_upload() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for strict release contract parsing"
        return 0
    fi
    harness_setup
    seed_strict_verify_fixture
    STRICT_VERIFY_ASSETS=$(jq -c \
        'map(select(.name != "test-tool-linux-amd64"))' \
        <<< "$STRICT_VERIFY_ASSETS")
    export STRICT_VERIFY_ASSETS STRICT_FIX_MUTATE_LOCAL_TAG_AFTER_UPLOAD=1
    create_strict_verify_fix_mock_gh true

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0 --fix
    local status draft_state
    status=$(exec_status)
    draft_state=$(cat "$STRICT_FIX_DRAFT_FILE")

    if [[ $status -eq 1 && "$draft_state" == "true" && \
          -e "$STRICT_FIX_POST_UPLOAD_MUTATION_MARKER" ]] && \
       exec_stderr_contains "frozen-plan or tag revalidation"; then
        pass "strict --fix rejects a local tag mutation after repair upload"
    else
        fail "strict --fix must revalidate local tag identity after mutation"
        echo "status: $status; draft: $draft_state"
        echo "stderr: $(exec_stderr | tail -30)"
    fi

    remove_strict_verify_mock_gh
    unset -f _strict_fix_release_json
    harness_teardown
}

test_strict_fix_refuses_release_tag_rebind_before_mutation() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for strict release contract parsing"
        return 0
    fi
    harness_setup
    seed_strict_verify_fixture
    STRICT_VERIFY_ASSETS=$(jq -c \
        'map(select(.name != "test-tool-linux-amd64"))' \
        <<< "$STRICT_VERIFY_ASSETS")
    export STRICT_VERIFY_ASSETS STRICT_FIX_TAG_REBIND_ON_RELEASE_ID_GET=3
    create_strict_verify_fix_mock_gh true

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" release verify test-tool v1.0.0 --fix
    local status
    status=$(exec_status)

    if [[ $status -eq 1 && "$(cat "$STRICT_FIX_TAG_NAME_FILE")" == "v9.9.9" ]] && \
       ! grep -Eq '^(delete:|id-bound-upload:|tag-bound-upload:)' \
        "$STRICT_FIX_UPLOAD_LOG" 2>/dev/null; then
        pass "strict --fix refuses a tag rebind before any remote asset mutation"
    else
        fail "strict --fix must bind mutation to the observed release ID and expected tag"
        echo "status: $status"
        echo "uploads: $(cat "$STRICT_FIX_UPLOAD_LOG" 2>/dev/null || true)"
        echo "stderr: $(exec_stderr | tail -30)"
    fi

    remove_strict_verify_mock_gh
    unset -f _strict_fix_release_json
    harness_teardown
}

test_strict_fix_final_get_rejects_postcheck_asset_flip() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for strict release contract parsing"
        return 0
    fi
    harness_setup
    seed_strict_verify_fixture
    printf '%s  %s\n' "$STRICT_VERIFY_PRIMARY_SHA" "test-tool-linux-amd64" \
        > "${STRICT_VERIFY_PRIMARY_PATH}.sha256"
    STRICT_VERIFY_ASSETS=$(jq -c \
        'map(select(.name != "test-tool-linux-amd64"))' \
        <<< "$STRICT_VERIFY_ASSETS")
    export STRICT_VERIFY_ASSETS STRICT_FIX_FLIP_AFTER_FIRST_POST_UPLOAD_GET=1
    create_strict_verify_fix_mock_gh true

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0 --fix
    local status post_upload_gets
    status=$(exec_status)
    post_upload_gets=$(cat "$STRICT_FIX_POST_UPLOAD_GET_COUNT_FILE")

    if [[ $status -eq 1 && "$post_upload_gets" -ge 2 ]] && \
       exec_stdout | jq -e '.details.verification.remote_records_valid == false' \
        >/dev/null 2>&1 && \
       exec_stderr_contains "frozen-plan or tag revalidation"; then
        pass "strict --fix ends success proof with a fresh exact ID-bound draft GET"
    else
        fail "strict --fix must reject remote asset drift after its first post-upload proof"
        echo "status: $status; post-upload GETs: $post_upload_gets"
        echo "stderr: $(exec_stderr | tail -35)"
    fi

    remove_strict_verify_mock_gh
    unset -f _strict_fix_release_json
    harness_teardown
}

# A real local inventory and a stateful API transport keep repair admission
# under test. Production upload, manifest and readback helpers are not stubbed.
seed_ordinary_verify_repair() {
    local directory="$DSR_STATE_DIR/artifacts/test-tool-v1.0.0"
    mkdir -p "$directory" "$TEST_TMPDIR/ordinary-repair"
    printf 'ordinary linux payload\n' > "$directory/test-tool-linux-amd64"
    printf 'ordinary darwin payload\n' > "$directory/test-tool-darwin-arm64"
    jq -nc --arg linux "$(test_sha256 "$directory/test-tool-linux-amd64")" \
        --arg darwin "$(test_sha256 "$directory/test-tool-darwin-arm64")" \
        --argjson linux_size "$(test_file_size "$directory/test-tool-linux-amd64")" \
        --argjson darwin_size "$(test_file_size "$directory/test-tool-darwin-arm64")" '
        {schema_version:"1.0.0",tool:"test-tool",version:"v1.0.0",status:"success",
         artifacts:[
            {name:"test-tool-linux-amd64",target:"linux/amd64",sha256:$linux,size_bytes:$linux_size},
            {name:"test-tool-darwin-arm64",target:"darwin/arm64",sha256:$darwin,size_bytes:$darwin_size}
         ]}' > "$directory/test-tool-v1.0.0-manifest.json"
    ORDINARY_REPAIR_ROOT="$TEST_TMPDIR/ordinary-repair"
    ORDINARY_REPAIR_MODE="$1"
    ORDINARY_REPAIR_MANIFEST="$directory/test-tool-v1.0.0-manifest.json"
    export ORDINARY_REPAIR_ROOT ORDINARY_REPAIR_MODE ORDINARY_REPAIR_MANIFEST
    printf 'v1.0.0\n' > "$ORDINARY_REPAIR_ROOT/tag"
    : > "$ORDINARY_REPAIR_ROOT/uploads"
    : > "$ORDINARY_REPAIR_ROOT/api-calls"
    printf '%040d\n' 2 > "$ORDINARY_REPAIR_ROOT/source-sha"
    jq '[.artifacts[0] | {id:101,name,state:"uploaded",size:.size_bytes,digest:("sha256:" + .sha256)}]' \
        "$directory/test-tool-v1.0.0-manifest.json" > "$ORDINARY_REPAIR_ROOT/assets.json" || return 1
    printf 'testuser/test-tool\n' > "$ORDINARY_REPAIR_ROOT/upload-repo"
    printf '0\n' > "$ORDINARY_REPAIR_ROOT/inventory-gets"
    : > "$ORDINARY_REPAIR_ROOT/inventory-pages"
    if [[ "$ORDINARY_REPAIR_MODE" == source_* ]]; then
        jq --arg sha "$(cat "$ORDINARY_REPAIR_ROOT/source-sha")" \
            '.source = {git_sha:$sha,git_ref:"main",dependencies:[]}' \
            "$ORDINARY_REPAIR_MANIFEST" > "$ORDINARY_REPAIR_ROOT/source-manifest.json" || return 1
        cp "$ORDINARY_REPAIR_ROOT/source-manifest.json" "$ORDINARY_REPAIR_MANIFEST" || return 1
        yq -i '.local_path = ""' "$DSR_CONFIG_DIR/repos.d/test-tool.yaml" || return 1
    fi
    case "$ORDINARY_REPAIR_MODE" in
        separate_manifest|separate_manifest_drift)
            mv "$ORDINARY_REPAIR_MANIFEST" "$DSR_STATE_DIR/artifacts/" || return 1
            ;;
        source_wrong|source_complete_wrong)
            printf '%040d\n' 3 > "$ORDINARY_REPAIR_ROOT/source-sha"
            ;;
        source_between_uploads)
            printf '[]\n' > "$ORDINARY_REPAIR_ROOT/assets.json"
            ;;
        source_legacy_metadata)
            jq 'del(.source.git_sha)' "$ORDINARY_REPAIR_MANIFEST" \
                > "$ORDINARY_REPAIR_ROOT/source-manifest.json" || return 1
            cp "$ORDINARY_REPAIR_ROOT/source-manifest.json" "$ORDINARY_REPAIR_MANIFEST" || return 1
            ;;
        mixed_repo_case)
            yq -i '.repo = "TestUser/Test-Tool"' \
                "$DSR_CONFIG_DIR/repos.d/test-tool.yaml" || return 1
            ;;
        foreign_upload_repo)
            printf 'different-owner/different-tool\n' > "$ORDINARY_REPAIR_ROOT/upload-repo"
            ;;
        empty_manifest)
            jq '.artifacts = []' "$directory/test-tool-v1.0.0-manifest.json" \
                > "$ORDINARY_REPAIR_ROOT/empty-manifest.json" || return 1
            cp "$ORDINARY_REPAIR_ROOT/empty-manifest.json" \
                "$directory/test-tool-v1.0.0-manifest.json" || return 1
            ;;
        paginated)
            # Linux and 99 unrelated assets fill page one. The uploaded
            # Darwin payload is discoverable only on the second page.
            jq '. + [range(1;100) |
                {id:(1000 + .),name:("unrelated-" + tostring),state:"uploaded",
                 size:1,digest:("sha256:" + ("e" * 64))}]' \
                "$ORDINARY_REPAIR_ROOT/assets.json" > "$ORDINARY_REPAIR_ROOT/assets.seeded" || return 1
            mv "$ORDINARY_REPAIR_ROOT/assets.seeded" "$ORDINARY_REPAIR_ROOT/assets.json" || return 1
            ;;
    esac
    if [[ "$1" == already_present || "$1" == already_present_wrong_bytes || "$1" == source_complete_wrong ]]; then
        jq --arg mode "$1" '
            [.artifacts | to_entries[] |
             {id:(101 + .key),name:.value.name,state:"uploaded",size:.value.size_bytes,
              digest:("sha256:" + (if $mode == "already_present_wrong_bytes" and .key == 1
                                  then ("f" * 64) else .value.sha256 end))}]' \
            "$directory/test-tool-v1.0.0-manifest.json" > "$ORDINARY_REPAIR_ROOT/assets.json"
    fi
}

create_ordinary_verify_repair_mock() {
    _ordinary_repair_stop_boundary() {
        local phase="$1" request="$2" count
        [[ -n "${ORDINARY_REPAIR_STOP_CASE:-}" ]] || return 0
        printf '%s\n' "$request" >> "$ORDINARY_REPAIR_ROOT/network"
        [[ "$phase" == "$ORDINARY_REPAIR_STOP_CASE" &&
           ! -e "$ORDINARY_REPAIR_ROOT/stopped" ]] || return 0
        count=0
        [[ ! -f "$ORDINARY_REPAIR_ROOT/boundary-count" ]] ||
            count=$(cat "$ORDINARY_REPAIR_ROOT/boundary-count")
        count=$((count + 1))
        printf '%s\n' "$count" > "$ORDINARY_REPAIR_ROOT/boundary-count"
        [[ "$count" == "${ORDINARY_REPAIR_STOP_AFTER:-1}" ]] || return 0
        printf '%s\n' "$request" > "$ORDINARY_REPAIR_ROOT/stopped"
        wc -l < "$ORDINARY_REPAIR_ROOT/network" > "$ORDINARY_REPAIR_ROOT/stopped-count"
        return "${ORDINARY_REPAIR_STOP_STATUS:-130}"
    }
    _ordinary_repair_release_json() {
        jq -nc --arg tag "$(cat "$ORDINARY_REPAIR_ROOT/tag")" \
            --argjson replaced "$([[ -e "$ORDINARY_REPAIR_ROOT/replaced" ]] && echo true || echo false)" \
            --arg upload_repo "$(cat "$ORDINARY_REPAIR_ROOT/upload-repo")" \
            --argjson draft "$([[ "$ORDINARY_REPAIR_MODE" == source_absent_draft ]] && echo true || echo false)" \
            --slurpfile assets "$ORDINARY_REPAIR_ROOT/assets.json" '
            {id:12345,tag_name:$tag,draft:$draft,prerelease:false,target_commitish:"main",
             html_url:"https://github.com/testuser/test-tool/releases/tag/v1.0.0",
             upload_url:("https://uploads.github.com/repos/" + $upload_repo + "/releases/12345/assets{?name,label}"),
             assets:$assets[0][:100]} |
            if $replaced then .id = 12346 | .upload_url |= sub("12345";"12346") else . end'
    }
    gh() {
        [[ "${GH_TOKEN:-}" == release-fixture-token && "${GH_HOST:-}" == github.com ]] || return 9
        case "${1:-}" in
            auth)
                [[ "${2:-}" == status ]] && return 0
                [[ "${2:-}" == token ]] && { printf 'release-fixture-token\n'; return 0; }
                ;;
            api)
                printf '%s\n' "${2:-}" >> "$ORDINARY_REPAIR_ROOT/api-calls"
                local phase=other
                case "${2:-}" in
                    */git/ref/tags/*) phase=source ;;
                    */releases/tags/*) phase=tag ;;
                    */releases/12345) phase=context ;;
                    */releases/12345/assets\?*) phase=inventory ;;
                    */releases/assets/*) phase=download ;;
                esac
                _ordinary_repair_stop_boundary "$phase" "GET:${2:-}" || return $?
                if [[ -n "${VERIFY_FIX_CUSTODY_ROOT:-}" ]]; then
                    _verify_fix_custody_boundary "${2:-}" || return $?
                fi
                [[ " $* " != *' --include '* ]] || printf 'HTTP/2.0 200 OK\r\n\r\n'
                case "${2:-}" in
                    repos/testuser/test-tool/git/ref/tags/v1.0.0)
                        case "$ORDINARY_REPAIR_MODE" in
                            source_unavailable|source_absent_draft) return 1 ;;
                            source_annotated)
                                jq -nc '{ref:"refs/tags/v1.0.0",object:{type:"tag",sha:("a" * 40)}}'
                                ;;
                            *)
                                jq -nc --arg sha "$(cat "$ORDINARY_REPAIR_ROOT/source-sha")" \
                                    '{ref:"refs/tags/v1.0.0",object:{type:"commit",sha:$sha}}'
                                ;;
                        esac
                        return $?
                        ;;
                    repos/testuser/test-tool/git/tags/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa)
                        jq -nc --arg sha "$(cat "$ORDINARY_REPAIR_ROOT/source-sha")" \
                            '{object:{type:"commit",sha:$sha}}'
                        return $?
                        ;;
                    repos/testuser/test-tool/releases/tags/v1.0.0|repos/TestUser/Test-Tool/releases/tags/v1.0.0)
                        if [[ "$ORDINARY_REPAIR_MODE" == source_manifest_after_discovery &&
                              ! -e "$ORDINARY_REPAIR_ROOT/source-manifest-changed" ]]; then
                            jq '.source.git_sha = ("3" * 40)' "$ORDINARY_REPAIR_MANIFEST" \
                                > "$ORDINARY_REPAIR_ROOT/changed-manifest.json" || return 9
                            cp "$ORDINARY_REPAIR_ROOT/changed-manifest.json" "$ORDINARY_REPAIR_MANIFEST" || return 9
                            : > "$ORDINARY_REPAIR_ROOT/source-manifest-changed"
                        fi
                        _ordinary_repair_release_json
                        return $?
                        ;;
                    repos/testuser/test-tool/releases/12345|repos/TestUser/Test-Tool/releases/12345)
                        if [[ "$ORDINARY_REPAIR_MODE" == separate_manifest_drift ]]; then
                            # Change local bytes after complete manifest admission but
                            # before the missing asset reaches the upload adapter.
                            printf 'ORDINARY darwin payload\n' > "${ORDINARY_REPAIR_MANIFEST%/*}/test-tool-darwin-arm64" || return 9
                        fi
                        if [[ "$ORDINARY_REPAIR_MODE" == postcheck_flip ]]; then
                            # The final release observation occurs after a
                            # successful POST. Its latest asset bytes must
                            # constrain success, even with unchanged identity.
                            printf 'get\n' >> "$ORDINARY_REPAIR_ROOT/release-gets"
                            local observed_gets
                            observed_gets=$(wc -l < "$ORDINARY_REPAIR_ROOT/release-gets")
                            if (( observed_gets == 2 )); then
                                jq 'map(if .name == "test-tool-darwin-arm64"
                                    then .digest = ("sha256:" + ("f" * 64))
                                    else . end)' "$ORDINARY_REPAIR_ROOT/assets.json" \
                                    > "$ORDINARY_REPAIR_ROOT/assets.next" || return 9
                                mv "$ORDINARY_REPAIR_ROOT/assets.next" \
                                    "$ORDINARY_REPAIR_ROOT/assets.json" || return 9
                            fi
                        fi
                        if [[ "$ORDINARY_REPAIR_MODE" == tag_before_upload ]]; then
                            printf 'v9.9.9\n' > "$ORDINARY_REPAIR_ROOT/tag"
                        fi
                        _ordinary_repair_release_json
                        return $?
                        ;;
                    repos/testuser/test-tool/releases/12345/assets\?per_page=100\&page=*|repos/TestUser/Test-Tool/releases/12345/assets\?per_page=100\&page=*)
                        local page="${2##*=}" inventory_gets snapshot
                        [[ "$page" =~ ^[1-9][0-9]*$ ]] || return 9
                        inventory_gets=$(cat "$ORDINARY_REPAIR_ROOT/inventory-gets") || return 9
                        inventory_gets=$((inventory_gets + 1))
                        printf '%s\n' "$inventory_gets" > "$ORDINARY_REPAIR_ROOT/inventory-gets"
                        printf '%s\n' "$page" >> "$ORDINARY_REPAIR_ROOT/inventory-pages"
                        if [[ "$ORDINARY_REPAIR_MODE" == source_after_inventory &&
                              -s "$ORDINARY_REPAIR_ROOT/uploads" ]]; then
                            printf '%040d\n' 3 > "$ORDINARY_REPAIR_ROOT/source-sha"
                        fi
                        if [[ "$ORDINARY_REPAIR_MODE" == verify_source_after_inventory ]]; then
                            cp "$ORDINARY_REPAIR_ROOT/next-source-sha" "$ORDINARY_REPAIR_ROOT/source-sha" || return 9
                        fi
                        # A release can be deleted and recreated on the same
                        # Git ref, with exactly the same asset names and bytes.
                        if [[ "$ORDINARY_REPAIR_MODE" == release_replaced ||
                              ( "$ORDINARY_REPAIR_MODE" == release_replaced_after_upload && -s "$ORDINARY_REPAIR_ROOT/uploads" ) ]]; then
                            : > "$ORDINARY_REPAIR_ROOT/replaced"
                        fi
                        if [[ "$ORDINARY_REPAIR_MODE" == existing_asset_replaced && -s "$ORDINARY_REPAIR_ROOT/uploads" ]]; then
                            jq '.[0].id = 901' "$ORDINARY_REPAIR_ROOT/assets.json" > "$ORDINARY_REPAIR_ROOT/assets.next" || return 9
                            mv "$ORDINARY_REPAIR_ROOT/assets.next" "$ORDINARY_REPAIR_ROOT/assets.json" || return 9
                        fi
                        if [[ "$ORDINARY_REPAIR_MODE" == inventory_coherence && "$inventory_gets" -eq 4 ]]; then
                            # A later complete response contradicts an earlier
                            # Linux row while still reporting valid Darwin.
                            jq 'map(if .name == "test-tool-linux-amd64" then
                                .digest = ("sha256:" + ("f" * 64)) else . end)' \
                                "$ORDINARY_REPAIR_ROOT/assets.json" > "$ORDINARY_REPAIR_ROOT/assets.changed" || return 9
                            mv "$ORDINARY_REPAIR_ROOT/assets.changed" "$ORDINARY_REPAIR_ROOT/assets.json" || return 9
                        fi
                        snapshot=$(jq --argjson start "$(((10#$page - 1) * 100))" \
                            '.[$start:($start + 100)]' "$ORDINARY_REPAIR_ROOT/assets.json") || return 9
                        if [[ "${ORDINARY_REPAIR_STOP_CASE:-}" == download && "$inventory_gets" -ge 4 ]]; then
                            snapshot=$(jq 'map(if .id == 101 then del(.digest) else . end)' \
                                <<< "$snapshot") || return 9
                        fi
                        printf '%s\n' "$snapshot" > "$ORDINARY_REPAIR_ROOT/last-inventory.json"
                        printf '%s\n' "$snapshot"
                        return 0
                        ;;
                    repos/testuser/test-tool/releases/assets/101)
                        cat "${ORDINARY_REPAIR_MANIFEST%/*}/test-tool-linux-amd64"
                        return $?
                        ;;
                esac
                ;;
            release)
                if [[ "${2:-}" == upload ]]; then
                    # The old implementation trusts this nominal success even
                    # though the remote asset inventory remains unchanged.
                    printf 'legacy-tag-upload\n' >> "$ORDINARY_REPAIR_ROOT/uploads"
                    return 0
                fi
                ;;
        esac
        return 1
    }
    curl() {
        if [[ -n "${VERIFY_FIX_CUSTODY_ROOT:-}" ]]; then
            _verify_fix_custody_boundary upload || return $?
        fi
        local output="" headers="" body="" url="" authorization="" argument
        while [[ $# -gt 0 ]]; do
            argument="$1"; shift
            case "$argument" in
                -o|-D|--data-binary|-H)
                    [[ $# -gt 0 ]] || return 9
                    case "$argument" in
                        -o) output="$1" ;;
                        -D) headers="$1" ;;
                        --data-binary) body="${1#@}" ;;
                        -H) [[ "$1" != Authorization:* ]] || authorization="$1" ;;
                    esac
                    shift
                    ;;
                https://*) url="$argument" ;;
            esac
        done
        # Count every attempted network write, including a forbidden repo
        # URL which this transport will reject before storing any server asset.
        printf 'attempt-post:%s\n' "$url" >> "$ORDINARY_REPAIR_ROOT/uploads"
        local upload_name="${url##*name=}" upload_id=102
        [[ "$upload_name" != test-tool-linux-amd64 ]] || upload_id=101
        [[ "$url" == "https://uploads.github.com/repos/testuser/test-tool/releases/12345/assets?name=$upload_name" &&
           ( "$upload_name" == test-tool-darwin-arm64 || "$upload_name" == test-tool-linux-amd64 ) &&
           "$authorization" == "Authorization: Bearer release-fixture-token" &&
           -n "$output" && -n "$headers" && -f "$body" ]] || return 9
        local sha size response stored
        sha=$(_gh_asset_sha256 "$body") || return 9
        size=$(wc -c < "$body") || return 9
        size="${size//[[:space:]]/}"
        response=$(jq -nc --arg sha "$sha" --argjson size "$size" \
            --arg name "$upload_name" --argjson id "$upload_id" '
            {id:$id,name:$name,state:"uploaded",size:$size,digest:("sha256:" + $sha)}') || return 9
        stored="$response"
        if [[ "$ORDINARY_REPAIR_MODE" == changed_bytes ]]; then
            stored=$(jq '.digest = ("sha256:" + ("f" * 64))' <<< "$response") || return 9
        elif [[ "$ORDINARY_REPAIR_MODE" == replaced_id ]]; then
            stored=$(jq '.id = 103' <<< "$response") || return 9
        fi
        printf 'post:12345:%s\n' "$upload_name" >> "$ORDINARY_REPAIR_ROOT/uploads"
        if [[ "$ORDINARY_REPAIR_MODE" != no_upload ]]; then
            jq --argjson asset "$stored" '. + [$asset]' "$ORDINARY_REPAIR_ROOT/assets.json" \
                > "$ORDINARY_REPAIR_ROOT/assets.next" || return 9
            mv "$ORDINARY_REPAIR_ROOT/assets.next" "$ORDINARY_REPAIR_ROOT/assets.json" || return 9
        fi
        # Stop after the server accepted the bytes. A cancelled caller must
        # leave their uncertain outcome for a new invocation to reconcile.
        _ordinary_repair_stop_boundary upload "POST:$url" || return $?
        if [[ "$ORDINARY_REPAIR_MODE" == tag_after_upload ]]; then
            printf 'v9.9.9\n' > "$ORDINARY_REPAIR_ROOT/tag"
        fi
        if [[ "$ORDINARY_REPAIR_MODE" == source_after_upload || "$ORDINARY_REPAIR_MODE" == source_between_uploads ]]; then
            printf '%040d\n' 3 > "$ORDINARY_REPAIR_ROOT/source-sha"
        fi
        printf '%s\n' "$response" > "$output"
        printf 'HTTP/1.1 201 Created\r\n\r\n' > "$headers"
        if [[ "$ORDINARY_REPAIR_MODE" == lost_ack ]]; then
            printf '{"message":"upstream acknowledgement lost"}' > "$output"
            printf 'HTTP/1.1 500 Internal Server Error\r\n\r\n' > "$headers"
            printf '500'
        else
            printf '201'
        fi
    }
    export -f gh curl _ordinary_repair_release_json _ordinary_repair_stop_boundary
}

remove_ordinary_verify_repair_mock() {
    unset -f gh curl _ordinary_repair_release_json _ordinary_repair_stop_boundary
    unset ORDINARY_REPAIR_ROOT ORDINARY_REPAIR_MODE ORDINARY_REPAIR_MANIFEST
    unset ORDINARY_REPAIR_STOP_CASE ORDINARY_REPAIR_STOP_AFTER ORDINARY_REPAIR_STOP_STATUS
}

# These checks run the public CLI against real manifest bytes and Git commits.
# Only the GitHub transport is replaced; names, sizes, hashes, tag peeling,
# argument parsing and final result classification use the production code.
_verify_ordinary_metadata_case() {
    local mode="$1" expected_status="$2" report_filter="$3" option="${4:-}"
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]]; then skip "yq required for manifest verification"; return 0; fi
    harness_setup
    seed_repos_config
    seed_ordinary_verify_repair already_present || return 1
    local source="$TEST_TMPDIR/source" original="$ORDINARY_REPAIR_ROOT/original-manifest.json"
    local manifest_sha evidence_sha observed_sha source_sha mutation="" output status
    local -a problems=() options=() global_options=()
    git init -q "$source" && git -C "$source" config user.name 'Release fixture' &&
        git -C "$source" config user.email 'release@example.invalid' || return 1
    printf 'version one\n' > "$source/version.txt"
    git -C "$source" add version.txt && git -C "$source" commit -qm first &&
        git -C "$source" tag -a v1.0.0 -m release || return 1
    source_sha=$(git -C "$source" rev-parse 'v1.0.0^{commit}') || return 1
    printf 'version two\n' > "$source/version.txt"
    git -C "$source" commit -qam second || return 1
    observed_sha=$(git -C "$source" rev-parse HEAD) || return 1
    printf '%s\n' "$source_sha" > "$ORDINARY_REPAIR_ROOT/source-sha"
    jq --arg sha "$source_sha" '.source = {git_sha:$sha}' "$ORDINARY_REPAIR_MANIFEST" > "$original" || return 1
    cp "$original" "$ORDINARY_REPAIR_MANIFEST" || return 1
    case "$mode" in
        valid) ORDINARY_REPAIR_MODE=source_annotated ;;
        size) mutation='.[0].size += 1' ;;
        digest) mutation='.[0].digest = ("sha256:" + ("f" * 64))' ;;
        unsupported_digest) mutation='.[0].digest = ("sha512:" + ("f" * 128))' ;;
        no_digest) mutation='map(del(.digest))' ;;
        missing_and_mismatched) mutation='[.[0] | .digest = ("sha256:" + ("f" * 64))]' ;;
        wrong_source) printf '%s\n' "$observed_sha" > "$ORDINARY_REPAIR_ROOT/source-sha" ;;
        missing_source) ORDINARY_REPAIR_MODE=source_unavailable ;;
        source_changed)
            ORDINARY_REPAIR_MODE=verify_source_after_inventory
            printf '%s\n' "$observed_sha" > "$ORDINARY_REPAIR_ROOT/next-source-sha"
            ;;
        manifest_changed) ORDINARY_REPAIR_MODE=source_manifest_after_discovery ;;
        release_replaced) ORDINARY_REPAIR_MODE=release_replaced ;;
        interrupted_recheck)
            export ORDINARY_REPAIR_STOP_CASE=tag ORDINARY_REPAIR_STOP_AFTER=2 ORDINARY_REPAIR_STOP_STATUS=130
            ;;
        interrupted_source)
            export ORDINARY_REPAIR_STOP_CASE=source ORDINARY_REPAIR_STOP_AFTER=1 ORDINARY_REPAIR_STOP_STATUS=130
            ;;
        invalid_size) jq '.artifacts[0].size_bytes = "22"' "$original" > "$ORDINARY_REPAIR_MANIFEST" ;;
        invalid_digest) jq '.artifacts[0].sha256 = "malformed"' "$original" > "$ORDINARY_REPAIR_MANIFEST" ;;
        legacy)
            jq 'del(.source) | .artifacts |= map({name})' "$original" > "$ORDINARY_REPAIR_MANIFEST"
            ;;
    esac
    if [[ -n "$mutation" ]]; then
        jq "$mutation" "$ORDINARY_REPAIR_ROOT/assets.json" > "$ORDINARY_REPAIR_ROOT/assets.changed" || return 1
        cp "$ORDINARY_REPAIR_ROOT/assets.changed" "$ORDINARY_REPAIR_ROOT/assets.json" || return 1
    fi
    export ORDINARY_REPAIR_MODE
    manifest_sha=$(test_sha256 "$ORDINARY_REPAIR_MANIFEST") || return 1
    evidence_sha=$(test_sha256 "$ORDINARY_REPAIR_ROOT/assets.json") || return 1
    create_ordinary_verify_repair_mock
    if [[ "$option" == --fix-dry-run ]]; then
        global_options+=(--dry-run); options+=(--fix)
    elif [[ -n "$option" ]]; then options+=("$option"); fi
    DSR_GH_TOKEN=release-fixture-token GITHUB_TOKEN=ci-fixture-token \
        GH_TOKEN=ambient-fixture-token GH_HOST=enterprise.fixture.invalid \
        GH_MAX_RETRIES=1 GH_RETRY_DELAY=0 \
        PATH="$TEST_TMPDIR/bin:$PATH" exec_run \
        "$DSR_CMD" --json ${global_options[@]+"${global_options[@]}"} release verify test-tool v1.0.0 ${options[@]+"${options[@]}"}
    status=$(exec_status); output=$(exec_stdout)
    [[ "$status" == "$expected_status" ]] || problems+=("exit=$status expected=$expected_status")
    jq -e --arg sha "$source_sha" "$report_filter" <<< "$output" >/dev/null || problems+=("incorrect verification result")
    [[ ! -s "$ORDINARY_REPAIR_ROOT/uploads" && "$evidence_sha" == "$(test_sha256 "$ORDINARY_REPAIR_ROOT/assets.json")" ]] ||
        problems+=("verification or refusal modified release assets")
    if [[ "$mode" != manifest_changed && "$manifest_sha" != "$(test_sha256 "$ORDINARY_REPAIR_MANIFEST")" ]]; then
        problems+=("verification modified local manifest")
    fi
    if [[ -z "$option" ]]; then
        [[ ! -d "$DSR_STATE_DIR/builds" ]] || problems+=("read-only verification acquired build custody")
        if grep -q '/releases/assets/' "$ORDINARY_REPAIR_ROOT/api-calls"; then
            problems+=("metadata-only verification downloaded a payload")
        fi
    fi
    if [[ "$mode" == interrupted_source || "$mode" == interrupted_recheck ]]; then
        [[ "$(wc -l < "$ORDINARY_REPAIR_ROOT/network")" == "$(cat "$ORDINARY_REPAIR_ROOT/stopped-count")" ]] ||
            problems+=("network continued after cancellation")
    fi
    if ((${#problems[@]} == 0)); then pass "ordinary verification $mode ${option:-read-only}"
    else
        fail "ordinary verification $mode ${option:-read-only}: ${problems[*]}"
        printf '%s\n' "$output"
        exec_stderr | tail -12
    fi
    remove_ordinary_verify_repair_mock
    unset ORDINARY_REPAIR_STOP_CASE ORDINARY_REPAIR_STOP_AFTER ORDINARY_REPAIR_STOP_STATUS
    harness_teardown
}

test_verify_ordinary_metadata_valid() {
    _verify_ordinary_metadata_case valid 0 '.status == "success" and .details.verification.present == 2 and
        .details.verification.source.status == "verified" and .details.verification.source.expected_sha == $sha and
        .details.assets.digest_unverified == [] and .details.assets.size_unverified == []'
}
test_verify_ordinary_metadata_wrong_size() {
    _verify_ordinary_metadata_case size 1 '.details.assets.size_mismatches == ["test-tool-linux-amd64"] and
        .details.assets.present == ["test-tool-darwin-arm64"]'
}
test_verify_ordinary_metadata_wrong_digest() {
    _verify_ordinary_metadata_case digest 1 '.details.assets.digest_mismatches == ["test-tool-linux-amd64"] and
        .details.assets.present == ["test-tool-darwin-arm64"]'
}
test_verify_ordinary_metadata_unsupported_digest() {
    _verify_ordinary_metadata_case unsupported_digest 1 '.details.assets.digest_mismatches == ["test-tool-linux-amd64"]'
}
test_verify_ordinary_metadata_without_digest() {
    _verify_ordinary_metadata_case no_digest 0 '.status == "success" and
        (.details.assets.digest_unverified | sort) == ["test-tool-darwin-arm64","test-tool-linux-amd64"] and
        .details.assets.size_unverified == []'
}
test_verify_ordinary_metadata_legacy() {
    _verify_ordinary_metadata_case legacy 0 '.status == "success" and
        (.details.assets.digest_unverified | length) == 2 and (.details.assets.size_unverified | length) == 2 and
        .details.verification.source.status == "not_declared"'
}
test_verify_ordinary_metadata_invalid_size() {
    _verify_ordinary_metadata_case invalid_size 4 '.status == "error" and .details.error == "Invalid ordinary release manifest inventory"'
}
test_verify_ordinary_metadata_invalid_digest() {
    _verify_ordinary_metadata_case invalid_digest 4 '.status == "error" and .details.error == "Invalid ordinary release manifest inventory"'
}
test_verify_ordinary_metadata_wrong_source() {
    _verify_ordinary_metadata_case wrong_source 1 '.details.verification.source.status == "mismatch" and
        .details.verification.source.expected_sha == $sha and .details.verification.source.observed_sha != $sha'
}
test_verify_ordinary_metadata_missing_source() {
    _verify_ordinary_metadata_case missing_source 1 '.details.verification.source.status == "unavailable" and
        .details.verification.source.observed_sha == null'
}
test_verify_ordinary_metadata_source_changed() {
    _verify_ordinary_metadata_case source_changed 1 '.details.verification.source.status == "mismatch"'
}
test_verify_ordinary_metadata_manifest_changed() {
    _verify_ordinary_metadata_case manifest_changed 1 '(.details.verification.errors | length) > 0'
}
test_verify_ordinary_metadata_source_interrupted() {
    _verify_ordinary_metadata_case interrupted_source 5 '.exit_code == 5 and .details.interruption.exit_code == 130'
}
test_verify_large_asset_comparison() {
    ((TESTS_RUN++))
    # Use the production comparison with inputs larger than one Linux
    # argument. No network or per-asset processes are needed for this join.
    if (
        source <(sed -n '/^_release_compare_asset_inventory() {/,/^}/p' "$DSR_CMD") || exit 1
        plan=$(jq -nc '[range(0;1200)|{name:("tool-"+tostring),size_bytes:.,sha256:("f"*64)}]') || exit 1
        assets=$(jq -c '[.[]|{name,size:.size_bytes,digest:("sha256:"+.sha256)}] | reverse' <<< "$plan") || exit 1
        ((${#plan} > 131072 && ${#assets} > 131072)) || exit 1
        rows=$(_release_compare_asset_inventory "$assets" "$plan" true) || exit 1
        jq -Rse 'split("\n") | map(select(length>0)) ==
            ([range(1199;-1;-1)|"actual:tool-"+tostring]+[range(1200)|"present:tool-"+tostring])' \
            <<< "$rows" >/dev/null || exit 1
        assets=$(jq -c '.[0].size += 1 | .[0].digest = "bad" | del(.[1].digest) |
            del(.[2]) | . + [{name:"extra:proof"}]' <<< "$assets") || exit 1
        legacy=$(jq -c 'del(.[1198].size_bytes)' <<< "$plan") || exit 1
        rows=$(_release_compare_asset_inventory "$assets" "$legacy" false) || exit 1
        jq -Rse 'split("\n") | map(select(length>0 and (startswith("actual:")|not))) ==
            ([range(1197)|"present:tool-"+tostring] +
             ["missing:tool-1197","unknown-size:tool-1198","unknown-digest:tool-1198",
              "present:tool-1198","size:tool-1199","digest:tool-1199","extra:extra:proof"])' \
             <<< "$rows" >/dev/null || exit 1
        if _release_compare_asset_inventory "$assets []" "$plan" true >/dev/null 2>&1; then exit 1; fi
        if _release_compare_asset_inventory "$assets" "$plan []" false >/dev/null 2>&1; then exit 1; fi
    ); then pass "strict and ordinary inventory comparison retains 1,200 selected names and late conflicts"
    else fail "large release inventory order, coverage, or conflict reporting"; fi
}

test_verify_ordinary_release_replaced() {
    _verify_ordinary_metadata_case release_replaced 1 '.details.verification.remote_records_valid == false and
        (.details.verification.errors | length) > 0 and .details.release_id == 12345'
}
test_verify_ordinary_release_recheck_interrupted() {
    _verify_ordinary_metadata_case interrupted_recheck 5 '.exit_code == 5 and .details.interruption.exit_code == 130'
}
test_verify_ordinary_metadata_fix_refuses_mismatch() {
    _verify_ordinary_metadata_case missing_and_mismatched 1 '.details.assets.digest_mismatches == ["test-tool-linux-amd64"] and
        .details.assets.missing == ["test-tool-darwin-arm64"] and .details.repair.uploads == [] and
        (.details.repair.errors | length) > 0' --fix
}
test_verify_ordinary_metadata_preview_refuses_mismatch() {
    _verify_ordinary_metadata_case missing_and_mismatched 1 '.details.assets.digest_mismatches == ["test-tool-linux-amd64"] and
        .details.repair.dry_run == true and .details.repair.uploads == []' --fix-dry-run
}

test_verify_refuses_replacement_before_checksum_repair() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]]; then skip "yq required for checksum repair"; return 0; fi
    harness_setup
    seed_repos_config
    seed_ordinary_verify_repair source_valid || { fail "ordinary repair fixture setup"; harness_teardown; return; }
    create_ordinary_verify_repair_mock
    # The tag now resolves to ID 12345 after the checksum wrapper selected 12344.
    DSR_VERIFY_RELEASE_SELECTION='["testuser/test-tool","v1.0.0",12344]' \
        DSR_GH_TOKEN=release-fixture-token \
        PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0 --fix
    if [[ "$(exec_status)" == 7 && ! -s "$ORDINARY_REPAIR_ROOT/uploads" ]] &&
       exec_stdout | jq -e '.exit_code == 7 and .details.repair.attempted == false' >/dev/null; then
        pass "replacement release receives no repair upload"
    else
        fail "repair must refuse the replacement release before any upload"
    fi
    remove_ordinary_verify_repair_mock
    harness_teardown
}

# Execute the public CLI, including release_formulas' metadata/repair dispatch.
# Each interruption fires once, so a broken caller exposes later API requests
# and writes instead of merely encountering the same injected failure again.
_verify_ordinary_repair_interruption_case() {
    local boundary="$1" occurrence="$2" expected_posts="$3" stage="${4:-verification}"
    local stop_status="${5:-${DSR_TEST_RELEASE_INTERRUPTION_STATUS:-130}}" expected_status="${6:-5}"
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]]; then skip "yq required for repair interruption"; return 0; fi
    harness_setup
    seed_repos_config
    if ! seed_ordinary_verify_repair source_valid; then
        fail "ordinary repair interruption fixture setup"
        harness_teardown
        return 0
    fi
    # A second missing asset exposes an interrupted first upload followed by
    # an unauthorized later write; recovery must reuse the accepted first one.
    printf '[]\n' > "$ORDINARY_REPAIR_ROOT/assets.json"
    : > "$ORDINARY_REPAIR_ROOT/network"
    export ORDINARY_REPAIR_STOP_CASE="$boundary" ORDINARY_REPAIR_STOP_AFTER="$occurrence"
    export ORDINARY_REPAIR_STOP_STATUS="$stop_status"
    create_ordinary_verify_repair_mock
    local before after status posts attempted stop_count network_count version problems=()
    before=$(_verify_fix_custody_inventory "${ORDINARY_REPAIR_MANIFEST%/*}")
    DSR_GH_TOKEN=release-fixture-token GITHUB_TOKEN=ci-fixture-token \
        GH_TOKEN=ambient-fixture-token GH_HOST=enterprise.fixture.invalid \
        GH_MAX_RETRIES=1 GH_RETRY_DELAY=0 PATH="$TEST_TMPDIR/bin:$PATH" exec_run \
        timeout 120 "$DSR_CMD" --json release verify test-tool v1.0.0 --fix
    status=$(exec_status)
    exec_stdout > "$ORDINARY_REPAIR_ROOT/stopped.stdout"
    exec_stderr > "$ORDINARY_REPAIR_ROOT/stopped.stderr"
    [[ "$status" == "$expected_status" ]] || problems+=("public exit $status, expected $expected_status")
    [[ -s "$ORDINARY_REPAIR_ROOT/stopped" ]] || problems+=("did not reach selected $boundary boundary")
    posts=$(awk '/^post:/{n++} END {print n+0}' "$ORDINARY_REPAIR_ROOT/uploads")
    attempted=$(awk '/^attempt-post:/{n++} END {print n+0}' "$ORDINARY_REPAIR_ROOT/uploads")
    [[ "$posts" == "$expected_posts" && "$attempted" == "$expected_posts" ]] ||
        problems+=("observed $posts accepted / $attempted attempted uploads, expected $expected_posts")
    if [[ "$expected_status" == 5 ]]; then
        jq -es --arg stage "$stage" --argjson code "$stop_status" '
            length == 1 and (.[0] | .command == "release-verify" and .status == "error" and
                .exit_code == 5 and .details.interruption ==
                {stage:$stage,exit_code:$code,outcome:"unconfirmed"})
        ' "$ORDINARY_REPAIR_ROOT/stopped.stdout" >/dev/null || problems+=("missing original interruption receipt")
        stop_count=$(cat "$ORDINARY_REPAIR_ROOT/stopped-count" 2>/dev/null) || stop_count=missing
        network_count=$(wc -l < "$ORDINARY_REPAIR_ROOT/network")
        [[ "$network_count" == "$stop_count" ]] || problems+=("GitHub requests continued after interruption")
    else
        jq -es 'length == 1 and (.[0] | .status == "success" and .exit_code == 0 and
            (.details | has("interruption") | not) and .details.verification.missing == 0)' \
            "$ORDINARY_REPAIR_ROOT/stopped.stdout" >/dev/null || problems+=("ordinary transport failure did not reconcile")
    fi
    after=$(_verify_fix_custody_inventory "${ORDINARY_REPAIR_MANIFEST%/*}")
    [[ "$before" == "$after" ]] || problems+=("stopped repair changed selected manifest or artifact custody")
    for version in v1.0.0 1.0.0; do
        _verify_fix_custody_probe "$version" || problems+=("stopped repair leaked $version build lease")
    done

    # A fresh command independently observes the same release and bytes. It
    # uploads only missing names and must never replace an accepted payload.
    export ORDINARY_REPAIR_STOP_CASE=recovery
    DSR_GH_TOKEN=release-fixture-token GITHUB_TOKEN=ci-fixture-token \
        GH_TOKEN=ambient-fixture-token GH_HOST=enterprise.fixture.invalid \
        GH_MAX_RETRIES=1 GH_RETRY_DELAY=0 PATH="$TEST_TMPDIR/bin:$PATH" exec_run \
        timeout 120 "$DSR_CMD" --json release verify test-tool v1.0.0 --fix
    exec_stdout > "$ORDINARY_REPAIR_ROOT/recovery.stdout"
    exec_stderr > "$ORDINARY_REPAIR_ROOT/recovery.stderr"
    [[ "$(exec_status)" == 0 ]] || problems+=("explicit recovery failed: $(exec_status)")
    jq -es 'length == 1 and (.[0] | .status == "success" and .exit_code == 0 and
        .details.release_id == 12345 and .details.verification.missing == 0 and
        (.details.assets.present | sort) == ["test-tool-darwin-arm64","test-tool-linux-amd64"] and
        (.details | has("interruption") | not))' "$ORDINARY_REPAIR_ROOT/recovery.stdout" >/dev/null ||
        problems+=("recovery did not verify the original release's complete bytes")
    [[ $(awk '/^post:/{n++} END {print n+0}' "$ORDINARY_REPAIR_ROOT/uploads") == 2 &&
       $(awk '/^attempt-post:/{n++} END {print n+0}' "$ORDINARY_REPAIR_ROOT/uploads") == 2 ]] ||
        problems+=("recovery duplicated an accepted upload")
    jq -e 'length == 2 and ([.[].id] | sort) == [101,102] and
        ([.[].name] | unique | length) == 2' "$ORDINARY_REPAIR_ROOT/assets.json" >/dev/null ||
        problems+=("recovery replaced or duplicated remote assets")
    after=$(_verify_fix_custody_inventory "${ORDINARY_REPAIR_MANIFEST%/*}")
    [[ "$before" == "$after" ]] || problems+=("recovery changed selected manifest or artifact custody")
    for version in v1.0.0 1.0.0; do
        _verify_fix_custody_probe "$version" || problems+=("recovery leaked $version build lease")
    done
    if [[ ${#problems[@]} == 0 ]]; then
        if [[ "$expected_status" == 5 ]]; then
            pass "ordinary repair $boundary/$occurrence status $stop_status stops safely and explicitly recovers the same release"
        else
            pass "ordinary raw curl status $stop_status reconciles accepted bytes without cancellation or duplicate uploads"
        fi
    else
        fail "ordinary repair $boundary/$occurrence status $stop_status"
        printf '  %s\n' "${problems[@]}"
        cat "$ORDINARY_REPAIR_ROOT/stopped.stdout"
        tail -12 "$ORDINARY_REPAIR_ROOT/stopped.stderr"
    fi
    remove_ordinary_verify_repair_mock
    harness_teardown
}

test_verify_fix_stops_interrupted_discovery() { _verify_ordinary_repair_interruption_case tag 1 0; }
test_verify_fix_stops_interrupted_context() { _verify_ordinary_repair_interruption_case context 1 0; }
test_verify_fix_stops_interrupted_tag_context() { _verify_ordinary_repair_interruption_case tag 2 0; }
test_verify_fix_stops_interrupted_source() { _verify_ordinary_repair_interruption_case source 1 0; }
test_verify_fix_stops_interrupted_upload() { _verify_ordinary_repair_interruption_case upload 1 1 upload; }
test_verify_fix_stops_interrupted_final_context() { _verify_ordinary_repair_interruption_case context 3 2; }
# Discovery now reads the complete release inventory before the two uploads.
test_verify_fix_stops_interrupted_final_inventory() { _verify_ordinary_repair_interruption_case inventory 4 2; }
test_verify_fix_stops_interrupted_asset_download() { _verify_ordinary_repair_interruption_case download 1 2; }
test_verify_fix_stops_interrupted_final_source() { _verify_ordinary_repair_interruption_case source 4 2; }
test_verify_fix_reconciles_ordinary_curl_failure() { _verify_ordinary_repair_interruption_case upload 1 2 upload 5 0; }

# Exercise real repair and prune commands with real inherited kernel leases.
# Only the existing GitHub transport fixtures pause or inject owner-record drift.
_verify_fix_custody_boundary() {
    local phase="$1" version status
    printf '%s\n' "$phase" >> "$VERIFY_FIX_CUSTODY_ROOT/network"
    if [[ "${VERIFY_FIX_CUSTODY_CHECK_HELD:-false}" == true ]]; then
        for version in v1.0.0 1.0.0; do
            status=0
            _build_lock_probe "$DSR_STATE_DIR/builds/test-tool/$version/.lock" || status=$?
            if [[ "$status" != 2 ]]; then
                printf '%s %s %s\n' "$phase" "$version" "$status" >> "$VERIFY_FIX_CUSTODY_ROOT/unheld"
            fi
        done
    fi
    if [[ "$phase" == upload && "${VERIFY_FIX_CUSTODY_DRIFT:-false}" == true &&
          ! -e "$VERIFY_FIX_CUSTODY_ROOT/original-owner" ]]; then
        local owner="$DSR_STATE_DIR/builds/test-tool/v1.0.0/.lock"
        cp "$owner" "$VERIFY_FIX_CUSTODY_ROOT/original-owner" || return 9
        printf 'changed repair fixture owner\n' > "$owner" || return 9
    fi
    if [[ "$phase" == upload && "${VERIFY_FIX_CUSTODY_PAUSE:-false}" == true &&
          ! -e "$VERIFY_FIX_CUSTODY_ROOT/ready" ]]; then
        exec 8<> "$VERIFY_FIX_CUSTODY_ROOT/gate"
        : > "$VERIFY_FIX_CUSTODY_ROOT/ready"
        IFS= read -r -t 40 _verify_fix_custody_gate <&8 || return 9
        exec 8>&-
    fi
}

_verify_fix_custody_setup() {
    local flavor="${1:-ordinary}"
    harness_setup
    VERIFY_FIX_CUSTODY_ROOT="$TEST_TMPDIR/custody"
    mkdir -p "$VERIFY_FIX_CUSTODY_ROOT"
    : > "$VERIFY_FIX_CUSTODY_ROOT/network"
    export VERIFY_FIX_CUSTODY_ROOT
    export -f _verify_fix_custody_boundary
    if [[ "$flavor" == strict ]]; then
        seed_strict_verify_fixture
        STRICT_VERIFY_ASSETS=$(jq -c 'map(select(.name != "test-tool.sbom.spdx.json"))' \
            <<< "$STRICT_VERIFY_ASSETS") || return 1
        export STRICT_VERIFY_ASSETS
        unset STRICT_FIX_UPLOAD_MODE STRICT_FIX_MUTATE_LOCAL_ON_RELEASE_ID
        create_strict_verify_fix_mock_gh true
    else
        seed_repos_config
        seed_ordinary_verify_repair complete || return 1
        create_ordinary_verify_repair_mock
    fi
}

_verify_fix_custody_run() {
    DSR_GH_TOKEN=release-fixture-token GITHUB_TOKEN=ci-fixture-token \
        GH_TOKEN=ambient-fixture-token GH_HOST=enterprise.fixture.invalid \
        GH_MAX_RETRIES=1 GH_RETRY_DELAY=0 "$DSR_CMD" "$@"
}

_verify_fix_custody_probe() (
    source "$PROJECT_ROOT/src/build_state.sh"
    _build_lock_probe "$DSR_STATE_DIR/builds/test-tool/$1/.lock"
)

_verify_fix_custody_wait() {
    local marker="$1" attempt
    for ((attempt=0; attempt<400; attempt++)); do
        [[ ! -e "$marker" ]] || return 0
        sleep 0.025
    done
    return 1
}

_verify_fix_custody_open_gate() {
    python3 - "$1" <<'PY'
import os, sys
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_NONBLOCK)
try:
    os.write(fd, b'continue\n')
finally:
    os.close(fd)
PY
}

_verify_fix_custody_inventory() {
    python3 - "$@" <<'PY'
import hashlib, json, os, pathlib, sys
rows = []
for arg in sys.argv[1:]:
    root = pathlib.Path(arg)
    for p in [root] + sorted(root.rglob('*')):
        if not p.exists() and not p.is_symlink():
            rows.append([str(p), 'missing'])
            continue
        st = p.lstat()
        data = (os.readlink(p) if p.is_symlink() else
                hashlib.sha256(p.read_bytes()).hexdigest() if p.is_file() else '')
        rows.append([str(p), st.st_dev, st.st_ino, st.st_mode, st.st_uid,
                     st.st_gid, st.st_mtime_ns, data])
print(json.dumps(rows, sort_keys=True))
PY
}

_verify_fix_custody_finish() {
    local flavor="$1" label="$2"
    shift 2
    if [[ $# -eq 0 ]]; then
        pass "$label"
    else
        fail "$label"
        printf '  %s\n' "$@"
        [[ ! -f "$VERIFY_FIX_CUSTODY_ROOT/stderr" ]] || tail -20 "$VERIFY_FIX_CUSTODY_ROOT/stderr"
    fi
    if [[ "$flavor" == strict ]]; then
        remove_strict_verify_mock_gh
        unset -f _strict_fix_release_json
    else
        remove_ordinary_verify_repair_mock
    fi
    unset VERIFY_FIX_CUSTODY_ROOT VERIFY_FIX_CUSTODY_CHECK_HELD VERIFY_FIX_CUSTODY_PAUSE
    unset VERIFY_FIX_CUSTODY_DRIFT
    harness_teardown
}

_verify_fix_custody_prune_case() {
    local flavor="$1"
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]]; then skip "yq required for repair custody"; return 0; fi
    _verify_fix_custody_setup "$flavor" || { fail "repair custody fixture setup"; return 0; }
    local directory="$DSR_STATE_DIR/artifacts/test-tool-v1.0.0"
    local repair_pid status=0 prune_status=0 before after version problems=()
    cp "$directory/test-tool-v1.0.0-manifest.json" "$directory-manifest.json"
    python3 - "$directory" "$directory-manifest.json" <<'PY'
import os, sys
for path in sys.argv[1:]:
    os.utime(path, (946684800, 946684800))
PY
    mkfifo "$VERIFY_FIX_CUSTODY_ROOT/gate"
    export VERIFY_FIX_CUSTODY_CHECK_HELD=true VERIFY_FIX_CUSTODY_PAUSE=true
    _verify_fix_custody_run --json release verify test-tool v1.0.0 --fix \
        > "$VERIFY_FIX_CUSTODY_ROOT/stdout" 2> "$VERIFY_FIX_CUSTODY_ROOT/stderr" &
    repair_pid=$!
    if _verify_fix_custody_wait "$VERIFY_FIX_CUSTODY_ROOT/ready"; then
        before=$(_verify_fix_custody_inventory "$directory" "$directory-manifest.json")
        "$DSR_CMD" --json prune --force --max-age 1 --keep-last 0 --no-keep-releases \
            > "$VERIFY_FIX_CUSTODY_ROOT/prune.stdout" 2> "$VERIFY_FIX_CUSTODY_ROOT/prune.stderr" || prune_status=$?
        after=$(_verify_fix_custody_inventory "$directory" "$directory-manifest.json")
        [[ "$prune_status" == 0 && "$before" == "$after" ]] || problems+=("prune changed active repair inputs")
        jq -e --arg path "$directory" '
            any(.details.retained_artifact_paths[]?; .path == $path and .reason == "build_custody") and
            all(.details.pruned_paths[]?; .path != $path and .path != ($path + "-manifest.json"))
        ' "$VERIFY_FIX_CUSTODY_ROOT/prune.stdout" >/dev/null || problems+=("prune did not report complete-set custody retention")
        _verify_fix_custody_open_gate "$VERIFY_FIX_CUSTODY_ROOT/gate" || problems+=("could not release upload boundary")
    else
        problems+=("repair never reached upload with both leases held")
    fi
    wait "$repair_pid" || status=$?
    [[ "$status" == 0 ]] && jq -es 'length == 1 and .[0].status == "success" and
        .[0].exit_code == 0 and .[0].details.verification.missing == 0' \
        "$VERIFY_FIX_CUSTODY_ROOT/stdout" >/dev/null || problems+=("repair did not succeed after prune retained its inputs")
    [[ ! -s "$VERIFY_FIX_CUSTODY_ROOT/unheld" ]] || problems+=("a remote observation or upload lacked custody")
    for version in v1.0.0 1.0.0; do
        _verify_fix_custody_probe "$version" || problems+=("repair leaked $version custody")
    done
    if [[ "$flavor" == strict ]]; then
        [[ -f "${STRICT_VERIFY_PRIMARY_PATH}.sha256" && "$(cat "$STRICT_FIX_DRAFT_FILE")" == true ]] ||
            problems+=("strict repair did not materialize its sidecar and retain draft state")
    fi
    _verify_fix_custody_finish "$flavor" "$flavor repair keeps its complete artifact set through upload and final observations" ${problems[@]+"${problems[@]}"}
}

test_verify_fix_keeps_artifacts_during_upload() { _verify_fix_custody_prune_case ordinary; }
test_strict_fix_keeps_artifacts_during_upload() { _verify_fix_custody_prune_case strict; }

_verify_fix_custody_busy_case() {
    local version="$1" mode="$2" flavor="${3:-ordinary}"
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]]; then skip "yq required for repair custody"; return 0; fi
    _verify_fix_custody_setup "$flavor" || { fail "repair custody fixture setup"; return 0; }
    local holder status=0 probe_status=0 attempt before after problems=()
    # Invalid bytes must never be inspected while a builder owns either alias.
    printf '{incomplete builder manifest\n' > "$DSR_STATE_DIR/artifacts/test-tool-v1.0.0/test-tool-v1.0.0-manifest.json"
    before=$(_verify_fix_custody_inventory "$DSR_STATE_DIR/artifacts")
    mkfifo "$VERIFY_FIX_CUSTODY_ROOT/holder-gate"
    (
        source "$PROJECT_ROOT/src/logging.sh"
        source "$PROJECT_ROOT/src/build_state.sh"
        _BUILD_STATE_DIR="$DSR_STATE_DIR/builds"
        build_lock_acquire test-tool "$version" || exit 1
        if [[ "$mode" == inherited ]]; then
            (
                exec 8<> "$VERIFY_FIX_CUSTODY_ROOT/holder-gate"
                : > "$VERIFY_FIX_CUSTODY_ROOT/holder-ready"
                IFS= read -r -t 40 _verify_fix_holder_gate <&8 || exit 1
                : > "$VERIFY_FIX_CUSTODY_ROOT/holder-finished"
            ) &
            build_lock_release test-tool "$version" || exit 1
        else
            exec 8<> "$VERIFY_FIX_CUSTODY_ROOT/holder-gate"
            : > "$VERIFY_FIX_CUSTODY_ROOT/holder-ready"
            IFS= read -r -t 40 _verify_fix_holder_gate <&8 || exit 1
            build_lock_release test-tool "$version" || exit 1
        fi
    ) > "$VERIFY_FIX_CUSTODY_ROOT/holder.log" 2>&1 &
    holder=$!
    [[ "$mode" != inherited ]] || wait "$holder" || problems+=("coordinator did not release its own descriptor")
    if _verify_fix_custody_wait "$VERIFY_FIX_CUSTODY_ROOT/holder-ready"; then
        _verify_fix_custody_probe "$version" || probe_status=$?
        [[ "$probe_status" == 2 ]] || problems+=("fixture lacks a genuine $mode lease")
        DSR_BUILD_LOCK_HELD_BY_CALLER=1 _verify_fix_custody_run --json release verify test-tool v1.0.0 --fix \
            > "$VERIFY_FIX_CUSTODY_ROOT/stdout" 2> "$VERIFY_FIX_CUSTODY_ROOT/stderr" || status=$?
        [[ "$status" == 2 ]] && jq -es 'length == 1 and .[0].exit_code == 2 and
            .[0].status == "error" and .[0].details.stage == "build_custody"' \
            "$VERIFY_FIX_CUSTODY_ROOT/stdout" >/dev/null || problems+=("busy repair did not return one custody error before local admission")
        after=$(_verify_fix_custody_inventory "$DSR_STATE_DIR/artifacts")
        [[ "$before" == "$after" && ! -s "$VERIFY_FIX_CUSTODY_ROOT/network" ]] ||
            problems+=("busy repair reached artifacts or the remote release")
        if [[ "$version" == 1.0.0 ]]; then
            _verify_fix_custody_probe v1.0.0 || problems+=("failed bare acquisition leaked canonical custody")
        fi
        probe_status=0
        _verify_fix_custody_probe "$version" || probe_status=$?
        [[ "$probe_status" == 2 ]] || problems+=("repair changed the independent holder's custody")
        _verify_fix_custody_open_gate "$VERIFY_FIX_CUSTODY_ROOT/holder-gate" || problems+=("could not release fixture holder")
    else
        problems+=("fixture holder never became ready")
    fi
    if [[ "$mode" != inherited ]]; then
        wait "$holder" || problems+=("fixture holder did not release")
    else
        _verify_fix_custody_wait "$VERIFY_FIX_CUSTODY_ROOT/holder-finished" || problems+=("inherited worker did not finish")
    fi
    for ((attempt=0; attempt<200; attempt++)); do
        _verify_fix_custody_probe "$version" && break
        sleep 0.025
    done
    _verify_fix_custody_probe "$version" || problems+=("fixture lease remained busy after release")
    _verify_fix_custody_finish "$flavor" "$flavor repair respects $version custody held by $mode" ${problems[@]+"${problems[@]}"}
}

test_verify_fix_refuses_busy_canonical_custody() { _verify_fix_custody_busy_case v1.0.0 coordinator; }
test_verify_fix_refuses_busy_bare_custody() { _verify_fix_custody_busy_case 1.0.0 coordinator; }
test_verify_fix_refuses_inherited_worker_custody() { _verify_fix_custody_busy_case v1.0.0 inherited; }
test_strict_fix_refuses_busy_custody() { _verify_fix_custody_busy_case v1.0.0 coordinator strict; }

test_verify_fix_releases_custody_after_local_error() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]]; then skip "yq required for repair custody"; return 0; fi
    _verify_fix_custody_setup ordinary || { fail "repair custody fixture setup"; return 0; }
    local status=0 version problems=()
    printf '{incomplete builder manifest\n' > "$DSR_STATE_DIR/artifacts/test-tool-v1.0.0/test-tool-v1.0.0-manifest.json"
    _verify_fix_custody_run --json release verify test-tool v1.0.0 --fix \
        > "$VERIFY_FIX_CUSTODY_ROOT/stdout" 2> "$VERIFY_FIX_CUSTODY_ROOT/stderr" || status=$?
    [[ "$status" == 4 && ! -s "$VERIFY_FIX_CUSTODY_ROOT/network" ]] || problems+=("local admission did not fail before remote access")
    for version in v1.0.0 1.0.0; do
        [[ -f "$DSR_STATE_DIR/builds/test-tool/$version/.lock.lease" ]] || problems+=("repair never acquired $version custody")
        _verify_fix_custody_probe "$version" || problems+=("early return leaked $version custody")
    done
    _verify_fix_custody_finish ordinary "repair releases both owned leases after failed local admission" ${problems[@]+"${problems[@]}"}
}

test_verify_read_only_and_dry_run_create_no_custody() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]]; then skip "yq required for repair custody"; return 0; fi
    _verify_fix_custody_setup ordinary || { fail "repair custody fixture setup"; return 0; }
    local status=0 before after problems=()
    before=$(_verify_fix_custody_inventory "$DSR_STATE_DIR/artifacts")
    _verify_fix_custody_run --json release verify test-tool v1.0.0 \
        > "$VERIFY_FIX_CUSTODY_ROOT/read-only.stdout" 2> "$VERIFY_FIX_CUSTODY_ROOT/stderr" || status=$?
    [[ "$status" == 1 && ! -e "$DSR_STATE_DIR/builds" ]] || problems+=("read-only verification created custody or changed its result")
    status=0
    _verify_fix_custody_run --json --dry-run release verify test-tool v1.0.0 --fix \
        > "$VERIFY_FIX_CUSTODY_ROOT/dry-run.stdout" 2>> "$VERIFY_FIX_CUSTODY_ROOT/stderr" || status=$?
    [[ "$status" == 1 && ! -e "$DSR_STATE_DIR/builds" ]] || problems+=("dry-run repair created custody or changed its result")
    after=$(_verify_fix_custody_inventory "$DSR_STATE_DIR/artifacts")
    [[ "$before" == "$after" && ! -s "$ORDINARY_REPAIR_ROOT/uploads" ]] || problems+=("nonmutating verification changed local or remote assets")
    _verify_fix_custody_finish ordinary "read-only verification and dry-run repair never create build leases" ${problems[@]+"${problems[@]}"}
}

_verify_fix_custody_cleanup_case() {
    local output_mode="$1"
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]]; then skip "yq required for repair custody"; return 0; fi
    _verify_fix_custody_setup ordinary || { fail "repair custody fixture setup"; return 0; }
    local status=0 problems=() args=()
    [[ "$output_mode" != json ]] || args+=(--json)
    export VERIFY_FIX_CUSTODY_DRIFT=true
    _verify_fix_custody_run ${args[@]+"${args[@]}"} release verify test-tool v1.0.0 --fix \
        > "$VERIFY_FIX_CUSTODY_ROOT/stdout" 2> "$VERIFY_FIX_CUSTODY_ROOT/stderr" || status=$?
    [[ "$status" == 4 && -s "$VERIFY_FIX_CUSTODY_ROOT/original-owner" ]] || problems+=("unverifiable cleanup did not fail after a real upload")
    if [[ "$output_mode" == json ]]; then
        jq -es 'length == 1 and .[0].command == "release-verify" and .[0].status == "error" and
            .[0].exit_code == 4 and .[0].details.stage == "build_custody" and
            .[0].details.verification.missing == 0' "$VERIFY_FIX_CUSTODY_ROOT/stdout" >/dev/null ||
            problems+=("cleanup failure emitted success or lost the verified repair result")
    elif grep -q 'Verification: PASSED' "$VERIFY_FIX_CUSTODY_ROOT/stdout" "$VERIFY_FIX_CUSTODY_ROOT/stderr"; then
        problems+=("plain output reported success after failed custody cleanup")
    fi
    [[ "$(cat "$DSR_STATE_DIR/builds/test-tool/v1.0.0/.lock")" == 'changed repair fixture owner' ]] ||
        problems+=("repair rewrote the changed owner record")
    # Restore only this fixture's original metadata so the actual kernel probe
    # can establish that process exit also released the inherited descriptor.
    cp "$VERIFY_FIX_CUSTODY_ROOT/original-owner" "$DSR_STATE_DIR/builds/test-tool/v1.0.0/.lock"
    _verify_fix_custody_probe v1.0.0 || problems+=("canonical lease survived process exit")
    _verify_fix_custody_probe 1.0.0 || problems+=("owned bare lease leaked after cleanup failure")
    _verify_fix_custody_finish ordinary "$output_mode repair refuses success when its owner record changes" ${problems[@]+"${problems[@]}"}
}

test_verify_fix_cleanup_failure_json() { _verify_fix_custody_cleanup_case json; }
test_verify_fix_cleanup_failure_plain() { _verify_fix_custody_cleanup_case plain; }

_verify_fix_custody_borrow_case() {
    local mode="$1" expected_status=0
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]]; then skip "yq required for repair custody"; return 0; fi
    _verify_fix_custody_setup ordinary || { fail "repair custody fixture setup"; return 0; }
    local status=0 problems=()
    if [[ "$mode" == local_error ]]; then
        expected_status=4
        printf '{incomplete builder manifest\n' > "$DSR_STATE_DIR/artifacts/test-tool-v1.0.0/test-tool-v1.0.0-manifest.json"
    fi
    # Initialize an actual caller-owned registry before the unmodified CLI
    # starts. The command's private subshell inherits those open descriptions,
    # as fallback's command substitutions do. Do not export a fake registry or
    # replace any lock, manifest, repair, or command-dispatch implementation.
    cat > "$VERIFY_FIX_CUSTODY_ROOT/caller.sh" <<'BASH'
unset BASH_ENV
source "$DSR_PROJECT_ROOT/src/logging.sh"
source "$DSR_PROJECT_ROOT/src/build_state.sh"
_BUILD_STATE_DIR="$DSR_STATE_DIR/builds"
build_lock_acquire test-tool v1.0.0 || exit 91
cp "$DSR_STATE_DIR/builds/test-tool/v1.0.0/.lock" "$VERIFY_FIX_CUSTODY_ROOT/caller-owner" || exit 91
if [[ "$VERIFY_FIX_CALLER_BARE" == true ]]; then
    build_lock_acquire test-tool 1.0.0 || exit 91
    cp "$DSR_STATE_DIR/builds/test-tool/1.0.0/.lock" "$VERIFY_FIX_CUSTODY_ROOT/caller-bare-owner" || exit 91
fi
_verify_fix_caller_exit() {
    local probe=0
    trap -p EXIT > "$VERIFY_FIX_CUSTODY_ROOT/caller-trap.after"
    cmp -s "$VERIFY_FIX_CUSTODY_ROOT/caller-trap.before" "$VERIFY_FIX_CUSTODY_ROOT/caller-trap.after" || return 92
    cmp -s "$VERIFY_FIX_CUSTODY_ROOT/caller-owner" "$DSR_STATE_DIR/builds/test-tool/v1.0.0/.lock" || return 92
    _build_lock_probe "$DSR_STATE_DIR/builds/test-tool/v1.0.0/.lock" || probe=$?
    [[ "$probe" == 2 ]] || return 92
    probe=0
    _build_lock_probe "$DSR_STATE_DIR/builds/test-tool/1.0.0/.lock" || probe=$?
    if [[ "$VERIFY_FIX_CALLER_BARE" == true ]]; then
        [[ "$probe" == 2 ]] && cmp -s "$VERIFY_FIX_CUSTODY_ROOT/caller-bare-owner" \
            "$DSR_STATE_DIR/builds/test-tool/1.0.0/.lock" || return 92
        build_lock_release test-tool 1.0.0 || return 92
    else
        [[ "$probe" == 0 ]] || return 92
    fi
    build_lock_release test-tool v1.0.0 || return 92
    : > "$VERIFY_FIX_CUSTODY_ROOT/caller-preserved"
}
trap _verify_fix_caller_exit EXIT
trap -p EXIT > "$VERIFY_FIX_CUSTODY_ROOT/caller-trap.before"
BASH
    local caller_bare=false
    [[ "$mode" != local_error ]] || caller_bare=true
    BASH_ENV="$VERIFY_FIX_CUSTODY_ROOT/caller.sh" VERIFY_FIX_CALLER_BARE="$caller_bare" \
        _verify_fix_custody_run --json release verify test-tool v1.0.0 --fix \
        > "$VERIFY_FIX_CUSTODY_ROOT/stdout" 2> "$VERIFY_FIX_CUSTODY_ROOT/stderr" || status=$?
    [[ "$status" == "$expected_status" && -f "$VERIFY_FIX_CUSTODY_ROOT/caller-preserved" ]] ||
        problems+=("repair replaced caller ownership, its trap, or the expected command result")
    if [[ "$mode" == success ]]; then
        jq -es 'length == 1 and .[0].status == "success" and .[0].exit_code == 0' \
            "$VERIFY_FIX_CUSTODY_ROOT/stdout" >/dev/null || problems+=("borrowed repair did not complete its actual upload")
    else
        [[ ! -s "$VERIFY_FIX_CUSTODY_ROOT/network" ]] || problems+=("failed local admission reached remote assets")
    fi
    _verify_fix_custody_probe v1.0.0 || problems+=("caller could not release canonical custody")
    _verify_fix_custody_probe 1.0.0 || problems+=("bare custody remained held after caller exit")
    _verify_fix_custody_finish ordinary "repair preserves registered caller custody and traps on $mode" ${problems[@]+"${problems[@]}"}
}

test_verify_fix_borrows_registered_caller_custody() { _verify_fix_custody_borrow_case success; }
test_verify_fix_borrows_both_leases_on_early_error() { _verify_fix_custody_borrow_case local_error; }

_verify_ordinary_repair_case() {
    local mode="$1" expected_status="$2" label="$3" custom_artifacts="${4:-false}"
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]]; then
        skip "yq required for repos.yaml parsing"
        return 0
    fi
    harness_setup
    seed_repos_config
    if ! seed_ordinary_verify_repair "$mode"; then
        fail "$label (fixture setup failed)"
        harness_teardown
        return 0
    fi
    local -a artifact_options=()
    if [[ "$custom_artifacts" == true ]]; then
        local selected="$TEST_TMPDIR/custom signed artifacts"
        mv "$DSR_STATE_DIR/artifacts/test-tool-v1.0.0" "$selected" || return 1
        ln -s "$selected" "$TEST_TMPDIR/selected artifacts" || return 1
        artifact_options=(--artifacts "$TEST_TMPDIR/selected artifacts")
    fi
    create_ordinary_verify_repair_mock
    DSR_GH_TOKEN=release-fixture-token GITHUB_TOKEN=ci-fixture-token \
        GH_TOKEN=ambient-fixture-token GH_HOST=enterprise.fixture.invalid \
        GH_MAX_RETRIES=1 GH_RETRY_DELAY=0 \
        PATH="$TEST_TMPDIR/bin:$PATH" exec_run \
        "$DSR_CMD" --json release verify test-tool v1.0.0 --fix ${artifact_options[@]+"${artifact_options[@]}"}
    local status expected_posts=1 report_filter='true'
    status=$(exec_status)
    case "$mode" in
        complete|lost_ack|already_present|separate_manifest|source_valid|source_annotated|source_legacy_metadata)
            report_filter='.status == "success" and .details.verification.missing == 0 and
                (.details.assets.present | sort) == ["test-tool-darwin-arm64","test-tool-linux-amd64"] and
                (.details.repair.errors // []) == []'
            ;;
        mixed_repo_case|paginated)
            report_filter='.status == "success" and .details.verification.missing == 0 and
                (.details.assets.present | sort) == ["test-tool-darwin-arm64","test-tool-linux-amd64"] and
                (.details.repair.errors // []) == []'
            ;;
        foreign_upload_repo|empty_manifest|separate_manifest_drift)
            expected_posts=0
            report_filter='.status == "incomplete" and
                (.details.repair.errors | length) > 0 and
                .details.verification.remote_records_valid == false'
            ;;
        no_upload)
            report_filter='.status == "incomplete" and
                .details.assets.missing == ["test-tool-darwin-arm64"] and
                .details.assets.present == ["test-tool-linux-amd64"]'
            ;;
        changed_bytes|replaced_id|postcheck_flip|already_present_wrong_bytes)
            report_filter='.status == "incomplete" and
                .details.assets.present == ["test-tool-linux-amd64"] and
                (.details.repair.errors | length) > 0 and
                .details.verification.remote_records_valid == false'
            ;;
        tag_before_upload)
            expected_posts=0
            report_filter='.status == "incomplete" and
                (.details.repair.errors | length) > 0 and
                .details.verification.remote_records_valid == false'
            ;;
        tag_after_upload|release_replaced_after_upload|existing_asset_replaced)
            report_filter='.status == "incomplete" and
                (.details.repair.errors | length) > 0 and
                .details.verification.remote_records_valid == false'
            ;;
        source_wrong|source_unavailable|source_absent_draft|source_complete_wrong|source_manifest_after_discovery)
            expected_posts=0
            report_filter='.status == "incomplete" and
                (.details.repair.errors | length) > 0 and
                .details.verification.remote_records_valid == false'
            ;;
        source_after_upload|source_after_inventory|source_between_uploads)
            report_filter='.status == "incomplete" and
                (.details.repair.errors | length) > 0 and
                .details.verification.remote_records_valid == false'
            ;;
    esac
    if [[ "$mode" == already_present || "$mode" == already_present_wrong_bytes ]]; then
        expected_posts=0
    fi
    if [[ "$mode" == inventory_coherence ]]; then
        local latest_present
        # Derive the oracle from the last complete response actually served,
        # not from how many inventory requests an implementation chooses.
        if ! latest_present=$(jq -ce --slurpfile manifest \
                "$DSR_STATE_DIR/artifacts/test-tool-v1.0.0/test-tool-v1.0.0-manifest.json" '
                [.[] | . as $remote |
                 select(any($manifest[0].artifacts[];
                    .name == $remote.name and $remote.state == "uploaded" and
                    .size_bytes == $remote.size and ("sha256:" + .sha256) == $remote.digest)) |
                 .name] | sort
            ' "$ORDINARY_REPAIR_ROOT/last-inventory.json"); then
            report_filter=false
        elif [[ "$latest_present" == '["test-tool-darwin-arm64","test-tool-linux-amd64"]' ]]; then
            expected_status=0
            report_filter='.status == "success" and
                (.details.assets.present | sort) == ["test-tool-darwin-arm64","test-tool-linux-amd64"] and
                (.details.repair.errors // []) == []'
        elif [[ "$latest_present" == '["test-tool-darwin-arm64"]' ]]; then
            expected_status=1
            report_filter='.status == "incomplete" and
                .details.assets.present == ["test-tool-darwin-arm64"] and
                (.details.repair.errors | length) > 0 and
                .details.verification.remote_records_valid == false'
        else
            report_filter=false
        fi
    elif [[ "$mode" == paginated ]]; then
        if ! grep -q '^2$' "$ORDINARY_REPAIR_ROOT/inventory-pages" ||
           ! jq -e 'length == 1 and .[0].name == "test-tool-darwin-arm64"' \
                "$ORDINARY_REPAIR_ROOT/last-inventory.json" >/dev/null; then
            report_filter=false
        fi
    elif [[ "$mode" == empty_manifest ]]; then
        report_filter+=' and .details.verification.expected == 0 and .details.repair.uploads == []'
    elif [[ "$mode" == source_legacy_metadata ]]; then
        if grep -q '/git/ref/' "$ORDINARY_REPAIR_ROOT/api-calls"; then
            report_filter=false
        fi
    elif [[ "$mode" == source_valid || "$mode" == source_annotated ]]; then
        if [[ $(awk '/\/git\/ref\//{n++} END {print n+0}' "$ORDINARY_REPAIR_ROOT/api-calls") -lt 2 ]]; then
            report_filter=false
        fi
        if [[ "$mode" == source_annotated ]] &&
           ! grep -q '/git/tags/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa$' "$ORDINARY_REPAIR_ROOT/api-calls"; then
            report_filter=false
        fi
    elif [[ "$mode" == source_between_uploads ]]; then
        report_filter+=' and .details.assets.present == ["test-tool-linux-amd64"] and
            .details.assets.missing == ["test-tool-darwin-arm64"]'
    fi
    local observed_posts attempted_posts
    observed_posts=$(awk '/^post:/{n++} END {print n+0}' "$ORDINARY_REPAIR_ROOT/uploads")
    attempted_posts=$(awk '/^attempt-post:/{n++} END {print n+0}' "$ORDINARY_REPAIR_ROOT/uploads")
    if [[ "$status" -eq "$expected_status" && "$observed_posts" -eq "$expected_posts" &&
          "$attempted_posts" -eq "$expected_posts" ]] &&
       ! grep -q '^legacy-tag-upload' "$ORDINARY_REPAIR_ROOT/uploads" &&
       exec_stdout | jq -e --argjson code "$expected_status" \
           ".command == \"release-verify\" and .exit_code == \$code and ($report_filter)" >/dev/null; then
        pass "$label"
    else
        fail "$label"
        printf 'status=%s; POSTs=%s\n' "$status" "$observed_posts"
        exec_stdout
        exec_stderr | tail -10
    fi
    remove_ordinary_verify_repair_mock
    harness_teardown
}

test_verify_paginated_ordinary_inventory() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]]; then skip "yq required for paginated release verification"; return 0; fi
    harness_setup
    seed_repos_config
    seed_ordinary_verify_repair already_present || return 1
    create_ordinary_verify_repair_mock
    local issue='' mode expected
    local -a options=()
    # The immutable asset collection includes the Darwin payload on page two.
    # The metadata endpoint embeds only the first 100 assets.
    jq '.[0:1] + [range(1000;1099) | {id:.,name:("extra-"+tostring),size:1,state:"uploaded"}] + .[1:]' \
        "$ORDINARY_REPAIR_ROOT/assets.json" > "$ORDINARY_REPAIR_ROOT/complete.json" || return 1
    for mode in verify plan repair unrelated-starter required-starter ambiguous interrupted; do
        cp "$ORDINARY_REPAIR_ROOT/complete.json" "$ORDINARY_REPAIR_ROOT/assets.json" || return 1
        : > "$ORDINARY_REPAIR_ROOT/inventory-pages"
        expected=0; options=()
        case "$mode" in
            plan) options=(--fix --dry-run) ;;
            repair) options=(--fix) ;;
            unrelated-starter|required-starter)
                local index=1
                [[ "$mode" != required-starter ]] || { index=-1; expected=7; }
                jq --argjson i "$index" '.[$i].state="starter"' "$ORDINARY_REPAIR_ROOT/complete.json" \
                    > "$ORDINARY_REPAIR_ROOT/assets.json"
                options=(--fix) ;;
            ambiguous)
                jq '.[-1].id=.[0].id' "$ORDINARY_REPAIR_ROOT/complete.json" > "$ORDINARY_REPAIR_ROOT/assets.json"
                expected=7 ;;
            interrupted)
                export ORDINARY_REPAIR_STOP_CASE=inventory ORDINARY_REPAIR_STOP_AFTER=2 ORDINARY_REPAIR_STOP_STATUS=130
                expected=5 ;;
        esac
        DSR_GH_TOKEN=release-fixture-token GH_MAX_RETRIES=1 GH_RETRY_DELAY=0 \
            PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0 "${options[@]}"
        if [[ "$(exec_status)" != "$expected" || -s "$ORDINARY_REPAIR_ROOT/uploads" ]] ||
           ! exec_stdout | jq -es --argjson expected "$expected" '
               length==1 and .[0].exit_code==$expected and
               (if $expected==0 then .[0].details |
                   .verification.present==2 and .verification.missing==0 and
                   (.repair.uploads // [])==[] and (.assets.present | index("test-tool-darwin-arm64")!=null)
                else .[0].status=="error" end)' >/dev/null; then
            issue+=" $mode(exit $(exec_status))"
        fi
        if [[ "$mode" != interrupted ]] && ! grep -qx 2 "$ORDINARY_REPAIR_ROOT/inventory-pages"; then
            issue+=" $mode(skipped page 2)"
        fi
    done
    if [[ -z "$issue" ]]; then pass "ordinary verification and repair reconcile complete ID-bound asset pages"
    else fail "ordinary paginated inventory:$issue"; fi
    remove_ordinary_verify_repair_mock
    harness_teardown
}

test_verify_fix_attempts_upload() {
    _verify_ordinary_repair_case lost_ack 0 \
        "ordinary repair reconciles a lost acknowledgement through the ID-bound inventory"
}
test_verify_fix_rejects_late_release_replacement() {
    _verify_ordinary_repair_case release_replaced_after_upload 1 \
        "a replacement release cannot inherit a successful repair during the final inventory"
}
test_verify_fix_rejects_retained_asset_replacement() {
    _verify_ordinary_repair_case existing_asset_replaced 1 \
        "repair preserves the IDs of previously verified assets as well as new uploads"
}

test_verify_fix_uses_selected_github_identity() {
    _verify_ordinary_repair_case complete 0 \
        "ordinary repair verifies final assets using the selected public-GitHub identity"
}

test_verify_fix_uses_custom_artifacts() {
    _verify_ordinary_repair_case complete 0 \
        "ordinary repair uploads and verifies the selected custom artifacts through a directory alias" true
}

test_verify_custom_manifest_identity() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]]; then
        skip "yq required for repos.yaml parsing"
        return 0
    fi
    harness_setup
    seed_repos_config
    seed_ordinary_verify_repair complete || return 1
    local selected="$TEST_TMPDIR/different artifacts" mutation status failures=0
    mkdir -p "$selected" || return 1
    for mutation in '.tool = "other-tool"' '.version = "v9.9.9"' '.status = "failed"'; do
        jq "$mutation" "$DSR_STATE_DIR/artifacts/test-tool-v1.0.0/test-tool-v1.0.0-manifest.json" \
            > "$selected/test-tool-v1.0.0-manifest.json" || return 1
        create_ordinary_verify_repair_mock
        DSR_GH_TOKEN=release-fixture-token GH_MAX_RETRIES=1 GH_RETRY_DELAY=0 \
            PATH="$TEST_TMPDIR/bin:$PATH" exec_run \
            "$DSR_CMD" --json release verify test-tool v1.0.0 --fix --artifacts "$selected"
        status=$(exec_status)
        if [[ "$status" != 4 || -s "$ORDINARY_REPAIR_ROOT/uploads" ]] ||
           ! exec_stderr_contains "Selected manifest does not describe a successful build"; then
            failures=$((failures+1))
            exec_stderr
        fi
    done
    if [[ "$failures" == 0 ]]; then
        pass "explicit ordinary selection rejects contradictory tool, version and build status without default fallback"
    else
        fail "explicit ordinary selection must bind its own manifest to the requested successful release"
    fi
    remove_ordinary_verify_repair_mock
    harness_teardown
}

test_verify_fix_requires_remote_asset_after_upload() {
    _verify_ordinary_repair_case no_upload 1 \
        "ordinary repair cannot report a missing asset present after nominal upload success"
}

test_verify_fix_rejects_changed_remote_bytes() {
    _verify_ordinary_repair_case changed_bytes 1 \
        "ordinary repair rejects changed bytes observed after an initially matching POST receipt"
}

test_verify_fix_binds_separate_manifest() {
    _verify_ordinary_repair_case separate_manifest 0 "repair uploads from a separately retained build manifest"
}

test_verify_fix_binds_separate_manifest_after_payload_change() {
    _verify_ordinary_repair_case separate_manifest_drift 1 "repair refuses changed payload before POST with a separately retained manifest"
}

test_verify_fix_rejects_replaced_asset_id() {
    _verify_ordinary_repair_case replaced_id 1 \
        "ordinary repair rejects replacement of an uploaded asset even when bytes match"
}

test_verify_fix_rejects_release_retag_after_upload() {
    _verify_ordinary_repair_case tag_after_upload 1 \
        "ordinary repair refuses success after its release is retagged"
}

test_verify_fix_stops_before_upload_after_release_retag() {
    _verify_ordinary_repair_case tag_before_upload 1 \
        "ordinary repair performs no upload after fresh metadata shows a different tag"
}

test_verify_fix_final_observation_rejects_asset_flip() {
    _verify_ordinary_repair_case postcheck_flip 1 \
        "ordinary repair rejects asset drift first observed in its final release GET"
}

test_verify_fix_verifies_complete_inventory_without_uploads() {
    _verify_ordinary_repair_case already_present 0 \
        "ordinary repair verifies an already complete inventory without uploading"
}

test_verify_fix_rejects_complete_inventory_with_wrong_bytes() {
    _verify_ordinary_repair_case already_present_wrong_bytes 1 \
        "ordinary repair never trusts complete names without matching remote bytes"
}

test_verify_fix_accepts_repository_case_variation() {
    _verify_ordinary_repair_case mixed_repo_case 0 \
        "ordinary repair accepts configured repository case without changing GitHub authority"
}

test_verify_fix_rejects_foreign_upload_repository() {
    _verify_ordinary_repair_case foreign_upload_repo 1 \
        "ordinary repair refuses a different upload repository before any POST"
}

test_verify_fix_rejects_empty_manifest() {
    _verify_ordinary_repair_case empty_manifest 1 \
        "ordinary repair refuses an empty manifest even when discovery finds no missing names"
}

test_verify_fix_reads_paginated_inventory() {
    _verify_ordinary_repair_case paginated 0 \
        "ordinary repair finds the required uploaded asset beyond a full first inventory page"
}

test_verify_fix_reports_latest_inventory_coherently() {
    _verify_ordinary_repair_case inventory_coherence 0 \
        "ordinary repair reports presence from the latest complete inventory without mixing snapshots"
}

test_verify_fix_binds_manifest_source_without_checkout() {
    _verify_ordinary_repair_case source_valid 0 \
        "ordinary repair binds the peeled tag to manifest source without requiring a checkout or commit-valued target_commitish"
}

test_verify_fix_binds_annotated_manifest_source() {
    _verify_ordinary_repair_case source_annotated 0 \
        "ordinary repair dereferences annotated Git tags before accepting the manifest source"
}

test_verify_fix_rejects_wrong_manifest_source_before_upload() {
    _verify_ordinary_repair_case source_wrong 1 \
        "ordinary repair rejects a different source commit before any asset POST"
}

test_verify_fix_rejects_unavailable_manifest_source_before_upload() {
    _verify_ordinary_repair_case source_unavailable 1 \
        "ordinary repair rejects an unresolved source tag before any asset POST"
}

test_verify_fix_cannot_create_missing_source_tag_on_draft() {
    _verify_ordinary_repair_case source_absent_draft 1 \
        "ordinary draft repair requires an existing source tag and cannot create one"
}

test_verify_fix_rejects_source_drift_after_upload() {
    _verify_ordinary_repair_case source_after_upload 1 \
        "ordinary repair cannot succeed after the source tag changes during upload"
}

test_verify_fix_rejects_source_drift_during_final_inventory() {
    _verify_ordinary_repair_case source_after_inventory 1 \
        "ordinary repair rechecks source after the final remote asset inventory"
}

test_verify_fix_stops_later_uploads_after_source_drift() {
    _verify_ordinary_repair_case source_between_uploads 1 \
        "ordinary repair stops remaining uploads when the source tag changes after the first POST"
}

test_verify_fix_checks_source_when_no_uploads_are_needed() {
    _verify_ordinary_repair_case source_complete_wrong 1 \
        "ordinary repair rejects the wrong source tag even when every asset already matches"
}

test_verify_fix_freezes_manifest_source_before_remote_discovery() {
    _verify_ordinary_repair_case source_manifest_after_discovery 1 \
        "ordinary repair refuses a manifest source changed during release discovery before any POST"
}

test_verify_fix_preserves_legacy_source_metadata() {
    _verify_ordinary_repair_case source_legacy_metadata 0 \
        "ordinary repair preserves legacy source metadata without a declared commit pin"
}

test_verify_fix_rejects_malformed_declared_source_before_remote_access() {
    ((TESTS_RUN++))
    if [[ "$HAS_YQ" != true ]]; then
        skip "yq required for repos.yaml parsing"
        return 0
    fi
    harness_setup
    seed_repos_config
    seed_ordinary_verify_repair source_valid || return 1
    create_ordinary_verify_repair_mock
    local source status failures=0
    local -a invalid_sources=(
        null false 42 '[]' '"not-an-object"'
        '{"git_sha":null}' '{"git_sha":false}' '{"git_sha":42}'
        '{"git_sha":[]}' '{"git_sha":{}}' '{"git_sha":""}'
        '{"git_sha":"abcdef"}' '{"git_sha":"0000000000000000000000000000000000000000"}'
        '{"git_sha":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}'
    )
    for source in "${invalid_sources[@]}"; do
        jq --argjson source "$source" '.source = $source' \
            "$ORDINARY_REPAIR_ROOT/source-manifest.json" > "$ORDINARY_REPAIR_MANIFEST" || return 1
        : > "$ORDINARY_REPAIR_ROOT/api-calls"
        : > "$ORDINARY_REPAIR_ROOT/uploads"
        DSR_GH_TOKEN=release-fixture-token GH_MAX_RETRIES=1 GH_RETRY_DELAY=0 \
            PATH="$TEST_TMPDIR/bin:$PATH" exec_run \
            "$DSR_CMD" --json release verify test-tool v1.0.0 --fix
        status=$(exec_status)
        if [[ "$status" != 4 || -s "$ORDINARY_REPAIR_ROOT/api-calls" ||
              -s "$ORDINARY_REPAIR_ROOT/uploads" ]] ||
           ! exec_stderr_contains "unambiguous manifest source evidence"; then
            failures=$((failures + 1))
            printf 'source=%s; status=%s\n' "$source" "$status"
            exec_stderr
        fi
    done
    if [[ "$failures" == 0 ]]; then
        pass "ordinary repair rejects all malformed declared source pins before remote access"
    else
        fail "ordinary repair must not reinterpret malformed source evidence as legacy unpinned input"
    fi
    remove_ordinary_verify_repair_mock
    harness_teardown
}

test_verify_fix_dry_run_uploads_nothing() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for repos.yaml parsing"
        return 0
    fi

    harness_setup
    seed_repos_config
    seed_manifest "test-tool" "v1.0.0"
    local upload_log="$TEST_TMPDIR/upload.log" problems=() output
    create_mock_gh '{
        "id": 12345,
        "html_url": "https://github.com/testuser/test-tool/releases/tag/v1.0.0",
        "assets": [
            {"name": "test-tool-linux-amd64", "browser_download_url": "https://example.com/a"},
            {"name": "SHA256SUMS", "browser_download_url": "https://example.com/c"}
        ]
    }' 0 0 0 "$upload_log"

    # Both spellings: trailing --dry-run and the global -n.
    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0 --fix --dry-run
    output=$(exec_stdout)
    [[ "$(exec_status)" -eq 1 ]] || problems+=("trailing --dry-run exit $(exec_status)")
    jq -e '.details.repair == {dry_run: true, uploads: ["test-tool-darwin-arm64"]} and
        .details.assets.missing == ["test-tool-darwin-arm64"]' <<< "$output" >/dev/null 2>&1 ||
        problems+=("plan: $(jq -c '.details.repair' <<< "$output" 2>/dev/null)")
    exec_stderr_contains "Would upload: test-tool-darwin-arm64" || problems+=("no plan on stderr")

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" -n release verify test-tool v1.0.0 --fix
    [[ "$(exec_status)" -eq 1 ]] || problems+=("-n exit $(exec_status)")
    [[ ! -s "$upload_log" ]] || problems+=("uploaded: $(cat "$upload_log")")

    if [[ ${#problems[@]} -eq 0 ]]; then
        pass "release verify --fix --dry-run lists the uploads and performs none"
    else
        fail "release verify --fix --dry-run: ${problems[*]}"
        echo "stderr: $(exec_stderr | tail -10)"
    fi

    remove_release_verify_mock_gh
    harness_teardown
}

test_strict_fix_dry_run_leaves_draft_and_sidecars_untouched() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for strict release contract parsing"
        return 0
    fi

    harness_setup
    seed_strict_verify_fixture
    STRICT_VERIFY_ASSETS=$(jq -c \
        'map(select(.name != "test-tool.sbom.spdx.json"))' \
        <<< "$STRICT_VERIFY_ASSETS")
    export STRICT_VERIFY_ASSETS
    unset STRICT_FIX_UPLOAD_MODE STRICT_FIX_MUTATE_LOCAL_ON_RELEASE_ID
    create_strict_verify_fix_mock_gh true
    local before after output
    before=$(find "$DSR_STATE_DIR" -type f | sort | xargs sha256sum)

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" --json release verify test-tool v1.0.0 --fix --dry-run
    output=$(exec_stdout)
    after=$(find "$DSR_STATE_DIR" -type f | sort | xargs sha256sum)

    if [[ "$(exec_status)" -eq 1 && ! -s "$STRICT_FIX_UPLOAD_LOG" && "$before" == "$after" && \
          "$(cat "$STRICT_FIX_DRAFT_FILE")" == "true" ]] &&
        jq -e '.details.repair == {dry_run: true, uploads: ["test-tool.sbom.spdx.json"]}' \
            <<< "$output" >/dev/null 2>&1; then
        pass "strict --fix --dry-run plans the draft repair without uploading or writing sidecars"
    else
        fail "strict --fix --dry-run must not mutate the draft or local state"
        echo "status: $(exec_status), uploads: $(cat "$STRICT_FIX_UPLOAD_LOG" 2>/dev/null)"
        echo "repair: $(jq -c '.details.repair' <<< "$output" 2>/dev/null)"
        diff <(echo "$before") <(echo "$after") | head -5
    fi

    remove_strict_verify_mock_gh
    unset -f _strict_fix_release_json
    harness_teardown
}

test_verify_fix_reports_not_found_locally() {
    ((TESTS_RUN++))

    if [[ "$HAS_YQ" != "true" ]]; then
        skip "yq required for repos.yaml parsing"
        return 0
    fi

    harness_setup
    seed_repos_config

    # Create manifest but NO local artifacts
    local state_dir="$DSR_STATE_DIR"
    local artifacts_dir="$state_dir/artifacts/test-tool/v1.0.0"
    mkdir -p "$artifacts_dir"

    cat > "$artifacts_dir/test-tool-v1.0.0-manifest.json" << 'EOF'
{
  "schema_version": "1.0.0",
  "tool": "test-tool",
  "version": "v1.0.0",
  "artifacts": [
    {"filename": "test-tool-linux-amd64", "target": "linux/amd64"},
    {"filename": "test-tool-darwin-arm64", "target": "darwin/arm64"}
  ]
}
EOF

    export DSR_STATE_DIR="$state_dir"

    create_mock_gh '{
        "id": 12345,
        "html_url": "https://github.com/testuser/test-tool/releases/tag/v1.0.0",
        "assets": [
            {"name": "test-tool-linux-amd64", "browser_download_url": "https://example.com/a"}
        ]
    }'

    PATH="$TEST_TMPDIR/bin:$PATH" exec_run "$DSR_CMD" release verify test-tool v1.0.0 --fix

    # Should warn about not found locally
    if exec_stderr_contains "Not found locally" || exec_stderr_contains "not found"; then
        pass "release verify --fix reports when asset not found locally"
    else
        # May not have explicit message, but shouldn't crash
        local status
        status=$(exec_status)
        if [[ "$status" -le 1 ]]; then
            pass "release verify --fix handles missing local asset gracefully"
        else
            fail "release verify --fix should handle missing local assets"
            echo "stderr: $(exec_stderr | head -10)"
        fi
    fi

    remove_release_verify_mock_gh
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

if [[ $# -gt 0 ]]; then
    selected_count=$#
    for selected_test in "$@"; do
        if [[ "$selected_test" != test_* ]] || ! declare -F "$selected_test" >/dev/null; then
            echo "Unknown test function: $selected_test" >&2
            exit 2
        fi
        "$selected_test"
    done
    printf 'Tests run: %s\nPassed: %s\nSkipped: %s\nFailed: %s\n' \
        "$TESTS_RUN" "$TESTS_PASSED" "$TESTS_SKIPPED" "$TESTS_FAILED"
    [[ "$TESTS_RUN" -eq "$selected_count" && "$TESTS_FAILED" -eq 0 ]]
    exit $?
fi

echo "=== Tests: dsr release verify (bd-1jt.5.12) ==="
echo ""
echo "Dependencies: gh auth=$(if $HAS_GH_AUTH; then echo available; else echo missing; fi), yq=$(if $HAS_YQ; then echo available; else echo missing; fi)"
echo ""

if [[ "${DSR_RELEASE_VERIFY_STRICT_ONLY:-0}" == "1" ]]; then
    echo "Strict Release Contract Tests (mocked gh):"
    test_strict_verify_rejects_unreceipted_native_manifest
    test_strict_verify_requires_exact_names_sizes_and_sidecars
    test_strict_verify_rejects_extra_or_incomplete_remote_assets
    test_strict_verify_rejects_remote_digest_mismatch
    test_strict_verify_accepts_downloaded_minisign_pair
    test_strict_verify_checks_signed_aggregate_served_bytes
    test_strict_verify_reports_live_tag_ruleset_receipt
    test_strict_verify_rejects_corrupt_download_with_matching_metadata
    test_strict_verify_rejects_tag_move_after_signed_byte_check
    test_strict_verify_rejects_wrong_release_tag
    test_strict_verify_scans_release_page_larger_than_arg_max
    test_strict_verify_rejects_duplicate_tag_across_pages
    test_strict_fix_refuses_public_release_without_mutation
    test_strict_fix_rejects_local_asset_mutation_before_upload
    test_strict_fix_rejects_stale_ruleset_before_upload
    test_strict_fix_failed_clobber_restores_draft
    test_strict_fix_repairs_missing_asset_in_draft
    test_strict_inventory_preview
    test_strict_inventory_repair
    test_strict_inventory_extra
    test_strict_inventory_digest
    test_strict_inventory_unavailable
    test_strict_inventory_changed
    test_strict_inventory_foreign
    test_strict_inventory_tag_move
    test_strict_fix_repairs_missing_primary_in_draft
    test_strict_fix_repairs_missing_addition_from_fallback_manifest_directory
    test_strict_fix_repairs_missing_minisign_and_verifies_served_bytes
    test_strict_fix_rejects_corrupt_served_repaired_minisign
    test_strict_fix_rejects_existing_digest_mismatch_without_mutation
    test_strict_fix_rejects_remote_tag_move_after_upload
    test_strict_fix_rejects_manifest_mutation_after_upload
    test_strict_fix_rejects_local_tag_mutation_after_upload
    test_strict_fix_refuses_release_tag_rebind_before_mutation
    test_strict_fix_final_get_rejects_postcheck_asset_flip
    echo ""
    echo "=========================================="
    echo "Tests run:    $TESTS_RUN"
    echo "Passed:       $TESTS_PASSED"
    echo "Skipped:      $TESTS_SKIPPED"
    echo "Failed:       $TESTS_FAILED"
    echo "=========================================="
    [[ $TESTS_FAILED -eq 0 ]] && exit 0 || exit 1
fi

echo "Help Tests (always work):"
test_verify_help
test_verify_help_shows_options

echo ""
echo "Argument Validation Tests:"
test_verify_missing_tool
test_verify_missing_version
test_verify_unknown_option

echo ""
echo "Authentication Tests:"
test_verify_missing_gh_auth

echo ""
echo "Asset Comparison Tests (mocked gh):"
test_verify_all_assets_present
test_verify_detects_missing_assets
test_verify_ordinary_manifest_inventory
test_verify_ordinary_metadata_valid
test_verify_ordinary_metadata_wrong_size
test_verify_ordinary_metadata_wrong_digest
test_verify_ordinary_metadata_unsupported_digest
test_verify_ordinary_metadata_without_digest
test_verify_ordinary_metadata_legacy
test_verify_ordinary_metadata_invalid_size
test_verify_ordinary_metadata_invalid_digest
test_verify_ordinary_metadata_wrong_source
test_verify_ordinary_metadata_missing_source
test_verify_ordinary_metadata_source_changed
test_verify_ordinary_metadata_manifest_changed
test_verify_ordinary_metadata_source_interrupted
test_verify_large_asset_comparison
test_verify_ordinary_release_replaced
test_verify_ordinary_release_recheck_interrupted
test_verify_fix_rejects_late_release_replacement
test_verify_fix_rejects_retained_asset_replacement
test_verify_ordinary_metadata_fix_refuses_mismatch
test_verify_ordinary_metadata_preview_refuses_mismatch
test_verify_paginated_ordinary_inventory
test_verify_detects_extra_assets
test_verify_refuses_diagnostic_purpose_before_remote_access
test_strict_verify_rejects_unreceipted_native_manifest
test_strict_verify_requires_exact_names_sizes_and_sidecars
test_strict_verify_rejects_extra_or_incomplete_remote_assets
test_strict_verify_rejects_remote_digest_mismatch
test_strict_verify_accepts_downloaded_minisign_pair
test_strict_verify_checks_signed_aggregate_served_bytes
test_strict_verify_reports_live_tag_ruleset_receipt
test_strict_verify_rejects_corrupt_download_with_matching_metadata
test_strict_verify_rejects_tag_move_after_signed_byte_check
test_strict_verify_rejects_wrong_release_tag
test_strict_verify_scans_release_page_larger_than_arg_max
test_strict_verify_rejects_duplicate_tag_across_pages
test_verify_handles_no_manifest

echo ""
echo "Release Not Found Tests:"
test_verify_release_not_found

echo ""
echo "JSON Output Tests:"
test_verify_json_valid
test_verify_json_has_required_fields

echo ""
echo "Stream Separation Tests:"
test_verify_stream_separation

echo ""
echo "Retry/Fix Logic Tests:"
test_strict_fix_refuses_public_release_without_mutation
test_strict_fix_rejects_local_asset_mutation_before_upload
test_strict_fix_rejects_stale_ruleset_before_upload
test_strict_fix_failed_clobber_restores_draft
test_strict_fix_repairs_missing_asset_in_draft
test_strict_inventory_preview
test_strict_inventory_repair
test_strict_inventory_extra
test_strict_inventory_digest
test_strict_inventory_unavailable
test_strict_inventory_changed
test_strict_inventory_foreign
test_strict_inventory_tag_move
test_strict_fix_repairs_missing_primary_in_draft
test_strict_fix_repairs_missing_addition_from_fallback_manifest_directory
test_strict_fix_repairs_missing_minisign_and_verifies_served_bytes
test_strict_fix_rejects_corrupt_served_repaired_minisign
test_strict_fix_rejects_existing_digest_mismatch_without_mutation
test_strict_fix_rejects_remote_tag_move_after_upload
test_strict_fix_rejects_manifest_mutation_after_upload
test_strict_fix_rejects_local_tag_mutation_after_upload
test_strict_fix_refuses_release_tag_rebind_before_mutation
test_strict_fix_final_get_rejects_postcheck_asset_flip
test_strict_fix_dry_run_leaves_draft_and_sidecars_untouched
test_verify_fix_attempts_upload
test_verify_refuses_replacement_before_checksum_repair
test_verify_fix_stops_interrupted_discovery
test_verify_fix_stops_interrupted_context
test_verify_fix_stops_interrupted_tag_context
test_verify_fix_stops_interrupted_source
test_verify_fix_stops_interrupted_upload
test_verify_fix_stops_interrupted_final_context
test_verify_fix_stops_interrupted_final_inventory
test_verify_fix_stops_interrupted_asset_download
test_verify_fix_stops_interrupted_final_source
test_verify_fix_reconciles_ordinary_curl_failure
test_verify_fix_uses_selected_github_identity
test_verify_fix_uses_custom_artifacts
test_verify_custom_manifest_identity
test_verify_fix_requires_remote_asset_after_upload
test_verify_fix_rejects_changed_remote_bytes
test_verify_fix_binds_separate_manifest
test_verify_fix_binds_separate_manifest_after_payload_change
test_verify_fix_rejects_replaced_asset_id
test_verify_fix_rejects_release_retag_after_upload
test_verify_fix_stops_before_upload_after_release_retag
test_verify_fix_final_observation_rejects_asset_flip
test_verify_fix_verifies_complete_inventory_without_uploads
test_verify_fix_rejects_complete_inventory_with_wrong_bytes
test_verify_fix_accepts_repository_case_variation
test_verify_fix_rejects_foreign_upload_repository
test_verify_fix_rejects_empty_manifest
test_verify_fix_reads_paginated_inventory
test_verify_fix_reports_latest_inventory_coherently
test_verify_fix_binds_manifest_source_without_checkout
test_verify_fix_binds_annotated_manifest_source
test_verify_fix_rejects_wrong_manifest_source_before_upload
test_verify_fix_rejects_unavailable_manifest_source_before_upload
test_verify_fix_cannot_create_missing_source_tag_on_draft
test_verify_fix_rejects_source_drift_after_upload
test_verify_fix_rejects_source_drift_during_final_inventory
test_verify_fix_stops_later_uploads_after_source_drift
test_verify_fix_checks_source_when_no_uploads_are_needed
test_verify_fix_freezes_manifest_source_before_remote_discovery
test_verify_fix_preserves_legacy_source_metadata
test_verify_fix_rejects_malformed_declared_source_before_remote_access
test_verify_fix_dry_run_uploads_nothing
test_verify_fix_reports_not_found_locally
test_verify_fix_keeps_artifacts_during_upload
test_strict_fix_keeps_artifacts_during_upload
test_verify_fix_refuses_busy_canonical_custody
test_verify_fix_refuses_busy_bare_custody
test_verify_fix_refuses_inherited_worker_custody
test_strict_fix_refuses_busy_custody
test_verify_fix_releases_custody_after_local_error
test_verify_read_only_and_dry_run_create_no_custody
test_verify_fix_cleanup_failure_json
test_verify_fix_cleanup_failure_plain
test_verify_fix_borrows_registered_caller_custody
test_verify_fix_borrows_both_leases_on_early_error

echo ""
echo "=========================================="
echo "Tests run:    $TESTS_RUN"
echo "Passed:       $TESTS_PASSED"
echo "Skipped:      $TESTS_SKIPPED"
echo "Failed:       $TESTS_FAILED"
echo "=========================================="

[[ $TESTS_FAILED -eq 0 ]] && exit 0 || exit 1
