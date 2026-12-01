#!/usr/bin/env bash
# test_install_gen.sh - Unit tests for install_gen.sh
#
# Tests cache/offline mode and gh release download fallback.
#
# Run: ./scripts/tests/test_install_gen.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

# Test counters
TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0

# Colors
RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
NC=$'\033[0m'

pass() { ((TESTS_PASSED++)); echo "${GREEN}PASS${NC}: $1"; }
fail() { ((TESTS_FAILED++)); echo "${RED}FAIL${NC}: $1"; }

decode_b64() {
    if base64 -d >/dev/null 2>&1 <<< ""; then
        base64 -d
    else
        base64 -D
    fi
}

# Temp directory for test isolation
TEMP_DIR=""

setup() {
    TEMP_DIR=$(mktemp -d)
    TEMP_DIR=$(cd "$TEMP_DIR" && pwd -P) || return 1
    export XDG_CONFIG_HOME="$TEMP_DIR/config"
    export XDG_CACHE_HOME="$TEMP_DIR/cache"
    export DSR_CONFIG_DIR="$TEMP_DIR/config/dsr"
    export DSR_CACHE_DIR="$TEMP_DIR/cache/dsr"
    export DSR_INSTALLER_DIR="$TEMP_DIR/generated-installers"
    mkdir -p "$DSR_CONFIG_DIR/repos.d"
    mkdir -p "$DSR_CACHE_DIR/installers"
}

teardown() {
    if [[ -n "$TEMP_DIR" && -d "$TEMP_DIR" && "${DSR_TEST_KEEP_TEMP:-0}" != 1 ]]; then
        rm -rf "$TEMP_DIR"
    fi
}

# ============================================================================
# Tests: Template Cache Logic
# ============================================================================

test_template_cache_path_logic() {
    ((TESTS_RUN++))
    setup

    source "$PROJECT_ROOT/src/install_gen.sh"

    local template
    template=$(_install_gen_template 2>/dev/null)

    # Verify cache path construction logic exists
    # Note: use <<< to avoid SIGPIPE with grep -q on large templates under pipefail
    if grep -q 'echo "\${_CACHE_DIR}/\${TOOL_NAME}/' <<< "$template"; then
        pass "template has cache path construction"
    else
        fail "template missing cache path construction"
    fi

    teardown
}

test_template_cache_get_logic() {
    ((TESTS_RUN++))
    setup

    source "$PROJECT_ROOT/src/install_gen.sh"

    local template
    template=$(_install_gen_template 2>/dev/null)

    # A cache hit must be a nonempty regular file, never a symlink.
    if grep -qF 'if [[ -f "$cache_file" && ! -L "$cache_file" && -s "$cache_file" ]]' <<< "$template"; then
        pass "template has cache file check"
    else
        fail "template missing cache file check"
    fi

    teardown
}

test_template_cache_put_logic() {
    ((TESTS_RUN++))
    setup

    source "$PROJECT_ROOT/src/install_gen.sh"

    local template
    template=$(_install_gen_template 2>/dev/null)

    # Verify cache put creates directories and writes the cache entry
    # atomically: payload and sidecars are copied into a private stage in
    # the cache directory, then renamed into place. A direct
    # `cp "$src_file" "$cache_file"` left truncated files after a Ctrl-C.
    if grep -qF 'mkdir -p "$cache_dir"' <<< "$template" && \
       grep -qF 'stage=$(mktemp -d "$cache_dir/.verified.XXXXXXXX")' <<< "$template" && \
       grep -qF 'cp -- "$src_file$suffix" "$stage/payload$suffix"' <<< "$template" && \
       grep -qF 'mv -f -- "$stage/payload$suffix" "$cache_file$suffix"' <<< "$template"; then
        pass "template has cache put logic (atomic write)"
    else
        fail "template missing atomic cache put logic"
    fi

    teardown
}

test_template_offline_mode_error() {
    ((TESTS_RUN++))
    setup

    source "$PROJECT_ROOT/src/install_gen.sh"

    local template
    template=$(_install_gen_template 2>/dev/null)

    # Verify offline mode fails fast with clear error
    if grep -q 'Offline mode: no cached archive' <<< "$template"; then
        pass "template has offline mode error message"
    else
        fail "template missing offline mode error message"
    fi

    teardown
}

