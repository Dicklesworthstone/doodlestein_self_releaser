# Execute a release build plan

`src/release_builds.sh` starts builds that have not finished yet, retains verified
completed jobs, and passes their successful manifests to the existing release
bundle collector. Unlike a build set, a build plan pins **inputs**, not output
manifest hashes that cannot exist before compilation. No release API is called.

Three drivers are supported:

- `dsr`: run the existing `dsr --json --non-interactive build` command with a
  frozen configuration and private state/output directories; optionally resume
  the exact native run after a partial failure.
- `xwin`: run the source-pinned Windows x64 or ARM64 runner, including its toolchain,
  Cargo metadata, committed source, optional siblings, and PE admission gates.
- `import`: accept an already-produced manifest selected by its explicit SHA-256.

Together the jobs must cover the exact `required_targets` matrix. Jobs can
share a platform by selecting distinct compiler variants or by assigning
each job its own release assets. The collector verifies the tool, version,
source commit, sibling dependencies, filenames, sizes and hashes.

## Import a build delivered by another host

A producer can export one completed build as a ZIP and a ready-to-run import
plan. From a coordinator's `completed/linux` directory, run

```bash
dsr release export-build --repo owner/demo --id linux \
    --manifest "$PWD/build-manifest.json" --artifacts "$PWD/artifacts" \
    --output /srv/transfer/linux-shard.zip | jq -e '.plan' > linux-plan.json
```

For an ordinary build, point `--artifacts` at the directory holding the listed
payloads. The exporter verifies the successful release manifest and each payload,
packages only the selected files, then reads the ZIP back to verify it can be
imported. The plan includes hashes of both the original manifest and the exact ZIP.
Use `--dry-run` to calculate the same pins without publishing a ZIP. Repeating
an export reuses an identical file. A different existing file returns exit 2.

For transfer between hosts, add `--portable` when exporting. Save the emitted
plan next to the ZIP and copy both to the receiving host. The coordinator
resolves the ZIP filename relative to that individual plan, including when
combining producers with `--add-plan`. It verifies both digest pins after transfer.
Keep the files in that location when resuming the same build session.

For exports using an absolute path, review the pins, set `.builds[0].archive` to the local
absolute ZIP path, and run `dsr release build-plan --plan linux-plan.json
--output-dir /srv/builds/release`. Exports retain the producer's explicit asset
and variant contracts. When native or pinned xwin receipts identify the exact
compiler target of every platform payload, each exported job includes its
`variants`, and the plan includes `required_variants`. To assemble independent
GNU and musl exports, set each archive path on the receiver and pass both plans
to the coordinator.

```bash
dsr release build-plan --plan "$PWD/gnu-plan.json" --add-plan "$PWD/musl-plan.json" \
    --output-dir /srv/builds/release
```

Repeat `--add-plan` for other producers. Inputs must agree on the repository,
tool, tag, source commit and whether they declare asset and compiler contracts.
Job IDs must be unique. Jobs sharing a compiler variant must declare their
asset ownership. Each public asset name, including a shared asset, must have
one owner across the combined release. Use `--dry-run` to inspect
the full plan before building. Reordering the input files preserves the plan
digest, so retries can reuse verified jobs.

For separate jobs building binaries for the **same compiler target**, add
`--component` to each producer's `release export-build` command. For example,
give three producers `--id client`, `--id daemon` and `--id worker` and export
the manifest and files produced by each. The exporter records that job's exact
asset names and builds the release asset contract from the verified manifest.
Combine the three plans with `--add-plan`. Each required filename must belong
to one job. The coordinator checks the assignment during import and recovery,
and the finalizer keeps the same ownership when selecting the completed set.
Both local ZIP and GitHub Actions exports support `--component`.

```json
{
  "id": "linux",
  "driver": "import",
  "targets": ["linux/amd64"],
  "archive": "/srv/transfer/linux-shard.zip",
  "archive_sha256": "<SHA-256 of the entire ZIP>",
  "manifest_sha256": "<SHA-256 of the original manifest bytes>"
}
```

Dry-run validates the selection before the delivery arrives. Execution checks the
compressed bytes (up to 8 GiB), applies the shared archive limits, and requires
an exact match between the ZIP and the manifest inventory. The manifest limit
is 64 MiB. Each extracted payload goes through the same source, target, size,
and content checks as a directory import. A completed job is retained and
reverified on subsequent runs, even if the ZIP has been removed. Existing
`manifest` plus `artifacts_dir` jobs continue to work.

CI producers can put `build-manifest.json` and every selected asset directly
at the root of a ZIP. If the producer uploads only the assets, add a
`manifest` field to the import job with the absolute path to the separately
delivered producer manifest or its filename beside the plan. Joined plans
resolve each filename in the directory of the plan that declared it. This also works with `github_artifact` below.
Supply `manifest_sha256` for those exact manifest bytes and `archive_sha256`
for the delivered ZIP. The coordinator checks the separate manifest before
requesting an Actions artifact. Each asset must appear once under the exact
name recorded in the manifest. Extra files or a mixture of flat and prefixed
paths fail admission. A single selected ZIP remains a release asset when the
manifest is supplied separately. Executable bits are preserved when the ZIP
records Unix permissions.

