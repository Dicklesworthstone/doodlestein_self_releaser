# Verified release finalization

`src/release_finalize.sh` connects the existing local SBOM inventory, GitHub
metadata publisher, remote verifier, draft publication and persistent downstream
handoff into one recoverable operation. With `--upload-payloads`, it first uploads
the exact binary/archive set from a successful build manifest. Without that flag,
release payloads must already be uploaded. The tag must already exist. Releases
must also exist unless `--create-draft` explicitly selects recoverable draft
creation; this command does not build binaries or intentionally create/move tags.
`--require-signatures` additionally prepares and authenticates signed payloads
and checksums, with a frozen operator-selected key, before allowing promotion.

```bash
bash src/release_finalize.sh /path/to/artifacts \
  --repo owner/tool --tag v1.2.3 --sha FULL_40_CHARACTER_COMMIT \
  --output-dir /path/to/sbom-metadata --promote
```

The SHA is an independently selected expected source commit. The command checks
the remote tag against it before scanning or uploading metadata. It does not infer
the commit from the working directory. This explicit pin is an operator assertion;
SBOM metadata is not an authenticated build attestation.

With `--build-manifest FILE`, pass `--build-manifest-sha256 HEX` to require
the exact bytes reviewed for upload or signing. Build-plan and build-set
finalization supply the verified aggregate digest automatically, or the packaged
manifest digest when a packaging recipe is selected. A digest mismatch returns
exit 2 before draft creation, signing or upload.

Without `--promote`, the command generates or reuses a complete local inventory,
publishes its SBOM documents and aggregate, verifies all selected remote payloads
and SBOMs, and retains the release's draft/public mode. A draft result is labeled
`ready`, not `published`. `--promote` explicitly authorizes publishing a verified
draft. Promotion changes only `draft` and sets `make_latest` to `false`; title,
notes, tag, target, prerelease mode and latest-release selection are not changed.

For a stable release intended for installers and updaters that follow GitHub's
`releases/latest` endpoint, pass `--promote --make-latest`. Build plans, build
sets and publishing from a prepared signing receipt accept this policy. The
publisher designates latest when it promotes the verified draft, then checks
the public latest release's ID and tag before reporting success or sending
downstream events. Prereleases are ineligible. Use the same flags when retrying
a promotion. If a newer release has since taken over, the retry reports the
mismatch and preserves the newer selection. A draft can first be finalized
for review and the latest choice supplied when approving its promotion.

`--format spdx|cyclonedx` selects the inventory format. `--output-dir` defaults to
the artifact directory. The generator's verified retry path reuses finished SBOMs
without requiring another Syft scan. `--dry-run` (or `DRY_RUN=true`) validates
arguments and prints a plan without authentication, API calls, scans or persistent
state creation. A plan is not a verification result.

## Deliver a finalized matrix release to Homebrew and Scoop

Add `--update-formulas` to `--build-plan`, `--build-set`, or a separate
publisher's `--prepared-receipt` invocation to deliver in the same command. DSR reads the configured managers, tap, bucket and package name
before it begins building. A dry run shows that selection. An existing published
release can be delivered directly. A draft needs promotion before delivery.

```bash
dsr --json release finalize --build-set build-set.json --bundle-dir "$BUNDLE" \
  --promote --update-formulas
```

The result includes each manager's delivery outcome under `formulas`. If delivery
fails after publication, `publication_status` records the original outcome and
`formulas.recovery_command` retries against the retained publication receipt.
It uses the same asset and destination selection without repeating the builds.
For a prepared publisher, the authenticated manifest selects the tool. Its
publication receipt is retained alongside the finalization session's `state.json`
under `--state-dir` or the default DSR state directory.

For delivery on a separate host, save the JSON result of a successful, published matrix finalization and retain
its SHA-256 on the publishing host. Pass that digest separately to the package
delivery host. The result selects the tool, tag, source commit, release ID and
original payload asset IDs. DSR fetches the verified aggregate SBOM by its asset
ID and checks its digest before using its payload checksums.

