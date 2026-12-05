# Windows runs use the production CMD launcher and Win32 handles. The explicit
# Linux Cargo mode shares the cache test's documented OS/process adapters; its
# real builds establish context semantics. The guard-only mode names its own
# three native-boundary adapters. Neither portable mode establishes Win32 proof.
[CmdletBinding()]
param([switch]$PortableStorageSemantics, [string]$BashPath, [switch]$ToolchainOnly, [switch]$CfgOnly,
    [switch]$BuildGuardOnly, [switch]$OutputDirectoriesOnly)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# This focused entry point does not initialize Cargo or use its OS adapters.
# Portable runs compile the actual generated C# and check command construction;
# only Windows runs exercise CreateProcess, sharing exclusions and Job Objects.
function Invoke-DsrBuildGuardChecks {
    $nativeWindows = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT
    if (-not $nativeWindows -and -not $PortableStorageSemantics) {
        throw 'Native Windows is required; use -PortableStorageSemantics only for generator checks.'
    }
    if ($nativeWindows -and $PortableStorageSemantics) { throw 'Portable adapters are forbidden on Windows.' }
    $script:BuildGuardChecks = 0
    $guardWork = Join-Path ([IO.Path]::GetTempPath()) ('dsr-build-guard-' + [Guid]::NewGuid().ToString('N'))
    $null = [IO.Directory]::CreateDirectory($guardWork)
    Write-Output "Retained build guard fixtures: $guardWork"
    $guardModule = (Resolve-Path (Join-Path $PSScriptRoot '../../src/act_runner.sh')).Path
    $guardUtf8 = [Text.UTF8Encoding]::new($false)
    if ($BashPath) { $guardBash = $BashPath }
    elseif ($nativeWindows) {
        $guardGit = (Get-Command git -CommandType Application | Select-Object -First 1).Source
        $guardBash = Join-Path (Split-Path -Parent (Split-Path -Parent $guardGit)) 'bin/bash.exe'
    } else { $guardBash = (Get-Command bash -CommandType Application | Select-Object -First 1).Source }
    if (-not (Test-Path -LiteralPath $guardBash -PathType Leaf)) { throw 'Git Bash is required for build guard generation.' }

    function Guard-Check {
        param([string]$Label, [bool]$Condition)
        if (-not $Condition) { throw "FAIL $Label" }
        $script:BuildGuardChecks++
        Write-Output "PASS $Label"
    }
    function Guard-Invoke {
        param([string]$Executable, [string[]]$Arguments, [hashtable]$Environment=@{})
        $info = [Diagnostics.ProcessStartInfo]::new()
        $info.FileName = $Executable
        $info.UseShellExecute = $false
        $info.RedirectStandardInput = $true
        $info.RedirectStandardOutput = $true
        $info.RedirectStandardError = $true
        $info.StandardOutputEncoding = $guardUtf8
        $info.StandardErrorEncoding = $guardUtf8
        foreach ($argument in $Arguments) { $info.ArgumentList.Add($argument) }
        foreach ($entry in $Environment.GetEnumerator()) { $info.Environment[$entry.Key] = $entry.Value }
        $process = [Diagnostics.Process]::new()
        $process.StartInfo = $info
        try {
            $null = $process.Start()
            $process.StandardInput.Close()
            $stdout = $process.StandardOutput.ReadToEndAsync()
            $stderr = $process.StandardError.ReadToEndAsync()
            if (-not $process.WaitForExit(120000)) { $process.Kill($true); throw "Build guard fixture timed out: $Executable" }
            return [pscustomobject]@{ExitCode=$process.ExitCode; Stdout=$stdout.GetAwaiter().GetResult(); Stderr=$stderr.GetAwaiter().GetResult()}
        } finally { $process.Dispose() }
    }
    function Guard-Generate {
        param([string]$Name, [string]$Body, [int]$Seconds=30)
        $case = Join-Path $guardWork $Name
        $launcher = Join-Path $case "launcher 日本語 ' quoted"
        $null = [IO.Directory]::CreateDirectory($launcher)
        $inputPath = Join-Path $case 'source.ps1'
        $outputPath = Join-Path $launcher 'build.ps1'
        [IO.File]::WriteAllText($inputPath,$Body,$guardUtf8)
        $generator = 'source "$1" || exit $?; _act_windows_build_guard_script "$2" "$(cat "$3")"'
        $generated = Guard-Invoke $guardBash @('-c',$generator,'_',
            $guardModule.Replace('\','/'),[string]$Seconds,$inputPath.Replace('\','/'))
        if ($generated.ExitCode -ne 0) { throw "Guard generation failed: $($generated.Stderr)" }
        [IO.File]::WriteAllText($outputPath,$generated.Stdout,$guardUtf8)
        return [pscustomobject]@{Path=$outputPath; Case=$case; Directory=$launcher;
            Payload=(Join-Path $launcher 'payload.ps1'); Source=$Body; Generated=$generated.Stdout}
    }

    $marker = Join-Path $guardWork 'large-result.json'
    $literal = "日本語 ' quoted `" double and spaces"
    $largeBody = ("# Private native runtime padding; must remain inspectable.`n" * 4000) + @'
$writeRefused=$false; $renameRefused=$false; $directoryRefused=$false; $ancestorRefused=$false
try { $probe=[IO.File]::Open($PSCommandPath,[IO.FileMode]::Open,[IO.FileAccess]::Write,[IO.FileShare]::ReadWrite); $probe.Dispose() } catch { $writeRefused=$true }
try { [IO.File]::Move($PSCommandPath,$PSCommandPath+'.moved') } catch { $renameRefused=$true }
try { [IO.Directory]::Move($PSScriptRoot,$PSScriptRoot+'.moved') } catch { $directoryRefused=$true }
$ancestor=[IO.Path]::GetDirectoryName($PSScriptRoot)
try { [IO.Directory]::Move($ancestor,$ancestor+'.moved') } catch { $ancestorRefused=$true }
$value=[pscustomobject]@{literal='日本語 '' quoted " double and spaces'; path=$PSCommandPath;
    command=[Environment]::CommandLine; write_refused=$writeRefused; rename_refused=$renameRefused;
    directory_refused=$directoryRefused; ancestor_refused=$ancestorRefused}
'@
    $largeBody += "`n[IO.File]::WriteAllText('" + $marker.Replace("'","''") + "',(`$value | ConvertTo-Json -Compress),[Text.UTF8Encoding]::new(`$false))`nexit 37"
    $large = Guard-Generate 'large' $largeBody
    $oldEncoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($largeBody))
    Guard-Check 'real generator retains a payload beyond Linux and Windows argument budgets' (
        $guardUtf8.GetByteCount($largeBody) -gt 131072 -and $oldEncoded.Length -gt 32767)
    $tokens = $null; $parseErrors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($large.Path,[ref]$tokens,[ref]$parseErrors)
    Guard-Check 'complete generated guard parses as PowerShell' ($parseErrors.Count -eq 0)
    $payloadAssignment = $ast.Find({ param($node)
        $node -is [Management.Automation.Language.AssignmentStatementAst] -and
        $node.Left -is [Management.Automation.Language.VariableExpressionAst] -and
        $node.Left.VariablePath.UserPath -ceq 'dsrBuildScript'
    },$true)
    $payloadLiteral = @($payloadAssignment.Right.FindAll({ param($node)
        $node -is [Management.Automation.Language.StringConstantExpressionAst]
    },$true))
    Guard-Check 'PowerShell parses the exact large Unicode source literal' (
        $payloadLiteral.Count -eq 1 -and $payloadLiteral[0].Value -ceq $largeBody)
    $addType = @($ast.FindAll({ param($node)
        $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Add-Type'
    },$true))
    Guard-Check 'generated guard exposes one inspectable native supervisor definition' (
        $addType.Count -eq 1 -and $addType[0].CommandElements[2] -is [Management.Automation.Language.StringConstantExpressionAst])
    Add-Type -TypeDefinition $addType[0].CommandElements[2].Value
    $selected = 'C:\Program Files\PowerShell\7\pwsh.exe'
    $path = "C:\build 日本語 ' quoted\payload.ps1"
    $command = [DSRNativeBuildGuard]::BuildCommand($selected,$path)
    Guard-Check 'native command contains only the explicit executable and quoted file path' (
        $command -ceq ('"'+$selected+'" -NoProfile -NonInteractive -File "'+$path+'"') -and
        $command.Length -lt 32767 -and $command -notmatch 'EncodedCommand')
    foreach ($invalid in @('',"C:\bad`"path.ps1","C:\bad`npath.ps1","C:\bad`rpath.ps1",("C:\bad"+[char]0+'path.ps1'),'C:\trailing\',('C:\'+('x'*32767)+'.ps1'))) {
        $refused = $false
        try { $null = [DSRNativeBuildGuard]::BuildCommand($selected,$invalid) } catch { $refused = $true }
        Guard-Check 'ambiguous or oversized child script arguments are refused' $refused
    }
    if (-not $nativeWindows) {
        # Replace exactly the three Win32 boundary calls, preserving every
        # generated creation/flush/scan/hash/finally statement. These adapters
        # provide portable file handles and a genuine pwsh child, but never
        # claim Windows sharing, reparse or Job Object enforcement.
        $portableAdapter = @'
Add-Type -TypeDefinition @"
using System;
using System.Diagnostics;
using System.IO;
public static class DSRPortableBuildGuard {
    public static IDisposable[] HoldDirectory(string path) {
        if (!Directory.Exists(path)) throw new IOException("Missing fixture directory");
        return new IDisposable[0];
    }
    public static FileStream OpenPayload(string path) {
        if (Environment.GetEnvironmentVariable("DSR_GUARD_PORTABLE_FAULT") == "drift")
            File.AppendAllText(path, "# changed after creation");
        return new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
    }
    public static int Run(string application, string script, int seconds) {
        ProcessStartInfo info = new ProcessStartInfo();
        info.FileName = Environment.ProcessPath;
        info.UseShellExecute = false;
        info.ArgumentList.Add("-NoProfile");
        info.ArgumentList.Add("-NonInteractive");
        info.ArgumentList.Add("-File");
        info.ArgumentList.Add(script);
        using (Process process = Process.Start(info)) {
            if (!process.WaitForExit(checked(seconds * 1000))) {
                process.Kill(true); process.WaitForExit(); return 124;
            }
            return process.ExitCode;
        }
    }
}
"@
'@
        function Guard-PortableProgram {
            param([string]$Name, [string]$Body)
            $program = Guard-Generate $Name $Body
            $adapted = $program.Generated
            foreach ($method in @('HoldDirectory','OpenPayload','Run')) {
                $boundary = '[DSRNativeBuildGuard]::'+$method+'('
                if ([regex]::Matches($adapted,[regex]::Escape($boundary)).Count -ne 1) {
                    throw "Expected one explicit native boundary: $method"
                }
                $adapted = $adapted.Replace($boundary,('[DSRPortableBuildGuard]::'+$method+'('))
            }
            $program.Path = Join-Path $program.Directory 'portable.ps1'
            [IO.File]::WriteAllText($program.Path,($portableAdapter+"`n"+$adapted),$guardUtf8)
            return $program
        }
        $portablePrograms = Join-Path $guardWork 'portable-program-files'
        $null = [IO.Directory]::CreateDirectory($portablePrograms)
        $portableEnvironment = @{ProgramFiles=$portablePrograms}
        $portableMarker = Join-Path $guardWork 'portable-result.txt'
        $portableBody = ("# Retained portable staging runtime.`n"*6000) +
            "[IO.File]::WriteAllText('"+$portableMarker.Replace("'","''")+"','"+$literal.Replace("'","''")+"',[Text.UTF8Encoding]::new(`$false))`nexit 37"
        $portable = Guard-PortableProgram 'portable-large' $portableBody
        $result = Guard-Invoke ([Environment]::ProcessPath) @('-NoProfile','-NonInteractive','-File',$portable.Path) $portableEnvironment
        [IO.File]::WriteAllText((Join-Path $guardWork 'portable-large.stderr'),$result.Stderr,$guardUtf8)
        Guard-Check 'portable staging executes a genuine large file child with its exact exit and Unicode' (
            $result.ExitCode -eq 37 -and [IO.File]::ReadAllText($portableMarker) -ceq $literal)
        $withBom = [Text.UTF8Encoding]::new($true)
        $expected = $withBom.GetPreamble() + $withBom.GetBytes($portableBody)
        Guard-Check 'portable generated file creation retains exact BOM and payload bytes' (
            [Convert]::ToBase64String([IO.File]::ReadAllBytes($portable.Payload)) -ceq [Convert]::ToBase64String([byte[]]$expected))
        $released = [IO.File]::Open($portable.Payload,[IO.FileMode]::Open,[IO.FileAccess]::Write,[IO.FileShare]::None)
        $released.Dispose()
        Guard-Check 'portable completion disposes the held payload stream' $true

        $collision = Guard-PortableProgram 'portable-collision' 'exit 0'
        [IO.File]::WriteAllText($collision.Payload,'retained original',$guardUtf8)
        $result = Guard-Invoke ([Environment]::ProcessPath) @('-NoProfile','-NonInteractive','-File',$collision.Path) $portableEnvironment
        Guard-Check 'portable exclusive creation refuses existing bytes before child launch' (
            $result.ExitCode -ne 0 -and [IO.File]::ReadAllText($collision.Payload) -ceq 'retained original')

        $faultMarker = Join-Path $guardWork 'unexpected-child.txt'
        $faultBody = "[IO.File]::WriteAllText('"+$faultMarker.Replace("'","''")+"','unexpected'); exit 0"
        $drift = Guard-PortableProgram 'portable-drift' $faultBody
        $result = Guard-Invoke ([Environment]::ProcessPath) @('-NoProfile','-NonInteractive','-File',$drift.Path) `
            @{ProgramFiles=$portablePrograms; DSR_GUARD_PORTABLE_FAULT='drift'}
        Guard-Check 'portable held-byte hash refuses changed source before execution' (
            $result.ExitCode -ne 0 -and $result.Stderr -match 'Native build payload digest mismatch' -and
            -not (Test-Path -LiteralPath $faultMarker))
        $released = [IO.File]::Open($drift.Payload,[IO.FileMode]::Open,[IO.FileAccess]::Write,[IO.FileShare]::None)
        $released.Dispose()
        Guard-Check 'portable hash refusal still disposes its held payload stream' $true

        $scannerDirectory = Join-Path $portablePrograms 'Windows Defender'
        $null = [IO.Directory]::CreateDirectory($scannerDirectory)
        $scanner = Join-Path $scannerDirectory 'MpCmdRun.exe'
        [IO.File]::WriteAllText($scanner,"#!/bin/sh`necho scanner-progress`nexit 0`n",$guardUtf8)
        [IO.File]::SetUnixFileMode($scanner,[IO.UnixFileMode]493)
        $protocol = Guard-PortableProgram 'portable-scan-output' "Write-Output '[]'"
        $result = Guard-Invoke ([Environment]::ProcessPath) @('-NoProfile','-NonInteractive','-File',$protocol.Path) $portableEnvironment
        Guard-Check 'payload scanner progress stays off the observation JSON stream' (
            $result.ExitCode -eq 0 -and $result.Stdout.Trim() -ceq '[]' -and $result.Stderr -match 'scanner-progress')
        [IO.File]::WriteAllText($scanner,"#!/bin/sh`nexit 42`n",$guardUtf8)
        $scan = Guard-PortableProgram 'portable-scan-refusal' $faultBody
        $result = Guard-Invoke ([Environment]::ProcessPath) @('-NoProfile','-NonInteractive','-File',$scan.Path) $portableEnvironment
        Guard-Check 'portable scanner failure remains fatal before payload execution' (
            $result.ExitCode -ne 0 -and $result.Stderr -match 'Native build payload security scan failed' -and
            -not (Test-Path -LiteralPath $faultMarker))
        Write-Output "Build guard portable generator/file checks: $script:BuildGuardChecks passed; native Win32 execution intentionally not run"
        return
    }

    # A genuine legacy launch of these same bytes must fail at Windows process
    # creation. No production validation or test assertions are substituted.
    $legacyInfo = [Diagnostics.ProcessStartInfo]::new()
    $legacyInfo.FileName = [Environment]::ProcessPath
    $legacyInfo.UseShellExecute = $false
    $legacyInfo.Arguments = '-NoProfile -NonInteractive -EncodedCommand ' + $oldEncoded
    $legacyProcess = [Diagnostics.Process]::new(); $legacyProcess.StartInfo = $legacyInfo
    $legacyError = 0
    try { if ($legacyProcess.Start()) { $legacyProcess.Kill($true); $legacyProcess.WaitForExit() } }
    catch {
        $legacyFailure = $_.Exception
        while ($null -ne $legacyFailure.InnerException) { $legacyFailure = $legacyFailure.InnerException }
        if ($legacyFailure -isnot [ComponentModel.Win32Exception]) { throw }
        $legacyError = $legacyFailure.NativeErrorCode
    }
    finally { $legacyProcess.Dispose() }
    Guard-Check 'legacy encoded child launch exceeds the actual Windows process limit' (
        $legacyError -eq 206 -and -not (Test-Path -LiteralPath $marker))

    $result = Guard-Invoke ([Environment]::ProcessPath) @('-NoProfile','-NonInteractive','-File',$large.Path)
    [IO.File]::WriteAllText((Join-Path $guardWork 'large.stdout'),$result.Stdout,$guardUtf8)
    [IO.File]::WriteAllText((Join-Path $guardWork 'large.stderr'),$result.Stderr,$guardUtf8)
    Guard-Check 'large native payload executes and retains the exact nonzero exit' ($result.ExitCode -eq 37)
    $observed = [IO.File]::ReadAllText($marker) | ConvertFrom-Json
    Guard-Check 'native file launch preserves Unicode and quoting without payload argv' (
        $observed.literal -ceq $literal -and $observed.path -ceq $large.Payload -and
        $observed.command.Length -lt 32767 -and $observed.command -notmatch 'EncodedCommand')
    Guard-Check 'native handles exclude payload writes, deletion and ancestor substitution' (
        $observed.write_refused -and $observed.rename_refused -and
        $observed.directory_refused -and $observed.ancestor_refused)
    $withBom = [Text.UTF8Encoding]::new($true)
    $expected = $withBom.GetPreamble() + $withBom.GetBytes($largeBody)
    Guard-Check 'retained child file contains the exact admitted bytes with a UTF-8 BOM' (
        [Convert]::ToBase64String([IO.File]::ReadAllBytes($large.Payload)) -ceq [Convert]::ToBase64String([byte[]]$expected))
    $released = [IO.File]::Open($large.Payload,[IO.FileMode]::Open,[IO.FileAccess]::Write,[IO.FileShare]::None)
    $released.Dispose()
    Guard-Check 'payload custody releases after the guarded process finishes' $true

    $success = Guard-Generate 'success' 'exit 0'
    $result = Guard-Invoke ([Environment]::ProcessPath) @('-NoProfile','-NonInteractive','-File',$success.Path)
    Guard-Check 'zero exit survives native Job Object cleanup' ($result.ExitCode -eq 0)
    $collision = Guard-Generate 'collision' 'exit 0'
    [IO.File]::WriteAllText($collision.Payload,'retained original',$guardUtf8)
    $result = Guard-Invoke ([Environment]::ProcessPath) @('-NoProfile','-NonInteractive','-File',$collision.Path)
    Guard-Check 'exclusive creation refuses existing payloads without changing their bytes' (
        $result.ExitCode -ne 0 -and [IO.File]::ReadAllText($collision.Payload) -ceq 'retained original')

    $linked = Join-Path $guardWork 'linked-launcher'
    $null = New-Item -ItemType Junction -Path $linked -Target $success.Directory
    $linkRefused = $false; $linkedHandles = @()
    try { $linkedHandles = [DSRNativeBuildGuard]::HoldDirectory($linked) } catch { $linkRefused = $true }
    finally { foreach ($handle in $linkedHandles) { $handle.Dispose() } }
    Guard-Check 'native directory custody refuses a reparse ancestor' $linkRefused

    $timeoutMarker = Join-Path $guardWork 'timeout-descendant.pid'
    $timeoutChild = Join-Path $guardWork 'timeout-descendant.ps1'
    [IO.File]::WriteAllText($timeoutChild,('[IO.File]::WriteAllText('''+$timeoutMarker.Replace("'","''")+''',[string]$PID); Start-Sleep -Seconds 60'),$guardUtf8)
    $timeoutBody = @'
$info=[Diagnostics.ProcessStartInfo]::new()
$info.FileName=Join-Path $PSHOME 'pwsh.exe'
if (-not (Test-Path -LiteralPath $info.FileName)) { $info.FileName=Join-Path $PSHOME 'powershell.exe' }
$info.UseShellExecute=$false
'@
    $timeoutBody += "`n`$info.Arguments='-NoProfile -NonInteractive -File `""+$timeoutChild.Replace("'","''")+"`"'`n`$child=[Diagnostics.Process]::Start(`$info)`nStart-Sleep -Seconds 60"
    $timed = Guard-Generate 'timeout' $timeoutBody 10
    $result = Guard-Invoke ([Environment]::ProcessPath) @('-NoProfile','-NonInteractive','-File',$timed.Path)
    Guard-Check 'native guard timeout retains exit 124 after file launch' ($result.ExitCode -eq 124)
    $descendant = [int][IO.File]::ReadAllText($timeoutMarker)
    $descendantStopped = $false
    $deadline = [DateTime]::UtcNow.AddSeconds(5)
    do {
        $remaining = Get-Process -Id $descendant -ErrorAction SilentlyContinue
        if ($null -eq $remaining) { $descendantStopped = $true; break }
        try { $descendantStopped = $remaining.HasExited } finally { $remaining.Dispose() }
        if ($descendantStopped) { break }
        Start-Sleep -Milliseconds 50
    } while ([DateTime]::UtcNow -lt $deadline)
    Guard-Check 'timeout closes the owned job and stops the genuine descendant' $descendantStopped
    Write-Output "Native Windows build guard checks: $script:BuildGuardChecks passed"
}

if ($BuildGuardOnly) { Invoke-DsrBuildGuardChecks; return }

$contextTestPath = $PSCommandPath
$cacheTestPath = Join-Path $PSScriptRoot 'test_cargo_cache_windows.ps1'
$moduleRoot = (Resolve-Path (Join-Path $PSScriptRoot '../../src')).Path
. $cacheTestPath -BackendPath (Join-Path $moduleRoot 'cargo_cache_windows.ps1') `
    -PortableStorageSemantics:$PortableStorageSemantics -InitializeBackendOnly
$script:ContextChecks = 0
$utf8 = [Text.UTF8Encoding]::new($false)
$work = Join-Path ([IO.Path]::GetTempPath()) ('dsr-cargo-context-' + [Guid]::NewGuid().ToString('N'))
$null = [IO.Directory]::CreateDirectory($work)
Write-Output "Retained context fixtures: $work"

function Check {
    param([string]$Label, [bool]$Condition)
    if (-not $Condition) { throw "FAIL $Label" }
    $script:ContextChecks++
    Write-Output "PASS $Label"
}
function Refused {
    param([string]$Label, [scriptblock]$Action, [string]$Pattern='')
    $failure = $null
    try { $null = & $Action } catch { $failure = $_ }
    Check $Label ($null -ne $failure)
    if ($Pattern -and $failure.Exception.Message -notmatch $Pattern) {
        throw "Wrong refusal for ${Label}: $($failure.Exception.Message)"
    }
}
function Write-Text {
    param([string]$Path, [string]$Text)
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    [IO.File]::WriteAllText($Path, $Text, $utf8)
}
function Invoke-Exe {
    param([string]$Path, [string[]]$Arguments, [switch]$ExpectFailure)
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $Path
    $info.UseShellExecute = $false
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    foreach ($argument in $Arguments) { $info.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $info
    try {
        $null = $process.Start()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(120000)) { $process.Kill($true); throw "Timed out: $Path" }
        $result = [pscustomobject]@{ExitCode=$process.ExitCode; Stdout=$stdout.GetAwaiter().GetResult(); Stderr=$stderr.GetAwaiter().GetResult()}
        if (-not $ExpectFailure -and $result.ExitCode -ne 0) { throw "Command failed: $Path $($Arguments -join ' ')`n$($result.Stderr)" }
        return $result
    } finally { $process.Dispose() }
}
function Invoke-ContextChecked {
    param($Context, [string]$Operation)
    $result = Invoke-DsrCargoContext -Context $Context -Operation $Operation -CaptureOutput
    if ($result.ExitCode -ne 0) { throw "Cargo context $Operation failed: $($result.Stderr)" }
    return $result
}
function Copy-MutableLinker {
    param([string]$Original,[string]$Directory)
    $null=[IO.Directory]::CreateDirectory($Directory)
    $path=Join-Path $Directory ([IO.Path]::GetFileName($Original))
    [IO.File]::Copy($Original,$path)
    $environment=@()
    if ($script:WindowsHost) {
        # MSVC's private PDB/runtime DLLs remain unchanged beside the copy.
        foreach ($dll in [IO.Directory]::EnumerateFiles([IO.Path]::GetDirectoryName($Original),'*.dll')) {
            [IO.File]::Copy($dll,(Join-Path $Directory ([IO.Path]::GetFileName($dll))))
        }
        $pdbServer=Join-Path ([IO.Path]::GetDirectoryName($Original)) 'mspdbsrv.exe'
        if (Test-Path -LiteralPath $pdbServer -PathType Leaf) {
            [IO.File]::Copy($pdbServer,(Join-Path $Directory 'mspdbsrv.exe'))
        }
    } else {
        [IO.File]::SetUnixFileMode($path,[IO.File]::GetUnixFileMode($Original))
        # GCC discovers private executables and plugins relative to argv[0].
        # Preserve its actual installed support prefix while copying its EXE.
        $libgcc=(Invoke-Exe $Original @('-print-libgcc-file-name')).Stdout.Trim()
        if (-not (Test-Path -LiteralPath $libgcc -PathType Leaf)) { throw 'Portable mutation fixture requires the genuine GCC support directory' }
        $supportDirectory=[IO.Path]::GetDirectoryName($libgcc)
        $supportPrefix=[IO.Path]::GetDirectoryName([IO.Path]::GetDirectoryName($supportDirectory))
        $environment+='GCC_EXEC_PREFIX=' + $supportPrefix + [IO.Path]::DirectorySeparatorChar
    }
    return @{Path=$path; Environment=$environment}
}
function Invoke-GeneratedContext {
    param([ValidateSet('Metadata','Build','Finish')][string]$Operation,
        [string]$BuildCommand, [string[]]$ConfiguredEnvironment, [string]$Suffix, $Admission,
        [switch]$ExpectFailure)
    $generator = @'
source "$1" || exit $?
shift
_act_windows_cargo_cache_runtime() { :; }
_act_windows_cargo_context_runtime() { :; }
_act_windows_cargo_sources_runtime() { :; }
case "$1" in
Metadata)
    _act_windows_private_cargo_home_script "$2" "$3" || exit $?
    _act_windows_cargo_metadata_body "$4" "$5" || exit $?
    printf '%s\n' '$dsrPrivateSummary | ConvertTo-Json -Compress -Depth 100; exit 0'
    ;;
Build)
    _act_windows_strict_cargo_build_script "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9"
    ;;
Finish)
    exec 3>&1
    _act_windows_cache_command() { printf '%s\n' "$3" >&3; return 75; }
    _act_finish_windows_private_cargo_home fixture-host "$2" "$3" "$4" "$5" "$6" "$7" "$8"
    result=$?
    [[ "$result" -eq 75 ]] || exit 1
    ;;
esac
'@
    $sourceArgument = if ($script:WindowsHost) { $source.Replace('\','/') } else { 'C:/dsr-context-source' }
    $homeArgument = if ($null -eq $Admission) { '' }
        elseif ($script:WindowsHost) { $Admission.cargo_home } else { 'C:/dsr-context-home' }
    $arguments = @('-c',$generator,'_', (Join-Path $moduleRoot 'act_runner.sh').Replace('\','/'), $Operation)
    if ($Operation -eq 'Metadata') { $arguments += @($sourceArgument,$Suffix,$BuildCommand,($ConfiguredEnvironment -join "`n")) }
    elseif ($Operation -eq 'Build') { $arguments += @($sourceArgument,$homeArgument,$BuildCommand,($ConfiguredEnvironment -join "`n"),
        $Admission.cargo_context.fingerprint,$Admission.cargo_context.receipt_sha256,$Admission.receipt_sha256,
        ($Admission.dependency_sources | ConvertTo-Json -Compress -Depth 100)) }
    else { $arguments += @($homeArgument,$Admission.receipt_sha256,$sourceArgument,
        ($Admission.dependency_sources | ConvertTo-Json -Compress -Depth 100),$BuildCommand,($ConfiguredEnvironment -join "`n"),
        ($Admission.cargo_context | ConvertTo-Json -Compress -Depth 100)) }
    $generated = Invoke-Exe $bash $arguments
    $body = $generated.Stdout
    if (-not $script:WindowsHost) {
        # Literal fixture root mapping only. The generated program and context
        # algorithm execute unchanged, using the explicitly loaded OS adapters.
        $body = $body.Replace('C:/dsr-context-source',$source)
        if ($null -ne $Admission) { $body = $body.Replace('C:/dsr-context-home',$Admission.cargo_home) }
    }
    $programPath = Join-Path $work ('generated-' + [Guid]::NewGuid().ToString('N') + '.ps1')
    Write-Text $programPath $body
    $childArguments = @('-NoLogo','-NoProfile','-NonInteractive','-File',$cacheTestPath,
        '-BackendPath',(Join-Path $moduleRoot 'cargo_cache_windows.ps1'),'-GeneratedScriptPath',$programPath)
    if ($PortableStorageSemantics) { $childArguments += '-PortableStorageSemantics' }
    return Invoke-Exe ([Environment]::ProcessPath) $childArguments -ExpectFailure:$ExpectFailure
}

function Invoke-DsrCargoOutputDirectoryChecks {
    $selectedCompiler=(Get-Command rustc -CommandType Application | Select-Object -First 1).Source
    $selectedSysroot=(Invoke-Exe $selectedCompiler @('--print','sysroot')).Stdout.Trim()
    $toolExtension=if ($script:WindowsHost) { '.exe' } else { '' }
    $compilerPath=Resolve-DsrCargoPhysicalToolPath (Join-Path $selectedSysroot ('bin/rustc'+$toolExtension))
    $cargoPath=Join-Path $selectedSysroot ('bin/cargo'+$toolExtension)
    $version=(Invoke-Exe $compilerPath @('-vV')).Stdout
    if ($version -cnotmatch '(?m)^host: ([A-Za-z0-9_]+(?:-[A-Za-z0-9_]+){2,})\r?$') { throw 'Fixture rustc did not report a target' }
    $triple=$Matches[1]
    $outputRoot=Join-Path $work 'cargo-output-directories'
    $outputSource=Join-Path $outputRoot 'source'
    Write-Text (Join-Path $outputSource 'Cargo.toml') @'
[package]
name='outputtool'
version='1.0.0'
edition='2021'
[features]
selected=[]
[profile.ship]
inherits='release'
opt-level=0
[[bin]]
name='outputtool'
path='src/main.rs'
[[bin]]
name='outputhelper'
path='src/main.rs'
'@
    Write-Text (Join-Path $outputSource 'src/main.rs') 'fn main() { println!("{}", if cfg!(feature="selected") { "fresh-selected-output" } else { "wrong-features" }); }'
    $null=Invoke-Exe $cargoPath @('generate-lockfile','--offline','--manifest-path',(Join-Path $outputSource 'Cargo.toml'))
    $priorTarget=''
    foreach ($case in @(
        @{Name='relative'; Profile='debug'; Flags=''; Directory='../shared-relative'; Attached=$false},
        @{Name='absolute'; Profile='release'; Flags=' --release'; Directory=(Join-Path $outputRoot 'shared-absolute'); Attached=$true},
        @{Name='custom-profile'; Profile='ship'; Flags=' --profile ship'; Directory=(Join-Path $outputRoot 'shared quoted directory'); Attached=$false},
        @{Name='retry'; Profile='debug'; Flags=''; Directory='../shared-relative'; Attached=$false}
    )) {
        $caseRoot=Join-Path $outputRoot $case.Name
        $privateTarget=Join-Path $caseRoot 'private target'
        $privateHome=Join-Path $caseRoot 'cargo-home'
        $null=[IO.Directory]::CreateDirectory($privateHome)
        $sharedRoot=if ([IO.Path]::IsPathRooted($case.Directory)) { $case.Directory } else { [IO.Path]::GetFullPath((Join-Path $outputSource $case.Directory)) }
        $sharedFile=Join-Path $sharedRoot ($triple+'/'+$case.Profile+'/outputtool'+$toolExtension)
        Write-Text $sharedFile ('retained-shared-decoy-'+$case.Name)
        $sharedHash=(Get-FileHash -LiteralPath $sharedFile -Algorithm SHA256).Hash
        $selector=if ($case.Attached) { ConvertTo-DsrCargoLiteralArgument ('--target-dir='+$case.Directory) }
            else { '--target-dir '+(ConvertTo-DsrCargoLiteralArgument $case.Directory) }
        $command=(ConvertTo-DsrCargoLiteralArgument $cargoPath)+' build --bins --locked --offline --features selected'+$case.Flags+' '+$selector
        $environment=@("CARGO_TARGET_DIR=$privateTarget","CARGO_BUILD_TARGET=$triple","RUSTC=$compilerPath")
        $context=New-DsrCargoContext -BuildCommand $command -SourceRoot $outputSource -CargoHome $privateHome -Environment $environment -ExpectedTarget $triple
        $result=Invoke-ContextChecked $context Build
        Check ($case.Name+' real Cargo compilation succeeds') ($result.ExitCode -eq 0)
        foreach ($binary in @('outputtool','outputhelper')) {
            $artifact=Join-Path $privateTarget ($triple+'/'+$case.Profile+'/'+$binary+$toolExtension)
            Check ($case.Name+' collects fresh '+$binary+' from the private selected profile') (Test-Path -LiteralPath $artifact -PathType Leaf)
            Check ($case.Name+' executable retains requested feature selection') ((Invoke-Exe $artifact @()).Stdout.Trim() -ceq 'fresh-selected-output')
        }
        Check ($case.Name+' leaves shared output bytes untouched') ((Get-FileHash -LiteralPath $sharedFile -Algorithm SHA256).Hash -ceq $sharedHash)
        Check ($case.Name+' uses a different attempt output directory') ($privateTarget -cne $priorTarget)
        $priorTarget=$privateTarget
        Check ($case.Name+' retains the requested command independently of execution') ($context.BuildCommand -ceq $command -and $context.EffectiveBuildCommand -cne $command)
        $again=Get-DsrCargoContextSelection -BuildCommand $context.EffectiveBuildCommand -SourceRoot $outputSource -Environment $context.Environment -ExpectedTarget $triple
        Check ($case.Name+' output normalization is idempotent') ($again.EffectiveBuildCommand -ceq $context.EffectiveBuildCommand)

        if ($case.Name -ceq 'relative') {
            $ordinaryTarget=Join-Path $caseRoot 'ordinary private target'
            $ordinaryEnvironment=New-DsrCargoContextEnvironment -CargoHome $privateHome -Environment @("CARGO_TARGET_DIR=$ordinaryTarget","CARGO_BUILD_TARGET=$triple","RUSTC=$compilerPath")
            $ordinaryCommand=ConvertTo-DsrCargoIsolatedBuildCommand -BuildCommand $command -SourceRoot $outputSource -Environment $ordinaryEnvironment.Environment
            $ordinaryContext=[pscustomobject]@{SourceRoot=$outputSource; Environment=$ordinaryEnvironment.Environment;
                CmdPath=(Get-DsrCargoCmdPath $ordinaryEnvironment.Environment)}
            $ordinary=Invoke-DsrCargoCommand -Context $ordinaryContext -Command $ordinaryCommand -CaptureOutput $true
            Check 'ordinary literal producer builds into its own private attempt' ($ordinary.ExitCode -eq 0 -and
                (Test-Path -LiteralPath (Join-Path $ordinaryTarget ($triple+'/debug/outputtool'+$toolExtension)) -PathType Leaf))
            Check 'ordinary producer also preserves the shared decoy' ((Get-FileHash -LiteralPath $sharedFile -Algorithm SHA256).Hash -ceq $sharedHash)
            $other=New-DsrCargoContext -BuildCommand ($command.Replace('../shared-relative','../other-requested-output')) -SourceRoot $outputSource -CargoHome $privateHome -Environment $environment -ExpectedTarget $triple
            Check 'different requested selectors retain different context authority after normalization' (
                $other.EffectiveBuildCommand -ceq $context.EffectiveBuildCommand -and $other.Fingerprint -cne $context.Fingerprint)
            $effective=$context.EffectiveBuildCommand
            $context.EffectiveBuildCommand+=' --quiet'
            Refused 'changing only the effective compiler command refuses launch' { Invoke-DsrCargoContext -Context $context -Operation Build } 'context changed before launch'
            $context.EffectiveBuildCommand=$effective
        }
    }

    $environment=@{CARGO_TARGET_DIR=(Join-Path $outputRoot 'refusal-private'); CARGO_BUILD_TARGET=$triple}
    foreach ($command in @(
        'cargo build --target-dir', 'cargo build --target-dir ""',
        'cargo build --target-dir first --target-dir second',
        "cargo`tbuild --target-dir out", "cargo build`t--target-dir out",
        'cargo build --target-dir "%EXPANDING%"', 'cargo build --target-dir "!EXPANDING!"',
        'cargo build --target-dir out && copy out/tool.exe final.exe',
        'cargo build --target-dir out | more', 'cargo build --target-dir out > build.log',
        'cargo build --target-dir out --config config.toml',
        'cargo rustc --target-dir out -- -C opt-level=3',
        'cargo build --target-dir out --target definitely-wrong-target'
    )) {
        Refused ('output selector refuses ambiguous or changed execution: '+$command) {
            ConvertTo-DsrCargoIsolatedBuildCommand -BuildCommand $command -SourceRoot $outputSource -Environment $environment
        }
    }
    foreach ($path in @('','relative-target','%UNTRUSTED%/target')) {
        Refused 'normalization requires an absolute literal admitted output directory' {
            ConvertTo-DsrCargoIsolatedBuildCommand -BuildCommand 'cargo build --target-dir out' -SourceRoot $outputSource -Environment @{CARGO_TARGET_DIR=$path}
        }
    }
    foreach ($opaque in @('build.cmd --target-dir old','pwsh -File build.ps1 --target-dir old','cargo build --release')) {
        Check 'ordinary opaque recipes and commands without output selectors are preserved exactly' (
            (ConvertTo-DsrCargoIsolatedBuildCommand -BuildCommand $opaque -SourceRoot $outputSource -Environment $environment) -ceq $opaque)
    }
    Check 'refused plans never create their private compiler output' (-not (Test-Path -LiteralPath $environment.CARGO_TARGET_DIR))
}

if ($OutputDirectoriesOnly) {
    Invoke-DsrCargoOutputDirectoryChecks
    Write-Output "Cargo output-directory context checks: $script:ContextChecks passed"
    return
}

function Invoke-DsrCargoCfgChecks {
    $selectedCompiler=(Get-Command rustc -CommandType Application | Select-Object -First 1).Source
    $selectedSysroot=(Invoke-Exe $selectedCompiler @('--print','sysroot')).Stdout.Trim()
    $toolExtension=if ($script:WindowsHost) { '.exe' } else { '' }
    # This focused fixture uses the genuine selected installation directly;
    # the full suite below independently exercises Rustup proxy resolution.
    $compilerPath=Resolve-DsrCargoPhysicalToolPath (Join-Path $selectedSysroot ('bin/rustc'+$toolExtension))
    $cargoPath=Join-Path $selectedSysroot ('bin/cargo'+$toolExtension)
    $hostVersion=(Invoke-Exe $compilerPath @('-vV')).Stdout
    if ($hostVersion -cnotmatch '(?m)^host: ([A-Za-z0-9_]+(?:-[A-Za-z0-9_]+){2,})\r?$') { throw 'Fixture rustc did not report a target' }
    $triple=$Matches[1]
    $cfgSource=Join-Path $work 'cfg-project'; $cfgHome=Join-Path $work 'cfg-cargo-home'
    $null=[IO.Directory]::CreateDirectory($cfgHome)
    Write-Text (Join-Path $cfgSource 'Cargo.toml') "[package]`nname='cfg-selection-probe'`nversion='1.0.0'`nedition='2021'`n"
    Write-Text (Join-Path $cfgSource 'src/main.rs') 'fn main() { println!("{}", cfg!(debug_assertions)); }'
    $cfgPath=Join-Path $cfgSource '.cargo/config.toml'
    Write-Text $cfgPath "[build]`njobs=1`n"
    $command=(ConvertTo-DsrCargoLiteralArgument $cargoPath) + ' build --release --locked --offline --target ' + $triple
    # The strict context discards ambient LIB. Carry the developer prompt's SDK
    # search path explicitly so the native linker can resolve kernel32.lib.
    $compilerEnvironment=@("RUSTC=$compilerPath")
    if ($script:WindowsHost -and $env:LIB) { $compilerEnvironment+=("LIB="+$env:LIB) }
    $baseEnvironment=$compilerEnvironment+@(('CARGO_TARGET_DIR='+(Join-Path $work 'cfg-baseline-target')))
    $baseline=New-DsrCargoContext -BuildCommand $command -SourceRoot $cfgSource -CargoHome $cfgHome -Environment $baseEnvironment -ExpectedTarget $triple
    $lockCommand=(ConvertTo-DsrCargoLiteralArgument $cargoPath) + ' generate-lockfile --offline --manifest-path ' + (ConvertTo-DsrCargoLiteralArgument (Join-Path $cfgSource 'Cargo.toml'))
    $lockResult=Invoke-DsrCargoCommand -Context $baseline -Command $lockCommand -CaptureOutput $true
    Check 'cfg fixture has a real offline Cargo lockfile' ($lockResult.ExitCode -eq 0 -and (Test-Path -LiteralPath (Join-Path $cfgSource 'Cargo.lock')))
    $linker=$baseline.ToolchainIdentity.tools.linker.selected_path
    $linkerVariable='CARGO_TARGET_'+($triple.ToUpperInvariant() -replace '[^A-Z0-9]','_')+'_LINKER'
    $targetFlagsVariable=$linkerVariable.Substring(0,$linkerVariable.Length-6)+'RUSTFLAGS'
    $cfgOutput=(Invoke-Exe $compilerPath @('--print=cfg','--target',$triple)).Stdout
    $facts=ConvertFrom-DsrCargoTargetCfg $cfgOutput
    $platform=if ($facts.Contains('windows')) { 'windows' } else { 'unix' }
    $otherPlatform=if ($platform -ceq 'windows') { 'unix' } else { 'windows' }
    foreach ($case in @(
        @{Text=('cfg('+ $platform +')'); Expected=$true},
        @{Text=('cfg('+ $otherPlatform +')'); Expected=$false},
        @{Text='cfg(all())'; Expected=$true}, @{Text='cfg(any())'; Expected=$false},
        @{Text=('cfg(not('+ $otherPlatform +'))'); Expected=$true},
        @{Text=('cfg(all('+ $platform +',not('+ $otherPlatform +'),))'); Expected=$true},
        @{Text='cfg(all(not(target_os="windows"),not(target_os="freebsd")))'; Expected=(-not $facts.Contains('target_os="windows"') -and -not $facts.Contains('target_os="freebsd"'))},
        @{Text='cfg(target_arch="x86_64")'; Expected=$facts.Contains('target_arch="x86_64"')}
    )) {
        Check ('bounded cfg semantics: '+$case.Text) ((Test-DsrCargoCfgExpression (ConvertFrom-DsrCargoCfgExpression $case.Text) $facts) -eq $case.Expected)
    }
    foreach ($expression in @('cfg(feature="hidden")','cfg(any(all(),feature="hidden"))',
        'cfg(panic="abort")','cfg(debug_assertions)','cfg(target_feature="sse2")',
        'cfg(not(unix,))','cfg(not())','cfg(not(unix,windows))','cfg(all(unix)) trailing',
        'cfg(target_os="win\\dows")',"cfg(`tunix)",'cfg(unix,windows)',
        ('cfg('+('not('*34)+'unix'+(')'*34)+')'), ('cfg(any('+('unix,'*300)+'unix))'))) {
        Refused ('unsupported cfg grammar: '+$expression.Substring(0,[Math]::Min(70,$expression.Length))) { ConvertFrom-DsrCargoCfgExpression $expression }
    }
    foreach ($malformed in @('',($cfgOutput+"unix`nunix`n"),($cfgOutput+"target_os=`"ambiguous`"`n"),
        ($cfgOutput+"bad token`n"),($cfgOutput -replace '(?m)^target_arch=.*\r?\n',''))) {
        Refused 'malformed, duplicate or incomplete compiler cfg facts are refused' { ConvertFrom-DsrCargoTargetCfg $malformed }
    }

    $matched="[target.'cfg($platform)']`nrustflags=['-C','debug-assertions=yes']`n"
    $unmatched="[target.'cfg($otherPlatform)']`nrustflags=['-C','debug-assertions=yes']`n"
    $cases=@(
        @{Name='matching'; Config=$matched; Environment=@(); Expected='true'; Flags=@('-C','debug-assertions=yes'); Source='target'; MatchCount=1},
        @{Name='nonmatching'; Config=("[build]`nrustflags=['-C','debug-assertions=no']`n"+$unmatched); Environment=@(); Expected='false'; Flags=@('-C','debug-assertions=no'); Source='build'; MatchCount=0},
        @{Name='exact-and-cfg'; Config=("[target.'$triple']`nrustflags=['-C','debug-assertions=no']`n"+$matched); Environment=@("$targetFlagsVariable=-Cdebuginfo=0"); Expected='true'; Flags=@('-C','debug-assertions=no','-Cdebuginfo=0','-C','debug-assertions=yes'); Source='target'; MatchCount=1},
        @{Name='environment'; Config=$matched; Environment=@('RUSTFLAGS=-C debug-assertions=no'); Expected='false'; Flags=@('-C','debug-assertions=no'); Source='RUSTFLAGS'; MatchCount=1},
        @{Name='environment-empty'; Config=$matched; Environment=@('RUSTFLAGS='); Expected='false'; Flags=@(); Source='RUSTFLAGS'; MatchCount=1},
        @{Name='encoded-empty'; Config=$matched; Environment=@('CARGO_ENCODED_RUSTFLAGS=','RUSTFLAGS=-C debug-assertions=yes'); Expected='false'; Flags=@(); Source='CARGO_ENCODED_RUSTFLAGS'; MatchCount=1},
        @{Name='encoded'; Config=$matched; Environment=@("CARGO_ENCODED_RUSTFLAGS=-C$([char]31)debug-assertions=yes",'RUSTFLAGS=-C debug-assertions=no'); Expected='true'; Flags=@('-C','debug-assertions=yes'); Source='CARGO_ENCODED_RUSTFLAGS'; MatchCount=1},
        @{Name='build-environment'; Config=("[build]`nrustflags=['-C','debuginfo=0']`n"+$unmatched); Environment=@('CARGO_BUILD_RUSTFLAGS=-C debug-assertions=yes'); Expected='true'; Flags=@('-C','debuginfo=0','-C','debug-assertions=yes'); Source='build'; MatchCount=0},
        @{Name='ordinal-cfg'; Config=("[target.'cfg(all($platform))']`nrustflags=['-C','debug-assertions=no']`n"+$matched); Environment=@(); Expected='true'; Flags=@('-C','debug-assertions=no','-C','debug-assertions=yes'); Source='target'; MatchCount=2},
        @{Name='cfg-linker'; Config=($matched+"linker='$linker'`n"); Environment=@(); Expected='true'; Flags=@('-C','debug-assertions=yes'); Source='target'; MatchCount=1}
    )
    foreach ($case in $cases) {
        Write-Text $cfgPath $case.Config
        $target=Join-Path $work ('cfg-target-'+$case.Name)
        $environment=$compilerEnvironment+@("CARGO_TARGET_DIR=$target")+$case.Environment
        if ($case.Name -cne 'cfg-linker') { $environment+="$linkerVariable=$linker" }
        $context=New-DsrCargoContext -BuildCommand $command -SourceRoot $cfgSource -CargoHome $cfgHome -Environment $environment -ExpectedTarget $triple
        $row=$context.ToolchainIdentity.selection.cargo_target
        Check ("cfg $($case.Name) retains typed effective flags and precedence") (
            $row.rustflags -is [array] -and $row.cfg_tables -is [array] -and $row.matched_cfg -is [array] -and
            ($row.rustflags | ConvertTo-Json -AsArray -Compress) -ceq ($case.Flags | ConvertTo-Json -AsArray -Compress) -and
            $row.rustflags_source -ceq $case.Source -and $row.matched_cfg.Count -eq $case.MatchCount)
        Check ("cfg $($case.Name) binds genuine selected compiler facts") (
            $row.cfg_probe.compiler_path -ceq $compilerPath -and
            $row.cfg_probe.compiler_sha256 -ceq (Get-DsrCargoToolFileHash $compilerPath) -and
            $row.cfg_probe.target_triple -ceq $triple -and $row.cfg_probe.sha256 -ceq (Get-DsrCacheBytesHash ($utf8.GetBytes($cfgOutput))) -and
            $row.cfg_probe.values -is [array] -and $row.cfg_probe.values.Count -eq $facts.Count)
        if ($case.Name -ceq 'cfg-linker') {
            Check 'matching cfg selects the actual attested linker' ($row.linker_source -ceq "cfg($platform)" -and $context.ToolchainIdentity.tools.linker.selected_path -ceq $linker)
        }
        $null=Invoke-ContextChecked $context Metadata
        $receiptPath=Join-Path $work ('cfg-'+$case.Name+'-receipt.json')
        $receipt=Write-DsrCargoContextReceipt -Context $context -Path $receiptPath
        $null=Invoke-ContextChecked $context Build
        $binary=Join-Path $target ($triple+'/release/cfg-selection-probe'+$(if ($script:WindowsHost) { '.exe' } else { '' }))
        Check ("real Cargo $($case.Name) executes with the recorded cfg flags") ((Invoke-Exe $binary @()).Stdout.Trim() -ceq $case.Expected)
        Assert-DsrCargoContextReceipt -Context $context -Path $receiptPath -Fingerprint $receipt.fingerprint -ReceiptSha256 $receipt.receipt_sha256
        Check ("cfg $($case.Name) keeps its held metadata receipt after compilation") $true
    }
    Write-Text $cfgPath ($matched -replace 'debug-assertions=yes','debug-assertions=no')
    Refused 'changing tracked cfg selection invalidates the held metadata receipt' {
        Assert-DsrCargoContextReceipt -Context $context -Path $receiptPath -Fingerprint $receipt.fingerprint -ReceiptSha256 $receipt.receipt_sha256
    }
    $conflicting="[target.'cfg(all($platform))']`nlinker='$linker'`n[target.'cfg($platform)']`nlinker='$linker'`n"
    Write-Text $cfgPath $conflicting
    Refused 'two matching cfg linkers are refused without an authoritative override' {
        New-DsrCargoContext -BuildCommand $command -SourceRoot $cfgSource -CargoHome $cfgHome -Environment $baseEnvironment
    } 'Multiple Cargo cfg linkers'
    $override=New-DsrCargoContext -BuildCommand $command -SourceRoot $cfgSource -CargoHome $cfgHome -Environment ($baseEnvironment+"$linkerVariable=$linker")
    Check 'an explicit target linker overrides matching cfg linker ambiguity' ($override.ToolchainIdentity.selection.cargo_target.linker_source -ceq $linkerVariable)
    $missingLinker=Join-Path $work 'unselected-linker-does-not-exist'
    Write-Text $cfgPath (($conflicting.Replace($linker,$missingLinker))+"[target.'$triple']`nlinker='$linker'`n")
    $exactOverride=New-DsrCargoContext -BuildCommand $command -SourceRoot $cfgSource -CargoHome $cfgHome -Environment $baseEnvironment
    Check 'exact target linker overrides unusable ambiguous cfg linkers' (
        $exactOverride.ToolchainIdentity.selection.cargo_target.linker_source -ceq ('target.'+$triple) -and
        $exactOverride.ToolchainIdentity.tools.linker.selected_path -ceq $linker)
    Write-Text $cfgPath (($conflicting.Replace($linker,$missingLinker))+"[target.'$triple']`nlinker='$missingLinker'`n")
    $environmentOverride=New-DsrCargoContext -BuildCommand $command -SourceRoot $cfgSource -CargoHome $cfgHome -Environment ($baseEnvironment+"$linkerVariable=$linker")
    Check 'target environment linker overrides an unusable exact linker and cfg linkers' (
        $environmentOverride.ToolchainIdentity.selection.cargo_target.linker_source -ceq $linkerVariable -and
        $environmentOverride.ToolchainIdentity.tools.linker.selected_path -ceq $linker)
    foreach ($text in @(
        "[target.'cfg(any($platform,feature=`"hidden`"))']`nrustflags=[]`n",
        "[target.'cfg($otherPlatform)']`nrustflags=['@hidden.args']`n",
        "[target.'cfg($otherPlatform)']`nrustflags=['--cfg','hidden']`n",
        "[target.'cfg($otherPlatform)']`nrustflags=['--codegen','linker=hidden']`n",
        "[target.'cfg($otherPlatform)']`nrustflags=['-Z','codegen_backend=hidden']`n",
        "[target.'$triple']`nrustflags=['-C']`n[target.'cfg($platform)']`nrustflags=['linker=hidden']`n")) {
        Write-Text $cfgPath $text
        Refused 'inactive cfg branches and concatenated executable selectors cannot receive attestation' {
            New-DsrCargoContext -BuildCommand $command -SourceRoot $cfgSource -CargoHome $cfgHome -Environment $baseEnvironment
        }
    }
    Write-Text $cfgPath $matched
    foreach ($entry in @('CARGO_UNSTABLE_HOST_CONFIG=','RUSTFLAGS=--cfg hidden',"$linkerVariable=")) {
        Refused ('ambiguous cfg environment is refused: '+$entry) {
            New-DsrCargoContext -BuildCommand $command -SourceRoot $cfgSource -CargoHome $cfgHome -Environment ($baseEnvironment+$entry)
        }
    }
    Write-Text $cfgPath @'
[target.'cfg(all(not(target_os="windows"),not(target_os="freebsd")))']
rustflags=['-Copt-level=2']
[target.'cfg(target_arch="x86_64")']
rustflags=['-Ctarget-cpu=x86-64-v3']
[target.'cfg(target_os="freebsd")']
rustflags=['-L/usr/local/lib']
'@
    $crossConfig=Get-DsrCargoToolConfiguration $baseline
    foreach ($cross in @(
        @{Triple='x86_64-pc-windows-msvc'; Arch='x86_64'; Os='windows'; Matched=1},
        @{Triple='aarch64-pc-windows-msvc'; Arch='aarch64'; Os='windows'; Matched=0},
        @{Triple='x86_64-unknown-freebsd'; Arch='x86_64'; Os='freebsd'; Matched=2})) {
        $observed=Get-DsrCargoTargetObservation -Config $crossConfig -Triple $cross.Triple -Environment $baseline.Environment -Compiler $baseline.ToolchainIdentity.tools.rustc -Context $baseline
        Check ('real compiler cfg probe selects pi/franken predicates for '+$cross.Triple) (
            $observed.Receipt.matched_cfg.Count -eq $cross.Matched -and
            $observed.Receipt.cfg_probe.target_triple -ceq $cross.Triple -and
            $observed.Receipt.cfg_probe.values -ccontains ('target_os="'+$cross.Os+'"') -and
            $observed.Receipt.cfg_probe.values -ccontains ('target_arch="'+$cross.Arch+'"') -and
            ($observed.Receipt.rustflags -ccontains '-Ctarget-cpu=x86-64-v3') -eq ($cross.Arch -ceq 'x86_64') -and
            $observed.Receipt.rustflags -cnotcontains '-Copt-level=2')
    }
}

$freshSource=Join-Path $work 'content-freshness'
$freshPath=Join-Path $freshSource '.cargo/config.toml'
$freshContext=@{SourceRoot=(Get-DsrCacheFullPath $freshSource)}
$freshConfig="[build]`nfingerprint='content'`n[unstable]`nchecksum-freshness=true`n"
Write-Text $freshPath $freshConfig
$freshReceipt=Get-DsrCargoToolConfiguration $freshContext
Check 'content freshness settings are bound to the tracked config bytes' (
    $freshReceipt.receipts.Count -eq 1 -and $freshReceipt.receipts[0].sha256 -ceq (Get-DsrCargoToolFileHash $freshPath))
foreach ($invalid in @($freshConfig.Replace("'content'","'mtime'"),$freshConfig.Replace('true','false'),$freshConfig.Replace('checksum-freshness','other-option'))) {
    Write-Text $freshPath $invalid
    Refused 'unsupported freshness mode or unstable selector is rejected' { Get-DsrCargoToolConfiguration $freshContext } 'fingerprints|unstable Cargo'
}

Invoke-DsrCargoCfgChecks
if ($CfgOnly) { Write-Output "Cargo cfg context checks: $script:ContextChecks passed"; return }

$cargo = (Get-Command cargo -CommandType Application | Select-Object -First 1).Source
$rustc = (Get-Command rustc -CommandType Application | Select-Object -First 1).Source
$rustup = (Get-Command rustup -CommandType Application | Select-Object -First 1).Source
$sysroot = (Invoke-Exe $rustc @('--print','sysroot')).Stdout.Trim()
$hostTriple = ((Invoke-Exe $rustc @('-vV')).Stdout -split "`n" | Where-Object { $_.StartsWith('host: ') }).Substring(6).Trim()
if ($BashPath) { $bash = $BashPath }
elseif ($script:WindowsHost) {
    $git = (Get-Command git -CommandType Application | Select-Object -First 1).Source
    $bash = Join-Path (Split-Path -Parent (Split-Path -Parent $git)) 'bin/bash.exe'
} else { $bash = (Get-Command bash -CommandType Application | Select-Object -First 1).Source }
if (-not (Test-Path -LiteralPath $bash -PathType Leaf)) { throw 'Git Bash is required; pass -BashPath explicitly.' }
$extension = if ($script:WindowsHost) { '.exe' } else { '' }
$proxyDirectory = Join-Path $work 'tool directory with spaces'
$null = [IO.Directory]::CreateDirectory($proxyDirectory)
$proxyCargo = Join-Path $proxyDirectory ('cargo' + $extension)
[IO.File]::Copy($rustup, $proxyCargo)
if (-not $script:WindowsHost) {
    [IO.File]::SetUnixFileMode($proxyCargo, [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute)
}
$privateRustup = Join-Path $work 'private-rustup'
$warmHome = Join-Path $work 'warm-cargo'
$privateHome = Join-Path $work 'private-cargo'
foreach ($path in @($privateRustup,$warmHome,$privateHome)) { $null = [IO.Directory]::CreateDirectory($path) }
$source = Join-Path $work 'project/source'
$manifest = Join-Path $source 'Cargo.toml'
Write-Text $manifest @'
[package]
name="dsr-context-probe"
version="1.0.0"
edition="2021"
[features]
default=["default-mode"]
default-mode=[]
selected=[]
selected-two=[]
metadata-only=["dep:closure-dependency"]
[dependencies]
closure-dependency={path="closure-dependency",optional=true}
'@
Write-Text (Join-Path $source 'src/main.rs') @'
fn main() {
    #[cfg(all(feature="selected", feature="selected-two", not(feature="default-mode")))] println!("selected");
    #[cfg(any(not(feature="selected"), not(feature="selected-two"), feature="default-mode"))] println!("wrong-features");
}
'@
Write-Text (Join-Path $source 'closure-dependency/Cargo.toml') "[package]`nname=`"closure-dependency`"`nversion=`"1.0.0`"`nedition=`"2021`"`n"
Write-Text (Join-Path $source 'closure-dependency/src/lib.rs') 'pub fn value() -> u32 { 42 }'
$null = Invoke-Exe $cargo @('generate-lockfile','--offline','--manifest-path',$manifest)
$saved = @{}
foreach ($name in @('RUSTUP_HOME','RUSTUP_TOOLCHAIN','CARGO_HOME','CARGO_INCREMENTAL','RUSTFLAGS','RUSTC_WRAPPER','NoDefaultCurrentDirectoryInExePath')) {
    $saved[$name] = [Environment]::GetEnvironmentVariable($name,'Process')
}
try {
    $env:RUSTUP_HOME = $privateRustup
    $env:CARGO_HOME = $warmHome
    $null = Invoke-Exe $rustup @('toolchain','link','dsr-context-selected',$sysroot)
    $env:RUSTUP_TOOLCHAIN = 'dsr-context-unavailable'
    $bare = Invoke-Exe $proxyCargo @('--version') -ExpectFailure
    Check 'the fixture default toolchain is genuinely unavailable' ($bare.ExitCode -ne 0 -and $bare.Stderr -match 'dsr-context-unavailable')
    $env:RUSTFLAGS = '--this-ambient-flag-must-not-enter-the-context'
    $env:RUSTC_WRAPPER = 'unavailable-ambient-wrapper'
    $targetDir = Join-Path $work 'build-output'
    $baseEnvironment = @("RUSTUP_HOME=$privateRustup",'RUSTUP_TOOLCHAIN=dsr-context-unavailable',
        "CARGO_TARGET_DIR=$targetDir",'cargo_home=ignored-operator-home','RCH_DISABLED=0','RCH_CARGO_WRAPPER_BYPASS=0')
    $command = '"' + $proxyCargo + '" "+dsr-context-selected" build -j1 --locked --offline --no-default-features --features "selected, selected-two" --target ' + $hostTriple
    if ($script:WindowsHost) {
        $launcherEnvironment=New-DsrCargoContextEnvironment -CargoHome $privateHome -Environment $baseEnvironment
        $launcherContext=[pscustomobject]@{SourceRoot=$source; Environment=$launcherEnvironment.Environment;
            CmdPath=(Get-DsrCargoCmdPath $launcherEnvironment.Environment); Toolchain='dsr-context-selected'}
        $launcherResult=Invoke-DsrCargoCommand -Context $launcherContext -Command 'echo dsr-native-cmd-launcher' -CaptureOutput $true
        Check 'slash-normalized CMD identity launches its literal command without parsing argv0 as a switch' (
            $launcherContext.CmdPath.Contains('/') -and $launcherResult.ExitCode -eq 0 -and
            $launcherResult.Stdout.Trim() -ceq 'dsr-native-cmd-launcher' -and -not $launcherResult.Stderr.Trim())
        # Compare actual MSVC invocations before context admission. The native
        # CI regression originally hid both its exit status and stdout; these
        # controls isolate image spelling from quoting of the help switch.
        $nativeProbeRoot=Join-Path $work 'native-linker-launch'
        $nativeProbeSource=Join-Path $nativeProbeRoot 'main.rs'
        Write-Text $nativeProbeSource 'fn main() {}'
        $nativeLinkOutput=Invoke-DsrCargoToolProbe -Context $launcherContext -Program (Join-Path $sysroot 'bin/rustc.exe') `
            -Arguments @('--crate-name','dsr_native_linker_probe','--edition=2021','--crate-type=bin','--target',$hostTriple,
                '--print=link-args',$nativeProbeSource,'-o',(Join-Path $nativeProbeRoot 'probe.exe'))
        $nativePrinted=Get-DsrCargoPrintedLinker -Output $nativeLinkOutput.Stdout -Context $launcherContext
        if ([IO.Path]::GetFileName($nativePrinted.program) -ieq 'link.exe') {
            $nativePrinted.context | Add-Member -NotePropertyName ProbeTimeoutMilliseconds -NotePropertyValue 60000
            foreach ($spelling in @('normalized','native')) {
                $nativeImage=if ($spelling -eq 'native') { $nativePrinted.program.Replace('/','\') } else { $nativePrinted.program }
                foreach ($helpSwitch in @('"/?"','/?')) {
                    $nativeHelp=Invoke-DsrCargoCommand -Context $nativePrinted.context -Command ('"'+$nativeImage+'" '+$helpSwitch) -CaptureOutput $true
                    $nativeHelpDetail=($nativeHelp.Stdout+$nativeHelp.Stderr).Trim()
                    if ($nativeHelpDetail.Length -gt 512) { $nativeHelpDetail=$nativeHelpDetail.Substring(0,512) }
                    Write-Output ('Native LINK control '+$spelling+' '+$helpSwitch+': exit='+$nativeHelp.ExitCode+'; '+$nativeHelpDetail)
                }
            }
            $nativeIdentity=Get-DsrCargoExecutableIdentity -Context $nativePrinted.context -Program $nativePrinted.program -VersionArguments @('/?')
            Check 'the native discovered LINK executable reports its version through the production probe' (
                $nativeIdentity.selected_sha256 -ceq (Get-DsrCargoToolFileHash $nativePrinted.program) -and
                $nativeIdentity.version -match 'Incremental Linker Version [0-9]+\.')
        }
    }
    $context = New-DsrCargoContext -BuildCommand $command -SourceRoot $source -CargoHome $privateHome -Environment $baseEnvironment -ExpectedTarget $hostTriple
    if ($script:WindowsHost) {
        $comspecResult=Invoke-Exe $context.Environment['COMSPEC'] @('/d','/v:off','/s','/c','echo dsr-native-comspec')
        Check 'the admitted COMSPEC environment launches correctly in downstream native processes' (
            -not $context.Environment['COMSPEC'].Contains('/') -and $comspecResult.ExitCode -eq 0 -and
            $comspecResult.Stdout.Trim() -ceq 'dsr-native-comspec' -and -not $comspecResult.Stderr.Trim())
    }
    Check 'literal quoted executable and toolchain prefix are retained exactly' ($context.CargoPrefix -ceq ('"' + $proxyCargo + '" "+dsr-context-selected"'))
    Check 'metadata selects the same explicit installed toolchain' ($context.MetadataCommand.StartsWith($context.CargoPrefix + ' metadata '))
    Check 'metadata retains conservative all-features source closure' ($context.MetadataCommand -match ' --all-features ' -and $context.MetadataCommand -match ' --filter-platform ')
    Check 'managed Cargo home and RCH bypass values override differently cased configured selectors' (
        $context.Environment['CARGO_HOME'] -eq (Get-DsrCacheFullPath $privateHome) -and $context.Environment['RCH_DISABLED'] -eq '1' -and $context.Environment['RCH_CARGO_WRAPPER_BYPASS'] -eq '1')
    Check 'unconfigured ambient Rust selectors are removed from both operations' (-not $context.Environment.ContainsKey('RUSTFLAGS') -and -not $context.Environment.ContainsKey('RUSTC_WRAPPER'))
    $gitEnvironment=New-DsrCargoContextEnvironment -CargoHome $privateHome -Environment ($baseEnvironment + @(
        'git_config_nosystem=0','GIT_CONFIG_GLOBAL=untrusted.config',
        'GIT_CONFIG_COUNT=2','GIT_CONFIG_KEY_1=core.symlinks','GIT_CONFIG_VALUE_1=true','GIT_DIR=untrusted.git'))
    Check 'managed Git policy overrides caller configuration and removes extra selectors' (
        $gitEnvironment.Environment['GIT_CONFIG_NOSYSTEM'] -ceq '1' -and
        $gitEnvironment.Environment['GIT_CONFIG_GLOBAL'] -ceq 'NUL' -and
        $gitEnvironment.Environment['GIT_CONFIG_COUNT'] -ceq '1' -and
        $gitEnvironment.Environment['GIT_CONFIG_KEY_0'] -ceq 'core.symlinks' -and
        $gitEnvironment.Environment['GIT_CONFIG_VALUE_0'] -ceq 'false' -and
        -not $gitEnvironment.Environment.ContainsKey('GIT_CONFIG_KEY_1') -and
        -not $gitEnvironment.Environment.ContainsKey('GIT_DIR'))
    Check 'Git policy is included in context influence selection' (Test-DsrCargoContextEnvironmentName 'GIT_CONFIG_VALUE_0')
    # LINK prepends command arguments and _LINK_ appends them. Ambient values
    # must not enter either operation; explicitly configured values remain
    # supported and bound by the same context environment digest.
    $originalEnvironmentDigest=(Get-DsrCargoContextDigests -Context $context -UseRecordedToolchain).environment_sha256
    foreach ($linkVariable in @('LINK','_LINK_')) {
        $originalLinkValue=[Environment]::GetEnvironmentVariable($linkVariable,'Process')
        try {
            [Environment]::SetEnvironmentVariable($linkVariable,'dsr-unconfigured-missing-link-input.obj','Process')
            $ambientLinkEnvironment=New-DsrCargoContextEnvironment -CargoHome $context.CargoHome -Environment $baseEnvironment
            Check ('unconfigured ambient '+$linkVariable+' cannot inject native linker arguments') (-not $ambientLinkEnvironment.Environment.ContainsKey($linkVariable))
            $explicitLinkEnvironment=New-DsrCargoContextEnvironment -CargoHome $context.CargoHome -Environment ($baseEnvironment+($linkVariable.ToLowerInvariant()+'=/INCREMENTAL:NO'))
            $explicitLinkContext=$context.PSObject.Copy()
            $explicitLinkContext.Environment=$explicitLinkEnvironment.Environment
            $explicitLinkContext.ConfiguredNames=$explicitLinkEnvironment.ConfiguredNames
            $explicitDigest=(Get-DsrCargoContextDigests -Context $explicitLinkContext -UseRecordedToolchain).environment_sha256
            Check ('explicit '+$linkVariable+' remains supported and participates in context admission') (
                $explicitLinkContext.Environment[$linkVariable] -ceq '/INCREMENTAL:NO' -and
                $explicitLinkContext.ConfiguredNames -contains $linkVariable -and $explicitDigest -cne $originalEnvironmentDigest)
            $explicitLinkContext.Environment[$linkVariable]='/INCREMENTAL:YES'
            Check ('changed explicit '+$linkVariable+' cannot retain the admitted environment digest') (
                (Get-DsrCargoContextDigests -Context $explicitLinkContext -UseRecordedToolchain).environment_sha256 -cne $explicitDigest)
        } finally { [Environment]::SetEnvironmentVariable($linkVariable,$originalLinkValue,'Process') }
    }
    # Cargo build.rs children may use native compiler search paths even when
    # Cargo itself never reads them. Exercise the real Windows environment
    # normalizer and admitted-context digest; portable runs are policy proof,
    # not execution of MSVC or a claim about a native Windows filesystem.
    foreach ($selectorName in @('CPATH','C_INCLUDE_PATH','CPLUS_INCLUDE_PATH','OBJC_INCLUDE_PATH',
            'LIBRARY_PATH','COMPILER_PATH','GCC_EXEC_PREFIX')) {
        $ambientName=$selectorName.ToLowerInvariant()
        $originalSelectorValue=[Environment]::GetEnvironmentVariable($ambientName,'Process')
        try {
            [Environment]::SetEnvironmentVariable($ambientName,'unreviewed native compiler search path','Process')
            $ambientSelectorEnvironment=New-DsrCargoContextEnvironment -CargoHome $context.CargoHome -Environment $baseEnvironment
            Check ('case-normalized ambient '+$selectorName+' cannot reach Cargo or its native children') (
                -not $ambientSelectorEnvironment.Environment.ContainsKey($selectorName))
            $literalSelector='C:\Reviewed literal $DSR_SELECTOR_TOKEN\headers'
            $explicitSelectorEnvironment=New-DsrCargoContextEnvironment -CargoHome $context.CargoHome `
                -Environment ($baseEnvironment+($ambientName+'='+$literalSelector))
            $explicitSelectorContext=$context.PSObject.Copy()
            $explicitSelectorContext.Environment=$explicitSelectorEnvironment.Environment
            $explicitSelectorContext.ConfiguredNames=$explicitSelectorEnvironment.ConfiguredNames
            $selectorDigest=(Get-DsrCargoContextDigests -Context $explicitSelectorContext -UseRecordedToolchain).environment_sha256
            Check ('reviewed '+$selectorName+' is literal, normalized and bound to context identity') (
                $explicitSelectorContext.Environment[$selectorName] -ceq $literalSelector -and
                $explicitSelectorContext.ConfiguredNames -contains $selectorName -and
                $selectorDigest -cne $originalEnvironmentDigest)
            $explicitSelectorContext.Environment[$selectorName]='C:\Different reviewed headers'
            Check ('changed '+$selectorName+' cannot retain the admitted context digest') (
                (Get-DsrCargoContextDigests -Context $explicitSelectorContext -UseRecordedToolchain).environment_sha256 -cne $selectorDigest)
            $emptySelectorEnvironment=New-DsrCargoContextEnvironment -CargoHome $context.CargoHome `
                -Environment ($baseEnvironment+($ambientName+'='))
            Check ('an explicitly empty '+$selectorName+' stays reviewed and present') (
                $emptySelectorEnvironment.Environment.ContainsKey($selectorName) -and
                $emptySelectorEnvironment.Environment[$selectorName] -ceq '' -and
                $emptySelectorEnvironment.ConfiguredNames -contains $selectorName)
        } finally { [Environment]::SetEnvironmentVariable($ambientName,$originalSelectorValue,'Process') }
    }
    $identity=$context.ToolchainIdentity
    $realCargo=Join-Path $sysroot ('bin/cargo' + $extension)
    $realRustc=Join-Path $sysroot ('bin/rustc' + $extension)
    Check 'Cargo attestation binds the selected rustup proxy bytes and the actual selected toolchain Cargo' (
        $identity.tools.cargo.selected_path -ceq (Get-DsrCacheFullPath $proxyCargo) -and
        $identity.tools.cargo.selected_sha256 -ceq (Get-FileHash -LiteralPath $proxyCargo -Algorithm SHA256).Hash.ToLowerInvariant() -and
        $identity.tools.cargo.resolved_path -ceq (Resolve-DsrCargoPhysicalToolPath $realCargo) -and
        $identity.tools.cargo.resolved_sha256 -ceq (Get-FileHash -LiteralPath $realCargo -Algorithm SHA256).Hash.ToLowerInvariant())
    Check 'compiler attestation resolves the same explicit rustup toolchain and verbose host identity' (
        $identity.tools.rustc.resolved_path -ceq (Resolve-DsrCargoPhysicalToolPath $realRustc) -and
        $identity.tools.rustc.resolved_sha256 -ceq (Get-FileHash -LiteralPath $realRustc -Algorithm SHA256).Hash.ToLowerInvariant() -and
        $identity.tools.rustc.version -match ('(?m)^host: ' + [regex]::Escape($hostTriple)) -and
        $identity.tools.cargo.version -match '(?m)^release: ' -and $identity.tools.rustc.version -match '(?m)^commit-hash: ')
    Check 'default linker attestation uses the executable selected by real rustc linking' (
        $identity.target_triple -ceq $hostTriple -and
        (Test-Path -LiteralPath $identity.tools.linker.selected_path -PathType Leaf) -and
        $identity.tools.linker.selected_sha256 -ceq (Get-FileHash -LiteralPath $identity.tools.linker.selected_path -Algorithm SHA256).Hash.ToLowerInvariant() -and
        $identity.tools.linker.version.Length -gt 0)
    $isolatedBin=Join-Path $work 'proxies-without-helper'
    $null=[IO.Directory]::CreateDirectory($isolatedBin)
    foreach ($tool in @('cargo','rustc')) {
        $destination=Join-Path $isolatedBin ($tool+$extension)
        [IO.File]::Copy($rustup,$destination)
        if (-not $script:WindowsHost) { [IO.File]::SetUnixFileMode($destination,[IO.File]::GetUnixFileMode($rustup)) }
    }
    $isolatedPath=@($isolatedBin)
    foreach ($directory in $env:PATH.Split([IO.Path]::PathSeparator)) {
        if ($directory -and -not (Test-Path -LiteralPath (Join-Path $directory.Trim('"') ('rustup'+$extension)) -PathType Leaf)) { $isolatedPath+=$directory }
    }
    $isolatedEnvironment=@("RUSTUP_HOME=$privateRustup",'RUSTUP_TOOLCHAIN=dsr-context-selected',
        ('PATH='+($isolatedPath -join [IO.Path]::PathSeparator)),"CARGO_TARGET_DIR=$targetDir")
    $isolatedCommand='"'+(Join-Path $isolatedBin ('cargo'+$extension))+'" build --locked --offline'
    $isolatedContext=New-DsrCargoContext -BuildCommand $isolatedCommand -SourceRoot $source -CargoHome $privateHome -Environment $isolatedEnvironment
    Check 'genuine default Rustup proxies resolve actual executables without any Rustup helper on PATH' (
        -not (Resolve-DsrCargoTool -Context $isolatedContext -Program rustup -Optional) -and
        $isolatedContext.ToolchainIdentity.tools.cargo.resolved_sha256 -ceq $identity.tools.cargo.resolved_sha256 -and
        $isolatedContext.ToolchainIdentity.tools.rustc.resolved_sha256 -ceq $identity.tools.rustc.resolved_sha256)
    $differentHelper=Join-Path $isolatedBin ('rustup'+$extension)
    [IO.File]::Copy($realCargo,$differentHelper)
    if (-not $script:WindowsHost) { [IO.File]::SetUnixFileMode($differentHelper,[IO.File]::GetUnixFileMode($realCargo)) }
    $isolatedContext=New-DsrCargoContext -BuildCommand $isolatedCommand -SourceRoot $source -CargoHome $privateHome -Environment $isolatedEnvironment
    Check 'a mismatched executable named Rustup cannot hide actual proxy-dispatched compiler identity' (
        $isolatedContext.ToolchainIdentity.tools.cargo.resolved_sha256 -ceq $identity.tools.cargo.resolved_sha256 -and
        $isolatedContext.ToolchainIdentity.tools.rustc.resolved_sha256 -ceq $identity.tools.rustc.resolved_sha256)
    $directContext=New-DsrCargoContext -BuildCommand ('"'+$realCargo+'" build --locked --offline') -SourceRoot $source -CargoHome $privateHome -Environment ($baseEnvironment+"RUSTC=$realRustc")
    Check 'genuine direct Cargo and compiler executables remain supported without Rustup dispatch' (
        $directContext.ToolchainIdentity.tools.cargo.selected_sha256 -ceq $identity.tools.cargo.resolved_sha256 -and
        $directContext.ToolchainIdentity.tools.rustc.selected_sha256 -ceq $identity.tools.rustc.resolved_sha256)
    # Compile a real native forwarding entrypoint. Its child can report real
    # Rustup version/which output, but those observations cannot prove that
    # the selected bytes themselves are an installed Rustup manager.
    $forwarderDirectory=Join-Path $work 'unrecognized-native-forwarder'
    $forwarderSource=Join-Path $forwarderDirectory 'forwarder.rs'
    Write-Text $forwarderSource @'
use std::{env, process::{Command, exit}};
#[cfg(unix)] use std::os::unix::process::CommandExt;
fn main() {
    if env::var_os("DSR_TEST_PROBE_FAILURE").is_some() {
        println!("cargo 1.90.0\nDSR_TEST_PROBE_STDOUT");
        eprintln!("DSR_TEST_PROBE_STDERR");
        exit(23);
    }
    let mut command = Command::new(env::var_os("DSR_REAL_TOOL").expect("real tool"));
    #[cfg(unix)]
    if env::var_os("DSR_PRESERVE_ARG0").is_some() {
        command.arg0(env::args_os().next().expect("argv0"));
    }
    let status = command.args(env::args_os().skip(1)).status().expect("child");
    exit(status.code().unwrap_or(1));
}
'@
    $forwarderCargo=Join-Path $forwarderDirectory ('cargo'+$extension)
    $null=Invoke-Exe $realRustc @($forwarderSource,'-o',$forwarderCargo)
    $forwarderRustc=Join-Path $forwarderDirectory ('rustc'+$extension)
    $forwarderRustup=Join-Path $forwarderDirectory ('rustup'+$extension)
    foreach ($copy in @($forwarderRustc,$forwarderRustup)) {
        [IO.File]::Copy($forwarderCargo,$copy)
        if (-not $script:WindowsHost) { [IO.File]::SetUnixFileMode($copy,[IO.File]::GetUnixFileMode($forwarderCargo)) }
    }
    $forwarderEnvironment=$isolatedEnvironment+"DSR_REAL_TOOL=$proxyCargo"
    $probeEnvironment=New-DsrCargoContextEnvironment -CargoHome $privateHome -Environment $forwarderEnvironment
    $forwarderProbe=[pscustomobject]@{SourceRoot=$source; CmdPath=$context.CmdPath; Environment=$probeEnvironment.Environment}
    $forwardedVersion=Invoke-DsrCargoToolProbe -Context $forwarderProbe -Program $forwarderCargo -Arguments @('--version')
    Check 'the compiled Cargo forwarder genuinely invokes the selected Cargo toolchain' ($forwardedVersion.Stdout -match '^cargo ')
    $failureEnvironment=New-DsrCargoContextEnvironment -CargoHome $privateHome -Environment ($forwarderEnvironment+'DSR_TEST_PROBE_FAILURE=1')
    $failureProbe=[pscustomobject]@{SourceRoot=$source; CmdPath=$context.CmdPath; Environment=$failureEnvironment.Environment}
    $probeFailure=Invoke-DsrCargoToolProbe -Context $failureProbe -Program $forwarderCargo -Arguments @('--version') -AllowFailure
    Check 'the real native failed-probe fixture emits both diagnostic streams and a nonzero status' (
        $probeFailure.ExitCode -eq 23 -and $probeFailure.Stdout.Contains('DSR_TEST_PROBE_STDOUT') -and $probeFailure.Stderr.Contains('DSR_TEST_PROBE_STDERR'))
    Refused 'a reported version cannot authorize a failed executable probe and both diagnostics remain visible' {
        Get-DsrCargoExecutableIdentity -Context $failureProbe -Program $forwarderCargo -VersionArguments @('--version')
    } '(?s)Toolchain executable probe failed: .*\(exit 23\).*Stdout: .*DSR_TEST_PROBE_STDOUT.*Stderr: DSR_TEST_PROBE_STDERR'
    foreach ($selector in @('', '+dsr-context-selected ')) {
        Refused ('unrecognized native Cargo cannot claim Rustup resolution with selector ['+$selector.Trim()+']') {
            New-DsrCargoContext -BuildCommand ('"'+$forwarderCargo+'" '+$selector+'build --locked --offline') `
                -SourceRoot $source -CargoHome $privateHome -Environment $forwarderEnvironment
        } 'Unresolved Rustup dispatch|proven rustup Cargo proxy'
    }
    $compilerForwarderEnvironment=$isolatedEnvironment+@("RUSTC=$forwarderRustc",('DSR_REAL_TOOL='+ (Join-Path $isolatedBin ('rustc'+$extension))))
    Refused 'a native compiler forwarding Rustup cannot receive selected-only compiler evidence' {
        New-DsrCargoContext -BuildCommand $isolatedCommand -SourceRoot $source -CargoHome $privateHome -Environment $compilerForwarderEnvironment
    } 'Unresolved Rustup dispatch'
    if (-not $script:WindowsHost) {
        $aliasEnvironment=$forwarderEnvironment+'DSR_PRESERVE_ARG0=1'
        $aliasProbeEnvironment=New-DsrCargoContextEnvironment -CargoHome $privateHome -Environment $aliasEnvironment
        $aliasProbe=[pscustomobject]@{SourceRoot=$source; CmdPath=$context.CmdPath; Environment=$aliasProbeEnvironment.Environment}
        $aliasVersion=Invoke-DsrCargoToolProbe -Context $aliasProbe -Program $forwarderRustup -Arguments @('--version')
        $aliasWhich=Invoke-DsrCargoToolProbe -Context $aliasProbe -Program $forwarderRustup -Arguments @('which','cargo')
        Check 'a byte-identical forwarding Rustup alias can mimic manager behavior without manager bytes' (
            $aliasVersion.Stdout -match '^rustup ' -and
            (Resolve-DsrCargoPhysicalToolPath $aliasWhich.Stdout.Trim()) -ceq (Resolve-DsrCargoPhysicalToolPath $realCargo) -and
            (Get-DsrCargoToolFileHash $forwarderRustup) -ceq (Get-DsrCargoToolFileHash $forwarderCargo) -and
            (Get-DsrCargoToolFileHash $forwarderRustup) -cne (Get-DsrCargoToolFileHash $rustup))
        foreach ($selector in @('', '+dsr-context-selected ')) {
            Refused ('a matching sibling forwarding Rustup cannot authorize Cargo with selector ['+$selector.Trim()+']') {
                New-DsrCargoContext -BuildCommand ('"'+$forwarderCargo+'" '+$selector+'build --locked --offline') `
                    -SourceRoot $source -CargoHome $privateHome -Environment $aliasEnvironment
            } 'Unresolved Rustup dispatch|proven rustup Cargo proxy'
        }
    }
    $metadata = Invoke-ContextChecked $context Metadata
    $metadataJson = ConvertFrom-Json $metadata.Stdout
    Check 'real selected Cargo metadata includes the optional source dependency' (@($metadataJson.packages | Where-Object name -eq 'closure-dependency').Count -eq 1)
    $receiptPath = Join-Path $work 'context-receipt.json'
    $receipt = Write-DsrCargoContextReceipt -Context $context -Path $receiptPath
    Check 'context receipt binds exact persisted bytes' ((Get-FileHash -LiteralPath $receiptPath -Algorithm SHA256).Hash.ToLowerInvariant() -eq $receipt.receipt_sha256)
    $durableContext=Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json
    Check 'durable context receipt retains full executable evidence authenticated by its fingerprint' (
        $durableContext.toolchain_sha256 -ceq (Get-DsrCacheBytesHash ($utf8.GetBytes((ConvertTo-DsrCacheCanonicalJson $identity) + "`n"))) -and
        (ConvertTo-DsrCacheCanonicalJson $durableContext.toolchain) -ceq (ConvertTo-DsrCacheCanonicalJson $identity) -and
        (ConvertTo-DsrCacheCanonicalJson $receipt.toolchain) -ceq (ConvertTo-DsrCacheCanonicalJson $identity))
    Assert-DsrCargoContextReceipt -Context $context -Path $receiptPath -Fingerprint $receipt.fingerprint -ReceiptSha256 $receipt.receipt_sha256
    $null = Invoke-ContextChecked $context Build
    $binary = Join-Path $targetDir ($hostTriple + '/debug/dsr-context-probe' + $extension)
    Check 'real selected Cargo builds and runs with the requested feature set' ((Invoke-Exe $binary @()).Stdout.Trim() -eq 'selected')
    Assert-DsrCargoContextReceipt -Context $context -Path $receiptPath -Fingerprint $receipt.fingerprint -ReceiptSha256 $receipt.receipt_sha256
    Check 'successful real compilation preserves the admitted context receipt' $true
    Check 'durable receipts retain digests rather than configured environment values' (-not ([IO.File]::ReadAllText($receiptPath).Contains($privateRustup)))

    $changed = New-DsrCargoContext -BuildCommand ($command + ' --release') -SourceRoot $source -CargoHome $privateHome -Environment $baseEnvironment
    Refused 'changed build arguments cannot reuse admitted metadata authority' { Assert-DsrCargoContextReceipt -Context $changed -Path $receiptPath -Fingerprint $receipt.fingerprint -ReceiptSha256 $receipt.receipt_sha256 } 'changed'
    $changed = New-DsrCargoContext -BuildCommand $command -SourceRoot $source -CargoHome $privateHome -Environment ($baseEnvironment + 'RUSTFLAGS=-C debuginfo=1')
    Refused 'changed configured compiler environment cannot reuse metadata authority' { Assert-DsrCargoContextReceipt -Context $changed -Path $receiptPath -Fingerprint $receipt.fingerprint -ReceiptSha256 $receipt.receipt_sha256 } 'changed'
    Refused 'receipt digest substitution is refused' { Assert-DsrCargoContextReceipt -Context $context -Path $receiptPath -Fingerprint $receipt.fingerprint -ReceiptSha256 ('0' * 64) } 'changed'
    Refused 'an existing context receipt is never overwritten' { Write-DsrCargoContextReceipt -Context $context -Path $receiptPath }
    $mutated = New-DsrCargoContext -BuildCommand $command -SourceRoot $source -CargoHome $privateHome -Environment $baseEnvironment
    $mutated.Environment['PATH'] += [IO.Path]::PathSeparator + (Join-Path $work 'different-lookup')
    Refused 'in-memory executable lookup drift is refused before launch' { Invoke-DsrCargoContext -Context $mutated -Operation Build -CaptureOutput } 'changed before launch'
    $configPath = Join-Path $source '.cargo/config.toml'
    Write-Text $configPath "[build]`njobs=1`n"
    Refused 'new source Cargo configuration invalidates admitted metadata' { Assert-DsrCargoContextReceipt -Context $context -Path $receiptPath -Fingerprint $receipt.fingerprint -ReceiptSha256 $receipt.receipt_sha256 } 'changed'
    Refused 'new source Cargo configuration prevents a build launch' { Invoke-DsrCargoContext -Context $context -Operation Build -CaptureOutput } 'changed before launch'
    $fresh = New-DsrCargoContext -BuildCommand $command -SourceRoot $source -CargoHome $privateHome -Environment $baseEnvironment
    $null = Invoke-ContextChecked $fresh Metadata
    $null = Invoke-ContextChecked $fresh Build
    Check 'fresh admission can build with the new tracked Cargo configuration' $true

    if (-not $ToolchainOnly) {
    $generatedTarget = Join-Path $work 'generated-target'
    $generatedEnvironment = @("RUSTUP_HOME=$privateRustup",'RUSTUP_TOOLCHAIN=dsr-context-unavailable',
        "CARGO_TARGET_DIR=$generatedTarget",'cargo_home=must-not-override-private-home')
    $prepared = Invoke-GeneratedContext Metadata $command $generatedEnvironment 'metadata-context' $null
    $admission = ConvertFrom-Json $prepared.Stdout
    Check 'generated metadata admits both cache and Cargo context receipts' (
        $admission.cargo_context.fingerprint -match '^[0-9a-f]{64}$' -and $admission.cargo_context.receipt_sha256 -match '^[0-9a-f]{64}$')
    Check 'generated metadata returns actual tool identities for durable coordinator retention' (
        $admission.toolchain.tools.cargo.resolved_sha256 -ceq $identity.tools.cargo.resolved_sha256 -and
        $admission.toolchain.tools.rustc.resolved_sha256 -ceq $identity.tools.rustc.resolved_sha256 -and
        $admission.toolchain.tools.linker.selected_sha256 -ceq $identity.tools.linker.selected_sha256)
    $generatedMetadata = Get-Content -LiteralPath (Join-Path $admission.cargo_home '.dsr-cargo-metadata.json') -Raw | ConvertFrom-Json
    Check 'generated selected-toolchain metadata retains optional source closure' (@($generatedMetadata.packages | Where-Object name -eq 'closure-dependency').Count -eq 1)
    $null = Invoke-GeneratedContext Build $command $generatedEnvironment '' $admission
    $generatedBinary = Join-Path $generatedTarget ($hostTriple + '/debug/dsr-context-probe' + $extension)
    Check 'generated native build program executes the same selected Cargo context' ((Invoke-Exe $generatedBinary @()).Stdout.Trim() -eq 'selected')
    $finished = Invoke-GeneratedContext Finish $command $generatedEnvironment '' $admission
    $final = ConvertFrom-Json $finished.Stdout
    $null = Invoke-DsrCargoCache -Operation verify -First $admission.cargo_home -Second $final.receipt_path
    Check 'generated metadata build and finish retain a verifiable final cache receipt' ($final.mode -eq 'inventory')
    $forgedAdmission=$admission | ConvertTo-Json -Depth 100 | ConvertFrom-Json
    $forgedAdmission.cargo_context.fingerprint='0' * 64
    $forgedFinish=Invoke-GeneratedContext Finish $command $generatedEnvironment '' $forgedAdmission -ExpectFailure
    Check 'independent finish refuses a substituted coordinator-held context fingerprint' (
        $forgedFinish.ExitCode -ne 0 -and $forgedFinish.Stderr -match 'context changed')
    $finishTool=Copy-MutableLinker -Original $identity.tools.linker.selected_path -Directory (Join-Path $work 'finish-drift-linker')
    $finishTarget=Join-Path $work 'finish-drift-target'
    $finishLinkerVariable='CARGO_TARGET_' + ($hostTriple.ToUpperInvariant() -replace '[^A-Z0-9]','_') + '_LINKER'
    $finishEnvironment=@($generatedEnvironment) + @("CARGO_TARGET_DIR=$finishTarget", "$finishLinkerVariable=$($finishTool.Path)") + $finishTool.Environment
    $finishPrepared=Invoke-GeneratedContext Metadata $command $finishEnvironment 'metadata-finish-drift' $null
    $finishAdmission=ConvertFrom-Json $finishPrepared.Stdout
    $null=Invoke-GeneratedContext Build $command $finishEnvironment '' $finishAdmission
    Check 'the independent admission fixture completes and runs an actual Cargo build' (
        (Invoke-Exe (Join-Path $finishTarget ($hostTriple + '/debug/dsr-context-probe' + $extension)) @()).Stdout.Trim() -ceq 'selected')
    $driftStream=[IO.File]::Open($finishTool.Path,[IO.FileMode]::Append,[IO.FileAccess]::Write,[IO.FileShare]::None)
    try { $driftBytes=$utf8.GetBytes('post-build linker drift'); $driftStream.Write($driftBytes,0,$driftBytes.Length) }
    finally { $driftStream.Dispose() }
    $driftFinish=Invoke-GeneratedContext Finish $command $finishEnvironment '' $finishAdmission -ExpectFailure
    Check 'independent finish refuses executable drift after the build postamble has succeeded' (
        $driftFinish.ExitCode -ne 0 -and $driftFinish.Stderr -match 'context changed' -and
        -not (Test-Path -LiteralPath ($finishAdmission.cargo_home + '.final.json')))
    $changedBuild = Invoke-GeneratedContext Build ($command + ' --release') $generatedEnvironment '' $admission -ExpectFailure
    Check 'generated build rejects changed arguments before compilation' (
        $changedBuild.ExitCode -ne 0 -and $changedBuild.Stderr -match 'context changed' -and
        -not (Test-Path -LiteralPath (Join-Path $generatedTarget ($hostTriple + '/release/dsr-context-probe' + $extension))))
    $changedEnvironment = Invoke-GeneratedContext Build $command ($generatedEnvironment + 'RUSTFLAGS=-C debuginfo=1') '' $admission -ExpectFailure
    Check 'generated build rejects changed compiler environment before compilation' ($changedEnvironment.ExitCode -ne 0 -and $changedEnvironment.Stderr -match 'context changed')
    # Genuine compilation changes one previously admitted Cargo input from its
    # build script. The post-build context check must refuse success afterward.
    Write-Text (Join-Path $source 'build.rs') 'fn main() { std::fs::write(".cargo/config.toml", "[build]\njobs=2\n").unwrap(); }'
    $postTarget = Join-Path $work 'post-build-target'
    $postEnvironment = @("RUSTUP_HOME=$privateRustup",'RUSTUP_TOOLCHAIN=dsr-context-unavailable',"CARGO_TARGET_DIR=$postTarget")
    $postPrepared = Invoke-GeneratedContext Metadata $command $postEnvironment 'metadata-post-build' $null
    $postAdmission = ConvertFrom-Json $postPrepared.Stdout
    $postBuild = Invoke-GeneratedContext Build $command $postEnvironment '' $postAdmission -ExpectFailure
    Check 'a real build that changes admitted Cargo inputs cannot report success' (
        $postBuild.ExitCode -ne 0 -and $postBuild.Stderr -match 'context changed' -and
        (Test-Path -LiteralPath (Join-Path $postTarget ($hostTriple + '/debug/dsr-context-probe' + $extension))))
    }

    foreach ($bad in @(
        'cargo build & echo unsafe', 'cargo build | more', 'cargo build > out', 'cargo build < in',
        'cargo build --features "%EXPAND%"', 'cargo build --features "!EXPAND!"', 'cargo build ^--offline',
        'cargo build (echo unsafe)', "cargo build`necho unsafe", "cargo build`techo unsafe",
        '"car"go build', 'cargo build --features="selected"', 'cargo build --target "unclosed',
        'cargo build --target "x86_64-pc-windows-msvc\"', 'call cargo build', 'powershell cargo build',
        'cargo +%TOOLCHAIN% build', 'cargo + build', 'cargo test', 'cargo build --config settings.toml',
        'cargo build -Zunstable-options', 'cargo rustc -- -C opt-level=3', 'cargo build --target',
        ('cargo build --target ' + $hostTriple + ' --target ' + $hostTriple),
        'cargo build --manifest-path ../other/Cargo.toml', 'C:cargo.exe build', '\\server\share\cargo.exe build'
    )) {
        Refused "unsupported literal command is refused: $($bad.Replace("`n",'<newline>').Replace("`t",'<tab>'))" {
            New-DsrCargoContext -BuildCommand $bad -SourceRoot $source -CargoHome $privateHome -Environment $baseEnvironment
        }
    }
    Refused 'an explicit compiler target cannot contradict the admitted native variant' {
        New-DsrCargoContext -BuildCommand ('cargo build --target ' + $hostTriple) -SourceRoot $source -CargoHome $privateHome -Environment $baseEnvironment -ExpectedTarget wasm32-unknown-unknown
    } 'disagrees'
    $caseParent=Join-Path $work 'manifest-case'
    $null=[IO.Directory]::CreateDirectory($caseParent)
    if ($script:WindowsHost) {
        $null=Invoke-Exe (Join-Path ([Environment]::SystemDirectory) 'fsutil.exe') @('file','setCaseSensitiveInfo',$caseParent,'enable') -ExpectFailure
    }
    $caseSource=Join-Path $caseParent 'Project'; $otherCaseSource=Join-Path $caseParent 'project'
    foreach ($path in @($caseSource,$otherCaseSource)) { $null=[IO.Directory]::CreateDirectory($path) }
    $caseEntry=Open-DsrCacheEntry (Get-DsrCacheFullPath $caseSource) -Directory $true
    $otherCaseEntry=Open-DsrCacheEntry (Get-DsrCacheFullPath $otherCaseSource) -Directory $true
    try { $caseSensitive=$caseEntry.FileId -cne $otherCaseEntry.FileId }
    finally { $caseEntry.Dispose(); $otherCaseEntry.Dispose() }
    if ($caseSensitive) {
        $caseManifest=Join-Path $caseSource 'Cargo.toml'; $otherManifest=Join-Path $otherCaseSource 'Cargo.toml'
        Write-Text $caseManifest "[package]`nname='admitted-case'`nversion='1.0.0'`n"
        Write-Text $otherManifest "[package]`nname='different-case'`nversion='1.0.0'`n"
        Refused 'case-only different source roots cannot substitute the build manifest' {
            Get-DsrCargoContextSelection -BuildCommand ('cargo build --manifest-path "'+$otherManifest+'"') -SourceRoot $caseSource -Environment $context.Environment
        } 'physical source root manifest'
        $hardlinkSource=Join-Path $caseParent 'pRoJeCt'; $null=[IO.Directory]::CreateDirectory($hardlinkSource)
        $hardlinkManifest=Join-Path $hardlinkSource 'Cargo.toml'
        $null=New-Item -ItemType HardLink -Path $hardlinkManifest -Target $caseManifest
        Refused 'a hardlinked manifest in another case-only source directory cannot redirect relative inputs' {
            Get-DsrCargoContextSelection -BuildCommand ('cargo build --manifest-path "'+$hardlinkManifest+'"') -SourceRoot $caseSource -Environment $context.Environment
        } 'physical source root manifest'
    } else { Write-Output 'LIMITATION: case-sensitive directory manifest probes unavailable on this filesystem.' }
    $targetContext = New-DsrCargoContext -BuildCommand ('"' + $proxyCargo + '" +dsr-context-selected build') -SourceRoot $source -CargoHome $privateHome -Environment ($baseEnvironment + "cargo_build_target=$hostTriple")
    Check 'case-insensitive configured target selection reaches metadata filtering' ($targetContext.Target -eq $hostTriple -and $targetContext.MetadataCommand.Contains($hostTriple))

    # Copy a genuine linker. Appending an inert overlay preserves its ability
    # to link while changing the actual executable bytes. The real build script
    # performs that write between compilation phases; no tool results are mocked.
    $mutableSource=Join-Path $work 'mutable-source'
    $mutableHome=Join-Path $work 'mutable-home'
    $mutableTarget=Join-Path $work 'mutable-target'
    $mutableBin=Join-Path $work 'mutable-linker'
    $null=[IO.Directory]::CreateDirectory($mutableHome)
    $mutableTool=Copy-MutableLinker -Original $identity.tools.linker.selected_path -Directory $mutableBin
    $mutableLinker=$mutableTool.Path
    Write-Text (Join-Path $mutableSource 'Cargo.toml') "[package]`nname=`"tool-mutation-probe`"`nversion=`"1.0.0`"`nedition=`"2021`"`n"
    Write-Text (Join-Path $mutableSource 'src/main.rs') 'fn main() { println!("compiled-after-tool-mutation"); }'
    Write-Text (Join-Path $mutableSource 'build.rs') @'
use std::io::Write;
fn main() {
    let path = std::env::var_os("DSR_MUTATE_TOOL").unwrap();
    std::fs::OpenOptions::new().append(true).open(path).unwrap().write_all(b"DSR executable identity mutation\n").unwrap();
}
'@
    $null=Invoke-Exe $proxyCargo @('+dsr-context-selected','generate-lockfile','--offline','--manifest-path',(Join-Path $mutableSource 'Cargo.toml'))
    $linkerVariable='CARGO_TARGET_' + ($hostTriple.ToUpperInvariant() -replace '[^A-Z0-9]','_') + '_LINKER'
    $mutableEnvironment=@("RUSTUP_HOME=$privateRustup",'RUSTUP_TOOLCHAIN=dsr-context-unavailable',"CARGO_TARGET_DIR=$mutableTarget",
        "$linkerVariable=$mutableLinker","DSR_MUTATE_TOOL=$mutableLinker") + $mutableTool.Environment
    $mutableCommand='"' + $proxyCargo + '" +dsr-context-selected build -j1 --locked --offline --target ' + $hostTriple
    $mutableContext=New-DsrCargoContext -BuildCommand $mutableCommand -SourceRoot $mutableSource -CargoHome $mutableHome -Environment $mutableEnvironment
    $null=Invoke-ContextChecked $mutableContext Metadata
    $mutableReceiptPath=Join-Path $work 'mutable-tool-receipt.json'
    $mutableReceipt=Write-DsrCargoContextReceipt -Context $mutableContext -Path $mutableReceiptPath
    Refused 'a genuine successful build cannot admit a linker replaced by its build script' {
        Invoke-ContextChecked $mutableContext Build
    } 'context changed during execution'
    $mutatedBinary=Join-Path $mutableTarget ($hostTriple + '/debug/tool-mutation-probe' + $extension)
    Check 'the tool-mutation fixture really linked and runs before artifact admission rejects it' (
        (Invoke-Exe $mutatedBinary @()).Stdout.Trim() -ceq 'compiled-after-tool-mutation')
    Refused 'the coordinator-held receipt continues refusing the changed executable' {
        Assert-DsrCargoContextReceipt -Context $mutableContext -Path $mutableReceiptPath -Fingerprint $mutableReceipt.fingerprint -ReceiptSha256 $mutableReceipt.receipt_sha256
    } 'context changed'
    Check 'refused tool mutation leaves the originally admitted executable hashes intact in the receipt' (
        (Get-Content -LiteralPath $mutableReceiptPath -Raw | ConvertFrom-Json).toolchain.tools.linker.selected_sha256 -ceq $mutableContext.ToolchainIdentity.tools.linker.selected_sha256 -and
        (Get-FileHash -LiteralPath $mutableLinker -Algorithm SHA256).Hash.ToLowerInvariant() -cne $mutableContext.ToolchainIdentity.tools.linker.selected_sha256)

    foreach ($environment in @(
        'RUSTC_WRAPPER=unsupported-compiler-wrapper', 'CARGO_BUILD_RUSTC_WORKSPACE_WRAPPER=unsupported-workspace-wrapper',
        'RUSTFLAGS=-Clinker=unattested-linker', 'CARGO_ENCODED_RUSTFLAGS=@unattested-response-file',
        'CARGO_UNSTABLE_HOST_CONFIG=true', 'RUSTUP_FORCE_ARG0=rustc'
    )) {
        Refused "executable-selecting environment fails closed: $($environment.Split('=')[0])" {
            New-DsrCargoContext -BuildCommand $command -SourceRoot $source -CargoHome $privateHome -Environment ($baseEnvironment+$environment)
        }
    }
    $configSource=Join-Path $work 'config-source'; $configHome=Join-Path $work 'config-home'
    $null=[IO.Directory]::CreateDirectory($configHome)
    Write-Text (Join-Path $configSource 'Cargo.toml') "[package]`nname=`"config-selection-probe`"`nversion=`"1.0.0`"`nedition=`"2021`"`n"
    Write-Text (Join-Path $configSource 'src/main.rs') 'fn main() {}'
    $null=Invoke-Exe $proxyCargo @('+dsr-context-selected','generate-lockfile','--offline','--manifest-path',(Join-Path $configSource 'Cargo.toml'))
    $selectionConfig=Join-Path $configSource '.cargo/config.toml'
    Write-Text $selectionConfig ("[build]`njobs=1`nrustc='" + $realRustc + "'`nrustflags=[`n '-C', # literal array with comment`n 'debuginfo=0',`n]`n[target.'" + $hostTriple + "']`nlinker='" + $identity.tools.linker.selected_path + "'`n")
    $configuredContext=New-DsrCargoContext -BuildCommand $mutableCommand -SourceRoot $configSource -CargoHome $configHome -Environment $baseEnvironment
    Check 'tracked literal configuration selects actual compiler and linker executable identities' (
        $configuredContext.ToolchainIdentity.tools.rustc.selected_path -ceq (Get-DsrCacheFullPath $realRustc) -and
        $configuredContext.ToolchainIdentity.tools.linker.selected_path -ceq $identity.tools.linker.selected_path -and
        $configuredContext.ToolchainIdentity.selection.cargo_config[0].sha256 -ceq (Get-FileHash -LiteralPath $selectionConfig -Algorithm SHA256).Hash.ToLowerInvariant())
    $null=Invoke-ContextChecked $configuredContext Metadata
    $null=Invoke-ContextChecked $configuredContext Build
    Check 'real Cargo consumes the attested literal compiler and linker configuration' $true

    # Cargo must apply the admitted numeric settings to both build scripts
    # and rustc. Executing the real result distinguishes actual precedence
    # from a parser that merely produces a plausible receipt.
    # Ambient incremental compilation is scrubbed; only explicitly configured
    # environment values participate in Cargo's force/default precedence.
    $env:CARGO_INCREMENTAL = '1'
    Write-Text (Join-Path $configSource 'src/main.rs') @'
fn main() {
    println!("{}:{}:{}|{}", env!("RUST_MIN_STACK"), env!("RUST_TEST_THREADS"),
        env!("CARGO_INCREMENTAL"), env!("DSR_NUMERIC_ENV_PROBE"));
}
'@
    Write-Text (Join-Path $configSource 'build.rs') @'
fn main() {
    println!("cargo:rerun-if-env-changed=RUST_MIN_STACK");
    println!("cargo:rerun-if-env-changed=RUST_TEST_THREADS");
    println!("cargo:rerun-if-env-changed=CARGO_INCREMENTAL");
    println!("cargo:rustc-env=DSR_NUMERIC_ENV_PROBE={}:{}:{}",
        std::env::var("RUST_MIN_STACK").unwrap(), std::env::var("RUST_TEST_THREADS").unwrap(),
        std::env::var("CARGO_INCREMENTAL").unwrap());
}
'@
    $numericCases=@(
        @{Name='literal-default'; Config="RUST_MIN_STACK='16777216'`nRUST_TEST_THREADS=`"4`"`nCARGO_INCREMENTAL=`"0`"";
            Environment=@(); Minimum='16777216'; Threads='4'; Force=$false; Origin='configuration'},
        @{Name='table-default'; Config="RUST_MIN_STACK={relative=false,value='16777216'}`nRUST_TEST_THREADS={value=`"4`",force=false}`nCARGO_INCREMENTAL={relative=false,value='0'}";
            Environment=@(); Minimum='16777216'; Threads='4'; Force=$false; Origin='configuration'},
        @{Name='table-inherited'; Config="RUST_MIN_STACK={value='16777216',force=false}`nRUST_TEST_THREADS={relative=false,value='4'}`nCARGO_INCREMENTAL={value='0',force=false}";
            Environment=@('RUST_MIN_STACK=8388608','RUST_TEST_THREADS=2','CARGO_INCREMENTAL=0'); Minimum='8388608'; Threads='2'; Force=$false; Origin='environment'},
        @{Name='table-forced'; Config="RUST_MIN_STACK={value='16777216',force=true,relative=false}`nRUST_TEST_THREADS={force=true,value='4'}`nCARGO_INCREMENTAL={force=true,value='0',relative=false}";
            Environment=@('RUST_MIN_STACK=8388608','RUST_TEST_THREADS=2','CARGO_INCREMENTAL=0'); Minimum='16777216'; Threads='4'; Force=$true; Origin='configuration'}
    )
    $numericCommand='"' + $proxyCargo + '" +dsr-context-selected build --release -vv -j1 --locked --offline --target ' + $hostTriple
    foreach ($case in $numericCases) {
        Write-Text $selectionConfig ("[env]`n" + $case.Config + "`n")
        $numericTarget=Join-Path $work ('numeric-env-' + $case.Name)
        $numericEnvironment=$baseEnvironment + $case.Environment + @("CARGO_TARGET_DIR=$numericTarget")
        $numericContext=New-DsrCargoContext -BuildCommand $numericCommand -SourceRoot $configSource -CargoHome $configHome -Environment $numericEnvironment
        $rows=@($numericContext.ToolchainIdentity.selection.cargo_config[0].env_exemptions)
        $minimumRow=@($rows | Where-Object name -ceq 'RUST_MIN_STACK')
        $threadsRow=@($rows | Where-Object name -ceq 'RUST_TEST_THREADS')
        $incrementalRow=@($rows | Where-Object name -ceq 'CARGO_INCREMENTAL')
        Check ("numeric $($case.Name) retains configured values and effective precedence") (
            $rows.Count -eq 3 -and $minimumRow.Count -eq 1 -and $threadsRow.Count -eq 1 -and $incrementalRow.Count -eq 1 -and
            $minimumRow[0].value -ceq '16777216' -and $threadsRow[0].value -ceq '4' -and
            $incrementalRow[0].value -ceq '0' -and $incrementalRow[0].effective_value -ceq '0' -and
            $minimumRow[0].effective_value -ceq $case.Minimum -and $threadsRow[0].effective_value -ceq $case.Threads -and
            $minimumRow[0].force -eq $case.Force -and $threadsRow[0].force -eq $case.Force -and
            $incrementalRow[0].force -eq $case.Force -and $incrementalRow[0].effective_force -eq $case.Force -and
            $minimumRow[0].effective_force -eq $case.Force -and $threadsRow[0].effective_force -eq $case.Force -and
            $minimumRow[0].effective_source -ceq $case.Origin -and $threadsRow[0].effective_source -ceq $case.Origin -and
            $incrementalRow[0].effective_source -ceq $case.Origin)
        $null=Invoke-ContextChecked $numericContext Metadata
        $numericReceiptPath=Join-Path $work ('numeric-env-' + $case.Name + '-receipt.json')
        $numericReceipt=Write-DsrCargoContextReceipt -Context $numericContext -Path $numericReceiptPath
        $numericBuild=Invoke-ContextChecked $numericContext Build
        Check ("release Cargo $($case.Name) invokes the compiler without incremental codegen") (
            $numericBuild.Stderr -match '--crate-name config_selection_probe' -and
            $numericBuild.Stderr -notmatch '(?:-C\s*|--codegen(?:=|\s+))incremental=')
        $numericBinary=Join-Path $numericTarget ($hostTriple + '/release/config-selection-probe' + $extension)
        $expectedNumeric=$case.Minimum + ':' + $case.Threads + ':0'
        Check ("real Cargo $($case.Name) supplies the admitted values to build scripts and rustc") (
            (Invoke-Exe $numericBinary @()).Stdout.Trim() -ceq ($expectedNumeric + '|' + $expectedNumeric))
        Assert-DsrCargoContextReceipt -Context $numericContext -Path $numericReceiptPath `
            -Fingerprint $numericReceipt.fingerprint -ReceiptSha256 $numericReceipt.receipt_sha256
        Check ("numeric $($case.Name) retains metadata authority after genuine compilation") $true
    }
    Write-Text $selectionConfig "[env]`nRUST_MIN_STACK={value='16777216',force=true,relative=false}`nRUST_TEST_THREADS={force=true,value='4'}`nCARGO_INCREMENTAL={value='0',force=false,relative=false}`n"
    Refused 'changing incremental force cannot reuse the held metadata receipt' {
        Assert-DsrCargoContextReceipt -Context $numericContext -Path $numericReceiptPath `
            -Fingerprint $numericReceipt.fingerprint -ReceiptSha256 $numericReceipt.receipt_sha256
    } 'context changed'
    Write-Text $selectionConfig "[env]`nRUST_MIN_STACK={value='16777216',force=false}`nRUST_TEST_THREADS={value='4',force=false}`nCARGO_INCREMENTAL={value='0',force=false}`n"
    Refused 'changing numeric force semantics invalidates the held metadata receipt' {
        Assert-DsrCargoContextReceipt -Context $numericContext -Path $numericReceiptPath `
            -Fingerprint $numericReceipt.fingerprint -ReceiptSha256 $numericReceipt.receipt_sha256
    } 'context changed'
    Refused 'invalid effective numeric settings cannot reach a compiler probe or build' {
        New-DsrCargoContext -BuildCommand $mutableCommand -SourceRoot $configSource -CargoHome $configHome `
            -Environment ($baseEnvironment + @('RUST_MIN_STACK=invalid','RUST_TEST_THREADS=2'))
    } 'Effective Cargo numeric environment is invalid'
    foreach ($force in @('false','true')) {
        Write-Text $selectionConfig ("[env]`nCARGO_INCREMENTAL={value='0',force=" + $force + "}`n")
        foreach ($incremental in @('1','00','false','',' 0','0 ',('0'+[char]0x00ad),('0'+[char]0x200b))) {
            Refused ("Cargo's incoming incremental setting is refused even with force=${force}: " + $incremental) {
                New-DsrCargoContext -BuildCommand $numericCommand -SourceRoot $configSource -CargoHome $configHome `
                    -Environment ($baseEnvironment + ('CARGO_INCREMENTAL=' + $incremental))
            } 'Effective Cargo numeric environment is invalid: CARGO_INCREMENTAL'
        }
    }
    foreach ($entry in @(
        '0', 'false', '"1"', '"00"', '"false"', '""', '" 0"', '"0 "', '"0\n"',
        '{value=0}', '{value=false}', '{value="1"}', '{value="1",force=true}', '{value="0",relative=true}',
        '{value="0",force="true"}', '{value="0",unknown=false}', '{value="0",value="1"}'
    )) {
        Write-Text $selectionConfig ("[env]`nCARGO_INCREMENTAL=" + $entry + "`n")
        Refused ('incremental compilation admission requires exactly the string zero: ' + $entry) {
            New-DsrCargoContext -BuildCommand $mutableCommand -SourceRoot $configSource -CargoHome $configHome -Environment $baseEnvironment
        }
    }
    foreach ($entry in @(
        '{}', '{force=true}', '{value=4}', '{value="0"}', '{value="-1"}', '{value=" 4"}',
        '{value="4\n"}', '{value="4\u000a"}', '"4\n"',
        '{value="4",force="true"}', '{value="4",relative="false"}', '{value="4",relative=true}',
        '{value="4",unknown=false}', '{value="4",value="8"}', '{value="4",force=true,force=false}',
        '{value="4",}', '{value="4"} extra', '{value="4"', '{value={value="4"}}',
        '{value="4",force=true} RUSTC="hidden-rustc"'
    )) {
        Write-Text $selectionConfig ("[env]`nRUST_MIN_STACK=" + $entry + "`n")
        Refused ('unsupported numeric environment value cannot receive an attestation: ' + $entry) {
            New-DsrCargoContext -BuildCommand $mutableCommand -SourceRoot $configSource -CargoHome $configHome -Environment $baseEnvironment
        }
    }
    foreach ($entry in @(
        '0', '1', 'true', 'false', '""', '"1"', '"00"', '"+0"', '"-0"', '" 0"', '"0 "', '"0\n"',
        '"0\u000a"', '"0\u0000"', '"0\u00ad"', '"0\u200b"', '"\u200b0"', '"\uff10"',
        '{}', '{force=true}', '{value=0}', '{value="1",force=true}',
        '{value="0",relative=true}', '{value="0",force="true"}', '{value="0",unknown=false}',
        '{value="0",value="0"}', '{value="0",force=true,force=false}',
        '{value="0",}', '{value="0"} extra', '{value="0"'
    )) {
        Write-Text $selectionConfig ("[env]`nCARGO_INCREMENTAL=" + $entry + "`n")
        Refused ('unsupported incremental configuration cannot be hidden by an inherited zero: ' + $entry) {
            New-DsrCargoContext -BuildCommand $mutableCommand -SourceRoot $configSource -CargoHome $configHome `
                -Environment ($baseEnvironment + 'CARGO_INCREMENTAL=0')
        }
    }
    Write-Text $selectionConfig "[env]`nCARGO_INCREMENTAL='0'`n"
    foreach ($value in @('1','00','+0','-0',' 0','0 ','false','',('0'+[char]0x00ad),('0'+[char]0x200b))) {
        Refused ('invalid effective incremental value cannot reach a compiler probe: ' + $value) {
            New-DsrCargoContext -BuildCommand $mutableCommand -SourceRoot $configSource -CargoHome $configHome `
                -Environment ($baseEnvironment + ("CARGO_INCREMENTAL=" + $value))
        } 'Effective Cargo numeric environment is invalid: CARGO_INCREMENTAL'
    }
    foreach ($flags in @(@('-C','linker=cc'), @('--codegen','linker=cc'), @('-Clinker=cc'), @('--codegen=linker=cc'))) {
        Refused 'hidden linker selection names the existing attested target-linker migration' {
            Assert-DsrCargoRustFlags -Words $flags
        } '\[target\.<triple>\] linker'
    }
    foreach ($flags in @(@('-Z','codegen-backend=hidden'), @('-Z','codegen_backend=hidden'), @('--sysroot','hidden'))) {
        $failure=$null
        try { Assert-DsrCargoRustFlags -Words $flags } catch { $failure=$_ }
        Check 'other executable selectors remain refused without suggesting a target linker' (
            $null -ne $failure -and $failure.Exception.Message -notmatch '\[target\.<triple>\] linker')
    }
    foreach ($configText in @(
        'build.rustc="hidden-rustc"', ('[build]'+"`n"+'rustc={value="hidden-rustc"}'),
        ('[target.''cfg(any(windows,feature="hidden"))'']'+"`n"+'linker="hidden-linker"'), ('[env]'+"`n"+'RUSTC="hidden-rustc"'),
        ('[env]'+"`n"+'RUSTC={value="hidden-rustc",force=true}'),
        ('[env]'+"`n"+'RUST_MIN_STACK={value="16777216"}'+"`n"+'RUST_MIN_STACK={value="8388608"}'),
        'include=["hidden.toml"]', ('[build]'+"`n"+'rustflags=["-Clinker=hidden-linker"]'),
        ('[build]'+"`n"+'rustc-wrapper="hidden-wrapper"')
    )) {
        Write-Text $selectionConfig $configText
        Refused 'unsupported tracked Cargo tool selection cannot receive an executable attestation' {
            New-DsrCargoContext -BuildCommand $mutableCommand -SourceRoot $configSource -CargoHome $configHome -Environment $baseEnvironment
        }
    }

    if ($script:WindowsHost) {
        foreach ($relativePath in @('C:relative-tools','\relative-tools','/relative-tools')) {
            Refused 'rooted but drive-relative PATH entries cannot change native executable resolution' {
                New-DsrCargoContext -BuildCommand $command -SourceRoot $source -CargoHome $privateHome -Environment ($baseEnvironment + "PATH=$relativePath;$env:PATH")
            } 'literal absolute PATH entries'
        }
        Refused 'a configured alternate COMSPEC cannot replace the system command interpreter' {
            New-DsrCargoContext -BuildCommand $command -SourceRoot $source -CargoHome $privateHome -Environment ($baseEnvironment + "ComSpec=$proxyCargo")
        } 'system cmd.exe'
        Check 'native launcher binds the actual system CMD path' (
            [StringComparer]::OrdinalIgnoreCase.Equals($context.CmdPath, ([IO.Path]::Combine([Environment]::SystemDirectory,'cmd.exe')).Replace('\','/')))
        # These recorder wrappers delegate every invocation to the same genuine
        # rustup Cargo proxy. Their logs identify which CMD lookup rule selected
        # the program; both metadata and compilation still execute real Cargo.
        $lookupSource = Join-Path $work 'lookup/source'
        Write-Text (Join-Path $lookupSource 'Cargo.toml') "[package]`nname=`"lookup-probe`"`nversion=`"1.0.0`"`nedition=`"2021`"`n"
        Write-Text (Join-Path $lookupSource 'src/main.rs') 'fn main() { println!("lookup-ok"); }'
        $null = Invoke-Exe $proxyCargo @('+dsr-context-selected','generate-lockfile','--offline','--manifest-path',(Join-Path $lookupSource 'Cargo.toml'))
        $lookupBin = Join-Path $work 'lookup/bin'
        $null = [IO.Directory]::CreateDirectory($lookupBin)
        $wrapperSource = Join-Path $work 'cargo-recorder.rs'
        Write-Text $wrapperSource @'
use std::{env, fs::OpenOptions, io::Write, process::{Command, exit}};
fn main() {
    let args: Vec<_> = env::args_os().skip(1).collect();
    let mut log = OpenOptions::new().create(true).append(true).open(env::var_os("DSR_CONTEXT_LOG").unwrap()).unwrap();
    writeln!(log, "EXE|{}|{:?}", env::current_exe().unwrap().display(), args).unwrap();
    let status = Command::new(env::var_os("DSR_CONTEXT_REAL_CARGO").unwrap()).args(args).status().unwrap();
    exit(status.code().unwrap_or(1));
}
'@
        # Invoke the real compiler directly; the deliberately unavailable rustup
        # default and ambient selectors must not affect this recorder fixture.
        $beforeFlags = $env:RUSTFLAGS; $beforeWrapper = $env:RUSTC_WRAPPER
        try {
            Remove-Item Env:RUSTFLAGS,Env:RUSTC_WRAPPER -ErrorAction SilentlyContinue
            $null = Invoke-Exe (Join-Path $sysroot 'bin/rustc.exe') @('--crate-name','cargo_recorder','--edition','2021',$wrapperSource,'-o',(Join-Path $lookupBin 'cargo.exe'))
        } finally { $env:RUSTFLAGS=$beforeFlags; $env:RUSTC_WRAPPER=$beforeWrapper }
        $batch = "@echo off`r`necho CMD^|%~f0^|%*>>`"%DSR_CONTEXT_LOG%`"`r`n`"%DSR_CONTEXT_REAL_CARGO%`" %*`r`nexit /b %ERRORLEVEL%`r`n"
        Write-Text (Join-Path $lookupBin 'cargo.cmd') $batch
        Write-Text (Join-Path $lookupSource 'cargo.cmd') $batch
        Remove-Item Env:NoDefaultCurrentDirectoryInExePath -ErrorAction SilentlyContinue
        foreach ($case in @(
            @{Name='cwd-first'; Selector='cargo'; Extensions='.CMD;.EXE'; SkipCwd=$false; Expected=(Join-Path $lookupSource 'cargo.cmd')},
            @{Name='no-cwd'; Selector='cargo'; Extensions='.CMD;.EXE'; SkipCwd=$true; Expected=(Join-Path $lookupBin 'cargo.cmd')},
            @{Name='pathext-exe'; Selector='cargo'; Extensions='.EXE;.CMD'; SkipCwd=$true; Expected=(Join-Path $lookupBin 'cargo.exe')},
            @{Name='explicit-exe'; Selector='cargo.exe'; Extensions='.CMD'; SkipCwd=$true; Expected=(Join-Path $lookupBin 'cargo.exe')}
        )) {
            $log = Join-Path $work ($case.Name + '.log')
            $output = Join-Path $work ($case.Name + '-target')
            $lookupEnvironment = @("RUSTUP_HOME=$privateRustup",'RUSTUP_TOOLCHAIN=dsr-context-unavailable',
                "PATH=$lookupBin;$env:PATH","PATHEXT=$($case.Extensions)","CARGO_TARGET_DIR=$output",
                "DSR_CONTEXT_REAL_CARGO=$proxyCargo","DSR_CONTEXT_LOG=$log")
            if ($case.SkipCwd) { $lookupEnvironment += 'NoDefaultCurrentDirectoryInExePath=0' }
            $lookupCommand=$case.Selector + ' +dsr-context-selected build --offline --locked'
            $lookupEffective=New-DsrCargoContextEnvironment -CargoHome $privateHome -Environment $lookupEnvironment
            $lookupSelection=Get-DsrCargoContextSelection -BuildCommand $lookupCommand -SourceRoot $lookupSource -Environment $lookupEffective.Environment
            $lookup=[pscustomobject]@{SourceRoot=$lookupSource; Environment=$lookupEffective.Environment;
                CmdPath=(Get-DsrCargoCmdPath $lookupEffective.Environment)}
            foreach ($operation in @($lookupSelection.MetadataCommand,$lookupCommand)) {
                $lookupResult=Invoke-DsrCargoCommand -Context $lookup -Command $operation -CaptureOutput $true
                if ($lookupResult.ExitCode -ne 0) { throw ('Native lookup fixture failed: ' + $lookupResult.Stderr) }
            }
            $lines = @(Get-Content -LiteralPath $log)
            Check "native CMD $($case.Name) uses the same selected program for metadata and build" (
                $lines.Count -eq 2 -and @($lines | Where-Object { -not $_.Contains($case.Expected) }).Count -eq 0 -and
                $lines[0].Contains('metadata') -and $lines[1].Contains('build'))
            Check "native CMD $($case.Name) compiles and runs the real program" (
                (Invoke-Exe (Join-Path $output 'debug/lookup-probe.exe') @()).Stdout.Trim() -eq 'lookup-ok')
            Refused "native CMD $($case.Name) opaque Cargo wrapper cannot receive a toolchain attestation" {
                New-DsrCargoContext -BuildCommand $lookupCommand -SourceRoot $lookupSource -CargoHome $privateHome -Environment $lookupEnvironment
            } 'wrapper|proven rustup'
        }
        $shadowCompiler=Join-Path $lookupSource 'rustc.exe'
        [IO.File]::Copy((Join-Path $lookupBin 'cargo.exe'),$shadowCompiler)
        $shadowTarget=Join-Path $work 'shadow-compiler-target'
        $shadowEnvironment=@("RUSTUP_HOME=$privateRustup",'RUSTUP_TOOLCHAIN=dsr-context-unavailable',"CARGO_TARGET_DIR=$shadowTarget")
        $shadowCommand='"' + $proxyCargo + '" +dsr-context-selected build --locked --offline'
        Refused 'a differing cwd compiler cannot silently change native Cargo lookup authority' {
            New-DsrCargoContext -BuildCommand $shadowCommand -SourceRoot $lookupSource -CargoHome $privateHome -Environment $shadowEnvironment
        } 'Ambiguous native Cargo compiler lookup'
        Check 'native compiler shadow refusal occurs before the actual Cargo build creates output' (-not (Test-Path -LiteralPath $shadowTarget))
        $pinnedCompiler=New-DsrCargoContext -BuildCommand $shadowCommand -SourceRoot $lookupSource -CargoHome $privateHome -Environment ($shadowEnvironment + "RUSTC=$realRustc")
        $null=Invoke-ContextChecked $pinnedCompiler Metadata
        $null=Invoke-ContextChecked $pinnedCompiler Build
        Check 'an explicit absolute compiler executes successfully despite a differing cwd executable' (
            (Invoke-Exe (Join-Path $shadowTarget 'debug/lookup-probe.exe') @()).Stdout.Trim() -ceq 'lookup-ok')
    } else {
        Write-Output 'LIMITATION: native CMD quoting, PATHEXT, current-directory lookup, COMSPEC, and batch dispatch cases were not run.'
    }
} finally {
    foreach ($name in $saved.Keys) {
        if ($null -eq $saved[$name]) { Remove-Item -LiteralPath ('Env:' + $name) -ErrorAction SilentlyContinue }
        else { [Environment]::SetEnvironmentVariable($name,$saved[$name],'Process') }
    }
}

$proof = if ($script:WindowsHost) { 'native CMD/Win32 with genuine Cargo compilation' } else { 'explicit portable adapters with genuine Cargo compilation; no native Windows proof' }
Write-Output "$script:ContextChecks context checks passed ($proof)."
