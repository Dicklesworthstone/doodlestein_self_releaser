#!/usr/bin/env bash
# Packaging handoff for the public build-set/build-plan finalizer. Paths come
# from its private workspace, never from a producer's embedded path fields.

_rf_packaging_preview() {
    local recipe="$1" work="$2"
    _rb_path "$recipe" && [[ -f "$recipe" && ! -L "$recipe" ]] || return 4
    bash "$_RELEASE_FINALIZE_ENTRY_DIR/release_packaging.sh" --recipe "$recipe" --describe \
        > "$work/packaging-preview.json" || return $?
    jq -ecs 'if length==1 and (.[0]|.kind=="dsr-release-packaging-plan" and
        (.recipe|type=="object") and (.recipe_sha256|type=="string" and test("^[0-9a-f]{64}$")) and
        (.required_assets|type=="array" and length>0) and (.inputs|type=="array" and length>0) and
        (.source_files|type=="array") and
        .source_files==([.recipe.artifacts[] | (.source_file // empty), .source_files[]?.source]|unique|sort))
        then .[0].recipe else error("invalid packaging preview") end' \
        "$work/packaging-preview.json" | jq -cS . > "$work/packaging-recipe.json" || return 7
    [[ "$(_slsa_sha256 "$work/packaging-recipe.json")" == \
       "$(jq -r .recipe_sha256 "$work/packaging-preview.json")" ]] || return 7
}

# Validate the complete companion closure before launching builders, not after
# expensive target compilation. This performs only local Git object reads and
# temporary proof staging; neither producer success nor publication is claimed.
# build_worker belongs to the caller's cancellation handler, just like builders.
_rf_packaging_source_preflight() {
    local plan="$1" checkout="$2" package="$3" work="$4" count repo tag sha rc=0
    count=$(jq -er '.source_files|length' "$work/packaging-preview.json") || return 7
    if [[ "$count" == 0 ]]; then
        [[ -z "$checkout" ]] || { _rf_log 'Packaging source repository is unused by this recipe'; return 4; }
        return 0
    fi
    if [[ -z "$checkout" ]]; then
        # A completed package has retained commit/tree/blob objects. The full
        # packager will reverify them before any signing or release API call.
        # Directory existence alone is NOT proof and dry-run makes no such claim.
        if _rb_path "$package/release" && [[ -d "$package/release" && ! -L "$package/release" ]]; then
            _rf_log 'Retained source companions require full packaging revalidation before finalization'
            return 0
        fi
        _rf_log 'Source companions require --packaging-source-repo before builds or collection'; return 4
    fi
    _rb_path "$checkout" || return 4
    repo=$(jq -er .repo "$plan") || return 4
    tag=$(jq -er .tag "$plan") || return 4
    sha=$(jq -er .source_sha "$plan") || return 4
    bash "$_RELEASE_FINALIZE_ENTRY_DIR/release_packaging.sh" --recipe "$work/packaging-recipe.json" \
        --check-source --source-repo "$checkout" --repo "$repo" --tag "$tag" --sha "$sha" \
        > "$work/packaging-source.json" &
    build_worker=$!
    wait "$build_worker" || rc=$?
    build_worker=0
    ((rc == 0)) || return "$rc"
    jq -es --slurpfile preview "$work/packaging-preview.json" --arg repo "$repo" --arg tag "$tag" --arg sha "$sha" '
        length==1 and (.[0]|.kind=="dsr-release-packaging-source-check" and .status=="verified" and
            .exit_code==0 and .publishable==false and .repo==$repo and .tag==$tag and .source_sha==$sha and
            .recipe_sha256==$preview[0].recipe_sha256 and
            .source_companions.kind=="git-commit-source-files" and .source_companions.schema_version==1 and
            .source_companions.git_sha==$sha and
            ([.source_companions.files[].source]|sort)==$preview[0].source_files)' \
        "$work/packaging-source.json" >/dev/null || return 7
}

# Input requirements describe the producer, not the renamed/archived output.
# Enforce compatibility before collection or compilation, without inferring
# producer success from a recipe. The packager still admits the actual bytes.
_rf_packaging_contract() {
    local plan="$1" preview="$2"
    jq -en --slurpfile plan "$plan" --slurpfile preview "$preview" '
        $plan[0] as $p | $preview[0] as $r |
        def raw: .=="binary" or .=="none";
        def owned($job; $name):
            ($job|has("asset_names")|not) or ($job.asset_names|index($name)!=null);
        def xwin_triple($target):
            if $target=="windows/amd64" then "x86_64-pc-windows-msvc"
            elif $target=="windows/arm64" then "aarch64-pc-windows-msvc"
            else error("unsupported xwin packaging target") end;
        ([$r.required_assets[]|select(.target!="additional")|.target]|unique|sort)==($p.required_targets|sort) and
        all(($r.required_assets+$r.inputs)[]|select(.target=="additional"); has("target_triple")|not) and
        # Xwin output is exactly its selected Cargo targets, even when the plan
        # omits required_assets. Build-set rows have no driver and are admitted
        # separately from their pinned manifests, so do not infer their origin.
        (if all($p.builds[]; .driver?=="xwin") and any($r.inputs[]; .target=="additional")
         then error("shared packaging inputs need a DSR or imported producer") else true end) and
        (if $p|has("required_variants") then
            all($r.required_assets[]|select(.target!="additional"); has("target_triple")) and
            ([$r.required_assets[]|select(.target!="additional")|{target,target_triple}]|unique|sort_by(.target,.target_triple))==
                ($p.required_variants|sort_by(.target,.target_triple))
         else true end) and
        (if $p|has("required_assets") then
            ($p.required_assets|map({name,target})|sort_by(.name,.target))==
                ($r.inputs|map({name,target})|sort_by(.name,.target)) and
            all($r.inputs[]; . as $input |
                any($p.required_assets[]; .name==$input.name and .target==$input.target and
                    (if has("target_triple") and ($input|has("target_triple")) then
                        .target_triple==$input.target_triple else true end))) and
            all($r.recipe.artifacts[]; . as $a |
                if has("source_file") then .target=="additional" and .archive_format=="none"
                elif has("members") then all(.members[]; .source as $n |
                    any($p.required_assets[]; .name==$n and (.archive_format|raw)))
                else any($p.required_assets[]; .name==$a.source and
                    ((.archive_format|raw)==($a.archive_format|raw))) end)
         else true end) and
        # Each xwin job advertises its executable or DLL inventory even without a
        # global asset contract. Check only the inputs that this job produces.
        all($p.builds[] | select(.driver?=="xwin"); . as $job |
            $job.targets[0] as $target | xwin_triple($target) as $triple |
            ([$p.required_variants[]? | select(.target==$target)]|length>1) as $shared |
            (if $job|has("library") then [($job.library + "-" + $triple + ".dll")]
             else [($job.binaries // [$job.binary])[] | . + "-" + $triple + ".exe"] end |
             map({name:($job.asset_name // .),target:$target})) as $expected |
            [$r.inputs[]|select(.target==$target and owned($job; .name))] as $inputs |
            all($inputs[];
                if $shared then has("target_triple") else (has("target_triple")|not) or .target_triple==$triple end) and
            ([$inputs[]|select($shared==false or .target_triple==$triple)|
                {name,target}]|sort_by(.name))==($expected|sort_by(.name)) and
            all($r.recipe.artifacts[]|select(.target==$target and ($shared==false or .target_triple==$triple) and
                    ((has("source")|not) or owned($job; .source)));
                has("members") or (.archive_format|raw)))' >/dev/null || {
        _rf_log 'Packaging recipe differs from the producer target/asset contract'; return 4;
    }
}

# Authenticate the selected local handoff, not just a status string. The core
# subsequently applies its own payload/signature/SBOM/provenance admission.
_rf_packaging_handoff() {
    local package="$1" source_pin="$2" plan="$3" work="$4" hash
    jq -es --arg root "$package" --arg source "$source_pin" --slurpfile preview "$work/packaging-preview.json" '
        length==1 and (.[0]|.kind=="dsr-release-packaging" and .status=="verified" and
            .exit_code==0 and .publishable==true and .source_manifest_sha256==$source and
            .recipe_sha256==$preview[0].recipe_sha256 and .manifest==($root+"/release/build-manifest.json") and
            .artifacts_dir==($root+"/release/artifacts") and
            (.manifest_sha256|type=="string" and test("^[0-9a-f]{64}$")))' \
        "$work/packaging-result.json" >/dev/null || return 7
    _rb_path "$package/release/build-manifest.json" || return 7
    hash=$(jq -r .manifest_sha256 "$work/packaging-result.json") || return 1
    [[ "$(_slsa_sha256 "$package/release/build-manifest.json")" == "$hash" ]] || return 7
    jq -es --arg source "$source_pin" --slurpfile plan "$plan" --slurpfile preview "$work/packaging-preview.json" '
        $plan[0] as $p | $preview[0] as $r | length==1 and (.[0]|
            .tool==$p.tool and .version==$p.tag and .source.git_sha==$p.source_sha and
            .requested_targets==$p.required_targets and .required_assets==$r.required_assets and
            .packaging_evidence.kind=="manifest-bound-packaging" and .packaging_evidence.schema_version==1 and
            .packaging_evidence.source_manifest_sha256==$source and
            .packaging_evidence.recipe_sha256==$r.recipe_sha256 and .packaging_evidence.recipe==$r.recipe and
            (if ($r.source_files|length)>0 then
                .packaging_evidence.source_companions.kind=="git-commit-source-files" and
                .packaging_evidence.source_companions.schema_version==1 and
                .packaging_evidence.source_companions.git_sha==$p.source_sha and
                ([.packaging_evidence.source_companions.files[].source]|sort)==$r.source_files and
                (.artifacts as $assets | .packaging_evidence.source_companions.files as $files |
                    all($r.recipe.artifacts[]|select(has("source_file")); . as $a |
                        any($files[]; . as $f | .source==$a.source_file and
                            all(($a.name, $a.aliases[]); . as $n |
                                any($assets[]; .name==$n and .target=="additional" and .archive_format=="none"
                                    and .sha256==$f.sha256 and .size_bytes==$f.size_bytes)))))
             else (.packaging_evidence|has("source_companions")|not) end))' \
        "$package/release/build-manifest.json" >/dev/null || return 7
    [[ "$(_slsa_sha256 "$package/release/build-manifest.json")" == "$hash" ]] || return 7
}
