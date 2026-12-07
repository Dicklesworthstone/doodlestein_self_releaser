#!/usr/bin/env bash
# Public entry point for finalization, build-set ingestion and build execution.
# All release policy gates share the engine in release_finalize_core.sh.
_RELEASE_FINALIZE_ENTRY_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=src/release_finalize_core.sh
source "$_RELEASE_FINALIZE_ENTRY_DIR/release_finalize_core.sh" || { return 3 2>/dev/null || exit 3; }

# Reconcile the coordinator's canonical build set with the reviewed execution
# plan. Compiled jobs supply fresh manifest hashes. Imports must retain the
# operator's original manifest pins along with their platform, ABI and names.
_rf_build_plan_selection_matches() {
    # Complete allowed variant/asset matrices can exceed an exec argument.
    # Stream the canonical result without discarding any selection evidence.
    jq -es --slurpfile expected "$1" '
        length==1 and ($expected|length)==1 and (.[0] as $actual | $expected[0] as $p |
        ($actual.builds | INDEX(.id)) as $completed |
        all(["repo","tool","tag","source_sha","required_targets"][];
            . as $key | $actual[$key]==$p[$key]) and
        all(["required_assets","required_variants"][]; . as $key |
            (($actual|has($key))==($p|has($key))) and
            (if $p|has($key) then $actual[$key]==$p[$key] else true end)) and
        all($p.builds[] | select(.driver=="import");
            . as $job | $completed[$job.id].manifest_sha256==$job.manifest_sha256) and
        ($actual.builds|map({id,targets} + (if has("asset_names") then {asset_names} else {} end) +
            (if has("executable_assets") then {executable_assets} else {} end) +
            (if has("variants") then {variants:.variants} else {} end)))==
        ($p.builds|map({id,targets} + (if has("asset_names") then {asset_names} else {} end) +
            (if has("executable_assets") then {executable_assets} else {} end) +
            (if has("variants") then {variants:.variants} else {} end))))
    ' <<< "$2" >/dev/null || {
        _rf_log 'Completed build set differs from the reviewed execution selection'; return 7;
    }
}

# Freeze the existing release/fallback delivery configuration before starting
# any builders. Raw module entry points can run outside the installed CLI.
_rf_formula_plan() {
    local tool
    if ! declare -F log_info >/dev/null; then
        source "$_RELEASE_FINALIZE_ENTRY_DIR/logging.sh" || return 3
    fi
    if ! declare -F _formulas_delivery_plan >/dev/null; then
        source "$_RELEASE_FINALIZE_ENTRY_DIR/release_formulas.sh" || return 3
    fi
    command -v python3 >/dev/null || return 3
    tool=$(jq -er .tool "$1") || return 4
    _formulas_delivery_plan "$tool" > "$2"
}

_rf_formula_cli() {
    bash "$_RELEASE_FINALIZE_ENTRY_DIR/../dsr" --json release formulas "$@"
}