```bash
dsr --json --dry-run release formulas --finalized-result published.json \
  --receipt-sha256 "$PUBLISHED_RESULT_SHA256"

dsr --json release formulas --finalized-result published.json \
  --receipt-sha256 "$PUBLISHED_RESULT_SHA256" --push
```

Both the public JSON envelope and the raw finalization result are supported.
Python 3 is required to read the pinned file. Existing recipe selection,
package aliases, casks and manager-specific options also apply. Both managers
finish preflight before the first commit. Repeat the same pinned command to
resume a partial push.

## Complete a manually reviewed strict release

The separate public command `dsr release finalize <tool> <version>` consumes the
original private creation response from a strict draft. It can now perform the
same optional package delivery and updater checks as `dsr release`, `fallback`
and `watch` after the release is published and verified.

Use the exact creation-response path and original private directory reported
by the draft result:

```bash
TMPDIR=/absolute/private/custody \
  dsr --json release finalize app 1.2.3 \
  --create-response /absolute/private/custody/dsr-api-response.ABCDEF12 \
  --no-dispatch --update-formulas --verify-upgrade
```

Add `--artifacts /absolute/artifacts` when the draft used a custom artifact
directory. Choose exactly one of `--dispatch` and `--no-dispatch`; the choice
controls repository-dispatch events independently of the package and updater
flags.

| Option | Work after verified publication |
| --- | --- |
| `--update-formulas` | Update the configured Homebrew/Scoop recipes and push their selected repositories. |
| `--verify-upgrade` | Run the local tool's configured update-check command against the exact released version. |
| `--verify-upgrade-host <list>` | Check the comma-separated configured hosts. Implies verification. |
| `--verify-upgrade-platform <list>` | Select matching platforms, optionally restricting explicitly selected hosts. Implies verification. |
| `--verify-upgrade-all-hosts` | Check all enabled configured hosts. Conflicts with an explicit host list. |

Package destinations and updater recipes are resolved and validated before
publication. The default local check observes the local platform and needs
neither a host inventory nor SSH. Explicit host selections use the existing
self-contained Unix or Windows workers. The selected commands and host routing
remain frozen even if configuration changes while publication or package
delivery runs.

The original signed source plan, exact release ID, complete remote assets and
creation custody still control publication. Optional work begins only after
the durable signed finalization receipt has been written and this invocation's
build leases have been released. An inherited coordinator lease stays with its
owner. Package delivery receives the verified source commit and release ID;
updater output records that publication identity alongside its observed version
and platform. It does not attest the source provenance of an already-installed
updater executable.

The JSON result keeps `details.formulas` and
`details.upgrade_verification` separate from successful publication.
A package push failure or a wrong updater version is advisory after the release
is public. Package failures include the existing bound
`dsr release formulas ...` recovery command. An interrupted dispatch prevents
both later hooks; interrupted formula delivery prevents updater execution.
No package delivery or updater process runs when verification fails, the final
receipt cannot be retained, or `--dry-run` is selected. A verified dry-run
includes the selected package and updater plans.

Repeat finalization with the same original creation response to reverify an
already-public release and retry requested downstream work. It does not create
another release, reupload its assets or republish the public ID. Already-current
package recipes require no new push. Updater verification runs again when
requested. A signal to the public finalizer drains its owned downstream
processes and returns exit 5; if publication had already completed, the release
and its durable signed receipt remain available for an explicit retry.

The existing prepared-bundle and build-matrix entry points in
`src/release_finalize.sh` retain their own options. These flags extend the
manual strict-draft command described above.

Focused regression scenarios use genuine Git and Minisign, a local bare Scoop
repository, actual updater processes and explicit HTTP boundaries. They do not
publish a real GitHub release or a real package repository:

```bash
DSR_TEST_STRICT_FINALIZE_POST_ONLY=1 \
DSR_TEST_STRICT_FINALIZE_POST_CASE=delivery \
  timeout 120 bash scripts/tests/test_release_strict_draft_recovery.sh
```

The remaining independently bounded scenarios are `recovery`, `interrupted`,
`guards`, `hosts`, `dispatch_stop` and `cancelled`.

## Create the draft in the verified pipeline

The verified path can start with a successful local build and an existing tag,
without manually creating a GitHub release first:

```bash
bash src/release_finalize.sh /path/to/artifacts \
  --repo owner/tool --tag v1.2.3 --sha FULL_40_CHARACTER_COMMIT \
  --create-draft --upload-payloads --build-manifest /path/to/build-manifest.json \
  --release-name 'Tool v1.2.3' --release-notes-file /path/to/release-notes.md \
  --require-signatures --public-key /path/to/trusted-minisign.pub \
  --secret-key /path/to/minisign.key --integrity-dir /path/to/integrity \
  --output-dir /path/to/sbom-metadata --promote
```

`--create-draft` requires the manifest-bound upload stage. It does not imply
`--promote`, signing, or downstream delivery: those policies remain explicit.
Omitting `--promote` leaves the verified release as a draft. Adding downstream
destinations while creating a draft requires `--promote`. Both signing modes,
including `--prepared-signatures`, compose with this option.

Drafts use the selected full commit, `draft: true`, and `make_latest: "false"`.
`--release-name` defaults to the tag; notes default to an empty body.
`--release-notes-file` selects a text file of at most 64 KiB, with trailing newlines
preserved. The finalizer snapshots the planned note text so a later file change
cannot silently change the creation request. `--prerelease` explicitly selects
prerelease mode; otherwise it is false. These metadata options are rejected
without `--create-draft`, rather than ignored. Generated release notes are not
requested because the recovery plan must describe an exact request.

The tag must resolve to the selected SHA. Repository identity and complete,
uncached release listings are checked before creation. A matching existing draft
can be reused without editing it. A published release not already bound by the
preparation state is not adopted. Duplicate tags/releases, malformed pagination,
changed notes/title/prerelease mode, or a moved tag fail closed. Read failures are
not interpreted as evidence that a release is missing.

The finalizer's lock covers draft creation as well as subsequent stages. The
preparation engine records the exact request and sending intent before issuing
one POST, then independently re-reads the release. A lost acknowledgement can
therefore be recovered without another POST. If the outcome remains uncertain,
normal retries do not recreate the draft. Inspect GitHub before adding
`--retry-creation`; this is distinct from `--retry-uncertain`, which authorizes
uncertain downstream event delivery. Neither flag authorizes the other kind of
retry. A previously observed release that disappears is a conflict, not permission
to replace it. Retained finalization state also forces existing-only reconciliation,
even if its nested preparation state has been lost.

Preparation state lives in `preparation/` under the private finalization session.
Once finalization state is bound, its creation plan cannot be changed, added or
omitted on retry. The created release identity is passed into the existing payload,
signature, SBOM and promotion gates, and rechecked before payload publication.
Successful results include a `preparation` receipt with the request, release
identity, creation-attempt count and state path. This records the preparation
stage; the separate final `verification` receipt describes the release after any
promotion. Earlier failures retain preparation state for the same-command retry.

Local payload validation and prepared-only signature authentication occur before
creation. Actual signing in `--require-signatures` mode occurs afterward but before
binary upload: a signing failure may leave an empty draft, never an unsigned
published release. Later failures do not delete the draft or completed assets.

This is not a distributed exactly-once transaction. Cooperating processes sharing
the state directory are serialized; unrelated machines and other GitHub writers
can race. Independent reads detect observed conflicts but cannot make a read and
POST atomic. The GitHub release API can create a missing tag from `target_commitish`;
if another writer deletes the already-verified tag during that window, GitHub may
recreate it at the explicitly selected SHA. No Git-ref creation or mutation API is
called by this module. State must remain trusted, private local storage; atomic
replacement is not a power-loss durability guarantee.

