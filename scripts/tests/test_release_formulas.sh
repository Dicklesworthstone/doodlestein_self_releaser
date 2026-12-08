#!/usr/bin/env bash
# Offline release-formula integration tests. Recipe parsing, downloads to real
# files, SHA256, Git clones/commits/pushes and workspace retention are exercised.
# Only GitHub API/transport boundaries are fixtures; no formula is evaluated.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
source "$PROJECT_ROOT/src/github.sh"
# shellcheck source=src/release_formulas.sh
source "${FORMULAS_TEST_MODULE:-$PROJECT_ROOT/src/release_formulas.sh}"

ROOT=$(mktemp -d "${TMPDIR:-/tmp}/dsr-formulas-tests.XXXXXXXX") || exit 1
# Retain fixtures and diagnostics for failed-test investigation.
printf 'Test workspace: %s\n' "$ROOT"
PASS=0 FAIL=0
check() {
    local name="$1"
    shift
    if "$@"; then printf 'PASS %s\n' "$name"; PASS=$((PASS + 1))
    else printf 'FAIL %s\n' "$name"; FAIL=$((FAIL + 1)); fi
}
equal() { [[ "$1" == "$2" ]]; }
nonzero() { [[ "$1" -ne 0 ]]; }
json_is() { jq -e "$2" "$1" >/dev/null; }
log_info() { printf 'INFO %s\n' "$*" >&2; }
log_error() { printf 'ERROR %s\n' "$*" >&2; }
log_warn() { printf 'WARN %s\n' "$*" >&2; }
json_envelope() { jq -nc --arg command "$1" --arg status "$2" --argjson code "$3" --argjson details "$4" \
    '{command:$command,status:$status,exit_code:$code,details:$details}'; }

export GIT_AUTHOR_NAME='DSR test' GIT_AUTHOR_EMAIL='dsr-test@example.invalid'
export GIT_COMMITTER_NAME='DSR test' GIT_COMMITTER_EMAIL='dsr-test@example.invalid'
export GIT_CONFIG_NOSYSTEM=1
export GIT_CONFIG_GLOBAL=/dev/null
export NO_COLOR=1

CASE="" SCENARIO="" API_CALLS="" GIT_CALLS="" TAG_CALLS=""
FORMULA_INTERRUPT_STAGE='' FORMULA_INTERRUPT_CODE=130
SHA=0123456789abcdef0123456789abcdef01234567
HASH=""

seed() {
    CASE="$ROOT/$1" SCENARIO="$1"
    mkdir -p "$CASE/homebrew-source/Formula" "$CASE/scoop-source/bucket" "$CASE/config" "$CASE/tmp"
    API_CALLS="$CASE/api.calls" GIT_CALLS="$CASE/git.calls" TAG_CALLS="$CASE/tag.calls"
    : > "$API_CALLS"; : > "$GIT_CALLS"; : > "$TAG_CALLS"
    : > "$CASE/operations"
    printf 'verified release bytes\n' > "$CASE/payload"
    HASH=$(sha256sum "$CASE/payload" | awk '{print $1}')
    cat > "$CASE/homebrew-source/Formula/tool.rb" <<'RUBY'
class Tool < Formula
  desc "An é tool"
  version "1.0.0"
  on_macos do
    on_arm do
      url "https://github.com/owner/tool/releases/download/v#{version}/tool-#{version}-aarch64-apple-darwin.tar.gz"
      # A comment between the matched URL and its hash is preserved.
      sha256 "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    end
    on_intel do
      url "https://github.com/owner/tool/releases/download/v1.0.0/tool-1.0.0-x86_64-apple-darwin.tar.gz"
      sha256 "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    end
  end
  on_linux do
    url "https://github.com/owner/tool/releases/download/v1.0.0/tool-linux-x86_64.tar.gz"
    sha256 "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  end
  resource "fixture" do
    url "https://example.org/old-resource.tar.gz"
    version "99.0.0"
    sha256 "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
  end
  bottle do
    sha256 cellar: :any_skip_relocation, arm64_sonoma: "unchanged-bottle"
  end
  def install
    bin.install "tool"
  end
  test do
    assert_match version.to_s, shell_output("#{bin}/tool --version")
  end
end
RUBY
    cat > "$CASE/scoop-source/bucket/tool.json" <<'JSON'
{
  "version":"1.0.0",
  "description":"Preserve all custom recipe fields",
  "architecture":{
    "64bit":{"url":"https://github.com/owner/tool/releases/download/v1.0.0/tool-1.0.0-x86_64-pc-windows-msvc.zip","hash":"old-intel","extract_dir":"tool-1.0.0"},
    "arm64":{"url":"https://github.com/owner/tool/releases/download/v1.0.0/tool-1.0.0-aarch64-pc-windows-msvc.zip#/tool.zip","hash":"old-arm"}
  },
  "bin":[["tool.exe","tool"]],
  "pre_install":"Write-Host 'preserved'",
  "autoupdate":{"architecture":{"64bit":{"url":"https://github.com/owner/tool/releases/download/v$version/tool-$version-x86_64-pc-windows-msvc.zip"}}}
}
JSON
    case "$SCENARIO" in
        package-alias)
            cp "$CASE/homebrew-source/Formula/tool.rb" "$CASE/homebrew-source/Formula/ee.rb" || return 1
            cp "$CASE/scoop-source/bucket/tool.json" "$CASE/scoop-source/bucket/ee.json" || return 1 ;;
        flat-bucket|linked-bucket|truncated-bucket)
            mv "$CASE/scoop-source/bucket/tool.json" "$CASE/scoop-source/tool.json" || return 1
            if [[ "$SCENARIO" == linked-bucket ]]; then
                mv "$CASE/scoop-source/bucket" "$CASE/scoop-source/elsewhere" || return 1
                ln -s elsewhere "$CASE/scoop-source/bucket" || return 1
            fi ;;
        shadowed-root) printf 'inactive root copy\n' > "$CASE/scoop-source/tool.json" ;;
        missing-nested)
            mv "$CASE/scoop-source/bucket/tool.json" "$CASE/scoop-source/tool.json" || return 1
            printf '{}\n' > "$CASE/scoop-source/bucket/another.json" ;;
        linked-manifest)
            mv "$CASE/scoop-source/bucket/tool.json" "$CASE/scoop-source/tool.json" || return 1
            ln -s ../tool.json "$CASE/scoop-source/bucket/tool.json" || return 1 ;;
    esac
    local name id=10 inventory='[]' size asset manager
    size=$(wc -c < "$CASE/payload"); size="${size//[[:space:]]/}"
    for name in tool-1.0.1-aarch64-apple-darwin.tar.gz tool-1.0.1-x86_64-apple-darwin.tar.gz \
        tool-linux-x86_64.tar.gz tool-1.0.1-x86_64-pc-windows-msvc.zip tool-1.0.1-aarch64-pc-windows-msvc.zip; do
        id=$((id + 1))
        asset=$(jq -nc --arg name "$name" --argjson id "$id" --argjson size "$size" --arg hash "$HASH" \
            '{id:$id,name:$name,size:$size,state:"uploaded",digest:("sha256:"+$hash),
              created_at:"2026-09-01T00:00:00Z",updated_at:"2026-09-01T00:00:00Z"}')
        inventory=$(jq -nc --argjson inventory "$inventory" --argjson asset "$asset" '$inventory+[$asset]')
    done
    printf '%s\n' "$inventory" > "$CASE/assets.json"
    for manager in homebrew scoop; do
        command git init -q -b main "$CASE/$manager-source" || return 1
        command git -C "$CASE/$manager-source" add . || return 1
        command git -C "$CASE/$manager-source" commit -qm seed || return 1
        command git clone -q --bare "$CASE/$manager-source" "$CASE/$manager.git" || return 1
    done
    export DSR_CONFIG_DIR="$CASE/config" DSR_STATE_DIR="$CASE/state" TMPDIR="$CASE/tmp"
}

# Existing adapter contracts, stubbed at the authenticated GitHub boundary.
gh_check() { [[ "$SCENARIO" != no-auth ]]; }
gh_check_token() { [[ "$SCENARIO" != no-auth ]]; }
_gh_resolve_token() { [[ "$SCENARIO" != no-auth ]] && printf 'fixture-token\n'; }
act_load_repo_config() { [[ "$1" == tool ]]; }
act_get_repo() { printf 'owner/tool\n'; }
git_ops_version_to_tag() { printf 'v%s\n' "${1#v}"; }
_gh_asset_sha256() { sha256sum "$1" | awk '{print $1}'; }
gh_resolve_tag_sha() {
    printf 'tag\n' >> "$TAG_CALLS"
    formula_interrupt initial-tag || return $?
    if [[ $(wc -l < "$TAG_CALLS") -gt 1 ]]; then
        formula_interrupt revalidate-tag || return $?
    fi
    if [[ "$SCENARIO" == moved-tag && $(wc -l < "$TAG_CALLS") -gt 1 ]]; then
        printf '1111111111111111111111111111111111111111\n'
    else printf '%s\n' "$SHA"; fi
}
_gh_find_release_asset() {
    printf 'asset %s %s %s\n' "$1" "$2" "$3" >> "$API_CALLS"
    formula_interrupt find-asset || return $?
    local result
    if [[ "$SCENARIO" == finalized && "$3" == sbom-manifest.spdx.json ]]; then
        jq -nc --arg name "$3" --argjson size "$(wc -c < "$CASE/aggregate.json")" \
            '{id:77,name:$name,state:"uploaded",size:$size}'
        return
    fi
    [[ "$SCENARIO" != missing-arm || "$3" != *aarch64-pc-windows* ]] || return 1
    result=$(jq -c --arg name "$3" '[.[] | select(.name==$name)]' "$CASE/assets.json") || return 8
    [[ $(jq length <<< "$result") -eq 1 ]] || return 7
    jq -c '.[0]' <<< "$result"
}
gh_download_release_asset() {
    printf 'download %s %s\n' "$1" "$2" >> "$API_CALLS"
    formula_interrupt download || return $?
    [[ "$SCENARIO" != download-fails ]] || return 8
    [[ ! -e "$3" ]] || return 4
    if [[ "$SCENARIO" == finalized && "$2" == 77 ]]; then cp "$CASE/aggregate.json" "$3"
    elif [[ "$SCENARIO" == wrong-bytes ]]; then printf 'altered release bytes!\n' > "$3"
    elif [[ "$SCENARIO" == release-companion && "$2" == 26 ]]; then cp "$CASE/daemon" "$3"
    elif [[ "$SCENARIO" == arch-cask && "$2" == 12 ]]; then cp "$CASE/intel" "$3"
    else cp "$CASE/payload" "$3"; fi
}
gh_api() {
    local endpoint="$1" path manager id
    printf 'api %s %s\n' "$endpoint" "${2:-}" >> "$API_CALLS"
    case "$endpoint" in
        repos/owner/tool/releases/tags/*|repos/owner/tool/releases/9)
            formula_interrupt release-read || return $?
            [[ "$SCENARIO" != missing-release ]] || return 8
            jq -nc --argjson draft "$([[ "$SCENARIO" == draft-release ]] && echo true || echo false)" \
                '{id:9,tag_name:"v1.0.1",draft:$draft,assets:[]}' ;;
        repos/owner/tool/releases/assets/*)
            formula_interrupt asset-read || return $?
            id="${endpoint##*/}"
            if [[ "$SCENARIO" == changed-asset ]]; then
                jq -c --argjson id "$id" '.[] | select(.id==$id) | .name="changed-name"' "$CASE/assets.json"
            else jq -c --argjson id "$id" '.[] | select(.id==$id)' "$CASE/assets.json"; fi ;;
        'repos/owner/homebrew-tap/git/trees/HEAD?recursive=1')
            formula_interrupt recipe-read || return $?
            command git --git-dir="$CASE/homebrew.git" ls-tree -r -t HEAD |
                jq -Rn --arg scenario "$SCENARIO" '
                    {truncated:($scenario=="truncated-tap"),tree:[inputs |
                      capture("^(?<mode>[^ ]+) (?<type>[^ ]+) (?<sha>[^\\t]+)\\t(?<path>.+)$")]}' ;;
        repos/owner/scoop-bucket/git/trees/*)
            formula_interrupt recipe-read || return $?
            id=$(command git --git-dir="$CASE/scoop.git" rev-parse "${endpoint##*/}^{tree}") || return 8
            command git --git-dir="$CASE/scoop.git" ls-tree "$id" |
                jq -Rn --arg id "$id" --arg scenario "$SCENARIO" '
                    {sha:$id, truncated:($scenario=="truncated-bucket"),
                     tree:[inputs | capture("^(?<mode>[^ ]+) (?<type>[^ ]+) (?<sha>[^\\t]+)\\t(?<path>.+)$")]}' ;;
        repos/owner/homebrew-tap/git/blobs/*|repos/owner/scoop-bucket/git/blobs/*)
            manager=homebrew
            [[ "$endpoint" != *scoop-bucket* ]] || manager=scoop
            formula_interrupt "$manager-blob-read" || return $?
            id="${endpoint##*/}"
            command git --git-dir="$CASE/$manager.git" cat-file blob "$id" | base64 |
                jq -Rs --arg id "$id" '{sha:$id,type:"blob",encoding:"base64",content:.}' ;;
        repos/owner/homebrew-tap/contents/*|repos/owner/scoop-bucket/contents/*)
            formula_interrupt recipe-read || return $?
            path="${endpoint#*/contents/}"
            manager=homebrew
            [[ "$endpoint" != *scoop-bucket* ]] || manager=scoop
            jq -nc --arg path "$path" --arg content "$(base64 < "$CASE/$manager-source/$path")" \
                '{path:$path,type:"file",encoding:"base64",content:$content}' ;;
        *) printf 'Unexpected endpoint: %s\n' "$endpoint" >&2; return 8 ;;
    esac
}

