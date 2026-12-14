#!/usr/bin/env bash
# Verify configured update commands on their selected native hosts. The worker
# receives this invocation's recipe and runtime; no installed DSR is required.
# Source verification intentionally uses a host-local checkout, not a release
# snapshot, and does not replace the installed executable or publish a release.

_DSR_UPGRADE_REMOTE_DIR=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || { return 3 2>/dev/null || exit 3; }
_DSR_UPGRADE_REQUESTED_TIMEOUT=${UPGRADE_VERIFY_TIMEOUT:-30}
# shellcheck source=src/logging.sh
source "$_DSR_UPGRADE_REMOTE_DIR/logging.sh" || { return 3 2>/dev/null || exit 3; }
# shellcheck source=src/host_health.sh
source "$_DSR_UPGRADE_REMOTE_DIR/host_health.sh" || { return 3 2>/dev/null || exit 3; }
# shellcheck source=src/upgrade_verify.sh
source "$_DSR_UPGRADE_REMOTE_DIR/upgrade_verify.sh" || { return 3 2>/dev/null || exit 3; }
UPGRADE_VERIFY_TIMEOUT=$_DSR_UPGRADE_REQUESTED_TIMEOUT

# An unused controller checkout may belong to a different operating system.
# Require a native absolute path only when source execution is requested.
_upgrade_host_source_path_valid() {
    local path="$1" platform="$2"
    if [[ "$path" == /* && "$platform" != windows/* ]]; then return 0; fi
    if [[ "$platform" == any || "$platform" == windows/* ]]; then
        [[ "${path:0:1}" == [A-Za-z] && "${path:1:1}" == : &&
           ( "${path:2:1}" == / || "${path:2:1}" == "\\" ) ]]
        return $?
    fi
    return 1
}

# Only updater/source-recipe fields cross the transport boundary. In particular
# neither arbitrary build_cmd strings nor unrelated credentials are forwarded.
# JSON is also valid YAML, so workers use the normal strict recipe reader.
_upgrade_host_recipe() {
    local tool="$1" host="$2" platform="$3" build_requested="$4" repos_dir config recipe selected source_path path_platform=any LC_ALL=C
    repos_dir="${ACT_REPOS_DIR:-${DSR_CONFIG_DIR:-$HOME/.config/dsr}/repos.d}"
    config="$repos_dir/$tool.yaml"
    [[ "$tool" =~ ^[A-Za-z0-9][A-Za-z0-9_.+-]*$ && -f "$config" && ! -L "$config" ]] || {
        log_error "A registered, regular tool recipe is required: $tool"
        return 4
    }
    recipe=$(_config_read_single_mapping_json "$config") || return $?
    if ! selected=$(jq -ce --arg host "$host" --arg platform "$platform" --arg tool "$tool" --argjson build "$build_requested" '
        select(type == "object") |
        select((has("upgrade_source_paths") | not) or
            (.upgrade_source_paths | type == "object" and
             all(keys[]; test("^[A-Za-z][A-Za-z0-9_-]*$")) and
             all(.[]; type == "string" and length > 0 and (test("[[:cntrl:]]") | not)))) |
        . as $source |
        {binary_name:(if $source | has("binary_name") then $source.binary_name
                       elif $source | has("tool_name") then $source.tool_name else $tool end),
         local_path:(if $source.upgrade_source_paths[$host] != null then $source.upgrade_source_paths[$host]
                     elif $source | has("local_path") then $source.local_path else "" end),
         upgrade_check_args:(if $source | has("upgrade_check_args") then $source.upgrade_check_args
                             else ["upgrade","--check"] end)} |
        reduce (["language","source_subdir","source_entry","source_package",
                "source_features","source_no_default_features","source_go_tags","source_go_ldflags"] +
                (if $source.language | IN("go","bash","bun","typescript")
                 then ["workspace_binaries","workspace_binaries_by_target","target_triples"] else [] end) +
                (if $source.language == "go"
                 then ["main_package","workspace_binary_packages","targets"] else [] end))[] as $field
            (.; if $source | has($field) then .[$field] = $source[$field] else . end) |
        select((.binary_name | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9_.+-]*$") and
                    (test("[[:cntrl:]]") | not)) and
               (.local_path | type == "string" and (test("[[:cntrl:]]") | not)) and
               (.upgrade_check_args | type == "array" and length > 0 and length <= 64 and
                   all(.[]; type == "string" and length > 0 and length <= 4096 and
                       (test("[[:cntrl:]]") | not)))) |
        select((has("language") | not) or (.language | IN("go","rust","bun","typescript")) or
            (.language == "bash" and ($platform | startswith("windows/") | not)) or
            (.language == "python" and ($build | not))) |
        select(all(["source_subdir","source_entry","source_package"][];
            . as $field | $source | (has($field) | not) or
            (.[$field] | type == "string" and (test("[[:cntrl:]]") | not)))) |
        select((has("source_features") | not) or
            (.source_features | type == "array" and length <= 64 and
             length == (unique | length) and all(.[];
                type == "string" and length > 0 and length <= 128 and
                test("^[A-Za-z0-9_][A-Za-z0-9_.+-]*(/[A-Za-z0-9_][A-Za-z0-9_.+-]*)?$") and
                (test("[[:cntrl:]]") | not)))) |
        select((has("source_no_default_features") | not) or (.source_no_default_features | type == "boolean")) |
        select((has("source_go_tags") | not) or (.language == "go" and
            (.source_go_tags | type == "array" and length <= 64 and length == (unique | length) and
                all(.[]; type == "string" and length > 0 and length <= 128 and
                    test("\\A[A-Za-z0-9_][A-Za-z0-9_.]*\\z")))))
    ' <<< "$recipe"); then
        log_error "Invalid upgrade/source recipe for $tool"
        return 4
    fi
    # Keep the entire data request comfortably below exec argument limits
    # used by jq on every supported host, not merely each individual argv word.
    if ((${#selected} > 32768)); then
        log_error "Upgrade/source recipe exceeds the 32 KiB transport limit: $tool"
        return 4
    fi
    source_path=$(jq -r .local_path <<< "$selected") || return 4
    _upgrade_host_family_valid "$platform" "$selected" || { log_error "Invalid updater family for $tool"; return 4; }
    [[ "$build_requested" != true ]] || path_platform="$platform"
    if [[ -n "$source_path" ]] && ! _upgrade_host_source_path_valid "$source_path" "$path_platform"; then
        log_error "Upgrade source path must be absolute for $tool on $host ($path_platform)"
        return 4
    fi
    printf '%s\n' "$selected"
}

_upgrade_host_error() {
    local request="$1" code="$2" message="$3" phase="${4:-transport}" output="${5:-}"
    printf '%s' "$output" | jq -Rsc --argjson request "$request" --argjson code "$code" \
        --arg error "$message" --arg phase "$phase" '
        {tool:$request.tool,binary:$request.config.binary_name,platform:null,observed_hostname:null,
         status:(if $code == 5 then "interrupted" else "error" end),
         verification_exit_code:$code,exit_code:null,expected_version:
             (if $request.version == "" then null else ($request.version | ltrimstr("v")) end),
         latest_version:null,built_from_source:false,build_planned:false,dry_run:false,
         found_asset:false,phase:$phase,error:$error,output:.}'
}

# This function is included in the worker program after the exact module files.
# It reads only the bundled JSON request and never consults a worker DSR config.
_upgrade_host_unix_run() (
    local request_file="$1" runtime="$2" request tool expected version actual hostname
    local build discover check_timeout build_timeout recipe result status=0 dependency
    local -a args=()
    request=$(cat "$request_file") || return 1
    tool=$(jq -er .tool <<< "$request") || return 4
    expected=$(jq -er .expected_platform <<< "$request") || return 4
    hostname=$(uname -n) || hostname=''
    actual=$(_upgrade_host_platform) || {
        _upgrade_host_error "$request" 3 'Unsupported or unobservable worker platform' platform
        return 3
    }
    if [[ "$actual" != "$expected" ]]; then
        _upgrade_host_error "$request" 4 "Configured platform $expected does not match observed $actual" platform |
            jq -c --arg platform "$actual" --arg hostname "$hostname" '.platform=$platform | .observed_hostname=$hostname'
        return 4
    fi
    for dependency in yq ps; do
        if ! command -v "$dependency" >/dev/null; then
            _upgrade_host_error "$request" 3 "Missing worker dependency: $dependency" dependency |
                jq -c --arg platform "$actual" --arg hostname "$hostname" '.platform=$platform | .observed_hostname=$hostname'
            return 3
        fi
    done
    recipe=$(jq -ce .config <<< "$request") || return 4
    printf '%s\n' "$recipe" > "$runtime/config/repos.d/$tool.yaml" || return 1
    export DSR_CONFIG_DIR="$runtime/config" ACT_REPOS_DIR="$runtime/config/repos.d"
    export DSR_CONFIG_FILE="$runtime/config/config.yaml" DSR_REPOS_FILE="$runtime/config/repos.yaml"
    export DSR_HOSTS_FILE="$runtime/config/hosts.yaml"
    export DSR_STATE_DIR="$runtime/state" DSR_CACHE_DIR="$runtime/cache"
    build_timeout=$(jq -r .build_timeout <<< "$request") || return 4
    check_timeout=$(jq -r .check_timeout <<< "$request") || return 4
    export DSR_BUILD_TIMEOUT="$build_timeout"
    UPGRADE_VERIFY_TIMEOUT="$check_timeout"
    version=$(jq -r .version <<< "$request") || return 4
    build=$(jq -r .build_from_source <<< "$request") || return 4
    discover=$(jq -r .discover <<< "$request") || return 4
    [[ -z "$version" ]] || args+=(--version "$version")
    [[ "$build" != true ]] || args+=(--build-from-source)

    # All-tools discovery belongs to the actual worker. A controller's PATH or
    # repository cannot decide whether a remote tool has an update command.
    if [[ "$discover" == true && "$build" != true ]] &&
       ! jq -e .explicit_check_args <<< "$request" >/dev/null; then
        local binary bin_path='' help_output='' help_status=0
        binary=$(jq -r .binary_name <<< "$recipe") || return 4
        bin_path=$(command -v "$binary" 2>/dev/null) || true
        if [[ -z "$bin_path" && "$binary" != "$tool" ]]; then
            bin_path=$(command -v "$tool" 2>/dev/null) || true
        fi
        if [[ -n "$bin_path" ]]; then
            help_output=$(run_with_timeout "$check_timeout" "$bin_path" --help 2>&1) || help_status=$?
            if _upgrade_command_cancelled "$help_status"; then status=5
            elif [[ "$help_status" == 124 || "$help_status" == 137 ]]; then status=1
            fi
            if ((status != 0)); then
                result=$(_upgrade_host_error "$request" "$status" 'Worker upgrade capability discovery stopped' discovery "$help_output") || return "$status"
                jq -c --argjson code "$help_status" --arg platform "$actual" --arg hostname "$hostname" \
                    '.discovery_exit_code=$code | .platform=$platform | .observed_hostname=$hostname' <<< "$result"
                return "$status"
            fi
        fi
        if [[ -z "$bin_path" ]] || ! grep -q upgrade <<< "$help_output"; then
            jq -nc --arg tool "$tool" --arg binary "$binary" --arg platform "$actual" \
                --arg hostname "$hostname" --arg version "${version#v}" '
                {tool:$tool,binary:$binary,platform:$platform,observed_hostname:$hostname,status:"skipped",
                 verification_exit_code:0,exit_code:null,expected_version:(if $version=="" then null else $version end),
                 latest_version:null,built_from_source:false,build_planned:false,dry_run:false,found_asset:false,
                 output:"",reason:"no update-check command"}'
            return 0
        fi
    fi

    # Detect missing toolchains explicitly before the existing local verifier
    # translates a source-build failure into its generic failed-check status.
    local primary language source_root subdir compiler
    primary=$(jq -r .binary_name <<< "$recipe") || return 4
    if [[ "$build" == true ]] || { ! command -v "$primary" >/dev/null && ! command -v "$tool" >/dev/null; }; then
        language=$(jq -r '.language // ""' <<< "$recipe") || return 4
        if [[ "$language" == python ]]; then
            _upgrade_host_error "$request" 3 "Python upgrade verification requires the installed updater: $primary" dependency |
                jq -c --arg platform "$actual" --arg hostname "$hostname" '.platform=$platform | .observed_hostname=$hostname'
            return 3
        fi
        source_root=$(jq -r .local_path <<< "$recipe") || return 4
        if ! _upgrade_host_source_path_valid "$source_root" "$actual"; then
            _upgrade_host_error "$request" 4 "Source verification needs an absolute $actual checkout path" source |
                jq -c --arg platform "$actual" --arg hostname "$hostname" '.platform=$platform | .observed_hostname=$hostname'
            return 4
        fi
        subdir=$(jq -r '.source_subdir // "."' <<< "$recipe") || return 4
        if [[ -z "$language" ]]; then
            if [[ -f "$source_root/$subdir/go.mod" || -f "$source_root/$subdir/go.work" ]]; then language=go
            elif [[ -f "$source_root/$subdir/Cargo.toml" ]]; then language=rust
            fi
        fi
        local -a compilers=()
        case "$language" in bash) compilers=(git bash) ;; go) compilers=(go) ;; rust) compilers=(cargo rustc) ;; bun|typescript) compilers=(bun) ;; esac
        if [[ "$language" == go ]] &&
           jq -e '.source_go_ldflags | type == "array" and length > 0' <<< "$recipe" >/dev/null; then
            compilers+=(git)
        fi
        for compiler in ${compilers[@]+"${compilers[@]}"}; do
            if ! command -v "$compiler" >/dev/null; then
                _upgrade_host_error "$request" 3 "Missing worker compiler: $compiler" dependency |
                    jq -c --arg platform "$actual" --arg hostname "$hostname" '.platform=$platform | .observed_hostname=$hostname'
                return 3
            fi
        done
    fi
    result=$(upgrade_verify_tool "$tool" --json ${args[@]+"${args[@]}"}) || status=$?
    if ! jq -es --arg tool "$tool" 'length == 1 and (.[0] | type == "object" and .tool == $tool)' \
            <<< "$result" >/dev/null; then
        ((status != 0)) || status=1
        result=$(_upgrade_host_error "$request" "$status" 'Worker did not return one verification result' verification) || return "$status"
    fi
    jq -c --arg platform "$actual" --arg hostname "$hostname" --argjson code "$status" \
        '.platform=$platform | .observed_hostname=$hostname | .verification_exit_code=$code' <<< "$result" || return 1
    return "$status"
)

# Stream complete programs rather than a huge -c argument. The outer brace
# group is parsed before execution; checks, compilers and updaters see EOF on
# stdin and cannot consume the rest of the transported program.
_upgrade_host_unix_program() {
    local request="$1" file delimiter
    printf '{\nset -uo pipefail\n'
    cat <<'DSR_UPGRADE_BOOTSTRAP'
if ((BASH_VERSINFO[0] < 4)); then printf '%s\n' 'Worker requires Bash 4 or newer' >&2; exit 3; fi
for dependency in jq mktemp cat mkdir uname; do
    command -v "$dependency" >/dev/null || { printf 'Missing worker dependency: %s\n' "$dependency" >&2; exit 3; }
done
umask 077
runtime=$(mktemp -d "${TMPDIR:-/tmp}/dsr-upgrade.XXXXXXXX") || exit 1
runtime=$(CDPATH='' cd -- "$runtime" && pwd -P) || exit 1
trap 'rm -rf -- "$runtime"' EXIT
trap 'exit 5' HUP INT TERM
mkdir -p "$runtime/src" "$runtime/config/repos.d" "$runtime/state" "$runtime/cache" || exit 1
DSR_UPGRADE_BOOTSTRAP
    for file in logging.sh platforms.sh guardrails.sh config.sh install_source.sh toolchain_detect.sh upgrade_verify.sh; do
        [[ -f "$_DSR_UPGRADE_REMOTE_DIR/$file" && ! -L "$_DSR_UPGRADE_REMOTE_DIR/$file" ]] || return 3
        delimiter="DSR_UPGRADE_MODULE_${file//./_}_END"
        if grep -Fxq "$delimiter" "$_DSR_UPGRADE_REMOTE_DIR/$file"; then return 4; fi
        printf 'cat > "$runtime/src/%s" <<\x27%s\x27\n' "$file" "$delimiter"
        cat "$_DSR_UPGRADE_REMOTE_DIR/$file" || return 1
        printf '\n%s\n' "$delimiter"
    done
    printf 'cat > "$runtime/request.json" <<\x27DSR_UPGRADE_REQUEST_END\x27\n%s\nDSR_UPGRADE_REQUEST_END\n' "$request"
    cat <<'DSR_UPGRADE_MODULE_LOAD'
source "$runtime/src/logging.sh" || exit 3
source "$runtime/src/config.sh" || exit 3
source "$runtime/src/upgrade_verify.sh" || exit 3
DSR_UPGRADE_MODULE_LOAD
    declare -f _upgrade_host_platform _upgrade_host_source_path_valid _upgrade_host_error _upgrade_host_unix_run || return 1
    printf '_upgrade_host_unix_run "$runtime/request.json" "$runtime"\nexit $?\n} </dev/null\n'
}

# PowerShell receives the same JSON request as Unix. The tiny fixed loader
# reads all program bytes before evaluating code, avoiding per-argument size
# limits and preventing a child process from consuming future program text.
_upgrade_host_windows_program() {
    local request="$1" encoded runtime="$_DSR_UPGRADE_REMOTE_DIR/upgrade_verify_windows.ps1"
    local config platform primary policy source_runtime="$_DSR_UPGRADE_REMOTE_DIR/install_source_windows.ps1"
    [[ -f "$runtime" && ! -L "$runtime" ]] || return 3
    command -v base64 >/dev/null && command -v tr >/dev/null || return 3
    if jq -e '.config.language == "go"' <<< "$request" >/dev/null; then
        platform=$(jq -er .expected_platform <<< "$request") && config=$(jq -ce .config <<< "$request") &&
            primary=$(jq -er .binary_name <<< "$config") || return 4
        policy=$(_upgrade_go_providers "$platform" '' "$primary" "$config") || return 4
        request=$(jq -ce --argjson policy "$policy" '.config.go_updater_providers = $policy.providers' <<< "$request") || return 4
    elif jq -e '.config.language | IN("bun","typescript")' <<< "$request" >/dev/null; then
        platform=$(jq -er .expected_platform <<< "$request") && config=$(jq -ce .config <<< "$request") &&
            primary=$(jq -er .binary_name <<< "$config") || return 4
        policy=$(_upgrade_source_family "$platform" '' "$primary" <<< "$config") || return 4
        request=$(jq -ce --argjson names "$policy" '.config.bun_updater_names = $names' <<< "$request") || return 4
    fi
    encoded=$(printf '%s' "$request" | base64 | tr -d '\r\n') || return 3
    printf '$DsrUpgradeRequest = ConvertFrom-Json -AsHashtable -InputObject ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(\x27%s\x27)))\n' "$encoded"
    # This module only defines functions. Share the installer policy without
    # parsing PowerShell function text or carrying a second linker grammar.
    if jq -e '.config | has("source_go_ldflags")' <<< "$request" >/dev/null; then
        [[ -f "$source_runtime" && ! -L "$source_runtime" ]] || return 3
        cat "$source_runtime" || return 3
        printf '\n'
    fi
    cat "$runtime"
}

# Each configured host is invoked once per selected tool. A connection failure
# creates a failed receipt for that host; it never triggers a local fallback.
_upgrade_host_execute() (
    local host="$1" config="$2" request="$3" host_timeout="$4"
    local platform connection destination program result status=0 diagnostics work code remote_command
    local bash_providers=null go_providers=null go_linker=null bun_family=null libc recipe='' source_commit
    local -a runner=()
    platform=$(jq -r .platform <<< "$config") || return 4
    connection=$(jq -r .connection <<< "$config") || return 4
    destination=$(jq -r .ssh_host <<< "$config") || return 4
    umask 077
    work=$(mktemp -d "${TMPDIR:-/tmp}/dsr-upgrade-controller.XXXXXXXX") || return 1
    trap 'rm -rf -- "$work"' EXIT
    program="$work/program"
    if [[ "$platform" == windows/* ]]; then
        if ! _upgrade_host_windows_program "$request" > "$program"; then
            _upgrade_host_error "$request" 3 'Native Windows upgrade verification runtime is unavailable' dependency
            return 3
        fi
        # UTF-16LE encoded fixed loader:
        # [Console]::InputEncoding=[Text.UTF8Encoding]::new($false);[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false);&([ScriptBlock]::Create([Console]::In.ReadToEnd()))
        local loader='WwBDAG8AbgBzAG8AbABlAF0AOgA6AEkAbgBwAHUAdABFAG4AYwBvAGQAaQBuAGcAPQBbAFQAZQB4AHQALgBVAFQARgA4AEUAbgBjAG8AZABpAG4AZwBdADoAOgBuAGUAdwAoACQAZgBhAGwAcwBlACkAOwBbAEMAbwBuAHMAbwBsAGUAXQA6ADoATwB1AHQAcAB1AHQARQBuAGMAbwBkAGkAbgBnAD0AWwBUAGUAeAB0AC4AVQBUAEYAOABFAG4AYwBvAGQAaQBuAGcAXQA6ADoAbgBlAHcAKAAkAGYAYQBsAHMAZQApADsAJgAoAFsAUwBjAHIAaQBwAHQAQgBsAG8AYwBrAF0AOgA6AEMAcgBlAGEAdABlACgAWwBDAG8AbgBzAG8AbABlAF0AOgA6AEkAbgAuAFIAZQBhAGQAVABvAEUAbgBkACgAKQApACkA'
        runner=(pwsh -NoLogo -NoProfile -NonInteractive -EncodedCommand "$loader")
        remote_command="pwsh -NoLogo -NoProfile -NonInteractive -EncodedCommand $loader"
        if [[ "$connection" == local ]] && ! command -v pwsh >/dev/null; then
            _upgrade_host_error "$request" 3 'PowerShell 7.4 or newer is required on the selected Windows host' dependency
            return 3
        fi
    else
        _upgrade_host_unix_program "$request" > "$program" || return $?
        runner=(env -u BASH_ENV -u ENV bash --noprofile --norc -s)
        remote_command='env -u BASH_ENV -u ENV bash --noprofile --norc -s'
    fi
    if [[ "$connection" == local ]]; then
        run_with_timeout "$host_timeout" "${runner[@]}" \
            < "$program" > "$work/result.json" 2> "$work/diagnostics" || status=$?
    else
        if ! command -v ssh >/dev/null; then
            _upgrade_host_error "$request" 3 'SSH is required for the configured host' dependency
            return 3
        fi
        run_with_timeout "$host_timeout" ssh -T "${_DSR_SSH_OPTIONS[@]}" -o BatchMode=yes -o ConnectTimeout=10 \
            "$destination" "$remote_command" \
            < "$program" > "$work/result.json" 2> "$work/diagnostics" || status=$?
    fi
    diagnostics=$(cat "$work/diagnostics") || diagnostics=''
    [[ -z "$diagnostics" ]] || printf '%s\n' "$diagnostics" >&2
    result=$(cat "$work/result.json") || result=''
    if jq -e '.config.language == "bash"' <<< "$request" >/dev/null &&
       jq -e '.built_from_source == true' <<< "$result" >/dev/null 2>&1; then
        libc=$(jq -er '.bash_source.libc | select(type=="string" and IN("","gnu","musl"))' <<< "$result") &&
            bash_providers=$(jq -c '.config' <<< "$request" |
                _upgrade_bash_entries "$platform" "$libc" "$(jq -r '.config.binary_name' <<< "$request")") || bash_providers=null
    fi
    if jq -e '.config.language == "go"' <<< "$request" >/dev/null &&
       jq -e '.built_from_source == true' <<< "$result" >/dev/null 2>&1; then
        libc=$(jq -er --arg platform "$platform" '.go_source.libc | strings |
            select(if $platform | startswith("linux/") then IN("","gnu","musl") else . == "" end)' <<< "$result") &&
            recipe=$(jq -ce .config <<< "$request") &&
            go_providers=$(_upgrade_go_providers "$platform" "$libc" "$(jq -r .binary_name <<< "$recipe")" "$recipe") || go_providers=null
        if jq -e '.config.source_go_ldflags | type == "array" and length > 0' <<< "$request" >/dev/null; then
            source_commit=$(jq -er '.go_source.source_commit | strings' <<< "$result") &&
                go_linker=$(_upgrade_go_linker_selection "$recipe" "$source_commit") || go_linker=null
        fi
    fi
    if jq -e '.config.language | IN("bun","typescript")' <<< "$request" >/dev/null &&
       jq -e '.built_from_source == true' <<< "$result" >/dev/null 2>&1; then
        libc=$(jq -er --arg platform "$platform" '.bun_source.libc | strings |
            select(if $platform | startswith("linux/") then IN("","gnu","musl") else . == "" end)' <<< "$result") &&
            recipe=$(jq -ce .config <<< "$request") &&
            bun_family=$(_upgrade_source_family "$platform" "$libc" "$(jq -r .binary_name <<< "$recipe")" <<< "$recipe") || bun_family=null
    fi
    # Accept only the selected tool, platform and version, and require the
    # worker process status to agree with its receipt. A stale or malformed
    # stdout record cannot turn a transport failure into successful checking.
    if ! result=$(jq -ces --argjson request "$request" --argjson code "$status" --argjson providers "$bash_providers" --argjson go "$go_providers" --argjson linker "$go_linker" --argjson bun "$bun_family" '
        def source_path: type == "string" and length > 0 and
            (if $request.expected_platform | startswith("windows/") then
                (test("[\\\\:<>\"|?*[:cntrl:]]") | not)
             else test("\\A[A-Za-z0-9_][A-Za-z0-9._+/-]*\\z") end) and
            (split("/") | all(.[]; . != "" and . != "." and . != ".." and (ascii_downcase != ".git")));
        def identity: if $request.expected_platform | startswith("windows/")
            then ascii_downcase | sub("\\.exe$"; "") else . end;
        select(length == 1) | .[0] |
        select(type == "object" and .tool == $request.tool and
            .binary == $request.config.binary_name and .verification_exit_code == $code and
            (.status | IN("passed","failed","error","skipped","interrupted")) and
            (.platform == null or (.platform | type == "string")) and
            (.observed_hostname == null or (.observed_hostname | type == "string")) and
            .expected_version == (if $request.version=="" then null else ($request.version | ltrimstr("v")) end)) |
        select((.status != "passed" and .status != "skipped") or
            ($code == 0 and .platform == $request.expected_platform and
             (.observed_hostname | type == "string" and length > 0))) |
        select(.status != "passed" or (.exit_code == 0 and
            ($request.version=="" or .latest_version == ($request.version | ltrimstr("v"))))) |
        select((.built_from_source != true or $request.config.language != "go") or
            .go_tags == ($request.config.source_go_tags // [])) |
        select((.built_from_source != true or $request.config.language != "go") or
            (if ($request.config.source_go_ldflags // [] | length) > 0 then
                $linker != null and (.go_source | {source_ref,source_commit,go_ldflags,go_resolved_ldflags}) == $linker
             else (.go_source | (has("go_ldflags") or has("go_resolved_ldflags")) | not) end)) |
        select(.status != "passed" or $request.config.language != "go" or
            (if .built_from_source == true then
                $go != null and (.go_source.entries as $entries | ($entries | type) == "array" and
                  ($entries|map(.name)) == ($go.providers|map(.name)) and
                  all(range($entries|length); . as $i | $entries[$i].entry as $path |
                    ($go.providers[$i].paths | index($path) != null) and
                    ($entries[$i].sha256 | type == "string" and test("\\A[0-9a-f]{64}\\z"))))
             else .built_from_source == false and ($request.build_from_source | not) end)) |
        select(.status != "passed" or $request.config.language != "bash" or
            ((.built_from_source | type == "boolean") and
             (if .built_from_source then
                ($providers != null and (.bash_source.source_commit | test("\\A([0-9a-f]{40}|[0-9a-f]{64})\\z")) and
                 (.bash_source.entries | map({name,entry}) == $providers and
                    all(.[]; .mode=="100755" and (.sha256 | test("\\A[0-9a-f]{64}\\z")))))
              else ($request.build_from_source | not) end))) |
        select(.status != "passed" or ($request.config.language | IN("bun","typescript") | not) or
            (if .built_from_source == true then
                ($request.config.source_subdir // ".") as $base |
                ($request.config.source_entry // "") as $primary_entry |
                $bun != null and (.bun_source.entries as $entries | ($entries | type) == "array" and
                    ($entries | map(.name)) == $bun and all($entries[];
                        (.entry | source_path) and
                        ($base == "." or (.entry | startswith($base + "/"))) and
                        (if (.name | identity) == ($request.config.binary_name | identity) and $primary_entry != "" then
                            .entry == ((if $base == "." then "" else $base + "/" end) + $primary_entry)
                         else true end) and
                        (.sha256 | type == "string" and test("\\A[0-9a-f]{64}\\z"))))
             else .built_from_source == false and ($request.build_from_source | not) end)) |
        select($code != 0 or .status == "passed" or .status == "skipped") |
        select(if $code == 5 then .status == "interrupted" else .status != "interrupted" end)
    ' <<< "$result" 2>/dev/null); then
        case "$status" in
            5|129|130|141|143) code=5 ;;
            3) code=3 ;; 4) code=4 ;; 124|137|255) code=8 ;; *) code=1 ;;
        esac
        _upgrade_host_error "$request" "$code" "Host $host did not return a valid verification result (transport exit $status)" transport "$diagnostics"
        return "$code"
    fi
    printf '%s\n' "$result"
    return "$status"
)

# Public matrix entry point. --all means all tools, just as in the local
# verifier; --all-hosts is the independent host dimension. With both explicit
# hosts and platforms, platforms constrain those hosts rather than broadening
# the requested scope. Admission completes before the first transport starts.
upgrade_verify_hosts() (
    local tool="${1:-}" all_tools=false all_hosts=false structured=false dry_run=false build=false prepare_plan=false
    local version='' explicit_hosts='' platforms='' value item host configured selected='' names
    local config status=0 request recipe explicit_args timeout reported=false plan
    local build_timeout="${DSR_BUILD_TIMEOUT:-3600}" check_timeout="${UPGRADE_VERIFY_TIMEOUT:-30}"
    local -a tools=() hosts=() requested_platforms=() entries=() host_configs=()
    # Emit a complete machine-readable admission failure even if no host ran.
    for item in "$@"; do [[ "$item" != --json ]] || structured=true; done
    _upgrade_hosts_admission_report() {
        local code="$1"
        if $structured && ! $reported; then
            jq -nc --argjson code "$code" --argjson dry "$dry_run" '
                {mode:"hosts",dry_run:$dry,checks:[],summary:{passed:0,planned:0,failed:0,skipped:0,interrupted:0},
                 phase:"admission",verification_exit_code:$code,error:"Host selection or recipe validation failed"}'
        fi
    }
    trap '_upgrade_hosts_admission_report "$?"' EXIT
    shift 1 2>/dev/null || return 4
    [[ "$tool" != --all ]] || all_tools=true
    $all_tools || [[ "$tool" =~ ^[A-Za-z0-9][A-Za-z0-9_.+-]*$ ]] || return 4
    while (($#)); do
        case "$1" in
            --host|--platform)
                [[ $# -ge 2 && -n "$2" && "$2" != -* && "$2" != ,* && "$2" != *, && "$2" != *,,* ]] || return 4
                value="$2"
                if [[ "$1" == --host ]]; then explicit_hosts+="${explicit_hosts:+,}$value"
                else platforms+="${platforms:+,}$value"; fi
                shift 2 ;;
            --all-hosts) all_hosts=true; shift ;;
            --version|-V) [[ $# -ge 2 && -n "$2" && ${#2} -le 256 && "$2" != -* && "$2" != *[[:cntrl:]]* ]] || return 4; version="$2"; shift 2 ;;
            --build-from-source) build=true; shift ;;
            --dry-run) dry_run=true; shift ;;
            --json) structured=true; shift ;;
            --prepare-plan) prepare_plan=true; shift ;;
            *) log_error "Unknown host verification option: $1"; return 4 ;;
        esac
    done
    [[ "$build_timeout" =~ ^[1-9][0-9]{0,4}$ && "$check_timeout" =~ ^[1-9][0-9]{0,4}$ ]] || return 4
    timeout="${DSR_UPGRADE_HOST_TIMEOUT:-$((3 * build_timeout + 2 * check_timeout + 30))}"
    [[ "$timeout" =~ ^[1-9][0-9]{0,5}$ ]] || return 4
    [[ -n "$explicit_hosts" || -n "$platforms" || "$all_hosts" == true ]] || return 4
    [[ -z "$explicit_hosts" || "$all_hosts" != true ]] || {
        log_error '--all-hosts cannot be combined with explicit --host selectors'
        return 4
    }
    for item in jq yq; do command -v "$item" >/dev/null || return 3; done
    # Validate the complete host inventory using the same typed admission as
    # host-health/build routing. Do not infer SSH aliases from machine names.
    names=$(_hh_list_hosts) || return $?
    [[ -n "$names" ]] || { log_error 'No enabled hosts are configured'; return 4; }
    if [[ -n "$platforms" ]]; then
        IFS=, read -r -a requested_platforms <<< "$platforms"
        for item in "${requested_platforms[@]}"; do
            dsr_platform_is_supported "$item" || { log_error "Unsupported platform: $item"; return 4; }
        done
    fi
    if [[ -n "$explicit_hosts" ]]; then
        IFS=, read -r -a hosts <<< "$explicit_hosts"
    else
        mapfile -t hosts <<< "$names"
    fi
    local -A seen_hosts=() matched_platforms=()
    local -a admitted_hosts=()
    for host in "${hosts[@]}"; do
        [[ "$host" =~ ^[A-Za-z][A-Za-z0-9_-]*$ ]] || return 4
        [[ -z "${seen_hosts[$host]:-}" ]] || continue
        seen_hosts[$host]=1
        config=$(_hh_get_host_config "$host") || { log_error "Host is not configured: $host"; return 4; }
        jq -e '.enabled == true' <<< "$config" >/dev/null || { log_error "Host is disabled: $host"; return 4; }
        configured=$(jq -r .platform <<< "$config") || return 4
        dsr_platform_is_supported "$configured" || return 4
        if ((${#requested_platforms[@]})); then
            selected=false
            for item in "${requested_platforms[@]}"; do [[ "$item" != "$configured" ]] || selected=true; done
            [[ "$selected" == true ]] || continue
        fi
        config=$(jq -ce '{platform,connection,ssh_host} |
            select(.ssh_host | length > 0 and length <= 4096)' <<< "$config") || return 4
        matched_platforms[$configured]=1
        admitted_hosts+=("$host")
        host_configs+=("$config")
    done
    ((${#admitted_hosts[@]})) || { log_error 'No hosts match the requested selection'; return 4; }
    for item in ${requested_platforms[@]+"${requested_platforms[@]}"}; do
        [[ -n "${matched_platforms[$item]:-}" ]] || { log_error "No selected host provides $item"; return 4; }
    done
    if $all_tools; then
        local repos_dir="${ACT_REPOS_DIR:-${DSR_CONFIG_DIR:-$HOME/.config/dsr}/repos.d}" file
        [[ -d "$repos_dir" ]] || return 4
        for file in "$repos_dir"/*.yaml; do
            [[ -f "$file" && "${file##*/}" != _* ]] || continue
            item=${file##*/}; tools+=("${item%.yaml}")
        done
    else tools+=("$tool"); fi
    ((${#tools[@]})) || { log_error 'No registered tools were selected'; return 4; }

    # Freeze every host-specific recipe before executing any of the matrix.
    # Selection mistakes must not leave a partly executed remote matrix.
    local host_index
    for host_index in "${!admitted_hosts[@]}"; do
        host=${admitted_hosts[$host_index]}
        configured=$(jq -r .platform <<< "${host_configs[$host_index]}") || return 4
        for tool in "${tools[@]}"; do
            recipe=$(_upgrade_host_recipe "$tool" "$host" "$configured" "$build") || return $?
            explicit_args=false
            _upgrade_has_explicit_check_args "$tool" && explicit_args=true
            request=$(jq -nc --arg tool "$tool" --arg version "$version" --arg platform "$configured" \
                --argjson config "$recipe" --argjson build "$build" --argjson discover "$all_tools" \
                --argjson explicit "$explicit_args" --argjson build_timeout "$build_timeout" --argjson check_timeout "$check_timeout" '
                {tool:$tool,config:$config,version:$version,expected_platform:$platform,build_from_source:$build,
                 discover:$discover,explicit_check_args:$explicit,build_timeout:$build_timeout,check_timeout:$check_timeout}') || return 4
            entries+=("$(jq -nc --arg host "$host" --argjson config "${host_configs[$host_index]}" \
                --argjson request "$request" '{host:$host,host_config:$config,request:$request}')") || return 4
        done
    done
    plan=$(printf '%s\n' "${entries[@]}" | jq -sc --argjson timeout "$timeout" \
        '{schema_version:1,timeout:$timeout,checks:.}') || return 4
    if $prepare_plan; then
        printf '%s\n' "$plan" || return 1
        reported=true
        return 0
    fi
    local -a execution_args=()
    $structured && execution_args+=(--json)
    $dry_run && execution_args+=(--dry-run)
    upgrade_verify_hosts_plan "$plan" ${execution_args[@]+"${execution_args[@]}"} || status=$?
    reported=true
    return "$status"
)

_upgrade_host_family_valid() {
    local platform="$1" config="$2" language primary
    language=$(jq -r '.language // ""' <<< "$config") || return 4
    primary=$(jq -er .binary_name <<< "$config") || return 4
    _upgrade_go_linker_selection "$config" >/dev/null || return $?
    case "$language" in
        bash) _upgrade_bash_entries "$platform" '' "$primary" <<< "$config" >/dev/null ;;
        go) _upgrade_go_providers "$platform" '' "$primary" "$config" >/dev/null ;;
        bun|typescript) _upgrade_source_family "$platform" '' "$primary" <<< "$config" >/dev/null ;;
    esac
}

_upgrade_source_plan_valid() {
    local policies request platform
    policies=$(jq -c '.checks[].request | select((.config.language | IN("bash","go","bun","typescript")) or (.config | has("source_go_ldflags")))') || return 4
    [[ -n "$policies" ]] || return 0
    while IFS= read -r request; do
        platform=$(jq -er .expected_platform <<< "$request") || return 4
        _upgrade_host_family_valid "$platform" "$(jq -ce .config <<< "$request")" || return 4
    done <<< "$policies"
}

# Execute the exact host/recipe selection admitted by --prepare-plan. Release
# and fallback keep this object in caller memory before publication, so later
# configuration edits cannot reroute a post-release check or change its argv.
# This helper never consults hosts.yaml or repos.d again. Planning and execution
# share the same complete matrix; --dry-run has no transport or worker effects.
upgrade_verify_hosts_plan() (
    local plan="${1:-}" structured=false dry_run=false status=0 failed=0 attempted=0
    local entry host config request tool result timeout item
    local -a entries=() checks=()
    shift 1 2>/dev/null || return 4
    for item in "$@"; do
        case "$item" in --json) structured=true ;; --dry-run) dry_run=true ;; *) return 4 ;; esac
    done
    command -v jq >/dev/null || return 3
    # Admit every retained entry before starting any worker, including entries
    # after the first. Invalid or incomplete plans cannot partially execute.
    if ! plan=$(jq -cse --arg pattern "$(dsr_platform_pattern)" '
        def text: type == "string" and (test("[[:cntrl:]]") | not);
        def duration: type == "number" and . == floor and . > 0 and . <= 99999;
        select(length == 1) | .[0] |
        select(type == "object" and .schema_version == 1 and
            (.timeout | type == "number" and . == floor and . > 0 and . <= 999999) and
            (.checks | type == "array" and length > 0 and
                (map([.host,.request.tool]) | length == (unique | length)))) |
        select(all(.checks[];
            type == "object" and
            (.host | text and test("^[A-Za-z][A-Za-z0-9_-]*$")) and
            (.host_config | type == "object" and
                (.platform | text and test($pattern)) and
                (.connection | IN("local","ssh")) and
                (.ssh_host | text and length > 0 and length <= 4096 and
                    test("^[^[:space:][:cntrl:]-][^[:space:][:cntrl:]]*$"))) and
            (.request.expected_platform == .host_config.platform) and
            (.request | .build_from_source as $build | .expected_platform as $platform | type == "object" and
                (.tool | text and test("^[A-Za-z0-9][A-Za-z0-9_.+-]*$")) and
                (.version | text and length <= 256 and (startswith("-") | not)) and
                ([.build_from_source,.discover,.explicit_check_args] | all(.[]; type == "boolean")) and
                (.build_timeout | duration) and (.check_timeout | duration) and
                (.config | . as $config | type == "object" and (tojson | utf8bytelength <= 32768) and
                    (.binary_name | text and test("^[A-Za-z0-9][A-Za-z0-9_.+-]*$")) and
                    (.local_path | text) and
                    (.upgrade_check_args | type == "array" and length > 0 and length <= 64 and
                        all(.[]; text and length > 0 and length <= 4096)) and
                    ((has("language") | not) or (.language | IN("go","rust","bun","typescript")) or
                        (.language == "bash" and ($platform | startswith("windows/") | not)) or
                        (.language == "python" and ($build | not))) and
                    all(["source_subdir","source_entry","source_package"][];
                        . as $field | $config | (has($field) | not) or (.[$field] | text)) and
                    ((has("source_features") | not) or
                        (.source_features | type == "array" and length <= 64 and
                         length == (unique | length) and all(.[]; text and length > 0 and length <= 128 and
                            test("^[A-Za-z0-9_][A-Za-z0-9_.+-]*(/[A-Za-z0-9_][A-Za-z0-9_.+-]*)?$")))) and
                    ((has("source_no_default_features") | not) or
                        (.source_no_default_features | type == "boolean")) and
                    ((has("source_go_tags") | not) or (.language == "go" and
                        (.source_go_tags | type == "array" and length <= 64 and length == (unique | length) and
                            all(.[]; type == "string" and length > 0 and length <= 128 and
                                test("\\A[A-Za-z0-9_][A-Za-z0-9_.]*\\z")))))))))
    ' <<< "$plan" 2>/dev/null) || ! _upgrade_source_plan_valid <<< "$plan"; then
        log_error 'Invalid retained upgrade verification plan'
        if $structured; then
            jq -nc --argjson dry "$dry_run" '
                {mode:"hosts",dry_run:$dry,checks:[],summary:{passed:0,planned:0,failed:0,skipped:0,interrupted:0},
                 phase:"admission",verification_exit_code:4,error:"Invalid retained upgrade verification plan"}'
        fi
        return 4
    fi
    timeout=$(jq -r .timeout <<< "$plan") || return 4
    mapfile -t entries < <(jq -c '.checks[]' <<< "$plan")
    local interrupted=false
    for entry in "${entries[@]}"; do
            host=$(jq -r .host <<< "$entry") || return 4
            config=$(jq -c .host_config <<< "$entry") || return 4
            request=$(jq -c .request <<< "$entry") || return 4
            tool=$(jq -r .tool <<< "$request") || return 4
            status=0
            if $dry_run; then
                result=$(jq -nc --argjson request "$request" '
                    {tool:$request.tool,binary:$request.config.binary_name,status:"planned",dry_run:true,
                     built_from_source:false,build_planned:$request.build_from_source,platform:null,observed_hostname:null,
                     exit_code:null,verification_exit_code:0,found_asset:false,latest_version:null,output:"",
                     expected_version:(if $request.version=="" then null else ($request.version | ltrimstr("v")) end),
                     source_path:$request.config.local_path,upgrade_check_args:$request.config.upgrade_check_args}') || return 1
                log_info "[DRY RUN] Would verify $tool on $host ($(jq -r .platform <<< "$config"))"
            else
                log_info "Verifying $tool on configured host $host..."
                result=$(_upgrade_host_execute "$host" "$config" "$request" "$timeout") || status=$?
            fi
            if [[ -z "$result" ]]; then
                ((status != 0)) || status=1
                result=$(_upgrade_host_error "$request" "$status" 'Could not assemble the host result') || return "$status"
            fi
            result=$(jq -c --arg host "$host" --argjson config "$config" \
                '.host=$host | .connection=$config.connection | .expected_platform=$config.platform' <<< "$result") || return 1
            checks+=("$result")
            if [[ "$status" == 5 ]]; then interrupted=true; break; fi
            if ((status != 0)); then ((failed+=1))
            elif ! jq -e '.status == "skipped"' <<< "$result" >/dev/null; then ((attempted+=1)); fi
    done
    status=0
    if $interrupted; then status=5
    elif ((failed > 0 || attempted == 0)); then status=1
    fi
    if $structured; then
        printf '%s\n' "${checks[@]}" | jq -sc --argjson dry "$dry_run" '
            {mode:"hosts",dry_run:$dry,checks:.,summary:{
                passed:map(select(.status=="passed"))|length,
                planned:map(select(.status=="planned"))|length,
                failed:map(select(.status=="failed" or .status=="error"))|length,
                skipped:map(select(.status=="skipped"))|length,
                interrupted:map(select(.status=="interrupted"))|length}}' || return 1
    fi
    return "$status"
)

# Post-release verification is advisory about an already published release.
# Preserve the worker result independently of publication and bind every
# receipt to the frozen plan. A cancelled matrix may contain only its completed
# prefix; ordinary failures must still account for every selected host.
upgrade_verify_release_report() {
    local tool="$1" version="$2" plan="$3" report checked status=0
    report=$(upgrade_verify_hosts_plan "$plan" --json) || status=$?
    if ! checked=$(jq -cse --arg tool "$tool" --arg version "${version#v}" \
            --argjson code "$status" --slurpfile plan /dev/fd/3 '
        select(($plan | length) == 1 and length == 1) | .[0] |
        select(type == "object" and .mode == "hosts" and .dry_run == false and
            (.checks | type == "array" and length > 0)) |
        .checks as $checks | $plan[0].checks as $expected |
        select(($checks | length) <= ($expected | length)) |
        select(all(range(0; $checks | length); . as $i |
            $checks[$i] as $check | $expected[$i] as $entry |
            $entry.request.tool == $tool and $entry.request.discover == false and
            ($entry.request.version | ltrimstr("v")) == $version and
            $check.host == $entry.host and $check.connection == $entry.host_config.connection and
            $check.expected_platform == $entry.host_config.platform and
            $check.tool == $tool and $check.binary == $entry.request.config.binary_name and
            $check.expected_version == $version and $check.dry_run == false and
            ($check.output | type == "string") and
            ($check.verification_exit_code | type == "number" and . == floor and . >= 0 and . <= 255) and
            (if $check.status == "passed" then
                $check.verification_exit_code == 0 and $check.exit_code == 0 and
                $check.found_asset == true and $check.latest_version == $version and
                $check.platform == $entry.host_config.platform and
                ($check.observed_hostname | type == "string" and length > 0)
             elif $check.status == "interrupted" then $check.verification_exit_code == 5
             else ($check.status == "failed" or $check.status == "error") and
                $check.verification_exit_code != 0 and $check.verification_exit_code != 5 end))) |
        select(.summary == {
            passed:([$checks[] | select(.status == "passed")] | length),planned:0,
            failed:([$checks[] | select(.status == "failed" or .status == "error")] | length),skipped:0,
            interrupted:([$checks[] | select(.status == "interrupted")] | length)}) |
        select(if $code == 0 then
            ($checks | length) == ($expected | length) and .summary.passed == ($checks | length)
          elif $code == 5 then
            .summary.interrupted == 1 and $checks[-1].status == "interrupted"
          else $code == 1 and ($checks | length) == ($expected | length) and
            .summary.failed > 0 and .summary.interrupted == 0 end) |
        . + {status:(if $code == 0 then "passed" elif $code == 5 then "interrupted" else "failed" end),
             verification_exit_code:$code}
    ' 3<<< "$plan" <<< "$report" 2>/dev/null); then
        jq -nc --argjson code "$status" \
            '{mode:"hosts",status:"error",verification_exit_code:$code,error:"Invalid host upgrade verification report"}' || return 4
        ((status != 0)) || status=1
        return "$status"
    fi
    printf '%s\n' "$checked" || return 1
    return "$status"
}

if [[ "${_DSR_CLI_PRIVATE_FUNCTIONS:-}" != true ]]; then  # private inside the dsr CLI (see dsr)
export -f upgrade_verify_hosts upgrade_verify_hosts_plan upgrade_verify_release_report
fi