_rf_deliver_matrix_formulas() {
    local publication="$1" bundle="$2" plan="$3" selection="$4" build_pin="$5"
    local retained receipt pin repo tag sha tool id
    # Bind the exact engine output to the matrix that was collected before
    # retaining it for an independent delivery retry. A failed handoff must
    # never become a request to rerun publication.
    id=$(jq -ers --slurpfile plans "$plan" --arg build_pin "$build_pin" '
        select(length==1)|.[0]|$plans[0] as $p|
        select((.status=="published" or .status=="complete") and .exit_code==0 and
            .verification.release.draft==false and .verification.repository.full_name==$p.repo and
            .verification.release.tag_name==$p.tag and .verification.tag_commit==$p.source_sha and
            .payloads.tool==$p.tool and .payloads.manifest_sha256==$build_pin)|
        .verification.release.id|select(type=="number" and .==floor and .>0 and .<=9007199254740991)
    ' "$publication") || return 7
    repo=$(jq -er .repo "$plan") && tag=$(jq -er .tag "$plan") &&
        sha=$(jq -er .source_sha "$plan") && tool=$(jq -er .tool "$plan") || return 4
    pin=$(_slsa_sha256 "$publication") || return 1
    _rb_path "$bundle" || return 4
    retained=$(mktemp -d "$bundle/formulas.XXXXXXXX") || return 1
    receipt="$retained/publication.json"
    cp -- "$publication" "$receipt" && chmod 400 "$receipt" || return 1
    [[ "$(_slsa_sha256 "$receipt")" == "$pin" ]] || return 7
    if ! declare -F _gh_operation_interrupted >/dev/null; then
        source "$_RELEASE_FINALIZE_ENTRY_DIR/github.sh" || return 3
    fi
    _formulas_deliver_release "$tool" "$tag" "$repo" "$id" "$sha" "$selection" "$receipt" "$pin" _rf_formula_cli \
        > "$retained/delivery.json" || return $?
    jq -ces --arg receipt "$receipt" --arg pin "$pin" '
        select(length==1)|.[0]|select(.exit_code|type=="number" and .==floor and .>=0 and .<=255)|
        .+{publication_receipt:$receipt,publication_receipt_sha256:$pin}' "$retained/delivery.json"
}

# Build-plan/set mode owns repo/tag/SHA/tool and the aggregate manifest. Publication
# policy remains explicit and is still checked by the existing engine.
_rf_build_set_execute() {
    set -uo pipefail
    local plan='' bundle='' dry="${DRY_RUN:-false}" option value work canonical
    local require_signatures=false prepare_only=false prepared=false create=false promote=false make_latest=false dispatch=''
    local require_provenance=false provenance_builder='' update_formulas=false
    local public='' secret='' integrity='' notes='' title='' prerelease=false retry_creation=false
    local dispatch_event='' dispatch_run='' dispatch_state='' retry_delivery=false format=spdx metadata='' state=''
    local build_plan='' build_dir='' build_jobs=1 build_worker=0 cleanup
    local packaging_recipe='' packaging_source_repo='' package='' selected_manifest selected_artifacts selected_pin
    local -a forwarded=() collect_args=() packaging_args=() build_inputs=()
    local -A seen=()
    while (($#)); do
        option=$1
        [[ "$option" != -n ]] || option=--dry-run
        [[ -n "$option" && ( "$option" == --add-plan || -z "${seen[$option]:-}" ) ]] || return 4
        seen[$option]=1
        case "$option" in
            --add-plan)
                [[ $# -ge 2 && -n "$2" && "$2" != --* && -f "$2" && ! -L "$2" ]] || return 4
                build_inputs+=(--add-plan "$2")
                shift 2 ;;
            --build-set|--bundle-dir|--build-plan|--build-dir|--build-jobs|--packaging-recipe|--packaging-source-repo|--format|--output-dir|--state-dir|--public-key|--secret-key|--integrity-dir|--release-name|--release-notes-file|--dispatch-repos|--dispatch-event|--dispatch-run-id|--dispatch-state-dir|--provenance-builder)
                [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || return 4
                value=$2
                case "$option" in
                    --build-set) plan=$value ;; --bundle-dir) bundle=$value ;;
                    --build-plan) build_plan=$value; build_inputs+=(--plan "$value") ;;
                    --build-dir) build_dir=$value ;; --build-jobs) build_jobs=$value ;;
                    --packaging-recipe) packaging_recipe=$value ;;
                    --packaging-source-repo) packaging_source_repo=$value ;;
                    --format) format=$value ;; --output-dir) metadata=$value ;; --state-dir) state=$value ;;
                    --public-key) public=$value ;; --secret-key) secret=$value ;; --integrity-dir) integrity=$value ;;
                    --provenance-builder) provenance_builder=$value ;;
                    --release-name) title=$value ;; --release-notes-file) notes=$value ;;
                    --dispatch-repos) dispatch=$value ;; --dispatch-run-id) dispatch_run=$value ;; --dispatch-state-dir) dispatch_state=$value ;;
                    --dispatch-event) dispatch_event=$value; _rf_dispatch_event_valid "$value" || return $? ;;
                esac
                case "$option" in --build-set|--bundle-dir|--build-plan|--build-dir|--build-jobs|--packaging-recipe|--packaging-source-repo) ;; *) forwarded+=("$option" "$value") ;; esac
                shift 2 ;;
            --dry-run) dry=true; shift ;;
            --update-formulas) update_formulas=true; shift ;;
            --require-signatures|--prepare-signatures-only|--prepared-signatures|--create-draft|--promote|--make-latest|--prerelease|--retry-creation|--retry-uncertain|--require-provenance)
                case "$option" in
                    --require-signatures) require_signatures=true ;; --prepared-signatures) prepared=true ;;
                    --prepare-signatures-only) prepare_only=true; require_signatures=true ;;
                    --require-provenance) require_provenance=true ;;
                    --create-draft) create=true ;; --promote) promote=true ;; --make-latest) make_latest=true ;; --prerelease) prerelease=true ;;
                    --retry-creation) retry_creation=true ;; --retry-uncertain) retry_delivery=true ;;
                esac
                forwarded+=("$option"); shift ;;
            *) printf '[release-finalize] Unknown or plan-owned build-set option: %s\n' "$option" >&2; return 4 ;;
        esac
    done
    [[ "$dry" =~ ^(true|false)$ ]] || return 4
    if [[ "$update_formulas" == true && "$prepare_only" == true ]]; then
        _rf_log 'Package delivery requires a published release'; return 4
    fi
    if [[ "$make_latest" == true && ( "$promote" != true || "$prerelease" == true ) ]]; then
        _rf_log '--make-latest requires --promote and a stable release'; return 4
    fi
    [[ -z "$packaging_source_repo" || -n "$packaging_recipe" ]] || {
        _rf_log '--packaging-source-repo requires --packaging-recipe'; return 4;
    }
    if [[ -n "$build_plan" ]]; then
        [[ -z "$plan$bundle" && -f "$build_plan" && ! -L "$build_plan" && -n "$build_dir" &&
           "$build_jobs" =~ ^[0-9]{1,2}$ ]] || return 4
        build_jobs=$((10#$build_jobs))
        ((build_jobs >= 1 && build_jobs <= 32)) || return 4
        bundle="$build_dir/bundle"
    else
        [[ -f "$plan" && ! -L "$plan" && -z "$build_dir" && -z "${seen[--build-jobs]:-}" &&
           -z "${seen[--add-plan]:-}" ]] || return 4
    fi
    case "$format" in spdx|spdx-json|cyclonedx|cdx|cyclonedx-json) ;; *) return 4 ;; esac
    if [[ "$prepare_only" == true ]]; then
        [[ -n "$integrity" && "$prepared" == false && "$create" == false && "$promote" == false && -z "$dispatch" ]] || {
            _rf_log '--prepare-signatures-only needs --integrity-dir and excludes publication and dispatch options'; return 4;
        }
    fi
    if [[ "$prepared" == true ]]; then
        [[ "$require_signatures" == false && -z "$secret" && -n "$public" && -n "$integrity" ]] || return 4
    elif [[ "$require_signatures" == true ]]; then
        [[ -n "$public" ]] || return 4
    else
        [[ -z "$public$secret$integrity" ]] || return 4
    fi
    # Validate before starting builders. The complete manifest is selected by
    # collection; the core later binds its exact digest, targets and invocation.
    if [[ "$require_provenance" == true ]]; then
        [[ ( "$require_signatures" == true || "$prepared" == true ) &&
           -n "$provenance_builder" && "$provenance_builder" != *[[:cntrl:]]* ]] || {
            printf '%s\n' '[release-finalize] Provenance requires a signature policy and --provenance-builder' >&2
            return 4
        }
    elif [[ -n "$provenance_builder" ]]; then
        printf '%s\n' '[release-finalize] --provenance-builder requires --require-provenance' >&2
        return 4
    fi
    if [[ "$create" == false ]]; then
        [[ -z "$title$notes" && "$prerelease" == false && "$retry_creation" == false ]] || return 4
    elif [[ -n "$dispatch" && "$promote" != true ]]; then
        return 4
    fi
    if [[ -z "$dispatch" ]]; then
        [[ -z "$dispatch_event$dispatch_run$dispatch_state" && "$retry_delivery" == false ]] || return 4
    fi
    # Validate local policy-file selections without executing or publishing them.
    for value in "$public" "$secret" "$notes"; do
        [[ -z "$value" || ( -f "$value" && ! -L "$value" ) ]] || return 4
    done
    # shellcheck source=src/release_bundle.sh
    source "$_RELEASE_FINALIZE_ENTRY_DIR/release_bundle.sh" || return 3
    _rb_require || return $?
    [[ -z "$build_plan" ]] || _rb_path "$build_dir" || return 4
    _rb_path "$bundle" || return 4
    [[ "$bundle" != / && "$bundle" != */ ]] || return 4
    if [[ -n "$packaging_source_repo" ]]; then
        _rb_path "$packaging_source_repo" || return 4
        [[ "$packaging_source_repo" != / && "$packaging_source_repo" != */ ]] || return 4
        # Do not let compilation/collection or finalization write into the
        # checkout selected exclusively for read-only companion object reads.
        for value in "$bundle" "$build_dir" "$metadata" "$state" "$integrity" "$dispatch_state"; do
            [[ -n "$value" ]] || continue
            if [[ "$value" == "$packaging_source_repo" || "$value" == "$packaging_source_repo/"* ||
                  "$packaging_source_repo" == "$value/"* ]]; then
                _rf_log 'Finalizer/build output overlaps packaging source repository'; return 4
            fi
        done
        packaging_args=(--source-repo "$packaging_source_repo")
    fi
    package="$bundle/packaged"
    if [[ -z "$packaging_recipe" && ( -e "$package" || -L "$package" ) ]]; then
        _rf_log 'A retained packaging selection requires --packaging-recipe on retry'; return 2
    fi
    for value in "$metadata" "$state" "$integrity" "$dispatch_state"; do
        [[ -n "$value" ]] || continue
        _rb_path "$value" || return 4
        if [[ -n "$build_plan" && ( "$value" == "$build_dir" || "$value" == "$build_dir/"* ) &&
              "$value" != "$bundle/"* ]]; then
            _rb_log 'Finalizer outputs inside a build directory must stay in its bundle namespace'; return 4
        fi
        case "$value" in
            "$bundle"|"$bundle/"|"$bundle/release"|"$bundle/release/"*|"$bundle/inputs"|"$bundle/inputs/"*|"$package"|"$package/"*)
                _rb_log 'Finalizer output/state must stay outside immutable release and input directories'; return 4 ;;
        esac
    done
    [[ -n "$metadata" ]] || forwarded+=(--output-dir "$bundle/metadata")
    [[ -n "$state" ]] || forwarded+=(--state-dir "$bundle/finalization")
    work=$(mktemp -d "${TMPDIR:-/tmp}/dsr-build-set-finalize.XXXXXXXX") || return 1
    # This directory is ours, unlike caller-selected inputs. Canonicalize it
    # before passing it to strict consumers: macOS TMPDIR has a trailing slash
    # and /var is a symlink to /private/var.
    work=$(cd "$work" && pwd -P) || return 1
    printf -v cleanup 'rm -rf -- %q' "$work"
    # shellcheck disable=SC2064
    trap "$cleanup" EXIT
    _rf_build_plan_cancel() {
        trap '' HUP INT TERM
        if ((build_worker > 0)); then
            kill -TERM "$build_worker" 2>/dev/null || true
            wait "$build_worker" 2>/dev/null || true
        fi
        exit 5
    }
    trap _rf_build_plan_cancel HUP INT TERM
    printf 'null\n' > "$work/build-result.json" || return 1
    printf 'null\n' > "$work/packaging-preview.json" || return 1
    printf 'null\n' > "$work/packaging-result.json" || return 1
    printf 'null\n' > "$work/formulas-plan.json" || return 1
    if [[ -n "$packaging_recipe" ]]; then
        # shellcheck source=src/release_packaging_pipeline.sh
        source "$_RELEASE_FINALIZE_ENTRY_DIR/release_packaging_pipeline.sh" || return 3
        _rf_packaging_preview "$packaging_recipe" "$work" || return $?
    fi
    if [[ -n "$build_plan" ]]; then
        # Validate policy syntax above before any expensive builds. The engine
        # still authenticates keys and checks live release policy afterward.
        bash "$_RELEASE_FINALIZE_ENTRY_DIR/release_builds.sh" "${build_inputs[@]}" \
            --output-dir "$build_dir" --jobs "$build_jobs" --dry-run > "$work/build-preview.json" || return $?
        jq -ecs 'if length==1 and (.[0]|.kind=="dsr-release-builds" and .status=="planned" and
            .exit_code==0 and .dry_run==true and .publishable==false)
            then .[0].plan else error("invalid build plan preview") end' \
            "$work/build-preview.json" > "$work/execution-plan.json" || return 7
        if [[ "$update_formulas" == true ]]; then
            _rf_formula_plan "$work/execution-plan.json" "$work/formulas-plan.json" || return $?
        fi
        if [[ -n "$packaging_recipe" ]]; then
            _rf_packaging_contract "$work/execution-plan.json" "$work/packaging-preview.json" || return $?
            _rf_packaging_source_preflight "$work/execution-plan.json" "$packaging_source_repo" "$package" "$work" || return $?
        fi
        if [[ "$dry" == true ]]; then
            jq -cn --args '$ARGS.positional' -- "${forwarded[@]}" > "$work/options.json" || return 1
            jq -cn --slurpfile builds "$work/build-preview.json" --slurpfile options "$work/options.json" \
                --slurpfile formulas "$work/formulas-plan.json" --slurpfile packaging "$work/packaging-preview.json" \
                '{kind:"dsr-release-finalization-result",status:"planned",exit_code:0,dry_run:true,
                  stage:"build-plan",builds:$builds[0],finalization_options:$options[0],policy_verified:false} |
                 if $packaging[0]==null then . else .+{packaging:$packaging[0]} end |
                 if $formulas[0]==null then . else .+{formulas:{status:"planned",plan:$formulas[0]}} end'
            return $?
        fi
        local build_rc=0 build_set_pin
        bash "$_RELEASE_FINALIZE_ENTRY_DIR/release_builds.sh" --plan "$work/execution-plan.json" \
            --output-dir "$build_dir" --jobs "$build_jobs" > "$work/build-result.json" &
        build_worker=$!
        wait "$build_worker" || build_rc=$?
        build_worker=0
        jq -es --argjson rc "$build_rc" 'length==1 and (.[0]|.kind=="dsr-release-builds" and .exit_code==$rc)' \
            "$work/build-result.json" >/dev/null || return 7
        if ((build_rc != 0)); then
            jq -cn --argjson rc "$build_rc" --slurpfile builds "$work/build-result.json" \
                '{kind:"dsr-release-finalization-result",status:(if $rc==1 then "builds_incomplete" else "error" end),
                  exit_code:$rc,dry_run:false,stage:"build",builds:$builds[0]}'
            return "$build_rc"
        fi
        jq -es --arg root "$build_dir" --slurpfile preview "$work/build-preview.json" '
            length==1 and (.[0]|.status=="verified" and .publishable==true and .dry_run==false and
                .plan_sha256==$preview[0].plan_sha256 and .build_set==($root+"/build-set.json") and
                .bundle.status=="verified" and .bundle.targets==$preview[0].plan.required_targets and
                (.build_set_sha256|type=="string" and test("^[0-9a-f]{64}$")))' \
            "$work/build-result.json" >/dev/null || return 7
        build_set_pin=$(jq -r .build_set_sha256 "$work/build-result.json") || return 1
        [[ "$(_slsa_sha256 "$build_dir/build-set.json")" == "$build_set_pin" ]] || return 7
        canonical=$(_rb_plan "$build_dir/build-set.json") || return $?
        [[ "$(_slsa_sha256 "$build_dir/build-set.json")" == "$build_set_pin" ]] || return 7
        _rf_build_plan_selection_matches "$work/execution-plan.json" "$canonical" || return $?
    else
        canonical=$(_rb_plan "$plan") || return $?
    fi
    printf '%s\n' "$canonical" > "$work/plan.json" || return 1
    if [[ "$update_formulas" == true && -z "$build_plan" ]]; then
        _rf_formula_plan "$work/plan.json" "$work/formulas-plan.json" || return $?
    fi
    if [[ -n "$packaging_recipe" ]]; then
        _rf_packaging_contract "$work/plan.json" "$work/packaging-preview.json" || return $?
        if [[ -z "$build_plan" ]]; then
            _rf_packaging_source_preflight "$work/plan.json" "$packaging_source_repo" "$package" "$work" || return $?
        fi
    fi
    local repo tag sha tool pin rc=0 result
    repo=$(jq -r .repo "$work/plan.json") || return 1
    tag=$(jq -r .tag "$work/plan.json") || return 1
    sha=$(jq -r .source_sha "$work/plan.json") || return 1
    tool=$(jq -r .tool "$work/plan.json") || return 1
    # --tool belongs to downstream dispatch in the existing engine, not its
    # generic release interface. Supplying it without dispatch is an error.
    [[ -z "$dispatch" ]] || forwarded+=(--tool "$tool")
    collect_args=(--plan "$work/plan.json" --output-dir "$bundle")
    if [[ "$dry" == true ]]; then
        release_bundle "${collect_args[@]}" --dry-run > "$work/collection.json" || return $?
        jq -cn --args '$ARGS.positional' -- "${forwarded[@]}" > "$work/options.json" || return 1
        jq -cn --slurpfile collection "$work/collection.json" --slurpfile options "$work/options.json" \
            --slurpfile formulas "$work/formulas-plan.json" --slurpfile packaging "$work/packaging-preview.json" \
            '{kind:"dsr-release-finalization-result",status:"planned",exit_code:0,dry_run:true,
              stage:"build-set-plan",bundle:$collection[0],finalization_options:$options[0],
              policy_verified:false} | if $packaging[0]==null then . else .+{packaging:$packaging[0]} end |
                 if $formulas[0]==null then . else .+{formulas:{status:"planned",plan:$formulas[0]}} end'
        return $?
    fi
    release_bundle "${collect_args[@]}" > "$work/collection.json" || rc=$?
    if ((rc != 0)); then
        if [[ "$rc" == 1 ]] && jq -es 'length==1 and (.[0]|.kind=="dsr-release-bundle" and
            .status=="incomplete" and .publishable==false)' "$work/collection.json" >/dev/null 2>&1; then
            jq -cn --slurpfile bundle "$work/collection.json" \
                '{kind:"dsr-release-finalization-result",status:"waiting_for_builds",exit_code:1,
                  dry_run:false,stage:"collection",bundle:$bundle[0]}'
        fi
        return "$rc"
    fi
    pin=$(_slsa_sha256 "$work/plan.json") || return $?
    jq -es --arg output "$bundle" --arg pin "$pin" --slurpfile plan "$work/plan.json" '
        length==1 and (.[0]|.kind=="dsr-release-bundle" and .status=="verified" and
            .exit_code==0 and .publishable==true and .plan_sha256==$pin and
            .targets==$plan[0].required_targets and .manifest==($output+"/release/build-manifest.json") and
            .artifacts_dir==($output+"/release/artifacts") and (.manifest_sha256|test("^[0-9a-f]{64}$")))' \
        "$work/collection.json" >/dev/null || return 7
    pin=$(jq -r .manifest_sha256 "$work/collection.json") || return 1
    [[ "$(_slsa_sha256 "$bundle/release/build-manifest.json")" == "$pin" ]] || return 7
    selected_manifest="$bundle/release/build-manifest.json"
    selected_artifacts="$bundle/release/artifacts"
    selected_pin="$pin"
    if [[ -n "$packaging_recipe" ]]; then
        bash "$_RELEASE_FINALIZE_ENTRY_DIR/release_packaging.sh" --recipe "$work/packaging-recipe.json" \
            --manifest "$selected_manifest" --manifest-sha256 "$pin" --artifacts-dir "$selected_artifacts" \
            --output-dir "$package" --repo "$repo" --tag "$tag" --sha "$sha" \
            "${packaging_args[@]}" > "$work/packaging-result.json" &
        build_worker=$!
        wait "$build_worker" || rc=$?
        build_worker=0
        if ((rc != 0)); then
            jq -es --argjson rc "$rc" 'length==1 and (.[0]|.kind=="dsr-release-packaging" and
                .status=="error" and .publishable==false and .exit_code==$rc)' \
                "$work/packaging-result.json" >/dev/null || return 7
            jq -cn --argjson rc "$rc" --slurpfile bundle "$work/collection.json" \
                --slurpfile packaging "$work/packaging-result.json" --slurpfile builds "$work/build-result.json" \
                '{kind:"dsr-release-finalization-result",status:"error",exit_code:$rc,dry_run:false,
                  stage:"packaging",bundle:$bundle[0],packaging:$packaging[0]} |
                 if $builds[0]==null then . else .+{builds:$builds[0]} end'
            return "$rc"
        fi
        _rf_packaging_handoff "$package" "$pin" "$work/plan.json" "$work" || return $?
        selected_manifest="$package/release/build-manifest.json"
        selected_artifacts="$package/release/artifacts"
        selected_pin=$(jq -r .manifest_sha256 "$work/packaging-result.json") || return 1
    fi
    # All previous signing, source, draft-creation, upload, promotion and outbox
    # gates run in the shared engine, including explicit provenance admission.
    # Never infer --promote or signing.
    release_finalize "$selected_artifacts" --repo "$repo" --tag "$tag" --sha "$sha" \
        --upload-payloads --build-manifest "$selected_manifest" --build-manifest-sha256 "$selected_pin" \
        "${forwarded[@]}" > "$work/finalization.json" || rc=$?
    jq -es --argjson rc "$rc" --argjson local_only "$prepare_only" --argjson latest "$make_latest" --arg pin "$selected_pin" --arg dir "$integrity" '
        length==1 and (.[0]|.kind=="dsr-release-finalization-result" and .exit_code==$rc and
            (if $rc!=0 then true elif $local_only then
                .status=="prepared" and .stage=="signatures" and .dry_run==false and
                .build_manifest_sha256==$pin and .integrity_dir==$dir and (.integrity_documents|type=="array" and length>0)
             elif $latest then (.status=="published" or .status=="complete") and .make_latest==true and
                .verification.release.draft==false and .verification.release.prerelease==false
             else (.status=="ready" or .status=="published" or .status=="complete") end))' \
        "$work/finalization.json" >/dev/null || return 7
    [[ "$(_slsa_sha256 "$bundle/release/build-manifest.json")" == "$pin" ]] || return 7
    [[ "$(_slsa_sha256 "$selected_manifest")" == "$selected_pin" ]] || return 7
    result=$(jq -c --slurpfile bundle "$work/collection.json" --slurpfile builds "$work/build-result.json" \
        --slurpfile packaging "$work/packaging-result.json" \
        '.+{bundle:$bundle[0]} | (if $builds[0]==null then . else .+{builds:$builds[0]} end) |
         if $packaging[0]==null then . else .+{packaging:$packaging[0]} end' "$work/finalization.json") || return 1
    if [[ "$update_formulas" == true && "$rc" == 0 ]]; then
        local formulas formula_rc=0 publication_status
        publication_status=$(jq -er .status "$work/finalization.json") || return 4
        if [[ "$publication_status" == ready ]]; then
            formulas='{"status":"waiting_for_publication","exit_code":1}'
        else
            formulas=$(_rf_deliver_matrix_formulas "$work/finalization.json" "$bundle" "$work/plan.json" \
                "$(<"$work/formulas-plan.json")" "$selected_pin") || formula_rc=$?
            if ((formula_rc != 0)); then
                formulas=$(jq -nc --argjson code "$formula_rc" '{status:"failed",exit_code:$code,
                    error:"Publication evidence could not be admitted for package delivery"}') || return 1
            fi
        fi
        rc=$(jq -er .exit_code <<< "$formulas") || return 4
        result=$(_rf_set_json formulas "$formulas" <<< "$result") || return 1
        if ((rc != 0)); then
            result=$(jq -c --argjson rc "$rc" '.publication_status=.status|.status="incomplete"|.exit_code=$rc' \
                <<< "$result") || return 1
        fi
    fi
    printf '%s\n' "$result"
    return "$rc"
}

