#!/usr/bin/env bash
# SLSA v1 statements for DSR artifacts. A local statement is a claim, not
# authenticated provenance or a SLSA build-level certification. Verification
# without a trust key checks structure, named bytes and requested policy only.
# Sourceable API: slsa_generate, slsa_generate_batch, slsa_verify,
# slsa_generate_json. Build timestamps are omitted unless backed by evidence.

_SLSA_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=src/platforms.sh
source "$_SLSA_DIR/platforms.sh" || { return 3 2>/dev/null || exit 3; }

# shellcheck disable=SC2034 # spec version constant for scripts that source this module
SLSA_SPEC_VERSION="1.0"
SLSA_BUILDER_ID="${SLSA_BUILDER_ID:-https://github.com/Dicklesworthstone/doodlestein_self_releaser}"

_slsa_log() { printf '[slsa] %s\n' "$*" >&2; }
_slsa_text() { [[ -n "$1" && "$1" != *[[:cntrl:]]* ]]; }
_slsa_name() {
    _slsa_text "$1" && [[ "$1" != . && "$1" != .. && "$1" != */* &&
        "$1" != *\\* && "$1" != *:* && "$1" != -* ]]
}
_slsa_sha256() {
    local file="$1" digest
    [[ -f "$file" && ! -L "$file" ]] || return 4
    if command -v sha256sum >/dev/null 2>&1; then
        digest=$(sha256sum < "$file") || return 1
    elif command -v shasum >/dev/null 2>&1; then
        digest=$(shasum -a 256 < "$file") || return 1
    else
        return 3
    fi
    digest="${digest%% *}"
    [[ "$digest" =~ ^[0-9a-f]{64}$ && -f "$file" && ! -L "$file" ]] || return 1
    printf '%s\n' "$digest"
}
_slsa_git() (
    unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE
    unset GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
    unset GIT_CONFIG GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT
    export GIT_NO_REPLACE_OBJECTS=1 GIT_OPTIONAL_LOCKS=0
    git -c core.fsmonitor=false "$@"
)

# An explicit checkout is authoritative: never fall through to DSR's PWD or
# another repository when it is missing. This is an observation of a checkout,
# not evidence that an arbitrary pre-existing artifact was built from it.
_slsa_source() {
    local repo_path="$1" uri commit ref dirty=false rc=0
    if [[ -z "$repo_path" ]]; then printf '{}\n'; return 0; fi
    command -v git >/dev/null 2>&1 || return 3
    [[ -d "$repo_path" ]] || return 4
    [[ "$(_slsa_git -C "$repo_path" rev-parse --is-inside-work-tree 2>/dev/null)" == true ]] || return 4
    uri=$(_slsa_git -C "$repo_path" config --get remote.origin.url) || return 4
    # Never put credentials, query parameters or fragments from a clone URL
    # into a public attestation. HTTPS and conventional SSH clone URLs work.
    _slsa_text "$uri" || return 4
    case "$uri" in
        https://*) [[ "${uri#https://}" != *@* && "$uri" != *\?* && "$uri" != *\#* ]] || return 4 ;;
        git@*:*|ssh://git@*) ;;
        *) _slsa_log 'Source origin must be a credential-free HTTPS or git SSH URL'; return 4 ;;
    esac
    [[ "$uri" != *[[:space:]]* ]] || return 4
    commit=$(_slsa_git -C "$repo_path" rev-parse --verify 'HEAD^{commit}') || return 4
    [[ "$commit" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || return 4
    if ! ref=$(_slsa_git -C "$repo_path" symbolic-ref -q HEAD); then ref="$commit"; fi
    _slsa_text "$ref" || return 4
    _slsa_git -C "$repo_path" diff --no-ext-diff --quiet HEAD -- || rc=$?
    case "$rc" in 0) ;; 1) dirty=true ;; *) return 4 ;; esac
    jq -nc --arg repository "$uri" --arg commit "$commit" --arg ref "$ref" --argjson dirty "$dirty" \
        '{repository:$repository,commit:$commit,ref:$ref,tracked_dirty:$dirty}'
}

# DSR's release profile requires unique safe basenames and SHA256 subjects.
# Other producers may use broader in-toto descriptors; this is not a generic
# verifier for every in-toto predicate/profile. Unknown extension fields remain
# allowed. Validate values BEFORE reading them through shell substitution.
_slsa_validate() {
    jq -e -s '
        def text: type == "string" and length > 0 and (test("[\u0000-\u001f\u007f]") | not);
        def name: text and . != "." and . != ".." and
            (test("[/\\\\:]") | not) and (startswith("-") | not);
        def sha: type == "string" and test("^[0-9a-f]{64}$") and length == 64;
        def object_or_empty: . == null or type == "object";
        length == 1 and (.[0] |
            type == "object" and ._type == "https://in-toto.io/Statement/v1" and
            .predicateType == "https://slsa.dev/provenance/v1" and
            (.subject | type == "array" and length > 0 and
                all(.[]; type == "object" and (.name | name) and (.digest.sha256 | sha))) and
            ((.subject | map(.name) | unique | length) == (.subject | length)) and
            (.predicate | type == "object") and
            (.predicate.buildDefinition | type == "object" and (.buildType | text) and
                (.externalParameters | object_or_empty) and (.internalParameters | object_or_empty) and
                ((.resolvedDependencies // []) | type == "array" and all(.[]; type == "object"))) and
            (.predicate.runDetails | type == "object" and (.builder | type == "object" and (.id | text)) and
                (.metadata | object_or_empty)))
    ' "$1" >/dev/null 2>&1
}

# slsa_verify artifact [statement] [--builder ID] [--build-type URI]
#   [--source-repository URI --source-commit SHA] [--invocation-id ID]
#   [--public-key trusted.pub [--signature statement.minisig]]
# A multi-subject statement is supported, but this call checks ONLY the named
# artifact. Neither matching bytes nor self-declared builder IDs authenticate it.
slsa_verify() {
    local artifact="${1:-}" provenance='' builder='' build_type='' repository='' commit='' invocation=''
    local public_key='' signature=''
    [[ $# -ge 1 ]] || return 4
    shift
    if [[ $# -gt 0 && "$1" != --* ]]; then provenance="$1"; shift; fi
    while (($#)); do
        [[ $# -ge 2 && -n "$2" ]] || return 4
        case "$1" in
            --builder) builder="$2" ;;
            --build-type) build_type="$2" ;;
            --source-repository) repository="$2" ;;
            --source-commit) commit="$2" ;;
            --invocation-id) invocation="$2" ;;
            --public-key) public_key="$2" ;;
            --signature) signature="$2" ;;
            *) return 4 ;;
        esac
        _slsa_text "$2" || return 4
        shift 2
    done
    if [[ -n "$repository" || -n "$commit" ]]; then
        [[ -n "$repository" && "$commit" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || return 4
    fi
    # Trust belongs to an externally selected signer/builder pair, never to a
    # key or builder copied out of the statement being verified.
    [[ -z "$public_key" || -n "$builder" ]] || return 4
    [[ -z "$signature" || -n "$public_key" ]] || return 4
    provenance="${provenance:-$artifact.intoto.jsonl}"
    command -v jq >/dev/null 2>&1 || return 3
    [[ -f "$provenance" && ! -L "$provenance" && -s "$provenance" ]] || return 1
    _slsa_name "${artifact##*/}" || return 4
    local digest proof_digest
    digest=$(_slsa_sha256 "$artifact") || return $?
    proof_digest=$(_slsa_sha256 "$provenance") || return $?
    if [[ -n "$public_key" ]]; then
        _slsa_authenticate "$provenance" "$public_key" "${signature:-$provenance.minisig}" || return $?
    fi
    _slsa_validate "$provenance" || { _slsa_log 'Invalid or ambiguous SLSA statement'; return 1; }
    jq -e --arg name "${artifact##*/}" --arg sha "$digest" --arg builder "$builder" \
        --arg type "$build_type" --arg repo "$repository" --arg commit "$commit" --arg invocation "$invocation" '
        ([.subject[] | select(.name == $name and .digest.sha256 == $sha)] | length) == 1 and
        ($builder == "" or .predicate.runDetails.builder.id == $builder) and
        ($type == "" or .predicate.buildDefinition.buildType == $type) and
        ($invocation == "" or .predicate.runDetails.metadata.invocationId == $invocation) and
        ($repo == "" or (.predicate.buildDefinition.externalParameters.repository == $repo and
            ([.predicate.buildDefinition.resolvedDependencies[]? |
              select(.uri == $repo)] | length) == 1 and
            ([.predicate.buildDefinition.resolvedDependencies[]? |
              select(.uri == $repo and .digest.gitCommit == $commit)] | length) == 1))
    ' "$provenance" >/dev/null 2>&1 || { _slsa_log 'Artifact identity or provenance policy mismatch'; return 1; }
    [[ "$(_slsa_sha256 "$artifact")" == "$digest" &&
       "$(_slsa_sha256 "$provenance")" == "$proof_digest" ]] || return 1
    if [[ -n "$public_key" ]]; then
        _slsa_log 'Named artifact and policy match the trusted signer/builder pair'
    else
        _slsa_log 'Named artifact and statement policy match (signer not authenticated)'
    fi
}

# Authenticate the statement, not just the release artifact. Pin the public
# key token before invoking Minisign, and bind verification to stable proof
# and signature bytes. Standard two-line Minisign public-key files only.
_slsa_authenticate() {
    local proof="$1" public_key="$2" signature="$3" token before sig_before key_before
    command -v minisign >/dev/null 2>&1 || return 3
    [[ -s "$public_key" && -s "$signature" ]] || return 1
    before=$(_slsa_sha256 "$proof") || return $?
    sig_before=$(_slsa_sha256 "$signature") || return $?
    key_before=$(_slsa_sha256 "$public_key") || return $?
    token=$(sed -n '2{s/\r$//;p;}' "$public_key") || return 4
    [[ "$token" =~ ^[A-Za-z0-9+/]{56}$ ]] || return 4
    minisign -V -H -q -P "$token" -m "$proof" -x "$signature" >/dev/null 2>&1 || {
        _slsa_log 'Provenance signature verification failed'; return 1;
    }
    [[ "$(_slsa_sha256 "$proof")" == "$before" &&
       "$(_slsa_sha256 "$signature")" == "$sig_before" &&
       "$(_slsa_sha256 "$public_key")" == "$key_before" ]] || return 1
}

# --repo-path is optional and records only a post-build checkout observation.
# Use manifest-backed generation for actual recorded build inputs and times.
# Never replace an existing statement: it may already have a detached signature.
slsa_generate() (
    local artifact="${1:-}" output='' builder="$SLSA_BUILDER_ID" build_type=dsr-local
    local invocation='' repo_path='' source_info digest statement work now previous
    [[ $# -ge 1 ]] || return 4
    shift
    while (($#)); do
        [[ $# -ge 2 && -n "$2" ]] || return 4
        case "$1" in
            --builder|-b) builder="$2" ;;
            --output|-o) output="$2" ;;
            --build-type) build_type="$2" ;;
            --invocation-id) invocation="$2" ;;
            --repo-path) repo_path="$2" ;;
            *) return 4 ;;
        esac
        shift 2
    done
    command -v jq >/dev/null 2>&1 || return 3
    _slsa_text "$builder" && _slsa_name "$build_type" && _slsa_name "${artifact##*/}" || return 4
    [[ -z "$invocation" ]] || _slsa_text "$invocation" || return 4
    output="${output:-$artifact.intoto.jsonl}"
    _slsa_name "${output##*/}" || return 4
    [[ ! -L "$output" && ( ! -e "$output" || -f "$output" ) && ! "$output" -ef "$artifact" ]] || return 4
    local parent
    parent=$(dirname "$output")
    [[ -d "$parent" && ! -L "$parent" ]] || return 4
    digest=$(_slsa_sha256 "$artifact") || return $?
    source_info=$(_slsa_source "$repo_path") || return $?
    now=$(date -u +'%Y-%m-%dT%H:%M:%SZ') || return 1
    # These are observation timestamps, not invented build start/finish times.
    statement=$(jq -nc --arg name "${artifact##*/}" --arg sha "$digest" --arg builder "$builder" \
        --arg type "$build_type" --arg invocation "$invocation" --arg now "$now" --argjson source "$source_info" '
        {_type:"https://in-toto.io/Statement/v1", predicateType:"https://slsa.dev/provenance/v1",
         subject:[{name:$name,digest:{sha256:$sha}}],
         predicate:{buildDefinition:{
             buildType:("https://github.com/Dicklesworthstone/doodlestein_self_releaser/buildtype/"+$type),
             externalParameters:(if $source == {} then {} else {repository:$source.repository,ref:$source.ref} end),
             internalParameters:{},
             resolvedDependencies:(if $source == {} then [] else [{uri:$source.repository,digest:{gitCommit:$source.commit}}] end)},
             runDetails:{builder:{id:$builder},metadata:(if $invocation == "" then {} else {invocationId:$invocation} end)}},
         dsr_evidence:{kind:"post-build-observation",observedOn:$now,source:$source}}
    ') || return 1
    if [[ -f "$output" ]]; then
        previous=$(_slsa_sha256 "$output") || return $?
        slsa_verify "$artifact" "$output" --builder "$builder" || return $?
        jq -e --argjson candidate "$statement" '
            .subject == $candidate.subject and .predicate == $candidate.predicate and
            .dsr_evidence.kind == $candidate.dsr_evidence.kind and
            .dsr_evidence.source == $candidate.dsr_evidence.source
        ' "$output" >/dev/null 2>&1 || { _slsa_log 'Existing provenance conflicts; leaving it unchanged'; return 2; }
        [[ "$(_slsa_sha256 "$output")" == "$previous" ]] || return 1
    else
        [[ ! -e "$output.minisig" && ! -L "$output.minisig" ]] || return 2
        umask 077
        work=$(mktemp -d "$parent/.dsr-provenance.XXXXXXXX") || return 1
        trap 'rm -f -- "$work/statement"; rmdir -- "$work" 2>/dev/null || true' EXIT
        trap 'exit 5' HUP INT TERM
        printf '%s\n' "$statement" > "$work/statement" || return 1
        _slsa_validate "$work/statement" || return 1
        [[ "$(_slsa_sha256 "$artifact")" == "$digest" &&
           "$(_slsa_source "$repo_path")" == "$source_info" ]] || return 1
        chmod 644 "$work/statement" || return 1
        ln -- "$work/statement" "$output" || return 2
        [[ ! -L "$output" && "$output" -ef "$work/statement" ]] || return 1
        slsa_verify "$artifact" "$output" --builder "$builder" || return $?
        cmp -s "$work/statement" "$output" || return 1
    fi
    [[ "$(_slsa_sha256 "$artifact")" == "$digest" &&
       "$(_slsa_source "$repo_path")" == "$source_info" ]] || return 1
    _slsa_log "Statement ready: $output (post-build observation, not authenticated)"
    printf '%s\n' "$output"
)

# Preserve per-file statement API while checking existing proofs, enumeration
# failures and the full selected set. Already completed proofs are not deleted
# after a later failure; publication across multiple files is NOT atomic.
slsa_generate_batch() (
    local dir="${1:-}" file name listing before after failed=0
    [[ $# -ge 1 && -d "$dir" && ! -L "$dir" ]] || return 4
    shift
    local -a args=("$@") files=() digests=()
    # Validate flags before touching any artifact, including empty selections.
    while (($#)); do
        [[ $# -ge 2 && -n "$2" ]] || return 4
        case "$1" in --builder|-b|--repo-path|--build-type|--invocation-id) ;; *) return 4 ;; esac
        shift 2
    done
    listing=$(mktemp "${TMPDIR:-/tmp}/dsr-provenance-list.XXXXXXXX") || return 1
    trap 'rm -f -- "$listing"' EXIT
    trap 'exit 5' HUP INT TERM
    find "$dir" -mindepth 1 -maxdepth 1 -print0 > "$listing" || return 1
    while IFS= read -r -d '' file; do
        [[ ! -d "$file" || -L "$file" ]] || continue
        name="${file##*/}"
        case "$name" in
            *.txt|*.json|*.yaml|*.yml|*.md|*.sha256|*.sha512|*.md5|*.minisig|*.sig|*.asc|*.intoto.jsonl|*.sbom.*) continue ;;
        esac
        _slsa_name "$name" || return 4
        before=$(_slsa_sha256 "$file") || return $?
        files+=("$file"); digests+=("$before")
    done < "$listing"
    [[ ${#files[@]} -gt 0 ]] || return 7
    local i
    for ((i=0; i<${#files[@]}; i++)); do
        if ! slsa_generate "${files[i]}" "${args[@]}" >/dev/null; then failed=1; fi
    done
    for ((i=0; i<${#files[@]}; i++)); do
        after=$(_slsa_sha256 "${files[i]}") || return $?
        [[ "$after" == "${digests[i]}" ]] || return 1
        slsa_verify "${files[i]}" || failed=1
    done
    return "$failed"
)

# Keep logs on stderr and propagate generation status, not jq's successful exit.
slsa_generate_json() {
    command -v jq >/dev/null 2>&1 || return 3
    local start status=0 output='' duration
    start=$(date +%s) || return 1
    output=$(slsa_generate "$@") || status=$?
    duration=$(($(date +%s) - start))
    jq -nc --arg artifact "${1:-}" --arg output "$output" --argjson code "$status" --argjson duration "$duration" '
        {artifact:$artifact,status:(if $code == 0 then "success" else "error" end),exit_code:$code,
         output_file:(if $code == 0 then $output else null end),
         error:(if $code == 0 then null else "provenance generation failed" end),
         authenticated:false,duration_seconds:$duration}' || return 1
    return "$status"
}

# Manifest schema 1.0.0 records commit/ref but not repository ownership. The
# producer must supply owner/repo explicitly; never infer it from PWD, a file
# path or a tool name. The signer is responsible for this binding's accuracy.
_slsa_repository() {
    [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*$ &&
       "$1" != *..* ]] || return 4
    printf 'https://github.com/%s\n' "$1"
}

# Map a complete successful DSR manifest to a deterministic multi-subject
# statement. This validates the fields used by this profile, not every future
# extension in schemas/manifest.json. No arbitrary embedded paths are read.
# Also used by payload publication and signature preparation: a successful
# diagnostic build is not a release. Check explicit purpose/coverage/repository
# declarations here so the direct finalizer cannot bypass the bundle's gates.
_slsa_manifest_statement() {
    local manifest="$1" repository="$2" builder="$3" digest statement
    repository=$(_slsa_repository "$repository") || return $?
    _slsa_text "$builder" || return 4
    digest=$(_slsa_sha256 "$manifest") || return $?
    statement=$(jq -ceS -s --arg repo "$repository" --arg builder "$builder" --arg digest "$digest" \
        --arg platform_pattern "$(dsr_platform_pattern)" '
        def text: type == "string" and length > 0 and (test("[\u0000-\u001f\u007f]") | not);
        def name: text and test("^[A-Za-z0-9][A-Za-z0-9._+\\-]*$") and (contains("..") | not);
        def sha: type == "string" and length == 64 and test("^[0-9a-f]{64}$");
        def commit: type == "string" and length == 40 and test("^[0-9a-f]{40}$") and . != ("0" * 40);
        def count: type == "number" and floor == . and . >= 0 and . <= 9007199254740991;
        def target: text and test($platform_pattern);
        def triple: text and test("^[A-Za-z0-9][A-Za-z0-9._+\\-]*$") and (contains("..") | not);
        def optional_triple: . == null or triple;
        # Native manifests use this exact non-platform identity for shared
        # payloads. They remain full subjects, never synthetic compiler tasks.
        # Match the manifest schema: even a null target_triple is forbidden.
        def artifact_target:
            if .target == "additional" then (has("target_triple") | not)
            else (.target | target) and (.target_triple | optional_triple) end;
        # This is a selector-consistency check on producer observations. The
        # pinned builder must still verify the complete SDK inventory and tool
        # bytes; a path record alone does not qualify compiler execution.
        def pinned_xwin_sdk_selection:
            . as $e | .selected_sdk as $s |
            ($s | type == "object") and $s.schema_version == 1 and
            $s.kind == "dsr-xwin-sdk-selection" and
            ($s.manifest_sha256 | sha) and
            $s.manifest_sha256 == $e.toolchain.manifest_sha256 and
            $s.target == $e.target_triple and $s.target == $e.toolchain.target and
            $s.target == $e.toolchain.inputs.target and
            (if $s.target == "x86_64-pc-windows-msvc" then $e.target == "windows/amd64"
             elif $s.target == "aarch64-pc-windows-msvc" then $e.target == "windows/arm64"
             else false end) and
            ($s.view | text and startswith("/") and endswith("/" + $s.manifest_sha256)) and
            ($s.cache_dir | text and startswith("/")) and
            $s.sysroot == ($s.view + "/sysroot") and
            $s.sysroot_link == ($s.cache_dir + "/windows-msvc-sysroot") and
            $s.environment == ($e.build_influence_env | {
                XWIN_CACHE_DIR,XWIN_CROSS_COMPILER,XWIN_MSVC_SYSROOT_DOWNLOAD_URL,CFLAGS,CXXFLAGS,LIB}) and
            $s.environment.XWIN_CACHE_DIR == $s.cache_dir and
            $s.environment.XWIN_CROSS_COMPILER == "clang" and
            ($s.environment.XWIN_MSVC_SYSROOT_DOWNLOAD_URL | text) and
            $s.environment.XWIN_MSVC_SYSROOT_DOWNLOAD_URL == $e.toolchain.inputs.sysroot.url and
            $s.environment.CFLAGS == ("-nobuiltininc -I " + $s.view + "/include") and
            $s.environment.CXXFLAGS == $s.environment.CFLAGS and
            $s.environment.LIB == ($s.view + "/lib") and
            ($e.toolchain.files | type == "array" and length > 0);
        # The bundle producer qualifies tag refs; native receipts can retain
        # the equivalent short spelling. Do not rewrite the original receipt
        # or equate refs/heads/* with tags. The source commit still must match.
        def tag_ref: if type == "string" then ltrimstr("refs/tags/") else . end;
        def release_eligible:
            (if has("build_purpose") then .build_purpose == "release" else true end) and
            (if has("publishable") then .publishable == true else true end);
        def repository_matches:
            text and (. == $repo or . == ($repo | ltrimstr("https://github.com/")));
        def timestamp: text and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$") and
            (. as $s | try (fromdateiso8601 | todateiso8601 == $s) catch false);
        if length == 1 then .[0] else error("expected one build manifest") end |
        if type != "object" or .schema_version != "1.0.0" or .status != "success" or
           (.tool | name | not) or (.version | text | not) or (.run_id | text | not) or
           (.built_at | timestamp | not) or (.source | type != "object") or
           (.source.git_sha | commit | not) or (.source.git_ref | text | not) or
           (.source.dependencies | type != "array" or
               (all(.[]; type == "object" and (.relative_path | name) and (.git_sha | commit)) | not))
        then error("incomplete or unsuccessful build manifest") else . end |
        if (release_eligible | not)
        then error("build is not publishable release output") else . end |
        if (.source | has("repository")) and (.source.repository | repository_matches | not)
        then error("recorded source repository differs from selected release") else . end |
        if (.bundle_evidence? | type) == "object" and
           .bundle_evidence.kind == "manifest-bound-build-set" and
           (.bundle_evidence.repo | repository_matches | not)
        then error("recorded bundle repository differs from selected release") else . end |
        if (.artifacts | type != "array" or length == 0 or
            (all(.[]; type == "object" and (.name | name) and (.sha256 | sha) and
                release_eligible and
                artifact_target and (.size_bytes | count and . > 0) and
                (.archive_format | . == "tar.gz" or . == "tar.xz" or . == "zip" or . == "binary" or . == "none")) | not))
        then error("invalid artifact records") else . end |
        (.artifacts | map(select(.target != "additional"))) as $platform_artifacts |
        if ($platform_artifacts | length) == 0
        then error("release has no platform payloads") else . end |
        ($platform_artifacts | map(.target) | unique) as $targets |
        if has("requested_targets") and
           (.requested_targets | type != "array" or length == 0 or
               (all(.[]; target) | not) or (sort != $targets))
        then error("release does not cover its exact requested target matrix") else . end |
        # Variant-sharded build sets pin the complete ABI matrix separately
        # from routing platforms. Keep that selection enforceable by every
        # downstream publisher using this profile, not just the collector.
        ([$platform_artifacts[] | {target,target_triple}] | unique | sort_by(.target,.target_triple)) as $variants |
        if has("required_variants") and
           (.required_variants | type != "array" or length == 0 or length > 256 or
               (all(.[]; type == "object" and keys == ["target","target_triple"] and
                   (.target | target) and (.target_triple | triple and length <= 128)) | not) or
               (length != (unique | length)) or
               (sort_by(.target,.target_triple) != $variants))
        then error("release does not cover its exact required variant matrix") else . end |
        .artifacts as $artifacts |
        if has("required_assets") and
           (.required_assets | type != "array" or length == 0 or length > 256 or
               (all(.[]; type == "object" and (del(.target_triple) | keys) == ["archive_format","name","target"] and
                   (.name | name and length <= 128) and artifact_target and
                   (if has("target_triple") then (.target_triple | triple and length <= 128) else true end) and
                   (.archive_format | . == "tar.gz" or . == "tar.xz" or . == "zip" or . == "binary" or . == "none")) | not) or
               ((map(.name | ascii_downcase) | unique | length) != length) or
               ((map({name,target,archive_format}) | sort_by(.name)) !=
                    ($artifacts | map({name,target,archive_format}) | sort_by(.name))) or
               any(.[] | select(has("target_triple")); . as $required |
                   (any($artifacts[]; .name == $required.name and .target_triple == $required.target_triple) | not)))
        then error("release does not cover its exact required asset contract") else . end |
        # A platform is a routing identity, not a compiler task. Native GNU
        # and musl tasks share a platform; aliases share a task. Do not infer
        # additional successful builds from filenames or summary counts.
        (.build_environments // []) as $environments |
        .source as $source |
        ((.bundle_evidence | type)=="object" and .bundle_evidence.asset_partitioned==true) as $named |
        if has("build_environments") and (.build_environments | type != "array" or
            (all(.[]; type == "object" and (.target | target) and
                (.target_triple | optional_triple) and
                (.target as $t | $targets | index($t) != null)) | not) or
            ((map([(if $named then .component_id else null end),.target,.target_triple // ""]) | unique | length) != length))
        then error("invalid build environment coverage") else . end |
        # Retain the existing optional legacy environment contract. When a
        # receipt does declare compiler/source selectors, they cannot disagree
        # with the manifest or its selected variant. Private values stay out
        # of the public statement; the manifest digest binds the full receipt.
        if any($environments[];
            . as $e |
            (.build_influence_env != null and (.build_influence_env | type != "object")) or
            (.cargo_isolation != null and (.cargo_isolation | type != "object")) or
            ([.build_influence_env.DSR_RELEASE_GIT_SHA] | any(.[]; . != null and . != $source.git_sha)) or
            ([.build_influence_env.DSR_RELEASE_GIT_REF] |
                any(.[]; . != null and (tag_ref != ($source.git_ref | tag_ref)))) or
            ($e.target_triple != null and
                ([.build_influence_env.CARGO_BUILD_TARGET, .build_influence_env.DSR_TARGET_TRIPLE,
                  .cargo_isolation.toolchain.target_triple] |
                 any(.[]; . != null and . != $e.target_triple))))
        then error("build environment contradicts source or compiler identity") else . end |
        if any($environments[] | select(.method == "pinned-cargo-xwin");
            (pinned_xwin_sdk_selection | not))
        then error("pinned xwin environment lacks matching compiler-selected SDK observations") else . end |
        def build_tasks($payloads; $receipts):
            ($payloads | group_by(.target) | map(
            .[0].target as $platform |
            (map(.target_triple // "") | unique) as $triples |
            [$receipts[] | select(.target == $platform)] as $receipts |
            if ($triples | length) > 1 then
                if ($triples | index("")) != null then
                    error("variant artifact lacks an explicit compiler identity")
                elif ($receipts | length) == 1 and $receipts[0].method == "act" and
                     $receipts[0].target_triple == null then
                    # One workflow may produce several ABIs. This is one act
                    # task, not invented native compiler execution evidence.
                    [{target:$platform}]
                elif ($receipts | length) == ($triples | length) and
                     all($receipts[]; (.method == "native" or .method == "pinned-cargo-xwin") and
                         (.target_triple | triple)) and
                     ($receipts | map(.target_triple) | sort) == $triples then
                    $triples | map({target:$platform,target_triple:.})
                else error("native variants lack exact build environment coverage") end
            elif ($receipts | length) > 1 or
                 any($receipts[]; .target_triple != null and
                     $triples[0] != "" and .target_triple != $triples[0]) then
                error("build environment differs from artifact variant")
            else [{target:$platform}] end
        ) | add | sort_by(.target,.target_triple));
        def packaged_components_match($all; $owners):
            .packaging_evidence as $p | $p.component_inputs as $inputs |
            ($all|INDEX(.name)) as $outputs |
            def sources: if has("source") then [.source] else [.members[]?.source] end;
            ($inputs|type=="object" and all(to_entries[];
                (.key|name) and (.value|type=="array" and length==(unique|length) and
                    all(.[]; type=="string" and $owners[.]!=null)))) and
            ($p.recipe.artifacts|type=="array" and length>0) and
            ([$p.recipe.artifacts[]|sources[]]|unique)==($inputs|keys) and
            ([$p.recipe.artifacts[]|.name,.aliases[]]|sort)==($outputs|keys) and
            all($p.recipe.artifacts[]; . as $item |
                ([sources[]|$inputs[.][]]|unique) as $expected |
                all((.name,.aliases[]); $outputs[.] as $out |
                    $out.component_assets==$expected and
                    $out.sha256==$outputs[$item.name].sha256 and $out.size_bytes==$outputs[$item.name].size_bytes and
                    $out.target==$item.target and $out.target_triple==$item.target_triple and
                    $out.archive_format==$item.archive_format));
        (if $named then
            .component_builds as $components |
            .artifacts as $all |
            (.packaging_evidence.kind=="manifest-bound-packaging" and
                (.packaging_evidence.source_manifest_sha256|sha) and (.packaging_evidence.recipe_sha256|sha)) as $packaged |
            if .bundle_evidence.kind!="manifest-bound-build-set" or (.bundle_evidence.plan_sha256|sha|not) or
                ($components|type!="array" or length==0 or
                    (all(.[]; (.id|name) and (.manifest_sha256|sha) and (.run_id|text) and
                        (.targets|type=="array" and length>0 and all(.[];target)) and
                        (.asset_names|type=="array" and length>0 and all(.[];name)))|not) or
                    (map(.id|ascii_downcase)|unique|length)!=length) or
                ([$components[].asset_names[]|ascii_downcase] | length!=(unique|length)) or
                any($all[]; . as $a | .component_ids|type!="array" or
                    ((unique|length)!=length) or
                    (if $packaged then length==0 and $a.target!="additional" else length!=1 end) or
                    any(.[]; . as $id | all($components[]; .id!=$id))) or
                any($environments[]; . as $e | all($components[]; .id!=$e.component_id or (.targets|index($e.target))==null))
            then error("invalid component build or asset ownership") else . end |
            ([$components[] | .id as $id | .asset_names[] | {key:.,value:$id}] | from_entries) as $owners |
            if $packaged then
                if (packaged_components_match($all; $owners)|not) or any($all[]; . as $a | .component_assets | type!="array" or
                        length!=(unique|length) or any(.[]; type!="string" or ($owners[.]==null)) or
                        (map($owners[.])|unique)!=($a.component_ids|sort)) or
                    ([$all[].component_assets[]]|unique)!=($owners|keys)
                then error("packaged assets differ from their producing components") else . end
            elif any($all[]; has("component_assets")) then error("unexpected packaged component attribution")
            else . end |
            [$components[] | . as $c |
                [$all[]|select(.component_ids|index($c.id)!=null)] as $owned |
                ($owned|map(select(.target!="additional"))) as $payloads |
                if ($payloads|map(.target)|unique)!=($c.targets|sort) or
                    (($packaged|not) and ($owned|map(.name)|sort)!=($c.asset_names|sort)) or
                    ($c|has("variants")) and
                        (($payloads|map({target,target_triple})|unique)!=($c.variants|sort))
                then error("release differs from component asset or compiler selection") else
                    build_tasks($payloads; [$environments[]|select(.component_id==$c.id)])[] + {component_id:$c.id}
                end]
        else build_tasks($platform_artifacts; $environments) end) as $tasks |
        if (.summary | type != "object" or (.total | count | not) or (.success | count | not) or
            .failed != 0 or .total != .success or .total != ($tasks | length)) or
           ((.artifacts | map(.name) | unique | length) != (.artifacts | length)) or
           ((.source.dependencies | map(.relative_path) | unique | length) != (.source.dependencies | length))
        then error("incomplete or duplicate release coverage") else . end |
        if has("hosts") and (.hosts | type != "array" or
            (all(.[]; type == "object" and .status == "success" and (.platform | target)) | not) or
            (map(.platform) | sort) != ($tasks | map(.target) | sort) or
            (all(.[]; . as $host | (.target_triple | optional_triple) and
                ([$tasks[] | select(.target == $host.platform)] as $expected |
                 if ($expected | length) > 1 then
                     any($expected[]; .target_triple == $host.target_triple)
                 else ($host.target_triple == null or
                     any($artifacts[]; .target == $host.platform and .target_triple == $host.target_triple)) end)) | not) or
            ((map([.platform,.target_triple // ""]) | unique | length) != length))
        then error("host results disagree with successful targets") else . end |
        if has("builder") and (.builder | type != "object" or .tool != "dsr" or (.version | text | not))
        then error("invalid recorded builder") else . end |
        . as $m |
        {_type:"https://in-toto.io/Statement/v1",predicateType:"https://slsa.dev/provenance/v1",
         subject:($m.artifacts | sort_by(.name) | map({name:.name,digest:{sha256:.sha256}})),
         predicate:{buildDefinition:{
             buildType:"https://github.com/Dicklesworthstone/doodlestein_self_releaser/buildtype/manifest-v1",
             externalParameters:{repository:$repo,ref:$m.source.git_ref,version:$m.version,targets:$targets},
             internalParameters:{tool:$m.tool},
             resolvedDependencies:([{uri:$repo,digest:{gitCommit:$m.source.git_sha}}] +
                 ($m.source.dependencies | sort_by(.relative_path) |
                  map({name:("sibling/"+.relative_path),digest:{gitCommit:.git_sha}})))},
             runDetails:{builder:({id:$builder} +
                 (if $m.builder == null then {} else {version:{dsr:$m.builder.version}} end)),
                 metadata:{invocationId:$m.run_id,finishedOn:$m.built_at},
                 byproducts:[{name:"dsr-build-manifest",digest:{sha256:$digest}}]}},
         dsr_evidence:({kind:"build-manifest",manifest_sha256:$digest,
             repository_binding:"caller-supplied",build_environment_count:(($m.build_environments // []) | length),
             artifacts:($m.artifacts | sort_by(.name) | map(
                 {name,target,size_bytes,archive_format} +
                 # Artifact identity is independent of task cardinality. A
                 # singleton native build and one act task producing several
                 # ABIs both retain their recorded compiler selections.
                 # Untyped producer records remain untyped.
                 (if .target_triple != null
                  then {target_triple:.target_triple} else {} end)))} +
             (if $named or any($tasks[]; .target_triple != null) then {build_tasks:$tasks} else {} end))}
    ' "$manifest") || { _slsa_log 'Invalid or incomplete DSR build manifest'; return 4; }
    [[ "$(_slsa_sha256 "$manifest")" == "$digest" ]] || return 1
    printf '%s\n' "$statement"
}

# Read only safe flat names from an already validated statement. Two passes
# bind the entire set to the same observation interval. This is not a snapshot
# against an adversarial privileged filesystem writer; release dirs are trusted.
_slsa_release_assets() {
    local proof="$1" root="$2" rows name digest actual size expected
    [[ -d "$root" && ! -L "$root" ]] || return 4
    _slsa_validate "$proof" || return 1
    # Parse and join the complete inventory once, not once per asset per pass.
    # Exact name coverage is checked before indexing, so duplicate/missing size
    # records cannot disappear through object-key replacement. The validated
    # subject grammar excludes TSV escapes and record separators in filenames.
    rows=$(jq -er '
        . as $statement |
        (if .dsr_evidence.kind == "build-manifest" then
            .dsr_evidence.artifacts |
            if type == "array" and
               (map(.name) | sort) == ($statement.subject | map(.name) | sort) and
               all(.[]; (.size_bytes | type == "number" and floor == . and
                          . > 0 and . <= 9007199254740991)) then
                reduce .[] as $artifact ({}; .[$artifact.name] = $artifact.size_bytes)
            else error("invalid manifest-backed release asset inventory") end
         else {} end) as $sizes |
        $statement.subject[] | [.name, .digest.sha256, ($sizes[.name] // "")] | @tsv
    ' "$proof") || return 1
    for _ in 1 2; do
        while IFS=$'\t' read -r name digest expected; do
            _slsa_name "$name" || return 4
            actual=$(_slsa_sha256 "$root/$name") || return $?
            [[ "$actual" == "$digest" ]] || { _slsa_log "Release digest mismatch: $name"; return 1; }
            if [[ -n "$expected" ]]; then
                size=$(wc -c < "$root/$name") || return 1
                [[ "${size//[[:space:]]/}" == "$expected" ]] || return 1
            fi
        done <<< "$rows"
    done
}

# slsa_generate_manifest manifest.json artifact_root --repository owner/repo
#   [--builder ID] [--output statement.intoto.jsonl]
# The manifest is trusted producer evidence, not independently authenticated
# build execution. No source checkout is needed and embedded paths are ignored.
slsa_generate_manifest() (
    local manifest="${1:-}" root="${2:-}" repository='' builder="$SLSA_BUILDER_ID" output=''
    [[ $# -ge 2 ]] || return 4
    shift 2
    while (($#)); do
        [[ $# -ge 2 && -n "$2" ]] || return 4
        case "$1" in
            --repository) repository="$2" ;;
            --builder) builder="$2" ;;
            --output|-o) output="$2" ;;
            *) return 4 ;;
        esac
        shift 2
    done
    command -v jq >/dev/null 2>&1 || return 3
    [[ -d "$root" && ! -L "$root" ]] || return 4
    root=$(cd "$root" && pwd -P) || return 4
    local statement digest parent work name old expected
    digest=$(_slsa_sha256 "$manifest") || return $?
    statement=$(_slsa_manifest_statement "$manifest" "$repository" "$builder") || return $?
    output="${output:-$manifest.intoto.jsonl}"
    name="${output##*/}"
    _slsa_name "$name" || return 4
    parent=$(dirname "$output")
    [[ -d "$parent" && ! -L "$parent" ]] || return 4
    parent=$(cd "$parent" && pwd -P) || return 4
    output="$parent/$name"
    [[ ! -L "$output" && ( ! -e "$output" || -f "$output" ) && ! "$manifest" -ef "$output" ]] || return 4
    if [[ "$parent" == "$root" ]] && jq -e --arg name "$name" \
        '.subject | any(.[]; .name == $name)' <<< "$statement" >/dev/null; then return 4; fi
    umask 077
    work=$(mktemp -d "$parent/.dsr-manifest-proof.XXXXXXXX") || return 1
    trap 'rm -f -- "$work/statement"; rmdir -- "$work" 2>/dev/null || true' EXIT
    trap 'exit 5' HUP INT TERM
    printf '%s\n' "$statement" > "$work/statement" || return 1
    _slsa_release_assets "$work/statement" "$root" || return $?
    [[ "$(_slsa_sha256 "$manifest")" == "$digest" ]] || return 1
    expected=$(_slsa_sha256 "$work/statement") || return 1
    if [[ -f "$output" ]]; then
        old=$(_slsa_sha256 "$output") || return $?
        [[ "$old" == "$expected" ]] || { _slsa_log 'Existing manifest provenance conflicts; preserving it'; return 2; }
    else
        # A detached signature without its original statement is a conflict,
        # not permission to publish a different statement under that identity.
        [[ ! -e "$output.minisig" && ! -L "$output.minisig" ]] || return 2
        chmod 644 "$work/statement" || return 1
        ln -- "$work/statement" "$output" || return 2
        [[ ! -L "$output" && "$output" -ef "$work/statement" ]] || return 1
    fi
    _slsa_release_assets "$output" "$root" || return $?
    [[ "$(_slsa_sha256 "$manifest")" == "$digest" && "$(_slsa_sha256 "$output")" == "$expected" ]] || return 1
    _slsa_log "Manifest-backed release statement ready: $output"
    printf '%s\n' "$output"
)

# Verify EVERY named subject. Optional --manifest with --repository and
# --builder also requires an exact statement for the expected build, detecting
# removed/added subjects and stale runs. Unrelated files in root are not subjects.
# --public-key requires the expected builder, never trusts a key inside JSON.
slsa_verify_release() {
    local proof="${1:-}" root="${2:-}" manifest='' repository='' builder='' key='' signature=''
    local -a verification_args=()
    [[ $# -ge 2 ]] || return 4
    shift 2
    while (($#)); do
        [[ $# -ge 2 && -n "$2" ]] || return 4
        case "$1" in
            --manifest) manifest="$2" ;;
            --repository) repository="$2" ;;
            --builder) builder="$2"; verification_args+=("$1" "$2") ;;
            --public-key) key="$2" ;;
            --signature) signature="$2" ;;
            --build-type|--source-repository|--source-commit|--invocation-id) verification_args+=("$1" "$2") ;;
            *) return 4 ;;
        esac
        shift 2
    done
    command -v jq >/dev/null 2>&1 || return 3
    [[ -z "$key" || -n "$builder" ]] || return 4
    [[ -z "$signature" || -n "$key" ]] || return 4
    [[ -z "$repository" || -n "$manifest" ]] || return 4
    [[ -z "$manifest" || ( -n "$repository" && -n "$builder" ) ]] || return 4
    local digest manifest_digest='' expected first
    digest=$(_slsa_sha256 "$proof") || return $?
    _slsa_validate "$proof" || return 1
    if [[ -n "$key" ]]; then
        _slsa_authenticate "$proof" "$key" "${signature:-$proof.minisig}" || return $?
    fi
    if [[ -n "$manifest" ]]; then
        manifest_digest=$(_slsa_sha256 "$manifest") || return $?
        expected=$(_slsa_manifest_statement "$manifest" "$repository" "$builder") || return $?
        # Statements grow with the complete asset/dependency inventory. Do not
        # put that JSON in argv: a valid release can exceed the OS per-argument
        # limit and otherwise be reported as a manifest mismatch. Compare the
        # same JSON values through stdin and an explicitly selected proof file.
        jq -e --slurpfile observed "$proof" \
            '($observed | length) == 1 and . == $observed[0]' \
            <<< "$expected" >/dev/null 2>&1 || {
            _slsa_log 'Statement differs from the expected build manifest'; return 1;
        }
    fi
    _slsa_release_assets "$proof" "$root" || return $?
    first=$(jq -r '.subject[0].name' "$proof") || return 1
    slsa_verify "$root/$first" "$proof" "${verification_args[@]}" 2>/dev/null || return $?
    [[ "$(_slsa_sha256 "$proof")" == "$digest" ]] || return 1
    [[ -z "$manifest" || "$(_slsa_sha256 "$manifest")" == "$manifest_digest" ]] || return 1
    if [[ -n "$key" ]]; then
        _slsa_log 'Complete named release set matches the trusted signer/builder pair'
    else
        _slsa_log 'Complete named release set matches (signer not authenticated)'
    fi
}

# Standalone access to release-set operations without loading DSR host config.
slsa_main() {
    local command="${1:-help}"
    [[ $# -eq 0 ]] || shift
    case "$command" in
        generate) slsa_generate "$@" ;;
        generate-json) slsa_generate_json "$@" ;;
        generate-manifest) slsa_generate_manifest "$@" ;;
        verify) slsa_verify "$@" ;;
        verify-release) slsa_verify_release "$@" ;;
        help|--help|-h)
            printf '%s\n' 'Usage: bash src/slsa.sh generate ARTIFACT [--repo-path DIR] [--output FILE]' \
                '       bash src/slsa.sh generate-manifest MANIFEST ROOT --repository OWNER/REPO [--builder ID] [--output FILE]' \
                '       bash src/slsa.sh verify ARTIFACT [STATEMENT] [--builder ID --public-key KEY]' \
                '       bash src/slsa.sh verify-release STATEMENT ROOT [--manifest FILE --repository OWNER/REPO --builder ID] [--public-key KEY]' \
                'Sign the statement separately with dsr signing sign. Unsigned verification does not authenticate the producer.'
            ;;
        *) return 4 ;;
    esac
}

if [[ "${_DSR_CLI_PRIVATE_FUNCTIONS:-}" != true ]]; then  # private inside the dsr CLI (see dsr)
export -f slsa_generate slsa_generate_batch slsa_verify slsa_generate_json
export -f slsa_generate_manifest slsa_verify_release
fi
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    set -uo pipefail
    slsa_main "$@"
fi
