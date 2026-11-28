# Release SBOM generation and verification

DSR supports single-path Syft scans and resumable, source-bound inventories for a
complete selected release artifact set. SPDX and CycloneDX are supported. The
module requires Bash 4+, jq and either sha256sum or shasum. Syft is required only
when an artifact actually needs scanning; verified retries and verification do
not need it.

## Commands

The public `dsr sbom` commands use the same single-document, complete-inventory
and remote-publication engines as the sourceable modules:

```bash
dsr sbom generate dist/v1.2.3/tool.tar.gz --format spdx
dsr sbom verify dist/v1.2.3/tool.tar.gz.sbom.spdx.json --format spdx

dsr sbom generate-artifacts dist/v1.2.3 --format spdx
dsr sbom verify-artifacts dist/v1.2.3 --format spdx

dsr sbom generate-artifacts dist/v1.2.3 \
  --format cyclonedx --output-dir release-metadata/v1.2.3
dsr sbom verify-artifacts dist/v1.2.3 \
  --format cyclonedx --output-dir release-metadata/v1.2.3

dsr --json sbom generate-artifacts dist/v1.2.3 --selection inputs.json

# Attach the verified inventory to an existing release with matching payloads.
dsr sbom publish-artifacts dist/v1.2.3 \
  --repo OWNER/REPO --tag v1.2.3 --dry-run
dsr sbom publish-artifacts dist/v1.2.3 \
  --repo OWNER/REPO --tag v1.2.3
```

`verify --format FORMAT` enforces the requested document format; omission permits
automatic format detection. Each command rejects unknown, duplicate and incomplete
options, including unsupported signature options. Checking a standards document
does not check its referenced artifact bytes or authenticate its producer.

In plain mode, generation prints one document or complete manifest path;
`verify-artifacts` prints the verified manifest path, and single-document `verify`
keeps stdout empty. The remote commands print their authoritative JSON receipt.
Global `--json` wraps every operation, including failure, in one DSR envelope.
`details.verification_scope` distinguishes `document`, `local-artifacts` and
`remote-release`. `details.authenticated` is always false: no SBOM command verifies
signatures or build provenance. Remote receipts remain under `details.receipt`;
publication preview reports `dry_run: true` and `publication_verified: false`.
A verified publication can still target a draft; release visibility is unchanged.

The standalone `bash src/sbom.sh` interface remains available, using `artifacts`
for batch generation and the same `verify-artifacts`, `publish-artifacts` and
`verify-release` names. Its `json` command wraps a single scan without DSR's global
envelope. Public generation commands reject global `--dry-run` before scanning or
writing output; use publication preflight or `dsr release --dry-run --sbom` to plan
publication without generating new documents.

For sourced usage, the corresponding APIs are `sbom_generate`,
`sbom_generate_project`, `sbom_generate_json`, `sbom_generate_artifacts`,
`sbom_verify`, and `sbom_verify_artifacts`. Batch calls print one absolute
**complete manifest path**, only on success. The JSON wrapper emits an error
object on failure and returns the failing process status. Single scans accept
`--output FILE` and `--quiet`. Batch calls accept `--output-dir DIRECTORY`;
`SBOM_OUTPUT_DIR` is the fallback when that option is omitted.

Single and batch generation accept `--scan-timeout SECONDS`, an integer from
1 to 86400. The default is `DSR_SBOM_TIMEOUT`, or 900 seconds when unset. The
environment setting also applies to automatic release/fallback scans and Syft
version discovery. Each actual scanner invocation receives its own deadline;
verified reuse does not invoke the scanner.

```bash
dsr sbom generate dist/tool.tar.gz --scan-timeout 600
DSR_SBOM_TIMEOUT=1800 dsr fallback tool --version v1.2.3 --sbom
```

Ordinary `dsr release` and `dsr fallback` invoke complete-set generation when
requested with `--sbom`, `--sbom-format FORMAT`, or `sbom.enabled: true` in
configuration. Use `dsr sbom` for independently generating, inspecting or attaching
an existing inventory.

