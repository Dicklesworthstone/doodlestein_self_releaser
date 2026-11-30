#!/usr/bin/env bash
# test_repos_validate.sh - Tests for dsr repos validate (including GoReleaser compatibility)
#
# Covers:
# - Target matrix comparison
# - Archive format matching
# - Artifact naming template matching
# - Missing repo/local_path errors

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

# Source test harness
source "$PROJECT_ROOT/tests/helpers/test_harness.bash"

# Test state
TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0
TESTS_SKIPPED=0

# Suppress colors for consistent output
export NO_COLOR=1

pass() { ((TESTS_PASSED++)); echo "PASS: $1"; }
fail() { ((TESTS_FAILED++)); echo "FAIL: $1"; }
skip() { ((TESTS_SKIPPED++)); echo "SKIP: $1"; }

write_goreleaser_config() {
  local repo_dir="$1"
  local name_template="$2"
  local format="$3"
  local goos_list="$4"
  local goarch_list="$5"

  mkdir -p "$repo_dir"
  cat > "$repo_dir/.goreleaser.yaml" <<EOF_GORELEASER
project_name: testtool
builds:
  - goos: [$goos_list]
    goarch: [$goarch_list]
archives:
  - name_template: "$name_template"
    format: $format
EOF_GORELEASER
}

write_repos_yaml() {
  local tool_name="$1"
  local repo_path="$2"
  local artifact_pattern="$3"
  local linux_format="$4"
  local darwin_format="$5"
  shift 5
  local targets=("$@")

  mkdir -p "$DSR_CONFIG_DIR"
  {
    echo "tools:"
    echo "  $tool_name:"
    echo "    repo: example/$tool_name"
    echo "    local_path: $repo_path"
    echo "    language: go"
    echo "    targets:"
    for target in "${targets[@]}"; do
      echo "      - $target"
    done
    echo "    artifact_naming: \"$artifact_pattern\""
    echo "    archive_format:"
    echo "      linux: $linux_format"
    echo "      darwin: $darwin_format"
  } > "$DSR_CONFIG_DIR/repos.yaml"
}

# Mirror the registry entry into repos.d/<tool>.yaml. The build runner reads
# only repos.d, and `repos validate` now fails on registry/build-config
# divergence — a well-formed fixture keeps both files in agreement.
write_matching_repos_d() {
  local tool_name="$1"
  local repo_path="$2"
  local artifact_pattern="$3"
  local linux_format="$4"
  local darwin_format="$5"
  shift 5
  local targets=("$@")

  mkdir -p "$DSR_CONFIG_DIR/repos.d"
  {
    echo "tool_name: $tool_name"
    echo "repo: example/$tool_name"
    echo "local_path: $repo_path"
    echo "language: go"
    echo "targets:"
    for target in "${targets[@]}"; do
      echo "  - $target"
    done
    echo "artifact_naming: \"$artifact_pattern\""
    echo "archive_format:"
    echo "  linux: $linux_format"
    echo "  darwin: $darwin_format"
  } > "$DSR_CONFIG_DIR/repos.d/$tool_name.yaml"
}

run_validate() {
  local tool_name="$1"
  exec_run "$PROJECT_ROOT/dsr" --json repos validate "$tool_name"
  return 0
}

json_status() {
  echo "$(exec_stdout)" | jq -r '.details.validated[0].status'
}

json_message() {
  echo "$(exec_stdout)" | jq -r '.details.validated[0].message'
}

# ==========================================================================
# Tests
# ==========================================================================

test_validate_ok_with_matching_goreleaser() {
  if ! require_command yq "yq" "Install yq: brew install yq" 2>/dev/null; then
    return 2
  fi
  if ! require_command jq "jq" "Install jq: brew install jq" 2>/dev/null; then
    return 2
  fi

  local tool_name="testtool"
  local repo_dir
  repo_dir="$(harness_tmpdir)/repo"

  write_goreleaser_config "$repo_dir" "{{ .ProjectName }}_{{ .Version }}_{{ .Os }}_{{ .Arch }}" "tar.gz" "linux, darwin" "amd64"

  local artifact_pattern='${name}_${version}_${os}_${arch}'
  write_repos_yaml "$tool_name" "$repo_dir" "$artifact_pattern" "tar.gz" "tar.gz" \
    "linux/amd64" "darwin/amd64"
  write_matching_repos_d "$tool_name" "$repo_dir" "$artifact_pattern" "tar.gz" "tar.gz" \
    "linux/amd64" "darwin/amd64"

  run_validate "$tool_name"

  local status
  status=$(json_status)
  if [[ "$status" == "ok" ]]; then
    return 0
  fi

  echo "Unexpected status: $status" >&2
  echo "Message: $(json_message)" >&2
  return 1
}

