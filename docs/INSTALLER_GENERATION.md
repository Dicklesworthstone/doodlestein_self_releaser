# Ordinary installer generation

The sourced `install_gen_create` API generates the ordinary per-tool Bash
installer. This is separate from the pinned, authenticated installer generator
in `install_gen_release.sh`.

```bash
source src/install_gen.sh
install_gen_create ntm --config-dir "$HOME/.config/dsr"
```

The explicit configuration root selects `DIR/repos.d/TOOL.yaml` with no
fallback. It also selects signing defaults from that root and optional bundled
skills from the recipe's `local_path` or `DIR/skills/TOOL`. Without it,
named generation retains the existing current-directory-first
configuration lookup and logs the selected file. Set `DSR_INSTALLER_DIR` before
sourcing the module to select an output root; the default is `./installers`.
Success prints only the generated installer path to stdout. Diagnostics and
retained-history paths go to stderr.

```bash
dsr --json installer generate --all --config-dir "$HOME/.config/dsr" --dry-run
dsr installer generate ntm --config-dir "$HOME/.config/dsr"
```

`--all` generates from the registry it enumerates, even when invoked from a
checkout that has recipes with the same names. A Bash dry run renders each
candidate, including its executable selection, key and bundled skills, checks
its Bash syntax, and reports the destination selected by the recipe. It leaves
the installer, output directories and generation history untouched. The
sourced `install_gen_create` API accepts the same `--dry-run` option.

The first configured signing source determines the embedded key. An invalid
registry `config.yaml`, a non-string signing-key setting, or an empty or
ambiguous selected key file stops generation before publication. To read
registry signing settings, both generators require `yq` and `jq`. A Bash
installer with a simple per-tool recipe can still be generated without `yq`
when it has a recipe key or no registry `config.yaml` to consult.

## Optional bundled agent skills

Bash installers can install their bundled skill beneath `~/.claude/skills/TOOL`
and `~/.codex/skills/TOOL`. This optional step requires Python 3 with Unix
filesystem and locking support. A missing prerequisite or refused skill update
leaves a successfully verified executable installation successful and prints a
warning on stderr.

Skill updates prepare a complete replacement in a private sibling directory.
Existing custom files and nested directories are preserved; archive members
replace only matching regular files in that staged copy. A linked destination
or parent, symlink, hardlinked file, special entry, foreign-owned content, or
file/directory conflict is refused before publication. The installer never
copies archive contents directly into the live skill tree.

After a successful update, the previous complete tree remains beneath
`.TOOL.skill-update.<nonce>/previous` beside the skill directory. The installer
prints its recovery path. An ordinary publication failure restores the original
when the destination is still vacant. If an uncatchable stop occurs between the
two directory renames, the original remains in that recovery directory and a
later attempt refuses to abandon it; inspect the printed path before retrying.
No automatic cleanup removes the retained original.

An advisory lock serializes cooperating installers. Readers can observe a brief
gap between the old and new directory names, and publication does not provide an
atomic transaction against arbitrary concurrent filesystem edits by the same
user. Archive and existing-tree admission are bounded to 64 MiB, 10,000 entries
and 64 nested path components. Run the public destination regressions with:

```bash
bash scripts/tests/test_public_installers.sh --skills-only
```

## Executable target checks in Bash installers

After checksum and configured signature verification, the generated Bash
installer inspects every selected executable before considering a stale-release
source build or replacing any installed member. The same check runs again on
each private staged copy used by both release and source installation.

The check reads binary headers with `od`; it does not execute a payload to
decide whether to admit it. ELF class and machine must match the selected
Linux or FreeBSD CPU. Mach-O executables must contain the selected macOS CPU,
including a matching slice in a universal FAT32/FAT64 container. PE machine,
optional-header class, executable flags and application subsystem must match
the selected Windows CPU. Invalid or truncated headers, out-of-file header
tables, overlapping universal slices, DLLs, object files, unknown formats and
foreign CPU/format payloads are refused with exit 7 before the first executable
replacement. A rejected companion preserves the entire previous family.
Missing `od` reports dependency exit 3.

An explicit `#!` launcher with a nonblank absolute interpreter path remains
supported independently of the configured source language. DSR can distribute
script launchers as well as compiled programs; this exception does not prove
that the interpreter exists, or make a script a native Windows PE executable.

These are bounded header and CPU checks, **not a complete executable loader**.
They do not validate every segment body or instruction, dynamic-library
availability, libc symbol versions, CPU extensions or minimum operating-system
versions. ELF's unspecified System V OSABI can describe both Linux and FreeBSD
programs; an explicit incompatible OSABI is refused, but an unspecified value
does not establish runtime ABI compatibility. Individual files are bounded to
4 GiB minus one byte, and universal containers to 64 nonoverlapping slices.
Checksums and configured signatures still authenticate the published bytes.
A format refusal cannot become an automatic source fallback.

Regenerate existing installers to include these checks. The focused regression
builds genuine Go ELF, Mach-O and PE files for all supported platforms, signs
their archives with Minisign, and exercises the generated installer:

```bash
bash scripts/tests/test_generated_installer_integrity.sh --executable-targets-only
```

Host discovery is explicitly adapted to inspect foreign formats. These tests
cover selected-file admission and complete-family preservation; they do not
claim native execution on every target operating system.

## Public Bash acquisition and source fallback

`--allow-source-build` grants source fallback for proven release availability
failures. Anonymous HTTP 404/410, 408/429/5xx, supported DNS/connection/transfer
failures, and the installer's complete-transfer deadline may use the source
engine. An explicit or discovered version still builds its exact tag; only
unavailable latest discovery before a tag is known can select `HEAD`.

TLS trust failures, local write errors, unsafe redirects, malformed successful
release metadata, drafts, and invalid checksum/signature evidence stop the
installation. They never become permission to execute repository build code.
Cancellation returns 5, including cancellation during GitHub CLI credential
lookup. Source fallback preserves an existing installation until the complete
replacement executable family has been built and verified.

An anonymous latest-API 403 may still resolve a published public tag through
bounded HTTPS `HEAD` redirects within the exact repository. If that independent
discovery cannot identify a tag, the denial remains terminal. `--prefer-gh`
retains its transport preference, and a successful alternate download remains
usable. An unsuccessful actual `gh` request does not prove that a release is
absent, so its ambiguous failure cannot authorize source compilation. A machine
with no stored GitHub CLI login can continue using anonymous acquisition.
For optional checksum filenames, independently proven public unavailability
may still advance to the next supported manifest after an ambiguous `gh`
failure. The selected manifest must then verify the exact payload; this
exception never authorizes source compilation.

Generated Bash installers bound each complete GitHub CLI request, including
stored-token lookup: metadata requests have a 30-second deadline and release
downloads have a 300-second deadline. Set `DSR_INSTALLER_GH_TIMEOUT` to an integer
from 1 through 300 seconds to override either deadline. An invalid value returns
4 before credential lookup or a CLI request. A CLI deadline returns 8 and cannot
authorize source compilation; explicit cancellation returns 5. The deadline
stops the supervised request and its descendants while preserving an existing
installation. Regenerate deployed installers to include this behavior.

GitHub CLI asset downloads also enforce the same byte limits as HTTP downloads:
2 GiB for a release payload, 8 MiB for a checksum manifest, and 1 MiB for a
signature. The installer streams CLI output and keeps at most one additional
byte to detect overflow. An oversized asset immediately stops the supervised
request and its descendants, returns 7, and cannot select another transport or
authorize source compilation. An otherwise valid checksum manifest at its
exact limit remains supported. Existing executable families and caches are
preserved on refusal. The shipped `bv`, `cass`, and `ntm` Bash installers include
the same limits.

The focused regression exercises the public generator, its generated installer,
both CLI acquisition orders, exact byte boundaries, cancellation, resistant
descendants, and the shipped installers. GitHub responses are explicit external
fixtures; checksum verification and installation are real:

```bash
bash scripts/tests/test_generated_installer_integrity.sh --github-size-only
```

Public requests ignore ambient curl configuration, bound response streams and
the complete redirect chain, and keep signed object-store redirect URLs out of
curl arguments and shell tracing. Published release identity is validated
before selecting a latest tag. Existing verified cache entries retain their
precedence. Regenerate deployed installers to include these checks.

Freshness metadata has an 8 MiB body limit through both curl and the GitHub CLI,
including responses without a trustworthy `Content-Length`. Curl ignores
ambient configuration and accepts only HTTP 200 without following metadata
redirects. GitHub CLI freshness requests admit only a final HTTP 200, with an
additional 64 KiB maximum for the reported response headers. Oversized,
incomplete and non-200 responses cannot authorize a source upgrade. If neither
transport supplies valid advisory evidence, freshness remains `unknown` and
installation retains the verified release. Explicit cancellation still stops
installation. These limits apply to newly generated clients and the checked-in
`bv`, `cass`, and `ntm` installers.

The focused acquisition regression uses genuine curl and GitHub CLI requests
against a local HTTPS service, including complete generated installations:

```bash
bash scripts/tests/test_generated_installer_private.sh --freshness-bounds-only
```

The focused regression exercises actual generated installers with real Git and
Go builds and explicit curl/gh response-boundary fixtures:

```bash
bash scripts/tests/test_generated_installer_source.sh --acquisition-fallback-only
```

The credential, discovery and payload deadline fixtures exercise the generated
installer with stalled GitHub CLI processes and TERM-resistant descendants:

```bash
bash scripts/tests/test_generated_installer_source.sh --github-timeout-only
```

## Private Bash releases without the GitHub CLI

A generated Bash installer can download a private release when the client has
**curl, jq and a repository token**, without installing or logging into `gh`.
Provide the credential through the environment: selection is `DSR_GH_TOKEN`,
then `GITHUB_TOKEN`, then `GH_TOKEN`. The token needs **Contents: read** access
to the configured GitHub repository. An explicit version and latest-release
discovery both support this path:

```bash
# The token is supplied by your environment or CI secret configuration.
bash install.sh --version v1.2.3 --yes --no-skills
bash install.sh --yes --no-skills
```

The direct API path is selected when an explicit token is available and `gh`
is absent. Clients with `gh` retain the existing anonymous-first download and
`--prefer-gh` behavior. Clients without a token retain public HTTPS downloads.
The extra jq requirement applies to this direct authenticated API path;
ordinary public release downloads do not acquire a new dependency.

