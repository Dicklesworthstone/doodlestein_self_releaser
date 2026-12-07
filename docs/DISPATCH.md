# Resumable downstream release dispatch

`src/dispatch.sh` implements the handoff from a completed release to downstream
checksum, package-formula, and canary workflows (bead `bd-1jt.3.7`). The release
API now persists a local outbox rather than forgetting delivery results every
process invocation. The public `dsr release --dispatch` command uses the same
outbox engine after its publication checks succeed.

## Public release command

```bash
dsr release ntm 1.2.3 --dispatch --dispatch-repos owner/checksums,owner/formulas
```

The release command retains its `dsr_release` default event; select another with
`--dispatch-event NAME`. It preserves the `tool`, `version`, `tag`, `repo`, `sha`,
`run_id`, and `release_url` payload fields, and adds `source_repo` and
`delivery_id`. `version` omits the leading `v`, `tag` retains it, and `run_id` is
`release-<GitHub-release-ID>`. A verified source commit is required; an unresolved
commit never becomes an `unknown` source assertion.

The outbox namespace is the normalized source repository plus its GitHub release
ID. A different process ID or version spelling cannot start another delivery.
Changed events, destinations, source commits, tool aliases, or release evidence
conflict with the saved plan. An intentionally replaced release has a new ID.
Repository and global `dispatch.enabled: false` settings suppress delivery even
when destinations are configured; command-line and environment overrides retain
their precedence.

Dispatch fields use command-line overrides, nonempty `DSR_DISPATCH_*`
environment overrides, the selected tool configuration, then global configuration.
The tool file follows the build/release caller's `ACT_REPOS_DIR`; the normal CLI
initializes this directory from `$DSR_CONFIG_DIR/repos.d`. A sourceable caller
that selects a different registry does not fall back to a same-named tool file
in the default directory. Missing or null fields inherit; an explicit
`dispatch.repos: []` remains empty and never inherits global receivers.

A needed configuration file must parse as one unambiguous YAML document. Duplicate
mapping keys, invalid dispatch field types, malformed YAML, and unreadable files
refuse delivery. Missing `yq` reports dispatch exit `3`; invalid configuration
reports `4`; an interrupted parser reports `5`. The release result retains the
successful publication separately from `details.dispatch.status: "failed"`.
These failures create no downstream outbox and send no event. Explicit opt-outs
and complete higher-priority selections need no lower-priority dispatch fields;
ordinary release configuration admission still applies. Failed or interrupted
publication and retained drafts never start a downstream configuration read.

The saved plan binds the published release ID, tag commit, URL, prerelease mode,
and complete paginated asset inventory. Before each POST, including a rate-limit
retry, DSR rechecks that the release is still public and that its tag and assets
have not changed. Assets without a GitHub digest are downloaded by asset ID and
hashed again. Dispatch cannot turn a failed publication or an explicitly
retained draft into a downstream event.

Publication and delivery have separate outcomes: a successful release remains
successful when downstream delivery is incomplete. JSON reports
`details.dispatch.status`, `exit_code`, `outbox_file`, and per-destination
`results`. HTTP acceptance does not establish that a downstream workflow ran.

## Source-only recipe policy

Source-only tools can retain their downstream event and receivers in the same
recipe used by `repos add --source-config`, `repos info` and `repos validate`.

```yaml
tool_name: source-tool
repo: owner/source-tool
local_path: /data/projects/source-tool
publication_mode: source-only
dispatch:
  event_type: source_release
  repos:
    - owner/installers
    - owner/documentation
```

```bash
dsr repos add owner/source-tool --source-config ./source-tool.yaml
dsr release source-only source-tool 1.2.3 --notes-file ./notes.md --dispatch
```

Publication requires an explicit `--dispatch` or `--no-dispatch` choice. CLI
overrides take precedence over environment settings, recipe fields and global
configuration, in that order. Missing or null fields inherit the next level.
An explicit `repos: []` selects zero destinations. Explicit `--dispatch`
overrides `dispatch.enabled: false`, and `--no-dispatch` suppresses delivery.
Events are bounded to 100 characters, destinations are validated before
publication, and duplicate destinations are normalized into one request.

The complete recipe is fingerprinted in source publication custody. The
selected policy is frozen before release creation and retained in the release
outbox. `release dispatch --outbox PATH` recovers that exact selection after
configuration edits, while accepted destinations retain their acknowledgements.

## Finalizing a reviewed strict draft

The repository-configured strict finalizer can complete downstream delivery when
you explicitly select `--dispatch`:

```bash
TMPDIR=/private/dsr-create-custody.XXXXXXXX \
  dsr release finalize ntm 1.2.3 \
    --artifacts /absolute/path/to/artifacts \
    --create-response /private/dsr-create-custody.XXXXXXXX/dsr-api-response.XXXXXXXX \
    --dispatch --dispatch-repos owner/checksums,owner/formulas
```