The preparation stage is independently usable without artifacts or scans:

```bash
bash src/release_prepare.sh \
  --repo owner/tool --tag v1.2.3 --sha FULL_40_CHARACTER_COMMIT \
  --name 'Tool v1.2.3' --notes-file /path/to/release-notes.md
```

Its sourced API is `release_prepare`. Standalone `--state-dir` defaults to
`${DSR_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/dsr}/release-prepare`.
Standalone `--retry-uncertain` corresponds to integrated `--retry-creation`.
`--existing-only` forbids a creation POST even when no preparation state exists.
`--dry-run` validates local arguments and notes without authentication, remote
reads or persistent state. A prepared receipt is not verification of release
assets, signatures or build provenance. Live preparation requires Bash 4+, Git,
jq, SHA256 tooling, `flock`, `gh` and credentials with repository write access.

## Optional manifest-bound payload uploads

The complete upload-to-publication flow uses the existing finalization entry point:

```bash
bash src/release_finalize.sh /path/to/artifacts \
  --repo owner/tool --tag v1.2.3 --sha FULL_40_CHARACTER_COMMIT \
  --upload-payloads --build-manifest /path/to/build-manifest.json \
  --output-dir /path/to/sbom-metadata --promote \
  --tool tool --dispatch-repos owner/checksums,owner/formulas,owner/canaries
```

`--upload-payloads` requires `--build-manifest`. A build manifest can also be
supplied with `--require-signatures` when payloads already exist. The manifest
must satisfy the existing complete successful DSR build profile: schema `1.0.0`,
`status: success`, expected source commit and version, unique named artifacts with
SHA256 and positive sizes, and consistent successful target coverage. Recorded
host results, when present, must agree with that coverage. The manifest's tool
must also match `--tool` when dispatch is requested. Arbitrary embedded artifact
paths are ignored: files are selected only by validated flat names under the
explicit artifact directory.

The local top-level payload namespace must match the manifest exactly. Versioned
and installer-compatible hardlink names remain distinct assets. Every explicit
build-manifest payload is selected, including declared data and license files
such as `runtime.json`, `NOTICE` and `LICENSE`. Unselected metadata remains
private; unexpected binaries still fail the exact inventory check. The private
build manifest, local upload state and generated integrity sidecars are not
automatically selected as payloads.
Use the explicit `--require-signatures` policy below to prepare, publish and
verify the signed checksum/payload bundle in the same finalization invocation.
The payload-upload option alone is not a substitute for that policy.

### Preserve declared data through complete finalization

When the frozen build or authenticated prepared-signature inventory contains
files excluded by ordinary SBOM discovery, finalization creates one private
selection containing the **complete** payload name/SHA-256 set. That same
selection is passed to SBOM generation, publication, verification before
promotion, and final local verification. Platform-owned JSON and shared notices
therefore receive the same complete inventory coverage as executable payloads.
The original build/signature and remote byte checks continue to bind the set.

These SBOM inventories use `selection_policy: explicit-artifacts-v1`. Binary-only
releases retain their existing discovery policy and exact-set checks, allowing
completed ordinary inventories to be reused. A retry preserves the chosen
payloads and completed proof bytes; it cannot omit a previously selected data
file or silently regenerate conflicting metadata. Prepared-signature mode derives
the selection from the authenticated integrity bundle, including when no private
build manifest is supplied.

With `--require-provenance`, all selected files remain signed subjects. Shared
`target: additional` assets count toward artifact coverage but never become a
physical platform in the remote verification policy. SBOM verification records
byte identity; the separate Minisign/SLSA checks establish signer and builder
authentication.

