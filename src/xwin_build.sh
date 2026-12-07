#!/usr/bin/env bash
# Execute a cargo-xwin binary set with the prepared
# dsr-h4y0 inputs. This is not a replacement for DSR's source/release gates.
_XWIN_BUILD_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=src/guardrails.sh
source "$_XWIN_BUILD_DIR/guardrails.sh" || { return 3 2>/dev/null || exit 3; }
# shellcheck source=src/xwin_toolchain.sh
source "$_XWIN_BUILD_DIR/xwin_toolchain.sh"
# shellcheck source=src/cargo_cache.sh
source "$_XWIN_BUILD_DIR/cargo_cache.sh"

# Cargo accepts additive repeated/comma/space feature lists. Canonicalize once
# before creating a run, then use the frozen selection for metadata and build.
# Feature names follow Cargo's Unicode XID rules with its extra punctuation;
# dependency-expression syntax (dep:foo and foo?/bar) belongs in Cargo.toml.
_xwb_feature_selection() {
    command -v python3 >/dev/null || return 3
    python3 - "$@" <<'PY'
import json
import re
import sys

def component(value):
    return bool(value) and (value[0].isidentifier() or value[0] in "0123456789") and all(
        c in "-+." or ("x" + c).isidentifier() for c in value[1:])

try:
    all_features, no_default_features, *lists = sys.argv[1:]
    if all_features not in ("true", "false") or no_default_features not in ("true", "false"):
        raise ValueError("feature switches must be booleans")
    features = set()
    for value in lists:
        names = [name for name in re.split("[ ,]+", value) if name]
        if not names or any(len(name.split("/")) > 2 or not all(
                component(part) for part in name.split("/")) for name in names):
            raise ValueError("invalid Cargo feature list: " + repr(value))
        features.update(names)
    print(json.dumps({"features": sorted(features), "all_features": all_features == "true",
                      "no_default_features": no_default_features == "true"}, sort_keys=True))
except ValueError as error:
    print("[xwin-build] " + str(error), file=sys.stderr)
    sys.exit(4)
PY
}

_xwb_feature_arguments() {
    jq -r '[(if (.features|length)>0 then "--features", (.features|join(",")) else empty end),
        (if .all_features then "--all-features" else empty end),
        (if .no_default_features then "--no-default-features" else empty end)] | .[]' <<< "$1"
}