# ============================================================================
# Tests: Template Generation
# ============================================================================

test_template_has_cache_flags() {
    ((TESTS_RUN++))
    setup

    source "$PROJECT_ROOT/src/install_gen.sh"

    # Get the template content
    local template
    template=$(_install_gen_template 2>/dev/null)

    if grep -q -- "--cache-dir" <<< "$template"; then
        pass "template includes --cache-dir flag"
    else
        fail "template missing --cache-dir flag"
    fi

    teardown
}

test_template_has_offline_flag() {
    ((TESTS_RUN++))
    setup

    source "$PROJECT_ROOT/src/install_gen.sh"

    local template
    template=$(_install_gen_template 2>/dev/null)

    if grep -q -- "--offline" <<< "$template"; then
        pass "template includes --offline flag"
    else
        fail "template missing --offline flag"
    fi

    teardown
}

test_template_has_prefer_gh_flag() {
    ((TESTS_RUN++))
    setup

    source "$PROJECT_ROOT/src/install_gen.sh"

    local template
    template=$(_install_gen_template 2>/dev/null)

    if grep -q -- "--prefer-gh" <<< "$template"; then
        pass "template includes --prefer-gh flag"
    else
        fail "template missing --prefer-gh flag"
    fi

    teardown
}

test_template_has_gh_download_function() {
    ((TESTS_RUN++))
    setup

    source "$PROJECT_ROOT/src/install_gen.sh"

    local template
    template=$(_install_gen_template 2>/dev/null)

    # Every release asset (payload and sidecars) is fetched by one function
    # with a gh release download fallback for private or throttled repos.
    if grep -qF '_fetch_release_asset() {' <<< "$template" && \
       grep -qF '_installer_run_gh --bounded-output "$dest" "$maximum" release download "$_VERSION" --repo "github.com/$REPO" --pattern "$asset"' <<< "$template"; then
        pass "template includes gh release download fallback"
    else
        fail "template missing gh release download fallback"
    fi

    teardown
}

test_template_has_cache_get_function() {
    ((TESTS_RUN++))
    setup

    source "$PROJECT_ROOT/src/install_gen.sh"

    local template
    template=$(_install_gen_template 2>/dev/null)

    if grep -q "_cache_get" <<< "$template"; then
        pass "template includes _cache_get function"
    else
        fail "template missing _cache_get function"
    fi

    teardown
}

test_template_has_skill_archive_support() {
    ((TESTS_RUN++))
    setup

    source "$PROJECT_ROOT/src/install_gen.sh"

    local template
    template=$(_install_gen_template 2>/dev/null)

    if grep -q "_SKILL_ARCHIVE_B64" <<< "$template" && \
       grep -q "_install_skill_archive_to_dir" <<< "$template"; then
        pass "template includes skill archive support"
    else
        fail "template missing skill archive support"
    fi

    teardown
}

test_template_maps_windows_arm64_target_triple() {
    ((TESTS_RUN++))
    setup

    source "$PROJECT_ROOT/src/install_gen.sh"

    local template
    template=$(_install_gen_template 2>/dev/null)

    if grep -Fq 'windows/arm64) echo "aarch64-pc-windows-msvc"' <<< "$template"; then
        pass "generated installer maps windows/arm64 target triple"
    else
        fail "generated installer has incorrect windows/arm64 target triple"
    fi

    teardown
}

test_generated_installer_embeds_full_skill_tree() {
    ((TESTS_RUN++))
    setup

    local tool_root="$TEMP_DIR/demo-tool"
    mkdir -p "$tool_root/.claude/skills/demo-tool/references"

    cat > "$tool_root/.claude/skills/demo-tool/SKILL.md" <<'EOF'
---
name: demo-tool
description: Demo skill
---

# Demo Tool
EOF

    cat > "$tool_root/.claude/skills/demo-tool/references/EXTRA.md" <<'EOF'
# Extra Reference
EOF

    cat > "$DSR_CONFIG_DIR/repos.d/demo-tool.yaml" <<EOF
tool_name: demo-tool
repo: example/demo-tool
local_path: $tool_root
language: go
binary_name: demo-tool
artifact_naming: "\${name}_\${version}_\${os}_\${arch}"
archive_format:
  linux: tar.gz
  darwin: tar.gz
  windows: zip
EOF

    source "$PROJECT_ROOT/src/install_gen.sh"

    local generated_installer
    generated_installer="$(install_gen_create demo-tool)"

    local archive_b64
    archive_b64="$(sed -n "s/^_SKILL_ARCHIVE_B64='\\(.*\\)'/\\1/p" "$generated_installer")"

    if [[ -z "$archive_b64" ]]; then
        fail "generated installer missing embedded skill archive"
        teardown
        return
    fi

    local archive_listing
    archive_listing="$(printf '%s' "$archive_b64" | decode_b64 | tar -tzf -)"

    if grep -qx './SKILL.md' <<< "$archive_listing" && \
       grep -qx './references/EXTRA.md' <<< "$archive_listing"; then
        pass "generated installer embeds full skill tree"
    else
        fail "generated installer did not embed full skill tree"
    fi

    teardown
}

