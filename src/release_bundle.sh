#!/usr/bin/env bash
# Assemble independently completed builds into one manifest-bound release.
# The operator pins the complete target matrix and every input manifest before
# collection. Imported shards are immutable checkpoints, not success markers.
_RELEASE_BUNDLE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=src/platforms.sh
source "$_RELEASE_BUNDLE_DIR/platforms.sh" || { return 3 2>/dev/null || exit 3; }
if ! declare -F dsr_lock_fd >/dev/null; then
    # shellcheck source=src/guardrails.sh
    source "$_RELEASE_BUNDLE_DIR/guardrails.sh" || { return 3 2>/dev/null || exit 3; }
fi

_rb_log() { printf '[release-bundle] %s\n' "$*" >&2; }
_rb_require() {
    local tool
    for tool in jq python3 find cp mv mktemp; do
        command -v "$tool" >/dev/null || { _rb_log "Missing dependency: $tool"; return 3; }
    done
    dsr_lock_available || return $?
    if ! declare -F _slsa_manifest_statement >/dev/null; then
        # shellcheck source=src/slsa.sh
        source "$_RELEASE_BUNDLE_DIR/slsa.sh" || return 3
    fi
}

# Paths are local operator selections, never read out of a build manifest.
# Sorting makes argument/target order irrelevant to recovery identity.
_rb_plan() {
    jq -csSe --arg platform_pattern "$(dsr_platform_pattern)" '
        def text: type=="string" and length>0 and (test("[\u0000-\u001f\u007f]")|not);
        def name: text and test("^[A-Za-z0-9][A-Za-z0-9._+-]*$") and (contains("..")|not);
        def hash: type=="string" and test("^[0-9a-f]{64}$");
        def path: text and startswith("/") and (contains("\\")|not);
        def target: text and test($platform_pattern);
        def targets: type=="array" and length>0 and all(.[];target) and (unique|length)==length;
        def triple: text and length<=128 and test("^[A-Za-z0-9][A-Za-z0-9._+-]*$") and (contains("..")|not);
        def variant: type=="object" and keys==["target","target_triple"] and
            (.target|target) and (.target_triple|triple);
        def variants: type=="array" and length>0 and length<=256 and
            all(.[];variant) and (unique|length)==length;
        def assets: type=="array" and length>0 and length<=256 and all(.[];
            type=="object" and (del(.target_triple)|keys)==["archive_format","name","target"] and
            (.name|name and length<=128) and
            (if .target=="additional" then (has("target_triple")|not) else (.target|target) end) and
            (if has("target_triple") then (.target_triple|triple) else true end) and
            (.archive_format|.=="tar.gz" or .=="tar.xz" or .=="zip" or .=="binary" or .=="none")) and
            (map(.name|ascii_downcase)|unique|length)==length;
        def named: any(.builds[]; has("asset_names"));
        def ownership:
            .required_assets as $assets |
            ($assets|assets) and
            all(.builds[]; . as $job |
                (.asset_names|type=="array" and length>0 and all(.[];name)) and
                ([$assets[] | select(.name as $n | $job.asset_names | index($n)!=null) |
                  select(.target!="additional") | .target] | unique)==($job.targets|sort) and
                all($assets[] | select(has("target_triple") and (.name as $n | $job.asset_names | index($n)!=null));
                    {target,target_triple} as $v | ($job.variants==null or any($job.variants[]; .==$v)))) and
            ([.builds[].asset_names[]]|sort)==($assets|map(.name)|sort);
        if length==1 then .[0] else error("expected one build-set plan") end |
        if type=="object" and
            (del(.required_assets,.required_variants)|keys)==["builds","repo","required_targets","schema_version","source_sha","tag","tool"] and
            .schema_version==1 and (.tool|name) and
            (.repo|text and test("^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9][A-Za-z0-9_.-]*$") and (contains("..")|not)) and
            (.tag|text and test("^v[0-9]+\\.[0-9]+\\.[0-9]+([+-][A-Za-z0-9.+-]+)?$")) and
            (.source_sha|type=="string" and test("^[0-9a-f]{40}$") and .!=("0"*40)) and
            (.required_targets|targets) and
            (if has("required_assets") then (.required_assets|assets) and
                ([.required_assets[]|select(.target!="additional")|.target]|unique|sort)==(.required_targets|sort) else true end) and
            (.builds|type=="array" and length>0 and length<=100 and all(.[];
                type=="object" and (del(.asset_names,.variants,.executable_assets)|keys)==["artifacts_dir","id","manifest","manifest_sha256","targets"] and
                (if has("executable_assets") then (.executable_assets|type=="array" and
                    all(.[];name) and (map(ascii_downcase)|unique|length)==length) else true end) and
                (.id|name) and (.manifest|path) and (.artifacts_dir|path) and
                (.manifest_sha256|hash) and (.targets|targets))) and
            ((.builds|map(.id|ascii_downcase)|unique|length)==(.builds|length)) and
            (if named then ownership else true end) and
            (if has("required_variants") then
                (.required_variants|variants) and
                ([.required_variants[].target]|unique|sort)==(.required_targets|sort) and
                all(.builds[]; (.variants|variants) and
                    ([.variants[].target]|unique|sort)==(.targets|sort)) and
                ((if named then [.builds[].variants[]]|unique else [.builds[].variants[]] end)|sort_by(.target,.target_triple))==
                    (.required_variants|sort_by(.target,.target_triple)) and
                (.required_variants as $variants |
                    all(.required_assets[]? | select(has("target_triple"));
                        {target,target_triple} as $identity | any($variants[]; .==$identity)))
             else
                all(.builds[]; has("variants")|not) and
                ((if named then [.builds[].targets[]]|unique else [.builds[].targets[]]|sort end)==(.required_targets|sort))
             end)
        then .required_targets|=sort | .builds|= (map(.targets|=sort | if has("executable_assets") then .executable_assets|=sort else . end)|sort_by(.id)) |
            (if named then .builds|=map(.asset_names|=sort) else . end) |
            (if has("required_variants") then
                .required_variants|=sort_by(.target,.target_triple) |
                .builds|=map(.variants|=sort_by(.target,.target_triple))
             else . end) |
            if has("required_assets") then .required_assets|=sort_by(.name) else . end
        else error("invalid or incomplete build-set plan") end
    ' "$1" || return 4
}