test_native_and_source_symlink_boundaries() {
  command -v yq >/dev/null && command -v jq >/dev/null || return 2
  local cli="${DSR_REPOS_INSPECTION_DSR:-$PROJECT_ROOT/dsr}"
  local base mode leaf action tool_name repo_dir recipe_path registry_path link_path link_target
  local before status result_ok checks=0 errors=0
  local DSR_CONFIG_DIR
  local -a arguments=()
  base="$(harness_tmpdir)/symlink-boundaries"

  for mode in native source; do
    for leaf in recipe registry; do
      DSR_CONFIG_DIR="$base/$mode-$leaf/config"
      repo_dir="$base/$mode-$leaf/checkout"
      mkdir -p "$DSR_CONFIG_DIR/repos.d" "$repo_dir" || return 1
      if [[ "$mode" == native ]]; then
        tool_name=testtool
        write_goreleaser_config "$repo_dir" \
          "{{ .ProjectName }}_{{ .Version }}_{{ .Os }}_{{ .Arch }}" "tar.gz" "linux" "amd64"
        write_repos_yaml "$tool_name" "$repo_dir" '${name}_${version}_${os}_${arch}' \
          "tar.gz" "tar.gz" "linux/amd64"
        write_matching_repos_d "$tool_name" "$repo_dir" '${name}_${version}_${os}_${arch}' \
          "tar.gz" "tar.gz" "linux/amd64"
      else
        tool_name=source-tool
        jq -n --arg path "$repo_dir" '{tool_name:"source-tool",repo:"example/source-tool",
          local_path:$path,publication_mode:"source-only"}' \
          > "$DSR_CONFIG_DIR/repos.d/$tool_name.yaml" || return 1
        printf 'tools: {}\n' > "$DSR_CONFIG_DIR/repos.yaml" || return 1
      fi
      recipe_path="$DSR_CONFIG_DIR/repos.d/$tool_name.yaml"
      registry_path="$DSR_CONFIG_DIR/repos.yaml"
      if [[ "$leaf" == recipe ]]; then link_path="$recipe_path"; else link_path="$registry_path"; fi
      link_target="$base/$mode-$leaf/retained-$leaf.yaml"
      mv "$link_path" "$link_target" || return 1
      ln -s "$link_target" "$link_path" || return 1
      before=$(cksum "$recipe_path" "$registry_path") || return 1

      for action in info validate validate-all; do
        if [[ "$action" == validate-all ]]; then arguments=(validate)
        else arguments=("$action" "$tool_name"); fi
        exec_run env DSR_CONFIG_DIR="$DSR_CONFIG_DIR" \
          DSR_CONFIG_FILE="$DSR_CONFIG_DIR/config.yaml" DSR_REPOS_FILE="$registry_path" \
          DSR_HOSTS_FILE="$DSR_CONFIG_DIR/hosts.yaml" ACT_REPOS_DIR="$DSR_CONFIG_DIR/repos.d" \
          "$cli" --json repos "${arguments[@]}" || true
        status=$(exec_status)
        result_ok=false
        if [[ "$mode" == source ]]; then
          # Native compatibility must never admit source-only recipe or
          # registry links across the publication authority boundary.
          [[ "$status" -ne 0 ]] && result_ok=true
        elif [[ "$status" -eq 0 ]]; then
          if [[ "$action" == info ]]; then
            if exec_stdout | jq -e --arg name "$tool_name" '.status == "success" and
              .details.action == "info" and (.details.repos | length == 1) and
              .details.repos[0].name == $name and .details.repos[0].repo == ("example/" + $name)' \
              >/dev/null; then result_ok=true; fi
          elif exec_stdout | jq -e --arg name "$tool_name" '.status == "success" and
            .details.action == "validate" and (.details.validated | length == 1) and
            .details.validated[0].repo == $name and .details.validated[0].status == "ok"' \
            >/dev/null; then result_ok=true
          fi
        fi
        checks=$((checks + 1))
        if ! $result_ok; then
          echo "FAIL: $mode $leaf symlink $action returned $status" >&2
          errors=$((errors + 1))
        fi
        checks=$((checks + 1))
        if [[ ! -L "$link_path" || "$(readlink "$link_path")" != "$link_target" ||
              "$(cksum "$recipe_path" "$registry_path")" != "$before" ]]; then
          echo "FAIL: $mode $leaf symlink $action modified configuration inputs" >&2
          errors=$((errors + 1))
        fi
      done
    done
  done
  echo "Symlink boundaries: $checks assertions, $errors failures"
  [[ "$errors" == 0 ]]
}