Before the first upload, every selected file is hashed and copied into a private
snapshot. Temporary free space must accommodate the complete selected payload
set, including separate copies of aliases. All occupied remote payload names are
then checked before any write. A mismatching digest, size, incomplete `starter`
asset, extra payload, or orphan signature is a conflict, never clobber permission.
A present GitHub SHA256 digest must match; only a missing/null digest permits the
immutable-asset-ID download fallback. A claimed successful upload must subsequently
appear with the returned ID and matching bytes in a fresh remote inventory.

Missing payloads may be uploaded only to a draft. A complete matching public
release can be verified on a read-only retry, but an incomplete public release is
not modified. Uploads do not publish the draft: `--promote` remains a separate
explicit choice. The ordinary no-promotion result is `ready`.

The finalizer passes a private copy of the selected build manifest to the uploader
and checks its hash against the original plan. A different valid manifest appearing
after planning cannot silently select a new build for upload.

The frozen upload plan records the exact manifest hash, source/version, full
artifact set, repository/release identities, and confirmed payload IDs. Completed
uploads survive later failures. The same invocation resumes only missing work;
a lost acknowledgement is reconciled by observing retained remote bytes rather
than blindly repeating the upload. A retry cannot omit an unfinished target,
change the manifest, or silently accept replacement IDs for previously verified
payloads. No release assets are deleted or replaced.

Integrated payload state lives inside the finalization's private session under
`payloads/`. The original upload selection is also frozen in finalization state
and cannot be changed or omitted on retry. Local build hashes and uploaded asset
IDs remain bound through SBOM verification, promotion, and every guarded dispatch
attempt. An SBOM inventory describing different payload bytes blocks promotion.
Changing source files after promotion returns failure without rolling back the
already-public release. Results that reach finalization include a `payloads`
receipt alongside the release verification and dispatch outcomes. Earlier failures
retain completed upload state for the next identical invocation.

The payload stage is independently usable without scanning or promotion:

```bash
bash src/release_payloads.sh /path/to/artifacts \
  --build-manifest /path/to/build-manifest.json \
  --repo owner/tool --tag v1.2.3 --sha FULL_40_CHARACTER_COMMIT
```

Its sourced API is `release_upload_payloads`. Standalone state defaults to
`${DSR_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/dsr}/release-payloads`, with
`--state-dir` available to select another root. Success prints one verified JSON
receipt; failures preserve nonzero process status and do not print a verified
receipt. `--dry-run` validates the local manifest and file set without credentials,
remote operations, scans or persistent state. It does not validate remote state.

The build manifest is trusted producer input, not cryptographic proof of build
execution. Upload state is trusted local recovery information. Local and remote
checks narrow observed change windows; they cannot form a transaction across the
filesystem, GitHub, and downstream receivers. Existing signature/provenance trust
boundaries below still apply.

## Required payload and checksum signatures

```bash
bash src/release_finalize.sh /path/to/artifacts \
  --repo owner/tool --tag v1.2.3 --sha FULL_40_CHARACTER_COMMIT \
  --upload-payloads --build-manifest /path/to/build-manifest.json \
  --require-signatures --public-key /path/to/trusted-minisign.pub \
  --secret-key /path/to/minisign.key --integrity-dir /path/to/integrity \
  --output-dir /path/to/sbom-metadata --promote
```

This policy signs every payload, canonical `checksums.sha256`, and a sanitized
`release-integrity.json` binding repository/tag/commit and the complete named
signature set. All signatures are staged and verified before any binary upload.
After payloads exist, missing integrity assets are uploaded to the draft, and an
independent verifier downloads and authenticates every payload and signature.
The master manifest signature is published last. Complete local bundles can be
reused without the private key; partial remote publication resumes missing work.

The selected public-key token, build selection and proof hashes are frozen in
finalization state. A retry cannot remove the requirement, switch keys, change
the signed set or reinterpret damaged signed state as unsigned. The same payload
set must appear in the SBOM inventory. Signature assets and local proof hashes
remain pinned through promotion and guarded dispatch; the complete remote signed
set is independently verified again after any promotion. Downstream evidence
includes the selected key and signed manifest reference, but receivers must use
their own trusted-key policy rather than trusting a delivered key automatically.

