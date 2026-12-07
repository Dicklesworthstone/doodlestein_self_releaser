#!/usr/bin/env bash
# Verified release finalization: local inventory -> remote evidence -> promotion.
# Optional manifest-bound payload upload precedes the existing SBOM APIs.
# A verified SBOM inventory is byte-integrity evidence, not a signed build claim.

_RELEASE_FINALIZE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
if ! declare -F dsr_lock_fd >/dev/null || ! declare -F _gh_operation_interrupted >/dev/null; then
    # shellcheck source=src/guardrails.sh
    source "$_RELEASE_FINALIZE_DIR/guardrails.sh" || { return 3 2>/dev/null || exit 3; }
fi

_rf_log() { printf '[release-finalize] %s\n' "$*" >&2; }

# Password readers may open /dev/tty even when stdin is a pipe. Transfer only
# a terminal the caller already owns, and never reclaim it from another job.
# Python is needed only on this interactive path; no terminal modes or password
# bytes pass through this helper. Run it with shell monitor mode disabled.
_rf_terminal() {
    python3 -I -S - "$@" <<'PY'
import errno
import os
import signal
import sys

action, group, previous = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
terminal = None
try:
    signal.signal(signal.SIGTTOU, signal.SIG_IGN)
    terminal = os.open('/dev/tty', os.O_RDWR | os.O_NOCTTY)
    foreground = os.tcgetpgrp(terminal)
    if action == 'current':
        print(foreground if foreground == os.getpgrp() else 0)
    elif action == 'take':
        if foreground != previous:
            raise RuntimeError('controlling terminal ownership changed before finalization')
        os.tcsetpgrp(terminal, group)
    elif action == 'restore':
        if foreground == group:
            os.tcsetpgrp(terminal, previous)
    else:
        raise RuntimeError('invalid terminal ownership operation')
except OSError as error:
    if error.errno in (errno.ENXIO, errno.ENODEV, errno.ENOTTY, errno.ENOENT) and action != 'take':
        if action == 'current':
            print(0)
    else:
        print('[release-finalize] Could not maintain controlling terminal ownership: '+str(error), file=sys.stderr)
        sys.exit(1)
except (ValueError, RuntimeError) as error:
    print('[release-finalize] '+str(error), file=sys.stderr)
    sys.exit(1)
finally:
    if terminal is not None:
        os.close(terminal)
PY
}

# A nested timeout/transport owns another process group. Its inherited lock
# keeps this invocation alive even if an intermediate shell dies before that
# group finishes draining. The waiter uses a distinct open description, never
# upgrades the inherited lock or reopens a pathname after running tool code.
_rf_wait_lease() {
    if command -v flock >/dev/null 2>&1; then
        flock -x "$1"
    else
        python3 -I -S - "$1" <<'PY'
import fcntl
import sys
fcntl.flock(int(sys.argv[1]), fcntl.LOCK_EX)
PY
    fi
}

# A live group leader owns termination, just like the command supervisor in
# guardrails.sh. The private input pipe is a lifetime lease: EOF also cancels
# work when its waiting shell disappears. Never signal a saved PID after its
# leader has exited, and never let a publication command inherit this pipe.
_rf_owned_group() {
    local _rf_group_input="$1" _rf_group_output="$2" _rf_group_grace="$3" _rf_group_terminal="$4" _rf_group_wait="$5"
    shift 5
    local _rf_group_pid="$BASHPID" _rf_group_child='' _rf_group_done=false
    local _rf_group_cancelled=false _rf_group_message='' _rf_group_running=''
    local _rf_group_status=0 _rf_group_read=0 _rf_group_started
    set +m
    eval "exec ${_rf_group_wait}>&-"
    trap - EXIT
    # A reclaimed terminal must not stop the anchor along with a background
    # password reader; it still needs to notice lease EOF and drain its group.
    trap '_rf_group_cancelled=true' HUP INT TERM PIPE TTIN TTOU TSTP
    if ! IFS= read -r _rf_group_message || [[ "$_rf_group_message" != start ]] || $_rf_group_cancelled; then
        if ((_rf_group_terminal > 0)); then
            _rf_terminal restore "$_rf_group_pid" "$_rf_group_terminal" || true
        fi
        return 5
    fi
    (
        eval "exec ${_rf_group_input}<&- ${_rf_group_output}>&-"
        # Bash defers this trap while a foreground child supervisor drains.
        # The lifetime lease below also covers descendants behind subshells
        # whose own signal disposition lets them exit before that drain.
        trap 'exit 5' HUP INT TERM
        "$@"
    ) <&"$_rf_group_input" >&"$_rf_group_output" &
    _rf_group_child=$!
    eval "exec ${_rf_group_input}<&- ${_rf_group_output}>&-"
    while ! $_rf_group_cancelled; do
        if ! $_rf_group_done; then
            _rf_group_running=$(jobs -pr; jobs -ps)
            case $'\n'"$_rf_group_running"$'\n' in
                *$'\n'"$_rf_group_child"$'\n'*) ;;
                *)
                    wait "$_rf_group_child" || _rf_group_status=$?
                    _rf_group_done=true
                    printf 'exit:%s\n' "$_rf_group_status" || break
                    ;;
            esac
        fi
        _rf_group_read=0
        IFS= read -r -t 0.1 _rf_group_message || _rf_group_read=$?
        (( _rf_group_read != 0 && _rf_group_read != 1 && _rf_group_read > 128 )) || break
    done
    # With terminal custody, Ctrl-C/Ctrl-Z reach this group, not its waiter.
    # Cancel rather than leave an invisible stopped job holding release locks.
    if $_rf_group_cancelled && ! $_rf_group_done; then printf 'stopped\n' || true; fi
    trap '' HUP INT TERM PIPE TTIN TTOU TSTP
    kill -TERM -- "-$_rf_group_pid" 2>/dev/null || true
    _rf_group_started=$SECONDS
    while ! $_rf_group_done && ((SECONDS - _rf_group_started < _rf_group_grace)); do
        # A stopped child still owns resources. Do not enter a blocking wait
        # for it: keep the grace bound and reach the final group KILL.
        _rf_group_running=$(jobs -pr; jobs -ps)
        case $'\n'"$_rf_group_running"$'\n' in
            *$'\n'"$_rf_group_child"$'\n'*) command sleep 0.1 ;;
            *) wait "$_rf_group_child" 2>/dev/null || true; _rf_group_done=true ;;
        esac
    done
    if ((_rf_group_terminal > 0)); then
        _rf_terminal restore "$_rf_group_pid" "$_rf_group_terminal" || true
    fi
    # The anchor still owns this group, including TERM-resistant descendants.
    # A lock inherited by the anchor remains held through this final signal.
    kill -KILL -- "-$_rf_group_pid" 2>/dev/null || true
    return 1
}

