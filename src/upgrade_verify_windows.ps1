# Native Windows upgrade verification worker. The controller supplies the
# literal $DsrUpgradeRequest hashtable; no installed DSR or YAML parser is needed.
# This runs a configured update check, never an in-place upgrade.

function Stop-DsrUpgradeVerification {
    param([string]$Message, [int]$Code = 1)
    $failure = [InvalidOperationException]::new($Message)
    $failure.Data['DsrUpgradeExitCode'] = $Code
    throw $failure
}

function Get-DsrUpgradePlatform {
    $os = if ([OperatingSystem]::IsWindows()) { 'windows' }
        elseif ([OperatingSystem]::IsMacOS()) { 'darwin' }
        elseif ([OperatingSystem]::IsLinux()) { 'linux' } else { 'unknown' }
    $arch = switch ([Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()) {
        'X64' { 'amd64' }; 'Arm64' { 'arm64' }; 'X86' { '386' }; 'Arm' { 'arm' }; default { 'unknown' }
    }
    return "$os/$arch"
}

function Initialize-DsrUpgradeProcess {
    if ('DsrUpgradeProcess' -as [type]) { return }
    # The suspended-start/kill-on-close protocol follows the existing native
    # build guard in act_runner.sh. The non-inheritable job stays in this
    # worker, so worker death also closes it and retires every child.
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Win32.SafeHandles;
public sealed class DsrUpgradeCommandResult {
    public int ExitCode;
    public bool TimedOut, OutputLimitExceeded;
}
public static class DsrUpgradeProcess {
    [StructLayout(LayoutKind.Sequential)] struct BasicLimits {
        public long ProcessTime, JobTime;
        public uint Flags;
        public UIntPtr MinimumWorkingSet, MaximumWorkingSet;
        public uint ActiveProcesses;
        public UIntPtr Affinity;
        public uint Priority, Scheduling;
    }
    [StructLayout(LayoutKind.Sequential)] struct IoCounters {
        public ulong ReadOperations, WriteOperations, OtherOperations, ReadBytes, WriteBytes, OtherBytes;
    }
    [StructLayout(LayoutKind.Sequential)] struct ExtendedLimits {
        public BasicLimits Basic; public IoCounters Io;
        public UIntPtr ProcessMemory, JobMemory, PeakProcessMemory, PeakJobMemory;
    }
    [StructLayout(LayoutKind.Sequential)] struct Accounting {
        public long UserTime, KernelTime, PeriodUserTime, PeriodKernelTime;
        public uint PageFaults, TotalProcesses, ActiveProcesses, TerminatedProcesses;
    }
    [StructLayout(LayoutKind.Sequential)] struct SecurityAttributes {
        public uint Length; public IntPtr Descriptor; public int Inherit;
    }
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)] struct StartupInfo {
        public uint Size; public string Reserved, Desktop, Title;
        public uint X, Y, Width, Height, XChars, YChars, Fill, Flags;
        public ushort Show, ReservedCount;
        public IntPtr ReservedBytes, Input, Output, Error;
    }
    [StructLayout(LayoutKind.Sequential)] struct ProcessInfo {
        public IntPtr Process, Thread; public uint ProcessId, ThreadId;
    }
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    static extern IntPtr CreateJobObject(IntPtr attributes, string name);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool SetInformationJobObject(IntPtr job, int kind, ref ExtendedLimits limits, uint length);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool QueryInformationJobObject(IntPtr job, int kind, out Accounting info, uint length, IntPtr returned);
    [DllImport("kernel32.dll", SetLastError=true)] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll", SetLastError=true)] static extern bool TerminateJobObject(IntPtr job, uint code);
    [DllImport("kernel32.dll", SetLastError=true)] static extern bool TerminateProcess(IntPtr process, uint code);
    [DllImport("kernel32.dll", SetLastError=true)] static extern bool GetExitCodeProcess(IntPtr process, out uint code);
    [DllImport("kernel32.dll", SetLastError=true)] static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);
    [DllImport("kernel32.dll", SetLastError=true)] static extern uint ResumeThread(IntPtr thread);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    static extern bool CreateProcess(string application, StringBuilder command, IntPtr processAttributes,
        IntPtr threadAttributes, bool inheritHandles, uint flags, IntPtr environment, string directory,
        ref StartupInfo startup, out ProcessInfo process);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    static extern SafeFileHandle CreateFileW(string name, uint access, uint share,
        ref SecurityAttributes security, uint disposition, uint flags, IntPtr template);
    static void Win32(bool ok) { if (!ok) throw new Win32Exception(Marshal.GetLastWin32Error()); }
    static SafeFileHandle Open(string name, bool input) {
        var attributes = new SecurityAttributes { Length=(uint)Marshal.SizeOf<SecurityAttributes>(), Inherit=1 };
        var handle = CreateFileW(name, input ? 0x80000000u : 0x40000000u, 3, ref attributes, input ? 3u : 1u, 0x80, IntPtr.Zero);
        if (handle.IsInvalid) { int error=Marshal.GetLastWin32Error(); handle.Dispose(); throw new Win32Exception(error); }
        return handle;
    }
    // CreateProcess receives a native argument vector, never cmd.exe script
    // text. Preserve empty arguments, quotes and trailing backslashes.
    public static string Quote(string value) {
        if (value == null || value.IndexOf('\0') >= 0) throw new ArgumentException("Invalid native argument");
        var result = new StringBuilder("\""); int slashes=0;
        foreach (char c in value) {
            if (c=='\\') { slashes++; continue; }
            result.Append('\\', c=='"' ? slashes*2+1 : slashes); slashes=0; result.Append(c);
        }
        return result.Append('\\', slashes*2).Append('"').ToString();
    }
    static long OutputSize(string output, string error) { return new FileInfo(output).Length + new FileInfo(error).Length; }
    static void DrainJob(IntPtr job) {
        Win32(TerminateJobObject(job, 1));
        var clock=Stopwatch.StartNew();
        while (true) {
            Accounting info;
            Win32(QueryInformationJobObject(job, 1, out info, (uint)Marshal.SizeOf<Accounting>(), IntPtr.Zero));
            if (info.ActiveProcesses==0) return;
            if (clock.ElapsedMilliseconds>=5000) throw new IOException("Upgrade command descendants did not terminate");
            Thread.Sleep(10);
        }
    }
    static DsrUpgradeCommandResult Windows(ProcessStartInfo start, string output, string error, int seconds, long maximum) {
        var result=new DsrUpgradeCommandResult();
        IntPtr job=CreateJobObject(IntPtr.Zero,null), environment=IntPtr.Zero;
        if (job==IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
        var process=new ProcessInfo(); bool assigned=false;
        SafeFileHandle input=null, stdout=null, stderr=null;
        try {
            input=Open("NUL",true); stdout=Open(output,false); stderr=Open(error,false);
            var limits=new ExtendedLimits(); limits.Basic.Flags=0x2000;
            Win32(SetInformationJobObject(job,9,ref limits,(uint)Marshal.SizeOf<ExtendedLimits>()));
            var startup=new StartupInfo { Size=(uint)Marshal.SizeOf<StartupInfo>(),Flags=0x100,
                Input=input.DangerousGetHandle(),Output=stdout.DangerousGetHandle(),Error=stderr.DangerousGetHandle() };
            string command=Quote(start.FileName)+" "+String.Join(" ",start.ArgumentList.Select(Quote));
            if (command.Length>=32767) throw new ArgumentException("Native command exceeds Windows process limit");
            var block=new StringBuilder();
            foreach (var item in start.Environment.OrderBy(p=>p.Key,StringComparer.OrdinalIgnoreCase))
                block.Append(item.Key).Append('=').Append(item.Value).Append('\0');
            block.Append('\0'); environment=Marshal.StringToHGlobalUni(block.ToString());
            Win32(CreateProcess(start.FileName,new StringBuilder(command),IntPtr.Zero,IntPtr.Zero,true,
                0x08000404,environment,start.WorkingDirectory,ref startup,out process));
            Win32(AssignProcessToJobObject(job,process.Process)); assigned=true;
            if (ResumeThread(process.Thread)==UInt32.MaxValue) throw new Win32Exception(Marshal.GetLastWin32Error());
            var clock=Stopwatch.StartNew();
            while (true) {
                uint waited=WaitForSingleObject(process.Process,25);
                if (waited!=0 && waited!=258) throw new Win32Exception(Marshal.GetLastWin32Error());
                if (OutputSize(output,error)>maximum) { result.OutputLimitExceeded=true; result.ExitCode=1; break; }
                if (waited==0) { uint code; Win32(GetExitCodeProcess(process.Process,out code)); result.ExitCode=unchecked((int)code); break; }
                if (clock.Elapsed.TotalSeconds>=seconds) { result.TimedOut=true; result.ExitCode=124; break; }
            }
        } finally {
            try {
                if (assigned) DrainJob(job);
                else if (process.Process!=IntPtr.Zero) { TerminateProcess(process.Process,1); WaitForSingleObject(process.Process,5000); }
            } finally {
                if (process.Thread!=IntPtr.Zero) CloseHandle(process.Thread);
                if (process.Process!=IntPtr.Zero) CloseHandle(process.Process);
                CloseHandle(job);
                if (environment!=IntPtr.Zero) Marshal.FreeHGlobal(environment);
                if (input!=null) input.Dispose();
                if (stdout!=null) stdout.Dispose();
                if (stderr!=null) stderr.Dispose();
            }
        }
        result.OutputLimitExceeded |= OutputSize(output,error)>maximum;
        if (result.OutputLimitExceeded) result.ExitCode=1;
        return result;
    }
    // Portable tests exercise the same argument/deadline contract. This lane
    // does not qualify Windows JobObject, native image loading or NTFS behavior.
    static DsrUpgradeCommandResult Portable(ProcessStartInfo start, string output, string error, int seconds, long maximum) {
        var result=new DsrUpgradeCommandResult(); start.RedirectStandardOutput=true; start.RedirectStandardError=true;
        start.RedirectStandardInput=true;
        using (var process=new Process { StartInfo=start })
        using (var stdout=new FileStream(output,FileMode.CreateNew,FileAccess.Write,FileShare.ReadWrite))
        using (var stderr=new FileStream(error,FileMode.CreateNew,FileAccess.Write,FileShare.ReadWrite))
        using (var cancellation=new CancellationTokenSource(TimeSpan.FromSeconds(seconds))) {
            Task[] copies=null; bool started=false;
            try {
                if (!process.Start()) throw new IOException("Could not start upgrade command"); started=true;
                process.StandardInput.Close();
                copies=new[] { process.StandardOutput.BaseStream.CopyToAsync(stdout,65536,cancellation.Token),
                    process.StandardError.BaseStream.CopyToAsync(stderr,65536,cancellation.Token) };
                while (true) {
                    if (stdout.Length+stderr.Length>maximum) { result.OutputLimitExceeded=true; result.ExitCode=1; break; }
                    if (cancellation.IsCancellationRequested) { result.TimedOut=true; result.ExitCode=124; break; }
                    if (process.WaitForExit(25) && copies.All(t=>t.IsCompleted)) {
                        Task.WhenAll(copies).GetAwaiter().GetResult(); result.ExitCode=process.ExitCode; break;
                    }
                }
            } finally {
                cancellation.Cancel();
                if (started) {
                    try { if (!process.HasExited) { process.Kill(true); process.WaitForExit(5000); } } catch { }
                    process.StandardOutput.Dispose(); process.StandardError.Dispose();
                }
                if (copies!=null) { try { Task.WhenAll(copies).Wait(1000); } catch { } }
            }
        }
        return result;
    }
    public static DsrUpgradeCommandResult Run(string executable,string[] arguments,string directory,
            string output,string error,int seconds,long maximum,Dictionary<string,string> environment,string[] unset) {
        if (seconds<1 || seconds>99999 || maximum<1) throw new ArgumentException("Invalid command bound");
        var start=new ProcessStartInfo(executable) { UseShellExecute=false,CreateNoWindow=true,WorkingDirectory=directory };
        foreach (string argument in arguments) start.ArgumentList.Add(argument);
        foreach (string name in unset) start.Environment.Remove(name);
        foreach (var item in environment) start.Environment[item.Key]=item.Value;
        return OperatingSystem.IsWindows() ? Windows(start,output,error,seconds,maximum) : Portable(start,output,error,seconds,maximum);
    }
}
'@
}