test_validate_windows_arm64_target_triple() {
  if ! require_command yq "yq" "Install yq: brew install yq" 2>/dev/null; then
    return 2
  fi
  if ! require_command jq "jq" "Install jq: brew install jq" 2>/dev/null; then
    return 2
  fi

  local tool_name="testtool"
  local repo_dir
  repo_dir="$(harness_tmpdir)/repo"

  write_goreleaser_config "$repo_dir" "{{ .ProjectName }}_{{ .Version }}_aarch64-pc-windows-msvc" "zip" "windows" "arm64"

  mkdir -p "$DSR_CONFIG_DIR"
  cat > "$DSR_CONFIG_DIR/repos.yaml" <<EOF_REPOS
tools:
  $tool_name:
    repo: example/$tool_name
    local_path: $repo_dir
    language: go
    binary_name: testtool
    targets:
      - windows/arm64
    artifact_naming: "\${name}_\${version}_\${target_triple}"
    archive_format:
      windows: zip
EOF_REPOS

  mkdir -p "$DSR_CONFIG_DIR/repos.d"
  cat > "$DSR_CONFIG_DIR/repos.d/$tool_name.yaml" <<EOF_REPOS_D
tool_name: $tool_name
repo: example/$tool_name
local_path: $repo_dir
language: go
binary_name: testtool
targets:
  - windows/arm64
artifact_naming: "\${name}_\${version}_\${target_triple}"
archive_format:
  windows: zip
EOF_REPOS_D

  run_validate "$tool_name"

  local status
  status=$(json_status)
  if [[ "$status" == "ok" ]]; then
    return 0
  fi

  echo "Unexpected status: $status" >&2
  echo "Message: $(json_message)" >&2
  return 1
}

test_validate_target_mismatch_warns() {
  if ! require_command yq "yq" "Install yq: brew install yq" 2>/dev/null; then
    return 2
  fi
  if ! require_command jq "jq" "Install jq: brew install jq" 2>/dev/null; then
    return 2
  fi

  local tool_name="testtool"
  local repo_dir
  repo_dir="$(harness_tmpdir)/repo"

  write_goreleaser_config "$repo_dir" "{{ .ProjectName }}_{{ .Version }}_{{ .Os }}_{{ .Arch }}" "tar.gz" "linux, darwin" "amd64"

  local artifact_pattern='${name}_${version}_${os}_${arch}'
  write_repos_yaml "$tool_name" "$repo_dir" "$artifact_pattern" "tar.gz" "tar.gz" \
    "linux/amd64"

  run_validate "$tool_name"

  local status message
  status=$(json_status)
  message=$(json_message)
  if [[ "$status" == "warn" && "$message" == *"Targets missing in dsr config"* ]]; then
    return 0
  fi

  echo "Unexpected status/message: $status / $message" >&2
  return 1
}

test_validate_archive_format_mismatch_warns() {
  if ! require_command yq "yq" "Install yq: brew install yq" 2>/dev/null; then
    return 2
  fi
  if ! require_command jq "jq" "Install jq: brew install jq" 2>/dev/null; then
    return 2
  fi

  local tool_name="testtool"
  local repo_dir
  repo_dir="$(harness_tmpdir)/repo"

  write_goreleaser_config "$repo_dir" "{{ .ProjectName }}_{{ .Version }}_{{ .Os }}_{{ .Arch }}" "zip" "linux" "amd64"

  local artifact_pattern='${name}_${version}_${os}_${arch}'
  write_repos_yaml "$tool_name" "$repo_dir" "$artifact_pattern" "tar.gz" "tar.gz" \
    "linux/amd64"

  run_validate "$tool_name"

  local status message
  status=$(json_status)
  message=$(json_message)
  if [[ "$status" == "warn" && "$message" == *"Archive format mismatch"* ]]; then
    return 0
  fi

  echo "Unexpected status/message: $status / $message" >&2
  return 1
}