# Leave _formulas_git itself intact (including credential scoping and hook
# disabling). Only route its network clone URLs to private real bare repos.
git() {
    local -a args=()
    local arg manager=homebrew is_commit=false is_push=false operation=''
    for arg in "$@"; do
        case "$arg" in
            https://github.com/owner/homebrew-tap.git) arg="$CASE/homebrew.git" ;;
            https://github.com/owner/scoop-bucket.git) arg="$CASE/scoop.git" ;;
            *'/scoop') manager=scoop ;;
            commit) is_commit=true ;;
            push) is_push=true ;;
        esac
        case "$arg" in clone|symbolic-ref|add|commit|rev-parse|push) operation="$arg" ;; esac
        args+=("$arg")
    done
    printf '%s\n' "${args[*]}" >> "$GIT_CALLS"
    formula_interrupt "$manager-$operation" || return $?
    [[ ! ( "$SCENARIO" == commit-fails && "$is_commit" == true ) ]] || return 1
    [[ ! ( "$SCENARIO" == push-fails && "$is_push" == true && "$manager" == scoop ) ]] || return 1
    command git "${args[@]}" || return $?
    formula_interrupt "$manager-$operation-accepted"
}

formula_interrupt() {
    local stage="$1"
    printf '%s\n' "$stage" >> "$CASE/operations"
    if [[ "$FORMULA_INTERRUPT_STAGE" == "$stage" ]]; then
        printf 'interrupted %s %s\n' "$stage" "$FORMULA_INTERRUPT_CODE" >> "$CASE/operations"
        return "$FORMULA_INTERRUPT_CODE"
    fi
}

invoke() {
    local dry="$1"
    shift
    RESULT=0
    DRY_RUN="$dry" JSON_MODE=true cmd_release_formulas tool 1.0.1 \
        --homebrew-tap owner/homebrew-tap --scoop-bucket owner/scoop-bucket "$@" \
        > "$CASE/output.json" 2> "$CASE/stderr.log" || RESULT=$?
}
remote_sha() { command git --git-dir="$CASE/$1.git" rev-parse refs/heads/main; }
no_pushes() { ! grep -q ' push ' "$GIT_CALLS"; }

formula_sharded_tap_cases() {
    local before after dry
    seed sharded-tap || return 1
    mkdir -p "$CASE/homebrew-source/Formula/t" "$CASE/homebrew-source/Formula/.archive" "$CASE/homebrew-source/Casks/t" || return 1
    command git -C "$CASE/homebrew-source" mv Formula/tool.rb Formula/t/tool.rb || return 1
    cp "$CASE/homebrew-source/Formula/t/tool.rb" "$CASE/homebrew-source/Formula/.archive/tool.rb" || return 1
    cat > "$CASE/homebrew-source/Casks/t/tool.rb" <<'RUBY'
cask "tool" do
  version "1.0.0"
  url "https://github.com/owner/tool/releases/download/v1.0.0/tool-1.0.0-aarch64-apple-darwin.tar.gz"
  sha256 "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  app "Tool.app"
end
RUBY
    command git -C "$CASE/homebrew-source" add Casks/t/tool.rb Formula/.archive/tool.rb || return 1
    command git -C "$CASE/homebrew-source" commit -qm 'Seed sharded tap' || return 1
    command git -C "$CASE/homebrew-source" push -q "$CASE/homebrew.git" HEAD:refs/heads/main || return 1
    before=$(remote_sha homebrew)
    invoke true --skip-scoop --homebrew-kind both
    check 'preview selects both tracked shard paths' json_is "$CASE/output.json" \
        '.details.homebrew.paths==["Formula/t/tool.rb","Casks/t/tool.rb"] and .details.homebrew.status=="planned"'
    check 'tap preview performs no Git clone' test ! -s "$GIT_CALLS"
    invoke false --push --skip-scoop --homebrew-kind both
    check 'verified sharded formula and cask publish together' equal "$RESULT" 0
    after=$(remote_sha homebrew)
    check 'one tap commit updates exactly the selected files' equal \
        "$(command git --git-dir="$CASE/homebrew.git" diff --name-only "$before" "$after")" $'Casks/t/tool.rb\nFormula/t/tool.rb'
    check 'published cask contains the verified release digest' bash -c \
        'git --git-dir="$1" show main:Casks/t/tool.rb | grep -Fq "$2"' _ "$CASE/homebrew.git" "$HASH"
    invoke false --push --skip-scoop --homebrew-kind both
    check 'retry retains the original published commit' equal "$(remote_sha homebrew)" "$after"
    SCENARIO=truncated-tap
    invoke true --skip-scoop
    check 'incomplete remote tree cannot select a recipe' nonzero "$RESULT"
    SCENARIO=sharded-tap
    command git -C "$CASE/homebrew-source" fetch -q "$CASE/homebrew.git" main || return 1
    command git -C "$CASE/homebrew-source" merge -q --ff-only FETCH_HEAD || return 1
    cp "$CASE/homebrew-source/Formula/t/tool.rb" "$CASE/homebrew-source/Formula/tool.rb" || return 1
    command git -C "$CASE/homebrew-source" add Formula/tool.rb || return 1
    command git -C "$CASE/homebrew-source" commit -qm 'Add ambiguous flat formula' || return 1
    command git -C "$CASE/homebrew-source" push -q "$CASE/homebrew.git" HEAD:refs/heads/main || return 1
    before=$(remote_sha homebrew)
    for dry in true false; do
        invoke "$dry" --push --skip-scoop
        check "duplicate formula identity blocks delivery (dry=$dry)" nonzero "$RESULT"
        check "ambiguous selection preserves the tap (dry=$dry)" equal "$(remote_sha homebrew)" "$before"
    done

    seed legacy-tap || return 1
    command git -C "$CASE/homebrew-source" mv Formula HomebrewFormula || return 1
    cp "$CASE/homebrew-source/HomebrewFormula/tool.rb" "$CASE/homebrew-source/tool.rb" || return 1
    command git -C "$CASE/homebrew-source" add tool.rb || return 1
    command git -C "$CASE/homebrew-source" commit -qm 'Seed legacy and shadowed root paths' || return 1
    command git -C "$CASE/homebrew-source" push -q "$CASE/homebrew.git" HEAD:refs/heads/main || return 1
    invoke true --skip-scoop
    check 'HomebrewFormula takes precedence over a root formula' json_is "$CASE/output.json" \
        '.details.homebrew.path=="HomebrewFormula/tool.rb"'
    command git -C "$CASE/homebrew-source" mv HomebrewFormula archived || return 1
    command git -C "$CASE/homebrew-source" commit -qm 'Use root layout' || return 1
    command git -C "$CASE/homebrew-source" push -q "$CASE/homebrew.git" HEAD:refs/heads/main || return 1
    invoke false --push --skip-scoop
    check 'root-only tap publishes its top-level formula' json_is "$CASE/output.json" \
        '.details.homebrew.path=="tool.rb" and .details.homebrew.pushed'

    seed linked-tap || return 1
    mkdir -p "$CASE/homebrew-source/Formula/t" || return 1
    command git -C "$CASE/homebrew-source" mv Formula/tool.rb original.rb || return 1
    ln -s ../../original.rb "$CASE/homebrew-source/Formula/t/tool.rb" || return 1
    command git -C "$CASE/homebrew-source" add Formula/t/tool.rb || return 1
    command git -C "$CASE/homebrew-source" commit -qm 'Seed a linked recipe' || return 1
    command git -C "$CASE/homebrew-source" push -q "$CASE/homebrew.git" HEAD:refs/heads/main || return 1
    before=$(remote_sha homebrew)
    for dry in true false; do
        invoke "$dry" --push --skip-scoop
        check "linked recipe is refused (dry=$dry)" nonzero "$RESULT"
        check "linked recipe leaves the tap unchanged (dry=$dry)" equal "$(remote_sha homebrew)" "$before"
    done
}

formula_scoop_layout_cases() {
    local original published scenario dry
    seed flat-bucket || return 1
    original=$(remote_sha scoop)
    invoke true --skip-homebrew --push
    check 'flat bucket preview succeeds' equal "$RESULT" 0
    check 'preview selects the root manifest and verifies both downloads' json_is "$CASE/output.json" \
        '.details.scoop.path=="tool.json" and .details.scoop.status=="planned" and (.details.assets|length)==2'
    check 'flat preview leaves the remote unchanged' equal "$(remote_sha scoop)" "$original"
    check 'flat preview never clones or commits the bucket' test ! -s "$GIT_CALLS"
    invoke false --skip-homebrew --push
    check 'flat bucket publication succeeds' equal "$RESULT" 0
    published=$(remote_sha scoop)
    check 'receipt names the actual updated file and pushed commit' json_is "$CASE/output.json" \
        ".details.scoop.path==\"tool.json\" and .details.scoop.commit==\"$published\" and .details.scoop.pushed"
    command git --git-dir="$CASE/scoop.git" show main:tool.json > "$CASE/published.json" || return 1
    check 'root package contains verified hashes and new URLs' json_is "$CASE/published.json" \
        ".version==\"1.0.1\" and all(.architecture[]; .hash==\"$HASH\" and (.url|contains(\"/v1.0.1/\")))"
    invoke false --skip-homebrew --push
    check 'root package retry is unchanged' json_is "$CASE/output.json" '.details.scoop.status=="unchanged"'
    check 'retry retains exact root package commit' equal "$(remote_sha scoop)" "$published"

    seed shadowed-root || return 1
    for dry in true false; do
        invoke "$dry" --skip-homebrew --push
        check "nested manifest takes precedence (dry=$dry)" equal "$RESULT" 0
        check "receipt records nested manifest (dry=$dry)" json_is "$CASE/output.json" '.details.scoop.path=="bucket/tool.json"'
    done
    check 'inactive root copy is preserved' equal "$(command git --git-dir="$CASE/scoop.git" show main:tool.json)" 'inactive root copy'
    for scenario in missing-nested linked-bucket linked-manifest; do
        seed "$scenario" || return 1
        original=$(remote_sha scoop)
        for dry in true false; do
            invoke "$dry" --skip-homebrew --push
            check "$scenario cannot select a different package (dry=$dry)" nonzero "$RESULT"
            check "$scenario leaves remote intact (dry=$dry)" equal "$(remote_sha scoop)" "$original"
        done
    done
    seed truncated-bucket || return 1
    invoke true --skip-homebrew
    check 'incomplete layout evidence cannot select the root manifest' nonzero "$RESULT"
    check 'incomplete layout stops before the payload download' bash -c '! grep -q "^download " "$1"' _ "$API_CALLS"
    seed flat-bucket-cancel || return 1
    FORMULA_INTERRUPT_STAGE=scoop-blob-read FORMULA_INTERRUPT_CODE=143
    invoke true --skip-homebrew
    check 'interrupted immutable recipe read is terminal' equal "$RESULT" 5
    check 'interrupted reader records original signal' json_is "$CASE/output.json" '.details.operation_exit_code==143'
    FORMULA_INTERRUPT_STAGE=''
}