test_generator_preserves_caller_selection() {
    setup
    source "$PROJECT_ROOT/src/install_gen.sh"
    cat > "$DSR_CONFIG_DIR/repos.d/caller-state.yaml" <<'CONFIG'
tool_name: caller-state
repo: example/caller-state
binary_name: caller-state
language: go
CONFIG
    local scenario status expected_status platform triple arch alias
    for scenario in success invalid-signing-key; do
        ((TESTS_RUN++))
        platform=caller-platform triple=caller-triple arch=caller-arch alias=caller-alias
        expected_status=0
        if [[ "$scenario" == invalid-signing-key ]]; then
            printf 'minisign_pubkey: invalid-key\n' >> "$DSR_CONFIG_DIR/repos.d/caller-state.yaml"
            expected_status=4
        fi
        status=0
        # Call directly, as a sourced API client does. Command substitution
        # would conceal writes to the caller's platform and naming state.
        install_gen_create caller-state > "$TEMP_DIR/generate.out" 2> "$TEMP_DIR/generate.err" || status=$?
        if [[ "$status" -eq "$expected_status" &&
              "$platform:$triple:$arch:$alias" == caller-platform:caller-triple:caller-arch:caller-alias ]]; then
            pass "$scenario generation preserves caller platform and naming state"
        else
            fail "$scenario generation changed caller state or returned unexpected status $status"
        fi
    done
    teardown
}