test_validate_name_template_mismatch_warns() {
  if ! require_command yq "yq" "Install yq: brew install yq" 2>/dev/null; then
    return 2
  fi
  if ! require_command jq "jq" "Install jq: brew install jq" 2>/dev/null; then
    return 2
  fi

  local tool_name="testtool"
  local repo_dir
  repo_dir="$(harness_tmpdir)/repo"

  write_goreleaser_config "$repo_dir" "{{ .ProjectName }}-{{ .Version }}-{{ .Os }}-{{ .Arch }}" "tar.gz" "linux" "amd64"

  local artifact_pattern='${name}_${version}_${os}_${arch}'
  write_repos_yaml "$tool_name" "$repo_dir" "$artifact_pattern" "tar.gz" "tar.gz" \
    "linux/amd64"

  run_validate "$tool_name"

  local status message
  status=$(json_status)
  message=$(json_message)
  if [[ "$status" == "warn" && "$message" == *"Artifact name mismatch"* ]]; then
    return 0
  fi

  echo "Unexpected status/message: $status / $message" >&2
  return 1
}

test_validate_missing_repo_and_path_errors() {
  if ! require_command yq "yq" "Install yq: brew install yq" 2>/dev/null; then
    return 2
  fi
  if ! require_command jq "jq" "Install jq: brew install jq" 2>/dev/null; then
    return 2
  fi

  local tool_name="testtool"

  mkdir -p "$DSR_CONFIG_DIR"
  cat > "$DSR_CONFIG_DIR/repos.yaml" <<EOF_REPOS
tools:
  $tool_name:
    language: go
EOF_REPOS

  run_validate "$tool_name"

  local status message
  status=$(json_status)
  message=$(json_message)
  if [[ "$status" == "error" && "$message" == *"Missing both 'repo' and 'local_path'"* ]]; then
    return 0
  fi

  echo "Unexpected status/message: $status / $message" >&2
  return 1
}

run_test() {
  local name="$1"
  local func="$2"

  ((TESTS_RUN++))
  # shellcheck disable=SC2034  # Used by test_harness for logging
  TEST_NAME="$name"
  harness_setup

  if $func; then
    # shellcheck disable=SC2034  # Used by test_harness for failure logging
    TEST_EXIT_CODE=0
    pass "$name"
  else
    local rc=$?
    if [[ $rc -eq 2 ]]; then
      # shellcheck disable=SC2034  # Used by test_harness for failure logging
      TEST_EXIT_CODE=0
      skip "$name (prereqs missing)"
    else
      # shellcheck disable=SC2034  # Used by test_harness for failure logging
      TEST_EXIT_CODE=1
      fail "$name"
    fi
  fi

  harness_teardown
}

test_validate_divergent_targets_errors() {
  if ! require_command yq "yq" "Install yq: brew install yq" 2>/dev/null; then
    return 2
  fi
  if ! require_command jq "jq" "Install jq: brew install jq" 2>/dev/null; then
    return 2
  fi

  local tool_name="testtool"
  local repo_dir
  repo_dir="$(harness_tmpdir)/repo"
  mkdir -p "$repo_dir"

  local artifact_pattern='${name}_${os}_${arch}'
  write_repos_yaml "$tool_name" "$repo_dir" "$artifact_pattern" "tar.gz" "tar.gz" \
    "linux/amd64" "darwin/amd64"
  # repos.d silently drops darwin/amd64 — exactly issue #12 instance 3.
  write_matching_repos_d "$tool_name" "$repo_dir" "$artifact_pattern" "tar.gz" "tar.gz" \
    "linux/amd64"

  run_validate "$tool_name"

  local status message
  status=$(json_status)
  message=$(json_message)
  if [[ "$status" == "error" && "$message" == *"disagree on: targets"* ]]; then
    return 0
  fi

  echo "Unexpected status/message: $status / $message" >&2
  return 1
}

test_validate_registry_only_build_key_errors() {
  if ! require_command yq "yq" "Install yq: brew install yq" 2>/dev/null; then
    return 2
  fi
  if ! require_command jq "jq" "Install jq: brew install jq" 2>/dev/null; then
    return 2
  fi

  local tool_name="testtool"
  local repo_dir
  repo_dir="$(harness_tmpdir)/repo"
  mkdir -p "$repo_dir"

  local artifact_pattern='${name}_${os}_${arch}'
  write_repos_yaml "$tool_name" "$repo_dir" "$artifact_pattern" "tar.gz" "tar.gz" \
    "linux/amd64"
  write_matching_repos_d "$tool_name" "$repo_dir" "$artifact_pattern" "tar.gz" "tar.gz" \
    "linux/amd64"
  # A build_cmd only in the registry is ignored by the build runner
  # (issue #13 instance 2: the edit lands in the file that is not read).
  yq -i ".tools.$tool_name.build_cmd = \"go build ./...\"" "$DSR_CONFIG_DIR/repos.yaml"

  run_validate "$tool_name"

  local status message
  status=$(json_status)
  message=$(json_message)
  if [[ "$status" == "error" && "$message" == *"ignored by the build runner: build_cmd"* ]]; then
    return 0
  fi

  echo "Unexpected status/message: $status / $message" >&2
  return 1
}