# Real bare repositories make an accepted-but-interrupted push distinguishable
# from an ordinary failure. The stopped invocation must never advance to the
# next manager, and an explicit new invocation must reconcile the actual branch.
formula_cancellation_cases() {
    local stage code before_brew before_scoop workspace count_before
    for stage in release-read initial-tag recipe-read find-asset download asset-read revalidate-tag; do
        seed "cancel-$stage" || return 1
        before_brew=$(remote_sha homebrew); before_scoop=$(remote_sha scoop)
        FORMULA_INTERRUPT_STAGE="$stage" FORMULA_INTERRUPT_CODE=130
        invoke true
        check "$stage preserves public interruption status" equal "$RESULT" 5
        check "$stage retains original interruption evidence" json_is "$CASE/output.json" \
            '.exit_code==5 and .details.operation_exit_code==130'
        check "$stage stops before another adapter operation" equal "$(tail -1 "$CASE/operations")" "interrupted $stage 130"
        check "$stage cannot change Homebrew" equal "$(remote_sha homebrew)" "$before_brew"
        check "$stage cannot change Scoop" equal "$(remote_sha scoop)" "$before_scoop"
        FORMULA_INTERRUPT_STAGE=''
    done
    for stage in homebrew-clone homebrew-add homebrew-commit-accepted homebrew-push homebrew-push-accepted scoop-push-accepted; do
        seed "cancel-$stage" || return 1
        before_brew=$(remote_sha homebrew); before_scoop=$(remote_sha scoop)
        FORMULA_INTERRUPT_STAGE="$stage" FORMULA_INTERRUPT_CODE=143
        invoke false --push
        check "$stage preserves public interruption status" equal "$RESULT" 5
        check "$stage retains original interruption evidence" json_is "$CASE/output.json" \
            '.exit_code==5 and .details.operation_exit_code==143'
        check "$stage stops before another adapter operation" equal "$(tail -1 "$CASE/operations")" "interrupted $stage 143"
        if [[ "$stage" != scoop-push-accepted ]]; then
            check "$stage never publishes the next manager" equal "$(remote_sha scoop)" "$before_scoop"
        else
            check 'terminal interruption preserves the first confirmed push without a partial-success envelope' \
                json_is "$CASE/output.json" '.status=="error" and .exit_code==5 and
                    .details.pushed==true and .details.homebrew.status=="pushed" and .details.scoop.status=="interrupted"'
        fi
        if [[ "$stage" == *push-accepted ]]; then
            check "$stage fixture performed a real remote push" test "$(remote_sha homebrew)" != "$before_brew"
            check "$stage reports the unacknowledged push honestly" json_is "$CASE/output.json" \
                '(.details.homebrew.status=="interrupted" and .details.homebrew.push_outcome=="uncertain") or
                 (.details.scoop.status=="interrupted" and .details.scoop.push_outcome=="uncertain")'
        fi
        if [[ "$stage" != homebrew-clone ]]; then
            workspace=$(jq -r '.details.work_dir' "$CASE/output.json")
            check "$stage retains its private working evidence" test -s "$workspace/result.json"
        fi
        FORMULA_INTERRUPT_STAGE=''
        count_before=$(grep -c ' push ' "$GIT_CALLS" || true)
        invoke false --push
        check "$stage explicit recovery succeeds" equal "$RESULT" 0
        check "$stage recovery publishes complete recipes" bash -c \
            'git --git-dir="$1" show main:Formula/tool.rb | grep -q "version \"1.0.1\"" &&
             git --git-dir="$2" show main:bucket/tool.json | jq -e ".version==\"1.0.1\"" >/dev/null' \
            _ "$CASE/homebrew.git" "$CASE/scoop.git"
        if [[ "$stage" == homebrew-push-accepted ]]; then
            check 'accepted interrupted Homebrew push is not repeated on explicit retry' \
                equal "$(grep -c ' push ' "$GIT_CALLS")" "$((count_before+1))"
        fi
    done
    # Distinguish cancelled/supervisor statuses from ordinary Git 128 and
    # network failure; ordinary errors retain the existing partial behavior.
    for code in 2 5 124 125 129 137 141; do
        seed "cancel-download-$code" || return 1
        FORMULA_INTERRUPT_STAGE=download FORMULA_INTERRUPT_CODE="$code"
        invoke true --skip-homebrew
        check "download status $code remains terminal" equal "$RESULT" 5
        check "download status $code is retained" json_is "$CASE/output.json" \
            ".details.operation_exit_code==$code"
        check "download status $code stops later calls" equal "$(tail -1 "$CASE/operations")" "interrupted download $code"
        FORMULA_INTERRUPT_STAGE=''
    done
}

formula_partial_inventory_cases() {
    local phase before after result
    for phase in recipe push stale push-error; do
        seed "partial-$phase" || return 1
        before=$(remote_sha scoop)
        # Keep the real Git repositories and the real renderer. The only
        # added fault is an inventory reader that emits a valid first record
        # and then dies (or reports an ordinary jq runtime error).
        (
            jq() {
                if [[ "$phase" == recipe && "${2:-}" == '.urls[]' ]]; then
                    command jq -r '.urls[0]' "$3" || return 1
                elif [[ "$phase" != recipe && "${2:-}" == '[.[] | .asset] | unique_by(.id)[]' ]]; then
                    printf 'read\n' >> "$CASE/row-reads"
                    if [[ $(wc -l < "$CASE/row-reads") -lt 2 ]]; then
                        command jq "$@"; return $?
                    fi
                    if [[ "$phase" == stale ]]; then
                        # Remote ARM64 changed after the first full check, just
                        # before push. The emitted prefix covers x86_64 only.
                        command jq 'map(if .name|contains("aarch64-pc-windows") then .size+=1 else . end)' \
                            "$CASE/assets.json" > "$CASE/drift.json" || return 1
                        cp "$CASE/drift.json" "$CASE/assets.json" || return 1
                    fi
                    command jq -c '[.[] | .asset] | unique_by(.id)[0]' "$3" || return 1
                else
                    command jq "$@"; return $?
                fi
                printf 'partial\n' >> "$CASE/parser-stopped"
                if [[ "$phase" == push-error ]]; then return 5; fi
                bash -c 'kill -KILL "$$"'
            }
            invoke false --skip-homebrew --push
            printf '%s\n' "$RESULT" > "$CASE/command-status"
        )
        result=$(cat "$CASE/command-status") || return 1
        after=$(remote_sha scoop)
        check "$phase exercised the partial reader" test -s "$CASE/parser-stopped"
        check "$phase never advanced the package remote" equal "$after" "$before"
        check "$phase never attempted a push" no_pushes
        if [[ "$phase" == push-error ]]; then
            check 'jq semantic error prevents push with an ordinary failure' equal "$result" 1
        else
            check "$phase preserves public cancellation" equal "$result" 5
            check "$phase retains the stopped parser status" json_is "$CASE/output.json" '.details.operation_exit_code==137'
        fi
        if [[ "$after" != "$before" ]]; then
            command git --git-dir="$CASE/scoop.git" show main:bucket/tool.json > "$CASE/incorrectly-published.json"
            printf 'Unexpected publication: %s\n' "$(command jq -c '{version,urls:[.architecture[].url]}' "$CASE/incorrectly-published.json")"
        fi
    done
}

formula_package_alias_cases() {
    local before_homebrew before_scoop status
    seed package-alias || return 1
    before_homebrew=$(remote_sha homebrew); before_scoop=$(remote_sha scoop)
    invoke true --package-name ee
    check 'alias preview selects both published package names' json_is "$CASE/output.json" \
        '.details.tool=="tool" and .details.package_name=="ee" and .details.repo=="owner/tool" and
         .details.homebrew.path=="Formula/ee.rb" and .details.scoop.path=="bucket/ee.json" and (.details.assets|length)==5'
    invoke false --push --package-name ee
    check 'aliased package publication succeeds' equal "$RESULT" 0
    check 'alias publishes both verified files' json_is "$CASE/output.json" '.details.homebrew.pushed and .details.scoop.pushed'
    check 'only the named Homebrew recipe changes' equal \
        "$(command git --git-dir="$CASE/homebrew.git" diff --name-only "$before_homebrew" HEAD)" "Formula/ee.rb"
    check 'only the named Scoop manifest changes' equal \
        "$(command git --git-dir="$CASE/scoop.git" diff --name-only "$before_scoop" HEAD)" "bucket/ee.json"
    invoke false --push --package-name ee
    check 'retry of an aliased package preserves both commits' json_is "$CASE/output.json" \
        '.details.homebrew.status=="unchanged" and .details.scoop.status=="unchanged"'
    : > "$API_CALLS"
    invoke false --push --package-name ../ee
    check 'CLI refuses path-like package identities' equal "$RESULT" 4
    check 'invalid package name stops before release discovery' test ! -s "$API_CALLS"
    if command -v yq >/dev/null; then
        mkdir -p "$DSR_CONFIG_DIR/repos.d" || return 1
        printf 'formulas: {package_name: ee}\n' > "$DSR_CONFIG_DIR/repos.d/tool.yaml"
        invoke true
        check 'configured alias selects both recipes from the same release' json_is "$CASE/output.json" \
            '.details.repo=="owner/tool" and .details.homebrew.path=="Formula/ee.rb" and .details.scoop.path=="bucket/ee.json"'
        invoke true --package-name tool
        check 'explicit selector overrides the configured alias' json_is "$CASE/output.json" \
            '.details.package_name=="tool" and .details.homebrew.path=="Formula/tool.rb" and .details.scoop.path=="bucket/tool.json"'
        for status in 'null' '["ee"]' '"ee\n"' '"../ee"'; do
            printf 'formulas: {package_name: %s}\n' "$status" > "$DSR_CONFIG_DIR/repos.d/tool.yaml"
            : > "$API_CALLS"
            invoke false --push
            check "invalid configured package identity fails: $status" equal "$RESULT" 4
            check "invalid name stops before release discovery: $status" test ! -s "$API_CALLS"
        done
    fi
}

formula_routing_cases() {
    local caller before_index before_ref sentinel work
    seed routing || return 1
    caller="$CASE/caller"
    mkdir -p "$caller/bucket" "$CASE/ambient-template"
    command git init -q -b main "$caller" || return 1
    printf 'caller work must survive\n' > "$caller/bucket/tool.json"
    command git -C "$caller" add . || return 1
    command git -C "$caller" commit -qm caller || return 1
    printf 'unstaged caller edit\n' >> "$caller/bucket/tool.json"
    before_index=$(sha256sum "$caller/.git/index")
    before_ref=$(command git -C "$caller" rev-parse HEAD)
    sentinel=$(sha256sum "$caller/bucket/tool.json")
    printf '[core]\nworktree = %s\n' "$caller" > "$CASE/ambient-template/config"
    # All variables are scoped to the command's existing subshell. Local test
    # setup and independent observations retain their real repository routing.
    (
        export GIT_DIR="$caller/.git" GIT_COMMON_DIR="$caller/.git" GIT_WORK_TREE="$caller"
        export GIT_INDEX_FILE="$caller/.git/index" GIT_OBJECT_DIRECTORY="$caller/.git/objects"
        export GIT_TEMPLATE_DIR="$CASE/ambient-template" GIT_CONFIG_COUNT=1
        export GIT_CONFIG_KEY_0=core.worktree GIT_CONFIG_VALUE_0="$caller"
        invoke false --skip-homebrew --push
        printf '%s\n' "$RESULT" > "$CASE/routing-status"
    )
    check 'formula publication ignores caller Git routing' equal "$(cat "$CASE/routing-status")" 0
    check 'caller Git index is byte-identical after formula publication' equal "$(sha256sum "$caller/.git/index")" "$before_index"
    check 'caller branch is unchanged after formula publication' equal "$(command git -C "$caller" rev-parse HEAD)" "$before_ref"
    check 'caller working file is untouched after formula publication' equal "$(sha256sum "$caller/bucket/tool.json")" "$sentinel"
    check 'only the selected Scoop repository receives the new recipe' bash -c \
        'git --git-dir="$1" show main:bucket/tool.json | jq -e ".version==\"1.0.1\"" >/dev/null' _ "$CASE/scoop.git"
    work=$(jq -r '.details.work_dir' "$CASE/output.json")
    if [[ -d "$work/scoop/.git" ]]; then
        check 'private formula repository owns its index and objects' bash -c \
            'test -f "$1/.git/index" && test -d "$1/.git/objects" && test ! -e "$1/.git/objects/info/alternates"' _ "$work/scoop"
    else check 'private formula repository owns its index and objects' false; fi
}