The installer resolves the exact published release ID and tag, reads the
complete asset inventory in pages of 100, then downloads the selected payload,
checksum and configured signature by their exact asset IDs. It handles an empty
or singleton final page and rejects malformed release objects, drafts, duplicate
names or IDs, incomplete selected assets and changed download sizes. Inventories
are limited to 10,000 records. API pages are bounded to 8 MiB and processed from
private files, so large inventories do not become shell command arguments.
The implementation follows GitHub's [release-tag lookup](https://docs.github.com/en/rest/releases/releases#get-a-release-by-tag-name)
and [asset listing and binary-download APIs](https://docs.github.com/en/rest/releases/assets).

An absent checksum filename can select the next supported format, including
the canonical `SHA256SUMS`. A discovered asset that returns an HTTP error
cannot be treated as absent. Authentication failures, invalid metadata and
failed checksum/signature downloads stop installation. All downloaded and cached bytes
still require exact checksum evidence and every configured Minisign signature.

For this direct authenticated API route, `--allow-source-build` also permits
source fallback when release discovery, exact release metadata, the asset
inventory or the primary payload is unavailable. Eligible failures are HTTP
408/429/5xx, DNS/connect/HTTP transfer failures and the installer's own transfer
deadline. The same selected credential authenticates the source checkout.
An explicit or discovered version builds `refs/tags/<version>`; only unavailable
latest discovery before a tag is known selects `HEAD`. A complete inventory
can prove that the primary is absent, while authenticated 404/410 responses
remain ambiguous and stop installation.

TLS trust failures, local I/O errors, unsafe redirects, malformed metadata,
corrupt cache entries and failed verification cannot authorize source execution.
A truncated HTTP denial keeps its denial status even if the transfer also
fails. Explicit cancellation returns 5 through discovery, payload and proof
acquisition. A failed source fetch or compilation remains terminal and preserves
the installed executable family; a missing selected tag never retries `HEAD`.
Existing verified cache entries retain precedence. Run the focused controls with
`bash scripts/tests/test_generated_installer_private.sh --fallback-only`.

Release downloads send credentials only to the configured repository's HTTPS release API.
Binary redirects may reach HTTPS object storage, where the Authorization header
is removed permanently for that transfer. Metadata redirects outside the
repository, redirects to a different GitHub API repository, URL credentials,
fragments, HTTP and nonstandard ports are refused. Curl receives credentials and
signed object-store URLs through stdin, and ignores ambient curl configuration.
Neither secret enters curl arguments, installer diagnostics or cached evidence.
Each transfer has a deadline covering its redirects and a bounded response
stream, including on older curl versions.

Verified private releases remain usable without a token from the exact cache,
both with `--offline` and during an explicit-version online install. Offline
mode makes no release, checksum or signature request. Regenerate deployed
installers to include the new acquisition path.

Token-only clients can also use `--allow-source-build --source-if-stale N`
against a private repository. After verifying the complete release family,
the installer uses the same selected account to resolve the annotated release
tag and default-branch head to immutable commits and compare their distance.
When the release is more than `N` commits behind, it fetches and builds that
exact observed head, including every selected companion executable. Freshness
API requests remain within the configured repository, refuse redirects, ignore
ambient curl configuration, and bound each JSON body to 8 MiB. Unavailable or
invalid comparison metadata remains `unknown` and keeps the verified release;
it never grants source-build permission. A failed release checksum or signature
stops before freshness lookup. Source builds still require installed compilers
or separate `--install-toolchain` consent and produce explicitly unsigned local
build receipts.

The focused regression uses actual generated programs, compiled executable
families, Minisign, curl and a local HTTPS release service:

```bash
bash scripts/tests/test_generated_installer_private.sh
```

It covers token precedence, a real API page larger than 128 KiB, complete
pagination, redirect and credential behavior, checksum/signature failures,
latest and explicit tags, public installation and verified offline reuse.
Private freshness controls also exercise actual Git-over-HTTPS acquisition and
Go compilation of a complete executable family. Run those controls alone with
`bash scripts/tests/test_generated_installer_private.sh --freshness-only`.
Only DNS routing and certificate trust are adapted for the local service;
the regression does not establish successful live GitHub acquisition.

## Native Windows installers

Generate a standalone PowerShell installer using the same per-tool configuration:

```bash
dsr installer generate tool --shell powershell --output-dir ./installers
dsr installer validate tool --shell powershell --output-dir ./installers
dsr --json installer generate tool --shell powershell --dry-run
```

The output is `installers/tool/install.ps1`. The sourced APIs are
`install_gen_create_powershell tool [--config-dir DIR] [--dry-run]` and
`install_gen_validate_powershell tool`. An explicit configuration root also owns
fallback signing configuration and `minisign.pub`; it cannot silently borrow a
key from another registry. The generator requires `yq`, `jq`, Python 3 and
PowerShell (`pwsh`). It parses the complete generated program before publication
and uses the same held-directory, concurrent-writer and previous-file preservation
rules as the Bash generator. A dry run validates policy and observes the output
without creating a directory, installer or lock.

At least one Windows target must be declared. Supported targets are
`windows/amd64`, `windows/arm64` and `windows/386`, with one compiler triple per
platform. Ordinary release names use DSR's actual publication naming functions,
including architecture aliases and target triples. Strict contracts select the
literal `exact_primary_assets` name and its declared format. Configuration is
embedded as base64-encoded JSON data, never evaluated as PowerShell code.

```yaml
tool_name: tool
repo: owner/tool
binary_name: tool
targets: [windows/amd64, windows/arm64]
archive_format: {windows: zip}
artifact_naming: '${name}-v${version}-${target_triple}'
workspace_binaries: [tool, tool-worker]
workspace_binaries_by_target:
  windows/arm64: [tool]
```

If an executable needs DLLs beside it, list their filenames for each Windows
target in the tool configuration:

```yaml
windows_runtime_dlls_by_target:
  windows/amd64: [sqlite3.dll, demo_backend.dll]
  windows/arm64: [sqlite3.dll]
```

The installer takes each selected DLL from the same verified archive as the
executables, checks its PE machine and DLL characteristic, and installs it in
the same prefix. Missing or ambiguous filenames prevent the entire installation.
`-Json` reports DLL paths, sizes and SHA-256 hashes in `runtime_dlls` and
executables in `binaries`. Offline cache installation and interrupted-update
recovery cover both. Tools declaring DLLs for the current platform require an
archive release because the source builders produce only executables.

ZIP, tar.gz, tar.xz and raw executable assets are supported. A raw asset supplies exactly one
executable; its strict release basename can differ from the installed `.exe`
name. Archives must contain exactly one regular member for every selected executable.
Per-target workspace lists replace the global family, and an empty list selects
the primary. The generated family is bounded to 64 files across executables and DLLs. Duplicate or
case-colliding names, reserved Windows device names, unsafe paths, reparse/link
entries, and a wrong PE machine type are refused before installation. Unselected
archive members are not installed as additional executables.

Gzip-compressed TAR archives are read with the .NET runtime included in
PowerShell; no `tar`, `gzip` or archive extraction command is required on Windows.
USTAR, GNU long-name and PAX name records are supported. ZIP and TAR share the
same Windows path and case-collision checks. TAR links, sparse entries, special
files, ambiguous executable basenames, invalid header checksums and incomplete
archives are refused. A streaming reader bounds the complete expanded TAR stream
to 4 GiB, every regular member to 2 GiB, extended metadata to 1 MiB per record,
and the physical archive to 10,000 headers. It also checks the gzip trailer's
CRC and length against the actual decompressed bytes. Only selected executables
are written to private staging; the complete archive is admitted before any
installed file is replaced.

XZ-compressed TAR releases require an installed `xz` application on `PATH`.
The installer does not download a decoder. It supplies the verified private
payload on standard input and sends decoded bytes through the same bounded TAR
reader, without letting the decoder choose filesystem destinations. Decoder
memory is limited to 256 MiB and decoding has a 120-second deadline. Inherited
`XZ_DEFAULTS` and `XZ_OPT` options are cleared for that child process.

The installer consumes the complete XZ stream and requires a successful decoder
exit before publishing any executable. Corrupt or truncated compression,
trailing non-XZ data, a decoder failure, an expanded-size refusal or a decoding
deadline returns 7 and cannot authorize source fallback. A missing decoder
returns dependency exit 3. Existing signature, cache, PE-machine and complete
executable-family transaction checks apply to XZ releases as well.

The focused archive regression uses the real DSR packager, generated installers,
genuine Go-built x64/ARM64 PE files and Minisign signatures:

```bash
bash scripts/tests/test_install_gen_windows_archives.sh
```

It covers ordinary and literal strict asset names, verified offline cache reuse,
complete-family rollback and malformed signed archives. Linux adapts host
detection and HTTP delivery for this test; it does not establish native Windows
ACL/NTFS or live GitHub acceptance.

Run the generated script in native Windows with PowerShell 7.4 or newer:

```powershell
.\install.ps1 -Version v1.2.3 -Yes
.\install.ps1 -Version v1.2.3 -Prefix C:\Tools\tool\bin -CacheDir C:\ToolCache -Yes
.\install.ps1 -Version v1.2.3 -Prefix C:\Tools\tool\bin -CacheDir C:\ToolCache -Offline -Yes
```

Online acquisition supports public and private GitHub release assets. With a
selected credential, the installer uses GitHub's release and asset APIs. Token
selection is `DSR_GH_TOKEN`, then `GITHUB_TOKEN`, then `GH_TOKEN`; use a credential
with **Contents: read** access to the configured repository. A selected token
that fails authentication is not replaced by another account or an anonymous
download. Without a token, public release assets retain their direct HTTPS
download path. No GitHub CLI installation or stored CLI login is required.

The authenticated path resolves the exact published release ID, reads its
complete asset listing in pages of 100, and selects the payload, checksum and
configured signature by their exact names. Empty and singleton final pages are
handled explicitly; duplicate asset names or IDs, malformed pages, draft or
mismatched releases, and incomplete assets fail before installation. Inventories
are bounded to 10,000 assets. Downloads use the selected asset IDs and
`Accept: application/octet-stream`, and their lengths must match the discovered
records before checksum and signature verification. Remote asset URLs and
pagination links cannot redirect selection to another repository.
This uses GitHub's documented [release-tag lookup](https://docs.github.com/en/rest/releases/releases#get-a-release-by-tag-name)
and [release asset listing and binary-download APIs](https://docs.github.com/en/rest/releases/assets).

Credentials are sent only to the configured repository's `api.github.com`
release endpoints. Binary redirects may reach HTTPS object storage, where the
Authorization header is removed and cannot be restored by a later redirect.
Metadata redirects outside the configured repository, HTTP redirects and
nonstandard ports are refused. Tokens are not written to installer results,
diagnostics or cached receipts. Each transfer retains the complete-transfer
deadline and size limit used by public downloads.

Omitting `-Version` selects the latest release online. Explicit nonnumeric tags
such as `release-2026.11` are preserved; a bare numeric `1.2.3` selects `v1.2.3`.
Without a selected token, an unavailable or rate-limited latest-release API
(HTTP 403, 408, 429, 5xx, a DNS/connection failure, a prematurely ended response,
or an owned request deadline) falls back to GitHub's documented
[public latest-release link](https://docs.github.com/en/repositories/releasing-projects-on-github/linking-to-releases).
The installer follows at most five HTTPS `HEAD` redirects within the exact
repository, requires a successful `/releases/tag/TAG` destination, and pins all
subsequent payload and verification downloads to that tag. Login pages, another
repository, unsafe tags, URL credentials, queries, fragments and nonstandard
ports are refused before contacting their destinations. HTML content is never
parsed to guess a version. This discovery has its own 60-second deadline.
Authenticated failures, malformed successful API responses, and API identities
claiming a draft or prerelease remain errors; they cannot authorize an anonymous
fallback. The selected release still needs its exact checksums and every
configured signature before installation.

Offline mode requires an explicit version and makes no release lookup, checksum request or signature
download. The cache binds repository, version, platform, selected asset and
embedded policy; cached bytes and evidence are rechecked on every installation.
Verified private assets can be reused offline without a token, while all checksum
and configured signature requirements remain in force. An already complete exact
cache also needs no authenticated discovery during an explicit-version install.
Cache locations must belong to the current user and reject modification by
untrusted principals. Payloads and evidence are copied into private staging and
verified there before extraction. Downloads have a complete-transfer deadline;
redirects cannot forward credentials to a different host.
A missing checksum entry, malformed or duplicate checksum record, changed
payload, missing signature or signature failure stops the attempt. When the
policy contains a Minisign key, a missing Minisign executable is an error.
There is no unsigned fallback from a configured key.

The default prefix is `%LOCALAPPDATA%\Programs\TOOL\bin`; it needs no administrator
installation and does not edit PATH or shell profiles. `-Yes` permits replacing
existing selected executables. Without it, interactive use asks first, while
noninteractive CI refuses an overwrite. The complete executable family is staged
and validated before replacement. A cooperating-writer lock covers the update.
Before replacing the first executable, the installer publishes a private,
immutable transaction journal that records the complete family and the exact
previous and incoming bytes. Original backups remain available until the
transaction is completed. A handled replacement failure restores the previous
family; an interrupted process leaves enough local evidence for explicit
recovery. Ordinary installation refuses to replace a family with a pending
transaction.

To restore an interrupted installation, run the generated installer with the
same destination:

```powershell
.\install.ps1 -Recover -Yes
.\install.ps1 -Recover -Yes -Prefix C:\Tools\tool\bin -Json
```

Recovery requires `-Yes` and does not accept release, cache or source-build options.
It operates before release lookup or cache access and needs no network, token,
Minisign executable or downloaded release. The installer validates the journal's
tool, repository, native platform and destination; private staging ownership and
paths; every original backup; and the current executable family before restoring
any member. It refuses unknown destination bytes, malformed metadata, symbolic
links or reparse points, and changed backups. A file introduced by the interrupted
installation is removed only when it still contains that transaction's exact incoming bytes. Unrelated
files remain untouched.

Restoration copies from preserved backups, so another process interruption during
recovery can be retried with the same command. A completion marker binds the
exact journal after the entire installed or restored family is checked. If the
process stopped after that completion point, recovery finishes private-state
cleanup and preserves the completed installation. It does not undo a successful
update. The pending journal is removed before backup cleanup, so interrupted
cleanup cannot be mistaken for an unfinished replacement.

Recovery JSON reports `operation: "recover"`, `recovery_action: "rolled_back"`
or `"completed_cleanup"`, and `transaction_state: "rolled_back"` or
`"committed"`. An actual rollback includes each member's prior presence and
SHA-256/length evidence. These receipts describe locally retained prior bytes;
they do not assert that the previous installation was a signed release.

The journal protocol applies to installations started by a generated installer
that implements it. Staging left by earlier installers has no supported
automatic recovery record. A process stopped before publishing its journal can
leave private staging, but it has not started replacing executables. These are
cooperating installation and recovery transactions; the complete family does
not switch atomically, and file flushing does not establish a power-loss
durability guarantee.

`-Json` keeps stdout machine-readable and includes the installed executable
receipts; progress and `-Verbose` diagnostics go to stderr. `-Help` performs no
download or installation. Agent-skill installation remains outside this
generator's scope. The separate `generate-release`
authenticated snapshot engine remains a distinct command and policy format.

```bash
bash scripts/tests/test_install_gen_windows.sh
bash scripts/tests/test_install_gen_windows.sh --recovery-only
bash scripts/tests/test_install_gen_windows_policy.sh
```

The regression exercises actual generated programs, genuine Go-produced Windows
PE files, ZIP parsing, Minisign verification, cache and replacement operations.
Authenticated acquisition runs the actual HTTP request, redirect and streaming
implementation with a .NET response-handler fixture. It covers token priority,
paginated exact asset lookup, binary Accept headers, credential removal on signed
object-store redirects, refusal without anonymous fallback, and offline reuse
without credentials. Public latest discovery exercises API rate limits and
injected transport failures, exact relative/encoded tag redirects, redirect
limits, unsafe destination refusal, and draft/prerelease metadata refusal.
Portable PowerShell runs use explicit host/HTTP adapters
and a labelled move failure injection for rollback. The recovery controls also
forcibly terminate real PowerShell processes after actual replacements and after
completion-marker publication, then exercise refusal, exact restoration and
another interrupted recovery. The focused mode keeps the same per-command
deadlines; `--baseline-project DIR` can include a frozen pre-recovery checkout's
actual generated installer in the same comparison. These portable tests do not
establish native Windows ACL/NTFS behavior, power-loss durability or successful
live GitHub acquisition.
The policy regression exercises the actual configuration and publication naming
helpers, explicit signing-key scope, executable-family limits and refusal before
any existing installer or publication history changes.

### Optional source fallback on Windows

Prefer the selected release while permitting an unavailable release to fall back
to a source build with the existing Git and compiler installations:

```powershell
.\install.ps1 -AllowSourceBuild -Yes -Json
.\install.ps1 -AllowSourceBuild -Version v1.2.3 -Yes -Json
```

A known release uses its exact `refs/tags/TAG`; only unavailable latest-release
discovery without a selected tag uses `HEAD`. This includes classified DNS or
connection failures, prematurely ended response streams, owned request deadlines,
and HTTP 408/429/5xx at discovery, authenticated release metadata or primary-payload
acquisition. Public 404/410 can establish absence.
A complete authenticated inventory can also prove the primary is absent, while
an authenticated HTTP 404/410 remains ambiguous and is refused.

The same selected credential authenticates API and Git requests. HTTP 401/403
cannot authorize source execution. TLS trust or handshake failures,
proxy/authentication failures, malformed or
protocol-invalid responses, configured response limits, and unclassified HTTPS
exceptions cannot authorize public discovery or source execution. Exception
messages never supply that classification. Unsafe nested failures remain terminal
even when .NET reports them inside an expired request's cancellation exception.
Malformed metadata, missing checksum/signature proof and invalid cached or
downloaded release bytes also remain terminal. A complete verified cache is used
before fetching its release again. Freshness metadata failures
keep a verified release; they are not acquisition failures. Explicit interruption
returns exit `5` and does not install either source or the verified old release.

The existing pinned source compiler and complete-family transaction apply.
Source failure never retries `HEAD` for a selected tag or silently installs an
older release. JSON adds `source_fallback` with the acquisition stage, requested
ref and known release version, alongside durable unsigned source provenance.
`-Yes` grants replacement permission only; `-AllowSourceBuild` grants build
consent. Offline and recovery modes refuse this consent.

The focused transport regression exercises the generated public caller with real
typed .NET exceptions at its HTTP boundary and genuine Git/Go source-build
positives:

```bash
timeout 120 bash scripts/tests/test_install_source_windows.sh --acquisition-errors-only
```

It covers API discovery, public HEAD discovery and payload streams; terminal
cases retain the installed family and start no Git or compiler process. The
separate `--freshness-deadline-only` mode retains the actual 60-second owned
deadline check. These controlled fixtures do not establish native Windows
filesystem behavior or live GitHub/TLS service acceptance.

### Optional stale-release source upgrades on Windows

Generated Windows installers can verify the latest release and build a newer
source commit when it exceeds an explicitly chosen commit-distance threshold:

```powershell
.\install.ps1 -AllowSourceBuild -SourceIfStale 10 -Yes -Json
```

Both freshness flags are required for the staleness decision. The threshold is
a canonical integer from `0` through `999999`; equality keeps the release.
Empty, fractional, exponent and noncanonical string values are refused before
acquisition. Omit `-Version` for latest-release mode.
`-Offline`, `-Recover`, `-FromSource` and `-SourceRef` cannot be combined with this
mode. `-Yes` permits replacing existing executables and does not itself consent
to source execution. Existing Git and the configured compiler are required only
if a source build is selected; no compiler is provisioned automatically.

The installer completes release checksum, configured Minisign signature,
archive and PE validation before querying freshness. It then resolves the
release tag and the observed default-branch head and verifies their ancestral
comparison through bounded GitHub API requests. Private repositories use the
same selected token as release acquisition; metadata redirects are refused.
Unavailable, malformed, denied or divergent metadata reports unknown freshness
and installs the already verified release. A failed release integrity check
never selects source.

A stale decision builds the exact observed commit, preserving the pin if the
branch moves later. The existing source compiler and complete-family installation
transaction apply, including input rechecks, rollback and a durable unsigned
build receipt. JSON reports a `freshness` object and identifies a source result
with `method: "source"` and `signed_release: false`. Failed source compilation
does not replace the existing installation with a partial family. See the
explicit source mode below for language requirements and retained diagnostics.

### Explicit source installation on Windows

A generated installer for `language: rust`, `language: go`, `language: bun` or
`language: typescript` can build and install its complete configured executable
family using **existing Git and compiler installations**, with a separate private
Go bootstrap available by explicit consent:

```powershell
.\install.ps1 -FromSource -SourceRef refs/tags/v1.2.3 -Yes -Json
.\install.ps1 -FromSource -SourceRef 0123456789abcdef0123456789abcdef01234567 -SourceTimeout 1800 -Yes
.\install.ps1 -FromSource -SourceRef refs/tags/v1.2.3 -InstallToolchain -Yes
```

Replace the example commit with the intended full source SHA. `-SourceRef`
accepts `HEAD` (the default), a full commit SHA, `refs/heads/BRANCH`, or
`refs/tags/TAG`. Git resolves the selected ref once; the receipt records the exact
fetched commit, and an explicit commit must match it. Source selection uses the
configured repository. Go supports `source_subdir` plus the primary
`source_entry` override:

```yaml
language: go
source_subdir: project
source_entry: apps/primary
workspace_binaries: [app, helper]
```

This selects `project/apps/primary` for `app.exe` and `project/cmd/helper` for
`helper.exe`. Without an override, the primary uses `cmd/<name>` when present
and otherwise the module root. Every companion requires its own `cmd/<name>`
directory. The selected project must contain `go.mod` or belong to a committed
workspace selected by the nearest `go.work` inside the fetched repository. A
moduleless workspace root can select separate `cmd/<name>` command modules.
The [committed Go workspace rules](#committed-go-workspaces) apply to both source
engines, including local replacements, workspace vendoring and receipt fields.
Source paths must be relative and Windows-safe. The installer rejects case
aliases and file/directory collisions before checkout. Pinned submodules and
confined tracked file links are supported as described below. It resolves every
selected package and requires `package main` before the first build. Per-target
workspace lists also apply to source builds, including ARM64-specific families.

For Rust, `source_subdir` selects the directory containing `Cargo.toml`:

```yaml
language: rust
source_subdir: project
workspace_binaries: [app, helper]
target_triples:
  windows/amd64: x86_64-pc-windows-msvc
```

The selected workspace must contain a committed `Cargo.lock`. Before compiling,
the installer reads Cargo metadata and requires exactly one workspace package
and binary target to provide each selected executable. A complete family may
span packages outside the workspace's default members. Set `source_package` to
restrict all selected binaries to one named package; a companion cannot silently
come from another package. For a singleton without `source_package`, a build at
the workspace root first selects Cargo's default members, including when the root
is itself a package. If none supplies the requested executable, exactly one other
workspace member may provide it. The installer passes that member to Cargo with
`--package`. If multiple members provide it, set `source_package` explicitly.
A build in a member directory selects that current package. For older Cargo
versions whose metadata omits the defaults of a virtual workspace, set
`source_package` explicitly when requesting a non-default member.
Both the selected package manifest and the workspace manifest must be committed.
Rust uses binary names, so `source_entry` must be unset.

One `cargo build --locked --release` invocation builds the selected family for
the configured Windows `target_triple` into a new private target directory.
The target must match the installation architecture; the caller must already
have its Rust standard library and native linker installed. GNU and MSVC target
selectors remain distinct. The command explicitly selects its target and target
directory and removes inherited `RUSTFLAGS`, `CARGO_ENCODED_RUSTFLAGS`, and
`CARGO_BUILD_RUSTFLAGS` while preserving committed Cargo configuration, including
project-specific cfg and linker flags. Inherited compiler wrappers are cleared.
`RUSTUP_AUTO_INSTALL=0`
prevents repository toolchain files from implicitly installing a compiler.
Cargo's actual compiler-artifact messages must name exactly the selected
package, manifest, source entry and private executable paths before PE architecture checks and
installation proceed. Missing or stale locks, ambiguous providers and partial
compilation failures leave the existing installation unchanged.

For Bun and TypeScript, `source_subdir` selects the project containing a committed
`package.json` and `bun.lock` or `bun.lockb`:

```yaml
language: typescript
source_subdir: project
source_entry: src/primary.ts
workspace_binaries: [app, helper]
```

The generated Bun/TypeScript source policy contains `language`, `subdir` and
`entry`; the latter two retain the configured `source_subdir` and `source_entry`.
The optional `source_entry` selects only the primary executable. Otherwise the
primary uses the project's `package.json` `bin` string or its exact entry in the
`bin` object. Every companion requires its own exact `bin` object key, using the
selected executable name without `.exe`; a scalar `bin` cannot supply companions.
For the example above, `helper.exe` requires a `helper` entry in that object.
Entries may begin with `./`, but must resolve to regular committed relative
files inside the selected project. The complete family is resolved before
installation or compilation; missing entries, linked files and unsafe paths are
refused.

The installer uses the existing Bun executable, clears inherited `NODE_OPTIONS`
and `BUN_OPTIONS`, and preserves other dependency/cache settings. It runs one
`bun install --frozen-lockfile` for the family, then `bun build --compile` for
each selected entry into a private output directory. Windows x64 selects
`bun-windows-x64-baseline`; Windows ARM64 selects `bun-windows-arm64`. Every output
must pass PE machine validation for the installing architecture. The shared
pinned-commit and tracked-source checks still apply after dependency installation
and compilation, including the committed manifest and lockfile. A failed member
or changed input prevents activation of the entire family.

`-FromSource` explicitly authorizes execution of repository and dependency build
code under the caller's account. It is separate from release acquisition:
`-Version`, `-Offline` and `-Recover` cannot be combined with it, and a failed
release checksum or signature never invokes it. `-Yes` only permits replacement;
it does not select source execution. Other language configurations continue to
generate normal release installers but have no Windows source route.
Without `-InstallToolchain`, the installer does not provision a compiler. The
option supports Rust, Go, Bun and TypeScript and requires `-FromSource` or `-AllowSourceBuild`;
recovery rejects it. Git and native dependencies must already be available. For Go the installer forces
`GOTOOLCHAIN=local`, disables user Go configuration and workspace selection,
clears inherited Go flags, and builds for the detected Windows architecture.
Go uses readonly module resolution, or the selected project's vendor directory.
Normal dependency/cache settings otherwise apply; this is not a hermetic build
or a pinned compiler/dependency authentication contract.

#### Private Rust compiler on Windows

Every Rust source route resolves the nearest committed `rust-toolchain` or
`rust-toolchain.toml` between the selected source directory and checkout root.
The legacy filename takes precedence, including when it contains TOML.
Supported files contain a released Rust version or an official named/dated
channel, or a `[toolchain]` table with literal `channel`, `profile`,
`components` and `targets` fields. Component/target arrays may span lines.
Unknown keys, duplicate properties, local `path` overrides and unsupported
string/array syntax are refused. The default private selection is
`stable` with the `minimal` profile.

An installed compiler is reused only when its identity satisfies the selector
and its requested target standard library is present. Exact released pins
require exact versions; named/dated channels use an explicitly selected installed
Rustup toolchain with auto-install disabled. These checks also apply without
`-InstallToolchain`: an incompatible or unqualified installed compiler returns
dependency failure (3) before project compilation; malformed selectors return
invalid arguments (4). Explicit component or target lists conservatively require
a private installation with `-InstallToolchain` consent so the requested
components can be prepared without changing the existing toolchain.

The same Cargo metadata that admits executable providers supplies their declared
`rust-version`, including workspace inheritance. Only packages providing the
selected executable family contribute to this minimum. An installed Cargo that
cannot read the pinned workspace, or a compiler below that selected minimum, can
trigger one private bootstrap only when `-InstallToolchain` authorizes it.
Without that opt-in, the source attempt stops with dependency failure. The new
compiler is checked again before building; an incompatible pin or unresolved
requirement fails rather than relaxing the source policy. Cancellation and
deadline failures never authorize a retry.

Provisioning downloads the official Windows `rustup-init.exe` and its SHA-256
sidecar from the selected `static.rust-lang.org/rustup/dist/` host directory.
The checksum response is capped at 4 KiB and the manager at 100 MiB. Download
deadlines include complete bodies, and redirects stay on the exact official
path. The complete SHA-256 response, payload hash and PE architecture are
checked before execution. These checks trust upstream HTTPS metadata; they do
not authenticate the resulting application as a signed release.

The verified manager is copied byte-for-byte as private `rustup.exe` and invoked
through ordinary Rustup commands. Windows installer mode is never invoked:
there is no proxy installation, system PATH change or Visual Studio setup.
`CARGO_HOME`, `RUSTUP_HOME` and compiler PATH overrides affect only child
processes in the source attempt. Inherited Rustup selectors are cleared before
official distribution roots and the explicit selected toolchain are applied.
The selected toolchain installs with self-update disabled and with the configured
compilation target, requested components and extra targets. Native linkers,
Windows SDKs and other project dependencies must already exist.

The manager resolves actual Cargo and rustc executables inside the private
toolchain. Their PE architecture and compiler identity are checked before source
compilation. A successful bootstrap records a `toolchain` object in the existing
unsigned source receipt: requirement path/hash, channel/profile/components,
selected package minimum, host/target/toolchain, manager URL/hash/size,
checksum-file identity and observed Cargo/rustc hashes. Reusing a suitable installed
compiler does not emit bootstrap evidence or download a manager. Existing pinned
source, complete executable-family and installation transaction checks remain in
force. Native Windows execution and filesystem qualification are distinct from
portable PowerShell regression coverage.

#### Private Go compiler on Windows

Every Go source build checks the installed compiler against the controlling
committed `go.work` or nearest `go.mod`, including builds without
`-InstallToolchain`. The probe runs outside source and
ambient workspaces with user Go configuration and automatic compiler downloads
disabled. A numeric `toolchain` preference raises, but never lowers, the
mandatory `go` requirement. Missing `go` directives retain Go's defaults of
1.18 for workspaces and 1.16 for modules. Duplicate, malformed or uncommitted
requirements are refused before downloading anything; a cancelled or timed-out
installed-compiler probe remains terminal.

Without `-InstallToolchain`, an absent, unsuitable or unavailable compiler
returns dependency status 3 before project compilation, preserving the installed
application family. With that explicit consent, the installer reads the official
HTTPS release inventory to prepare a private replacement. An exact patch stays exact; a minor-only version
selects the newest stable patch in that minor. The selected release must contain
exactly one matching Windows amd64, arm64 or 386 ZIP with a valid size and
SHA-256. Missing distributions fail explicitly. These upstream HTTPS checks
trust Go's official metadata; they do not turn source compilation into an
authenticated application release.

The downloader uses no GitHub credentials and permits only the selected
`go.dev/dl/` URL and its matching `dl.google.com/go/` archive redirect. Metadata
is capped at 8 MiB, the compressed archive at 1 GiB, and extraction at 4 GiB and
100000 entries. The complete-transfer timeout includes redirects and body
reads. All ZIP members are admitted before extraction: paths must remain under
`go/`, with no links, special entries, duplicates, case collisions or conflicting
file/directory paths. The held archive stream is hashed before extraction;
the resulting `go.exe` must have the selected PE architecture and report the
exact selected version before compiling the application.

The private compiler, `GOROOT`, `GOPATH` and `GOCACHE` remain inside the source
attempt. Overrides apply only to child processes, preserving the caller's
environment and global tools. Existing source, package, executable-family and
installation transaction checks still apply. Failures retain diagnostics and
leave installed application executables unchanged.

Successful bootstrap adds a `toolchain` object to the unsigned source receipt.
It includes the controlling requirement file's relative path and SHA-256,
requested and observed compiler versions, platform, official archive URL,
archive SHA-256 and size, and the extracted compiler executable's SHA-256.
Reusing installed Go creates no bootstrap receipt and performs no compiler
download.

#### Private Bun compiler on Windows

Every Bun and TypeScript source build reads the committed dependency root's
`package.json` before compiler selection, including builds without
`-InstallToolchain`. For a workspace
member, this is the bounded root selected by the existing manifest/lockfile
rules; the selected member's source entries remain unchanged. An exact
`packageManager: "bun@X.Y.Z"` wins, followed by an exact `engines.bun` version.
Otherwise, a declared engine range selects the newest compatible stable official
release. With no engine requirement, provisioning uses the latest stable release.
An installed Bun is reused only when it matches any exact pin and satisfies
the declared engine range. An exact older pin can select a private older
compiler without changing the installed one when `-InstallToolchain` is
explicitly allowed. Without that consent, an incompatible or unavailable
installed compiler returns dependency status 3 before dependency installation
or compilation and preserves the installed application family.

The supported `engines.bun` grammar covers stable numeric versions, partial
versions, `x`/`X`/`*` wildcards, adjoining comparison operators, caret and tilde,
space-separated comparisons, numeric hyphen ranges and `||` alternatives.
Examples include `1.2.3`, `^1.2.3`, `>=1.2.0 <2.0.0`, `1.2.x` and
`1.2.0 - 1.4.0`. Prerelease identifiers, malformed text and unsupported syntax
are rejected before downloads. The compiler checks admitted ranges through
`Bun.semver.satisfies` using a fixed program and an environment value, without
interpolating manifest text into executable code. A compiler without that
predicate cannot validate an engine requirement. Ranged provisioning reads the
official release inventory before downloading a compiler, excludes drafts and
prereleases, and compares numeric versions rather than trusting release order.
For example, `>=1.2.0 <1.3.0` can select the newest released 1.2 patch even when
the latest release is 1.4. The selected compiler must still pass its own semantic
range check after checksum verification.

Release discovery is bounded to ten pages of 100 records and 8 MiB per page.
Malformed metadata, duplicate stable versions, incomplete inventory, an
interrupted request, and a range with no compatible stable release stop
provisioning before archive acquisition. The requirement is never relaxed. When an inventory exceeds that
bound, commit an exact compatible `packageManager` pin to select it directly
without release-list discovery.

Provisioning downloads the official release's `SHASUMS256.txt`, then the
selected Windows ZIP. Windows x64 prefers `bun-windows-x64-baseline.zip` when
listed, falling back to that release's x64 archive; Windows ARM64 requires
`bun-windows-aarch64.zip`. Windows 386 is unsupported. The downloader sends no
GitHub credentials and allows only official Bun release URLs and GitHub's
public release-asset CDN redirects. Receipts retain canonical release URLs,
never temporary signed CDN query strings. Latest-release metadata is capped at
8 MiB, the checksum inventory at 1 MiB, and the ZIP download at 256 MiB.
Transfers include redirects and body reads in their deadlines.

Every checksum line and ZIP entry is admitted before compiler use. Archive
SHA-256, confined paths, entry types, case collisions and file/directory
conflicts are checked with the same extraction limits as Go: 4 GiB and
100000 entries. The selected `bun.exe` must have the required PE machine and
report the exact selected version. A bootstrap receipt records the controlling
manifest path/hash, requested and observed versions, engine range, platform,
official archive URL/hash/size, checksum inventory URL/hash and compiler hash.

The compiler, `BUN_INSTALL` and `BUN_INSTALL_CACHE_DIR` stay in the private
source attempt. Its executable directory is prepended only to compiler
children's `PATH`, so dependency scripts can find the selected Bun. Caller,
user and system environments remain unchanged. `NODE_OPTIONS` and `BUN_OPTIONS`
are cleared for compiler probes and builds, as in the existing source route.
The same committed source checks, one frozen dependency installation, complete
executable-family validation and journaled activation remain in force. Reusing
installed Bun performs no compiler download and adds no bootstrap receipt.
The existing cleanup rules refuse to follow workspace links in `node_modules`;
when those prevent cleanup, the installer reports the private staging directory
retained for inspection, including after a successful installation.

#### Source pinning and receipts

Source fetches use HTTPS Git at the configured GitHub repository. Private fetches
use the same token priority as release downloads, supplied through a
repository-scoped environment header with Git 2.31 or newer. The token is not put
in Git arguments, remote URLs or retained Git configuration. Redirects, user Git
configuration, credential helpers, hooks and submodule fetching are disabled for
the fetch. A failed credential does not authorize anonymous retry. Source code
execution is not sandboxed, and ordinary caller environment variables remain
available to compiler processes.

Every selected executable must compile and pass the same Windows PE architecture
admission as a release payload. The installer rechecks the pinned commit and all
tracked source bytes after compilation. It binds each compiled executable's
SHA-256 and length again when copying into the private installation transaction.
Source builds then use the same complete-family lock, journal, rollback and
`-Recover -Yes` behavior as release installation. A missing provider, compilation
failure or changed source/output leaves the previous family intact.

Source JSON reports `method: "source"`, `signed_release: false` and
`signature_verified: false`. Its `source` receipt includes the requested ref,
resolved commit, tracked-source digest, compiler identity, source selectors,
per-executable entries and byte evidence. For Rust, `cargo_target` records the
explicit compilation triple, `cargo_version` identifies Cargo, and each
`source_entries` row retains its Cargo binary, package ID, manifest and source
path. `cargo_features` records the requested feature list and
`cargo_no_default_features` records whether Cargo defaults were disabled. For
Go, `go_target` records the actual `windows` OS and Go architecture;
`release_target_triple` is labeled as the configured release selector rather
than a claimed Go compiler ABI. Bun and TypeScript receipts retain the compiler
identity, explicit `bun_target`, each selected `source_entries` path, the committed
lockfile's SHA-256 and byte length, and the package manifest's SHA-256. These
receipts bind the complete locally compiled family to its source inputs; they
do not claim a signed release or a fully authenticated dependency graph. A small
private receipt remains at `CacheDir/source-receipts/TOOL/COMMIT-UNIQUE.json`, and
`source_receipt` returns its path, hash and length. This receipt describes verified
compiled bytes and is written before activation; its existence alone does not
claim a successful installation.

Successful temporary source work is cleaned up. A failure retains its private
source, compiler output and per-command stdout/stderr logs; JSON includes the
`source_diagnostics` directory. `-SourceTimeout` bounds each Git/compiler command and
its output draining, defaults to 3600 seconds, and accepts 1–86400 seconds. On
timeout, the installer attempts to terminate a live parent and its descendants. A child already
orphaned by an exited parent cannot be reliably identified through that process
handle; the installer closes its pipes and returns a timeout without claiming
that orphaned children were stopped.

The focused regression uses the public generator, real Git commits and annotated
tags, the installed Go and Rust compilers, genuine Windows PE files, and real
Minisign verification on the ordinary release route. The portable Rust fixture
requires the `x86_64-pc-windows-gnu` standard library and a working MinGW linker;
`DSR_TEST_WINDOWS_RUST_TARGET` can select another installed x64 Windows target:

```bash
bash scripts/tests/test_install_source_windows.sh
# Optionally compare the same source caller flow against a frozen older checkout:
bash scripts/tests/test_install_source_windows.sh --baseline-project /absolute/old-checkout
# Compare Rust support with a checkout that already has Go source installation:
bash scripts/tests/test_install_source_windows.sh --rust-baseline-project /absolute/pre-rust-checkout
```

It covers complete-family builds and updates, source/output binding, later
compiler failure, missing/stale Cargo locks, ambiguous Cargo providers, explicit
package selection, rollback, durable receipts, inherited output-pipe deadlines,
and preserved signed release generation. Portable runs adapt native host detection
and the Git/HTTP remote boundaries to local repositories and signed fixtures.
They do not establish live GitHub, native Windows ACL/NTFS, or Windows descendant
process qualification.

The focused Bun/TypeScript source-family regression uses genuine PowerShell,
Git and Bun, with Bun producing actual Windows PE executables:

```bash
bash scripts/tests/test_install_source_windows.sh --bun-only
```

Its Linux run adapts native host detection and source/download transport
boundaries while exercising the generated installer, entry and lock admission,
compilation, receipts and complete-family installation transaction. Native
Windows filesystem and process qualification remains pending; the portable
result does not establish it. The ordinary signed release route remains
separate, and a signature failure never authorizes source compilation.

## Executable families from source

The ordinary installer uses the same effective `workspace_binaries` family for
verified release archives and explicitly authorized source builds. A
`workspace_binaries_by_target` entry can select a platform, such as
`linux/amd64`, or an explicit compiler variant, such as
`linux/amd64@x86_64-unknown-linux-gnu`. Declare the variant under
`target_triples`. The installer checks the exact variant first, then the
platform, then the global list. An empty override selects only `binary_name`.
Every nonempty family must include its primary executable. If GNU acquisition
falls back to a configured musl archive, the installer requires the musl
family. A native source build uses the family for the native host. Installation
updates only selected names in the destination. Files installed by an earlier
variant can remain there. Rust, Go, Bun, and TypeScript source builds produce every
selected member from one pinned checkout before installation begins.

```yaml
binary_name: app
language: go
workspace_binaries: [app, app-helper, app-worker]
source_subdir: project
source_entry: entry/main
```

For this Go configuration, the primary comes from `project/entry/main`, while
the companions come from `project/cmd/app-helper` and `project/cmd/app-worker`.
Both Bash and PowerShell source installers honor the Go release recipe's
`workspace_binary_packages` and `main_package`. For the primary command,
`source_entry` takes precedence over its package mapping, followed by
`main_package`. A companion uses its package mapping when present. Go package
paths such as `./project/services/worker` start at the checkout root and must
lie within the selected `source_subdir`. Windows mapping keys omit the
`.exe` suffix.

With no declared provider, the primary uses `cmd/app` when that path exists
and otherwise the module root. A companion defaults to `cmd/<name>`. The
source receipt records the package directory used for each executable.
DSR resolves all
selected paths and requires every selected Go package to be `main` before the
first build. It preserves the existing readonly/vendor dependency policy and
builds for the installing machine, regardless of inherited `GOOS`, `GOARCH`,
or `GOFLAGS`.

By default, Rust source builds use the installed compiler they probe, a private Cargo output
directory, and the installing machine's target. Ambient `RUSTC`,
`RUSTC_WRAPPER`, and `RUSTC_WORKSPACE_WRAPPER` cannot substitute a different
compiler or wrapper. Inherited `RUSTFLAGS`, `CARGO_ENCODED_RUSTFLAGS`, and
`CARGO_BUILD_RUSTFLAGS` are removed so the pinned project's committed
`.cargo/config.toml` can supply its own compiler flags. Existing compiler homes
and dependency caches remain available; this is a locally built source result,
not a hermetic or signed release.

### Standalone Bash commands

Set `language: bash` for standalone Bash commands on Linux, macOS or
FreeBSD. This recipe installs the raw `ru` release asset and verifies its
`ru.sha256` sidecar. It also supports building from a pinned source checkout.

```yaml
tool_name: ru
repo: Dicklesworthstone/repo_updater
binary_name: ru
language: bash
archive_format: binary
artifact_naming: ${binary}
```

On a configured Unix target, a single raw Bash command named by the explicit
`${binary}` template installs without probing Linux libc. This also works
on musl and on systems where libc detection is unavailable. A portable-only
release rejects `--libc` because it has no ABI-specific asset. A configured
target triple, Linux libc fallback policy or strict release contract keeps
its existing target-selection rules. Workspace families still require
all configured executables. The installer verifies the configured release
signature, checks the interpreter and parses the script with Bash before
replacement. Verified bytes can be reused with `--offline --version TAG`
from a distinct portable Bash cache entry. `--allow-source-build` tries the
release first and permits source fallback on acquisition absence.

Each selected command defaults to its basename inside `source_subdir`.
`source_entry` can override the primary's path. Companions listed in
`workspace_binaries` use their own basenames in that directory. Each entry
must be a regular file committed with executable mode `100755`, with an LF
terminated `#!/usr/bin/env bash`, `#!/bin/bash` or `#!/usr/bin/bash` line.
DSR verifies each script against its pinned Git blob byte for byte, checks its
syntax with Bash and installs the complete family through the normal transaction. The source
receipt records each command's name, checkout-relative entry, Git mode and
SHA-256. Script bodies run when the user launches the installed commands.
Projects that require additional data files or private modules must package
those dependencies separately.

### Rust source provider selection

Local Bash Rust source builds check Cargo's selected workspace before compiling.
The workspace manifest and lockfile, each selected package manifest, and every
possible selected binary entry must be unchanged committed regular files within
the pinned checkout or one of its pinned submodules. Absolute paths outside that
source graph and linked entry files cannot provide an installed executable.
Harmless relative path normalization and spaces in committed entry filenames
remain supported.

Selection preserves explicit `source_package`, workspace default members, member
build directories and complete executable families. For a single executable
absent from the default members at a workspace root, the installer selects
the unique workspace member declaring that binary. Cargo resolves the selected
package's features and identifies the actual compiled provider. Set
`source_package` to disambiguate a name or to select a non-default member
when older Cargo metadata omits a virtual workspace's defaults. The final
artifact must match an admitted package, manifest and entry. A committed entry
may include code generated by its build script in `OUT_DIR`.

This checks executable-provider identity, not every input a compiler or build
script can read. Source installations remain unsigned local builds. The explicit
RCH delivery mode retains its separate, unattested remote-source contract.
Regenerate existing Bash installers to include the local provider checks. Run
the focused real Git/Cargo regression with:

```bash
bash scripts/tests/test_install_source_family.sh --cargo-source-providers-only
```

### Go source build tags

Use an explicit recipe selection when a Go executable or its dependencies need
build tags:

```yaml
language: go
binary_name: app
workspace_binaries: [app, helper]
source_go_tags: [cli, release]
```

`source_go_tags` is an optional array of at most 64 unique, case-sensitive
strings. Each tag is 1–128 ASCII characters and matches
`[A-Za-z0-9_][A-Za-z0-9_.]*`. Duplicates, commas, whitespace, shell expressions,
and option-shaped strings are rejected. Even an empty array requires explicit
`language: go`. Invalid policy stops generation before replacing an installer.

Generated Bash and Windows installers pass the same literal `-tags` selection
to both `go list` and `go build`, including every executable in a family. The
selection also applies to configured source subdirectories and committed Go
workspaces. Ambient `GOFLAGS` cannot supply or replace these tags. DSR leaves
Go's normal platform and automatic build constraints in effect and does not
infer a source selection from an arbitrary native build command.

Go source receipts record the requested ordered array in `go_tags`, with an
empty array when no tags are selected. This describes the requested selection,
not a complete list of all constraints satisfied by the compiler. Local and
remote source-based upgrade verification use the same recipe selection and
retain it in their source-build result. Generated installers have no end-user
tag override. Direct Bash callers of `install_source_build` may supply repeated
literal `--go-tag NAME` arguments under the same validation rules.

### Go source version stamping

Declare linker settings explicitly when Go executables expose their version and
commit through string variables. The selection applies to generated Bash and
Windows source installers and to every executable in the selected family:

```yaml
language: go
binary_name: app
workspace_binaries: [app, helper]
source_go_ldflags:
  - -s
  - -w
  - '-X=example.com/project/internal/version.Version=${version}'
  - '-X=example.com/project/internal/version.Commit=${commit}'
  - '-X=example.com/project/internal/version.Channel=source'
```

`source_go_ldflags` is an optional array of at most 64 linker words. Each
requested and resolved word is at most 1024 ASCII characters. Supported words
are `-s`, `-w` and `-X=package.Variable=value`. Repeated switches or assignments
to the same variable are rejected. Variables use a literal Go package path and
identifier; values may contain letters, digits and `._+:/@%=-`, or be empty.
Whitespace, quoting, control characters, shell expressions, unknown placeholders
and other linker switches are refused. Invalid policy cannot replace an existing
generated installer. Even an empty list requires explicit `language: go`.

Placeholders are resolved after source checkout is pinned and verified:

| Placeholder | Selected value |
| --- | --- |
| `${commit}` | Complete observed source commit SHA |
| `${version}` with an exact `refs/tags/...` selection | That tag, removing a leading `v` only when followed by a digit |
| `${version}` with `HEAD`, a branch, or a full SHA selection | `0.0.0-dev+<complete observed source commit SHA>` |

An explicit version fallback builds its requested tag. A stale-release source
upgrade builds the pinned newer commit and receives a development version; it
cannot inherit an earlier release's label or a caller's `VERSION` variable.
Nonnumeric tags such as `version-1` keep their exact spelling.

Resolved words become one literal `go build -ldflags` value. They compose with
`source_go_tags`, source subdirectories and committed Go workspaces. Ambient
`GOFLAGS` cannot override them. The recipe does not evaluate or infer settings
from an arbitrary native `build_cmd`.

Go's `-X` applies to string variables that are uninitialized or initialized with
constant string expressions. Choose the actual package and variable names;
selection receipts do not independently prove that an arbitrary symbol exists
or reports its value. Source receipts include `go_ldflags` and
`go_resolved_ldflags` when a nonempty selection was requested. Generated Bash
installers check both fields against the selected source identity before
installing. Source installs retain `signed_release:false`.

Generated installers have no end-user linker override. Direct Bash
`install_source_build` callers can pass repeated `--go-ldflag TOKEN` arguments
under the same validation rules. Focused genuine compiler regressions are:

```bash
bash scripts/tests/test_generated_workspace_installer.sh --go-ldflags-only
bash scripts/tests/test_install_source_windows.sh --go-ldflags-only
```

### Rust source features

Use the repository recipe to select Cargo features for both generated Bash and
Windows source installers:

```yaml
language: rust
binary_name: app
workspace_binaries: [app, helper]
source_features: [cli, worker/service]
source_no_default_features: true
```

`source_features` is an optional array of at most 64 unique strings. Each string
is 1–128 ASCII characters and follows
`[A-Za-z0-9_][A-Za-z0-9_.+-]*`, optionally followed by one `/` and another name
with the same grammar. A selector such as `worker/service` enables the `service`
feature of the `worker` package. Commas, whitespace, shell expressions and
option-shaped strings are not accepted. `source_no_default_features` is an
optional Boolean, not a quoted string. Both settings require `language: rust`,
even when the list is empty or the Boolean is false. Invalid policy stops
generation before it can replace an existing installer.

Each selection becomes a separate literal `--features` argument. A true
`source_no_default_features` adds `--no-default-features`; absent settings use
Cargo's normal defaults. This does not disable features enabled by dependencies.
DSR does not enable all features automatically or infer features from binary
names. Configure the features needed by every selected binary's
`required-features`; a missing feature or unknown selector fails the complete
build and leaves the previous installed family intact.

Both engines leave feature resolution to the selected `cargo build` invocation;
their nonresolving metadata queries describe declared providers without applying
package-specific build features. Both source engines retain the exact requested array in `cargo_features` and the Boolean in
`cargo_no_default_features` in the local-build receipt. These fields describe
the requested Cargo selection, not a complete resolved dependency feature graph.
Generated installers embed this policy; they do not accept an end-user feature
override. Direct Bash callers of `install_source_build` can supply repeated
`--feature NAME` arguments and `--no-default-features` under the same validation
rules, before source acquisition or compiler execution.

### RCH-delivered Rust source executables

The Bash source installer can consume the POSIX RCH Cargo JSON delivery mode
when the caller explicitly selects both of its controls:

```bash
RCH_CARGO_JSON_STDOUT=1 RCH_REQUIRE_REMOTE=1 \
  bash ./install.sh --from-source --source-ref refs/tags/v1.2.3
```

This mode requires the `rch` client, Python 3 and `b3sum`, in addition to the
ordinary Rust source-build dependencies. `RCH_REQUIRE_REMOTE` must be `1`.
The installer invokes `rch exec --require-remote -- cargo build ...` directly;
it does not depend on a managed Cargo shim. The explicit command-line policy
prevents a forced-local or disabled RCH configuration from compiling locally.
Worker selection and admission remain RCH's responsibility, and an unavailable
client or refused execution stops the source install without local fallback.

The local Rust host probe must already be usable: this mode does not bootstrap
a local toolchain, even when `--install-toolchain` permits one. Named Cargo JSON
delivery stays enabled through `RCH_CARGO_JSON_STDOUT=1`; the client must support
that delivery contract and `exec --require-remote`. Ordinary source builds keep
their existing toolchain and Cargo output selection and acquire no RCH, Python
or BLAKE3 dependency from this feature.

RCH delivers selected executables into an invocation-private directory beneath
the requested Cargo target root. Before dispatch, the installer runs local
Cargo metadata to select executable providers and verifies the workspace lockfile,
package manifests and entry files against the pinned checkout. Compilation takes
place on the worker. The installer verifies the complete family against one shared
wrapper, build and delivery receipt before returning any executable paths.
Each selected record must match its retained original worker record. Its projected
manifest and source entry must identify a preselected provider for that executable.
The retained compiler stdout,
complete stderr and delivered executables must match their BLAKE3 bindings;
missing, changed, linked, ambiguous or unsuccessful evidence refuses the build.
Only files in the selected private delivery directory are eligible. Verified
executables are copied into the installer's own private output directory, then
pass through the existing source receipt and complete-family installation
transaction.

Retained RCH receipt paths must have concrete directory ancestors. If the RCH
state directory is reached through a symlink, configure `RCH_STATE_HOME` with
its physical path before invoking this mode.

The source receipt includes `rch_delivery` and explicitly records
`compiler_identity_attested: false` and `source_content_attested: false`. Its
compiler description identifies remote delivery; the local Rust probe is
retained separately. These observations bind delivered bytes to the selected
RCH invocation. The strict DSR native release backend has additional compiler,
SDK and source attestation requirements and remains a separate execution path.
The installed result keeps `signed_release: false`, and ordinary source-code
execution consent is still required.

### Pinned Git submodules in Bash source builds

Newly generated Bash installers can build repositories with recursive Git
submodules. The commit stored in each parent gitlink is authoritative, including
when the child's default branch has advanced. Each child is fetched into its own
detached checkout through the same selected GitHub account as the root source.
No custom submodule update command is executed.

Committed `.gitmodules` declarations must match the pinned child paths exactly.
The supported repository forms are:

| URL form | Repository selected |
| --- | --- |
| `https://github.com/OWNER/REPO.git` | The named GitHub repository |
| `../REPO.git` | A repository under the parent's owner |
| `../../OWNER/REPO.git` | The named GitHub owner and repository |

The `.git` suffix is optional. Other protocols or hosts, credential-bearing
URLs, traversal, linked paths, duplicate declarations and unavailable pinned
commits are refused before any compiler work. Child branch and ignore settings
cannot change the pin or suppress verification. The existing fetch timeout
covers the whole recursive request, with limits of 16 child levels, 256 total
repositories and 100000 tracked entries.

`source_subdir` can select a module inside a child or grandchild. Go workspaces
and local replacements, and Bun workspace manifests, resolve committed metadata
through the owning pinned repository. Successful source receipts contain a
`submodules` array with each child's root-relative `path`, canonical `repository`
and `source_commit`. The top-level `source_commit` remains the root pin.

Before and after compilation, the engine checks each repository's HEAD and
staged identity and fingerprints its actual tracked file bytes, executable
state and literal symlink targets. Initial admission also authenticates each
file against its pinned Git blob and refuses untracked files, including ignored
compiler inputs, even when Git is configured to ignore filename case. Normal
Git text/encoding conversion and canonical identity expansion remain valid:
the actual bytes must match a forward checkout of the pinned blob without
external filters. Reverse normalization cannot hide different contents. Literal
symlink targets and regular link stubs must match their original blob exactly.
It keeps the initial digest in the caller
shell, compares raw bytes without clean filters or stat-cache shortcuts, and
pins the verification Git directory and worktree explicitly. This detects the
reproduced Git worktree/filter concealment cases while retaining legitimate
CRLF checkouts and untracked compiler outputs. Git's `core.symlinks=false`
representation of a tracked link as a regular target-text file is preserved;
changing its bytes or switching its file kind still invalidates the result.
It does not sandbox build code
or prove that source was never temporarily changed during compilation.

The current source engine applies `--source-timeout` separately to each complete
verification pass, including its Git reads and file hashing, as well as to source
acquisition and compiler commands. A deadline or failed verification stops before
source receipt publication or installation. Diagnostics are retained in
`verify-initial.log` and `verify-final.log` beneath the private source-build
directory; successful command diagnostics do not become part of the source
fingerprint. This deadline behavior is included in newly generated Bash installers.
Checked-in clients require regeneration to acquire the updated verification path.

This feature applies to newly generated Bash installers and the checked-in
`bv`, `cass`, and `ntm` clients. Those clients were regenerated through the public
generator while preserving their repository identities, naming and platform
policies, source selections, and original bundled skill contents. Newly generated
PowerShell installers support the recursive source path described below.

The shipped-client regression executes the actual `bv` and `ntm` entrypoints
against local Git repositories with pinned child and grandchild modules. It
compiles and runs genuine Go binaries, checks the complete recursive source
receipts against installed bytes, and verifies that invalid freshness responses
retain the verified release. All three shipped scripts are checked for their
exact embedded engine and original public policies and skill contents. The
`cass` Rust source compiler and live GitHub delivery are not qualified by this
Go fixture.

```bash
bash scripts/tests/test_install_source_submodules.sh --shipped-only
```

The acquisition/admission regression can run with Git, jq and cmp, including
real checkout filters, ignored source injection and CRLF filenames:

```bash
bash scripts/tests/test_install_source_submodules.sh --admission-only
```

### Pinned Git submodules in Windows source builds

Newly generated PowerShell installers accept recursive Git submodules through
the existing `-FromSource` and explicitly consented source-fallback paths. A
configured `source_subdir` may be inside a child or grandchild repository. The
complete regular-file inventory is available to the existing Rust, Go and Bun
source resolvers, including committed Go local replacements and workspace
members inside children.

Each child is fetched at its parent's exact gitlink commit into an independent
Git directory. The same selected account is scoped separately to each canonical
GitHub repository. The supported HTTPS and relative URL forms are the same as
the table above. Declarations are parsed directly from the committed
`.gitmodules` blob without following includes or executing update commands.
Missing, repeated, case-colliding, escaping and unmatched declarations refuse
the build; an unavailable child commit cannot retry its default branch.

Tracked file links such as `CLAUDE.md -> AGENTS.md` are materialized as regular
copies without Windows symlink privileges. A relative link must select an
exact-case regular tracked file in the same repository. Absolute or escaping
targets, Git administration paths, directory links, link chains, cycles and
missing referents are refused. A link cannot enter another submodule, even
temporarily before `..`, or escape a child into its parent repository. Actual
filesystem symlinks and reparse points remain refused.

The installer authenticates the original literal link blob and the referent
against the pinned Git tree before copying. Supported Git checkout conversions,
including committed line-ending rules, are verified against Git's converted
blob output without executing external filters as verification. The receipt
adds `materialized_symlinks` records containing `path`, `git_blob`, `link_target`,
`referent_path`, `referent_git_blob`, `sha256` and `size_bytes`; paths are relative
to the root checkout and the hash and size describe the actual copied bytes.

The acquisition graph is limited to 16 child levels, 256 repositories including
the root, and 100000 tracked entries. One `-SourceTimeout` deadline covers all
recursive acquisition commands; each later compiler command retains its existing
deadline. Before and after compilation, every repository must retain its pinned
HEAD and staged tree, including gitlink identities and file modes. The installer
also compares the actual bytes of every tracked regular file across the graph,
including each materialized link and referent, and retains the original link
text independently of the working copy and index. These checks use explicit
Git directory, worktree, index and object-directory bindings.
The source receipt adds the root-relative `submodules` inventory shown above.
These checks preserve the ordinary PE validation and complete-family
installation, rollback and recovery behavior; they do not sandbox build code.

The focused regression invokes the public generator and source installer with
real Git repositories and genuine Go compilation of Windows x64/ARM64 families:

```bash
bash scripts/tests/test_install_source_windows.sh --submodules-only
bash scripts/tests/test_install_source_windows.sh --symlinks-only
```

Its local Git transport and portable PowerShell host adapters make this a source
and transaction regression, not native Windows filesystem or live GitHub
transport qualification. Existing generated clients gain this support when
regenerated through `dsr installer generate TOOL --shell powershell`.

### Committed Go workspaces

Bash and native Windows source installers support tools whose commands depend on sibling
modules through a committed `go.work`. Starting at `source_subdir`, the installer
selects the nearest `go.work` within the fetched repository. A workspace outside
that checkout, including the caller's `GOWORK`, cannot select source inputs.
Without a selected workfile, the installer searches upwards from `source_subdir`
to the checkout root for the nearest `go.mod`. For example, a tool can use
`source_subdir: project/cmd/app` when its module lives in `project/go.mod`.
The build runs from the configured package directory. The selected module
directory supplies the base for local replacements and the module vendor tree.
The manifest must be a committed regular file. The source receipt records its
repository-relative directory and manifest digest under `source.go_module`.

For example, this repository layout needs no `replace` directives in the
application's `go.mod`:

```text
go.work                 # use (./app ./shared)
app/go.mod
app/cmd/app/main.go      # imports the shared module
app/cmd/helper/main.go
shared/go.mod
shared/shared.go
```

Use `source_subdir: app` and `workspace_binaries: [app, helper]`. A repository
root containing only `go.work` is supported as well: `use ./cmd/app` and
`use ./cmd/helper` can select separate command modules with the ordinary
`cmd/<binary>` entry selection. The workfile and every selected module's
`go.mod` must be committed regular files. Relative sibling paths such as
`../shared` are accepted when their entire path stays inside the fetched
checkout; outside paths and symlink traversal are refused before package
resolution or compilation.

The installed Go toolchain parses the workspace and module files. Workspace
`replace` directives take precedence over module directives. Active local
replacements must resolve to committed modules inside the same checkout;
replacement dependencies do not contribute their own `replace` directives.
This follows Go's [workspace and replacement rules](https://go.dev/ref/mod#workspaces)
without fetching another local checkout or running `go work sync`.
An outside-root wildcard replacement is still refused when only some of its
versions are overridden by the workfile: the installer does not infer that all
other versions are unreachable. Remove that local rule or override its complete
selection in `go.work`.

Workspace builds use `-mod=readonly`, or `-mod=vendor` when the workspace root
contains a committed `vendor/modules.txt` marked as a workspace inventory by Go.
A legacy single-module vendor inventory and a member module's own vendor
directory do not select workspace vendoring. In vendor mode, replacement
dependencies come from the committed vendor tree; their original local
directories need not exist or lie inside the checkout because Go does not read
them. The main workspace modules still require committed, in-checkout files.
Ambient `GO111MODULE`, `GOWORK`,
`GOFLAGS`, and persisted Go configuration cannot override this selection, and
`GOTOOLCHAIN=local` prevents an implicit compiler download.

On a machine without Go, Bash installers can build these workspaces with the
existing `--from-source --install-toolchain` consent. The private bootstrap reads
compiler requirements from the same committed workfile, including when the
workspace root has no `go.mod` or a member module specifies an older Go version.
It then uses the installed compiler to parse and validate the complete workspace
before resolving packages or building any executable.

Successful source receipts add `go_workspace`, containing the checkout-relative
workfile path and SHA-256, each main module's path, module identity and `go.mod`
SHA-256, active local replacement identities, and the vendor selection. A
vendored workspace also records `vendor_modules_sha256` for its inventory. The
existing source-commit, complete-family, output-hash and tracked-input checks
still apply. A successful compiler exit cannot publish a receipt after a
tracked workspace or module file changes.

The focused regression builds and executes a real offline Go executable family:

```bash
bash scripts/tests/test_install_source.sh --go-workspaces-only
```

The generated PowerShell installer has matching Go workspace coverage, including
genuine Windows x64 and ARM64 PE compilation and the complete installation
transaction:

```bash
bash scripts/tests/test_install_source_windows.sh --go-workspace-only
```

That portable caller fixture uses PowerShell, real Git and Go, and local
transport. It does not claim native Windows filesystem, ACL or process testing.
Pass `--workspace-baseline-project /path/to/earlier/checkout` to exercise the same
committed sibling source through an earlier generated installer.

It covers ancestor and nested workfiles, moduleless roots, local replacement
precedence, self-contained workspace vendoring, Git line-ending conversion,
inherited environment overrides, empty checksum files, and refused outside,
missing or linked modules. The optional
`DSR_TEST_INSTALL_SOURCE_MODULE` selects an earlier source engine for the same
before/after fixture; it does not replace the Git parser or compiler.

For Bun and TypeScript, each companion requires its exact name in the selected
project's `package.json` `bin` object:

```json
{
  "bin": {
    "app": "src/cli.ts",
    "app-helper": "src/helper.ts",
    "app-worker": "src/worker.ts"
  }
}
```

An explicit `source_entry` overrides only the primary. A scalar `bin` string
also selects only the primary and cannot supply companion roles. Every selected
entry must be a regular file inside the pinned project, with no symlink path
components. After resolving the complete family, DSR runs one
`bun install --frozen-lockfile` and then compiles each member separately. A
committed `bun.lock` or `bun.lockb` remains mandatory. Rust continues to select
the complete family through Cargo and verify each resolved executable provider.

Go and Bun payloads are kept in a separate `output/bin` directory, so an
executable named `compiler.log` cannot overwrite retained compiler evidence.
Every compiler command retains its own diagnostics and timeout. The receipt
binds all selected executable names, hashes and sizes to the pinned source
commit, and explicitly marks the result as locally built rather than a signed
release. Missing entries, invalid providers, a failed member, or source drift
prevent a success receipt and leave the installed family unchanged. Successful
families use the same verified installation transaction and directory lock as
release archives.

The focused integration executes genuine Go and, when installed, Bun compilers
through the public generator and standalone installer:

```bash
bash scripts/tests/test_generated_workspace_installer.sh --go-bun-source-only
```

It checks complete executable receipts, primary overrides, platform subsets,
dependency locking, missing and unsafe providers, later compiler failure,
tag-pinned fallback, and refusal to fall back after a failed release checksum.
The Bun cases explicitly report a skip when the real Bun compiler is absent.

## Optional source toolchain bootstrap

Generated installers can build a pinned source revision with `--from-source`,
or fall back to source when release discovery/download is unavailable with
`--allow-source-build`. Both options explicitly authorize execution of repository
and dependency build code. A failed release checksum or signature remains fatal;
source fallback cannot bypass artifact verification.

On Linux, source fallback also covers a known native libc with no compatible
configured release target. For example, a GNU-only release installer can build
natively on a musl host when `--allow-source-build` is present. It still resolves
the selected version first: an explicit or discovered release version builds
that exact tag; unavailable latest-release discovery follows the existing
default-branch policy. No release payload for another ABI is downloaded.
Installation still refuses before discovery when source consent is absent,
libc is unknown, or an explicit `--libc` request cannot be satisfied. An
unsupported host also remains an error.

An explicit `--libc` selection also remains binding for source installation.
The source engine builds natively: `--from-source --libc musl` on a GNU host
refuses before fetching or compiling, as does an unavailable musl release that
would otherwise fall back to a GNU source build. A matching native libc permits
the source build; unidentified native libc and non-Linux source hosts refuse
the explicit option. Release downloads retain their existing variant selection.

The focused regression adapts libc discovery while using real local Git tags,
Go compilation and installed executables. It is also included in the full
generated-source installer suite:

```bash
bash scripts/tests/test_generated_installer_source.sh --libc-source-fallback-only
```

Use **`--install-toolchain`** to prepare a private compiler when the required
compiler is missing or the installed compiler cannot satisfy the source requirements.

```bash
# Build this release tag, preparing a compiler only if required.
bash install.sh --from-source --version v1.2.3 --install-toolchain

# Prefer a verified release; permit source fallback and private compiler setup.
bash install.sh --allow-source-build --install-toolchain
```

`--install-toolchain` requires one of those source-consent options. `--yes` alone
does not authorize source execution or compiler setup. The option does not force
source compilation when a verified release is usable, and cannot be combined
with source modes that require offline operation or signed release artifacts.

For callers that source `src/toolchain_detect.sh`, `toolchain_ensure LANGUAGE`
only checks availability and the minimum version. Go and Rustup probes disable
implicit compiler downloads. The global `toolchain_install` function and
`toolchain_ensure --install` option have been removed. To prepare a compiler
for one source build, use the installer options above. The source build driver
calls `toolchain_bootstrap` with the selected source tree and a new private
directory after checking consent.

Bootstrap supports Linux and macOS on amd64 and arm64. Source builds require
Bash 4+, Git, jq, ps and SHA-256 tooling; compiler acquisition additionally needs
curl, Go extraction needs tar, and Bun extraction needs unzip. System linkers and
project-specific native dependencies must already be available. The installer
does not install operating-system packages.

Compiler selection comes from the selected source tree:

| Language | Selection |
|----------|-----------|
| Go | Requirements come from the nearest committed `go.work` within the fetched checkout, or the selected module's `go.mod` when no workspace applies. The higher of a numeric `toolchain` preference and the mandatory `go` version selects the compiler. An omitted `go` directive means 1.18 for `go.work` and 1.16 for `go.mod`, following Go's defaults. An exact patch stays exact, while `X.Y` selects the newest stable patch in that minor. Unsupported or unavailable requirements fail. |
| Rust | The nearest committed toolchain file inside the pinned checkout selects the compiler; legacy `rust-toolchain` takes precedence over `rust-toolchain.toml` in the same directory. Without one, private installation selects stable. The selected executable providers' declared `rust-version`, including workspace inheritance, sets the minimum supported version. Ambient parent files are not adopted as project requirements. |
| Bun / TypeScript | An exact numeric `packageManager: bun@X.Y.Z` is honored; otherwise an exact numeric `engines.bun` can pin the version. A declared range selects the newest compatible stable official release from a bounded inventory; recipes without an engine requirement use the latest stable release. Unsupported pins, incomplete discovery and unsatisfied ranges fail. |

Every Go source build probes an existing compiler
with automatic Go toolchain downloads disabled, outside any ambient workspace
or user Go environment file. Its released version must meet the selected
committed `go` requirement and any numeric `toolchain` preference. A compatible
compiler remains in use, including one newer than the preference; the installer
does not download a downgrade. An older, unavailable or unidentifiable Go
compiler selects the same verified private bootstrap used when Go is absent
only when `--install-toolchain` authorizes it.
A numeric `toolchain` preference older than the file's `go` requirement cannot
lower that mandatory requirement. This is a compiler-selection safeguard; Go
still validates the complete module or workspace and can reject it. Malformed
or duplicate version directives are refused before downloading anything. A probe
timeout or interruption is terminal.

Without `--install-toolchain`, an incompatible installed compiler returns
dependency failure (3) before package resolution or compilation. Malformed
directives return invalid configuration (4) before the compiler probe. The
selected committed workfile governs workspace compiler admission, even when a
member module declares a different toolchain preference. Global Go
executables, homes and profiles remain untouched even when a private compiler
is selected.

For Bun and TypeScript, every source build checks the installed Bun against
the exact `packageManager` pin and any `engines.bun` range in the selected
dependency root's `package.json`, including builds without `--install-toolchain`.
A matching Bun stays in use. Without provisioning consent, a mismatch returns
dependency exit 3 before installing dependencies or compiling and explains how
to select a compatible compiler. With consent, a mismatch selects the
checksum-verified private distribution, including when a workspace needs an
older Bun than the host. A cancelled or timed-out probe stops before any download.

The Bash installer admits the same stable numeric Bun requirement syntax as
the Windows installer: exact or partial versions, wildcards, comparisons,
caret/tilde ranges, space-separated intersections, `||` alternatives and numeric
hyphen ranges. Version components cannot have leading zeroes and are limited
to nine digits. `engines.bun` is limited to 1,024 characters and `packageManager`
to 256. Unsupported or malformed requirements return configuration exit 4
before any compiler probe or distribution request. This validation is needed
because Bun can treat malformed ranges as unconstrained wildcards. Bun's own
predicate still checks semantic compatibility after syntax admission. Private
provisioning uses the same bounded compatible-release discovery described above
for Windows: exact pins bypass discovery, while ranged requirements can select
an older stable compiler without changing the installed Bun. A compiler is
activated only after the existing checksum, version and semantic range checks.

The generated-installer regression uses a real Bun compiler and pinned Git
workspace, installs both executable family members, and verifies that rejected
requirements preserve the previous installation:

```bash
bash scripts/tests/test_generated_installer_source.sh --bun-requirements-only
```

Ordinary Rust source builds check compiler availability, the committed toolchain
selector and the declared minimum version of the packages that supply the
selected executables, with or without `--install-toolchain`. Bounded, locked,
offline Cargo metadata resolves workspace inheritance and uses the same
provider selection and committed-source admission as compilation. An unrelated
workspace member's higher minimum does not force an upgrade. This check covers
declared selected-provider requirements; Cargo still validates dependencies and
the complete build.

An exact released pin must match exactly, including when the host compiler is
newer. Named or dated channels use Rustup's installed compiler selection with
automatic installation disabled. A missing or incompatible compiler, or an old
Cargo that cannot read the selected metadata, permits one verified private
bootstrap only with explicit `--install-toolchain` consent. Without that opt-in,
an incompatible compiler returns dependency failure before repository build
scripts or compilation run. Existing compatible compilers are reused. A
committed selector outranks an ambient `RUSTUP_TOOLCHAIN` override only within
this source attempt; the caller's environment remains unchanged. Additional
component/target requests and unsupported toolchain TOML are delegated to
private Rustup and also require the opt-in. Ambiguous duplicate keys and
uncommitted or linked controlling files are refused. The private compiler must
pass the same source and version checks before compilation; a successful
download alone is insufficient. Probe timeout or interruption stops before
acquisition. Explicit RCH delivery retains its separate remote compiler contract.

The focused regression uses genuine Git, Cargo, Rust and executable families to
cover compatible and incompatible pins, inherited provider minimum versions,
malformed selectors, caller environment preservation and refusal of unauthorized
compiler acquisition:

```bash
bash scripts/tests/test_install_source_family.sh --rust-requirements-only
```

Downloads use official HTTPS endpoints and verified SHA-256 metadata before
execution. Go also verifies the advertised archive size and admits only regular
files/directories under its expected archive root. Rust verifies rustup-init and
then uses Rustup's official distribution handling. Bun verifies the selected
archive against the official release checksum inventory; its optional PGP
signature is not verified by this bootstrap. These checks trust the official
HTTPS metadata source and do not turn a local source build into a signed release.

The compiler, downloads and language homes stay under the new private build
directory. Profiles, global compiler homes and system installation prefixes are
not modified. Bootstrap uses the same per-command timeout and process-group
supervision as source compilation. Failures retain diagnostics and cannot replace
an installed application; successful temporary state follows the installer's
existing cleanup policy. Source code execution is not sandboxed.

Private Rust provisioning clears inherited Rustup mode, tracing, configuration
and recursion overrides before invoking its verified manager. Its Unix fallback
settings are an empty regular TOML file inside the attempt, alongside private
Cargo and Rustup homes and explicit official distribution roots. The same policy
is applied again when the source installer activates the returned compiler, so
ambient overrides cannot reappear across the supervised bootstrap boundary.
Compatible existing compilers retain their existing selection policy.

Rustup self-update is disabled in the private settings and each toolchain install
uses `--no-self-update`. The installed manager must match the SHA-256-verified
download before it is used and after compiler installation and version probes.
A changed manager fails before successful bootstrap evidence is issued. These
checks preserve the verified manager identity; they do not add an independent
signature over upstream distribution metadata.

Successful source receipts include a `toolchain` object when bootstrap was used,
recording the compiler version, platform, distribution URL and verified hash.
Temporary compiler paths are excluded from the public source receipt.

The shared sourced API uses a separate explicit consent argument:

```bash
source src/install_source.sh
install_source_build owner/repo refs/tags/v1.2.3 go app ./new-build \
  --allow-build --install-toolchain --timeout 3600
```

The workspace bootstrap regression runs the generated installer both with no Go
on PATH and with an explicitly simulated older compiler. It extracts a genuine
distribution, builds the pinned workspace, then executes and verifies the
installed family. Only distribution delivery and the old compiler probe are
adapted; the private compiler and generated programs are real. It has its own
test entrypoint so cold compiler setup retains the ordinary per-file deadline:

```bash
bash scripts/tests/test_generated_installer_workspace_bootstrap.sh
```

Set `DSR_TEST_GO_ARCHIVE` to reuse a matching genuine Go distribution archive;
otherwise the fixture packages the installed Go runtime. `DSR_TEST_ROOT` can
select a frozen earlier checkout for the same caller's before/after comparison.

## Repository-bound release caches

Use `--release-tag 1.2.3` in Bash or `-ReleaseTag 1.2.3` in PowerShell when the
repository publishes the literal tag `1.2.3`. The same selector reopens its
verified cache offline. The existing `--version 1.2.3` and `-Version 1.2.3`
shorthands select `v1.2.3`. Both tags can coexist and carry different binaries
under the same asset filename.

Ordinary installers reuse a cached release only for the same configured tool,
repository, exact release tag, platform/compiler variant, archive format and
literal asset name. A checksum sidecar authenticates the cached bytes against
that sidecar; it cannot establish which repository originally supplied them.
Keeping these identities in separate cache paths prevents another repository
with the same tool name and version from supplying a cache hit. Changing an
exact asset name within the same release also selects a separate cache entry.
Each asset owns its payload and sidecars in a separate directory, including
when a literal payload name ends in `.sha256` or `.minisig`.

Verified archives and their checksum/signature evidence remain reusable with
`--offline --version TAG`. Different repositories and asset names can share
`--cache-dir` without replacing each other's entries. Every reuse still checks
the actual payload checksum and the configured Minisign policy, and a failed
integrity check remains terminal rather than triggering a different download.

Older tool/version/platform-only caches are retained but are not automatically
adopted because they do not record this origin selection. An online install
populates the bound cache; a subsequent offline install reuses it. An explicit
`--offline ARCHIVE` remains an independent local selection and requires its
matching checksum evidence and any configured signature.

The focused regression runs actual generated installers against distinct
archive bytes with a shared cache; only the remote transport is a fixture:

```bash
bash scripts/tests/test_generated_installer_integrity.sh --cache-identity-only
```

## Installation transactions and concurrent installers

Generated ordinary installers serialize changes to each installation directory.
They acquire a private `.dsr-install.lock` directory before checking overwrite
permission or backing up installed executables, and hold it through staging,
replacement, final verification, and any rollback. Release installation and
explicit source installation use the same transaction. Two tools sharing a
companion executable use the same directory lock, including when callers reach
that directory through different symlink paths. Independent installation
directories can proceed concurrently.

A competing installer fails with an actionable busy/retry message and leaves the
existing family unchanged. `--yes` authorizes replacement of executables; it does
not override an active installation lock. The lock uses atomic directory creation
on Linux, macOS, and FreeBSD, without requiring `flock` or Python on the installing
machine. Its owner record and directory identities are checked before cleanup,
which removes only the owning transaction's metadata and empty lock directory.

Normal completion, overwrite refusal, installation failure, and handled
interruptions release the lock after restoration finishes. If restoration fails,
the installer retains its recovery files and lock for inspection. A process
killed with an uncatchable signal or a machine interrupted during installation
can also leave a lock behind. Inspect the owner record and the installation
before manually removing an abandoned lock; installers never steal locks based
on their age or a possibly reused process ID. Unexpected lock replacement fails
closed and does not remove the replacement's resources.

This coordinates cooperating installers; it is not a transaction against
arbitrary same-user or privileged filesystem writers or a power-loss guarantee.
The focused regression uses real generated installers, checksum verification,
real filesystem renames and a signal to the public installer process:

```bash
bash scripts/tests/test_generated_installer_transactions.sh
```

## Publication, failure and concurrent generation

Generation validates the tool identifier before constructing configuration
paths and the configured tool/repository/binary identities before rendering.
It observes the selected output ancestry and any existing `install.sh` before
rendering starts. It then renders the complete installer in memory and checks
its Bash syntax without executing it. Rendering, help-text and skill-archive
failures stop generation; they cannot publish a truncated or incomplete script.

A POSIX Python 3 publisher stages the candidate on the destination filesystem,
checks the observed file and directory identities again, and activates it with
one atomic replacement. Existing readers retain the old complete inode; new
readers see the complete replacement. The published mode is `0755`.
An identical, already-executable installer is retained without changing its
inode, timestamps or history. ShellCheck, when installed, remains an advisory
check; Bash syntax validation is mandatory before publication.

Every output path component must be a real directory, not a symbolic link.
Relative roots, spaces, `.` and missing parents are supported; `..` components
are refused. Use a physical path for deliberately symlinked locations, such as
macOS temporary-directory aliases. A linked, hardlinked, directory or special
file at the `install.sh` destination is refused without following or modifying
its target. These rules also apply to the publisher's lock file.

The persistent `.install-gen.lock` serializes cooperating publishers. It is
released by the kernel when a process exits; do not delete it to recover a
failed invocation. Concurrent generators that observed the same prior version
cannot silently overwrite each other: a changed output/ancestry or busy lock
returns a conflict (exit 2). Regenerate against the current state after inspecting
that conflict. Do not reuse a private output-observation token to authorize a
later unrelated generation.

Each changed publication retains `.install-gen.<unique-id>/` under the tool's
output directory. It contains the original observation and candidate digest in
`selection.json`, a private byte-for-byte `previous.sh` when a prior installer
existed, and `completed.json` after successful publication. An interrupted or
failed staging write can leave `candidate.sh` there. Generation does not delete
this history or roll it back automatically. The original mode is recorded in
`selection.json`; the backup is deliberately stored privately as `0600`.
These runtime files are ignored by the repository's Git rules. Distribute the
selected `install.sh`, not a recursive copy of its private history directory.

A failure before replacement leaves the existing installer unchanged. A failure
after replacement, including failure to persist completion evidence, returns
nonzero and explicitly reports that replacement already occurred. It does not
claim rollback or overwrite an externally changed file to manufacture success.
An identical retry rechecks the actual installed bytes rather than inferring
completion from a previous receipt.

This is atomic local publication, not a filesystem power-loss durability
promise or a sandbox against a malicious privileged/same-user writer. Directory
handles prevent symlink redirection and repeated observations reject detected
changes; observations and replacement are not an atomic compare-and-swap with
arbitrary writers that ignore the lock. Generated content is bounded to 64 MiB,
and each syntax-validation subprocess is bounded to 30 seconds. This dependency
is on the generator host; the ordinary generated release installer has no new
Python requirement. No download, installation or compiler runs during generation.

## Regression coverage

```bash
bash scripts/tests/test_install_gen_publication.sh
bash scripts/tests/test_install_gen_identity.sh
```

The publication suite uses the complete generator, simple YAML configuration,
real POSIX files, locks, processes and an actual kernel file-size limit. Controlled
renderer barriers exercise competing writers and edits during rendering. A
clearly labelled interpreter-boundary adapter applies the write limit only after
Bash has delivered its here-document, so the test reaches the real staging write.
Generated scripts are syntax-checked, and only their `--help` path is executed.
All test files and failed-generation evidence are retained.

The optional identity-suite `--parser-fixture` adds typed-parser transport checks
using PyYAML; it does not qualify native yq interoperability. These focused
checks do not qualify a public installer, Windows generation, live downloads,
GNU/musl acquisition, or native builds. The checked-in `bv`, `cass`, and `ntm`
clients have separate shipped-entrypoint coverage in the `--shipped-only`
regression above.