# Run in the calling shell so a PID-directed interrupt reaches the waiter.
# Preserve the sourced API's traps, job-control setting and input streams.
# Every local is prefixed: the locked phase intentionally inherits the engine's
# dynamically scoped release selection and must not have it shadowed here.
_rf_run_owned() {
    [[ $# -ge 2 && "$1" =~ ^[1-9][0-9]*$ ]] || return 4
    local _rf_owner_grace="$1"
    shift
    local _rf_owner_input='' _rf_owner_output='' _rf_owner_fd
    local _rf_owner_pid='' _rf_owner_result='' _rf_owner_control=''
    local _rf_owner_cancelled=false _rf_owner_monitor=false _rf_owner_valid=false
    local _rf_owner_traps _rf_owner_message='' _rf_owner_fragment='' _rf_owner_status=1 _rf_owner_guard=0 _rf_owner_read=0
    local _rf_owner_terminal=0 _rf_owner_setup=0
    local _rf_owner_lease='' _rf_owner_inherited='' _rf_owner_wait='' _rf_owner_open=''
    local -a _RF_OWNED_GROUP=()
    local _RF_OWNED_GROUP_PID=''
    _rf_owner_traps=$(trap -p HUP INT TERM PIPE)
    trap '_rf_owner_cancelled=true' HUP INT TERM PIPE
    # A signal during descriptor/dependency setup belongs to the surrounding
    # result wrapper. Carry it across the trap handoff before authorizing work.
    [[ "${_rf_result_cancelled:-false}" != true ]] || _rf_owner_cancelled=true
    [[ $- != *m* ]] || _rf_owner_monitor=true
    # Otherwise Bash's own foreground-command bookkeeping would undo a tty
    # transfer when the Python helper exits. Restore the caller's mode last.
    set +m
    if ! type -P sleep >/dev/null || ! dsr_lock_available; then
        _rf_owner_setup=3
    else
        _rf_owner_lease=$(mktemp -d "${_rf_control_tmpdir:-${TMPDIR:-/tmp}}/dsr-finalize-lease.XXXXXXXX") || _rf_owner_setup=1
    fi
    if ((_rf_owner_setup == 0)); then
        for ((_rf_owner_fd=10; _rf_owner_fd<63; _rf_owner_fd++)); do
            if { : <&"$_rf_owner_fd"; } 2>/dev/null; then continue; fi
            if [[ -z "$_rf_owner_input" ]]; then
                # Both forms duplicate fd 0. Bash 5.2 can crash on eval's <&0
                # inside a function reading its script from standard input.
                eval "exec ${_rf_owner_fd}>&0" || { _rf_owner_setup=1; break; }
                _rf_owner_input=$_rf_owner_fd
            elif [[ -z "$_rf_owner_output" ]]; then
                eval "exec ${_rf_owner_fd}>&1" || { _rf_owner_setup=1; break; }
                _rf_owner_output=$_rf_owner_fd
            elif [[ -z "$_rf_owner_inherited" ]]; then
                printf -v _rf_owner_open 'exec %s<>%q' "$_rf_owner_fd" "$_rf_owner_lease/lock"
                eval "$_rf_owner_open" || { _rf_owner_setup=1; break; }
                _rf_owner_inherited=$_rf_owner_fd
            else
                printf -v _rf_owner_open 'exec %s<>%q' "$_rf_owner_fd" "$_rf_owner_lease/lock"
                eval "$_rf_owner_open" || { _rf_owner_setup=1; break; }
                _rf_owner_wait=$_rf_owner_fd
                break
            fi
        done
        [[ -n "$_rf_owner_input" && -n "$_rf_owner_output" && -n "$_rf_owner_inherited" && -n "$_rf_owner_wait" ]] || _rf_owner_setup=1
        if ((_rf_owner_setup == 0)); then
            [[ "/dev/fd/$_rf_owner_inherited" -ef "/dev/fd/$_rf_owner_wait" ]] || _rf_owner_setup=1
            dsr_lock_fd "$_rf_owner_inherited" 0 || _rf_owner_setup=1
        fi
    fi
    if ((_rf_owner_setup == 0)) && ! $_rf_owner_cancelled && { : </dev/tty; } 2>/dev/null; then
        if ! command -v python3 >/dev/null; then
            _rf_log 'Interactive finalization requires Python 3 for controlling terminal ownership'
            _rf_owner_setup=3
        else
            _rf_owner_terminal=$(_rf_terminal current 0 0) || _rf_owner_setup=$?
            [[ "$_rf_owner_terminal" =~ ^[0-9]+$ ]] || { _rf_owner_terminal=0; _rf_owner_setup=1; }
        fi
    fi
    if ((_rf_owner_setup == 0)) && ! $_rf_owner_cancelled; then
        set -m
        coproc _RF_OWNED_GROUP {
            _rf_owned_group "$_rf_owner_input" "$_rf_owner_output" "$_rf_owner_grace" "$_rf_owner_terminal" "$_rf_owner_wait" "$@"
        }
        _rf_owner_pid="${_RF_OWNED_GROUP_PID:-}"
        _rf_owner_result="${_RF_OWNED_GROUP[0]:-}"
        _rf_owner_control="${_RF_OWNED_GROUP[1]:-}"
        set +m
    fi
    [[ -z "$_rf_owner_input" ]] || eval "exec ${_rf_owner_input}<&-"
    [[ -z "$_rf_owner_output" ]] || eval "exec ${_rf_owner_output}>&-"
    if ((_rf_owner_setup == 0)) && ! $_rf_owner_cancelled &&
       [[ "$_rf_owner_control" =~ ^[0-9]+$ && "$_rf_owner_result" =~ ^[0-9]+$ && "$_rf_owner_pid" =~ ^[1-9][0-9]*$ ]]; then
        if ((_rf_owner_terminal > 0)); then
            _rf_terminal take "$_rf_owner_pid" "$_rf_owner_terminal" || _rf_owner_setup=$?
        fi
    fi
    if ((_rf_owner_setup == 0)) && ! $_rf_owner_cancelled &&
       [[ "$_rf_owner_control" =~ ^[0-9]+$ && "$_rf_owner_result" =~ ^[0-9]+$ ]] && printf 'start\n' >&"$_rf_owner_control"; then
        # Bash may resume a blocked read after running a signal trap. A short
        # read deadline makes the cancellation flag authoritative immediately.
        while ! $_rf_owner_cancelled; do
            _rf_owner_read=0
            _rf_owner_fragment=''
            IFS= read -r -t 0.1 -u "$_rf_owner_result" _rf_owner_fragment || _rf_owner_read=$?
            # A timed read can consume part of a line before its alarm fires.
            # Retain those bytes so an ordinary child exit never becomes the
            # anchor's cleanup status merely because the receipt was split.
            _rf_owner_message+="$_rf_owner_fragment"
            ((${#_rf_owner_message} <= 8)) || break
            if ((_rf_owner_read == 0)); then
                if [[ "$_rf_owner_message" == stopped ]]; then
                    _rf_owner_cancelled=true
                elif [[ "$_rf_owner_message" =~ ^exit:([0-9]{1,3})$ ]] &&
                   ((10#${BASH_REMATCH[1]} <= 255)); then
                    _rf_owner_status=$((10#${BASH_REMATCH[1]}))
                    _rf_owner_valid=true
                fi
                break
            fi
            ((_rf_owner_read > 128)) || break
        done
    fi
    # Closing the lease asks the live leader to drain its own group. Retain
    # our inherited locks until it finishes; repeated signals cannot skip wait.
    trap '' HUP INT TERM PIPE
    if [[ "$_rf_owner_control" =~ ^[0-9]+$ ]]; then
        eval "exec ${_rf_owner_control}>&-"
    fi
    if [[ "$_rf_owner_pid" =~ ^[1-9][0-9]*$ ]]; then
        wait "$_rf_owner_pid" 2>/dev/null || _rf_owner_guard=$?
    fi
    if [[ "$_rf_owner_result" =~ ^[0-9]+$ ]]; then
        eval "exec ${_rf_owner_result}<&-"
    fi
    if [[ -n "$_rf_owner_inherited" ]]; then
        eval "exec ${_rf_owner_inherited}>&-"
    fi
    if [[ -n "$_rf_owner_wait" ]]; then
        # Closing our old description leaves only owned descendants holding
        # its lock. This blocks until nested anchors have stopped their groups,
        # including when their local drain outlasts our primary group's grace.
        _rf_wait_lease "$_rf_owner_wait" || _rf_owner_setup=1
        eval "exec ${_rf_owner_wait}>&-"
    fi
    if [[ -n "$_rf_owner_lease" ]]; then
        rm -f -- "$_rf_owner_lease/lock"
        rmdir -- "$_rf_owner_lease" || _rf_owner_setup=1
    fi
    # The anchor also restores custody if this shell is killed. This backup
    # covers interruption between the transfer and the start-token handshake.
    if ((_rf_owner_terminal > 0)) && [[ "$_rf_owner_pid" =~ ^[1-9][0-9]*$ ]]; then
        _rf_terminal restore "$_rf_owner_pid" "$_rf_owner_terminal" || _rf_owner_setup=1
    fi
    if $_rf_owner_cancelled; then
        _rf_owner_status=5
    elif ((_rf_owner_setup != 0)); then
        _rf_owner_status=$_rf_owner_setup
    elif ! $_rf_owner_valid; then
        _rf_owner_status=$_rf_owner_guard
        ((_rf_owner_status != 0)) || _rf_owner_status=1
    elif [[ -n "${_rf_result_child_finished+x}" ]]; then
        # Only an ordinary child exit authorizes inspecting its recovery
        # receipt. A signal to the waiter or its foreground group cannot.
        _rf_result_child_finished=true
    fi
    $_rf_owner_monitor && set -m
    trap - HUP INT TERM PIPE
    eval "$_rf_owner_traps"
    return "$_rf_owner_status"
}

_rf_require() {
    if ! declare -F sbom_publish_artifacts >/dev/null || ! declare -F sbom_verify_release >/dev/null; then
        # shellcheck source=src/sbom_release.sh
        source "$_RELEASE_FINALIZE_DIR/sbom_release.sh" || return 3
    fi
    _sbr_require || return $?
}

_rf_payload_require() {
    if ! declare -F release_upload_payloads >/dev/null; then
        # shellcheck source=src/release_payloads.sh
        source "$_RELEASE_FINALIZE_DIR/release_payloads.sh" || return 3
    fi
    _rup_require
}

_rf_prepare_require() {
    if ! declare -F release_prepare >/dev/null; then
        # shellcheck source=src/release_prepare.sh
        source "$_RELEASE_FINALIZE_DIR/release_prepare.sh" || return 3
    fi
}

_rf_integrity_require() {
    if ! declare -F release_publish_integrity >/dev/null; then
        # shellcheck source=src/release_integrity.sh
        source "$_RELEASE_FINALIZE_DIR/release_integrity.sh" || return 3
    fi
    _ri_require
}

_rf_provenance_require() {
    if ! declare -F slsa_publish_release >/dev/null || ! declare -F slsa_verify_remote >/dev/null; then
        # shellcheck source=src/slsa_remote.sh
        source "$_RELEASE_FINALIZE_DIR/slsa_remote.sh" || return 3
    fi
    if ! declare -F _slsa_manifest_statement >/dev/null; then
        # shellcheck source=src/slsa.sh
        source "$_RELEASE_FINALIZE_DIR/slsa.sh" || return 3
    fi
}

# Pin the deterministic statement BEFORE signing or remote mutation. The full
# manifest is read from a file; private build environments never enter argv or
# the public statement. Builder identity is an explicit operator selection.
_rf_provenance_plan() {
    local manifest="$1" repo="$2" tag="$3" sha="$4" builder="$5" token="$6" pin="$7" statement hash
    [[ "$(_rf_hash "$manifest")" == "$pin" ]] || return 2
    statement=$(_slsa_manifest_statement "$manifest" "$repo" "$builder") || return $?
    hash=$(printf '%s\n' "$statement" | _rf_digest) || return $?
    jq -ceS --arg tag "$tag" --arg sha "$sha" --arg builder "$builder" --arg token "$token" \
        --arg pin "$pin" --arg hash "$hash" '
        if any(.artifacts[].name | ascii_downcase; .=="release.intoto.jsonl" or .=="release.intoto.jsonl.minisig")
        then error("payload name collides with a release provenance document")
        elif .version==$tag and .source.git_sha==$sha then
            {required:true,builder:$builder,public_key:$token,build_manifest_sha256:$pin,
             invocation_id:.run_id,targets:([.artifacts[].target|select(.!="additional")]|unique|sort),
             artifact_count:(.artifacts|length),statement:{name:"release.intoto.jsonl",sha256:$hash}}
        else error("provenance requires the selected source and canonical version tag") end' "$manifest" || return 4
    [[ "$(_rf_hash "$manifest")" == "$pin" ]] || return 2
}

# Prepared mode never generates or signs. Normal mode reuses an exact signed
# pair and never overwrites conflicting bytes or blesses an orphan signature.
_rf_provenance_prepare() {
    local root="$1" manifest="$2" repo="$3" public="$4" private="$5" output="$6" policy="$7" prepared="$8"
    local proof="$output/release.intoto.jsonl" builder token hash statement signature signature_hash
    builder=$(jq -r .builder <<< "$policy") || return 1
    token=$(jq -r .public_key <<< "$policy") || return 1
    hash=$(jq -r .statement.sha256 <<< "$policy") || return 1
    [[ "$(signing_public_key_token "$public")" == "$token" ]] || return 7
    if [[ "$prepared" == false ]]; then
        slsa_generate_manifest "$manifest" "$root" --repository "$repo" --builder "$builder" --output "$proof" >/dev/null || return $?
    fi
    [[ "$(_rf_hash "$proof")" == "$hash" ]] || return 7
    if [[ ! -e "$proof.minisig" && ! -L "$proof.minisig" ]]; then
        [[ "$prepared" == false ]] || { _rf_log 'Prepared provenance signature is missing'; return 7; }
        signing_sign_exact "$proof" "$proof.minisig" "${private:-${SIGNING_PRIVATE_KEY:-}}" "$token" \
            "dsr manifest-backed release provenance" "$hash" || return $?
    fi
    signature_hash=$(_rf_hash "$proof.minisig") || return $?
    slsa_verify_release "$proof" "$root" --manifest "$manifest" --repository "$repo" \
        --builder "$builder" --public-key "$public" >/dev/null || return $?
    [[ "$(_rf_hash "$proof")" == "$hash" &&
       "$(_rf_hash "$manifest")" == "$(jq -r .build_manifest_sha256 <<< "$policy")" &&
       "$(signing_public_key_token "$public")" == "$token" ]] || return 7
    statement=$(_ri_file_record "$proof" release.intoto.jsonl) || return $?
    signature=$(_ri_file_record "$proof.minisig" release.intoto.jsonl.minisig) || return $?
    [[ "$(jq -r .sha256 <<< "$statement")" == "$hash" &&
       "$(jq -r .sha256 <<< "$signature")" == "$signature_hash" ]] || return 7
    jq -cnS --argjson statement "$statement" --argjson signature "$signature" \
        '{statement:$statement,signature:$signature}'
}

# Normalize only invariant release evidence; draft mode and the complete asset
# fingerprint change at well-defined later stages and are checked separately.
_rf_provenance_key() {
    local receipt="$1" repo="$2" tag="$3" sha="$4" policy="$5" documents="$6" context
    context=$(_rf_context_key "$receipt" "$repo" "$tag" "$sha") || return 7
    jq -ecsS --argjson context "$context" --argjson p "$policy" --argjson d "$documents" '
        def id: type=="number" and .>0 and .<=9007199254740991 and .==floor;
        def hash: type=="string" and length==64 and test("^[0-9a-f]{64}$");
        if length==1 and (.[0]|. as $r|
            .schema_version==1 and .kind=="dsr-slsa-remote-verification" and .status=="verified" and
            .authenticated==true and .verification_policy=="trusted-minisign-slsa-v1-all-payload-bytes" and
            .builder==$p.builder and .targets==$p.targets and .build_manifest_sha256==$p.build_manifest_sha256 and
            .invocation_id==$p.invocation_id and .artifact_count==$p.artifact_count and
            (.asset_inventory_sha256|hash) and .statement.sha256==$p.statement.sha256 and
            .statement.asset_id!=.signature.asset_id and
            all(["statement","signature"][];. as $f|
                ($r[$f]|type=="object" and (.asset_id|id) and
                    .name==$d[$f].name and .sha256==$d[$f].sha256)))
        then .[0]|{context:$context,builder,targets,statement,signature,build_manifest_sha256,
            invocation_id,artifact_count,verification_policy,public_key:$p.public_key}
        else error("missing or mismatched provenance verification") end' <<< "$receipt" 2>/dev/null
}

_rf_provenance_records_gate() {
    local records rc
    records=$(jq -ceS '{payloads:[],proofs:[.statement,.signature]}' <<< "$2") || return 1
    if _ri_check_records "$1" "$1" "$records"; then return 0; else rc=$?; fi
    # These paths were already admitted and frozen. Their disappearance or
    # replacement is integrity drift, not a new invalid operator argument.
    if ((rc == 4)); then
        _rf_log 'Retained provenance proof is missing, linked or not a regular file'
        return 7
    fi
    return "$rc"
}

_rf_provenance_inputs_gate() {
    [[ -n "${_RF_PROVENANCE_POLICY:-}" ]] || return 0
    [[ "$(signing_public_key_token "$_RF_PROVENANCE_PUBLIC")" == \
       "$(jq -r .public_key <<< "$_RF_PROVENANCE_POLICY")" ]] || return 7
    [[ "$(_rf_hash "$_RF_INTEGRITY_BUILD")" == \
       "$(jq -r .build_manifest_sha256 <<< "$_RF_PROVENANCE_POLICY")" ]] || return 7
    _rf_provenance_records_gate "$_RF_PROVENANCE_OUTPUT" "$_RF_PROVENANCE_DOCUMENTS"
}

_rf_provenance_assets_gate() {
    [[ -n "${_RF_PROVENANCE_KEY:-}" ]] || return 0
    jq -es --argjson key "$_RF_PROVENANCE_KEY" --argjson docs "$_RF_PROVENANCE_DOCUMENTS" '
        length==1 and (.[0]|type=="array") and (.[0] as $inventory |
        all(["statement","signature"][];. as $f|
            [$inventory[]|select(.name==$key[$f].name)] as $a|
            ($a|length)==1 and $a[0].id==$key[$f].asset_id and $a[0].state=="uploaded" and
            $a[0].size==$docs[$f].size and
            ($a[0].digest==null or $a[0].digest=="" or $a[0].digest==("sha256:"+$key[$f].sha256))))' \
        <<< "$1" >/dev/null || { _rf_log 'Provenance asset identity changed'; return 7; }
}

# Used after metadata publication and again after promotion. Pin both the
# authenticated proof identities and the same complete inventory as the SBOM
# gate, rather than accepting an unrelated authenticated:true response.
_rf_provenance_verify() {
    local repo="$1" tag="$2" sha="$3" policy="$4" documents="$5" expected="$6" draft="$7" evidence="$8" receipt
    shift 8
    _rf_provenance_inputs_gate || return $?
    receipt=$(slsa_verify_remote "$@") || return $?
    [[ "$(_rf_provenance_key "$receipt" "$repo" "$tag" "$sha" "$policy" "$documents")" == "$expected" &&
       "$(jq -r .release.draft <<< "$receipt")" == "$draft" &&
       "$(jq -r .asset_inventory_sha256 <<< "$receipt")" == "$(jq -r .asset_inventory_sha256 <<< "$evidence")" ]] || return 7
    _rf_provenance_inputs_gate || return $?
    printf '%s\n' "$receipt"
}

# Authenticate an already-prepared bundle before any remote read or persistent
# state. This mode never invokes preparation or needs a private build manifest.
_rf_prepared_integrity_plan() (
    local root="$1" proofs="$2" public="$3" repo="$4" tag="$5" sha="$6"
    local work cleanup token selection documents
    umask 077
    [[ -d "$proofs" && ! -L "$proofs" ]] || return 4
    token=$(signing_public_key_token "$public") || return $?
    work=$(mktemp -d "${TMPDIR:-/tmp}/dsr-finalize-integrity.XXXXXXXX") || return 1
    printf -v cleanup 'rm -rf -- %q' "$work"
    # shellcheck disable=SC2064
    trap "$cleanup" EXIT
    trap 'exit 5' HUP INT TERM
    _ri_verify_set "$root" "$proofs" "$repo" "$tag" "$sha" "$token" "$work" || return $?
    documents=$(_ri_documents "$proofs") || return $?
    selection=$(jq -cS '{tool,manifest_sha256:.build_manifest_sha256,tag,source_sha,
        artifacts:(.artifacts|map({name,sha256,size})|sort_by(.name))}' \
        "$proofs/release-integrity.json") || return 1
    _ri_local_unchanged "$root" "$proofs" "$selection" "$documents" "$work" || return $?
    _ri_verify_set "$root" "$proofs" "$repo" "$tag" "$sha" "$token" "$work" || return $?
    _ri_local_unchanged "$root" "$proofs" "$selection" "$documents" "$work" || return $?
    [[ "$(signing_public_key_token "$public")" == "$token" ]] || return 7
    jq -csS --arg token "$token" --slurpfile documents /dev/fd/3 '
        if length==1 and ($documents|length)==1 then
            {public_key:$token,selection:.[0],documents:$documents[0]}
        else error("expected one integrity selection and proof inventory") end
    ' 3<<< "$documents" <<< "$selection"
)

# Freeze the exact authenticated proof set at the finalizer/publisher boundary.
# A valid replacement bundle must not become the newly selected publication.
_rf_integrity_snapshot() {
    local proofs="$1" documents="$2" work="$3" snapshot rows row name
    snapshot=$(mktemp -d "$work/integrity-input.XXXXXXXX") || return 1
    rows=$(jq -c '.[]' <<< "$documents") || return 1
    while IFS= read -r row; do
        name=$(jq -r '.name' <<< "$row") || return 1
        _ri_check_record "$proofs/$name" "$row" || return $?
        cp -- "$proofs/$name" "$snapshot/$name" || return 1
        _ri_check_record "$snapshot/$name" "$row" || return $?
        chmod 400 "$snapshot/$name" || return 1
    done <<< "$rows"
    printf '%s\n' "$snapshot"
}

# Bind the verified signature receipt to the selected key, signed manifest and
# exact expected asset records. A bare authenticated:true is not a receipt.
_rf_integrity_key() {
    local receipt="$1" repo="$2" tag="$3" sha="$4" token="$5" hash="$6" selection="$7" documents="$8" context
    context=$(_rf_context_key "$receipt" "$repo" "$tag" "$sha") || return 7
    jq -ecsS --argjson context "$context" --arg token "$token" --arg hash "$hash" \
        --slurpfile selections /dev/fd/3 --slurpfile document_sets /dev/fd/4 '
        def one: if length==1 then .[0] else error("expected one integrity document") end;
        def id: type=="number" and .>0 and .<=9007199254740991 and .==floor;
        ($selections|one) as $selection|($document_sets|one) as $documents|
        ($selection.artifacts+$documents|sort_by(.name)) as $records |
        if length==1 and (.[0]|. as $r|
            .schema_version==1 and .kind=="dsr-release-integrity-verification" and
            .status=="verified" and .authenticated==true and .public_key==$token and
            .verification_policy=="minisign-all-payloads-and-checksums" and
            (.manifest|type=="object" and .name=="release-integrity.json" and .sha256==$hash and (.asset_id|id)) and
            (.assets|type=="array" and all(.[];type=="object" and (.id|id) and .state=="uploaded")) and
            ((.assets|map(.name)|sort)==($records|map(.name))) and
            ((.assets|map(.id)|unique|length)==(.assets|length)) and
            all($records[];. as $p|[$r.assets[]|select(.name==$p.name)] as $a|
                ($a|length)==1 and $a[0].size==$p.size and
                ($a[0].digest==null or $a[0].digest=="" or $a[0].digest==("sha256:"+$p.sha256))) and
            ([.assets[]|select(.name=="release-integrity.json")|.id]==[.manifest.asset_id]))
        then .[0]|{context:$context,authenticated,verification_policy,public_key,manifest,assets:(.assets|sort_by(.name))}
        else error("missing or mismatched signature verification evidence") end' \
        3<<< "$selection" 4<<< "$documents" <<< "$receipt" 2>/dev/null
}

# Signature verification authenticates frozen bytes. Rehash those bytes and keep
# the SBOM payload set identical at later gates; do not repeatedly sign or fetch
# the whole release before every downstream HTTP retry.
_rf_integrity_inputs_gate() {
    [[ -n "${_RF_INTEGRITY_SELECTION:-}" ]] || return 0
    local work="$1"
    if [[ -n "${_RF_INTEGRITY_BUILD:-}" ]]; then
        [[ "$(_rf_hash "$_RF_INTEGRITY_BUILD")" == "$(jq -r '.manifest_sha256' <<< "$_RF_INTEGRITY_SELECTION")" ]] || return 2
    fi
    if [[ -n "${_RF_PREPARED_PUBLIC_KEY:-}" ]]; then
        [[ "$(signing_public_key_token "$_RF_PREPARED_PUBLIC_KEY")" == "$_RF_PREPARED_TOKEN" ]] || return 7
    fi
    _ri_local_unchanged "$_RF_INTEGRITY_ROOT" "$_RF_INTEGRITY_OUTPUT" \
        "$_RF_INTEGRITY_SELECTION" "$_RF_INTEGRITY_DOCUMENTS" "$work" || return $?
    _rf_provenance_inputs_gate
}

_rf_integrity_local_gate() {
    [[ -n "${_RF_INTEGRITY_SELECTION:-}" ]] || return 0
    local manifest="$1" work="$2" actual expected
    _rf_integrity_inputs_gate "$work" || return $?
    actual=$(jq -cS '[.artifacts[].artifact|{name,sha256}]|sort_by(.name)' "$manifest") || return 7
    expected=$(jq -cS '[.artifacts[]|{name,sha256}]|sort_by(.name)' <<< "$_RF_INTEGRITY_SELECTION") || return 1
    [[ "$actual" == "$expected" ]] || { _rf_log 'SBOM inventory differs from the signed release'; return 7; }
}

_rf_integrity_assets_gate() {
    [[ -n "${_RF_INTEGRITY_ASSETS:-}" ]] || return 0
    jq -es --slurpfile pinned /dev/fd/3 '
        length==1 and (.[0]|type=="array") and
        ($pinned|length==1 and (.[0]|type=="array")) and
        (.[0] as $current | all($pinned[0][];. as $a|[$current[]|select(.name==$a.name)]==[$a]))
    ' 3<<< "$_RF_INTEGRITY_ASSETS" <<< "$1" >/dev/null || {
            _rf_log 'Signed release asset identity changed'; return 7;
        }
}

# These inputs are scoped by _rf_execute, not taken from caller environment.
# Keep the generated SBOM set tied to the original successful build throughout
# promotion and every guarded downstream POST, not just at upload time.
_rf_payload_gate() {
    [[ -n "${_RF_BUILD_PLAN:-}" ]] || return 0
    local manifest="$1" work="$2" actual expected
    _rup_check_files "$_RF_PAYLOAD_ROOT" "$_RF_BUILD_MANIFEST" "$_RF_BUILD_PLAN" "$work" || return $?
    actual=$(jq -cS '[.artifacts[].artifact|{name,sha256}]|sort_by(.name)' "$manifest") || return 7
    expected=$(jq -cS '[.artifacts[]|{name,sha256}]|sort_by(.name)' <<< "$_RF_BUILD_PLAN") || return 1
    [[ "$actual" == "$expected" ]] || { _rf_log 'SBOM inventory differs from the selected build'; return 7; }
}

_rf_digest() (
    set -o pipefail
    local hash
    if command -v sha256sum >/dev/null; then
        hash=$(sha256sum) || return 1
    elif command -v shasum >/dev/null; then
        hash=$(shasum -a 256) || return 1
    else
        _rf_log 'sha256sum or shasum is required'; return 3
    fi
    hash="${hash%% *}"
    [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || return 1
    printf '%s\n' "$hash"
)

_rf_hash() {
    [[ -f "$1" && ! -L "$1" ]] || return 4
    _rf_digest < "$1"
}

_rf_file_state() {
    [[ ! -L "$1" ]] || return 2
    if [[ -e "$1" ]]; then _rf_hash "$1"; else printf '%s\n' absent; fi
}

# Retain every release identity field except draft, the ONLY permitted mutation.
_rf_context_key() {
    jq -ecsS --arg repo "$2" --arg tag "$3" --arg sha "$4" '
        def id: type=="number" and .>0 and .<=9007199254740991 and .==floor;
        def text: type=="string" and length>0 and (test("[\\x00-\\x1f\\x7f]")|not);
        if length==1 and (.[0] |
            (.repository|type=="object" and (.id|id) and (.node_id|text) and .full_name==$repo) and
            (.release|type=="object" and (.id|id) and (.node_id|text) and .tag_name==$tag and
                (.draft|type=="boolean") and (.prerelease|type=="boolean") and (.target_commitish|text) and
                .upload_url==("https://uploads.github.com/repos/"+$repo+"/releases/"+(.id|tostring)+"/assets{?name,label}")) and
            .tag_commit==$sha)
        then .[0] | {repository,release:(.release|del(.draft)),tag_commit}
        else error("release identity or source pin mismatch") end
    ' <<< "$1" 2>/dev/null
}

_rf_evidence_key() {
    local key
    key=$(_rf_context_key "$1" "$2" "$3" "$4") || return 7
    jq -ecsS --argjson context "$key" --arg format "$5" --arg sha "$6" --arg name "$7" '
        def digest: type=="string" and test("^[0-9a-f]{64}$");
        if length==1 and (.[0] |
            .schema_version==1 and .kind=="dsr-sbom-remote-verification" and .status=="verified" and
            .format==$format and .verification_policy=="expected-manifest-sha256" and
            (.manifest|type=="object" and .name==$name and .sha256==$sha and
                (.asset_id|type=="number" and .>0 and .<=9007199254740991 and .==floor)) and
            (.artifact_count|type=="number" and .>0 and .==floor) and (.asset_inventory_sha256|digest))
        then .[0] | $context+{format,manifest,artifact_count,asset_inventory_sha256,verification_policy}
        else error("missing or mismatched verification evidence") end
    ' <<< "$1" 2>/dev/null
}

# Whole selections and verification receipts can exceed exec's argument limit.
# Callers choose a literal field; require one object and one value, keeping each
# JSON input independent even when either contains an array or null.
_rf_set_json() {
    jq -csS --arg field "$1" --slurpfile values /dev/fd/3 '
        if length==1 and (.[0]|type=="object") and ($values|length)==1 then
            .[0]|.[$field]=$values[0]
        else error("expected one finalization object and field document") end
    ' 3<<< "$2"
}

_rf_state_valid() {
    jq -es --slurpfile plans /dev/fd/3 '
        def digest: type=="string" and test("^[0-9a-f]{64}$");
        def record: type=="object" and (.name|type=="string" and length>0) and (.sha256|digest) and
            (.size|type=="number" and .>0 and .==floor);
        ($plans|if length==1 then .[0] else error("expected one finalization plan") end) as $plan|
        length==1 and (.[0] | . as $s | type=="object" and .schema_version==1 and
            .kind=="dsr-release-finalization" and .plan==$plan and
            (.manifest_sha256==null or (.manifest_sha256|digest)) and
            (.verification==null or (.verification|type=="object" and .status=="verified")) and
            (.promotion_attempts|type=="number" and .>=0 and .==floor) and
            (if has("promotion_make_latest") then (.promotion_make_latest|type=="boolean") and .promotion_attempts>0 else true end) and
            (.phase=="preparing" or .phase=="evidence_ready" or .phase=="promoting" or .phase=="published") and
            (if .phase=="preparing" then .verification==null
             else .manifest_sha256!=null and .verification!=null and
                  .verification.manifest.sha256==.manifest_sha256 end) and
            (if has("preparation_plan") then
                (.preparation_plan|type=="object" and .repo==$s.plan.context.repository.full_name and
                    (.request|type=="object" and .tag_name==$s.plan.context.release.tag_name and
                        .target_commitish==$s.plan.context.tag_commit and .draft==true and .make_latest=="false" and
                        .prerelease==$s.plan.context.release.prerelease and
                        (.name|type=="string" and length>0) and (.body|type=="string"))) and
                (.preparation|type=="object" and .kind=="dsr-release-preparation-result" and
                    .status=="prepared" and .exit_code==0 and .dry_run==false and .plan==$s.preparation_plan and
                    (.context|del(.release.draft))==$s.plan.context and
                    (.context.release.draft|type=="boolean"))
             else .preparation==null end) and
            (if has("integrity_policy") then
                (.integrity_policy|type=="object" and .required==true and
                    ((has("mode")|not) or .mode=="prepared") and
                    (.public_key|type=="string" and test("^[A-Za-z0-9+/]{40,}={0,2}$")) and
                    (.output_dir|type=="string" and length>0) and
                    (.selection|type=="object" and (.manifest_sha256|digest))) and
                (if .integrity_manifest_sha256==null then
                    .integrity_documents==null and .integrity_verification==null
                 else (.integrity_manifest_sha256|digest) and
                    (.integrity_documents|type=="array" and length>0 and all(.[];record)) and
                    (if .integrity_verification==null then true else
                        (.integrity_verification|type=="object" and
                            .kind=="dsr-release-integrity-verification" and .status=="verified" and .authenticated==true and
                            .public_key==$s.integrity_policy.public_key and
                            .manifest.sha256==$s.integrity_manifest_sha256) end) end) and
                (.phase=="preparing" or .integrity_verification!=null)
             else .integrity_manifest_sha256==null and .integrity_documents==null and .integrity_verification==null end) and
            (if .plan.provenance==null then .provenance_documents==null and .provenance_verification==null
             else (.plan.provenance|type=="object" and .required==true and
                    (.builder|type=="string" and length>0) and (.public_key|type=="string" and length>0) and
                    (.build_manifest_sha256|digest) and (.statement.sha256|digest) and
                    .statement.name=="release.intoto.jsonl" and (.targets|type=="array" and length>0)) and
                 (.provenance_documents==null or (.provenance_documents|type=="object" and
                    (.statement|record) and .statement.name=="release.intoto.jsonl" and
                    .statement.sha256==$s.plan.provenance.statement.sha256 and
                    (.signature|record) and .signature.name=="release.intoto.jsonl.minisig")) and
                 (.phase=="preparing" or .provenance_verification!=null) and
                 (.provenance_verification==null or .provenance_documents!=null)
             end))
    ' "$1" 3<<< "$2" >/dev/null 2>&1
    local rc=$? receipt key
    ((rc == 0)) || return "$rc"
    receipt=$(jq -c '.provenance_verification // null' "$1") || return 2
    if [[ "$receipt" != null ]]; then
        key=$(_rf_provenance_key "$receipt" "$(jq -r .plan.context.repository.full_name "$1")" \
            "$(jq -r .plan.context.release.tag_name "$1")" "$(jq -r .plan.context.tag_commit "$1")" \
            "$(jq -c .plan.provenance "$1")" "$(jq -c .provenance_documents "$1")") || return 2
        [[ "$(jq -cS .context <<< "$key")" == "$(jq -cS .plan.context "$1")" ]] || return 2
    fi
}

# Same-filesystem publication under the finalizer lock. Hash checks catch observed
# outside edits. State is trusted local storage, not a power-loss transaction.
_rf_save() {
    local file="$1" state="$2" expected="$3" work="$4" plan="$5" staged actual
    staged=$(mktemp "$work/state.XXXXXXXX") || return 1
    printf '%s\n' "$state" > "$staged" || return 1
    _rf_state_valid "$staged" "$plan" || return 2
    actual=$(_rf_file_state "$file") || return $?
    [[ "$actual" == "$expected" ]] || { _rf_log 'Finalization state changed'; return 2; }
    if [[ "$expected" == absent ]]; then
        ln -- "$staged" "$file" 2>/dev/null || return 2
    elif ! cmp -s "$staged" "$file"; then
        mv -f -- "$staged" "$file" || return 1
    fi
    _rf_hash "$file"
}

# Recheck the exact observed asset IDs, tag and mode immediately before an effect.
_rf_gate() {
    local repo="$1" tag="$2" sha="$3" evidence="$4" draft="$5" manifest="$6" work="$7"
    local context key inventory fingerprint
    [[ "$(_rf_hash "$manifest")" == "$(jq -r '.manifest.sha256' <<< "$evidence")" ]] || return 7
    context=$(_sbr_context "$repo" "$tag" "$work") || return $?
    key=$(_rf_context_key "$context" "$repo" "$tag" "$sha") || return 7
    [[ "$key" == "$(jq -cS '{repository,release,tag_commit}' <<< "$evidence")" &&
       "$(jq -r '.release.draft' <<< "$context")" == "$draft" ]] || {
        _rf_log 'Release identity, commit or mode changed before finalization'; return 7;
    }
    inventory=$(_sbr_inventory "$repo" "$(jq -r '.release.id' <<< "$context")" "$work") || return $?
    fingerprint=$(_sbr_inventory_sha256 "$inventory" "$work") || return $?
    [[ "$fingerprint" == "$(jq -r '.asset_inventory_sha256' <<< "$evidence")" ]] || {
        _rf_log 'Release assets changed after verification'; return 7;
    }
    _rf_payload_gate "$manifest" "$work" || return $?
    if [[ -n "${_RF_BUILD_PLAN:-}" ]]; then
        _rup_preflight "$repo" "$inventory" "$_RF_BUILD_PLAN" "$_RF_PAYLOAD_ASSETS" "$work" || return $?
    fi
    _rf_integrity_local_gate "$manifest" "$work" || return $?
    _rf_integrity_assets_gate "$inventory" || return $?
    _rf_provenance_assets_gate "$inventory" || return $?
    if [[ "${_RF_MAKE_LATEST:-false}" == true && "$draft" == false ]]; then
        _rf_latest "$repo" "$key" || return $?
    fi
}

_rf_latest() {
    local repo="$1" context="$2" observed
    observed=$(_sbr_api "repos/$repo/releases/latest") || return $?
    jq -es --argjson expected "$context" '
        length==1 and (.[0]|.id==$expected.release.id and .node_id==$expected.release.node_id and
            .tag_name==$expected.release.tag_name and .draft==false and .prerelease==false)
    ' <<< "$observed" >/dev/null || {
        _rf_log 'The verified release is not the current public latest release'; return 7;
    }
}

_rf_promote() {
    local repo="$1" id="$2" work="$3" make_latest="$4"
    jq -nc --arg latest "$make_latest" '{draft:false,make_latest:$latest}' > "$work/promote.json" || return 1
    _sbr_run gh api --hostname github.com --method PATCH "repos/$repo/releases/$id" \
        --input "$work/promote.json" > "$work/promote.response" 2> "$work/promote.error"
}

_rf_dispatch_require() {
    if ! declare -F _dp_release_plan >/dev/null || ! declare -F _dp_release_outbox >/dev/null ||
       ! declare -F _dp_outbox_identity >/dev/null; then
        # shellcheck source=src/dispatch.sh
        source "$_RELEASE_FINALIZE_DIR/dispatch.sh" || return 3
    fi
    _dp_config
}

_rf_dispatch_event_valid() {
    [[ -n "$1" && "$1" != *[[:cntrl:]]* ]] &&
        jq -ne --arg event "$1" '($event|length)<=100' >/dev/null || {
        _rf_log 'Dispatch event must contain 1 to 100 characters without control characters'; return 4;
    }
}

# Validate retained handoff state before promotion, without starting any sends.
# The outbox repeats this validation under its own lock when delivery begins.
_rf_dispatch_preflight() {
    local plan="$1" root="$2" identity key file hash
    identity=$(_dp_outbox_identity "$plan") || return $?
    key=$(_dp_digest_text "$identity") || return $?
    file="$root/$key/state.json"
    [[ ! -L "$root" && ! -L "$root/$key" ]] || return 2
    hash=$(_dp_state_hash "$file") || return $?
    if [[ "$hash" != absent ]]; then
        _dp_state_valid "$file" "$plan" || { _rf_log 'Conflicting or corrupt dispatch outbox'; return 2; }
        [[ "$(_dp_state_hash "$file")" == "$hash" ]] || return 2
    fi
}

# These prefixed locals are scoped by _rf_execute and inherited by the outbox's
# subshell. Its repo/body/work locals must not shadow the frozen source context.
_rf_dispatch_guard() {
    [[ "$(_rf_hash "$_RF_GUARD_STATE")" == "$_RF_GUARD_STATE_HASH" ]] || return 2
    _rf_gate "$_RF_GUARD_REPO" "$_RF_GUARD_TAG" "$_RF_GUARD_SHA" "$_RF_GUARD_EVIDENCE" \
        false "$_RF_GUARD_MANIFEST" "$_RF_GUARD_WORK"
}

# The owned runner supplies the private child shell. A further subshell here
# would let its intermediary exit before this lock-owning waiter has drained.
# Copy a previously admitted manifest before it reaches any signer or publisher.
_rf_snapshot_manifest() {
    local manifest="$1" pin="$2" snapshot
    [[ "$(_rf_hash "$manifest")" == "$pin" ]] || return 2
    snapshot=$(mktemp "$3/build-manifest.XXXXXXXX") || return 1
    cp -- "$manifest" "$snapshot" && chmod 400 "$snapshot" || return 1
    [[ "$(_rf_hash "$snapshot")" == "$pin" && "$(_rf_hash "$manifest")" == "$pin" ]] || return 2
    printf '%s\n' "$snapshot"
}

# Both publication and local proof preparation sign the pinned manifest and key.
_rf_sign_integrity() {
    local -a args=("$root" --build-manifest "$build_snapshot" --repo "$repo" --tag "$tag" --sha "$sha"
        --public-key "$public_snapshot" --output-dir "$integrity_dir")
    [[ -z "$secret_key" ]] || args+=(--secret-key "$secret_key")
    release_prepare_integrity "${args[@]}" > "$work/integrity-prepare.json"
}

_rf_prepare_signatures_only() (
    local work cleanup build_pin build_snapshot public_snapshot verified provenance_documents=null
    build_pin=$(jq -er .manifest_sha256 <<< "$integrity_selection") || return 1
    if [[ "$dry" == false ]]; then
        work=$(mktemp -d "${TMPDIR:-/tmp}/dsr-signatures.XXXXXXXX") || return 1
        printf -v cleanup 'rm -rf -- %q' "$work"
        # shellcheck disable=SC2064
        trap "$cleanup" EXIT
        trap 'exit 5' HUP INT TERM
        build_snapshot=$(_rf_snapshot_manifest "$build_manifest" "$build_pin" "$work") || return $?
        public_snapshot="$work/trusted-minisign.pub"
        printf 'untrusted comment: pinned finalization key\n%s\n' "$integrity_token" > "$public_snapshot" || return 1
        _rf_sign_integrity || return $?
        if [[ "$require_provenance" == true ]]; then
            provenance_documents=$(_rf_provenance_prepare "$root" "$build_snapshot" "$repo" "$public_snapshot" \
                "$secret_key" "$integrity_dir" "$provenance_policy" false) || return $?
        fi
        verified=$(_rf_prepared_integrity_plan "$root" "$integrity_dir" "$public_snapshot" "$repo" "$tag" "$sha") || return $?
        [[ "$(jq -cS .selection <<< "$verified")" == "$integrity_selection" ]] || return 2
        if [[ "$require_provenance" == true ]]; then
            _rf_provenance_records_gate "$integrity_dir" "$provenance_documents" || return $?
        fi
        [[ "$(_rf_hash "$build_manifest")" == "$build_pin" && "$(signing_public_key_token "$public_key")" == "$integrity_token" ]] || return 2
    else
        verified=null
    fi
    jq -cn --arg repo "$repo" --arg tag "$tag" --arg sha "$sha" --arg pin "$build_pin" --arg key "$integrity_token" \
        --arg dir "$integrity_dir" --argjson dry "$dry" --slurpfile bundle /dev/fd/3 \
        --slurpfile policy /dev/fd/4 --slurpfile provenance /dev/fd/5 '
        {kind:"dsr-release-finalization-result",exit_code:0,stage:"signatures",
         status:(if $dry then "planned" else "prepared" end),dry_run:$dry,
         repo:$repo,tag:$tag,expected_sha:$sha,build_manifest_sha256:$pin,public_key:$key,
         integrity_dir:$dir,integrity_documents:$bundle[0].documents,
         provenance_policy:$policy[0],provenance_documents:$provenance[0]}' \
        3<<< "$verified" 4<<< "$provenance_policy" 5<<< "$provenance_documents"
)

# Admit exactly the bytes whose digest the publisher received from the signer.
# Paths and optional matrix/build details in a preparation receipt are private
# to its producer. Only the authenticated release selection crosses this boundary.
_rf_read_prepared_receipt() (
    local work cleanup snapshot rc
    work=$(mktemp -d "${TMPDIR:-/tmp}/dsr-prepared-receipt.XXXXXXXX") || return 1
    printf -v cleanup 'rm -rf -- %q' "$work"
    # shellcheck disable=SC2064
    trap "$cleanup" EXIT
    trap 'exit 5' HUP INT TERM
    snapshot=$(_rf_snapshot_manifest "$1" "$2" "$work") || {
        rc=$?; _rf_log 'Could not snapshot the prepared receipt at the supplied SHA-256'; return "$rc";
    }
    jq -ces '
        def text: type=="string" and length>0 and (test("[[:cntrl:]]")|not);
        select(length==1) | .[0] |
        if has("command") then
            select(.command=="release-finalize" and .status=="success" and .exit_code==0) | .details
        else . end |
        select(.kind=="dsr-release-finalization-result" and .status=="prepared" and
            .stage=="signatures" and .exit_code==0 and .dry_run==false and
            (.repo|text) and (.tag|text) and (.expected_sha|text) and
            (.build_manifest_sha256|text and length==64 and test("^[0-9a-f]+$")) and
            (.public_key|text) and (.integrity_documents|type=="array" and length>0) and
            has("provenance_policy") and has("provenance_documents") and
            (if .provenance_policy==null then .provenance_documents==null
             else .provenance_policy.required==true and (.provenance_policy.builder|text) and
                (.provenance_documents|type=="object") end)) |
        {repo,tag,expected_sha,build_manifest_sha256,public_key,integrity_documents,provenance_policy,provenance_documents}
    ' "$snapshot" || { _rf_log 'Expected one completed local signature preparation receipt'; return 4; }
)

# Freeze the existing release/fallback delivery configuration before starting
# builds or publishing prepared signatures. Raw module entry points can run outside the installed CLI.
_rf_formula_require() {
    if ! declare -F log_info >/dev/null; then
        source "$_RELEASE_FINALIZE_DIR/logging.sh" || return 3
    fi
    if ! declare -F _formulas_delivery_plan >/dev/null; then
        source "$_RELEASE_FINALIZE_DIR/release_formulas.sh" || return 3
    fi
    command -v python3 >/dev/null || return 3
}

_rf_formula_plan() {
    local tool
    _rf_formula_require || return $?
    tool=$(jq -er .tool "$1") || return 4
    _formulas_delivery_plan "$tool" > "$2"
}

_rf_formula_cli() {
    bash "$_RELEASE_FINALIZE_DIR/../dsr" --json release formulas "$@"
}

_rf_deliver_finalized_formulas() {
    local publication="$1" retained_dir="$2" plan="$3" selection="$4" build_pin="$5"
    local retained receipt pin repo tag sha tool id
    # Bind the exact engine output to the authenticated release selection before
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
    [[ -d "$retained_dir" && "$(cd -- "$retained_dir" && pwd -P)" == "$retained_dir" ]] || return 4
    retained=$(mktemp -d "$retained_dir/formulas.XXXXXXXX") || return 1
    receipt="$retained/publication.json"
    cp -- "$publication" "$receipt" && chmod 400 "$receipt" || return 1
    [[ "$(_slsa_sha256 "$receipt")" == "$pin" ]] || return 7
    if ! declare -F _gh_operation_interrupted >/dev/null; then
        source "$_RELEASE_FINALIZE_DIR/github.sh" || return 3
    fi
    _formulas_deliver_release "$tool" "$tag" "$repo" "$id" "$sha" "$selection" "$receipt" "$pin" _rf_formula_cli \
        > "$retained/delivery.json" || return $?
    jq -ces --arg receipt "$receipt" --arg pin "$pin" '
        select(length==1)|.[0]|select(.exit_code|type=="number" and .==floor and .>=0 and .<=255)|
        .+{publication_receipt:$receipt,publication_receipt_sha256:$pin}' "$retained/delivery.json"
}

# Preserve the successful publication when downstream delivery fails. Only the
# retained, original publication receipt can authorize a later standalone retry.
_rf_finish_formula_delivery() {
    local publication="$1" retained_dir="$2" plan="$3" selection="$4" build_pin="$5"
    local original_result="$6" formulas formula_rc=0 publication_status rc
    publication_status=$(jq -er .status "$publication") || return 4
    if [[ "$publication_status" == ready ]]; then
        formulas='{"status":"waiting_for_publication","exit_code":1}'
    else
        formulas=$(_rf_deliver_finalized_formulas "$publication" "$retained_dir" "$plan" \
            "$selection" "$build_pin") || formula_rc=$?
        if ((formula_rc != 0)); then
            formulas=$(jq -nc --argjson code "$formula_rc" '{status:"failed",exit_code:$code,
                error:"Publication evidence could not be admitted for package delivery"}') || return 1
        fi
    fi
    rc=$(jq -er .exit_code <<< "$formulas") || return 4
    jq -ce --argjson rc "$rc" --slurpfile delivery /dev/fd/3 '
        .formulas=$delivery[0] |
        if $rc==0 then . else .publication_status=.status|.status="incomplete"|.exit_code=$rc end
    ' 3<<< "$formulas" <<< "$original_result" || return 1
    return "$rc"
}

_rf_execute() {
    set -uo pipefail
    umask 077
    local root='' repo='' tag='' sha='' format=spdx output_dir='' state_dir=''
    local promote=false _RF_MAKE_LATEST=false dry="${DRY_RUN:-false}"
    local tool='' dispatch_repos='' dispatch_event='' dispatch_run='' dispatch_root='' retry_uncertain=false
    local selected='' handoff=null dispatch_plan='' dispatch_result=null dispatch_rc=0 payload
    local upload_payloads=false build_manifest='' expected_build_pin='' upload_plan=null payload_result=null
    local _RF_PAYLOAD_ROOT='' _RF_BUILD_MANIFEST='' _RF_BUILD_PLAN='' _RF_PAYLOAD_ASSETS=''
    local require_signatures=false public_key='' secret_key='' integrity_dir='' integrity_token=''
    local integrity_selection=null integrity_policy=null integrity_result=null integrity_hash='' integrity_key=null
    local build_snapshot='' build_pin='' public_snapshot='' integrity_documents=''
    local _RF_INTEGRITY_ROOT='' _RF_INTEGRITY_OUTPUT='' _RF_INTEGRITY_SELECTION='' _RF_INTEGRITY_DOCUMENTS=''
    local _RF_INTEGRITY_BUILD='' _RF_INTEGRITY_ASSETS=''
    local receipt_path='' receipt_pin='' reviewed=null update_formulas=false formula_selection=null
    local prepare_only=false prepared_signatures=false prepared_plan=null integrity_snapshot='' integrity_work=''
    local _RF_PREPARED_PUBLIC_KEY='' _RF_PREPARED_TOKEN=''
    local create_draft=false release_name='' release_notes='' prerelease=false retry_creation=false
    local preparation_plan=null preparation_result=null preparation_notes=''
    local require_provenance=false provenance_builder='' provenance_policy=null provenance_documents=null
    local provenance_result=null provenance_key=null provenance_file='' prepared_provenance=null
    local _RF_PROVENANCE_POLICY='' _RF_PROVENANCE_DOCUMENTS='' _RF_PROVENANCE_OUTPUT=''
    local _RF_PROVENANCE_PUBLIC='' _RF_PROVENANCE_KEY=''
    local sbom_selection_plan=null sbom_selection_path='' sbom_name
    local -a preparation_args=() provenance_args=() sbom_selection_args=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --prepared-receipt|--receipt-sha256|--artifacts)
                [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || return 4
                case "$1" in
                    --prepared-receipt) [[ -z "$receipt_path" ]] || return 4; receipt_path=$2 ;;
                    --receipt-sha256) [[ -z "$receipt_pin" && "$2" =~ ^[0-9a-f]{64}$ ]] || return 4; receipt_pin=$2 ;;
                    --artifacts) [[ -z "$root" ]] || return 4; root=$2 ;;
                esac
                shift 2 ;;
            --build-manifest-sha256)
                [[ $# -ge 2 && -z "$expected_build_pin" && "$2" =~ ^[0-9a-f]{64}$ ]] || return 4
                expected_build_pin=$2; shift 2 ;;
            --provenance-builder)
                [[ $# -ge 2 && -n "$2" && "$2" != --* && -z "$provenance_builder" ]] || return 4
                provenance_builder=$2; shift 2 ;;
            --require-provenance)
                [[ "$require_provenance" == false ]] || return 4
                require_provenance=true; shift ;;
            --repo|--tag|--sha|--format|--output-dir|--state-dir|--tool|--dispatch-repos|--dispatch-event|--dispatch-run-id|--dispatch-state-dir|--build-manifest|--public-key|--secret-key|--integrity-dir|--release-name|--release-notes-file)
                [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || return 4
                case "$1" in
                    --repo) [[ -z "$repo" ]] || return 4; repo="$2" ;;
                    --tag) [[ -z "$tag" ]] || return 4; tag="$2" ;;
                    --sha) [[ -z "$sha" ]] || return 4; sha="$2" ;;
                    --format) format="$2" ;;
                    --output-dir) [[ -z "$output_dir" ]] || return 4; output_dir="$2" ;;
                    --state-dir) [[ -z "$state_dir" ]] || return 4; state_dir="$2" ;;
                    --tool) [[ -z "$tool" ]] || return 4; tool="$2" ;;
                    --dispatch-repos) [[ -z "$dispatch_repos" ]] || return 4; dispatch_repos="$2" ;;
                    --dispatch-event) [[ -z "$dispatch_event" ]] || return 4; dispatch_event="$2" ;;
                    --dispatch-run-id) [[ -z "$dispatch_run" ]] || return 4; dispatch_run="$2" ;;
                    --dispatch-state-dir) [[ -z "$dispatch_root" ]] || return 4; dispatch_root="$2" ;;
                    --build-manifest) [[ -z "$build_manifest" ]] || return 4; build_manifest="$2" ;;
                    --public-key) [[ -z "$public_key" ]] || return 4; public_key="$2" ;;
                    --secret-key) [[ -z "$secret_key" ]] || return 4; secret_key="$2" ;;
                    --integrity-dir) [[ -z "$integrity_dir" ]] || return 4; integrity_dir="$2" ;;
                    --release-name) [[ -z "$release_name" ]] || return 4; release_name="$2" ;;
                    --release-notes-file) [[ -z "$release_notes" ]] || return 4; release_notes="$2" ;;
                esac
                shift 2 ;;
            --promote) promote=true; shift ;;
            --make-latest) _RF_MAKE_LATEST=true; shift ;;
            --create-draft) create_draft=true; shift ;;
            --prerelease) prerelease=true; shift ;;
            --retry-creation) retry_creation=true; shift ;;
            --upload-payloads) upload_payloads=true; shift ;;
            --require-signatures) require_signatures=true; shift ;;
            --prepare-signatures-only) prepare_only=true; require_signatures=true; shift ;;
            --prepared-signatures) prepared_signatures=true; shift ;;
            --dry-run|-n) dry=true; shift ;;
            --update-formulas) [[ "$update_formulas" == false ]] || return 4; update_formulas=true; shift ;;
            --retry-uncertain) retry_uncertain=true; shift ;;
            -*) _rf_log "Unknown option: $1"; return 4 ;;
            *) [[ -z "$root" ]] || return 4; root="$1"; shift ;;
        esac
    done
    if [[ "$_RF_MAKE_LATEST" == true && ( "$promote" != true || "$prerelease" == true ) ]]; then
        _rf_log '--make-latest requires --promote and a stable release'; return 4
    fi
    if [[ "$update_formulas" == true && -z "$receipt_path" ]]; then
        _rf_log 'Package delivery requires a matrix plan or a prepared receipt'; return 4
    fi
    if [[ -n "$receipt_path" ]]; then
        [[ -n "$receipt_pin" && -n "$build_manifest" && -n "$integrity_dir" && -n "$public_key" &&
           -z "$repo$tag$sha$secret_key$expected_build_pin$provenance_builder" &&
           "$require_signatures" == false && "$prepared_signatures" == false && "$require_provenance" == false ]] || {
            _rf_log 'Provide the receipt digest, local manifest, proof directory and trusted key. The receipt selects identity and signature policy.'
            return 4
        }
        reviewed=$(_rf_read_prepared_receipt "$receipt_path" "$receipt_pin") || return $?
        repo=$(jq -er .repo <<< "$reviewed") || return 4
        tag=$(jq -er .tag <<< "$reviewed") || return 4
        sha=$(jq -er .expected_sha <<< "$reviewed") || return 4
        expected_build_pin=$(jq -er .build_manifest_sha256 <<< "$reviewed") || return 4
        provenance_builder=$(jq -r '.provenance_policy.builder // ""' <<< "$reviewed") || return 4
        [[ -z "$provenance_builder" ]] || require_provenance=true
        prepared_signatures=true
        upload_payloads=true
    elif [[ -n "$receipt_pin" ]]; then
        _rf_log '--receipt-sha256 requires --prepared-receipt'; return 4
    fi
    if [[ "$prepare_only" == true ]]; then
        [[ -n "$integrity_dir" && "$prepared_signatures" == false && "$create_draft" == false &&
           "$promote" == false && "$prerelease" == false && "$retry_creation" == false && "$retry_uncertain" == false &&
           -z "$release_name$release_notes$tool$dispatch_repos$dispatch_run$dispatch_root" ]] || {
            _rf_log '--prepare-signatures-only needs --integrity-dir and excludes publication and dispatch options'; return 4;
        }
    fi
    if [[ -n "$expected_build_pin" && -z "$build_manifest" ]]; then
        _rf_log '--build-manifest-sha256 requires --build-manifest'; return 4
    fi
    if [[ "$require_provenance" == true ]]; then
        [[ ( "$require_signatures" == true || "$prepared_signatures" == true ) &&
           -n "$build_manifest" && -n "$provenance_builder" && "$provenance_builder" != *[[:cntrl:]]* ]] || {
            _rf_log '--require-provenance requires a signature policy, --build-manifest and --provenance-builder'; return 4;
        }
        _rf_provenance_require || return $?
    elif [[ -n "$provenance_builder" ]]; then
        _rf_log '--provenance-builder requires --require-provenance'; return 4
    fi
    [[ "$repo" =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$ && "${repo#*/}" != . && "${repo#*/}" != .. &&
       "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([+-][A-Za-z0-9.+-]+)?$ && "$sha" =~ ^[0-9a-f]{40}$ &&
       -d "$root" && ! -L "$root" && "$root" != *[[:cntrl:]]* && "$root" != *\\* &&
       ( "$dry" == true || "$dry" == false ) ]] || {
        _rf_log 'Expected ARTIFACTS --repo OWNER/REPO --tag vVERSION --sha FULL_COMMIT'; return 4;
    }
    root=$(cd "$root" && pwd -P) || return 4
    [[ -n "$output_dir" ]] || output_dir="$root"
    [[ ! -L "$output_dir" && "$output_dir" != *[[:cntrl:]]* && "$output_dir" != *\\* ]] || return 4
    case "$format" in spdx|spdx-json) format=spdx ;; cyclonedx|cdx|cyclonedx-json) format=cyclonedx ;; *) return 4 ;; esac
    if [[ -n "$dispatch_repos" ]]; then
        dispatch_event=${dispatch_event:-dsr-release}
        _rf_dispatch_event_valid "$dispatch_event" || return $?
        [[ "$tool" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || { _rf_log '--tool is required for downstream delivery'; return 4; }
        [[ -n "$dispatch_run" ]] || dispatch_run="$tool-$tag"
        [[ "$dispatch_run" =~ ^[A-Za-z0-9][A-Za-z0-9_.:-]{0,199}$ ]] || return 4
        _rf_dispatch_require || return $?
        selected=$(_dp_repos "$dispatch_repos") || return $?
        [[ -n "$dispatch_root" ]] || dispatch_root="${DISPATCH_STATE_DIR:-${DSR_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/dsr}/dispatch}"
        [[ ! -L "$dispatch_root" && "$dispatch_root" != *[[:cntrl:]]* && "$dispatch_root" != *\\* ]] || return 4
    elif [[ -n "$tool$dispatch_event$dispatch_run$dispatch_root" || "$retry_uncertain" == true ]]; then
        _rf_log 'Dispatch options require --dispatch-repos'; return 4
    fi
    if [[ "$prepared_signatures" == true ]]; then
        [[ "$require_signatures" == false && -z "$secret_key" && -n "$public_key" && -n "$integrity_dir" ]] || {
            _rf_log '--prepared-signatures requires --integrity-dir and --public-key; signing options are not allowed'; return 4;
        }
        [[ "$integrity_dir" != *[[:cntrl:]]* && "$integrity_dir" != *\\* ]] || return 4
        _rf_integrity_require || return $?
        prepared_plan=$(_rf_prepared_integrity_plan "$root" "$integrity_dir" "$public_key" "$repo" "$tag" "$sha") || return $?
        integrity_token=$(jq -r '.public_key' <<< "$prepared_plan") || return 1
        integrity_selection=$(jq -cS '.selection' <<< "$prepared_plan") || return 1
        integrity_documents=$(jq -c '.documents' <<< "$prepared_plan") || return 1
        integrity_hash=$(jq -r '.documents[]|select(.name=="release-integrity.json")|.sha256' <<< "$prepared_plan") || return 1
        if [[ -n "$build_manifest" ]]; then
            [[ "$(_rf_hash "$build_manifest")" == "$(jq -r '.manifest_sha256' <<< "$integrity_selection")" ]] || return 2
        fi
        [[ -z "$tool" || "$tool" == "$(jq -r '.tool' <<< "$integrity_selection")" ]] || return 4
        require_signatures=true
    fi
    if [[ "$upload_payloads" == true ]]; then
        [[ -n "$build_manifest" ]] || { _rf_log '--upload-payloads requires --build-manifest'; return 4; }
        _rf_payload_require || return $?
        payload_result=$(release_upload_payloads "$root" --build-manifest "$build_manifest" \
            --repo "$repo" --tag "$tag" --sha "$sha" --dry-run) || return $?
        upload_plan=$(jq -ceS 'select(.kind=="dsr-release-payload-publication" and .status=="planned" and .dry_run==true)|.plan' <<< "$payload_result") || return 7
        [[ -z "$tool" || "$tool" == "$(jq -r '.tool' <<< "$upload_plan")" ]] || {
            _rf_log 'Dispatch tool differs from the build manifest'; return 4;
        }
    elif [[ -n "$build_manifest" && "$require_signatures" == false ]]; then
        _rf_log '--build-manifest requires --upload-payloads or --require-signatures'; return 4
    fi
    if [[ "$prepared_signatures" == true ]]; then
        [[ "$upload_plan" == null || "$upload_plan" == "$integrity_selection" ]] || return 7
    elif [[ "$require_signatures" == true ]]; then
        [[ -n "$build_manifest" && -n "$public_key" ]] || {
            _rf_log '--require-signatures needs --build-manifest and --public-key'; return 4;
        }
        _rf_integrity_require || return $?
        integrity_token=$(signing_public_key_token "$public_key") || return $?
        integrity_result=$(release_prepare_integrity "$root" --build-manifest "$build_manifest" \
            --repo "$repo" --tag "$tag" --sha "$sha" --public-key "$public_key" --dry-run) || return $?
        integrity_selection=$(jq -ceS --arg token "$integrity_token" \
            'select(.kind=="dsr-release-integrity-plan" and .status=="planned" and .dry_run==true and .public_key==$token)|.selection' \
            <<< "$integrity_result") || return 7
        [[ "$upload_plan" == null || "$upload_plan" == "$integrity_selection" ]] || return 7
        [[ -z "$tool" || "$tool" == "$(jq -r '.tool' <<< "$integrity_selection")" ]] || return 4
        [[ -n "$integrity_dir" ]] || integrity_dir="$output_dir"
        [[ ! -L "$integrity_dir" && "$integrity_dir" != *[[:cntrl:]]* && "$integrity_dir" != *\\* ]] || return 4
        integrity_result=null
    elif [[ -n "$public_key$secret_key$integrity_dir" ]]; then
        _rf_log 'Signing options require --require-signatures'; return 4
    fi
    if [[ -n "$expected_build_pin" ]]; then
        # Compare the admission result used by the locked snapshot and release
        # effects. A separate read of a mutable input path could race selection.
        local manifest_selection="$upload_plan" admitted_pin
        [[ "$manifest_selection" != null ]] || manifest_selection="$integrity_selection"
        admitted_pin=$(jq -ers 'select(length==1) | .[0].manifest_sha256' <<< "$manifest_selection") || return $?
        [[ "$admitted_pin" == "$expected_build_pin" ]] || {
            _rf_log 'Selected build manifest differs from the expected SHA-256'; return 2;
        }
    fi
    if [[ "$require_provenance" == true ]]; then
        provenance_policy=$(_rf_provenance_plan "$build_manifest" "$repo" "$tag" "$sha" \
            "$provenance_builder" "$integrity_token" "$(jq -r .manifest_sha256 <<< "$integrity_selection")") || return $?
        if [[ "$prepared_signatures" == true ]]; then
            prepared_provenance=$(_rf_provenance_prepare "$root" "$build_manifest" "$repo" "$public_key" '' \
                "$integrity_dir" "$provenance_policy" true) || return $?
        fi
    fi
    if [[ -n "$receipt_path" ]]; then
        # Compare the same admissions that will drive the locked publishers.
        # Even another valid signature of the same bytes changes this selection.
        jq -en --slurpfile reviewed /dev/fd/3 --slurpfile integrity /dev/fd/4 \
            --slurpfile policy /dev/fd/5 --slurpfile provenance /dev/fd/6 '
            $reviewed[0] as $r | $integrity[0].public_key==$r.public_key and
            $integrity[0].documents==$r.integrity_documents and $policy[0]==$r.provenance_policy and
            $provenance[0]==$r.provenance_documents' \
            3<<< "$reviewed" 4<<< "$prepared_plan" 5<<< "$provenance_policy" 6<<< "$prepared_provenance" >/dev/null || {
            _rf_log 'Locally authenticated release proofs differ from the reviewed preparation'; return 7;
        }
        if [[ "$update_formulas" == true ]]; then
            # Only the locally verified build manifest chooses the tool. The
            # signing receipt supplies its digest even on a disconnected host.
            local authenticated_tool
            authenticated_tool=$(jq -er --arg pin "$expected_build_pin" \
                'select(.manifest_sha256==$pin)|.tool' <<< "$upload_plan") || return 7
            _rf_formula_require || return $?
            formula_selection=$(_formulas_delivery_plan "$authenticated_tool") || return $?
        fi
    fi
    if [[ "$prepare_only" == true ]]; then
        _rf_prepare_signatures_only
        return $?
    fi
    if [[ "$create_draft" == true ]]; then
        [[ "$upload_payloads" == true ]] || { _rf_log '--create-draft requires --upload-payloads and --build-manifest'; return 4; }
        [[ -z "$selected" || "$promote" == true ]] || { _rf_log 'Creating a draft for dispatch requires --promote'; return 4; }
        _rf_prepare_require || return $?
        preparation_args=(--repo "$repo" --tag "$tag" --sha "$sha")
        [[ -z "$release_name" ]] || preparation_args+=(--name "$release_name")
        [[ -z "$release_notes" ]] || preparation_args+=(--notes-file "$release_notes")
        [[ "$prerelease" == false ]] || preparation_args+=(--prerelease)
        preparation_result=$(release_prepare "${preparation_args[@]}" \
            --state-dir "${state_dir:-${DSR_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/dsr}/release-finalize}" --dry-run) || return $?
        preparation_plan=$(jq -ecsS 'if length==1 and (.[0]|.kind=="dsr-release-preparation-result" and
            .status=="planned" and .dry_run==true and .exit_code==0) then .[0].plan else error("invalid draft plan") end' \
            <<< "$preparation_result") || return 7
        preparation_result=null
    elif [[ -n "$release_name$release_notes" || "$prerelease" == true || "$retry_creation" == true ]]; then
        _rf_log 'Draft metadata and --retry-creation require --create-draft'; return 4
    fi
    if [[ "$dry" == true ]]; then
        jq -nc --arg repo "$repo" --arg tag "$tag" --arg sha "$sha" --arg format "$format" --argjson promote "$promote" --argjson latest "$_RF_MAKE_LATEST" --arg selected "$selected" \
            --argjson formulas "$formula_selection" --arg receipt "$receipt_pin" --arg event "$dispatch_event" --argjson signed "$require_signatures" --argjson prepared "$prepared_signatures" --arg key "$integrity_token" --slurpfile preparation_docs /dev/fd/3 \
            --slurpfile payload_docs /dev/fd/4 --slurpfile provenance_docs /dev/fd/5 '
            if ($preparation_docs|length)!=1 or ($payload_docs|length)!=1 or ($provenance_docs|length)!=1
            then error("invalid finalization plan documents") else
            $preparation_docs[0] as $preparation|$payload_docs[0] as $upload_plan|$provenance_docs[0] as $provenance|
            {kind:"dsr-release-finalization-result",status:"planned",dry_run:true,exit_code:0,
             repo:$repo,tag:$tag,expected_sha:$sha,format:$format,promote:$promote,
             dispatch_repos:(if $selected=="" then [] else ($selected|split("\n")) end),
             payload_plan:$upload_plan,
             require_signatures:$signed,public_key:(if $signed then $key else null end),
             prepared_signatures:$prepared,
             preparation_plan:$preparation,
             provenance_policy:$provenance,
             stages:((if $prepared then ["authenticate prepared bundle"] else [] end)+
                     (if $preparation==null then [] else ["create or reconcile source-pinned draft"] end)+["pin release"]+
                     (if $signed and ($prepared|not) then ["prepare and verify signed release bundle"] else [] end)+
                     (if $upload_plan==null then [] else ["upload and verify build payloads"] end)+
                     (if $signed then ["publish and authenticate payload/checksum signatures"] else [] end)+
                     (if $provenance==null then [] else ["publish and authenticate manifest-backed provenance"] end)+
                     ["generate or reuse SBOMs","publish and verify evidence",
                     (if $latest then "promote and verify as latest" elif $promote then "promote without changing latest" else "retain release mode" end)])} |
             if $latest then .+{make_latest:true} else . end |
             if $event!="" then .+{dispatch_event:$event} else . end |
             if $receipt=="" then . else .+{prepared_receipt_sha256:$receipt} end |
             if $formulas==null then . else .+{formulas:{status:"planned",plan:$formulas}} end end' \
            3<<< "$preparation_plan" 4<<< "$upload_plan" 5<<< "$provenance_policy"
        return $?
    fi
    dsr_lock_available || return $?
    [[ -n "$state_dir" ]] || state_dir="${DSR_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/dsr}/release-finalize"
    [[ "$state_dir" != *[[:cntrl:]]* && "$state_dir" != *\\* && ! -L "$state_dir" ]] || return 4
    _rf_require || return $?
    # Serialize creation as well as upload/finalization, and inspect retained
    # state before any create attempt. Never replace an already-bound release.
    mkdir -p -- "$state_dir" || return 1
    state_dir=$(cd "$state_dir" && pwd -P) || return 1
    local session key plan file state oldhash work cleanup manifest_name manifest pin saved result verification evidence bound=''
    key=$(jq -cSn --arg repo "${repo,,}" --arg tag "$tag" '{repo:$repo,tag:$tag}' | _rf_digest) || return $?
    session="$state_dir/$key"
    [[ ! -L "$session" ]] || return 2
    mkdir -p -- "$session" || return 1
    [[ ! -L "$session/lock" && ( ! -e "$session/lock" || -f "$session/lock" ) ]] || return 2
    exec 8>> "$session/lock" || return 1
    dsr_lock_fd 8 0 || { _rf_log 'Release finalization is already active'; return 2; }
    work=$(mktemp -d "$session/.work.XXXXXXXX") || return 1
    printf -v cleanup 'rm -rf -- %q' "$work"
    # shellcheck disable=SC2064
    trap "$cleanup" EXIT
    trap 'exit 5' HUP INT TERM
    # Keep the lock-owning shell and group anchor alive until every local
    # publication process has stopped, including a resistant upload child.
    # The outer supervisor allows this shorter drain to finish on cancellation.
    _rf_run_owned 5 _rf_execute_locked
}