formula_companion_cases() {
    seed release-companion || return 1
    local before published hash size
    cat > "$CASE/homebrew-source/Formula/tool.rb" <<'RUBY'
class Tool < Formula
  version "1.0.0"
  url "https://github.com/owner/tool/releases/download/v1.0.0/tool-linux-x86_64.tar.gz"
  sha256 "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  resource "tool-daemon" do
    version "1.0.0"
    url "https://github.com/owner/tool/releases/download/v#{version}/tool-daemon"
    sha256 "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  end
  resource "third-party" do
    version "7.0.0"
    url "https://github.com/another/tool/releases/download/v7.0.0/helper"
    sha256 "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
  end
  def install
    resource("tool-daemon").stage { libexec.install "tool-daemon" }
  end
end
RUBY
    command git -C "$CASE/homebrew-source" commit -qam 'Seed release companion and external resource' || return 1
    command git -C "$CASE/homebrew-source" push -q "$CASE/homebrew.git" HEAD:refs/heads/main || return 1
    before=$(remote_sha homebrew)
    invoke false --push
    check 'missing companion blocks the package update' nonzero "$RESULT"
    check 'missing companion cannot publish a mixed-version tap' equal "$(remote_sha homebrew)" "$before"
    check 'missing companion also blocks the bucket' equal "$(command git --git-dir="$CASE/scoop.git" rev-list --count main)" 1
    printf 'separately verified daemon\n' > "$CASE/daemon"
    hash=$(_gh_asset_sha256 "$CASE/daemon")
    size=$(wc -c < "$CASE/daemon")
    jq --arg hash "$hash" --argjson size "$size" \
        '. + [ (.[0] + {name:"tool-daemon",id:26,size:$size,digest:("sha256:"+$hash)}) ]' \
        "$CASE/assets.json" > "$CASE/complete.json" || return 1
    cp "$CASE/complete.json" "$CASE/assets.json" || return 1
    invoke true --skip-scoop
    check 'preview verifies the companion from its own release asset' json_is "$CASE/output.json" \
        ".details.assets[\"https://github.com/owner/tool/releases/download/v1.0.0/tool-daemon\"].sha256 == \"$hash\""
    check 'preview leaves the tap untouched' equal "$(remote_sha homebrew)" "$before"
    invoke false --skip-scoop --push
    check 'complete runner and daemon publish successfully' equal "$RESULT" 0
    published=$(remote_sha homebrew)
    command git --git-dir="$CASE/homebrew.git" show main:Formula/tool.rb > "$CASE/shipped.rb" || return 1
    check 'companion URL follows the selected release' grep -Fq 'v1.0.1/tool-daemon"' "$CASE/shipped.rb"
    check 'companion has its own verified digest' grep -Fq "sha256 \"$hash\"" "$CASE/shipped.rb"
    check 'resource version follows the application version' equal "$(grep -c 'version "1.0.1"' "$CASE/shipped.rb")" 2
    check 'external resource stays pinned to its independent release' grep -Fq '/another/tool/releases/download/v7.0.0/helper' "$CASE/shipped.rb"
    check 'resource installation code is preserved' grep -Fq 'resource("tool-daemon").stage' "$CASE/shipped.rb"
    invoke false --skip-scoop --push
    check 'retry revalidates both assets without a new commit' json_is "$CASE/output.json" \
        ".details.homebrew.status == \"unchanged\" and .details.homebrew.commit == \"$published\" and (.details.assets|length)==2"
}

formula_cask_cases() {
    seed homebrew-casks || return 1
    local original final hash
    mkdir -p "$CASE/homebrew-source/Casks" "$CASE/config/repos.d" || return 1
    cat > "$CASE/homebrew-source/Casks/tool.rb" <<'RUBY'
cask "tool" do
  version "1.0.0"
  on_macos do
    on_arm do
      sha256 "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
      url "https://github.com/owner/tool/releases/download/v#{version}/tool-#{version}-aarch64-apple-darwin.tar.gz"
    end
    on_intel do
      url "https://github.com/owner/tool/releases/download/v1.0.0/tool-1.0.0-x86_64-apple-darwin.tar.gz"
      sha256 "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    end
  end
  app "Tool.app"
  livecheck do
    skip "Generated on release"
  end
end
RUBY
    command git -C "$CASE/homebrew-source" add Casks/tool.rb || return 1
    command git -C "$CASE/homebrew-source" commit -qm 'Seed the multi-architecture cask' || return 1
    command git -C "$CASE/homebrew-source" push -q "$CASE/homebrew.git" HEAD:refs/heads/main || return 1
    original=$(remote_sha homebrew)
    printf 'formulas:\n  homebrew_kind: cask\n' > "$CASE/config/repos.d/tool.yaml"
    invoke true --skip-scoop
    check 'configured cask preview selects the cask and both architectures' json_is "$CASE/output.json" \
        '.details.homebrew.paths==["Casks/tool.rb"] and (.details.assets|length)==2'
    check 'cask preview never clones or writes the tap' test ! -s "$GIT_CALLS"
    invoke false --skip-scoop --push --homebrew-kind both
    check 'combined formula and cask update succeeds' equal "$RESULT" 0
    final=$(remote_sha homebrew)
    check 'both recipes ship in a single tap commit' equal \
        "$(command git --git-dir="$CASE/homebrew.git" diff-tree --no-commit-id --name-only -r "$final")" $'Casks/tool.rb\nFormula/tool.rb'
    check 'receipt identifies both recipes and their exact commit' json_is "$CASE/output.json" \
        ".details.homebrew.paths==[\"Formula/tool.rb\",\"Casks/tool.rb\"] and .details.homebrew.commit==\"$final\" and .details.pushed"
    check 'shared download verified only once per operation' equal "$(grep -c '^download .* 11$' "$API_CALLS")" 2
    command git --git-dir="$CASE/homebrew.git" show main:Casks/tool.rb > "$CASE/shipped-cask.rb" || return 1
    check 'updated cask has both verified digests and the selected version' equal \
        "$(grep -c "sha256 \"$HASH\"" "$CASE/shipped-cask.rb")/$(grep -c 'version "1.0.1"' "$CASE/shipped-cask.rb")" '2/1'
    check 'cask app and livecheck survive rendering' grep -Fq 'app "Tool.app"' "$CASE/shipped-cask.rb"
    invoke false --skip-scoop --push --homebrew-kind both
    check 'joint retry is idempotent' json_is "$CASE/output.json" \
        ".details.homebrew.commit==\"$final\" and .details.homebrew.status==\"unchanged\""
    # A tap with no formula can publish a cask on its own. Also verify that a
    # malformed cask cannot cause a partial update of an otherwise valid tap.
    command git -C "$CASE/homebrew-source" fetch -q "$CASE/homebrew.git" main || return 1
    command git -C "$CASE/homebrew-source" merge -q --ff-only FETCH_HEAD || return 1
    mkdir "$CASE/homebrew-source/parked" || return 1
    command git -C "$CASE/homebrew-source" mv Formula/tool.rb parked/tool.rb || return 1
    command git -C "$CASE/homebrew-source" checkout "$original" -- Casks/tool.rb || return 1
    command git -C "$CASE/homebrew-source" commit -qm 'Seed cask-only layout' || return 1
    command git -C "$CASE/homebrew-source" push -q "$CASE/homebrew.git" HEAD:refs/heads/main || return 1
    invoke false --skip-scoop --push
    check 'cask-only repository successfully publishes by config' json_is "$CASE/output.json" \
        '.details.homebrew.path=="Casks/tool.rb" and .details.homebrew.pushed'
    command git -C "$CASE/homebrew-source" fetch -q "$CASE/homebrew.git" main || return 1
    command git -C "$CASE/homebrew-source" merge -q --ff-only FETCH_HEAD || return 1
    command git -C "$CASE/homebrew-source" checkout "$original" -- Formula/tool.rb || return 1
    sed 's/cask "tool"/cask "someone-else"/' "$CASE/shipped-cask.rb" > "$CASE/homebrew-source/Casks/tool.rb"
    command git -C "$CASE/homebrew-source" commit -qam 'Seed mismatched cask' || return 1
    command git -C "$CASE/homebrew-source" push -q "$CASE/homebrew.git" HEAD:refs/heads/main || return 1
    original=$(remote_sha homebrew)
    invoke false --push --homebrew-kind both
    check 'mismatched cask token refuses the joint update' nonzero "$RESULT"
    check 'a refused cask leaves both the formula and cask untouched' equal "$(remote_sha homebrew)" "$original"
    check 'a refused cask leaves the bucket untouched' equal "$(command git --git-dir="$CASE/scoop.git" rev-list --count main)" 1
    printf 'formulas:\n  homebrew_kind: ["cask"]\n' > "$CASE/config/repos.d/tool.yaml"
    invoke true --skip-scoop
    check 'malformed kind setting is refused before recipe selection' equal "$RESULT" 4
}

formula_arch_cask_cases() {
    seed arch-cask || return 1
    local intel_hash size initial published
    printf 'different Intel disk image\n' > "$CASE/intel"
    intel_hash=$(_gh_asset_sha256 "$CASE/intel")
    size=$(wc -c < "$CASE/intel")
    jq --arg hash "$intel_hash" --argjson size "$size" 'map(if .id==12 then
        .size=$size | .digest=("sha256:"+$hash) else . end)' "$CASE/assets.json" > "$CASE/complete.json" || return 1
    mkdir -p "$CASE/homebrew-source/Casks" || return 1
    cat > "$CASE/homebrew-source/Casks/tool.rb" <<'RUBY'
cask "tool" do
  arch arm: "aarch64", intel: "x86_64"
  version "1.0.0"
  sha256 arm: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
         x86_64: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  url "https://github.com/owner/tool/releases/download/v#{version}/tool-#{version}-#{arch}-apple-darwin.tar.gz"
  app "Tool.app"
end
RUBY
    command git -C "$CASE/homebrew-source" add Casks/tool.rb || return 1
    command git -C "$CASE/homebrew-source" commit -qm 'Seed architecture-interpolated cask' || return 1
    command git -C "$CASE/homebrew-source" push -q "$CASE/homebrew.git" HEAD:refs/heads/main || return 1
    initial=$(remote_sha homebrew)
    jq 'map(select(.id!=12))' "$CASE/complete.json" > "$CASE/assets.json" || return 1
    invoke false --skip-scoop --homebrew-kind cask --push
    check 'missing Intel download holds every cask architecture' nonzero "$RESULT"
    check 'partial architecture inventory leaves tap unchanged' equal "$(remote_sha homebrew)" "$initial"
    cp "$CASE/complete.json" "$CASE/assets.json" || return 1
    invoke true --skip-scoop --homebrew-kind cask
    check 'preview expands the two template URLs into separate verified digests' json_is "$CASE/output.json" \
        "([.details.assets[].sha256]|sort)==([\"$HASH\",\"$intel_hash\"]|sort)"
    invoke false --skip-scoop --homebrew-kind cask --push
    check 'architecture-mapped cask publishes' equal "$RESULT" 0
    published=$(remote_sha homebrew)
    command git --git-dir="$CASE/homebrew.git" show main:Casks/tool.rb > "$CASE/shipped.rb" || return 1
    check 'published cask retains the architecture and version expressions' grep -Fq '#{version}-#{arch}-apple-darwin' "$CASE/shipped.rb"
    check 'published ARM keyword binds the ARM bytes' grep -Fq "arm: \"$HASH\"" "$CASE/shipped.rb"
    check 'published Intel keyword binds different Intel bytes' grep -Fq "x86_64: \"$intel_hash\"" "$CASE/shipped.rb"
    check 'published architecture cask selects the new version' grep -Fq 'version "1.0.1"' "$CASE/shipped.rb"
    invoke false --skip-scoop --homebrew-kind cask --push
    check 'revalidating the template is idempotent' json_is "$CASE/output.json" \
        ".details.homebrew.status==\"unchanged\" and .details.homebrew.commit==\"$published\""
    sed 's/x86_64: "/arm64_linux: "/' "$CASE/shipped.rb" > "$CASE/bad.rb"
    check 'unsupported platform keyword cannot be partially rewritten' bash -c \
        'source "$1"; ! _formulas_homebrew scan "$2" /dev/null 1.0.1 owner/tool cask tool' \
        _ "${FORMULAS_TEST_MODULE:-$PROJECT_ROOT/src/release_formulas.sh}" "$CASE/bad.rb"
    sed -e 's/arch arm: "aarch64", intel: "x86_64"/arch arm: "-arm64"/' \
        -e 's/-#{arch}-apple-darwin.tar.gz/#{arch}.dmg/' "$CASE/shipped.rb" > "$CASE/suffix.rb"
    _formulas_homebrew scan "$CASE/suffix.rb" /dev/null 1.0.1 owner/tool cask tool > "$CASE/suffix.json" || return 1
    check 'omitted Intel suffix matches Ruby interpolation' json_is "$CASE/suffix.json" \
        '(.urls | map(split("/")[-1]) | sort) == ["tool-1.0.1-arm64.dmg","tool-1.0.1.dmg"]'
}

