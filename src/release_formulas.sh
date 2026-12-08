#!/usr/bin/env bash
# release_formulas.sh - Publish content-verified Homebrew and Scoop updates.
# Recipes select exact assets; neither architecture nor checksums are guessed.
# Homebrew parsing uses Ruby's standard-library Ripper, never eval or brew load.

set -uo pipefail

_formulas_error() {
    local code="$1" message="$2"
    log_error "$message"
    if [[ "${JSON_MODE:-false}" == "true" ]]; then
        json_envelope "release-formulas" "error" "$code" \
            "$(jq -nc --arg error "$message" '{error: $error}')"
    fi
    return "$code"
}

_formulas_operation_error() {
    local status="$1" fallback="$2" message="$3" workspace="${4:-}"
    if _gh_operation_interrupted "$status"; then
        log_error "$message (interrupted operation, exit $status)"
        if [[ "${JSON_MODE:-false}" == true ]]; then
            json_envelope release-formulas error 5 \
                "$(jq -nc --arg error "$message" --arg work "$workspace" --argjson status "$status" \
                    '{error:$error,operation_exit_code:$status,pushed:false,
                      work_dir:(if $work=="" then null else $work end)}')"
        fi
        return 5
    fi
    _formulas_error "$fallback" "$message"
}

# An adapter cancellation is not an ordinary unavailable recipe/release. Keep
# its original status until the public command records it and stops. In
# particular, raw curl 5 is normalized by the download adapter before this
# policy is applied, while Git's ordinary fatal status 128 remains retryable.
_formulas_failure_status() {
    if _gh_operation_interrupted "$1"; then return "$1"; fi
    return "$2"
}

# jq and yq use small nonzero exits for malformed inputs. Only process
# deadlines and signals are interruptions at a local parser boundary.
_formulas_parse_failure() {
    if (($1 == 124 || $1 == 125 || $1 >= 129)); then return "$1"; fi
    return 4
}