If collection fails or is interrupted after the manifest has been selected,
the coordinator keeps that attempt's private transport and extracted files.
Repeating the same plan and output directory retries admission from those
retained bytes without reading the original ZIP or creating another attempt.
It rechecks the frozen job, manifest pin, source, targets, complete payload
inventory, sizes and hashes. Changed bytes or a damaged transfer binding refuse
recovery and preserve the selected candidate. A successful import retires its
temporary transport only after the independent completed shard is durable;
recovery also handles interruption between shard publication and acknowledgement.
Transfers that fail before candidate selection still need the original input
on retry. This checkpoint applies to newly retained archive imports; a historic
candidate without its transfer binding cannot authorize offline recovery.

### Import an artifact from a GitHub Actions run

A hosted job can upload the same manifest and `artifacts/` directory as a
single Actions artifact. Supply the artifact ID, its run ID, the ZIP digest
reported for that upload, and an independently reviewed manifest digest.
After the upload finishes, the producer can generate the import plan directly
from the run ID and the action's `artifact-id` and `artifact-digest` outputs:

```bash
dsr release export-build --repo owner/tool --id linux \
    --manifest "$PWD/build-manifest.json" --artifacts "$PWD/artifacts" \
    --github-run-id "$GITHUB_RUN_ID" --github-artifact-id "$ARTIFACT_ID" \
    --github-artifact-sha256 "$ARTIFACT_DIGEST" | jq -e '.plan' > linux-plan.json
```

This checks the producer's local manifest and selected payloads and records the
reported upload digest. The receiving coordinator independently checks the
service metadata and downloaded bytes. For an upload containing only payloads,
include `--detached-manifest` in the export command. Ship the original manifest
beside the emitted plan under its original filename. The plan contains that
filename and the SHA-256 of the verified producer manifest. A manually assembled job uses
the same fields.

```json
{
  "id": "linux",
  "driver": "import",
  "targets": ["linux/amd64"],
  "github_artifact": {"run_id": 1234567, "artifact_id": 7654321},
  "archive_sha256": "<SHA-256 of the uploaded ZIP>",
  "manifest_sha256": "<SHA-256 of build-manifest.json>"
}
```

Execution uses `gh` with Actions read access to the plan's repository on
GitHub.com. It checks artifact ID, run ID, originating repository, head commit,
expiry, and the service digest before downloading. Only the selected job's
bytes are needed, so a usable artifact from a partially failed CI matrix can
still contribute to the release. Transport and payload admission also run on
the downloaded bytes. Dry-run and verified checkpoint reuse require no GitHub
request. A missing or expired artifact leaves the job incomplete.

Actions export plans record `executable_assets`, the sorted names of producer files
with execute permission. Hosted uploads commonly store every file as mode 0644.
The receiver restores execute permission only on these exact manifest assets
and clears it on the other selected assets. An empty list selects no executables.
The coordinator verifies the selection again when reusing a shard or a collected
release. Older plans without the list preserve the mode bits recorded in the ZIP.
Uploading the ZIP created by `dsr release export-build --output` also preserves
its internal Unix modes when GitHub wraps it in another ZIP.

If a producer uploads the single ZIP written by `dsr release export-build` with `actions/upload-artifact`, GitHub can wrap that file in its own ZIP. Supply the Actions artifact ID, run ID and the digest of the outer download as above. Keep the exported plan's `manifest_sha256`. The importer accepts one regular ZIP file at the root of the delivery and applies the archive checks to both layers before admitting the manifest and its payloads. The same layout works for a downloaded delivery selected by `archive` and its outer SHA-256.

The same retained-candidate recovery works for Actions artifacts. Once the
transfer and manifest selection have completed, retrying failed or interrupted
collection needs neither another metadata request nor another ZIP download.
The artifact service can be unavailable on that retry; the complete local
manifest and payload checks still apply.

## Plan and execution

The following example combines native Linux/macOS builds with both Windows architectures.
Replace the deliberately invalid pin placeholders with reviewed SHA-256 values.
The native configuration must already define the requested targets and source;
this command does not rewrite a repository's release contract to admit a subset.