test_validate_tool_name_mismatch_errors() {
  if ! require_command yq "yq" "Install yq: brew install yq" 2>/dev/null; then
    return 2
  fi
  if ! require_command jq "jq" "Install jq: brew install jq" 2>/dev/null; then
    return 2
  fi

  local tool_name="testtool"
  local repo_dir
  repo_dir="$(harness_tmpdir)/repo"
  mkdir -p "$repo_dir"

  local artifact_pattern='${name}_${os}_${arch}'
  write_repos_yaml "$tool_name" "$repo_dir" "$artifact_pattern" "tar.gz" "tar.gz" \
    "linux/amd64"
  write_matching_repos_d "$tool_name" "$repo_dir" "$artifact_pattern" "tar.gz" "tar.gz" \
    "linux/amd64"
  # File named testtool.yaml but declaring another tool_name can never be
  # loaded by the build runner (issue #13 instance 1).
  yq -i '.tool_name = "othername"' "$DSR_CONFIG_DIR/repos.d/$tool_name.yaml"

  run_validate "$tool_name"

  local status message
  status=$(json_status)
  message=$(json_message)
  if [[ "$status" == "error" && "$message" == *"tool_name 'othername'"* ]]; then
    return 0
  fi

  echo "Unexpected status/message: $status / $message" >&2
  return 1
}

test_validate_missing_repos_d_warns() {
  if ! require_command yq "yq" "Install yq: brew install yq" 2>/dev/null; then
    return 2
  fi
  if ! require_command jq "jq" "Install jq: brew install jq" 2>/dev/null; then
    return 2
  fi

  local tool_name="testtool"
  local repo_dir
  repo_dir="$(harness_tmpdir)/repo"
  mkdir -p "$repo_dir"

  local artifact_pattern='${name}_${os}_${arch}'
  write_repos_yaml "$tool_name" "$repo_dir" "$artifact_pattern" "tar.gz" "tar.gz" \
    "linux/amd64"

  run_validate "$tool_name"

  local status message
  status=$(json_status)
  message=$(json_message)
  if [[ "$status" == "warn" && "$message" == *"registry-only"* ]]; then
    return 0
  fi

  echo "Unexpected status/message: $status / $message" >&2
  return 1
}

test_validate_orphan_repos_d_errors() {
  if ! require_command yq "yq" "Install yq: brew install yq" 2>/dev/null; then
    return 2
  fi
  if ! require_command jq "jq" "Install jq: brew install jq" 2>/dev/null; then
    return 2
  fi

  local tool_name="testtool"
  local repo_dir
  repo_dir="$(harness_tmpdir)/repo"
  mkdir -p "$repo_dir"

  local artifact_pattern='${name}_${os}_${arch}'
  write_repos_yaml "$tool_name" "$repo_dir" "$artifact_pattern" "tar.gz" "tar.gz" \
    "linux/amd64"
  write_matching_repos_d "$tool_name" "$repo_dir" "$artifact_pattern" "tar.gz" "tar.gz" \
    "linux/amd64"
  # A fully-formed build config that was never adopted into the registry
  # (issue #13 instance 1: invisible to dsr repos list/info).
  write_matching_repos_d "orphantool" "$repo_dir" "$artifact_pattern" "tar.gz" "tar.gz" \
    "linux/amd64"

  exec_run "$PROJECT_ROOT/dsr" --json repos validate

  local orphan_status orphan_message
  orphan_status=$(echo "$(exec_stdout)" | jq -r '.details.validated[] | select(.repo == "orphantool") | .status')
  orphan_message=$(echo "$(exec_stdout)" | jq -r '.details.validated[] | select(.repo == "orphantool") | .message')
  if [[ "$orphan_status" == "error" && "$orphan_message" == *"not registered in repos.yaml"* ]]; then
    return 0
  fi

  echo "Unexpected orphan status/message: $orphan_status / $orphan_message" >&2
  return 1
}