function Invoke-DsrUpgradeCommand {
    param([string]$Executable, [string[]]$Arguments, [string]$Directory,
        [string]$Work, [int]$Timeout, [long]$Maximum = 4194304, $Environment = @{})
    Initialize-DsrUpgradeProcess
    $prefix = [IO.Path]::Combine($Work, [Guid]::NewGuid().ToString('N'))
    $environmentMap = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::OrdinalIgnoreCase)
    $unset = [Collections.Generic.List[string]]::new()
    foreach ($name in $Environment.Keys) {
        if ($null -eq $Environment[$name]) { $unset.Add($name) }
        else { $environmentMap[$name] = [string]$Environment[$name] }
    }
    $result = [DsrUpgradeProcess]::Run($Executable, $Arguments, $Directory,
        "$prefix.stdout", "$prefix.stderr", $Timeout, $Maximum, $environmentMap, $unset.ToArray())
    if ($result.OutputLimitExceeded) { Stop-DsrUpgradeVerification 'Upgrade command exceeded its output limit' 1 }
    return @{ exit_code = $result.ExitCode; timed_out = $result.TimedOut;
        stdout = [IO.File]::ReadAllText("$prefix.stdout"); stderr = [IO.File]::ReadAllText("$prefix.stderr") }
}

function Find-DsrUpgradeApplication {
    param([string]$Name)
    $command = Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $command) { return $null }
    return $command.Source
}

function Test-DsrUpgradeInterrupted {
    param([int]$Code)
    # STATUS_CONTROL_C_EXIT is signed by .NET; preserve its original value in
    # the receipt while presenting the shared interruption status to callers.
    return $Code -in @(129, 130, 141, 143, -1073741510)
}

function Get-DsrUpgradeLatestVersion {
    param([string]$Output)
    $version = '[vV]?[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?'
    $token = '^(' + $version + ')(?=$|[^A-Za-z0-9_.+\-]|\.(?:\s|$))'
    $separator = '"?(?:\s+is)?\s*[:=!-]?\s*"?'
    $latest = '(?<![A-Za-z0-9_])latest(?:[\s_-]+(?:release|version|tag))*' + $separator
    $update = '(?<![A-Za-z0-9_])(?:(?:update|upgrade)(?: is)? available|available (?:update|upgrade))' + $separator
    $observations = @{ latest = @(); update = @() }
    foreach ($line in ($Output -split '\r?\n')) {
        $clean = $line -replace '\x1b\[[0-9;]*m', ''
        foreach ($match in [regex]::Matches($clean, $latest, 'IgnoreCase')) {
            $candidate = [regex]::Match($clean.Substring($match.Index + $match.Length), $token)
            if ($candidate.Success) { $observations.latest += $candidate.Groups[1].Value -replace '^[vV]', '' }
        }
        $match = [regex]::Match($clean, $update, 'IgnoreCase')
        if ($match.Success) {
            $text = $clean.Substring($match.Index + $match.Length)
            $transition = '^(?:from\s+)?' + $version + '\s*(?:->|=>|\u2192|\s+to\s+)\s*'
            $text = [regex]::Replace($text, $transition, '', 'IgnoreCase')
            $candidate = [regex]::Match($text, $token)
            if ($candidate.Success) { $observations.update += $candidate.Groups[1].Value -replace '^[vV]', '' }
        }
    }
    $selected = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $rank = if ($observations.latest.Count) { 'latest' } else { 'update' }
    foreach ($value in $observations[$rank]) { $null = $selected.Add($value) }
    if ($selected.Count -eq 1) { foreach ($value in $selected) { return $value } }
    return $null
}