Use the original `create_response` and `finalization_tmpdir` returned by draft
creation, together with that draft's artifact directory. Choose exactly one of
`--dispatch` and `--no-dispatch`; finalization still requires an explicit choice.
`--no-dispatch` publishes without reading downstream policy or creating an outbox.
`--dispatch-event` and `--dispatch-repos` require `--dispatch` and retain the
ordinary release command's precedence. As with `dsr release --dispatch`, this
explicit delivery request overrides configured or environment opt-outs. An
explicit empty repository array still supplies no receivers.

All existing original-POST, source, signature, complete-inventory and publication
checks run before delivery. The owned finalizer writes its successful receipt
first, then supplies its frozen signed plan and observed public release to the
same guarded dispatcher. A publication or receipt failure cannot start a handoff.
Dry-run performs verification without publishing or creating downstream work.

Successful finalization keeps exit zero when delivery fails and reports the
separate result in `details.dispatch`. Repeating the original finalization command
with `--dispatch` re-verifies the retained custody and signed files, then reuses
the release-ID outbox without replaying accepted destinations. Once an outbox
exists, `dsr release dispatch --outbox PATH` recovers it without the build files.
Uncertain requests still require that recovery command's explicit
`--retry-uncertain`; repeating finalization alone does not authorize a resend.

## Fallback publication and recovery

`dsr fallback` retains the release command's downstream report in its own
`details.dispatch` field. A strict `dsr fallback --resume=RUN_ID` also completes
configured downstream delivery after recovering and verifying its original
release. Fallback invokes the strict finalizer with `--no-dispatch`, then
passes its authenticated source commit, complete signed asset plan, release ID
and observed URL to the same persistent dispatcher used by a new release.
The dispatcher rechecks the public release before sending each event.

Repository/global dispatch configuration and environment overrides retain their
usual precedence. An explicit opt-out suppresses delivery, and `--draft` never
dispatches. If downstream delivery fails after the release becomes public,
fallback still reports successful publication and records the separate delivery
status and recovery path. A successful release retry preserves already accepted
events. A retry of definitively rejected delivery uses the existing outbox;
uncertain requests still require explicit `--retry-uncertain` through the saved
handoff command below. Changing destinations or event content cannot replace
an existing handoff plan.

Recover the saved handoff directly, including after a strict release has already
been published:

```bash
dsr release dispatch --outbox /absolute/path/to/dispatch/RELEASE_KEY/state.json --status
dsr release dispatch --outbox /absolute/path/to/dispatch/RELEASE_KEY/state.json
dsr release dispatch --outbox /absolute/path/to/dispatch/RELEASE_KEY/state.json --retry-uncertain
```

Use the exact path returned in release JSON or diagnostics. Recovery needs no
local build artifacts and does not reread destination configuration, upload
assets, or publish the release again. It validates the saved request hashes,
delivery identities, history, private file ownership and canonical location,
then retries only eligible unfinished deliveries after the public-release gate.
Missing or corrupt state cannot be replaced with a fresh fan-out. Already
accepted destinations remain untouched.

`--status` is an offline, read-only inspection and returns the saved delivery
status, including nonzero for incomplete work. `--dry-run` is also offline and
read-only, returning a labeled preview with exit zero; it does not qualify the
current remote release. Ordinary recovery leaves uncertain deliveries alone.
After checking the receiver, use `--retry-uncertain` to authorize an exact-byte
resend, which can duplicate a previously accepted event. The original release
command also accepts `--dispatch-retry-uncertain` when resuming publication.

## Release fan-out

The standalone module can also receive an explicitly supplied source identity:

```bash
bash src/dispatch.sh release ntm v1.2.3 \
  --repo-path /path/to/ntm \
  --source-repo Dicklesworthstone/ntm \
  --repos owner/checksums,owner/formulas,owner/canaries
```

`--repo-path` resolves the exact `refs/tags/v1.2.3^{commit}`, including annotated
tags. It does not use the checkout's current HEAD. Alternatively, pass a full
40- or 64-character lowercase commit ID with `--sha`. With both options, the
explicit SHA must match the tag. The source checkout and supplied identity are
trusted operator inputs, not independent proof that a GitHub release exists or
that its artifacts were verified.

`--source-repo` identifies the release's owning repository, independently of the
downstream destinations. Without it, the sourced `act_get_repo` configuration
resolver is used when available, otherwise the default is
`Dicklesworthstone/<tool>`. Omitted `--repos` self-dispatches to that source repo.
Repository names are normalized case-insensitively and duplicate destinations are
coalesced. The complete destination list is validated before the first request.