formula_delivery_seed() {
    seed "$1" || return 1
    ACT_REPOS_DIR="$CASE/config/repos.d" DSR_CONFIG_FILE="$CASE/config/selected.yaml"
    mkdir -p "$ACT_REPOS_DIR" || return 1
    printf 'formulas:\n  managers: [%s]\n  homebrew_tap: owner/homebrew-tap\n  scoop_bucket: owner/scoop-bucket\n' \
        "${2:-scoop}" > "$DSR_CONFIG_FILE"
}

formula_standalone_selection_cases() {
    local ACT_REPOS_DIR DSR_CONFIG_FILE before_brew status=0 fault
    formula_delivery_seed standalone-config scoop || return 1
    printf 'formulas: {managers: [homebrew], scoop_bucket: wrong/bucket}\n' > "$DSR_CONFIG_DIR/config.yaml"
    before_brew=$(remote_sha homebrew) || return 1
    DRY_RUN=false JSON_MODE=true cmd_release_formulas tool 1.0.1 --push \
        > "$CASE/output.json" 2> "$CASE/stderr.log" || status=$?
    check 'direct delivery honors the selected file and manager' equal "$status" 0
    check 'only the configured bucket receives the verified update' json_is "$CASE/output.json" \
        '.details.scoop.bucket=="owner/scoop-bucket" and .details.scoop.pushed and .details.homebrew.status=="skipped"'
    check 'unselected tap retains its original commit' equal "$(remote_sha homebrew)" "$before_brew"
    printf 'formulas: {managers: [homebrew]}\n' > "$ACT_REPOS_DIR/tool.yaml"
    invoke true
    check 'tool manager selection takes precedence in standalone preview' json_is "$CASE/output.json" \
        '.details.homebrew.status=="planned" and .details.scoop.status=="skipped"'
    invoke true --managers scoop,homebrew
    check 'explicit pair selects both managers' json_is "$CASE/output.json" \
        '.details.homebrew.status=="planned" and .details.scoop.status=="planned"'
    invoke true --package-name tool --homebrew-kind formula --expected-repo owner/tool \
        --expected-release-id 9 --expected-sha "$SHA"
    check 'legacy bound two-manager retry keeps both destinations' json_is "$CASE/output.json" \
        '.details.homebrew.status=="planned" and .details.scoop.status=="planned"'
    printf 'formulas: {managers: []}\n' > "$ACT_REPOS_DIR/tool.yaml"
    : > "$API_CALLS"; : > "$GIT_CALLS"
    invoke false --push
    check 'empty manager configuration refuses delivery' equal "$RESULT" 4
    check 'invalid configuration stops before release acquisition' test ! -s "$API_CALLS"
    check 'invalid configuration stops before any package clone' test ! -s "$GIT_CALLS"
    invoke true --skip-homebrew
    check 'explicit single-manager delivery retains its established meaning' json_is "$CASE/output.json" \
        '.details.homebrew.status=="skipped" and .details.scoop.status=="planned"'
    invoke false --managers scoop --skip-scoop --push
    check 'contradictory explicit manager choices fail' equal "$RESULT" 4
    for fault in 5 130; do
        (
            jq() {
                if [[ "$*" == *'as $selected_managers'* ]]; then
                    command jq "$@" || return $?
                    return "$fault"
                fi
                command jq "$@"
            }
            invoke false --managers scoop --push
            printf '%s\n' "$RESULT" > "$CASE/routing.exit"
        )
        if [[ "$fault" == 130 ]]; then
            check 'interrupted plan parser preserves the signal' json_is "$CASE/output.json" \
                '.exit_code==5 and .details.operation_exit_code==130'
        else
            check 'ordinary parser failure after emitting a plan refuses the configuration' equal "$(cat "$CASE/routing.exit")" 4
        fi
        check 'a failed route parser never starts a package clone' test ! -s "$GIT_CALLS"
    done
}

formula_delivery_scoop_cases() {
    local ACT_REPOS_DIR DSR_CONFIG_FILE plan before after status value
    formula_delivery_seed delivery-scoop || return 1
    plan=$(_formulas_delivery_plan tool) || return 1
    printf '%s\n' "$plan" > "$CASE/selection.json"
    check 'delivery uses the explicitly selected configuration file' json_is "$CASE/selection.json" \
        '.managers==["scoop"] and .scoop_bucket=="owner/scoop-bucket" and .package_name=="tool"'
    check 'planning does not observe or modify package repositories' test ! -s "$GIT_CALLS"
    check 'planning does not require a published release' test ! -s "$API_CALLS"
    # Frozen arguments must survive both route and manager changes while a
    # build runs; the only Git push below targets the originally selected repo.
    printf 'formulas: {managers: [homebrew], scoop_bucket: other/unselected}\n' > "$DSR_CONFIG_FILE"
    before=$(remote_sha homebrew)
    _formulas_deliver_release tool 1.0.1 owner/tool 9 "$SHA" "$plan" \
        > "$CASE/delivery.json" 2> "$CASE/delivery.log" || return 1
    check 'delivery pushes the frozen Scoop selection with a bound receipt' json_is "$CASE/delivery.json" \
        '.status=="completed" and .exit_code==0 and .result.scoop.status=="pushed" and
         .result.homebrew.status=="skipped" and .release.repo=="owner/tool" and .release.id==9'
    check 'configuration drift cannot add a Homebrew push' equal "$(remote_sha homebrew)" "$before"
    check 'retry command retains explicit publication and manager identity' json_is "$CASE/delivery.json" \
        '(.recovery_command | contains("--expected-repo owner/tool") and contains("--expected-release-id 9") and
            contains("--expected-sha") and contains("--skip-homebrew") and contains("--scoop-bucket owner/scoop-bucket"))'
    after=$(remote_sha scoop)
    _formulas_deliver_release tool 1.0.1 owner/tool 9 "$SHA" "$plan" \
        > "$CASE/retry.json" 2> "$CASE/retry.log" || return 1
    check 'accepted delivery retry observes unchanged remote recipes' json_is "$CASE/retry.json" \
        '.status=="completed" and .result.scoop.status=="unchanged"'
    check 'accepted delivery retry makes no duplicate commit or push' equal "$(remote_sha scoop)" "$after"
    check 'only the first accepted push was attempted' equal "$(grep -c ' push ' "$GIT_CALLS")" 1

    for value in repo release sha; do
        formula_delivery_seed "delivery-binding-$value" || return 1
        local bound_repo=owner/tool bound_id=9 bound_sha="$SHA"
        case "$value" in repo) bound_repo=other/tool ;; release) bound_id=10 ;; sha) bound_sha=ffffffffffffffffffffffffffffffffffffffff ;; esac
        invoke false --skip-homebrew --push --expected-repo "$bound_repo" \
            --expected-release-id "$bound_id" --expected-sha "$bound_sha"
        check "$value identity drift blocks the standalone retry" equal "$RESULT" 7
        check "$value identity drift stops before cloning or writing recipes" test ! -s "$GIT_CALLS"
    done
    for value in '--expected-repo owner/tool' '--expected-release-id 9' '--expected-sha short' \
        '--expected-repo owner/tool --expected-release-id 0 --expected-sha 0123456789abcdef0123456789abcdef01234567' \
        '--expected-repo owner/tool --expected-release-id 9007199254740992 --expected-sha 0123456789abcdef0123456789abcdef01234567'; do
        # These fixtures contain CLI words only, never executable shell data.
        # shellcheck disable=SC2086
        invoke false --skip-homebrew $value
        check "invalid publication binding is refused: $value" equal "$RESULT" 4
    done

    formula_delivery_seed delivery-invalid-plan || return 1
    for value in '[]' '[scoop, scoop]' '[other]' 'scoop' 'null'; do
        printf 'formulas: {managers: %s}\n' "$value" > "$ACT_REPOS_DIR/tool.yaml"
        status=0
        _formulas_delivery_plan tool > "$CASE/invalid-plan.json" 2> "$CASE/invalid-plan.log" || status=$?
        check "invalid manager selection cannot inherit another route: $value" equal "$status" 4
    done
    printf 'formulas: {managers: [scoop], package_name: ee}\n' > "$ACT_REPOS_DIR/tool.yaml"
    _formulas_delivery_plan tool > "$CASE/tool-plan.json" || return 1
    check 'tool manager selection and package name override the global defaults' json_is "$CASE/tool-plan.json" \
        '.managers==["scoop"] and .package_name=="ee"'
}

formula_delivery_dual_cases() {
    local ACT_REPOS_DIR DSR_CONFIG_FILE plan before_brew before_scoop pushed_brew pushes
    formula_delivery_seed delivery-partial 'homebrew, scoop' || return 1
    plan=$(_formulas_delivery_plan tool) || return 1
    before_brew=$(remote_sha homebrew); before_scoop=$(remote_sha scoop)
    SCENARIO=push-fails
    _formulas_deliver_release tool 1.0.1 owner/tool 9 "$SHA" "$plan" \
        > "$CASE/partial.json" 2> "$CASE/partial.log" || return 1
    pushed_brew=$(remote_sha homebrew)
    check 'one rejected manager is a distinct partial delivery result' json_is "$CASE/partial.json" \
        '.status=="partial" and .exit_code==1 and .result.homebrew.status=="pushed" and .result.scoop.status=="push_failed"'
    check 'successful Homebrew delivery remains published' test "$pushed_brew" != "$before_brew"
    check 'rejected Scoop delivery preserves its original remote branch' equal "$(remote_sha scoop)" "$before_scoop"
    pushes=$(grep -c ' push ' "$GIT_CALLS")
    SCENARIO=healthy
    _formulas_deliver_release tool 1.0.1 owner/tool 9 "$SHA" "$plan" \
        > "$CASE/retry.json" 2> "$CASE/retry.log" || return 1
    check 'explicit retry completes only the remaining manager' json_is "$CASE/retry.json" \
        '.status=="completed" and .result.homebrew.status=="unchanged" and .result.scoop.status=="pushed"'
    check 'retry preserves the accepted Homebrew commit' equal "$(remote_sha homebrew)" "$pushed_brew"
    check 'retry issues exactly one remaining push' equal "$(grep -c ' push ' "$GIT_CALLS")" "$((pushes + 1))"

    formula_delivery_seed delivery-interrupted 'homebrew, scoop' || return 1
    plan=$(_formulas_delivery_plan tool) || return 1
    before_scoop=$(remote_sha scoop)
    FORMULA_INTERRUPT_STAGE=homebrew-push-accepted FORMULA_INTERRUPT_CODE=130
    _formulas_deliver_release tool 1.0.1 owner/tool 9 "$SHA" "$plan" \
        > "$CASE/interrupted.json" 2> "$CASE/interrupted.log" || return 1
    check 'interrupted accepted push is retained without advancing another manager' json_is "$CASE/interrupted.json" \
        '.status=="interrupted" and .exit_code==5 and .result.operation_exit_code==130 and
         .result.homebrew.push_outcome=="uncertain" and .result.scoop.status=="not_attempted"'
    check 'interrupted push stops before Scoop mutation' equal "$(remote_sha scoop)" "$before_scoop"
    FORMULA_INTERRUPT_STAGE=''
    _formulas_deliver_release tool 1.0.1 owner/tool 9 "$SHA" "$plan" \
        > "$CASE/retry.json" 2> "$CASE/retry.log" || return 1
    check 'interrupted accepted push reconciles on a new explicit invocation' json_is "$CASE/retry.json" \
        '.status=="completed" and .result.homebrew.status=="unchanged" and .result.scoop.status=="pushed"'
}