test_validate_windows_posix_host_path_errors() {
  if ! require_command yq "yq" "Install yq: brew install yq" 2>/dev/null; then
    return 2
  fi
  if ! require_command jq "jq" "Install jq: brew install jq" 2>/dev/null; then
    return 2
  fi

  local tool_name="testtool"
  local repo_dir
  repo_dir="$(harness_tmpdir)/repo"
  mkdir -p "$repo_dir"

  local artifact_pattern='${name}_${os}_${arch}'
  write_repos_yaml "$tool_name" "$repo_dir" "$artifact_pattern" "tar.gz" "tar.gz" \
    "windows/amd64"
  write_matching_repos_d "$tool_name" "$repo_dir" "$artifact_pattern" "tar.gz" "tar.gz" \
    "windows/amd64"
  # POSIX root for a Windows host: unbuildable (issue #8).
  yq -i '.host_paths.wlap = "/dp/testtool"' "$DSR_CONFIG_DIR/repos.d/$tool_name.yaml"
  yq -i '.tools.testtool.host_paths.wlap = "/dp/testtool"' "$DSR_CONFIG_DIR/repos.yaml"
  cat > "$DSR_CONFIG_DIR/hosts.yaml" <<'EOF_HOSTS'
hosts:
  wlap:
    platform: windows/amd64
    connection: ssh
    ssh_host: wlap
platform_mapping:
  windows/amd64: wlap
EOF_HOSTS

  run_validate "$tool_name"

  local status message
  status=$(json_status)
  message=$(json_message)
  if [[ "$status" == "error" && "$message" == *"not drive-qualified"* ]]; then
    return 0
  fi

  echo "Unexpected status/message: $status / $message" >&2
  return 1
}

