# Native Windows tests exercise real CreateProcess/JobObject custody. On other
# PowerShell 7.4+ hosts only the platform observation is explicitly substituted;
# that portable lane does not qualify Windows process or filesystem behavior.
param([switch]$RequireNative, [switch]$RequireCompilers, [switch]$GoTagsOnly, [switch]$GoFamilyOnly)
$ErrorActionPreference = 'Stop'
$root = [IO.Path]::GetFullPath([IO.Path]::Combine($PSScriptRoot, '..', '..'))
. ([IO.Path]::Combine($root, 'src', 'upgrade_verify_windows.ps1'))
$actualPlatform = Get-DsrUpgradePlatform
$native = [OperatingSystem]::IsWindows()
if ($RequireNative -and -not $native) { throw 'This qualification requires native Windows' }
if ($PSVersionTable.PSVersion -lt [version]'7.4') { throw 'PowerShell 7.4 or newer is required' }
if (-not $native) {
    function Get-DsrUpgradePlatform { return 'windows/amd64' }
    Write-Host 'Portable protocol tests: Windows platform observation is an explicit fixture.'
}
$platform = Get-DsrUpgradePlatform
$work = [IO.Path]::Combine([IO.Path]::GetTempPath(), 'dsr-upgrade-windows-tests-' + [Guid]::NewGuid().ToString('N'))
$null = [IO.Directory]::CreateDirectory($work)
$script:passed = 0
$script:skipped = 0
$expected = '2.4.1-rc.2+build.7'
$pwsh = (Get-Command pwsh -CommandType Application -ErrorAction Stop).Source
$environmentNames = @('DSR_TEST_UPGRADE_CALLS', 'DSR_TEST_UPGRADE_CHILD', 'DSR_TEST_UPGRADE_PID',
    'DSR_TEST_UPGRADE_LATE', 'DSR_TEST_UPGRADE_PROGRAM', 'DSR_TEST_UPGRADE_SOURCE_CALLS',
    'DSR_TEST_BUN_CALLS', 'DSR_TEST_BUN_INSTALLS', 'DSR_TEST_BUN_PREPARE', 'NODE_OPTIONS', 'BUN_OPTIONS',
    'GOOS', 'GOARCH', 'GOFLAGS', 'GOWORK', 'GOENV', 'GOTOOLCHAIN', 'CARGO_NET_OFFLINE',
    'CARGO_BUILD_TARGET', 'RCH_REQUIRE_REMOTE')