formula_delivery_order_cases() (
    local ACT_REPOS_DIR DSR_CONFIG_FILE plan tap_head bucket_head current requested expected rc
    formula_delivery_seed delayed-release 'homebrew, scoop' || return 1
    # Another publication advanced the second manager while our bound 1.0.1
    # delivery was delayed. The tap still contains 1.0.0.
    cat > "$CASE/scoop-source/bucket/tool.json" <<'JSON'
{"version":"1.0.12","url":"https://github.com/owner/tool/releases/download/v1.0.12/tool-1.0.12-x86_64-pc-windows-msvc.zip","hash":"newer-package"}
JSON
    command git -C "$CASE/scoop-source" commit -qam 'Deliver newer release first' &&
        command git -C "$CASE/scoop-source" push -q "$CASE/scoop.git" HEAD:main || return 1
    plan=$(_formulas_delivery_plan tool) || return 1
    tap_head=$(remote_sha homebrew); bucket_head=$(remote_sha scoop)
    _formulas_deliver_release tool 1.0.1 owner/tool 9 "$SHA" "$plan" \
        > "$CASE/retry.json" 2> "$CASE/retry.log" || return 1
    check 'delayed delivery names the superseding package and both release tags' json_is "$CASE/retry.json" \
        '.status=="failed" and .exit_code==7 and (.result.error|contains("bucket/tool.json") and contains("v1.0.12") and contains("v1.0.1"))'
    check 'older delivery preserves the newer package commit' equal "$(remote_sha scoop)" "$bucket_head"
    check 'superseded second manager prevents the first manager push' equal "$(remote_sha homebrew)" "$tap_head"
    check 'superseded handoff never attempts a push' no_pushes
    invoke false --skip-homebrew --push
    check 'an explicit standalone selection can still roll back a package' equal "$RESULT" 0
    check 'standalone rollback writes the requested verified version' equal \
        "$(command git --git-dir="$CASE/scoop.git" show main:bucket/tool.json | jq -r .version)" 1.0.1

    # Versionless Homebrew metadata uses its actual release download tag.
    cat > "$CASE/homebrew-source/Formula/tool.rb" <<'RUBY'
class Tool < Formula
  url "https://github.com/owner/tool/releases/download/v2.0.0/tool-linux-x86_64.tar.gz"
  sha256 "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
end
RUBY
    command git -C "$CASE/homebrew-source" commit -qam 'Publish versionless formula' &&
        command git -C "$CASE/homebrew-source" push -q "$CASE/homebrew.git" HEAD:main || return 1
    invoke true --skip-scoop --expected-repo owner/tool --expected-release-id 9 --expected-sha "$SHA"
    check 'bound preview detects a newer tag without a Homebrew version stanza' equal "$RESULT" 7
    check 'preview identifies the newer tracked formula' json_is "$CASE/output.json" \
        '(.details.error|contains("Formula/tool.rb") and contains("v2.0.0"))'

    # Exercise SemVer precedence beyond numeric precision and across releases.
    while read -r current requested expected; do
        rc=0
        _formulas_check_delivery_order owner/tool "$current" "$requested" '{}' >/dev/null || rc=$?
        check "publication order $current to $requested" equal "$rc" "$expected"
    done <<'VERSIONS'
v1.0.0-rc.2 v1.0.0-rc.11 0
v1.0.0-rc.11 v1.0.0-rc.2 7
v1.0.0 v1.0.0-rc.999 7
v1.0.0-rc v1.0.0 0
v9007199254740993.0.0 v9007199254740992.0.0 7
VERSIONS

    local served_tag=v2026.10 published=2026-10-01T00:00:00Z transport=0
    local target='{"tag_name":"v2026.11","draft":false,"published_at":"2026-11-01T00:00:00Z"}'
    gh_api() {
        [[ "$1" == "repos/owner/tool/releases/tags/$current" && "$2" == --no-cache ]] || return 8
        jq -nc --arg tag "$served_tag" --arg published "$published" '{tag_name:$tag,draft:false,published_at:$published}'
        return "$transport"
    }
    current=v2026.10
    check 'non-SemVer tags use exact public release times' _formulas_check_delivery_order owner/tool "$current" v2026.11 "$target"
    published=2026-11-03T00:00:00Z
    rc=0; _formulas_check_delivery_order owner/tool "$current" v2026.11 "$target" >/dev/null || rc=$?
    check 'out-of-order calendar release is blocked' equal "$rc" 7
    published=2026-10-01T00:00:00Z served_tag=vOTHER
    rc=0; _formulas_check_delivery_order owner/tool "$current" v2026.11 "$target" >/dev/null || rc=$?
    check 'publication time from another tag cannot permit a downgrade' equal "$rc" 7
    current=v1.0.0+worker.7 served_tag=$current transport=143
    rc=0; _formulas_check_delivery_order owner/tool "$current" v1.0.0+worker.9 '{}' >/dev/null || rc=$?
    check 'interrupted publication lookup for equal-precedence builds stays terminal' equal "$rc" 143
    ((FAIL == 0))
)

formula_delivery_argument_admission_cases() {
    local ACT_REPOS_DIR DSR_CONFIG_FILE plan fault
    for fault in 130 5; do
        formula_delivery_seed "delivery-parser-$fault" || return 1
        plan=$(_formulas_delivery_plan tool) || return 1
        (
            jq() {
                if [[ "$*" == *'.package_name,.homebrew_kind'* ]]; then
                    printf 'selection\n' >> "$CASE/parser-fault"
                    # Emit the entire valid row before failing: a reader
                    # must honor the producer status, not just useful stdout.
                    command jq "$@" || return $?
                    if [[ "$fault" == 130 ]]; then bash -c 'kill -INT "$$"'; return $?; fi
                    return "$fault"
                fi
                command jq "$@"
            }
            _formulas_deliver_release tool 1.0.1 owner/tool 9 "$SHA" "$plan" \
                > "$CASE/delivery.json" 2> "$CASE/delivery.log"
        ) || return 1
        check "parser $fault exercised the actual selection boundary" test -s "$CASE/parser-fault"
        check "parser $fault blocks all package clone/commit/push operations" test ! -s "$GIT_CALLS"
        check "parser $fault blocks even release API reads" test ! -s "$API_CALLS"
        if [[ "$fault" == 130 ]]; then
            check 'signal after a complete selection row remains terminal' json_is "$CASE/delivery.json" \
                '.status=="interrupted" and .exit_code==5 and .result.operation_exit_code==130'
        else
            check 'ordinary jq error is a failed delivery selection' json_is "$CASE/delivery.json" \
                '.status=="failed" and .exit_code==4 and .result.operation_exit_code==5'
        fi
    done
}

formula_finalization_cases() {
    seed finalized || return 1
    local hash sbom_sha receipt_pin before_brew before_scoop
    hash="$HASH"
    jq --arg hash "$hash" '{schema_version:1,kind:"dsr-sbom-release",status:"complete",format:"spdx",
        artifacts:map({artifact:{name,sha256:$hash}})}' "$CASE/assets.json" > "$CASE/aggregate.json" || return 1
    sbom_sha=$(_gh_asset_sha256 "$CASE/aggregate.json") || return 1
    jq --arg sha "$SHA" --arg hash "$hash" --arg sbom "$sbom_sha" '
      {id:2,node_id:"R_source",full_name:"owner/tool"} as $repo |
      {id:9,node_id:"R_release",tag_name:"v1.0.1",draft:false,prerelease:false,target_commitish:$sha} as $release |
      {kind:"dsr-release-finalization-result",status:"published",exit_code:0,dry_run:false,
       verification:{kind:"dsr-sbom-remote-verification",status:"verified",repository:$repo,release:$release,
         verification_policy:"expected-manifest-sha256",tag_commit:$sha,format:"spdx",artifact_count:length,
         manifest:{name:"sbom-manifest.spdx.json",asset_id:77,sha256:$sbom}},
       payloads:{kind:"dsr-release-payload-publication",status:"verified",dry_run:false,
         repository:$repo,release:($release|.draft=true),tag_commit:$sha,manifest_sha256:$hash,tool:"tool",
         assets:map(.digest=null)}}' "$CASE/assets.json" > "$CASE/finalized.json" || return 1
    receipt_pin=$(_gh_asset_sha256 "$CASE/finalized.json") || return 1
    before_brew=$(remote_sha homebrew) before_scoop=$(remote_sha scoop)
    invoke false --finalized-result "$CASE/finalized.json" --receipt-sha256 "$hash" --push
    check 'incorrect finalization pin fails before release access' equal "$RESULT" 7
    check 'incorrect pin performs no API reads' test ! -s "$API_CALLS"
    jq '.verification.release.draft=true' "$CASE/finalized.json" > "$CASE/draft.json"
    invoke false --finalized-result "$CASE/draft.json" --receipt-sha256 "$(_gh_asset_sha256 "$CASE/draft.json")" --push
    check 'draft evidence cannot select a package release' equal "$RESULT" 4
    invoke false --finalized-result "$CASE/finalized.json" --receipt-sha256 "$receipt_pin" --expected-sha 1111111111111111111111111111111111111111 --push
    check 'an explicit conflicting source fails before release access' equal "$RESULT" 7
    check 'invalid release selections perform no API reads' test ! -s "$API_CALLS"

    # The selected tag, release ID and source remain unchanged in each case.
    cp "$CASE/assets.json" "$CASE/original-assets.json" || return 1
    jq 'map(.digest=null) | .[4].id=25' "$CASE/original-assets.json" > "$CASE/assets.json"
    invoke false --finalized-result "$CASE/finalized.json" --receipt-sha256 "$receipt_pin" --push
    check 'same-name replacement Windows asset stops both package repositories' equal "$RESULT" 1
    check 'mismatch identified the replaced Windows payload' grep -q 'Asset differs from finalized payload selection: .*aarch64-pc-windows' "$CASE/stderr.log"
    check 'a Scoop mismatch blocks the preflighted Homebrew push' no_pushes
    check 'replaced asset ID was never downloaded' bash -c '! grep -q "download owner/tool 25" "$1"' _ "$API_CALLS"

    jq 'map(.digest=null)' "$CASE/original-assets.json" > "$CASE/assets.json"
    printf 'replaced release bytes\n' > "$CASE/payload"
    invoke false --finalized-result "$CASE/finalized.json" --receipt-sha256 "$receipt_pin" --push
    check 'same-size altered bytes fail when GitHub supplies no digest' equal "$RESULT" 1
    check 'checksum error names the finalized payload' grep -q 'Downloaded bytes differ from finalized payload SHA-256:' "$CASE/stderr.log"
    check 'checksum mismatch leaves the Homebrew tip intact' equal "$(remote_sha homebrew)" "$before_brew"
    check 'checksum mismatch leaves the Scoop tip intact' equal "$(remote_sha scoop)" "$before_scoop"
    printf 'verified release bytes\n' > "$CASE/payload"
    cp "$CASE/aggregate.json" "$CASE/original-aggregate.json" || return 1
    printf ' ' >> "$CASE/aggregate.json"
    invoke false --finalized-result "$CASE/finalized.json" --receipt-sha256 "$receipt_pin" --push
    check 'changed aggregate bytes invalidate the handoff' equal "$RESULT" 7
    check 'modified aggregate prevents both pushes' no_pushes
    mv "$CASE/original-aggregate.json" "$CASE/aggregate.json" || return 1

    jq '{command:"release-finalize",status:"success",exit_code:0,details:.}' "$CASE/finalized.json" > "$CASE/envelope.json"
    receipt_pin=$(_gh_asset_sha256 "$CASE/envelope.json") || return 1
    RESULT=0
    JSON_MODE=true cmd_release_formulas --finalized-result "$CASE/envelope.json" --receipt-sha256 "$receipt_pin" \
        --homebrew-tap owner/homebrew-tap --scoop-bucket owner/scoop-bucket --push \
        > "$CASE/output.json" 2> "$CASE/stderr.log" || RESULT=$?
    check 'published CLI envelope derives tool and version without positional arguments' equal "$RESULT" 0
    check 'both package updates record the verified handoff' json_is "$CASE/output.json" \
        ".details.finalization_receipt_sha256==\"$receipt_pin\" and .details.homebrew.pushed and .details.scoop.pushed and (.details.assets|length)==5"
    check 'Scoop received the finalized payload hash' equal \
        "$(command git --git-dir="$CASE/scoop.git" show main:bucket/tool.json | jq -r '.architecture."64bit".hash')" "$hash"
    check 'Homebrew received all three finalized payload hashes' equal \
        "$(command git --git-dir="$CASE/homebrew.git" show main:Formula/tool.rb | grep -c "$hash")" 3
}

