# Native Windows tests exercise real CreateProcess/JobObject custody. On other
# PowerShell 7.4+ hosts only the platform observation is explicitly substituted;
# that portable lane does not qualify Windows process or filesystem behavior.
param([switch]$RequireNative, [switch]$RequireCompilers)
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

try {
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