## Generate complete coverage during publication

```bash
dsr release tool v1.2.3 --artifacts dist/v1.2.3 --sbom
dsr release tool v1.2.3 --artifacts dist/v1.2.3 --sbom-format cyclonedx
dsr --json --dry-run release tool v1.2.3 --artifacts dist/v1.2.3 --sbom
dsr fallback tool --version v1.2.3 --sbom
```

The release command uses the frozen build manifest's exact payload names and
SHA-256 digests as its explicit scan selection. Aliases remain separate assets;
manifested licenses and runtime JSON are covered too. Directory filename
heuristics cannot silently omit a payload. A complete build manifest is required;
automatic coverage is unavailable for a hand-assembled `--no-manifest` release.

Generation and complete local verification happen before release creation or
upload. The normal frozen upload plan then includes every selected standards
document and the aggregate `sbom-manifest.spdx.json` or `sbom-manifest.cdx.json`.
Private scan receipts and `sbom-plan.*.json` stay local. All public metadata bytes
participate in the same staged-release inventory checks as the executable
payloads; a missing aggregate or changed document prevents publication and hooks.

`--sbom-format` implies generation and accepts the module's SPDX/CycloneDX aliases.
The default format is SPDX; configuration can set `sbom.format`. `--no-sbom`
overrides configured generation for one invocation. It does not remove retained
public SBOM documents from the upload plan: an interrupted release must keep its
original complete asset set when resumed. A strict closed release contract must
declare its metadata explicitly; automatic SBOM generation with such a contract
is refused before publication. Use `--no-sbom` when a global policy is enabled
and the strict contract already owns its SBOM assets.

Retry with the same directory and SBOM format. Completed scan/receipt pairs are
verified and reused; only missing scans need Syft. A complete inventory can be
retried without the scanner. Changed payloads, manifests, bound documents, or
ambiguous output names stop the retry rather than replacing retained evidence.
`--dry-run` resolves the complete public filename plan without scanning or
writing metadata. JSON `details.sbom` reports `disabled`, `planned`, or `verified`,
the format, payload count, public filenames, and aggregate digest when verified.
Its `published` flag becomes true only after successful public-release verification;
local coverage and a retained draft alone do not imply publication.

## Output identity and coverage

The entire artifact filename is retained. `tool.tar.gz` and `tool.tar.xz` produce
`tool.tar.gz.sbom.spdx.json` and `tool.tar.xz.sbom.spdx.json`, not one colliding
`tool.tar.sbom.spdx.json`. CycloneDX uses the suffix `.sbom.cdx.json`. Directory
scans retain the default `sbom.spdx.json` or `sbom.cdx.json` inside the project.
An explicit output path overrides these defaults.

Batch selection policy `top-level-artifacts-v1` selects top-level regular files,
not nested directories. It excludes checksum/signature/public-key files, known
text/JSON/JSONL/YAML/Markdown/SBOM metadata, and conventional README/LICENSE/NOTICE
names (see `_sbom_is_metadata` for the exact extension/name policy). In particular,
existing SLSA `.intoto.jsonl` statements are not scanned as binaries. A metadata-only
or empty directory is an error. Selected symlinks, special files and filenames
containing control characters or backslashes are rejected; spaces are supported.
Distinct versioned and installer-compatible hardlink names remain distinct assets.

The release metadata consists of:

- `sbom-plan.spdx.json`: the frozen intended artifact names and SHA256 digests.
- `<artifact>.sbom.spdx.json.dsr.json`: an individual scan receipt binding the
  exact artifact name/digest to its SBOM name/digest.
- `sbom-manifest.spdx.json`: a deterministic complete inventory containing all
  those bindings, published only after the entire set has been reverified.

The corresponding CycloneDX control files use `cdx.json` instead of `spdx.json`.
Plans, receipts and aggregate manifests are **DSR control documents**, not SPDX or
CycloneDX SBOM documents. `sbom_verify` checks an individual standards document;
`sbom_verify_artifacts` checks the complete inventory against the current files.

