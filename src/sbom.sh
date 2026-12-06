#!/usr/bin/env bash
# src/sbom.sh - Software Bill of Materials generation (bd-1jt.3.4)
#
# Syft inventories the selected files; a successful inventory does not establish
# build provenance, authenticity, absence of vulnerabilities, or package coverage.
# Validation below checks our supported document contract, not the entire SPDX or
# CycloneDX schema. File scans use a private snapshot and reject source drift.
# Directory scans are live observations, not immutable source attestations.

SBOM_DEFAULT_FORMAT="${SBOM_DEFAULT_FORMAT:-spdx}"
SBOM_OUTPUT_DIR="${SBOM_OUTPUT_DIR:-}"
_SBOM_MODULE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
export _SBOM_MODULE_DIR

_sbom_log() {
    local level="$1"
    shift
    if declare -F "log_$level" >/dev/null; then
        "log_$level" "$@" >&2
    else
        printf '[%s] %s\n' "${level^^}" "$*" >&2
    fi
}

_sbom_format() {
    case "$1" in
        spdx|spdx-json) printf '%s\n' spdx ;;
        cyclonedx|cdx|cyclonedx-json) printf '%s\n' cyclonedx ;;
        *) _sbom_log error "Unsupported SBOM format: $1"; return 4 ;;
    esac
}

_sbom_extension() {
    case "$1" in
        spdx) printf '%s\n' spdx.json ;;
        cyclonedx) printf '%s\n' cdx.json ;;
        *) return 4 ;;
    esac
}

_sbom_hash() {
    local digest
    [[ -f "$1" && ! -L "$1" ]] || return 4
    if command -v sha256sum >/dev/null; then
        digest=$(sha256sum -- "$1") || return 1
    elif command -v shasum >/dev/null; then
        digest=$(shasum -a 256 -- "$1") || return 1
    else
        _sbom_log error "sha256sum or shasum is required"
        return 3
    fi
    digest="${digest%% *}"
    [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || return 1
    printf '%s\n' "$digest"
}

sbom_check() {
    command -v syft >/dev/null && return 0
    _sbom_log error "syft not installed - SBOM generation unavailable"
    return 3
}

# Each scanner invocation has a finite budget, including version discovery and
# a scanner's own network/plugin work. A completed retained inventory still
# verifies without invoking Syft. Deadline selection never changes its bytes.
_sbom_scan_timeout() {
    local seconds="${1-${DSR_SBOM_TIMEOUT-900}}"
    if [[ ! "$seconds" =~ ^[1-9][0-9]{0,4}$ ]] || ((seconds > 86400)); then
        _sbom_log error 'SBOM scan timeout must be an integer from 1 to 86400 seconds'
        return 4
    fi
    printf '%s\n' "$seconds"
}

_sbom_run_scanner() (
    local seconds="$1"
    shift
    # The supervisor probes unused descriptors. POSIX special-builtin rules
    # must not turn a deliberate failed probe into shell termination, and an
    # exported caller policy must not re-enable it in a scanner's Bash helper.
    # These changes remain private to this scanner invocation.
    export -n SHELLOPTS || return 4
    set +e +o posix
    if ! declare -F run_with_timeout >/dev/null; then
        # shellcheck source=src/guardrails.sh
        source "$_SBOM_MODULE_DIR/guardrails.sh" || return 3
    fi
    # The shared supervisor drains ordinary descendants even when Syft exits
    # zero. Otherwise a background scanner helper can modify a published SBOM
    # through its inherited output descriptor after validation has finished.
    run_with_timeout "$seconds" syft "$@" </dev/null
)

sbom_version() {
    local text seconds status
    seconds=$(_sbom_scan_timeout) || return $?
    sbom_check || return $?
    if text=$(_sbom_run_scanner "$seconds" version 2>/dev/null); then
        :
    else
        status=$?
        case "$status" in
            124|129|130|137|141|143) return 5 ;;
            *) return 1 ;;
        esac
    fi
    [[ "$text" =~ ([0-9]+\.[0-9]+\.[0-9]+) ]] || return 1
    printf '%s\n' "${BASH_REMATCH[1]}"
}

# Exactly one document, with typed required identity/creation fields and typed
# package collections when present. Empty package collections are valid; they
# are not evidence that Syft recognizes every package in the input.
_sbom_validate() {
    local file="$1" expected="${2:-}"
    [[ -f "$file" && ! -L "$file" ]] || return 4
    command -v jq >/dev/null || return 3
    jq -e -s --arg expected "$expected" '
        def text: type == "string" and length > 0 and
                  (test("[\\x00-\\x1f\\x7f]") | not);
        def positive_int: type == "number" and . >= 1 and . == floor;
        length == 1 and (.[0] |
            type == "object" and
            if has("spdxVersion") then
                ($expected == "" or $expected == "spdx") and
                (has("bomFormat") | not) and
                (.spdxVersion == "SPDX-2.2" or .spdxVersion == "SPDX-2.3") and
                .dataLicense == "CC0-1.0" and .SPDXID == "SPDXRef-DOCUMENT" and
                (.name | text) and
                (.documentNamespace | text and test("^[A-Za-z][A-Za-z0-9+.-]*:[^# ]+$")) and
                (.creationInfo | type == "object" and
                    (.creators | type == "array" and length > 0 and
                        all(.[]; text and test("^(Tool|Person|Organization): .+"))) and
                    (.created | type == "string" and
                        test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))) and
                (if has("packages") then .packages | type == "array" and
                    all(.[]; type == "object" and (.name | text) and
                        (.SPDXID | text and startswith("SPDXRef-")))
                 else true end)
            elif has("bomFormat") then
                ($expected == "" or $expected == "cyclonedx") and
                .bomFormat == "CycloneDX" and
                (.specVersion == "1.2" or .specVersion == "1.3" or
                 .specVersion == "1.4" or .specVersion == "1.5" or
                 .specVersion == "1.6" or .specVersion == "1.7") and
                (.version | positive_int) and
                (if has("components") then .components | type == "array" and
                    all(.[]; type == "object" and (.type | text) and (.name | text))
                 else true end)
            else false end)
    ' "$file" >/dev/null 2>&1
}