A release event defaults to `event_type: dsr-release`. Use `--event NAME` to
select a receiver's event type; that event is retained in the request plan,
delivery receipts, and every retry. Changing it for an existing outbox is a
plan conflict. The default payload includes:

```json
{
  "tool": "ntm",
  "version": "v1.2.3",
  "sha": "1111111111111111111111111111111111111111",
  "run_id": "ntm-v1.2.3",
  "source_repo": "dicklesworthstone/ntm",
  "delivery_id": "<destination-specific SHA256 identity>"
}
```

Every retry uses the exact saved request bytes and the same `delivery_id`.
Receivers should validate the source and commit and persistently deduplicate
this ID before doing non-idempotent work. A workflow concurrency group alone
serializes execution; it is not persistent deduplication.

The default invocation ID is `<tool>-<normalized-version>`. Changing a commit or
adding/removing a destination conflicts with the saved plan for that invocation,
rather than silently redefining unfinished work. `--run-id` deliberately creates
a different invocation; using a new ID can repeat downstream effects.

## Recovery and inspection

Rerun the same release command after a partial failure. Already acknowledged
repositories are skipped. Definitively rejected destinations can be retried;
rate-limited destinations wait until their recorded deadline. A complete retry
needs neither credentials nor network requests and preserves the state bytes.

Use the same arguments plus `--status` for read-only inspection. An incomplete
outbox returns nonzero even when inspection itself succeeds. Inspecting a missing
outbox does not create one.

If the POST times out, returns a server error, or has an unrecognized response,
the result is **uncertain**: the receiver may already have been triggered. A
process killed after saving its sending intent is treated the same way. Ordinary
retries leave that destination alone while still processing other pending work.
After checking the receiver and its deduplication policy, an operator can select
`--retry-uncertain` to resend only the uncertain work. The explicit decision is
recorded in attempt history. This option can cause duplicate downstream effects;
it does not make the GitHub dispatch endpoint exactly-once.

An explicit transport cancellation or termination by DSR's request supervisor
also stops the current release fan-out before any later destination is started.
That invocation returns exit `5`; its attempted destination remains `uncertain`,
with the observed transport or worker status in `receipt.interruption.exit_code` and
`outcome: "unconfirmed"`. Even a complete HTTP `204` emitted before the failed
transport cannot acknowledge that request. Accepted destinations retain their
exact history, and unstarted destinations remain pending. A fresh ordinary
resume can deliver the pending work, while replaying the interrupted POST still
requires `--retry-uncertain`. Offline inspection reports unresolved uncertainty
as exit `8` and preserves every saved byte.

State lives under `DISPATCH_STATE_DIR`, otherwise
`${DSR_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/dsr}/dispatch`. An explicit
`--state-dir` overrides that root. Each invocation has a digest-named directory
containing `state.json` and an advisory lock file. The state binds the source,
complete request plan, request hashes, and each target's attempt history.

Persistent sends require `flock`, jq, and SHA256 tooling (`sha256sum` or `shasum`).
The lock is released by the kernel on process exit, including a crash. It is kept
open in transport children so another sender cannot start while an orphaned POST
is still active. State is published by same-filesystem atomic replacement; intent
is saved before the POST, and its acknowledgement is saved afterward. If saving
an acknowledgement fails, the retained sending state prevents blind replay.

The state directory is trusted local storage. These records are not authenticated
against a malicious local writer. Deleting, rolling back, or relocating state can
remove the information needed to prevent duplicates. Atomic publication is not a
promise of power-loss durability or a transaction with GitHub. A corrupt state,
linked state file, mismatched plan, or observed concurrent state modification is
an error, not a reason to regenerate the outbox silently.

## Transport behavior

Only HTTP **204** is an acknowledgement. It means GitHub accepted the dispatch,
not that a workflow was present, started, completed, or updated a downstream repo.
Authentication and validation rejections are returned directly. Lost responses,
5xx responses, and unexpected response codes are not automatically replayed.
Redirects are not followed automatically; use the canonical destination repo.

Explicit rate-limit responses can be retried with bounded backoff. Numeric
`Retry-After` and `X-RateLimit-Reset` deadlines are respected; a wait exceeding the
configured budget returns instead of retrying early. The deadline survives a
release process restart. Unrecognized delay formats are not guessed: such a
persisted rate-limited outcome remains blocked for operator reconciliation.

Settings (all validated before requests):

| Variable | Default | Meaning |
| --- | --- | --- |
| `DISPATCH_MAX_RETRIES` | `3` | Total attempts per transport invocation, from 1 to 10. |
| `DISPATCH_RETRY_DELAY` | `5` | Base backoff in seconds, from 0 to 60. |
| `DISPATCH_MAX_WAIT` | `120` | Maximum individual retry wait, from 0 to 3600 seconds. |
| `DISPATCH_TIMEOUT` | `30` | Deadline for each credential lookup and each HTTP transport, from 1 to 600 seconds. |
| `DISPATCH_PARALLELISM` | `4` | Maximum workers for explicit generic batch `--parallel`, from 1 to 32. |