## Retry and failure behavior

File scans use private snapshots retaining the source basename and verify source
hashes before and after scanning. Scanner failure, empty/malformed output, the
wrong format, source drift, invalid destinations and publication failures cannot
be reported as successful scans. Existing documents survive failed attempts.
Unsigned valid single-scan outputs can be regenerated atomically; signed or
invalid retained outputs are rejected rather than overwritten.

Scanner execution receives EOF on stdin and uses DSR's owned process-group
supervisor. Ordinary descendants are drained before validating or publishing a
document, including a helper left behind after Syft exits zero. Such a helper
cannot keep writing through an inherited descriptor into the published SBOM.
Deadline or interruption statuses return 5; escalation can take five additional
seconds. Failed scan staging retains the input copy, partial output, diagnostics
and selected timeout beside the destination under `.dsr-sbom.*`, and reports that
path on stderr. Previous output and signatures remain intact.

Subsequent directory scans exclude this reserved staging namespace as well as
their output, so retained failure evidence does not become package inventory.
This budget covers scanner execution, not pre/post-scan hashing. Cleanup covers
ordinary descendants in the owned group; deliberately detached sessions and
prompt handling of a signal sent only to the outer calling shell are outside
this guarantee.

Batch generation freezes the entire intended release before scanning. Completed
SBOM/receipt pairs survive a later failure. A retry verifies those pairs and scans
only missing work. Removing an unfinished artifact, adding a new one, or changing
its bytes does not silently redefine the saved release plan. Use a new release or
metadata directory when intentionally changing the release set.

An unsigned valid SBOM left without a receipt by an interrupted publication is
rescanned before it is bound. An invalid receipt, a receipt without its matching
SBOM, an altered bound document, or an unbound signed document is a conflict, not
permission to weaken verification. A complete valid manifest is byte-stable on
retry and needs no scanner. Its bindings are sufficient for complete verification
without the per-artifact cache receipts.

Receipt and manifest publication uses no-clobber hardlinks. Each receipt has its
own staging inode. Concurrent first-time generation can return a conflict to a
losing publisher; a verified retry converges without replacing retained records.
Publication is per-file atomic, **not an atomic transaction across every release
file**. A late change can leave already-published metadata behind while the command
returns failure. Verify the current complete set before consuming or uploading it.

## Trust and validation limits

The document validator checks exactly one supported JSON document, typed required
identity/creation fields, expected format, and typed package collections when
present. It is not a full SPDX/CycloneDX JSON-schema validator. Empty package
collections are allowed; a successful scan does not establish that Syft recognized
every dependency or that the artifact has no vulnerabilities.

DSR receipts and manifests are unsigned local observations. They detect mismatch
between the recorded bytes and the current selected release; they do not establish
builder identity, an attested toolchain, an authenticated scanner configuration,
or artifact provenance. They do not verify detached signatures. Use an independently
trusted signing/verification policy when authenticity is required.

Directory scans are live observations rather than immutable source attestations.
Their output and retained scanner staging directories are excluded from the scan. The
filesystem and scanner host remain trusted; these checks are not a sandbox against
a malicious local writer. Source file checks detect observed drift, not every
possible transient change on an adversarial filesystem.

## Regression coverage

```bash
bash scripts/tests/test_sbom_release.sh
bash scripts/tests/test_sbom_batch.sh
bash scripts/tests/test_sbom_cli.sh
bash scripts/tests/test_release_resume.sh
bats tests/unit/test_sbom.bats
```

The standalone suites use real Bash, jq, SHA256, filesystem operations, publication
failures and concurrent processes. Their Syft executable is an explicit process
fixture, not a real inventory scan. The batch suite also has an optional real-Syft
archive integration case and reports a skip when Syft is unavailable. The Bats
suite contains real-Syft integration cases as well. None of these tests performs a
live GitHub release or accesses production signing keys.

## Verify the actual GitHub release

Local verification alone does not establish that the release serves the same
artifacts and SBOMs. The remote verifier checks both, against a manifest digest
chosen independently of the release being inspected:

```bash
dsr sbom verify-release --repo OWNER/REPO --tag v1.2.3 \
  --manifest-sha256 EXPECTED_64_HEX_SHA256 --format spdx
```

Equivalent standalone commands are `bash src/sbom.sh verify-release` and
`bash src/sbom_release.sh verify`. For sourced
use, load `src/sbom_release.sh` and call `sbom_verify_release` with the same options.
Supply the digest from a separately verified local inventory
or another trusted channel; obtaining both the manifest and its purported
trusted digest from the same untrusted release is not authentication.

The verifier resolves the existing tag and freezes numeric repository/release
identities. It reads every asset page without caching, requires the exact payload
namespace under the local selection policy, and checks every recorded SHA256.
Older assets without GitHub SHA256 metadata are downloaded by immutable asset ID
and hashed. A present mismatching or unsupported digest is an error, not permission
to fall back to weaker checks. Every SBOM document and the aggregate manifest are
downloaded by asset ID; their bytes, sizes and document contracts are checked.

A second uncached observation rejects changed release identities/modes, moved
tags, deleted/recreated asset IDs, missing files and late additions. Success prints
one JSON verification receipt. Failure returns nonzero with no success receipt.
Drafts and published releases can both be verified. An existing unambiguous tag is
required; no release, tag or asset is created or modified by verification.

The public GitHub host and one credential are frozen for the operation. Credentials
follow `DSR_GH_TOKEN`, `GITHUB_TOKEN`, `GH_TOKEN`, then the existing adapter's token
resolution. Caller environment variables, traps, umask and job control are not
changed. Syft and local payloads are not required for remote verification.

`SBOM_REMOTE_TIMEOUT` bounds each adapter operation, including retries and child
processes (default 900 seconds). `SBOM_REMOTE_MAX_DOCUMENT_BYTES` limits advertised
SBOM/manifest size before downloading (default 67108864 bytes); downloaded length
must also match the advertised size. Binary payload fallback downloads are not
subject to the document-size limit. Deadlines return exit code 5, invalid options
4, missing dependencies/credentials 3, integrity failures 7, and failed GitHub
reads/downloads 8. This is a per-operation deadline, not a whole-release deadline.

Remote verification trusts GitHub's asset identity and advertised SHA256 when
present. It does not verify Minisign signatures, authenticate the scanner, prove
builder identity, or attest source/toolchain provenance. Its repository/tag binding
describes the release observed now; the local SBOM format does not contain a signed
repository/tag binding. Filesystem and API observations are not a multi-file or
multi-request atomic transaction.

`bash scripts/tests/test_sbom_remote.sh` exercises the local inventory implementation,
real hashing/files and process-group deadlines with explicit GitHub/Syft fixtures.
It includes both formats, digest-less assets, full pagination, malformed proofs,
missing/extra payloads, identity changes, and a TERM-resistant transfer descendant.

## Publish verified SBOMs to an existing release

`publish-artifacts` closes the gap between a local inventory and the release
people actually download. It requires a completed local SBOM inventory, an
existing GitHub release and tag, and already-uploaded binary/archive payloads.
It does not run Syft implicitly, create tags or releases, upload raw payloads,
change release visibility, or promote a draft.

```bash
# Generate locally first; this is the only step that needs Syft.
dsr sbom generate-artifacts dist/v1.2.3 --format spdx

# Read-only preflight: local verification plus uncached remote observations.
dsr sbom publish-artifacts dist/v1.2.3 \
  --repo OWNER/REPO --tag v1.2.3 --format spdx --dry-run

# Add documents to the existing draft; the complete inventory is uploaded last.
dsr sbom publish-artifacts dist/v1.2.3 \
  --repo OWNER/REPO --tag v1.2.3 --format spdx
```

For separately stored metadata, pass the same `--output-dir DIRECTORY` used for
generation. `SBOM_OUTPUT_DIR` is the fallback. The equivalent dedicated command is
`bash src/sbom_release.sh publish ARTIFACTS ...`; the sourced API is
`sbom_publish_artifacts ARTIFACTS ...`. `--format cyclonedx` uses the separate
CycloneDX document/manifest names.