# Existing components cannot redirect checkpoint/publication paths. Canonical
# directory resolution is not enough: it would silently accept a symlink.
_rb_path() {
    local path="$1" component current='/' rest
    [[ "$path" == /* && "$path" != *[[:cntrl:]]* && "$path" != *\\* ]] || return 4
    rest=${path#/}
    while [[ -n "$rest" ]]; do
        component=${rest%%/*}
        [[ -n "$component" && "$component" != . && "$component" != .. ]] || return 4
        current="${current%/}/$component"
        [[ ! -L "$current" ]] || return 4
        [[ "$rest" == */* ]] || break
        [[ ! -e "$current" || -d "$current" ]] || return 4
        rest=${rest#*/}
    done
}

_rb_exact_payloads() {
    local root="$1" manifest="$2" listing="$3" file name
    [[ -d "$root" && ! -L "$root" ]] || return 7
    find "$root" -mindepth 1 -maxdepth 1 -print0 > "$listing.paths" || return 1
    : > "$listing" || return 1
    while IFS= read -r -d '' file; do
        name=${file##*/}
        _slsa_name "$name" && [[ -f "$file" && ! -L "$file" ]] || return 7
        printf '%s\n' "$name" >> "$listing" || return 1
    done < "$listing.paths"
    jq -en --slurpfile manifest "$manifest" --rawfile names "$listing" \
        '($names|split("\n")|map(select(length>0))|sort)==($manifest[0].artifacts|map(.name)|sort)' \
        >/dev/null || { _rb_log 'Retained payload namespace changed'; return 7; }
}

_rb_shard_manifest() {
    local manifest="$1" entry="$2" plan="$3" proof="$4" repo
    [[ "$(_slsa_sha256 "$manifest")" == "$(jq -r .manifest_sha256 <<< "$entry")" ]] || {
        _rb_log 'Input manifest does not match the selected SHA-256'; return 7;
    }
    repo=$(jq -r .repo "$plan") || return 1
    _slsa_manifest_statement "$manifest" "$repo" dsr:release-bundle > "$proof" || return $?
    jq -e --slurpfile plan "$plan" --slurpfile entries /dev/fd/3 '
        $entries[0] as $input | . as $m | $plan[0] as $p |
        def matches_asset($required; $actual):
            ($required|{name,target,archive_format})==($actual|{name,target,archive_format}) and
            (if $required|has("target_triple") then $required.target_triple==$actual.target_triple else true end);
        def compiled_environment:
            .method=="native" or
            (.method=="pinned-cargo-xwin" and
             ((.target=="windows/amd64" and .target_triple=="x86_64-pc-windows-msvc") or
              (.target=="windows/arm64" and .target_triple=="aarch64-pc-windows-msvc")) and
             .toolchain.target==.target_triple and .toolchain.inputs.target==.target_triple);
        .tool==$p.tool and ("v"+(.version|ltrimstr("v")))==$p.tag and .source.git_sha==$p.source_sha and
        (.source.repository==null or .source.repository==$p.repo or .source.repository==("https://github.com/"+$p.repo)) and
        (if has("build_purpose") then .build_purpose=="release" else true end) and
        (if has("publishable") then .publishable==true else true end) and
        ([.artifacts[]|select(.target!="additional")|.target]|unique|sort)==$input.targets and
        (if has("requested_targets") then (.requested_targets|sort)==$input.targets else true end) and
        # Explicit variant plans partition compiler identities, not platform
        # labels. Every shard must carry its real native environment rows;
        # artifact names and success counts cannot invent missing receipts.
        (if $p|has("required_variants") then
            ([.artifacts[]|select(.target!="additional")|{target,target_triple}]|unique|sort_by(.target,.target_triple))==$input.variants and
            (.build_environments|type=="array" and all(.[];compiled_environment)) and
            ([.build_environments[]|{target,target_triple}]|sort_by(.target,.target_triple))==$input.variants and
            .summary.total==($input.variants|length)
         else true end) and
        (if $p|has("required_assets") then
            if $input|has("asset_names") then
                (.artifacts|map(.name)|sort)==$input.asset_names and
                all(.artifacts[]; . as $a | any($p.required_assets[]; matches_asset(.; $a)))
            elif $p|has("required_variants") then
                # Same-platform shards own disjoint variants. Their combined
                # exact asset contract is enforced again before publication.
                # A typed public name belongs to its selected compiler, never
                # another shard with the same scheduling platform.
                all(.artifacts[]; . as $asset |
                    any($p.required_assets[]; matches_asset(.; $asset))) and
                all($p.required_assets[] | select(has("target_triple")) |
                    select({target,target_triple} as $identity | any($input.variants[]; .==$identity));
                    . as $required | any($m.artifacts[]; matches_asset($required; .)))
            else
                # Shared ownership is already pinned by the input manifest
                # hashes. Require the exact platform assets for this shard,
                # then the complete shared set once in the aggregate. Never
                # require every shard to repeat a shared file or silently
                # choose between colliding owners, even for identical bytes.
                (.artifacts|map(select(.target!="additional")|{name,target,archive_format})|sort_by(.name))==
                ([$p.required_assets[]|select(.target as $t|$input.targets|index($t)!=null)|
                    {name,target,archive_format}]|sort_by(.name)) and
                all(.artifacts[]; . as $asset |
                    any($p.required_assets[]; matches_asset(.; $asset)))
            end
         else true end) and
        all(.artifacts[];
            (if has("build_purpose") then .build_purpose=="release" else true end) and
            (if has("publishable") then .publishable==true else true end))
    ' 3<<< "$entry" "$manifest" >/dev/null || { _rb_log 'Shard source, purpose, targets, or required assets differ from the build set'; return 7; }
}

# Observe execute permission bits on the manifest-selected regular files. A
# build set with an explicit list binds both executable and nonexecutable assets.
_rb_executable_assets() {
    python3 -I - "$1" "$2" <<'PYMODE'
import json
from pathlib import Path
import stat
import sys

root = Path(sys.argv[1])
with open(sys.argv[2], encoding="utf-8") as manifest:
    assets = json.load(manifest)["artifacts"]
names = []
for asset in assets:
    name = asset["name"]
    if name in (".", "..") or "/" in name or "\\" in name:
        sys.exit("invalid release asset name")
    mode = (root / name).lstat().st_mode
    if not stat.S_ISREG(mode):
        sys.exit("expected a regular release asset: " + name)
    if mode & 0o111:
        names.append(name)
print(json.dumps(sorted(names), separators=(",", ":")))
PYMODE
}

_rb_check_executable_assets() {
    local expected observed
    expected=$(jq -c '.executable_assets // null' <<< "$3") || return 1
    [[ "$expected" != null ]] || return 0
    observed=$(_rb_executable_assets "$1" "$2") || return 7
    [[ "$observed" == "$expected" ]] || { _rb_log 'Release payload execute bits differ from the selected plan'; return 7; }
}

_rb_verify_shard() {
    local dir="$1" entry="$2" plan="$3" work="$4"
    _rb_path "$dir" && [[ -d "$dir" ]] || return 7
    _rb_shard_manifest "$dir/build-manifest.json" "$entry" "$plan" "$work/proof.json" || return $?
    _rb_exact_payloads "$dir/artifacts" "$dir/build-manifest.json" "$work/names" || return $?
    _slsa_release_assets "$work/proof.json" "$dir/artifacts" || return 7
    _rb_check_executable_assets "$dir/artifacts" "$dir/build-manifest.json" "$entry"
}

# DSR writes its final manifest before flipping the output receipt. A pinned
# manifest can therefore look complete during an interrupted publication.
# Inspect both producer locations since a build set can select them separately.
# Marker-free CI exports and already copied shards have no producer dependency.
_rb_source_publication() {
    local manifest="$1" root="$2" copied="$3" directory="${1%/*}"
    if [[ ! -e "$root/.dsr-build-purpose.json" && ! -L "$root/.dsr-build-purpose.json" &&
          ! -e "$directory/.dsr-build-purpose.json" && ! -L "$directory/.dsr-build-purpose.json" ]]; then
        return 0
    fi
    python3 -I - "$manifest" "$root" "$copied" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys

def unique(items):
    result = dict(items)
    if len(result) != len(items):
        raise ValueError("duplicate JSON member")
    return result

def identity(info):
    return info.st_dev, info.st_ino, info.st_nlink, info.st_size, info.st_mtime_ns, info.st_ctime_ns

manifest, root, staged = map(Path, sys.argv[1:])
try:
    raw = staged.read_bytes()
    selected = json.loads(raw, object_pairs_hook=unique)
    pin = hashlib.sha256(raw).hexdigest()
    found = False
    for directory in dict.fromkeys([manifest.parent, root]):
        path = directory / ".dsr-build-purpose.json"
        try:
            info = path.lstat()
        except FileNotFoundError:
            continue
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_size > 1048576:
            raise ValueError("invalid producer receipt file")
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
            data = stream.read(1048577)
            if (len(data) != info.st_size or identity(info) != identity(os.fstat(stream.fileno())) or
                    identity(info) != identity(path.lstat())):
                raise ValueError("producer receipt changed while reading")
        marker = json.loads(data, object_pairs_hook=unique)
        if not (type(marker["publication_schema"]) is int and marker["publication_schema"] == 1 and
                marker["publication_status"] == "completed" and marker["build_purpose"] == "release" and
                marker["publishable"] is True and marker["run_id"] == selected["run_id"] and
                re.fullmatch(r"[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}", marker["run_id"]) and
                marker["git_sha"] == selected["source"]["git_sha"] and marker["manifest_sha256"] == pin and
                directory == manifest.parent and marker["manifest_name"] == manifest.name):
            raise ValueError("producer receipt does not seal the selected release manifest")
        found = True
        print(identity(info), hashlib.sha256(data).hexdigest())
    if not found:
        raise ValueError("producer receipt disappeared")
except (OSError, ValueError, KeyError, TypeError) as error:
    sys.exit("[release-bundle] Invalid build publication: " + str(error))
PY
}

# No hardlinks to mutable build output. Validate copied bytes before the atomic
# checkpoint rename; a lost acknowledgement is recovered by validating it again.
_rb_import() {
    local entry="$1" plan="$2" dest="$3" work="$4" manifest root name stage
    local publication current
    manifest=$(jq -r .manifest <<< "$entry") || return 1
    root=$(jq -r .artifacts_dir <<< "$entry") || return 1
    _rb_path "$manifest" && _rb_path "$root" || return 4
    if [[ ! -e "$manifest" || ! -e "$root" ]]; then return 10; fi
    [[ -f "$manifest" && -d "$root" ]] || return 4
    stage=$(mktemp -d "$work/import.XXXXXXXX") || return 1
    mkdir "$stage/artifacts" || return 1
    cp -- "$manifest" "$stage/build-manifest.json" || return 1
    _rb_shard_manifest "$stage/build-manifest.json" "$entry" "$plan" "$work/proof.json" || return $?
    publication=$(_rb_source_publication "$manifest" "$root" "$stage/build-manifest.json") || return 7
    jq -r '.artifacts[].name' "$stage/build-manifest.json" > "$work/selected" || return 1
    while IFS= read -r name; do
        [[ ! -L "$root/$name" ]] || return 7
        [[ -e "$root/$name" ]] || return 10
        [[ -f "$root/$name" ]] || return 7
        cp -p -- "$root/$name" "$stage/artifacts/$name" || return 1
        # Never carry setuid/setgid bits from a build host into the bundle.
        chmod a=rX,u+w "$stage/artifacts/$name" || return 1
    done < "$work/selected"
    _rb_verify_shard "$stage" "$entry" "$plan" "$work" || return $?
    _rb_path "$manifest" && _rb_path "$root" || return 7
    [[ "$(_slsa_sha256 "$manifest")" == "$(jq -r .manifest_sha256 <<< "$entry")" ]] || return 7
    current=$(_rb_source_publication "$manifest" "$root" "$stage/build-manifest.json") || return 7
    [[ "$current" == "$publication" ]] || { _rb_log 'Build publication changed during import'; return 7; }
    chmod 400 "$stage/build-manifest.json" || return 1
    [[ ! -e "$dest" && ! -L "$dest" ]] || return 2
    mv -- "$stage" "$dest" || return 1
}

# Assemble from retained, validated checkpoints only. Original machine-local
# paths can disappear after import. Every extension field remains available in
# the byte-pinned component manifests retained under inputs/.
_rb_aggregate_manifest() {
    local output="$1" work="$2" entry id
    : > "$work/manifests.jsonl" || return 1
    while IFS= read -r entry; do
        id=$(jq -r .id <<< "$entry") || return 1
        jq -c . "$output/inputs/$id/build-manifest.json" >> "$work/manifests.jsonl" || return 1
    done < "$work/entries"
    jq -csS --slurpfile state "$output/state.json" '
        $state[0] as $s | $s.plan as $p | . as $builds |
        ($builds|map(.source.dependencies|sort_by(.relative_path))|unique) as $deps |
        ($p.builds[0]|has("asset_names")) as $named |
        ([$builds|to_entries[]|. as $e|.value.artifacts[]|
            if $named then .+{component_ids:[$p.builds[$e.key].id]} else . end]|sort_by(.name)) as $artifacts |
        # Shards are already validated against their exact task receipts.
        # Two native ABIs on one routing platform are two successful builds,
        # not one; compatibility aliases are never additional builds.
        ($builds|map(.summary.total)|add) as $task_count |
        if ($deps|length)!=1 or ($artifacts|map(.name|ascii_downcase)|unique|length)!=($artifacts|length)
        then error("different dependency commits or colliding release asset names") else
        {schema_version:"1.0.0",build_purpose:"release",publishable:true,
         tool:$p.tool,version:$p.tag,run_id:$s.run_id,built_at:($builds|map(.built_at)|max),
         source:{git_sha:$p.source_sha,git_ref:("refs/tags/"+$p.tag),dependencies:$deps[0]},
         requested_targets:$p.required_targets,status:"success",
         summary:{total:$task_count,success:$task_count,failed:0},
         artifacts:$artifacts,build_environments:[$builds|to_entries[]|. as $e|.value.build_environments[]?|
             if $named then .+{component_id:$p.builds[$e.key].id} else . end],
         component_builds:[$p.builds|to_entries[]|. as $e |
             {id:$e.value.id,targets:$e.value.targets,manifest_sha256:$e.value.manifest_sha256,
              run_id:$builds[$e.key].run_id} +
             (if $named then {asset_names:$e.value.asset_names} else {} end) +
             (if $p|has("required_variants") then {variants:$e.value.variants} else {} end)],
         bundle_evidence:{kind:"manifest-bound-build-set",repo:$p.repo,plan_sha256:$s.plan_sha256,
             authenticated:false,repository_binding:"operator-selected"}} |
        (if $named then .bundle_evidence.asset_partitioned=true else . end) |
        (if $p|has("required_assets") then .required_assets=$p.required_assets else . end) |
        if $p|has("required_variants") then .required_variants=$p.required_variants else . end
        end' "$work/manifests.jsonl" > "$work/build-manifest.json" || return 7
}

_rb_check_release() {
    local output="$1" work="$2" inputs="$3" repo entry id
    _rb_path "$output/release" && [[ -d "$output/release" ]] || return 7
    cmp -s "$work/build-manifest.json" "$output/release/build-manifest.json" || return 7
    repo=$(jq -r .repo "$work/plan.json") || return 1
    _slsa_manifest_statement "$output/release/build-manifest.json" "$repo" dsr:release-bundle > "$work/proof.json" || return $?
    _rb_exact_payloads "$output/release/artifacts" "$output/release/build-manifest.json" "$work/names" || return $?
    _slsa_release_assets "$work/proof.json" "$output/release/artifacts" || return 7
    jq -c '.builds[]|select(has("executable_assets"))' "$work/plan.json" > "$work/mode-entries" || return 1
    while IFS= read -r entry; do
        id=$(jq -r .id <<< "$entry") || return 1
        [[ "$(_slsa_sha256 "$inputs/$id/build-manifest.json")" == "$(jq -r .manifest_sha256 <<< "$entry")" ]] || return 7
        _rb_check_executable_assets "$output/release/artifacts" "$inputs/$id/build-manifest.json" "$entry" || return $?
    done < "$work/mode-entries"
    [[ -f "$output/release/result.json" && ! -L "$output/release/result.json" ]] || return 7
    cmp -s "$work/result.json" "$output/release/result.json" || return 7
}

# release_bundle --plan FILE --output-dir DIR [--dry-run]
# Exit 1: imports retained but some planned inputs are not yet available.
# Exit 2: conflicting state/lock; 3: dependency; 4: invalid plan; 7: drift.
release_bundle() (
    set -uo pipefail
    umask 077
    local plan='' output='' dry="${DRY_RUN:-false}" option
    local -A seen=()
    while (($#)); do
        option=$1
        [[ -n "$option" && -z "${seen[$option]:-}" ]] || return 4
        seen[$option]=1
        case "$option" in
            --plan|--output-dir)
                [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || return 4
                case "$option" in --plan) plan=$2 ;; *) output=$2 ;; esac
                shift 2 ;;
            --dry-run) dry=true; shift ;;
            *) _rb_log "Unknown option: $option"; return 4 ;;
        esac
    done
    [[ -f "$plan" && ! -L "$plan" && "$dry" =~ ^(true|false)$ ]] || return 4
    _rb_require || return $?
    _rb_path "$output" || return 4
    [[ "$output" != / && "$output" != */ ]] || return 4
    local canonical hash work state id entry imported=0 missing=0 rc path name expected
    canonical=$(_rb_plan "$plan") || return $?
    if [[ "$dry" == true ]]; then
        jq -cs --arg output "$output" '
            if length==1 then
                {kind:"dsr-release-bundle",status:"planned",dry_run:true,publishable:false,plan:.[0],output_dir:$output}
            else error("expected one canonical build-set plan") end' <<< "$canonical"
        return $?
    fi
    [[ -d "${output%/*}/" ]] || return 4
    if [[ ! -e "$output" ]]; then mkdir -- "$output" || [[ -d "$output" ]] || return 2; fi
    [[ -d "$output" ]] || return 4
    _rb_path "$output/lock" || return 2
    [[ ! -e "$output/lock" || -f "$output/lock" ]] || return 2
    exec 8>> "$output/lock" || return 1
    dsr_lock_fd 8 0 || { _rb_log 'Build-set collection is already active'; return 2; }
    work=$(mktemp -d "$output/.collect.XXXXXXXX") || return 1
    trap 'rm -rf -- "$work"' EXIT
    trap 'exit 5' HUP INT TERM
    printf '%s\n' "$canonical" > "$work/plan.json" || return 1
    hash=$(_slsa_sha256 "$work/plan.json") || return $?
    state="$output/state.json"
    if [[ -e "$state" || -L "$state" ]]; then
        [[ -f "$state" && ! -L "$state" ]] || return 2
        jq -es --arg hash "$hash" --slurpfile plan "$work/plan.json" '
            length==1 and ($plan|length)==1 and (.[0]|.schema_version==1 and .kind=="dsr-release-bundle-state" and
            .plan_sha256==$hash and .plan==$plan[0] and
            (.run_id|type=="string" and test("^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")))' \
            "$state" >/dev/null || { _rb_log 'Build-set plan changed or state is damaged'; return 2; }
    else
        # Do not adopt another directory, or orphaned imported/published data.
        find "$output" -mindepth 1 -maxdepth 1 -print0 > "$work/existing" || return 1
        while IFS= read -r -d '' path; do
            [[ "$path" == "$output/lock" || "$path" == "$work" ]] || return 2
        done < "$work/existing"
        id=$(python3 -c 'import uuid; print(uuid.uuid4())') || return 3
        jq -cnS --arg id "$id" --arg hash "$hash" --slurpfile plan "$work/plan.json" \
            '{schema_version:1,kind:"dsr-release-bundle-state",run_id:$id,plan_sha256:$hash,plan:$plan[0]}' \
            > "$work/state.json" || return 1
        chmod 400 "$work/state.json" || return 1
        ln -- "$work/state.json" "$state" || return 2
    fi
    expected=$(_slsa_sha256 "$state") || return $?
    _rb_path "$output/inputs" || return 2
    mkdir -p -- "$output/inputs" || return 1
    jq -c '.builds[]' "$work/plan.json" > "$work/entries" || return 1
    : > "$work/missing" || return 1
    while IFS= read -r entry; do
        id=$(jq -r .id <<< "$entry") || return 1
        if [[ -e "$output/inputs/$id" || -L "$output/inputs/$id" ]]; then
            _rb_verify_shard "$output/inputs/$id" "$entry" "$work/plan.json" "$work" || return $?
        else
            rc=0
            _rb_import "$entry" "$work/plan.json" "$output/inputs/$id" "$work" || rc=$?
            case "$rc" in
                0) _rb_log "Retained verified build: $id" ;;
                10) printf '%s\n' "$id" >> "$work/missing"; missing=$((missing+1)); continue ;;
                *) return "$rc" ;;
            esac
        fi
        imported=$((imported+1))
    done < "$work/entries"
    [[ "$(_slsa_sha256 "$state")" == "$expected" ]] || return 2
    if ((missing > 0)); then
        [[ ! -e "$output/release" && ! -L "$output/release" ]] || return 7
        jq -cn --arg output "$output" --arg hash "$hash" --argjson count "$imported" --rawfile missing "$work/missing" \
            '{kind:"dsr-release-bundle",status:"incomplete",exit_code:1,publishable:false,
              output_dir:$output,plan_sha256:$hash,imported_builds:$count,missing_builds:($missing|split("\n")|map(select(length>0)))}'
        return 1
    fi
    _rb_aggregate_manifest "$output" "$work" || return $?
    hash=$(_slsa_sha256 "$work/build-manifest.json") || return $?
    jq -cnS --arg output "$output" --arg hash "$hash" --slurpfile state "$state" \
        '{kind:"dsr-release-bundle",status:"verified",exit_code:0,publishable:true,
          output_dir:$output,plan_sha256:$state[0].plan_sha256,targets:$state[0].plan.required_targets,
          manifest:($output+"/release/build-manifest.json"),manifest_sha256:$hash,
          artifacts_dir:($output+"/release/artifacts"),authenticated:false}' > "$work/result.json" || return 1
    if [[ ! -e "$output/release" && ! -L "$output/release" ]]; then
        mkdir "$work/release" "$work/release/artifacts" || return 1
        cp -- "$work/build-manifest.json" "$work/release/build-manifest.json" || return 1
        cp -- "$work/result.json" "$work/release/result.json" || return 1
        while IFS= read -r entry; do
            id=$(jq -r .id <<< "$entry") || return 1
            _rb_verify_shard "$output/inputs/$id" "$entry" "$work/plan.json" "$work" || return $?
            jq -r '.artifacts[].name' "$output/inputs/$id/build-manifest.json" > "$work/selected" || return 1
            while IFS= read -r name; do
                cp -p -- "$output/inputs/$id/artifacts/$name" "$work/release/artifacts/$name" || return 1
            done < "$work/selected"
        done < "$work/entries"
        _rb_check_release "$work" "$work" "$output/inputs" || return $?
        [[ "$(_slsa_sha256 "$state")" == "$expected" ]] || return 2
        mv -- "$work/release" "$output/release" || return 1
    fi
    _rb_check_release "$output" "$work" "$output/inputs" || return $?
    cat "$output/release/result.json"
)