Release outbox sends are serial. Generic batch concurrency is opt-in. The token
cascade is `DSR_GH_TOKEN`, `GITHUB_TOKEN`, `GH_TOKEN`, then the configured secrets
helper or `gh auth token --hostname github.com`. Explicit tokens are never
replaced by a different authenticated `gh` account. Requests are pinned to
`api.github.com`; curl configuration files, redirects, and implicit curl retries
are disabled. Credentials are passed through stdin configuration, not argv.
Response and transport-error bodies are not copied into diagnostics because an
upstream server can echo credentials or sensitive payload data.

The deadline covers stored-credential and secrets-helper processes as well as
curl, including on hosts without GNU `timeout`. A credential lookup that times
out returns dependency error 3 before starting a POST. Pending work remains
pending; an existing delivery intent records a blocked receipt with no new
HTTP attempt and can be retried normally. If the transport has started when
its deadline expires, delivery remains uncertain even if no HTTP status was
returned. A curl network deadline remains exit `8`; expiry of DSR's
outer supervisor stops the invocation with exit `5` and retains the original
supervisor status in the uncertain receipt. Neither is replayed automatically.
Each lookup and transport has its own deadline; this setting is not a
whole-release deadline.

Cancelling a credential helper stops the invocation with exit `5` before any
later destination starts. This applies to both authentication preflight and the
final token lookup immediately before a POST. If that final lookup stops, the
current delivery is `blocked` with zero HTTP attempts, so ordinary recovery may
retry it without `--retry-uncertain`. Earlier accepted deliveries retain their
history and later destinations remain pending. A credential helper's own signal
exit is distinguished from expiration of DSR's credential deadline; the latter
keeps the dependency-error behavior described above. Cancellation remains terminal
even if the result receipt cannot be encoded.

## API and structured output

The sourced APIs are `dispatch_event`, `dispatch_batch`, `dispatch_release`, and
`dispatch_release_json`. Standalone commands are `event`, `batch`, `release`, and
`json`. For example:

```bash
bash src/dispatch.sh json ntm v1.2.3 --repo-path /path/to/ntm \
  --repos owner/checksums,owner/formulas --status
bash src/dispatch.sh event owner/repo custom-event --payload '{"key":"value"}'
bash src/dispatch.sh batch custom-event --repos owner/a,owner/b --parallel
```

Generic event/batch calls do not use the persistent release outbox. Their JSON
results classify each target as accepted, rejected, rate-limited, blocked, or
uncertain. A stopped generic batch returns exit `5` and lists destinations
that never started as `pending`, with zero attempts and no HTTP status. In
parallel mode, workers already admitted in the same wave are reaped and retain
their individual results; no later wave starts. A missing receipt from a
signalled worker remains uncertain, even if that worker emitted an apparent
acknowledgement before exiting. Ordinary request failures still allow the rest
of the batch to run. Inspect the returned outcomes before manually repeating a
generic batch: unlike release outbox recovery, it has no saved deduplication
history and repeats destinations that were already accepted.
The release JSON includes the outbox path and all per-target outcomes, including
pending work and invocation counts. JSON wrappers preserve nonzero process exits
and keep diagnostics separate from structured details.

Explicit `--dry-run` and global `DRY_RUN=true` perform no authentication, POST, or
outbox creation. An unresolved SHA can be previewed in dry-run only and is labeled
unresolved, never substituted with an unrelated PWD commit.

Typical exits are 0 for acknowledged completion or an explicitly labeled plan,
1 for incomplete fan-out or local I/O failure, 2 for plan/state/lock conflict,
3 for missing credentials/dependencies, 4 for invalid arguments, 5 for an
interrupted dispatch invocation, 7 for a single request's definitive rejection,
and 8 for uncertain delivery or an exhausted
single-request rate limit. These are also the saved-handoff recovery command's
exits; the publishing command separately reports downstream failure in its
dispatch details without changing successful publication into an upload error.

## Regression tests

```bash
bash scripts/tests/test_dispatch_delivery.sh
bash scripts/tests/test_dispatch_outbox.sh
bash scripts/tests/test_release_resume.sh
bats tests/unit/test_dispatch.bats
```

The shell suites use real Bash, jq, Git tags, hashes, filesystem operations,
`flock`, six competing senders, and an injected actual worker `SIGKILL`. Curl and
GitHub authentication responses are executable fixtures, and selected I/O errors
are injected. They do not exercise live GitHub workflows or establish downstream
exactly-once execution. Native macOS/Windows and network-filesystem locking need
separate integration validation.