```json
{
  "schema_version": 1,
  "repo": "owner/demo",
  "tool": "demo",
  "tag": "v1.2.3",
  "source_sha": "<reviewed full 40-character source commit>",
  "required_targets": ["linux/amd64", "darwin/arm64", "windows/amd64", "windows/arm64"],
  "builds": [
    {
      "id": "native",
      "driver": "dsr",
      "targets": ["linux/amd64", "darwin/arm64"],
      "config_dir": "/srv/dsr-config",
      "config_files": {
        "config.yaml": "<actual SHA-256>",
        "repos.yaml": "<actual SHA-256>",
        "hosts.yaml": "<actual SHA-256>",
        "repos.d/demo.yaml": "<actual SHA-256>"
      },
      "jobs": 2,
      "timeout": 7200
    },
    {
      "id": "windows",
      "driver": "xwin",
      "targets": ["windows/arm64"],
      "project": "/srv/projects/demo",
      "toolchain_manifest": "/srv/pinned/windows-arm64.json",
      "toolchain_sha256": "<actual SHA-256 of the toolchain manifest>",
      "binary": "demo",
      "package": "demo",
      "asset_name": "demo-aarch64-pc-windows-msvc.exe",
      "offline": true,
      "cargo_cache": "/home/builder/.cargo",
      "cache_dir": "/srv/cache/xwin",
      "timeout": 7200
    },
    {
      "id": "windows-x64",
      "driver": "xwin",
      "targets": ["windows/amd64"],
      "project": "/srv/projects/demo",
      "toolchain_manifest": "/srv/pinned/windows-x64.json",
      "toolchain_sha256": "<actual SHA-256 of the x64 toolchain manifest>",
      "binary": "demo",
      "package": "demo",
      "offline": true,
      "cargo_cache": "/home/builder/.cargo",
      "cache_dir": "/srv/cache/xwin",
      "timeout": 7200
    }
  ]
}
```

```bash
dsr release build-plan --plan /srv/release-plan.json \
  --output-dir /srv/release-run --jobs 2 --dry-run

dsr release build-plan --plan /srv/release-plan.json \
  --output-dir /srv/release-run --jobs 2 > /srv/build-result.json
```

To build in stages, repeat `--only-job ID` for the jobs ready to run now.
Use the same plan and output directory for each invocation.

```bash
dsr release build-plan --plan /srv/release-plan.json --output-dir /srv/release-run --only-job native
dsr release build-plan --plan /srv/release-plan.json --output-dir /srv/release-run --only-job windows --only-job windows-x64
```

The first invocation checkpoints its successful jobs. Once every selected job
succeeds, a still-incomplete matrix returns exit zero with `status: staged`,
`publishable: false` and the deferred job IDs. A selected job failure retains
the usual incomplete result and exit 1. The final invocation rechecks completed
shards and produces the full verified bundle. The selection does not change
the frozen plan digest. Omit `--only-job` to run all remaining jobs.

Planning validates the plan and returns `publishable: false` without spawning
builders, checking host credentials, creating persistent state, or validating
compiler installations. Linux can execute all drivers. A macOS coordinator can
import verified shards from directories, ZIP files or GitHub Actions artifacts,
resume existing imports and assemble the release bundle. For a mixed plan on
macOS, use `--only-job` to select the import jobs. Imports require Python 3,
Bash 4+, jq and either `sha256sum` or `shasum`. Native and xwin compiler jobs
require Linux process supervision, flock, sha256sum and the builders' dependencies.
The output parent must exist. Paths must be absolute and canonical; symlink
components are refused. Use a new output directory outside source checkouts.
Xwin run-directory restrictions still apply, including no whitespace in paths.

`--jobs` controls concurrent **jobs**, from 1 to 32, default 1. Each native job's
optional `jobs` controls its own target parallelism, also default 1. These bounds
multiply; select them for the actual build-host capacity. A job failure does not
cancel independent work. Every started command has a whole-job timeout (default
3600 seconds, range 1..86400), including preparation and final verification.

Native jobs share the caller's host-capacity reservations, even though their
build state is private. A `hosts.yaml` concurrency limit therefore counts native
workers from every job in the plan, other plans using the same state directory,
and ordinary `dsr build` invocations. A full host queues additional workers while
other hosts remain available. Waiting still consumes the job's timeout.

Reservations normally live in `$DSR_STATE_DIR/selector`, or the standard XDG DSR
state directory when `DSR_STATE_DIR` is unset. To coordinate callers that use
different state directories, give all of them the same absolute
`DSR_SELECTOR_STATE_DIR`, for example `/srv/dsr-host-pool`. This selects only the
host-reservation directory; manifests, logs, outputs and resume checkpoints stay
private to each build. Use consistent host aliases and concurrency limits across
their configurations. Existing ownership checks and dead-worker recovery apply
to the shared reservations. Imported artifacts do not occupy a build host, and
the xwin driver's own scheduling behavior is unchanged.

The native driver snapshots the explicitly named config files after checking
their hashes, then freezes all DSR config-file selectors and uses a private
`DSR_STATE_DIR`. `config.yaml`, `repos.yaml`, and `hosts.yaml` are required pins;
additional `repos.d/NAME.yaml` files may be named. Unlisted files are not copied.
Each new or resumed native driver receives the plan's `source_sha`. The build checks
the configured checkout against that commit before it stages sources or starts
compilation. On a mismatch the attempt log records the expected and observed
commits. If Git cannot resolve the commit, the JSON error retains its exit status
and reports a null observed commit. An interrupted lookup stops the build with
exit 5. The collector also checks the completed manifest's source independently
of this preflight.
The copied configuration's bytes and file namespace are checked after execution.
Native host authentication, cache defaults and toolchain environment otherwise
follow the existing builder. No `--allow-dirty`, `--no-sync`, diagnostic mode,
publication flag, or arbitrary shell command is synthesized.