`--secret-key` is optional and otherwise uses the signing module configuration.
`--integrity-dir` defaults to the SBOM output directory. A public-key file and
build manifest are mandatory when signatures are required, including when the
binary-upload stage is omitted. Select this policy before evidence finalization;
it cannot be bolted onto an already-bound unsigned finalization by changing the
saved inventory. Missing proofs are never added to a published release.

Successful results include a separate `integrity` receipt. This authenticates
payload bytes, checksums and the selected release identity, not build execution
or the contents of the unsigned SBOM documents. A late failure leaves existing
uploads or an already-public release intact and returns nonzero without unsigned
fallback. See [RELEASE_INTEGRITY.md](RELEASE_INTEGRITY.md) for standalone commands,
retry rules, resource requirements and the precise trust boundary.

## Verified downstream handoff

Add an explicit tool identity and destination list to deliver the release event
only after the same release has been verified as public:

```bash
bash src/release_finalize.sh /path/to/artifacts \
  --repo owner/tool --tag v1.2.3 --sha FULL_40_CHARACTER_COMMIT \
  --output-dir /path/to/sbom-metadata --promote \
  --tool tool --dispatch-repos owner/checksums,owner/formulas,owner/canaries
```

This uses the existing persistent dispatch outbox, not a second delivery system.
Each `dsr-release` event carries `tool`, `version`, `sha`, `run_id`, `source_repo`
and the destination-specific `delivery_id`, plus a `release_evidence` object with
the verified repository/release IDs, format, manifest name/asset ID/SHA256,
artifact count and complete asset-inventory fingerprint. The entire request is
frozen in the outbox. Receivers must apply their own source policy, independently
verify evidence when required, and deduplicate `delivery_id` before effects; the
payload is not itself a signature.

The finalizer checks the public release identity, tag, manifest pin, complete
asset-inventory fingerprint and finalization-state hash before each destination,
again after recording sending intent, and before every HTTP retry. A change after
the first acknowledgement stops later destinations without discarding that
acknowledgement. A final check after delivery prevents a late change from being
reported as overall completion. These observations narrow race windows; they
cannot make remote reads and a subsequent POST an atomic transaction.

A gate failure before a POST is recorded as `blocked` (or remains `pending` when
it precedes sending intent), rather than claiming that a known-unsent request was
accepted or uncertain. Restoring the selected release permits a normal retry.
If a POST actually loses its acknowledgement, the outbox retains `uncertain` and
ordinary retries do not replay it. `--retry-uncertain` explicitly authorizes that
replay with the identical request and delivery ID; duplicate receiver effects
remain possible. Existing rate-limit deadlines and acknowledgement recovery
continue to apply.

The result is `complete` only when release verification and all dispatch
acknowledgements succeed. Downstream rejection or uncertainty returns nonzero
`incomplete` JSON containing both the already-published release receipt and the
per-target dispatch outcomes. Rerun the same command to resume incomplete work;
accepted targets are not resent and the release is not promoted again. Completion
means GitHub accepted the events, not that downstream workflows ran successfully.
The release is never rolled back because a downstream delivery fails.

Use `--dispatch-event NAME` to match the event type your downstream workflows
listen for, for example `--dispatch-repos owner/formulas --dispatch-event formula_update`.
The default is `dsr-release`. The selected event and verified release evidence
are part of each request's delivery ID. Retry with the original event to
resume the same outbox and retain each receiver's acknowledgement.

`--dispatch-run-id` defaults to `<tool>-<tag>`. `--dispatch-state-dir` overrides
the outbox root; otherwise the existing `DISPATCH_STATE_DIR`/DSR state defaults
apply. Once selected, the normalized destination set, tool, invocation ID and
outbox root cannot be changed or omitted from that finalization. A previously
ready/published finalization without a handoff may acquire one once. A preexisting
outbox with the same invocation but different request/evidence is a conflict,
detected before promotion, not permission to repeat earlier work. A deliberately
new invocation ID can cause new effects and must be selected intentionally.