# Share the direct finalizer's process ownership and single-result contract.
# The longer outer grace allows the build controller or the locked publication
# phase to finish draining their own groups before this wrapper can exit.
_rf_build_set_result() {
    local writer="$1"
    shift
    _rf_result build-set 11 "$writer" _rf_build_set_execute "$@"
}

release_finalize_build_set() { _rf_build_set_result cat "$@"; }
release_finalize_build_plan() { _rf_build_set_result cat "$@"; }

_rf_prepared_transfer_result() {
    local writer="$1"
    shift
    # shellcheck source=src/release_prepared_transfer.sh
    source "$_RELEASE_FINALIZE_ENTRY_DIR/release_prepared_transfer.sh" || return 3
    case "$1" in
        --export-prepared) _rf_result prepared-export 8 "$writer" _rf_export_prepared "$@" ;;
        --import-prepared) _rf_result prepared-import 8 "$writer" _rf_import_prepared "$@" ;;
        *) return 4 ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    case "${1:-}" in
        --help|-h|'')
            bash "$_RELEASE_FINALIZE_ENTRY_DIR/release_finalize_core.sh" --help || exit $?
            printf '\n%s\n' 'Build set: --build-set PLAN.json --bundle-dir DIR [existing finalizer policy options]' \
                'Collect the complete pinned target matrix before any release API call; retry resumes verified imports.' \
                'Identity, manifest and --upload-payloads come from the plan. Signing and --promote remain explicit.'
            printf '%s\n' 'Add --packaging-recipe RECIPE.json to either mode to package before signing and finalization.'
            printf '%s\n' 'Recipes with source_files or source_file also need --packaging-source-repo CHECKOUT for initial packaging.' \
                'Companion Git objects are checked before builders start; completed packages can reverify offline.'
            printf '%s\n' 'Signed transfer: --export-prepared FILE.zip --prepared-receipt FILE --receipt-sha256 HEX --build-manifest FILE --artifacts DIR --integrity-dir DIR --public-key FILE' \
                'Receive locally: --import-prepared FILE.zip --archive-sha256 HEX --receipt-sha256 HEX --public-key FILE --inputs-dir DIR [--dry-run]'
            printf '\n%s\n' 'Build plan: --build-plan PLAN.json [--add-plan PLAN.json ...] --build-dir DIR [--build-jobs N] [finalizer policy options]' \
                'Execute native/xwin jobs, retain completed checkpoints, assemble every target, then finalize.' ;;
        --export-prepared|--import-prepared) _rf_prepared_transfer_result cat "$@"; exit $? ;;
        --build-set|--build-plan) _rf_build_set_result cat "$@"; exit $? ;;
        *) release_finalize "$@"; exit $? ;;
    esac
fi