# Public validation accepts an optional expected format, so a CycloneDX document
# can never satisfy a request to generate SPDX (or vice versa).
sbom_verify() {
    local file="${1:-}" expected="" status
    [[ $# -gt 0 ]] && shift
    if [[ $# -gt 0 ]]; then
        [[ $# -eq 2 && "$1" == --format ]] || return 4
        expected=$(_sbom_format "$2") || return $?
    fi
    if _sbom_validate "$file" "$expected"; then
        _sbom_log ok "SBOM document verified (SPDX/CycloneDX): $file"
    else
        status=$?
        _sbom_log error "Invalid, unsupported, or unreadable SBOM document: $file"
        return "$status"
    fi
}

# Quote literal paths for Syft's relative directory exclusion glob syntax.
_sbom_glob_literal() {
    local value="$1" char result="" i
    for ((i=0; i<${#value}; i++)); do
        char="${value:i:1}"
        case "$char" in '*'|'?'|'['|']'|'{'|'}'|'\') result+="\\" ;; esac
        result+="$char"
    done
    printf '%s' "$result"
}

_sbom_has_signature() {
    local suffix
    for suffix in minisig sig asc; do
        [[ ! -e "$1.$suffix" && ! -L "$1.$suffix" ]] || return 0
    done
    return 1
}

# Return a stable state for a destination; never follow a final symlink.
_sbom_output_state() {
    [[ ! -L "$1" ]] || return 4
    if [[ -e "$1" ]]; then
        _sbom_hash "$1"
    else
        printf '%s\n' absent
    fi
}

# Args: target [--format spdx|cyclonedx] [--output file] [--scan-timeout seconds] [--quiet]
# stdout: one absolute output path. Exit: 1 scan/I/O/validation, 2 conflict,
# 3 missing dependency, 4 invalid input, 5 interrupted/deadline. No partial
# output is published; unsuccessful scanner staging is retained for inspection.
sbom_generate() (
    set -o pipefail
    local target="${1:-}" format="${SBOM_DEFAULT_FORMAT:-spdx}" output="" quiet=false
    local scan_timeout="${DSR_SBOM_TIMEOUT-900}"
    [[ $# -gt 0 ]] && shift
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --format|-f|--output|-o|--scan-timeout)
                [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || {
                    _sbom_log error "Missing value for $1"; return 4;
                }
                case "$1" in
                    --format|-f) format="$2" ;;
                    --scan-timeout) scan_timeout="$2" ;;
                    *) output="$2" ;;
                esac
                shift 2 ;;
            --quiet|-q) quiet=true; shift ;;
            *) _sbom_log error "Unknown SBOM option: $1"; return 4 ;;
        esac
    done
    scan_timeout=$(_sbom_scan_timeout "$scan_timeout") || return $?
    format=$(_sbom_format "$format") || return $?
    [[ -n "$target" && ! -L "$target" && ( -f "$target" || -d "$target" ) &&
       "$target" != *[[:cntrl:]]* && "$target" != *\\* ]] || {
        _sbom_log error "Target must be a regular file or directory: $target"; return 4;
    }
    local target_dir
    if [[ -d "$target" ]]; then
        target=$(cd "$target" && pwd -P) || return 4
    else
        target_dir=$(cd "$(dirname -- "$target")" && pwd -P) || return 4
        target="$target_dir/$(basename -- "$target")"
    fi
    local extension output_dir prior current workdir staged input_hash="" snapshot="" relative
    extension=$(_sbom_extension "$format") || return $?
    if [[ -z "$output" ]]; then
        if [[ -n "${SBOM_OUTPUT_DIR:-}" ]]; then
            output="$SBOM_OUTPUT_DIR/$(basename -- "$target").sbom.$extension"
        elif [[ -d "$target" ]]; then
            output="$target/sbom.$extension"
        else
            # Retain the ENTIRE name: foo.tar.gz and foo.tar.xz are distinct.
            output="$target.sbom.$extension"
        fi
    fi
    [[ "$output" != *[[:cntrl:]]* && "$output" != *\\* && "$output" != */ ]] || return 4
    command -v jq >/dev/null || { _sbom_log error "jq is required"; return 3; }
    sbom_check || return $?
    mkdir -p -- "$(dirname -- "$output")" || return 1
    output_dir=$(cd "$(dirname -- "$output")" && pwd -P) || return 4
    output="$output_dir/$(basename -- "$output")"
    [[ ! "$output" -ef "$target" ]] || {
        _sbom_log error "SBOM output overlaps its input"; return 4;
    }
    prior=$(_sbom_output_state "$output") || return $?
    if [[ "$prior" != absent ]] && ! _sbom_validate "$output" "$format"; then
        _sbom_log error "Refusing to replace an invalid retained SBOM: $output"
        return 2
    fi
    if _sbom_has_signature "$output"; then
        _sbom_log error "Refusing to regenerate a signed SBOM: $output"
        return 2
    fi
    workdir=$(mktemp -d "$output_dir/.dsr-sbom.XXXXXXXX") || return 1
    local scan_complete=false
    trap 'if $scan_complete; then rm -rf -- "$workdir";
          else _sbom_log error "SBOM scan evidence retained at: $workdir"; fi' EXIT
    trap 'exit 5' HUP INT TERM
    staged="$workdir/result.json"
    printf '%s\n' "$scan_timeout" > "$workdir/scan-timeout-seconds" || return 1
    local -a args=(-o "$format-json")
    if [[ -f "$target" ]]; then
        input_hash=$(_sbom_hash "$target") || return $?
        mkdir "$workdir/input" || return 1
        snapshot="$workdir/input/$(basename -- "$target")"
        cp -- "$target" "$snapshot" || return 1
        [[ "$(_sbom_hash "$snapshot")" == "$input_hash" ]] || return 1
        args+=("file:$snapshot")
    else
        args+=("dir:$target")
        # Never catalogue our own output or in-progress staging directory.
        if [[ "$output" == "${target%/}/"* ]]; then
            relative="${output#"${target%/}/"}"
            args+=(--exclude "./$(_sbom_glob_literal "$relative")")
        fi
        if [[ "$workdir" == "${target%/}/"* ]]; then
            # Failed scanner evidence is retained beside the destination.
            # Exclude that reserved staging namespace on subsequent directory
            # scans too, so a retry does not inventory earlier input copies.
            relative="${output_dir#"${target%/}"}"
            relative="${relative#/}"
            [[ -z "$relative" ]] || relative="$(_sbom_glob_literal "$relative")/"
            args+=(--exclude "./${relative}.dsr-sbom.*/**")
        fi
    fi
    $quiet || _sbom_log info "Generating $format SBOM for: $target"
    local status
    if _sbom_run_scanner "$scan_timeout" "${args[@]}" > "$staged" 2> "$workdir/scanner.stderr"; then
        :
    else
        status=$?
        case "$status" in
            124|129|130|137|141|143)
                _sbom_log error "SBOM generation interrupted or exceeded its ${scan_timeout}s scan timeout (exit $status)"
                return 5 ;;
        esac
        _sbom_log error "SBOM generation failed (syft exit $status): $(head -c 8192 "$workdir/scanner.stderr")"
        return 1
    fi
    if ! _sbom_validate "$staged" "$format"; then
        _sbom_log error "Syft did not produce one valid $format document"
        return 1
    fi
    if [[ -n "$input_hash" ]]; then
        [[ "$(_sbom_hash "$target")" == "$input_hash" &&
           "$(_sbom_hash "$snapshot")" == "$input_hash" ]] || {
            _sbom_log error "SBOM source changed during scanning: $target"; return 2;
        }
    fi
    current=$(_sbom_output_state "$output") || return $?
    [[ "$current" == "$prior" ]] && ! _sbom_has_signature "$output" || {
        _sbom_log error "SBOM destination changed during scanning: $output"; return 2;
    }
    # Cooperating first-time publishers cannot clobber one another. Replacement
    # is failure-atomic, not a transaction against non-cooperating local writers.
    if [[ "$prior" == absent ]]; then
        ln -- "$staged" "$output" 2>/dev/null || {
            _sbom_log error "SBOM publication conflict: $output"; return 2;
        }
    elif ! cmp -s "$staged" "$output"; then
        mv -f -- "$staged" "$output" || return 1
    fi
    scan_complete=true
    $quiet || _sbom_log ok "SBOM generated: $output"
    printf '%s\n' "$output"
)

sbom_generate_project() {
    [[ $# -gt 0 && -d "$1" && ! -L "$1" ]] || {
        _sbom_log error "Project path must be a directory"; return 4;
    }
    # Syft discovers ecosystems; do not drop output/quiet flags at this layer.
    sbom_generate "$@"
}

_sbom_is_metadata() {
    case "$1" in
        *.txt|*.json|*.jsonl|*.spdx|*.pub|*.cdx.xml|*.sbom.xml|*.yaml|*.yml|*.md|\
        *.minisig|*.sig|*.asc|*.sha256|*.sha512|*.sum|\
        SHA256SUMS|SHA512SUMS|CHECKSUMS|checksums|LICENSE|LICENSE.*|NOTICE|README)
            return 0 ;;
        *) return 1 ;;
    esac
}

# Checked enumeration, including rejection of linked/special selected inputs.
# Names with spaces are supported; control characters/backslashes are not.
_sbom_select_artifacts() (
    set -o pipefail
    local root="$1" listing="$2" path name
    find "$root" -mindepth 1 -maxdepth 1 -print0 > "$listing" || return 1
    while IFS= read -r -d '' path; do
        name="${path##*/}"
        [[ ! -d "$path" || -L "$path" ]] || continue
        _sbom_is_metadata "$name" && continue
        [[ -f "$path" && ! -L "$path" && "$name" != *[[:cntrl:]]* &&
           "$name" != *\\* ]] || {
            _sbom_log error "Unsafe release artifact: $path"; return 4;
        }
        printf '%s\n' "$name"
    done < "$listing" | LC_ALL=C sort
)

# An explicit release selection can include LICENSE or runtime.json without
# changing the scanner's default discovery policy. This is caller-selected byte
# identity, not authentication or evidence of compilation. Never read embedded
# paths, URLs, or a selection from a previously generated SBOM.
_sbom_read_selection() {
    command -v python3 >/dev/null || return 3
    python3 -I -S - "$1" <<'PY'
import json, os, re, stat, sys

def require(ok, message):
    if not ok:
        raise ValueError(message)

def pairs(rows):
    result = {}
    for key, value in rows:
        require(key not in result, 'duplicate selection key: ' + key)
        result[key] = value
    return result

try:
    fd = os.open(sys.argv[1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as stream:
        before = os.fstat(stream.fileno())
        require(stat.S_ISREG(before.st_mode) and 0 < before.st_size <= 1048576,
                'selection must be a bounded regular file')
        raw = stream.read(1048577)
        after = os.fstat(stream.fileno())
    identity = lambda s: (s.st_dev, s.st_ino, s.st_size, s.st_mtime_ns, s.st_ctime_ns)
    require(len(raw) == before.st_size and identity(before) == identity(after) and
            identity(after) == identity(os.stat(sys.argv[1], follow_symlinks=False)),
            'selection changed while reading')
    value = json.loads(raw, object_pairs_hook=pairs,
                       parse_constant=lambda s: (_ for _ in ()).throw(ValueError('non-finite selection value')))
    require(isinstance(value, dict) and set(value) == {'schema_version', 'artifacts'} and
            type(value['schema_version']) is int and value['schema_version'] == 1,
            'invalid selection envelope')
    rows = value['artifacts']
    require(isinstance(rows, list) and 1 <= len(rows) <= 256, 'expected 1..256 selected artifacts')
    for row in rows:
        require(isinstance(row, dict) and set(row) == {'name', 'sha256'} and
                isinstance(row['name'], str) and
                re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._+-]{0,127}', row['name']) and '..' not in row['name'] and
                isinstance(row['sha256'], str) and re.fullmatch(r'[0-9a-f]{64}', row['sha256']),
                'invalid selected name or SHA256')
    require(len({row['name'].lower() for row in rows}) == len(rows), 'colliding selected names')
    print(json.dumps([{'name': row['name'], 'sha256': row['sha256']}
                      for row in sorted(rows, key=lambda row: row['name'])], separators=(',', ':')))
except (OSError, ValueError, TypeError, KeyError, RecursionError) as error:
    print('[sbom] Invalid artifact selection: ' + str(error), file=sys.stderr)
    sys.exit(4)
PY
}

_sbom_selection_gate() {
    [[ -z "$1" ]] || [[ "$(_sbom_hash "$1")" == "$2" ]] || {
        _sbom_log error 'Artifact selection changed during SBOM operation'; return 2;
    }
}

# Freeze the selected release namespace AND every artifact digest. Hardlink
# aliases remain separate named assets. Enumeration and hashing errors propagate.
_sbom_snapshot_artifacts() (
    set -o pipefail
    local root="$1" scratch="$2" wanted="${3:-}" selected name digest observed
    selected=$(_sbom_select_artifacts "$root" "$scratch") || return $?
    if [[ -n "$wanted" ]]; then
        # Selection may add metadata-like names, never hide an unselected
        # binary. Missing/linked/special selected files fail in _sbom_hash.
        printf '%s\n' "$selected" > "$scratch.names" || return 1
        jq -e --rawfile names "$scratch.names" '
            (($names|split("\n")|map(select(length>0)))-[.[].name]|length)==0
        ' <<< "$wanted" >/dev/null || {
            _sbom_log error 'Unselected payload in explicit SBOM release set'; return 4;
        }
        selected=$(jq -r '.[].name' <<< "$wanted") || return 4
    fi
    [[ -n "$selected" ]] || { _sbom_log error "No release artifacts selected"; return 4; }
    observed=$(while IFS= read -r name; do
        digest=$(_sbom_hash "$root/$name") || return $?
        jq -nc --arg name "$name" --arg sha256 "$digest" '{name:$name,sha256:$sha256}' || return 1
    done <<< "$selected" | jq -sc 'sort_by(.name)') || return $?
    [[ -z "$wanted" || "$observed" == "$wanted" ]] || {
        _sbom_log error 'Payload bytes differ from explicit SBOM selection'; return 2;
    }
    printf '%s\n' "$observed"
)

# A receipt is an unauthenticated local scan observation binding one named
# artifact to the EXACT published SBOM bytes. It is not a signature or provenance.
_sbom_receipt_shape() {
    local file="$1" format="$2" extension="$3" kind="$4"
    [[ -f "$file" && ! -L "$file" ]] || return 4
    jq -e -s --arg format "$format" --arg ext "$extension" --arg kind "$kind" '
        def name: type == "string" and length > 0 and . != "." and . != ".." and
            (test("[/\\\\\\x00-\\x1f\\x7f]") | not);
        def digest: type == "string" and test("^[0-9a-f]{64}$");
        def entry: type == "object" and .schema_version == 1 and
            .kind == "dsr-sbom-artifact" and .format == $format and
            (.artifact | type == "object" and (.name | name) and (.sha256 | digest)) and
            (.sbom | type == "object" and (.name | name) and (.sha256 | digest)) and
            .sbom.name == (.artifact.name + ".sbom." + $ext);
        length == 1 and (.[0] |
            if $kind == "artifact" then entry
            else type == "object" and .schema_version == 1 and
                .kind == "dsr-sbom-release" and .status == "complete" and .format == $format and
                (.selection_policy == "top-level-artifacts-v1" or .selection_policy == "explicit-artifacts-v1") and
                (.artifacts | type == "array" and length > 0 and all(.[]; entry)) and
                ((.artifacts | map(.artifact.name) | unique | length) == (.artifacts | length)) and
                (if .selection_policy == "explicit-artifacts-v1" then
                    (.artifacts|length<=256 and all(.[];
                        (.artifact.name|length<=128 and test("^[A-Za-z0-9][A-Za-z0-9._+-]*$") and
                            (contains("..")|not)) and (.artifact.sha256|length==64))) and
                    ([.artifacts[].artifact.name,.artifacts[].sbom.name,
                      (.artifacts[].sbom.name+".dsr.json"),"sbom-manifest."+$ext,"sbom-plan."+$ext] as $names |
                     ($names|map(ascii_downcase)|unique|length)==($names|length))
                 else true end)
            end)
    ' "$file" >/dev/null 2>&1
}

_sbom_verify_entry() {
    local entry="$1" root="$2" output_dir="$3" format="$4"
    local name digest doc doc_digest observed
    name=$(jq -r '.artifact.name' <<< "$entry") || return 1
    digest=$(jq -r '.artifact.sha256' <<< "$entry") || return 1
    doc=$(jq -r '.sbom.name' <<< "$entry") || return 1
    doc_digest=$(jq -r '.sbom.sha256' <<< "$entry") || return 1
    [[ -n "$name" && "$name" != */* && "$name" != *[[:cntrl:]]* &&
       "$name" != *\\* && "$doc" == "$name.sbom.$(_sbom_extension "$format")" ]] || return 2
    [[ "$(_sbom_hash "$root/$name")" == "$digest" ]] || return 2
    observed=$(_sbom_hash "$output_dir/$doc") || return $?
    [[ "$observed" == "$doc_digest" ]] || return 2
    _sbom_validate "$output_dir/$doc" "$format" || return $?
    [[ "$(_sbom_hash "$root/$name")" == "$digest" &&
       "$(_sbom_hash "$output_dir/$doc")" == "$doc_digest" ]] || return 2
}

# Publish immutable receipts/manifests without clobbering another publisher.
# A byte-identical retained result is a successful, byte-stable retry.
_sbom_publish_record() {
    local staged="$1" output="$2"
    [[ ! -L "$output" && ( ! -e "$output" || -f "$output" ) ]] || return 2
    if [[ -f "$output" ]]; then
        cmp -s "$staged" "$output" && return 0
        _sbom_log error "Conflicting retained SBOM record: $output"
        return 2
    fi
    _sbom_has_signature "$output" && return 2
    if ! ln -- "$staged" "$output" 2>/dev/null; then
        [[ -f "$output" && ! -L "$output" ]] && cmp -s "$staged" "$output" && return 0
        _sbom_log error "Cannot publish SBOM record: $output"
        return 2
    fi
}

# Verify a complete manifest independently of Syft and the per-artifact cache.
# The caller freezes its hash around this read. Validate the public document
# here too, before allowing any entry to select a filesystem path.
_sbom_verify_manifest() {
    local manifest="$1" root="$2" output_dir="$3" format="$4" inputs="$5"
    local recorded entries entry
    _sbom_receipt_shape "$manifest" "$format" "$(_sbom_extension "$format")" release || return 2
    recorded=$(jq -c '[.artifacts[].artifact | {name,sha256}] | sort_by(.name)' "$manifest") || return 1
    [[ "$recorded" == "$inputs" ]] || {
        _sbom_log error "SBOM manifest does not match the exact current release set"; return 2;
    }
    entries=$(jq -c '.artifacts[]' "$manifest") || return 1
    while IFS= read -r entry; do
        _sbom_verify_entry "$entry" "$root" "$output_dir" "$format" || return $?
    done <<< "$entries"
}

# Shared batch engine. The aggregate is published only after all inputs and
# proofs are reverified. Individual completed pairs survive a later scan failure.
# An interrupted doc-without-receipt is rescanned (never blindly trusted); an
# invalid receipt or a receipt whose source/proof changed is a hard conflict.
_sbom_artifacts() (
    set -o pipefail
    local action="$1" root="${2:-}" format="${SBOM_DEFAULT_FORMAT:-spdx}" output_dir="${SBOM_OUTPUT_DIR:-}"
    local scan_timeout="${DSR_SBOM_TIMEOUT-900}"
    local selection='' selection_hash='' selection_inputs='' selection_policy=top-level-artifacts-v1
    shift
    [[ $# -gt 0 ]] && shift
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --format|-f|--output-dir|--selection|--scan-timeout)
                [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || return 4
                case "$1" in
                    --format|-f) format="$2" ;;
                    --scan-timeout) scan_timeout="$2" ;;
                    --selection) [[ -z "$selection" ]] || return 4; selection="$2" ;;
                    *) output_dir="$2" ;;
                esac
                shift 2 ;;
            *) _sbom_log error "Unknown SBOM batch option: $1"; return 4 ;;
        esac
    done
    scan_timeout=$(_sbom_scan_timeout "$scan_timeout") || return $?
    format=$(_sbom_format "$format") || return $?
    [[ -d "$root" && ! -L "$root" && "$root" != *[[:cntrl:]]* && "$root" != *\\* ]] || return 4
    root=$(cd "$root" && pwd -P) || return 4
    [[ -n "$output_dir" ]] || output_dir="$root"
    [[ ! -L "$output_dir" && "$output_dir" != *[[:cntrl:]]* && "$output_dir" != *\\* ]] || return 4
    command -v jq >/dev/null || return 3
    if [[ -n "$selection" ]]; then
        selection_hash=$(_sbom_hash "$selection") || return $?
        selection_inputs=$(_sbom_read_selection "$selection") || return $?
        _sbom_selection_gate "$selection" "$selection_hash" || return $?
        selection_policy=explicit-artifacts-v1
    fi
    if [[ "$action" == generate ]]; then
        mkdir -p -- "$output_dir" || return 1
    fi
    [[ -d "$output_dir" ]] || return 4
    output_dir=$(cd "$output_dir" && pwd -P) || return 4
    local extension manifest plan plan_hash workdir inputs after prior hash recorded entry name digest doc receipt
    local expected actual staged_receipt generated=0 reused=0 status=0
    extension=$(_sbom_extension "$format") || return $?
    manifest="$output_dir/sbom-manifest.$extension"
    plan="$output_dir/sbom-plan.$extension"
    if [[ "$action" == verify ]]; then
        workdir=$(mktemp -d "${TMPDIR:-/tmp}/dsr-sbom-verify.XXXXXXXX") || return 1
    else
        workdir=$(mktemp -d "$output_dir/.dsr-sbom-batch.XXXXXXXX") || return 1
    fi
    trap 'rm -rf -- "$workdir"' EXIT
    trap 'exit 5' HUP INT TERM
    inputs=$(_sbom_snapshot_artifacts "$root" "$workdir/list" "$selection_inputs") || return $?
    _sbom_selection_gate "$selection" "$selection_hash" || return $?
    # All payloads and public/local SBOM records share an output namespace.
    # Refuse collisions before scanning, even when output is a separate folder.
    if [[ -n "$selection" ]] && ! jq -e --arg ext "$extension" '
        [.[].name] as $names |
        ($names + ($names|map(.+".sbom."+$ext)) + ($names|map(.+".sbom."+$ext+".dsr.json")) +
         ["sbom-manifest."+$ext,"sbom-plan."+$ext]) as $all |
        ($all|map(ascii_downcase)|unique|length)==($all|length)
    ' <<< "$inputs" >/dev/null; then
        _sbom_log error 'Selected payload collides with SBOM output'; return 4
    fi
    prior=$(_sbom_output_state "$manifest") || return $?
    if [[ "$prior" != absent ]]; then
        [[ "$(jq -r .selection_policy "$manifest")" == "$selection_policy" ]] || return 2
        _sbom_receipt_shape "$manifest" "$format" "$extension" release &&
            _sbom_verify_manifest "$manifest" "$root" "$output_dir" "$format" "$inputs" || {
                _sbom_log error "Invalid or stale complete SBOM manifest: $manifest"; return 2;
            }
        after=$(_sbom_snapshot_artifacts "$root" "$workdir/list" "$selection_inputs") || return $?
        [[ "$inputs" == "$after" && "$(_sbom_hash "$manifest")" == "$prior" ]] || return 2
        _sbom_selection_gate "$selection" "$selection_hash" || return $?
        _sbom_log ok "Verified complete SBOM release set without rescanning: $manifest"
        printf '%s\n' "$manifest"
        return 0
    fi
    [[ "$action" == generate ]] || { _sbom_log error "SBOM manifest not found: $manifest"; return 4; }
    _sbom_has_signature "$manifest" && return 2
    # Persist the entire intended input set before scanning, so an interrupted
    # retry cannot silently drop an unfinished target or accept changed bytes.
    plan_hash=$(_sbom_output_state "$plan") || return $?
    if [[ "$plan_hash" != absent ]]; then
        jq -e -s --arg format "$format" --arg policy "$selection_policy" --slurpfile selected /dev/fd/3 '
            ($selected|length)==1 and ($selected[0] as $inputs|
            length == 1 and (.[0] | type == "object" and .schema_version == 1 and
                .kind == "dsr-sbom-plan" and .format == $format and
                .selection_policy == $policy and .artifacts == $inputs))
        ' "$plan" 3<<< "$inputs" >/dev/null 2>&1 || {
            _sbom_log error "SBOM retry differs from the frozen release plan"; return 2;
        }
        [[ "$(_sbom_hash "$plan")" == "$plan_hash" ]] || return 2
    else
        _sbom_has_signature "$plan" && return 2
    fi
    : > "$workdir/entries.jsonl" || return 1
    # Preflight EVERY retained record before any scan or publication. Never
    # repair a forged/stale binding by silently switching to regeneration.
    local -A receipt_hashes=()
    recorded=$(jq -r '.[].name' <<< "$inputs") || return 1
    while IFS= read -r name; do
        doc="$output_dir/$name.sbom.$extension"
        receipt="$doc.dsr.json"
        hash=$(_sbom_output_state "$receipt") || return $?
        receipt_hashes["$name"]="$hash"
        if [[ "$hash" != absent ]]; then
            _sbom_receipt_shape "$receipt" "$format" "$extension" artifact || return 2
            entry=$(jq -c . "$receipt") || return 1
            actual=$(jq -c '.artifact | {name,sha256}' <<< "$entry") || return 1
            expected=$(jq -c --arg name "$name" '.[] | select(.name == $name)' <<< "$inputs") || return 1
            [[ "$actual" == "$expected" ]] || return 2
            _sbom_verify_entry "$entry" "$root" "$output_dir" "$format" || return $?
            [[ "$(_sbom_hash "$receipt")" == "$hash" ]] || return 2
        else
            _sbom_has_signature "$receipt" && return 2
            [[ ! -L "$doc" && ( ! -e "$doc" || -f "$doc" ) ]] || return 2
            if [[ -f "$doc" ]]; then
                _sbom_validate "$doc" "$format" || return 2
            fi
            _sbom_has_signature "$doc" && return 2
        fi
    done <<< "$recorded"
    if [[ "$plan_hash" == absent ]]; then
        jq -cs --arg format "$format" --arg policy "$selection_policy" '
            if length==1 then
                {schema_version:1,kind:"dsr-sbom-plan",format:$format,
                 selection_policy:$policy,artifacts:.[0]}
            else error("expected one selected SBOM input set") end' \
            <<< "$inputs" > "$workdir/plan.json" || return 1
        _sbom_publish_record "$workdir/plan.json" "$plan" || return $?
        plan_hash=$(_sbom_hash "$plan") || return $?
    fi
    while IFS= read -r name; do
        _sbom_selection_gate "$selection" "$selection_hash" || return $?
        doc="$output_dir/$name.sbom.$extension"
        receipt="$doc.dsr.json"
        digest=$(jq -r --arg name "$name" '.[] | select(.name == $name) | .sha256' <<< "$inputs") || return 1
        hash="${receipt_hashes[$name]}"
        if [[ "$hash" == absent ]]; then
            # Capture a receipt only for the frozen input actually scanned.
            [[ "$(_sbom_hash "$root/$name")" == "$digest" ]] || return 2
            if sbom_generate "$root/$name" --format "$format" --output "$doc" \
                --scan-timeout "$scan_timeout" --quiet > "$workdir/scan.out"; then
                :
            else
                status=$?
                _sbom_log error "Incomplete SBOM release set; completed pairs retained ($name failed)"
                return "$status"
            fi
            [[ "$(_sbom_hash "$root/$name")" == "$digest" ]] || return 2
            actual=$(_sbom_hash "$doc") || return $?
            # Each published hardlink needs its own staging inode. Reusing one
            # staging filename would truncate an earlier public receipt.
            staged_receipt=$(mktemp "$workdir/receipt.XXXXXXXX") || return 1
            jq -nc --arg format "$format" --arg name "$name" --arg digest "$digest" \
                --arg doc "${doc##*/}" --arg doc_digest "$actual" '
                {schema_version:1,kind:"dsr-sbom-artifact",format:$format,
                 artifact:{name:$name,sha256:$digest},sbom:{name:$doc,sha256:$doc_digest}}' \
                > "$staged_receipt" || return 1
            _sbom_receipt_shape "$staged_receipt" "$format" "$extension" artifact || return 1
            _sbom_publish_record "$staged_receipt" "$receipt" || return $?
            hash=$(_sbom_hash "$receipt") || return $?
            generated=$((generated + 1))
        else
            reused=$((reused + 1))
        fi
        [[ "$(_sbom_hash "$receipt")" == "$hash" ]] || return 2
        entry=$(jq -c . "$receipt") || return 1
        _sbom_verify_entry "$entry" "$root" "$output_dir" "$format" || return $?
        [[ "$(_sbom_hash "$receipt")" == "$hash" ]] || return 2
        printf '%s\n' "$entry" >> "$workdir/entries.jsonl" || return 1
    done <<< "$recorded"
    jq -sc --arg format "$format" --arg policy "$selection_policy" '
        {schema_version:1,kind:"dsr-sbom-release",status:"complete",format:$format,
         selection_policy:$policy,artifacts:sort_by(.artifact.name)}' \
        "$workdir/entries.jsonl" > "$workdir/manifest.json" || return 1
    _sbom_receipt_shape "$workdir/manifest.json" "$format" "$extension" release || return 1
    after=$(_sbom_snapshot_artifacts "$root" "$workdir/list" "$selection_inputs") || return $?
    _sbom_selection_gate "$selection" "$selection_hash" || return $?
    [[ "$inputs" == "$after" && "$(_sbom_hash "$plan")" == "$plan_hash" ]] || {
        _sbom_log error "Release set or frozen plan changed during SBOM generation"; return 2;
    }
    _sbom_verify_manifest "$workdir/manifest.json" "$root" "$output_dir" "$format" "$inputs" || return $?
    _sbom_publish_record "$workdir/manifest.json" "$manifest" || return $?
    # Recheck final public files, not only private staging, before success.
    hash=$(_sbom_hash "$manifest") || return $?
    _sbom_verify_manifest "$manifest" "$root" "$output_dir" "$format" "$inputs" || return $?
    after=$(_sbom_snapshot_artifacts "$root" "$workdir/list" "$selection_inputs") || return $?
    _sbom_selection_gate "$selection" "$selection_hash" || return $?
    [[ "$inputs" == "$after" && "$(_sbom_hash "$manifest")" == "$hash" ]] || return 2
    _sbom_log ok "Complete SBOM release set: $generated generated, $reused reused"
    printf '%s\n' "$manifest"
)

# stdout: the complete manifest path, ONLY on complete success.
sbom_generate_artifacts() { _sbom_artifacts generate "$@"; }
sbom_verify_artifacts() { _sbom_artifacts verify "$@"; }

# JSON is emitted on failure too, but never changes a failing process exit code.
# Diagnostics are captured separately, not spliced into output_file.
sbom_generate_json() (
    local target="${1:-}" format="${SBOM_DEFAULT_FORMAT:-spdx}" arg previous="" status=0
    local start=$SECONDS workdir output="" error="" state=success
    for arg in "$@"; do
        case "$previous" in --format|-f) format="$arg" ;; esac
        previous="$arg"
    done
    command -v jq >/dev/null || return 3
    workdir=$(mktemp -d "${TMPDIR:-/tmp}/dsr-sbom-json.XXXXXXXX") || return 1
    trap 'rm -rf -- "$workdir"' EXIT
    trap 'exit 5' HUP INT TERM
    if [[ $# -eq 0 ]]; then
        status=4; error="Target path required"
    elif output=$(sbom_generate "$@" --quiet 2> "$workdir/error"); then
        :
    else
        status=$?
        output=""
        error=$(head -c 8192 "$workdir/error")
        [[ -n "$error" ]] || error="SBOM generation failed (exit $status)"
    fi
    [[ "$status" -eq 0 ]] || state=error
    jq -nc --arg target "$target" --arg format "$format" --arg status "$state" \
        --arg output "$output" --arg error "$error" --argjson exit_code "$status" \
        --argjson duration "$((SECONDS - start))" '
        {target:$target, format:$format, status:$status, exit_code:$exit_code,
         output_file:(if $output == "" then null else $output end),
         error:(if $error == "" then null else $error end), duration_seconds:$duration}' || return 1
    return "$status"
)

if [[ "${_DSR_CLI_PRIVATE_FUNCTIONS:-}" != true ]]; then  # private inside the dsr CLI (see dsr)
export -f sbom_check sbom_version sbom_generate sbom_generate_project
export -f _sbom_scan_timeout _sbom_run_scanner
export -f sbom_generate_artifacts sbom_verify sbom_generate_json
export -f _sbom_log _sbom_format _sbom_extension _sbom_hash _sbom_validate
export -f _sbom_glob_literal _sbom_has_signature _sbom_output_state
export -f _sbom_is_metadata _sbom_select_artifacts
export -f _sbom_snapshot_artifacts _sbom_receipt_shape _sbom_verify_entry
export -f _sbom_read_selection _sbom_selection_gate
export -f _sbom_publish_record _sbom_verify_manifest _sbom_artifacts sbom_verify_artifacts
fi

# Standalone module entry points expose the same release-set engines used by
# the public dsr sbom CLI, without its global options or JSON envelope.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    set -uo pipefail
    _sbom_command="${1:-help}"
    [[ $# -gt 0 ]] && shift
    case "$_sbom_command" in
        generate) sbom_generate "$@" ;;
        project) sbom_generate_project "$@" ;;
        artifacts) sbom_generate_artifacts "$@" ;;
        verify) sbom_verify "$@" ;;
        verify-artifacts) sbom_verify_artifacts "$@" ;;
        publish-artifacts|verify-release)
            # Load GitHub transport only for the explicitly requested remote path.
            source "$(dirname "${BASH_SOURCE[0]}")/sbom_release.sh" || exit 3
            if [[ "$_sbom_command" == publish-artifacts ]]; then
                sbom_publish_artifacts "$@"
            else
                sbom_verify_release "$@"
            fi
            ;;
        json) sbom_generate_json "$@" ;;
        help|--help|-h)
            printf '%s\n' \
                'Usage: bash src/sbom.sh <command> <path> [options]' \
                'Commands: generate, project, artifacts, verify, verify-artifacts, json' \
                'Remote: publish-artifacts DIR --repo OWNER/REPO --tag vVERSION [--dry-run]' \
                '        verify-release --repo OWNER/REPO --tag vVERSION --manifest-sha256 SHA256' \
                'Single scan: --format spdx|cyclonedx --output FILE --quiet [--scan-timeout SECONDS]' \
                'Release set: --format spdx|cyclonedx --output-dir DIRECTORY [--selection FILE] [--scan-timeout SECONDS]' \
                'Scan deadline: DSR_SBOM_TIMEOUT (default 900, integer 1..86400 seconds); interrupted scans return 5.' \
                'Verification checks local integrity, not signatures or build provenance.' ;;
        *) _sbom_log error "Unknown SBOM command: $_sbom_command"; exit 4 ;;
    esac
    exit $?
fi