case "${FORMULAS_TEST_SCOPE:-all}" in
    delivery-order) formula_delivery_order_cases; exit $? ;;
    finalized) formula_finalization_cases || exit 1; printf '\nResults: %s passed, %s failed\n' "$PASS" "$FAIL"; [[ "$FAIL" -eq 0 ]]; exit $? ;;
    standalone-selection) formula_standalone_selection_cases || exit 1; printf '\nResults: %s passed, %s failed\n' "$PASS" "$FAIL"; [[ "$FAIL" -eq 0 ]]; exit $? ;;
    delivery-parser) formula_delivery_argument_admission_cases || exit 1; printf '\nResults: %s passed, %s failed\n' "$PASS" "$FAIL"; [[ "$FAIL" -eq 0 ]]; exit $? ;;
    delivery-scoop) formula_delivery_scoop_cases || exit 1; printf '\nResults: %s passed, %s failed\n' "$PASS" "$FAIL"; [[ "$FAIL" -eq 0 ]]; exit $? ;;
    delivery) formula_delivery_scoop_cases && formula_delivery_dual_cases || exit 1; printf '\nResults: %s passed, %s failed\n' "$PASS" "$FAIL"; [[ "$FAIL" -eq 0 ]]; exit $? ;;
    arch-casks) formula_arch_cask_cases || exit 1; printf '\nResults: %s passed, %s failed\n' "$PASS" "$FAIL"; [[ "$FAIL" -eq 0 ]]; exit $? ;;
    homebrew-casks) formula_cask_cases || exit 1; printf '\nResults: %s passed, %s failed\n' "$PASS" "$FAIL"; [[ "$FAIL" -eq 0 ]]; exit $? ;;
    release-companion) formula_companion_cases || exit 1; printf '\nResults: %s passed, %s failed\n' "$PASS" "$FAIL"; [[ "$FAIL" -eq 0 ]]; exit $? ;;
    partial-rows) formula_partial_inventory_cases || exit 1; printf '\nResults: %s passed, %s failed\n' "$PASS" "$FAIL"; [[ "$FAIL" -eq 0 ]]; exit $? ;;
    package-alias) formula_package_alias_cases || exit 1; printf '\nResults: %s passed, %s failed\n' "$PASS" "$FAIL"; [[ "$FAIL" -eq 0 ]]; exit $? ;;
    sharded-tap) formula_sharded_tap_cases || exit 1; printf '\nResults: %s passed, %s failed\n' "$PASS" "$FAIL"; [[ "$FAIL" -eq 0 ]]; exit $? ;;
    scoop-layout) formula_scoop_layout_cases || exit 1; printf '\nResults: %s passed, %s failed\n' "$PASS" "$FAIL"; [[ "$FAIL" -eq 0 ]]; exit $? ;;
    cancellation) formula_cancellation_cases; printf '\nResults: %s passed, %s failed\n' "$PASS" "$FAIL"; [[ "$FAIL" -eq 0 ]]; exit $? ;;
    routing) formula_routing_cases; printf '\nResults: %s passed, %s failed\n' "$PASS" "$FAIL"; [[ "$FAIL" -eq 0 ]]; exit $? ;;
    all) ;;
    *) printf 'Unknown formula test scope\n' >&2; exit 4 ;;
esac

seed dry-run || exit 1
before_brew=$(remote_sha homebrew); before_scoop=$(remote_sha scoop)
invoke true --push
check 'dry run succeeds' equal "$RESULT" 0
check 'dry run output is a single JSON result' bash -c 'jq -es "length==1" "$1" >/dev/null' _ "$CASE/output.json"
check 'dry run plans five exact assets' json_is "$CASE/output.json" '.details.assets | length==5'
check 'dry run reports planned, not pushed' json_is "$CASE/output.json" '.details.homebrew.status=="planned" and .details.scoop.status=="planned" and .details.pushed==false and .details.work_dir==null'
check 'each dry-run receipt names its own recipe' json_is "$CASE/output.json" '.details.homebrew.path=="Formula/tool.rb" and .details.scoop.path=="bucket/tool.json"'
check 'dry run creates no persistent workspace' test ! -e "$DSR_STATE_DIR/formulas"
check 'dry run never invokes Git' test ! -s "$GIT_CALLS"
check 'dry run cleans its temporary workspace' equal "$(find "$TMPDIR" -mindepth 1 -maxdepth 1 | wc -l | tr -d '[:space:]')" 0
check 'dry run leaves Homebrew remote unchanged' equal "$(remote_sha homebrew)" "$before_brew"
check 'dry run leaves Scoop remote unchanged' equal "$(remote_sha scoop)" "$before_scoop"
check 'release reads are uncached' bash -c '! grep "^api " "$1" | grep -v -- "--no-cache"' _ "$API_CALLS"

seed review || exit 1
before_brew=$(remote_sha homebrew); before_scoop=$(remote_sha scoop)
invoke false
workspace=$(jq -r '.details.work_dir' "$CASE/output.json")
check 'review mode succeeds' equal "$RESULT" 0
check 'review mode retains both real local commits' json_is "$CASE/output.json" '.details.homebrew.status=="committed" and .details.scoop.status=="committed" and .details.pushed==false'
check 'review workspace is retained' test -d "$workspace/homebrew/.git"
check 'review receipt is retained' test -s "$workspace/result.json"
check 'review workspace is private' equal "$(stat -c '%a' "$workspace" 2>/dev/null || stat -f '%Lp' "$workspace" 2>/dev/null)" 700
check 'review Homebrew remote is unchanged' equal "$(remote_sha homebrew)" "$before_brew"
check 'review Scoop remote is unchanged' equal "$(remote_sha scoop)" "$before_scoop"
check 'review creates no remote pushes' no_pushes
check 'Homebrew edits are valid Ruby' ruby -c "$workspace/homebrew/Formula/tool.rb"
check 'Homebrew all application hashes updated' equal "$(grep -c "sha256 \"$HASH\"" "$workspace/homebrew/Formula/tool.rb")" 3
check 'Homebrew resource version survives unchanged' grep -q 'version "99.0.0"' "$workspace/homebrew/Formula/tool.rb"
check 'Homebrew resource hash survives unchanged' grep -q 'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc' "$workspace/homebrew/Formula/tool.rb"
check 'Homebrew bottle metadata survives unchanged' grep -q 'unchanged-bottle' "$workspace/homebrew/Formula/tool.rb"
check 'Homebrew install/test logic survives unchanged' grep -Fq 'assert_match version.to_s, shell_output("#{bin}/tool --version")' "$workspace/homebrew/Formula/tool.rb"
check 'Homebrew Unicode description survives unchanged' grep -q 'An é tool' "$workspace/homebrew/Formula/tool.rb"
check 'Scoop retains separate architecture URLs' json_is "$workspace/scoop/bucket/tool.json" '.architecture["64bit"].url | contains("x86_64-pc-windows-msvc")'
check 'Scoop ARM64 is not replaced by Intel' json_is "$workspace/scoop/bucket/tool.json" '.architecture.arm64.url | endswith("aarch64-pc-windows-msvc.zip#/tool.zip")'
check 'Scoop changes both architecture hashes' json_is "$workspace/scoop/bucket/tool.json" ".architecture[\"64bit\"].hash==\"$HASH\" and .architecture.arm64.hash==\"$HASH\""
check 'Scoop preserves autoupdate templates and scripts' json_is "$workspace/scoop/bucket/tool.json" '.autoupdate.architecture["64bit"].url | contains("$version")'
check 'Scoop updates a versioned extraction directory' json_is "$workspace/scoop/bucket/tool.json" '.architecture["64bit"].extract_dir=="tool-1.0.1"'
check 'Git hooks are disabled on every invocation' bash -c '! grep -v "core.hooksPath=/dev/null" "$1"' _ "$GIT_CALLS"
check 'credential token is absent from command logs' bash -c '! grep -q fixture-token "$1" "$2"' _ "$GIT_CALLS" "$CASE/output.json"

seed publish || exit 1
invoke false --push
check 'publishing succeeds' equal "$RESULT" 0
check 'publishing reports actual pushes' json_is "$CASE/output.json" '.details.homebrew.pushed and .details.scoop.pushed and .details.pushed'
check 'Homebrew remote points to recorded commit' equal "$(remote_sha homebrew)" "$(jq -r '.details.homebrew.commit' "$CASE/output.json")"
check 'Scoop remote points to recorded commit' equal "$(remote_sha scoop)" "$(jq -r '.details.scoop.commit' "$CASE/output.json")"
before_brew=$(remote_sha homebrew); before_scoop=$(remote_sha scoop)
invoke false --push
check 'identical publication succeeds without another commit' equal "$RESULT" 0
check 'identical publication is honestly unchanged' json_is "$CASE/output.json" '.details.homebrew.status=="unchanged" and .details.scoop.status=="unchanged" and .details.pushed==false'
check 'repeat leaves Homebrew commit identical' equal "$(remote_sha homebrew)" "$before_brew"
check 'repeat leaves Scoop commit identical' equal "$(remote_sha scoop)" "$before_scoop"

for scenario in missing-arm wrong-bytes download-fails changed-asset moved-tag draft-release missing-release commit-fails no-auth; do
    seed "$scenario" || exit 1
    before_brew=$(remote_sha homebrew); before_scoop=$(remote_sha scoop)
    invoke false --push
    check "$scenario returns failure" nonzero "$RESULT"
    check "$scenario cannot change Homebrew remote" equal "$(remote_sha homebrew)" "$before_brew"
    check "$scenario cannot change Scoop remote" equal "$(remote_sha scoop)" "$before_scoop"
    check "$scenario does not report a successful push" bash -c '! jq -e ".details.pushed==true" "$1" >/dev/null' _ "$CASE/output.json"
done

seed push-fails || exit 1
before_scoop=$(remote_sha scoop)
invoke false --push
check 'second remote push failure is nonzero' nonzero "$RESULT"
check 'partial publication identifies the real successful push' json_is "$CASE/output.json" '.status=="partial" and .details.homebrew.status=="pushed" and .details.scoop.status=="push_failed" and .details.scoop.pushed==false and .details.pushed==true'
check 'failed remote push leaves Scoop remote unchanged' equal "$(remote_sha scoop)" "$before_scoop"
workspace=$(jq -r '.details.work_dir' "$CASE/output.json")
check 'failed remote push retains its local commit' equal "$(command git -C "$workspace/scoop" rev-parse HEAD)" "$(jq -r '.details.scoop.commit' "$CASE/output.json")"

seed bad-digest || exit 1
jq '.[] |= (.digest="sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")' "$CASE/assets.json" > "$CASE/changed.json"
cp "$CASE/changed.json" "$CASE/assets.json"
invoke true
check 'valid-length wrong digest is rejected' nonzero "$RESULT"
seed no-digest || exit 1
jq '.[] |= del(.digest)' "$CASE/assets.json" > "$CASE/changed.json"
cp "$CASE/changed.json" "$CASE/assets.json"
invoke true
check 'legacy digest-less assets use downloaded bytes' equal "$RESULT" 0
check 'legacy asset plan records calculated hashes' json_is "$CASE/output.json" ".details.assets | all(.[]; .sha256==\"$HASH\")"

# Renderer-only negative controls use real files and complete plans; they must
# fail rather than partially changing a recipe or evaluating dynamic Ruby.
seed renderers || exit 1
printf '{}\n' > "$CASE/plan.json"
cat > "$CASE/dynamic.rb" <<'RUBY'
class Tool < Formula
  version "1.0.0"
  url "https://example.org/#{system('touch SHOULD_NOT_EXIST')}/tool"
  sha256 "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