test_go_source_tags() {
    local dependency
    ((TESTS_RUN++))
    for dependency in jq yq python3; do
        command -v "$dependency" >/dev/null || { fail "Go source tag generation requires $dependency"; return; }
    done
    if python3 - "$PROJECT_ROOT" <<'PY'
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile

project = Path(sys.argv[1])
work = Path(tempfile.mkdtemp(prefix='dsr-generator-go-tags-'))
print('Go tag generator evidence: ' + str(work), flush=True)
config = work / 'config/repos.d/go-tags.yaml'
config.parent.mkdir(parents=True)
env = os.environ.copy()
for name in ('DSR_CONFIG_FILE', 'DSR_REPOS_FILE', 'ACT_REPOS_DIR', 'DSR_HOSTS_FILE'):
    env.pop(name, None)
env.update(DSR_CONFIG_DIR=str(work / 'config'), DSR_INSTALLER_DIR=str(work / 'installers'),
           DSR_CACHE_DIR=str(work / 'cache'), XDG_CONFIG_HOME=str(work / 'xdg-config'))
base = dict(tool_name='go-tags', repo='example/go-tags', binary_name='go-tags',
            language='go', targets=['windows/amd64'])

def run(mode):
    script = 'source "$1/src/install_gen.sh" || exit; if [[ "$2" == bash ]]; then install_gen_create go-tags; else _install_gen_windows_policy "$3" go-tags; fi'
    return subprocess.run(['bash', '-c', script, '_', str(project), mode, str(config)],
                          env=env, capture_output=True, text=True, timeout=45)

def values(script, variable):
    found = re.search(r'^' + variable + r'=\((.*?)\)\n', script, re.M | re.S)
    assert found, variable
    return shlex.split(found.group(1))

checks = 0
for name, changes, tags in (
    ('absent', {}, []),
    ('empty', {'source_go_tags': []}, []),
    ('ordered', {'source_go_tags': ['sqlite', 'cli.feature', 'Case', 'case']}, ['sqlite', 'cli.feature', 'Case', 'case']),
    ('literal-marker', {'source_go_tags': ['__SOURCE_CARGO_FEATURES__', '__SOURCE_CARGO_NO_DEFAULT_FEATURES__']},
                      ['__SOURCE_CARGO_FEATURES__', '__SOURCE_CARGO_NO_DEFAULT_FEATURES__']),
    ('maximum', {'source_go_tags': ['t%d' % i for i in range(63)] + ['a' * 128]},
                ['t%d' % i for i in range(63)] + ['a' * 128]),
):
    config.write_text(json.dumps(dict(base, **changes)))
    generated = run('bash')
    assert generated.returncode == 0, (name, generated.stderr)
    output = Path(generated.stdout.strip())
    source = output.read_text()
    assert values(source, 'SOURCE_GO_TAGS') == tags, name
    assert values(source, 'SOURCE_CARGO_FEATURES') == [], name
    subprocess.run(['bash', '-n', str(output)], check=True, capture_output=True)
    windows = run('windows')
    assert windows.returncode == 0, (name, windows.stderr)
    assert json.loads(windows.stdout)['source']['go_tags'] == tags, (name, windows.stdout)
    checks += 1
    print('PASS: generated Bash and Windows Go tag policy ' + name, flush=True)

config.write_text(json.dumps(dict(base, language='rust', source_features=['__SOURCE_GO_TAGS__'])))
rust = run('bash')
assert rust.returncode == 0, rust.stderr
assert values(Path(rust.stdout.strip()).read_text(), 'SOURCE_CARGO_FEATURES') == ['__SOURCE_GO_TAGS__']
checks += 1
print('PASS: Rust feature text resembling the Go marker remains literal', flush=True)

output = work / 'installers/go-tags/install.sh'
previous = output.read_bytes()
invalid = [None, 'cli', {}, [False], [2], [''], ['cli', 'cli'], ['cli,sqlite'],
           ['two tags'], ['-race'], ['cli/feature'], ['cli\n'], ['é'], ['.cli'],
           ['a' * 129], ['tag%d' % i for i in range(65)]]
recipes = [('invalid-' + str(index), dict(base, source_go_tags=tags)) for index, tags in enumerate(invalid)]
recipes += [('non-go-' + language, dict(base, language=language, source_go_tags=[]))
            for language in ('rust', 'bun', 'typescript')]
missing_language = dict(base, source_go_tags=[])
missing_language.pop('language')
recipes.append(('missing-language', missing_language))
for name, recipe in recipes:
    config.write_text(json.dumps(recipe))
    for mode in ('bash', 'windows'):
        result = run(mode)
        assert result.returncode == 4, (name, mode, result.returncode, result.stderr)
        assert output.read_bytes() == previous, (name, mode, 'replaced an existing installer')
    checks += 1
    print('PASS: both generators reject ' + name + ' without replacing the installer', flush=True)
print('Go tag generation checks: %d passed' % checks, flush=True)
PY
    then pass 'Go source tags are typed, literal and consistent across generated runtimes'
    else fail 'Go source tag generation or admission failed'; fi
}

# ============================================================================
# Cleanup
# ============================================================================

cleanup() {
    teardown 2>/dev/null || true
}
trap cleanup EXIT

# ============================================================================
# Run All Tests
# ============================================================================

echo "=== Unit Tests: install_gen.sh ==="
echo ""

if [[ "${1:-}" == --go-tags-only ]]; then
    test_go_source_tags
    [[ $TESTS_FAILED -eq 0 ]]; exit $?
fi

echo "Template Cache Logic:"
test_template_cache_path_logic
test_template_cache_get_logic
test_template_cache_put_logic
test_template_offline_mode_error

echo ""
echo "Template Flags:"
test_template_has_cache_flags
test_template_has_offline_flag
test_template_has_prefer_gh_flag
test_template_has_gh_download_function
test_template_has_cache_get_function
test_template_has_skill_archive_support
test_template_maps_windows_arm64_target_triple
test_generated_installer_embeds_full_skill_tree
test_generator_preserves_caller_selection
test_go_source_tags

echo ""
echo "=========================================="
echo "Tests run:    $TESTS_RUN"
echo "Passed:       $TESTS_PASSED"
echo "Failed:       $TESTS_FAILED"
echo "=========================================="

[[ $TESTS_FAILED -eq 0 ]] && exit 0 || exit 1