# Called only after _rf_execute has validated the selection and acquired its
# session lock. The forked worker inherits that frozen scope and descriptor.
_rf_execute_locked() {
    file="$session/state.json"
    oldhash=$(_rf_file_state "$file") || return $?
    if [[ "$oldhash" != absent ]]; then
        saved=$(jq -cS .plan "$file") || return 2
        _rf_state_valid "$file" "$saved" || { _rf_log 'Invalid finalization state'; return 2; }
        jq -e --argjson latest "$_RF_MAKE_LATEST" '
            .promotion_attempts==0 or (.promotion_make_latest // false)==$latest' "$file" >/dev/null || {
            _rf_log 'Cannot change latest selection after a promotion attempt'; return 2;
        }
        [[ "$(jq -r '.plan.prepared_receipt_sha256 // ""' "$file")" == "$receipt_pin" ]] || {
            _rf_log 'Cannot change or omit the reviewed preparation receipt on retry'; return 2;
        }
        [[ "$(jq -cS '.preparation_plan // null' "$file")" == "$preparation_plan" ]] || {
            _rf_log 'Cannot change or omit the frozen draft-creation plan'; return 2;
        }
        [[ "$(jq -cS '.plan.provenance // null' "$file")" == "$provenance_policy" ]] || {
            _rf_log 'Cannot change, add or omit the frozen provenance policy'; return 2;
        }
        [[ "$(_rf_hash "$file")" == "$oldhash" ]] || return 2
    fi
    # Freeze the admitted producer bytes under the session lock before looking
    # up or creating a remote draft. The same snapshot feeds the publishers.
    if [[ -n "$build_manifest" && ( "$upload_payloads" == true || "$require_signatures" == true ) ]]; then
        if [[ "$require_signatures" == true ]]; then
            build_pin=$(jq -r '.manifest_sha256' <<< "$integrity_selection") || return 1
        else
            build_pin=$(jq -r '.manifest_sha256' <<< "$upload_plan") || return 1
        fi
        build_snapshot=$(_rf_snapshot_manifest "$build_manifest" "$build_pin" "$work") || return $?
    fi
    local context context_key initial_draft observed_context selected_inventory
    if [[ "$create_draft" == true ]]; then
        # Use the planned note bytes, not a mutable file reread after preflight.
        preparation_notes="$work/release-notes"
        jq -jr .request.body <<< "$preparation_plan" > "$preparation_notes" || return 1
        chmod 400 "$preparation_notes" || return 1
        preparation_args=(--repo "$repo" --tag "$tag" --sha "$sha" --state-dir "$session/preparation"
            --name "$(jq -r .request.name <<< "$preparation_plan")" --notes-file "$preparation_notes")
        [[ "$prerelease" == false ]] || preparation_args+=(--prerelease)
        [[ "$retry_creation" == false ]] || preparation_args+=(--retry-uncertain)
        [[ "$oldhash" == absent ]] || preparation_args+=(--existing-only)
        preparation_result=$(release_prepare "${preparation_args[@]}") || return $?
        context=$(jq -ecsS --slurpfile selected /dev/fd/3 '$selected[0] as $plan |
            if ($selected|length)==1 and length==1 and (.[0]|
            .kind=="dsr-release-preparation-result" and .status=="prepared" and .exit_code==0 and
            .dry_run==false and .plan==$plan) then .[0].context else error("invalid draft receipt") end' \
            3<<< "$preparation_plan" <<< "$preparation_result") || return 7
    else
        context=$(_sbr_context "$repo" "$tag" "$work") || return $?
    fi
    context_key=$(_rf_context_key "$context" "$repo" "$tag" "$sha") || {
        _rf_log 'Remote release does not match the selected source commit'; return 7;
    }
    initial_draft=$(jq -r '.release.draft' <<< "$context") || return 7
    if [[ "$_RF_MAKE_LATEST" == true ]]; then
        jq -e '.release.prerelease==false' <<< "$context" >/dev/null || {
            _rf_log 'A prerelease cannot be promoted to latest'; return 4;
        }
        if [[ "$initial_draft" == false ]]; then _rf_latest "$repo" "$context_key" || return $?; fi
    fi
    if [[ -n "$selected" ]]; then
        [[ "$initial_draft" == false || "$promote" == true ]] || {
            _rf_log 'Dispatch requires a public release; use --promote for a draft'; return 4;
        }
        command -v curl >/dev/null || return 3
        dispatch_check_auth || return $?
        mkdir -p -- "$dispatch_root" || return 1
        dispatch_root=$(cd "$dispatch_root" && pwd -P) || return 1
        # Default handoffs keep their original representation for existing sessions.
        handoff=$(jq -cSn --arg tool "$tool" --arg run "$dispatch_run" --arg root "$dispatch_root" --arg selected "$selected" --arg event "$dispatch_event" \
            '{tool:$tool,run_id:$run,outbox_root:$root,repos:($selected|split("\n"))} |
             if $event=="dsr-release" then . else .+{event_type:$event} end') || return 1
    fi
    if [[ "$initial_draft" == true && "$promote" == true ]]; then
        command -v gh >/dev/null || { _rf_log 'gh is required for draft promotion'; return 3; }
    fi
    mkdir -p -- "$output_dir" || return 1
    output_dir=$(cd "$output_dir" && pwd -P) || return 4
    if [[ "$require_signatures" == true ]]; then
        mkdir -p -- "$integrity_dir" || return 1
        integrity_dir=$(cd "$integrity_dir" && pwd -P) || return 4
        integrity_policy=$(jq -csS --arg token "$integrity_token" --arg dir "$integrity_dir" '
            if length==1 then {required:true,public_key:$token,output_dir:$dir,selection:.[0]}
            else error("expected one selected integrity policy") end
        ' <<< "$integrity_selection") || return 1
        if [[ "$prepared_signatures" == true ]]; then
            integrity_policy=$(jq -cS '.mode="prepared"' <<< "$integrity_policy") || return 1
        fi
    fi
    plan=$(jq -cSn --argjson context "$context_key" --arg root "$root" --arg output "$output_dir" --arg format "$format" \
        --arg receipt "$receipt_pin" '{context:$context,artifacts_dir:$root,output_dir:$output,format:$format} |
         if $receipt=="" then . else .+{prepared_receipt_sha256:$receipt} end') || return 1
    if [[ "$require_provenance" == true ]]; then
        plan=$(_rf_set_json provenance "$provenance_policy" <<< "$plan") || return 1
    fi
    if [[ "$oldhash" == absent ]]; then
        state=$(printf '%s\n' "$plan" "$preparation_plan" "$preparation_result" | jq -csS \
            'if length!=3 then error("invalid finalization documents") else
             .[0] as $plan | .[1] as $preparation | .[2] as $receipt |
             {schema_version:1,kind:"dsr-release-finalization",plan:$plan,manifest_sha256:null,
              verification:null,promotion_attempts:0,phase:"preparing"} |
             if $preparation==null then . else .+{preparation_plan:$preparation,preparation:$receipt} end end') || return 1
        oldhash=$(_rf_save "$file" "$state" absent "$work" "$plan") || return $?
    else
        _rf_state_valid "$file" "$plan" || { _rf_log 'Invalid or conflicting finalization plan'; return 2; }
        state=$(cat "$file") || return 1
        [[ "$(_rf_hash "$file")" == "$oldhash" ]] || return 2
    fi
    saved=$(jq -cS '.integrity_policy // null' <<< "$state") || return 1
    [[ "$saved" == null || "$saved" == "$integrity_policy" ]] || {
        _rf_log 'Cannot change or omit the frozen signature policy'; return 2;
    }
    if [[ "$integrity_policy" != null && "$saved" == null ]]; then
        # Adding proof assets changes the immutable inventory in a completed
        # finalization. Require selecting this policy before that inventory binds.
        [[ "$(jq -r '.phase' <<< "$state")" == preparing ]] || {
            _rf_log 'Signature policy must be selected before evidence finalization'; return 2;
        }
        state=$(_rf_set_json integrity_policy "$integrity_policy" <<< "$state") || return 1
        oldhash=$(_rf_save "$file" "$state" "$oldhash" "$work" "$plan") || return $?
    fi
    saved=$(jq -cS '.handoff // null' <<< "$state") || return 1
    [[ "$saved" == null || "$saved" == "$handoff" ]] || {
        _rf_log 'Cannot change or omit the frozen downstream handoff'; return 2;
    }
    if [[ "$handoff" != null && "$saved" == null ]]; then
        state=$(_rf_set_json handoff "$handoff" <<< "$state") || return 1
        oldhash=$(_rf_save "$file" "$state" "$oldhash" "$work" "$plan") || return $?
    fi
    saved=$(jq -cS '.payload_plan // null' <<< "$state") || return 1
    [[ "$saved" == null || "$saved" == "$upload_plan" ]] || {
        _rf_log 'Cannot change or omit the frozen build payload plan'; return 2;
    }
    if [[ -n "$build_snapshot" ]]; then
        [[ "$(_rf_hash "$build_snapshot")" == "$build_pin" &&
           "$(_rf_hash "$build_manifest")" == "$build_pin" ]] || return 2
    fi
    # A build-selected data/license file is a payload even when ordinary SBOM
    # discovery filters its basename. Freeze the COMPLETE selected set, never
    # just those extra files, for every scanner/publication/verification call.
    # Binary-only selections retain the existing discovery policy and exact-set
    # gates, so already-completed ordinary inventories remain reusable.
    if [[ "$require_signatures" == true ]]; then
        sbom_selection_plan="$integrity_selection"
    else
        sbom_selection_plan="$upload_plan"
    fi
    if [[ "$sbom_selection_plan" != null ]]; then
        while IFS= read -r sbom_name; do
            if _sbom_is_metadata "$sbom_name"; then
                sbom_selection_path=$(mktemp "$work/sbom-selection.XXXXXXXX") || return 1
                jq -cS '{schema_version:1,artifacts:(.artifacts|map({name,sha256})|sort_by(.name))}' \
                    <<< "$sbom_selection_plan" > "$sbom_selection_path" || return 4
                chmod 400 "$sbom_selection_path" || return 1
                _sbom_read_selection "$sbom_selection_path" >/dev/null || return $?
                sbom_selection_args=(--selection "$sbom_selection_path")
                break
            fi
        done < <(jq -r '.artifacts[].name' <<< "$sbom_selection_plan")
    fi
    if [[ "$require_signatures" == true ]]; then
        # Freeze the selected public token; subsequent mutation of the key file
        # cannot silently change which key this invocation trusts. Never copy the
        # secret key into finalization state or public output.
        public_snapshot="$work/trusted-minisign.pub"
        printf 'untrusted comment: pinned finalization key\n%s\n' "$integrity_token" > "$public_snapshot" || return 1
        if [[ "$prepared_signatures" == true ]]; then
            _ri_local_unchanged "$root" "$integrity_dir" "$integrity_selection" "$integrity_documents" "$work" || return $?
        else
            _rf_sign_integrity || return $?
        fi
        _ri_verify_set "$root" "$integrity_dir" "$repo" "$tag" "$sha" "$integrity_token" "$work" || return $?
        _ri_matches_selection "$integrity_dir/release-integrity.json" "$integrity_selection" || return 2
        integrity_hash=$(_rf_hash "$integrity_dir/release-integrity.json") || return $?
        integrity_documents=$(_ri_documents "$integrity_dir") || return $?
        if [[ "$prepared_signatures" == true ]]; then
            [[ "$(jq -cS . <<< "$integrity_documents")" == "$(jq -cS '.documents' <<< "$prepared_plan")" ]] || return 2
        fi
        saved=$(jq -r '.integrity_manifest_sha256 // ""' <<< "$state") || return 1
        [[ -z "$saved" || "$saved" == "$integrity_hash" ]] || return 2
        saved=$(jq -cS '.integrity_documents // null' <<< "$state") || return 1
        [[ "$saved" == null || "$saved" == "$(jq -cS . <<< "$integrity_documents")" ]] || return 2
        state=$(_rf_set_json integrity_documents "$integrity_documents" <<< "$state") || return 1
        state=$(jq -cS --arg hash "$integrity_hash" '.integrity_manifest_sha256=$hash' <<< "$state") || return 1
        oldhash=$(_rf_save "$file" "$state" "$oldhash" "$work" "$plan") || return $?
        if [[ -n "$build_manifest" ]]; then
            [[ "$(_rf_hash "$build_manifest")" == "$build_pin" ]] || return 2
        fi
        _RF_INTEGRITY_ROOT="$root"; _RF_INTEGRITY_OUTPUT="$integrity_dir"; _RF_INTEGRITY_BUILD="$build_manifest"
        _RF_INTEGRITY_SELECTION="$integrity_selection"; _RF_INTEGRITY_DOCUMENTS="$integrity_documents"
        if [[ "$prepared_signatures" == true ]]; then
            _RF_PREPARED_PUBLIC_KEY="$public_key"; _RF_PREPARED_TOKEN="$integrity_token"
        fi
    fi
    if [[ "$require_provenance" == true ]]; then
        # A previously selected pair must still exist; never regenerate a lost
        # signature and silently choose new evidence after an interrupted upload.
        saved=$(jq -cS '.provenance_documents // null' <<< "$state") || return 1
        if [[ "$saved" != null ]]; then
            _rf_provenance_records_gate "$integrity_dir" "$saved" || return $?
        fi
        provenance_documents=$(_rf_provenance_prepare "$root" "$build_snapshot" "$repo" "$public_snapshot" \
            "$secret_key" "$integrity_dir" "$provenance_policy" "$prepared_signatures") || return $?
        [[ "$saved" == null || "$saved" == "$provenance_documents" ]] || return 2
        [[ "$prepared_provenance" == null || "$prepared_provenance" == "$provenance_documents" ]] || return 2
        state=$(_rf_set_json provenance_documents "$provenance_documents" <<< "$state") || return 1
        oldhash=$(_rf_save "$file" "$state" "$oldhash" "$work" "$plan") || return $?
        _RF_PROVENANCE_POLICY="$provenance_policy"; _RF_PROVENANCE_DOCUMENTS="$provenance_documents"
        _RF_PROVENANCE_OUTPUT="$integrity_dir"; _RF_PROVENANCE_PUBLIC="$public_key"
        provenance_file=$(_rf_integrity_snapshot "$integrity_dir" \
            "$(jq -c '[.statement,.signature]' <<< "$provenance_documents")" "$work") || return $?
        provenance_file+=/release.intoto.jsonl
        provenance_args=(--repo "$repo" --tag "$tag" --sha "$sha" --builder "$provenance_builder"
            --public-key "$public_snapshot" --targets "$(jq -r '.targets|join(",")' <<< "$provenance_policy")"
            --statement-sha256 "$(jq -r .statement.sha256 <<< "$provenance_policy")"
            --manifest-sha256 "$build_pin" --invocation-id "$(jq -r .invocation_id <<< "$provenance_policy")")
    fi
    if [[ "$upload_payloads" == true ]]; then
        state=$(_rf_set_json payload_plan "$upload_plan" <<< "$state") || return 1
        oldhash=$(_rf_save "$file" "$state" "$oldhash" "$work" "$plan") || return $?
        # The uploader must consume the already selected manifest, not a new
        # build that appeared between the planning read and this invocation.
        # Keep the original path for later guards, but freeze the input bytes.
        [[ "$(_rf_hash "$build_manifest")" == "$build_pin" ]] || return 2
        [[ "$(_rf_hash "$build_snapshot")" == "$build_pin" ]] || return 2
        _rf_integrity_inputs_gate "$work" || return $?
        observed_context=$(_sbr_context "$repo" "$tag" "$work") || return $?
        [[ "$observed_context" == "$context" ]] || {
            _rf_log 'Release changed before payload publication'; return 7;
        }
        payload_result=$(release_upload_payloads "$root" --build-manifest "$build_snapshot" \
            --repo "$repo" --tag "$tag" --sha "$sha" --state-dir "$session/payloads") || return $?
        jq -es --slurpfile selections /dev/fd/3 '
            ($selections|length)==1 and ($selections[0] as $selection|length==1 and (.[0]|
            .kind=="dsr-release-payload-publication" and .status=="verified" and .dry_run==false and
            .manifest_sha256==$selection.manifest_sha256 and .tool==$selection.tool and
            (.assets|type=="array") and (.assets|map(.name)|sort)==($selection.artifacts|map(.name)|sort)))' \
            3<<< "$upload_plan" <<< "$payload_result" >/dev/null || return 7
        [[ "$(_rf_context_key "$payload_result" "$repo" "$tag" "$sha")" == "$context_key" &&
           "$(jq -r '.release.draft' <<< "$payload_result")" == "$initial_draft" ]] || return 7
        _RF_PAYLOAD_ROOT="$root"; _RF_BUILD_MANIFEST="$build_manifest"; _RF_BUILD_PLAN="$upload_plan"
        _RF_PAYLOAD_ASSETS=$(jq -cS '.assets' <<< "$payload_result") || return 1
        saved=$(jq -cS '.payload_verification.assets // null' <<< "$state") || return 1
        [[ "$saved" == null || "$saved" == "$_RF_PAYLOAD_ASSETS" ]] || return 7
        state=$(_rf_set_json payload_verification "$payload_result" <<< "$state") || return 1
        oldhash=$(_rf_save "$file" "$state" "$oldhash" "$work" "$plan") || return $?
    fi
    if [[ "$require_signatures" == true ]]; then
        _rf_integrity_inputs_gate "$work" || return $?
        saved=$(jq -cS '.integrity_verification // null' <<< "$state") || return 1
        if [[ "$saved" != null ]]; then
            integrity_key=$(_rf_integrity_key "$saved" "$repo" "$tag" "$sha" "$integrity_token" \
                "$integrity_hash" "$integrity_selection" "$integrity_documents") || return 7
            _RF_INTEGRITY_ASSETS=$(jq -cS '.assets' <<< "$integrity_key") || return 1
            selected_inventory=$(_sbr_inventory "$repo" "$(jq -r '.release.id' <<< "$context")" "$work") || return $?
            _rf_integrity_assets_gate "$selected_inventory" || return $?
        fi
        integrity_snapshot=$(_rf_integrity_snapshot "$integrity_dir" "$integrity_documents" "$work") || return $?
        _rf_integrity_inputs_gate "$work" || return $?
        if [[ "$prepared_signatures" == true ]]; then
            integrity_work=$(mktemp -d "$work/integrity-publish.XXXXXXXX") || return 1
            integrity_result=$(_ri_remote_publish "$root" "$integrity_snapshot" "$integrity_selection" \
                "$repo" "$tag" "$sha" "$integrity_token" "$integrity_work") || return $?
        else
            integrity_result=$(release_publish_integrity "$root" --build-manifest "$build_snapshot" \
                --repo "$repo" --tag "$tag" --sha "$sha" --public-key "$public_snapshot" \
                --output-dir "$integrity_snapshot" --manifest-sha256 "$integrity_hash") || return $?
        fi
        _rf_integrity_inputs_gate "$work" || return $?
        integrity_key=$(_rf_integrity_key "$integrity_result" "$repo" "$tag" "$sha" "$integrity_token" \
            "$integrity_hash" "$integrity_selection" "$integrity_documents") || return 7
        [[ "$(jq -cS '.context' <<< "$integrity_key")" == "$context_key" &&
           "$(jq -r '.release.draft' <<< "$integrity_result")" == "$initial_draft" ]] || return 7
        saved=$(jq -cS '.integrity_verification // null' <<< "$state") || return 1
        if [[ "$saved" != null ]]; then
            [[ "$(_rf_integrity_key "$saved" "$repo" "$tag" "$sha" "$integrity_token" \
                "$integrity_hash" "$integrity_selection" "$integrity_documents")" == "$integrity_key" ]] || return 7
        fi
        _RF_INTEGRITY_ASSETS=$(jq -cS '.assets' <<< "$integrity_key") || return 1
        state=$(_rf_set_json integrity_verification "$integrity_result" <<< "$state") || return 1
        oldhash=$(_rf_save "$file" "$state" "$oldhash" "$work" "$plan") || return $?
    fi
    if [[ "$require_provenance" == true ]]; then
        _rf_integrity_inputs_gate "$work" || return $?
        saved=$(jq -cS '.provenance_verification // null' <<< "$state") || return 1
        if [[ "$saved" != null ]]; then
            _RF_PROVENANCE_KEY=$(_rf_provenance_key "$saved" "$repo" "$tag" "$sha" \
                "$provenance_policy" "$provenance_documents") || return 7
            selected_inventory=$(_sbr_inventory "$repo" "$(jq -r .release.id <<< "$context")" "$work") || return $?
            _rf_provenance_assets_gate "$selected_inventory" || return $?
        fi
        result=$(slsa_publish_release "$provenance_file" "$root" "${provenance_args[@]}") || return $?
        provenance_result=$(jq -ecsS 'if length==1 and (.[0]|.kind=="dsr-slsa-publication" and
            .status=="verified" and .dry_run==false) then .[0].verification else error("invalid provenance publication") end' \
            <<< "$result") || return 7
        provenance_key=$(_rf_provenance_key "$provenance_result" "$repo" "$tag" "$sha" \
            "$provenance_policy" "$provenance_documents") || return 7
        [[ "$(jq -cS .context <<< "$provenance_key")" == "$context_key" &&
           "$(jq -r .release.draft <<< "$provenance_result")" == "$initial_draft" &&
           ( -z "$_RF_PROVENANCE_KEY" || "$_RF_PROVENANCE_KEY" == "$provenance_key" ) ]] || return 7
        _RF_PROVENANCE_KEY="$provenance_key"
        _rf_integrity_inputs_gate "$work" || return $?
        state=$(_rf_set_json provenance_verification "$provenance_result" <<< "$state") || return 1
        oldhash=$(_rf_save "$file" "$state" "$oldhash" "$work" "$plan") || return $?
    fi
    case "$format" in spdx) manifest_name=sbom-manifest.spdx.json ;; *) manifest_name=sbom-manifest.cdx.json ;; esac
    manifest="$output_dir/$manifest_name"
    # This API reuses verified completed inventories without requiring Syft.
    sbom_generate_artifacts "$root" --format "$format" --output-dir "$output_dir" \
        ${sbom_selection_args[@]+"${sbom_selection_args[@]}"} > "$work/scan.out" || return $?
    _rf_payload_gate "$manifest" "$work" || return $?
    _rf_integrity_local_gate "$manifest" "$work" || return $?
    pin=$(_rf_hash "$manifest") || return $?
    saved=$(jq -r '.manifest_sha256 // ""' <<< "$state") || return 1
    [[ -z "$saved" || "$saved" == "$pin" ]] || { _rf_log 'Local SBOM inventory changed for this release'; return 2; }
    if [[ "$(jq -r '.verification != null' <<< "$state")" == true ]]; then
        bound=$(_rf_evidence_key "$(jq -c '.verification' <<< "$state")" "$repo" "$tag" "$sha" "$format" "$pin" "$manifest_name") || return 2
        [[ "$(jq -cS '{repository,release,tag_commit}' <<< "$bound")" == "$context_key" ]] || return 2
    fi
    state=$(jq -cS --arg sha "$pin" '.manifest_sha256=$sha' <<< "$state") || return 1
    oldhash=$(_rf_save "$file" "$state" "$oldhash" "$work" "$plan") || return $?
    observed_context=$(_sbr_context "$repo" "$tag" "$work") || return $?
    [[ "$observed_context" == "$context" ]] || { _rf_log 'Release changed before SBOM publication'; return 7; }
    if [[ "$require_signatures" == true ]]; then
        local integrity_inventory
        integrity_inventory=$(_sbr_inventory "$repo" "$(jq -r '.release.id' <<< "$context")" "$work") || return $?
        _rf_integrity_assets_gate "$integrity_inventory" || return $?
    fi
    result=$(sbom_publish_artifacts "$root" --repo "$repo" --tag "$tag" --format "$format" \
        --output-dir "$output_dir" ${sbom_selection_args[@]+"${sbom_selection_args[@]}"}) || return $?
    jq -es 'length==1 and (.[0]|.kind=="dsr-sbom-publication" and .status=="verified" and .dry_run==false)' <<< "$result" >/dev/null || return 7
    verification=$(sbom_verify_release --repo "$repo" --tag "$tag" --format "$format" --manifest-sha256 "$pin") || return $?
    evidence=$(_rf_evidence_key "$verification" "$repo" "$tag" "$sha" "$format" "$pin" "$manifest_name") || return 7
    [[ "$(jq -cS '{repository,release,tag_commit}' <<< "$evidence")" == "$context_key" &&
       ( -z "$bound" || "$bound" == "$evidence" ) &&
       "$(jq -r '.release.draft' <<< "$verification")" == "$initial_draft" ]] || {
        _rf_log 'Verified release differs from the frozen finalization plan'; return 7;
    }
    if [[ "$require_provenance" == true ]]; then
        provenance_result=$(_rf_provenance_verify "$repo" "$tag" "$sha" "$provenance_policy" "$provenance_documents" \
            "$provenance_key" "$initial_draft" "$evidence" "${provenance_args[@]}") || return $?
        state=$(_rf_set_json provenance_verification "$provenance_result" <<< "$state") || return 1
    fi
    state=$(_rf_set_json verification "$verification" <<< "$state") || return 1
    state=$(jq -cS 'if .phase=="published" then . else .phase="evidence_ready" end' <<< "$state") || return 1
    oldhash=$(_rf_save "$file" "$state" "$oldhash" "$work" "$plan") || return $?
    if [[ -n "$selected" ]]; then
        payload=$(jq -nc --arg tool "$tool" --arg tag "$tag" --arg sha "$sha" --arg run "$dispatch_run" \
            --slurpfile evidence_docs /dev/fd/3 --slurpfile integrity_docs /dev/fd/4 --slurpfile provenance_docs /dev/fd/5 '
            def one: if length==1 then .[0] else error("expected one downstream evidence document") end;
            ($evidence_docs|one) as $evidence|($integrity_docs|one) as $integrity|($provenance_docs|one) as $provenance|
            {tool:$tool,version:$tag,sha:$sha,run_id:$run,
             release_evidence:($evidence|{repository_id:.repository.id,release_id:.release.id,
                 format,manifest,artifact_count,asset_inventory_sha256,verification_policy})} |
            if $integrity==null then . else
                .release_evidence.integrity=($integrity|{verification_policy,public_key,manifest}) end |
            if $provenance==null then . else
                .release_evidence.provenance=($provenance|del(.context)) end' \
            3<<< "$evidence" 4<<< "$integrity_key" 5<<< "$provenance_key") || return 1
        dispatch_plan=$(_dp_release_plan "${repo,,}" "$selected" "$payload" "$dispatch_event") || return $?
        _rf_dispatch_preflight "$dispatch_plan" "$dispatch_root" || return $?
    fi
    _rf_gate "$repo" "$tag" "$sha" "$evidence" "$initial_draft" "$manifest" "$work" || return $?
    local promotion_attempted=false promotion_rc=0 status=ready
    if [[ "$initial_draft" == true && "$promote" == true ]]; then
        state=$(jq -cS --argjson latest "$_RF_MAKE_LATEST" '
            .promotion_attempts+=1 | .promotion_make_latest=$latest | .phase="promoting"' <<< "$state") || return 1
        oldhash=$(_rf_save "$file" "$state" "$oldhash" "$work" "$plan") || return $?
        # Saving intent can fail; no public mutation precedes that durable record.
        sbom_verify_artifacts "$root" --format "$format" --output-dir "$output_dir" \
            ${sbom_selection_args[@]+"${sbom_selection_args[@]}"} >/dev/null || return $?
        _rf_gate "$repo" "$tag" "$sha" "$evidence" true "$manifest" "$work" || return $?
        promotion_attempted=true
        _rf_promote "$repo" "$(jq -r '.release.id' <<< "$verification")" "$work" "$_RF_MAKE_LATEST" || promotion_rc=$?
        if _gh_operation_interrupted "$promotion_rc"; then
            _rf_log "Draft promotion interrupted (exit $promotion_rc); explicit recovery is required"
            return 5
        fi
        # Reconcile a lost PATCH acknowledgement by reading actual state, not by
        # replaying the PATCH. The same verification runs after a process restart.
        verification=$(sbom_verify_release --repo "$repo" --tag "$tag" --format "$format" --manifest-sha256 "$pin") || return $?
        [[ "$(_rf_evidence_key "$verification" "$repo" "$tag" "$sha" "$format" "$pin" "$manifest_name")" == "$evidence" &&
           "$(jq -r '.release.draft' <<< "$verification")" == false ]] || {
            _rf_log 'Promotion did not yield the expected published release; retry rechecks remote state'; return 7;
        }
        initial_draft=false
    fi
    if [[ "$require_signatures" == true ]]; then
        # Independently authenticate the final remote bytes again after SBOM
        # publication and any draft promotion, then pin the same verified IDs
        # throughout downstream handoff. No fallback to unsigned completion.
        integrity_result=$(release_verify_remote_integrity --repo "$repo" --tag "$tag" --sha "$sha" \
            --public-key "$public_snapshot" --manifest-sha256 "$integrity_hash") || return $?
        [[ "$(_rf_integrity_key "$integrity_result" "$repo" "$tag" "$sha" "$integrity_token" \
            "$integrity_hash" "$integrity_selection" "$integrity_documents")" == "$integrity_key" &&
           "$(jq -r '.release.draft' <<< "$integrity_result")" == "$initial_draft" ]] || return 7
        state=$(_rf_set_json integrity_verification "$integrity_result" <<< "$state") || return 1
        oldhash=$(_rf_save "$file" "$state" "$oldhash" "$work" "$plan") || return $?
    fi
    if [[ "$require_provenance" == true ]]; then
        provenance_result=$(_rf_provenance_verify "$repo" "$tag" "$sha" "$provenance_policy" "$provenance_documents" \
            "$provenance_key" "$initial_draft" "$evidence" "${provenance_args[@]}") || return $?
        state=$(_rf_set_json provenance_verification "$provenance_result" <<< "$state") || return 1
        oldhash=$(_rf_save "$file" "$state" "$oldhash" "$work" "$plan") || return $?
    fi
    sbom_verify_artifacts "$root" --format "$format" --output-dir "$output_dir" \
        ${sbom_selection_args[@]+"${sbom_selection_args[@]}"} >/dev/null || return $?
    _rf_gate "$repo" "$tag" "$sha" "$evidence" "$initial_draft" "$manifest" "$work" || return $?
    if [[ "$initial_draft" == false ]]; then
        status=published
        state=$(_rf_set_json verification "$verification" <<< "$state") || return 1
        state=$(jq -cS '.phase="published"' <<< "$state") || return 1
        oldhash=$(_rf_save "$file" "$state" "$oldhash" "$work" "$plan") || return $?
    fi
    [[ "$(_rf_hash "$file")" == "$oldhash" ]] || return 2
    if [[ -n "$selected" ]]; then
        # Published evidence and local state remain pinned for the entire fan-out.
        local _RF_GUARD_REPO="$repo" _RF_GUARD_TAG="$tag" _RF_GUARD_SHA="$sha" _RF_GUARD_EVIDENCE="$evidence"
        local _RF_GUARD_MANIFEST="$manifest" _RF_GUARD_WORK="$work" _RF_GUARD_STATE="$file" _RF_GUARD_STATE_HASH="$oldhash"
        [[ "$initial_draft" == false ]] || return 7
        dispatch_result=$(_dp_release_outbox "$dispatch_plan" "$dispatch_root" "$retry_uncertain" false _rf_dispatch_guard) || dispatch_rc=$?
        if ! jq -e -s --argjson rc "$dispatch_rc" 'length==1 and (.[0]|.exit_code==$rc and
            (.status=="accepted" or .status=="incomplete") and (.results|type=="array"))' <<< "$dispatch_result" >/dev/null 2>&1; then
            dispatch_result=null
            ((dispatch_rc != 0)) || dispatch_rc=1
        fi
        if ((dispatch_rc == 0)); then _rf_dispatch_guard || dispatch_rc=$?; fi
        if ((dispatch_rc == 0)); then status=complete; else status=incomplete; fi
    fi
    local final_result
    final_result=$(jq -nc --arg status "$status" --arg file "$file" \
        --arg receipt "$receipt_pin" --argjson attempted "$promotion_attempted" --argjson latest "$_RF_MAKE_LATEST" --argjson rc "$promotion_rc" --argjson exit_code "$dispatch_rc" \
        '{kind:"dsr-release-finalization-result",status:$status,exit_code:$exit_code,dry_run:false,
          state_file:$file,promotion_attempted:$attempted,promotion_transport_exit_code:$rc} |
          if $latest then .+{make_latest:true} else . end |
          if $receipt=="" then . else .+{prepared_receipt_sha256:$receipt} end') || return 1
    final_result=$(_rf_set_json verification "$verification" <<< "$final_result") || return 1
    final_result=$(_rf_set_json dispatch "$dispatch_result" <<< "$final_result") || return 1
    final_result=$(_rf_set_json payloads "$payload_result" <<< "$final_result") || return 1
    final_result=$(_rf_set_json integrity "$integrity_result" <<< "$final_result") || return 1
    final_result=$(_rf_set_json preparation "$preparation_result" <<< "$final_result") || return 1
    if [[ "$provenance_result" != null ]]; then
        final_result=$(_rf_set_json provenance "$provenance_result" <<< "$final_result") || return 1
    fi
    if [[ "$update_formulas" == true && "$dispatch_rc" == 0 ]]; then
        printf '%s\n' "$final_result" > "$work/publication.json" || return 1
        jq -nc --arg repo "$repo" --arg tag "$tag" --arg sha "$sha" --arg tool "$authenticated_tool" \
            '{repo:$repo,tag:$tag,source_sha:$sha,tool:$tool}' > "$work/formulas-identity.json" || return 1
        _rf_finish_formula_delivery "$work/publication.json" "$session" "$work/formulas-identity.json" \
            "$formula_selection" "$expected_build_pin" "$final_result"
        return $?
    fi
    printf '%s\n' "$final_result" || return 1
    return "$dispatch_rc"
}

# Exactly one result even on failure, preserving the process exit. No live API
# response body or token is included in diagnostics.
_rf_result() {
    local _rf_result_stage="$1" _rf_result_grace="$2" _rf_result_writer="$3"
    shift 3
    local _rf_result_work _rf_result_rc=0 _rf_result_error='' _rf_result_start=$SECONDS
    local _rf_result_traps _rf_result_cancelled=false _rf_result_child_finished=false _rf_result_emit=0
    command -v jq >/dev/null || return 3
    _rf_result_work=$(mktemp -d "${TMPDIR:-/tmp}/dsr-finalize-result.XXXXXXXX") || return 1
    _rf_result_traps=$(trap -p HUP INT TERM PIPE)
    trap '_rf_result_cancelled=true' HUP INT TERM PIPE
    _rf_run_owned "$_rf_result_grace" "$@" > "$_rf_result_work/result.json" 2> "$_rf_result_work/diagnostics" || _rf_result_rc=$?
    if $_rf_result_cancelled; then _rf_result_rc=5; fi
    # A package adapter can time out after the release is published. Preserve
    # its bound recovery receipt only if the supervised worker finished; all
    # other exits with code 5 keep the ordinary cancellation response.
    if ((_rf_result_rc == 5)) && { ! $_rf_result_child_finished || ! jq -es '
        length==1 and (.[0]|.kind=="dsr-release-finalization-result" and .exit_code==5 and
            .dry_run==false and .status=="incomplete" and (.publication_status=="published" or .publication_status=="complete") and
            .verification.release.draft==false and (.formulas|.status=="interrupted" and .exit_code==5 and
                (.publication_receipt|type=="string" and length>0) and
                (.publication_receipt_sha256|type=="string" and test("\\A[0-9a-f]{64}\\z"))))
    ' "$_rf_result_work/result.json" >/dev/null 2>&1; }; then
        _rf_result_cancelled=true
    fi
    if ((_rf_result_rc == 0)) &&
       ! jq -e -s 'length==1 and (.[0]|.kind=="dsr-release-finalization-result" and .exit_code==0)' \
           "$_rf_result_work/result.json" >/dev/null 2>&1; then
        if [[ -n "$_rf_result_stage" ]]; then _rf_result_rc=7; else _rf_result_rc=1; fi
    fi
    _rf_result_error=$(head -c 8192 "$_rf_result_work/diagnostics") || _rf_result_rc=1
    [[ -n "$_rf_result_error" ]] || _rf_result_error="Release finalization failed (exit $_rf_result_rc)"
    if jq -e -s --argjson rc "$_rf_result_rc" 'length==1 and (.[0]|.kind=="dsr-release-finalization-result" and .exit_code==$rc)' \
        "$_rf_result_work/result.json" >/dev/null 2>&1; then
        if [[ -n "$_rf_result_stage" ]]; then
            cat "$_rf_result_work/result.json" > "$_rf_result_work/envelope" || _rf_result_emit=$?
        else
            jq -c --arg error "$_rf_result_error" --argjson rc "$_rf_result_rc" --argjson duration "$((SECONDS-_rf_result_start))" \
                '.+{duration_seconds:$duration} | if $rc==0 then . else .+{error:$error} end' \
                "$_rf_result_work/result.json" > "$_rf_result_work/envelope" || _rf_result_emit=$?
        fi
    else
        jq -nc --arg error "$_rf_result_error" --argjson rc "$_rf_result_rc" --argjson duration "$((SECONDS-_rf_result_start))" \
            --arg stage "$_rf_result_stage" \
            '{kind:"dsr-release-finalization-result",status:"error",exit_code:$rc,error:$error,duration_seconds:$duration} |
             if $stage=="" then . else .+{stage:$stage} end' > "$_rf_result_work/envelope" || _rf_result_emit=$?
    fi
    # Formatting the public receipt may take more than one subprocess. Keep
    # its bytes private until signals observed during formatting are resolved.
    if ! $_rf_result_cancelled && ((_rf_result_emit == 0)); then
        "$_rf_result_writer" "$_rf_result_work/envelope" > "$_rf_result_work/response" || _rf_result_emit=$?
    fi
    trap '' HUP INT TERM PIPE
    if $_rf_result_cancelled; then
        _rf_result_rc=5
        _rf_result_emit=0
        jq -nc --argjson duration "$((SECONDS-_rf_result_start))" --arg stage "$_rf_result_stage" \
            '{kind:"dsr-release-finalization-result",status:"error",exit_code:5,error:"Release finalization interrupted",duration_seconds:$duration} |
             if $stage=="" then . else .+{stage:$stage} end' > "$_rf_result_work/envelope" || _rf_result_emit=$?
        if ((_rf_result_emit == 0)); then
            "$_rf_result_writer" "$_rf_result_work/envelope" > "$_rf_result_work/response" || _rf_result_emit=$?
        fi
    fi
    if ((_rf_result_emit == 0)); then
        cat "$_rf_result_work/response" || _rf_result_emit=$?
    fi
    rm -rf -- "$_rf_result_work"
    trap - HUP INT TERM PIPE
    eval "$_rf_result_traps"
    ((_rf_result_emit == 0)) || return 1
    return "$_rf_result_rc"
}

release_finalize() { _rf_result '' 8 cat _rf_execute "$@"; }

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    case "${1:-}" in
        --help|-h|'')
            printf '%s\n' 'Usage: bash src/release_finalize.sh ARTIFACTS --repo OWNER/REPO --tag vVERSION --sha COMMIT' \
                'Options: --promote [--make-latest] --format spdx|cyclonedx --output-dir DIR --state-dir DIR --dry-run' \
                'Draft creation: --create-draft --upload-payloads --build-manifest FILE [--release-name TITLE] [--release-notes-file FILE] [--prerelease] [--retry-creation]' \
                'Payloads: --upload-payloads --build-manifest FILE (resumable uploads to an existing draft)' \
                'Manifest identity: --build-manifest-sha256 HEX pins the exact selected build-manifest bytes.' \
                'Signatures: --require-signatures --build-manifest FILE --public-key FILE [--secret-key FILE] [--integrity-dir DIR]' \
                'Provenance: --require-provenance --provenance-builder ID (requires a signature policy and build manifest)' \
                'Local signing: --prepare-signatures-only --integrity-dir DIR --build-manifest FILE --public-key FILE [--secret-key FILE]' \
                'Prepared only: --prepared-signatures --integrity-dir DIR --public-key FILE (never signs; build manifest optional unless uploading)' \
                'Prepared publisher package delivery: --prepared-receipt FILE --receipt-sha256 HEX --update-formulas' \
                'Handoff: --tool NAME --dispatch-repos OWNER/A,OWNER/B [--dispatch-event NAME] [--dispatch-run-id ID] [--dispatch-state-dir DIR] [--retry-uncertain]' \
                'Interactive terminals require Python 3 to preserve signing prompts and terminal ownership.' \
                'Default: attach and verify SBOMs, retaining draft mode. --promote explicitly publishes the draft.' \
                'Without --upload-payloads, payloads must already exist. Signatures require explicit policy; no build-provenance claim.' ;;
        *) release_finalize "$@"; exit $? ;;
    esac
fi