# Git credentials are scoped to this invocation, not written to global config
# or embedded in URLs. Keep user identity and URL settings, but isolate all
# repository/index plumbing and injected configuration from the caller. The
# selected clone owns its worktree even with an ambient core.worktree setting.
_formulas_git() (
    set +x
    local token status=0 worktree=''
    token=$(_gh_resolve_token) || status=$?
    ((status == 0)) || { _formulas_failure_status "$status" 3; return $?; }
    unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE
    unset GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
    unset GIT_CONFIG GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT
    unset GIT_IMPLICIT_WORK_TREE GIT_PREFIX GIT_SHALLOW_FILE GIT_GRAFT_FILE
    unset GIT_NAMESPACE GIT_REPLACE_REF_BASE GIT_TEMPLATE_DIR
    unset GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS
    export GIT_TERMINAL_PROMPT=0 GIT_NO_REPLACE_OBJECTS=1 GIT_LITERAL_PATHSPECS=1
    case "${1:-}" in
        -C) worktree="${2:-}" ;;
        clone) worktree="${*: -1}" ;;
    esac
    [[ -n "$worktree" && "$worktree" == /* ]] || return 4
    DSR_FORMULAS_GIT_TOKEN="$token" \
        git -c core.hooksPath=/dev/null -c core.fsmonitor=false -c submodule.recurse=false \
        -c "core.worktree=$worktree" \
        -c credential.helper= \
        -c 'credential.helper=!f() { if [ "$1" = get ]; then printf "%s\n" "username=x-access-token" "password=$DSR_FORMULAS_GIT_TOKEN"; fi; }; f' \
        "$@"
)

# Resolve recipes from the same tracked tree used to read them. Preview uses
# the remote tree and immutable blobs; publication uses the cloned commit.
_formulas_homebrew_inventory() {
    local repo="$1" checkout="$2" output="$3" filename="$4"
    if [[ -z "$checkout" ]]; then
        gh_api "repos/$repo/git/trees/HEAD?recursive=1" --no-cache > "$output" || return $?
    else
        local entries="$output.entries"
        _formulas_git -C "$checkout" ls-tree -r -t -z HEAD -- Formula HomebrewFormula Casks "$filename" > "$entries" || return $?
        jq -Rs '{truncated:false,tree:[split("\u0000")[] | select(length>0) |
            capture("^(?<mode>[0-7]+) (?<type>[^ ]+) (?<sha>[0-9a-f]{40})\t(?<path>.*)$";"s")]}' \
            "$entries" > "$output" || { _formulas_parse_failure "$?"; return $?; }
    fi
}

_formulas_homebrew_entry() {
    local inventory="$1" directory="$2" filename="$3" repo="$4"
    jq -ers --arg dir "$directory" --arg file "$filename" --arg owner "${repo%%/*}" '
        select(length==1) | .[0] | select(.truncated==false and (.tree|type)=="array") |
        .tree as $tree |
        (if $dir=="Casks" then "Casks"
         elif ($owner|ascii_downcase)=="homebrew" or any($tree[]; .path=="Formula") then "Formula"
         elif any($tree[]; .path=="HomebrewFormula") then "HomebrewFormula"
         else "" end) as $root |
        select($root=="" or any($tree[]; .path==$root and .type=="tree" and .mode=="040000")) |
        [$tree[] | (.path|split("/")) as $parts |
         select($parts[-1]==$file and (if $root=="" then ($parts|length)==1
             else ($parts|length)>=2 and $parts[0]==$root and
                  all($parts[1:-1][]; startswith(".")|not) end))] |
        select(length==1) | .[0] |
        select(.type=="blob" and (.mode=="100644" or .mode=="100755") and
               (.sha|test("\\A[0-9a-f]{40}\\z")) and
               (.path|explode|all(.[]; .>=32 and .!=92 and .!=127))) |
        [.path,.sha] | @tsv' "$inventory"
}

_formulas_decode_recipe() {
    local destination="$1"
    # GNU and BSD base64 use different switches. The caller supplies a
    # private staging path, never a live recipe.
    if printf '' | base64 --decode >/dev/null 2>&1; then
        jq -r '.content' | base64 --decode > "$destination"
    else
        jq -r '.content' | base64 -D > "$destination"
    fi
}

# Scoop's Find-BucketDirectory selects bucket/ when present and the repository
# root otherwise. Inspect complete nonrecursive trees, then fetch the exact
# selected blob, so a moving branch or missing API response cannot switch
# layouts between discovery and reading the recipe.
_formulas_fetch_scoop() {
    local repo="$1" filename="$2" destination="$3" tree=HEAD dir='' entry response sha status
    while :; do
        response=$(gh_api "repos/$repo/git/trees/$tree" --no-cache) || {
            status=$?; _formulas_failure_status "$status" 8; return $?;
        }
        entry=$(jq -ers --arg name "$filename" --arg dir "$dir" --arg tree "$tree" '
            select(length == 1) | .[0] |
            select(.truncated == false and (.tree | type == "array") and
                   ($tree == "HEAD" or .sha == $tree)) | .tree |
            if $dir == "" and any(.[]; .path == "bucket") then
                map(select(.path == "bucket")) | select(length == 1) | .[0] |
                select(.type == "tree" and .mode == "040000")
            else
                map(select(.path == $name)) | select(length == 1) | .[0] |
                select(.type == "blob" and (.mode == "100644" or .mode == "100755"))
            end | select(.sha | type == "string" and test("^[0-9a-f]{40}$")) |
            [.type, .sha] | @tsv' <<< "$response") || {
            log_error "Cannot select a regular Scoop manifest at ${dir}$filename in $repo"
            return 4
        }
        sha="${entry#*$'\t'}"
        [[ "${entry%%$'\t'*}" == tree ]] || break
        dir=bucket/ tree="$sha"
    done
    _formulas_fetch_blob "$repo" "$sha" "$destination" || return $?
    printf '%s%s\n' "$dir" "$filename"
}

_formulas_fetch_blob() {
    local repo="$1" sha="$2" destination="$3" response status
    response=$(gh_api "repos/$repo/git/blobs/$sha" --no-cache) || {
        status=$?; _formulas_failure_status "$status" 8; return $?;
    }
    jq -es --arg sha "$sha" 'length == 1 and (.[0] |
        .sha == $sha and .encoding == "base64" and (.content | type == "string"))' \
        <<< "$response" >/dev/null || return 8
    _formulas_decode_recipe "$destination" <<< "$response" || return 4
}

# scan: emit {version,urls}; apply: emit the edited formula on stdout. Ripper
# supplies syntax and byte locations, so comments/resources/bottles/install
# methods cannot be mistaken for the application's download metadata.
_formulas_homebrew() {
    local mode="$1" recipe="$2" plan="$3" version="$4" repo="${5:-}"
    ruby - "$mode" "$recipe" "$plan" "$version" "$repo" "${6:-formula}" "${7:-}" <<'RUBY'
require "json"
require "ripper"
mode, path, plan_path, new_version, repo, kind, package_name = ARGV
begin
  source = File.binread(path)
  ast = Ripper.sexp(source)
  raise "invalid Ruby formula" unless ast && ast[0] == :program
  if kind == "cask"
    declaration = ast[1].first
    raise "expected a single cask declaration" unless ast[1].length == 1 && declaration[0] == :method_add_block
    call, body = declaration[1..2]
    literal = call.dig(2, 1, 0, 1)
    raise "unexpected cask token" unless call[0] == :command && call[1][0..1] == [:@ident, "cask"] &&
      call[2][0] == :args_add_block && call[2][1].length == 1 && call[2][2] == false &&
      literal.is_a?(Array) && literal.length == 2 && literal[0] == :string_content &&
      literal[1][0..1] == [:@tstring_content, package_name]
    raise "unsupported cask body" unless body[0] == :do_block && body[1].nil?
    root = body[2]
  else
    classes = ast[1].select { |n| n.is_a?(Array) && n[0] == :class }
    superclass = classes.first&.[](2)
    raise "expected one Formula subclass" unless classes.length == 1 &&
      superclass && superclass[0] == :var_ref && superclass[1][0..1] == [:@const, "Formula"]
    root = classes[0][3]
  end
  raise "unsupported recipe body" unless root[0] == :bodystmt && root[2..4].all?(&:nil?)
  lines = source.lines
  offsets = [0]
  lines.each { |line| offsets << offsets[-1] + line.bytesize }
  tokens = Ripper.lex(source)
  edits = []
  downloads = []
  versions = []
  resources = []
  simple_call = lambda do |node, name|
    node.is_a?(Array) && node[0] == :command && node[1][0] == :@ident && node[1][1] == name
  end
  string_literal = lambda do |node, position|
    raise "expected a literal metadata string" unless node[0] == :string_literal
    start_index = tokens.index { |t| t[0] == position && [:on_ident, :on_label].include?(t[1]) }
    raise "missing metadata token" unless start_index
    first = start_index + 1
    first += 1 while tokens[first] && tokens[first][1] == :on_sp
    raise "unsupported string delimiter" unless tokens[first] &&
      tokens[first][1] == :on_tstring_beg && ["\"", "'"].include?(tokens[first][2])
    last = first + 1
    last += 1 while tokens[last] && tokens[last][1] != :on_tstring_end
    raise "unterminated metadata string" unless tokens[last]
    start = offsets[tokens[first][0][0] - 1] + tokens[first][0][1]
    finish = offsets[tokens[last][0][0] - 1] + tokens[last][0][1] + tokens[last][2].bytesize
    [node[1], start, finish]
  end
  string_arg = lambda do |node|
    args = node[2]
    raise "metadata must have one string argument" unless args[0] == :args_add_block &&
      args[2] == false && args[1].length == 1
    string_literal.call(args[1][0], node[1][2])
  end
  arch_values = lambda do |node, checksum|
    args = node[2]
    raise "expected architecture keywords" unless args[0] == :args_add_block && args[2] == false &&
      args[1].length == 1 && args[1][0][0] == :bare_assoc_hash
    args[1][0][1].each_with_object({}) do |field, result|
      op, label, value = field
      raise "expected a literal architecture keyword" unless op == :assoc_new && label[0] == :@label
      key = label[1].delete_suffix(":")
      key = "intel" if checksum && key == "x86_64"
      raise "duplicate or unsupported architecture #{key}" unless %w[arm intel].include?(key) && !result.key?(key)
      result[key] = string_literal.call(value, label[2])
    end
  end
  decode = lambda do |content, version, arch = nil|
    raise "unsupported string syntax" unless content[0] == :string_content
    content.drop(1).map do |part|
      if part[0] == :@tstring_content
        raise "escaped metadata strings are unsupported" if part[1].include?("\\")
        part[1]
      elsif part[0] == :string_embexpr && part[1].length == 1 && part[1][0][0] == :vcall
        {"version" => version, "arch" => arch}.fetch(part[1][0][1][1]) ||
          raise("undefined interpolation in release metadata")
      else
        raise "only literal strings and the version interpolation are supported"
      end
    end.join
  end
  architectures = {}
  if kind == "cask"
    declared = root[1].select { |s| simple_call.call(s, "arch") }
    raise "duplicate cask arch stanza" if declared.length > 1
    if declared.first
      architectures = arch_values.call(declared.first, false).transform_values do |literal|
        name = decode.call(literal[0], nil)
        raise "invalid architecture filename component" unless name.match?(/\A[A-Za-z0-9._+-]*\z/)
        name
      end
    end
  end
  block_name = lambda do |call|
    call = call[1] if call[0] == :method_add_arg
    [:fcall, :vcall, :command].include?(call[0]) ? call[1][1] : nil
  end
  metadata = lambda do |node|
    next false unless node.is_a?(Array)
    (node[0] == :@ident && %w[url sha256 version].include?(node[1])) ||
      node.any? { |child| metadata.call(child) if child.is_a?(Array) }
  end
  # Select release-owned companion resources by their literal URL prefix.
  # Independent dependencies can have their own versions and arbitrary DSL.
  prefix = "https://github.com/#{repo.downcase}/releases/download/"
  release_resource = lambda do |node|
    node.is_a?(Array) && ((node[0] == :@tstring_content && node[1].downcase.start_with?(prefix)) ||
      node.any? { |child| release_resource.call(child) if child.is_a?(Array) })
  end
  walk = nil
  walk = lambda do |statements|
    return unless statements
    if kind == "cask"
      urls = statements.select { |s| simple_call.call(s, "url") }
      hashes = statements.select { |s| simple_call.call(s, "sha256") }
      unless urls.empty? && hashes.empty?
        raise "each cask platform scope must have one URL and one SHA-256" unless urls.one? && hashes.one?
        url = string_arg.call(urls.first)
        if hashes.first.dig(2, 1, 0, 0) == :bare_assoc_hash
          pins = arch_values.call(hashes.first, true)
          raise "architecture and checksum selections differ" if architectures.empty? || !(architectures.keys - pins.keys).empty?
          # Homebrew returns nil for an omitted arch keyword. String
          # interpolation renders it as an empty suffix on that architecture.
          pins.each { |key, pin| downloads << [url, pin, architectures.fetch(key, "")] }
        else
          downloads << [url, string_arg.call(hashes.first)]
        end
      end
    end
    statements.each_with_index do |node, index|
      next unless node.is_a?(Array)
      if simple_call.call(node, "version")
        value = string_arg.call(node)
        versions << [decode.call(value[0], nil), value[1], value[2]]
      elsif simple_call.call(node, "url")
        next if kind == "cask"
        following = statements[index + 1]
        raise "each application URL must be followed by its literal sha256" unless simple_call.call(following, "sha256")
        downloads << [string_arg.call(node), string_arg.call(following)]
      elsif simple_call.call(node, "sha256")
        next if kind == "cask"
        raise "unpaired application sha256" unless index > 0 && simple_call.call(statements[index - 1], "url")
      elsif node[0] == :method_add_block
        name = block_name.call(node[1])
        if name == "resource"
          resources << node[2] if !repo.empty? && release_resource.call(node[2])
        elsif %w[on_macos on_linux on_arm on_intel stable].include?(name)
          body = node[2]
          raise "unsupported platform block" unless body[0] == :do_block && body[2][0] == :bodystmt && body[2][2..4].all?(&:nil?)
          walk.call(body[2][1])
        elsif !%w[bottle head livecheck service test].include?(name) && metadata.call(node[2])
          raise "unsupported download block: #{name}"
        end
      elsif [:if, :unless, :elsif].include?(node[0])
        walk.call(node[2])
        branch = node[3]
        if branch && branch[0] == :else
          walk.call(branch[1])
        elsif branch
          walk.call([branch])
        end
      elsif node[0] == :case
        walk.call([node[2]]) if node[2]
      elsif node[0] == :when
        walk.call(node[2])
        branch = node[3]
        if branch && branch[0] == :else
          walk.call(branch[1])
        elsif branch
          walk.call([branch])
        end
      elsif ![:def, :defs].include?(node[0]) && metadata.call(node)
        raise "unsupported application metadata syntax"
      end
    end
  end
  walk.call(root[1])
  raise "no supported application download URLs" if downloads.empty?
  resources.each do |body|
    raise "unsupported companion resource block" unless body[0] == :do_block && body[2][0] == :bodystmt && body[2][2..4].all?(&:nil?)
    count = downloads.length
    walk.call(body[2][1])
    raise "release companion has no verifiable download" if downloads.length == count
  end
  old_versions = versions.map(&:first).uniq
  raise "conflicting application versions" if old_versions.length > 1
  old_version = old_versions.first
  raise "cask must declare its version" if kind == "cask" && (old_version.nil? || old_version.empty?)
  urls = downloads.map { |url, _, arch| decode.call(url[0], old_version, arch) }
  downloads.each do |pair|
    hash = decode.call(pair[1][0], nil)
    raise "application sha256 must be a 64-digit literal" unless hash.match?(/\A[0-9a-fA-F]{64}\z/)
  end
  if mode == "scan"
    puts JSON.generate({version: old_version, urls: urls})
  elsif mode == "apply"
    plan = JSON.parse(File.read(plan_path))
    downloads.zip(urls).each do |pair, url|
      asset = plan.fetch(url) { raise "no verified replacement for #{url}" }
      raise "invalid verified asset" unless asset["url"].is_a?(String) &&
        asset["sha256"].is_a?(String) && asset["sha256"].match?(/\A[0-9a-f]{64}\z/)
      if pair[2]
        # Both architectures use this one Ruby string. Preserve the template
        # only after proving it expands to each separately verified new URL.
        raise "cask URL template disagrees with the verified asset" unless
          decode.call(pair[0][0], new_version, pair[2]) == asset["url"]
      else
        edits << [pair[0][1], pair[0][2], asset["url"].dump]
      end
      edits << [pair[1][1], pair[1][2], asset["sha256"].dump]
    end
    versions.each { |_, start, finish| edits << [start, finish, new_version.dump] }
    edits.sort_by(&:first).reverse_each { |start, finish, value| source[start...finish] = value }
    raise "updated formula is invalid Ruby" unless Ripper.sexp(source)
    print source
  else
    raise "unknown formula operation"
  end
rescue StandardError => error
  warn "Homebrew update refused: #{error.message}"
  exit 4
end
RUBY
}

# Preserve Scoop's per-architecture overrides, URL/hash array correspondence,
# auxiliary downloads, install scripts and autoupdate templates. Only exact
# verified URLs are replaced. Missing auxiliary hashes are never invented.
_formulas_scoop() {
    local mode="$1" recipe="$2" plan="$3" version="$4"
    jq -es --arg mode "$mode" --arg version "$version" --slurpfile plans "$plan" '
      def urls:
        if . == null then [] elif type == "string" then [.]
        elif type == "array" and length > 0 and all(.[]; type == "string") then .
        else error("invalid Scoop URL field") end;
      def scopes: [. ] + [(.architecture // {} | .[])];
      if length != 1 or (.[0] | type) != "object" then error("expected one Scoop manifest") else .[0] end |
      . as $original |
      if (.version | type) != "string" or
         ((.architecture // {} | type) != "object") or
         (any((.architecture // {} | to_entries[]);
              (.key != "32bit" and .key != "64bit" and .key != "arm64") or (.value | type) != "object"))
      then error("unsupported Scoop architecture/version") else . end |
      if $mode == "scan" then {version: .version, urls: [scopes[] | .url | urls[]]}
      elif $mode == "apply" then
        $plans[0] as $plan |
        def update_extract:
          def replace_version:
            if ($original.version | length) > 0 then
              split($original.version) | join($version)
            else . end;
          if .extract_dir == null then .
          elif (.extract_dir | type) == "string" then .extract_dir |= replace_version
          elif (.extract_dir | type) == "array" and
               all(.extract_dir[]; . == null or type == "string") then
            .extract_dir |= map(if . == null then . else replace_version end)
          else error("invalid Scoop extraction directories") end;
        # Resolve each property against the ORIGINAL generic scope. Resolving
        # against the updated root would pair a still-old inherited URL with
        # a newly written hash, or leave a hash-only override stale.
        def update_scope($defaults):
          . as $scope |
          (.url // $defaults.url) as $effective_url |
          (.hash // $defaults.hash) as $effective_hash |
          if $effective_url == null then update_extract else
            ($effective_url | urls) as $urls |
            (if $effective_hash == null then [$urls[] | null]
             elif ($effective_hash | type) == "string" and ($effective_url | type) == "string" then [$effective_hash]
             elif ($effective_hash | type) == "array" and ($effective_url | type) == "array" and
                  ($effective_hash | length) == ($urls | length) then $effective_hash
             else error("Scoop URL/hash shape mismatch") end) as $hashes |
            [range(0; $urls | length) as $i |
              if $plan[$urls[$i]] != null then
                {url: $plan[$urls[$i]].url, hash: $plan[$urls[$i]].sha256}
              elif ($hashes[$i] | type) == "string" and ($hashes[$i] | length) > 0 then
                {url: $urls[$i], hash: $hashes[$i]}
              else error("unverified auxiliary Scoop download") end
            ] as $updated |
            if $scope.url != null then
              .url = (if ($effective_url | type) == "array" then [$updated[].url] else $updated[0].url end)
            else . end |
            if $scope.url != null or $scope.hash != null then
              .hash = (if ($effective_url | type) == "array" then [$updated[].hash] else $updated[0].hash end)
            else . end
            | update_extract
          end;
        if ([scopes[] | .url | urls[] | select($plan[.] != null)] | length) == 0
        then error("no verified Scoop application assets") else . end |
        .version = $version | update_scope({}) |
        if .architecture != null then
          .architecture |= with_entries(.value |= update_scope($original))
        else . end
      else error("unknown Scoop operation") end
    ' "$recipe"
}

# Authenticate before decoding. Only immutable publication fields cross the
# handoff; producer workspaces, file paths and download URLs are never used.
_formulas_finalization_selection() {
    python3 - "$1" "$2" <<'PY'
import hashlib
import json
import os
import re
import stat
import sys


def unique_object(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("duplicate JSON key")
    return result


def require(condition):
    if not condition:
        raise ValueError("incomplete or inconsistent published release evidence")


def positive(value):
    return type(value) is int and 0 < value <= 2**53 - 1


try:
    fd = os.open(sys.argv[1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        require(stat.S_ISREG(os.fstat(stream.fileno()).st_mode))
        data = stream.read()
    if hashlib.sha256(data).hexdigest() != sys.argv[2]:
        sys.exit(7)
    result = json.loads(data, object_pairs_hook=unique_object)
    if "command" in result:
        require(result["command"] == "release-finalize" and result["status"] == "success"
                and type(result["exit_code"]) is int and result["exit_code"] == 0)
        result = result["details"]
    require(result["kind"] == "dsr-release-finalization-result"
            and result["status"] in ("published", "complete") and result["dry_run"] is False
            and type(result["exit_code"]) is int and result["exit_code"] == 0)
    verification, publication = result["verification"], result["payloads"]
    repo, release, sha = verification["repository"], verification["release"], verification["tag_commit"]
    require(verification["kind"] == "dsr-sbom-remote-verification" and verification["status"] == "verified"
            and verification["verification_policy"] == "expected-manifest-sha256" and release["draft"] is False
            and publication["kind"] == "dsr-release-payload-publication" and publication["status"] == "verified"
            and publication["dry_run"] is False and repo == publication["repository"]
            and positive(repo["id"]) and positive(release["id"])
            and {k: v for k, v in release.items() if k != "draft"} ==
                {k: v for k, v in publication["release"].items() if k != "draft"}
            and sha == publication["tag_commit"] and re.fullmatch("[0-9a-f]{40}", sha) and sha != "0" * 40)
    require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*", repo["full_name"])
            and re.fullmatch(r"v[0-9][A-Za-z0-9._+-]*", release["tag_name"])
            and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", publication["tool"])
            and re.fullmatch("[0-9a-f]{64}", publication["manifest_sha256"]))
    manifest = verification["manifest"]
    extension = {"spdx": "spdx.json", "cyclonedx": "cdx.json"}[verification["format"]]
    require(positive(manifest["asset_id"]) and manifest["name"] == "sbom-manifest." + extension
            and re.fullmatch("[0-9a-f]{64}", manifest["sha256"]))
    assets, ids = {}, {manifest["asset_id"]}
    for asset in publication["assets"]:
        name, asset_id, size = asset["name"], asset["id"], asset["size"]
        require(isinstance(name, str) and name and name not in assets and asset_id not in ids
                and asset["state"] == "uploaded" and positive(asset_id) and positive(size))
        assets[name] = {"id": asset_id, "size": size}
        ids.add(asset_id)
    require(positive(verification["artifact_count"]) and len(assets) == verification["artifact_count"])
    print(json.dumps({"repo": repo["full_name"], "release_id": release["id"], "sha": sha,
                      "tag": release["tag_name"], "tool": publication["tool"], "assets": assets,
                      "manifest": manifest, "format": verification["format"]}))
except (OSError, ValueError, TypeError, KeyError, AttributeError, OverflowError, RecursionError) as error:
    print(f"Invalid finalization receipt: {error}", file=sys.stderr)
    sys.exit(4)
PY
}

# GitHub's asset digest may be absent. The reviewed finalization result pins
# the aggregate SBOM by asset ID and SHA, and that document pins all payloads.
_formulas_finalized_assets() {
    local selection="$1" work="$2" repo release_id name id expected asset size rc=0
    repo=$(jq -er .repo <<< "$selection") || return 4
    id=$(jq -er .manifest.asset_id <<< "$selection") || return 4
    expected=$(jq -er .manifest.sha256 <<< "$selection") || return 4
    release_id=$(jq -er .release_id <<< "$selection") || return 4
    name=$(jq -er .manifest.name <<< "$selection") || return 4
    asset=$(_gh_find_release_asset "$repo" "$release_id" "$name") || rc=$?
    ((rc == 0)) || { _formulas_failure_status "$rc" 7; return $?; }
    size=$(jq -ers --argjson id "$id" --arg name "$name" --arg expected "$expected" '
        select(length==1) | .[0] |
        select(.id==$id and .name==$name and .state=="uploaded" and
               ((.digest // "")=="" or .digest==("sha256:"+$expected))) |
        .size | select(type=="number" and .==floor and .>0 and .<=9007199254740991)' <<< "$asset") || return 7
    gh_download_release_asset "$repo" "$id" "$work/finalized-sbom.json" "$size" || rc=$?
    ((rc == 0)) || { _formulas_failure_status "$rc" 8; return $?; }
    [[ "$(_gh_asset_sha256 "$work/finalized-sbom.json")" == "$expected" ]] || return 7
    jq -ces --slurpfile selected /dev/fd/3 '
        select(length==1) | .[0] | $selected[0] as $s |
        select(.kind=="dsr-sbom-release" and .schema_version==1 and .status=="complete" and .format==$s.format) |
        [.artifacts[].artifact] as $rows |
        select(($rows|map(.name)|sort)==($s.assets|keys) and
               all($rows[]; .sha256|type=="string" and test("\\A[0-9a-f]{64}\\z"))) |
        reduce $rows[] as $row ($s.assets; .[$row.name].sha256=$row.sha256)
    ' 3<<< "$selection" "$work/finalized-sbom.json" > "$work/finalized-assets.json" || return 7
}

# Decide whether a publication-bound job still moves the package forward.
# The current tag comes from the selected package repository, including formulas
# without a version stanza. Numeric identifiers stay as strings to avoid rounding.
_formulas_check_delivery_order() {
    local repo="$1" current="$2" requested="$3" release="$4" order previous status
    [[ "$current" != "$requested" ]] || return 0
    order=$(jq -nr --arg current "${current#v}" --arg requested "${requested#v}" '
        def numeric: [length, .];
        def precedence:
            [capture("\\A(?<core>(?:0|[1-9][0-9]*)(?:\\.(?:0|[1-9][0-9]*)){2})(?:-(?<pre>[0-9A-Za-z-]+(?:\\.[0-9A-Za-z-]+)*))?(?:\\+[0-9A-Za-z-]+(?:\\.[0-9A-Za-z-]+)*)?\\z")] | first |
            if . == null then null else
                (.pre // "" | split(".")) as $pre |
                if any($pre[]; test("^0[0-9]+$")) then null else
                    [(.core | split(".") | map(numeric)), (.pre == null),
                     ($pre | map(if test("^[0-9]+$") then [0, numeric] else [1, .] end))]
                end
            end;
        ($current | precedence) as $old | ($requested | precedence) as $new |
        if $old == null or $new == null or $new == $old then "publication-time"
        elif $new > $old then "forward" else "older" end') || {
        _formulas_parse_failure "$?"; return $?;
    }
    case "$order" in
        forward) return 0 ;;
        older)
            printf 'Package already selects %s, which is newer than requested release %s' "$current" "$requested"
            return 7 ;;
        publication-time) ;;
        *) return 4 ;;
    esac
    # Build metadata has no SemVer precedence. Support it and non-SemVer tags
    # by consulting publication times for the exact pair of public releases.
    previous=$(gh_api "repos/$repo/releases/tags/$current" --no-cache) || {
        status=$?; _formulas_failure_status "$status" 8; return $?;
    }
    jq -es --arg current "$current" --arg requested "$requested" --slurpfile prior /dev/fd/3 '
        def published($tag): select(.tag_name == $tag and .draft == false) | .published_at |
            select(type == "string") | fromdateiso8601;
        select(length == 1 and ($prior | length == 1)) |
        ($prior[0] | published($current)) < (.[0] | published($requested))
    ' 3<<< "$previous" <<< "$release" >/dev/null || {
        status=$?
        if ((status == 124 || status == 125 || status >= 129)); then return "$status"; fi
        printf 'Cannot establish that release %s was published after the selected package tag %s' "$requested" "$current"
        return 7
    }
}

# Convert each existing download URL into an exact new asset name. Version
# substitution is literal and does not rescan newly inserted version text.
# Versionless compatibility names and all architecture/triple spellings remain
# intact. No first-match platform regex and no guessed checksum-sidecar name.
_formulas_plan_assets() {
    local repo="$1" tag="$2" release_id="$3" scan="$4" work="$5" finalized_assets="${6:-}"
    local bound_release="${7:-}" order_message
    local -A checked_tags=()
    local prefix="https://github.com/$repo/releases/download/"
    local url base rest old_tag old_name name fragment asset id size hash digest old_version new_tag
    local cached receipt actual_size after plan_json status selected_hash
    jq -es 'length == 1 and (.[0] | type == "object" and
        (.version == null or (.version | type) == "string") and
        (.urls | type == "array" and all(.[]; type == "string" and
            (explode | all(.[]; . >= 32 and . != 127)))))' \
        "$scan" >/dev/null || return 4
    old_version=$(jq -r '.version // ""' "$scan") || return 4
    # Read the complete selection before admitting its first URL. Process
    # substitution would discard a producer failure after a valid prefix.
    jq -r '.urls[]' "$scan" > "$work/recipe-urls" || {
        status=$?; ((status < 129)) || return "$status"; return 4
    }
    while IFS= read -r url; do
        [[ -n "$url" ]] || continue
        [[ "${url,,}" == "${prefix,,}"* ]] || continue
        base="${url%%#*}" fragment=""
        if [[ "$base" != "$url" ]]; then
            fragment="#${url#*#}"
            [[ "$fragment" =~ ^\#/[A-Za-z0-9._+-]+$ ]] || return 4
        fi
        rest="${base:${#prefix}}"
        old_tag="${rest%%/*}" old_name="${rest#*/}"
        old_tag="${old_tag//%2B/+}" old_tag="${old_tag//%2b/+}"
        old_name="${old_name//%2B/+}" old_name="${old_name//%2b/+}"
        if [[ "$rest" != */* || ! "$old_tag" =~ ^v?[0-9][A-Za-z0-9._+-]*$ ||
              ! "$old_name" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]]; then
            log_error "Unsupported release URL in recipe: $url"
            return 4
        fi
        if [[ -n "$old_version" && "${old_version#v}" != "${old_tag#v}" ]]; then
            log_error "Recipe version and release URL disagree: $url"
            return 4
        fi
        if [[ -n "$bound_release" && -z "${checked_tags[$old_tag]:-}" ]]; then
            order_message=$(_formulas_check_delivery_order "$repo" "$old_tag" "$tag" "$bound_release") || {
                status=$?
                printf '%s\n' "${order_message:-Cannot determine delivery order for $old_tag and $tag}" > "$work/order-error"
                return "$status"
            }
            checked_tags[$old_tag]=1
        fi
        if jq -e --arg url "$url" 'has($url)' "$work/plan.json" >/dev/null; then
            continue
        fi
        new_tag="$tag"
        [[ "$old_tag" != v* ]] && new_tag="${tag#v}"
        name=$(jq -nr --arg name "$old_name" --arg oldtag "$old_tag" \
            --arg oldver "${old_tag#v}" --arg newtag "$new_tag" --arg ver "${tag#v}" \
            'def escaped: gsub("[.]"; "\\.") | gsub("[+]"; "\\+");
             ("(?<prefix>^|[-_.])(?<value>" + ($oldtag | escaped) + "|" +
                 ($oldver | escaped) + ")(?=$|[-_.])") as $pattern |
             $name | gsub($pattern; .prefix +
                 (if .value == $oldtag then $newtag else $ver end))') || return 4
        status=0
        asset=$(_gh_find_release_asset "$repo" "$release_id" "$name") || status=$?
        if ((status != 0)); then
            log_error "No unambiguous release asset for recipe: $name"
            _formulas_failure_status "$status" 7; return $?
        fi
        jq -es --arg name "$name" 'length == 1 and (.[0] |
            .name == $name and .state == "uploaded" and
            (.id | type == "number" and floor == . and . > 0 and . <= 9007199254740991) and
            (.size | type == "number" and floor == . and . > 0 and . <= 9007199254740991))' \
            <<< "$asset" >/dev/null || return 7
        id=$(jq -r '.id' <<< "$asset") size=$(jq -r '.size' <<< "$asset")
        selected_hash=""
        if [[ -n "$finalized_assets" ]]; then
            selected_hash=$(jq -er --arg name "$name" --argjson id "$id" --argjson size "$size" '
                .[$name] | select(.id==$id and .size==$size) | .sha256' "$finalized_assets") || {
                log_error "Asset differs from finalized payload selection: $name"; return 7;
            }
        fi
        receipt="$work/asset-$id.json" cached="$work/asset-$id"
        if [[ ! -f "$receipt" ]]; then
            local download_status=0
            gh_download_release_asset "$repo" "$id" "$cached" "$size" || download_status=$?
            ((download_status != 63)) || return 7
            ((download_status == 0)) || { _formulas_failure_status "$download_status" 8; return $?; }
            [[ -f "$cached" && ! -L "$cached" ]] || return 7
            hash=$(_gh_asset_sha256 "$cached") || return 3
            actual_size=$(wc -c < "$cached") || return 4
            actual_size="${actual_size//[[:space:]]/}"
            digest=$(jq -r '.digest // ""' <<< "$asset") || return 7
            if [[ "$actual_size" != "$size" || ! "$hash" =~ ^[0-9a-f]{64}$ ||
                  ( -n "$digest" && "$digest" != "sha256:$hash" ) ]]; then
                log_error "Downloaded release asset does not match its receipt: $name"
                return 7
            fi
            jq -nc --argjson asset "$asset" --arg hash "$hash" \
                '{asset: $asset, sha256: $hash}' > "$receipt" || return 4
        fi
        hash=$(jq -r '.sha256' "$receipt") || return 4
        if [[ -n "$selected_hash" && "$hash" != "$selected_hash" ]]; then
            log_error "Downloaded bytes differ from finalized payload SHA-256: $name"; return 7
        fi
        # An ID reused in another recipe must carry the same metadata, too.
        jq -e --argjson asset "$asset" '
            (.asset | {id,name,state,size,digest,created_at,updated_at}) ==
            ($asset | {id,name,state,size,digest,created_at,updated_at})' "$receipt" >/dev/null || return 7
        status=0
        after=$(gh_api "repos/$repo/releases/assets/$id" --no-cache) || status=$?
        ((status == 0)) || { _formulas_failure_status "$status" 8; return $?; }
        jq -es --argjson asset "$asset" 'length == 1 and
            (.[0] | {id,name,state,size,digest,created_at,updated_at}) ==
            ($asset | {id,name,state,size,digest,created_at,updated_at})' <<< "$after" >/dev/null || return 7
        plan_json=$(jq -c --arg old "$url" \
            --arg url "$prefix$tag/$name$fragment" --arg hash "$hash" \
            --argjson asset "$asset" \
            '.[$old] = {url: $url, sha256: $hash, asset: $asset}' "$work/plan.json") || return 4
        printf '%s\n' "$plan_json" > "$work/plan.json" || return 4
    done < "$work/recipe-urls"
}

# Recheck both tag binding and immutable asset identities before publication.
_formulas_revalidate() {
    local repo="$1" tag="$2" release_id="$3" sha="$4" plan="$5"
    local release current item id fresh status=0
    jq -es 'length == 1 and (.[0] | type == "object" and length > 0)' \
        "$plan" >/dev/null || return 7
    current=$(gh_resolve_tag_sha "$repo" "$tag") || status=$?
    ((status == 0)) || { _formulas_failure_status "$status" 8; return $?; }
    [[ "$current" == "$sha" ]] || { log_error "Release tag moved during formula update"; return 7; }
    release=$(gh_api "repos/$repo/releases/$release_id" --no-cache) || status=$?
    ((status == 0)) || { _formulas_failure_status "$status" 8; return $?; }
    jq -es --arg tag "$tag" --argjson id "$release_id" 'length == 1 and
        (.[0] | .id == $id and .tag_name == $tag and .draft == false)' \
        <<< "$release" >/dev/null || return 7
    jq -c '[.[] | .asset] | unique_by(.id)[]' "$plan" > "$plan.assets" || {
        status=$?; ((status < 129)) || return "$status"; return 7
    }
    [[ -s "$plan.assets" ]] || return 7
    while IFS= read -r item; do
        id=$(jq -r '.id' <<< "$item") || return 7
        fresh=$(_gh_find_release_asset "$repo" "$release_id" "$(jq -r '.name' <<< "$item")") || status=$?
        ((status == 0)) || { _formulas_failure_status "$status" 7; return $?; }
        jq -es --argjson before "$item" 'length == 1 and
            (.[0] | {id,name,state,size,digest,created_at,updated_at}) ==
            ($before | {id,name,state,size,digest,created_at,updated_at})' \
            <<< "$fresh" >/dev/null || return 7
    done < "$plan.assets"
}

# Resolve opt-in delivery before a long build or publication. Pass every
# selected value back to the existing command explicitly, so later config
# edits cannot change the package, manager set, or destination repositories.
_formulas_delivery_plan() {
    local tool="$1" managers="${2:-}" package="${3:-}" kind="${4:-}" tap="${5:-}" bucket="${6:-}"
    local global_formulas=null tool_formulas=null plan dependency homebrew_selected parse_status
    local global_file="${DSR_CONFIG_FILE:-${DSR_CONFIG_DIR:-$HOME/.config/dsr}/config.yaml}"
    local tool_file="${ACT_REPOS_DIR:-${DSR_CONFIG_DIR:-$HOME/.config/dsr}/repos.d}/$tool.yaml"
    for dependency in jq git base64; do
        command -v "$dependency" >/dev/null || { log_error "Missing formula delivery dependency: $dependency"; return 3; }
    done
    # A fully specified retry carries its original routing decision.
    if [[ -f "$global_file" && ( -z "$managers" || -z "$tap" || -z "$bucket" ) ]]; then
        command -v yq >/dev/null || { log_error "Reading formula configuration requires yq"; return 3; }
        global_formulas=$(yq -o=json -I=0 '.formulas' "$global_file") || { _formulas_parse_failure "$?"; return $?; }
    fi
    if [[ -f "$tool_file" && ( -z "$managers" || -z "$package" || -z "$kind" ) ]]; then
        command -v yq >/dev/null || { log_error "Reading formula configuration requires yq"; return 3; }
        tool_formulas=$(yq -o=json -I=0 '.formulas' "$tool_file") || { _formulas_parse_failure "$?"; return $?; }
    fi
    plan=$(jq -nc --arg tool "$tool" --argjson global "$global_formulas" --argjson recipe "$tool_formulas" \
        --arg managers "$managers" --arg package "$package" --arg kind "$kind" --arg tap "$tap" --arg bucket "$bucket" '
        def object: if . == null then {} elif type == "object" then . else error("formulas must be an object") end;
        def repo: type == "string" and test("\\A[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*\\z");
        ($global | object) as $global | ($recipe | object) as $recipe |
        (if $managers != "" then ($managers | split(","))
         elif $recipe | has("managers") then $recipe.managers
         elif $global | has("managers") then $global.managers
         else ["homebrew", "scoop"] end) as $selected_managers |
        {tool:$tool,
         managers:$selected_managers,
         package_name:(if $package != "" then $package elif $recipe | has("package_name") then $recipe.package_name else $tool end),
         homebrew_kind:(if $kind != "" then $kind elif $recipe | has("homebrew_kind") then $recipe.homebrew_kind else "formula" end),
         homebrew_tap:(if $tap != "" then $tap elif $global.homebrew_tap == null or $global.homebrew_tap == "" then "Dicklesworthstone/homebrew-tap" else $global.homebrew_tap end),
         scoop_bucket:(if $bucket != "" then $bucket elif $global.scoop_bucket == null or $global.scoop_bucket == "" then "Dicklesworthstone/scoop-bucket" else $global.scoop_bucket end)} |
        if (.managers | type == "array" and length > 0 and (unique | length) == length and
                all(.[]; . == "homebrew" or . == "scoop")) and
           (.package_name | type == "string" and test("\\A[A-Za-z0-9][A-Za-z0-9._-]*\\z")) and
           (.homebrew_kind | . == "formula" or . == "cask" or . == "both") and
           (.homebrew_tap | repo) and (.scoop_bucket | repo)
        then . else error("invalid formula delivery selection") end') || {
        parse_status=$?
        log_error "Invalid formulas configuration for $tool"
        _formulas_parse_failure "$parse_status"; return $?
    }
    homebrew_selected=$(jq -er '.managers | index("homebrew") != null | tostring' <<< "$plan") || { _formulas_parse_failure "$?"; return $?; }
    if [[ "$homebrew_selected" == true ]] && ! command -v ruby >/dev/null; then
        log_error "Ruby is required to safely parse Homebrew formulas"
        return 3
    fi
    printf '%s\n' "$plan"
}

# Publication and downstream delivery have independent outcomes. A failed
# push never makes the caller rebuild or republish a successful release. The
# bound standalone retry re-reads real remote Git history: accepted commits
# are unchanged, while an unfinished manager gets its remaining update.
_formulas_deliver_release() {
    local tool="$1" version="$2" repo="$3" release_id="$4" sha="$5" plan="$6"
    local receipt="${7:-}" receipt_pin="${8:-}" command="${9:-cmd_release_formulas}"
    local package kind tap bucket result="" code=0 status=failed recovery="" arg
    local selection="" selection_status=0 homebrew_selected scoop_selected overall="" receipt_status=0
    if [[ ! "$repo" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*$ ||
          ! "$sha" =~ ^[0-9a-f]{40}$ || "$sha" == 0000000000000000000000000000000000000000 ||
          ! "$release_id" =~ ^[1-9][0-9]{0,15}$ ]] || ((release_id > 9007199254740991)); then
        log_warn "Release is published; formula delivery requires its original repository, release ID and source commit"
        jq -nc --argjson plan "$plan" '{status:"failed",exit_code:4,plan:$plan,
            error:"Missing original publication identity; formula delivery was not attempted",result:null,recovery_command:null}'
        return $?
    fi
    # A producer can emit a complete-looking row before it dies. Capture one
    # checked selection, including both manager decisions, before any Git or
    # API operation. A parser error cannot become an implicit manager opt-out.
    selection=$(jq -ers --arg tool "$tool" '
        def repo: type == "string" and test("\\A[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*\\z");
        if length == 1 and (.[0] | .tool == $tool and
            (.package_name | type == "string" and test("\\A[A-Za-z0-9][A-Za-z0-9._-]*\\z")) and
            (.homebrew_kind | . == "formula" or . == "cask" or . == "both") and
            (.homebrew_tap | repo) and (.scoop_bucket | repo) and
            (.managers | type == "array" and length > 0 and (unique | length) == length and
                all(.[]; . == "homebrew" or . == "scoop")))
        then .[0] | [.package_name,.homebrew_kind,.homebrew_tap,.scoop_bucket,
            (.managers | index("homebrew") != null | tostring),
            (.managers | index("scoop") != null | tostring)] | @tsv
        else error("invalid frozen formula delivery selection") end' <<< "$plan") || selection_status=$?
    if ((selection_status == 0)); then
        IFS=$'\t' read -r package kind tap bucket homebrew_selected scoop_selected \
            <<< "$selection" || selection_status=$?
    fi
    if ((selection_status != 0)); then
        code=4
        if ((selection_status == 124 || selection_status == 125 || selection_status >= 129)); then
            code=5; status=interrupted
        fi
        log_warn "Release is published; formula delivery selection did not complete (exit $selection_status)"
        jq -nc --arg status "$status" --argjson code "$code" --argjson operation "$selection_status" \
            --argjson plan "$plan" '{status:$status,exit_code:$code,plan:$plan,recovery_command:null,
                result:{error:"Formula delivery selection did not complete; no package operation was attempted",
                    operation_exit_code:$operation}}'
        return $?
    fi
    local -a args=("$tool" "$version" --push --package-name "$package" --homebrew-kind "$kind"
        --homebrew-tap "$tap" --scoop-bucket "$bucket"
        --expected-repo "$repo" --expected-release-id "$release_id" --expected-sha "$sha")
    [[ "$homebrew_selected" == true ]] || args+=(--skip-homebrew)
    [[ "$scoop_selected" == true ]] || args+=(--skip-scoop)
    if [[ "$homebrew_selected" == true && "$scoop_selected" == true ]]; then args+=(--managers homebrew,scoop); fi
    if [[ -n "$receipt$receipt_pin" ]]; then
        [[ -n "$receipt" && "$receipt_pin" =~ ^[0-9a-f]{64}$ ]] || return 4
        args+=(--finalized-result "$receipt" --receipt-sha256 "$receipt_pin")
    fi
    recovery='dsr release formulas'
    for arg in "${args[@]}"; do printf -v arg '%q' "$arg"; recovery+=" $arg"; done
    result=$(DRY_RUN=false JSON_MODE=true "$command" "${args[@]}") || code=$?
    overall=$(jq -ers --arg receipt_pin "$receipt_pin" --argjson code "$code" --arg tool "$tool" --arg repo "$repo" \
        --arg tag "v${version#v}" --arg sha "$sha" --argjson id "$release_id" '
        select(length == 1 and (.[0] | .command == "release-formulas" and .exit_code == $code and
            (.details | type == "object") and
            (if $code == 0 then .status == "success" and .details.tool == $tool and
                .details.repo == $repo and .details.tag == $tag and .details.release_id == $id and
                .details.git_sha == $sha and .details.dry_run == false and
                ($receipt_pin=="" or .details.finalization_receipt_sha256==$receipt_pin)
             else .status == "error" or .status == "partial" end))) | .[0].status
    ' <<< "$result" 2>/dev/null) || receipt_status=$?
    if ((receipt_status != 0)); then
        if ((receipt_status == 124 || receipt_status == 125 || receipt_status >= 129)); then code=5; fi
        ((code != 0)) || code=4
        result=$(jq -nc --argjson operation "$receipt_status" \
            '{details:{error:"Formula delivery did not return a valid bound receipt",operation_exit_code:$operation}}') || return 4
    fi
    if ((code == 0)); then status=completed
    elif _gh_operation_interrupted "$code"; then status=interrupted
    elif [[ "$overall" == partial ]]; then status=partial; fi
    if ((code == 0)); then
        log_info "Package manager delivery completed for $tool v${version#v}"
    else
        log_warn "Release publication succeeded; package manager delivery is $status (exit $code)"
        log_info "Retry package manager delivery without rebuilding or republishing: $recovery"
    fi
    jq -nc --arg status "$status" --argjson code "$code" --argjson plan "$plan" \
        --arg recovery "$recovery" --arg repo "$repo" --arg tag "v${version#v}" \
        --argjson id "$release_id" --arg sha "$sha" --slurpfile result /dev/fd/3 '
        {status:$status,exit_code:$code,plan:$plan,
         release:{repo:$repo,tag:$tag,id:$id,git_sha:$sha},
         result:$result[0].details,recovery_command:$recovery}' 3<<< "$result"
}

cmd_release_formulas() (
    local tool_name="" version="" package_name="" homebrew_tap="" scoop_bucket=""
    local homebrew_kind="" finalized_result="" receipt_pin="" selection="" admitted="" pin_status=0
    local expected_repo="" expected_release_id="" expected_sha=""
    local skip_homebrew=false skip_scoop=false push_changes=false requested_managers=""
    local delivery_plan selection_row manager_csv
    local dry_run="${DRY_RUN:-false}" start_time
    start_time=$(date +%s)
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --tool|-t|--version|-V|--package-name|--homebrew-kind|--homebrew-tap|--scoop-bucket|--managers|--finalized-result|--receipt-sha256|--expected-repo|--expected-release-id|--expected-sha)
                if [[ $# -lt 2 || -z "$2" || "$2" == -* ]]; then
                    _formulas_error 4 "Missing value for $1"; return 4
                fi
                case "$1" in
                    --tool|-t) tool_name="$2" ;;
                    --version|-V) version="$2" ;;
                    --package-name) package_name="$2" ;;
                    --homebrew-kind) homebrew_kind="$2" ;;
                    --homebrew-tap) homebrew_tap="$2" ;;
                    --scoop-bucket) scoop_bucket="$2" ;;
                    --managers) requested_managers="$2" ;;
                    --finalized-result) finalized_result="$2" ;;
                    --receipt-sha256) receipt_pin="$2" ;;
                    --expected-repo) expected_repo="$2" ;;
                    --expected-release-id) expected_release_id="$2" ;;
                    --expected-sha) expected_sha="$2" ;;
                esac
                shift 2 ;;
            --skip-homebrew) skip_homebrew=true; shift ;;
            --skip-scoop) skip_scoop=true; shift ;;
            --push) push_changes=true; shift ;;
            --help|-h)
                cat <<'HELP'
dsr release formulas - Update Homebrew and Scoop manifests

USAGE:
    dsr release formulas <tool> <version> [options]
    dsr release formulas --finalized-result FILE --receipt-sha256 SHA256 [options]

OPTIONS:
    -t, --tool <name>          Configured tool
    -V, --version <tag>        Published release tag
    --package-name <name>      Recipe basename for both managers (e.g. ee)
    --homebrew-kind <kind>     Update formula (default), cask, or both in one tap commit
    --homebrew-tap <repo>      Override configured Homebrew repository
    --scoop-bucket <repo>      Override configured Scoop repository
    --managers <list>          Select homebrew, scoop, or both separated by a comma
    --skip-homebrew            Update Scoop only
    --skip-scoop               Update Homebrew only
    --push                     Push verified commits to the cloned branches
    --finalized-result FILE    Use payloads from a verified, published release finalization
    --receipt-sha256 SHA256    Independently selected digest of the exact result file
    --expected-repo <repo>      Bind a delivery retry to its original repository
    --expected-release-id <id>  Bind it to the original published release ID
    --expected-sha <sha>        Bind it to the original source commit

Global --dry-run validates recipes and downloads without commits or pushes.
Every configured download must resolve to its exact release asset; bytes,
size and available GitHub digests are verified. Homebrew requires Ruby for
non-evaluating syntax parsing. Scoop uses bucket/<name>.json when bucket/
exists, otherwise <name>.json at the repository root.
Manager selection defaults to the tool configuration, then the selected global
configuration, then both. An explicit manager list or skip switch overrides it.
The package name defaults to formulas.package_name in repos.d/<tool>.yaml,
then to the tool key. It selects only the recipe filenames. Release assets
must still belong to the tool's configured GitHub repository.
Set formulas.homebrew_kind in the tool recipe to persist the selection.
Local commits and evidence are retained under XDG state when not a dry run.
The three --expected-* options must be used together. Release/fallback
--update-formulas emits a retry command with this original publication binding.
Retries verify current remote recipes; already accepted updates stay unchanged.
A publication-bound delivery refuses to roll a newer package back. SemVer
precedence determines version order. For other tags or distinct builds of
equal precedence, the requested release must have a later publication time.
HELP
                return 0 ;;
            -*) _formulas_error 4 "Unknown option: $1"; return 4 ;;
            *)
                if [[ -z "$tool_name" ]]; then tool_name="$1"
                elif [[ -z "$version" ]]; then version="$1"
                else _formulas_error 4 "Unexpected argument: $1"; return 4; fi
                shift ;;
        esac
    done
    if [[ -n "$requested_managers" && ( "$skip_homebrew" == true || "$skip_scoop" == true ) ]]; then
        _formulas_error 4 "--managers conflicts with --skip-homebrew and --skip-scoop"; return 4
    fi
    if $skip_homebrew; then
        requested_managers=scoop
        homebrew_kind="${homebrew_kind:-formula}"
    elif $skip_scoop; then
        requested_managers=homebrew
    elif [[ -z "$requested_managers" && -n "$expected_repo" && -n "$expected_release_id" && -n "$expected_sha" &&
            -n "$package_name" && -n "$homebrew_kind" && -n "$homebrew_tap" && -n "$scoop_bucket" ]]; then
        # Older generated two-manager retries pinned every other selection.
        requested_managers=homebrew,scoop
    fi
    if [[ -n "$finalized_result$receipt_pin" ]]; then
        if [[ -z "$finalized_result" || ! "$receipt_pin" =~ ^[0-9a-f]{64}$ ]]; then
            _formulas_error 4 "Supply both a finalization result and its lowercase SHA-256"; return 4
        fi
        command -v python3 >/dev/null || { _formulas_error 3 "Python 3 is required to read a finalization result"; return 3; }
        selection=$(_formulas_finalization_selection "$finalized_result" "$receipt_pin") || pin_status=$?
        if ((pin_status != 0)); then
            _formulas_operation_error "$pin_status" "$pin_status" "Cannot verify the selected finalization result"; return $?
        fi
        admitted=$(jq -er '[.tool,.tag,.repo,(.release_id|tostring),.sha]|@tsv' <<< "$selection") || return 4
        local pinned_tool pinned_tag pinned_repo pinned_release pinned_sha
        IFS=$'\t' read -r pinned_tool pinned_tag pinned_repo pinned_release pinned_sha <<< "$admitted"
        if [[ ${tool_name:-$pinned_tool} != "$pinned_tool" || ( -n "$version" && ${version#v} != "${pinned_tag#v}" ) ||
              ${expected_repo:-$pinned_repo} != "$pinned_repo" || ${expected_release_id:-$pinned_release} != "$pinned_release" ||
              ${expected_sha:-$pinned_sha} != "$pinned_sha" ]]; then
            _formulas_error 7 "Requested release differs from the published finalization result"; return 7
        fi
        tool_name=$pinned_tool version=$pinned_tag expected_repo=$pinned_repo expected_release_id=$pinned_release expected_sha=$pinned_sha
    fi
    if [[ ! "$tool_name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ||
          ! "$version" =~ ^v?[0-9][A-Za-z0-9._+-]*$ ||
          ( -n "$package_name" && ! "$package_name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ) ]]; then
        _formulas_error 4 "A safe tool name, package name and release version are required"; return 4
    fi
    if $skip_homebrew && $skip_scoop; then
        _formulas_error 4 "Both package managers were disabled"; return 4
    fi
    if [[ -n "$expected_repo$expected_release_id$expected_sha" ]] && {
        [[ ! "$expected_repo" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*$ ||
           ! "$expected_sha" =~ ^[0-9a-f]{40}$ || "$expected_sha" == 0000000000000000000000000000000000000000 ||
           ! "$expected_release_id" =~ ^[1-9][0-9]{0,15}$ ]] || ((expected_release_id > 9007199254740991)); }; then
        _formulas_error 4 "Expected repository, release ID and full source SHA must be supplied together"; return 4
    fi
    local plan_status=0
    delivery_plan=$(_formulas_delivery_plan "$tool_name" "$requested_managers" "$package_name" \
        "$homebrew_kind" "$homebrew_tap" "$scoop_bucket") || plan_status=$?
    if ((plan_status != 0)); then
        _formulas_operation_error "$plan_status" "$plan_status" "Cannot resolve package delivery configuration"; return $?
    fi
    selection_row=$(jq -er '[.package_name,.homebrew_kind,.homebrew_tap,.scoop_bucket,(.managers|join(","))]|@tsv' \
        <<< "$delivery_plan") || {
        _formulas_parse_failure "$?"; plan_status=$?
        _formulas_operation_error "$plan_status" 4 "Cannot read selected package routing"; return $?
    }
    IFS=$'\t' read -r package_name homebrew_kind homebrew_tap scoop_bucket manager_csv <<< "$selection_row" || return 4
    case "$manager_csv" in
        scoop) skip_homebrew=true ;;
        homebrew) skip_scoop=true ;;
        homebrew,scoop|scoop,homebrew) ;;
        *) _formulas_error 4 "Invalid package manager selection"; return 4 ;;
    esac
    local authentication_status=0
    gh_require_auth || authentication_status=$?
    if ((authentication_status != 0)); then
        _formulas_error "$authentication_status" "GitHub authentication did not complete"
        return "$authentication_status"
    fi
    act_load_repo_config "$tool_name" >/dev/null || { _formulas_error 4 "Tool not found: $tool_name"; return 4; }
    local repo tag release release_id source_sha status=0
    repo=$(act_get_repo "$tool_name") || return 4
    [[ "$repo" == */* ]] || repo="Dicklesworthstone/$repo"
    if [[ -n "$expected_repo" && "$repo" != "$expected_repo" ]]; then
        _formulas_error 7 "Configured repository differs from the original publication"; return 7
    fi
    tag=$(git_ops_version_to_tag "$version") || return 4
    if [[ ! "$repo" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
        _formulas_error 4 "Invalid repository: $repo"; return 4
    fi
    release=$(gh_api "repos/$repo/releases/tags/$tag" --no-cache) || status=$?
    if ((status != 0)); then
        _formulas_operation_error "$status" 7 "Release observation did not complete: $repo $tag"; return $?
    fi
    if ! jq -es --arg tag "$tag" 'length == 1 and (.[0] |
        .tag_name == $tag and .draft == false and
        (.id | type == "number" and floor == . and . > 0 and . <= 9007199254740991))' \
        <<< "$release" >/dev/null; then
        _formulas_error 7 "Expected a published release with the exact requested tag"; return 7
    fi
    release_id=$(jq -r '.id' <<< "$release") || return 7
    if [[ -n "$expected_release_id" && "$release_id" != "$expected_release_id" ]]; then
        _formulas_error 7 "Published release ID differs from the original publication"; return 7
    fi
    source_sha=$(gh_resolve_tag_sha "$repo" "$tag") || status=$?
    if ((status != 0)); then
        _formulas_operation_error "$status" 7 'Cannot bind release tag'; return $?
    fi
    [[ "$source_sha" =~ ^[0-9a-f]{40}$ ]] || return 7
    if [[ -n "$expected_sha" && "$source_sha" != "$expected_sha" ]]; then
        _formulas_error 7 "Release tag differs from the original publication commit"; return 7
    fi

    umask 077
    local work state_root cleanup finalized_assets=""
    if [[ "$dry_run" == "true" ]]; then
        work=$(mktemp -d "${TMPDIR:-/tmp}/dsr-formulas.XXXXXXXX") || return 4
        printf -v cleanup 'rm -rf -- %q' "$work"
        # Freeze the safely quoted local path before the subshell EXIT trap runs.
        # shellcheck disable=SC2064
        trap "$cleanup" EXIT
    else
        state_root="${DSR_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/dsr}/formulas"
        mkdir -p "$state_root" || return 4
        work=$(mktemp -d "$state_root/${tool_name}-${tag}.XXXXXXXX") || return 4
        log_info "Formula workspace: $work"
    fi
    work=$(cd "$work" && pwd -P) || return 4
    trap 'exit 5' INT TERM HUP
    if [[ -n "$selection" ]]; then
        finalized_assets="$work/finalized-assets.json"
        _formulas_finalized_assets "$selection" "$work" || status=$?
        if ((status != 0)); then
            _formulas_operation_error "$status" "$status" "Cannot verify finalized release payload checksums" "$work"; return $?
        fi
    fi
    printf '{}\n' > "$work/plan.json" || return 4
    local -a managers=()
    $skip_homebrew || managers+=(homebrew)
    $skip_scoop || managers+=(scoop)
    local -A repositories=([homebrew]="$homebrew_tap" [scoop]="$scoop_bucket")
    local -a brew_paths=() selected_paths=()
    [[ "$homebrew_kind" == cask ]] || brew_paths+=("Formula/$package_name.rb")
    [[ "$homebrew_kind" == formula ]] || brew_paths+=("Casks/$package_name.rb")
    local -A rendered=()
    local manager recipe path kind slot recipe_kind scoop_path="bucket/$package_name.json"
    local checkout entry blob_sha bound_release='' order_error
    [[ -z "$expected_release_id" ]] || bound_release="$release"
    # Complete preflight for EVERY requested manager before making any commit.
    for manager in "${managers[@]}"; do
        if [[ "$dry_run" != true ]]; then
            _formulas_git clone --depth 1 --no-recurse-submodules --template= -- "https://github.com/${repositories[$manager]}.git" \
                "$work/$manager" >&2 || status=$?
            if ((status != 0)); then
                _formulas_operation_error "$status" 1 "Cannot clone $manager repository; no repositories were pushed" "$work"; return $?
            fi
            if [[ "$manager" == scoop && ! -e "$work/scoop/bucket" && ! -L "$work/scoop/bucket" ]]; then
                scoop_path="$package_name.json"
            fi
        fi
        selected_paths=("${brew_paths[@]}")
        if [[ "$manager" == scoop ]]; then
            selected_paths=("$scoop_path")
        else
            checkout=""
            [[ "$dry_run" == true ]] || checkout="$work/homebrew"
            _formulas_homebrew_inventory "$homebrew_tap" "$checkout" "$work/homebrew-tree.json" "$package_name.rb" || status=$?
            if ((status != 0)); then
                _formulas_operation_error "$status" 1 "Cannot read Homebrew tap tree" "$work"; return $?
            fi
            brew_paths=()
        fi
        for path in "${selected_paths[@]}"; do
            recipe_kind=formula slot="$work/$manager"
            if [[ "$path" == Casks/* ]]; then recipe_kind=cask; slot="$work/$manager.cask"; fi
            if [[ "$manager" == homebrew ]]; then
                entry=$(_formulas_homebrew_entry "$work/homebrew-tree.json" "${path%%/*}" "$package_name.rb" "$homebrew_tap") || {
                    _formulas_parse_failure "$?"; status=$?
                    _formulas_operation_error "$status" 4 "Cannot select one tracked regular recipe for $path in $homebrew_tap" "$work"; return $?;
                }
                IFS=$'\t' read -r path blob_sha <<< "$entry" || return 4
                brew_paths+=("$path")
            fi
            if [[ "$dry_run" == true ]]; then
                recipe="$slot.original"
                if [[ "$manager" == scoop ]]; then
                    scoop_path=$(_formulas_fetch_scoop "${repositories[$manager]}" "$package_name.json" "$recipe") || status=$?
                    path="$scoop_path"
                else
                    _formulas_fetch_blob "$homebrew_tap" "$blob_sha" "$recipe" || status=$?
                fi
            else
                recipe="$work/$manager/$path"
                if [[ ! -f "$recipe" || -L "$recipe" || "$(cd -P "${recipe%/*}" && pwd -P)" != "${recipe%/*}" ]]; then status=4; fi
            fi
            if ((status != 0)); then
                _formulas_operation_error "$status" 1 "Cannot load $manager recipe; no repositories were pushed" "$work"; return $?
            fi
            rendered[$path]="$slot.updated"
            "_formulas_$manager" scan "$recipe" "$work/plan.json" "${tag#v}" "$repo" "$recipe_kind" "$package_name" > "$slot.scan.json" || status=$?
            if ((status == 0)); then
                _formulas_plan_assets "$repo" "$tag" "$release_id" "$slot.scan.json" "$work" "$finalized_assets" "$bound_release" || status=$?
            fi
            if ((status == 0)); then
                "_formulas_$manager" apply "$recipe" "$work/plan.json" "${tag#v}" "$repo" "$recipe_kind" "$package_name" > "$slot.updated" || status=$?
            fi
            if ((status != 0)); then
                if [[ -s "$work/order-error" ]]; then
                    IFS= read -r order_error < "$work/order-error"
                    _formulas_operation_error "$status" "$status" "$path: $order_error" "$work"; return $?
                fi
                _formulas_operation_error "$status" 1 "Cannot verify/render $path; no repositories were pushed" "$work"; return $?
            fi
        done
    done
    _formulas_revalidate "$repo" "$tag" "$release_id" "$source_sha" "$work/plan.json" || status=$?
    if ((status != 0)); then
        _formulas_operation_error "$status" 7 "Release changed during preflight; no repositories were pushed" "$work"; return $?
    fi

    local results='{}' result branch commit changed any_pushed=false failures=0 successes=0
    local operation_status=0 terminal_status=0 push_attempted=false push_outcome
    for manager in "${managers[@]}"; do
        status=0 changed=false branch="" commit="" kind=planned
        operation_status=0 push_attempted=false push_outcome=not_attempted
        selected_paths=("${brew_paths[@]}")
        [[ "$manager" != scoop ]] || selected_paths=("$scoop_path")
        if [[ "$dry_run" != "true" ]]; then
            branch=$(_formulas_git -C "$work/$manager" symbolic-ref --short HEAD) || status=$?
            if [[ $status -eq 0 ]]; then
                for path in "${selected_paths[@]}"; do
                    recipe="$work/$manager/$path"
                    if ! cmp -s "$recipe" "${rendered[$path]}"; then
                        changed=true
                        cp "${rendered[$path]}" "$recipe" || { status=$?; break; }
                    fi
                done
                if $changed && ((status == 0)); then
                    _formulas_git -C "$work/$manager" add -- "${selected_paths[@]}" >&2 || status=$?
                    if [[ $status -eq 0 ]]; then
                        _formulas_git -C "$work/$manager" commit -m "Update $package_name to ${tag#v}" >&2 || status=$?
                    fi
                fi
                if [[ $status -eq 0 ]]; then
                    commit=$(_formulas_git -C "$work/$manager" rev-parse HEAD) || status=$?
                fi
            fi
            if [[ $status -ne 0 ]]; then kind=commit_failed
            elif ! $changed; then kind=unchanged
            elif ! $push_changes; then kind=committed
            else
                _formulas_revalidate "$repo" "$tag" "$release_id" "$source_sha" "$work/plan.json" || status=$?
                if ((status != 0)); then
                    kind=release_changed
                    operation_status="$status"
                    _formulas_failure_status "$status" 7; status=$?
                else
                    push_attempted=true
                    _formulas_git -C "$work/$manager" push origin "HEAD:refs/heads/$branch" >&2 || status=$?
                    if ((status == 0)); then
                        kind=pushed; any_pushed=true; push_outcome=confirmed
                    else
                        kind=push_failed; push_outcome=uncertain; operation_status="$status"
                        _formulas_failure_status "$status" 1; status=$?
                    fi
                fi
            fi
        fi
        if _gh_operation_interrupted "$status"; then
            terminal_status="$status" operation_status="$status" kind=interrupted status=5
        elif ((operation_status == 0)); then
            operation_status="$status"
        fi
        if [[ $status -eq 0 ]]; then successes=$((successes + 1)); else failures=$((failures + 1)); fi
        result=$(jq -nc --arg status "$kind" --arg repo "${repositories[$manager]}" \
            --arg branch "$branch" --arg commit "$commit" \
            --argjson code "$status" --argjson changed "$changed" --argjson operation "$operation_status" \
            --argjson attempted "$push_attempted" --arg outcome "$push_outcome" \
            --args '{status:$status,repo:$repo,path:$ARGS.positional[0],paths:$ARGS.positional,branch:$branch,commit:$commit,
              updated:($changed and $code == 0),pushed:($status == "pushed"),exit_code:$code,
              operation_exit_code:$operation,push_attempted:$attempted,push_outcome:$outcome,
              error:(if $code == 0 then null else $status end)}' "${selected_paths[@]}") || return 4
        results=$(jq -nc --argjson results "$results" --arg manager "$manager" \
            --argjson result "$result" '$results + {($manager):$result}') || return 4
        # A stopped write may already have committed remotely. Retain the
        # local commit and exact attempt, but do not observe/retry it or touch
        # another manager until a new explicit invocation reconciles it.
        ((terminal_status == 0)) || break
    done
    local exit_code=0 overall=success details duration workspace="$work"
    if [[ $failures -gt 0 ]]; then
        exit_code=1; overall=error
        [[ $successes -gt 0 ]] && overall=partial
    fi
    if ((terminal_status != 0)); then
        exit_code=5; overall=error
    fi
    [[ "$dry_run" == "true" ]] && workspace=""
    duration=$(($(date +%s) - start_time))
    details=$(jq -nc --arg tool "$tool_name" --arg package "$package_name" --arg version "${tag#v}" --arg tag "$tag" \
        --arg repo "$repo" --arg sha "$source_sha" --argjson release_id "$release_id" --arg receipt "$receipt_pin" \
        --arg work_dir "$workspace" --argjson results "$results" --slurpfile plan "$work/plan.json" \
        --argjson pushed "$any_pushed" --argjson dry_run "$dry_run" --argjson duration "$duration" \
        --argjson stopped "$terminal_status" --argjson skip_brew "$skip_homebrew" --argjson skip_scoop "$skip_scoop" \
        '{tool:$tool,package_name:$package,version:$version,tag:$tag,repo:$repo,release_id:$release_id,git_sha:$sha,
          work_dir:(if $work_dir == "" then null else $work_dir end),
          operation_exit_code:$stopped,
          homebrew:(($results.homebrew // {status:(if $stopped!=0 and ($skip_brew|not) then "not_attempted" else "skipped" end),updated:false,pushed:false,error:null}) |
            . + {tap: (.repo // null)}),
          scoop:(($results.scoop // {status:(if $stopped!=0 and ($skip_scoop|not) then "not_attempted" else "skipped" end),updated:false,pushed:false,error:null}) |
            . + {bucket: (.repo // null)}),
          assets:$plan[0],pushed:$pushed,dry_run:$dry_run,duration_seconds:$duration} |
          if $receipt=="" then . else .+{finalization_receipt_sha256:$receipt} end') || return 4
    printf '%s\n' "$details" > "$work/result.json" || return 4
    if [[ "${JSON_MODE:-false}" == "true" ]]; then
        json_envelope "release-formulas" "$overall" "$exit_code" "$details"
    else
        log_info "Formula update: $overall ($tag)"
        for manager in "${managers[@]}"; do
            log_info "$manager: $(jq -r --arg manager "$manager" '.[$manager].status' <<< "$results")"
        done
        [[ -z "$workspace" ]] || log_info "Commits and verification evidence retained: $workspace"
    fi
    return "$exit_code"
)

if [[ "${_DSR_CLI_PRIVATE_FUNCTIONS:-}" != true ]]; then  # private inside the dsr CLI (see dsr)
export -f cmd_release_formulas
fi

# This release-command module is loaded after dsr defines its handlers and
# before main dispatches them. Preserve the authoritative metadata/strict
# repair implementation, but never forward checksum options to its old sampler.
_RELEASE_COMMAND_MODULE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)

_release_verify_dispatch() {
    local option complete=false
    for option in "$@"; do
        case "$option" in
            --verify-checksums|--checksums|-c|--checksum-*|--help|-h) complete=true ;;
        esac
    done
    if ! $complete; then
        _release_verify_metadata_command "$@"
        return $?
    fi
    # Missing new code is a dependency failure, never permission to fall back
    # to spot-checking. The child metadata invocations contain no checksum flag.
    if [[ ! -f "$_RELEASE_COMMAND_MODULE_DIR/release_verify.sh" ]] ||
       ! source "$_RELEASE_COMMAND_MODULE_DIR/release_verify.sh"; then
        log_error 'Complete release checksum verifier is unavailable'
        if ${JSON_MODE:-false}; then
            json_envelope release-verify error 3 \
                '{"error":"Complete checksum verifier is unavailable","checksums":{"requested":true,"verified":[],"verified_count":0}}'
        fi
        return 3
    fi
    release_verify_cli "$@"
}

_release_verify_register() {
    local original dispatch
    original=$(declare -f cmd_release_verify) || return 0
    dispatch=$(declare -f _release_verify_dispatch) || return 3
    dispatch="cmd_release_verify${dispatch#_release_verify_dispatch}"
    if [[ "$original" != "$dispatch" ]]; then
        # Both definitions come from the trusted, already-parsed DSR source.
        # Only the function name changes; no argument/config/release data is
        # evaluated. Comparing complete definitions makes re-sourcing idempotent.
        eval "_release_verify_metadata_command${original#cmd_release_verify}" || return 3
    fi
    eval "$dispatch"
}
_release_verify_register
