# dsr CLI Contract

**Version:** 1.0.0
**Status:** Draft

This document defines the authoritative contract for the `dsr` (Doodlestein Self-Releaser) CLI tool. All subcommands MUST adhere to these specifications.

---

## Purpose

`dsr` is a fallback release infrastructure for when GitHub Actions is throttled (>10 min queue time). It:
- Detects GH Actions throttling via queue time monitoring
- Triggers local builds using `nektos/act` (reusing exact GH Actions YAML)
- Distributes builds across Linux (trj), macOS (mmini), Windows (wlap)
- Generates smart curl-bash installers with staleness detection
- Signs artifacts with minisign and generates SBOMs

---

## Global Flags

These flags apply to ALL subcommands:

| Flag | Short | Type | Default | Description |
|------|-------|------|---------|-------------|
| `--json` | `-j` | bool | false | Machine-readable JSON output only |
| `--non-interactive` | `-y` | bool | false | Disable all prompts (CI mode) |
| `--dry-run` | `-n` | bool | false | Show planned actions without executing |
| `--verbose` | `-v` | bool | false | Enable verbose logging |
| `--quiet` | `-q` | bool | false | Suppress non-error output |
| `--log-level` | | string | "info" | debug\|info\|warn\|error |
| `--config` | `-c` | path | ~/.config/dsr/config.yaml | Config file path |
| `--state-dir` | | path | ~/.local/state/dsr | State directory |
| `--cache-dir` | | path | ~/.cache/dsr | Cache directory |
| `--no-color` | | bool | false | Disable ANSI colors |

### Flag Precedence

1. CLI flags (highest)
2. Environment variables (`DSR_*`)
3. Config file
4. Defaults (lowest)

---

## Exit Codes

Exit codes are semantic and MUST be consistent across all commands:

| Code | Name | Meaning | Recovery |
|------|------|---------|----------|
| `0` | SUCCESS | Operation completed successfully | None needed |
| `1` | PARTIAL_FAILURE | Some targets/repos failed | Check per-target errors |
| `2` | CONFLICT | Blocked by pending run/lock | Wait or force with `--force` |
| `3` | DEPENDENCY_ERROR | Missing gh auth, docker, ssh, etc. | Run `dsr doctor` |
| `4` | INVALID_ARGS | Bad CLI options or config | Check help/docs |
| `5` | INTERRUPTED | User abort (Ctrl+C) or timeout | Retry operation |
| `6` | BUILD_FAILED | Build/compilation error | Check build logs |
| `7` | RELEASE_FAILED | Upload/signing failed | Check credentials |
| `8` | NETWORK_ERROR | Network connectivity issue | Check connection |

### Exit Code Usage

Release authentication is a terminal admission step for ordinary publication,
strict draft finalization, source-only releases, verification and repair,
package-manager updates, and repository metadata synchronization. Only an
unavailable or unauthenticated `gh` CLI result permits selected-token fallback.
Cancellation returns `5`, an expired credential deadline returns `8`, invalid
`GH_API_TIMEOUT` returns `4` before credentials are read, and other authentication
refusals return `3`. These failures stop the command before release, package, or
registry mutation. Existing credential-selection precedence is unchanged.

```bash
dsr build --repo ntm
case $? in
  0) echo "Success" ;;
  1) echo "Partial failure - check errors" ;;
  3) echo "Missing dependency - run: dsr doctor" ;;
  *) echo "Failed with code $?" ;;
esac
```

---

## Stream Separation

CRITICAL: All dsr commands MUST follow strict stream separation.

| Stream | Content | When |
|--------|---------|------|
| **stdout** | JSON data OR paths only | Always |
| **stderr** | Human-readable logs, progress, errors | Always |

### Rules

1. **Never mix** human output with data on stdout
2. **`--json` mode**: stdout = pure JSON, stderr = empty (unless error)
3. **Default mode**: stdout = paths/IDs, stderr = pretty output
4. **Errors**: Always to stderr with structured format

### Example

```bash
# Default mode
$ dsr build --repo ntm
Building ntm for linux/amd64...       # stderr
Compiling v1.2.3...                   # stderr
/tmp/dsr/artifacts/ntm-linux-amd64    # stdout (path only)

# JSON mode
$ dsr build --repo ntm --json 2>/dev/null
{"command":"build","status":"success",...}
```

---

## JSON Output Schema

All `--json` output MUST follow this envelope:

```json
{
  "command": "string",           // Subcommand name (build, release, check, etc.)
  "status": "success|partial|error",
  "exit_code": 0,
  "run_id": "uuid",              // Unique run identifier
  "started_at": "ISO8601",
  "completed_at": "ISO8601",
  "duration_ms": 12345,
  "tool": "dsr",
  "version": "1.0.0",
  "schema_version": "1.0.0",

  "artifacts": [                 // For build/release commands
    {
      "name": "ntm-linux-amd64",
      "path": "/tmp/dsr/artifacts/ntm-linux-amd64",
      "target": "linux/amd64",
      "sha256": "abc123...",
      "size_bytes": 12345678,
      "signed": true
    }
  ],

  "warnings": [
    {"code": "W001", "message": "..."}
  ],
  "errors": [
    {"code": "E001", "message": "...", "target": "linux/arm64"}
  ],

  "details": {}                  // Command-specific payload
}
```

### Required Fields

Every JSON response MUST include:
- `command`
- `status`
- `exit_code`
- `run_id`
- `started_at`
- `duration_ms`
- `tool`
- `version`

Recommended (additive, backwards compatible):
- `schema_version`

### Details Payload

The `details` field contains command-specific data:

#### `dsr check` details

If reading the configured threshold fails before checking repositories, the
error details instead contain `stage: "config"`, `config_file`, `error` and
structured `errors`. The result omits `threshold_seconds`, `repos_checked`,
`throttled` and `healthy`, since none has been resolved or checked. Its exit
code is 3 for missing dependencies or 4 for invalid configuration.

```json
{
  "details": {
    "repos_checked": ["ntm", "bv", "cass"],
    "threshold_seconds": 600,
    "throttled": [
      {
        "repo": "ntm",
        "workflow": "release.yml",
        "run_id": 12345,
        "queue_time_seconds": 720,
        "threshold_seconds": 600
      }
    ],
    "healthy": ["bv", "cass"]
  }
}
```

#### `dsr build` details
```json
{
  "details": {
    "repo": "ntm",
    "version": "v1.2.3",
    "targets": [
      {
        "platform": "linux/amd64",
        "host": "trj",
        "method": "act",
        "workflow": ".github/workflows/release.yml",
        "job": "build-linux",
        "duration_ms": 45000,
        "status": "success"
      }
    ],
    "manifest_path": "/tmp/dsr/manifests/ntm-v1.2.3.json"
  }
}
```

#### `dsr release` details
```json
{
  "details": {
    "repo": "ntm",
    "version": "v1.2.3",
    "tag": "v1.2.3",
    "release_url": "https://github.com/owner/ntm/releases/tag/v1.2.3",
    "draft": true,
    "create_response": "/private/state/dsr/releases/dsr-create-custody.ABCDEF12/dsr-api-response.GHIJKLMN",
    "finalization_tmpdir": "/private/state/dsr/releases/dsr-create-custody.ABCDEF12",
    "artifacts_dir": "/srv/releases/ntm-v1.2.3",
    "assets_uploaded": [
      {
        "name": "ntm-linux-amd64.tar.gz",
        "size_bytes": 12345,
        "content_type": "application/gzip",
        "status": "uploaded",
        "download_url": "https://github.com/owner/ntm/releases/download/v1.2.3/ntm-linux-amd64.tar.gz"
      }
    ]
  }
}
```

Strict draft creation preserves the original successful POST response and its
frozen signed asset plan in an owner-only child of `$DSR_STATE_DIR/releases`.
This custody does not depend on the caller's temporary directory surviving a
reboot or cleanup. A missing state parent is created privately; a linked,
foreign-owned, or group/world-writable release-state directory is refused before
POST. Allocation failure never falls back to temporary storage. Strict fallback
keeps its existing private child beneath the build-bound publication handoff.
Pass
`details.create_response` to `dsr release finalize` and set `TMPDIR` to
`details.finalization_tmpdir`. Pass `--artifacts` with `details.artifacts_dir`
when the producer used a custom output directory. Finalization resolves that
existing directory to its physical path once, then repeats the same signed
artifact, source, contract, tag, and creation-custody checks against it. Without
`--artifacts`, it uses `$DSR_STATE_DIR/artifacts/<tool>-<tag>`.
`create_response` and `finalization_tmpdir` are null when this invocation has no
original creation custody; a later GET cannot replace that response. Asset
download URLs use the release tag and percent-encoded filenames; draft assets
remain subject to GitHub's draft access rules until publication.

#### `dsr fallback` details

`--prerelease` explicitly selects prerelease publication; version suffixes do
not select it implicitly. Plans and outcomes include boolean
`prerelease_requested` and `prerelease` fields. The first records whether the
flag was supplied; the second records the selected mode before publication and
the observed mode after success. Ordinary retries without the flag preserve
an existing release's mode. Explicit prerelease requests against existing
stable releases return exit 7 before asset upload. Public success requires a
boolean prerelease receipt consistent with the explicit selection.

Strict fallback binds the selected mode in its private publication intent,
checks it against the original draft creation response, and verifies it again
in the final public receipt. `--resume=RUN_UUID` must repeat the original
`--prerelease` selection. A changed choice or older intent without the field
returns exit 4 before recovery uploads. Older custody remains available to the
existing explicit `dsr release finalize --create-response ...` path.
Success:
```json
{
  "details": {
    "repo": "ntm",
    "version": "v1.2.3",
    "steps": [
      {"command": "check", "status": "success", "exit_code": 0, "run_id": "uuid-1", "duration_ms": 1200},
      {"command": "build", "status": "success", "exit_code": 0, "run_id": "uuid-2", "duration_ms": 45000},
      {"command": "release", "status": "success", "exit_code": 0, "run_id": "uuid-3", "duration_ms": 8000}
    ],
    "build_manifest": "/tmp/dsr/manifests/ntm-v1.2.3.json",
    "release_url": "https://github.com/owner/ntm/releases/tag/v1.2.3"
  }
}
```

Error:
```json
{
  "details": {
    "repo": "ntm",
    "version": "v1.2.3",
    "steps": [
      {"command": "check", "status": "success", "exit_code": 0, "run_id": "uuid-1", "duration_ms": 1200},
      {"command": "build", "status": "error", "exit_code": 6, "run_id": "uuid-2", "duration_ms": 45000, "error": "build failed"}
    ]
  }
}
```

#### `dsr status` details
Success:
```json
{
  "details": {
    "generated_at": "2026-01-30T15:00:00Z",
    "overall_status": "ok",
    "config": {"valid": true, "path": "~/.config/dsr/config.yaml", "schema_version": "1.0.0"},
    "hosts": [
      {"host": "trj", "status": "ok", "platform": "linux/amd64", "last_checked_at": "2026-01-30T14:59:30Z"},
      {"host": "mmini", "status": "warn", "platform": "darwin/arm64", "message": "ssh timeout"}
    ],
    "queue": {"throttled_count": 0, "threshold_seconds": 600},
    "last_run": {"command": "check", "status": "success", "exit_code": 0, "run_id": "uuid-1", "duration_ms": 1200}
  }
}
```

Error:
```json
{
  "details": {
    "generated_at": "2026-01-30T15:00:00Z",
    "overall_status": "error",
    "config": {"valid": false, "path": "~/.config/dsr/config.yaml"},
    "hosts": [{"host": "trj", "status": "error", "message": "disk full"}],
    "last_run": {"command": "build", "status": "error", "exit_code": 6, "run_id": "uuid-2", "duration_ms": 45000}
  }
}
```

#### `dsr report` details
Success:
```json
{
  "details": {
    "generated_at": "2026-01-30T15:00:00Z",
    "summary": {"runs_last_24h": 12, "failures_last_24h": 1, "throttled_repos": 0},
    "recent_runs": [
      {"repo": "ntm", "command": "build", "status": "success", "exit_code": 0, "duration_ms": 32000},
      {"repo": "bv", "command": "check", "status": "success", "exit_code": 0, "duration_ms": 900}
    ],
    "alerts": []
  }
}
```

Error:
```json
{
  "details": {
    "generated_at": "2026-01-30T15:00:00Z",
    "summary": {"runs_last_24h": 0, "failures_last_24h": 0, "throttled_repos": 0},
    "alerts": [{"code": "E060", "message": "report data unavailable"}]
  }
}
```

#### `dsr prune` details
Success:
```json
{
  "details": {
    "state_dir": "~/.local/state/dsr",
    "dry_run": true,
    "cutoff_days": 30,
    "pruned_count": 12,
    "bytes_freed": 104857600,
    "pruned_paths": [
      {"path": "~/.local/state/dsr/logs/2025-12-01/run.log", "size_bytes": 2048}
    ]
  }
}
```

Error:
```json
{
  "details": {
    "state_dir": "~/.local/state/dsr",
    "dry_run": true,
    "cutoff_days": 30,
    "pruned_count": 0,
    "bytes_freed": 0,
    "errors": [{"code": "E050", "message": "state directory not found"}]
  }
}
```

#### `dsr repos` details
Success:
```json
{
  "details": {
    "action": "list",
    "repos": [
      {"name": "ntm", "repo": "dicklesworthstone/ntm", "local_path": "/data/projects/ntm", "language": "go"}
    ]
  }
}
```

Error:
```json
{
  "details": {
    "action": "add",
    "repo": "dicklesworthstone/ntm",
    "errors": [{"code": "E052", "message": "repo already exists"}]
  }
}
```

#### `dsr config` details
Success:
```json
{
  "details": {
    "action": "migrate",
    "from_version": "0.9.0",
    "to_version": "1.0.0",
    "config_file": "~/.config/dsr/config.yaml",
    "backup_path": "~/.config/dsr/config.yaml.bak"
  }
}
```

Error:
```json
{
  "details": {
    "action": "validate",
    "config_file": "~/.config/dsr/config.yaml",
    "valid": false,
    "errors": [{"code": "E031", "message": "missing schema_version"}]
  }
}
```

---

## Subcommands

### `dsr check`

Detect throttled GitHub Actions runs.

```bash
dsr check [--repos <list>] [--threshold <seconds>] [--all]
```

| Flag | Default | Description |
|------|---------|-------------|
| `--repos` | all configured | Comma-separated repo list |
| `--threshold` | 600 | Queue time threshold (seconds) |
| `--all` | false | Check all workflows, not just releases |

A configured tool's `workflow` names its release workflow. The threshold
defaults to `threshold_seconds` (or `DSR_THRESHOLD`).

The check scans queued and in-progress runs separately and follows their
pages, rather than taking a sample of recent completed and active history.
Run IDs are deduplicated across the responses. A failed page, malformed
active-run timestamp, or incomplete listing at GitHub's filtered-result limit
makes that repository unreadable (`details.skipped`), never healthy. A known
throttled run in another successfully checked repository still takes exit-code
precedence over the unreadable repository.

A queued or in-progress run is not throttled solely because it is old. GitHub
can report a workflow as queued while some jobs are already executing. For
each candidate older than the threshold, DSR reads the complete job inventory
for that observed run attempt
(or explicitly requests the latest jobs if the attempt is unavailable).
Latest-job pagination requires every first-page job to identify the same
attempt; subsequent pages are pinned to it. Ambiguous attempts or missing
attempt evidence block pagination instead of combining separate reruns.
In a nonempty inventory, at least one job must be queued, every other job must be completed, and
the latest available run/job timestamp must exceed the threshold. Executing
jobs and approval-pending jobs suppress this automatic fallback decision.
Recent job creation or completion restarts the queue clock. Job inventories
that cannot be fully read within the 1,000-job safety bound, contain invalid
metadata, or disagree with the observed run/source/attempt are unreadable.
An empty complete inventory authorizes only an old queued workflow, never an
in-progress one. Only an explicitly observed first attempt may use workflow
creation time as its sole timing evidence; reruns and unknown attempts need a
current run-start or job-activity timestamp. Each aged queued candidate now
requires its own uncached job lookup before admission.
An unreadable job inventory excludes only that run: independently verified queued workflows and
independently verified stalled runs from the same complete active-run listing
remain actionable. Each unreadable run is reported in `details.skipped` with
its `repo`, `run_id`, and `reason`, and in the repository's `job_errors` array.
The repository is never listed as healthy while any inspected run is unreadable.
With no proven throttled run, inspection failures return exit 8; with a proven
throttled run, exit 1 permits the watcher to admit only the verified candidates.
An incomplete or malformed top-level active-run listing still excludes the
entire repository.
Explicit cancellation during authentication, run listing, or job inspection
aborts the entire check with exit 5, withdraws any previously observed fallback
candidates, and preserves the last completed check snapshot. Both continuous
and single-pass watchers stop on that cancellation without launching workers
or starting another poll. Workflow-read crashes and other signal-like adapter
exits also stop admission, including during pagination and revalidation of
retained pending or failed work. A successful-looking response body cannot
override the failed process status. Supervised read statuses 124, 125 and 137
remain unavailable reads (exit 8): the deadline supervisor also uses 137 for
forced termination, so that status does not identify cancellation. The direct
check child has no such supervisor; its signal-like exits, including 137,
stop the watcher with exit 5.

Repository selection and final result assembly must also complete before a poll
can authorize fallback. An interrupted parser returns exit 5 with empty
`throttled` and `healthy` arrays and preserves the previous completed snapshot.
Ordinary selection failures return 4; ordinary response or snapshot serialization
failures return 8. The JSON response is prepared before the completed snapshot
is replaced, so a failed final parser cannot leave a successful observation.

With `--startup-failures`, `dsr check` also searches runs created during
the last hour. `details.startup_failures` lists tagged runs whose latest
observed result for that workflow, event and tag is GitHub's
`startup_failure` conclusion. An active run for the same route withholds
this result. A discovered startup failure produces exit 1 and leaves the
queue counts unchanged.

Each throttled row includes `queue_reason: "workflow_queue"` for a queued
workflow with a complete empty job inventory, or `queue_reason: "job_queue"`
for stalled job dispatch in either workflow status. The latter
also includes the nonempty `queued_job_ids` array and measures
`queue_time_seconds` from the latest available activity.

**Exit codes:**
- `0`: No throttling detected
- `1`: Throttling detected (triggers fallback recommendation)
- `3`: gh auth missing
- `4`: Invalid request deadline configuration
- `5`: Authentication or workflow inspection interrupted
- `8`: GitHub API error for a repo (listed in `details.skipped`), with no throttling seen elsewhere

Authentication preflight is bounded by `GH_API_TIMEOUT` (60 seconds by default).
A stalled credential helper returns exit 8; interruption returns exit 5 without
trying another authentication transport. Each subsequent GitHub API attempt
has the same deadline, covering authentication, token lookup, and the request.

---

### `dsr watch`

Continuous monitoring daemon.

```bash
dsr watch [--interval <seconds>] [--auto-fallback] [--draft] [--prerelease] [--notify <method>]
          [--max-concurrent <N>] [--parallel[=N] | --jobs <N>] [--daemon]
          [--update-formulas] [--verify-upgrade]
          [--verify-upgrade-host <names> | --verify-upgrade-all-hosts]
          [--verify-upgrade-platform <targets>]
dsr watch --status
dsr watch --stop
```

| Flag | Default | Description |
|------|---------|-------------|
| `--interval` | 60 | Check interval in seconds |
| `--auto-fallback` | false | Auto-trigger fallback on throttle |
| `--draft` | false | Stage verified releases for review and retain that visibility on retry |
| `--prerelease` | false | Publish automatic fallbacks as prereleases; retain that choice across retries |
| `--update-formulas` | false | Deliver configured Homebrew/Scoop updates after verified public publication |
| `--verify-upgrade` | false | Run the local updater check after verified public publication |
| `--verify-upgrade-host <names>` | none | Select configured hosts, comma-separated; implies verification |
| `--verify-upgrade-platform <targets>` | none | Select configured platforms, comma-separated; implies verification |
| `--verify-upgrade-all-hosts` | false | Select every enabled configured host; implies verification |
| `--max-attempts` | 3 | Maximum attempts per observed run, from 1 through 10 |
| `--retry-delay` | 60 | Initial retry cooldown in seconds, from 1 through 3600 |
| `--max-concurrent` | 2 | Active watcher fallback pipelines, from 1 through 32 |
| `--parallel`, `-p` | false | Concurrent target builds within each fallback; bare flag uses `DSR_BUILD_PARALLELISM` or 2 |
| `--parallel=N`, `--jobs N` | 1 | Explicit target concurrency per fallback, from 1 through 32 |
| `--once` | false | Check once using the same exclusive lock and recovery journal |
| `--daemon`, `-d` | false | Start a detached watcher and wait for startup admission |
| `--status` | false | Inspect the owned background watcher without polling GitHub |
| `--stop` | false | Stop the owned watcher while preserving already started fallback workers |
| `--notify` | none | Notification: slack\|discord\|desktop\|none |

Daemon startup uses the same option validation, preflight and exclusive
`watch.lock` admission as foreground monitoring. A successful launch detaches
terminal input and output and retains an ongoing log. The launcher cannot report
success before the watcher is admitted. Preflight, lock and recovery-journal
refusals withhold polling and automatic fallback. Status and stop controls
operate locally without running GitHub authentication or the normal monitoring
preflight.

Daemon controls require Python 3 and Unix named pipes. A private supervisor
owns the actual watcher child and authenticates control requests; a recorded PID
alone cannot authorize signalling a process. Stop and supervisor loss also drain
retained-run recovery requests, including their credential checks, retries and
transport descendants, before releasing watcher custody. Recovery requests use
the same API retry and deadline policy as foreground monitoring.

Notifications emitted while monitoring remain under that supervisor's lifetime.
Their delivery descendants are drained on stop or supervisor loss, while normal
channel failures remain best-effort. Managed delivery preserves the resolved
configuration paths, configured webhook credentials and secret redaction.
Fallback admission stays in the owning watcher shell and checks supervisor
lifetime again immediately before starting its independent worker. Its journal
records `starting` before the fork and `running` after the worker owns its lease;
a lost response cannot turn uncertain work into an automatic retry.

The worker launches the actual fallback command before sending its started
notification. A slow channel therefore does not delay compilation. Stopping
monitoring leaves existing fallback workers, their notifications and their
independent completion records intact. Foreground and one-shot watchers retain
their existing dependency and recovery behavior.

`--daemon` refuses `--once` and either form of dry-run before creating daemon
state. `--status` and `--stop` accept global output/path flags and refuse
monitoring options. They address the managed background instance for the selected
`DSR_STATE_DIR`. With no managed instance, both return success and
`state: "stopped", running: false` without creating persistent directories.

Daemon JSON uses the normal `watch` envelope. `details.mode` is `daemon`,
`status` or `stop`, and `details.state` distinguishes `starting`, `running`,
`stopping`, `stopped`, `failed`, `stale` and `unknown`. An owned instance includes
its PID, supervisor PID, start observation, state directory and `log_file`;
these fields describe the instance rather than authorizing a PID-file kill.
The retained log is `DSR_STATE_DIR/watch-daemon/watch.log`. Control data lives
in the adjacent private directory, while normal watcher deduplication and
fallback records keep their existing locations.

Successful start returns `0` after admission; duplicate custody returns `2`,
missing dependencies `3`, invalid options or unconfirmed ownership/control `4`,
interruption `5`, and the existing preflight deadline/supervision failures `8`.
A completed stop returns `0` and `running: false`; the retained worker exit
code describes how that watcher ended. If the final launch response is lost
after authorization, inspect `--status` before retrying: a communication failure
does not prove that the authorized watcher never started.

`--prerelease` explicitly selects prerelease publication for automatic fallbacks.
The default remains stable publication; a version suffix such as `-rc.1` does
not infer this option. It is also accepted in report-only and dry-run modes,
where it appears in plans and suggested fallback commands without enabling
automatic execution. Once and continuous JSON report
`details.prerelease_requested` for the current watcher invocation.

Started attempts and capacity-deferred candidates retain their own
`prerelease_requested` value. Restarting with a different choice withholds those
candidates without replacing their retained identity or spending retry budget.
Repeat the original choice to recover them, or use explicit manual fallback
after inspecting their publication state. Legacy journals lacking this field
retain the historical stable default. A completed prerelease attempt must
report both the requested policy and confirmed prerelease publication before
the watcher admits success.

`--draft` selects private draft visibility independently of prerelease metadata.
Reports, deferred candidates and started attempts record `draft_requested`.
An older record without this field keeps its public-release policy. A restart
with different visibility leaves the candidate and its attempts intact.
For newly started attempts, a successful release phase must report a positive
release ID, the scheduled repository and tag, and the selected visibility.
The reconciled attempt exposes this verified identity in its `release` object.

Post-publication flags use the existing fallback pipeline's package delivery
and upgrade verification. They do not imply `--auto-fallback`. Report-only and
dry-run invocations expose the selected policy without starting these steps.
Host/platform selectors use the same semantics as fallback, and selecting
hosts implies `--verify-upgrade`. Requested steps run only after confirmed
public publication; drafts retain the request but skip execution.

Pending candidates and attempts retain a normalized `post_release_requested`
object containing `update_formulas`, `verify_upgrade`, `upgrade_hosts`,
`upgrade_platforms`, and `upgrade_all_hosts`. Selector ordering and repetition
do not change this identity. An older record without the object retains the
historical all-disabled policy. A restart with a different policy leaves the
candidate and its retry budget unchanged. The worker forwards the retained
selection to fallback, and completion must report the same policy before the
watcher admits its result.

Formula delivery and upgrade verification remain advisory after a successful
release. Their separate reports preserve failures, interruptions and recovery
information without authorizing a publication retry. A successful publication
with a failed optional step is still a completed watcher release; retry the
affected step using the standalone command retained in its fallback report.
When fallback reports downstream dispatch, a successful attempt retains its
`dispatch.status`, `exit_code` and `outbox_file`. The complete delivery report
stays in the attempt's `result.json`. An interrupted dispatch leaves requested
hooks marked `skipped` with reason `dispatch_interrupted`. An outbox lock
conflict or uncertain delivery alone does not justify skipping those hooks.

When a never-started run's artifact path already exists, the watcher leaves
that path untouched and can admit other runs in the same poll. A one-shot
poll with this conflict exits 4 and reports the affected run IDs in
`details.output_conflicts`. Dry runs report the same conflict and available
capacity without starting a worker.

Target scheduling is serial by default, including when `DSR_BUILD_PARALLELISM`
is set. Only bare `--parallel` / `-p` selects that environment default; unset or
empty defaults to 2. An explicit value must be a canonical integer from 1
through 32. Repeated scheduling options use the last value, matching `build`
and `fallback`. Invalid or overflowing values return `4` before preflight,
queue discovery, watcher locks or automatic launch.

`--jobs` bounds target workers inside each fallback independently of the
`--max-concurrent` release-pipeline bound. For example, two concurrent releases
with four jobs each can schedule up to eight target workers, subject to existing
per-host limits and shared-output ownership. The target matrix, quality gates,
source custody and publication admission remain unchanged. Selecting jobs does
not enable automatic fallback; report-only and dry-run modes still launch no
workers.

The watcher passes an explicit `--jobs` to every new or retried fallback and
records `parallel_jobs` in its attempt journal. Retries can adopt the current
watcher bound while resuming the same uniquely matched source/output checkpoint;
workers already running retain their original bound. A new attempt's fallback
result must report that same numeric value before its completion is admitted.
Older journals and completed results without this optional scheduling metadata
remain governed by their existing source, outcome and receipt checks. Once and
continuous watcher JSON includes `details.parallel_jobs` for the current
invocation; each retained attempt's own field describes the bound it actually
received.

The complete `doctor --quick` preflight runs under one `GH_API_TIMEOUT`
deadline (60 seconds by default). It includes version probes, credential
selection, authentication and the optional account-name lookup; individual
probe deadlines do not restart the overall budget. An invalid bound returns
`4` before any diagnostic child or notification initialization. Deadline or
supervision failures return `8`, interruption returns `5`, and other preflight
dependency/authentication failures return `3`. The supervisor reserves
`137` for forced termination as well as child exits, so that ambiguous status
is a preflight supervision failure; it does not prove which signal caused it.
Every preflight refusal withholds queue polling, normal watcher admission,
notification state, recovery and fallback workers. Daemon startup retains its
private control/log evidence when preflight fails. Foreground startup logging
is unchanged.

Foreground and one-shot preflight refusals retain their diagnostic on stderr
and produce no stdout,
including in `--json` mode: the normal watcher envelope is emitted only after
preflight succeeds. Reporting a preflight failure does not invoke `jq` again,
since a missing or stalled `jq` may itself have caused the refusal.

Automatic admission honors the tool's effective `enabled` policy. A present
`repos.d/<tool>.yaml` value takes precedence over the matching `repos.yaml`
entry; an absent per-tool field inherits the registry field, and absence in
both defaults to `true`. A present value must be a YAML boolean. `false`
withholds automatic launches, pending work and retries; null, strings, numbers,
collections, duplicate keys, malformed YAML or unreadable configuration cannot
authorize fallback. The selected repository and policy are reread before every
automatic admission, including when a throttled result predates a local edit.
A duplicate registry entry cannot revive a per-tool opt-out. `repos list`
reports the same effective inventory and preserves explicit `false` in JSON.
Separate per-tool recipes can remain enabled when they select different
workflow files or different supported events in the same file. An opt-out
also disables aliases selecting its same file and event; registry-only aliases
remain disabled because they have no independent build recipe. An ambiguous
disabled workflow path vetoes every route in that repository, and an invalid
disabled event vetoes every event in its workflow. Event ownership must still
be unique before any enabled recipe can launch.

Disabling a tool before launch preserves retry budget, cooldown, pending work
and retained checkpoints. An already started worker rechecks the policy at its
next admission boundary, retains any built artifacts and withholds subsequent
work; an executing compiler is not interrupted by a configuration edit.
Re-enabling permits recovery only through the existing source, status, capacity
and checkpoint requirements. Explicit `check`, `build`, `release` and `fallback`
invocations remain manual operations and do not treat `enabled: false` as a
prohibition; monitoring can still report a disabled repository's queued runs.

Automatic fallback binds the repository, explicit `v`-prefixed version tag,
full source SHA, workflow ID, run ID, run attempt, and configured workflow
event and canonical payload. The watcher passes this
identity, its queue threshold and the admission reason to `fallback` through
the reserved `--watch-admission` argument. A missing or ambiguous field
withholds the launch. Each actual retry receives a freshly observed admission;
saved journal metadata alone cannot authorize a worker.

The observed run's `event` must equal `workflow_event` in `repos.d/<tool>.yaml`
(`push` by default; `release` and `workflow_dispatch` are also supported).
`watch_admission.workflow_event` contains `{event, payload, payload_sha256}`.
The worker recomputes this plan before every admission boundary and refuses a
changed configuration before another upstream request. Deferred work retains
the same plan, and automatic retries without original event custody are
withheld. `watch_observation` includes the observed `event` and the configured
`workflow_event_sha256` after a successful check.

Automatic admission also retains the original `workflow_path`, `workflow_id`,
and `run_attempt`. The path is GitHub's exact value, including an optional
`@ref` suffix, and both fresh observations must match it. Its file component
must match the actual configured repository-relative
`.github/workflows/<file>.yml` or `.yaml` path (or the existing canonical
default). Bare names, display names, and IDs never substitute for that file.
This prevents a deferred run from selecting a different root-level workflow
or a newly configured recipe. Manual workflow selection keeps its literal
path behavior.

Capacity-deferred records preserve all three fields before an attempt starts.
Queued retries and terminal-failure recovery require their original values;
they cannot adopt a later workflow ID, run attempt, or path from a fresh
observation. Older journals missing this custody remain readable and unchanged,
but require explicit manual fallback. `check` reports `workflow_path` when
GitHub supplies it, and successful `watch_observation` records retain the same
path. Invalid or incomplete admission cannot create a pending candidate or
claim a dry-run launch.

The GitHub workflow-run API exposes the event name, not the original webhook
body. Dispatch inputs and release action are taken from the explicit reviewed
`workflow_event_payload` configuration; DSR does not claim to reconstruct or
authenticate the original upstream values. Automatic replay is appropriate
when those inputs are fixed by configuration. Tag/source admission remains
mandatory, so a branch-only dispatch does not authorize a release fallback.