The finalizer always rechecks remote release evidence, even when every dispatch
was previously acknowledged, so it still requires GitHub access on a completed
retry. The standalone outbox's credential-free status/retry behavior is unchanged.
The integrated command rejects dispatch from an unpromoted draft, malformed
destinations, missing `--tool`, and dispatch options without `--dispatch-repos`.
Dry-run validates the selected destinations without creating an outbox or sending.

## Gates and recovery

The finalizer freezes repository/release IDs, tag commit, prerelease mode and
target, local inventory digest, remote manifest asset ID, and the complete remote
asset-inventory fingerprint. All identity fields must remain unchanged apart from
the explicitly authorized draft-to-public transition. A late asset replacement,
moved tag, malformed success receipt, changed source, or conflicting saved plan
prevents promotion or completion.

Each invocation checks actual local and remote evidence again. Saved state alone
can never establish success. Promotion intent is stored before the PATCH. A lost
acknowledgement is reconciled by re-reading and independently verifying the same
release; it is not blindly retried. If publication occurred but saving the local
completion failed, rerunning the same command recognizes the verified public
release and does not send another PATCH. A still-draft release after an unsuccessful
promotion remains a failure and can be retried after diagnosis.

State is private under `${DSR_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/dsr}/release-finalize`.
`--state-dir` overrides that root. A kernel-released `flock` serializes cooperating
finalizers for the same repository and tag. State replacement is atomic on the
local filesystem; it is not a transaction with GitHub or a power-loss durability
guarantee. Corrupt, linked or conflicting state is rejected, not silently repaired.
Local storage, scanner, GitHub adapters and their credentials remain trusted.

Both success and failure print one JSON result and preserve the process status.
Successful results include the independent verification receipt, state path and
whether promotion was attempted. A reconciled transport failure is recorded even
when re-reading proves the release was successfully published. Errors do not copy
raw promotion API responses or credentials into diagnostics.

### Large selected release inventories

Payload plans, retained asset identities, SBOM input sets, signature inventories
and finalization receipts are passed to JSON tools through streams or private
file descriptors. Their complete contents stay bound to the selected release
when they exceed the operating system's per-argument limit. Each streamed plan,
inventory or receipt must contain exactly one JSON document; trailing documents
are refused.

This covers the manifest-bound payload preview and upload checkpoint, initial
and resumed SBOM plans, signed-integrity preparation and verification, and the
finalizer's saved evidence, downstream evidence projection and final result.
Names, hashes, sizes and acknowledged asset IDs are preserved without truncating
the selected set. Existing source, signature, identity and conflict checks remain
in force. Profiles with explicit artifact-count or filename limits retain those
limits.

Run the selected-set regressions independently under the standard suite deadline:

```bash
timeout 120 bash scripts/tests/test_release_payloads.sh --large-selection-only
timeout 120 bash scripts/tests/test_sbom_batch.sh --selected-payload-scale-only
timeout 120 bash scripts/tests/test_release_finalize.sh --large-selection-only
```

The payload fixture uses 423 real selected files and oversized retained asset
rows. The SBOM fixture independently hashes 502 real files, deliberately fails
its first scanner after plan creation, retries the same plan, and checks that
changing the final payload prevents another scan. The finalizer fixture covers
the public large-plan preview and production integrity/checkpoint consumers;
its remote asset records are explicit fixtures. These focused checks do not
perform a full large release upload or authenticate hundreds of signatures.
The existing integration suites continue to cover publication, signing,
promotion and recovery with their declared transport and scanner fixtures.

### Cancellation and process lifetime