test_source_only_recipe_inspection() {
  for command in yq jq python3; do
    command -v "$command" >/dev/null || return 2
  done
  python3 -c 'import jsonschema' >/dev/null 2>&1 || return 2
  DSR_INSPECTION_ROOT="$PROJECT_ROOT" DSR_INSPECTION_WORK="$TEST_TMPDIR" python3 - <<'PY'
import json
import os
from pathlib import Path
import stat
import subprocess
import sys

from jsonschema import Draft202012Validator

root = Path(os.environ['DSR_INSPECTION_ROOT'])
work = Path(os.environ['DSR_INSPECTION_WORK']) / 'source-inspection'
work.mkdir()
command = Path(os.environ.get('DSR_REPOS_INSPECTION_DSR', root / 'dsr'))
validators = [Draft202012Validator(json.loads((root / 'schemas' / name).read_text()))
              for name in ('envelope.json', 'repos-details.json')]
checks = failures = 0
serial = 0


def check(label, condition):
    global checks, failures
    checks += 1
    if not condition:
        failures += 1
    print(('PASS: ' if condition else 'FAIL: ') + label, flush=True)


def fixture(label):
    case = work / label
    (case / 'config' / 'repos.d').mkdir(parents=True)
    (case / 'repo').mkdir()
    (case / 'logs').mkdir()
    recipe = dict(tool_name='source-tool', repo='example/source-project',
                  local_path=str(case / 'repo'), publication_mode='source-only',
                  enabled=False)
    path = case / 'config' / 'repos.d' / 'source-tool.yaml'
    path.write_text(json.dumps(recipe) + '\n')
    return case, recipe, path


def snapshot(case):
    entries = {}
    for name in ('config', 'state', 'cache', 'repo'):
        start = case / name
        paths = [start] + sorted(start.rglob('*')) if start.exists() else [start]
        for path in paths:
            if not path.exists() and not path.is_symlink():
                entries[str(path.relative_to(case))] = None
                continue
            details = path.lstat()
            data = os.readlink(path) if path.is_symlink() else (
                path.read_bytes() if path.is_file() else None)
            entries[str(path.relative_to(case))] = (
                details.st_dev, details.st_ino, stat.S_IMODE(details.st_mode), data)
    return entries


def invoke(case, *arguments):
    global serial
    serial += 1
    env = dict(os.environ, DSR_CONFIG_DIR=str(case / 'config'),
               DSR_CONFIG_FILE=str(case / 'config' / 'config.yaml'),
               DSR_REPOS_FILE=str(case / 'config' / 'repos.yaml'),
               DSR_HOSTS_FILE=str(case / 'config' / 'hosts.yaml'),
               DSR_STATE_DIR=str(case / 'state'), DSR_CACHE_DIR=str(case / 'cache'),
               ACT_REPOS_DIR=str(case / 'config' / 'repos.d'),
               DSR_LOG_FILE=str(case / 'config' / 'repos.d' / 'source-tool.yaml'),
               NO_COLOR='1')
    before = snapshot(case)
    result = subprocess.run(['bash', str(command), '--json', 'repos', *arguments],
                            env=env, text=True, capture_output=True, timeout=20)
    (case / 'logs' / (str(serial) + '.stdout')).write_text(result.stdout)
    (case / 'logs' / (str(serial) + '.stderr')).write_text(result.stderr)
    check(case.name + ': ' + ' '.join(arguments) + ' preserves all input bytes and identities',
          snapshot(case) == before)
    payload = {}
    if result.stdout.strip():
        try:
            payload = json.loads(result.stdout)
            validators[0].validate(payload)
            validators[1].validate(payload.get('details'))
        except Exception as error:
            check(case.name + ': structured response validates: ' + str(error), False)
    return result, payload


def valid_source_row(payload, status='ok'):
    return any(row.get('repo') == 'source-tool' and row.get('status') == status and
               row.get('publication_mode') == 'source-only' and row.get('naming') == {}
               for row in payload.get('details', {}).get('validated', []))


case, recipe, path = fixture('without-registry')
result, payload = invoke(case, 'info', 'source-tool')
check('info reads the complete disabled source recipe without a registry',
      result.returncode == 0 and payload.get('details', {}).get('repos') ==
      [dict(recipe, name='source-tool')])
for arguments in (('validate', '--repo', 'source-tool'), ('validate',),
                  ('validate', '--naming', 'source-tool')):
    result, payload = invoke(case, *arguments)
    check('source-only validation works for ' + ' '.join(arguments),
          result.returncode == 0 and valid_source_row(payload))
check('read-only source inspection does not create a legacy registry',
      not (case / 'config' / 'repos.yaml').exists())
result, payload = invoke(case, 'info', 'missing')
check('unknown info names fail truthfully', result.returncode == 4)
result, payload = invoke(case, 'validate', '--repo', 'missing')
check('unknown validation names fail truthfully', result.returncode == 4)

case, recipe, path = fixture('unrelated-native-registry')
registry = case / 'config' / 'repos.yaml'
registry.write_text(json.dumps({'tools': {'native': {'repo': 'example/native'}}}))
result, payload = invoke(case, 'info', 'source-tool')
check('unrelated registry rows do not hide the source-only recipe',
      result.returncode == 0 and payload.get('details', {}).get('repos') ==
      [dict(recipe, name='source-tool')])
result, payload = invoke(case, 'validate')
check('mixed validation preserves native registry-only warnings and source-only success',
      result.returncode == 0 and valid_source_row(payload) and
      any(row.get('repo') == 'native' and row.get('status') == 'warn' and
          'registry-only' in row.get('message', '')
          for row in payload.get('details', {}).get('validated', [])))

for label, value in [('matching', dict(repo='example/source-project')),
                     ('null', None), ('scalar', 'not a mapping')]:
    case, recipe, path = fixture('registry-conflict-' + label)
    (case / 'config' / 'repos.yaml').write_text(json.dumps({'tools': {'source-tool': value}}))
    for arguments in (('info', 'source-tool'), ('validate', 'source-tool')):
        result, payload = invoke(case, *arguments)
        check(label + ' legacy registry authority is refused by ' + arguments[0],
              result.returncode != 0)

for label, changes in [
    ('enabled-null', {'enabled': None}), ('enabled-string', {'enabled': 'false'}),
    ('binary-fields', {'targets': ['linux/amd64']}),
    ('inheritance', {'extends': 'native.yaml'}),
    ('name-mismatch', {'tool_name': 'different'}),
    ('relative-path', {'local_path': 'relative'}),
]:
    case, recipe, path = fixture('invalid-' + label)
    recipe.update(changes)
    path.write_text(json.dumps(recipe))
    (case / 'config' / 'repos.yaml').write_text('tools: {}\n')
    for arguments in (('info', 'source-tool'), ('validate', 'source-tool')):
        result, payload = invoke(case, *arguments)
        check(label + ' source configuration is refused by ' + arguments[0],
              result.returncode != 0)

for label in ('duplicate', 'multidocument', 'symlink', 'dangling-link', 'directory'):
    case, recipe, path = fixture('unsafe-' + label)
    (case / 'config' / 'repos.yaml').write_text('tools: {}\n')
    if label == 'duplicate':
        path.write_text('tool_name: source-tool\nrepo: example/source-project\n'
                        'local_path: ' + recipe['local_path'] + '\n'
                        'publication_mode: source-only\nenabled: false\nenabled: true\n')
    elif label == 'multidocument':
        path.write_text(json.dumps(recipe) + '\n---\n' + json.dumps(recipe) + '\n')
    elif label == 'symlink':
        retained = case / 'retained-recipe.yaml'
        path.rename(retained)
        path.symlink_to(retained)
    else:
        path.rename(case / 'retained-recipe.yaml')
        if label == 'dangling-link':
            path.symlink_to(case / 'missing-recipe.yaml')
        else:
            path.mkdir()
    for arguments in (('info', 'source-tool'), ('validate', 'source-tool')):
        result, payload = invoke(case, *arguments)
        check(label + ' source input is refused by ' + arguments[0], result.returncode != 0)
    result, payload = invoke(case, 'validate')
    check(label + ' source input cannot disappear from unfiltered validation',
          result.returncode != 0)

case, recipe, path = fixture('unavailable-checkout')
recipe['local_path'] = str(case / 'not-checked-out')
path.write_text(json.dumps(recipe))
result, payload = invoke(case, 'info', 'source-tool')
check('info retains source metadata when its checkout is unavailable', result.returncode == 0)
result, payload = invoke(case, 'validate', 'source-tool')
check('validation reports unavailable source checkout as a warning',
      result.returncode == 0 and valid_source_row(payload, 'warn'))

case, recipe, path = fixture('native-orphan')
(case / 'config' / 'repos.yaml').write_text('tools: {}\n')
native = case / 'config' / 'repos.d' / 'native.yaml'
native.write_text(json.dumps(dict(tool_name='native', repo='example/native',
                                  local_path=str(case / 'repo'), language='go',
                                  targets=['linux/amd64'])))
result, payload = invoke(case, 'validate')
check('source-only support does not admit unregistered native build recipes',
      result.returncode != 0 and valid_source_row(payload) and
      any(row.get('repo') == 'native' and row.get('status') == 'error' and
          'not registered in repos.yaml' in row.get('message', '')
          for row in payload.get('details', {}).get('validated', [])))

case, recipe, path = fixture('literal-native-name')
(case / 'config' / 'repos.yaml').write_text(json.dumps({'tools': {
    'native.one': {'repo': 'example/correct', 'enabled': False},
    'native': {'one': {'repo': 'example/wrong'}},
}}))
result, payload = invoke(case, 'info', 'native.one')
check('native info selects dotted tool names literally',
      result.returncode == 0 and payload.get('details', {}).get('repos') ==
      [dict(repo='example/correct', enabled=False, name='native.one')])
check('info is an admitted repository response action',
      not list(validators[1].iter_errors({'action': 'info', 'repos': [
          dict(name='native.one', repo='example/correct')]})))
print(f'Source-only inspection checks: {checks}, failures: {failures}', flush=True)
sys.exit(1 if failures else 0)
PY
}