_rb_export_plan() {
    local plan=$1 dry=$2 locator=$3 size=${4:-null} modes=${5:-/dev/null}
    jq -cn --argjson dry "$dry" --argjson size "$size" --argjson locator "$locator" --slurpfile plan "$plan" --slurpfile modes "$modes" '
        {dry_run:$dry,plan:($plan[0] | .builds |= map(del(.manifest,.artifacts_dir) + {driver:"import"} + $locator +
            (if ($modes|length)==1 then {executable_assets:$modes[0]} else {} end)))} |
        if $size!=null then .size_bytes=$size else . end'
}

# Create a portable build-plan input from one completed producer. Stage and
# admit exactly the selected bytes with the same checks the receiver applies.
release_export_build() (
    set -o pipefail
    umask 077
    local repo='' id='' manifest='' artifacts='' output='' dry=${DRY_RUN:-false} portable=false detached=false
    local work parent hash size archive_hash entry rc=0 opt locator run_id='' artifact_id='' artifact_digest='' component=false
    local -A seen=()
    while (($#)); do
        case "$1" in
            --repo|--id|--manifest|--artifacts|--output|--github-run-id|--github-artifact-id|--github-artifact-sha256)
                opt=$1
                [[ $# -ge 2 && -n "$2" && "$2" != -* && ! ${seen[$opt]+set} ]] || {
                    _rb_log "Missing or repeated value for $opt"; return 4; }
                seen[$opt]=1
                case "$opt" in
                    --repo) repo=$2 ;; --id) id=$2 ;; --manifest) manifest=$2 ;;
                    --artifacts) artifacts=$2 ;; --output) output=$2 ;;
                    --github-run-id) run_id=$2 ;; --github-artifact-id) artifact_id=$2 ;;
                    --github-artifact-sha256) artifact_digest=${2#sha256:} ;;
                esac
                shift 2 ;;
            --portable) portable=true; shift ;;
            --detached-manifest) detached=true; shift ;;
            --component) component=true; shift ;;
            -n|--dry-run) dry=true; shift ;;
            *) _rb_log "Unknown export option: $1"; return 4 ;;
        esac
    done
    [[ -n "$repo" && -n "$id" ]] && _rb_path "$manifest" && _rb_path "$artifacts" &&
        [[ -f "$manifest" && -d "$artifacts" ]] || {
        _rb_log 'Export requires a repository, job ID and absolute manifest and artifacts paths'; return 4; }
    if [[ -n "$output" ]]; then
        [[ "$detached" == false ]] || { _rb_log '--detached-manifest requires a GitHub Actions artifact'; return 4; }
        [[ -z ${seen[--github-run-id]+set}${seen[--github-artifact-id]+set}${seen[--github-artifact-sha256]+set} &&
            "$output" != */ ]] && _rb_path "$output" || {
            _rb_log 'Choose one local ZIP destination or one GitHub Actions artifact'; return 4; }
        parent=$(dirname -- "$output") || return 4
        [[ -d "$parent" && ( ! -e "$output" || -f "$output" ) ]] || {
            _rb_log 'Export destination must name a file in an existing directory'; return 4; }
    else
        [[ "$portable" == false && "$run_id" =~ ^[1-9][0-9]{0,15}$ && "$artifact_id" =~ ^[1-9][0-9]{0,15}$ &&
            "$artifact_digest" =~ ^[0-9a-f]{64}$ ]] &&
            ((run_id <= 9007199254740991 && artifact_id <= 9007199254740991)) || {
            _rb_log 'Supply --output or a GitHub run ID, artifact ID and SHA-256'; return 4; }
    fi
    _rb_require || return $?
    # shellcheck source=src/packaging.sh
    source "$_RELEASE_BUNDLE_DIR/packaging.sh" || return 3
    size=$(wc -c < "$manifest") && ((size > 0 && size <= 67108864)) || {
        _rb_log 'Build manifest is empty or exceeds 64 MiB'; return 7; }
    hash=$(_slsa_sha256 "$manifest") || return 1
    if [[ "$dry" == true || -z "$output" ]]; then parent=$(cd "${TMPDIR:-/tmp}" && pwd -P) || return 1; fi
    work=$(mktemp -d "$parent/.dsr-export.XXXXXXXX") || return 1
    trap 'rm -rf -- "$work"' EXIT
    trap 'exit 5' HUP INT TERM
    jq -ces --arg repo "$repo" --arg id "$id" --arg manifest "$manifest" --arg dir "$artifacts" --arg pin "$hash" --argjson component "$component" '
        # Only independently identified compiler jobs can partition a routing
        # platform. A generic act job can deliver several ABIs in one run.
        def compiler_variants:
            ([.artifacts[]|select(.target!="additional")|{target,target_triple}]|unique) as $compiled |
            if ($compiled|length > 0 and all(.[]; .target_triple|type=="string" and length>0)) and
               (.build_environments|type=="array" and
                    all(.[]; .method=="native" or .method=="pinned-cargo-xwin") and
                    (map({target,target_triple})|sort)==$compiled)
            then $compiled else null end;
        if length==1 then .[0] else error("expected one manifest") end |
        . as $producer |
        (if has("required_variants") then .required_variants else compiler_variants end) as $variants |
        ([.artifacts[]|select(.target!="additional")|.target]|unique) as $targets |
        {schema_version:1,repo:$repo,tool,tag:("v"+(.version|ltrimstr("v"))),source_sha:.source.git_sha,
         required_targets:$targets,builds:[{id:$id,manifest:$manifest,manifest_sha256:$pin,artifacts_dir:$dir,targets:$targets}]} |
        if $producer|has("required_assets") then .required_assets=$producer.required_assets else . end |
        if $component then
            .builds[0].asset_names=($producer.artifacts|map(.name)|sort) |
            .required_assets //= ($producer.artifacts|map({name,target,archive_format} +
                (if .target_triple!=null then {target_triple} else {} end)))
        else . end |
        if ($producer|has("required_variants")) or $variants!=null
        then .required_variants=$variants | .builds[0].variants=$variants else . end
    ' "$manifest" > "$work/request.json" || return 7
    _rb_plan "$work/request.json" > "$work/plan.json" || return $?
    entry=$(jq -c '.builds[0]' "$work/plan.json") || return 1
    _rb_import "$entry" "$work/plan.json" "$work/shard" "$work" || rc=$?
    if ((rc == 10)); then _rb_log 'A selected build input is missing'; return 7; fi
    ((rc == 0)) || return "$rc"
    if [[ -z "$output" ]]; then
        locator=$(jq -cn --argjson run "$run_id" --argjson id "$artifact_id" --arg pin "$artifact_digest" \
            --argjson detached "$detached" --arg manifest "${manifest##*/}" '
            {github_artifact:{run_id:$run,artifact_id:$id},archive_sha256:$pin} +
            (if $detached then {manifest:$manifest} else {} end)') || return 1
        _rb_executable_assets "$work/shard/artifacts" "$work/shard/build-manifest.json" > "$work/executable-assets.json" || return 7
        _rb_export_plan "$work/plan.json" "$dry" "$locator" null "$work/executable-assets.json"
        return $?
    fi
    jq -r '("build-manifest.json", (.artifacts[].name | "artifacts/"+.))' "$work/shard/build-manifest.json" |
        LC_ALL=C sort > "$work/members" || return 1
    SOURCE_DATE_EPOCH=315532800 _pkg_reproducible_archive zip "$work/transport.zip" "$work/shard" "$work/members" || return $?
    size=$(wc -c < "$work/transport.zip") && ((size <= 8589934592)) || { _rb_log 'ZIP exceeds 8 GiB'; return 7; }
    bash "$_RELEASE_BUNDLE_DIR/release_build_archive.sh" --verify-export "$work" "$hash" || return 7
    archive_hash=$(_slsa_sha256 "$work/transport.zip") || return 1
    # link(2) publishes the completed ZIP once. A concurrent exporter can win
    # the same name; retries accept only the identical regular file.
    python3 -I - "$work/transport.zip" "$output" "$dry" "$archive_hash" <<'PY' || return $?
import hashlib
import os
import stat
import sys

source, destination, dry, expected = sys.argv[1:]
try:
    if dry == "true":
        if not os.path.lexists(destination):
            sys.exit(0)
    else:
        try:
            os.link(source, destination)
            sys.exit(0)
        except FileExistsError:
            pass
    fd = os.open(destination, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as existing:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise ValueError("destination is not a regular file")
        digest = hashlib.sha256()
        for chunk in iter(lambda: existing.read(1024 * 1024), b''):
            digest.update(chunk)
        if digest.hexdigest() != expected:
            raise ValueError("destination contains a different export")
except ValueError as exc:
    print("Export conflict: " + str(exc), file=sys.stderr)
    sys.exit(2)
except OSError as exc:
    print("Unable to publish export: " + str(exc), file=sys.stderr)
    sys.exit(1)
PY
    # Anchor a portable filename to its own plan before combining producers.
    local archive_path="$output"
    if [[ "$portable" == true ]]; then archive_path=${output##*/}; fi
    locator=$(jq -cn --arg output "$archive_path" --arg pin "$archive_hash" '{archive:$output,archive_sha256:$pin}') || return 1
    _rb_export_plan "$work/plan.json" "$dry" "$locator" "$size"
)

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    case "${1:-}" in
        --help|-h|'') printf '%s\n' 'Usage: bash src/release_bundle.sh --plan BUILD_SET.json --output-dir DIR [--dry-run]' \
            'Import pinned build manifests, resume missing targets, and assemble a complete release. No network writes.' ;;
        *) release_bundle "$@"; exit $? ;;
    esac
fi