The library entry point and its build-set/build-plan commands handle interrupt,
termination and hangup by stopping new work, draining their owned local process
groups, and returning one interruption result with exit code `5`. The release
session lock remains held while publication descendants are stopped. Cleanup
allows a bounded grace period, then kills remaining owned descendants, including
commands that ignore termination. An abruptly lost caller also closes the work's
lifetime channel and triggers cleanup; a caller that has already exited cannot
emit a result.

Cancellation cannot recall an upload or promotion already accepted by GitHub.
Rerun the same pinned command to reconcile retained state against fresh remote
evidence. The finalizer does not report a completed release merely because an
interrupted transport had started a request.

Sourced callers retain their signal traps, job-control setting and input stream.
Interactive signing retains access to the controlling terminal, including
encrypted Minisign key prompts. Terminal ownership returns to the caller after
normal completion or cancellation; an invocation already running in the
background does not take the terminal from another foreground job.
Ctrl-Z during a supervised foreground phase requests cancellation with exit
code `5`.

## Scope and requirements

This is an explicit finalization entry point, not an implicit change to `dsr release`.
It composes the existing library APIs; manifest-bound payload uploading is opt-in.
A complete local inventory requires Syft only when scans are missing. Runtime
requirements include Bash 4+, jq, SHA256 tooling, `flock`, and the existing GitHub
transport dependencies. Publishing a draft requires the GitHub CLI (`gh`).
When a controlling terminal is attached, Python 3 is also required to preserve
terminal ownership during supervised work; it is checked before publication.

Without `--require-signatures`, evidence establishes equality with the selected
inventory, not cryptographic authenticity. With it, the signed payload/checksum
bundle is authenticated against the independently selected Minisign key. Neither
mode establishes scanner completeness, freedom from vulnerabilities, or build
provenance; SBOM documents are not signed by this bundle. A published
release can remain published even when a later check fails; the finalizer never
deletes assets, rolls back the release, or conceals a partial external outcome.

```bash
bash scripts/tests/test_release_finalize.sh
bash scripts/tests/test_release_payloads.sh
bash scripts/tests/test_release_payload_pipeline.sh
bash scripts/tests/test_release_integrity.sh
bash scripts/tests/test_release_integrity_finalize.sh
bash scripts/tests/test_release_prepare.sh
bash scripts/tests/test_release_prepare_finalize.sh
```

This regression suite uses the production finalizer and dispatch outbox with real
JSON, hashing, files, atomic state operations, locks and concurrent processes.
It covers partial recovery, uncertain acknowledgements, evidence changes between
destinations and rate-limit retries, and changes after persisted sending intent.
SBOM library calls and GitHub transport are
explicit file-backed fixtures. It does not exercise a live registry, real Syft,
GitHub authentication or native macOS/Windows operation.

The additional payload suites exercise real build-manifest validation, hashing,
private snapshots, state publication and competing publishers. The integrated
suite runs the production uploader and finalizer, including the build-binding
guard used by dispatch. GitHub transport, SBOM creation/publication and downstream
delivery are explicit fixtures; the existing finalizer suite separately exercises
the production dispatch outbox. These tests do not assert live GitHub behavior or
cryptographic verification.

The integrity suites exercise real Ed25519/Blake2b verification through an
explicit Python reference Minisign adapter, with optional native interoperability
when Minisign is installed. The signed finalization suite runs the production
finalizer and integrity module; SBOM generation, payload-upload orchestration,
dispatch and GitHub transport are explicit subsystem fixtures. It verifies
policy preservation, stage-change rejection, partial recovery and competing
finalizers without accessing production keys or live releases.

The preparation suites execute the production preparation and finalization state
machines with real JSON, hashing, locks, files and competing processes. They cover
lost creation acknowledgements, uncertainty, source/metadata drift, failed later
stages, existing-release compatibility and recovery after promotion. GitHub reads,
tag resolution, authentication and transport timeouts are fixtures. In the new
integrated suite, payload, SBOM and dispatch boundaries are also fixtures over
local/simulated-remote files. Signature fixtures deliberately fail to check stage
ordering; these tests do not claim successful cryptographic verification.