The worker rechecks that admission before allocating build state or preparing
source, after source preparation, immediately before compilation or completed
build reuse, and before handing verified artifacts to publication. Each check
uses uncached exact-run observations around attempt-specific job inspection.
Running jobs, approval waits, recent queue activity, upstream completion, a
rerun, changed identity, disabled policy or unreadable evidence withhold the
next stage. A raised queue threshold applies immediately; a lower threshold
does not broaden an already launched worker's authority. Terminal recovery
requires the explicit `upstream_failure` reason and a fresh observation of
`failure`, `timed_out` or `startup_failure`; queue admission cannot silently
become terminal recovery. To recover a release that failed before any
queue observation, use `dsr watch --auto-fallback --startup-failures`.
The worker checks for the exact `startup_failure` conclusion on the
original attempt before each execution boundary. Deferred work and retries
for this admission require the same option. `--confirm-polls` controls
consecutive queue observations. The journal and fallback result retain the original
admission, and `details.watch_observation` records the latest successful check
or null after a refusal. These checks precede publication handoff; GitHub does
not provide an atomic lock tying workflow state to release publication.

Missing source identity never falls back to detecting a version from the
current checkout. The watcher also passes `--isolate-source`: quality checks, builds and
publication use a private materialization of that exact commit. A newer, dirty
or absent developer checkout does not prevent automatic fallback. Available
objects and the matching tag are copied without modifying the checkout; when
they are unavailable, the materializer fetches the exact tag from the configured
GitHub repository and refuses a mismatched commit. Configured sibling sources
use their exact revision; an explicit per-tool `repo: OWNER/REPO` also permits
private acquisition when local objects are unavailable. Project and sibling
submodules are copied recursively from their parent gitlink commits. Missing
children can be acquired from committed GitHub declarations when their parent
has explicit repository authority. The ordinary isolated-source
restrictions still apply, including the refusal of unpinned dependencies and
unsupported absolute Cargo paths. Every retry
materializes a fresh source tree; it does not reuse a modified prior copy.
The attempt journal records `isolate_source` and preserves it across retries.
Older attempts without that field retain the original checkout mode and still
require a clean checkout at the selected commit. This keeps existing native
checkpoints' branch/source bindings valid; retries never silently change them.

Each attempt retains its output and terminal exit status under
`watch-attempts/`, and its build outputs under `watch-artifacts/<run-id>/`.
`triggered.json` records running, succeeded, failed, or blocked outcomes across
watcher restarts. If an inactive worker's completion receipt is malformed or
belongs to another attempt, the watcher marks that run blocked for manual
recovery and continues processing other releases. The original receipt and
result remain in its attempt directory. Failed attempts can retry while the same source run remains
throttled, with an exponential cooldown capped at one hour. They can also retry
after that upstream run leaves the queue and an uncached GitHub observation
confirms it completed with `failure`, `timed_out`, or `startup_failure`. This
recovery requires the original run ID, repository, version tag and source SHA,
and the tool must still be configured and enabled for that repository. A missing queue entry
alone never authorizes a retry. Active, successful, cancelled, approval-pending,
skipped or otherwise unverified upstream runs do not authorize this recovery;
failed reads and identity changes preserve the failed attempt without consuming
its retry budget. Report-only mode does not query or launch these retries, and
dry-run can describe an eligible retry without changing its journal or outputs.

Explicit cancellation during an upstream recovery lookup returns exit `5` and
stops the poll in both once and continuous mode. It withdraws all candidates
from that poll, including earlier verified recovery responses and newly observed
queues, without spending retry budget or changing pending work. The same rule
applies to dry-run planning. Ordinary unreadable responses still defer only the
affected retained run and permit independently confirmed work to proceed.

A network failure in the aggregate throttle check retains its error status and
exponential polling backoff, but does not block recovery for every other
repository. The watcher discards that failed check's run inventory and considers
only previously retained pending or failed candidates. Each candidate must pass
the uncached original-run identity and terminal-failure checks above before it
can start. An unreadable candidate remains deferred; an errored aggregate result
cannot introduce a new fallback. Report-only mode performs no recovery reads.

A retry resumes only a unique build UUID matching the exact tool, tag, source SHA,
and private output directory. A `partial` build with both successful and failed targets is
eligible for this recovery; fallback validates and reuses successful target
artifacts while retrying the remaining targets. Cancelled, mismatched, or
ambiguous checkpoints block automatic recovery. When an earlier attempt failed
before creating either a checkpoint or its output directory, the retry may start
the same pinned build afresh. Successful runs are never
replayed. A fallback's interrupted exit (`5`) or any signal-like child exit
(`129` through `255`, including crashes and broken pipes) blocks automatic
recovery, even when the interruption preceded checkpoint creation. These
outcomes may follow a remote publication and require manual recovery. New completions retain their
original exit status and receipts as `blocked` with no retry deadline. Older
journals that recorded those exits as `failed` also remain ineligible for
automatic launch or dry-run planning, without rewriting their retained evidence.
Ordinary build and network failures keep the bounded retry behavior above when
their result is verified. A worker must emit one parsed `fallback` result whose
tool, repository, version, source SHA, output directory, worker run ID and exact
upstream admission match the scheduled invocation. The result's status and exit
code must agree with the observed process exit. Success also requires the
complete phase and confirmed publication, rather than a build-only result.

The completion receipt freezes the SHA-256 of the original `result.json` bytes.
Reconciliation checks those bytes and their identity again after every descendant
has released the attempt lease. Missing, malformed, inconsistent or changed
results become `blocked`, retain their raw evidence and receive no automatic
retry deadline. A failure after reported publication also blocks automatic retry.
If the release command succeeds and fallback cannot verify its release ID,
visibility, prerelease mode, or strict creation evidence, fallback reports
`details.publication_unconfirmed: true`. The watcher retains the result and
requires manual inspection of the remote release before another publication.
Retry admission, including preview, rechecks the saved completion and original
result before authorizing another attempt. Later changes withhold retry without
rewriting the retained evidence. Legacy completions or failed attempts without this result
binding require manual inspection before recovery. Failure to write the final
success JSON result returns exit `4`, including after confirmed publication.
Legacy timestamp-only history and workers lost without a completion receipt
require manual recovery; their publication outcome cannot safely be inferred.

Admission is bounded across the retained attempt journal, rather than separately
for each poll. A running attempt occupies its slot until its inherited kernel
lock is free and its terminal receipt is admitted. A still-running descendant
keeps that slot even when the parent has written a completion receipt. This
applies to workers surviving a watcher restart or `--once` invocation. Reducing
`--max-concurrent` does not cancel existing workers; it defers new admission
until the active count falls below the new limit. Existing per-host build limits
continue to apply independently.

Deferral does not create an attempt, reserve output, or consume a failed run's
retry budget. Never-started candidates persist in `triggered.json.pending`, bound
to their original run ID, tool, repository, version tag, source SHA and source
isolation mode. Older pending candidates take priority over newly observed work.
Once capacity is available, a pending run must be freshly observed as throttled
or independently confirmed as the same terminal upstream failure before its
first attempt starts. It uses no resume checkpoint. An existing unclaimed output
directory still blocks admission. Pending candidates absent from the throttle
inventory are not individually queried while all slots are occupied.

An uncached, identity-matching upstream success or cancellation retires a pending
candidate without creating an attempt. Active, unknown or unavailable observations
retain it; changed source identity, missing tool configuration or a remapped
repository cannot authorize a launch. Failed attempts retain their existing retry and
checkpoint rules. Report-only mode adds, admits and retires no pending candidates;
it retains the established reconciliation of already-started attempts. A dry run
budgets its planned starts against the same limit without writing recovery state.
JSON
once results include `details.max_concurrent`, `details.active_attempts` (the
retained active work), and `details.deferred_count` (eligible runs deferred for
capacity during this poll). Once and continuous results stream the complete
retained journal, including histories larger than the operating system's argument
limit. A final journal-read or result-assembly failure returns an error envelope
and exit `4`, even when the preceding poll succeeded; it cannot report success
with missing recovery details.

Terminal fallback notifications are sent only after the worker has saved its
completion receipt; detailed phase output remains in the attempt's `result.json`
and the run's `fallback-<run-id>.log`.

Stopping the watcher leaves its already started fallback workers running.
Their separate descriptor locks prevent overlapping attempts without holding
the watcher lock. Both continuous mode and `--once` require `flock` or Python 3
with `fcntl`; dry-run does not create locks, attempts, or recovery state.

Both `dsr --dry-run watch` and `dsr watch --dry-run` propagate preview mode to
preflight and queue discovery. They preserve configuration, cache, retained
check results and logs, including an inherited `DSR_LOG_FILE`, and create no
missing persistent directories. Discovery still runs and reports dependency
and API failures. Notification selections are validated, but a preview neither
delivers events nor initializes or updates notification state, including with
`--auto-fallback` and `--notify` together.

---

### `dsr build`

Build artifacts locally using act or native compilation.

Act tasks use the repository configuration's `workflow_event` (`push` by
default, or `release` / `workflow_dispatch`) and `workflow_event_payload`
(a mapping, default `{}`). The selected version owns `ref` as
`refs/tags/v<VERSION>`. Release events additionally own `release.tag_name` and
default to `action: published`; a matching `release.target_commitish` is
normalized to the full tag ref. Conflicting source selectors are rejected.
Dispatch `inputs` must map names to string, number, or boolean values. Boolean
configuration values are normalized to `"true"` / `"false"` in the event
payload; `act` derives boolean values for declared boolean workflow inputs.
Strings and numbers are retained without coercion.

The canonical payload is sorted compact JSON followed by a newline, limited
to 65,536 bytes. Its SHA-256 and complete payload are stored as
`{event, payload, payload_sha256}` in each act task, original worker result,
public target details, and manifest build environment. The private event file
lives beside the run log and is excluded from upload discovery. Managed builds
reject extra event/input overrides and ambient actrc inputs; a default `.input`
file cannot change the admitted payload. Native recipes keep their existing
behavior.

Resume requires the current task plan and both retained successful result
representations to match that original event. Missing event evidence cannot be
filled in from current configuration. Completed-build fallback reuse applies
the same check, including when the scheduler is bypassed. Event and payload
changes require a new build. A fallback preview validates and reports the
configured event without writing event files or build state.

```bash
dsr build --repo <name> [--targets <list>] [--version <tag>]
          [--parallel[=N] | --jobs <N>] [--resume[=RUN_ID]] [--diagnostic-native]
```

| Flag | Default | Description |
|------|---------|-------------|
| `--repo` | (required) | Repository to build |
| `--targets` | all | Platforms: linux/amd64,darwin/arm64,windows/amd64 |
| `--version` | HEAD | Version/tag to build |
| `--parallel[=N]` | off (bound 2 when enabled) | Run independent targets concurrently |
| `--jobs` | 1 | Explicit concurrency bound from 1 through 32 |
| `--dry-run` | false | Validate local build inputs and print a plan; a requested relocation requires its approval and reports proposed task routes |
| `--resume[=RUN_ID]` | off | Reuse verified completed targets and retry incomplete targets |
| `--resume-target-host TARGET[@TRIPLE]=HOST` | off | Relocate one failed native task during a strict release resume; qualify a variant by its exact triple |
| `--resume-target-host-approval FILE` | required with relocation | Operator-reviewed JSON binding the run, target, replacement host and configuration hashes |
| `--output-dir` | state directory | Artifact collection directory, bound into resume state |
| `--no-sync` | false | Skip ordinary source sync (forbidden by strict release contracts) |
| `--sync-only` | false | Sync selected build hosts without compiling; exit 1 if any host fails |
| `--diagnostic-native` | false | Build explicit native targets under strict source/family checks, with non-publishable diagnostic provenance |

Every initialized build context records `repo_config_sha256`, the SHA-256 of
the exact `repos.d/<tool>.yaml` bytes captured before configuration-derived
planning. This applies to ordinary, strict, workflow, and singleton native
runs as well as variant matrices. Resume validates the retained binding and
the current bytes before source preparation or output reuse, and repeats
admission under the coordinator lock. The CLI passes its original digest
through synchronization to the scheduler; workers recheck it before execution
and before accepting results, and final packaging rechecks it before granting
publication authority.

A changed command, environment, packaging setting, or byte-only YAML edit
returns configuration error `4` at resume admission. Restore the exact saved
file or start a fresh run. Missing or malformed saved bindings, including
older checkpoints, also require a fresh run; current configuration is never
used to manufacture missing original evidence. A refusal preserves retained
artifacts, immutable receipts, and attempt counters. `--jobs` may change
between attempts because it is scheduling input outside the recipe file.
Explicit approved relocation is the only supported recipe transition and
must bind the prior digest to this saved value before advancing it atomically.

Native build environment lookup follows launcher export order: a platform's
`cross_compile.<platform>.env` overrides global `env`, including an explicit
empty value. Rust target derivation, glibc toolchain selection, and artifact
path resolution use that same effective value. An empty Cargo target still
uses the existing configured/default target derivation when enabled. Explicit
native variant conflicts continue to stop dispatch, and policy checks retain
all declarations so a later value cannot hide an earlier remote-build requirement.

Native Rust builds infer the output profile from literal `--profile`, `--release`
or `-r` selectors in directly parsed Cargo build commands. A custom profile keeps
its own output directory even when it inherits `release`; `dev` and `test` map
to `debug`, while `release` and `bench` map to `release`. Primary binaries,
executable families, companions and strict cache identity share that selection.
Conflicting explicit profiles, or a mix of explicit and implicit profiles among
parsed executable-producing invocations, return configuration error `4` before
dispatch. Opaque commands and commands without an explicit profile keep the
configured `build_profile` (default `release`). Profile discovery does not run
the build command or inspect the coordinator's Cargo configuration.

Native Go builds derive `GOOS` and `GOARCH` from the requested platform;
the `armv7` alias resolves to `GOARCH=arm` and `GOARM=7`.
Platform-specific `cross_compile.<platform>.env` values override global `env`
values; the effective selectors must match the requested target or dispatch
stops with exit 4. Each launcher clears inherited selectors before exporting
the resolved pair. `CGO_ENABLED` remains under the repository's control, so
cross-compilation that requires C libraries still needs the configured C
toolchain.

Target logs and result receipts are isolated by task and attempt. A backend
must emit one complete JSON object on its result channel. Successful status and
any declared exit code must agree with the observed process outcome before the
worker freezes artifacts for resume. An actual nonzero exit takes precedence;
a zero-exit process with a failed, unknown, or contradictory result is refused.
Coordinator reads also reject multiple result documents and inconsistent
success receipts. Original receipt bytes remain available for diagnosis. A
coherent success already written by a completed backend remains recoverable if
the outer worker subsequently dies during cleanup.
Aggregation is deterministic in requested-platform order, then configured triple order.
Targets that share a native output path use private source copies when supported.
When those outputs cannot be isolated, only the conflicting targets wait;
independent queued targets continue within the configured job limit. Deferral
does not reserve an attempt or change the target's log identity and result order.
The queue also prefers targets whose bound hosts have available capacity before
starting another worker that would wait on a saturated host. These observations
are scheduling hints: every worker still acquires its own exclusive host slot.
If no queued host is ready, workers use the existing bounded capacity wait;
host selection, retry budgets and successful-result reuse remain unchanged.
Workers start with stdin connected to the null device; only the coordinator
reads the queued task records. A worker failure or timeout does not discard
later tasks. Cancellation stops dispatch, drains started workers, and retains
their interrupted attempt receipts. Each worker keeps an owned local process-group
anchor alive until cleanup completes. Interrupt, termination and hangup signals
request cancellation, which allows five seconds for active
backends to terminate, then kills remaining members of that group before the live
worker releases capacity or writes an interruption receipt. Completed backends
drain without that grace delay. Losing the worker closes its control channel and
retires the group; a killed worker does not fabricate a completion receipt or claim
to have released its lease. Native remote builds retain their host-side supervisors.
Timed local commands also remain in an owned process group. A command leader
exiting does not abandon a descendant that ignored termination; cleanup finishes
before the timeout wrapper returns its actual command or deadline status.
The timed command retains its original stdin, including staged script input.
A Bash watchdog enforces the positive duration in seconds and five-second
escalation on every host. Installed `timeout` or `gtimeout` implementations
cannot change the command's exit or signal status. The supervisor preserves
shell functions, argument boundaries and inherited descriptors.
An unavailable timer or lost watchdog refuses the operation instead of
allowing it to continue without a deadline.
Host-health probes, installer canaries and upgrade verification use the same
owned deadline supervisor. Their configured time limits apply independently
of external timeout tools, and a probe's early success text cannot override its
timeout status.
Queued tasks that have never run report
`status: "skipped"` and `attempt: 0`, without a log or result path. They remain
pending in run state, so exact-run resume starts their first attempt while
reusing verified successful receipts and retrying interrupted attempts.
Per-target JSON includes the retained `attempt`, `exit_code`, `log_path`, and
`result_path` when available. When a live coordinator recovers a missing
receipt, it records the observed `worker_exit_code` and
`receipt_source: "coordinator"`; a missing receipt cannot turn a zero process
exit into a successful build.

Build exclusion is held by an inherited operating-system file lock for each
tool and version. If the coordinator dies while a worker remains active, an
immediate resume returns exit 2 until the last inherited holder closes its
descriptor. The saved PID and lock age are diagnostic information; neither a
dead coordinator nor an old timestamp permits overlapping attempts. Public
build and fallback commands retain this exclusion through collection and
publication. Build state requires a filesystem that supports local advisory
locks, with `flock` or Python 3's `fcntl` available on the coordinator.

The `.lock.lease` sidecar is a stable lock inode and must remain in place.
Legacy PID-only metadata or a missing, replaced or malformed lease identity
fails closed. For a retained legacy `.lock`, verify that the old coordinator
and all of its workers have stopped before moving that metadata aside; keep
any `.lock.lease` sidecar. Current lease-backed runs recover automatically once
their inherited holders finish.

After coordinator loss and release of that exclusion, resume reconciles valid
terminal worker receipts with their retained dispatch attempt and paths. The
original sidecars remain unchanged. Failed sidecars retain their observed error
and exit code, and a source-sync refusal is excluded from the compiler retry
budget exactly once, even across repeated crashes during reconciliation.
The retry limit applies to every non-reusable target, including one still
recorded as running or completed with unavailable artifacts. Verified completed
results remain reusable at the limit. Exhaustion does not launch another worker
or create an attempt receipt. When no valid failed result is available, run
state and aggregate output record a failed coordinator result with
`stage: "resume"` and exit code 6, without inventing an observed worker exit or
successful artifact evidence.
Native host-readiness refusals retain the requested platform, optional selected
triple, host, and attempt receipts. They report `stage: "host_readiness"` and
`exit_code: 4`; public target status is `failed`, even though no compiler ran.
Host-slot acquisition failures report `stage: "host_capacity"`, `exit_code: 2`,
and `backend_started: false`. They retain their own immutable attempt receipts
and remain eligible for resume after host capacity becomes available.
Receipt-write failures release the attempt's capacity lease before the worker
returns, preserving unrelated workers' slots and allowing a later retry.
The coordinator persists an attempt reservation before creating its log or
starting its worker. A failed reservation leaves no orphan log to block resume.
A later dispatch failure reports `stage: "dispatch"`, `exit_code: 4`, and
`execution_started: false`; any already started workers are cancelled and
drained. A saved reservation keeps its attempt number even if the coordinator
stops before launch, so resume uses a fresh number and preserves old receipts.
Receipt paths are reported only when the corresponding refusal receipt was
written. A recovered successful worker receipt regains its saved attempt and
log/result paths without changing the original receipt or rebuilding its output.
If the coordinator cannot persist a finished worker's outcome, dispatch stops
and active peers are cancelled and reaped. The run reports exit code 4 and
`details.error`, preserving the actual target outcome and attempt rather than
classifying the worker as unstarted. `execution_started: true` means the worker
was launched; it does not assert that a compiler ran. Worker receipts also
record the worker-owned `backend_started` flag. It becomes true
when the worker launches its build backend after capacity acquisition; native
host readiness can still refuse before compilation. Backend output cannot
override this flag to claim a capacity refusal after execution.
Existing immutable worker receipts remain available for exact-run resume, and a failed coordinator receipt
write does not create a reported `result_path`. A retained nonempty malformed
receipt still causes resume to refuse; it is not overwritten or accepted.
The same rule applies when resume cannot checkpoint an already verified
sidecar or a retry-budget decision. Its original outcome, attempt and existing
receipt remain observable while the coordinator stops and drains active peers.
Saved attempt counters and build purposes are checked before resumed dispatch;
later checkpoint-read failures return an explicit coordinator error without
inventing an unknown attempt count. A new durable reservation supersedes the
previous failed observation even if cancellation precedes worker launch.
Missing or unadmitted sidecars are not reported as result files, and a reserved
but unstarted attempt does not acquire a nonexistent build log on recovery.
Actual INT/TERM interruption retains exit code 130. These recovery boundaries
are exercised by `test_act_orchestration.sh --resume-persistence-only` and the
existing dispatch-reservation CI gate using real local processes and controlled
producer/checkpoint faults; they do not qualify native build hosts.
The aggregate failed count includes all unsuccessful requested tasks, including
skipped tasks. An interrupted run remains resumable and cannot publish an
authoritative manifest.

For native Rust builds, a `target_triples` list expands one platform
into independent GNU/musl tasks. Each task records its selected `target_triple`
and a `task_key` such as `linux/amd64@x86_64-unknown-linux-musl`; singleton and
workflow tasks retain their platform as the task key. Platform routing and
`--targets` continue to use `linux/amd64`.

Each native variant has its own staging directory, Cargo home, output directory
and retained artifact receipts. Resume verifies and reuses completed variants
independently, and refuses a changed ordered task list or repository
configuration. Partial artifacts remain available for resume,
but no authoritative manifest is emitted until all tasks succeed.

A strict `release_contract` requires one `exact_primary_assets` entry per
configured variant. A platform with multiple triples uses qualified keys such
as `linux/amd64@x86_64-unknown-linux-gnu` and
`linux/amd64@x86_64-unknown-linux-musl`; a singleton keeps its physical platform
key. The exact key set must match the configured matrix. Each primary keeps its
literal contracted filename and archive format, and its manifest row retains
physical `target` plus `target_triple`. The selected triple reaches strict
source admission, staging, compiler context, native result, and release
verification. Complete task and environment inventories are required before
publication; a successful GNU task cannot stand in for a missing musl task.
In a mixed matrix, singleton platforms also require the compiler triple
selected by their configuration and native environment. Diagnostic projections
retain that requirement even when they select only a singleton platform.
Platform-owned additional artifacts are collected once by the first configured
triple, while each variant can retain its own archive companion files.

Ordinary source synchronization returns a complete receipt for the selected
native targets, including target-to-host bindings, successful source paths,
and each host's transfer result. The coordinator validates coverage, unique
hosts, counts, status, and matching paths before admitting work. An unfinished
target on a failed host produces an immutable failed attempt with
`stage: "source_sync"` and the original host receipt in `source_sync`; no host
capacity slot or compiler is started for it. Other synced targets and workflow
targets can continue. The build command exits nonzero and withholds the
authoritative manifest while any target remains unsuccessful.
Both local and SSH rsync transfers use checksums to detect edited files whose
sizes and timestamps match the older destination files.

Source synchronization treats native signal exits `129` through `192`, except
the owned forced-deadline status `137`, as interruption. Once observed,
it stops the remaining sibling and host transfers, including when an interrupted
Git inventory or archive writer causes a secondary receiver failure. The internal
receipt has `status: "interrupted"`, the original `exit_code`, and
`interruption: {host, stage, exit_code}`. Its host rows describe only attempted
hosts; the interrupted row retains `exit_code` and `interrupted_stage`. Previously
completed host rows and source paths remain evidence, but this invocation does
not admit any compilation or automatic recovery after the interruption.
Ordinary transport failures, including SSH exit `255`, keep their existing
partial-failure behavior.

Host readiness preserves the same terminal statuses through connectivity,
storage, compiler, Docker and clock probes, fleet enumeration and native host
selection. A cancelled probe cannot supply healthy evidence from its partial
stdout or write a completed health-cache entry. Source admission and native
builds stop before another host, transfer or compiler is started, including the
final writable-path check after build preparation. Native interruption receipts
identify `host_selection` or `host_readiness` as the execution phase. Owned
deadline outcomes `124`, `125` and `137`, and SSH transport failure `255`, retain
their ordinary admission-failure behavior.

The public `build` command, including `--sync-only`, returns exit `5` for this
initial synchronization interruption. Its JSON details include
`stage: "source_sync"`, `sync_exit_code`, the available `source_sync` receipt,
and `interruption: {stage: "source_sync", exit_code, outcome: "unconfirmed"}`.
An absent or malformed diagnostic receipt is represented as `source_sync: null`;
it cannot erase the known interruption or authorize compilation. Failure to
serialize the internal receipt also preserves the original interruption status.
An explicit later invocation repeats source admission and transfer checks while
retaining completed stages and verified artifact receipts.

Native Unix admission checks the actual selected source, build, Cargo and recipe
temporary paths in addition to the host's default storage roles. Source planning
checks every required host/path combination before any source export or transfer;
native execution checks its effective paths before cache preparation, staging or
compilation. Planned directories are observed through their nearest existing
parent without creating them. Explicit path requests require fresh observations
and the normal 20 GiB floor, including on the root's split-storage capacity group.
An old healthy host-cache result cannot admit a new release destination.
See [Unix disk admission](UNIX_DISK_ADMISSION.md) for path resolution, receipt
coverage, split-storage behavior and the limits of this capacity check.

Run context and aggregate results retain the complete `source_sync` receipt.
Resume syncs again, updates the ordinary host/path bindings, and records the
new receipt in `source_sync_history`. It verifies completed artifact receipts
before deciding which targets still need work. `attempts` counts durable attempt
reservations. `source_sync_failures`, `host_readiness_failures`, and
`host_capacity_failures` count recorded transfer failures, native admission
refusals, and host-slot acquisition failures that never reached compilation;
these are excluded from the compiler retry limit. Readiness exemptions require
the explicit `host_readiness` stage and exit code 4. Capacity exemptions require
the explicit `host_capacity` stage, exit code 2, and the worker-owned
`backend_started: false` flag. Replaying the same failed attempt does not increase
the counters, and real build failures still consume the configured retry
allowance. Checkpoints without these counters retain
their prior conservative accounting; resume does not invent missing history.
Direct orchestration resume
without a new receipt retains the saved gate. A fresh CLI `--no-sync` run uses
externally managed sources; a previously staged run cannot discard its input
binding by resuming with `--no-sync`.
An ordinary sync receipt records transfer admission; strict releases continue
to require their frozen source snapshot.