# Validate headers AND bounded section data; a .exe suffix or MZ prefix alone
# cannot establish the target. Never execute the candidate binary.
xwin_validate_pe() {
    [[ $# == 2 || $# == 3 ]] || return 4
    local kind=${3:-bin}
    [[ "$kind" == bin || "$kind" == cdylib ]] || return 4
    command -v python3 >/dev/null || return 3
    local descriptor
    descriptor=$(_xwt_target_descriptor "$2") || return 4
    python3 - "$1" "$descriptor" "$kind" <<'PY'
import hashlib
import json
import os
import stat
import struct
import sys

try:
    expected = json.loads(sys.argv[2])
    library = sys.argv[3] == "cdylib"
    fd = os.open(sys.argv[1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as image:
        before = os.fstat(image.fileno())
        if not stat.S_ISREG(before.st_mode):
            raise ValueError("not a regular file")
        size = before.st_size

        def read(offset, count):
            if offset < 0 or count < 0 or offset + count > size:
                raise ValueError("truncated PE data")
            image.seek(offset)
            data = image.read(count)
            if len(data) != count:
                raise ValueError("short PE read")
            return data

        dos = read(0, 64)
        if dos[:2] != b"MZ":
            raise ValueError("missing DOS signature")
        pe = struct.unpack_from("<I", dos, 60)[0]
        if pe < 64 or read(pe, 4) != b"PE\0\0":
            raise ValueError("invalid PE signature/offset")
        machine, count, _, _, _, opt_size, flags = struct.unpack("<HHIIIHH", read(pe + 4, 20))
        if machine != expected["machine_code"] or not 1 <= count <= 96 or not flags & 2 or bool(flags & 0x2000) != library:
            raise ValueError("wrong image kind or architecture for " + expected["target"])
        opt = read(pe + 24, opt_size)
        if opt_size < 112 or struct.unpack_from("<H", opt)[0] != 0x20B:
            raise ValueError("not PE32+")
        entry = struct.unpack_from("<I", opt, 16)[0]
        image_size, headers_size = struct.unpack_from("<II", opt, 56)
        directories = struct.unpack_from("<I", opt, 108)[0]
        table = pe + 24 + opt_size
        if (directories > (opt_size - 112) // 8 or
                not table + count * 40 <= headers_size <= size or
                entry >= image_size or (entry == 0 and not library) or
                struct.unpack_from("<H", opt, 68)[0] not in (2, 3)):
            raise ValueError("invalid image/optional-header bounds")
        ranges = []
        entry_backed = False
        for number in range(count):
            section = read(table + number * 40, 40)
            virtual_size, address, raw_size, raw_offset = struct.unpack_from("<IIII", section, 8)
            section_flags = struct.unpack_from("<I", section, 36)[0]
            if address + max(virtual_size, raw_size) > image_size:
                raise ValueError("section exceeds virtual image")
            if raw_size:
                if raw_offset < headers_size or raw_offset + raw_size > size:
                    raise ValueError("section exceeds file")
                ranges.append((raw_offset, raw_offset + raw_size))
            if section_flags & 0x20000000 and address <= entry < address + min(virtual_size, raw_size):
                entry_backed = True
        ranges.sort()
        # A DLL linked without DllMain may have a zero entry point.
        if not ranges or any(left[1] > right[0] for left, right in zip(ranges, ranges[1:])) or (entry and not entry_backed):
            raise ValueError("overlapping sections or unbacked entry point")
        image.seek(0)
        digest = hashlib.sha256()
        for block in iter(lambda: image.read(1024 * 1024), b""):
            digest.update(block)
        after = os.fstat(image.fileno())
        if (before.st_size, before.st_mtime_ns, before.st_ctime_ns) != (after.st_size, after.st_mtime_ns, after.st_ctime_ns):
            raise ValueError("image changed during verification")
        print(json.dumps({"format": "PE32+", "machine": expected["machine"],
                          "machine_code": machine, "sha256": digest.hexdigest(), "size_bytes": size}))
except (OSError, ValueError, struct.error) as error:
    print("[xwin-build] " + str(error), file=sys.stderr)
    sys.exit(7)
PY
}

# Each command owns a session. Cancellation kills only its process group,
# including descendants; timeout --foreground avoids creating a nested group.
_xwb_run() {
    local saved_traps monitor="$-"
    saved_traps=$(trap -p HUP INT TERM)
    set +m
    local cwd="$1" log="$2" seconds="$3" pid rc=0 capture=''
    shift 3
    if [[ "${1:-}" == --stdout ]]; then
        [[ $# -ge 3 && -n "$2" ]] || return 4
        capture=$2
        shift 2
        [[ ! -e "$capture" && ! -L "$capture" ]] || return 2
    fi
    _xwb_cancel() {
        trap '' HUP INT TERM
        kill -TERM -- "-$pid" 2>/dev/null || true
        sleep 1
        kill -KILL -- "-$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        exit 5
    }
    if [[ -n "$capture" ]]; then
        (cd "$cwd" && exec setsid --wait timeout --foreground --kill-after=5s "${seconds}s" "$@") > "$capture" 2> "$log" &
    else
        (cd "$cwd" && exec setsid --wait timeout --foreground --kill-after=5s "${seconds}s" "$@") > "$log" 2>&1 &
    fi
    pid=$!
    trap _xwb_cancel HUP INT TERM
    wait "$pid" || rc=$?
    # Finished commands must not leave background compiler children behind,
    # whether they succeeded, failed, or hit the deadline.
    kill -KILL -- "-$pid" 2>/dev/null || true
    trap - HUP INT TERM
    # Only Bash's own trap serialization is evaluated, never input arguments.
    eval "$saved_traps"
    [[ "$monitor" != *m* ]] || set -m
    return "$rc"
}

# Verify the paths actually selected by PATH, including LLVM multicall roles.
# Matching --version text cannot bless a shim replaced during a build.
_xwb_check_shims() {
    local plan="$1" bin="$2" entries name path
    [[ -d "$bin" && ! -L "$bin" ]] || return 7
    entries=$(jq -r '.tools as $t | $t + {
        "clang++":($t["clang++"]//$t.clang),
        "llvm-lib":($t["llvm-lib"]//$t["llvm-ar"]),
        "llvm-dlltool":($t["llvm-dlltool"]//$t["llvm-ar"])
        } | to_entries[] | [.key,.value.path] | @tsv' <<< "$plan") || return 1
    while IFS=$'\t' read -r name path; do
        [[ -L "$bin/$name" && "$(readlink -- "$bin/$name")" == "$path" ]] || return 7
    done <<< "$entries"
}

# Bind the SDK selectors the compiler will actually follow, not just the
# original pinned view. Inventory verification remains a separate required
# check: this observation proves selection, not the SDK contents by itself.
_xwb_check_sdk_selection() {
    local plan="$1" run="$2" view="$3" output="${4:-}"
    python3 -I - "$run" "$view" "$plan" "$output" <<'PY'
import hashlib, json, os, pathlib, re, stat, sys

def fail(message):
    sys.stderr.write('[dsr] selected xwin SDK: ' + message + '\n')
    sys.exit(7)

def physical_directory(path):
    if not path.is_absolute():
        fail('SDK/run paths must be absolute')
    for component in (path, *path.parents):
        if component.is_symlink() or not component.is_dir():
            fail('SDK/run directory changed or contains a link: ' + str(component))
    if path.resolve(strict=True) != path:
        fail('SDK/run directory is not the selected physical path: ' + str(path))

def same_directory(fd, path):
    held, named = os.fstat(fd), os.stat(path, follow_symlinks=False)
    if not stat.S_ISDIR(named.st_mode) or (held.st_dev, held.st_ino) != (named.st_dev, named.st_ino):
        fail('selected directory identity changed: ' + str(path))

def read_run_input(fd, name):
    leaf = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd)
    with os.fdopen(leaf, 'rb') as stream:
        if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
            fail('selection input is not a regular file: ' + name)
        raw = stream.read(1048577)
    if len(raw) > 1048576:
        fail('selection input exceeds the bounded manifest/environment size: ' + name)
    return raw

run_fd = cache_fd = None
try:
    run, view = map(pathlib.Path, sys.argv[1:3])
    plan = json.loads(sys.argv[3])
    physical_directory(run)
    physical_directory(view)
    run_fd = os.open(run, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    same_directory(run_fd, run)
    manifest_bytes = read_run_input(run_fd, 'manifest.json')
    key = hashlib.sha256(manifest_bytes).hexdigest()
    if not re.fullmatch(r'[0-9a-f]{64}', view.name) or key != view.name or \
            json.loads(manifest_bytes) != plan:
        fail('selected SDK view differs from the frozen manifest')
    raw = read_run_input(run_fd, 'environment.nul')
    if not raw.endswith(b'\0'):
        fail('incomplete build environment')
    environment = {}
    for entry in raw[:-1].split(b'\0'):
        name, separator, value = entry.decode('utf-8').partition('=')
        if not separator or not re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*', name) or name in environment:
            fail('invalid or duplicate build environment entry')
        environment[name] = value
    expected = {
        'XWIN_CACHE_DIR': str(run / 'xwin'),
        'XWIN_CROSS_COMPILER': 'clang',
        'XWIN_MSVC_SYSROOT_DOWNLOAD_URL': plan['sysroot']['url'],
        'CFLAGS': '-nobuiltininc -I ' + str(view / 'include'),
        'CXXFLAGS': '-nobuiltininc -I ' + str(view / 'include'),
        'LIB': str(view / 'lib'),
    }
    if any(environment.get(name) != value for name, value in expected.items()):
        fail('build environment no longer selects the pinned SDK')
    physical_directory(run / 'xwin')
    cache_fd = os.open('xwin', os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=run_fd)
    same_directory(cache_fd, run / 'xwin')
    for name in ('sysroot', 'include', 'lib'):
        physical_directory(view / name)
    selected = run / 'xwin/windows-msvc-sysroot'
    wanted = view / 'sysroot'
    selected_stat = os.stat('windows-msvc-sysroot', dir_fd=cache_fd, follow_symlinks=False)
    if not stat.S_ISLNK(selected_stat.st_mode):
        fail('compiler-selected sysroot is not the required pinned-view link')
    selected_link = os.readlink('windows-msvc-sysroot', dir_fd=cache_fd)
    selected_root = selected.resolve(strict=True)
    if selected_link != str(wanted) or selected_root != wanted:
        fail('compiler-selected sysroot link does not select the pinned view')
    # cargo-xwin prefers a nested windows-msvc-sysroot directory when present.
    # The prepared view binds the top-level root; do not attest a different one.
    nested = selected / 'windows-msvc-sysroot'
    if nested.is_dir() or nested.is_symlink():
        fail('nested sysroot would change cargo-xwin SDK selection')
    observed_environment = {name: environment[name] for name in expected}
    result = {'schema_version': 1, 'kind': 'dsr-xwin-sdk-selection',
              'manifest_sha256': key, 'target': plan['target'], 'view': str(view),
              'cache_dir': observed_environment['XWIN_CACHE_DIR'], 'sysroot_link': str(selected),
              'sysroot': str(selected_root), 'environment': observed_environment}
    text = json.dumps(result, sort_keys=True) + '\n'
    physical_directory(run)
    same_directory(run_fd, run)
    same_directory(cache_fd, run / 'xwin')
    if sys.argv[4]:
        output = pathlib.Path(sys.argv[4])
        if not output.is_absolute() or output.parent != run or output.name not in (
                'sdk-before-build.json', 'sdk-after-build.json', 'sdk-before-admission.json'):
            fail('SDK observation output must be a dedicated run-owned receipt')
        # Compilation can create a hostile link or preexisting destination.
        # Never overwrite either one while trying to retain the observation.
        fd = os.open(output.name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                     0o600, dir_fd=run_fd)
        with os.fdopen(fd, 'w') as stream:
            stream.write(text)
            held = os.fstat(stream.fileno())
        named = os.stat(output.name, dir_fd=run_fd, follow_symlinks=False)
        if not stat.S_ISREG(named.st_mode) or (held.st_dev, held.st_ino) != (named.st_dev, named.st_ino):
            fail('SDK observation receipt identity changed before admission')
        physical_directory(run)
        same_directory(run_fd, run)
        same_directory(cache_fd, run / 'xwin')
    else:
        sys.stdout.write(text)
except (OSError, ValueError, UnicodeError, KeyError, TypeError, RuntimeError) as error:
    fail('cannot observe selected SDK: ' + str(error))
finally:
    if cache_fd is not None:
        os.close(cache_fd)
    if run_fd is not None:
        os.close(run_fd)
PY
}

_xwb_source_inputs() {
    local project="$1" name hash entries='{}'
    for name in Cargo.toml Cargo.lock .cargo/config .cargo/config.toml; do
        hash=null
        if [[ -e "$project/$name" || -L "$project/$name" ]]; then
            _pkg_path_has_no_links "$project" "$name" || return 7
            [[ -f "$project/$name" ]] || return 7
            hash=$(_xwt_hash "$project/$name") || return $?
        fi
        entries=$(jq -cnS --argjson entries "$entries" --arg name "$name" --arg hash "$hash" \
            '$entries+{($name):(if $hash=="null" then null else $hash end)}') || return 1
    done
    printf '%s\n' "$entries"
}

# Hash identities and capture versions under exactly the build cwd/environment.
# stdout is a deterministic map; verbose version text is retained in files.
_xwb_versions() {
    local plan="$1" project="$2" dir="$3" envfile="$4" tool argument hash
    local -a environment=()
    while IFS= read -r -d '' argument; do environment+=("$argument"); done < "$envfile"
    _xwb_check_shims "$plan" "${dir%/*}/bin" || return $?
    mkdir "$dir" || return 1
    for tool in cargo cargo-xwin rustc clang lld-link llvm-ar; do
        argument=--version
        [[ "$tool" != cargo && "$tool" != rustc ]] || argument=-vV
        _xwb_run "$project" "$dir/$tool.txt" 30 env -i "${environment[@]}" "$tool" "$argument" || return $?
        [[ -s "$dir/$tool.txt" ]] || return 7
        hash=$(_xwt_hash "$dir/$tool.txt") || return $?
        printf '%s\t%s\n' "$tool" "$hash"
    done > "$dir/index.tsv"
    _xwb_check_shims "$plan" "${dir%/*}/bin" || return $?
    _xwt_check_tools "$plan" || return $?
    jq -RcsS 'split("\n")|map(select(length>0)|split("\t")|{key:.[0],value:.[1]})|from_entries' "$dir/index.tsv"
}

xwin_toolchain_build() ( _xwb_build "$@"; )

# Validate the actual build cwd, including a newly staged release snapshot.
_xwb_source_location() {
    local project="$1" target="$2" parent name
    for name in Cargo.toml Cargo.lock; do [[ -f "$project/$name" && ! -L "$project/$name" ]] || return 4; done
    parent=${project%/*}; [[ -n "$parent" ]] || parent=/
    while :; do
        for name in config config.toml; do
            [[ ! -e "$parent/.cargo/$name" && ! -L "$parent/.cargo/$name" ]] || {
                _xwt_log 'Stage the project outside ancestor Cargo configurations'; return 4;
            }
        done
        [[ "$parent" != / ]] || break
        parent=${parent%/*}; [[ -n "$parent" ]] || parent=/
    done
    [[ ! -e "$project/$target.json" && ! -L "$project/$target.json" ]] || return 4
}

# Reuse the same controlled cwd/environment for both dependency observations.
# Cargo-xwin's internal subprocess environment is not asserted by this receipt.
_xwb_metadata() {
    local project="$1" run="$2" phase="$3" binary="$4" package="$5" version="$6" offline="$7" seconds="$8" argument
    local source_set_receipt="${9:-}" binaries_json="${10:-}"
    local feature_selection="${11:-}" target="${12:-}" kind="${13:-bin}" feature_arguments
    _xwt_target_descriptor "$target" >/dev/null || return 4
    local -a environment=() command=("$run/bin/cargo" metadata --locked --format-version 1
        --filter-platform "$target" --manifest-path "$project/Cargo.toml")
    local -a source_args=()
    [[ -z "$source_set_receipt" ]] || source_args=("$source_set_receipt")
    [[ -z "$binaries_json" ]] || source_args=("$source_set_receipt" "$binaries_json")
    [[ "$kind" == bin ]] || source_args=("$source_set_receipt" "$binaries_json" "$kind")
    while IFS= read -r -d '' argument; do environment+=("$argument"); done < "$run/environment.nul"
    if [[ -n "$feature_selection" ]]; then
        feature_arguments=$(_xwb_feature_arguments "$feature_selection") || return 4
        while IFS= read -r argument; do [[ -z "$argument" ]] || command+=("$argument"); done <<< "$feature_arguments"
    fi
    [[ "$offline" == false ]] || command+=(--offline)
    _xwb_run "$project" "$run/metadata-$phase.log" "$seconds" --stdout "$run/metadata-$phase.raw.json" \
        env -i "${environment[@]}" "${command[@]}" || return $?
    xwin_source_metadata "$run/metadata-$phase.raw.json" "$project" "$binary" "$package" \
        "$run/metadata-$phase.json" "$version" "${source_args[@]}" > "$run/selection-$phase.json"
}

# A companion binary cannot disappear behind a successful primary. Admit one
# exact Cargo record per selection, and no unexpected binary executable. Build
# scripts/libraries are not release executables and do not count toward the set.
_xwb_artifact_messages() {
    local messages="$1" selection="$2" project="$3" target_dir="$4"
    jq -es --slurpfile selected "$selection" --arg project "$project" --arg dir "$target_dir" '
        $selected[0] as $selection | ($selection.binaries // [$selection]) as $wanted |
        [.[] | select(.reason=="compiler-artifact" and .executable!=null and
            (.target.kind|type=="array" and index("bin")!=null))] as $outputs |
        all(.[];type=="object") and
        (.[-1].reason=="build-finished" and .[-1].success==true) and
        ([.[]|select(.reason=="build-finished")]|length)==1 and
        if $selection.target_kind=="cdylib" then
            [.[] | select(.reason=="compiler-artifact" and .package_id==$selection.package_id and
                .target.name==$selection.binary and (.target.crate_types|index("cdylib"))!=null and
                (.target.kind|index("cdylib")!=null or index("lib")!=null))] as $records |
            ($outputs|length)==0 and ($records|length)==1 and
            ($records[0] | .target.src_path==($project+"/"+$selection.binary_source) and
                (.features|sort)==($selection.features|sort) and .profile.test==false and .executable==null and
                ([.filenames[]|select(endswith(".dll"))]==[($dir+"/"+$selection.binary+".dll")]))
        else ($outputs|length)==($wanted|length) and
        all($wanted[];. as $b |
            [$outputs[] | select(.package_id==$b.package_id and .target.name==$b.binary and
                .target.src_path==($project+"/"+$b.binary_source) and
                (.features|sort)==($b.features|sort) and .profile.test==false and
                .executable==($dir+"/"+$b.binary+".exe"))] | length==1) end
    ' "$messages" >/dev/null || { _xwt_log 'Cargo did not attest the complete selected binary set'; return 7; }
}

# Emit the established DSR manifest profile, not a parallel release format.
# The manifest and its receipt become visible together through one directory
# rename. No successful release manifest is left behind by a validation failure.
_xwb_export_release() {
    local run="$1" repo="$2" tag="$3" tool="$4" source_hash="$5" uuid="$6" started="$7"
    local finished duration manifest_sha asset sha size rows descriptor platform
    descriptor=$(_xwt_target_descriptor "$(jq -r '.target' "$run/.result.json")") || return 4
    platform=$(jq -r '.platform' <<< "$descriptor") || return 4
    # shellcheck source=src/slsa.sh
    source "$_XWIN_BUILD_DIR/slsa.sh" || return 3
    finished=$(date -u +'%Y-%m-%dT%H:%M:%SZ') || return 1
    duration=$(( $(date +%s) - started ))
    ((duration >= 0)) || return 7
    # Dependency pins must survive both graph admissions and the manifest
    # handoff; an omitted list must not turn a sibling build into a root-only
    # release. Full repository/tree/file evidence remains in source_snapshot.
    jq -en --slurpfile source "$run/release-source.json" --slurpfile selection "$run/selection-after.json" '
        (($source[0].dependencies // [] | map({relative_path,git_sha}) | sort_by(.relative_path)) ==
         ($selection[0].source_dependencies | sort_by(.relative_path)))' >/dev/null || return 7
    mkdir "$run/.release-ready" || return 2
    jq -cn --arg tag "$tag" --arg tool "$tool" --arg uuid "$uuid" \
        --arg finished "$finished" --argjson duration "$duration" --arg source_hash "$source_hash" --arg platform "$platform" \
        --slurpfile result "$run/.result.json" --slurpfile source "$run/release-source.json" \
        --slurpfile selection "$run/selection-after.json" '
        $result[0] as $r | $source[0] as $s |
        {schema_version:"1.0.0",tool:$tool,version:$tag,run_id:$uuid,
         build_purpose:"release",publishable:true,requested_targets:[$platform],
         source:{git_sha:$s.git_sha,git_ref:$s.git_ref,repository:$s.repository,
             dependencies:($s.dependencies // [] | map({relative_path,git_sha}) | sort_by(.relative_path)),
             snapshot_sha256:$s.snapshot_sha256,receipt_sha256:$source_hash},
         built_at:$finished,duration_ms:($duration*1000),status:"success",
         summary:{total:1,success:1,failed:0},
         hosts:[{host:"local",platform:$platform,status:"success",method:"local"}],
         build_environments:[{target:$platform,target_triple:$r.target,host:"local",method:"pinned-cargo-xwin",
             build_influence_env:$r.build_influence_env,tool_versions:$r.tool_versions,
             toolchain:$r.toolchain,selected_sdk:$r.selected_sdk,cargo_metadata:$selection[0],source_snapshot:$s,
             cargo_cache:$r.cargo_cache,feature_selection:$r.feature_selection,
             command:$r.command}],
         artifacts:[$r.artifacts[] | {name,target:$platform,target_triple:$r.target,sha256,
             size_bytes,archive_format:"binary",signed:false,
             signature_file:"",build_purpose:"release",publishable:true}]}' \
        > "$run/.release-ready/build-manifest.json" || return 1
    _slsa_manifest_statement "$run/.release-ready/build-manifest.json" "$repo" dsr:pinned-cargo-xwin >/dev/null || return $?
    [[ "$(_xwt_hash "$run/release-source.json")" == "$source_hash" ]] || return 7
    xwin_source_verify "$run/source" "$run/release-source.json" || return $?
    rows=$(jq -r '.artifacts[]|[.name,.sha256,.size_bytes]|@tsv' "$run/.result.json") || return 7
    while IFS=$'\t' read -r asset sha size; do
        [[ -f "$run/artifacts/$asset" && ! -L "$run/artifacts/$asset" &&
           "$(_xwt_hash "$run/artifacts/$asset")" == "$sha" &&
           "$(stat -c %s -- "$run/artifacts/$asset")" == "$size" ]] || return 7
    done <<< "$rows"
    manifest_sha=$(_xwt_hash "$run/.release-ready/build-manifest.json") || return $?
    jq -c --arg path "$run/release/build-manifest.json" --arg sha "$manifest_sha" \
        --slurpfile selection "$run/selection-after.json" \
        '.+{release_manifest:{path:$path,sha256:$sha},source_dependencies:$selection[0].source_dependencies,
            resolved_siblings:$selection[0].resolved_siblings}' "$run/.result.json" \
        > "$run/.release-ready/result.json" || return 1
    [[ ! -e "$run/release" && ! -L "$run/release" ]] || return 2
    mv -T -- "$run/.release-ready" "$run/release" || return 1
    cat "$run/release/result.json"
}

# The CLI backgrounds this non-subshell worker directly so $! is the process
# with the signal trap, not an intermediate asynchronous function wrapper.
_xwb_build() {
    set -uo pipefail
    dsr_native_rch_policy "windows/pinned-xwin" "${RCH_REQUIRE_REMOTE:-}" || return 4
    umask 077
    local manifest='' project='' run='' binary='' package='' cache='' cargo_cache='' seconds=3600 offline=false
    local release_repo='' release_tag='' release_tool='' source_sha='' asset_name='' release=false
    local sibling_crates='' sibling_hash='' source_set_receipt=''
    local profile=release profile_dir
    local -a profile_args=(--release)
    local all_features=false no_default_features=false feature_selection feature_arguments feature_hash argument
    local -a binaries=() feature_lists=() feature_args=()
    local -A seen=() binary_names=()
    local selected_binary binaries_json library='' target_kind=bin suffix=exe
    while (($#)); do
        [[ -n "$1" && ( "$1" == --bin || "$1" == --features || -z "${seen[$1]:-}" ) ]] || return 4
        seen[$1]=1
        case "$1" in
            --offline) offline=true; shift ;;
            --all-features) all_features=true; shift ;;
            --no-default-features) no_default_features=true; shift ;;
            --manifest|--project|--run-dir|--bin|--lib|--package|--cache-dir|--cargo-cache|--timeout|--release-repo|--release-tag|--source-sha|--tool|--asset-name|--sibling-crates|--features|--profile)
                [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || return 4
                case "$1" in
                    --manifest) manifest=$2 ;; --project) project=$2 ;; --run-dir) run=$2 ;;
                    --bin) binaries+=("$2") ;; --lib) library=$2 ;; --package) package=$2 ;; --cache-dir) cache=$2 ;;
                    --cargo-cache) cargo_cache=$2 ;; --timeout) seconds=$2 ;;
                    --release-repo) release_repo=$2 ;; --release-tag) release_tag=$2 ;;
                    --source-sha) source_sha=$2 ;; --tool) release_tool=$2 ;; --asset-name) asset_name=$2 ;;
                    --sibling-crates) sibling_crates=$2 ;;
                    --profile) profile=$2 ;;
                    --features) feature_lists+=("$2") ;;
                esac
                shift 2 ;;
            *) _xwt_log "Unknown build option: $1"; return 4 ;;
        esac
    done
    [[ "$profile" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]*$ ]] || { _xwt_log 'Invalid Cargo profile name'; return 4; }
    [[ "$profile" == release ]] || profile_args=(--profile "$profile")
    case "$profile" in
        dev|test) profile_dir=debug ;;
        release|bench) profile_dir=release ;;
        *) profile_dir="$profile" ;;
    esac
    feature_selection=$(_xwb_feature_selection "$all_features" "$no_default_features" "${feature_lists[@]}") || return $?
    feature_arguments=$(_xwb_feature_arguments "$feature_selection") || return 4
    while IFS= read -r argument; do [[ -z "$argument" ]] || feature_args+=("$argument"); done <<< "$feature_arguments"
    if [[ -n "$library" ]]; then
        [[ ${#binaries[@]} == 0 && "$library" =~ ^[A-Za-z][A-Za-z0-9_]{0,127}$ ]] || return 4
        binaries=("$library")
        target_kind=cdylib
        suffix=dll
    fi
    (( ${#binaries[@]} >= 1 && ${#binaries[@]} <= 32 )) || return 4
    for selected_binary in "${binaries[@]}"; do
        [[ "$selected_binary" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$ &&
           -z "${binary_names[${selected_binary,,}]:-}" ]] || return 4
        binary_names[${selected_binary,,}]=1
    done
    binary=${binaries[0]}
    # One explicit asset name cannot rename an entire set. Multi-binary
    # releases must name the project rather than infer it from argv ordering.
    [[ ${#binaries[@]} == 1 || -z "$asset_name" ]] || return 4
    [[ -f "$manifest" && ! -L "$manifest" && -d "$project" && ! -L "$project" &&
       "$binary" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ &&
       ( -z "$package" || "$package" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ) &&
       "$run" == /* && "$run" != *[[:space:][:cntrl:]]* && "$run" != *[\;\\:]* &&
       "$seconds" =~ ^[0-9]{1,5}$ ]] || return 4
    seconds=$((10#$seconds))
    ((seconds > 0 && seconds <= 86400)) || return 4
    _xwt_require || return $?
    local tool plan view entry name path key rustc target manifest_hash lock_hash child=0 exit_trap
    plan=$(_xwt_manifest "$manifest") || return $?
    target=$(jq -r '.target' <<< "$plan") || return 4
    if [[ -n "$release_repo$release_tag$source_sha$release_tool$asset_name$sibling_crates" ]]; then
        [[ -n "$release_repo" && -n "$release_tag" && "$source_sha" =~ ^[0-9a-f]{40}$ ]] || return 4
        release=true
        [[ ${#binaries[@]} == 1 || -n "$release_tool" ]] || return 4
        [[ -n "$release_tool" ]] || release_tool=$binary
        [[ "$release_tool" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ && "$release_tool" != *..* ]] || return 4
        [[ -n "$asset_name" ]] || asset_name="$binary-$target.$suffix"
        [[ "$asset_name" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ && "$asset_name" == *."$suffix" && "$asset_name" != *..* ]] || return 4
        # shellcheck source=src/xwin_source.sh
        source "$_XWIN_BUILD_DIR/xwin_source.sh" || return 3
        python3 -c 'import sys; sys.exit(sys.version_info < (3, 9))' || return 3
        [[ -z "$sibling_crates" || ( -f "$sibling_crates" && ! -L "$sibling_crates" ) ]] || return 4
    else
        asset_name="$binary.$suffix"
    fi
    binaries_json=$(jq -cn --args '$ARGS.positional' -- "${binaries[@]}") || return 1
    local source_hash='' metadata_hash='' selection_hash='' controls='' uuid='' started cargo_seed_controls
    started=$(date +%s) || return 1
    for tool in python3 setsid timeout readlink env; do command -v "$tool" >/dev/null || return 3; done
    project=$(cd "$project" && pwd -P) || return 4
    [[ "$project" != *[[:cntrl:]]* && "$project" != *\\* ]] || return 4
    if [[ "$release" == false ]]; then _xwb_source_location "$project" "$target" || return $?; fi
    jq -e '.tools|has("llvm-ar")' <<< "$plan" >/dev/null || {
        _xwt_log 'Build execution additionally requires a pinned llvm-ar'; return 4;
    }
    _xwt_check_tools "$plan" || return $?
    # mkdir is the ownership boundary: no prior artifacts or receipts reused.
    [[ ! -e "$run" && ! -L "$run" ]] || return 2
    mkdir -- "$run" || return 2
    run=$(cd "$run" && pwd -P) || return 4
    [[ "$run" != *[[:space:][:cntrl:]]* && "$run" != *[\;\\:]* ]] || return 4
    mkdir "$run/bin" "$run/home" "$run/tmp" "$run/xwin" "$run/artifacts" || return 1
    printf '%s\n' "$feature_selection" > "$run/feature-selection.json" || return 1
    feature_hash=$(_xwt_hash "$run/feature-selection.json") || return $?
    _xwb_finish() {
        local rc=$? directory="$1"
        if ((rc != 0)); then
            jq -cn --argjson rc "$rc" '{kind:"dsr-xwin-build",status:"failed",exit_code:$rc}' > "$directory/failure.json"
        fi
    }
    _xwb_interrupt() {
        trap '' HUP INT TERM
        if ((child > 0)); then kill -TERM "$child" 2>/dev/null || true; wait "$child" 2>/dev/null || true; fi
        exit 5
    }
    # Freeze the path for source callers whose worker locals have unwound
    # before the containing subshell runs its EXIT trap.
    printf -v exit_trap '_xwb_finish %q' "$run"
    # shellcheck disable=SC2064 # expand now: that freeze is the point
    trap "$exit_trap" EXIT
    trap _xwb_interrupt HUP INT TERM
    if [[ "$release" == true ]]; then
        if [[ -n "$sibling_crates" ]]; then
            # Freeze operator-selected pins before reading any sibling. Only
            # this copy is consumed, and its identity is retained across all
            # compiler/metadata/version commands along with the source receipt.
            cp -- "$sibling_crates" "$run/sibling-crates.json" || return 1
            sibling_hash=$(_xwt_hash "$run/sibling-crates.json") || return $?
            xwin_source_snapshot_set "$project" "$source_sha" "$release_tag" "$release_repo" \
                "$run/source" "$run/release-source.json" "$run/sibling-crates.json" || return $?
            project="$run/source/project"
            source_set_receipt="$run/release-source.json"
        else
            xwin_source_snapshot "$project" "$source_sha" "$release_tag" "$release_repo" \
                "$run/source" "$run/release-source.json" || return $?
            project="$run/source"
        fi
        source_hash=$(_xwt_hash "$run/release-source.json") || return $?
        _xwb_source_location "$project" "$target" || return $?
        uuid=$(python3 -c 'import uuid; print(uuid.uuid4())') || return 1
    fi
    # Freeze the supplied manifest before both admission passes.
    printf '%s\n' "$plan" > "$run/manifest.json" || return 1
    xwin_toolchain_prepare "$run/manifest.json" "$cache" > "$run/toolchain.json" || return $?
    view=$(jq -r '.view' "$run/toolchain.json") || return 1
    key=$(jq -r '.manifest_sha256' "$run/toolchain.json") || return 1
    cache=${view%/*}
    ln -s -- "$view/sysroot" "$run/xwin/windows-msvc-sysroot" || return 1
    entry=$(jq -r '.tools|to_entries[]|[.key,.value.path]|@tsv' <<< "$plan") || return 1
    while IFS=$'\t' read -r name path; do
        ln -s -- "$path" "$run/bin/$name" || return 1
    done <<< "$entry"
    for name in llvm-lib llvm-dlltool clang++; do
        [[ ! -L "$run/bin/$name" ]] || continue
        tool=llvm-ar; [[ "$name" != clang++ ]] || tool=clang
        path=$(jq -r --arg tool "$tool" '.tools[$tool].path' <<< "$plan") || return 1
        ln -s -- "$path" "$run/bin/$name" || return 1
    done
    if [[ -n "$cargo_cache" ]]; then
        [[ -d "$cargo_cache" && ! -L "$cargo_cache" ]] || return 4
        cargo_cache=$(cd "$cargo_cache" && pwd -P) || return 4
    fi
    # A private CARGO_HOME with links into an ambient cache is not private:
    # host cache pruning can remove a dependency in the middle of a build.
    # Copy independent inodes before any Cargo command, including metadata.
    # Every build requires Cargo.lock and invokes Cargo with --locked. Select
    # only its downloads, including in ordinary mode, so unrelated ambient
    # sources cannot block preparation or become private build inputs. Release
    # mode uses the staged committed lockfile and additionally authenticates
    # Cargo's reconstructed sources at the existing pre/post-build gates.
    local -a cargo_seed_args=("$cargo_cache" "$run/cargo-home" "$project/Cargo.lock")
    _xwt_log "Preparing private Cargo cache; evidence: $run/cargo-cache-seed.json"
    _xwb_run "$project" "$run/cargo-cache-seed.log" "$seconds" --stdout "$run/cargo-cache-seed.json" \
        bash "$_XWIN_BUILD_DIR/cargo_cache.sh" snapshot "${cargo_seed_args[@]}" || return $?
    cargo_seed_controls=$(sha256sum -- "$run/cargo-cache-seed.json" \
        "$run/cargo-home/.dsr-cache-seed.json") || return 1
    rustc=$(jq -r '.tools.rustc.path' <<< "$plan") || return 1
    # Match the prepared view's -I header class. A global -isystem path loses
    # to cargo-xwin's target-specific MSVC intrinsic -I directories in cc-rs.
    local -a environment=("HOME=$run/home" "PATH=$run/bin:/usr/bin:/bin" "TMPDIR=$run/tmp" "LC_ALL=C" "TZ=UTC"
        "CARGO_HOME=$run/cargo-home" "CARGO_TARGET_DIR=$run/target" "CARGO_INCREMENTAL=0" "RUSTC=$rustc"
        "CARGO=$run/bin/cargo" "RUSTC_WRAPPER=" "RUSTC_WORKSPACE_WRAPPER="
        "XWIN_CACHE_DIR=$run/xwin" "XWIN_CROSS_COMPILER=clang"
        "XWIN_MSVC_SYSROOT_DOWNLOAD_URL=$(jq -r '.sysroot.url' <<< "$plan")"
        "CFLAGS=-nobuiltininc -I $view/include" "CXXFLAGS=-nobuiltininc -I $view/include" "LIB=$view/lib")
    if [[ "$release" == true ]]; then
        environment+=("SOURCE_DATE_EPOCH=$(jq -r '.source_date_epoch' "$run/release-source.json")")
    fi
    printf '%s\0' "${environment[@]}" > "$run/environment.nul" || return 1
    jq -cn --args '$ARGS.positional|map(capture("^(?<key>[^=]+)=(?<value>.*)$"))|from_entries' \
        -- "${environment[@]}" > "$run/environment.json" || return 1
    manifest_hash=$(_xwt_hash "$project/Cargo.toml") || return $?
    lock_hash=$(_xwt_hash "$project/Cargo.lock") || return $?
    _xwb_source_inputs "$project" > "$run/source-before.json" || return $?
    _xwb_versions "$plan" "$project" "$run/versions-before" "$run/environment.nul" > "$run/versions-before.json" || return $?
    if [[ "$release" == true ]]; then
        _xwb_metadata "$project" "$run" before "$binary" "$package" "${release_tag#v}" "$offline" "$seconds" "$source_set_receipt" "$binaries_json" "$feature_selection" "$target" "$target_kind" || return $?
        metadata_hash=$(_xwt_hash "$run/metadata-before.json") || return $?
        selection_hash=$(_xwt_hash "$run/selection-before.json") || return $?
        xwin_source_verify "$run/source" "$run/release-source.json" || return $?
        [[ -z "$sibling_hash" || "$(_xwt_hash "$run/sibling-crates.json")" == "$sibling_hash" ]] || return 7
    fi
    # Invoke the pinned plugin directly: a project's Cargo alias named xwin
    # must not substitute a different executable for the attested plugin.
    local -a command=("$run/bin/cargo-xwin" xwin build "${profile_args[@]}" --locked --target "$target"
        --manifest-path "$project/Cargo.toml" --target-dir "$run/target")
    if [[ "$target_kind" == cdylib ]]; then
        command+=(--lib)
    else
        for selected_binary in "${binaries[@]}"; do command+=(--bin "$selected_binary"); done
    fi
    if [[ "$release" == true ]]; then
        local selected_packages selected_package
        selected_packages=$(jq -r '[.binaries[].package]|unique[]' "$run/selection-before.json") || return 7
        while IFS= read -r selected_package; do command+=(--package "$selected_package"); done <<< "$selected_packages"
    else
        [[ -z "$package" ]] || command+=(--package "$package")
    fi
    [[ "$offline" == false ]] || command+=(--offline)
    command+=("${feature_args[@]}")
    [[ "$release" == false ]] || command+=(--message-format=json)
    jq -cn --args '$ARGS.positional' -- "${command[@]}" > "$run/command.json" || return 1
    _xwb_check_sdk_selection "$plan" "$run" "$view" "$run/sdk-before-build.json" || return $?
    controls=$(sha256sum -- "$run/environment.nul" "$run/environment.json" "$run/command.json" \
        "$run/source-before.json" "$run/versions-before.json" "$run/manifest.json" "$run/feature-selection.json" \
        "$run/sdk-before-build.json") || return 1
    [[ "$feature_hash" == "$(_xwt_hash "$run/feature-selection.json")" ]] || return 7
    _xwt_log "Building ${binaries[*]} for $target; log: $run/build.log"
    local rc=0
    local -a capture=()
    [[ "$release" == false ]] || capture=(--stdout "$run/build.messages.jsonl")
    _xwb_run "$project" "$run/build.log" "$seconds" "${capture[@]}" env -i "${environment[@]}" "${command[@]}" &
    child=$!
    wait "$child" || rc=$?
    child=0
    ((rc == 0)) || { _xwt_log "Build exited $rc; retained $run/build.log"; return "$rc"; }
    [[ "$controls" == "$(sha256sum -- "$run/environment.nul" "$run/environment.json" "$run/command.json" \
        "$run/source-before.json" "$run/versions-before.json" "$run/manifest.json" "$run/feature-selection.json" \
        "$run/sdk-before-build.json")" ]] || return 7
    _xwb_check_sdk_selection "$plan" "$run" "$view" "$run/sdk-after-build.json" || return $?
    cmp -s "$run/sdk-before-build.json" "$run/sdk-after-build.json" || return 7
    if [[ "$release" == true ]]; then
        [[ "$source_hash" == "$(_xwt_hash "$run/release-source.json")" &&
           "$metadata_hash" == "$(_xwt_hash "$run/metadata-before.json")" &&
           "$selection_hash" == "$(_xwt_hash "$run/selection-before.json")" ]] || return 7
        [[ -z "$sibling_hash" || "$(_xwt_hash "$run/sibling-crates.json")" == "$sibling_hash" ]] || return 7
        _xwb_metadata "$project" "$run" after "$binary" "$package" "${release_tag#v}" "$offline" "$seconds" "$source_set_receipt" "$binaries_json" "$feature_selection" "$target" "$target_kind" || return $?
        cmp -s "$run/metadata-before.json" "$run/metadata-after.json" || { _xwt_log 'Cargo dependency graph changed'; return 7; }
        cmp -s "$run/selection-before.json" "$run/selection-after.json" || return 7
        xwin_source_verify "$run/source" "$run/release-source.json" || return $?
        _xwb_artifact_messages "$run/build.messages.jsonl" "$run/selection-after.json" \
            "$project" "$run/target/$target/$profile_dir" || return $?
    fi
    _xwb_versions "$plan" "$project" "$run/versions-after" "$run/environment.nul" > "$run/versions-after.json" || return $?
    cmp -s "$run/versions-before.json" "$run/versions-after.json" || return 7
    _xwb_source_inputs "$project" > "$run/source-after.json" || return $?
    cmp -s "$run/source-before.json" "$run/source-after.json" || return 7
    [[ "$manifest_hash" == "$(_xwt_hash "$project/Cargo.toml")" && "$lock_hash" == "$(_xwt_hash "$project/Cargo.lock")" ]] || return 7
    [[ "$feature_hash" == "$(_xwt_hash "$run/feature-selection.json")" ]] || return 7
    [[ "$(_xwt_hash "$run/manifest.json")" == "$key" ]] || return 7
    xwin_toolchain_prepare "$run/manifest.json" "$cache" verify > "$run/toolchain-after.json" || return $?
    [[ "$cargo_seed_controls" == "$(sha256sum -- "$run/cargo-cache-seed.json" \
        "$run/cargo-home/.dsr-cache-seed.json")" ]] || return 7
    # Cargo may legitimately download or unpack dependencies in this private
    # home. Retain both observations rather than claiming its final inventory
    # equals the seed, or silently dropping newly resolved dependency bytes.
    _xwb_run "$project" "$run/cargo-cache-final.log" "$seconds" --stdout "$run/cargo-cache.json" \
        bash "$_XWIN_BUILD_DIR/cargo_cache.sh" inventory "$run/cargo-home" "$run/cargo-cache-final.json" || return $?
    : > "$run/artifacts.jsonl" || return 1
    for selected_binary in "${binaries[@]}"; do
        _pkg_path_has_no_links "$run/target" "$target/$profile_dir/$selected_binary.$suffix" || return 7
        path="$run/target/$target/$profile_dir/$selected_binary.$suffix"
        [[ -f "$path" && ! -L "$path" ]] || return 7
        if [[ ${#binaries[@]} -gt 1 ]]; then
            asset_name="$selected_binary.exe"
            [[ "$release" == false ]] || asset_name="$selected_binary-$target.exe"
        fi
        cp -- "$path" "$run/artifacts/$asset_name" || return 1
        if [[ "$target_kind" == cdylib ]]; then chmod 644 "$run/artifacts/$asset_name" || return 1; fi
        xwin_validate_pe "$run/artifacts/$asset_name" "$target" "$target_kind" > "$run/artifact.json" || return $?
        jq -c --arg name "$asset_name" --arg bin "$selected_binary" --arg kind "$target_kind" --arg path "$run/artifacts/$asset_name" \
            '.+{name:$name,path:$path} + (if $kind=="cdylib" then {library:$bin,target_kind:$kind} else {binary:$bin} end)' \
            "$run/artifact.json" >> "$run/artifacts.jsonl" || return 1
    done
    [[ "$controls" == "$(sha256sum -- "$run/environment.nul" "$run/environment.json" "$run/command.json" \
        "$run/source-before.json" "$run/versions-before.json" "$run/manifest.json" "$run/feature-selection.json" \
        "$run/sdk-before-build.json")" ]] || return 7
    _xwb_check_sdk_selection "$plan" "$run" "$view" "$run/sdk-before-admission.json" || return $?
    cmp -s "$run/sdk-before-build.json" "$run/sdk-before-admission.json" || return 7
    jq -cn --arg run "$run" --arg project "$project" --arg key "$key" --arg target "$target" \
        --arg manifest "$manifest_hash" --arg lock "$lock_hash" --slurpfile artifacts "$run/artifacts.jsonl" \
        --slurpfile environment "$run/environment.json" --slurpfile command "$run/command.json" \
        --slurpfile source "$run/source-after.json" --argjson feature_selection "$feature_selection" \
        --slurpfile cache_seed "$run/cargo-cache-seed.json" --slurpfile cache_final "$run/cargo-cache.json" \
        --slurpfile versions "$run/versions-after.json" --slurpfile toolchain "$run/toolchain-after.json" \
        --slurpfile selected_sdk "$run/sdk-before-admission.json" \
        '{schema_version:1,kind:"dsr-xwin-build",status:"verified",exit_code:0,
          project:$project,target:$target,cargo_manifest_sha256:$manifest,cargo_lock_sha256:$lock,
          manifest_sha256:$key,source_inputs:$source[0],artifacts:$artifacts,
          cargo_cache:{mode:"private-copy",seed:$cache_seed[0],final:$cache_final[0]},
          build_influence_env:$environment[0],command:$command[0],feature_selection:$feature_selection,tool_versions:$versions[0],
          toolchain:$toolchain[0].evidence,selected_sdk:$selected_sdk[0],build_log:($run+"/build.log")} |
          if ($artifacts|length)==1 then .artifact=$artifacts[0] else . end' > "$run/.result.json" || return 1
    if [[ "$release" == true ]]; then
        [[ -z "$sibling_hash" || "$(_xwt_hash "$run/sibling-crates.json")" == "$sibling_hash" ]] || return 7
        _xwb_export_release "$run" "$release_repo" "$release_tag" "$release_tool" "$source_hash" "$uuid" "$started"
        return $?
    fi
    mv -- "$run/.result.json" "$run/result.json" || return 1
    cat "$run/result.json"
}