Publication performs these gates in order:

1. Verify the exact local payload set, manifest and SBOM bindings. Copy only the
   public documents into private snapshots and freeze their hashes and sizes.
2. Bind the existing GitHub repository, release and tag. Verify the exact remote
   payload namespace, every payload hash, and its size against the local artifact.
3. Preflight **all** planned metadata names before uploading any of them. Existing
   identical assets are reused; conflicting bytes, incomplete starter assets, or
   orphan signatures are hard failures. A complete aggregate with missing SBOMs
   is not silently repaired underneath its existing completeness claim.
4. Before each missing document upload, read the bound release by ID and check its
   visibility, repository identity and source tag again. If another publisher
   promotes the draft or moves the tag between uploads, DSR stops with the files
   already accepted. Re-download and validate every remote document, recheck local
   evidence and remote identities, then upload the aggregate last. Proof IDs become
   fixed once their bytes have been verified.
5. Run the independent remote verifier against the frozen local manifest digest.
   Recheck local evidence and the final remote inventory before returning success.

By default, additions are allowed only for a draft. Adding SBOMs to an already
published release requires `--allow-published`. A complete, identical published
release can always be verified on a read-only retry without that override.
The option grants only additive metadata publication: no existing assets are
deleted or replaced, and GitHub immutability settings are not bypassed. This
standalone operation does not load or amend a repository's strict `release_contract`;
operators must ensure the permitted release asset set includes these SBOM names.

If the second SBOM upload fails, the first remains available for retry. If only
the aggregate upload fails, a retry reuses both verified documents and uploads
only the missing aggregate. A lost upload acknowledgement does not become false
success; a later retry reconciles the retained asset by content. Completed retries
make no upload calls and preserve remote asset IDs. Known conflicting later targets
are rejected before earlier missing targets are uploaded.

Only `<artifact>.sbom.spdx.json` (or `.cdx.json`) and the matching
`sbom-manifest.*.json` are published. Local plans, `.dsr.json` cache receipts and
signature sidecars are **not** uploaded. Signatures are not generated or verified.
An existing matching remote document can retain its signature, but an orphan
signature cannot acquire newly uploaded unsigned bytes. Use a separate signing
workflow when authenticity is required. Names must also satisfy the existing
GitHub uploader's safe filename contract; unsupported names fail before uploads.

Success prints one JSON publication receipt containing the independent verification
result. `sbom_upload_attempts` counts document adapter calls, not newly created assets
(a concurrent publisher can win and cause the adapter to reuse bytes).
`manifest_upload_attempted` records whether that call was needed. Dry-run performs
remote reads but no upload calls and returns `status: "planned"`, never a verified
publication result. The existing `DRY_RUN=true` setting is honored as well.

The verification receipt includes `asset_inventory_sha256`: SHA256 of the newline-
terminated, compact JSON inventory with recursively sorted object keys and rows
sorted by name. It binds the observed asset IDs, names, sizes, states and digests.
The publisher compares its final observation to that fingerprint; a newly uploaded
proof cannot be recreated under another ID after verification and still pass the
last gate. This digest is an observation, not a signature or proof of provenance.

Individual uploads are not a transaction. A late remote or local change can leave
already-published assets, including an aggregate, while the command returns failure.
Nothing is deleted to hide that failure; verify the current release before relying
on it. Failed local verification retains its local error status, transport deadlines
return 5, remote integrity conflicts return 7, and transport failures remain nonzero.

`bash scripts/tests/test_sbom_publish.sh` tests the real local inventories and
publication/verification flow with explicit GitHub/Syft fixtures. It covers both
formats, interrupted uploads, ambiguous acknowledgements, aggregate-last ordering,
preflight conflicts, dry-run, publication permissions, aliases, source and proof
drift, deadlines, CLI dispatch and concurrent publishers. It performs no live
GitHub release operation and uses no production credentials or signing keys.