Normal ordinary native builds request fresh source staging. Each distinct host
gets an exclusively created directory under `hosts.yaml` `build_root` (default
`/var/tmp` on Unix or the drive's `Users/Public` on Windows). The main source
and configured siblings are synchronized there; existing host checkouts remain
available independently. `--sync-only` retains its configured-path behavior.
Staged roots are retained for subsequent resume. Ordinary staging requires
rsync and Python 3 on the controller. Windows Git-context import requires
PowerShell 7 and Git; Unix import requires Bash, Git, jq, and a SHA-256 utility.

Sibling synchronization rewrites absolute dependency paths in the remote
`Cargo.toml` only when the repository explicitly sets `language: rust`.
Go, Bun, TypeScript, and repositories without a language setting retain their
selected manifest bytes and do not require a Cargo manifest. Their sibling
directories preserve the configured relative layout for imports, Go replacements,
and Go workspaces.

When ordinary parallel Go, Bun or TypeScript targets on one Unix host share an
in-tree output path, the scheduler can move a conflicting target into a private
source copy. That copy preserves the synchronized sibling layout and selected
untracked files, using the host's admitted inputs without reapplying ignore
rules or copying live controller siblings. Missing or link-substituted sibling
roots refuse the new command and cannot authorize collection of an earlier
output. Existing scheduling restrictions for strict builds and Windows remain
in effect.

Ordinary native Rust, Go, Bun and TypeScript collection verifies that each
compiled executable matches the requested operating system and architecture.
Every selected workspace executable must pass before the family can be archived.
A successful build command cannot authorize text or a host executable for a
different target. Rejected output receives no reusable artifact receipt.

The controller applies the actual rsync selection policy once to a private
projection containing the main source and every configured sibling. It verifies
the copy against the live selection before transport, then sends the same
projection to every native host without evaluating a second ignore policy.
The receipt's top-level `source_inputs` and each successful host row contain
`schema_version: 1`, `policy: "ordinary-source-v1"`, a SHA-256 digest, sorted
`roots`, and nonnegative `files`, `directories`, `symlinks`, and `bytes` counts.
The digest binds selected paths, file bytes, file/directory permissions, symlink
text, and semantic Git HEAD/branch/tag/line-ending context. Timestamps and
excluded outputs do not affect it. External symlink referents are not part of
the selected namespace. The frozen projection is checked again after host
transfers; a changed projection prevents admission.

Before updating a resumed checkpoint or reusing a completed native artifact,
DSR requires a fresh matching `source_inputs` receipt and the original binding
in each completed native result. Changed tracked files, selected untracked
files, permissions, links, siblings, or Git context cannot be combined with
artifacts from the original inputs merely because HEAD still matches. Missing
legacy evidence also requires a fresh run. Admission refusal leaves the prior
checkpoint and publication-purpose receipt intact; restoring the original
selected inputs permits retrying only unfinished targets.

Before any host transfer, DSR captures the main and Git-backed sibling HEADs,
symbolic branches, and exact tag object IDs in standalone bundles. A successful
staged sync has `staged_ordinary: true` and a top-level `git_context` containing
`git_sha`, `git_ref`, `bundle_sha256`, `tags`, `core_autocrlf`, and `core_eol`.
The top-level `sibling_git_contexts` records the captured contexts of Git-backed
siblings by directory name. Successful host rows retain their restored
`git_context` and `sibling_git_contexts`, with host-local `bundle_path` and
`source_root` in each context. Host/path receipts bind the build to these staged
locations and captured Git identity. Corrupt bundles, failed imports, or
changes to controller HEAD, branch, tags, or line-ending settings prevent admission.

The imported repository contains its own Git objects and index. Only the
validated line-ending settings `core.autocrlf` (`false`, `true`, or `input`) and
`core.eol` (`native`, `lf`, or `crlf`) are preserved from the effective controller
configuration; their defaults are `false` and `native`. Other Git configuration,
including custom filters, hooks, credentials, and linked-worktree pointers, is
not transported. Import initializes an absent `.git` and seeds its index from
HEAD without checking out or resetting working files. Staged and unstaged
controller edits retain their file contents but appear as unstaged edits in the private
index. This supports commit, branch, tag ancestry, and dirty version stamping
while preserving the controller index. Selection verification detects changes
during copying, but the controller worktree is not locked against concurrent
edits. Every admitted host receives the retained selected projection.

Git context requires a top-level, non-shallow SHA-1 worktree. Sparse checkouts
and `assume-unchanged`/`skip-worktree` index entries are refused before host
transfer. Required sibling paths must exist, have safe unique directory names,
and stay beside the main source; Git-backed siblings meet the same context
requirements, while plain source directories can synchronize without Git.

Relocation requires the original controller to have released the build lock,
the selected target to be failed, and no target to be running. Completed or
cancelled runs and diagnostic builds are refused. Relocation cannot be combined
with `--sync-only`. After acquiring the build lock, the CLI rereads and validates
the checkpoint before preparing sources or changing output state; a checkpoint
that changed since the initial read is refused.
Platform-level host relocation requires the selected platform to have one
configured triple. For a multi-variant platform, select the failed task with
`TARGET@TRIPLE=HOST`, for example
`linux/amd64@x86_64-unknown-linux-musl=linux-backup`. The qualified selector must
match one retained native task exactly. A bare platform is ambiguous and is
refused for a variant matrix.
A failed singleton platform may relocate when other platforms in the run have
multiple variants. Every singleton relocation approval must bind the prior
configuration to the run's saved repository recipe digest; a matrix run also
requires its saved matrix digest to agree. The reviewed replacement digest advances
atomically with the host and source bindings; completed variant receipts and
the exact task inventory stay unchanged. Failed admission or staging cannot
advance that digest, and later resumes still refuse unapproved configuration
changes.
The approval file is a regular JSON file with these required fields:

```json
{
  "run_id": "<original-run-uuid>",
  "target": "windows/amd64",
  "new_host": "windows-backup",
  "prior_repo_config_path": "/path/to/retained-original-repo.yaml",
  "prior_repo_config_sha256": "<original-invocation-config-sha256>",
  "repo_config_sha256": "<reviewed-current-repo-config-sha256>",
  "hosts_config_sha256": "<reviewed-active-hosts-config-sha256>"
}
```

`hosts_config_sha256` binds the active host configuration selected by
`DSR_HOSTS_FILE`, falling back to `${DSR_CONFIG_DIR:-$HOME/.config/dsr}/hosts.yaml`
when that override is empty or unset. Relocation staging and subsequent retries
recheck this same configuration. Changed bytes prevent an ordinary resume.

The operator must establish the prior config's provenance from the original
invocation receipt. For a qualified variant, `target` in the approval is the
complete `TARGET@TRIPLE` key. The prior and current repository configuration
hashes must be identical: relocation changes only that task's host assignment,
not its recipe, environment, triple, or platform-wide default. The replacement
must be enabled and configured with the same physical platform as the selected task.
Completed siblings retain their original hosts, artifacts and attempt receipts.

For an unqualified singleton, DSR checks actual file hashes and permits only
the selected target's `cross_compile` host, build command, environment, and legacy
`hosts` entry to differ. Global settings and all other target settings must match.
The current recipe must resolve that singleton to the replacement host.
Its platform may differ from the artifact target when `cross_compile[TARGET].host`
explicitly selects it and the target has a nonempty build command, including an
inherited global `build_cmd`. This supports Linux-hosted Linux ARM64 and Windows
cross builds without mislabeling the build host. A platform-mapping fallback,
unknown host platform, or missing cross-build command is refused before staging.
The native worker still enforces the requested target's output and architecture.
Retained failed result/log files must agree with the old host and frozen source;
completed artifacts and result files must still verify. Replacement staging and
its pinned dependency closure are verified before an atomic state transition.

New strict native worker receipts carry `scheduled_source` with the original
`run_id`, `git_sha`, `git_ref`, assigned `host`, and snapshot `root`. Relocation
requires this exact object to match the retained run context. The assignment records
which frozen source the worker was given; it does not assert that source admission
or compilation ran. A host-capacity or host-readiness refusal, or a failed Go
backend, can therefore retain its truthful outcome and still move to an approved
replacement host. When either Rust source identity field is recorded, both
`DSR_RELEASE_GIT_SHA` and `DSR_RELEASE_GIT_REF` must match that assignment.
Older receipts without `scheduled_source` still require both source identity fields.

The retained worker receipt must report `failed`, `error`, or `timeout`, with an
integer exit code from 1 through 255, excluding interruption and termination
codes 130 and 143. Its target must be recorded as failed in run state. Its outcome
must match the saved result after accounting for coordinator-added attempt and
log/result path metadata. The coordinator annotations `execution_started`,
`resume_reused`, and `retry_limit_exceeded` must be absent or `true`; other outcome
fields must agree. Relocation preserves the original receipt and its refusal,
failure, or timeout classification.
The run records the prior context, replacement host platform, configuration
delta, source archive/manifest hashes, and prior attempt hashes; the next worker
uses the next attempt number.
Qualified assignments are saved in `context.task_host_overrides` and checked
against the complete approved relocation history on every resume. Source and
dependency checks, dispatch, public target results and manifest entries use each
task's effective host. An ordinary resume retains the approved assignment without
requiring the relocation flags again. Repeated relocation preserves every old
attempt and approval; hosts no longer assigned any task leave the active source
plan while their historical receipts remain available. Relocation does not reset
compiler retry budgets. Strict dry-run resumes report every retained task in its
original order, including variants before the first relocation, with its exact
triple and effective host. They use the checkpoint's task routes without selecting
platform defaults. Ordinary resume previews validate the source tag, current task
inventory and matrix recipe, plus the latest reviewed repository and active-host
configuration hashes after a relocation. A changed binding refuses the preview
without staging sources or starting workers.

Adding `--dry-run` to a relocation request runs local admission against the
observed checkpoint: exact task and run identity, complete configured task
inventory, valid attempt counters and relocation history, approval/configuration
hashes, failed receipt identity, and retained completed artifacts. Missing or
invalid local evidence refuses the request with exit 4; JSON reports a build
error. A successful JSON plan adds `details.relocation`:

```json
{
  "status": "planned",
  "validation": "local",
  "run_id": "<original-run-uuid>",
  "task_key": "linux/amd64@x86_64-unknown-linux-musl",
  "platform": "linux/amd64",
  "target_triple": "x86_64-unknown-linux-musl",
  "old_host": "linux-primary",
  "new_host": "linux-backup",
  "new_host_platform": "linux/amd64",
  "git_sha": "<retained-40-hex-source-sha>",
  "git_ref": "v1.2.3",
  "repo_config_sha256": "<reviewed-current-repo-config-sha256>",
  "hosts_config_sha256": "<reviewed-active-hosts-config-sha256>"
}
```

The target list projects all retained tasks with their `task_key`,
`target_triple` and proposed effective host; only the selected task changes.
For a singleton, the plan uses its platform task key and recorded target triple,
which may be empty. A preview does not acquire the build lock, change state or
receipts, stage sources, prepare Cargo, reserve capacity or start a worker.
Its Git checks disable optional index updates, lazy fetching, hooks and fsmonitor;
the initial cleanliness check avoids the live helper's explicit index refresh.
Host selection uses static configuration without health probes or cache updates.

Local planning observes files without a reservation. A later live resume rereads
and validates the checkpoint under the build lock, verifies all required source
snapshots, and performs remote admission before dispatch. A successful preview
does not prove remote availability, source/Cargo admission, or remaining retry
eligibility; the original attempt counts and compiler retry budget still apply.

After an interrupted staging attempt, only an exactly verified canonical
snapshot may be reused. Partial snapshots are retained and refused, not merged
or overwritten. Reuse repeats host capability and writable-path admission before
snapshot inspection or Cargo metadata preparation; an existing snapshot cannot
override a current host or storage refusal. No successful target is rebuilt by
relocation admission.

An interrupted relocation source transfer or repeated readiness admission returns
its original native signal status
through the coordinator after releasing its owned build lock. That invocation
does not attempt snapshot recovery, update the checkpoint, reserve an attempt,
or dispatch a worker. The watcher treats the result as terminal until an explicit
operator retry. An ordinary staging failure may still recover a complete,
independently verified snapshot under the existing relocation checks.

`--diagnostic-native` requires an enabled strict release contract and an explicit
nonempty, unique subset of its native targets. The clean tagged source, pinned
dependencies, immutable per-host snapshot, and executable/application family
checks remain mandatory. Required additional artifacts are selected from the
configured `workspace_additional_artifacts[target]` ownership, never from the
outputs that happen to exist. Normal strict release builds still require the
complete exact target set. Selecting a physical platform for diagnostics
includes every configured variant of that platform and retains their distinct
task identities.

Diagnostic output is isolated at
`$DSR_STATE_DIR/diagnostics/<tool>-<tag>/<run-id>` with a directory-purpose
receipt; `--output-dir`, `--no-sync`, `--sync-only`, and `--only-act` are
rejected. Build details, run context, target receipts, and the manifest carry
`build_purpose: "diagnostic-native"` and `publishable: false`. Same-purpose
resume retains its source/host/output binding; missing or mixed strict purpose
in state or target receipts is refused before worker admission.

Release and release verification reject diagnostic directories/manifests,
including `--fix`, even after strict configuration is removed. Diagnostic
artifacts cannot be reused by a release build. Strict release manifests require
explicit `build_purpose: "release"` and `publishable: true` at the root and on
every artifact; unclassified older strict manifests require a new build.
Neither a diagnostic build nor the `publishable` classification certifies
quality gates or measured native performance.

---

### `dsr release`

Upload artifacts to GitHub Release.

```bash
dsr release --repo <name> --version <tag> [--draft] [--prerelease] [--dispatch]
```

| Flag | Default | Description |
|------|---------|-------------|
| `--repo` | (required) | Repository name |
| `--version` | (required) | Release version/tag |
| `--draft` | false | Keep the verified release as a draft |
| `--prerelease` | false | Mark as prerelease |
| `--artifacts` | auto | Artifact directory |
| `--verify-upgrade` | false | After successful public publication, run the primary executable's configured update check against the released version |
| `--verify-upgrade-host` | none | Repeatable configured host names or comma-separated list for post-release checks; implies `--verify-upgrade` |
| `--verify-upgrade-platform` | none | Repeatable platform names or comma-separated list; selects matching enabled hosts or filters explicit hosts; implies `--verify-upgrade` |
| `--verify-upgrade-all-hosts` | false | Check every enabled host; conflicts with explicit host names and implies `--verify-upgrade` |
| `--dispatch` | false | Trigger repository dispatch hooks after release |
| `--no-dispatch` | false | Disable repository dispatch for this run |
| `--dispatch-event` | `dsr_release` | Override dispatch event type |
| `--dispatch-repos` | config/env | Comma-separated override of dispatch targets |
| `--dispatch-retry-uncertain` | false | Enable dispatch and deliberately resend uncertain saved deliveries; duplicates are possible |
| `--no-manifest` | false | Upload an artifacts directory that has no build manifest, as-is |
| `--resume` | false | Reverify retained uploads and complete an owned interrupted publication |
| `--publish-draft` | false | With `--resume`, explicitly publish an ordinary draft using its original private creation custody |
| `--sbom` | `sbom.enabled`, default false | Generate and verify complete SBOM coverage before ordinary publication |
| `--no-sbom` | false | Disable automatic generation without discarding retained public metadata |
| `--sbom-format` | `sbom.format`, default `spdx` | Select `spdx` or `cyclonedx` and enable generation |

Ordinary release publication bounds its preliminary `git ls-remote` origin-tag
inspection by `GH_API_TIMEOUT` (default 60 seconds), including credential helpers
and owned child processes. The observation receives closed stdin. A deadline or
interruption returns exit `5` at `details.interruption.stage: "origin_tag"`
before artifact custody or publication. Ordinary Git fatal status `128` and SSH
transport failure `255` still defer to the authoritative GitHub tag checks.

Binary publication, strict draft finalization, and `release verify --fix` hold
the same kernel leases used by build collection and artifact pruning, from
before the first artifact/manifest read through upload, repair or finalization
and final verification.
Both the canonical tag and possible original version
namespace are protected, such as `v1.2.3` and `1.2.3`. Another build, publisher or
inherited worker holding either lease blocks the operation with exit `2`;
unverifiable custody refuses with exit `4`. Tool/version components contain at
most 128 letters, digits, `.`, `_`, `+` or `-`, starting with a letter or digit.

Fallback may lend its existing lease through the inherited descriptor registry.
The release command verifies the descriptor, stable lease inode, owner record
and actual kernel custody; an environment flag alone cannot bypass acquisition.
It releases only leases it acquired itself, including on early errors, and
preserves the caller's ownership and traps. Checked cleanup occurs before the
final result; cleanup failure reports an error even if uploads completed.
Custody refusals and cleanup failures identify `details.stage: "build_custody"`
with an error message. Global `--dry-run` and verification without `--fix`
perform no lease creation, acquisition or borrowing, so their observations do
not reserve the artifact set.

Strict `dsr release finalize` supervises both its public command and its
lock-owning publication phase. HUP, INT and TERM stop new work, drain owned
local process groups, and return exit code `5`. JSON mode emits one
`release-finalize` error envelope after cleanup; partial or completed output
from an interrupted worker cannot become a success response. Build custody
remains held until publication descendants stop, including transports behind
nested timeout helpers. Loss of the waiting CLI also triggers cleanup, though
an already-killed caller cannot emit a result. Sourced callers retain their
signal traps and borrowed fallback leases.

Cancellation cannot recall a request GitHub has already accepted. The original
private creation response and pending finalization evidence remain available;
retrying the same command rechecks exact local and remote evidence before
reporting success or attempting promotion again.
A cancellation reported by the publication adapter also returns exit `5`,
without a subsequent remote read, publication retry, or draft restoration.
The error envelope includes `details.interruption` with `stage: "publish"`,
the original adapter `exit_code`, and `outcome: "unconfirmed"`.
`details.draft` records the last completed metadata observation that matched
the retained release. `create_response`, `finalization_tmpdir`, and
`pending_receipt` identify the retained recovery inputs; the original
creation response and pending receipt keep their exact bytes. Explicitly
rerunning finalization recognizes an already accepted publication without
reuploading assets or restoring the release to a draft. Ordinary retryable
transport failures continue to reconcile using fresh remote evidence.

Strict `release` and standalone `release finalize` preserve terminal status
through paginated asset inventories, signed-byte downloads, source-tag and
immutable-ruleset checks, raw-installer verification, preflight, and bound draft
restoration. A stop during these checks returns exit `5` with interruption
stage `verification` or `restore` and the original terminal status. No further
read, retry, compensating write, or dispatch runs after the stop. Visibility
comes only from a completed observation matching the retained release
identity; partial transport output never establishes it. Explicit retry
rechecks the original custody and can finish the same release without
reuploading verified assets. An ordinary raw-download proxy/DNS exit `5`
remains a verification failure rather than an adapter cancellation.

New ordinary releases are created as private drafts. DSR freezes every selected
asset name, size, and SHA-256, including the manifest, generated checksums, and
selected metadata sidecars. It verifies the complete remote inventory and
release metadata before publishing the original release ID, then repeats the
verification against the public release. A manifest's declared `source.git_sha`
must be a nonzero 40-character lowercase Git SHA and agree with any available
local tag. Its pin remains authoritative without the original checkout and is
retained in the private creation intent and `target_commitish`. Malformed
source objects or declared hashes fail with exit 4 before remote mutation;
truly absent legacy source evidence remains optional. An existing remote tag
must resolve to the selected pin before creation, each upload, and final
verification, including ordinary `--resume` into a release created elsewhere.
The resolved Git reference, not a potentially mutable branch name in release
metadata, provides source authority. A missing tag is allowed before
publication only after an uncached, validated Git reference collection proves
that the exact tag is absent, including when similarly named tags exist.
Publishing creates the tag at the pinned commit; the public release must then
resolve to that exact commit. An unavailable or malformed absence check fails
closed.
An unowned draft cannot authorize tag creation. Recovery preserves an original
private intent's source pin even if the original checkout has disappeared;
an older unpinned creation intent cannot be upgraded using a newly declared
manifest pin. Explicit `--verify-tag` requires an existing remote tag, including
when a manifest pin is available. Without a local or manifest pin, it resolves
and pins the remote commit; an absent or unreadable tag fails with exit 7.
An upload, inventory, source, or publication failure suppresses dispatch and
upgrade hooks. A failed publication can be returned to draft only while its
current nonce and metadata still prove ownership.

`dsr release verify TOOL VERSION --artifacts DIR` selects an existing local
artifact directory for manifest verification, `--fix` repair, and complete
`--checksums` / `--verify-checksums` audits. Directory aliases resolve to their
physical path. An explicit selection requires its own
`<tool>-<tag>-manifest.json`; it never falls back to a default-state manifest or
payload. Declared tool/version identity and successful-build fields must not
contradict the selected release. Omitting `--artifacts` retains the existing
default directory and legacy sidecar-manifest lookup.

For a recipe with `publication_mode: source-only`, `dsr release verify TOOL
VERSION` verifies the explicit zero-asset contract without using a binary build
manifest. Use `dsr release verify TOOL --tag EXACT_TAG` for a crate or workspace
tag; select exactly one version or exact tag. The exact-tag grammar and source
admission are the same as `release source-only`: the configured checkout must
be clean, its origin must match the configured repository, and HEAD, the peeled
local tag and the peeled GitHub tag must identify the same commit. To verify a
historical release, first check out that tag in the configured source checkout.

Source-only verification selects a unique release for the exact tag, binds its
ID and source commit, and reads the complete paginated asset inventory between
matching release observations. It rechecks source identity and the unchanged
recipe and legacy-registry dependency before success. Any uploaded or unfinished
asset makes the release incomplete (exit `1`), including assets omitted from the
release response's embedded array. `enabled: false` still permits explicit
verification. The JSON report identifies `publication_mode: "source-only"`,
zero expected assets and the verified source commit. This read-only command
does not authenticate a signing key or establish original draft-creation custody.

Source-only recipes reject `--fix`, `--artifacts` and checksum-audit options
with exit `4`; none can upload binaries into a zero-asset release. Retained native
build manifests do not change that restriction. Ordinary binary recipes continue
to use the manifest and repair behavior below, and do not accept exact `--tag`.

Ordinary manifest verification compares declared byte counts and SHA256 hashes
against GitHub's complete release asset inventory. A conflicting size or
advertised digest makes the release incomplete (exit `1`), even when the name
matches. Present manifest sizes must be nonnegative safe integers, and present
hashes must be 64 lowercase hexadecimal characters; malformed evidence returns
`4`. Legacy omitted fields and absent API digests are reported separately in
`details.assets.size_unverified` and `digest_unverified`. Metadata verification
does not download payloads or authenticate signatures; `--verify-checksums`
performs the complete byte audit.

When an ordinary manifest declares `source.git_sha`, read-only verification and
`--fix --dry-run` resolve the actual remote tag to that commit before and after
the asset read. Annotated tags are peeled to their commits. Missing, changed or
unavailable source evidence prevents success; the result records expected and
observed commits in `details.verification.source`. The selected manifest must
also retain its original hash through the final source observation. Known asset
size or digest conflicts prevent repair uploads and produce no planned upload
in a repair preview.

For interrupted publication from custom output, use the same directory in
creation, repair, and finalization:

```bash
dsr release verify demo 1.2.3 --artifacts '/srv/build outputs/demo' --fix --dry-run
dsr release verify demo 1.2.3 --artifacts '/srv/build outputs/demo' --fix
```

The complete-checksum supervisor resolves the selection once and forwards that
same path to its metadata checks before and after auditing and to any requested
repair. Retargeting the original directory alias cannot redirect a later phase.
The selected artifact directory and the audit's `--checksum-output-dir` have
separate purposes: the former holds the original build output and manifest;
the latter holds downloaded verification evidence. Dry-run repair does not
create an artifact directory, materialize sidecars, or upload files.

Strict `release verify --fix` and its preview derive missing names from the
complete paginated inventory of the selected draft. GitHub can truncate the
asset list embedded in release metadata. An unavailable inventory, unexpected
asset, conflicting digest, unfinished upload, or upload URL for another
repository or release blocks repair. Before each upload or local sidecar
write, DSR compares the full draft inventory with the observed asset IDs
and any successful upload receipts. It checks the pinned tag commit before
each upload. If another publisher replaces an asset, even with identical
bytes, run a fresh verification to inspect the new inventory.

Ordinary `dsr release verify TOOL VERSION --fix` binds repair to the observed
GitHub release ID and a validated local manifest. It uploads through the shared
verified upload helper and never clobbers existing assets. It verifies every
required name, size, hash, and uploaded asset ID against one complete, fresh
paginated inventory, including on reruns where no names appear missing.
It freezes the selected manifest before remote discovery. A declared
`source.git_sha` must be a nonzero 40-character lowercase commit SHA; malformed
source declarations fail locally with exit 4. When the manifest declares a
source commit, repair resolves the actual Git tag before each upload and again
after the final inventory and byte checks. Annotated tags are peeled to their
commit, independently of the release's `target_commitish` branch name. A missing,
unavailable, or changed tag blocks uploads or leaves the repair incomplete,
including when every expected asset already exists. Repair cannot create a
missing tag, even for a draft. Legacy manifests that omit `source` or
`source.git_sha` retain their existing unpinned behavior.
Empty or invalid local manifests cannot authorize repair. Release identity,
source tag, and local manifest or payload changes prevent success. A nominal upload acknowledgement
cannot remove an asset from the missing list. Ordinary and strict repair hold
artifact custody through the complete local and remote rechecks, including
strict checksum-sidecar materialization. Repair failures appear in
`details.repair.errors` when present; normal verification and dry-run output keep
their existing shape.

Ordinary repair stops on a terminal adapter status during release discovery,
release-ID or tag context checks, source-ref verification, uploads, final
paginated inventory, or remote asset-byte verification. It returns exit `5`
with one `details.interruption` object containing the original `exit_code`,
`stage: "verification"` or `"upload"`, and `outcome: "unconfirmed"`. No later
GitHub read or upload runs in that invocation. Local artifacts and manifest
custody remain unchanged, and owned build leases are released. A fresh explicit
repair verifies the selected release and already accepted bytes before uploading
only missing assets. Local validation errors retain ordinary failure semantics;
raw curl exit `5` remains a transport failure with bounded reconciliation.

Downstream dispatch uses a persistent outbox keyed by the source repository and
GitHub release ID. Accepted destinations are skipped across process restarts;
definitively rejected destinations can retry, and uncertain POSTs require an
explicit resend decision. Authentication, dependency, and local preparation
failures known to occur before transport are recorded as `blocked` and can resume
normally. Their receipts count zero HTTP attempts, or only earlier definitive
rate-limit rejections if preparation fails before a later retry. Missing
receipts, interrupted transports, and unreadable transport outcomes remain
uncertain. The complete request plan and verified public release are retained.
Before each POST, DSR rechecks the release ID, visibility, tag
commit, and exact paginated asset inventory, downloading and hashing assets when
GitHub supplies no digest. Changed plans or publication evidence refuse delivery.
Explicit `dispatch.enabled: false` in repository or global configuration remains
disabled even when destination repositories are present.

Successful publication retains its successful exit status if a downstream hook
fails. Inspect `details.dispatch.status`, `exit_code`, `outbox_file`, and `results`
for the separate delivery outcome. The payload preserves the configured event
(`dsr_release` by default), uses `version` without a leading `v`, and uses the
stable `run_id: release-<GitHub-release-ID>` plus a per-destination `delivery_id`.

Use `dsr release dispatch --outbox /absolute/path/state.json` to recover only the
saved downstream handoff, including for an already-public strict release. It
uses the saved exact requests and requires the same public release; it does not
need local build artifacts or upload or publish again. Add `--retry-uncertain`
only to authorize resending unknown outcomes. `--status` reads the saved outcome
offline and preserves its exit code; `--dry-run` gives an offline preview with
exit zero. Both preserve the state bytes and make no network requests. Missing,
conflicting, corrupt, nonprivate, or relocated state is refused. See
[dispatch recovery](DISPATCH.md) for the full contract.

Repository-configured strict `release finalize` requires exactly one of
`--no-dispatch` and `--dispatch`. The latter completes the configured handoff
after signed verification, publication and successful receipt retention, using
the same guarded release-ID outbox. It accepts `--dispatch-event` and
`--dispatch-repos` overrides; these require `--dispatch`. Explicit delivery
overrides configured opt-outs. Delivery failure remains separate in
`details.dispatch` without changing successful publication's exit zero.
Dry-run and `--no-dispatch` create no downstream work. Already-public retries
re-verify original custody and skip accepted destinations; uncertain resends
still require `release dispatch --outbox PATH --retry-uncertain`.

Ordinary creation requires Python 3 to preserve its original POST response and
immutable publication intent in a private directory under
`$DSR_STATE_DIR/releases`. `details.staging_receipt` identifies that intent;
`details.artifacts_dir` records the canonical artifact directory. Keep this
state directory when retrying with `dsr release TOOL VERSION --resume` and the
same `--artifacts` directory. Recovery rechecks the original response, the
complete frozen input plan, and actual GitHub bytes. It uploads only missing
assets and publishes an owned draft whose original intent was public, including
after an interrupted publish response. It refuses ambiguous, changed, or lost
creation custody. Upload journals alone never authorize publication.

Verified uploads and reused assets update a private, atomic upload receipt at
`$DSR_STATE_DIR/releases/<tool>-<tag>-upload.json`. Successful publication keeps
this receipt so `prune --keep-releases` continues to retain the local artifact
set. Drafts and partial uploads retain their receipts too, preserving inputs for
finalization or retry. Resume still verifies the actual remote assets; a saved
receipt never authorizes skipping verification or publishing a draft.

An upload or creation adapter cancellation, transport signal, or expired supervision
deadline stops the release with exit `5`. Ordinary publication also stops on
interruption during final verification, publication, or restoration of a draft.
This includes interrupted release metadata, asset inventory, source-tag reads,
and downloads used to verify existing assets.
The same rule applies before creation and upload: explicit tag verification,
source and absent-tag checks, `--resume` discovery, and the existing-release
lookup after an ordinary create conflict all require a successful observation.
A failed lookup cannot authorize uploads merely because it emitted a complete
JSON response before returning nonzero. Ordinary lookup failures keep their
release-failure status; cancellation and deadline expiry retain their original
adapter status in the interruption result.
The stopped invocation performs no later upload, reconciliation, promotion,
draft restoration, or dispatch. JSON output records
`details.verification: "interrupted"` and an `interruption` object containing
`stage: "create"`, `"upload"`, `"verification"`, `"publish"`, or `"restore"`,
the original adapter `exit_code`, and `outcome: "unconfirmed"`.
The `draft` field describes the last observed visibility; interruption cannot
establish whether GitHub accepted the in-flight request. Original creation
custody and any verified upload receipts remain available. Explicitly resume
to reconcile the retained bytes before continuing. Strict fallback repair
preserves the same interrupted exit and publication handoff, so a watcher blocks
automatic retries even when GitHub accepted the upload before cancellation.

Strict contract publication also stops immediately when its publish PATCH
is interrupted, whether GitHub accepted it or left the release as a draft.
The original creation response remains unchanged; a later explicit finalization
observes current visibility and publishes only when the release is still a draft.
An interrupted publish never triggers compensating restoration or downstream
dispatch in that invocation.

Interrupted creation reports `details.creation_custody_dir`, retaining its
pending intent without treating partial transport output as a successful
original POST response. A draft missing that original response cannot be
adopted automatically by a later retry.
For ordinary releases, an interrupted publication or draft-restoration PATCH is
never followed by an automatic read or compensating PATCH in that invocation. The last completed,
validated metadata observation determines `draft`; a failed request's partial
output cannot update it. Explicit resume rereads GitHub and verifies the
original release identity and complete asset bytes before deciding whether a
publication PATCH is still needed. A publication accepted before cancellation
is recognized without reuploading assets or making the release private again.
An explicitly private original intent still requires `--publish-draft` when
resuming a release that remains a draft; an interrupted promotion never rewrites
that intent to authorize a future plain resume.
Ordinary retryable network errors retain their existing bounded reconciliation
behavior; an exhausted curl proxy lookup is a network failure, not caller
cancellation.

An explicitly requested draft remains private when a later `--resume` omits
`--draft`; an unrelated existing draft also remains private. Existing public
releases without staged creation custody retain ordinary upload behavior.
To explicitly publish a draft created by DSR, use:

```bash
dsr release TOOL VERSION --artifacts /absolute/path/to/artifacts --resume --publish-draft
```

This requires the original private creation response and frozen input plan.
It reuses matching uploads, completes missing uploads, and verifies the exact
release ID, metadata, pinned source, complete asset inventory and hashes before
publishing. The original receipt files retain their bytes and identities;
promotion authorization applies only to the invocation with `--publish-draft`.
If publication fails while the release is still private, retry with the same
flag. A plain `--resume` continues to honor the original draft request. If a
publish response is lost, an exact public verification can confirm success;
repeating the command verifies the public release without another publish.
`--publish-draft` conflicts with `--draft` and requires `--resume`. Strict
contracts continue to use `dsr release finalize` with their original creation
response. `details.promotion_requested` records the explicit flag; dry-run
reports the requested plan without contacting GitHub or asserting that remote
promotion admission has passed.

If a user subsequently publishes an explicitly requested draft on GitHub,
`--resume` verifies its original complete artifact plan without changing its
visibility, including on verification failure. Requesting `--draft` for an
already-public release still refuses before upload.
The same visibility protection applies when `--publish-draft` observes that
the owned release was already public at the start of recovery.
`--draft` on a retry can keep an owned public-intent draft private for that
invocation without changing its retained publication intent.

Automatic SBOM generation selects every payload from the exact build manifest,
including aliases and runtime metadata explicitly listed as artifacts. It
verifies all payload/document pairs before any remote mutation and publishes
the individual documents plus `sbom-manifest.spdx.json` or
`sbom-manifest.cdx.json`. Per-document `.dsr.json` receipts and the private
`sbom-plan` remain local. Completed verified scans survive interruption; changed
payloads, documents, or coverage block publication. A dry run reports the full
planned upload set without scanning or writing files.

`details.sbom` reports `enabled`, `status` (`disabled`, `planned`, or `verified`),
and `published`. Enabled reports include `format`, aggregate `filename`,
`artifact_count`, the complete public `files` list, and `manifest_sha256` (null
for a plan). Verified describes local coverage; `published` becomes true only
after a successful public-release verification. `--no-sbom` overrides configured
generation but cannot remove metadata frozen into a previous publication plan.
A format combined with `--no-sbom`, generation without a manifest, or generation
for a strict closed contract returns `4`. See [SBOM generation](SBOM.md).

An ordinary release publishes the build manifest's artifacts. `dsr build`
publishes the manifest only after every target, artifact collection, packaging,
manifest rewrite, and completion-state write succeeds. A run/source-bound
publication receipt blocks its output directory from the start of a real build
until that final commit; private manifest staging is also non-publishable.
Failed or interrupted builds remain blocked even with `--no-manifest`.
`--resume` revalidates retained target receipts and retries unfinished packaging
or publication without recompiling verified completed targets. A completed
build's receipt binds the final manifest name and SHA-256 as well as its run
and source identity; a missing or changed manifest is refused with exit 4.
Dry runs and `--sync-only` do not change existing publication state.

For an external artifact directory without a DSR publication receipt, a missing
manifest causes exit 4 unless `--no-manifest` is given (no completeness check,
no checksums).
The manifest's `source.git_sha` pins publication independently of an available
checkout and must agree with any local tag (exit 4 otherwise). Origin must not
hold a different commit under that tag. DSR also resolves the configured
GitHub repository's tag directly; conflicting or unreadable source identity
blocks creation and uploads. A tag GitHub does not have yet is created at the
pinned commit (`target_commitish`) only after absence is proved and the draft's
creation custody is verified. `dsr build --version` likewise exits 4 when the
version's tag exists and the checkout is at another commit. `--draft` against a
release that already exists and is published exits 7 without uploading
(dropping `--draft` adds the assets to it).

`dsr build --json` reports `repo`, `run_id` (the build run that `--resume=`
takes), `manifest_path` (set only when every task succeeded) and one object
per build task: `platform`, `host`, `method`, `status`
(`success`/`failed`/`timeout`, or `skipped` when not attempted), and when known
`target_triple`, `task_key`, `artifact_path`, `artifact_paths`, `error` and
`duration_ms`. A native matrix therefore reports multiple rows with the same
platform, preserving each variant's result; `total`, `success` and `failed`
count tasks. `artifact_paths` is authoritative when present and nonempty.
Each target also retains its `build_influence_env` and complete `cargo_isolation`
object when the worker produced them. This includes dependency-cache receipts,
available toolchain identities, and the strict Windows Cargo context summary.
The values agree with the durable target result and manifest build-environment
receipt. Failed attempts retain the evidence available before failure;
unattempted targets do not receive fabricated provenance.

Strict native Windows Go, Bun and TypeScript builds compile in a fresh private
source stage for each attempt. DSR reconstructs the main and pinned sibling
trees from their authenticated Git archives, preserves their relative layout,
and verifies all originals and staged trees before launching the configured
command. In-tree executables and dependency installation therefore leave the
immutable source snapshots intact. Original snapshots are verified again after
the command, before artifact collection; changed sources or a failed compiler
cannot authorize collection. Retries receive a different stage and collected
artifact path. The shared staging mechanism preserves each language's compiler
policy: Bun and TypeScript do not acquire Go environment-policy receipts.

Strict native Bun and TypeScript builds on Linux and macOS also preserve pinned
`sibling_crates` beside each private source stage, so relative imports such as
`../dep/dep.ts` resolve to the configured Git revision. DSR copies these roots
from the admitted immutable snapshots and verifies every copied tree against
its pinned archive and manifest before the build command runs. Missing or
changed sibling inputs refuse compilation, and the final source check still
requires the original snapshots to be unchanged before publication.

Generated native Bun and TypeScript recipes also support a selected package
whose lockfile belongs to an enclosing committed workspace. DSR admits the
nearest locked ancestor only when its `workspaces` array or
`workspaces.packages` includes the named selected package. Literal paths,
segment `*` and `?`, recursive `**`, and `!` exclusions are supported; explicit
literal membership takes precedence over glob exclusions. Unsupported patterns,
unsafe or malformed relevant manifests, and missing workspace membership refuse
generation with guidance to provide an explicit `build_cmd`. The command runs
`bun install --frozen-lockfile --ignore-scripts` at the admitted root, then builds
the selected package's complete executable family in the private source stage.
All selection metadata comes from the release commit; current working-tree
changes cannot alter the generated release recipe.

Strict native Bun and TypeScript commands retain their recognized direct source
selectors: the entrypoint, `--tsconfig-override`, `--asset`, and
`--compile-executable-path`. Each must name a literal relative file in the pinned
main, configured sibling, or recursive submodule Git trees before any recipe
command executes. Committed nested files and confined terminal file links are
supported. Absolute or external paths, missing or untracked entries, directory
links and Git metadata paths are refused. Output paths are admitted separately;
an absolute `--outfile` does not authorize an absolute source input.

Direct commands may select a committed project directory with literal shell
`cd`/`command cd` or `env -C`, including a configured sibling project. For example:

```bash
cd packages/cli && bun build --compile main.ts --outfile tool
env -C packages/cli bun build --compile main.ts
```

Every original directory traversal is checked against the pinned Git graph,
before `..` is simplified. Missing, untracked or linked directories, Git metadata
and traversal outside that graph are refused before the recipe executes. File
selectors and relative output paths resolve from the admitted final directory.
Inherited `CDPATH`/`cdpath` is cleared before direct Bun execution; an explicit
nonempty recipe selector is refused. Repeated `-C` options in one `env` wrapper,
`env`- or `exec`-wrapped `cd`, and Bun's global `--cwd` remain unsupported because
they do not establish the shell context described by this direct-command plan.
Ordinary native builds use the same literal directory/output planner without
claiming a pinned Git source policy.

Successful strict native results bind the source selections, final directory
and original directory traversals to `DSR_BUN_SOURCE_POLICY=2`,
`DSR_BUN_SOURCE_SCOPE`, `DSR_BUN_SOURCE_INPUTS_SHA256`, and the release SHA/ref in
`build_influence_env`. Resume and strict publication regenerate the source
policy; missing, changed or older v1 evidence, or removed native target rows,
require a fresh build. Moving the private build stage does not change the
receipt's logical source identity. Opaque reviewed scripts such as
`bun run build` retain their existing behavior and carry
`DSR_BUN_SOURCE_SCOPE=opaque`. This policy attests recognized direct file and
directory selectors; it does not establish complete transitive-import,
dependency-cache, compiler-environment or build-command provenance.

Strict native Go results retain `DSR_GO_ENV_POLICY=4` in `build_influence_env`,
together with the effective reviewed Go selectors and release source identity.
Workers clear inherited compiler, architecture, cgo and workspace selectors,
including the complete `PKG_CONFIG` / `PKG_CONFIG_*` family on Unix and Windows.
They also clear C compiler search selectors (`CPATH`, `C_INCLUDE_PATH`,
`CPLUS_INCLUDE_PATH`, `OBJC_INCLUDE_PATH`, `LIBRARY_PATH`, `COMPILER_PATH` and
`GCC_EXEC_PREFIX`) before applying reviewed values. These settings can change
cgo header bytes, linked libraries or compiler subprocesses independently of
Go's flags; intentional recipe values are retained literally in the receipt.
Reviewed pkg-config executable, package search path, sysroot and filtering settings
must use portable uppercase identifiers in the recipe; every configured family
member is retained in the receipt. Workers enforce `GOENV=off` and default to
empty `GOFLAGS`, `GOTOOLCHAIN=local` and `GO111MODULE=on` before applying the recipe.
Governed selector values are literal, including dollar signs in pkg-config paths;
unrelated Unix recipe environment values retain their existing shell expansion.
Proxy credentials and unrelated cache settings are excluded from this receipt.

`GOWORK` selects the pinned main repository's root `go.work` by default, or
`off` when absent. An explicit portable relative path or controller checkout
path must select a committed regular file within the admitted main or sibling
Git graph; an external file, linked workfile or persistent `GOENV` file is
refused. The worker receives the path in its private stage. The receipt retains
`DSR_GO_WORKFILE` (graph-relative path), `DSR_GO_WORKFILE_SHA256` and
`DSR_GO_WORKFILE_GIT_SHA`; all three are empty when workspace mode is off.

Local Go source references must stay within that same pinned graph. Before
native source staging, DSR inspects every committed `go.mod` local `replace`
directive and the selected workfile's `use` and local `replace` directives,
including manifests in pinned Git submodules. Each referenced directory must
resolve through committed directories to a committed regular `go.mod` in the
main or an explicitly pinned sibling root. Relative sibling paths such as
`../shared` remain supported; absolute paths, escapes, symlink traversals and
untracked module roots are refused. Go quoted-string escapes are decoded before
containment checks. All committed module manifests are checked, including
currently inactive replacements, because a reviewed build command can select
any of those modules. Versioned module replacements remain supported.

Direct `go build` and `go install` commands must also select their local source
from that graph. DSR checks the original `cd`, `env -C`, `go -C`, local package
and `.go` file operands before compilation, including when `-o` names an explicit
output file. Each source operand must be relative and traverse committed
paths; absolute source paths, escapes, missing or untracked inputs and linked
directories are refused. Relative pinned siblings, nested submodules, `./...`
package patterns and safe final tracked file links remain supported. Absolute
output destinations remain supported independently. Directory traversal is
checked before normalization, so `linked/..` cannot hide an external input.

Strict Go workers clear inherited `CDPATH` and zsh's `cdpath` alias, bind empty
`CDPATH` in the policy receipt, and reject nonempty configured search paths.
Direct shell directory changes also retain their effective search path at each
step, so a later `unset` cannot conceal a previous redirected `cd`. Bare `-` or
`+` directory-stack/option forms are refused; use `./-` or `./+1` for literal
committed directory names. Direct operations must preserve managed `GOENV=off`
and the selected staged `GOWORK`; removing those settings or selecting a
non-off workfile inside the command is refused. Configure intentional workfile
selection in the recipe's `env`, where its Git identity can be checked.

Native strict builds refuse nonempty Go `-overlay` and `-modfile` selections.
An overlay can replace otherwise pinned source files, and an alternate module
file can replace the admitted dependency graph without changing the recorded
flag path. These formats do not yet have a pinned-source materialization
contract. Use committed source files and the admitted `go.mod`/`go.work` graph;
literal empty forms such as `-overlay=` and `-modfile ""` remain valid.
The check covers configured `GOFLAGS` using Go's field-quoting rules, literal
direct Go arguments, inline or `env`-supplied `GOFLAGS`, and shell or PowerShell
assignments in compound recipes. Common transparent prefixes such as
`command -p`, `exec -a`, and literal `env -S` commands are inspected too;
`env -S` escape or variable expansion is refused because it cannot be treated
as a literal command. Other flag values, including quoted linker arguments,
remain data. It does not execute or sandbox arbitrary recipe scripts.

The same source-path admission runs again when constructing each worker's
compiler policy and when validating retained output for resume or publication.
It does not need a Go compiler on the coordinator and does not fetch dependency
modules. Direct-command validation uses the same expanded version, binary and
target tokens as the worker. It checks pinned module/workspace metadata and
supported direct local-source selectors; it does not interpret opaque reviewed
build scripts or authenticate downloaded module-cache bytes.

Strict Go resume validates both embedded results and immutable result sidecars
against the current recipe and pinned workfile identity before changing the
checkpoint or dispatching workers. Publication requires exactly one matching
native receipt for each configured native contract target; removing, duplicating
or relabelling rows cannot bypass this requirement. Older strict Go outputs
without current policy evidence, including policy-1 outputs that did not isolate
the pkg-config selector family, policy-2 outputs that did not isolate C compiler
search selectors, and policy-3 outputs without direct-source admission, require a
fresh release build before resume or publication. Changing an old receipt's
marker is not a substitute for rebuilding.
This policy does not attest the installed Go executable or all downloaded
dependency-cache bytes.

Native results also retain `native_execution`: the observed `phase`, configured
`timeout_seconds` and `transport_timeout_seconds`, original `command_exit_code`,
`failure_kind` (`command`, `validation`, or null), and
`build_program_dispatched`. The source-verification and toolchain-observation
phases use the sync budget; the final build program uses the build budget, with
transport cleanup grace recorded separately. A successful observation whose
receipt fails validation retains command exit zero and a `failure_kind` of
`"validation"`. A timeout return is still normalized to target status `timeout`
and DSR exit 5, with raw exit 124 retained. That code alone does not prove that
the host supervisor fired: inspect the private native attempt `log_file`, which
is distinct from the coordinator worker transcript at `log_path`.

`build_program_dispatched: false` means the final build transport was not called.
True records dispatch only; source/toolchain checks inside the guarded program
can still refuse execution before Cargo or rustc starts. Successful post-build
verification leaves the build-command observation intact; failed post-build
verification records its own phase. A later archive or collection failure does
not turn a successful command into a compiler failure. Earlier admission
refusals without an execution observation omit this object.
Native per-target `duration_seconds` is converted to `duration_ms` in public
JSON when a millisecond measurement is absent; an existing millisecond value,
including zero, takes precedence. This elapsed time includes native preparation
and verification and is not a compiler-only timing.

Native targets build on the host their source was synced to. Manifest artifacts
and build-environment receipts retain the native task's selected triple; flat
raw payload names are qualified when needed, while archive members keep the
configured executable name.

Every native Unix compiler program runs inside a host-side process supervisor
requiring Python 3.9+ with POSIX process-group support. Its private group is
retired on completion, timeout, cancellation, or output-transport loss; an
independent anchor also enforces the deadline or notices a killed supervisor.
The normal build exit status and stdout/stderr are preserved. Timeout returns
124 from the host guard. The outer transport receives ten extra seconds for
cleanup, while the host deadline remains the configured build timeout. Builds
receive EOF on stdin. A missing host runtime returns dependency error 3 before
the compiler runs. Commands that deliberately detach into a new session are
outside this process-group boundary. Strict Rust still requires Python 3.11+.

Remote native artifact collection applies `DSR_SYNC_TIMEOUT` to each complete
SSH stream or SCP download, including owned descendants. This covers strict
Unix and Windows collection and ordinary primary, filename-fallback, archive
member and companion downloads. Collection has its own transfer budget after
compilation finishes. A failed transfer cannot admit partial bytes; successful
compiler execution evidence remains separate from the collection failure.
Private partial files and their existing identities are retained for diagnosis.

A signal interruption during collection stops filename retries, remaining
executable transfers, archive members, companion downloads and archive creation.
The failed target retains the original interruption status and advertises no
completed artifact family. The coordinator stops queued targets and drains active
peers after retaining that interrupted target's result; an explicit resume can
retry unfinished targets. A completed successful target receipt remains valid if
its worker later terminates during cleanup. SSH failures and supervised transfer
deadlines retain their existing error handling.

The ordinary tar fallback supervises the entire source-transfer pipeline under
the same deadline: Git file selection, archive creation and the SSH receiver.
A stalled local producer cannot keep a build waiting after the receiver has
timed out or refused the transfer. Cancellation drains ordinary producer and
receiver descendants before the supervisor returns. The caller's input remains
separate from archive bytes, and a failed producer is still a failed transfer
even if the receiver extracted a complete archive.

Windows launcher uploads for metadata inspection and native compilation use the
controller's source-sync deadline (`DSR_SYNC_TIMEOUT`, default 1800 seconds).
The complete SCP process and its owned descendants are supervised, with stdin
closed and transfer diagnostics on stderr. A timeout or failed upload refuses
dispatch before returning a launcher; retained local and partial remote files
remain available for diagnosis, and a retry uses a fresh private destination.

Native Windows guards retain the complete compiler program as `payload.ps1`
beside the staged launcher and start PowerShell with a quoted `-File` path.
The program's size therefore does not become a child command-line argument.
The payload is created exclusively, flushed, scanned with the existing Defender
policy, and checked against its original bytes under a held read handle before
launch. Directory-chain handles prevent ancestor substitution during execution;
linked files, reparses, conflicting existing payloads and changed bytes are
refused. The file preserves Unicode with a UTF-8 BOM and remains as attempt
evidence. The child still starts suspended, enters its owned kill-on-close Job
Object, and only then resumes. Normal exit status is preserved; the host-side
deadline returns 124 after stopping the job.

The manifest also retains `requested_targets` when supplied by the orchestrator.
For native matrices, both generation and release admission reconcile selected
triples, environment receipts and retained payloads. Individual act receipts can
still supply variants or cross-platform assets from one workflow job, but a
successful ordinary build must retain a primary payload for every configured
triple of each requested or declared platform. Missing coverage returns partial
failure and leaves output non-publishable, with no completed manifest. Ordinary
release rechecks this inventory before checksum generation or any GitHub
mutation. Companions, checksum/signature sidecars, SBOMs and build manifests
cannot satisfy primary coverage. Multi-variant legacy manifests require
explicit payload platform identities; complete selected platform subsets do
not require unrelated configured platforms. Shared compatibility aliases
belong to the primary variant for both native and workflow packaging, including
cross-format conversion; a distinct alias for every secondary is optional.

When a repository opts into `release_contract`, DSR creates a new empty draft,
uploads only the contracted primaries, their checksum sidecars, the regular
files explicitly listed by the optional `exact_additional_assets` array, and
the generated build manifest under the one or two literal `.json` names in the
optional `build_manifest_assets` array (bound to the frozen manifest's SHA-256
and size; the build manifest is not published otherwise). Every
planned file is bound by exact basename, byte size, and SHA-256 before upload;
unsafe names, case-fold collisions, symlinks, missing files, and unlisted remote
assets fail closed. Publication occurs only after exact no-cache asset,
metadata, and tag-SHA verification. `--draft` keeps that verified draft
unpublished and suppresses dispatch and upgrade hooks.

Strict native builds trust the configured build host and its installed
compiler, linker, and Cargo subcommands. DSR isolates Cargo configuration and
records the explicit build-influence environment. Native Rust builds use
independent Cargo homes. Strict Unix and Windows builds copy dependency inputs
selected by the committed `Cargo.lock`: checksum-matching archives, corresponding sparse index
records or matching legacy Git indexes, and Git databases containing pinned
commits. Cargo recreates extracted registry sources and ordinary Git checkouts
offline; ambient `registry/src` trees and unrelated Git checkouts are not opened
or copied, and unmatched crate archives do not enter the seed. A locked Git
commit with submodules additionally retains only its matching checkout, selected
by its exact HEAD, including self-contained nested Git stores needed for offline
resolution. Source authentication subsequently binds every child commit to its
parent's authenticated gitlink before seed admission. Candidate Git databases are
examined for locked revisions, and selected index storage is validated; unsafe
download candidates can still refuse preparation. A lockfile without Git
dependencies does not inspect the Git cache. Selection conservatively covers
all lockfile packages, not a minimal
target/feature graph, and selected Git databases/indexes retain their history.
Ordinary native Unix and Windows builds also select downloads from the source
workspace's `Cargo.lock` when it exists. An existing malformed or linked lockfile
refuses preparation; only an absent lockfile permits the unscoped private cache
snapshot. The selected lockfile digest is retained in the seed receipt. Ordinary
builds may fetch missing dependencies into their private home and do not gain
strict source-authentication authority from this cache selection.
Metadata and target attempts never compile through ambient cache symlinks or
Windows junctions. Strict metadata admits a retained seed only after successful
locked offline resolution and source authentication; retained seeds contain
the selected downloads and any necessary locked submodule checkouts. Ordinary
sources unpacked by metadata do not enter the seed. Retries verify the retained
inventory and original
lockfile selection before making another private copy. Windows holds the physical
lockfile against replacement or writes through metadata and seed admission.
The selected lockfile hash must match the authenticated source lockfile hash
before seed publication and controller admission. The selection kind,
lockfile hash, registry-package count and Git revisions are retained in the
seed summary under `cargo_isolation.dependency_cache.seed.selection`.
Collection requires the original seed-receipt digest and a valid final inventory,
retained under `cargo_isolation.dependency_cache` with `cache_reuse: []`.
Windows uses PowerShell 7 and native NTFS handles, rejects reparses and external
private-cache hardlinks, and records drive-qualified forward-slash paths.

Strict native Unix and Windows builds authenticate resolved dependency sources against
the workspace's committed `Cargo.lock` before admitting a reusable seed. Registry
archives must match their locked SHA-256 checksums, and their extracted files must
match the archive. Git checkout files must match the locked commit's Git objects.
Git submodules are authenticated recursively against the commit recorded in the
parent tree, with a maximum depth of 16 and a shared 500000-entry limit on Windows.
Every nested checkout must have its own regular `.git` directory and internal
object store. External administrative pointers, alternates, missing commits,
unlisted nested repositories and modified source bytes are refused. Windows
dependency symlinks and reparse points remain unsupported.
The gate follows the all-features metadata graph from every workspace member,
including members outside the default selection; unrelated cached packages do
not become source inputs. Vendored sources must remain inside the primary
workspace and use its separately verified committed snapshot as their authority.
This requires Python 3.11 or newer on Unix, or PowerShell 7.4 or newer on native
Windows. Windows uses .NET archive/JSON readers and held NTFS handles, refuses
reparse points, ambiguous paths and case-colliding archive members, and supports
Cargo-generated version 3/4 lockfiles. Unused patch records are parsed but never
contribute resolved-package authority. No Python installation is needed on the
Windows build host.

Strict native source export checks the ordinary Git tar stream against the
selected committed tree before choosing the transfer bytes. Complete archives
retain their existing bytes and hashes, including when export attributes have
no effect. When Git export attributes omit or substitute committed content,
the coordinator uses its authenticated raw-object exporter to retain the
complete source inventory and original blob bytes. Archive generation or
parsing failures refuse export; they do not authorize a fallback. The comparison
streams file contents without an additional archive spool. Staging, relocation,
final verification and exact-run resume derive the same selected archive hash.

Strict native project snapshots expand initialized submodules recursively from
the gitlink commits in their parent trees. The coordinator's shared Git object
reader authenticates every commit, tree and blob, then streams a deterministic
tar archive without copying mutable working-tree bytes or applying Git export
attributes. The original three-column manifest retains each `160000` repository
boundary and includes every selected child file. The coordinator-held archive
and manifest hashes continue to bind staging, independent final verification
and recovery; recovery reconstructs the same bytes from the pinned objects.

Self-contained child `.git` directories and ordinary absorbed submodules whose
administration remains inside their parent's `modules` directory are supported.
External administration pointers, alternates, linked object stores, missing or
wrong-type objects and configuration includes are refused. No submodule URL is
fetched, and a child HEAD cannot override its parent's selected commit. Each
source archive has a shared limit of 100000 Git tree entries, 256 repositories
and 16 nested submodule levels. Archive selection and recursive export require
Python 3.9+ on the coordinator; they add no Python requirement to Windows build
hosts.

The Unix and Windows receivers admit only the manifest's exact directory and
file inventory, including empty nested submodules. Links cannot leave their
nearest repository or enter another submodule, even temporarily before `..`.
Unix retains contained tracked file or directory links; Windows retains its
regular-file materialization policy. Unlisted descendants and changed blobs
refuse staging or artifact collection, as do changed executable modes on Unix.

Strict native Windows project snapshots also support tracked file symlinks
such as `CLAUDE.md -> AGENTS.md`. A relative link must resolve, with exact
case, to a regular file present in the same tracked manifest. The extractor
authenticates both the original Git link blob and its referent, then creates a
regular file copy. It never creates an NTFS reparse point or requires symbolic
link privileges. The original archive and three-column Git manifest remain
the source authority; the derived materialization plan records the link path,
link blob, target text, referent path/blob and copied byte count.

Absolute links, links escaping the source root, directory links, link chains,
cycles, missing referents and ambiguous Windows names are refused with the
offending path. Every extraction and independent source verification uses the
same PowerShell 7.4+ archive reader and checks all file contents and the exact
directory inventory. Configured split-storage admission charges the full
expanded size, including each link copy, before writing source payloads.
Changing either the original evidence or a materialized copy refuses the
build or artifact collection. This project-source support does not relax the
separate Cargo dependency-cache reparse policy.

The coordinator retains metadata and source-evidence SHA-256 hashes under
`cargo_isolation.dependency_sources`, together with the lockfile hash and counts
of archive, Git, and workspace-snapshot authenticated packages. Full inventories
remain in each attempt's private Cargo home. Verification checks both held
hashes and the current authenticated source trees before project compilation and in an
independent invocation before artifact collection. Rewriting a remote receipt,
changing metadata, or modifying a dependency during the build refuses collection,
independently of the build shell's postamble. Failed first admission does not
publish a seed or start project compilation; a later attempt can use repaired
ambient downloads. An already admitted seed is verified and never replaced in place.

Strict Windows Cargo metadata and compilation share a native system CMD
launcher (`/d /v:off /s /c`), working directory, and sanitized configured
environment. Configured names are case-insensitive with last-assignment
precedence; the private `CARGO_HOME` and both RCH bypass flags are enforced.
The same SDK cleanup applies to both operations. CMD performs executable
lookup for both, including current-directory and `PATHEXT` behavior.

The supported Windows command is one foreground literal invocation of Cargo's
`build` or `rustc` subcommand, optionally preceded by `+toolchain`. The literal
toolchain reaches metadata as well as compilation. An explicit `--target`
overrides `CARGO_BUILD_TARGET` and becomes metadata's `--filter-platform`;
without an explicit command/environment target, metadata conservatively leaves
the graph unfiltered. Metadata always retains `--locked --offline --all-features`
for source closure. This is command/toolchain-context agreement, not a claim
that the build and metadata have identical feature graphs.

Whole-argument double quotes support literal paths and values containing spaces.
An explicit `--target-dir PATH` or `--target-dir=PATH` is redirected to the
attempt-private `CARGO_TARGET_DIR` selected by DSR. The original directory is
neither written nor searched for compiled outputs. The selected target and
profile remain unchanged, and collection reads their outputs from the same
private directory. This also applies to ordinary native Windows Cargo builds.
Repeated output-directory selectors or an unavailable private directory are
refused before compilation. Ordinary opaque recipes without an explicit
selector keep their existing output convention.

Shell chains, expansions, redirection, metacharacters (including parentheses),
quote concatenation such as `--features="a b"`, `--config`/`-C`/`-Z`, Cargo
plugins, a non-root manifest, and `rustc` argument tails after `--` are refused
before a dependency seed is admitted. Use `--features "a b"` and put compiler
configuration in the configured build environment or tracked Cargo configuration.

Each successful metadata attempt retains `.dsr-cargo-context.json` inside its
private Cargo home. It binds the original build command, its effective command
when an explicit output directory is redirected, selected metadata
command, source/home paths, relevant environment (including lookup controls and
all configured names), Cargo manifests/configuration, toolchain selection files,
rustup settings, and the measured executable identities through hashes.
Environment values and command text are not stored in the context receipt.
The coordinator holds the context fingerprint and receipt digest; the native
build checks them before and after compilation. An independent final request
constructs the same context and checks it before and after source/cache admission.
Drift refuses artifact collection. The three-field summary survives in target
state and `build_environments[].cargo_isolation.cargo_context`.

`cargo_isolation.toolchain` retains the selected Cargo, rustc and linker paths,
SHA-256 hashes, executable kinds and reported versions, selected target, rustup
selection and tracked Cargo configuration hashes. Rustup proxies also retain
their resolved executable paths and hashes. A selected proxy must be byte-identical
to a separately located Rustup manager. A matching host installation reference
can recognize a copied proxy whose manager is hidden by the configured build
PATH; reference discovery does not alter executable lookup for the build.
Version responses or a renamed copy cannot independently prove Rustup identity.
A sibling copy named `rustup` alone is not a host installation reference.
The manager's resolved file must also be named `rustup` or `rustup.exe` so its
own program name selects manager dispatch. An unrecognized program cannot claim
Rustup resolution evidence, and explicit `+toolchain` commands require that
evidence before dependency admission. The full identity is part of
the retained context receipt and survives public build JSON, completed state
and manifest projection. Windows paths use drive-qualified `C:/...` spelling.
An absent or malformed executable identity refuses project compilation. Before
dependency metadata, the selected rustc performs a small link outside the source snapshot to identify its default
linker; a Windows linker that does not resolve to an absolute path requires an
explicit target linker. These probe files remain beside the private Cargo home.

Windows attestation requires native executable Cargo/compiler/linker selectors;
script wrappers and Cargo plugins are outside this boundary. Tracked Cargo
configuration uses a bounded literal grammar for build/compiler settings,
literal target settings, ordinary source/registry settings and Rust flags.
Includes, dotted keys, general inline tables, unsupported `cfg(...)` predicates, general environment
injection, unstable selector environments and flags that can select another
linker/compiler/backend are refused before dependency admission. The supported
`[env]` exceptions are positive-integer strings for `RUST_MIN_STACK` and
`RUST_TEST_THREADS`, and exactly the string `"0"` for `CARGO_INCREMENTAL`.
These accept a literal string or a single-line inline table with `value`,
optional Boolean `force`, and absent or false `relative`:

```toml
[env]
RUST_MIN_STACK = { value = "16777216", force = true }
RUST_TEST_THREADS = { value = "4", force = false, relative = false }
CARGO_INCREMENTAL = "0"
```

Existing configured environment values take precedence unless `force=true`.
Both configured and effective values must satisfy the same name-specific
restriction. For `CARGO_INCREMENTAL`, numeric zero, `"1"`, whitespace,
invisible suffixes and alternate zero spellings are refused. Cargo
reads its own incremental mode before applying `[env]` to children, so a
nonzero or malformed incoming `CARGO_INCREMENTAL` refuses admission even when
the tracked table says `force=true`. A tracked `"0"` alone does not override
the profile's incremental setting; set `CARGO_INCREMENTAL=0` in the build
environment to disable incremental compilation in Cargo itself. The observer
uses the same effective settings as Cargo's children and retains the configured
value, force flag, effective value and origin in
`toolchain.selection.cargo_config[].env_exemptions`. Metadata, compilation and
independent collection bind this evidence. Unknown or duplicate attributes,
relative-path expansion, non-Boolean flags, multiline tables and trailing
commas are refused; this exception does not admit compiler environment changes.

Cargo's `[build] incremental=false` also disables incremental compilation when
there is no overriding parent `CARGO_INCREMENTAL`.
The exemption and its receipt describe the effective child environment; they
do not certify that Cargo emitted no incremental artifacts. See Cargo's
[`env` configuration](https://doc.rust-lang.org/cargo/reference/config.html#env)
and [incremental setting](https://doc.rust-lang.org/cargo/reference/config.html#buildincremental).

Tracked target tables can use bounded `cfg(...)` expressions on Windows as well
as Unix. Supported predicates are `unix`, `windows`, and literal values for
`target_arch`, `target_os`, `target_env`, `target_vendor`, `target_family`,
`target_endian`, `target_pointer_width` and `target_abi`, combined with `all`,
`any` and `not`. DSR queries the selected, hashed native compiler with
`rustc --print=cfg --target <triple>` and records the compiler identity, target
facts, matching and nonmatching tables, and effective flags in
`toolchain.selection.cargo_target`. Tables for another platform are valid and
do not contribute flags. Custom, feature, profile and build-script predicates
remain outside this boundary; every expression and flag contribution is
validated, including inactive branches.

Cargo's effective flags retain their normal precedence: an existing
`CARGO_ENCODED_RUSTFLAGS` overrides `RUSTFLAGS`, which overrides target flags,
which override build flags. An explicitly empty encoded or ordinary flag
variable still overrides configuration. Target flags combine the exact target
table, its `CARGO_TARGET_<TRIPLE>_RUSTFLAGS` value, and matching cfg tables in
Cargo's ordinal order. Build flags combine the build table and
`CARGO_BUILD_RUSTFLAGS`. A target linker environment value overrides the exact
target table, which overrides a matching cfg linker; multiple matching cfg
linkers without a higher-priority selection are refused. Changing the cfg
configuration or selected compiler invalidates the held metadata receipt.

On both Unix and Windows, configure the linker through the explicit target key
so its selected executable is resolved and attested. Move a
`-C linker=cc` or `--codegen linker=cc` selection out of `rustflags`, for example:

```toml
[target.x86_64-unknown-linux-gnu]
linker = "cc"
rustflags = ["-Z", "threads=4", "-C", "link-arg=-B/usr/bin"]
```

The remaining flags still need the selected compiler's normal support. Linker
selection inside `rustflags` remains refused even when it spells the default
linker; naming `cc` alone does not establish its executable identity.

Configured compiler
or linker paths must be absolute, or project-relative paths in tracked Cargo
configuration. PATH entries must be drive-qualified absolute paths; known
ambiguous compiler lookup locations are refused. Configured
`RUSTUP_FORCE_ARG0` dispatch overrides are refused. Configure a nondefault
`RUSTUP_HOME` explicitly instead of relying on an ambient Rust selector.
Ambient MSVC `LINK` and `_LINK_` argument variables are removed before metadata
and compilation. Explicit build-environment values remain supported and are
included in the admitted context digest; changing either value prevents
collection. Executable probe failures retain their nonzero status and bounded
stdout/stderr diagnostics, including LINK errors emitted on stdout.
Evidence consists of selected Cargo, compiler and linker file hashes, versions,
and probe results, including recognized Rustup dispatch. The native host remains
trusted for launching those files; native executables remain trusted to honor
their arguments and selectors. Their complete loaded-library and subprocess
graphs, including forwarding hidden inside custom native executables, are not
measured.
These receipts assume the native host honestly executes DSR.

Rust native compilation also governs the C toolchain search paths used by
Cargo build scripts: `CPATH`, `C_INCLUDE_PATH`, `CPLUS_INCLUDE_PATH`,
`OBJC_INCLUDE_PATH`, `LIBRARY_PATH`, `COMPILER_PATH` and `GCC_EXEC_PREFIX`.
Metadata preparation and compilation remove inherited values before applying
the reviewed build environment. Configured values for these selectors and
the existing OpenSSL, pkg-config and libclang selector families are literal;
spaces and dollar signs are preserved rather than interpreted by the launcher
shell. Put these values in the configured environment, not an inline override
inside `build_cmd`. Windows normalizes environment names case-insensitively and
retains explicit empty values.

Before serializing a Rust build environment, DSR validates the original global
and selected-platform entries. Names must be portable shell identifiers, and
string values cannot contain LF, CR or NUL. Native C selectors must be strings,
including explicit empty strings. Invalid entries stop the build before private
Cargo preparation. This also prevents an unrelated environment entry from
creating a compiler selector through a line break or a malformed variable name;
printable literal selector bytes retain their original meaning.

DSR manages `DSR_RUST_ENV_POLICY=1` and records the selected native C/SDK
environment twice: in `build_influence_env` and in the independently observed
`cargo_isolation.toolchain.selection.native_environment`. Strict builds bind
that observation through the existing compiler identity checks before and
after execution. Strict resume and publication require both maps to match the
current reviewed configuration and policy. A missing observation, an obsolete
policy or a changed selector requires a fresh build; adding a policy marker to
an old receipt does not authorize its executable. This applies to singleton
native targets as well as each member of a variant matrix.

The strict intermediate Cargo cache includes these observed selectors and the
policy in its schema-3 identity. A changed reviewed search path therefore
selects a different cache namespace. The existing cache restrictions, including
the refusal of crates with build scripts, remain in force. These receipts bind
selector values and the observed compiler context; they do not recursively
authenticate every file inside an externally configured include or library
directory.

On Unix hosts, strict Rust
builds also attest their direct Cargo invocations. Inside the build's own
shell (same working directory, environment and PATH, including DSR's
glibc-floor shim), DSR reads the command's literal `+toolchain` and `--target`
selectors before probing. The command-line toolchain overrides
`RUSTUP_TOOLCHAIN`; the command-line target overrides `CARGO_BUILD_TARGET`.
Quoted literals, the effective `$CARGO_BUILD_TARGET`, and compound commands
with a common Cargo selection are supported. DSR records Cargo and rustc
paths, SHA-256 digests and verbose versions, the selected target linker,
named Cargo plugins, and `cargo-zigbuild`/`zig` when DSR routes through them.
Configuration validation uses this same command-selection parser for literal
GNU ABI requests, so `config validate`, build, and release admit the supported
explicit form before staging. Configured target maps and target environment
variables keep plain Rust identities; they never acquire a glibc suffix.
Explicit GNU ABI requests such as
`cargo +nightly zigbuild --target=x86_64-unknown-linux-gnu.2.28` retain
`x86_64-unknown-linux-gnu` as their Rust target, configuration lookup key and
artifact directory. The exact requested `zig_target`, `rust_target` and
`glibc_floor` are retained separately in `selection.cargo_zigbuild`, matching
`selection.dsr_cargo_shim`. Only a direct `zigbuild` command with a literal
GNU target and `MAJOR.MINOR` suffix receives this interpretation; other
subcommands, non-GNU targets, malformed versions and conflicting command-list
selections refuse admission. Both `--target VALUE` and `--target=VALUE` work.

Strict explicit Zig builds, including unversioned GNU and musl targets, use
the same generated Cargo dispatcher as managed glibc-floor builds.
An unversioned invocation retains the plain target in both `rust_target` and
`zig_target`, with `glibc_floor: null`; DSR adds no ABI suffix or floor.
Its exact generator bytes are verified before
tool lookup; it preserves explicit Zig arguments and pins the absolute Zig
executable selected on the delegated PATH. Caller `CARGO_ZIGBUILD_*` dispatch
overrides, including empty values, are refused. Cargo global-option prefixes
and `+toolchain` retain their argument boundaries. Record, cache and pre/post
build verification require this dispatcher; metadata-only admission uses
ordinary locked/offline Cargo metadata and does not compile through Zig.
Changing the requested target or floor, dispatcher, plugin or compiler
invalidates the held receipt. The exact request, including an absent floor,
also remains in the strict cache key. This binding prevents cargo-zigbuild's
Python-first discovery from executing an unobserved `ziglang` module even
when a different, hash-verified Zig executable is available on PATH.

The requested Zig version is separate from the configured
`linux_glibc_floor` ceiling on collected ELF requirements. A request for
2.17 may satisfy a configured 2.28 ceiling; the actual collected bytes must
still pass that ceiling. The
[cargo-zigbuild documentation](https://github.com/rust-cross/cargo-zigbuild/tree/v0.24.0#specify-glibc-version)
describes suffix handling and cautions that Zig can fall back for invalid
versions. An identity receipt therefore records the request and does not
claim that the final binary meets it without the existing artifact checks.

Explicit `RUSTC`/`CARGO_BUILD_RUSTC` executables and compiler wrappers retain
their own identities; arbitrary scripts are not mislabeled as rustup's
compiler. Proven rustup proxies and Apple `/usr/bin` compiler launchers also
record their resolved executable. Unix Rustup recognition requires byte equality
with the existing manager on the build PATH or at `$HOME/.cargo/bin/rustup`.
A mismatched PATH manager cannot hide a matching HOME reference. The physical
manager file and parent are held through dispatch resolution and checked before
and afterward; its path and hash remain in the toolchain receipt alongside the
actual delegated Cargo/rustc hashes. Missing or mismatched references cannot
authorize a receipt containing only proxy bytes. A Rustup dispatch response, or
an unsuccessful check for unresolved dispatch, refuses admission; neither a
version response nor `RUSTUP_FORCE_ARG0` grants identity authority. Configured
`RUSTUP_FORCE_ARG0` is refused. Direct native Cargo/rustc remain supported without
a manager, and the existing reviewed RCH launchers retain their specific dispatch
rules. Arbitrary custom native forwarding and complete subprocess graphs remain
outside this trusted-host entrypoint contract.

Literal tracked Cargo configuration can
select the compiler, target and linker; those configuration files are hashed
into the receipt and require Python 3.11+ to parse. A tracked `[env]` table
that sets any `RUST*`, `CARGO_*`, `XWIN_*`, `PATH` or C toolchain variable is
refused, with three bounded exceptions:
`RUST_MIN_STACK`, which only sizes rustc's and test/run threads' stacks, and
`RUST_TEST_THREADS`, which only sets libtest's default thread count, require
positive-integer strings. `CARGO_INCREMENTAL` accepts exactly the string `"0"`.
They are admitted as plain strings or tables containing `value`, optional Boolean `force`,
and absent or false `relative`. The receipt's `env_exemptions` retain the configured
value/force and effective value, force and origin. Other attributes, invalid
numeric values and other influencing names still fail closed.

For `CARGO_INCREMENTAL`, an incoming process value other than `0` is refused
even with `force=true`: Cargo selects its own incremental mode before applying
the child environment. The tracked setting does not override the selected
profile. A build environment value of `CARGO_INCREMENTAL=0` explicitly disables
incremental compilation. Unix and Windows use the same bounded exemption.

Linker overrides in Rust flags remain outside this exemption. Configure a
literal linker through `[target.<triple>].linker` instead of `-C linker=...`
so DSR can resolve, hash, and verify the selected executable. A program named
`cc` is not assumed to be the default linker merely because of its name.

Strict Unix source-closure validation runs locked, offline, all-features Cargo
metadata with each target's selected toolchain and configured environment.
Targets sharing a host keep their own command overrides. Every native attempt
rechecks metadata compatibility, including when it copies an already admitted
download seed; a successful check with one compiler does not authorize another.
The snapshot and retained seed remain unchanged when a later target refuses.

Unix metadata uses the selected Rust target and the attested compiler host.
For a cross build, both Cargo platform projections contribute to the admitted
dependency inventory, including dependencies used by host build scripts and
procedural macros. Shared package and workspace identities must agree; a
missing or changed host dependency refuses admission just like a target
dependency. The host projection can conservatively include extra host inputs.
An unrelated platform's registry download is no longer required solely to
populate an otherwise unused all-platform metadata graph.

The exact pinned-local-source check remains in force. If a local package in
`Cargo.lock` is absent from the projected inventory, DSR also obtains Cargo's
complete unfiltered metadata. Builds with nonempty Rust flags retain the full
graph: Cargo can apply flags differently to target code and host dependencies,
even when an explicit target matches the compiler host. Compiler wrappers or
effective script launchers, Cargo subcommands other than `build`, generated
Zig builds, and unstable or host-specific Cargo settings also retain the
complete graph. Nonempty Cargo configuration `paths` overrides and a Python
runtime without `tomllib` retain the original unfiltered behavior too. Those
cases still require the full offline dependency inventory. No local package
record is invented from the configured checkout list.

The opt-in `strict_cargo_cache_root` path uses the same selection for version
and capability checks, dependency metadata, and the cache namespace. Explicit
`+toolchain`, `RUSTC`, `CARGO_BUILD_RUSTC`, tracked compiler configuration, and
the effective target linker therefore reach the cache admission checks before
the build command starts. The cache still requires supported nightly
Cargo/rustc with content freshness, refuses build scripts and unsupported
compiler wrappers, and holds custody until fresh final outputs are detached.
Changing a source snapshot's path alone does not invalidate eligible reuse.
Command-scoped assignments cannot override the cache's intermediate directory
or content-freshness controls. Metadata and cache admission accept an explicit
root `Cargo.toml`; a different `--manifest-path` is refused because it would
select a dependency graph outside the validated root manifest.
The supported shell boundary is foreground simple commands joined by `;`,
`&&`, or `||`, with ordinary marker commands such as `printf` and `echo`.
Shell declarations, variable-writing builtins or expansions, append/array
assignments, lookup-changing builtins, compound control flow, and early shell
termination are refused instead of executing a selection the probe cannot
represent. Configure those selections outside `build_cmd`.

Conflicting toolchains/targets, dynamic selectors, Cargo `--config`/`-C`,
compiler-selecting shell context changes, opaque Cargo drivers, Cargo aliases,
configuration includes, unsupported `cfg` predicates, and configuration-driven compiler
environment changes cannot be represented by one proven selection and are
refused before compilation. Move those selections into the repository's
configured build environment or a supported literal Cargo invocation. The
same probe runs after the build; changed executables or configuration refuse
artifact collection. The receipt is bound into the target result and
the manifest as `build_environments[].cargo_isolation.toolchain`. It is
evidence recorded by the build host, not a defense against a host that
rewrites its own executables and receipts, and it does not cover dynamically
loaded libraries or every compiler subprocess. Native Windows hosts still
rely on the trusted-host contract. The tracked `rust-toolchain.toml`, source
revisions, and final artifact hashes remain part of the release evidence.

GitHub does not document a conditional compare-and-swap operation that covers a
release, its assets, and its tag in one transaction. A same-credential actor can
therefore mutate one of those resources between the final read and publish
PATCH. DSR bounds this residual with an exact post-PATCH observation and up to
three observe-after-write re-draft attempts, but a brief exposure or failed
rollback remains possible during a GitHub outage, immutable-release policy, or
concurrent privileged mutation.

---

### `dsr release export-build`

`dsr release export-build --repo OWNER/REPO --id JOB --manifest FILE --artifacts DIR --output ZIP`
exports the listed payloads from a successful release build. Supply absolute
paths and an existing output parent. The JSON receipt contains `size_bytes`,
`dry_run` and a standalone `plan` for the build-plan coordinator. Global
`--json` wraps the receipt in `details`. A dry run verifies all input bytes
and computes both hashes without creating the destination ZIP. A conflicting
destination returns 2. To select an existing Actions upload, supply
`--github-run-id`, `--github-artifact-id` and `--github-artifact-sha256`
in place of `--output`. Adding `--detached-manifest` selects the original
manifest filename beside the emitted plan for a payload-only upload.
See [release build plans](RELEASE_BUILDS.md).

### `dsr release build-plan`

`dsr release build-plan --plan FILE --output-dir DIR [--jobs N] [--admission-timeout SECONDS]`
executes a reviewed multi-host matrix and collects its release bundle locally.
Use absolute paths. `--dry-run` validates and normalizes the plan without
starting jobs or creating the run directory. Repeating a live command with the
same plan and directory revalidates retained jobs before retrying unfinished
work. The default output is the build coordinator's JSON receipt. With
`--json`, the `release-build-plan` envelope carries that receipt in `details`.
An incomplete matrix returns exit 1, identifies failed jobs, and withholds
the bundle. A verified result includes the collected manifest path and hash.
See [release build plans](RELEASE_BUILDS.md) for driver configuration and limits.

To continue through packaging, signing and release verification, use
`dsr release finalize --build-plan FILE --build-dir DIR`. For independently
produced manifests, use `dsr release finalize --build-set FILE --bundle-dir DIR`.
Place the selection immediately after `finalize`. Both commands accept the
finalizer's policy options, including explicit `--create-draft` and `--promote`.
A dry run describes the build and publication selection. If inputs are missing,
the live command returns exit 1 and retains verified work for the next invocation.
In JSON mode the finalization receipt is in `details` of the `release-finalize`
envelope. The positional strict-draft recovery command still requires its
original creation response.

### `dsr release recover-native`

Recover a complete set of native worker outputs when the coordinator failed during
collection or packaging. Supply `--state`, its independently selected
`--state-sha256`, the original `--source-repo`, `--repo`, `--tag`, `--sha`,
`--artifacts-root` and a new `--output-dir`. Use absolute paths. `--dry-run`
checks the inputs and reports planned names. `--resume` checks the original
evidence again and completes a partial recovery or verifies the existing result.

Default stdout is the recovery receipt. With `--json`, the
`release-recover-native` envelope carries it in `details`. On success,
`manifest`, `manifest_sha256` and `artifacts_dir` identify the local output.
Recovery performs no remote release mutation. See the
[native recovery guide](NATIVE_RELEASE_RECOVERY.md) for a full command and
the requirements for historical checkpoints.

### `dsr release formulas`

`dsr release formulas TOOL VERSION` updates package recipes from a published
GitHub release. Use `--dry-run` to inspect the exact assets and recipe paths.
A regular run retains the local commits. Add `--push` to publish them.

The command reads `formulas.managers` from the tool recipe, then from the
global file selected by `--config`. Both managers are enabled by default.
The same global file supplies the tap and bucket. Use `--managers homebrew,scoop`
to request both explicitly, or `--skip-homebrew` or `--skip-scoop` to select
one. A recovery command retains its original manager set and destinations
even if the configuration changes.

Automatic delivery and its publication-bound recovery command check the
release tag in every selected recipe before committing to any package
repository. If a newer version has already reached the tap or bucket, DSR
reports exit 7 for package delivery and identifies the conflicting recipe.
It compares SemVer precedence, including prerelease identifiers. For other
tag formats and different builds with equal precedence, it checks the
publication times of both exact public releases. An unavailable or ambiguous
ordering stops the handoff. An explicit standalone `dsr release formulas`
command without a publication binding can still select an older release.

```bash
dsr --json --dry-run release formulas ntm 1.39.0 --homebrew-kind both --skip-scoop
dsr release formulas franken_code_browser 0.1.0 --package-name franken-code-browser --homebrew-kind cask --skip-scoop --push
```

`--homebrew-kind` selects `formula`, `cask`, or `both`. The default is
`formula`. Set `formulas.homebrew_kind` and `formulas.package_name` in the
tool's `repos.d` YAML to persist its selection. With `both`, DSR verifies
every selected formula and cask download before writing either recipe, and
commits both paths together in the tap. The JSON result lists them in
`details.homebrew.paths`. Cross-repository tap and Scoop pushes have separate
results. DSR finds tracked formulas and casks in nested tap layouts, including
`Formula/f/foo.rb` and `Casks/f/foo.rb`. For a third-party formula tap it
checks `Formula/`, then `HomebrewFormula/`, then the top level of the
repository. The first existing recipe directory determines the search.
Each selected kind must have exactly one matching regular file. Preview reads
its blob from the selected Git tree. An incomplete tree or ambiguous basename
stops delivery.

DSR reads cask metadata without executing Ruby. It supports literal version
and SHA-256 values and a single download URL per platform scope, including
URLs that interpolate `#{version}`. A cask can also declare its architecture
names with `arch arm: "...", intel: "..."`, use `#{arch}` in one shared URL,
and pin each architecture with a separate SHA-256 keyword. DSR preserves
that URL template after checking its expansion against both new assets.
Formula resources that download companion
files from the tool's own release receive their new URLs and verified hashes
alongside the primary command. Third-party resources retain their own pins.

### `dsr release checksums`

Audit a complete release, synchronize its checksums to downstream repositories,
and recover delivery using the existing retained results and plans:

```bash
dsr release checksums audit --repo OWNER/TOOL --tag v1.2.3 --checksum-mode sidecars
dsr release checksums sync TOOL v1.2.3 --repo OWNER/TOOL \
    --target-repo OWNER/INSTALLERS --verify-release --dry-run
dsr release checksums sync TOOL v1.2.3 --repo OWNER/TOOL \
    --target-repo OWNER/INSTALLERS --verify-release --push
dsr release checksums recover --result /absolute/sync/result.json \
    --result-sha256 HELD_DIGEST --target-repo OWNER/INSTALLERS \
    --output-dir /absolute/new-recovery --push
dsr release checksums recover --plan /absolute/sync/sync-plan.json \
    --plan-sha256 HELD_DIGEST --output-dir /absolute/new-continuation --execute --push
```

`audit` uses the complete payload auditor, including aggregate/sidecar selection,
bounded acquisition, interrupted-download resume and independently pinned
inventory rechecks. Global `--dry-run` selects its local `--preflight`: options,
local evidence and dependencies are checked without credentials, network or a
new audit directory. An inventory recheck retains its distinct receipt kind and
never claims to have downloaded or reverified the payloads again.

`sync` requires an explicit source `--repo`. It accepts either positional
`TOOL VERSION` or `--tool`/`--version`, repeatable `--target-repo`, a local
`--manifest`/`--artifacts-dir`, or `--verify-release` with the auditor's selection
and limits. Remote auditing must succeed before downstream changes. Without
`--push`, commits remain in the reported workspace; `--external` explicitly
selects review issues instead of commits. Global dry-run preserves the engine's
planning behavior: it creates no downstream checkout or commit, but audited
planning still downloads and retains checksum evidence.

`recover` preserves the result and complete-plan recovery engines' independent
digest, original audit, exact commit and destination checks. A result recovery
only pushes with `--push`; plan continuation needs `--execute`, and its push
choice must match the original plan. Already-applied commits are reconciled
without another push. Recovery has no dry-run; the CLI rejects that flag rather
than silently discarding delivery options. Omit `--push`/`--execute` for
reconciliation that performs network reads and retains local evidence.

Plain output is one authoritative engine receipt. Global `--json` emits a
`release-checksums` envelope with `details.action`, `details.receipt`, and the
actual exit status, including partial downstream completion. Keep the original
`receipt.result_file` or `receipt.sync_plan.path` and independently selected
digest for recovery; the outer envelope is not the retained recovery authority.
`authenticated` and `source_verified` remain false. Cancellation of the public
CLI is forwarded to the engine, which stops its owned acquisition processes
and retains its actual result. The adapter does not reinterpret checksum
consistency as publisher authentication or erase an acknowledged remote effect.

Unknown, duplicate, missing and operation-inappropriate options return `4`
before launching an engine. Repeated destinations remain supported. The engines'
exit codes, signatures of retained evidence and explicit mutation choices are
unchanged. See [checksum audits](RELEASE_CHECKSUMS.md) and
[delivery recovery](CHECKSUM_DELIVERY_RECOVERY.md).

---

### `dsr release source-only`

Publish or recover a release with exactly zero uploaded assets. The repository
must explicitly select `publication_mode: source-only` in its `repos.d` entry,
with `tool_name`, `repo` and `local_path`; binary build configuration and a
conflicting legacy registry entry are refused.

The optional `enabled` field must be a YAML boolean. `enabled: false`, including
the selection retained by `repos remove`, disables automation while preserving
explicit `release source-only` requests. Strings, numbers, null and structured
values are refused. This setting remains part of the exact configuration
fingerprint bound to publication and recovery receipts.

```bash
dsr release source-only <tool> <version> --notes-file <file> --no-dispatch
dsr release source-only <tool> --tag <exact-tag> --notes-file <file> --no-dispatch
dsr release source-only <tool> <version> --notes-file <file> --dispatch \
  --dispatch-event source_release --dispatch-repos owner/installers,owner/docs
dsr release source-only <tool> <version> --notes-file <file> --no-dispatch \
  --resume-receipt /absolute/path/to/receipt --publish-draft
```

Choose exactly one explicit `--dispatch` or `--no-dispatch`. Duplicate or
conflicting choices are refused. `--dispatch-event` and `--dispatch-repos`
each accept one nonempty argument and require `--dispatch`. Event and repository
selection follows CLI, environment, recipe and global configuration precedence.
Source-only recipes may include a typed `dispatch` mapping with `enabled`,
`event_type` and `repos`. Missing or null fields inherit, while an explicit empty
`repos` array selects zero destinations. Explicit `--dispatch` takes precedence
over `dispatch.enabled: false`; `--no-dispatch` suppresses delivery. The selected event, destination
syntax and dispatch retry settings are validated before any publication
mutation. Destinations are normalized and deduplicated, then the selected
event and complete set are held for this invocation. Later configuration
changes cannot redirect delivery. Explicit dispatch with no configured targets
reports a skipped delivery and warning, matching binary finalization.

Choose exactly one version or explicit tag. `--tag` preserves a single Git ref
component starting with a letter or digit and containing only letters, digits,
`.`, `_`, `+` or `-`. The clean checkout, local tag and peeled remote tag must
all identify the same commit. Explicit notes, the configuration and registry
identity remain bound throughout publication and recovery. `--prerelease`
selects prerelease metadata; a retry must supply the same selection.

New releases are created as private, uniquely marked drafts. DSR verifies
their metadata, source identity and empty inventory before publication and
again after publication. `--draft` keeps a verified draft private. Global
`--dry-run` performs admission and recovery checks without a POST, PATCH or
new receipt or dispatch outbox. With `--dispatch`, a public-release preview
reports `details.dispatch.status: "planned"` and `reason: "dry_run"`; a draft
reports `status: "skipped"` and `reason: "draft"`. An empty destination set
reports `status: "skipped"` and `reason: "no_destinations"`. Neither previews
nor retained drafts send downstream requests. Binary artifact, ordinary
`--resume` and upgrade-verification options remain unsupported.

`--resume-receipt` accepts a private pending or successful receipt from
`$DSR_STATE_DIR/source-only`. It requires the original creation nonce, inputs,
exact tag/SHA and, when present, exact release ID. The original receipt is
preserved byte for byte. A separate recovery receipt records the result and
its predecessor's digest. New checkpoints retain the verified release ID
before the publication PATCH; retry checkpoints retain a previously verified
ID from their first write. Receipt transitions are atomic and verify the
intended private file bytes and identity through replacement.

Plain recovery preserves a saved draft request. Add `--publish-draft` to
explicitly promote that draft; the option requires `--resume-receipt` and
cannot accompany `--draft`. A pending promotion retains that publication
request for the next retry. An already-public release with saved ID-bound
custody is verified without another creation or publication request, and
verification failure does not return that existing public release to draft.
A legacy pending receipt lacking the release ID can recover its nonce-owned
draft, but cannot establish custody of an already-public release from a tag
lookup. Changed IDs, metadata, source pins or nonempty assets refuse recovery.

Human output prints the recovery receipt path before remote mutation.
Successful JSON reports `details.receipt`, `release_id`, `tag`, `git_sha`,
`draft`, `asset_count: 0`, `requested_draft`, `publication_requested`, and the
predecessor receipt information. Retain these private receipts between attempts.

When dispatch is selected, DSR first completes every publication gate and
durably saves the success receipt. It holds the exact receipt identity and
digest, checks its private predecessor chain, then binds the outbox to the
earliest matching ID-bound receipt. An unchanged resume therefore reuses the
same delivery identity even though it writes a new publication receipt. Exact
crate and workspace tags remain intact. The delivery guard checks the bound
receipt, the exact public release ID and source commit, the original metadata
and a zero-asset inventory before every request, including outbox recovery.

`details.dispatch` reports `status`, `exit_code`, the frozen `event` and `repos`,
`outbox_file` and per-destination `results`. A valid delivery report is
`completed` or `failed`; a retained draft or empty destination set is `skipped`.
HTTP 204 confirms event acceptance, not downstream workflow completion.
`--no-dispatch` preserves the existing publication result without adding a
dispatch report.

Delivery failure is advisory: the public release stays public, the command
retains its successful publication result and the publication receipt is not
rewritten. Recover an existing outbox with
`dsr release dispatch --outbox /absolute/path/to/outbox.json`. Uncertain sends
require explicit `--retry-uncertain` after checking the receiver. If handoff
failed before an outbox existed, retry through `--resume-receipt` with the same
explicit dispatch selection. Repeating that selection never resends accepted
destinations; changing its event or destination set conflicts with the existing
release-bound outbox. Draft promotion can opt into dispatch with `--dispatch`
alongside `--resume-receipt` and `--publish-draft`.

---

### `dsr installer`

Generate installers, or authenticate and install an exact signed release.

#### Ordinary native Windows generation

```bash
dsr installer generate <tool>... --shell powershell [--output-dir DIR] [--dry-run]
dsr installer validate <tool>... --shell powershell [--output-dir DIR]
```

`--shell` accepts `bash` (the default) or `powershell`. PowerShell generation
writes `<output-dir>/<tool>/install.ps1` from the selected repository recipe and
requires at least one declared Windows target. It resolves ordinary publication
naming, architecture aliases, compiler triples, strict literal primary names,
ZIP/tar.gz/raw formats and the complete per-target executable family. Invalid or
unsupported policy is refused before replacing the existing installer. Generation
uses the existing private staging and held-directory publisher, with a distinct
script identity; `pwsh` parses the generated bytes before activation. Validation
parses the saved PowerShell program without executing it. Global or local dry-run
validates configuration without creating installer output or publication locks.

The generated script supports public GitHub releases and requires PowerShell
7.4+ on native Windows. It accepts
`-Version`, `-Prefix`, `-CacheDir`, `-Offline`, `-Recover`, `-FromSource`,
`-AllowSourceBuild`, `-SourceIfStale`, `-SourceRef`, `-SourceTimeout`, `-Yes`,
`-Json`, `-Verbose` and `-Help`.
Offline release installation requires an explicit version and uses only cached
payload/checksum/signature evidence. Checksums are mandatory; a configured
Minisign key is also mandatory at verification, including on cache hits. Complete
ZIP/tar.gz executable families and raw single executables are validated for the selected
PE architecture and staged before prefix replacement. Failed updates restore
previous selected files when possible, retain incomplete recovery evidence and
never report success for a partially installed family. PATH edits and skill
installation are not part of this Windows installer.

The checked-in `installers/ntm/install.ps1` is generated through
`dsr installer generate ntm --shell powershell --output-dir installers`.
It uses the current shared release/source/recovery runtime and NTM's
`ntm_${version}_windows_${arch}.zip` naming. Its policy has no signing key:
checksum verification is required, and successful receipts correctly report
`signature_verified: false`. Its declared architectures describe installer
support; a selected release must still actually contain the requested asset.

For a configured Go, Rust, Bun or TypeScript repository, source installation is a
separate explicit mode:

```powershell
.\install.ps1 -FromSource -SourceRef refs/tags/v1.2.3 -Yes -Json
```

It requires existing Git and executes repository/dependency build code. The
selected compiler must already be available unless a Rust, Go, Bun or TypeScript
source installation also receives explicit `-InstallToolchain` consent. `-SourceRef` accepts `HEAD`
(the default), a full commit SHA, `refs/heads/BRANCH` or `refs/tags/TAG`. The
fetched ref is resolved once to a commit in a private detached checkout; an
explicit SHA must match exactly. Recursive submodules are fetched at each
parent's exact gitlink commit, with committed `.gitmodules` declarations and
repository-scoped credentials. The complete acquisition shares one
`-SourceTimeout` deadline and is bounded by 16 child levels, 256 repositories
and 100000 tracked entries. Unsafe Windows paths and case collisions are
refused. Go settings
cannot inherit a different `GOOS`, `GOARCH`, `GOFLAGS`, `GOENV`, `GOWORK` or an
automatic toolchain download. Existing dependency access and caches otherwise
remain the installing user's Go environment.

`-InstallToolchain` requires a Rust, Go, Bun or TypeScript source policy and `-FromSource` or
`-AllowSourceBuild`. It is rejected for other languages and during recovery;
`-Yes` alone does not authorize it. The option also follows an explicitly
authorized stale-release or unavailable-release source fallback, but does not
download a compiler when a verified release is used.

For Rust, the nearest committed `rust-toolchain` or `rust-toolchain.toml`
supplies the selected channel; the legacy filename takes precedence. Literal
channel/profile values and component/target arrays are supported, while local
path overrides, unknown keys and ambiguous syntax are refused. Exact releases
must match exactly; named/dated channels require explicit Rustup selection.
A suitable installed compiler and requested target standard library can be reused
without installation. Explicit component or target lists select a private
toolchain. Cargo metadata supplies the selected executable providers' declared
`rust-version`, including workspace inheritance; unrelated packages do not
raise that minimum. Old Cargo metadata or an inadequate selected-provider MSRV
can trigger one private retry, and the replacement must satisfy the same checks.

Private Rust provisioning verifies the official Windows Rustup payload's complete
SHA-256 response, downloaded bytes and PE architecture, then runs the identical
bytes as an ordinary `rustup.exe` manager. It does not invoke installer mode.
Cargo/Rustup homes and compiler PATH overrides remain private to the source
attempt and child processes. Official distribution roots, no self-update and
explicit host/target selection are enforced. Existing native linkers and SDKs
remain required; no Visual Studio setup is launched. Source receipts record the
selector identity, declared minimum, manager distribution/checksum identity,
selected host/target/toolchain and observed compiler hashes. Cancellation remains
terminal before any retry. See the Windows Rust provisioning section in
`docs/INSTALLER_GENERATION.md` for the supported selector grammar and limits.

The nearest committed `go.work`, or the selected module's `go.mod`, supplies
the numeric `go` requirement and optional numeric `toolchain` preference. A
compatible installed Go is reused, including a newer compiler. Otherwise an
exact patch requirement selects that official release; a minor-only requirement
selects its newest stable patch. Duplicate or malformed directives, untracked
requirements and unavailable Windows distributions fail before compilation.
Official HTTPS metadata, the advertised size and SHA-256, the complete confined
ZIP inventory, the compiler's PE architecture and its reported version are
checked before use. Downloads share a complete-transfer deadline across
redirects and body reads and never receive GitHub credentials.

For Bun and TypeScript, the committed dependency root's `package.json` supplies
the compiler requirements. An exact `packageManager: "bun@X.Y.Z"` selects that
release; otherwise an exact `engines.bun` version selects it. Without an exact
pin, provisioning selects the latest published stable Bun release. An installed
Bun is reused only when it satisfies both the exact pin, if present, and the
declared engine range. A pin can therefore select an older private compiler.
Supported engine ranges use stable numeric versions, partial versions,
wildcards, comparisons, caret/tilde, hyphen ranges and `||` alternatives;
unsupported or malformed syntax fails before downloading a compiler. If the
selected release cannot satisfy the range, installation stops with a request
for an exact compatible pin. It does not ignore the range or search historical
releases.

Official Bun `SHASUMS256.txt` and the selected Windows ZIP are fetched without
GitHub credentials. The complete checksum inventory, archive SHA-256, confined
ZIP contents, compiler PE architecture and reported version are checked. The
bootstrap supports Windows x64 and ARM64, preferring the x64 baseline compiler
when published. Bun checks each admitted engine range using a fixed program
with the range passed as data; manifest text is never evaluated as code.

The compiler and its private homes and caches stay under the source attempt,
with environment overrides applied only to child processes. A bootstrapped Bun
compiler is also placed first on those children's `PATH`. No global installation,
profile or caller environment is changed. Rust still requires an installed
compiler, and Git, native linkers and operating-system dependencies are never
provisioned. A bootstrapped source receipt adds `toolchain` with
`method: "isolated-bootstrap"`, the controlling requirement path/hash, compiler
version/platform, official archive URL/hash/size and executable SHA-256. The
Bun receipt also records the official checksum inventory's URL and SHA-256.
The result remains an unsigned source build.

For Go, the source policy uses `source_subdir` and `source_entry`. An explicit
entry selects the primary package; otherwise it uses `cmd/<primary>` when present and
then the module root. Every selected companion requires its own `cmd/<name>`
package. The complete per-target family must resolve to `main` packages, compile,
retain its tracked-source fingerprint, and pass PE checks before any installed
executable changes. Expected output hashes remain bound through the existing
journaled family installation and recovery path. Failed builds retain private
diagnostics and leave installed executables untouched.

Explicit `source_go_ldflags` selects literal `-s`, `-w`, and
`-X=package.Variable=value` linker words for every Go source executable.
`${commit}` resolves to the full pinned commit; `${version}` resolves to an
explicit tag (with a numeric leading `v` removed), or
`0.0.0-dev+<full commit>` for branch, HEAD, and commit selections. Validation
rejects unsupported switches, quoting, whitespace, duplicate assignments,
unknown placeholders, more than 64 words, or requested/resolved words longer
than 1024 ASCII characters. Nonempty selections add `go_ldflags` and
`go_resolved_ldflags` to the unsigned source receipt. The same policy applies
to generated Bash and PowerShell installers; see
[Go source version stamping](INSTALLER_GENERATION.md#go-source-version-stamping).

Tracked file links such as `CLAUDE.md -> AGENTS.md` may select an exact-case
regular tracked file in the same repository. Private checkouts disable OS
symlink creation; the installer authenticates the literal Git link blob and
the referent, then replaces the plain link-text stub with a regular copy.
Committed checkout conversions such as line-ending rules are authenticated
against Git's converted blob output without using external filters as proof.
No Windows symbolic-link privileges are required.

Absolute and escaping targets, administration paths, directory links, link
chains, cycles, missing referents, reparse points and cross-submodule referents
are refused before compilation. A link cannot enter a nested repository even
temporarily before `..`, or escape from a child into its parent. The original
link text is retained independently of the materialized file and index. Before
and after compiling, the pinned graph, original link evidence, referent bytes,
materialized copies and complete tracked-source fingerprint must still agree.
Source receipts add `submodules: [{path, repository, source_commit}]` and
`materialized_symlinks` entries with `path`, `git_blob`, `link_target`,
`referent_path`, `referent_git_blob`, `sha256` and `size_bytes`. All paths are
root-relative; the hash and size bind the actual copied bytes.

Without a `go.work`, the main module's local replacement directives must still
resolve to exact committed modules inside the pinned checkout. Absolute paths,
parent traversal outside the checkout, linked directories, and untracked
module/checksum metadata are refused before dependency loading. Dependency
modules' own replacement directives remain inactive, matching Go's behavior.
A `go_module` source receipt records the main and selected replacement manifest
hashes. A committed vendor tree takes precedence over replacement originals;
its `modules.txt`, when present, must also be committed and is recorded by hash.
Go continues to reject inconsistent vendor metadata. Legacy committed vendor
trees without that metadata retain the behavior admitted by Go.

To prefer a release and permit source fallback when acquisition is unavailable:

```powershell
.\install.ps1 -AllowSourceBuild -Yes -Json
.\install.ps1 -AllowSourceBuild -Version v1.2.3 -Yes -Json
```

A selected release falls back to its exact `refs/tags/TAG`; only unavailable
latest-release discovery without a selected tag can use `HEAD`. The same selected
credential is used for API and Git requests. Transport failures, owned request
deadlines and HTTP 408/429/5xx can permit fallback. Public 404/410 responses and
a complete authenticated inventory missing the primary payload can also prove
unavailability. HTTP 401/403, ambiguous authenticated 404/410, malformed metadata,
missing checksum/signature proof and invalid cache or release bytes cannot
authorize source fallback. A verified cache retains precedence. Source failure never retries a
different ref or installs an older release. JSON records `source_fallback` with
the acquisition stage, requested source ref and known release version; the build
retains the same durable unsigned source receipt and family transaction.

For an optional source upgrade after verifying the latest release:

```powershell
.\install.ps1 -AllowSourceBuild -SourceIfStale 10 -Yes -Json
```

The paired flags require online latest-release mode, a supported source policy,
and a canonical integer threshold from `0` through `999999`. Empty, fractional
and exponent values are rejected before acquisition. Only a release more than
that many commits behind the observed default-branch head selects source.
Checksums, configured signatures, archive members and PE architecture are
verified before any freshness query or source build. The authenticated,
bounded GitHub queries resolve the tag and observed head to immutable commits
and require a consistent ancestral comparison. Unknown, denied, redirected,
malformed or divergent metadata keeps the verified release; explicit interruption
returns exit `5` without installation. A stale decision
builds the exact observed head, even if the branch subsequently moves, using
the same complete-family transaction and durable unsigned source receipt as
`-FromSource`. JSON includes `freshness`, with its decision and, when known,
commit distance and pinned commits. Source-build failures leave the previous
installation intact and retain diagnostics; they do not activate a partial family.

`-FromSource` cannot be combined with `-Version`, `-Offline`, `-Recover` or
`-SourceIfStale`. `-SourceRef` requires `-FromSource`; it cannot override the
observed freshness commit. `-SourceTimeout` requires either explicit source
mode or `-AllowSourceBuild`. `-Yes` authorizes replacement only. Offline and
recovery modes refuse source-build options. Checksum and signature failures
never invoke a source build. `-SourceTimeout` is a
per-Git/compiler-command deadline, including
redirected output draining: default 3600 seconds, range 1..86400. A timeout
prevents installation. Cleanup does not claim custody of child processes already
orphaned by an exited parent.

Source success reports `method: "source"`, `signed_release: false`,
`signature_verified: false`, the actual `go_target`, and a `source` receipt with
the requested ref, resolved commit, source fingerprint, package selections,
compiler version and complete executable hashes/sizes. The configured release
triple is labeled `release_target_triple`, not asserted as Go compiler evidence.
`source_receipt` names a private durable JSON file and its hash/size under
`CacheDir/source-receipts/TOOL/`. That file describes verified locally compiled
bytes, not a signed release or a promise that a subsequent installation finished.
Successful temporary source trees are removed; the small receipt remains.

Rust source builds use `source_subdir` and optional `source_package`, require a
committed workspace `Cargo.lock`, and resolve the complete selected workspace
executable family before compiling. Cargo runs with `--locked` and the configured
Windows target in private output. Package identity, tracked-source stability,
PE architecture and each output's bytes are verified before installation. Rust
receipts report the actual `cargo_target` and compiler/package evidence.

Rust recipes may set `source_features` and `source_no_default_features` using
the source-feature contract below. Windows uses identical literal feature
arguments for metadata and compilation, and retains `cargo_features` and
`cargo_no_default_features` in the source receipt.

Bun and TypeScript source builds use `source_subdir` and optional `source_entry`.
They require committed regular `package.json` and `bun.lock` or `bun.lockb` files.
For a workspace member, the lock may live at a committed ancestor workspace
root inside the fetched checkout. Bun's `pm bin` result must identify that exact
dependency root; an unrelated nested package cannot borrow its lock. The root
manifest must declare workspaces, and no search reaches outside the source pin.
The primary entry uses `source_entry` when configured; otherwise it uses the
package's string `bin` or the exact `bin` map key matching its executable name
without `.exe`. Each companion requires its own exact map key. Entries must be
committed regular files within the selected source directory; a leading `./`
is accepted. Every selected provider is resolved before dependencies are installed.

An installed Bun runs one `bun install --frozen-lockfile`, then compiles each
member with `bun build --compile` for `bun-windows-x64-baseline` or
`bun-windows-arm64`. Ambient `NODE_OPTIONS` and `BUN_OPTIONS` are removed.
Committed project configuration and ordinary dependency settings still apply;
this is not a hermetic dependency sandbox. The complete family must preserve
tracked inputs and pass PE architecture and output-byte checks before the
existing journaled installation can replace executables. Bun receipts report
`bun_target`, compiler version, `source_entries`, `package_json_sha256` and
`bun_lockfiles` path/hash/size evidence, with explicitly unsigned local-build
status. Missing/stale locks, unsafe providers or a later companion failure
preserve the installed family.

The Bash source engine follows the same workspace-root selection and frozen
installation policy. Workspace receipts add `bun_workspace.root` (relative to
the checkout), `bun_workspace.member` (relative to that root), and
`bun_workspace.package_json_sha256` for the root manifest. The existing
`package_json_sha256` still identifies the selected package's manifest;
`bun_lockfiles` paths remain relative to the pinned checkout.

Before the first executable replacement, the installer publishes an immutable
local journal with the complete previous and incoming family. An interrupted
transaction blocks ordinary replacement until `-Recover -Yes [-Prefix DIR]`
restores the previous bytes. Recovery runs before network, cache or verifier
access and cannot be combined with `-Version`, `-Offline`, `-CacheDir` or source
build options. It
requires the same tool, repository, platform and prefix; validates the complete
journal, backups and current family before mutation; and refuses unknown changed
bytes, malformed evidence, symbolic links and reparse points. Preserved backups
allow recovery itself to resume after interruption. A published completion marker
authorizes cleanup of completed transaction metadata, preserving the completed
installation. Earlier installers without a journal cannot use this recovery.

With `-Json`, recovery emits `operation: "recover"`, `recovery_action` of
`"rolled_back"` or `"completed_cleanup"`, and `transaction_state` of
`"rolled_back"` or `"committed"`. Actual restoration includes each member's
prior presence and SHA-256/length evidence. These records describe previous
local bytes; they do not authenticate the prior installation as a signed release.
The lock coordinates cooperating installers; the family does not switch
atomically and recovery does not establish power-loss durability.

Generation JSON retains the `installer` envelope and adds `details.shell`;
each `details.installers[]` row keeps `tool`, `path`, `ok` and `exit_code`.
See [ordinary installer generation](INSTALLER_GENERATION.md#native-windows-installers)
for the complete runtime and cache contract.

#### Authenticated release commands

```bash
dsr installer generate-release --policy /absolute/policy.json \
  --public-key /absolute/release.pub --output /absolute/install.sh

dsr installer describe-recipe --recipe /absolute/recipe.json

dsr installer describe-host

dsr installer install --snapshot /absolute/snapshot \
  --recipe /absolute/recipe.json --prefix /absolute/prefix \
  --repo OWNER/TOOL --tag v1.2.3 --sha "$SOURCE_SHA" \
  --builder "$BUILDER" --targets "$TARGETS" --public-key /absolute/release.pub
```

These commands use the authenticated release engines' strict argument parsing
and exact identity, target, compiler-variant and trust policy. `install` accepts
either a complete local `--snapshot` or explicit `--fetch`; it authenticates the
complete signed inventory before installing the recipe's executable and runtime
data set. Changing an existing managed generation requires `--replace`.
Recipe inspection validates policy and reports `authenticated: false`.
Host inspection reports the physical platform and, on Linux, GNU/musl runtime
evidence without reading credentials, downloading assets, or changing an installation. An
unknown C runtime is reported as `libc: "unknown"`. Generated release installers
use this shared observation to choose between an embedded standard GNU/musl
recipe pair; unresolved or nonstandard matrices require `--target-triple`.
See [authenticated installation](RELEASE_INSTALLATION.md) for the snapshot,
recipe, independent contract and activation requirements.

With `--fetch`, `--download-cache DIR` opts into the shared resumable acquisition
engine. `DIR` is the exact persistent snapshot destination and its parent must
exist. The destination, adjacent `.partial` checkpoint and `.lock` must be
canonical and disjoint from the installation and policy inputs. Retries authenticate current remote proof
and every retained payload before downloading missing assets. Changed policy,
key, release generation or inventory refuses reuse; no cache is silently
repaired or treated as offline authority. The result's `download.acquisition`
reports reused and newly downloaded payload counts outside generation identity.
The option is rejected with `--snapshot`; generated standalone release installers
accept the same runtime option. With explicit cache selection, `--dry-run` may
write download storage and its lock while leaving installation state unchanged.

Both global `--dry-run` and command-local `--dry-run` are supported for
`generate-release` and `install`. Generation validates the policy, key, captured
engines, recipes, resulting script and existing-output conflict before returning
a plan. It does not create the selected output or its adjacent lock. Installation
planning authenticates and extracts into private staging without activating a
generation or changing the managed prefix. With `--fetch`, planning still fetches
and authenticates the exact release. A plan is an observation, not a reservation;
execution repeats the validation and concurrency checks.

With global `--json`, the command emits one standard envelope with
`command: "installer"`. `details.action` identifies `generate-release`, `install`,
`describe-recipe` or `describe-host`; all authoritative engine fields remain in `details`,
including `status`, `activated`, `authenticated` and any reported error. The
envelope exit code matches the process result. A successful plan has outer
`status: "success"` and `details.status: "planned"`; it does not claim activation
or authenticated generation. Help is returned as help text within the envelope.
See [standalone release installers](GENERATED_RELEASE_INSTALLERS.md) for pinned
generator policy and distribution trust.

#### Registered-tool installer generation

```bash
dsr installer generate <tool>... [--output-dir DIR] [--dry-run]
dsr installer generate --all [--output-dir DIR] [--dry-run]
dsr installer validate <tool>... [--output-dir DIR]
```

Generation writes `<output-dir>/<tool>/install.sh`; the default directory is
`installers/` beside dsr, overridden by `DSR_INSTALLER_DIR` or `--output-dir`.
The generated script embeds the tool's artifact naming, targets, verification
key, source settings and executable selection. Regenerate it after changing
those settings. Validation checks syntax, ShellCheck and required safety
elements. Configuration errors exit 4; a failure affecting some tools exits 1.

When `release_contract` is present, generation validates and embeds the exact
platform/triple asset inventory. A selected variant resolves its literal
`exact_primary_assets` name before any cache lookup or download. The exact
extension selects gzip (`.tar.gz` or `.tgz`), xz (`.tar.xz`), ZIP (`.zip`), or
otherwise a raw executable. This selection is repeated for each permitted
libc fallback candidate, so an archive and a raw executable can coexist in one
matrix. Ordinary naming templates and compatibility aliases do not replace
these exact names. Checksums and configured signatures verify the selected
asset, and variant cache entries remain separate. Integrity failures never
trigger another candidate.

An omitted singleton target triple uses the standard platform default.
Singleton Rust compiler-target overrides must have a matching explicit
`target_triples` entry; conflicting overrides fail generation. The generated
runtime table requires no jq or yq on the installing machine.

For a generic native Go release, an effective `CGO_ENABLED` value of `"0"` or numeric
`0` declares a build without C-library dependencies. Generation merges global
`env` with `cross_compile.<platform>.env`, with the platform value taking
precedence. Only targets routed to native builds qualify: their `act_job_map`
entry must be absent, empty, or null. Mapped act jobs control their own workflow
environment and cannot inherit this declaration from native build settings;
a `cross_compile.<platform>.method` hint does not override that routing.
When there is no explicit target triple or strict release
contract, automatic installation can select that platform's release on GNU,
musl, or a host with unknown libc. An explicit `--libc` remains exact.
Inline CGO/GOFLAGS overrides and shared build modes disable this inference.
The archive, checksum and signature cache uses a separate `cgo-disabled`
platform suffix; existing generic cache entries are not adopted under the
new policy. Release integrity checks and source-build consent are unchanged.

The generated installer's executable selection follows `workspace_binaries`
and `workspace_binaries_by_target`. An explicit platform override replaces
the global list, including an empty override. An empty or absent effective
list selects only `binary_name`. Each nonempty list must contain that primary
executable. Names must be safe basenames; Windows names are normalized to one
`.exe` suffix and cannot collide when compared without case differences.
Release installation does not require jq to select or install the set.

After checksum and configured signature verification, the installer requires
exactly one nonempty regular archive member for every selected executable.
Missing, duplicate or unsafe members fail before any installed executable is
replaced. All new payloads and backups are staged on the destination filesystem
before replacement starts. A handled replacement failure restores the touched
destinations; unrelated files are preserved. This is a sequence of file
replacements with rollback, not one filesystem transaction over the entire
directory. If rollback cannot restore the family, the installer reports failure
and retains its lock, journal and backup directory for inspection.

Generated Bash installers support explicit recovery after a process interruption:

```bash
bash install.sh --recover --yes --dir "$HOME/.local/bin" --json
```

Recovery runs locally before release discovery and requires Unix Python 3 with
`fcntl`. On Linux, the journal records the writer's PID namespace through
`/proc/self/ns/pid`; recovery must run in that same namespace so it can observe
the original writer and its descendants. It cannot be combined with release or
source selection. An unfinished transaction restores the previous complete
executable family, including removing
members first introduced by that transaction. A recorded completed installation
preserves the verified new family. With no active installation lock in an existing
directory, recovery returns `nothing-to-recover` without changing the installation.

Before changing any executable, recovery checks the entire family, the original
backups, restoration copies, candidate records, directory identities and lock
ownership. It refuses live original writers or descendants, concurrent recovery,
changed or linked files, foreign staging contents, a different tool/platform/host,
and old locks that lack a recovery journal. Ordinary `--yes` never steals a lock.
An interrupted recovery can be resumed with the same command. Successful recovery
retains its journal and original backups beneath
`DIR/.dsr-recovered-<uuid>/transaction/`, then permits a new installation.

Recovery JSON uses `action: "recover"`, an empty `version`, the recovered
`binaries` list, and `recovery: {outcome, recovered, changed_names, evidence_path}`.
The successful outcomes are `rolled-back`, `committed` and `nothing-to-recover`.
The journal covers process interruption and cooperating installer writers; it
does not establish power-loss durability or protect against hostile replacement
of parent directories by another process running as the same user.

Successful installer `--json` output retains the primary `path` and adds
`binaries: [{name, path, sha256, size_bytes}]` for the complete installed set.
It emits one result object. Failed installation emits an error result and
does not report a partially installed set as success.

Rust source fallback selects the same executable set with repeated Cargo
`--bin` arguments in one locked build. Multiple selected binaries use the
workspace unless `source_package` restricts the build to one package. Each
selected output must have exactly one Cargo compiler-artifact provider;
successful Cargo exit status alone does not admit colliding package outputs.
All members share the verified source commit. Source receipts include every
member's hash and size while preserving the primary receipt fields. Source
builds require explicit consent through `--from-source` or
`--allow-source-build` and preserve the configured source-family selection.
Integrity or installation failures never trigger source fallback.

For Rust, `source_features` is an optional array of at most 64 unique literal
selectors, each 1–128 ASCII characters matching
`[A-Za-z0-9_][A-Za-z0-9_.+-]*(/[A-Za-z0-9_][A-Za-z0-9_.+-]*)?`.
`source_no_default_features` is an optional strict Boolean. Each selector adds
one `--features` argument; a true Boolean adds `--no-default-features`. Omitted
settings keep Cargo's normal defaults. Both fields are refused for non-Rust
recipes, including explicit `[]` or `false`, and invalid configuration cannot
replace an existing generated installer. Generated Bash and Windows installers
embed the same selection without accepting a runtime feature override. Direct
`install_source_build` callers can use repeated `--feature NAME` and
`--no-default-features`; invalid selections fail before acquisition or compilation.
The source receipt's `cargo_features` array and `cargo_no_default_features`
Boolean describe the requested selection. They do not claim to enumerate all
features enabled by the dependency graph. A selected executable whose required
features remain disabled prevents installation of the entire family.

Source checkout uses the same GitHub identity as release acquisition and
freshness: `DSR_GH_TOKEN`, `GITHUB_TOKEN`, `GH_TOKEN`, then stored GitHub.com
credentials. A selected credential is supplied only to the exact repository's
HTTPS requests through Git's process-local `--config-env` support, requiring
Git 2.31 or newer. Tokens never enter URLs, command arguments or persisted Git
configuration. Authenticated checkout disables ambient URL rewrites, competing
credential helpers, redirects and Git tracing, and an invalid token cannot use
another `.netrc` account. Without a selected GitHub credential, the existing
Git-only anonymous and custom-helper path remains available. The selected
source ref is still resolved to an exact commit before compilation.

Generated Bash source installers acquire recursive Git submodules at the exact
commits recorded by their parent gitlinks. A newer child branch cannot replace a
pin. Supported URLs are `https://github.com/OWNER/REPO[.git]`, `../REPO[.git]`
within the parent's owner, and `../../OWNER/REPO[.git]`. Each child uses the same
selected GitHub account, with its credential header scoped to that child's
repository. Unsupported hosts/protocols, unsafe paths, duplicate declarations
and unavailable commits are refused before compilation. Submodule update
commands and branch/ignore settings do not select or relax the source graph.
The source fetch deadline covers the complete recursive acquisition, bounded
by 16 submodule levels, 256 repositories and 100000 tracked entries.

`source_subdir`, Go workspace modules/local replacements and Bun workspace
metadata may select files in pinned children. Each child has an independent
Git directory and detached checkout. Before compilation, the installer records
actual tracked working bytes, file kinds, executable bits and literal symlink
targets across the graph. It compares them again afterward without Git clean
filters or index stat caches, and verifies every original HEAD and staged
identity using explicit Git directory/worktree paths. Untracked compiler outputs
remain permitted; ordinary checkout line-ending conversion is preserved.
Source receipts add `submodules: [{path, repository, source_commit}]`, with paths
relative to the root checkout. This is a before/after source consistency check,
not isolation of repository build code. Generated PowerShell source installers
also support the pinned recursive graph, with the Windows regular-file link
materialization rules described above.

For generated Bash installers using an explicit token without `gh`,
`--allow-source-build` permits fallback on classified release discovery,
metadata, asset-inventory and primary-payload availability failures. These
include HTTP 408/429/5xx, DNS/connect/HTTP transfer failures and owned transfer
expiry. Explicit or discovered versions remain pinned to their exact tag;
only unresolved latest discovery selects `HEAD`. Authenticated 404/410,
authentication denial, TLS trust failures, local I/O errors, unsafe redirects,
malformed metadata and checksum/signature/cache failures cannot authorize
source execution. Incomplete HTTP denial responses retain that meaning.
Explicit acquisition cancellation returns 5. Source failures retain diagnostics
and never retry a different reference or silently install an older release.

`--install-toolchain` separately authorizes provisioning a missing or
incompatible compiler for the selected source build. It requires `--from-source` or
`--allow-source-build`; `--yes` alone does not enable it. Rust, Go and Bun use
private toolchain directories and verified official distributions on Linux or
macOS, x64 or ARM64. Installed compilers are reused when compatibility can be
established. Generated Windows installers offer `-InstallToolchain` for Rust,
Go, Bun and TypeScript as described above; Windows Rust builds still require
the selected target's native linker and SDK dependencies. Safe, offline and
required-signature source restrictions still apply. The source receipt records the selected
toolchain and distribution evidence when provisioning occurs. See
[installer generation](INSTALLER_GENERATION.md) for pinning and verification.

With this opt-in, Rust checks the committed toolchain selector and the declared
`rust-version` of the selected executable providers, including workspace
inheritance. Unrelated workspace packages do not raise that minimum. Exact
released pins require an exact match; named channels use installed Rustup
selection with automatic installation disabled. A private replacement must pass
the same source and version admission before compilation. A failed, interrupted
or still-incompatible replacement cannot modify the installed executable family.

On Linux and macOS, private Rust provisioning and compiler activation clear
inherited Rustup mode, trace, fallback-settings and recursion overrides. The
attempt uses its own empty fallback settings, compiler homes and official
distribution roots. Manager self-update is disabled, and the manager's bytes
must continue to match its verified download before bootstrap evidence is issued.
These settings stay inside the source attempt; compatible installed compilers
retain their normal policy.

---

### `dsr docker`

Build, publish, sign, verify and repair container evidence through the shared
container module parser.

```bash
dsr docker build TOOL VERSION --repo-path /absolute/project \
  --dockerfile docker/Dockerfile --output /absolute/image.oci.tar
dsr docker release TOOL VERSION --repo-path /absolute/project \
  --platform linux/amd64,linux/arm64 \
  --certificate-identity "$SIGNER" --certificate-oidc-issuer "$ISSUER"
dsr docker verify "$PINNED_IMAGE" --platform linux/amd64,linux/arm64 \
  --certificate-identity "$SIGNER" --certificate-oidc-issuer "$ISSUER"
dsr docker attest "$PINNED_IMAGE" \
  --certificate-identity "$SIGNER" --certificate-oidc-issuer "$ISSUER"
dsr docker sign "$PINNED_IMAGE"
dsr docker setup --dry-run
```

`PINNED_IMAGE` is an independently selected `REPOSITORY@sha256:DIGEST`.
`build` forwards explicit context, Dockerfile, platform, repeated tag and output
options to the module. `release` uses registry export and retains every digest,
platform, signer, SPDX and final inventory verification gate. `verify` checks
published evidence without building, scanning, logging in, signing or uploading.
`attest` regenerates and verifies per-platform SBOM attestations, but reports the
root signature as `not_checked`; a subsequent `verify` checks that signature.
`sign` alone reports signing without claiming independent signature verification.

Global and command-local dry runs validate and return plans without Docker,
registry, scanning, signing, builder setup or output publication. In particular,
`setup --dry-run` does not inspect, create or bootstrap a builder. Planning does
not establish registry access or credential validity. Missing option values and
unexpected positional arguments fail with exit code 4.

Global `--json` returns exactly one standard envelope using the command name
`docker-build`, `docker-release`, `docker-sign`, `docker-setup`, `docker-verify`
or `docker-attest`. `details.result` preserves the complete module receipt;
`details.status` and `details.dry_run` identify its operation state. Successful
plans use outer `status: "success"` with `details.status: "planned"`; completion
fields such as `pushed`, `signed` and `ready` remain false. Failures preserve the
module's nonzero exit status and do not claim completed publication or verification.
See [container workflows](CONTAINERS.md) for the full exporter, evidence and trust
contracts and the standalone module entry points.

---

### `dsr quality`

Run the configured release checks with durable per-command logs and an
aggregate receipt:

```bash
dsr quality tool --work-dir /path/to/source --check-timeout 1800
```

Each complete configured program runs in a fresh Bash with EOF on its input.
`--check-timeout` accepts an integer from 1 to 86400 seconds. The default is
`DSR_QUALITY_TIMEOUT`, or 3600 seconds when unset. The environment setting also
applies to quality checks inside `dsr fallback`; required checks have the same
deadline and remain mandatory under `--skip-checks`.

A stalled program fails the gate. Its ordinary process-group descendants are
terminated before the complete log is hashed, including children left behind
by a shell that exits successfully. Deadline escalation can take five additional
seconds. Later configured checks still execute, and the aggregate returns 1 if
any check failed. `timeout_seconds` is recorded in each check and the aggregate;
the per-check `exit_code` preserves the actual result. Invalid deadlines return
4 before any check or run state is created. Dry runs return 2 with planned
checks and the selected deadline, without executing them. Source inventory and
configuration reads are outside the per-command execution budget; deliberately
detached sessions are outside process-group cleanup.

A signal-interrupted check stops the gate with exit 5 and aggregate status
`interrupted`. Its receipt retains the raw signal exit code and complete log;
the remaining configured commands appear, in order, as `not_run` with
`executed: false`, a null exit code and no log. The `interrupted` and `not_run`
counts distinguish the stopped command from its unexecuted suffix. The runner
uses a private completion record to distinguish a check killed by SIGKILL from
the supervisor's deadline escalation. Ordinary check failures, including a
command that returns 5, and deadline failures still continue through the
remaining commands and return aggregate exit 1. If interruption evidence cannot
be retained or encoded, exit 5 remains terminal without claiming a complete
receipt. Global `--json` also preserves outer `status: "interrupted"` and exit 5.

The registry containing the check inventory is hashed before reading the
commands and checked again before dispatch and after execution. A change while
loading the inventory refuses dispatch. A change during execution produces
`invalidated-config`, preserves `config_sha256` for the original registry and
`config_sha256_after` for the final observation, and cannot authorize a release.
`config_snapshot_path` retains the exact original registry beside the logs so
the standalone receipt verifier can still verify an invalidated gate's evidence.
This applies even when that registry lives outside the source tree and every
individual command succeeds. The existing raw-source before/after checks remain
in force. An interrupted gate retains both configuration and source observations
but keeps `interrupted` status and exit 5 when either changes; it cannot authorize
a release. The standalone verifier validates the interrupted inventory, count
arithmetic, retained registry and executed logs, including null log fields for
commands that never ran.

---

### `dsr fallback`

Full fallback pipeline: check -> build -> release.

```bash
dsr fallback --repo <name> [--version <tag>]
             [--parallel[=N] | --jobs <N>] [--resume[=RUN_ID]] [--draft] [--prerelease]
             [--verify-upgrade | --verify-upgrade-host <names> |
              --verify-upgrade-platform <targets> | --verify-upgrade-all-hosts]
```

This command coordinates quality checks, builds, verification, signing and
publication, preserving source and artifact identity between stages.

`--verify-upgrade` adds an advisory updater check after confirmed public release
and build-lock cleanup. `--verify-upgrade-host NAME[,NAME...]`,
`--verify-upgrade-platform OS/ARCH[,OS/ARCH...]`, and
`--verify-upgrade-all-hosts` select the existing native host verifier and imply
verification. Repeated host/platform selectors accumulate; explicit hosts may
be filtered by platform, while explicit hosts and `--verify-upgrade-all-hosts`
conflict. Both the default local recipe and selected hosts' literal updater
recipes are frozen before quality checks, builds, signing or publication.
Invalid recipes, deadlines or host selections fail before those stages. The
default local check does not require `hosts.yaml`. A dry run reports the planned
host matrix when hosts were selected and contacts no hosts.

The release child does not execute a second updater check. Ordinary and strict
resume both run the check only after confirming the final public release;
drafts report `{status:"skipped",reason:"draft"}`. `--build-only` with any
verification option returns 4 before configuration-derived work. Pipeline
failures after planning retain a skipped `pipeline_incomplete` report.
Successful publication retains exit 0 even if this optional check fails or is
interrupted. `details.upgrade_verification` contains its separate status and
`verification_exit_code`, with the selected host identities and individual
results in host mode. Interruption stops the remaining host matrix. The existing
`dsr verify upgrade` command retries checks independently of publication.

`--draft` runs keep the release private after uploading and checking its
assets. A successful release step reports `details.release` with the confirmed
`repo`, `tag`, numeric `id`, `draft` and `prerelease`. Plans and outcomes
include `details.draft_requested`. Combining `--draft` with `--build-only`
returns 4 before work starts. Watcher success requires the visibility selected
at launch. On strict recovery the original build intent fixes both
visibility and prerelease mode. A matching draft retry uses the original POST
response, checks existing asset bytes, uploads missing assets, and leaves the
owned draft available for explicit finalization. Its recovery status is `ready`.

Build targets run serially by default. `--parallel` / `-p` uses
`DSR_BUILD_PARALLELISM`, defaulting to 2 when unset or empty. `--parallel=N`
and `--jobs N` select an explicit integer from 1 through 32; repeated concurrency
options use the last value. Invalid bounds, including oversized integers, return
exit 4 before configuration-derived work, quality hooks or state mutation.
`details.parallel_jobs` records the selected bound in plans and execution
results. This bound is passed to the ordinary build scheduler, whose host
capacity and shared-output protections remain authoritative. Concurrency changes
neither the complete configured target matrix nor release admission. A resumed
build may use a different bound without invalidating its retained recipe or
successful target receipts; a fully completed build launches no new workers.

The check step records why the fallback ran (`details.trigger`, e.g. "release
workflow throttled: 1 run(s) over 600s"). A healthy or unavailable check does
not block an explicit manual fallback. Watcher workers instead carry the
reserved `--watch-admission <json>` argument and require fresh evidence for
their exact workflow attempt at each boundary described under `dsr watch`.
This argument requires an explicit version and `--expected-sha`, and cannot
be combined with `--build-only`. Withdrawal returns `2`, changed identity or
invalid admission returns `4`, interrupted reads return `5`, and unavailable
upstream evidence returns `8`. Refusals report `details.phase: "admission"`,
block publication, and retain already built artifacts for eligible recovery.
Explicit cancellation of a manual throttle check stops with exit 5,
records the interrupted check, and blocks quality checks, compilation, signing,
and publication while releasing the coordinator lock. Its step carries
`throttled` and the check's own exit code. The build step covers the quality
gate, build, artifact verification and signing; `--build-only` runs the build
step alone. `details.steps[]` lists the steps that ran.

An interruption during the quality gate also returns 5, releases the coordinator
lock and reports `details.phase: "checks"`. It marks checks `interrupted`, build
and release `blocked`, and verification and signing `skipped`; no subsequent
check, build, signing or publication stage starts. An ordinary failed quality
gate retains the existing build-failure exit 6.

`--resume=RUN_UUID` accepts a saved `partial` build as well as failed or
interrupted builds. It retains the original run UUID and output directory,
validates the saved source and successful target artifacts, and retries only
targets that remain eligible under the existing attempt budget. A partial
checkpoint does not bypass the build step or authorize publication; release
still requires a complete, validated successful build. Cancelled or unknown
checkpoint states are refused before execution.

If a build stopped between recording completion and sealing its outputs,
`fallback --resume=RUN_UUID` uses the pending marker bound to that run and
source commit to finish local artifact collection through `build --resume`.
The build revalidates retained worker results. Fallback verifies the sealed
manifest and payloads before signing or contacting the release publisher.
Completed checkpoint reuse requires the sealed marker and its manifest digest
at verification and again after signing. Direct release of an explicitly
supplied external artifact directory keeps its independent admission rules.

Completed-build reuse also requires the saved repository recipe digest before
isolated source materialization, quality hooks, signing, or publication. It
rechecks the same bytes after quality hooks and before the release handoff;
bypassing the worker scheduler does not bypass recipe admission.

The release step succeeds only when `dsr release` confirms the requested
repository and tag as public. An upload that correctly leaves an unrelated
or explicitly requested draft private returns fallback exit `7`, so an
automatic watch attempt cannot be marked complete while its downloads remain
unavailable. Retrying an ordinary publication with `--resume` uses its retained
creation intent to finish an owned interrupted draft; it cannot publish an
unrelated draft.

Interrupted release discovery or publication returns fallback exit `5` for both
ordinary and strict releases. `details.interruption` retains the failed stage
and original status, and the watcher requires explicit recovery rather than
automatically replaying that attempt. Release discovery checks each completed
page, count and result parse before using its output. An ordinary unavailable
or malformed lookup still returns `8`, and an ordinary release lock conflict
still returns `2`. These failures preserve the completed build checkpoint,
manifest and payloads.

Strict fallback retains a private, build-bound publication handoff before draft
creation. `--resume=RUN_UUID` reuses its completed build, original creation
response, signed asset plan, and canonical output directory. It verifies fresh
release metadata and every existing asset before uploading only missing assets,
then invokes `release finalize --no-dispatch` and verifies its success receipt.
Already-public retries require complete verification. Changed or ambiguous
custody, changed source/configuration/artifacts, unexpected assets, or missing
original POST responses block recovery; no remote asset is replaced or deleted.

`details.publication_recovery` exposes the `build_run_id`, private `intent`,
creation custody when available, release ID, and finalization receipt. Its
status is `prepared`, `ready`, `blocked`, or `finalized`; `ready` identifies
recoverable custody and does not claim publication. Preserve the complete state
and original output directory. Automatic strict recovery inherits the
finalizer's configuration restrictions, documented in the
[recovery guide](NATIVE_RELEASE_RECOVERY.md#resume-an-interrupted-strict-fallback-publication).
Strict inventory verification and recovery paginate the complete assets
endpoint, including the terminal page after an exact multiple of 100 assets.
Later-page errors, malformed records, and duplicate IDs or case-insensitive names
block publication. The observation limit is 100 pages, with a required short
terminal page; the existing 1 MiB private receipt limit still bounds recoverable
plans.

Fallback accepts the same `--sbom`, `--no-sbom`, and `--sbom-format` policy as
ordinary release and forwards it to publication. Build-only runs do not scan.

`--expected-sha <full-commit>` binds a fallback to an observed workflow run.
It requires an explicit `--version` and a nonzero 40-character commit SHA.
By default, before creating build state, the checkout's HEAD and the exact local version
tag must both resolve to that commit, with no tracked or untracked changes.
The same source check runs after quality checks, after the build and before
publication; the successful build manifest must also name that commit.
Immediately before publication the GitHub tag must still resolve to the same
commit. An unavailable remote lookup returns `8`; a changed tag returns `7`.
Build-only runs omit this remote lookup and remain usable without GitHub access.
Replacement Git objects cannot change this identity. A mismatch prevents
publication and is reported with `details.expected_sha` in JSON output.
This option verifies an existing checkout; it does not switch branches or
discard local changes. Manual fallback retains source-version detection when
the option is omitted.

Add `--isolate-source` to recover a queued release even when the configured
checkout has advanced or contains work in progress:

```bash
dsr fallback tool --version v1.2.3 --expected-sha <full-commit> --isolate-source
```

The watcher can use this behavior without additional flags when the tool's
`repos.d/<tool>.yaml` contains:

```yaml
fallback:
  isolate_source: true
```

Isolation requires the explicit version and expected SHA. It creates a private
detached Git repository under `fallback-sources/` in the state directory,
copies the exact committed objects and annotated release tag when available
locally, and otherwise fetches that exact tag from the configured GitHub
repository into private storage. The fetched tag must peel to the expected
commit. Credentials, Git hooks, custom filters, and repository configuration
are not copied. The configured checkout's branch, refs, index, tracked edits,
and untracked files remain unchanged.

Quality checks, build workers, archive includes, and release verification all
use the private source. Configured sibling crates must have exact `revision`
pins and distinct `relative_path` names; their committed sources are copied
beside the main source and checked again at every fallback boundary. Unpinned
siblings are refused. Initialized Git submodules in the main repository or a
pinned sibling are supported recursively. Each parent's authenticated gitlink
selects the child commit; a newer or dirty child checkout cannot replace those
committed bytes. Ordinary absorbed submodules with administration contained in
their parent's `modules` directory and self-contained child `.git` directories
are accepted. Private children receive independent object stores, detached
HEADs and fresh configuration, preserving the developer's child refs, index,
configuration and work. A complete local child graph requires no network or
credential lookup. If local children or their complete ancestry are unavailable,
the main repository's explicit GitHub identity permits acquisition into private
storage. Every child is fetched at the immutable commit selected by its parent,
using only HTTPS GitHub URLs or relative GitHub repository URLs from that
parent's committed `.gitmodules`. Declarations must match the pinned gitlinks;
working-tree declarations, branch heads, file URLs and other hosts cannot select
source. Recursively acquired children retain complete ancestry for native Git
context transport. External
administrative pointers, alternates and linked object stores are never copied.
This uses the existing authenticated source reader with
Python 3.9+ and limits of 100000 tree entries, 256 repositories and 16 nested
submodule levels per source graph. Existing strict source and artifact admission
rules still apply.

A sibling can also be acquired at its exact `revision` when its local checkout
or complete objects are unavailable. Declare its GitHub repository explicitly
inside the tool's `repos.d/<tool>.yaml`:

```yaml
sibling_crates:
  - local_path: /data/projects/shared-core
    relative_path: shared-core
    revision: "0123456789abcdef0123456789abcdef01234567"
    repo: owner/shared-core
```

The `repo` value must be a literal GitHub `OWNER/REPO`, with no URL, credentials,
ref or query. Missing `repo` keeps the sibling local-only. This authority is
accepted only from the per-tool recipe covered by the existing frozen recipe
hash; a `repo` field in legacy `repos.yaml` siblings is refused for isolated
fallback. The per-tool sibling list retains precedence over the registry.
Ordinary builds keep their existing local-source behavior and three-field
checkout identities. Isolated fallback first uses complete local objects
without authentication or network, then fetches only the exact configured SHA
into private storage when needed. It does not create or modify `local_path`.
Pinned recursive children follow the same committed GitHub declaration rules.
Credential discovery and remote acquisition have the existing source-sync
deadline; cancellation blocks later preparation and compilation. Dependency
receipts retain the selected `repo` and actual `transport`, while source and
manifest identity remain bound to the exact commits and recursive graph.
Cargo manifests and configuration must use relative dependency/workspace
paths. Isolation parses committed TOML throughout the root and child repositories
with yq before quality checks and
refuses absolute paths, including escaped and multiline spellings, rather
than rewriting files covered by the pinned commit. A yq version with TOML
input support is required when these files are present.

Every fallback boundary verifies child HEADs, indexes and committed bytes
again, independently of parent submodule-ignore settings. Ordinary native
staging restores a separate Git context for each selected child, so child
build scripts can read their exact pinned Git metadata. Source-sync receipts
retain these contexts in `submodule_git_contexts`, separately from configured
sibling identities, and validate their paths and identities on every receiver.

Ordinary act workflow targets also receive configured pinned siblings. Each
attempt materializes independent private sibling repositories and projects the
workflow's selected job and local `needs` jobs with literal read-only container
volumes beside the main workspace. Docker actions inherit the same volumes.
The original workflow, Cargo manifests, and developer checkouts are unchanged.
Existing runner images and effective container options are preserved; ambiguous
container declarations, reusable selected jobs, conflicting path/mount options,
and host execution that bypasses mounts are refused before execution. See
[pinned workflow sources](ACT_COMPATIBILITY.md#pinned-sibling-sources-in-workflow-builds)
for the supported shapes.

The existing build checkpoint records a `workflow_source` identity in each
affected task, including the original workflow hash and sibling pins. Target
results retain `source_layout` evidence with the projected workflow hash and
recursive private graph. Both execution boundaries, manifest admission, and
resumed output reuse verify this evidence. Changing the pinned source or
workflow requires a new run; a successful receipt without its original layout
evidence cannot authorize reuse.

Each retry creates a fresh controller source copy while resuming the selected
build UUID and its original output directory. Source copies and partial failed
materializations are retained for inspection; `details.source_materialization`
records the private root, source/tag identities, transfer method, pinned
dependencies and selected submodule commits/trees. `--dry-run` plans isolation without creating directories or
fetching. `--build-only` remains offline when the pinned source objects are
available locally; otherwise source materialization itself requires GitHub.
For an ordinary build with pinned siblings or submodules, resume also requires
matching original synchronization evidence and successful target receipts,
including retained history and sidecars. Submodule-bearing runs retain their
path-independent main, sibling and recursive child identities in the existing
source-sync checkpoint and each target receipt, including act-only runs that
need no native transfer. Changed pins or older checkpoints without that graph
evidence require a new build and exit 4; existing artifacts cannot be relabeled
with a newly materialized dependency or child revision.

---

### `dsr repos`

Manage repository registry.

```bash
dsr repos list [--format table|json]
dsr repos add <owner/repo> [--name <tool>] [--local-path <path>] [--language <lang>] [--build-config <file> | --source-config <file>] [--dry-run]
dsr repos remove <name> [--dry-run]
dsr repos info <name>
dsr repos validate [--repo <name>]
dsr repos discover [--org <name>] [--language <lang>]
dsr repos sync [--dry-run]
```

| Subcommand | Description |
|------------|-------------|
| `list` | List all registered repositories |
| `add` | Register a repository and optionally import its build or source-only recipe |
| `remove` | Remove its registry row and disable its retained recipe for automation |
| `info` | Inspect registry metadata or an intentional source-only recipe |
| `validate` | Validate repository configurations |
| `discover` | Discover repositories that could benefit from dsr |
| `sync` | Sync repository metadata from GitHub |

**Registering a buildable tool:**

`repos add --build-config FILE` imports an operator-selected `repos.d` mapping
and registers the same repository, local source path, language and target list.
The mapping must declare `tool_name`, `repo`, an absolute existing `local_path`,
`language`, and supported `targets`. Its remaining build settings are preserved;
DSR does not guess compiler commands or workflow jobs. When the repository name
differs from the tool name, the selected mapping supplies the default tool name.
Explicit `--name`, `--local-path`, `--language` and repository arguments must agree.

```bash
dsr repos add owner/project --build-config ./reviewed-build.yaml --dry-run --json
dsr repos add owner/project --build-config ./reviewed-build.yaml
dsr build tool-name --version v1.2.3
```

Both configuration files are staged under their configuration locks before
publication. Failed writes trigger guarded rollback, and original files are
retained in adjacent `.bak.*` files. An interrupted edit can leave locks and
staging evidence; later edits refuse those locks instead of replacing them.
An existing different recipe is refused. A matching recipe is retained unchanged.
`--dry-run` returns the exact selected recipe and paths in `details.plan`, without
creating configuration, cache, state, locks or backups. Registry-only registration
remains supported and reports when no build recipe exists.

**Registering a source-only tool:**

`repos add --source-config FILE` imports an explicit source publication recipe
into `repos.d/TOOL.yaml`, without creating or changing `repos.yaml`. The mapping
must contain exactly `tool_name`, `repo`, an absolute existing `local_path`, and
`publication_mode: source-only`, with optional boolean `enabled` and a `dispatch`
mapping. Dispatch policy accepts boolean `enabled`, an event string of 1–100
characters, and an array of destination repository names. Missing or null
dispatch fields inherit the next policy level. Registration, inspection,
configuration validation and publication share the same typed admission.
Tool names must
match the source-only publisher's letters, digits, underscores and hyphens
(starting with a letter or digit). Binary settings, inheritance, language and
targets are rejected. `--source-config` cannot be combined with `--build-config`
or `--language`; explicit repository, name and local path selections must agree.

```bash
dsr repos add owner/project --source-config ./reviewed-source.yaml --dry-run --json
dsr repos add owner/project --source-config ./reviewed-source.yaml
dsr release source-only tool-name v1.2.3 --notes-file ./notes.md --no-dispatch
```

An existing same-tool legacy registry row is a conflict even if it has matching
metadata or `enabled: false`. A present registry must have a `tools` mapping;
unrelated entries are retained byte for byte. Registration leases the registry
alongside the recipe and checks it before and after recipe publication, rolling
back its own new recipe if a noncooperating registry change is observed. A
matching retained recipe is checked under its lease without rewriting it or
adding backups. A differing recipe, including an attempt to replace a retained
`enabled: false`, is refused. Ordinary registration of an existing source-only
recipe requires this explicit option so it cannot introduce incompatible legacy
authority.

The preview and success plan include `registration_mode: "source-only"`,
`registry_action: "preserve"`, `registry_entry: null`, and the exact recipe and
destination. No language or default targets are inferred from the source tree.
Previews create no directories, files, locks or backups. This preserves the
source-only publisher's existing binary-configuration and zero-asset restrictions.

**Removing automatic release authority:**

`repos remove TOOL` removes the registry row and sets `enabled: false` in an
existing `repos.d/TOOL.yaml`, preserving its other settings and all build/recovery
history. The recipe is disabled before the registry row is removed, so its higher
configuration precedence cannot leave automatic fallback enabled. This also works
when only the recipe exists. Disabled recipes remain visible in `repos list` with
`enabled: false` and are available for explicitly requested builds. Re-registering
the tool preserves its opt-out; enabling automation requires an explicit recipe
edit. Removal previews include the retained disabled mapping in `details.plan`.

**Inspecting and validating source-only registrations:**

`repos info TOOL` displays the complete admitted source-only recipe even when
`repos.yaml` does not exist. A same-tool registry row is a conflict; inspection
never merges it into a source-only recipe. Native tools continue to show their
registry metadata. Native tool names are selected literally, including dots.

`repos validate` checks source-only recipe fields and registry absence through
the same narrow admission required by source-only publication. Valid recipes are
reported with `publication_mode: "source-only"`, without binary artifact-naming
or target checks. An unavailable local checkout produces a warning. Both filtered
and whole-configuration validation support these intentional recipe-only entries;
ordinary native recipes missing from the registry remain errors, and existing
registry/build disagreement checks still apply. Malformed, dangling and nonregular
recipe inputs fail explicitly instead of disappearing from an unfiltered check.

**validate subcommand:**
- Checks workflow file exists
- Validates local path accessibility
- Verifies build target compatibility

**discover subcommand:**
- Scans GitHub org/user for repos with releases
- Identifies repos with compatible release workflows
- Suggests appropriate build targets based on language

dsr builds from local checkouts, so discover scans `--path` (default
`/data/projects`) for Rust, Go and Node projects and reads each checkout's
GitHub `origin`. `--org` keeps checkouts whose GitHub owner matches
(case-insensitive), `--language` keeps one language, and `--apply` registers
each with its `owner/repo` and local path. `list --format json` is the JSON
envelope; unknown options and formats exit 4.

Ordinary `add`, `remove` and `sync` can write `repos.yaml`; `add --source-config`
preserves it. With `--dry-run` (or the global
`-n`) they show the change and leave the file alone (`details.dry_run`). A
failed write exits 1 rather than reporting success. `validate` exits 1 when
any repository has errors (JSON mode included) and 4 when `--repo` names
nothing in `repos.yaml` or `repos.d`. `sync` needs GitHub access (exit 3
without it) and exits 1, `partial` or `error`, when some repositories could
not be synced.

Every `repos` command suppresses persistent session logging, including reads,
real mutations, previews, help and rejected arguments. An inherited
`DSR_LOG_FILE` must not append session records or diagnostics to `repos.yaml`,
`repos.d/*.yaml` or another configuration path. This applies through command
completion and prevents startup log rotation from modifying the state tree.
Human diagnostics remain on stderr and JSON results remain on stdout.

---

### `dsr config`

View and modify configuration.

```bash
dsr config show [--section <name>]
dsr config set <key>=<value> [--dry-run]
dsr config get <key>
dsr config init [--force] [--dry-run]
dsr config validate
dsr config migrate [--dry-run]
dsr config edit [--dry-run]
```

| Subcommand | Description |
|------------|-------------|
| `show` | Display current configuration |
| `set` | Set a configuration value |
| `get` | Get a specific configuration value |
| `init` | Initialize configuration with defaults |
| `validate` | Validate configuration files |
| `migrate` | Migrate config to latest schema version |
| `edit` | Open config file in $EDITOR |

**init subcommand:**

Initialization preserves existing files unless `--force` is selected.
`--dry-run` (or `-n`) previews the planned creation or replacement without
creating configuration, cache, state, log or backup files or directories. It
works before the command or after `init`, including with `--force` in either
order. Unknown initialization options fail with exit 4 before initialization.
Even an invalid dry-run request leaves an inherited `DSR_LOG_FILE` untouched.
All `config` commands suppress persistent session logging, including real runs
and read commands: a log path that aliases a configuration must not modify it
before backup, after publication, or while reading it. Human progress remains
on stderr; JSON success leaves stderr empty.
A JSON preview has `details.dry_run: true`, `details.initialized: false` and
`details.planned_files` listing the selected configuration paths; successful
real initialization reports `initialized: true`.

A real `init --force` first copies and verifies **all existing configuration
files** into unique adjacent `FILE.bak.TIMESTAMP.SUFFIX` backups, preserving their
ownership and permissions. Each backup is published only after its copy has
completed and been verified; interruption cannot leave an empty backup name
that looks ready to restore. The copies are independent of the live files and
are never replaced by a later reset. All backups from one invocation share
the same timestamp and random suffix, including resets within the same second.
Backup failures stop before any
configuration file is replaced. Selected
symlinks, nonregular files and duplicate file destinations are refused.

All defaults are rendered into private staging directories on the destination
filesystems before any live file changes. Replacements preserve original
ownership and permissions, including read-only modes; new files use mode 0600.
Existing directories keep their permissions; directories created by the
initializer use a private umask.
Publication uses an atomic rename for replacements and an exclusive hardlink
for new files. A failed write therefore cannot truncate a live file, and an
unrelated hardlink to the old file keeps its original content. Initialization
requires hardlink support; unsupported operations fail safely. Changed source bytes,
unsafe replacement types, or a newly appeared destination stop initialization.

Each selected destination has an exclusive `FILE.init.lock` directory during
the operation. Other initializers using that destination return exit 2 without
stealing the lock. Handled failures roll back files still matching the
initializer's published inode, permissions and expected bytes. Rollback leaves
every verified original backup available. If another process has edited a
published file, rollback preserves that newer edit and retains the lock and
staging for inspection. No signal traps replace a sourcing caller's traps.

The JSON result includes `details.backup_paths` for successfully preserved
originals, including if a later operation fails. A preview creates no backups
and returns an empty array. A failure returns nonzero with
`details.initialized: false` and an explanation in `details.errors`.
`details.rolled_back` records whether any published files were restored or
removed, and `details.recovery_required` identifies an incomplete rollback or
cleanup. Human output identifies the retained copies and recovery paths.

The three files are not a single atomic transaction. A killed process can leave
a mix of complete old and new files, all original backups, and its locks. A
later initialization refuses those locks, even with `--force`. Inspect the
`owner` PID inside each lock and establish that the initializer has stopped
before recovery. Select the reported backup generation explicitly; do not use
an arbitrary first match from a backup glob. While its stage is retained, the
lock's private `stage.*/backup-path` file identifies its exact backup even if a
killed JSON invocation never emitted a result. Cleanup starts after all files
are published; if interruption removes some markers, the shared backup suffix
still identifies the original set. To restore one file, copy its
backup to a private sibling and atomically replace the active file:

```bash
file="$HOME/.config/dsr/hosts.yaml"
backup="$file.bak.<timestamp>.<suffix>"  # exact preserved path from this run
restore=$(mktemp "$file.restore.XXXXXXXX") &&
    cp -p -- "$backup" "$restore" &&
    cmp -s "$backup" "$restore" &&
    mv -f -- "$restore" "$file"
```

Restore each affected file, retaining the backup copies. Preserve each stopped
operation's `FILE.init.lock` under a different, unused name before retrying
(for example, `FILE.init.interrupted.<incident-id>`). This keeps the staged
evidence for inspection while releasing the original lock name. Never move an
active initializer's lock. A handled failure that fully rolls back and cleans
up can be retried immediately.

These are local filesystem and process-interruption guarantees. They do not
promise power-loss durability, an atomic view of all three files to readers,
or protection against noncooperating processes replacing parent directories
or racing namespace operations. Avoid concurrent manual configuration edits
during initialization. Native platform qualification is recorded separately
from the portable implementation contract.

**set and migrate subcommands:**

`set` accepts exactly one `KEY=VALUE` assignment. Keys are dotted identifier
paths; values are stored as literal strings, including quotes and newlines.
Persistent edits require mikefarah/yq v4 and jq, an existing regular
configuration file, and exactly one YAML mapping without duplicate keys.
Invalid arguments, missing dependencies, malformed YAML and symlink targets
fail before a write. The sourced `config_set --persist` also fails if it
cannot save; it updates `DSR_CONFIG` only after the transaction succeeds.

Both commands accept global or command-local `--dry-run` (or `-n`). Previews
validate and render the proposed transformation without creating directories,
staging, locks, backups or logs, and without changing configuration memory.
JSON previews report `dry_run: true`, `persisted: false` and `backup_paths: []`.
Unknown options and extra assignments fail before any update.

Real edits use the same `config.yaml.init.lock`, verified original backups,
private staging, permission preservation, atomic replacement and guarded
rollback described for initialization. They refuse active or interrupted
initialization locks. Each successful edit retains a unique adjacent original
backup, even when several edits occur in the same second. An unrelated hardlink
keeps the old content. JSON includes `backup_paths`, `rolled_back`,
`recovery_required` and `errors`; `persisted` is true only when a real write
completes successfully. The same interruption and manual recovery procedure
applies to these single-file transactions.

Schema `1.0.0` is the only version so far: `migrate` fills an absent, null or
empty `schema_version` and refuses an unknown version or a non-string value
(exit 4). Its schema admission is repeated against the preserved original
under the lock before replacement. An already-current configuration is a
successful no-op with `persisted: false`. Migration retains `backup_path` for
its single original as well as the shared `backup_paths` array.

**edit and read subcommands:**

`edit --dry-run` reports the file and editor without launching a process. Its
JSON preview has `editor_opened: false`. A real edit requires yq and jq and
opens a private copy in `$EDITOR`. Saving an unchanged copy completes without
a backup. For changed content, the loader's mapping, schema and dotted-key
checks run before publication. The same backup and replacement transaction
used by `set` preserves file ownership, permissions and an original copy.

Other writers can work while the editor is open. When publishing an edit, if the
original file's identity, permissions or bytes have changed, the edit returns a conflict
(exit 2). A conflict, invalid edit or nonzero editor exit retains the editor
workspace for recovery. JSON reports `editor_opened`, `persisted`,
`backup_paths` and, for an unsuccessful editor session, `candidate_path`.
An edit that publishes successfully and then fails to release its lock reports
`persisted: true` and `recovery_required: true`. The editor's terminal output goes to stderr.

`show --section <name>` selects a key or a dotted section (`signing` shows
`signing.enabled`). Structured answers use a `config` envelope with
`details.action` identifying the subcommand.

Reading a nonempty `config.yaml` requires mikefarah/yq v4 and jq (exit 3 if
either is unavailable). The loader requires one YAML mapping without duplicate
keys. Malformed YAML, multiple documents, unsupported schema versions and
invalid version types fail with exit 4. It also refuses scalar keys or values
containing NUL, which Bash cannot represent, and flattened path collisions
such as a literal `a.b` key alongside nested `a: {b: ...}`. These checks happen
before any resolved configuration becomes visible. Parsing or decoding failure
preserves the caller's entire previous `DSR_CONFIG` map; partially decoded
values and defaults are never published as a successful load.

An absent or zero-byte configuration retains default-only loading for initial
setup, including when the parsers are unavailable. A valid legacy mapping
with an absent, null or empty `schema_version` remains loadable for migration.
Explicit `validate` instead checks the current physical document independently
of defaults or previously loaded settings: it requires a readable file, one
mapping and the string `schema_version: 1.0.0`. It applies the same scalar
admission checks as loading before checking the other configuration files and
repository release contracts. A successful earlier load cannot make a changed
or invalid file pass validation.

For a `repos.d` recipe with `publication_mode: source-only`, validation applies
the source-only metadata rules used by `repos info` and `repos validate`.
It accepts a boolean `enabled: false` and an absent registry, but refuses
binary build settings, inheritance, invalid source identities or paths, and
any same-tool entry in `repos.yaml`. Source recipes must be regular files
containing one mapping without duplicate keys. Native recipes retain their
release-contract validation. These checks inspect configuration without
creating files, backups or logs.

`get` distinguishes a present empty string from a missing key. Literal strings
retain equals signs, backslashes, tabs and embedded or trailing newlines;
flag-like values such as `-n` are data. Human `get` appends one output newline;
JSON preserves the value exactly. Scalar booleans, numbers and null appear in
the resolved map as their string representations. `show` escapes both keys
and values through JSON serialization. Failed public reads return nonzero and,
when jq is available, one error envelope without stale/default configuration
values; failed validation reports `valid: false`.

The signing opt-out environment switch is explicit: `DSR_NO_SIGN=1` and
`DSR_NO_SIGN=true` disable signing. Values `false` and `0` do not override the
file's signing policy. Configuration loading and the signing decision use the
same interpretation.

---

### `dsr signing`

Manage Minisign identities and artifact signatures. The default subcommand is
`check`; other subcommands are `init`, `sign`, `verify`, `fix`, and `pubkey`.

`dsr --dry-run signing sign FILE` and `dsr signing sign FILE --dry-run`
inspect the payload, any adjacent release inventory, the public key and the
proposed sidecar. For a new signature, the preview checks the private key's
file type and reports the payload digest and destination. It does not unlock
the key, prompt for a password or create a signature. When a sidecar already
exists, the preview verifies it with the public key and checks any requested
comments. That check also works with the private key offline.

`dsr signing fix --dry-run` previews mode `0600` for the selected private
key and `0700` for the managed secrets directory, when present. The global
`--dry-run` flag has the same effect. Permission repair requires Python 3.
It checks both destinations before changing modes, refuses symlink leaves
and multiply linked keys, and reports a failure if it cannot verify the
requested mode on the selected object. A custom key outside the managed
directory can be repaired when that directory is absent.

**Initialization:**

```bash
dsr signing init                         # Password-protected key generation
dsr signing init --force                 # Preserve and rotate an existing pair
dsr --json signing init --force --dry-run # Read-only rotation plan
```

`init` accepts `--force`, `--no-password`, `--dry-run` (or `-n`), and `--help`.
Without `--force`, either existing key prevents initialization. The private
key defaults to `$DSR_CONFIG_DIR/secrets/minisign.key` and can be selected with
`DSR_MINISIGN_KEY`; the public key is `$DSR_CONFIG_DIR/minisign.pub`. New parent
directories are private. DSR restricts its managed secrets directory to mode
`0700` but does not change the permissions of an arbitrary existing parent
selected through `DSR_MINISIGN_KEY`. Symlink leaves, directories, special files,
and private/public paths that alias or overlap one another are refused.

A forced initialization copies and verifies every existing original before
generating replacements. Backups are adjacent `KEY.bak.TIMESTAMP.SUFFIX` files;
one unique suffix identifies both members of a generation. Backup publication
is exclusive and never overwrites an occupied name. Every private-key backup
has mode `0600`, even if the original had looser permissions. Minisign generates
both new files in private staging; only a successful, complete generation can
replace either active key. New private keys have mode `0600` and public keys
`0644`. Replacing a key leaves unrelated hardlinks to the old inode unchanged.
The default still prompts for a password; `--no-password` explicitly requests
an unprotected key. `DSR_MINISIGN_PASSWORD_FILE` remains a signing option and
does not supply the new password during initialization.

Global and command-local previews create no files or directories and preserve
all existing key bytes, modes and identities. All signing commands suppress
persistent session logging, so even a configured log path that aliases a key
cannot corrupt it. Human diagnostics and Minisign output go to stderr.

For `--json init`, stdout contains one `signing` envelope and its exit code
matches the process result. `details` contains `action: "init"`, `status`
(`planned`, `initialized`, `help`, or `error`), `initialized`, `dry_run`,
`force`, `password_protected`, `private_key`, `public_key`, `backup_paths`,
`rolled_back`, `recovery_required`, and `errors`. `initialized` is true only
after the complete operation succeeds. `password_protected` describes the
planned or successfully created identity, not a pre-existing key on failure.
JSON mode requires jq before any key changes. Missing dependencies return 3;
invalid destinations/options return 4; conflicting initialization returns 2;
other operation failures return 1.

**Failure and interruption recovery:**

Each canonical key pathname has a `KEY.init.lock` directory. Cooperating
initializers refuse a held lease. Its `stage.*` directory records the preserved
original's `backup-path`; it may also contain `new` or `expected` candidate
bytes. Handled publication failure restores only files that still match this
operation's candidate inode and bytes, using independent copies of the backups.
A concurrent change is preserved and reported as requiring recovery. Backups
remain available after either success or failure.

Termination can leave a mixed pair of complete files, retained backups, and
leases. A subsequent initializer refuses those leases; it does not guess that
they are stale. Stop all signing/rotation writers, inspect both leases and their
matching backup generation, and verify the original pair using a disposable
artifact before restoring it. Restore each key from an independent copy of its
matching backup, retaining the backup itself; restrict the private copy to mode
`0600`. Move the inspected lease directories aside only after recovery. Then
verify a real signature with the restored pair before retrying initialization.

These guarantees concern cooperating writers and process interruptions on a
local filesystem. They do not promise simultaneous visibility of the two new
keys, power-loss durability, or protection against hostile parent-directory
replacement. Finish release signing before rotating its identity.

---

### `dsr sbom`

Generate, validate and publish inventories through the same complete-set engines
used by release finalization. Every operation validates all options before scanner
or remote work; unknown, duplicate/alias-duplicate and missing-value options return
`4` instead of silently dropping the requested policy.

```bash
dsr sbom generate PATH [--format FORMAT] [--output FILE] [--scan-timeout SECONDS]
dsr sbom verify DOCUMENT [--format FORMAT]
dsr sbom generate-artifacts ARTIFACTS_DIR [ARTIFACT_SET_OPTIONS] [--scan-timeout SECONDS]
dsr sbom verify-artifacts ARTIFACTS_DIR [ARTIFACT_SET_OPTIONS]
dsr sbom publish-artifacts ARTIFACTS_DIR --repo OWNER/REPO --tag TAG \
    [ARTIFACT_SET_OPTIONS] [--dry-run] [--allow-published]
dsr sbom verify-release --repo OWNER/REPO --tag TAG --manifest-sha256 SHA256 \
    [--format FORMAT]
```

Artifact-set options are `--format`, `--output-dir` and `--selection FILE`.
Selection binds exact payload names and SHA256 values, including licenses and
runtime data. Omission retains the existing top-level discovery policy. The format
defaults to SPDX except for single-document verification, which auto-detects unless
`--format` is supplied. SPDX/CycloneDX aliases are normalized; a valid document of
the wrong requested format fails verification. Generation accepts a per-scanner
deadline; verified retries and verification require no scanner.

Publication requires a complete local inventory and an existing release containing
matching payloads. It uploads only the standards documents and aggregate inventory,
retains all identity/byte checks, reuses identical assets and verifies remote bytes
before reporting completion. Adding documents to a published release requires
`--allow-published`. It does not create releases/tags or change draft visibility.
Remote verification requires an independently selected manifest digest and checks
the complete remote payload/document set against it. No command authenticates
signatures, scanner identity or build provenance.

Plain generation and local artifact verification print one complete path on success;
single-document verification leaves stdout empty. Remote operations print one JSON
receipt. Global `--json` emits a single `sbom-OPERATION` envelope on success or failure.
`details.authenticated` is false. Verification reports `details.valid` and a
`verification_scope` of `document`, `local-artifacts` or `remote-release`. The latter
two scopes check artifact bytes as well as documents; document validation checks
DSR's supported document contract, not the complete external standards schemas.
Remote engine results are preserved under `details.receipt`. Publication preview
sets `dry_run: true` and `publication_verified: false`; completed publication sets
`publication_verified: true` only after the engine's independent verification.

Global `--dry-run` is supported for publication preflight, including remote reads
with no upload calls. Generation refuses it with exit `4` before scanning or writing
documents. Verification remains read-only. Local conflicts return `2`, missing
dependencies/credentials `3`, scanner/transport interruption `5`, remote integrity
failure `7`, and transport failures `8`; document validation failures retain their
underlying status. See [SBOM lifecycle](SBOM.md) and [explicit inputs](SBOM_SELECTION.md).

---

### `dsr slsa`

Generate or verify SLSA v1 statements through the same library used by release
finalization. Local generation and verification do not upload artifacts or sign
new statements. The remote commands below publish existing authenticated proofs
or acquire and verify complete release snapshots.

```bash
dsr slsa generate ARTIFACT [--repo-path SOURCE_DIR] [--builder ID] \
    [--build-type TYPE] [--invocation-id ID] [--output FILE]
dsr slsa generate-manifest MANIFEST ARTIFACTS_DIR --repository OWNER/REPO \
    [--builder ID] [--output FILE]
dsr slsa verify ARTIFACT [STATEMENT] [VERIFICATION_OPTIONS]
dsr slsa verify-release STATEMENT ARTIFACTS_DIR [VERIFICATION_OPTIONS] \
    [--manifest MANIFEST --repository OWNER/REPO --builder ID]
```

| Operation | Evidence selected |
|-----------|-------------------|
| `generate` | One artifact plus an optional explicit source-checkout observation |
| `generate-manifest` | Every artifact and recorded source/build identity in a successful manifest |
| `verify` | The named artifact's bytes, statement structure, and all supplied verification policy |
| `verify-release` | Every named subject's bytes and all supplied verification policy |

Verification options are `--builder ID`, `--build-type URI`,
`--invocation-id ID`, `--source-repository URI`, `--source-commit SHA`,
`--public-key FILE` and `--signature FILE`. Source repository and commit must
appear together. A public key requires an explicit expected builder; a signature
override requires a public key. The default detached signature is
`STATEMENT.minisig`. `verify-release --manifest` additionally requires
`--repository` and `--builder`, binding the complete statement to that exact
successful build, including the subject set and invocation.

The CLI forwards all selected policies. An incorrect or missing signer,
signature, expected identity or subject fails verification. Without a public
key, verification does not authenticate the statement's producer. `verify`
does not claim to check other subjects in a multi-subject statement.

Generation defaults to `INPUT.intoto.jsonl`; `generate` also accepts the
`--builder/-b` and `--output/-o` aliases. Manifest generation binds the original
manifest digest and checks every artifact's hash and size before publishing its
statement. Existing identical manifest statements are reused byte-for-byte;
conflicting outputs and orphan signatures are preserved and refused. Generation
rejects global `--dry-run` with exit `4` before writing a statement.

JSON uses `slsa-generate`, `slsa-generate-manifest`, `slsa-verify` and
`slsa-verify-release` command names. Verification details include `valid`,
`authenticated`, `authentication_requested`, `verification_scope` (`artifact`
or `release`), `provenance` and `policy`. `authenticated` is true only after
successful verification with the caller-selected key and builder. Generation
always reports `authenticated: false`, an `evidence_kind`
(`post-build-observation` or `build-manifest`) and the output path on success.
Errors preserve the operation's nonzero status and do not claim a successful
output or authenticated verification. Plain generation prints only the output
path; plain verification prints no stdout. Diagnostics stay on stderr.

Unknown, duplicate or incomplete options and excess positional arguments return
`4`. Other statuses are `0` for success, `1` for verification failure, `2` for a
conflicting existing output and `3` for an unavailable dependency. See
[release provenance](PROVENANCE.md) for trust scope and standalone module APIs.

#### Remote provenance and authenticated snapshots

```bash
dsr slsa publish-release STATEMENT ARTIFACTS_DIR [REMOTE_POLICY] [--signature FILE] [--dry-run]
dsr slsa verify-remote [REMOTE_POLICY] [--jobs N]
dsr slsa fetch-release [REMOTE_POLICY] --output-dir DIRECTORY [--resume] [--jobs N]
dsr slsa verify-snapshot DIRECTORY [REMOTE_POLICY]
dsr slsa describe-contract --release-contract FILE --targets PLATFORM_LIST
```

`REMOTE_POLICY` requires `--repo OWNER/REPO`, `--tag vVERSION`, `--sha COMMIT`,
`--builder ID`, `--public-key FILE` and `--targets PLATFORM_LIST`. Optional
`--statement-name`, `--statement-sha256`, `--manifest-sha256`, `--invocation-id`
and `--release-contract` further constrain the selected evidence. Parallel
verification/acquisition accepts `--jobs` from 1 through 32. `--builder/-b` and
publication `--dry-run/-n` are supported aliases; unknown, duplicate or misplaced
options fail before engine execution. Existing `verify-release` continues to
verify local artifact files, while `verify-remote` checks GitHub release bytes.

Publication verifies the selected key, complete local subject set and expected
source/build policy. Its dry-run authenticates only that local evidence and
performs no credential lookup or remote request. Actual publication preserves
the engine's draft-only additions and identical-public-retry policy and reports
success after remote verification. It does not create tags/releases or promote
a draft. Fetch retains a verified complete snapshot; `--resume` rechecks its
original checkpoint and downloads missing work. Fetch refuses global dry-run
with exit `4` before creating output, locks or checkpoints.

Offline `verify-snapshot` authenticates retained local bytes and explicitly
reports `remote_current: false`. `describe-contract` checks the selected release
content contract and target set without claiming authentication. All new plain
commands return one complete engine receipt. JSON command names are
`slsa-publish-release`, `slsa-verify-remote`, `slsa-fetch-release`,
`slsa-verify-snapshot` and `slsa-describe-contract`, with status `success` or
`error`. `details.policy` retains caller expectations and `details.receipt`
preserves the engine result. `verification_scope` distinguishes `local-release`,
`remote-release`, `local-snapshot` and `contract-shape`. Publication preview sets
`local_statement_authenticated: true` only after a successful local check and
`publication_verified: false`; errors do not retain authenticated success.

---

### `dsr verify upgrade`

Check that a tool's update command resolves the intended release:

```bash
dsr verify upgrade TOOL --version 1.2.3
dsr verify upgrade TOOL --build-from-source --version 1.2.3
dsr verify upgrade --all --build-from-source
```

The verifier uses the configured `binary_name` and `upgrade_check_args` (default
`upgrade --check`). It executes the argument array directly, once per selected
tool, and requires a successful process result. An explicit version must match
the updater's reported latest version. `release --verify-upgrade` runs this
check once after successful public publication. In ordinary release JSON,
`details.upgrade_verification` contains the check status, expected and observed
versions, captured output, updater exit code, and `verification_exit_code`.
For example, an updater that exits zero and reports an older release produces
a failed check with `exit_code: 0` and `verification_exit_code: 1`. The release
envelope still records successful publication. Requested checks that reach
release reporting without running carry `status: "skipped"` and a reason of
`draft`, `release_failed`, or `dry_run`.

The release options `--verify-upgrade-host`, `--verify-upgrade-platform` and
`--verify-upgrade-all-hosts` select the same configured matrix as the standalone
host verifier. They imply verification without requiring a second
`--verify-upgrade` flag. Host and platform options are repeatable and accept
comma-separated values; a platform selection filters explicit hosts.
`--verify-upgrade-all-hosts` conflicts with explicit hosts. The default
`--verify-upgrade` remains a local check.

Release validates the local updater recipe, or every explicitly selected host
and its recipe, before authentication, artifact custody, or upload. It retains
an in-memory plan containing each destination, platform, tool, exact updater
argv, selected source recipe, version
and operation deadlines. Execution after public publication uses that plan
without rereading host or tool configuration. A configuration edit during a
long release cannot select a different host, executable or updater arguments.
The default local check uses this same frozen recipe without requiring
`hosts.yaml` and retains its single-result JSON shape. A release preview with
selected hosts adds the read-only matrix to `details.upgrade_verification.plan`;
its checks have `status: "planned"` and no observed platform or hostname. Planning never
contacts hosts or runs an updater.

Executed matrix results have `mode: "hosts"`, overall `status`,
`verification_exit_code`, `checks`, and `summary` under
`details.upgrade_verification`. Every check is bound to the selected host,
connection, platform, primary binary and released version. Ordinary failures
retain the complete matrix; cancellation retains only its completed prefix and
stops before any remaining host. Publication remains successful in the outer
release envelope because these checks run after it has been confirmed.
Retry verification separately with `dsr verify upgrade TOOL --host ... --version
VERSION`. Drafts and unsuccessful publication skip execution. These selectors
belong to the ordinary release command; strict draft finalization remains a
separate operation.

When the executable is absent, or `--build-from-source` is selected, verification
prepares the configured primary executable from `local_path`. Supported
recipes include Go, Rust, Bun, TypeScript and standalone Bash commands on Unix.
`source_subdir` selects the project directory. When
`language` is absent, Go or Rust is inferred from that directory. Source paths
must remain inside the local tree without symlink traversal. Local Go and Rust
verification accepts uncommitted projects and does not require a preexisting
lockfile.

For `language: bash`, the verifier stages the primary script and its selected
companions together from the verification host's Git checkout. It checks each
script's bytes against its executable Git blob at the observed commit and
checks its Bash syntax before running the updater. The updater can invoke
companions from the staged directory by name. The `bash_source` result records
the checkout commit and each command's source path, Git mode and SHA-256.
`--version` selects the release version the updater must report. This example
uses `upgrade_check_args: [self-update, --check, --verbose]` in the `ru` recipe
so the updater prints the latest version even when it is already current.

```bash
dsr --json verify upgrade ru --build-from-source --version 1.7.1
```

Go verification builds the commands selected by `workspace_binaries` and
`workspace_binaries_by_target` for the host. The primary uses `source_entry`
relative to the selected project when present. For each remaining selection,
`workspace_binary_packages` maps the command name to its checkout-relative
package. The primary can also use `main_package`. Commands without a configured
package use `cmd/<name>`, with the project root as a fallback for the primary.
All selected packages must lie within `source_subdir`.
The updater runs with the freshly built family at the front of its search path.
`go_source.entries` records each command's name, package directory and executable
SHA-256. A selected worker must return the full configured family.
Explicit `source_go_ldflags` applies the installer's bounded literal linker
policy to the whole verification family. A nonempty selection requires an
observed Git HEAD and stamps `${version}` as `0.0.0-dev+<HEAD>` and `${commit}`
as that full commit. The requested release version remains the updater's
expected result. The verifier rechecks HEAD before accepting the family and
retains `source_ref`, `source_commit`, `go_ldflags` and `go_resolved_ldflags`
inside `go_source`. Local working edits remain permitted: this HEAD observation
does not authenticate a clean release snapshot. Host plans freeze the exact
linker policy, and the controller recomputes resolved flags from the returned
commit before accepting a worker result. Invalid or mismatched policy refuses
before the updater runs or its result is accepted.
Go verification uses the closest `go.work` between the project and `local_path`,
including workspaces with no root `go.mod`. A nested command can use its parent
module. Without a repository workfile the check uses module mode. The verifier
builds for the running host and ignores ambient `GOWORK`, `GOENV` and `GOFLAGS`.
`go list` must identify exactly one main package before compilation. For Rust,
`source_package` selects a workspace package; absent a package selector, Cargo's
current-package/default-member rules apply. The build runs from the selected
project directory so its Cargo configuration applies. Compilation uses a fresh
private target directory, and verification selects the primary executable from
Cargo's successful compiler-artifact stream instead of guessing `target/release`.

Rust builds honor `source_features` and `source_no_default_features` from the
repository recipe, passing the literal selection to Cargo build. Absent settings
retain Cargo defaults. Malformed feature policy, or either Cargo setting on a
non-Rust recipe, fails before compilation or the updater runs. The source
installer's feature-name grammar, bounds and duplicate checks apply here too.

Bun/TypeScript requires an installed Bun compiler and
uses the source installer's entry, frozen-lock and workspace rules: `source_subdir`
selects the project, `source_entry` selects the primary entry when present, and
otherwise the exact `binary_name` entry or scalar `bin` in `package.json` applies.
`workspace_binaries` and the selected `workspace_binaries_by_target` override
define the complete executable family. The primary may use `source_entry`;
each companion must have its own exact name in the package's `bin` map. Every
provider is admitted before dependency installation, one frozen install serves
the family, and every selected command must compile successfully before the
updater runs. The staged directory leads the updater's `PATH`, so companion
commands resolve to their freshly built executables even after a directory
change. Ambient `NODE_OPTIONS` and `BUN_OPTIONS` are cleared for the updater.
The selected package manifest and `bun.lock` or `bun.lockb` must be committed and
unchanged. A nested workspace uses its admitted root lock and selected member.
Missing or unsafe entries, changed or inconsistent locks and compilation errors
fail verification before executing the update command.
Successful source builds report `bun_source.libc` and ordered
`bun_source.entries`, each with the configured `name`, checkout-relative
`entry`, and staged executable `sha256`. This is local verification evidence;
it does not attest a release snapshot.

Source dependency installation, Go package inspection and compilation use
`DSR_BUILD_TIMEOUT` (default 3600 seconds per operation). A stopped or timed-out
source build returns interruption status 5; `--all` stops before the next tool.
The verifier stages fresh executables in a temporary directory and invokes
the primary updater there. Source verification requires an installed compiler.
`--dry-run` reports the planned build and check without executing them. JSON
mode reports the same updater output, process exit code and expected/observed
versions for installed binaries and fresh source builds. In a single-tool
response, `details.built_from_source` records a completed build, including an
automatic build for a missing binary. A dry run that would compile sets
`details.build_planned` to true. The updater exit code is null until the check
runs. Reporting the result never re-runs the updater.

With `--all --json`, `details.tools` lists the repositories visited in order.
Each selected tool includes its single-tool result and a
`verification_exit_code`. The updater's own `exit_code` can be zero when an
exact-version check fails. A skipped repository includes the reason.
`details.summary` counts passed, planned, failed, skipped and interrupted
checks. Cancellation during source compilation, an updater, or its
`--help` capability probe returns 5 and retains the earlier results.
The interrupted tool is the last entry. Capability discovery uses the same
30-second per-tool deadline as an update check. An expired probe records an
error with `phase: "discovery"`, the supervisor's `discovery_exit_code`, and
a null updater exit code. Other tools can still be checked after a per-tool
deadline. Explicit `upgrade_check_args` bypasses discovery.


#### Host and platform selection

`dsr verify upgrade TOOL` remains local unless a host selector is supplied:

```bash
dsr verify upgrade TOOL --host linux-builder,mac-builder --version 1.2.3
dsr verify upgrade TOOL --platform linux/amd64 --platform darwin/arm64
dsr verify upgrade TOOL --all-hosts --build-from-source
dsr verify upgrade --all-tools --host mac-builder --json
```

`--host` and `--platform` accept comma-separated lists and may be repeated.
`--host=...` and `--platform=...` are equivalent. Host names resolve through
the same typed `hosts.yaml` admission used by native builds; SSH destinations
come from each host's `ssh_host` field. `--platform` filters an explicit
host selection, or selects all enabled hosts matching those platforms.
`--all-hosts` selects all enabled hosts and cannot be combined with
`--host`. Every requested platform must have a matching selected host.
Unknown or disabled explicit hosts, invalid recipes and empty selections fail
before any transport starts. Duplicate host selections execute once.

`--all` and `--all-tools` select configured tools independently of the host
dimension. Combining a named tool with `--all-tools` in host mode is invalid.
For all-tools checks, capability discovery runs on the selected worker;
the controller's PATH cannot stand in for a remote installation.
Explicit `upgrade_check_args` bypasses discovery.

Linux/macOS workers receive the reviewed runtime and the selected recipe on
stdin through a bounded SSH invocation. DSR need not be installed remotely.
Bash 4+, jq, mikefarah yq v4, ps and standard shell utilities are required.
The runner observes its OS, architecture and hostname before checking tools,
and refuses a mismatch with the configured platform before compilation or
updater execution. A failed connection never permits local fallback.
Native Windows receives a standalone PowerShell worker through the same
bounded transport. It requires PowerShell 7.4+ (`pwsh`) on the host's SSH
command PATH, and no remote DSR, Bash, jq or yq installation. The worker observes
the native OS architecture, so an amd64 process on an ARM64 Windows host cannot
silently satisfy an amd64 host selection. Missing runtimes and wrong observed
platforms fail explicitly. Native commands start suspended, enter a private
kill-on-close JobObject before running, and retire their remaining children
on completion, timeout, or worker exit.

The selected recipe carries only the primary binary name, literal updater
argument array and supported source-build fields. Optional
`upgrade_source_paths: {HOST: ABSOLUTE_PATH}` overrides `local_path` for a
particular host. An unmapped `local_path` is interpreted on that host.
Unix workers use that checkout to build Go, Rust or Bun/TypeScript executables
or to stage the selected Bash scripts. Windows source verification supports
Go, Rust, Bun and TypeScript, including the selected source subdirectory/entry,
Cargo package, binary and features. Bun builds the selected complete executable
family using an explicit `source_entry` for the primary, its exact name in a
`package.json` bin map, or a scalar bin entry. Companions require their own bin
map entries. Windows names retain their configured spelling in receipts; the
`.exe` suffix is removed only for provider lookup and added to output files.
It requires installed Bun/Git and committed unchanged manifest, lock and entry
files; ancestor workspace locks require genuine workspace membership. Dependency
installation is frozen, ambient Node/Bun preloads are cleared, compilation uses
fresh output, and selected source inputs are rechecked before updater execution.
Native Windows Bun output selects the x64 baseline or ARM64 target to match the
observed operating system architecture. Frozen host plans retain the complete
family selection. The controller rejects successful source receipts with
missing, extra, reordered or renamed family members, unsafe or out-of-package
entry paths, a mismatched explicit primary entry, or malformed output hashes.
Windows source paths
must be drive-qualified absolute paths such as `C:/projects/ntm`.
Builds use the host's installed compiler and a fresh temporary output directory.
No installed executable is replaced.
These are checkout-based updater checks, not source attestations for a release.

`UPGRADE_VERIFY_TIMEOUT` defaults to 30 seconds for updater execution and
capability discovery. `DSR_BUILD_TIMEOUT` defaults to 3600 seconds per source
operation. `DSR_UPGRADE_HOST_TIMEOUT` bounds one complete tool/host invocation,
including transport; its default is three build deadlines plus two updater
deadlines plus 30 seconds. The first two values must be canonical positive
integers of at most five digits, and the host deadline at most six digits.
An SSH connection attempt also has a 10-second connection timeout.

Host-mode JSON uses `details.mode: "hosts"`, a `checks` array and a summary
counting passed, planned, failed, skipped and interrupted checks. Each check
binds `host`, `connection`, `expected_platform`, observed `platform`,
`observed_hostname`, expected/latest versions, updater `exit_code`,
`verification_exit_code` and captured output. Unobserved platform/hostname
and an unexecuted updater's exit code are null. A zero updater exit status
does not override a version mismatch, missing-asset error or transport failure.
Admission failures have an empty checks array and an admission error.

The aggregate succeeds only when at least one check passes or is planned and
none fails. A failed host retains its result and permits independent later
checks. Interruption returns 5 and stops the matrix with earlier results
retained. Dry runs report planned host/source/argument selections without
starting SSH, compilation or updater execution.


---

### `dsr doctor`

System diagnostics.

```bash
dsr doctor [--fix]
```

Checks:
- gh CLI installed and authenticated
- docker installed and running
- act installed and configured
- SSH access to build hosts (mmini, wlap)
- minisign key configured
- syft installed for SBOM generation

---

### `dsr status`

Show system status and recent activity summary.

```bash
dsr status [--watch] [--compact]
```

| Flag | Default | Description |
|------|---------|-------------|
| `--watch` | false | Continuously update status display (not with `--json`) |
| `--interval` | 5 | Seconds between `--watch` redraws |
| `--compact` | false | Minimal one-line summary |
| `--refresh` | false | Re-run host health checks instead of reading the cache |

`overall_status` is `error` without a valid configuration, `degraded` when a host
is unhealthy or the last command (other than status/help/version) failed — a
usage error (exit 4) or an interrupt does not count — and `ok` otherwise.

**Exit codes:**
- `0`: System healthy
- `1`: System degraded (some issues)
- `3`: System unhealthy (critical issues)

---

### `dsr report`

Generate a detailed status report.

```bash
dsr report [--since <duration>] [--limit <n>] [--repo <name>]
```

| Flag | Default | Description |
|------|---------|-------------|
| `--since` | 24h | Lookback window |
| `--limit` | 20 | Max recent runs in report |
| `--repo` | all | Scope report to a repo |

Runs come from the run logs (`Session started`/`Session finished` records,
rotated logs included); status, help, version and report invocations are not
runs, and usage errors (4) or interrupts are not failures. `summary` always
covers the last 24h; `window` covers `--since`. `throttled_repos` comes from
the last `dsr check` result (`state/check/last.json`) when it is under a day old.

**Exit codes:**
- `0`: Report generated
- `3`: Report failed (missing data or dependencies)

---

### `dsr prune`

Clean up old artifacts, logs, and cache to free disk space.

```bash
dsr prune [--snapshots [--include-latest]] [--dry-run] [--max-age <days>] [--keep-last <n>] [--force]
```

| Flag | Default | Description |
|------|---------|-------------|
| `--dry-run` | false | Show what would be deleted without deleting |
| `--max-age` | 30 | Delete items older than N days |
| `--keep-last` | 5 | Always keep the N most recent artifact sets per tool and build runs per tool/version |
| `--keep-releases` | true | Never delete artifacts for published releases (`--no-keep-releases` to include them) |
| `--snapshots` | false | Reclaim only owned Unix snapshots of retired completed native builds, preserving ordinary artifacts, caches, logs and checkpoints |
| `--include-latest` | false | Consider completed latest snapshots too; requires `--snapshots` and preserves their checkpoints/latest links |
| `--force` | false | Skip confirmation prompt |

Artifact sets are `artifacts/<tool>-<tag>/` with their `<tool>-<tag>-manifest.json`;
`--keep-releases` retains a set when `releases/<tool>-<tag>-upload.json` exists.
Publication keeps that private upload receipt after success. A partial upload
or completed draft also keeps its receipt, so this retention test conservatively
protects recovery inputs without asserting that the release is public. Prune
does not contact GitHub or reconstruct missing historical receipts. The build
run `latest` points to is kept by default. Snapshot-only `--include-latest`
can retire its completed sources; ordinary checkpoint deletion never includes
that run. The global `--dry-run` applies.

Artifact pruning requires a regular manifest that is not a symbolic link at
`artifacts/<tool>-<tag>/<tool>-<tag>-manifest.json` or the adjacent
`artifacts/<tool>-<tag>-manifest.json`. Its tool and canonical version must match
the set name; when both manifests exist, their owner and recorded run/source
identities must agree. Custom, quarantined, worker UUID and other unidentified
directories are retained. A build-purpose marker must describe completed,
publishable release output and bind the internal manifest's digest, run ID and
source commit. Pending or non-publishable output is retained even when an older
manifest remains in the directory. Legacy sets without a purpose marker remain
eligible when their manifest ownership is valid.

For an eligible artifact set, prune acquires both the canonical tag lease and
the possible unprefixed version lease, then verifies that the directory,
manifests and purpose marker still match its initial observation. The leases
remain held through removal of both the directory and adjacent manifest.
Busy or unverifiable leases and changed observations retain the complete set.
The age, per-tool keep-last and published-release retention policies still
apply. `retained_artifact_paths` reports additional exclusions as `{path, reason}`:
`build_custody` for unavailable leases, `publication_pending` for unfinished or
non-publishable output, and `artifact_ownership` for unknown, conflicting or
changed ownership evidence. The path identifies the directory, or the adjacent
manifest when the directory is absent.

Build checkpoint pruning acquires the same tool/version lease used by builds
and holds it through selection and removal. Both the stored version and its
canonical tag are covered when they differ, such as `1.2.3` and `v1.2.3`.
A busy lease, including one inherited by a worker after its coordinator exits,
or unverifiable lease metadata keeps that version's checkpoints. Dry-run only
probes existing leases; it creates no build lease or checkpoint and reports a
current observation, not a reservation for a later invocation.

Checkpoints with recorded source roots are retained, including roots in source
sync history and relocation evidence. Strict snapshots and their private Cargo
caches live outside the ordinary state/cache directories and may be protected
from external cleanup. Removing the checkpoint first would orphan those caches
and discard recovery evidence. The default mode does not reclaim snapshots;
their recorded paths alone do not establish the directory custody required for
automatic deletion. Malformed, mismatched or linked checkpoints and ambiguous
`latest` entries are also retained. These guards apply even with `--keep-last 0`
or `--force`.

JSON results report these additional exclusions in `retained_build_paths`, an
array of `{path, reason}` objects. `build_custody` identifies a busy or
unverifiable build lease, `source_roots` identifies retained source references,
and `invalid_state` identifies an unverifiable checkpoint or resume selection.
These exclusions are successful skips; deletion or lease-release errors still
produce a partial result. The build leases coordinate artifact/checkpoint
cleanup with builds, fallback runs and standalone binary `dsr release` calls.
Strict `dsr release finalize` and mutating `dsr release verify --fix` also hold
these leases, including while a concurrent prune uses `--no-keep-releases`:
that option changes retention policy and cannot override active custody.
Native recovery and the standalone
library finalizer use separate custody mechanisms. Custom outputs outside
`state/artifacts`, logs, files in `state/manifests` and ordinary cache entries
remain governed by their existing retention policies. These checks do not
establish that every recorded recovery input is reclaimable.

**Explicit snapshot retirement (`--snapshots`):**

This mode skips ordinary artifact, log, manifest, cache and checkpoint deletion.
It applies age, per-version keep-last and published-release retention policies
to completed native build runs, retaining `latest` by default. Both the canonical tag and
stored-version leases remain held through host inspection, removal and the
checkpoint transaction. A descendant still holding either lease prevents
cleanup. `--force` skips confirmation only.

`--include-latest` permits snapshot retirement for a completed run selected by
`latest`, including the common case of one successful build per version. It
does not enable checkpoint deletion or bypass completion, publication, artifact
or lease admission. Included latest runs participate in the same keep-last
ordering, so a version with only one run still requires `--keep-last 0`.
Published-release receipt retention also remains active unless
`--no-keep-releases` is supplied. For example:

```bash
dsr --json prune --snapshots --include-latest --max-age 30 \
  --keep-last 0 --no-keep-releases --dry-run
```

Both the checkpoint and the latest symlink remain after successful retirement.
Its collected release output remains available; regenerating removed source
and compiler caches requires a fresh build. Using `--include-latest` without
`--snapshots` returns invalid-argument exit 4.

Every target must be completed and its original frozen artifact receipts must
still verify. The output directory must have a completed publishable release
marker and canonical manifest bound to that checkpoint's tool, version, run and
source commit. Missing, unfinished, diagnostic or corrupt output is retained.
Output/checkpoint/shared DSR paths that overlap a snapshot also prevent its
removal, even when source ownership itself is valid. Local checks compare
device/inode identities as well as paths, covering directory and single-file
bind aliases without relying on hardlink counts.

Fresh strict Unix source synchronization issues a private
`.dsr-snapshot-owner.json` beside `.sbh-protect`, outside authenticated source
bytes. `snapshot_owners` in the sync result and initial context binds the host,
run, source commit, logical and physical paths, actual configured route, owner
UID, directory device/inode, random nonce, and both original marker byte hashes
and file identities. The coordinator retains the original issuance pin and
rechecks it after staging. Relocation retains new host pins in its verified
source-sync receipt. Cleanup unions current and historical roots; an absent,
conflicting or unverifiable ownership pin is a successful retention, never
permission to adopt an existing directory. Native Windows and legacy snapshots
without producer pins remain retained.

The local and SSH workers use the same descriptor-relative implementation.
They revalidate ownership, reject changed directory/marker identities, unsafe
ancestors, mount boundaries, special entries and hardlinks outside the owned
tree, and unlink interior symlinks without following their targets. Source and
private cache contents are removed before the ownership/protection markers.
Every held descendant retains its parent/name chain through removal; moving
that directory outside the snapshot stops further deletion. Nested ownership,
protection and retirement markers are foreign custody boundaries, so an outer
run cannot reclaim another run or protected stage stored beneath it.
An interrupted final directory removal requires the private retirement receipt
issued by that cleanup attempt; a bare empty replacement is not eligible.

Each completed host removal is recorded in `snapshot_cleanup.roots`, with its
original owner pin, actual result and completion time. Original context,
source history, relocation receipts, artifact receipts and checkpoints remain.
The journal retains the original run-directory age so partial retries do not
reset retention ordering. A repeated invocation rechecks the host; an absent
root contributes zero bytes, and a replacement at the old path is retained.
No journal or lease metadata is written in either dry-run form. Dry-run checks
describe the current observation and do not reserve future cleanup.

JSON adds `snapshots_only`, `include_latest`, `snapshot_results` and `retained_snapshot_paths`.
Each result contains `{host, source_root, path, status, size_bytes}`, where
`path` is the owned parent and `status` is `eligible` in dry-run, `removed`, or
`already_absent`. Only eligible/removed parents increase `pruned_count` and
`bytes_freed`. The byte count sums each remaining regular inode's apparent size
once, including the original markers; it excludes directory metadata and
symlink targets, and is not a filesystem free-space measurement.
Retained snapshots contain `{path, host, run_id, reason}`, with the source root
as `path`. Reasons are `snapshot_ownership`, `unsupported_host`,
`snapshot_transport`, or `cleanup_failed`. Whole-run exclusions add
`active_run`, `publication_pending`, and `release_retention` to
`retained_build_paths`. Unknown ownership is a successful skip. Transport,
removal and journal-write failures report `E053`, return partial status, and
preserve already completed per-host progress for the next invocation.

**Exit codes:**
- `0`: Prune completed successfully
- `1`: Partial cleanup (some files couldn't be deleted)
- `4`: Invalid arguments

---

## Error Codes

Structured error codes for programmatic handling:

| Code | Category | Description |
|------|----------|-------------|
| E001 | AUTH | GitHub authentication failed |
| E002 | AUTH | SSH key authentication failed |
| E003 | NETWORK | Network request timeout |
| E004 | NETWORK | Host unreachable |
| E010 | BUILD | Compilation failed |
| E011 | BUILD | Missing build dependencies |
| E012 | BUILD | act workflow failed |
| E020 | RELEASE | Asset upload failed |
| E021 | RELEASE | Tag already exists |
| E022 | RELEASE | Signing failed |
| E030 | CONFIG | Invalid configuration |
| E031 | CONFIG | Missing required config |
| E040 | SYSTEM | Docker not running |
| E041 | SYSTEM | Required tool missing |
| E050 | PRUNE | State directory not found |
| E051 | PRUNE | Prune failed or permissions blocked |
| E052 | REPOS | Repository registry error |
| E053 | PRUNE | Snapshot transport, removal or cleanup receipt failed |
| E060 | REPORT | Report generation failed |

---

## Environment Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `DSR_CONFIG` | ~/.config/dsr/config.yaml | Config file |
| `DSR_STATE_DIR` | ~/.local/state/dsr | State directory |
| `DSR_CACHE_DIR` | ~/.cache/dsr | Cache directory |
| `DSR_LOG_LEVEL` | info | Log level |
| `DSR_NO_COLOR` | false | Disable colors |
| `DSR_JSON` | false | Force JSON output |
| `DSR_THRESHOLD` | 600 | Default queue threshold |
| `DSR_MINISIGN_KEY` | | Path to minisign private key |
| `DSR_MINISIGN_PASSWORD_FILE` | | Private file containing one Minisign password line; used only when creating signatures, requires Python 3 |
| `DSR_GH_TOKEN` | | Highest-priority GitHub API token for DSR |
| `GITHUB_TOKEN` | | GitHub API token, after `DSR_GH_TOKEN` |
| `GH_TOKEN` | | GitHub API token, after `DSR_GH_TOKEN` and `GITHUB_TOKEN` |
| `GH_API_TIMEOUT` | 60 | Positive integer seconds per complete JSON API attempt, standalone authentication check, ordinary release origin inspection or whole watcher preflight (maximum 999999) |
| `DSR_SLACK_WEBHOOK` | config `notifications.slack_webhook` | Slack incoming webhook for `--notify slack` |
| `DSR_DISCORD_WEBHOOK` | config `notifications.discord_webhook` | Discord webhook for `--notify discord` |
| `DSR_NOTIFY_TIMEOUT` | 20 | Positive integer seconds per complete external notification channel (maximum 999999) |

`DSR_MINISIGN_PASSWORD_FILE` enables unattended signing with an encrypted
private key. It is a path, not a password value. The file must be a regular
non-symlink file owned by the current user, with one hard link and no
group/other permission bits (use `0600` or `0400`). Its single password line
may end in LF or CRLF and may contain at most 1022 password bytes. An empty
file, embedded line breaks or NUL bytes, and oversized input are refused; an
explicit blank line supplies an empty password. DSR validates the opened
file's identity and metadata, then supplies frozen bytes on a new private
pipe for each signature. It never consumes an artifact inventory from the
caller's stdin or places the password in a shell argument, environment value,
log, or temporary file.

Without a password file, interactive signing uses a separately opened
controlling terminal when stderr is a terminal and neither `--non-interactive`,
`--json`, `DSR_NON_INTERACTIVE=true`, nor `CI` prohibits prompting. Otherwise Minisign
receives closed input: unencrypted keys work, and encrypted keys fail without
waiting for terminal input. A valid retained signature is verified and reused
without opening a password file. Key generation and rotation retain their
existing input behavior; this variable is a signing credential provider.

DSR's GitHub adapter, release publisher, release repair and authentication
diagnostics use `DSR_GH_TOKEN`, then `GITHUB_TOKEN`, then `GH_TOKEN`, then
the stored `gh` credential for `github.com`. API requests, release asset
downloads and uploads, repairs, and authentication diagnostics use that same
selection. The selected token and `github.com` host are bound to each child
command; an ambient `GH_HOST` or another logged-in Enterprise account cannot
redirect these public-GitHub operations. The caller's environment and saved
logins are unchanged. A rejected explicit token is not replaced with another
account's credential. The sourceable `gh_api` adapter accepts relative API
paths rather than absolute URLs that could change the request's host.

The sourceable `gh_api` adapter returns 124 when its complete attempt exceeds
`GH_API_TIMEOUT`. A deadline, cancellation, or lost mutation response never
authorizes replaying that mutation. Confirmed rate-limit rejections retain the
existing bounded retry policy; each retry gets its own attempt deadline.
Successful draft creation still retains the original response bytes when
requested, while an interrupted attempt cannot leave an accepted creation
receipt or cached response.

A notification delivery that fails (an HTTP error such as a revoked webhook's
404, a failed local hook, or a timeout) is reported and is not recorded as
sent, so the next occurrence of the event is delivered again. Every external
channel has its own `DSR_NOTIFY_TIMEOUT` deadline, including webhook credential
lookup, desktop commands and Agent Mail hooks. DSR retires the channel's child
processes when delivery completes or exceeds that deadline. An invalid bound
refuses external delivery. Notification failures remain best effort: they do
not prevent watcher fallback launch or retain a completed fallback's capacity.
`watch --notify` passes its methods to the
fallbacks it starts; each fallback reports how it ended (`fallback.success`,
`fallback.build_failed`, `fallback.release_failed`, or `fallback.failed`).

---

## Backward Compatibility

### Schema Versioning

- JSON output includes schema version in tool metadata
- Schema changes are additive only (new fields, never remove)
- Breaking changes increment major version

### Deprecation Policy

1. Deprecated flags/commands emit warning to stderr
2. Deprecated features supported for 2 minor versions
3. Removal announced in CHANGELOG

---

## Examples

### CI Integration

```bash
#!/bin/bash
# GitHub Actions fallback in CI

result=$(dsr check --json 2>/dev/null)
if echo "$result" | jq -e '.details.throttled | length > 0' >/dev/null; then
  echo "Throttling detected, triggering fallback..."
  dsr fallback --repo "$REPO" --non-interactive
fi
```

### Monitoring Script

```bash
#!/bin/bash
# Watch for throttling and notify

dsr watch --interval 60 --notify slack --auto-fallback
```

### Build Matrix

```bash
#!/bin/bash
# Build specific targets

dsr build --repo ntm \
  --targets linux/amd64,darwin/arm64,windows/amd64 \
  --version v1.2.3 \
  --json
```

---

## Implementation Notes

### For Developers

1. Use `serde` for JSON serialization (Rust)
2. Use `clap` for argument parsing with derive macros
3. Implement `Display` for human output, `Serialize` for JSON
4. Always capture and report timing information
5. Use UUIDs for run_id (v4)
6. ISO8601 timestamps with timezone

### Testing Requirements

- Unit tests for each exit code path
- Integration tests for JSON schema compliance
- E2E tests for full command pipelines
- Test both success and failure scenarios