function Resolve-DsrUpgradeSourcePath {
    param([string]$Root, [string]$Relative, [switch]$Directory)
    if (-not $Relative -or $Relative -match '[\\:<>"|?*\x00-\x1f\x7f]' -or
        ($Relative -ne '.' -and @($Relative.Split('/') | Where-Object { $_ -cin @('', '.', '..') }).Count)) {
        Stop-DsrUpgradeVerification 'Invalid relative source selection' 4
    }
    $selected = $Root
    foreach ($part in $(if ($Relative -eq '.') { @() } else { $Relative.Split('/') })) {
        $selected = [IO.Path]::Combine($selected, $part)
        $item = Get-Item -LiteralPath $selected -Force -ErrorAction Stop
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            Stop-DsrUpgradeVerification 'Source selection traverses a link or junction' 4
        }
    }
    if (-not (Test-Path -LiteralPath $selected -PathType $(if ($Directory) { 'Container' } else { 'Leaf' }))) {
        Stop-DsrUpgradeVerification 'Source selection has the wrong file type' 4
    }
    return $selected
}

function Get-DsrUpgradeBuildDeadline {
    param([Diagnostics.Stopwatch]$Clock, [int]$Seconds)
    $remaining = $Seconds - [int][Math]::Floor($Clock.Elapsed.TotalSeconds)
    if ($remaining -lt 1) { Stop-DsrUpgradeVerification 'Source verification exceeded its deadline' 5 }
    return $remaining
}