$savedEnvironment = @{}
foreach ($name in $environmentNames) { $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name) }
$env:DSR_TEST_UPGRADE_CALLS = [IO.Path]::Combine($work, 'calls.jsonl')
$env:DSR_TEST_UPGRADE_CHILD = [IO.Path]::Combine($work, 'child.ps1')
$env:DSR_TEST_UPGRADE_PID = [IO.Path]::Combine($work, 'child.pid')
$env:DSR_TEST_UPGRADE_LATE = [IO.Path]::Combine($work, 'child.late')
$env:DSR_TEST_UPGRADE_PROGRAM = $pwsh
$env:DSR_TEST_UPGRADE_SOURCE_CALLS = [IO.Path]::Combine($work, 'source.calls')
$env:RCH_REQUIRE_REMOTE = '0'
$fixture = [IO.Path]::Combine($work, 'updater with spaces.ps1')
$fixtureText = @'
$ErrorActionPreference = 'Stop'
[IO.File]::AppendAllText($env:DSR_TEST_UPGRADE_CALLS, (ConvertTo-Json -InputObject @($args) -Compress) + [Environment]::NewLine)
switch ($args[0]) {
    'ok' { [Console]::Out.WriteLine('Latest version: v2.4.1-rc.2+build.7') }
    'mismatch' { [Console]::Out.WriteLine('Latest version: 2.4.0') }
    'conflict' { [Console]::Out.WriteLine('Latest: 2.4.0'); [Console]::Out.WriteLine('Latest version: v2.4.1-rc.2+build.7') }
    'transition' { [Console]::Out.WriteLine('Update available from v1.0.0 to v2.4.1-rc.2+build.7') }
    'missing' {
        [Console]::Out.WriteLine('Latest version: v2.4.1-rc.2+build.7')
        [Console]::Out.WriteLine('Found update')
        [Console]::Error.WriteLine('No suitable release asset')
    }
    'failure' { [Console]::Out.WriteLine('Latest version: v2.4.1-rc.2+build.7'); exit 7 }
    'cancel' { exit 143 }
    'timeout' { [Console]::Out.WriteLine('Latest version: v2.4.1-rc.2+build.7'); Start-Sleep -Seconds 20 }
    'stdin' {
        if ([Console]::In.ReadToEnd() -ne '') { exit 91 }
        [Console]::Out.WriteLine('Latest version: v2.4.1-rc.2+build.7')
    }
    'output-limit' { [Console]::Out.Write(('x' * 5000000)); exit 0 }
    { $_ -in @('orphan', 'worker-death') } {
        $start = [Diagnostics.ProcessStartInfo]::new($env:DSR_TEST_UPGRADE_PROGRAM)
        $start.UseShellExecute = $false
        foreach ($argument in @('-NoProfile', '-NonInteractive', '-File', $env:DSR_TEST_UPGRADE_CHILD)) { $start.ArgumentList.Add($argument) }
        $child = [Diagnostics.Process]::Start($start)
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while (-not [IO.File]::Exists($env:DSR_TEST_UPGRADE_PID)) {
            if ($clock.Elapsed.TotalSeconds -gt 10) { exit 92 }
            Start-Sleep -Milliseconds 20
        }
        if ($args[0] -eq 'worker-death') { Start-Sleep -Seconds 60 }
        [Console]::Out.WriteLine('Latest version: v2.4.1-rc.2+build.7')
    }
    default { exit 94 }
}
'@
[IO.File]::WriteAllText($fixture, $fixtureText)
[IO.File]::WriteAllText($env:DSR_TEST_UPGRADE_CHILD, @'
[IO.File]::WriteAllText($env:DSR_TEST_UPGRADE_PID, [string]$PID)
Start-Sleep -Seconds 20
[IO.File]::WriteAllText($env:DSR_TEST_UPGRADE_LATE, 'unexpected late update')
'@)

function Assert-Upgrade {
    param([string]$Label, [bool]$Condition)
    if (-not $Condition) { throw ('FAIL: ' + $Label) }
    $script:passed++
    Write-Host ('PASS: ' + $Label)
}
function New-UpgradeRequest {
    param([string]$Mode = 'ok')
    return @{ tool = 'dsr-upgrade-fixture'; expected_platform = $platform; version = $expected;
        build_from_source = $false; discover = $false; build_timeout = 180; check_timeout = 15;
        config = @{ binary_name = 'pwsh'; upgrade_check_args = @('-NoProfile', '-NonInteractive', '-File', $fixture, $Mode) } }
}
function Invoke-UpgradeFixture {
    param($Request, [int]$Code)
    $rows = @(Invoke-DsrUpgradeRequest $Request)
    Assert-Upgrade 'worker returns exactly one structured receipt' ($rows.Count -eq 1 -and $rows[0] -is [Collections.IDictionary])
    $row = $rows[0]
    Assert-Upgrade ('verification exit code is ' + $Code) ($row.verification_exit_code -eq $Code)
    return $row
}
function Get-UpgradeCalls {
    if (-not [IO.File]::Exists($env:DSR_TEST_UPGRADE_CALLS)) { return @() }
    return @([IO.File]::ReadAllLines($env:DSR_TEST_UPGRADE_CALLS))
}
function Test-UpgradePidAlive {
    param([int]$Identity)
    try { $process = [Diagnostics.Process]::GetProcessById($Identity); return -not $process.HasExited } catch { return $false }
}
function Wait-UpgradePid {
    param([int]$Identity)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ((Test-UpgradePidAlive $Identity) -and $clock.Elapsed.TotalSeconds -lt 5) { Start-Sleep -Milliseconds 20 }
    return -not (Test-UpgradePidAlive $Identity)
}

function Test-UpgradeGoTags {
    $go = Find-DsrUpgradeApplication go
    if (-not $go) {
        if ($RequireCompilers -or $GoTagsOnly) { throw 'Go tag qualification requires a real Go compiler' }
        $script:skipped++; Write-Host 'SKIP: Go tag compilation requires Go.'; return
    }
    $source = [IO.Path]::Combine($work, 'go-tags-source')
    $entry = [IO.Path]::Combine($source, 'app', 'cmd', 'dsr-upgrade-tags')
    $selection = [IO.Path]::Combine($source, 'app', 'internal', 'selection')
    $null = [IO.Directory]::CreateDirectory($entry)
    $null = [IO.Directory]::CreateDirectory($selection)
    [IO.File]::WriteAllText([IO.Path]::Combine($source, 'go.work'), "go 1.20`nuse ./app`n")
    [IO.File]::WriteAllText([IO.Path]::Combine($source, 'app', 'go.mod'), "module example.invalid/upgrade-tags`n`ngo 1.20`n")
    [IO.File]::WriteAllText([IO.Path]::Combine($selection, 'selected.go'), "//go:build release`n`npackage selection`nconst Version = `"2.4.1-rc.2+build.7`"`n")
    [IO.File]::WriteAllText([IO.Path]::Combine($selection, 'default.go'), "//go:build !release`n`npackage selection`nconst Version = `"0.0.1`"`n")
    [IO.File]::WriteAllText([IO.Path]::Combine($entry, 'main.go'), @'
//go:build cli

package main
import ("fmt"; "os"; "strings"; "example.invalid/upgrade-tags/internal/selection")
func main() {
    if strings.Join(os.Args[1:], "|") != "upgrade|--check" { os.Exit(95) }
    fmt.Println("Latest version: v" + selection.Version)
}
'@)
    $request = New-UpgradeRequest; $request.build_from_source = $true
    $request.config = @{ binary_name = 'dsr-upgrade-tags'; local_path = $source;
        language = 'go'; source_subdir = 'app'; source_entry = 'cmd/dsr-upgrade-tags' }
    $env:GOOS = 'invalid-target'; $env:GOARCH = 'invalid-arch'; $env:GOFLAGS = '-invalid-ambient-flag'
    $env:GOWORK = [IO.Path]::Combine($work, 'unrelated-go.work'); $env:GOENV = 'invalid'
    $missing = Invoke-UpgradeFixture $request 6
    Assert-Upgrade 'unselected required Go tag fails without running an updater' (-not $missing.built_from_source -and -not $missing.found_asset)
    $request.config.source_go_tags = @('cli')
    $wrongSelection = Invoke-UpgradeFixture $request 1
    Assert-Upgrade 'real compiler exposes the wrong feature-selected updater version' ($wrongSelection.built_from_source -and $wrongSelection.latest_version -ceq '0.0.1')
    $request.config.source_go_tags = @('cli', 'release')
    $selected = Invoke-UpgradeFixture $request 0
    Assert-Upgrade 'real Go workspace builds and executes the selected updater feature set' ($selected.built_from_source -and $selected.found_asset -and
        $selected.latest_version -ceq $expected -and (@($selected.go_tags) -join ',') -ceq 'cli,release')
    foreach ($json in @('null', '"cli"', '["cli","cli"]', '["bad,tag"]', '["-race"]', '["bad tag"]', '["$(command)"]', '["tag\n"]')) {
        $request.config.source_go_tags = ConvertFrom-Json -InputObject $json -NoEnumerate
        $invalid = Invoke-UpgradeFixture $request 4
        Assert-Upgrade ('invalid Go tag policy refuses before source success: ' + $json) (-not $invalid.built_from_source -and -not $invalid.found_asset)
    }
    $request.config.source_go_tags = @('x' * 129)
    $null = Invoke-UpgradeFixture $request 4
    $request.config.source_go_tags = @(1..65 | ForEach-Object { 'tag' + $_ })
    $null = Invoke-UpgradeFixture $request 4
    foreach ($language in @('rust', 'bun', '')) {
        $request.config.language = $language; $request.config.source_go_tags = @()
        $null = Invoke-UpgradeFixture $request 4
    }
}

function Test-UpgradeGoFamily {
    $go = Find-DsrUpgradeApplication go
    if (-not $go) {
        if ($RequireCompilers -or $GoFamilyOnly) { throw 'Go family qualification requires Go' }
        $script:skipped++; return
    }
    $source = [IO.Path]::Combine($work, 'go-family')
    foreach ($relative in @('module/apps/desk', 'module/services/helper', 'module/cmd/desk')) {
        $null = [IO.Directory]::CreateDirectory([IO.Path]::Combine($source, $relative))
    }
    [IO.File]::WriteAllText([IO.Path]::Combine($source, 'module/go.mod'), "module example.org/family`n`ngo 1.20`n")
    [IO.File]::WriteAllText([IO.Path]::Combine($source, 'module/apps/desk/main.go'), @'
package main
import ("fmt"; "os"; "os/exec")
var Version = "unstamped"
var Commit = "uncommitted"
func main() {
    if len(os.Args) != 3 || os.Args[1] != "upgrade" || os.Args[2] != "--check" { os.Exit(2) }
    out, err := exec.Command("helper.exe").CombinedOutput()
    if err != nil { os.Exit(3) }
    fmt.Print(string(out))
    fmt.Printf("primary-stamp %s %s\n", Version, Commit)
}
'@)
    $main = 'package main; import "fmt"; var Version="unstamped"; var Commit="uncommitted"; func main() { fmt.Println("Latest version: vVERSION"); fmt.Printf("helper-stamp %s %s\n",Version,Commit) }'
    [IO.File]::WriteAllText([IO.Path]::Combine($source, 'module/services/helper/main.go'), $main.Replace('VERSION', $expected))
    [IO.File]::WriteAllText([IO.Path]::Combine($source, 'module/cmd/desk/main.go'), $main.Replace('VERSION', '9.9.9'))
    $request = New-UpgradeRequest; $request.build_from_source = $true
    $request.config = @{ binary_name = 'desk'; local_path = $source; language = 'go'; source_subdir = 'module'
        go_updater_providers = @(
            @{ name = 'helper.exe'; paths = @('module/services/helper') }
            @{ name = 'desk.EXE'; paths = @('module/apps/desk') }
        ) }
    $row = Invoke-UpgradeFixture $request 0
    Assert-Upgrade 'primary updater invoked its freshly built companion' ($row.built_from_source -and $row.latest_version -ceq $expected)
    Assert-Upgrade 'worker reports the selected Windows package directories and executable hashes' (
        $row.go_source.libc -ceq '' -and ((@($row.go_source.entries | ForEach-Object { $_.entry })) -join ',') -ceq 'module/services/helper,module/apps/desk' -and
        ((@($row.go_source.entries | ForEach-Object { $_.name })) -join ',') -ceq 'helper.exe,desk.EXE' -and
        @($row.go_source.entries | Where-Object { $_.sha256 -cnotmatch '^[0-9a-f]{64}$' }).Count -eq 0)
    $request.config.source_go_ldflags = @('-s', '-w', '-X=main.Version=${version}', '-X=main.Commit=${commit}')
    $row = Invoke-UpgradeFixture $request 4
    Assert-Upgrade 'linker stamps require a committed checkout before an updater can run' (-not $row.built_from_source -and -not $row.found_asset)
    $git = Find-DsrUpgradeApplication git
    if (-not $git) { throw 'Go source linker qualification requires Git' }
    & $git init -q $source
    if ($LASTEXITCODE -ne 0) { throw 'Could not initialize Go linker fixture' }
    & $git -C $source add module
    if ($LASTEXITCODE -ne 0) { throw 'Could not stage Go linker fixture' }
    & $git -C $source -c user.name='DSR fixture' -c user.email='fixture@example.invalid' -c commit.gpgsign=false commit -qm 'Go updater family'
    if ($LASTEXITCODE -ne 0) { throw 'Could not commit Go linker fixture' }
    $commit = (& $git -C $source rev-parse HEAD).Trim()
    $row = Invoke-UpgradeFixture $request 0
    Assert-Upgrade 'both real Go family executables receive observed HEAD version and commit stamps' (
        $row.output.Contains("primary-stamp 0.0.0-dev+$commit $commit") -and
        $row.output.Contains("helper-stamp 0.0.0-dev+$commit $commit"))
    Assert-Upgrade 'linker evidence preserves requested placeholders and their actual HEAD values' (
        $row.go_source.source_ref -ceq 'HEAD' -and $row.go_source.source_commit -ceq $commit -and
        ([string]::Join('|', $row.go_source.go_ldflags)) -ceq '-s|-w|-X=main.Version=${version}|-X=main.Commit=${commit}' -and
        ([string]::Join('|', $row.go_source.go_resolved_ldflags)) -ceq "-s|-w|-X=main.Version=0.0.0-dev+$commit|-X=main.Commit=$commit")
    foreach ($json in @('null', '"-s"', '["-linkmode=external"]', '["-X=main.Version=bad value"]',
        '["-X=main.Version=${version}","-X=main.Version=duplicate"]', '["-X=main.Version=$(command)"]')) {
        $request.config.source_go_ldflags = ConvertFrom-Json -InputObject $json -NoEnumerate
        $row = Invoke-UpgradeFixture $request 4
        Assert-Upgrade 'invalid linker recipe cannot build or execute an updater' (-not $row.built_from_source -and -not $row.found_asset)
    }
    $null = $request.config.Remove('source_go_ldflags')
    foreach ($invalid in @('module/absent', '.', '../module/services/helper')) {
        $request.config.go_updater_providers[0].paths = @($invalid)
        $row = Invoke-UpgradeFixture $request 4
        Assert-Upgrade 'unavailable or out-of-scope companion blocks the updater' (-not $row.built_from_source -and -not $row.found_asset)
    }
}

try {
    if ($GoFamilyOnly) {
        Test-UpgradeGoFamily
        Write-Host ("Windows Go family checks: $script:passed passed")
        exit 0
    }
    if ($GoTagsOnly) {
        Test-UpgradeGoTags
        Write-Host ("Windows Go tag upgrade checks: $script:passed passed, $script:skipped skipped")
        exit 0
    }
    $request = New-UpgradeRequest
    $literals = @('value with spaces', 'quote"value', 'C:\path with spaces\', '$(never-evaluated); & echo bad')
    $request.config.upgrade_check_args += $literals
    $row = Invoke-UpgradeFixture $request 0
    Assert-Upgrade 'installed check binds observed platform and exact full version' ($row.status -ceq 'passed' -and
        $row.platform -ceq $platform -and $row.latest_version -ceq $expected -and $row.exit_code -eq 0 -and $row.found_asset)
    $callLines = @(Get-UpgradeCalls)
    $actualArgs = @(ConvertFrom-Json -InputObject $callLines[-1])
    Assert-Upgrade 'native argv preserves spaces, quotes, backslashes and shell syntax literally' (($actualArgs | ConvertTo-Json -Compress) -ceq (@('ok') + $literals | ConvertTo-Json -Compress))
    Assert-Upgrade 'installed verification does not claim a source build' (-not $row.built_from_source -and -not $row.build_planned -and -not $row.dry_run)
    $request = New-UpgradeRequest
    $request.config.local_path = '/checkout/on-a-different-host'
    $row = Invoke-UpgradeFixture $request 0
    Assert-Upgrade 'an installed updater does not require a usable source checkout' ($row.status -ceq 'passed' -and -not $row.built_from_source)
    $request = New-UpgradeRequest
    $request.version = ''
    $request.config.upgrade_check_args = @('--version')
    $row = Invoke-UpgradeFixture $request 0
    Assert-Upgrade 'a one-element literal argument vector stays an array' ($row.status -ceq 'passed' -and $row.exit_code -eq 0)
    $row = Invoke-UpgradeFixture (New-UpgradeRequest 'transition') 0
    Assert-Upgrade 'transition parser selects the destination version' ($row.latest_version -ceq $expected)
    foreach ($mode in @('mismatch', 'conflict', 'missing', 'failure')) {
        $row = Invoke-UpgradeFixture (New-UpgradeRequest $mode) 1
        Assert-Upgrade ($mode + ' cannot count as a passed release check') ($row.status -ceq 'failed' -and -not $row.found_asset)
        if ($mode -eq 'conflict') { Assert-Upgrade 'conflicting latest versions stay unresolved' ($null -eq $row.latest_version) }
        if ($mode -eq 'failure') { Assert-Upgrade 'nonzero updater status is retained' ($row.exit_code -eq 7) }
    }
    $row = Invoke-UpgradeFixture (New-UpgradeRequest 'cancel') 5
    Assert-Upgrade 'interruption stays terminal with its original command status' ($row.status -ceq 'interrupted' -and $row.exit_code -eq 143)
    $row = Invoke-UpgradeFixture (New-UpgradeRequest 'stdin') 0
    Assert-Upgrade 'updater receives closed stdin' ($row.status -ceq 'passed')
    $request = New-UpgradeRequest 'timeout'; $request.check_timeout = 1
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $row = Invoke-UpgradeFixture $request 1
    Assert-Upgrade 'deadline rejects success-looking early output and returns promptly' ($row.exit_code -eq 124 -and -not $row.found_asset -and $timer.Elapsed.TotalSeconds -lt 10)
    $row = Invoke-UpgradeFixture (New-UpgradeRequest 'output-limit') 1
    Assert-Upgrade 'oversized output is not accepted as a successful check' (-not $row.found_asset -and $row.error -match 'output limit')

    $before = @(Get-UpgradeCalls).Count
    $request = New-UpgradeRequest
    $request.expected_platform = if ($platform -ceq 'windows/amd64') { 'windows/arm64' } else { 'windows/amd64' }
    $row = Invoke-UpgradeFixture $request 4
    Assert-Upgrade 'platform mismatch is observed before starting any updater' (@(Get-UpgradeCalls).Count -eq $before -and $row.platform -ceq $platform -and $row.expected_version -ceq $expected)
    foreach ($bad in @('upgrade --check', @(), @('upgrade', "broken" + [char]10 + 'argument'))) {
        $request = New-UpgradeRequest; $request.config.upgrade_check_args = $bad
        $null = Invoke-UpgradeFixture $request 4
    }
    $request = New-UpgradeRequest; $request.version = '2.4'
    $null = Invoke-UpgradeFixture $request 4
    Assert-Upgrade 'invalid argv and incomplete versions execute nothing' (@(Get-UpgradeCalls).Count -eq $before)

    # Exercise the controller's real transport shape: UTF-8 script/request on
    # stdin, a fixed UTF-16LE EncodedCommand loader, and one JSON receipt whose
    # process status matches verification_exit_code. The deliberate platform
    # mismatch is safe on both native Windows and the portable fixture lane.
    $request = New-UpgradeRequest
    $request.expected_platform = if ($actualPlatform -ceq 'windows/amd64') { 'windows/arm64' } else { 'windows/amd64' }
    $encodedRequest = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($request | ConvertTo-Json -Depth 20 -Compress)))
    $payload = '$DsrUpgradeRequest = ConvertFrom-Json -AsHashtable ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(''' +
        $encodedRequest + ''')))' + [Environment]::NewLine + [IO.File]::ReadAllText([IO.Path]::Combine($root, 'src', 'upgrade_verify_windows.ps1'))
    $loader = '[Console]::InputEncoding=[Text.UTF8Encoding]::new($false); [Console]::OutputEncoding=[Text.UTF8Encoding]::new($false); & ([ScriptBlock]::Create([Console]::In.ReadToEnd()))'
    $start = [Diagnostics.ProcessStartInfo]::new($pwsh)
    $start.UseShellExecute = $false
    $start.RedirectStandardInput = $true; $start.RedirectStandardOutput = $true; $start.RedirectStandardError = $true
    $start.StandardInputEncoding = [Text.UTF8Encoding]::new($false)
    foreach ($argument in @('-NoLogo', '-NoProfile', '-NonInteractive', '-EncodedCommand',
            [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($loader)))) { $start.ArgumentList.Add($argument) }
    $transport = [Diagnostics.Process]::Start($start)
    try {
        $stdoutTask = $transport.StandardOutput.ReadToEndAsync()
        $stderrTask = $transport.StandardError.ReadToEndAsync()
        $transport.StandardInput.Write($payload); $transport.StandardInput.Close()
        if (-not $transport.WaitForExit(15000)) { throw 'Streamed Windows worker exceeded its test deadline' }
        $stdout = $stdoutTask.GetAwaiter().GetResult()
        $stderr = $stderrTask.GetAwaiter().GetResult()
        $receiptLines = @($stdout -split '\r?\n' | Where-Object { $_.Trim() })
        Assert-Upgrade 'streamed worker emits exactly one JSON line without diagnostics on stdout' ($receiptLines.Count -eq 1 -and -not $stderr)
        $receipt = ConvertFrom-Json -AsHashtable -InputObject $receiptLines[0]
        Assert-Upgrade 'streamed worker preserves observed identity and its terminal exit status' ($transport.ExitCode -eq 4 -and
            $receipt.verification_exit_code -eq 4 -and $receipt.platform -ceq $actualPlatform -and
            $receipt.tool -ceq $request.tool -and $receipt.expected_version -ceq $expected -and $receipt.status -ceq 'error')
        Assert-Upgrade 'a transported platform mismatch executes no updater' (@(Get-UpgradeCalls).Count -eq $before)
    } finally {
        if (-not $transport.HasExited) { $transport.Kill($true); $null = $transport.WaitForExit(5000) }
        $transport.Dispose()
    }
    $request = New-UpgradeRequest
    $request.config = @{ binary_name = 'dsr-uninstalled-upgrade-fixture'; upgrade_check_args = @('upgrade', '--check') }
    $request.discover = $true; $request.explicit_check_args = $false
    $row = Invoke-UpgradeFixture $request 0
    Assert-Upgrade 'all-tool discovery skips an absent updater without building it' ($row.status -ceq 'skipped' -and -not $row.built_from_source -and $null -eq $row.exit_code)

    $request.discover = $false
    $request.config.language = 'python'
    $row = Invoke-UpgradeFixture $request 3
    Assert-Upgrade 'missing Python updater reports an unmet installed dependency' ($row.status -ceq 'error' -and
        $null -eq $row.exit_code -and -not $row.built_from_source -and $row.error -match 'installed updater')
    foreach ($python in @('python', 'python3')) {
        if (-not (Find-DsrUpgradeApplication $python)) { continue }
        $request = New-UpgradeRequest
        $request.config = @{ binary_name = $python; language = 'python'
            upgrade_check_args = @('-c', 'import sys; print("Latest version: " + sys.argv[1])', $expected) }
        $row = Invoke-UpgradeFixture $request 0
        Assert-Upgrade 'installed Python check resolves the exact version on this worker' ($row.status -ceq 'passed' -and
            $row.latest_version -ceq $expected -and -not $row.built_from_source)
        break
    }

    # The parser must not truncate prerelease metadata, accept a partial token,
    # or silently prefer one of two conflicting observations at equal rank.
    foreach ($case in @(
        @('Latest version: v1.2.3-beta.2+linux.1', '1.2.3-beta.2+linux.1'),
        @('Update available: v1.0.0 -> v2.0.0', '2.0.0'),
        @('Latest: 1.2.3.4', $null),
        @('Latest: 1.2.3_foo', $null),
        @('No update available; current 1.2.3', $null)
    )) {
        Assert-Upgrade ('version observation: ' + $case[0]) ((Get-DsrUpgradeLatestVersion $case[0]) -ceq $case[1])
    }
    Assert-Upgrade 'prerelease observations compare case-sensitively' ($null -eq (Get-DsrUpgradeLatestVersion ('Latest: 1.2.3-rcA' + [Environment]::NewLine + 'Latest: 1.2.3-rca')))
    Initialize-DsrUpgradeProcess
    Assert-Upgrade 'native argv quoting preserves a trailing slash before a closing quote' ([DsrUpgradeProcess]::Quote('C:\path\') -ceq '"C:\path\\"')
    Assert-Upgrade 'native argv quoting preserves an embedded quote' ([DsrUpgradeProcess]::Quote('a"b') -ceq '"a\"b"')

    $go = Find-DsrUpgradeApplication go
    if ($go) {
        $source = [IO.Path]::Combine($work, 'go-source')
        $entry = [IO.Path]::Combine($source, 'app', 'cmd', 'dsr-upgrade-probe')
        $null = [IO.Directory]::CreateDirectory($entry)
        [IO.File]::WriteAllText([IO.Path]::Combine($source, 'go.work'), "go 1.20" + [Environment]::NewLine + "use ./app" + [Environment]::NewLine)
        [IO.File]::WriteAllText([IO.Path]::Combine($source, 'app', 'go.mod'), "module example.invalid/dsr-upgrade-fixture" + [Environment]::NewLine + "go 1.20" + [Environment]::NewLine)
        [IO.File]::WriteAllText([IO.Path]::Combine($entry, 'main.go'), @'
package main
import ("fmt"; "os"; "strings")
func main() {
    if strings.Join(os.Args[1:], "|") != "upgrade|--check" { os.Exit(95) }
    if err := os.WriteFile(os.Getenv("DSR_TEST_UPGRADE_SOURCE_CALLS"), []byte("go"), 0600); err != nil { os.Exit(96) }
    fmt.Println("Latest version: v2.4.1-rc.2+build.7")
}
'@)
        $request = New-UpgradeRequest; $request.build_from_source = $true
        $request.config = @{ binary_name = 'dsr-upgrade-probe'; local_path = $source;
            language = 'go'; source_subdir = 'app'; source_entry = 'cmd/dsr-upgrade-probe' }
        $env:GOOS = 'invalid-target'; $env:GOARCH = 'invalid-arch'; $env:GOFLAGS = '-invalid-flag'
        $env:GOWORK = [IO.Path]::Combine($work, 'unrelated-go.work'); $env:GOENV = 'invalid'
        $row = Invoke-UpgradeFixture $request 0
        Assert-Upgrade 'real Go workspace recipe builds and executes the configured updater with default argv' ($row.built_from_source -and $row.status -ceq 'passed' -and
            [IO.File]::ReadAllText($env:DSR_TEST_UPGRADE_SOURCE_CALLS) -ceq 'go')
        $request.config.source_subdir = '../outside'
        $null = Invoke-UpgradeFixture $request 4
    } elseif ($RequireCompilers) { throw 'Native source qualification requires Go' }
    else { $script:skipped++; Write-Host 'SKIP: Go source execution requires an installed Go compiler.' }
    Test-UpgradeGoTags
    Test-UpgradeGoFamily

    $cargo = Find-DsrUpgradeApplication cargo
    if ($cargo) {
        $source = [IO.Path]::Combine($work, 'rust-source')
        $null = [IO.Directory]::CreateDirectory([IO.Path]::Combine($source, 'cli', 'src'))
        [IO.File]::WriteAllText([IO.Path]::Combine($source, 'Cargo.toml'), @'
[workspace]
members = ["cli"]
resolver = "2"
'@)
        [IO.File]::WriteAllText([IO.Path]::Combine($source, 'cli', 'Cargo.toml'), @'
[package]
name = "upgrade-probe-package"
version = "0.1.0"
edition = "2021"
[features]
default = ["forbidden"]
forbidden = []
cli = []
[[bin]]
name = "dsr-upgrade-probe"
path = "src/main.rs"
required-features = ["cli"]
'@)
        [IO.File]::WriteAllText([IO.Path]::Combine($source, 'cli', 'src', 'main.rs'), @'
#[cfg(feature = "forbidden")]
compile_error!("default features must be disabled");
fn main() {
    assert_eq!(std::env::args().skip(1).collect::<Vec<_>>(), vec!["upgrade", "--check"]);
    std::fs::write(std::env::var("DSR_TEST_UPGRADE_SOURCE_CALLS").unwrap(), "rust").unwrap();
    println!("Latest version: v2.4.1-rc.2+build.7");
}
'@)
        $request = New-UpgradeRequest; $request.build_from_source = $true
        $request.config = @{ binary_name = 'dsr-upgrade-probe'; local_path = $source;
            language = 'rust'; source_package = 'upgrade-probe-package';
            source_features = @('cli'); source_no_default_features = $true }
        $env:CARGO_NET_OFFLINE = 'true'; $env:CARGO_BUILD_TARGET = 'invalid-ambient-target'
        $row = Invoke-UpgradeFixture $request 0
        Assert-Upgrade 'real Cargo workspace uses selected package, primary bin and features' ($row.built_from_source -and $row.status -ceq 'passed' -and
            [IO.File]::ReadAllText($env:DSR_TEST_UPGRADE_SOURCE_CALLS) -ceq 'rust')
        $request.config.source_no_default_features = $false
        $row = Invoke-UpgradeFixture $request 6
        Assert-Upgrade 'a compiler rejection cannot reuse an old executable' (-not $row.built_from_source -and -not $row.found_asset)
    } elseif ($RequireCompilers) { throw 'Native source qualification requires Cargo' }
    else { $script:skipped++; Write-Host 'SKIP: Rust source execution requires an installed Rust compiler.' }

    $bun = Find-DsrUpgradeApplication bun
    $git = Find-DsrUpgradeApplication git
    if ($bun -and $git) {
        # These are genuine Bun compilers and Git checkouts. The portable lane
        # executes host-native output; only a native Windows run qualifies PE
        # execution, architecture selection, NTFS paths and JobObject custody.
        $env:DSR_TEST_BUN_CALLS = [IO.Path]::Combine($work, 'bun-calls.jsonl')
        $env:DSR_TEST_BUN_INSTALLS = [IO.Path]::Combine($work, 'bun-installs.txt')
        $fixtureEnvironment = @{ NODE_OPTIONS = $null; BUN_OPTIONS = $null;
            GIT_CONFIG_NOSYSTEM = '1'; GIT_TERMINAL_PROMPT = '0';
            GIT_CONFIG_GLOBAL = $(if ($native) { 'NUL' } else { '/dev/null' }) }
        foreach ($key in @('GIT_DIR', 'GIT_WORK_TREE', 'GIT_COMMON_DIR', 'GIT_INDEX_FILE',
            'GIT_CONFIG', 'GIT_CONFIG_PARAMETERS', 'GIT_CONFIG_COUNT', 'GIT_TEMPLATE_DIR',
            'GIT_OBJECT_DIRECTORY', 'GIT_ALTERNATE_OBJECT_DIRECTORIES')) { $fixtureEnvironment[$key] = $null }
        $gitFixtureArguments = @('-c', 'user.name=DSR upgrade fixture', '-c', 'user.email=fixture@example.invalid',
            '-c', 'commit.gpgsign=false', '-c', 'core.autocrlf=false', '-c', "core.hooksPath=$work")
        function Invoke-BunFixtureTool {
            param([string]$Executable, [string[]]$Arguments, [string]$Directory)
            $result = Invoke-DsrUpgradeCommand $Executable $Arguments $Directory $work 60 -Maximum 33554432 -Environment $fixtureEnvironment
            if ($result.timed_out -or $result.exit_code -ne 0) {
                throw ('Real Bun fixture command failed: ' + $Executable + ' ' + ($Arguments -join ' ') + ': ' + $result.stderr)
            }
            return $result.stdout
        }
        function Commit-BunFixture {
            param([string]$Directory)
            $null = Invoke-BunFixtureTool $git ($gitFixtureArguments + @('add', '--', '.')) $Directory
            $null = Invoke-BunFixtureTool $git ($gitFixtureArguments + @('commit', '--quiet', '-m', 'Selected Bun upgrade fixture')) $Directory
        }
        function Initialize-BunFixture {
            param([string]$Directory, [switch]$WithoutLock)
            [IO.File]::WriteAllText([IO.Path]::Combine($Directory, '.gitignore'), 'node_modules/' + [Environment]::NewLine)
            $null = Invoke-BunFixtureTool $git ($gitFixtureArguments + @('init', '--quiet')) $Directory
            if (-not $WithoutLock) {
                $null = Invoke-BunFixtureTool $bun @('install', '--lockfile-only', '--ignore-scripts') $Directory
            }
            Commit-BunFixture $Directory
        }
        function Get-BunCalls {
            if (-not [IO.File]::Exists($env:DSR_TEST_BUN_CALLS)) { return @() }
            return @([IO.File]::ReadAllLines($env:DSR_TEST_BUN_CALLS) | ForEach-Object { ConvertFrom-Json -AsHashtable -InputObject $_ })
        }
        function New-BunRequest {
            param([string]$Source, [string]$Language = 'bun')
            $value = New-UpgradeRequest
            $value.build_from_source = $true
            $value.config = @{ binary_name = 'dsr-upgrade-probe.exe'; local_path = $Source; language = $Language;
                upgrade_check_args = @('upgrade', '--check', 'literal ; $(never-executed) value') }
            return $value
        }
        $bunProgram = @'
import { appendFileSync } from "node:fs";
import { latest, dependency } from "upgrade-fixture-dependency";
const args = process.argv.slice(2);
if (JSON.stringify(args) !== JSON.stringify(["upgrade", "--check", "literal ; $(never-executed) value"])) process.exit(95);
if ("NODE_OPTIONS" in process.env || "BUN_OPTIONS" in process.env) process.exit(96);
appendFileSync(process.env.DSR_TEST_BUN_CALLS!, JSON.stringify({
    entry: "ENTRY_LABEL", dependency, args, platform: process.platform, arch: process.arch
}) + "\n");
console.log("Latest version: v" + latest);
'@
        $bunPrepare = @'
import { appendFileSync } from "node:fs";
if ("NODE_OPTIONS" in process.env || "BUN_OPTIONS" in process.env) process.exit(97);
appendFileSync(process.env.DSR_TEST_BUN_INSTALLS!, "install\n");
'@
        function New-BunRootFixture {
            param([string]$Name, [string]$Prepare = $bunPrepare)
            $directory = [IO.Path]::Combine($work, $Name)
            foreach ($child in @('src', 'dependency-a', 'dependency-b')) {
                $null = [IO.Directory]::CreateDirectory([IO.Path]::Combine($directory, $child))
            }
            $manifest = @{ name = $Name; version = '1.0.0'; private = $true; bin = './src/main.ts';
                scripts = @{ postinstall = 'bun run ./prepare.ts' };
                dependencies = @{ 'upgrade-fixture-dependency' = 'file:./dependency-a' } }
            [IO.File]::WriteAllText([IO.Path]::Combine($directory, 'package.json'), ($manifest | ConvertTo-Json -Depth 10))
            [IO.File]::WriteAllText([IO.Path]::Combine($directory, 'src', 'main.ts'), $bunProgram.Replace('ENTRY_LABEL', 'selected'))
            [IO.File]::WriteAllText([IO.Path]::Combine($directory, 'src', 'override with spaces.ts'), $bunProgram.Replace('ENTRY_LABEL', 'explicit'))
            [IO.File]::WriteAllText([IO.Path]::Combine($directory, 'prepare.ts'), $Prepare)
            foreach ($dependency in @(@{ name = 'dependency-a'; version = '1.0.0' }, @{ name = 'dependency-b'; version = '2.0.0' })) {
                $dependencyDirectory = [IO.Path]::Combine($directory, $dependency.name)
                $document = @{ name = 'upgrade-fixture-dependency'; version = $dependency.version; main = 'index.ts' }
                [IO.File]::WriteAllText([IO.Path]::Combine($dependencyDirectory, 'package.json'), ($document | ConvertTo-Json -Compress))
                [IO.File]::WriteAllText([IO.Path]::Combine($dependencyDirectory, 'index.ts'),
                    'export const latest = "2.4.1-rc.2+build.7"; export const dependency = "' + $dependency.name + '";')
            }
            return $directory
        }

        $single = New-BunRootFixture 'bun-single'
        Initialize-BunFixture $single
        $env:NODE_OPTIONS = '--require ./unexpected-node-preload.js'
        $env:BUN_OPTIONS = '--preload ./unexpected-bun-preload.ts'
        $request = New-BunRequest $single
        $row = Invoke-UpgradeFixture $request 0
        $bunCalls = @(Get-BunCalls)
        Assert-Upgrade 'real Bun scalar-bin build executes its own updater and frozen local dependency' ($row.built_from_source -and $row.found_asset -and
            $row.latest_version -ceq $expected -and $bunCalls.Count -eq 1 -and $bunCalls[-1].dependency -ceq 'dependency-a')
        Assert-Upgrade 'Bun compilers, lifecycle scripts and the resulting updater omit ambient preloads' (
            [IO.File]::ReadAllLines($env:DSR_TEST_BUN_INSTALLS).Count -eq 1 -and $bunCalls[-1].entry -ceq 'selected')
        $expectedRuntime = $actualPlatform.Replace('windows/', 'win32/').Replace('/amd64', '/x64')
        Assert-Upgrade 'Bun updater actually executes for the native runtime architecture' (
            ($bunCalls[-1].platform + '/' + $bunCalls[-1].arch) -ceq $expectedRuntime)
        $request.config.language = 'typescript'
        $request.config.source_entry = './src/override with spaces.ts'
        $row = Invoke-UpgradeFixture $request 0
        $bunCalls = @(Get-BunCalls)
        Assert-Upgrade 'TypeScript source_entry takes precedence over scalar bin and preserves literal argv' ($row.built_from_source -and
            $bunCalls[-1].entry -ceq 'explicit' -and ($bunCalls[-1].args | ConvertTo-Json -Compress) -ceq
            (@('upgrade', '--check', 'literal ; $(never-executed) value') | ConvertTo-Json -Compress))

        $workspace = [IO.Path]::Combine($work, 'bun-workspace')
        foreach ($child in @('packages/tool/src', 'packages/dependency', 'unrelated/src')) {
            $null = [IO.Directory]::CreateDirectory([IO.Path]::Combine($workspace, $child))
        }
        $workspaceManifest = @{ name = 'bun-upgrade-workspace'; private = $true; workspaces = @('packages/*');
            scripts = @{ postinstall = 'bun run ./prepare.ts' } }
        [IO.File]::WriteAllText([IO.Path]::Combine($workspace, 'package.json'), ($workspaceManifest | ConvertTo-Json -Depth 10))
        [IO.File]::WriteAllText([IO.Path]::Combine($workspace, 'prepare.ts'), $bunPrepare)
        foreach ($member in @('packages/tool', 'unrelated')) {
            $manifest = @{ name = $(if ($member -eq 'unrelated') { 'unrelated-updater' } else { 'workspace-updater' });
                version = '1.0.0'; bin = @{ 'dsr-upgrade-probe' = './src/main.ts' };
                dependencies = @{ 'upgrade-fixture-dependency' = 'workspace:*' } }
            [IO.File]::WriteAllText([IO.Path]::Combine($workspace, $member, 'package.json'), ($manifest | ConvertTo-Json -Depth 10))
            [IO.File]::WriteAllText([IO.Path]::Combine($workspace, $member, 'src', 'main.ts'), $bunProgram.Replace('ENTRY_LABEL', $member))
        }
        foreach ($filename in @('package.json', 'index.ts')) {
            [IO.File]::WriteAllText([IO.Path]::Combine($workspace, 'packages', 'dependency', $filename),
                [IO.File]::ReadAllText([IO.Path]::Combine($single, 'dependency-a', $filename)))
        }
        Initialize-BunFixture $workspace
        $request = New-BunRequest $workspace 'typescript'
        $request.config.source_subdir = 'packages/tool'
        $row = Invoke-UpgradeFixture $request 0
        $bunCalls = @(Get-BunCalls)
        Assert-Upgrade 'real Bun workspace uses its committed ancestor lock and exact primary bin' ($row.built_from_source -and
            $bunCalls[-1].entry -ceq 'packages/tool' -and $bunCalls[-1].dependency -ceq 'dependency-a')
        $beforeBunCalls = $bunCalls.Count
        $beforeInstalls = [IO.File]::ReadAllLines($env:DSR_TEST_BUN_INSTALLS).Count
        $request.config.source_subdir = 'unrelated'
        $row = Invoke-UpgradeFixture $request 4
        Assert-Upgrade 'an unrelated nested package cannot borrow a workspace lock' ($row.error -match 'dependency root' -and
            @(Get-BunCalls).Count -eq $beforeBunCalls -and [IO.File]::ReadAllLines($env:DSR_TEST_BUN_INSTALLS).Count -eq $beforeInstalls)

        $request = New-BunRequest $single
        foreach ($selection in @('../dependency-a/index.ts', '/absolute.ts', 'src/missing.ts')) {
            $request.config.source_entry = $selection
            $row = Invoke-UpgradeFixture $request 4
            Assert-Upgrade ('unsafe or missing Bun source cannot run the updater: ' + $selection) (-not $row.built_from_source -and
                @(Get-BunCalls).Count -eq $beforeBunCalls)
        }
        $request = New-BunRequest $single
        $request.config.source_features = @()
        $null = Invoke-UpgradeFixture $request 4
        $request = New-BunRequest $single
        $request.config.source_package = 'not-a-cargo-recipe'
        $null = Invoke-UpgradeFixture $request 4
        Assert-Upgrade 'Cargo-only selections cannot trigger a Bun build or updater' (@(Get-BunCalls).Count -eq $beforeBunCalls)

        $request = New-BunRequest $single
        $lock = [IO.Path]::Combine($single, 'bun.lock')
        $lockBytes = [IO.File]::ReadAllBytes($lock)
        [IO.File]::AppendAllText($lock, [Environment]::NewLine)
        $row = Invoke-UpgradeFixture $request 4
        Assert-Upgrade 'changed committed Bun locks are refused before dependency execution' ($row.error -match 'differs from its committed file' -and
            @(Get-BunCalls).Count -eq $beforeBunCalls -and [IO.File]::ReadAllLines($env:DSR_TEST_BUN_INSTALLS).Count -eq $beforeInstalls)
        [IO.File]::WriteAllBytes($lock, $lockBytes)
        $manifestPath = [IO.Path]::Combine($single, 'package.json')
        $manifestText = [IO.File]::ReadAllText($manifestPath)
        $manifest = ConvertFrom-Json -AsHashtable -InputObject $manifestText
        $manifest.bin = @{ 'dsr-upgrade-probe' = 123 }
        [IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 10))
        Commit-BunFixture $single
        $row = Invoke-UpgradeFixture $request 4
        Assert-Upgrade 'a committed non-string bin cannot become an implicit filename' ($row.error -match 'exact package.json bin' -and
            @(Get-BunCalls).Count -eq $beforeBunCalls)
        $manifest.bin = @{ 'DSR-UPGRADE-PROBE' = './src/main.ts' }
        [IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 10))
        Commit-BunFixture $single
        $row = Invoke-UpgradeFixture $request 4
        Assert-Upgrade 'Bun primary bin selection matches the declared name exactly' ($row.error -match 'exact package.json bin' -and
            @(Get-BunCalls).Count -eq $beforeBunCalls)
        [IO.File]::WriteAllText($manifestPath, $manifestText)
        Commit-BunFixture $single

        $unlocked = New-BunRootFixture 'bun-unlocked'
        Initialize-BunFixture $unlocked -WithoutLock
        $row = Invoke-UpgradeFixture (New-BunRequest $unlocked) 4
        Assert-Upgrade 'Bun source without a committed dependency lock cannot build' ($row.error -match 'committed bun.lock' -and
            @(Get-BunCalls).Count -eq $beforeBunCalls)
        $savedPath = $env:PATH
        try {
            $env:PATH = ''
            $row = Invoke-UpgradeFixture (New-BunRequest $single) 3
            Assert-Upgrade 'missing installed Bun or Git never reuses another executable' (-not $row.built_from_source -and -not $row.found_asset)
        } finally { $env:PATH = $savedPath }

        # Both local dependencies are valid and committed. Changing only the
        # requested dependency leaves a genuinely inconsistent lock; a real
        # unfrozen operation subsequently proves this was not a broken input.
        $manifest = ConvertFrom-Json -AsHashtable -InputObject $manifestText
        $manifest.dependencies['upgrade-fixture-dependency'] = 'file:./dependency-b'
        [IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 10))
        Commit-BunFixture $single
        $row = Invoke-UpgradeFixture (New-BunRequest $single) 6
        Assert-Upgrade 'a stale committed Bun lock fails frozen resolution without running an updater' ($row.error -match 'frozen dependency installation' -and
            -not $row.built_from_source -and @(Get-BunCalls).Count -eq $beforeBunCalls)
        $null = Invoke-BunFixtureTool $bun @('install', '--lockfile-only', '--ignore-scripts') $single
        Commit-BunFixture $single
        $row = Invoke-UpgradeFixture (New-BunRequest $single) 0
        $bunCalls = @(Get-BunCalls)
        Assert-Upgrade 'the unfrozen control resolves the valid alternative and a fresh frozen build executes it' (
            $row.built_from_source -and $bunCalls[-1].dependency -ceq 'dependency-b' -and $bunCalls.Count -eq $beforeBunCalls + 1)
        $beforeBunCalls = $bunCalls.Count
        [IO.File]::WriteAllText([IO.Path]::Combine($single, 'src', 'main.ts'), 'const = invalid TypeScript;')
        Commit-BunFixture $single
        $row = Invoke-UpgradeFixture (New-BunRequest $single) 6
        Assert-Upgrade 'a real Bun compiler failure cannot reuse previously compiled updater bytes' ($row.error -match 'verification compilation' -and
            -not $row.built_from_source -and @(Get-BunCalls).Count -eq $beforeBunCalls)

        $mutating = New-BunRootFixture 'bun-mutating' @'
import { appendFileSync, writeFileSync } from "node:fs";
writeFileSync(process.env.DSR_TEST_BUN_PREPARE!, "started");
appendFileSync("src/main.ts", "\n// mutation from a real lifecycle script\n");
'@
        Initialize-BunFixture $mutating
        $env:DSR_TEST_BUN_PREPARE = [IO.Path]::Combine($work, 'bun-mutating.started')
        $row = Invoke-UpgradeFixture (New-BunRequest $mutating) 4
        Assert-Upgrade 'Bun lifecycle code cannot change a selected input and then run an updater' ($row.error -match 'changed during the build' -and
            [IO.File]::Exists($env:DSR_TEST_BUN_PREPARE) -and -not $row.built_from_source -and @(Get-BunCalls).Count -eq $beforeBunCalls)
        $slow = New-BunRootFixture 'bun-deadline' @'
import { writeFileSync } from "node:fs";
writeFileSync(process.env.DSR_TEST_BUN_PREPARE!, "started");
await new Promise(resolve => setTimeout(resolve, 30000));
'@
        Initialize-BunFixture $slow
        $env:DSR_TEST_BUN_PREPARE = [IO.Path]::Combine($work, 'bun-deadline.started')
        $request = New-BunRequest $slow
        $request.build_timeout = 5
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $row = Invoke-UpgradeFixture $request 5
        Assert-Upgrade 'a genuine Bun dependency command is interrupted by the source deadline' ($row.status -ceq 'interrupted' -and
            [IO.File]::Exists($env:DSR_TEST_BUN_PREPARE) -and $timer.Elapsed.TotalSeconds -lt 15 -and
            -not $row.built_from_source -and @(Get-BunCalls).Count -eq $beforeBunCalls)
    } elseif ($RequireCompilers) { throw 'Native source qualification requires Bun and Git' }
    else { $script:skipped++; Write-Host 'SKIP: Bun/TypeScript source execution requires installed Bun and Git.' }

    if ($native) {
        $request = New-UpgradeRequest 'orphan'
        $row = Invoke-UpgradeFixture $request 0
        $childId = [int][IO.File]::ReadAllText($env:DSR_TEST_UPGRADE_PID)
        Assert-Upgrade 'completed updater cannot leave an orphan descendant running' ((Wait-UpgradePid $childId) -and -not [IO.File]::Exists($env:DSR_TEST_UPGRADE_LATE))
        # Use distinct file names so the old terminated child cannot satisfy
        # readiness for a second invocation.
        $env:DSR_TEST_UPGRADE_PID = [IO.Path]::Combine($work, 'death-child.pid')
        $env:DSR_TEST_UPGRADE_LATE = [IO.Path]::Combine($work, 'death-child.late')
        $request = New-UpgradeRequest 'worker-death'; $request.check_timeout = 60
        $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($request | ConvertTo-Json -Depth 20 -Compress)))
        $workerFile = [IO.Path]::Combine($work, 'worker.ps1')
        $modulePath = [IO.Path]::Combine($root, 'src', 'upgrade_verify_windows.ps1').Replace("'", "''")
        $loader = '$DsrUpgradeRequest = ConvertFrom-Json -AsHashtable ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(''' +
            $encoded + ''')))' + [Environment]::NewLine + ". '$modulePath'"
        [IO.File]::WriteAllText($workerFile, $loader)
        $start = [Diagnostics.ProcessStartInfo]::new($pwsh); $start.UseShellExecute = $false
        foreach ($argument in @('-NoProfile', '-NonInteractive', '-File', $workerFile)) { $start.ArgumentList.Add($argument) }
        $worker = [Diagnostics.Process]::Start($start)
        try {
            $clock = [Diagnostics.Stopwatch]::StartNew()
            while (-not [IO.File]::Exists($env:DSR_TEST_UPGRADE_PID)) {
                if ($worker.HasExited -or $clock.Elapsed.TotalSeconds -gt 20) { throw 'Guarded worker did not reach its child readiness marker' }
                Start-Sleep -Milliseconds 20
            }
            $childId = [int][IO.File]::ReadAllText($env:DSR_TEST_UPGRADE_PID)
            # Deliberately kill just the worker. Its job handle, not a test-side
            # tree-kill operation, must retire the entire updater family.
            $worker.Kill(); $null = $worker.WaitForExit(5000)
            Assert-Upgrade 'worker death closes its native job and retires nested updater children' ((Wait-UpgradePid $childId) -and -not [IO.File]::Exists($env:DSR_TEST_UPGRADE_LATE))
        } finally {
            if (-not $worker.HasExited) { $worker.Kill($true); $null = $worker.WaitForExit(5000) }
            $worker.Dispose()
        }
    } else {
        $script:skipped += 2
        Write-Host 'SKIP: orphan and worker-death JobObject custody require native Windows.'
    }
    Write-Host ("Windows upgrade verification: $script:passed passed, $script:skipped skipped")
} finally {
    foreach ($name in $environmentNames) { [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name]) }
    if ([IO.Directory]::Exists($work)) {
        try { [IO.Directory]::Delete($work, $true) } catch { Write-Warning ('Retained test diagnostics: ' + $work) }
    }
}