The xwin driver requires a project, toolchain-manifest path/hash and binary.
Each job selects exactly one of `windows/amd64` and `windows/arm64`. The frozen
toolchain manifest must respectively select `x86_64-pc-windows-msvc` or
`aarch64-pc-windows-msvc`; a mismatch is refused before launching the compiler.
Default asset names are `<binary>-<selected-triple>.exe`. Separate jobs can
build both architectures from the same committed project and shared prepared-view
cache, with independent attempt directories and architecture-specific view keys.
The compiler result, producer environment, pinned toolchain and each artifact's
target triple must all agree with the job before its output is admitted.
Select a Windows Rust plugin with `"library": "demo_plugin"` in place of
`binary` or `binaries`. The exact Cargo library target must produce a
`cdylib`. The job emits a target-qualified DLL, or the filename chosen by
`asset_name` ending in `.dll`. The manifest retains the library's Cargo provider
and compiler selection. Its required asset uses `archive_format: "binary"`.

An optional `profile` selects the Cargo build profile for the outputs in that job.
For example, `"profile": "release-interactive"` selects a custom workspace
profile. The default is `release`. The coordinator verifies the selected
profile in the retained build command when admitting or reusing a result.
Changing the profile requires a new run directory.
`package`, `asset_name`, `cargo_cache`, `cache_dir`, and `offline` are optional.
Repository/tag/source SHA/tool come from the plan. To include pinned sibling
repositories, add `"siblings": {"path": "/srv/pinned/siblings.json",
"sha256": "<actual SHA-256>"}`. That file is frozen before being passed as
`--sibling-crates`; the existing runner enforces its individual repository pins.
Toolchain and sibling manifests are configuration, not executable script text.

For executables that need optional Cargo features, an xwin job may also set:

```json
{
  "features": ["demo/cli", "demo/tls"],
  "all_features": false,
  "no_default_features": true
}
```

These are fields on the existing xwin job. `features` is an array of separate
Cargo feature names, including `package-name/feature-name` for workspace
members. The two switches must be JSON booleans. Omitted fields select Cargo's
ordinary defaults. Empty arrays and false switches normalize to omission;
feature ordering and duplicates do not change plan identity. The pinned
runner receives one normalized feature list and identical options for both
metadata observations and compilation. `--all-features` retains Cargo's own
additive behavior when combined with `--no-default-features`.

Feature selections belong to the frozen build plan and exact command receipt.
Retries and recovery cannot change a feature name or switch while reusing a
completed compiler attempt. When a plan selects features, bundle admission
also requires the producer manifest to retain that exact `feature_selection`
under its selected Windows build environment. Missing or contradictory evidence
keeps the job incomplete. An explicitly recorded selection must also agree
when the plan requests default features; a producer cannot silently disable
defaults or add features to that plan. Multiple requested binaries must all pass the
existing source, resolved-feature, and executable checks.

A directory import job uses `id`, `driver: "import"`, `targets`, `manifest`,
`manifest_sha256`, and `artifacts_dir`. It can be combined with either build
driver. It never runs a compiler, and its output hash must be selected in advance.

## Shared release payloads

An exact `required_assets` selection may also include shared files already
declared by a producer manifest:

```json
{"name":"NOTICE","target":"additional","archive_format":"none"}
```

`additional` is an asset owner, not a physical platform. It is valid only on
asset records, never in `required_targets`, a job's `targets`, or
`required_variants`. A shared asset must omit `target_triple`; even an explicit
null is rejected. Shared files do not satisfy physical platform coverage, add
compiler variants, schedule workers, or increase the successful-build count.

The selected producer manifest pins each shared file's owner, hash and size.
Exactly one admitted producer must supply every selected shared name. The
collector refuses missing or unselected assets and duplicate owners, including
two producers supplying identical bytes. A shared name cannot silently disappear
from the publishable aggregate. Existing byte, source, namespace and completed
retry checks apply to these files too.

Xwin jobs advertise an exact executable inventory and cannot supply arbitrary
shared payloads. A plan with only xwin jobs and a shared-asset requirement is
rejected before compilation; combine xwin with a DSR or pinned import producer
that actually owns those files. Merely selecting an eligible producer does not
prove ownership: collection still requires its successful manifest and bytes.