main() {
  if [[ "${1:-}" == --symlinks ]]; then
    run_test "native_and_source_symlink_boundaries" test_native_and_source_symlink_boundaries
    [[ "$TESTS_FAILED" == 0 && "$TESTS_SKIPPED" == 0 ]]
    return $?
  fi
  if [[ "${1:-}" == --source-only ]]; then
    run_test "source_only_recipe_inspection" test_source_only_recipe_inspection
    [[ "$TESTS_FAILED" == 0 ]]
    return $?
  fi
  run_test "validate_ok_with_matching_goreleaser" test_validate_ok_with_matching_goreleaser
  run_test "native_and_source_symlink_boundaries" test_native_and_source_symlink_boundaries
  run_test "validate_windows_arm64_target_triple" test_validate_windows_arm64_target_triple
  run_test "validate_target_mismatch_warns" test_validate_target_mismatch_warns
  run_test "validate_archive_format_mismatch_warns" test_validate_archive_format_mismatch_warns
  run_test "validate_name_template_mismatch_warns" test_validate_name_template_mismatch_warns
  run_test "validate_missing_repo_and_path_errors" test_validate_missing_repo_and_path_errors
  run_test "validate_divergent_targets_errors" test_validate_divergent_targets_errors
  run_test "validate_registry_only_build_key_errors" test_validate_registry_only_build_key_errors
  run_test "validate_tool_name_mismatch_errors" test_validate_tool_name_mismatch_errors
  run_test "validate_missing_repos_d_warns" test_validate_missing_repos_d_warns
  run_test "validate_orphan_repos_d_errors" test_validate_orphan_repos_d_errors
  run_test "validate_windows_posix_host_path_errors" test_validate_windows_posix_host_path_errors
  run_test "source_only_recipe_inspection" test_source_only_recipe_inspection

  echo ""
  echo "Tests run: $TESTS_RUN"
  echo "Passed:    $TESTS_PASSED"
  echo "Skipped:   $TESTS_SKIPPED"
  echo "Failed:    $TESTS_FAILED"

  if [[ $TESTS_FAILED -ne 0 ]]; then
    exit 1
  fi
}

main "$@"