function Invoke-DsrUpgradeBunOperation {
    param($Build, [string]$Executable, [string[]]$Arguments, [string]$Directory,
        [string]$Label, [int]$FailureCode = 6, $Environment = @{})
    $remaining = Get-DsrUpgradeBuildDeadline $Build.clock $Build.timeout
    $result = Invoke-DsrUpgradeCommand $Executable $Arguments $Directory $Build.work $remaining `
        -Maximum 33554432 -Environment $Environment
    if ($result.timed_out -or (Test-DsrUpgradeInterrupted $result.exit_code)) {
        Stop-DsrUpgradeVerification ($Label + ' interrupted or timed out') 5
    }
    if ($result.exit_code -ne 0) {
        Stop-DsrUpgradeVerification ($Label + ' failed: ' + $result.stderr) $FailureCode
    }
    return $result.stdout
}

# Bun uses the source installer's committed-manifest/lock policy even for a
# checkout-based updater check. Capture the selected commit before dependency
# code runs; neither staged metadata nor a changed HEAD can redefine it later.
function Get-DsrUpgradeBunFile {
    param($Build, [string]$Directory, [string]$Relative)
    try { $path = Resolve-DsrUpgradeSourcePath $Directory $Relative }
    catch { Stop-DsrUpgradeVerification ('Bun source selection must be a regular file: ' + $Relative) 4 }
    $relativePath = [IO.Path]::GetRelativePath($Build.root, $path).Replace('\', '/')
    $item = Get-Item -LiteralPath $path -Force
    if ($item.Length -gt 33554432) { Stop-DsrUpgradeVerification 'Bun source metadata or entry exceeds its size bound' 4 }
    $row = Invoke-DsrUpgradeBunOperation $Build $Build.git `
        ($Build.git_arguments + @('ls-tree', '-z', $Build.commit, '--', $relativePath)) `
        $Build.root 'Bun committed source inspection' 4 $Build.git_environment
    $pattern = '\A(?:100644|100755) blob ([0-9a-f]{40}|[0-9a-f]{64})\t' + [regex]::Escape($relativePath) + '\x00\z'
    $selected = [regex]::Match($row, $pattern)
    if (-not $selected.Success) { Stop-DsrUpgradeVerification ('Bun source requires a committed regular file: ' + $relativePath) 4 }
    $expected = $selected.Groups[1].Value
    $actual = (Invoke-DsrUpgradeBunOperation $Build $Build.git `
        ($Build.git_arguments + @('hash-object', '--no-filters', '--', $path)) `
        $Build.root 'Bun source byte inspection' 4 $Build.git_environment).Trim()
    if ($actual -cne $expected) {
        # Normal Windows text checkouts can use CRLF. Let Git normalize text,
        # while disabling its selected external clean/process filter so this
        # admission step cannot execute an arbitrary filter command.
        $attributes = Invoke-DsrUpgradeBunOperation $Build $Build.git `
            ($Build.git_arguments + @('check-attr', '-z', 'filter', '--', $relativePath)) `
            $Build.root 'Bun source attribute inspection' 4 $Build.git_environment
        $fields = $attributes.Split([char]0)
        if ($fields.Count -ne 4 -or $fields[0] -cne $relativePath -or $fields[1] -cne 'filter' -or
            $fields[2] -cnotmatch '^[A-Za-z0-9_/-][A-Za-z0-9._/-]*$' -or $fields[3] -cne '') {
            Stop-DsrUpgradeVerification 'Bun source filter selection is invalid' 4
        }
        $filter = $fields[2]
        $actual = (Invoke-DsrUpgradeBunOperation $Build $Build.git `
            ($Build.git_arguments + @('-c', "filter.$filter.clean=", '-c', "filter.$filter.process=",
                '-c', "filter.$filter.required=false", 'hash-object', "--path=$relativePath", '--', $path)) `
            $Build.root 'Bun normalized source inspection' 4 $Build.git_environment).Trim()
    }
    if ($actual -cne $expected) { Stop-DsrUpgradeVerification ('Bun source differs from its committed file: ' + $relativePath) 4 }
    return @{ path = $path; relative = $relativePath; size_bytes = $item.Length;
        sha256 = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash }
}

function Read-DsrUpgradeBunManifest {
    param([string]$Path)
    if ((Get-Item -LiteralPath $Path -Force).Length -gt 8388608) {
        Stop-DsrUpgradeVerification 'Bun package.json exceeds its size bound' 4
    }
    try { $document = ConvertFrom-Json -AsHashtable -Depth 100 -InputObject ([IO.File]::ReadAllText($Path)) }
    catch { Stop-DsrUpgradeVerification 'Bun package.json is not valid JSON' 4 }
    if ($document -isnot [Collections.IDictionary]) { Stop-DsrUpgradeVerification 'Bun package.json must be an object' 4 }
    return $document
}

function Assert-DsrUpgradeBunInputs {
    param($Build, [object[]]$Evidence)
    foreach ($file in $Evidence) {
        try { $path = Resolve-DsrUpgradeSourcePath $Build.root $file.relative }
        catch { Stop-DsrUpgradeVerification ('Selected Bun source changed during the build: ' + $file.relative) 4 }
        if ((Get-Item -LiteralPath $path -Force).Length -ne $file.size_bytes -or
            (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -cne $file.sha256) {
            Stop-DsrUpgradeVerification ('Selected Bun source changed during the build: ' + $file.relative) 4
        }
    }
}

function Build-DsrUpgradeBunExecutables {
    param([string]$Root, [string]$Tree, [string]$Entry, [string]$Name, [string]$Output,
        [string]$Work, [Diagnostics.Stopwatch]$Clock, [int]$Timeout, [object[]]$Names)
    # The controller selects the platform/variant family. Direct worker calls
    # retain their conventional primary when no family was supplied.
    if ($null -eq $Names -or $Names.Count -eq 0) {
        Stop-DsrUpgradeVerification 'Missing Bun executable family' 4
    }
    $members = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $family = foreach ($configuredName in $Names) {
        if ($configuredName -isnot [string]) { Stop-DsrUpgradeVerification 'Invalid Bun executable name' 4 }
        $member = $configuredName -replace '(?i)\.exe$', ''
        if ($member -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._+-]{0,254}\z' -or $member.Contains('..') -or
            $member.EndsWith('.') -or $member.EndsWith('.sha256', [StringComparison]::OrdinalIgnoreCase) -or
            $member -match '^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\.|$)' -or
            ($member.Length + 4) -gt 255 -or -not $members.Add($member)) {
            Stop-DsrUpgradeVerification 'Invalid or duplicate Bun executable name' 4
        }
        @{ name = $configuredName; member = $member }
    }
    if (-not $members.Contains($Name)) { Stop-DsrUpgradeVerification 'Missing primary Bun executable' 4 }
    $compiler = Find-DsrUpgradeApplication bun
    $git = Find-DsrUpgradeApplication git
    if (-not $compiler -or -not $git) { Stop-DsrUpgradeVerification 'Bun source verification requires installed Bun and Git' 3 }
    $gitEnvironment = @{ GIT_TERMINAL_PROMPT = '0'; GIT_NO_REPLACE_OBJECTS = '1' }
    foreach ($key in @('GIT_DIR', 'GIT_WORK_TREE', 'GIT_COMMON_DIR', 'GIT_INDEX_FILE',
        'GIT_OBJECT_DIRECTORY', 'GIT_ALTERNATE_OBJECT_DIRECTORIES', 'GIT_CONFIG',
        'GIT_CONFIG_PARAMETERS', 'GIT_CONFIG_COUNT', 'GIT_IMPLICIT_WORK_TREE', 'GIT_PREFIX',
        'GIT_SHALLOW_FILE', 'GIT_GRAFT_FILE', 'GIT_NAMESPACE', 'GIT_REPLACE_REF_BASE')) {
        $gitEnvironment[$key] = $null
    }
    $build = @{ root = $Root; work = $Work; clock = $Clock; timeout = $Timeout;
        git = $git; git_environment = $gitEnvironment;
        git_arguments = @('-C', $Root, '-c', "core.worktree=$Root", '-c', "core.hooksPath=$Work",
            '-c', 'core.fsmonitor=false', '--literal-pathspecs') }
    $build.commit = (Invoke-DsrUpgradeBunOperation $build $git `
        ($build.git_arguments + @('rev-parse', '--verify', 'HEAD^{commit}')) `
        $Root 'Bun source commit inspection' 4 $gitEnvironment).Trim()
    if ($build.commit -cnotmatch '^([0-9a-f]{40}|[0-9a-f]{64})$') {
        Stop-DsrUpgradeVerification 'Bun source requires a committed checkout' 4
    }
    $evidence = [Collections.Generic.List[object]]::new()
    $manifestFile = Get-DsrUpgradeBunFile $build $Tree 'package.json'
    $evidence.Add($manifestFile)
    $manifest = Read-DsrUpgradeBunManifest $manifestFile.path
    # Resolve every requested provider before dependency code or a compiler
    # can run. A scalar bin supplies only the primary, never its companions.
    $plan = foreach ($selection in $family) {
        $primary = $selection.member.Equals($Name, [StringComparison]::OrdinalIgnoreCase)
        $selectedEntry = if ($primary -and $Entry) { $Entry } else { $null }
        if ($null -eq $selectedEntry) {
            $bins = $manifest['bin']
            if ($bins -is [Collections.IDictionary]) {
                $matches = @($bins.Keys | Where-Object { $_ -ceq $selection.member })
                if ($matches.Count -eq 1) { $selectedEntry = $bins[$matches[0]] }
            } elseif ($primary -and $bins -is [string]) { $selectedEntry = $bins }
        }
        if ($selectedEntry -isnot [string] -or -not $selectedEntry) {
            Stop-DsrUpgradeVerification ('Select a Bun entry with source_entry for the primary or its exact package.json bin: ' + $selection.name) 4
        }
        if ($selectedEntry.StartsWith('./', [StringComparison]::Ordinal)) { $selectedEntry = $selectedEntry.Substring(2) }
        $provider = Get-DsrUpgradeBunFile $build $Tree $selectedEntry
        $evidence.Add($provider)
        @{ name = $selection.name; entry = $provider.relative; operand = './' + $selectedEntry;
            output = $(if ($primary) { $Output } else { [IO.Path]::Combine($Work, $selection.member + '.exe') }) }
    }
    $comparison = if ([OperatingSystem]::IsWindows()) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    $dependencyRoot = $Tree
    while ($true) {
        $locks = @()
        foreach ($filename in @('bun.lock', 'bun.lockb')) {
            $candidate = Get-Item -LiteralPath ([IO.Path]::Combine($dependencyRoot, $filename)) -Force -ErrorAction SilentlyContinue
            if ($null -ne $candidate) { $locks += Get-DsrUpgradeBunFile $build $dependencyRoot $filename }
        }
        if ($locks.Count -gt 0) {
            foreach ($lock in $locks) { $evidence.Add($lock) }
            $dependencyManifest = Get-DsrUpgradeBunFile $build $dependencyRoot 'package.json'
            $evidence.Add($dependencyManifest)
            if (-not $dependencyRoot.Equals($Tree, $comparison)) {
                $document = Read-DsrUpgradeBunManifest $dependencyManifest.path
                $patterns = $document['workspaces']
                if ($patterns -is [Collections.IDictionary]) { $patterns = $patterns['packages'] }
                if ($patterns -isnot [array] -or $patterns.Count -eq 0 -or
                    @($patterns | Where-Object { $_ -isnot [string] -or -not $_ }).Count -gt 0) {
                    Stop-DsrUpgradeVerification 'Bun ancestor lock requires a declared workspace' 4
                }
            }
            break
        }
        if ($dependencyRoot.Equals($Root, $comparison)) {
            Stop-DsrUpgradeVerification 'Bun source requires a committed bun.lock or bun.lockb in its package or workspace' 4
        }
        $dependencyRoot = [IO.Path]::GetDirectoryName($dependencyRoot)
        if (-not $dependencyRoot) { Stop-DsrUpgradeVerification 'Bun package escaped its configured checkout' 4 }
    }
    # Bun owns workspace/glob interpretation. A nearby root lock alone does
    # not grant an unrelated nested package membership in that workspace.
    $environment = @{ NODE_OPTIONS = $null; BUN_OPTIONS = $null }
    $projectBin = (Invoke-DsrUpgradeBunOperation $build $compiler @('pm', 'bin') $Tree `
        'Bun workspace selection' 4 $environment).TrimEnd([char[]]"`r`n")
    $expectedBin = [IO.Path]::Combine($dependencyRoot, 'node_modules', '.bin')
    if (-not $projectBin.Replace('\', '/').Equals($expectedBin.Replace('\', '/'), $comparison)) {
        Stop-DsrUpgradeVerification 'Bun did not select the committed dependency root for this package' 4
    }
    $null = Invoke-DsrUpgradeBunOperation $build $compiler @('install', '--frozen-lockfile') `
        $dependencyRoot 'Bun frozen dependency installation' 6 $environment
    Assert-DsrUpgradeBunInputs $build $evidence.ToArray()
    $arguments = @('build', '--compile')
    if ([OperatingSystem]::IsWindows()) {
        $target = switch ([Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()) {
            'X64' { 'bun-windows-x64-baseline' }; 'Arm64' { 'bun-windows-arm64' }
            default { Stop-DsrUpgradeVerification 'Unsupported native Windows Bun architecture' 4 }
        }
        $arguments += '--target=' + $target
    }
    foreach ($job in $plan) {
        $null = Invoke-DsrUpgradeBunOperation $build $compiler ($arguments + @('--outfile', $job.output, $job.operand)) $Tree 'Bun verification compilation' 6 $environment
        Assert-DsrUpgradeBunInputs $build $evidence.ToArray()
    }
    # Capture the complete family after the last compilation. A later build
    # cannot leave an earlier member missing or replace it with a linked file.
    $receipts = foreach ($job in $plan) {
        try { $artifact = Resolve-DsrUpgradeSourcePath $Work ([IO.Path]::GetFileName($job.output)) }
        catch { Stop-DsrUpgradeVerification 'Bun compilation did not produce a regular executable' 6 }
        if ((Get-Item -LiteralPath $artifact -Force).Length -le 0) {
            Stop-DsrUpgradeVerification 'Bun build produced an empty executable' 6
        }
        @{ name = $job.name; entry = $job.entry;
            sha256 = (Get-FileHash -LiteralPath $artifact -Algorithm SHA256).Hash.ToLowerInvariant() }
    }
    return @{ libc = ''; entries = @($receipts) }
}

# The installer module is definitions-only. Transport bundles it when this
# field is present; direct module users load the adjacent shared policy lazily.
function Get-DsrUpgradeGoLinkerSelection {
    param($Config, [string]$Commit)
    if (-not $Config.Contains('source_go_ldflags')) { return @{ go_ldflags = @() } }
    if ($Config['language'] -cne 'go') {
        Stop-DsrUpgradeVerification 'Go source linker flags require explicit language go' 4
    }
    if (-not (Get-Command Assert-DsrGoLinkerFlags -CommandType Function -ErrorAction SilentlyContinue) -or
        -not (Get-Command Resolve-DsrGoLinkerFlags -CommandType Function -ErrorAction SilentlyContinue)) {
        if (-not $PSScriptRoot) { Stop-DsrUpgradeVerification 'Missing shared Go source policy' 3 }
        $module = [IO.Path]::Combine($PSScriptRoot, 'install_source_windows.ps1')
        $file = Get-Item -LiteralPath $module -Force -ErrorAction SilentlyContinue
        if ($null -eq $file -or $file.PSIsContainer -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            Stop-DsrUpgradeVerification 'Missing shared Go source policy' 3
        }
        . $module
    }
    function Stop-DsrInstall {
        param([string]$Message, [int]$Code = 1)
        Stop-DsrUpgradeVerification $Message $Code
    }
    Assert-DsrGoLinkerFlags $Config.source_go_ldflags
    $selection = @{ go_ldflags = @($Config.source_go_ldflags) }
    if ($PSBoundParameters.ContainsKey('Commit')) {
        $selection['source_ref'] = 'HEAD'
        $selection['source_commit'] = $Commit
        $selection['go_resolved_ldflags'] = @(Resolve-DsrGoLinkerFlags $Config.source_go_ldflags 'HEAD' $Commit)
    }
    return $selection
}

function Get-DsrUpgradeGitEnvironment {
    $environment = @{ GIT_TERMINAL_PROMPT = '0'; GIT_NO_REPLACE_OBJECTS = '1' }
    foreach ($key in @('GIT_DIR', 'GIT_WORK_TREE', 'GIT_COMMON_DIR', 'GIT_INDEX_FILE',
        'GIT_OBJECT_DIRECTORY', 'GIT_ALTERNATE_OBJECT_DIRECTORIES', 'GIT_CONFIG',
        'GIT_CONFIG_PARAMETERS', 'GIT_CONFIG_COUNT', 'GIT_IMPLICIT_WORK_TREE', 'GIT_PREFIX',
        'GIT_SHALLOW_FILE', 'GIT_GRAFT_FILE', 'GIT_NAMESPACE', 'GIT_REPLACE_REF_BASE', 'GIT_TEMPLATE_DIR')) {
        $environment[$key] = $null
    }
    return $environment
}

function Get-DsrUpgradeGoCommit {
    param([string]$Root, [string]$Work, [Diagnostics.Stopwatch]$Clock, [int]$Timeout)
    $git = Find-DsrUpgradeApplication git
    if (-not $git) { Stop-DsrUpgradeVerification 'Go source linker flags require Git on the selected host' 3 }
    $environment = Get-DsrUpgradeGitEnvironment
    $arguments = @('-C', $Root, '-c', "core.hooksPath=$Work", '-c', 'core.fsmonitor=false',
        '-c', 'submodule.recurse=false', 'rev-parse')
    $run = @{ Directory = $Root; Work = $Work; Environment = $environment; Maximum = 4096 }
    $run.Timeout = Get-DsrUpgradeBuildDeadline $Clock $Timeout
    $observed = Invoke-DsrUpgradeCommand $git ($arguments + @('--show-toplevel')) @run
    if ($observed.timed_out -or (Test-DsrUpgradeInterrupted $observed.exit_code)) {
        Stop-DsrUpgradeVerification 'Go source checkout inspection interrupted or timed out' 5
    }
    if ($observed.exit_code -ne 0 -or -not $observed.stdout.Trim()) {
        Stop-DsrUpgradeVerification 'Go source linker flags require a committed checkout' 4
    }
    $comparison = if ([OperatingSystem]::IsWindows()) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    $top = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($observed.stdout.Trim()))
    if (-not $top.Equals($Root, $comparison)) {
        Stop-DsrUpgradeVerification 'Go source checkout must be the configured repository root' 4
    }
    $run.Timeout = Get-DsrUpgradeBuildDeadline $Clock $Timeout
    $observed = Invoke-DsrUpgradeCommand $git ($arguments + @('--verify', 'HEAD^{commit}')) @run
    if ($observed.timed_out -or (Test-DsrUpgradeInterrupted $observed.exit_code)) {
        Stop-DsrUpgradeVerification 'Go source commit inspection interrupted or timed out' 5
    }
    $commit = $observed.stdout.Trim()
    if ($observed.exit_code -ne 0 -or $commit -cnotmatch '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z') {
        Stop-DsrUpgradeVerification 'Go source linker flags require a committed checkout' 4
    }
    return $commit
}

function Build-DsrUpgradeExecutable {
    param($Config, [string]$Binary, [string]$Work, [int]$Timeout, [Collections.IDictionary]$BuildEvidence)
    if ($Config['local_path'] -isnot [string] -or -not [IO.Path]::IsPathFullyQualified($Config['local_path'])) {
        Stop-DsrUpgradeVerification 'Source verification needs an absolute host-local repository path' 4
    }
    $root = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($Config.local_path))
    if (-not [IO.Path]::IsPathFullyQualified($root) -or
        -not (Test-Path -LiteralPath $root -PathType Container) -or
        ((Get-Item -LiteralPath $root -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        Stop-DsrUpgradeVerification 'Source repository is not a regular local directory' 4
    }
    $subdir = if ($Config.Contains('source_subdir')) { $Config.source_subdir } else { '.' }
    $entry = if ($Config.Contains('source_entry')) { $Config.source_entry } else { '' }
    $package = if ($Config.Contains('source_package')) { $Config.source_package } else { '' }
    foreach ($value in @($subdir, $entry, $package)) {
        if ($value -isnot [string]) { Stop-DsrUpgradeVerification 'Source recipe selections must be strings' 4 }
    }
    $tree = Resolve-DsrUpgradeSourcePath $root $subdir -Directory
    $language = if ($Config.Contains('language')) { $Config.language } else { '' }
    if ($language -isnot [string]) { Stop-DsrUpgradeVerification 'Source language must be a string' 4 }
    $goLinker = Get-DsrUpgradeGoLinkerSelection $Config
    [string[]]$goTags = @()
    if ($Config.Contains('source_go_tags')) {
        if ($language -cne 'go' -or $Config.source_go_tags -isnot [array] -or $Config.source_go_tags.Count -gt 64) {
            Stop-DsrUpgradeVerification 'Go source tags require explicit language go and a bounded literal array' 4
        }
        $tags = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($tag in $Config.source_go_tags) {
            if ($tag -isnot [string] -or $tag.Length -gt 128 -or
                $tag -cnotmatch '\A[A-Za-z0-9_][A-Za-z0-9_.]*\z' -or -not $tags.Add($tag)) {
                Stop-DsrUpgradeVerification 'Go source tags must be unique literal names' 4
            }
        }
        $goTags = @($Config.source_go_tags)
    }
    if (-not $language) {
        if (Test-Path -LiteralPath ([IO.Path]::Combine($tree, 'Cargo.toml')) -PathType Leaf) { $language = 'rust' }
        elseif (Test-Path -LiteralPath ([IO.Path]::Combine($tree, 'go.mod')) -PathType Leaf) { $language = 'go' }
    }
    $name = $Binary -replace '(?i)\.exe$', ''
    $output = [IO.Path]::Combine($Work, "$name.exe")
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $run = @{ Directory = $tree; Work = $Work; Timeout = $Timeout; Maximum = 33554432 }
    if ($language -ceq 'rust') {
        if ($entry -or ($package -and $package -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_-]*$')) {
            Stop-DsrUpgradeVerification 'Invalid Rust source entry or package selection' 4
        }
        $compiler = Find-DsrUpgradeApplication cargo
        if (-not $compiler) { Stop-DsrUpgradeVerification 'Cargo is not installed on the selected host' 3 }
        $manifest = Resolve-DsrUpgradeSourcePath $tree 'Cargo.toml'
        $target = [IO.Path]::Combine($Work, 'target')
        $arguments = @('build', '--release', '--message-format=json-render-diagnostics', '--manifest-path', $manifest,
            '--target-dir', $target, '--bin', $name)
        if ($package) { $arguments += @('--package', $package) }
        if ($Config.Contains('source_features')) {
            if ($Config.source_features -isnot [array] -or $Config.source_features.Count -gt 64) {
                Stop-DsrUpgradeVerification 'Cargo features must be a bounded literal array' 4
            }
            $features = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            foreach ($feature in $Config.source_features) {
                if ($feature -isnot [string] -or $feature.Length -gt 128 -or
                    $feature -cnotmatch '^[A-Za-z0-9_][A-Za-z0-9_.+\-]*(/[A-Za-z0-9_][A-Za-z0-9_.+\-]*)?$' -or
                    -not $features.Add($feature)) { Stop-DsrUpgradeVerification 'Invalid Cargo feature selection' 4 }
                $arguments += @('--features', $feature)
            }
        }
        if ($Config.Contains('source_no_default_features')) {
            if ($Config.source_no_default_features -isnot [bool]) { Stop-DsrUpgradeVerification 'Cargo default-feature switch must be Boolean' 4 }
            if ($Config.source_no_default_features) { $arguments += '--no-default-features' }
        }
        $environment = @{ CARGO_BUILD_TARGET = $null; CARGO_TARGET_DIR = $null }
        $run.Timeout = Get-DsrUpgradeBuildDeadline $clock $Timeout
        $built = Invoke-DsrUpgradeCommand $compiler $arguments @run -Environment $environment
        if ($built.timed_out -or (Test-DsrUpgradeInterrupted $built.exit_code)) { Stop-DsrUpgradeVerification 'Rust verification build interrupted or timed out' 5 }
        if ($built.exit_code -ne 0) { Stop-DsrUpgradeVerification ('Rust verification build failed: ' + $built.stderr) 6 }
        $messages = @($built.stdout -split '\r?\n' | Where-Object { $_.Trim() } | ForEach-Object { ConvertFrom-Json -AsHashtable -InputObject $_ -ErrorAction Stop })
        $artifacts = @($messages | Where-Object { $_['reason'] -ceq 'compiler-artifact' -and $_.target.name -ceq $name -and $_.target.kind -ccontains 'bin' })
        $finished = @($messages | Where-Object { $_['reason'] -ceq 'build-finished' })
        if ($artifacts.Count -ne 1 -or $finished.Count -ne 1 -or $finished[0].success -ne $true -or
            $artifacts[0].executable -isnot [string]) { Stop-DsrUpgradeVerification 'Cargo did not identify exactly one successful executable' 6 }
        $selected = [IO.Path]::GetFullPath($artifacts[0].executable)
        $relative = [IO.Path]::GetRelativePath($target, $selected).Replace('\', '/')
        $selected = Resolve-DsrUpgradeSourcePath $target $relative
        [IO.File]::Copy($selected, $output, $false)
    } elseif ($language -ceq 'go') {
        if ($package -or $Config.Contains('source_features') -or $Config.Contains('source_no_default_features')) {
            Stop-DsrUpgradeVerification 'Cargo source selections cannot be used for Go' 4
        }
        $compiler = Find-DsrUpgradeApplication go
        if (-not $compiler) { Stop-DsrUpgradeVerification 'Go is not installed on the selected host' 3 }
        $cursor = $tree; $workspace = ''; $module = ''
        while ($true) {
            foreach ($filename in @('go.work', 'go.mod')) {
                $candidate = [IO.Path]::Combine($cursor, $filename)
                if (Test-Path -LiteralPath $candidate) {
                    $null = Resolve-DsrUpgradeSourcePath $cursor $filename
                    if ($filename -eq 'go.work' -and -not $workspace) { $workspace = $candidate }
                    if ($filename -eq 'go.mod' -and -not $module) { $module = $candidate }
                }
            }
            if ($cursor -eq $root) { break }
            $parent = [IO.Path]::GetDirectoryName($cursor)
            if (-not $parent -or $parent -eq $cursor) { Stop-DsrUpgradeVerification 'Source directory escaped its configured checkout' 4 }
            $cursor = $parent
        }
        if (-not $workspace -and -not $module) { Stop-DsrUpgradeVerification 'No Go module or workspace in the selected checkout' 4 }
        if ($Config.Contains('go_updater_providers')) {
            $providers = $Config.go_updater_providers
            if ($providers -isnot [array] -or $providers.Count -eq 0) {
                Stop-DsrUpgradeVerification 'Missing Go executable family' 4
            }
        } else {
            # Standalone worker requests can select a single conventional command.
            if (-not $entry) {
                $choices = @('.', "cmd/$name") | Where-Object {
                    $dir = [IO.Path]::Combine($tree, $_)
                    (Test-Path -LiteralPath $dir -PathType Container) -and
                        @(Get-ChildItem -LiteralPath $dir -Filter '*.go' -File).Count -gt 0
                }
                if (@($choices).Count -ne 1) { Stop-DsrUpgradeVerification 'Select one Go executable with source_entry' 4 }
                $entry = @($choices)[0]
            }
            $explicit = Resolve-DsrUpgradeSourcePath $tree $entry -Directory
            $providers = @(@{ name = $Binary; paths = @([IO.Path]::GetRelativePath($root, $explicit).Replace('\', '/')) })
        }

        $members = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $plan = foreach ($provider in $providers) {
            if ($provider -isnot [Collections.IDictionary] -or $provider['name'] -isnot [string] -or
                $provider.paths -isnot [array] -or $provider.paths.Count -notin @(1, 2)) {
                Stop-DsrUpgradeVerification 'Invalid Go executable family member' 4
            }
            $member = $provider.name -replace '(?i)\.exe$', ''
            if ($member -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._+-]{0,254}\z' -or $member.Contains('..') -or
                $member.EndsWith('.') -or $member -match '^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\.|$)' -or
                -not $members.Add($member)) { Stop-DsrUpgradeVerification 'Invalid or duplicate Go executable name' 4 }
            $selected = $null
            foreach ($path in $provider.paths) {
                if ($path -isnot [string] -or ($path -ne '.' -and
                    ($path -cnotmatch '\A[A-Za-z0-9_][A-Za-z0-9._+/-]*\z' -or
                     @($path.Split('/') | Where-Object { $_ -in @('', '.', '..', '.git') }).Count))) {
                    Stop-DsrUpgradeVerification 'Invalid Go package path' 4
                }
                if ($subdir -ne '.' -and $path -cne $subdir -and
                    -not $path.StartsWith($subdir + '/', [StringComparison]::Ordinal)) {
                    Stop-DsrUpgradeVerification 'Go package is outside source_subdir' 4
                }
                if ($null -ne $selected) { continue }
                # A conventional cmd directory takes precedence over the root.
                if ($null -eq (Get-Item -LiteralPath ([IO.Path]::Combine($root, $path)) -Force -ErrorAction SilentlyContinue)) { continue }
                $directory = Resolve-DsrUpgradeSourcePath $root $path -Directory
                $relative = [IO.Path]::GetRelativePath($tree, $directory).Replace('\', '/')
                $selected = @{ name = $provider.name; entry = $path; operand = "./$relative/";
                    output = [IO.Path]::Combine($Work, "$member.exe") }
            }
            if ($null -eq $selected) { Stop-DsrUpgradeVerification ('Missing Go package for ' + $member) 4 }
            $selected
        }
        if (-not $members.Contains($name)) { Stop-DsrUpgradeVerification 'Missing primary Go executable' 4 }
        $environment = @{ GOENV = 'off'; GOWORK = $(if ($workspace) { $workspace } else { 'off' });
            GOFLAGS = ''; GO111MODULE = 'on'; GOTOOLCHAIN = 'local'; GOOS = ''; GOARCH = '' }
        [string[]]$goTagArguments = @()
        if ($goTags.Count -gt 0) { $goTagArguments = @('-tags', [string]::Join(',', $goTags)) }
        [string[]]$goLinkerArguments = @()
        if ($goLinker.go_ldflags.Count -gt 0) {
            # This records the local checkout HEAD; dirty inputs remain valid
            # for updater verification and are not a release-source attestation.
            $commit = Get-DsrUpgradeGoCommit $root $Work $clock $Timeout
            $goLinker = Get-DsrUpgradeGoLinkerSelection $Config $commit
            $goLinkerArguments = @('-ldflags', [string]::Join(' ', $goLinker.go_resolved_ldflags))
            $gitEnvironment = Get-DsrUpgradeGitEnvironment
            foreach ($key in $gitEnvironment.Keys) { $environment[$key] = $gitEnvironment[$key] }
        }
        $receipts = foreach ($job in $plan) {
            $run.Timeout = Get-DsrUpgradeBuildDeadline $clock $Timeout
            $listed = Invoke-DsrUpgradeCommand $compiler (@('list') + $goTagArguments + @('-f', '{{.Name}}', $job.operand)) @run -Environment $environment
            if ($listed.timed_out -or (Test-DsrUpgradeInterrupted $listed.exit_code)) { Stop-DsrUpgradeVerification 'Go package selection interrupted or timed out' 5 }
            if ($listed.exit_code -ne 0 -or $listed.stdout.Trim() -cne 'main') {
                Stop-DsrUpgradeVerification ('Selected Go source is not one executable package: ' + $job.entry) 6
            }
            $run.Timeout = Get-DsrUpgradeBuildDeadline $clock $Timeout
            $built = Invoke-DsrUpgradeCommand $compiler (@('build') + $goTagArguments + $goLinkerArguments + @('-o', $job.output, $job.operand)) @run -Environment $environment
            if ($built.timed_out -or (Test-DsrUpgradeInterrupted $built.exit_code)) { Stop-DsrUpgradeVerification 'Go verification build interrupted or timed out' 5 }
            if ($built.exit_code -ne 0) { Stop-DsrUpgradeVerification ('Go verification build failed: ' + $built.stderr) 6 }
            $artifact = Resolve-DsrUpgradeSourcePath $Work ([IO.Path]::GetFileName($job.output))
            if ((Get-Item -LiteralPath $artifact).Length -le 0) { Stop-DsrUpgradeVerification 'Go build produced an empty executable' 6 }
            if (($job.name -replace '(?i)\.exe$', '') -ieq $name) { $output = $artifact }
            @{ name = $job.name; entry = $job.entry; sha256 = (Get-FileHash -LiteralPath $artifact -Algorithm SHA256).Hash.ToLowerInvariant() }
        }
        if ($goLinker.go_ldflags.Count -gt 0 -and (Get-DsrUpgradeGoCommit $root $Work $clock $Timeout) -cne $commit) {
            Stop-DsrUpgradeVerification 'Go source HEAD changed during the verification build' 4
        }
        if ($null -ne $BuildEvidence) {
            $BuildEvidence['go_source'] = @{ libc = ''; entries = @($receipts) }
            if ($goLinker.go_ldflags.Count -gt 0) {
                foreach ($key in $goLinker.Keys) { $BuildEvidence['go_source'][$key] = $goLinker[$key] }
            }
        }
    } elseif ($language -cin @('bun', 'typescript')) {
        if ($package -or $Config.Contains('source_features') -or $Config.Contains('source_no_default_features')) {
            Stop-DsrUpgradeVerification 'Cargo source selections cannot be used for Bun or TypeScript' 4
        }
        if ($Config.Contains('bun_updater_names')) {
            if ($Config.bun_updater_names -isnot [array] -or $Config.bun_updater_names.Count -eq 0) {
                Stop-DsrUpgradeVerification 'Missing Bun executable family' 4
            }
            $bunNames = @($Config.bun_updater_names)
        } elseif ($Config.Contains('workspace_binaries') -or $Config.Contains('workspace_binaries_by_target')) {
            Stop-DsrUpgradeVerification 'Bun workspace verification requires the selected executable family' 4
        } else { $bunNames = @($Binary) }
        $bunEvidence = Build-DsrUpgradeBunExecutables $root $tree $entry $name $output $Work $clock $Timeout $bunNames
        if ($null -ne $BuildEvidence) { $BuildEvidence['bun_source'] = $bunEvidence }
    } else {
        Stop-DsrUpgradeVerification 'Windows source verification supports Go, Rust, Bun and TypeScript' 3
    }
    if (-not (Test-Path -LiteralPath $output -PathType Leaf) -or (Get-Item -LiteralPath $output).Length -le 0) {
        Stop-DsrUpgradeVerification 'Source build produced no executable' 6
    }
    if ($language -ceq 'go' -and $null -ne $BuildEvidence) { $BuildEvidence['go_tags'] = @($goTags) }
    return $output
}

function Invoke-DsrUpgradeRequest {
    param($Request)
    $ErrorActionPreference = 'Stop'
    $result = [ordered]@{ tool = $null; binary = $null; platform = Get-DsrUpgradePlatform;
        observed_hostname = [Environment]::MachineName; status = 'error'; exit_code = $null;
        verification_exit_code = 4; expected_version = $null; latest_version = $null;
        built_from_source = $false; build_planned = $false; dry_run = $false; found_asset = $false; output = '' }
    $work = $null
    try {
        if ($PSVersionTable.PSVersion -lt [version]'7.4') { Stop-DsrUpgradeVerification 'Windows verification requires PowerShell 7.4 or newer' 3 }
        if ($Request -isnot [Collections.IDictionary] -or $Request['config'] -isnot [Collections.IDictionary] -or
            $Request['tool'] -isnot [string] -or $Request.tool -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_.+-]{0,127}$' -or
            $Request.tool.Contains('..')) { Stop-DsrUpgradeVerification 'Invalid verification request' 4 }
        $result.tool = $Request.tool
        $config = $Request.config
        $binary = if ($config.Contains('binary_name') -and $config.binary_name) { $config.binary_name }
            elseif ($config.Contains('tool_name') -and $config.tool_name) { $config.tool_name } else { $Request.tool }
        if ($binary -isnot [string] -or $binary -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_.+-]{0,127}$' -or $binary.Contains('..')) {
            Stop-DsrUpgradeVerification 'Invalid configured executable name' 4
        }
        $result.binary = $binary
        if ($Request['version'] -isnot [string]) { Stop-DsrUpgradeVerification 'Invalid expected version' 4 }
        $expected = $Request.version -creplace '^v', ''
        if ($expected -and $expected -cnotmatch '^[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$') {
            Stop-DsrUpgradeVerification 'Expected version must be a complete semantic version' 4
        }
        if ($expected) { $result.expected_version = $expected }
        if ($Request['expected_platform'] -isnot [string] -or $Request.expected_platform -cnotmatch '^windows/(amd64|arm64)$' -or
            $result.platform -cne $Request.expected_platform) { Stop-DsrUpgradeVerification 'Observed host platform differs from the selected Windows platform' 4 }
        foreach ($key in @('build_from_source', 'discover')) {
            if ($Request[$key] -isnot [bool]) { Stop-DsrUpgradeVerification 'Invalid Boolean verification policy' 4 }
        }
        foreach ($key in @('build_timeout', 'check_timeout')) {
            if (($Request[$key] -isnot [long] -and $Request[$key] -isnot [int]) -or $Request[$key] -lt 1 -or $Request[$key] -gt 99999) {
                Stop-DsrUpgradeVerification 'Invalid verification deadline' 4
            }
        }
        if ($config.Contains('upgrade_check_args')) { $arguments = $config.upgrade_check_args }
        else { $arguments = @('upgrade', '--check') }
        if ($arguments -isnot [array] -or $arguments.Count -lt 1 -or $arguments.Count -gt 64) {
            Stop-DsrUpgradeVerification 'upgrade_check_args must be a nonempty literal array' 4
        }
        foreach ($argument in $arguments) {
            if ($argument -isnot [string] -or -not $argument -or $argument -match '[\x00-\x1f\x7f]') {
                Stop-DsrUpgradeVerification 'Upgrade arguments must be nonempty single-line strings' 4
            }
        }
        $explicitCheck = $config.Contains('upgrade_check_args')
        if ($Request.Contains('explicit_check_args')) {
            if ($Request.explicit_check_args -isnot [bool]) { Stop-DsrUpgradeVerification 'Invalid explicit-check selection' 4 }
            $explicitCheck = $Request.explicit_check_args
        }
        $application = Find-DsrUpgradeApplication $binary
        if (-not $application -and $binary -cne $Request.tool) { $application = Find-DsrUpgradeApplication $Request.tool }
        $work = [IO.Path]::Combine([IO.Path]::GetTempPath(), 'dsr-upgrade-' + [Guid]::NewGuid().ToString('N'))
        $null = [IO.Directory]::CreateDirectory($work)
        if ($Request.discover -and -not $Request.build_from_source -and -not $explicitCheck) {
            if (-not $application) { $result.status = 'skipped'; $result['reason'] = 'no update-check command'; $result.verification_exit_code = 0; return $result }
            $probe = Invoke-DsrUpgradeCommand $application @('--help') $work $work $Request.check_timeout
            if ($probe.timed_out) { Stop-DsrUpgradeVerification 'Upgrade discovery exceeded its deadline' 1 }
            if (Test-DsrUpgradeInterrupted $probe.exit_code) { Stop-DsrUpgradeVerification 'Upgrade discovery interrupted' 5 }
            if (($probe.stdout + [Environment]::NewLine + $probe.stderr) -notmatch '(?i)upgrade') {
                $result.status = 'skipped'; $result['reason'] = 'no update-check command'; $result.verification_exit_code = 0; return $result
            }
        }
        if ($Request.build_from_source -or -not $application) {
            if ($config['language'] -ceq 'python') {
                Stop-DsrUpgradeVerification ('Python upgrade verification requires the installed updater: ' + $binary) 3
            }
            $buildEvidence = @{}
            $application = Build-DsrUpgradeExecutable $config $binary $work $Request.build_timeout -BuildEvidence $buildEvidence
            $result.built_from_source = $true
            if ($buildEvidence.Contains('go_tags')) { $result['go_tags'] = @($buildEvidence.go_tags) }
            if ($buildEvidence.Contains('go_source')) { $result['go_source'] = $buildEvidence.go_source }
            if ($buildEvidence.Contains('bun_source')) { $result['bun_source'] = $buildEvidence.bun_source }
        }
        $checkEnvironment = @{}
        if ($result.Contains('go_source') -or $result.Contains('bun_source')) {
            $checkEnvironment['PATH'] = $work + [IO.Path]::PathSeparator + $env:PATH
        }
        if ($result.built_from_source -and $config['language'] -cin @('bun', 'typescript')) {
            $checkEnvironment['NODE_OPTIONS'] = $null
            $checkEnvironment['BUN_OPTIONS'] = $null
        }
        $checked = Invoke-DsrUpgradeCommand $application $arguments $work $work $Request.check_timeout -Environment $checkEnvironment
        $result.exit_code = $checked.exit_code
        $result.output = $checked.stdout + $(if ($checked.stdout -and $checked.stderr) { [Environment]::NewLine } else { '' }) + $checked.stderr
        $result.latest_version = Get-DsrUpgradeLatestVersion $result.output
        if (Test-DsrUpgradeInterrupted $checked.exit_code) { Stop-DsrUpgradeVerification 'Upgrade check interrupted' 5 }
        if ($checked.timed_out) { Stop-DsrUpgradeVerification 'Upgrade check exceeded its deadline' 1 }
        if ($checked.exit_code -ne 0 -or $result.output -match '(?i)no suitable release asset|asset not found|failed to find') {
            Stop-DsrUpgradeVerification 'Upgrade check did not find a usable release' 1
        }
        if ($expected -and $result.latest_version -cne $expected) { Stop-DsrUpgradeVerification 'Upgrade check did not resolve the exact released version' 1 }
        $result.status = 'passed'; $result.verification_exit_code = 0; $result.found_asset = $true
    } catch {
        $code = $_.Exception.Data['DsrUpgradeExitCode']
        if ($null -eq $code) { $code = 1 }
        $result.verification_exit_code = [int]$code
        $result.status = if ($code -eq 5) { 'interrupted' } elseif ($code -in @(4, 3)) { 'error' } else { 'failed' }
        $result['error'] = $_.Exception.Message
    } finally {
        # This unique worker scratch contains only its own builds/logs. The
        # checkout, installed updater and existing compiler caches are retained.
        if ($null -ne $work -and [IO.Directory]::Exists($work)) {
            try { [IO.Directory]::Delete($work, $true) } catch { [Console]::Error.WriteLine('Could not remove verification scratch: ' + $work) }
        }
    }
    return $result
}

if (Get-Variable DsrUpgradeRequest -ErrorAction SilentlyContinue) {
    $DsrUpgradeResult = Invoke-DsrUpgradeRequest $DsrUpgradeRequest
    [Console]::Out.WriteLine(($DsrUpgradeResult | ConvertTo-Json -Depth 30 -Compress))
    exit $DsrUpgradeResult.verification_exit_code
}