Completed imports retain their shared files for offline retries. To preserve
raw names or explicitly package shared files into archives, use the
[shared-payload recipe contract](RELEASE_PACKAGING.md#shared-release-payloads).

## Recovery and publication

Each invocation reads the same canonical plan. Job and target ordering does not
change its identity; changing source, config pins or execution settings does.
`--jobs` may be changed on retry because it controls scheduling, not build inputs.

```text
release-run/
  plan.json                         # Frozen canonical input plan
  state.json                        # Job attempts and selected completion pins
  attempts/ID/000001/                # Command, private inputs, stdout/stderr, outputs
    driver-exit.json                # Supervisor's durable observed command exit
  attempts/ID/000002/                # Failed retries never overwrite earlier attempts
  completed/ID/build-manifest.json   # Verified, pinned producer manifest
  completed/ID/artifacts/            # Copied, not hardlinked, accepted payloads
  build-set.json                    # Created only when every job is admitted
  bundle/release/                    # Existing complete aggregate format
```

Nonzero builder exits, missing/ambiguous completion JSON, changed inputs, missing
manifests, wrong-source manifests and corrupt payloads cannot complete a job.
An incomplete invocation returns exit 1 and lists failed jobs; their specific
exit codes remain in `state.json`. The same command retries failed/interrupted
jobs in fresh attempt directories and independently revalidates completed jobs.
Native jobs can opt into exact-run resume as described below. Without that
option, failed native and xwin compilations restart in fresh state/output
directories. A selected candidate from a successful compiler is instead
recovered as described below, regardless of native target-resume policy.

### Resume partial native jobs

Add `"resume": true` to a `driver: "dsr"` job before the first invocation to
retain successful native targets when another target fails. This is a boolean
job policy, not a global CLI flag, and belongs to the frozen input plan. Omitted
or `false` preserves fresh-attempt behavior. Xwin/import jobs do not accept it.

On retry the coordinator calls the existing `dsr build --resume=RUN_UUID` with
the same frozen configuration, private state root, output directory, version,
and target ordering as the original native run. It never follows the `latest`
symlink, selects a newer run by timestamp, or supplies `--no-sync` to bypass
source admission. DSR's existing resume checks still validate source roots,
host/configuration bindings and each retained target's artifact evidence.

Each coordinator attempt retains separate command/input receipts and stdout/
stderr logs. Its `native` state record identifies the owning `session_attempt`,
the observed `run_id`, and the explicit `resume_run_id` (null for a fresh run).
`native-before.json` and `native-after.json` preserve the underlying checkpoint
observations. The native backend may update its state and retry failed target
outputs in the original session; earlier coordinator logs are never overwritten.

The source SHA, tool, version, target list and output path must agree with the
input plan. Changed configuration snapshots, ambiguous/missing native runs,
modified invocation receipts, symlinked checkpoints, or diagnostic state fail
before execution. A backend rejection is not retried as a fresh build. The
original external configuration directory may go offline after admission;
resume revalidates and consumes the frozen copy. Required source checkouts and
remote hosts remain subject to the native builder's own availability checks.

A failure before any native checkpoint exists gets a new isolated session.
An already-observed checkpoint that disappears is an error. Native `cancelled`
state is terminal. A bare completed checkpoint cannot authorize import.

DSR can stop between recording `completed` and publishing the final manifest
and its purpose receipt. Repeating the same plan with `resume: true` can now
finish either interrupted publication step. The coordinator requires the
failed supervisor receipt, unchanged invocation, logs and checkpoint, and
the exact pending `.dsr-build-purpose.json` observed for that run and commit.
It passes the original UUID to a new supervised DSR invocation so DSR can
revalidate its source and retained targets. Only a successful invocation
with a completed publication receipt binding the same run, commit, manifest
name and SHA-256 can finish the job. Missing, changed or unrelated receipts
block recovery. Earlier failed attempts keep their original exit evidence.

For resume-enabled native jobs, the coordinator can also recover a failed or
interrupted **artifact import after successful compilation**. This requires its
already-persisted `candidate` manifest pin: the driver must have exited zero and
passed completion checks before that pin was selected. Recovery revalidates the
original command/input receipts, frozen configuration, successful JSON envelope,
completed native UUID and checkpoint snapshot, then imports only the previously
selected manifest and its exact payload hashes. It does not rerun the compiler,
invent a new manifest pin, or infer success from files left in an output folder.

Each such retry retains an `admission-recovery-*` directory under the original
attempt, containing its selection and admission log. Continued corruption or a
missing payload keeps the candidate selected and the job incomplete; another
compiler is not started as a fallback. Repairing/transferring the originally
selected bytes permits retry without repeating a completed build. A terminal
native run without either an admitted candidate or the supervisor receipt
described below still requires inspection. A completed checkpoint or
success-shaped stdout alone never supplies proof of a successful command exit.

This is native **target-level** resume, not a promise to reuse every failed
compiler's intermediate cache or to continue a remote process after a network
partition. Run `bash scripts/tests/test_release_builds_resume.sh` for exact-run
selection, target retention, signal cancellation, interrupted import recovery,
state/configuration drift and failure-boundary tests. Native compilation/SSH
is an explicit command-boundary fixture; the
coordinator and full bundle/SLSA modules run unchanged apart from this feature.

### Recover a command after its coordinator dies

Each newly executed native or xwin command has a local supervisor that owns its
actual timed driver process. The supervisor retains the coordinator lock while
the command runs, observes its real wait status, stops and reaps remaining local
descendants, then writes an exclusive, fsynced `driver-exit.json` in that attempt.
The receipt binds the original argv, plan/job/attempt identity, command and input
documents, stdout and stderr bytes, selected manifest, native publication marker
when present, and the native checkpoint when exact native resume is enabled.
Its `wait_status` always records the actual
driver outcome; JSON claiming success cannot replace a nonzero or signal exit.

The supervisor enforces each job's timeout with its own monotonic clock,
starting immediately before driver launch. It does not invoke a host `timeout`
utility. A deadline sends TERM and allows up to five seconds before KILL;
the receipt records `deadline_exceeded: true` and effective exit `124` while
preserving the actual driver `wait_status`. A driver that handles TERM and
returns zero still cannot supply a completed shard after its deadline. An
ordinary driver exit `124` has no deadline marker. The optional marker must be
the literal boolean `true` and agree with the effective status during recovery.
Cancellation of the supervisor takes precedence over a previously reached
deadline and never extends either cleanup budget.

A supervisor can receive cancellation after its driver exits, while it settles
descendants or reads the evidence. The first caught SIGINT, SIGTERM or SIGHUP is
then recorded as `supervisor_signal`, and the receipt's effective `exit_code` is
`128 + supervisor_signal`, even when the actual driver returned zero. That
attempt cannot supply a completed shard or publishable bundle. Receipt admission
requires the exact supported integer signal and matching effective status; older
uncancelled receipts retain their existing interpretation.

Evidence collection remains interruptible. After all evidence is acquired, the
supervisor blocks these signals, includes already pending cancellation, and
selects and publishes its terminal receipt. Signals arriving after status
selection are delivered after sealing and cannot revoke the selected completion.
This is a defined publication boundary, not a guarantee of bounded filesystem
write or fsync latency.

CLI cancellation still exits with interruption code `5`. When the supervisor
observes a terminal signal, attempt history retains that actual normalized exit
(for example, `143` for SIGTERM) as a failed attempt. `interrupted` identifies
attempts for which no terminal driver evidence was observed.

Killing only the coordinator therefore does not lose a successful command's
completion. The supervisor can finish and retain the receipt independently.
Another invocation remains locked out until the supervisor and its descendants
release the inherited lock. Retrying the same plan checks that original attempt's
receipt and unchanged evidence, repeats the existing native run, configuration,
envelope, manifest and artifact admission checks, and imports the same manifest
hash without starting another compiler. A previously written, identical
`native-after.json` is retained; a conflicting observation is refused.

Completion evidence is checked again around artifact import, before the job is
recorded as completed. An interrupted import that already produced a retained
directory cannot bypass these checks on retry. Changed command/input documents,
logs, manifest, native checkpoint, frozen configuration or observed exit receipt
leave the job incomplete. The original receipt stays selected; starting a fresh
compiler cannot silently replace that evidence. Restoring the originally selected
bytes permits recovery under the same checks. Admission retries retain separate
`driver-admission-recovery-*` directories inside the original attempt.

Once a candidate's complete shard has been atomically imported, its verified
retained manifest can supply those same pinned bytes if the original compiler
output directory goes offline before acknowledgement. The retained shard still
passes full admission, and the original command, logs, configuration and exit
receipt remain checked. A present but changed producer manifest cannot be
replaced by this offline recovery path.

Genuine nonzero driver exits retain the existing failed-job retry policy. Missing,
linked or malformed exit receipts never authorize a terminal native checkpoint.
A supervisor killed before writing its receipt can still leave a completed
native run requiring inspection; this is not recovery from arbitrary loss of all
local completion evidence or a distributed transaction. These receipts are local
cooperating-writer custody, not cryptographic attestations of compilation.

Cancellation forwards to the supervisor's distinct driver process group. A Linux
subreaper also settles orphaned local writers, including a child that created a
new session, before evidence is sealed. Only live owned children are signalled;
no PID restored from persistent state is trusted. Cleanup stays inside the
coordinator's existing five-second grace. Killing the coordinator deliberately
with SIGKILL differs from requesting cancellation: its surviving supervisor can
finish the selected command, while SIGTERM, SIGINT and HUP request cleanup.

The native resume test also covers real coordinator SIGKILL, failed/signalled
drivers, missing completion JSON, changed retained evidence, mutation after real
artifact import, an escaped writer retaining stdout and the lock, and a
signal-ignoring child during cancellation. Use `DSR_BUILD_COMPLETION_ONLY=1` to
run just these completion controls. Compilation remains an explicit fixture;
process supervision, wait statuses, custody, admission and recovery are real.
The existing build-plan suite also covers supervisor signals after a successful
driver exit, first-signal precedence, malformed signal evidence, explicit fresh
retry, and post-selection completion reuse. Run these focused cases with
`DSR_BUILD_SUPERVISOR_ONLY=1 bash scripts/tests/test_release_builds.sh`.

### Recover completed native and Windows cross-compilation

Post-compilation import recovery also applies to `xwin` jobs and native jobs
without `resume: true`. A zero compiler exit and valid completion envelope can
select a manifest before copying all its payloads succeeds. Once that
`candidate` exists, a retry preserves its exact hash and original attempt;
it does not start a second compiler or select newer output to replace it.

Re-run the same build-plan or combined finalization command. Recovery checks
the original plan-bound `inputs.json`, reconstructs the exact command from the
selected job, validates its completion envelope, and rehashes the selected
manifest. Native jobs recheck their frozen configuration. Windows xwin jobs
recheck the frozen toolchain and sibling-plan files and the complete selected
binary inventory, including companions and the selected architecture. A retry
cannot switch an x64 job to ARM64 or adopt an opposite-architecture completion
receipt. The full collector still enforces
source, release purpose, target coverage and every payload's size and hash.

Missing or changed payloads keep the job incomplete. Restore or transfer the
originally selected bytes, then retry; there is no repair, repinning or automatic
recompilation fallback. Modified commands, input selectors, manifests, completion
envelopes or pinned configuration block recovery. Independent jobs can still
finish. Recovery logs and selections live in separate `admission-recovery-*`
directories under the original attempt, without overwriting its compiler logs.

After selection, the original external configuration/toolchain locations need
not remain online: their retained copies are used. Compiler output must remain
available until import finishes; afterward the verified `completed/` checkpoint
is authoritative. This is recovery of a coordinator-acknowledged success, not
permission to adopt output from a compiler whose exit was never observed. A
nonzero driver exit still requires a fresh attempt even when stdout claims
success. Ordinary `import` jobs continue to use their independently selected
manifest pins and existing retry behavior; they never run a compiler.

Run `bash scripts/tests/test_release_builds_recovery.sh`. The coordinator,
collector, hashes and filesystem operations are real; native and Windows xwin
compiler commands are explicit fixtures, not live toolchain acceptance.

Successful checkpoints no longer depend on original compiler-output paths.
Losing the acknowledgement after atomic checkpoint import is reconciled using
the already-retained candidate manifest hash, never by adopting arbitrary files.
An existing completed checkpoint that is missing or corrupt is an error, not
permission to rebuild it and silently select a different output. Completed
bundle identity remains stable on publication retries.

A local advisory lock is held for the whole run and inherited by driver process
trees. Another coordinator cannot start while those owners still hold it, even
when the original coordinator dies. Do not unlink the lock to bypass a live
owner. SIGTERM/SIGINT/HUP cancel only the current invocation's process groups;
no PID read from state is signaled. Owned process-group descendants are stopped
after timeout, cancellation, or normal driver exit. The coordinator retains logs.
This does not guarantee cancellation of a remote host after a network partition.

### Bound artifact admission and collection

The coordinator owns import, retained-checkpoint verification and final bundle
collection subprocess groups as well as compiler groups. SIGTERM/SIGINT/HUP to
the public coordinator interrupts a blocked copy or hash helper, stops its
descendants, and returns exit `5`. Its lock stays inherited until the owned
helpers stop. A helper that exits successfully cannot leave group descendants
behind holding files or the lock. No process ID from saved build state is used.

`--admission-timeout SECONDS` bounds each import, checkpoint verification and
complete bundle-collection subprocess. It defaults to 900 seconds and accepts
integers from 1 through 86400. This is separate from each compiler job's timeout:
large artifact sets can use a larger admission budget without changing the
frozen build plan or recompiling completed jobs. Planning reports the selected
`admission_timeout` and does not start helpers. The combined finalizer uses the
default admission budget; a custom budget can be selected with the standalone
coordinator before passing its generated build set to finalization.

```bash
bash src/release_builds.sh --plan /srv/release-plan.json \
  --output-dir /srv/release-run --jobs 2 --admission-timeout 1800
```

A per-job import deadline records exit `5` on its existing attempt and leaves
the overall build incomplete (exit `1`), allowing independent jobs to finish.
A deadline during retained-checkpoint verification or aggregate collection
returns exit `5` without claiming publication readiness. Compiler candidates,
completed checkpoints and earlier logs remain available for the same-command
retry. The complete release is still admitted by the existing collector; time
limits never waive payload, source, target or manifest checks.

Termination includes up to five seconds for helper cleanup before killing its
remaining process group. These are local process deadlines, not a guarantee
against uninterruptible kernel I/O, escaped process sessions, or a remote host
that continues after losing its connection. Run
`bash scripts/tests/test_release_builds_admission.sh` for blocked import,
checkpoint verification, collection, deadline, lock exclusion, retry and
unrelated-process controls. The only substituted commands are explicit blocking
copy/hash fixtures; the coordinator and complete collector/admission modules
are real.

The completed `build-set.json` feeds the existing finalizer without constructing
manifest pins by hand:

```bash
bash src/release_finalize.sh --build-set /srv/release-run/build-set.json \
  --bundle-dir /srv/release-run/bundle --create-draft
```

Signing, draft creation, promotion, SBOM generation and downstream delivery
remain the finalizer's explicit policies. A build-plan success does not publish
a release. See [RELEASE_BUNDLES.md](RELEASE_BUNDLES.md) and
[RELEASE_FINALIZATION.md](RELEASE_FINALIZATION.md).

The coordinator verifies producer evidence and local bytes; it is not a build
sandbox, platform authenticator, or signed provenance service. State and build
hosts remain trusted. The native builder's own source and release gates remain
responsible for how its claimed source was compiled. Atomic local checkpoints
are not a distributed exactly-once transaction or a remote durable-storage claim.

Run `bash scripts/tests/test_release_builds.sh` for subprocess, retry, timeout,
cancellation, configuration-pin and collector admission tests. The tests run real
processes and filesystem/hash operations, with explicit stand-ins at native and
xwin compiler-driver boundaries; they do not claim live host or Rust execution.

## Build and finalize in one invocation

The existing finalizer can execute the input plan before collecting and publishing
the selected outputs. Supply `--build-plan` as the first option:

```bash
dsr release finalize --build-plan /srv/release-plan.json \
  --build-dir /srv/release-run --build-jobs 2 \
  --create-draft --require-signatures \
  --public-key /srv/keys/release.pub --secret-key /srv/keys/release.key
```

This command does not imply `--promote`. Its publication stage uses the unchanged
finalizer engine, including its source, signature, SBOM, remote verification and
recovery checks. Add `--promote` only when publishing the verified draft is intended.
The sourced API is `release_finalize_build_plan` with the same arguments.

To split signing from publication, use `--prepare-signatures-only --integrity-dir DIR`
with your signing key and public key. This returns the verified local proofs. On the
publishing machine, use `--prepared-signatures` with the same files and public key.
Both modes accept `--require-provenance --provenance-builder ID`.
See [prepared signed bundles](SIGNED_FINALIZATION.md) for the complete handoff.

When producers export separate plans, pass the first to `--build-plan` and
each additional plan to `--add-plan`. For example:

```bash
dsr release finalize --build-plan /srv/linux/plan.json \
  --add-plan /srv/windows/plan.json --build-dir /srv/release-run \
  --create-draft --require-signatures --public-key /srv/keys/release.pub \
  --secret-key /srv/keys/release.key
```

The coordinator checks the combined target and asset selections during
preflight. Packaging and execution use that frozen plan. Passing the same
plans in a different order reuses the same verified job checkpoints.

Build-plan mode is mutually exclusive with `--build-set` and `--bundle-dir`.
It owns repository, tag, source SHA, tool, manifest and payload-upload selection;
do not supply `--repo`, `--tag`, `--sha`, `--tool`, `--build-manifest`, or
`--upload-payloads` yourself. `--build-jobs` is the controller's job-concurrency
bound; native per-job target concurrency still comes from the input plan.

Before starting builders, the entry point validates option structure, signature
mode conflicts, local policy-file selections and output-directory constraints.
This is not cryptographic key validation or remote policy admission: the real
engine performs those checks after successful builds and before its release
mutations. A bad signing key can therefore fail finalization after compilation,
while leaving the completed build checkpoints available. Policy files are selected
again by the engine when publication begins; they are not attested build inputs.

Failed builds return one finalization envelope with `stage: build`,
`status: builds_incomplete`, exit `1`, and the controller's result. No finalizer
engine invocation occurs until every job passes manifest/payload admission.
Repeating the same command retries failed jobs, revalidates completed ones, and
then enters finalization. The generated build set is rechecked against the frozen
input plan's identity, job IDs, targets and manifest hashes before handoff.

Successful execution retains `builds` and `bundle` receipts alongside the engine's
finalization result. A publication failure preserves its exit code and diagnostic;
the same command retries without recompiling already-admitted jobs. CLI signal
handling forwards cancellation through the finalizer worker to the build
coordinator and its owned compiler process groups, returning exit `5` rather than
a completion claim. Attempt logs and recoverable checkpoints are retained.

Metadata defaults to `build-dir/bundle/metadata`, and finalization state to
`build-dir/bundle/finalization`. Explicit output/state/integrity paths under the
build directory must remain in its bundle namespace, outside `bundle/release`
and `bundle/inputs`. They cannot overlap build attempts or completed checkpoints.

Combined `--dry-run` validates the input plan and policy-option structure without
executing builders, creating build state, or invoking the publication engine.
It reports `policy_verified: false`. The existing artifacts-first and build-set
entry points continue to use their original result shapes.

Run `bash scripts/tests/test_release_builds_finalize.sh` for combined execution,
failed-target gating, publication retries, exact policy forwarding and cancellation
tests. Native compilation and the network finalizer are explicit boundary
stand-ins; the coordinator, bundle collector and local manifest/payload validation
run normally. No live GitHub publication or native-host execution is claimed.