end
RUBY
status=0
_formulas_homebrew scan "$CASE/dynamic.rb" "$CASE/plan.json" 1.0.1 > "$CASE/dynamic.out" 2> "$CASE/dynamic.err" || status=$?
check 'dynamic Ruby URL is rejected without execution' nonzero "$status"
check 'formula code is never evaluated' test ! -e SHOULD_NOT_EXIST
cat > "$CASE/unpaired.rb" <<'RUBY'
class Tool < Formula
  url "https://github.com/owner/tool/releases/download/v1.0.0/tool.zip"
  resource "x" do
    sha256 "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  end
end
RUBY
status=0
_formulas_homebrew scan "$CASE/unpaired.rb" "$CASE/plan.json" 1.0.1 > "$CASE/unpaired.out" 2> "$CASE/unpaired.err" || status=$?
check 'resource hash cannot satisfy an application URL' nonzero "$status"
cat > "$CASE/unknown.rb" <<'RUBY'
class Tool < Formula
  on_sonoma do
    url "https://github.com/owner/tool/releases/download/v1.0.0/tool.zip"
    sha256 "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  end
end
RUBY
status=0
_formulas_homebrew scan "$CASE/unknown.rb" "$CASE/plan.json" 1.0.1 > "$CASE/unknown.out" 2> "$CASE/unknown.err" || status=$?
check 'unsupported download scopes fail instead of leaving stale metadata' nonzero "$status"

cat > "$CASE/array.json" <<'JSON'
{"version":"1.0.0","url":["https://github.com/owner/tool/releases/download/v1.0.0/tool.zip","https://example.org/runtime.exe"],"hash":["old","auxiliary"],"bin":"tool.exe","autoupdate":{"url":"$version"}}
JSON
jq -nc --arg hash "$HASH" '{"https://github.com/owner/tool/releases/download/v1.0.0/tool.zip": {url:"https://github.com/owner/tool/releases/download/v1.0.1/tool.zip",sha256:$hash}}' > "$CASE/plan.json"
status=0
_formulas_scoop apply "$CASE/array.json" "$CASE/plan.json" 1.0.1 > "$CASE/array.updated" || status=$?
check 'Scoop URL arrays update successfully' equal "$status" 0
check 'Scoop URL/hash arrays preserve auxiliary correspondence' json_is "$CASE/array.updated" ".url[1]==\"https://example.org/runtime.exe\" and .hash==[\"$HASH\",\"auxiliary\"] and .bin==\"tool.exe\""
jq '.hash=["wrong-length"]' "$CASE/array.json" > "$CASE/array.bad.json"
status=0
_formulas_scoop apply "$CASE/array.bad.json" "$CASE/plan.json" 1.0.1 > "$CASE/array.bad.out" 2> "$CASE/array.bad.err" || status=$?
check 'Scoop mismatched URL/hash arrays are rejected' nonzero "$status"

# Scoop resolves URL and hash overrides independently. In particular a hash-
# only architecture must follow the updated inherited URL, while an URL-only
# architecture must not inherit the newly calculated hash of a different file.
cat > "$CASE/inherited.json" <<'JSON'
{"version":"1.0.0","url":"https://github.com/owner/tool/releases/download/v1.0.0/tool.zip","hash":"old-root","extract_dir":"tool-1.0.0","architecture":{"64bit":{"hash":"old-override","extract_dir":"intel-1.0.0"},"arm64":{"url":"https://github.com/owner/tool/releases/download/v1.0.0/tool-arm64.zip","bin":"arm.exe"},"32bit":{"bin":"generic.exe"}}}
JSON
ARM_HASH=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
jq -nc --arg hash "$HASH" --arg arm "$ARM_HASH" '{
  "https://github.com/owner/tool/releases/download/v1.0.0/tool.zip":
    {url:"https://github.com/owner/tool/releases/download/v1.0.1/tool.zip",sha256:$hash},
  "https://github.com/owner/tool/releases/download/v1.0.0/tool-arm64.zip":
    {url:"https://github.com/owner/tool/releases/download/v1.0.1/tool-arm64.zip",sha256:$arm}
}' > "$CASE/inherited.plan.json"
status=0
_formulas_scoop apply "$CASE/inherited.json" "$CASE/inherited.plan.json" 1.0.1 \
    > "$CASE/inherited.updated" 2> "$CASE/inherited.err" || status=$?
check 'Scoop independent inheritance renders successfully' equal "$status" 0
check 'inherited URL gets the new architecture checksum' json_is "$CASE/inherited.updated" ".architecture[\"64bit\"].hash==\"$HASH\" and (.architecture[\"64bit\"] | has(\"url\") | not)"
check 'URL-only ARM64 override gets its own verified hash' json_is "$CASE/inherited.updated" ".architecture.arm64.hash==\"$ARM_HASH\" and (.architecture.arm64.url | endswith(\"tool-arm64.zip\"))"
check 'inherited extraction directories update without explicit URL' json_is "$CASE/inherited.updated" '.extract_dir=="tool-1.0.1" and .architecture["64bit"].extract_dir=="intel-1.0.1"'
check 'architecture with no download overrides keeps inheritance' json_is "$CASE/inherited.updated" '.architecture["32bit"]=={bin:"generic.exe"}'

jq '.extract_dir=["tool-1.0.0",null] |
    .architecture={"64bit":{"hash":["old-arch","arch-auxiliary"],"extract_dir":["intel-1.0.0",null]}}' \
    "$CASE/array.json" > "$CASE/inherited-array.json"
status=0
_formulas_scoop apply "$CASE/inherited-array.json" "$CASE/inherited.plan.json" 1.0.1 \
    > "$CASE/inherited-array.updated" 2> "$CASE/inherited-array.err" || status=$?
check 'inherited URL arrays render successfully' equal "$status" 0
check 'inherited arrays preserve the architecture auxiliary hash' json_is "$CASE/inherited-array.updated" ".architecture[\"64bit\"].hash==[\"$HASH\",\"arch-auxiliary\"] and .hash==[\"$HASH\",\"auxiliary\"]"
check 'extraction arrays retain null placeholders and update versions' json_is "$CASE/inherited-array.updated" '.extract_dir==["tool-1.0.1",null] and .architecture["64bit"].extract_dir==["intel-1.0.1",null]'
jq '.architecture["64bit"].hash=["only-one"]' "$CASE/inherited-array.json" > "$CASE/inherited-bad.json"
status=0
_formulas_scoop apply "$CASE/inherited-bad.json" "$CASE/inherited.plan.json" 1.0.1 \
    > "$CASE/inherited-bad.out" 2> "$CASE/inherited-bad.err" || status=$?
check 'inherited URL/hash length mismatch is rejected' nonzero "$status"

# The shared verified plan is a performance cache, not permission to skip the
# second recipe's independent version-to-tag consistency validation.
printf '{}\n' > "$CASE/plan.json"
printf '{"version":"1.0.0","urls":["https://github.com/owner/tool/releases/download/v1.0.0/tool-linux-x86_64.tar.gz"]}\n' > "$CASE/consistent.scan.json"
status=0
_formulas_plan_assets owner/tool v1.0.1 9 "$CASE/consistent.scan.json" "$CASE" \
    > "$CASE/consistent.out" 2> "$CASE/consistent.err" || status=$?
check 'exact shared URL creates a verified plan entry' equal "$status" 0
jq '.version="2.0.0"' "$CASE/consistent.scan.json" > "$CASE/inconsistent.scan.json"
status=0
_formulas_plan_assets owner/tool v1.0.1 9 "$CASE/inconsistent.scan.json" "$CASE" \
    > "$CASE/inconsistent.out" 2> "$CASE/inconsistent.err" || status=$?
check 'shared cached URL cannot bypass recipe version validation' equal "$status" 4

seed inherited-publish || exit 1
cat > "$CASE/scoop-source/bucket/tool.json" <<'JSON'
{"version":"1.0.0","url":"https://github.com/owner/tool/releases/download/v1.0.0/tool-1.0.0-x86_64-pc-windows-msvc.zip","hash":"old-root","extract_dir":"tool-1.0.0","architecture":{"64bit":{"hash":"old-override","extract_dir":"intel-1.0.0"},"arm64":{"url":"https://github.com/owner/tool/releases/download/v1.0.0/tool-1.0.0-aarch64-pc-windows-msvc.zip#/tool.zip","bin":"arm.exe"}}}
JSON
command git -C "$CASE/scoop-source" add bucket/tool.json || exit 1
command git -C "$CASE/scoop-source" commit -qm 'seed independent inheritance' || exit 1
command git -C "$CASE/scoop-source" push -q "$CASE/scoop.git" HEAD:refs/heads/main || exit 1
before_brew=$(remote_sha homebrew)
invoke false --push --skip-homebrew
check 'Scoop-only inherited recipe publishes through the command' equal "$RESULT" 0
check 'Scoop-only command reports skipped Homebrew and actual push' json_is "$CASE/output.json" '.details.homebrew.status=="skipped" and .details.scoop.status=="pushed"'
check 'Scoop-only command never changes Homebrew' equal "$(remote_sha homebrew)" "$before_brew"
command git --git-dir="$CASE/scoop.git" show main:bucket/tool.json > "$CASE/published.json" || exit 1
check 'published inherited hash and extraction directory are current' json_is "$CASE/published.json" ".architecture[\"64bit\"].hash==\"$HASH\" and .architecture[\"64bit\"].extract_dir==\"intel-1.0.1\" and (.architecture[\"64bit\"] | has(\"url\") | not)"
before_scoop=$(remote_sha scoop)
invoke false --push --skip-homebrew
check 'inherited publication is idempotent' equal "$RESULT" 0
check 'inherited retry produces no new commit' equal "$(remote_sha scoop)" "$before_scoop"

seed inherited-invalid-publish || exit 1
cat > "$CASE/scoop-source/bucket/tool.json" <<'JSON'
{"version":"1.0.0","url":["https://github.com/owner/tool/releases/download/v1.0.0/tool-1.0.0-x86_64-pc-windows-msvc.zip","https://example.org/runtime.exe"],"hash":["old-app","auxiliary"],"architecture":{"64bit":{"hash":["missing-auxiliary"]}}}
JSON
command git -C "$CASE/scoop-source" add bucket/tool.json || exit 1
command git -C "$CASE/scoop-source" commit -qm 'seed invalid inherited hash array' || exit 1
command git -C "$CASE/scoop-source" push -q "$CASE/scoop.git" HEAD:refs/heads/main || exit 1
before_brew=$(remote_sha homebrew); before_scoop=$(remote_sha scoop)
invoke false --push
check 'command refuses an inconsistent inherited checksum array' nonzero "$RESULT"
check 'inherited preflight failure prevents Homebrew publication' equal "$(remote_sha homebrew)" "$before_brew"
check 'inherited preflight failure prevents Scoop publication' equal "$(remote_sha scoop)" "$before_scoop"

for args in '--tool' '--version' '--homebrew-tap' '--scoop-bucket' '--unknown' 'tool' 'tool v1.0.1 extra' '../tool v1.0.1' 'tool ../../v1' 'tool v1.0.1 --skip-homebrew --skip-scoop'; do
    status=0
    # Intentional splitting: each fixture contains plain CLI words only.
    # shellcheck disable=SC2086
    JSON_MODE=true cmd_release_formulas $args > "$CASE/args.out" 2> "$CASE/args.err" || status=$?
    check "invalid arguments: $args" equal "$status" 4
done
status=0
JSON_MODE=false cmd_release_formulas --help > "$CASE/help.out" || status=$?
check 'help succeeds without authentication or network' equal "$status" 0
check 'help documents usage and manager options' grep -q -- '--homebrew-tap' "$CASE/help.out"

formula_routing_cases
formula_cancellation_cases
formula_finalization_cases || exit 1
formula_sharded_tap_cases || exit 1
formula_scoop_layout_cases || exit 1
formula_package_alias_cases || exit 1
formula_partial_inventory_cases || exit 1
formula_companion_cases || exit 1
formula_cask_cases || exit 1
formula_arch_cask_cases || exit 1
formula_standalone_selection_cases || exit 1
formula_delivery_scoop_cases || exit 1
formula_delivery_dual_cases || exit 1
formula_delivery_order_cases || exit 1
formula_delivery_argument_admission_cases || exit 1

printf '\nResults: %s passed, %s failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
