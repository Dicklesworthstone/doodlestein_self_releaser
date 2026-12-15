# Embedded by the ordinary Windows installer generator. Source installation is
# explicit execution of repository/dependency code with Git and Rust/Go/Bun;
# private compiler acquisition requires separate -InstallToolchain consent.
# its receipts never claim authentication as a published, signed release.

function Test-DsrSourceRelativePath {
    param($Value, [switch]$Root)
    if ($Root -and $Value -ceq '.') { return $true }
    if ($Value -isnot [string] -or -not $Value -or $Value.Length -gt 1024 -or
        $Value -match '[\\:<>"|?*\x00-\x1f\x7f]') { return $false }
    $parts = $Value.Split('/')
    if ($parts.Count -gt 64) { return $false }
    foreach ($part in $parts) {
        if (-not $part -or $part.Length -gt 240 -or $part -cin @('.', '..') -or
            $part.Equals('.git', [StringComparison]::OrdinalIgnoreCase) -or $part.EndsWith('.') -or $part.EndsWith(' ') -or
            $part -imatch '^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)') { return $false }
    }
    return $true
}

function Assert-DsrGoLinkerFlags {
    param($Flags)
    if ($Flags -isnot [array] -or $Flags.Count -gt 64) {
        Stop-DsrInstall 'Go source linker flags must be an array of at most 64 literal flags' 4
    }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $symbols = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($flag in $Flags) {
        if ($flag -isnot [string] -or $flag.Length -gt 1024 -or -not $seen.Add($flag)) {
            Stop-DsrInstall 'Go source linker flags must be unique bounded strings' 4
        }
        if ($flag -cin @('-s', '-w')) { continue }
        if ($flag -cnotmatch '\A-X=([A-Za-z0-9_][A-Za-z0-9._~/-]*\.[A-Za-z_][A-Za-z0-9_]*)=(.*)\z') {
            Stop-DsrInstall 'Go source linker flags support only -s, -w and -X=importpath.Variable=value' 4
        }
        $symbol = $Matches[1]
        $value = $Matches[2].Replace('${version}', '').Replace('${commit}', '')
        if ($symbol.Contains('..') -or -not $symbols.Add($symbol) -or $value -cnotmatch '\A[A-Za-z0-9._+:/@%=-]*\z') {
            Stop-DsrInstall 'Go source linker assignments require unique symbols and literal values or version/commit placeholders' 4
        }
    }
}

# Go parses -ldflags a second time. The admitted tokens contain no whitespace,
# quotes or compiler switches that could select an external linker. Resolve
# source identity only after Git has pinned the requested revision.
function Resolve-DsrGoLinkerFlags {
    param($Flags, [string]$Reference, [string]$Commit)
    Assert-DsrGoLinkerFlags $Flags
    if ($Commit -cnotmatch '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z') {
        Stop-DsrInstall 'Go source linker flags require the pinned source commit' 4
    }
    $version = '0.0.0-dev+' + $Commit
    if ($Reference.StartsWith('refs/tags/', [StringComparison]::Ordinal)) {
        $version = $Reference.Substring(10)
        if ($version -cmatch '\Av[0-9]') { $version = $version.Substring(1) }
        if ($version -cnotmatch '\A[A-Za-z0-9._+/-]+\z') {
            Stop-DsrInstall 'Go source linker flags require a literal source tag' 4
        }
    }
    $resolved = [Collections.Generic.List[string]]::new()
    foreach ($flag in $Flags) {
        $resolved.Add($flag.Replace('${version}', $version).Replace('${commit}', $Commit))
    }
    Assert-DsrGoLinkerFlags ($resolved.ToArray())
    $resolved.ToArray()
}

function Assert-DsrSourcePolicy {
    param($Source)
    Assert-DsrFields $Source @('language', 'subdir') @('entry', 'package', 'features', 'no_default_features', 'go_tags', 'go_packages', 'go_ldflags')
    if (-not (Test-DsrSourceRelativePath $Source.subdir -Root)) { Stop-DsrInstall 'Invalid embedded Windows source directory' }
    if ($Source.language -cin @('go', 'bun', 'typescript')) {
        if ($Source.language -ceq 'go') {
            Assert-DsrFields $Source @('language', 'subdir', 'entry') @('go_tags', 'go_packages', 'go_ldflags')
            if ($Source.Contains('go_ldflags')) { Assert-DsrGoLinkerFlags $Source.go_ldflags }
            if ($Source.Contains('go_packages')) {
                $settings = $Source.go_packages
                Assert-DsrFields $settings @('main', 'packages')
                if ($settings.packages -isnot [Collections.IDictionary]) { Stop-DsrInstall 'Invalid Go package map' 4 }
                foreach ($name in $settings.packages.psbase.Keys) {
                    if (-not (Test-DsrName $name)) { Stop-DsrInstall 'Invalid Go package command name' 4 }
                }
                $paths = @($settings.packages.psbase.Values)
                if ($null -ne $settings.main) { $paths += $settings.main }
                foreach ($path in $paths) {
                    if ($path -isnot [string] -or $path.Contains('...') -or ($path -cne '.' -and
                        $path -cnotmatch '\A\./[A-Za-z0-9_][A-Za-z0-9._+\-]*(/[A-Za-z0-9_][A-Za-z0-9._+\-]*)*\z')) {
                        Stop-DsrInstall 'Invalid literal Go package directory' 4
                    }
                }
            }
            if ($Source.Contains('go_tags')) {
                if ($Source.go_tags -isnot [array] -or $Source.go_tags.Count -gt 64) {
                    Stop-DsrInstall 'Go source tags must be an array of at most 64 literal names' 4
                }
                $tags = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
                foreach ($tag in $Source.go_tags) {
                    if ($tag -isnot [string] -or $tag.Length -gt 128 -or
                        $tag -cnotmatch '\A[A-Za-z0-9_][A-Za-z0-9_.]*\z' -or -not $tags.Add($tag)) {
                        Stop-DsrInstall 'Go source tags must be unique literal names' 4
                    }
                }
            }
        } else { Assert-DsrFields $Source @('language', 'subdir', 'entry') }
        if ($Source.entry -isnot [string] -or ($Source.entry -and -not (Test-DsrSourceRelativePath $Source.entry -Root))) {
            Stop-DsrInstall 'Invalid embedded Windows Go/Bun source selection'
        }
    } elseif ($Source.language -ceq 'rust') {
        Assert-DsrFields $Source @('language', 'subdir', 'package') @('features', 'no_default_features')
        if ($Source.package -isnot [string] -or ($Source.package -and
            ($Source.package.Length -gt 128 -or -not (Test-DsrName $Source.package)))) {
            Stop-DsrInstall 'Invalid embedded Windows Rust source selection'
        }
        if ($Source.Contains('features')) {
            if ($Source.features -isnot [array] -or $Source.features.Count -gt 64) {
                Stop-DsrInstall 'Rust source features must be an array of at most 64 literal feature names' 4
            }
            $features = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            foreach ($feature in $Source.features) {
                if ($feature -isnot [string] -or $feature.Length -gt 128 -or
                    $feature -cnotmatch '\A[A-Za-z0-9_][A-Za-z0-9_.+\-]*(/[A-Za-z0-9_][A-Za-z0-9_.+\-]*)?\z' -or
                    -not $features.Add($feature)) {
                    Stop-DsrInstall 'Rust source features must be unique literal feature or package/feature names' 4
                }
            }
        }
        if ($Source.Contains('no_default_features') -and $Source.no_default_features -isnot [bool]) {
            Stop-DsrInstall 'Rust source no_default_features must be a Boolean' 4
        }
    } else {
        Stop-DsrInstall 'Unsupported embedded Windows source language'
    }
}

function Invoke-DsrSourceCommand {
    param([string]$Executable, [string[]]$Arguments, [string]$Directory, [string]$Log,
        [int]$Timeout, $Environment = @{}, [int]$FailureCode = 6, [switch]$Capture)
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $Executable
    $start.WorkingDirectory = $Directory
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    foreach ($argument in $Arguments) { $start.ArgumentList.Add($argument) }
    foreach ($name in $Environment.Keys) {
        if ($null -eq $Environment[$name]) { $null = $start.Environment.Remove($name) }
        else { $start.Environment[$name] = [string]$Environment[$name] }
    }
    $output = New-DsrPrivateFile ($Log + '.stdout')
    $errors = $null
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $start
    $started = $false
    $deadline = [Threading.CancellationTokenSource]::new($Timeout * 1000)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $copies = $null
    try {
        $errors = New-DsrPrivateFile ($Log + '.stderr')
        if (-not $process.Start()) { Stop-DsrInstall 'Could not start an installed source-build tool' 3 }
        $started = $true
        $copyOutput = $process.StandardOutput.BaseStream.CopyToAsync($output, 65536, $deadline.Token)
        $copyErrors = $process.StandardError.BaseStream.CopyToAsync($errors, 65536, $deadline.Token)
        $copies = [Threading.Tasks.Task]::WhenAll([Threading.Tasks.Task[]]@($copyOutput, $copyErrors))
        $remaining = [Math]::Max(0, $Timeout * 1000 - [int]$clock.ElapsedMilliseconds)
        if (-not $process.WaitForExit($remaining)) {
            Stop-DsrInstall ('Source command exceeded its deadline; diagnostics: ' + $Log) 5
        }
        # A parent can exit while a descendant retains an inherited output
        # pipe. Parent exit never removes the deadline from stream draining.
        $remaining = [Math]::Max(0, $Timeout * 1000 - [int]$clock.ElapsedMilliseconds)
        if ([Threading.Tasks.Task]::WaitAny([Threading.Tasks.Task[]]@($copies), $remaining) -lt 0 -or
            $deadline.IsCancellationRequested) {
            Stop-DsrInstall ('Source command output exceeded its deadline; diagnostics: ' + $Log) 5
        }
        $null = $copies.GetAwaiter().GetResult()
        $output.Flush($true)
        $errors.Flush($true)
        if ($process.ExitCode -ne 0) {
            # A terminated compiler probe is not an unavailable compiler and
            # must not authorize another toolchain download or source build.
            # Preserve the Unix shell signal convention and Windows Ctrl+C.
            if ((-not [OperatingSystem]::IsWindows() -and $process.ExitCode -ge 129 -and $process.ExitCode -le 192) -or
                ([OperatingSystem]::IsWindows() -and $process.ExitCode -eq -1073741510)) {
                Stop-DsrInstall ('Source command was interrupted; diagnostics: ' + $Log) 5
            }
            Stop-DsrInstall ('Source command failed with exit ' + $process.ExitCode + '; diagnostics: ' + $Log) $FailureCode
        }
    } finally {
        $deadline.Cancel()
        if ($started -and -not $process.HasExited) {
            try { $process.Kill($true); $null = $process.WaitForExit(1000) } catch { }
        }
        # .NET can terminate a live parent's descendants. It cannot establish
        # custody of descendants already orphaned by an exited parent. Close
        # our pipes and return a timeout; do not claim that such children died.
        if ($started) { $process.StandardOutput.Dispose(); $process.StandardError.Dispose() }
        if ($null -ne $copies) { $null = [Threading.Tasks.Task]::WaitAny([Threading.Tasks.Task[]]@($copies), 1000) }
        $process.Dispose()
        $deadline.Dispose()
        if ($null -ne $errors) { $errors.Dispose() }
        $output.Dispose()
    }
    if ($Capture) { return Read-DsrTextFile ($Log + '.stdout') 33554432 }
}

function Get-DsrSourceGitEnvironment {
    param([string]$Repository, [switch]$Authenticate)
    $environment = @{}
    foreach ($name in [Environment]::GetEnvironmentVariables().Keys) {
        if ($name.StartsWith('GIT_', [StringComparison]::OrdinalIgnoreCase)) { $environment[$name] = $null }
    }
    $environment.GIT_CONFIG_NOSYSTEM = '1'
    $environment.GIT_CONFIG_GLOBAL = if ([OperatingSystem]::IsWindows()) { 'NUL' } else { '/dev/null' }
    $environment.GIT_TERMINAL_PROMPT = '0'
    $environment.GIT_NO_REPLACE_OBJECTS = '1'
    $environment.GIT_NO_LAZY_FETCH = '1'
    $environment.GIT_ALLOW_PROTOCOL = 'https'
    $environment.DSR_INSTALLER_GIT_AUTHORIZATION = $null
    if ($Authenticate) {
        $token = Get-DsrGitHubToken
        if ($token) {
            $authorization = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('x-access-token:' + $token))
            $environment.DSR_INSTALLER_GIT_AUTHORIZATION = 'Authorization: Basic ' + $authorization
        }
    }
    return $environment
}

function Get-DsrSourceRepositoryUrl {
    param([string]$Repository)
    return 'https://github.com/' + $Repository + '.git'
}

function Invoke-DsrSourceGit {
    param([string]$Git, [string[]]$Arguments, [string]$Directory, [string]$Log,
        [int]$Timeout, [string]$Repository, $Environment, [switch]$Capture)
    $nullDevice = if ([OperatingSystem]::IsWindows()) { 'NUL' } else { '/dev/null' }
    $options = @('-c', ('core.hooksPath=' + $nullDevice), '-c', 'core.fsmonitor=false', '-c', 'submodule.recurse=false',
        '-c', 'core.autocrlf=false', '-c', 'core.eol=lf', '-c', 'core.symlinks=false', '-c', 'credential.helper=', '-c', 'credential.interactive=false',
        '-c', 'core.askPass=', '-c', 'http.extraHeader=', '-c', 'http.followRedirects=false', '-c', 'http.sslVerify=true',
        '-c', 'protocol.allow=never', '-c', 'protocol.https.allow=always')
    if ([OperatingSystem]::IsWindows()) { $options += @('-c', 'core.longpaths=true') }
    if ($Environment.DSR_INSTALLER_GIT_AUTHORIZATION) {
        # Git 2.31+ reads the repository-scoped header from the child environment.
        # It never appears in a URL, process argument, retained config or log.
        $options += ('--config-env=http.https://github.com/' + $Repository + '.git.extraHeader=DSR_INSTALLER_GIT_AUTHORIZATION')
    }
    return Invoke-DsrSourceCommand $Git ($options + $Arguments) $Directory $Log $Timeout $Environment -FailureCode 8 -Capture:$Capture
}

function Get-DsrSourceInventory {
    param([string]$Listing)
    # An empty committed child tree is valid. ls-tree's successful exit is
    # already required by the acquisition caller; nonempty output is framed.
    if ($Listing -and -not $Listing.EndsWith([string][char]0)) { Stop-DsrInstall 'Incomplete pinned source inventory' 7 }
    $files = [Collections.Generic.List[string]]::new()
    $links = [Collections.Generic.List[object]]::new()
    $symlinks = [Collections.Generic.List[object]]::new()
    $rows = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    $directories = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $nodes = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $Listing.Split([char]0)) {
        if (-not $entry) { continue }
        if ($files.Count + $links.Count + $symlinks.Count -ge 100000 -or
            $entry -cnotmatch '^(100644|100755|120000|160000) (blob|commit) ([0-9a-f]{40}|[0-9a-f]{64})\t(.+)$') {
            Stop-DsrInstall 'Unsupported or excessive pinned Windows source entries' 4
        }
        $mode = $Matches[1]
        $type = $Matches[2]
        $commit = $Matches[3]
        $name = $Matches[4]
        if (($mode -ceq '160000') -ne ($type -ceq 'commit')) { Stop-DsrInstall 'Invalid pinned source entry kind' 4 }
        if (-not (Test-DsrSourceRelativePath $name)) { Stop-DsrInstall 'Unsafe Windows source member' 4 }
        $parts = $name.Split('/')
        $prefix = ''
        for ($index = 0; $index -lt $parts.Count; $index++) {
            $prefix = if ($prefix) { $prefix + '/' + $parts[$index] } else { $parts[$index] }
            $kind = if ($index -lt $parts.Count - 1) { 'directory' } elseif ($mode -ceq '160000') { 'repository' } elseif ($mode -ceq '120000') { 'link' } else { 'file' }
            if ($nodes.ContainsKey($prefix)) {
                $prior = $nodes[$prefix]
                if ($prior.path -cne $prefix -or $prior.kind -cne $kind -or $kind -cne 'directory') {
                    Stop-DsrInstall 'Case-colliding or ambiguous Windows source tree' 4
                }
            } else { $nodes.Add($prefix, @{ path = $prefix; kind = $kind }) }
            if ($kind -ceq 'directory') { $null = $directories.Add($prefix) }
        }
        $rows.Add($name, @{ mode = $mode; git_blob = $commit })
        if ($mode -ceq '160000') { $links.Add(@{ path = $name; source_commit = $commit }) }
        elseif ($mode -ceq '120000') { $symlinks.Add(@{ path = $name; git_blob = $commit }) }
        else { $files.Add($name) }
    }
    $files.Sort([StringComparer]::Ordinal)
    return @{ files = $files.ToArray(); submodules = $links.ToArray(); symlinks = $symlinks.ToArray();
        rows = $rows; directories = $directories; entry_count = $files.Count + $links.Count + $symlinks.Count }
}

function Get-DsrSourceGitBlobHash {
    param([string]$Path, [string]$Expected)
    $stream = Open-DsrReadFile (Get-DsrPlainPath $Path -File)
    $algorithm = if ($Expected.Length -eq 40) { [Security.Cryptography.HashAlgorithmName]::SHA1 } else { [Security.Cryptography.HashAlgorithmName]::SHA256 }
    $hash = [Security.Cryptography.IncrementalHash]::CreateHash($algorithm)
    try {
        $length = $stream.Length
        $header = 'blob ' + $length.ToString([Globalization.CultureInfo]::InvariantCulture) + [char]0
        $hash.AppendData([Text.Encoding]::ASCII.GetBytes($header))
        $buffer = [byte[]]::new(65536)
        while (($count = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) { $hash.AppendData($buffer, 0, $count) }
        if ($stream.Position -ne $length -or $stream.Length -ne $length) { Stop-DsrInstall 'Tracked source changed while its Git blob was checked' 7 }
        return [Convert]::ToHexString($hash.GetHashAndReset()).ToLowerInvariant()
    } finally { $hash.Dispose(); $stream.Dispose() }
}

# Match the strict Windows snapshot policy: links select an exact regular
# tracked file in their own repository, never another link or repository.
function Resolve-DsrSourceLinkReferent {
    param([string]$Path, [string]$Target, $Inventory, [string]$DisplayPath)
    if (-not $Target -or $Target.StartsWith('/') -or $Target.Length -gt 32760 -or
        $Target -cnotmatch '\A[A-Za-z0-9_./+@~#,=()\[\]! -]+\z') {
        Stop-DsrInstall ('Unsafe tracked source link: ' + $DisplayPath) 4
    }
    $parts = [Collections.Generic.List[string]]::new()
    $slash = $Path.LastIndexOf('/')
    if ($slash -ge 0) { foreach ($part in $Path.Substring(0, $slash).Split('/')) { $parts.Add($part) } }
    foreach ($part in $Target.Split('/')) {
        $cursor = $parts -join '/'
        if ($cursor -and -not $Inventory.directories.Contains($cursor)) {
            Stop-DsrInstall ('Tracked source link traverses a non-directory: ' + $DisplayPath) 4
        }
        if (-not $part -or $part -ceq '.') { continue }
        if ($part -ceq '..') {
            if ($parts.Count -eq 0) { Stop-DsrInstall ('Tracked source link escapes its repository: ' + $DisplayPath) 4 }
            $parts.RemoveAt($parts.Count - 1)
            continue
        }
        if (-not (Test-DsrSourceRelativePath $part)) { Stop-DsrInstall ('Unsafe tracked source link component: ' + $DisplayPath) 4 }
        $parts.Add($part)
        $cursor = $parts -join '/'
        if ($Inventory.rows.ContainsKey($cursor) -and $Inventory.rows[$cursor].mode -ceq '160000') {
            Stop-DsrInstall ('Tracked source link enters a nested repository: ' + $DisplayPath) 4
        }
    }
    $relative = $parts -join '/'
    if (-not $Inventory.rows.ContainsKey($relative) -or $Inventory.rows[$relative].mode -cnotin @('100644', '100755')) {
        Stop-DsrInstall ('Tracked source link requires an exact tracked regular file without chains: ' + $DisplayPath) 4
    }
    return $relative
}

function Convert-DsrSourceLinks {
    param($Node, $Graph, $Inventory)
    foreach ($link in $Inventory.symlinks) {
        $index = $Graph.materializations.Count
        $path = if ($Node.path) { $Node.path + '/' + $link.path } else { $link.path }
        if (-not (Test-DsrSourceRelativePath $path)) { Stop-DsrInstall 'Nested tracked source link exceeds the source bounds' 4 }
        $destination = Get-DsrPlainPath ([IO.Path]::Combine($Node.root, $link.path)) -File
        $literal = [IO.Path]::Combine($Node.logs, ('link-' + $index + '-literal'))
        Copy-DsrNewFile $destination $literal
        $literalEvidence = Get-DsrFileEvidence $literal
        if ($literalEvidence.size_bytes -lt 1 -or $literalEvidence.size_bytes -gt 32760) {
            Stop-DsrInstall ('Unsafe tracked source link text: ' + $path) 4
        }
        if ((Get-DsrSourceGitBlobHash $literal $link.git_blob) -cne $link.git_blob) {
            Stop-DsrInstall ('Tracked source link text differs from its pinned Git blob: ' + $path) 7
        }
        $stream = Open-DsrReadFile $literal
        $reader = $null
        try {
            # Do not consume a BOM or otherwise normalize the literal link.
            $reader = [IO.StreamReader]::new($stream, [Text.UTF8Encoding]::new($false, $true), $false, 4096, $true)
            $target = $reader.ReadToEnd()
        } catch { Stop-DsrInstall ('Invalid tracked source link text: ' + $path) 4 }
        finally { if ($null -ne $reader) { $reader.Dispose() }; $stream.Dispose() }
        $referent = Resolve-DsrSourceLinkReferent $link.path $target $Inventory $path
        $fullReferent = if ($Node.path) { $Node.path + '/' + $referent } else { $referent }
        if (-not (Test-DsrSourceRelativePath $fullReferent)) { Stop-DsrInstall 'Nested tracked link referent exceeds the source bounds' 4 }
        $referentPath = Get-DsrPlainPath ([IO.Path]::Combine($Node.root, $referent)) -File
        $referentBlob = $Inventory.rows[$referent].git_blob
        $evidence = Get-DsrFileEvidence $referentPath
        if ((Get-DsrSourceGitBlobHash $referentPath $referentBlob) -cne $referentBlob) {
            # Authenticate supported Git checkout conversions forward, as the
            # Bash source engine does. Never run an external filter as proof.
            $attributes = Invoke-DsrSourceAcquisitionGit $Node $Graph `
                @('--literal-pathspecs', 'check-attr', '-z', 'filter', '--', $referent) ('link-' + $index + '-attributes') -Capture
            $fields = $attributes.Split([char]0)
            if ($fields.Count -ne 4 -or $fields[0] -cne $referent -or $fields[1] -cne 'filter' -or $fields[3] -or
                $fields[2] -cnotmatch '^[A-Za-z0-9_/-][A-Za-z0-9._/-]*$') {
                Stop-DsrInstall ('Unsupported tracked link referent conversion: ' + $path) 4
            }
            $filter = $fields[2]
            $label = 'link-' + $index + '-referent'
            $null = Invoke-DsrSourceAcquisitionGit $Node $Graph `
                @('-c', ('filter.' + $filter + '.clean='), '-c', ('filter.' + $filter + '.smudge='),
                  '-c', ('filter.' + $filter + '.process='), '-c', ('filter.' + $filter + '.required=false'),
                  'cat-file', '--filters', ('--path=' + $referent), $referentBlob) $label
            $expected = Get-DsrFileEvidence ([IO.Path]::Combine($Node.logs, ($label + '.stdout')))
            if ($evidence.sha256 -cne $expected.sha256 -or $evidence.size_bytes -ne $expected.size_bytes) {
                Stop-DsrInstall ('Tracked link referent differs from its pinned source: ' + $path) 7
            }
        }
        $candidate = [IO.Path]::Combine($Node.logs, ('link-' + $index + '-copy'))
        Copy-DsrNewFile $referentPath $candidate
        $copied = Get-DsrFileEvidence $candidate
        if ($copied.sha256 -cne $evidence.sha256 -or $copied.size_bytes -ne $evidence.size_bytes) {
            Stop-DsrInstall ('Tracked link referent changed while materializing: ' + $path) 7
        }
        $null = Get-DsrPlainPath $destination -File
        [IO.File]::Move($candidate, $destination, $true)
        $Graph.materializations.Add(@{ path = $path; git_blob = $link.git_blob; link_target = $target;
            referent_path = $fullReferent; referent_git_blob = $referentBlob;
            sha256 = $evidence.sha256; size_bytes = $evidence.size_bytes;
            literal_path = $literal; literal_sha256 = $literalEvidence.sha256; literal_size_bytes = $literalEvidence.size_bytes })
        $Graph.files.Add($path)
    }
}

function Assert-DsrSourceMaterializations {
    param($Graph)
    foreach ($link in $Graph.materializations) {
        $literal = Get-DsrFileEvidence $link.literal_path
        if ($literal.sha256 -cne $link.literal_sha256 -or $literal.size_bytes -ne $link.literal_size_bytes -or
            (Get-DsrSourceGitBlobHash $link.literal_path $link.git_blob) -cne $link.git_blob) {
            Stop-DsrInstall ('Retained tracked link text changed: ' + $link.path) 7
        }
        foreach ($path in @($link.path, $link.referent_path)) {
            $evidence = Get-DsrFileEvidence (Get-DsrPlainPath ([IO.Path]::Combine($Graph.root, $path)) -File)
            if ($evidence.sha256 -cne $link.sha256 -or $evidence.size_bytes -ne $link.size_bytes) {
                Stop-DsrInstall ('Materialized tracked link or referent changed: ' + $link.path) 7
            }
        }
    }
}

function Resolve-DsrSourceSubmoduleRepository {
    param([string]$Parent, [string]$Url)
    if ($Url.StartsWith('https://github.com/', [StringComparison]::Ordinal)) { $repository = $Url.Substring(19) }
    elseif ($Url.StartsWith('../../', [StringComparison]::Ordinal)) { $repository = $Url.Substring(6) }
    elseif ($Url.StartsWith('../', [StringComparison]::Ordinal)) { $repository = $Parent.Split('/')[0] + '/' + $Url.Substring(3) }
    else { Stop-DsrInstall 'Submodules must select GitHub HTTPS repositories' 4 }
    if ($repository.EndsWith('.git', [StringComparison]::Ordinal)) { $repository = $repository.Substring(0, $repository.Length - 4) }
    if ($repository -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*$') {
        Stop-DsrInstall 'Unsafe or unsupported submodule repository' 4
    }
    return $repository
}

# Every operation in acquisition or graph validation shares its caller's
# deadline. Repository count cannot multiply SourceTimeout into an unbounded
# sequence of requests or local identity checks.
function Invoke-DsrSourceAcquisitionGit {
    param($Node, $Graph, [string[]]$Arguments, [string]$Label, [switch]$Capture)
    $remaining = [Math]::Ceiling(($Graph.timeout * 1000 - $Graph.clock.ElapsedMilliseconds) / 1000.0)
    if ($remaining -le 0) { Stop-DsrInstall 'Source graph operation exceeded its complete-graph deadline' 5 }
    $result = Invoke-DsrSourceGit $Graph.git $Arguments $Node.root ([IO.Path]::Combine($Node.logs, $Label)) `
        ([int]$remaining) $Node.repository $Node.environment -Capture:$Capture
    if ($Graph.clock.ElapsedMilliseconds -ge $Graph.timeout * 1000) {
        Stop-DsrInstall 'Source graph operation exceeded its complete-graph deadline' 5
    }
    if ($Capture) { return $result }
}

function Get-DsrSourceSubmoduleDeclarations {
    param($Node, $Graph, $Inventory)
    $links = @($Inventory.submodules)
    if ($links.Count -eq 0) { return ,@() }
    if ('.gitmodules' -cnotin $Inventory.files) { Stop-DsrInstall 'Pinned gitlinks require a committed regular .gitmodules' 4 }
    # Parse the committed blob directly. Neither a working-tree replacement,
    # an include directive nor a custom update command supplies URL authority.
    try {
        $records = Invoke-DsrSourceAcquisitionGit $Node $Graph `
            @('config', '--no-includes', '--null', '--blob', ($Node.source_commit + ':.gitmodules'),
                '--get-regexp', '^submodule\..*\.(path|url)$') 'git-modules' -Capture
    } catch {
        if ($_.Exception.Data.Contains('DsrExitCode') -and $_.Exception.Data['DsrExitCode'] -eq 5) { throw }
        Stop-DsrInstall 'Invalid committed submodule declarations' 4
    }
    if (-not $records -or -not $records.EndsWith([string][char]0)) {
        Stop-DsrInstall 'Missing or incomplete committed submodule declarations' 4
    }
    $paths = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
    $urls = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
    $names = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($record in $records.Split([char]0)) {
        if (-not $record) { continue }
        $separator = $record.IndexOf("`n", [StringComparison]::Ordinal)
        if ($separator -le 0) { Stop-DsrInstall 'Invalid committed submodule declaration' 4 }
        $key = $record.Substring(0, $separator)
        $value = $record.Substring($separator + 1)
        if ($key -cnotmatch '^submodule\.([A-Za-z0-9_][A-Za-z0-9._/-]*)\.(path|url)$') {
            Stop-DsrInstall 'Unsafe or unsupported submodule name' 4
        }
        $name = $Matches[1]
        $field = $Matches[2]
        if ($field -ceq 'path') {
            if (-not (Test-DsrSourceRelativePath $value) -or $paths.ContainsKey($name) -or $names.ContainsKey($value)) {
                Stop-DsrInstall 'Repeated, case-colliding or unsafe submodule path' 4
            }
            $paths.Add($name, $value)
            $names.Add($value, $name)
        } else {
            if ($urls.ContainsKey($name)) { Stop-DsrInstall 'Repeated submodule URL' 4 }
            $urls.Add($name, (Resolve-DsrSourceSubmoduleRepository $Node.repository $value))
        }
    }
    if ($paths.Count -ne $links.Count -or $urls.Count -ne $links.Count) {
        Stop-DsrInstall 'Submodule declarations must match every pinned gitlink exactly' 4
    }
    $children = [Collections.Generic.List[object]]::new()
    foreach ($link in $links) {
        if (-not $names.ContainsKey($link.path)) { Stop-DsrInstall 'Missing pinned submodule declaration' 4 }
        $name = $names[$link.path]
        if ($paths[$name] -cne $link.path -or -not $urls.ContainsKey($name)) {
            Stop-DsrInstall 'Ambiguous pinned submodule declaration' 4
        }
        $path = Get-DsrPlainPath ([IO.Path]::Combine($Node.root, $link.path)) -Directory
        if (@([IO.Directory]::EnumerateFileSystemEntries($path)).Count -ne 0) {
            Stop-DsrInstall 'Pinned submodule destination is not an empty plain directory' 7
        }
        $fullPath = if ($Node.path) { $Node.path + '/' + $link.path } else { $link.path }
        if (-not (Test-DsrSourceRelativePath $fullPath)) { Stop-DsrInstall 'Nested submodule path exceeds the source bounds' 4 }
        $children.Add(@{ root = $path; path = $fullPath; repository = $urls[$name]; source_commit = $link.source_commit })
    }
    return ,$children.ToArray()
}

function Add-DsrSourceRepository {
    param($Graph, [string]$Repository, [string]$Reference, [string]$Root, [string]$Path = '', [int]$Depth = 0)
    if ($Depth -gt 16 -or $Graph.nodes.Count -ge 256) { Stop-DsrInstall 'Source submodules exceed 16 levels or 256 repositories' 4 }
    $node = @{ repository = $Repository; path = $Path; root = (Get-DsrPlainPath $Root -Directory);
        environment = (Get-DsrSourceGitEnvironment $Repository -Authenticate);
        logs = (New-DsrPrivateDirectory ([IO.Path]::Combine($Graph.logs, ('source-' + $Graph.nodes.Count)))) }
    $null = Invoke-DsrSourceAcquisitionGit $node $Graph @('init', '--quiet', '--template=', '.') 'git-init'
    # Pin all repository plumbing, including after compiler code has run.
    # A later core.worktree, alternate index or ambient Git selector cannot
    # redirect our source identity checks to a different checkout.
    $gitDirectory = Get-DsrPlainPath ([IO.Path]::Combine($node.root, '.git')) -Directory
    $node.environment.GIT_DIR = $gitDirectory
    $node.environment.GIT_COMMON_DIR = $gitDirectory
    $node.environment.GIT_WORK_TREE = $node.root
    $node.environment.GIT_INDEX_FILE = [IO.Path]::Combine($gitDirectory, 'index')
    $node.environment.GIT_OBJECT_DIRECTORY = [IO.Path]::Combine($gitDirectory, 'objects')
    if ($Reference.StartsWith('refs/', [StringComparison]::Ordinal)) {
        $null = Invoke-DsrSourceAcquisitionGit $node $Graph @('check-ref-format', $Reference) 'git-ref'
    }
    $null = Invoke-DsrSourceAcquisitionGit $node $Graph @('remote', 'add', 'origin', (Get-DsrSourceRepositoryUrl $Repository)) 'git-origin'
    $null = Invoke-DsrSourceAcquisitionGit $node $Graph `
        @('fetch', '--quiet', '--depth=1', '--no-tags', '--recurse-submodules=no', 'origin', $Reference) 'git-fetch'
    $commit = (Invoke-DsrSourceAcquisitionGit $node $Graph @('rev-parse', '--verify', 'FETCH_HEAD^{commit}') 'git-pin' -Capture).Trim()
    if ($commit -cnotmatch '^([0-9a-f]{40}|[0-9a-f]{64})$' -or
        ($Reference -match '^([0-9a-fA-F]{40}|[0-9a-fA-F]{64})$' -and $commit -cne $Reference.ToLowerInvariant())) {
        Stop-DsrInstall 'Fetched source does not match the selected commit' 7
    }
    $node.source_commit = $commit
    $listing = Invoke-DsrSourceAcquisitionGit $node $Graph @('ls-tree', '-rz', '--full-tree', $commit) 'git-tree' -Capture
    $inventory = Get-DsrSourceInventory $listing
    $Graph.entry_count += $inventory.entry_count
    if ($Graph.entry_count -gt 100000) { Stop-DsrInstall 'Source graph exceeds 100000 tracked entries' 4 }
    $null = Invoke-DsrSourceAcquisitionGit $node $Graph `
        @('-c', 'advice.detachedHead=false', 'checkout', '--quiet', '--detach', $commit) 'git-checkout'
    $Graph.nodes.Add($node)
    foreach ($file in $inventory.files) {
        $fullPath = if ($Path) { $Path + '/' + $file } else { $file }
        if (-not (Test-DsrSourceRelativePath $fullPath)) { Stop-DsrInstall 'Nested source member exceeds the source bounds' 4 }
        $Graph.files.Add($fullPath)
    }
    Convert-DsrSourceLinks $node $Graph $inventory
    $children = Get-DsrSourceSubmoduleDeclarations $node $Graph $inventory
    if ($children.Count -gt 0 -and ($Depth -ge 16 -or $Graph.nodes.Count + $children.Count -gt 256)) {
        Stop-DsrInstall 'Source submodules exceed 16 levels or 256 repositories' 4
    }
    foreach ($child in $children) {
        Write-DsrInstallVerbose ('Fetching pinned submodule ' + $child.path + ' at ' + $child.source_commit)
        $null = Add-DsrSourceRepository $Graph $child.repository $child.source_commit $child.root $child.path ($Depth + 1)
    }
    return $node
}

function Assert-DsrSourceGraph {
    param($Graph, [string]$Phase)
    # Initial validation is still part of acquisition. Final validation gets
    # one fresh graph-wide budget after the independently bounded compilers.
    $verification = if ($Phase -ceq 'initial') { $Graph } else {
        @{ git = $Graph.git; timeout = $Graph.timeout; clock = [Diagnostics.Stopwatch]::StartNew() }
    }
    foreach ($node in $Graph.nodes) {
        $null = Get-DsrPlainPath $node.environment.GIT_DIR -Directory
        $null = Get-DsrPlainPath $node.environment.GIT_OBJECT_DIRECTORY -Directory
        $null = Get-DsrPlainPath $node.environment.GIT_INDEX_FILE -File
        try {
            $commit = (Invoke-DsrSourceAcquisitionGit $node $verification @('rev-parse', '--verify', 'HEAD^{commit}') `
                ('git-' + $Phase + '-pin') -Capture).Trim()
            if ($commit -cne $node.source_commit) { Stop-DsrInstall 'Source compilation changed a pinned repository identity' 7 }
            $null = Invoke-DsrSourceAcquisitionGit $node $verification `
                @('diff-index', '--cached', '--quiet', '--no-ext-diff', '--no-textconv', '--ignore-submodules=none', $node.source_commit, '--') `
                ('git-' + $Phase + '-index')
        } catch {
            if ($_.Exception.Data.Contains('DsrExitCode') -and $_.Exception.Data['DsrExitCode'] -eq 5) { throw }
            Stop-DsrInstall 'Source compilation changed a pinned repository identity or staged tree' 7
        }
    }
}

function Get-DsrSourceTreeEvidence {
    param([string]$Root, [string[]]$Files, [object[]]$Materializations = @())
    $rows = [Text.StringBuilder]::new()
    foreach ($name in $Files) {
        $path = Get-DsrPlainPath ([IO.Path]::Combine($Root, $name)) -File
        $evidence = Get-DsrFileEvidence $path
        $null = $rows.Append($name).Append([char]0).Append($evidence.sha256).Append([char]0)
        $null = $rows.Append($evidence.size_bytes.ToString([Globalization.CultureInfo]::InvariantCulture)).Append("`n")
    }
    foreach ($link in $Materializations) {
        $null = $rows.Append('materialized-symlink').Append([char]0).Append($link.path).Append([char]0)
        $null = $rows.Append($link.git_blob).Append([char]0).Append($link.link_target).Append([char]0)
        $null = $rows.Append($link.referent_path).Append([char]0).Append($link.referent_git_blob).Append([char]0)
        $null = $rows.Append($link.sha256).Append([char]0).Append($link.size_bytes.ToString([Globalization.CultureInfo]::InvariantCulture)).Append("`n")
    }
    return Get-DsrBytesHash ([Text.Encoding]::UTF8.GetBytes($rows.ToString()))
}

# Go workspace paths are relative to the file declaring them. Resolve them
# within the fetched tree, including ordinary ../ siblings, without admitting
# an ambient workspace, an absolute checkout path or a linked module root.
function Resolve-DsrGoSourceModule {
    param([string]$Source, [string]$Base, $Relative, [string[]]$Files)
    if ($Relative -isnot [string] -or -not $Relative -or $Relative.Length -gt 1024) {
        Stop-DsrInstall 'Invalid Go workspace module path' 4
    }
    $relativePath = $Relative.Replace('\', '/')
    $root = Get-DsrPlainPath $Base -Directory
    $basePath = [IO.Path]::GetRelativePath($Source, $root).Replace('\', '/')
    if (-not (Test-DsrSourceRelativePath $basePath -Root)) {
        Stop-DsrInstall 'Go module base escaped the pinned source checkout' 4
    }
    $comparison = if ([OperatingSystem]::IsWindows()) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    # Inspect each traversed directory before resolving '..'. Checking only
    # GetFullPath's final answer would hide a linked or external ancestor that
    # happens to return to the checkout later in the declared path.
    foreach ($part in $relativePath.Split('/')) {
        if ($part -ceq '.') { continue }
        if ($part -ceq '..') {
            if ($root.Equals($Source, $comparison)) { Stop-DsrInstall 'Go module escaped the pinned source checkout' 4 }
            $root = [IO.Path]::GetDirectoryName($root)
            continue
        }
        if (-not (Test-DsrSourceRelativePath $part)) { Stop-DsrInstall 'Unsafe Go workspace module path' 4 }
        $root = Get-DsrPlainPath ([IO.Path]::Combine($root, $part)) -Directory
    }
    $path = [IO.Path]::GetRelativePath($Source, $root).Replace('\', '/')
    if (-not (Test-DsrSourceRelativePath $path -Root)) {
        Stop-DsrInstall 'Go workspace module escaped the pinned source checkout' 4
    }
    $root = Get-DsrPlainPath $root -Directory
    $manifest = [IO.Path]::Combine($root, 'go.mod')
    $manifestPath = [IO.Path]::GetRelativePath($Source, $manifest).Replace('\', '/')
    if ($manifestPath -cnotin $Files) {
        Stop-DsrInstall 'Go workspace modules require an exact committed go.mod' 4
    }
    $manifest = Get-DsrPlainPath $manifest -File
    $checksums = Get-DsrPlainPath ([IO.Path]::Combine($root, 'go.sum'))
    if ([IO.File]::Exists($checksums) -or [IO.Directory]::Exists($checksums)) {
        $checksumPath = [IO.Path]::GetRelativePath($Source, $checksums).Replace('\', '/')
        if ($checksumPath -cnotin $Files) { Stop-DsrInstall 'Go module checksums must be an exact committed file' 4 }
        $null = Get-DsrPlainPath $checksums -File
    }
    return @{ root = $root; path = $path; manifest = $manifest }
}

function Read-DsrGoSourceModule {
    param($Location, $GoBase, [string]$Logs, [int]$Index)
    $text = Invoke-DsrSourceCommand @GoBase -Arguments @('mod', 'edit', '-json', $Location.manifest) `
        -Log ([IO.Path]::Combine($Logs, ('go-module-' + $Index))) -Capture
    $document = ConvertFrom-DsrJson $text
    if ($document -isnot [Collections.IDictionary] -or -not $document.Contains('Module') -or
        $document.Module -isnot [Collections.IDictionary] -or -not $document.Module.Contains('Path') -or
        $document.Module.Path -isnot [string] -or -not $document.Module.Path -or
        $document.Module.Path -match '[\x00-\x20\x7f]') {
        Stop-DsrInstall 'Go returned an invalid committed module identity' 4
    }
    $replacements = @()
    if ($document.Contains('Replace') -and $null -ne $document.Replace) {
        if ($document.Replace -isnot [array]) { Stop-DsrInstall 'Invalid Go module replacement inventory' 4 }
        $replacements = @($document.Replace)
    }
    return @{ root = $Location.root; path = $Location.path; module_path = $document.Module.Path;
        go_mod_sha256 = (Get-DsrFileEvidence $Location.manifest).sha256; replacements = $replacements }
}

function Get-DsrGoSourceReplacement {
    param($Replacement)
    if ($Replacement -isnot [Collections.IDictionary] -or
        -not $Replacement.Contains('Old') -or -not $Replacement.Contains('New')) {
        Stop-DsrInstall 'Invalid Go replacement declaration' 4
    }
    foreach ($selection in @($Replacement.Old, $Replacement.New)) {
        if ($selection -isnot [Collections.IDictionary] -or -not $selection.Contains('Path') -or
            $selection.Path -isnot [string] -or -not $selection.Path -or
            ($selection.Contains('Version') -and $selection.Version -isnot [string])) {
            Stop-DsrInstall 'Invalid Go replacement module identity' 4
        }
    }
    $oldVersion = if ($Replacement.Old.Contains('Version')) { $Replacement.Old.Version } else { '' }
    $newVersion = if ($Replacement.New.Contains('Version')) { $Replacement.New.Version } else { '' }
    return @{ module_path = $Replacement.Old.Path; version = $oldVersion;
        replacement = $Replacement.New.Path; replacement_version = $newVersion }
}

function Get-DsrGoWorkspaceVendor {
    param([string]$Source, [string]$WorkspaceRoot, [string[]]$Files)
    $vendor = Get-DsrPlainPath ([IO.Path]::Combine($WorkspaceRoot, 'vendor'))
    if (-not [IO.Directory]::Exists($vendor)) { return $null }
    $manifest = Get-DsrPlainPath ([IO.Path]::Combine($vendor, 'modules.txt'))
    if (-not [IO.File]::Exists($manifest)) { return $null }
    # Match Go's bounded first-line workspace marker. Legacy module vendor
    # directories do not select vendor mode for a workspace.
    $stream = Open-DsrReadFile $manifest
    $bytes = [byte[]]::new(512)
    $length = 0
    try {
        while ($length -lt $bytes.Length) {
            $read = $stream.Read($bytes, $length, $bytes.Length - $length)
            if ($read -eq 0) { break }
            $length += $read
        }
    } finally { $stream.Dispose() }
    $firstLine = [Text.Encoding]::UTF8.GetString($bytes, 0, $length).Split("`n")[0]
    if (-not $firstLine.StartsWith('## ', [StringComparison]::Ordinal) -or
        -not @($firstLine.Substring(3).Split(';') | Where-Object { $_.Trim() -ceq 'workspace' }).Count) { return $null }
    $path = [IO.Path]::GetRelativePath($Source, $manifest).Replace('\', '/')
    if ($path -cnotin $Files) { Stop-DsrInstall 'Go workspace vendor mode requires committed vendor/modules.txt' 4 }
    return @{ path = $path; sha256 = (Get-DsrFileEvidence $manifest).sha256 }
}

function Get-DsrGoModuleContext {
    param([string]$Source, [string]$BuildRoot, [string[]]$Files, $GoBase, [string]$Logs)
    # Go resolves the nearest module above its working package. Stop at the
    # pinned checkout and admit its manifest before resolving dependencies.
    $moduleRoot = $BuildRoot
    while ($true) {
        $manifest = Get-DsrPlainPath ([IO.Path]::Combine($moduleRoot, 'go.mod'))
        if ([IO.File]::Exists($manifest) -or [IO.Directory]::Exists($manifest)) { break }
        if ($moduleRoot -ceq $Source) { Stop-DsrInstall 'No go.work or go.mod within the fetched checkout' 4 }
        $moduleRoot = [IO.Path]::GetDirectoryName($moduleRoot)
    }
    $location = Resolve-DsrGoSourceModule $Source $moduleRoot '.' $Files
    $module = Read-DsrGoSourceModule $location $GoBase $Logs 0
    $vendor = Get-DsrPlainPath ([IO.Path]::Combine($moduleRoot, 'vendor'))
    $vendorMode = [IO.Directory]::Exists($vendor)
    $vendorHash = ''
    if ($vendorMode) {
        $manifest = Get-DsrPlainPath ([IO.Path]::Combine($vendor, 'modules.txt'))
        if ([IO.File]::Exists($manifest) -or [IO.Directory]::Exists($manifest)) {
            $path = [IO.Path]::GetRelativePath($Source, $manifest).Replace('\', '/')
            if ($path -cnotin $Files) { Stop-DsrInstall 'Go module vendor metadata must be an exact committed file' 4 }
            $null = Get-DsrPlainPath $manifest -File
            $vendorHash = (Get-DsrFileEvidence $manifest).sha256
        }
        # Preserve legacy module vendor directories without modules.txt when
        # Go admits them. Explicit vendor mode never reads replacement originals.
    }
    $replacements = [Collections.Generic.List[object]]::new()
    $replacementModules = @{}
    $replacementModules[$module.path] = $module
    $moduleIndex = 1
    if (-not $vendorMode) {
        foreach ($replacement in $module.replacements) {
            $rule = Get-DsrGoSourceReplacement $replacement
            if ($rule.replacement_version) { continue }
            # Admission does not resolve an external dependency graph merely
            # to prove a declaration unused. Every main-module local rule must
            # stay within the selected commit, as it does for a Go workspace.
            $location = Resolve-DsrGoSourceModule $Source $moduleRoot $rule.replacement $Files
            if ($replacementModules.ContainsKey($location.path)) { $selected = $replacementModules[$location.path] }
            else {
                $selected = Read-DsrGoSourceModule $location $GoBase $Logs $moduleIndex
                $moduleIndex++
                $replacementModules[$location.path] = $selected
            }
            # Go ignores replace directives declared by dependency modules.
            $replacements.Add(@{ module_path = $rule.module_path; version = $rule.version;
                path = $selected.path; replacement_module_path = $selected.module_path; go_mod_sha256 = $selected.go_mod_sha256 })
        }
    }
    $receipt = @{ path = $module.path; module_path = $module.module_path; go_mod_sha256 = $module.go_mod_sha256;
        local_replacements = @($replacements.ToArray()); vendor = $vendorMode }
    if ($vendorHash) { $receipt.vendor_modules_sha256 = $vendorHash }
    return @{ workspace = 'off'; module_mode = $(if ($vendorMode) { 'vendor' } else { 'readonly' });
        receipt = $null; module_receipt = $receipt }
}

function Get-DsrGoSourceContext {
    param([string]$Source, [string]$BuildRoot, [string[]]$Files, $GoBase, [string]$Logs)
    $cursor = $BuildRoot
    $workspace = ''
    $workspacePath = ''
    while ($true) {
        $candidate = Get-DsrPlainPath ([IO.Path]::Combine($cursor, 'go.work'))
        if ([IO.File]::Exists($candidate) -or [IO.Directory]::Exists($candidate)) {
            $workspacePath = [IO.Path]::GetRelativePath($Source, $candidate).Replace('\', '/')
            if ($workspacePath -cnotin $Files) { Stop-DsrInstall 'Go workspace must be an exact committed file' 4 }
            $workspace = Get-DsrPlainPath $candidate -File
            break
        }
        if ($cursor -ceq $Source) { break }
        $cursor = [IO.Path]::GetDirectoryName($cursor)
        $relative = [IO.Path]::GetRelativePath($Source, $cursor).Replace('\', '/')
        if (-not (Test-DsrSourceRelativePath $relative -Root)) {
            Stop-DsrInstall 'Go workspace discovery escaped the pinned source checkout' 4
        }
    }
    if (-not $workspace) {
        return Get-DsrGoModuleContext $Source $BuildRoot $Files $GoBase $Logs
    }

    # These parse-only commands keep GOWORK=off, GOENV=off and a local
    # toolchain. Go's own parser handles quoting and replacement syntax.
    $text = Invoke-DsrSourceCommand @GoBase -Arguments @('work', 'edit', '-json', $workspace) `
        -Log ([IO.Path]::Combine($Logs, 'go-workspace')) -Capture
    $document = ConvertFrom-DsrJson $text
    if ($document -isnot [Collections.IDictionary] -or -not $document.Contains('Use') -or
        $document.Use -isnot [array] -or $document.Use.Count -eq 0) {
        Stop-DsrInstall 'Go workspace must select committed main modules' 4
    }
    $workRules = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    $selectedRules = [Collections.Generic.List[object]]::new()
    if ($document.Contains('Replace') -and $null -ne $document.Replace) {
        if ($document.Replace -isnot [array]) { Stop-DsrInstall 'Invalid Go workspace replacements' 4 }
        foreach ($replacement in $document.Replace) {
            $rule = Get-DsrGoSourceReplacement $replacement
            $key = $rule.module_path + [char]0 + $rule.version
            if ($workRules.ContainsKey($key)) { Stop-DsrInstall 'Duplicate Go workspace replacement' 4 }
            $workRules.Add($key, $rule)
            $selectedRules.Add(@{ rule = $rule; root = $cursor })
        }
    }
    $modules = [Collections.Generic.SortedDictionary[string, object]]::new([StringComparer]::Ordinal)
    $moduleNames = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $moduleIndex = 0
    foreach ($use in $document.Use) {
        if ($use -isnot [Collections.IDictionary] -or -not $use.Contains('DiskPath')) {
            Stop-DsrInstall 'Invalid Go workspace use declaration' 4
        }
        $location = Resolve-DsrGoSourceModule $Source $cursor $use.DiskPath $Files
        if ($modules.ContainsKey($location.path)) { Stop-DsrInstall 'Duplicate Go workspace module directory' 4 }
        $module = Read-DsrGoSourceModule $location $GoBase $Logs $moduleIndex
        $moduleIndex++
        if (-not $moduleNames.Add($module.module_path)) { Stop-DsrInstall 'Duplicate Go workspace module identity' 4 }
        $modules.Add($module.path, $module)
        foreach ($replacement in $module.replacements) {
            $rule = Get-DsrGoSourceReplacement $replacement
            # Workspace rules own their matching selections. A wildcard
            # workspace rule overrides every version-specific module rule.
            if ($workRules.ContainsKey($rule.module_path + [char]0 + $rule.version) -or
                $workRules.ContainsKey($rule.module_path + [char]0)) { continue }
            $selectedRules.Add(@{ rule = $rule; root = $module.root })
        }
    }
    $vendorManifest = Get-DsrGoWorkspaceVendor $Source $cursor $Files
    $vendorMode = $null -ne $vendorManifest
    $replacementModules = @{}
    $localReplacements = [Collections.Generic.List[object]]::new()
    foreach ($selection in $selectedRules) {
        $rule = $selection.rule
        # Explicit vendor mode consumes the committed vendor tree rather
        # than local replacement originals, which need not be available.
        # Every fetched file already passed the plain tracked-tree admission.
        if ($vendorMode -or $rule.replacement_version) { continue }
        $location = Resolve-DsrGoSourceModule $Source $selection.root $rule.replacement $Files
        if ($modules.ContainsKey($location.path)) { $module = $modules[$location.path] }
        elseif ($replacementModules.ContainsKey($location.path)) { $module = $replacementModules[$location.path] }
        else {
            $module = Read-DsrGoSourceModule $location $GoBase $Logs $moduleIndex
            $moduleIndex++
            $replacementModules[$location.path] = $module
        }
        # A replacement dependency's own replace directives do not apply in
        # Go. Retain its manifest identity without adopting those directives.
        $localReplacements.Add(@{ module_path = $rule.module_path; version = $rule.version;
            path = $module.path; replacement_module_path = $module.module_path; go_mod_sha256 = $module.go_mod_sha256 })
    }
    $moduleReceipts = @($modules.Values | ForEach-Object {
        @{ path = $_.path; module_path = $_.module_path; go_mod_sha256 = $_.go_mod_sha256 }
    })
    $receipt = @{ path = $workspacePath; sha256 = (Get-DsrFileEvidence $workspace).sha256;
        modules = $moduleReceipts; local_replacements = @($localReplacements.ToArray()); vendor = $vendorMode }
    if ($vendorMode) { $receipt.vendor_modules_sha256 = $vendorManifest.sha256 }
    return @{ workspace = $workspace; module_mode = $(if ($vendorMode) { 'vendor' } else { 'readonly' }); receipt = $receipt }
}

function Get-DsrRustBootstrapRequirement {
    param([string]$Source, [string]$BuildRoot, [string[]]$Files)
    $sourcePath = Get-DsrPlainPath $Source -Directory
    $cursor = Get-DsrPlainPath $BuildRoot -Directory
    $relative = [IO.Path]::GetRelativePath($sourcePath, $cursor).Replace('\', '/')
    if (-not (Test-DsrSourceRelativePath $relative -Root)) { Stop-DsrInstall 'Rust toolchain selection escaped the pinned source checkout' 4 }
    $selected = ''
    while ($true) {
        # Rustup gives the legacy filename precedence, even when its contents
        # use TOML. Both directory entries must remain ordinary source files.
        foreach ($name in @('rust-toolchain', 'rust-toolchain.toml')) {
            $candidate = Get-DsrPlainPath ([IO.Path]::Combine($cursor, $name))
            if ([IO.File]::Exists($candidate)) {
                if (-not $selected) { $selected = Get-DsrPlainPath $candidate -File }
            } elseif ([IO.Directory]::Exists($candidate)) { Stop-DsrInstall 'Rust toolchain requirements must be regular files' 4 }
        }
        if ($selected -or $cursor -ceq $sourcePath) { break }
        $cursor = [IO.Path]::GetDirectoryName($cursor)
    }
    $requirement = @{ path = $null; sha256 = $null; channel = 'stable'; kind = 'none';
        profile = 'minimal'; components = @(); targets = @() }
    if (-not $selected) { return $requirement }
    $relative = [IO.Path]::GetRelativePath($sourcePath, $selected).Replace('\', '/')
    if ($relative -cnotin $Files) { Stop-DsrInstall 'Rust toolchain requirements must be committed source files' 4 }
    $text = Read-DsrTextFile $selected 65536
    if ($text -match '[^\x09\x0a\x0d\x20-\x7e]') { Stop-DsrInstall 'Unsupported Rust toolchain requirement encoding' 4 }
    $requirement.path = $relative
    $requirement.sha256 = (Get-DsrFileEvidence $selected).sha256
    if ([IO.Path]::GetFileName($selected) -ceq 'rust-toolchain' -and $text.Trim() -cmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$') {
        $requirement.channel = $text.Trim()
    } else {
        # A deliberately bounded TOML subset. Never ignore an unknown/path
        # selector or execute repository text. Literal strings, comments and
        # multiline component/target arrays cover ordinary Rustup files.
        $section = $false
        $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $pending = ''
        $literal = '["''][A-Za-z0-9][A-Za-z0-9._-]{0,127}["'']'
        foreach ($raw in $text.Split("`n")) {
            $line = ($raw -replace '#.*$', '').Trim()
            if (-not $line) { continue }
            if ($pending) { $line = $pending + ' ' + $line; $pending = '' }
            if ($line -ceq '[toolchain]') {
                if ($section) { Stop-DsrInstall 'Duplicate Rust toolchain table' 4 }
                $section = $true
                continue
            }
            if (-not $section -or $line -cnotmatch '^(channel|profile|components|targets)\s*=\s*(.*)$') {
                Stop-DsrInstall 'Unsupported or ambiguous Rust toolchain requirement' 4
            }
            $key = $Matches[1]
            $value = $Matches[2].Trim()
            if ($key -cin @('components', 'targets') -and $value.StartsWith('[', [StringComparison]::Ordinal) -and
                -not $value.EndsWith(']', [StringComparison]::Ordinal)) {
                $pending = $line
                continue
            }
            if (-not $seen.Add($key)) { Stop-DsrInstall 'Duplicate Rust toolchain property' 4 }
            if ($key -cin @('channel', 'profile')) {
                if ($value -cnotmatch ('^(' + $literal + ')$') -or $value[0] -cne $value[$value.Length - 1]) {
                    Stop-DsrInstall 'Rust toolchain properties must be literal strings' 4
                }
                $requirement[$key] = $value.Substring(1, $value.Length - 2)
            } else {
                if ($value -cnotmatch ('^\[\s*(?:' + $literal + '(?:\s*,\s*' + $literal + ')*\s*,?\s*)?\]$')) {
                    Stop-DsrInstall 'Rust component and target requirements must be literal string arrays' 4
                }
                $items = [Collections.Generic.List[string]]::new()
                $unique = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
                foreach ($item in [regex]::Matches($value, $literal)) {
                    $quoted = $item.Value
                    $entry = $quoted.Substring(1, $quoted.Length - 2)
                    if ($quoted[0] -cne $quoted[$quoted.Length - 1] -or -not $unique.Add($entry) -or $items.Count -ge 64) {
                        Stop-DsrInstall 'Rust component and target requirements must be bounded and unique' 4
                    }
                    $items.Add($entry)
                }
                $requirement[$key] = @($items.ToArray())
            }
        }
        if ($pending -or -not $section -or -not $seen.Contains('channel') -or
            $requirement.profile -cnotin @('minimal', 'default', 'complete')) {
            Stop-DsrInstall 'Incomplete or unsupported Rust toolchain requirement' 4
        }
    }
    if ($requirement.channel -cmatch '^(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})$') {
        $requirement.kind = 'exact'
    } elseif ($requirement.channel -cmatch '^(stable|beta|nightly)(-[0-9]{4}-[0-9]{2}-[0-9]{2})?$' -or
        $requirement.channel -cmatch '^(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})(\.(0|[1-9][0-9]{0,8}))?(-beta(\.[0-9]{1,9})?)?$') {
        $requirement.kind = 'named'
    } else { Stop-DsrInstall 'Use a released Rust version or an official Rustup channel' 4 }
    return $requirement
}

function ConvertTo-DsrRustNumericVersion {
    param($Value)
    if ($Value -isnot [string] -or $Value -cnotmatch '^(0|[1-9][0-9]{0,8})(\.(0|[1-9][0-9]{0,8})){0,2}$') {
        Stop-DsrInstall 'Invalid selected Cargo package rust-version' 4
    }
    $parts = $Value.Split('.')
    while ($parts.Count -lt 3) { $parts += '0' }
    return [Version]::new([int]$parts[0], [int]$parts[1], [int]$parts[2])
}

function Get-DsrRustupCompilerPaths {
    param([string]$Rustup, [string]$Toolchain, [string]$Directory, [string]$Logs,
        [string]$Label, [int]$Timeout, $Environment, [string]$PrivateRoot = '')
    $compiler = (Invoke-DsrSourceCommand $Rustup @('which', '--toolchain', $Toolchain, 'rustc') $Directory `
        ([IO.Path]::Combine($Logs, ($Label + '-rustc-path'))) $Timeout $Environment -FailureCode 3 -Capture).Trim()
    $cargo = (Invoke-DsrSourceCommand $Rustup @('which', '--toolchain', $Toolchain, 'cargo') $Directory `
        ([IO.Path]::Combine($Logs, ($Label + '-cargo-path'))) $Timeout $Environment -FailureCode 3 -Capture).Trim()
    foreach ($path in @($compiler, $cargo)) {
        if (-not [IO.Path]::IsPathFullyQualified($path) -or $path -match '[\x00-\x1f\x7f]') {
            Stop-DsrInstall 'Rustup did not select absolute compiler paths' 7
        }
    }
    $compiler = Get-DsrPlainPath $compiler -File
    $cargo = Get-DsrPlainPath $cargo -File
    $directoryPath = [IO.Path]::GetDirectoryName($compiler)
    if ($directoryPath -cne [IO.Path]::GetDirectoryName($cargo)) { Stop-DsrInstall 'Rustup selected different Cargo and rustc toolchains' 7 }
    if ($PrivateRoot) {
        $relative = [IO.Path]::GetRelativePath([IO.Path]::Combine($PrivateRoot, 'toolchains'), $directoryPath).Replace('\', '/')
        if (-not (Test-DsrSourceRelativePath $relative) -or -not $relative.EndsWith('/bin', [StringComparison]::Ordinal)) {
            Stop-DsrInstall 'Rustup selected a compiler outside the private toolchain' 7
        }
    }
    return @{ cargo = $cargo; rustc = $compiler; directory = $directoryPath }
}

function Select-DsrRustSourceCompiler {
    param([string]$Cargo, [string]$Rustc, $Requirement, [string]$Platform, [string]$Target,
        [string]$Work, [string]$Logs, [int]$Timeout, [switch]$InstallToolchain, [switch]$ForceBootstrap)
    $hostTriple = switch ($Platform) {
        'windows/amd64' { 'x86_64-pc-windows-msvc' }
        'windows/arm64' { 'aarch64-pc-windows-msvc' }
        'windows/386' { 'i686-pc-windows-msvc' }
        default { Stop-DsrInstall 'Unsupported private Rust compiler platform' 4 }
    }
    $selectedToolchain = $Requirement.channel + '-' + $hostTriple
    # An unpinned source keeps the caller's installed channel selection.
    # Committed requirements override it below; private acquisition applies
    # its own isolated Rustup policy before any manager command.
    $environment = @{ RUSTUP_AUTO_INSTALL = '0'; RUSTUP_TOOLCHAIN = [Environment]::GetEnvironmentVariable('RUSTUP_TOOLCHAIN'); RUSTUP_FORCE_ARG0 = $null;
        RUSTC_WRAPPER = ''; RUSTC_WORKSPACE_WRAPPER = ''; RUSTC = $null }
    if ($Requirement.kind -cne 'none') { $environment.RUSTUP_TOOLCHAIN = $selectedToolchain }
    $compiler = ''
    $cargoVersion = ''
    if (-not $ForceBootstrap -and $Cargo -and $Rustc -and
        $Requirement.components.Count -eq 0 -and $Requirement.targets.Count -eq 0) {
        try {
            if ($Requirement.kind -ceq 'named') {
                $manager = Get-Command rustup -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($null -eq $manager) { Stop-DsrInstall 'Named Rust channels require installed Rustup selection' 3 }
                $paths = Get-DsrRustupCompilerPaths $manager.Source $selectedToolchain $Work $Logs 'rust-installed' $Timeout $environment
                $Cargo = $paths.cargo
                $Rustc = $paths.rustc
            }
            $compiler = (Invoke-DsrSourceCommand $Rustc @('-vV') $Work ([IO.Path]::Combine($Logs, 'rust-selection-compiler')) `
                $Timeout $environment -FailureCode 3 -Capture).Trim()
            $cargoVersion = (Invoke-DsrSourceCommand $Cargo @('--version') $Work ([IO.Path]::Combine($Logs, 'rust-selection-cargo')) `
                $Timeout $environment -FailureCode 3 -Capture).Trim()
        } catch {
            if (-not $_.Exception.Data.Contains('DsrExitCode') -or $_.Exception.Data['DsrExitCode'] -ne 3) { throw }
            $compiler = ''
        }
        if ($compiler -cmatch '^rustc [0-9]+\.[0-9]+\.[0-9]+' -and $compiler.Length -le 4096 -and
            $cargoVersion -cmatch '^cargo [0-9]' -and $cargoVersion.Length -le 4096 -and
            ($Requirement.kind -cne 'exact' -or $compiler -cmatch ('^rustc ' + [regex]::Escape($Requirement.channel) + '( |\r?$)'))) {
            try {
                # A usable host compiler does not imply that the configured
                # Windows target's standard library is installed. Probe it
                # without mutating an existing Rustup home or target set.
                $libraryProbe = @{ Executable = $Rustc; Arguments = @('--print', 'target-libdir', '--target', $Target);
                    Directory = $Work; Log = [IO.Path]::Combine($Logs, 'rust-selection-target');
                    Timeout = $Timeout; Environment = $environment; FailureCode = 3; Capture = $true }
                $library = (Invoke-DsrSourceCommand @libraryProbe).Trim()
                if (-not [IO.Path]::IsPathFullyQualified($library) -or $library -match '[\x00-\x1f\x7f]') {
                    Stop-DsrInstall 'Installed Rust returned an unsafe target library path' 7
                }
                if (-not [IO.Directory]::Exists($library)) { Stop-DsrInstall 'Installed Rust lacks the configured target library' 3 }
                $library = Get-DsrPlainPath $library -Directory
                $hasStandardLibrary = $false
                foreach ($member in [IO.Directory]::EnumerateFiles($library, 'libstd-*.rlib')) {
                    $null = Get-DsrPlainPath $member -File
                    $hasStandardLibrary = $true
                    break
                }
                if (-not $hasStandardLibrary) { Stop-DsrInstall 'Installed Rust lacks the configured target standard library' 3 }
                return @{ cargo = $Cargo; rustc = $Rustc; environment = $environment; receipt = $null;
                    compiler = $compiler; cargo_version = $cargoVersion }
            } catch {
                if (-not $_.Exception.Data.Contains('DsrExitCode') -or $_.Exception.Data['DsrExitCode'] -ne 3) { throw }
            }
        }
    }
    if (-not $InstallToolchain) {
        Stop-DsrInstall 'Installed Rust cannot satisfy the committed toolchain and configured target requirements; use -InstallToolchain to permit a private compiler' 3
    }
    $private = New-DsrPrivateDirectory ([IO.Path]::Combine($Work, 'toolchain'))
    $url = 'https://static.rust-lang.org/rustup/dist/' + $hostTriple + '/rustup-init.exe'
    $checksumPath = [IO.Path]::Combine($private, 'rustup-init.exe.sha256')
    $distributionPath = [IO.Path]::Combine($private, 'rustup-init.exe')
    Write-DsrInstallLog ('Preparing a private Windows Rust compiler for ' + $Requirement.channel)
    Invoke-DsrToolchainDownload 'rust' ($url + '.sha256') $checksumPath 4096 $Timeout
    $checksum = (Read-DsrTextFile $checksumPath 4096).Trim()
    if ($checksum -cnotmatch '^[0-9a-fA-F]{64}(?:[ \t]+\*?rustup-init\.exe)?$') { Stop-DsrInstall 'Malformed official Rustup checksum' 7 }
    $expected = $checksum.Substring(0, 64).ToLowerInvariant()
    Invoke-DsrToolchainDownload 'rust' $url $distributionPath 104857600 $Timeout
    $distribution = Get-DsrFileEvidence $distributionPath
    if ($distribution.sha256 -cne $expected) { Stop-DsrInstall 'Official Rustup distribution checksum mismatch' 7 }
    Assert-DsrPeMachine $distributionPath $Platform
    # rustup-init's Windows installer writes an uninstall registry entry even
    # with --no-modify-path, and may install Visual Studio. The same verified
    # binary dispatches by filename: ordinary rustup.exe commands avoid BOTH
    # installer behaviors. No installer mode or proxy installation is used.
    $managerPath = [IO.Path]::Combine($private, 'rustup.exe')
    Copy-DsrNewFile $distributionPath $managerPath
    if (-not (Test-DsrSameEvidence $distribution (Get-DsrFileEvidence $managerPath))) { Stop-DsrInstall 'Rustup changed while staging its private manager' 7 }
    foreach ($name in [Environment]::GetEnvironmentVariables().Keys) {
        if ($name.StartsWith('RUSTUP_', [StringComparison]::OrdinalIgnoreCase)) { $environment[$name] = $null }
    }
    $environment.CARGO_HOME = New-DsrPrivateDirectory ([IO.Path]::Combine($private, 'cargo'))
    $environment.RUSTUP_HOME = New-DsrPrivateDirectory ([IO.Path]::Combine($private, 'rustup'))
    $environment.RUSTUP_AUTO_INSTALL = '0'
    $environment.RUSTUP_TOOLCHAIN = $selectedToolchain
    $environment.RUSTUP_DIST_SERVER = 'https://static.rust-lang.org'
    $environment.RUSTUP_UPDATE_ROOT = 'https://static.rust-lang.org/rustup'
    $environment.RUSTUP_FORCE_ARG0 = $null
    $managerBase = @{ Executable = $managerPath; Directory = $private; Timeout = $Timeout; Environment = $environment }
    $null = Invoke-DsrSourceCommand @managerBase -Arguments @('set', 'default-host', $hostTriple) -Log ([IO.Path]::Combine($Logs, 'rustup-host'))
    $null = Invoke-DsrSourceCommand @managerBase -Arguments @('set', 'auto-self-update', 'disable') -Log ([IO.Path]::Combine($Logs, 'rustup-self-update'))
    $installArguments = @('toolchain', 'install', $selectedToolchain, '--profile', $Requirement.profile, '--no-self-update')
    foreach ($component in $Requirement.components) { $installArguments += @('--component', $component) }
    foreach ($targetRequirement in @(@($Target) + @($Requirement.targets) | Select-Object -Unique)) {
        $installArguments += @('--target', $targetRequirement)
    }
    $null = Invoke-DsrSourceCommand @managerBase -Arguments $installArguments -Log ([IO.Path]::Combine($Logs, 'rustup-install'))
    $paths = Get-DsrRustupCompilerPaths $managerPath $selectedToolchain $private $Logs 'rust-private' $Timeout $environment $environment.RUSTUP_HOME
    Assert-DsrPeMachine $paths.cargo $Platform
    Assert-DsrPeMachine $paths.rustc $Platform
    $environment.PATH = $paths.directory + [IO.Path]::PathSeparator + [Environment]::GetEnvironmentVariable('PATH')
    $compiler = (Invoke-DsrSourceCommand $paths.rustc @('-vV') $private ([IO.Path]::Combine($Logs, 'rust-private-compiler')) `
        $Timeout $environment -Capture).Trim()
    $cargoVersion = (Invoke-DsrSourceCommand $paths.cargo @('--version') $private ([IO.Path]::Combine($Logs, 'rust-private-cargo')) `
        $Timeout $environment -Capture).Trim()
    if ($compiler -cnotmatch '^rustc [0-9]+\.[0-9]+\.[0-9]+' -or $compiler.Length -gt 4096 -or
        $cargoVersion -cnotmatch '^cargo [0-9]' -or $cargoVersion.Length -gt 4096 -or
        $compiler -cnotmatch ('(?m)^host: ' + [regex]::Escape($hostTriple) + '\r?$') -or
        ($Requirement.kind -ceq 'exact' -and $compiler -cnotmatch ('^rustc ' + [regex]::Escape($Requirement.channel) + '( |\r?$)'))) {
        Stop-DsrInstall 'Private Rust distribution returned an unexpected compiler identity' 7
    }
    $receipt = @{ schema_version = 1; method = 'isolated-bootstrap'; language = 'rust'; platform = $Platform;
        version = $Requirement.channel; observed_version = $compiler; cargo_version = $cargoVersion;
        requirements = $Requirement; host = $hostTriple; target = $Target; selected_toolchain = $selectedToolchain;
        url = $url; sha256 = $expected; size_bytes = $distribution.size_bytes;
        checksums_url = $url + '.sha256'; checksums_sha256 = (Get-DsrFileEvidence $checksumPath).sha256;
        executable_sha256 = (Get-DsrFileEvidence $paths.rustc).sha256; cargo_sha256 = (Get-DsrFileEvidence $paths.cargo).sha256 }
    return @{ cargo = $paths.cargo; rustc = $paths.rustc; environment = $environment; receipt = $receipt;
        compiler = $compiler; cargo_version = $cargoVersion }
}

function Build-DsrRustSourceOutputs {
    param($Policy, $Selection, [string]$Platform, [string]$Source, [string[]]$Files,
        [string]$BuildRoot, [string]$Output, [string]$Logs, [string]$Work, [int]$Timeout,
        [string]$Cargo, [string]$Rustc, [switch]$InstallToolchain, [switch]$ForceBootstrap)
    # Revalidate the embedded selection at the compiler boundary as well as
    # public admission. Each feature remains one argv value; repository data
    # never becomes a shell fragment or another Cargo option.
    Assert-DsrSourcePolicy $Policy.source
    [string[]]$features = @()
    if ($Policy.source.Contains('features')) { $features = @($Policy.source.features) }
    $noDefaultFeatures = $Policy.source.Contains('no_default_features') -and $Policy.source.no_default_features
    $featureArguments = @()
    if ($noDefaultFeatures) { $featureArguments += '--no-default-features' }
    foreach ($feature in $features) { $featureArguments += @('--features', $feature) }
    $target = $Selection.target_triple
    $targetPattern = switch ($Platform) {
        'windows/amd64' { '^x86_64-pc-windows-(msvc|gnu|gnullvm)$' }
        'windows/arm64' { '^aarch64-pc-windows-(msvc|gnullvm)$' }
        'windows/386' { '^i686-pc-windows-(msvc|gnu|gnullvm)$' }
        default { Stop-DsrInstall 'Unsupported Windows Rust source platform' 4 }
    }
    if ($target -cnotmatch $targetPattern) { Stop-DsrInstall 'Configured Cargo target does not match the Windows installation platform' 4 }
    $manifest = Get-DsrPlainPath ([IO.Path]::Combine($BuildRoot, 'Cargo.toml')) -File
    # Requirements govern every source build. Provisioning consent only
    # authorizes a private replacement when installed tools do not satisfy
    # those requirements; it never turns compiler admission on or off.
    $requirement = Get-DsrRustBootstrapRequirement $Source $BuildRoot $Files
    $toolchain = Select-DsrRustSourceCompiler $Cargo $Rustc $requirement $Platform $target $Work $Logs $Timeout `
        -InstallToolchain:$InstallToolchain -ForceBootstrap:$ForceBootstrap
    $Cargo = $toolchain.cargo
    $Rustc = $toolchain.rustc
    $targetName = if ($ForceBootstrap) { 'cargo-target-bootstrap' } else { 'cargo-target' }
    $targetDirectory = New-DsrPrivateDirectory ([IO.Path]::Combine($Work, $targetName))
    $environment = Get-DsrSourceGitEnvironment $Policy.repo
    foreach ($name in $toolchain.environment.Keys) { $environment[$name] = $toolchain.environment[$name] }
    # Respect the installed toolchain and dependency caches, but never install
    # a missing rustup-selected compiler or reuse the caller's build outputs.
    $environment.RUSTUP_AUTO_INSTALL = '0'
    $environment.RUSTC = $Rustc
    $environment.RUSTC_WRAPPER = ''
    $environment.RUSTC_WORKSPACE_WRAPPER = ''
    # An empty flag variable still overrides Cargo's committed configuration.
    # Remove ambient overrides so the selected project's own cfg/link flags apply.
    $environment.RUSTFLAGS = $null
    $environment.CARGO_ENCODED_RUSTFLAGS = $null
    $environment.CARGO_BUILD_RUSTFLAGS = $null
    $environment.CARGO_BUILD_TARGET = $target
    $environment.CARGO_TARGET_DIR = $targetDirectory
    $environment.CARGO_INCREMENTAL = '0'
    $cargoBase = @{ Executable = $Cargo; Directory = $BuildRoot; Timeout = $Timeout; Environment = $environment }
    $compiler = $toolchain.compiler
    $cargoVersion = $toolchain.cargo_version
    if ($compiler -cnotmatch '^rustc [0-9]' -or $compiler.Length -gt 4096 -or
        $cargoVersion -cnotmatch '^cargo [0-9]' -or $cargoVersion.Length -gt 4096) {
        Stop-DsrInstall 'Invalid installed Rust compiler identity' 6
    }
    # Nonresolving metadata describes declared providers. A bare feature for
    # build --package can belong only to that member, not the current root;
    # applying it here would reject a valid build before package selection.
    $metadataArguments = @('metadata', '--format-version=1', '--no-deps', '--locked', '--manifest-path', $manifest)
    $metadataLog = if ($ForceBootstrap) { 'cargo-metadata-bootstrap' } else { 'cargo-metadata' }
    $metadataFailure = if ($null -eq $toolchain.receipt) { 3 } else { 6 }
    try {
        $metadataText = Invoke-DsrSourceCommand @cargoBase -Arguments $metadataArguments -Log ([IO.Path]::Combine($Logs, $metadataLog)) -Capture -FailureCode $metadataFailure
    } catch {
        if ($InstallToolchain -and $null -eq $toolchain.receipt -and
            $_.Exception.Data.Contains('DsrExitCode') -and $_.Exception.Data['DsrExitCode'] -eq 3) {
            # Old Cargo may not understand the pinned edition/workspace. One
            # private compiler can retry metadata; cancellation never can.
            $PSBoundParameters.ForceBootstrap = $true
            return Build-DsrRustSourceOutputs @PSBoundParameters
        }
        throw
    }
    $metadata = ConvertFrom-DsrJson $metadataText
    if ($metadata -isnot [Collections.IDictionary] -or -not $metadata.Contains('version') -or $metadata.version -ne 1 -or
        -not $metadata.Contains('packages') -or $metadata.packages -isnot [array] -or
        -not $metadata.Contains('workspace_members') -or $metadata.workspace_members -isnot [array] -or
        -not $metadata.Contains('workspace_root') -or $metadata.workspace_root -isnot [string]) {
        Stop-DsrInstall 'Cargo returned an incomplete source workspace' 6
    }
    $workspace = Get-DsrPlainPath $metadata.workspace_root -Directory
    $workspaceRelative = [IO.Path]::GetRelativePath($Source, $workspace).Replace('\', '/')
    if (-not (Test-DsrSourceRelativePath $workspaceRelative -Root)) { Stop-DsrInstall 'Cargo workspace escaped the pinned source checkout' 6 }
    $lock = [IO.Path]::Combine($workspace, 'Cargo.lock')
    $lockRelative = [IO.Path]::GetRelativePath($Source, $lock).Replace('\', '/')
    $manifestRelative = [IO.Path]::GetRelativePath($Source, $manifest).Replace('\', '/')
    $workspaceManifest = Get-DsrPlainPath ([IO.Path]::Combine($workspace, 'Cargo.toml')) -File
    $workspaceManifestRelative = [IO.Path]::GetRelativePath($Source, $workspaceManifest).Replace('\', '/')
    if ($lockRelative -cnotin $Files -or $manifestRelative -cnotin $Files -or $workspaceManifestRelative -cnotin $Files) {
        Stop-DsrInstall 'Rust source installation requires a committed Cargo.toml and workspace Cargo.lock' 4
    }
    $null = Get-DsrPlainPath $lock -File
    $pathComparison = if ([OperatingSystem]::IsWindows()) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    $members = @($metadata.packages | Where-Object { $_.id -cin $metadata.workspace_members })
    $packages = $members
    $buildPackage = $Policy.source.package
    if ($buildPackage) {
        $packages = @($packages | Where-Object { $_.name -ceq $Policy.source.package })
        if ($packages.Count -ne 1) { Stop-DsrInstall 'Requested Cargo source package is not one workspace member' 6 }
    } elseif ($Selection.binaries.Count -eq 1) {
        # Match cargo build's current-package/default-members behavior. A
        # complete multi-package family deliberately selects the workspace.
        if ($manifest.Equals($workspaceManifest, $pathComparison) -and $metadata.Contains('workspace_default_members')) {
            # An explicit workspace default-members selection also applies
            # when the workspace root is itself a package.
            $packages = @($packages | Where-Object { $_.id -cin $metadata.workspace_default_members })
        } else {
            $current = @($packages | Where-Object { [IO.Path]::GetFullPath($_.manifest_path).Equals($manifest, $pathComparison) })
            if ($current.Count -eq 1) { $packages = $current }
            elseif ($metadata.Contains('workspace_default_members')) {
                $packages = @($packages | Where-Object { $_.id -cin $metadata.workspace_default_members })
            }
        }
        if ($manifest.Equals($workspaceManifest, $pathComparison)) {
            $name = $Selection.binaries[0]
            $requestedBin = $name.Substring(0, $name.Length - 4)
            $providesBin = {
                @($_.targets | Where-Object { $_.name -ceq $requestedBin -and 'bin' -cin $_.kind }).Count -gt 0
            }
            if (@($packages | Where-Object $providesBin).Count -eq 0) {
                $packages = @($members | Where-Object $providesBin)
                if ($packages.Count -ne 1) {
                    Stop-DsrInstall ('Cargo must identify exactly one workspace package providing ' + $name) 6
                }
                $buildPackage = $packages[0].name
            }
        }
    }
    $providers = @()
    foreach ($name in $Selection.binaries) {
        $bin = $name.Substring(0, $name.Length - 4)
        $providerMatches = @()
        foreach ($package in $packages) {
            foreach ($candidate in $package.targets) {
                if ($candidate.name -ceq $bin -and 'bin' -cin $candidate.kind) {
                    $packageManifest = Get-DsrPlainPath $package.manifest_path -File
                    $entry = Get-DsrPlainPath $candidate.src_path -File
                    $packageRelative = [IO.Path]::GetRelativePath($Source, $packageManifest).Replace('\', '/')
                    $entryRelative = [IO.Path]::GetRelativePath($Source, $entry).Replace('\', '/')
                    if ($packageRelative -cnotin $Files -or $entryRelative -cnotin $Files) {
                        Stop-DsrInstall 'Cargo executable provider is outside the committed source inventory' 6
                    }
                    $providerMatches += @{ name = $name; cargo_bin = $bin; package = $package.name;
                        package_id = $package.id; manifest = $packageRelative; entry = $entryRelative }
                }
            }
        }
        if ($providerMatches.Count -ne 1) { Stop-DsrInstall ('Cargo must identify exactly one source provider for ' + $name) 6 }
        $providers += $providerMatches[0]
    }
    $minimum = [Version]::new(0, 0, 0)
    $unknownRequirement = $false
    foreach ($provider in $providers) {
        $providerPackage = @($packages | Where-Object { $_.id -ceq $provider.package_id })[0]
        if ($providerPackage.Contains('rust_version')) {
            if ($null -ne $providerPackage.rust_version) {
                $requiredVersion = ConvertTo-DsrRustNumericVersion $providerPackage.rust_version
                if ($requiredVersion -gt $minimum) { $minimum = $requiredVersion }
            }
        } elseif ((Read-DsrTextFile ([IO.Path]::Combine($Source, $provider.manifest))) -cmatch 'rust-version') {
            # Cargo predating rust-version may omit the field entirely.
            $unknownRequirement = $true
        }
    }
    $versionMatches = [regex]::Match($compiler, '^rustc ([0-9]+\.[0-9]+\.[0-9]+)')
    $compatible = $versionMatches.Success -and -not $unknownRequirement
    if ($compatible) { $compatible = (ConvertTo-DsrRustNumericVersion $versionMatches.Groups[1].Value) -ge $minimum }
    if (-not $compatible) {
        if ($null -eq $toolchain.receipt) {
            if (-not $InstallToolchain) {
                Stop-DsrInstall 'Installed Rust cannot satisfy the selected packages rust-version; use -InstallToolchain to permit a private compiler' 3
            }
            Write-DsrInstallLog 'Installed Rust cannot satisfy the selected Cargo providers; preparing a private compiler'
            $PSBoundParameters.ForceBootstrap = $true
            return Build-DsrRustSourceOutputs @PSBoundParameters
        }
        Stop-DsrInstall 'The selected private Rust compiler cannot satisfy the selected packages rust-version' 6
    }
    if ($null -ne $toolchain.receipt) {
        $toolchain.receipt.minimum_rust_version = if ($minimum -gt [Version]::new(0, 0, 0)) { $minimum.ToString() } else { $null }
    }
    $buildArguments = @('build', '--locked', '--release', '--message-format=json-render-diagnostics',
        '--manifest-path', $manifest, '--target', $target, '--target-dir', $targetDirectory)
    if ($buildPackage) { $buildArguments += @('--package', $buildPackage) }
    elseif ($Selection.binaries.Count -gt 1) { $buildArguments += '--workspace' }
    foreach ($provider in $providers) { $buildArguments += @('--bin', $provider.cargo_bin) }
    $buildArguments += $featureArguments
    $buildText = Invoke-DsrSourceCommand @cargoBase -Arguments $buildArguments -Log ([IO.Path]::Combine($Logs, 'cargo-build')) -Capture
    $artifacts = @()
    foreach ($line in $buildText.Split("`n")) {
        if (-not $line.StartsWith('{', [StringComparison]::Ordinal)) { continue }
        $record = ConvertFrom-DsrJson $line
        if ($record -is [Collections.IDictionary] -and $record.Contains('reason') -and $record.reason -ceq 'compiler-artifact') {
            $artifacts += $record
        }
    }
    foreach ($provider in $providers) {
        $selected = @($artifacts | Where-Object { $_.target.name -ceq $provider.cargo_bin -and 'bin' -cin $_.target.kind })
        if ($selected.Count -ne 1 -or $selected[0].package_id -cne $provider.package_id -or
            $selected[0].executable -isnot [string] -or -not $selected[0].executable) {
            Stop-DsrInstall ('Cargo did not produce one executable from its selected provider: ' + $provider.name) 6
        }
        $record = $selected[0]
        if (-not $record.Contains('manifest_path') -or $record.manifest_path -isnot [string] -or
            -not [IO.Path]::IsPathFullyQualified($record.manifest_path) -or
            -not $record.target.Contains('src_path') -or $record.target.src_path -isnot [string] -or
            -not [IO.Path]::IsPathFullyQualified($record.target.src_path)) {
            Stop-DsrInstall ('Cargo executable lacks its admitted source identity: ' + $provider.name) 6
        }
        $builtManifest = Get-DsrPlainPath $record.manifest_path -File
        $builtEntry = Get-DsrPlainPath $record.target.src_path -File
        if (-not $builtManifest.Equals([IO.Path]::GetFullPath([IO.Path]::Combine($Source, $provider.manifest)), $pathComparison) -or
            -not $builtEntry.Equals([IO.Path]::GetFullPath([IO.Path]::Combine($Source, $provider.entry)), $pathComparison)) {
            Stop-DsrInstall ('Cargo executable changed its admitted source provider: ' + $provider.name) 6
        }
        $expected = [IO.Path]::Combine($targetDirectory, $target, 'release', $provider.name)
        $produced = Get-DsrPlainPath $selected[0].executable -File
        if (-not $produced.Equals($expected, $pathComparison)) { Stop-DsrInstall 'Cargo output escaped its private target selection' 6 }
        Assert-DsrPeMachine $produced $Platform
        $evidence = Get-DsrFileEvidence $produced
        $destination = [IO.Path]::Combine($Output, $provider.name)
        Copy-DsrNewFile $produced $destination
        if (-not (Test-DsrSameEvidence $evidence (Get-DsrFileEvidence $destination))) {
            Stop-DsrInstall 'Cargo output changed while staging the executable family' 7
        }
    }
    $details = @{ compiler = $compiler; cargo_version = $cargoVersion; cargo_target = $target;
        source_package = $Policy.source.package; source_entries = @($providers);
        cargo_features = @($features); cargo_no_default_features = [bool]$noDefaultFeatures }
    if ($null -ne $toolchain -and $null -ne $toolchain.receipt) { $details.toolchain = $toolchain.receipt }
    return $details
}

function Get-DsrBunDependencyContext {
    param([string]$Source, [string]$BuildRoot, [string[]]$Files)
    $comparison = if ([OperatingSystem]::IsWindows()) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    $member = [IO.Path]::GetRelativePath($Source, $BuildRoot).Replace('\', '/')
    if (-not (Test-DsrSourceRelativePath $member -Root)) { Stop-DsrInstall 'Bun package escaped the pinned source checkout' 4 }
    $cursor = $BuildRoot
    while ($true) {
        $locks = @()
        foreach ($name in @('bun.lock', 'bun.lockb')) {
            $path = Get-DsrPlainPath ([IO.Path]::Combine($cursor, $name))
            if (-not [IO.File]::Exists($path)) { continue }
            $relative = [IO.Path]::GetRelativePath($Source, $path).Replace('\', '/')
            if ($relative -cnotin $Files) { Stop-DsrInstall 'Bun source lockfiles must be committed regular files' 4 }
            $evidence = Get-DsrFileEvidence $path
            $locks += @{ path = $relative; sha256 = $evidence.sha256; size_bytes = $evidence.size_bytes }
        }
        if ($locks.Count -gt 0) {
            $manifest = Get-DsrPlainPath ([IO.Path]::Combine($cursor, 'package.json')) -File
            $relative = [IO.Path]::GetRelativePath($Source, $manifest).Replace('\', '/')
            if ($relative -cnotin $Files) { Stop-DsrInstall 'Bun dependency root requires a committed package.json' 4 }
            if (-not $cursor.Equals($BuildRoot, $comparison)) {
                $document = ConvertFrom-DsrJson (Read-DsrTextFile $manifest 8388608)
                $patterns = $null
                if ($document -is [Collections.IDictionary] -and $document.Contains('workspaces')) { $patterns = $document.workspaces }
                if ($patterns -is [Collections.IDictionary]) { $patterns = $patterns['packages'] }
                if ($patterns -isnot [array] -or $patterns.Count -eq 0 -or
                    @($patterns | Where-Object { $_ -isnot [string] -or -not $_ }).Count -gt 0) {
                    Stop-DsrInstall 'Bun ancestor lock requires a declared workspace' 4
                }
            }
            return @{ root = $cursor; locks = @($locks); package_json_sha256 = (Get-DsrFileEvidence $manifest).sha256 }
        }
        if ($cursor.Equals($Source, $comparison)) { break }
        $cursor = [IO.Path]::GetDirectoryName($cursor)
    }
    Stop-DsrInstall 'Bun source installation requires a committed bun.lock or bun.lockb in the selected package or its workspace' 4
}

function Build-DsrBunSourceOutputs {
    param($Policy, $Selection, [string]$Platform, [string]$Source, [string[]]$Files,
        [string]$BuildRoot, [string]$Output, [string]$Logs, [int]$Timeout, [string]$Bun,
        [string]$Work, [switch]$InstallToolchain)
    $target = switch ($Platform) {
        'windows/amd64' { 'bun-windows-x64-baseline' }
        'windows/arm64' { 'bun-windows-arm64' }
        default { Stop-DsrInstall 'Unsupported Windows Bun source platform' 4 }
    }
    $manifestPath = Get-DsrPlainPath ([IO.Path]::Combine($BuildRoot, 'package.json')) -File
    $manifestRelative = [IO.Path]::GetRelativePath($Source, $manifestPath).Replace('\', '/')
    if ($manifestRelative -cnotin $Files) { Stop-DsrInstall 'Bun source installation requires a committed package.json' 4 }
    $manifest = ConvertFrom-DsrJson (Read-DsrTextFile $manifestPath 8388608)
    if ($manifest -isnot [Collections.IDictionary]) { Stop-DsrInstall 'Bun package.json must be an object' 4 }
    $context = Get-DsrBunDependencyContext $Source $BuildRoot $Files
    $primary = $Policy.binary_name
    if (-not $primary.EndsWith('.exe', [StringComparison]::OrdinalIgnoreCase)) { $primary += '.exe' }
    $entries = @()
    foreach ($name in $Selection.binaries) {
        $isPrimary = $name.Equals($primary, [StringComparison]::OrdinalIgnoreCase)
        $entry = if ($isPrimary) { $Policy.source.entry } else { '' }
        if (-not $entry) {
            $key = $name.Substring(0, $name.Length - 4)
            $bins = if ($manifest.Contains('bin')) { $manifest.bin } else { $null }
            if ($bins -is [Collections.IDictionary]) {
                $matches = @($bins.Keys | Where-Object { $_ -ceq $key })
                if ($matches.Count -eq 1) { $entry = $bins[$matches[0]] }
            } elseif ($isPrimary -and $bins -is [string]) { $entry = $bins }
        }
        if ($entry -is [string] -and $entry.StartsWith('./', [StringComparison]::Ordinal)) { $entry = $entry.Substring(2) }
        if (-not (Test-DsrSourceRelativePath $entry)) {
            Stop-DsrInstall ('Missing or unsafe Bun source entry for ' + $name + '; declare package.json bin or source_entry') 4
        }
        $path = Get-DsrPlainPath ([IO.Path]::Combine($BuildRoot, $entry)) -File
        $relative = [IO.Path]::GetRelativePath($Source, $path).Replace('\', '/')
        if ($relative -cnotin $Files) { Stop-DsrInstall ('Bun entry must be a committed regular source file: ' + $entry) 4 }
        $entries += @{ name = $name; entry = $entry }
    }
    $environment = Get-DsrSourceGitEnvironment $Policy.repo
    # Ambient preloads must not replace the selected project's startup code.
    # Dependency settings and committed bunfig.toml still apply; this is an
    # explicitly requested source build, not a hermetic dependency sandbox.
    $environment.NODE_OPTIONS = $null
    $environment.BUN_OPTIONS = $null
    # The committed dependency root owns compiler requirements even when
    # private compiler acquisition was not authorized.
    $requirement = Get-DsrBunBootstrapRequirement $Source $context.root $Files
    $toolchain = Select-DsrBunSourceCompiler $Bun $requirement $Platform $Work $Logs $Timeout `
        -InstallToolchain:$InstallToolchain
    $Bun = $toolchain.executable
    foreach ($name in $toolchain.environment.Keys) { $environment[$name] = $toolchain.environment[$name] }
    $bunBase = @{ Executable = $Bun; Directory = $BuildRoot; Timeout = $Timeout; Environment = $environment }
    $compiler = (Invoke-DsrSourceCommand @bunBase -Arguments @('--version') -Log ([IO.Path]::Combine($Logs, 'compiler')) -Capture).Trim()
    if ($compiler.Length -gt 256 -or $compiler -cnotmatch '^[0-9]+\.[0-9]+\.[0-9]+(?:[-+][A-Za-z0-9.+-]+)?$') {
        Stop-DsrInstall 'Bun did not identify its compiler version' 6
    }
    # Bun supplies workspace membership and glob semantics. An ancestor lock
    # must never be borrowed by an unrelated nested package.
    $projectBin = (Invoke-DsrSourceCommand @bunBase -Arguments @('pm', 'bin') -Log ([IO.Path]::Combine($Logs, 'bun-project')) -Capture).TrimEnd([char[]]"`r`n")
    $expectedBin = [IO.Path]::Combine($context.root, 'node_modules', '.bin')
    $comparison = if ([OperatingSystem]::IsWindows()) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    if (-not $projectBin.Replace('\', '/').Equals($expectedBin.Replace('\', '/'), $comparison)) {
        Stop-DsrInstall 'Bun did not select the committed dependency root for this source package' 4
    }
    $null = Invoke-DsrSourceCommand $Bun @('install', '--frozen-lockfile') $context.root ([IO.Path]::Combine($Logs, 'dependencies')) $Timeout $environment
    for ($index = 0; $index -lt $entries.Count; $index++) {
        $entry = $entries[$index]
        $null = Get-DsrPlainPath ([IO.Path]::Combine($BuildRoot, $entry.entry)) -File
        $path = [IO.Path]::Combine($Output, $entry.name)
        $arguments = @('build', '--compile', ('--target=' + $target), '--outfile', $path, ('./' + $entry.entry))
        $null = Invoke-DsrSourceCommand @bunBase -Arguments $arguments -Log ([IO.Path]::Combine($Logs, ('build-' + $index)))
    }
    $details = @{ compiler = $compiler; bun_target = $target; source_entry = $Policy.source.entry;
        source_entries = @($entries); bun_lockfiles = @($context.locks);
        package_json_sha256 = (Get-DsrFileEvidence $manifestPath).sha256 }
    if ($null -ne $toolchain -and $null -ne $toolchain.receipt) { $details.toolchain = $toolchain.receipt }
    if (-not $context.root.Equals($BuildRoot, $comparison)) {
        $details.bun_workspace = @{ root = [IO.Path]::GetRelativePath($Source, $context.root).Replace('\', '/');
            member = [IO.Path]::GetRelativePath($context.root, $BuildRoot).Replace('\', '/');
            package_json_sha256 = $context.package_json_sha256 }
    }
    return $details
}

function ConvertTo-DsrGoNumericVersion {
    param([string]$Value)
    if ($Value -cnotmatch '^[1-9][0-9]*\.(0|[1-9][0-9]*)(\.(0|[1-9][0-9]*))?$') {
        Stop-DsrInstall 'Private Go bootstrap requires a numeric Go release version' 4
    }
    $parsed = $null
    if (-not [Version]::TryParse($Value, [ref]$parsed)) { Stop-DsrInstall 'Go release version is out of range' 4 }
    if ($parsed.Build -lt 0) { return [Version]::new($parsed.Major, $parsed.Minor, 0) }
    return $parsed
}

function Get-DsrGoBootstrapRequirement {
    param([string]$Source, [string]$BuildRoot, [string[]]$Files)
    # Resolve the committed controlling file without invoking an absent or old
    # compiler. Workspace discovery must match Get-DsrGoSourceContext below.
    $directory = Get-DsrPlainPath $BuildRoot -Directory
    $module = ''
    $selected = ''
    $comparison = if ([OperatingSystem]::IsWindows()) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    while ($true) {
        $relative = [IO.Path]::GetRelativePath($Source, $directory).Replace('\', '/')
        if (-not (Test-DsrSourceRelativePath $relative -Root)) { Stop-DsrInstall 'Go requirements escaped the pinned source checkout' 4 }
        $workspace = Get-DsrPlainPath ([IO.Path]::Combine($directory, 'go.work'))
        if ([IO.File]::Exists($workspace) -or [IO.Directory]::Exists($workspace)) { $selected = $workspace; break }
        if (-not $module) {
            $candidate = Get-DsrPlainPath ([IO.Path]::Combine($directory, 'go.mod'))
            if ([IO.File]::Exists($candidate) -or [IO.Directory]::Exists($candidate)) { $module = $candidate }
        }
        if ($directory.Equals($Source, $comparison)) { break }
        $directory = [IO.Path]::GetDirectoryName($directory)
    }
    if (-not $selected) { $selected = $module }
    if (-not $selected) { Stop-DsrInstall 'Private Go bootstrap needs a committed go.mod or go.work' 4 }
    $relative = [IO.Path]::GetRelativePath($Source, $selected).Replace('\', '/')
    if ($relative -cnotin $Files) { Stop-DsrInstall 'Go toolchain requirements must be an exact committed file' 4 }
    $null = Get-DsrPlainPath $selected -File
    $minimum = if ([IO.Path]::GetFileName($selected) -ceq 'go.work') { '1.18' } else { '1.16' }
    $preferred = ''
    $seenGo = $false
    $seenToolchain = $false
    foreach ($rawLine in (Read-DsrTextFile $selected).Split([char]10)) {
        $line = ($rawLine -split '//', 2)[0].Trim()
        if (-not $line) { continue }
        $parts = $line -split '\s+'
        if ($parts[0] -ceq 'go') {
            if ($seenGo -or $parts.Count -ne 2) { Stop-DsrInstall 'Malformed or duplicate Go version directive' 4 }
            $seenGo = $true
            $null = ConvertTo-DsrGoNumericVersion $parts[1]
            $minimum = $parts[1]
        } elseif ($parts[0] -ceq 'toolchain') {
            if ($seenToolchain -or $parts.Count -ne 2) { Stop-DsrInstall 'Malformed or duplicate Go toolchain directive' 4 }
            $seenToolchain = $true
            if ($parts[1] -ceq 'default') { continue }
            if (-not $parts[1].StartsWith('go', [StringComparison]::Ordinal)) { Stop-DsrInstall 'Unsupported Go toolchain directive' 4 }
            $preferred = $parts[1].Substring(2)
            $null = ConvertTo-DsrGoNumericVersion $preferred
        }
    }
    $requested = $minimum
    if ($preferred -and ((ConvertTo-DsrGoNumericVersion $preferred) -gt (ConvertTo-DsrGoNumericVersion $minimum) -or
        ((ConvertTo-DsrGoNumericVersion $preferred) -eq (ConvertTo-DsrGoNumericVersion $minimum) -and
            $preferred.Split('.').Count -gt $minimum.Split('.').Count))) { $requested = $preferred }
    return @{ path = $relative; sha256 = (Get-DsrFileEvidence $selected).sha256; requested_version = 'go' + $requested }
}

function Invoke-DsrToolchainDownload {
    param([string]$Language, [string]$Url, [string]$Destination, [long]$MaximumBytes, [int]$Timeout)
    $uri = [Uri]$Url
    $filename = [IO.Path]::GetFileName($uri.AbsolutePath)
    $metadata = $false
    $official = $false
    $assetPath = $uri.AbsolutePath
    if ($Language -ceq 'go') {
        $metadata = $Url -ceq 'https://go.dev/dl/?mode=json&include=all'
        $official = $metadata -or ($uri.Host -ceq 'go.dev' -and -not $uri.Query -and
            $uri.AbsolutePath -cmatch '^/dl/go[1-9][0-9]*\.[0-9]+(?:\.[0-9]+)?\.windows-(amd64|arm64|386)\.zip$')
    } elseif ($Language -ceq 'bun') {
        $metadata = $Url -ceq 'https://api.github.com/repos/oven-sh/bun/releases/latest' -or
            $Url -cmatch '^https://api\.github\.com/repos/oven-sh/bun/releases\?per_page=100&page=([1-9]|10)$'
        $official = $metadata -or ($uri.Host -ceq 'github.com' -and -not $uri.Query -and
            $uri.AbsolutePath -cmatch '^/oven-sh/bun/releases/download/bun-v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)/(SHASUMS256\.txt|bun-windows-(x64(?:-baseline)?|aarch64)\.zip)$')
    } elseif ($Language -ceq 'rust') {
        $official = $uri.Host -ceq 'static.rust-lang.org' -and -not $uri.Query -and
            $uri.AbsolutePath -cmatch '^/rustup/dist/(x86_64|aarch64|i686)-pc-windows-msvc/rustup-init\.exe(?:\.sha256)?$'
    }
    if (-not $official -or $uri.Scheme -cne 'https' -or -not $uri.IsDefaultPort -or $uri.UserInfo -or $uri.Fragment -or
        $MaximumBytes -lt 1 -or $MaximumBytes -gt 1073741824 -or $Timeout -lt 1 -or $Timeout -gt 86400) {
        Stop-DsrInstall 'Invalid private toolchain download request' 4
    }
    # This client never obtains GitHub credentials, cookies or default auth.
    $client = New-DsrHttpClient
    $deadline = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds($Timeout))
    try {
        for ($redirect = 0; $redirect -le 5; $redirect++) {
            $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, $uri)
            $request.Headers.UserAgent.ParseAdd('doodlestein_self_releaser-installer/1.0')
            $response = $null
            try {
                $response = $client.SendAsync($request, [Net.Http.HttpCompletionOption]::ResponseHeadersRead,
                    $deadline.Token).GetAwaiter().GetResult()
                $status = [int]$response.StatusCode
                if ($status -in @(301, 302, 303, 307, 308)) {
                    if ($metadata -or $redirect -eq 5 -or $null -eq $response.Headers.Location) {
                        Stop-DsrInstall 'Invalid or excessive toolchain distribution redirects' 8
                    }
                    $uri = [Uri]::new($uri, $response.Headers.Location)
                    if ($Language -ceq 'go') {
                        $official = -not $uri.Query -and (($uri.Host -ceq 'go.dev' -and $uri.AbsolutePath -ceq ('/dl/' + $filename)) -or
                            ($uri.Host -ceq 'dl.google.com' -and $uri.AbsolutePath -ceq ('/go/' + $filename)))
                    } elseif ($Language -ceq 'rust') {
                        $official = $uri.Host -ceq 'static.rust-lang.org' -and $uri.AbsolutePath -ceq $assetPath -and -not $uri.Query
                    } else {
                        # GitHub's public asset CDN uses signed query strings.
                        # No authorization is sent, and only the canonical
                        # release URL is retained in the toolchain receipt.
                        $official = ($uri.Host -ceq 'github.com' -and $uri.AbsolutePath -ceq $assetPath -and -not $uri.Query) -or
                            $uri.Host -cin @('release-assets.githubusercontent.com', 'objects.githubusercontent.com')
                    }
                    if (-not $official -or $uri.Scheme -cne 'https' -or -not $uri.IsDefaultPort -or
                        $uri.UserInfo -or $uri.Fragment) { Stop-DsrInstall 'Unsafe toolchain distribution redirect' 8 }
                    continue
                }
                if ($status -ne 200) { Stop-DsrInstall ('Toolchain distribution download failed with HTTP ' + $status) 8 }
                $length = $response.Content.Headers.ContentLength
                if (($null -ne $length -and ($length -lt 1 -or $length -gt $MaximumBytes)) -or
                    $response.Content.Headers.ContentEncoding.Count -gt 0) { Stop-DsrInstall 'Invalid toolchain download length or encoding' 7 }
                $incoming = $response.Content.ReadAsStreamAsync($deadline.Token).GetAwaiter().GetResult()
                try {
                    $outgoing = New-DsrPrivateFile $Destination
                    try {
                        $buffer = [byte[]]::new(1048576)
                        $total = 0L
                        while (($count = $incoming.ReadAsync($buffer, 0, $buffer.Length, $deadline.Token).GetAwaiter().GetResult()) -gt 0) {
                            $total += $count
                            if ($total -gt $MaximumBytes) { Stop-DsrInstall 'Toolchain distribution exceeds its download limit' 7 }
                            $outgoing.Write($buffer, 0, $count)
                        }
                        if ($total -lt 1 -or ($null -ne $length -and $total -ne $length)) { Stop-DsrInstall 'Incomplete toolchain distribution download' 7 }
                        $outgoing.Flush($true)
                    } finally { $outgoing.Dispose() }
                } finally { $incoming.Dispose() }
                return
            } finally {
                if ($null -ne $response) { $response.Dispose() }
                $request.Dispose()
            }
        }
    } catch [OperationCanceledException] {
        Stop-DsrInstall 'Toolchain download was cancelled or exceeded its complete-transfer deadline' 5
    } catch [Net.Http.HttpRequestException], [Net.Http.HttpIOException] {
        $pending = [Collections.Generic.Stack[Exception]]::new()
        $pending.Push($_.Exception)
        while ($pending.Count -gt 0) {
            $failure = $pending.Pop()
            if ($failure -is [OperationCanceledException] -or $failure -is [Management.Automation.PipelineStoppedException]) {
                Stop-DsrInstall 'Toolchain distribution download was cancelled' 5
            }
            if ($failure -is [AggregateException]) {
                foreach ($inner in $failure.InnerExceptions) { $pending.Push($inner) }
            } elseif ($null -ne $failure.InnerException) { $pending.Push($failure.InnerException) }
        }
        Stop-DsrInstall 'Toolchain distribution failed during HTTPS transport' 8
    } finally { $deadline.Dispose(); $client.Dispose() }
    Stop-DsrInstall 'Toolchain distribution download did not complete' 8
}

function Select-DsrGoBootstrapDistribution {
    param($Metadata, [string]$Requested, [string]$Platform)
    if ($Metadata -isnot [array] -or $Metadata.Count -lt 1 -or $Metadata.Count -gt 10000 -or
        $Platform -cnotin @('windows/amd64', 'windows/arm64', 'windows/386') -or -not $Requested.StartsWith('go', [StringComparison]::Ordinal)) {
        Stop-DsrInstall 'Invalid official Go distribution metadata or target' 7
    }
    $required = ConvertTo-DsrGoNumericVersion ($Requested.Substring(2))
    $exact = $Requested.Split('.').Count -eq 3
    $versions = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $selected = $null
    $selectedVersion = $null
    foreach ($release in $Metadata) {
        if ($release -isnot [Collections.IDictionary] -or -not $release.Contains('version') -or
            $release.version -isnot [string] -or -not $release.Contains('stable') -or $release.stable -isnot [bool]) {
            Stop-DsrInstall 'Malformed official Go release metadata' 7
        }
        if (-not $release.stable -or $release.version -cnotmatch '^go[1-9][0-9]*\.[0-9]+(?:\.[0-9]+)?$') { continue }
        if (-not $versions.Add($release.version)) { Stop-DsrInstall 'Duplicate official Go release version' 7 }
        $version = ConvertTo-DsrGoNumericVersion ($release.version.Substring(2))
        if (($exact -and $release.version -cne $Requested) -or
            (-not $exact -and ($version.Major -ne $required.Major -or $version.Minor -ne $required.Minor))) { continue }
        if ($null -eq $selectedVersion -or $version -gt $selectedVersion) { $selected = $release; $selectedVersion = $version }
    }
    if ($null -eq $selected -or -not $selected.Contains('files') -or $selected.files -isnot [array] -or $selected.files.Count -gt 256) {
        Stop-DsrInstall 'Requested Go release has no valid official distribution inventory' 7
    }
    $arch = $Platform.Substring('windows/'.Length)
    $matches = @()
    foreach ($file in $selected.files) {
        if ($file -isnot [Collections.IDictionary] -or -not $file.Contains('os') -or -not $file.Contains('arch') -or
            -not $file.Contains('kind')) { Stop-DsrInstall 'Malformed Go distribution inventory' 7 }
        if ($file.os -ceq 'windows' -and $file.arch -ceq $arch -and $file.kind -ceq 'archive') { $matches += $file }
    }
    $filename = $selected.version + '.windows-' + $arch + '.zip'
    if ($matches.Count -ne 1) { Stop-DsrInstall 'Go release must contain exactly one selected Windows archive' 7 }
    $file = $matches[0]
    if (-not $file.Contains('filename') -or -not $file.Contains('sha256') -or -not $file.Contains('size') -or
        $file.filename -isnot [string] -or $file.filename -cne $filename -or $file.sha256 -isnot [string] -or
        $file.sha256 -cnotmatch '^[0-9a-f]{64}$' -or ($file.size -isnot [long] -and $file.size -isnot [int]) -or
        $file.size -lt 1 -or $file.size -gt 1073741824) { Stop-DsrInstall 'Invalid official Go archive checksum, name or size' 7 }
    return @{ version = $selected.version; filename = $filename; sha256 = $file.sha256;
        size_bytes = $file.size; url = 'https://go.dev/dl/' + $filename }
}

function Expand-DsrToolchainArchive {
    param([string]$Archive, [string]$Destination, [int]$Timeout, [string]$Sha256, [long]$Size,
        [string]$ArchiveRoot, [string]$CompilerRelative)
    if (-not (Test-DsrSourceRelativePath $ArchiveRoot) -or $ArchiveRoot.Contains('/') -or
        -not (Test-DsrSourceRelativePath $CompilerRelative)) { Stop-DsrInstall 'Invalid private compiler archive selection' 4 }
    $compilerMember = $ArchiveRoot + '/' + $CompilerRelative
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $deadline = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds($Timeout))
    $stream = Open-DsrReadFile $Archive
    $zip = $null
    try {
        if ($stream.Length -ne $Size -or $Size -gt 1073741824 -or
            [Convert]::ToHexString([Security.Cryptography.SHA256]::HashDataAsync($stream, $deadline.Token).GetAwaiter().GetResult()).ToLowerInvariant() -cne $Sha256) {
            Stop-DsrInstall 'Official toolchain archive checksum or size mismatch' 7
        }
        $stream.Position = 0
        $zip = [IO.Compression.ZipArchive]::new($stream, [IO.Compression.ZipArchiveMode]::Read, $true)
        if ($zip.Entries.Count -lt 1 -or $zip.Entries.Count -gt 100000) { Stop-DsrInstall 'Toolchain archive entry limit exceeded' 7 }
        $explicitNames = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $nodes = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
        $members = [Collections.Generic.List[object]]::new()
        $total = 0L
        $hasCompiler = $false
        # Admit every member before writing any archive content, including
        # unselected files and case collisions on a case-sensitive test host.
        foreach ($entry in $zip.Entries) {
            if ($clock.Elapsed.TotalSeconds -ge $Timeout) { Stop-DsrInstall 'Toolchain archive validation exceeded its deadline' 5 }
            $directory = $entry.FullName.EndsWith('/', [StringComparison]::Ordinal)
            $path = if ($directory) { $entry.FullName.Substring(0, $entry.FullName.Length - 1) } else { $entry.FullName }
            if (-not (Test-DsrSourceRelativePath $path) -or
                (-not $path.StartsWith(($ArchiveRoot + '/'), [StringComparison]::Ordinal) -and ($path -cne $ArchiveRoot -or -not $directory)) -or
                -not $explicitNames.Add($path)) { Stop-DsrInstall 'Unsafe or duplicate toolchain archive member' 7 }
            $attributes = [long]$entry.ExternalAttributes -band 4294967295L
            $unixKind = ($attributes -shr 16) -band 0xf000
            if (($attributes -band [long][IO.FileAttributes]::ReparsePoint) -ne 0 -or
                $unixKind -notin @(0, 0x8000, 0x4000) -or
                ($unixKind -eq 0x4000 -and -not $directory) -or ($unixKind -eq 0x8000 -and $directory) -or
                (($attributes -band [long][IO.FileAttributes]::Directory) -ne 0 -and -not $directory) -or
                ($directory -and $entry.Length -ne 0) -or $entry.Length -lt 0 -or $entry.Length -gt 1073741824) {
                Stop-DsrInstall 'Toolchain archive contains a link, special member or invalid size' 7
            }
            $parts = $path.Split('/')
            $cursor = ''
            for ($index = 0; $index -lt $parts.Count; $index++) {
                $cursor = if ($cursor) { $cursor + '/' + $parts[$index] } else { $parts[$index] }
                $kind = if ($index -lt $parts.Count - 1 -or $directory) { 'directory' } else { 'file' }
                if ($nodes.ContainsKey($cursor)) {
                    if ($nodes[$cursor] -cne ('directory:' + $cursor) -or $kind -cne 'directory') {
                        Stop-DsrInstall 'Case collision or file/directory conflict in toolchain archive' 7
                    }
                } else { $nodes.Add($cursor, $kind + ':' + $cursor) }
            }
            $total += $entry.Length
            if ($total -gt 4294967296L) { Stop-DsrInstall 'Toolchain archive exceeds its expanded size limit' 7 }
            if ($path -ceq $compilerMember -and -not $directory -and $entry.Length -gt 0) { $hasCompiler = $true }
            $members.Add(@{ entry = $entry; path = $path; directory = $directory })
        }
        if (-not $hasCompiler) { Stop-DsrInstall 'Toolchain archive has no selected compiler executable' 7 }
        $buffer = [byte[]]::new(1048576)
        foreach ($member in $members) {
            if ($clock.Elapsed.TotalSeconds -ge $Timeout) { Stop-DsrInstall 'Toolchain archive extraction exceeded its deadline' 5 }
            $path = [IO.Path]::Combine($Destination, $member.path)
            if ($member.directory) { $null = New-DsrDirectoryChain $path; continue }
            $null = New-DsrDirectoryChain ([IO.Path]::GetDirectoryName($path))
            $inputStream = $member.entry.Open()
            try {
                $outputStream = New-DsrPrivateFile $path
                try {
                    $written = 0L
                    while (($count = $inputStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                        if ($clock.Elapsed.TotalSeconds -ge $Timeout) { Stop-DsrInstall 'Toolchain archive extraction exceeded its deadline' 5 }
                        $written += $count
                        if ($written -gt $member.entry.Length) { Stop-DsrInstall 'Toolchain archive expanded beyond its declared size' 7 }
                        $outputStream.Write($buffer, 0, $count)
                    }
                    if ($written -ne $member.entry.Length) { Stop-DsrInstall 'Incomplete toolchain archive member' 7 }
                    $outputStream.Flush($true)
                } finally { $outputStream.Dispose() }
            } finally { $inputStream.Dispose() }
        }
    } catch [OperationCanceledException] {
        Stop-DsrInstall 'Toolchain archive verification was cancelled or exceeded its deadline' 5
    } finally { if ($null -ne $zip) { $zip.Dispose() }; $stream.Dispose(); $deadline.Dispose() }
    return Get-DsrPlainPath ([IO.Path]::Combine($Destination, $compilerMember)) -File
}

function Select-DsrGoSourceCompiler {
    param([string]$Installed, $Requirement, [string]$Platform, [string]$Work, [string]$Logs, [int]$Timeout,
        [switch]$InstallToolchain)
    $environment = @{ GOENV = 'off'; GOWORK = 'off'; GOTOOLCHAIN = 'local'; GOFLAGS = ''; GOROOT = $null }
    $required = ConvertTo-DsrGoNumericVersion ($Requirement.requested_version.Substring(2))
    if ($Installed) {
        $identity = ''
        try {
            $identity = (Invoke-DsrSourceCommand $Installed @('version') $Work ([IO.Path]::Combine($Logs, 'go-installed')) `
                $Timeout $environment -FailureCode 3 -Capture).Trim()
        } catch {
            # A failed compiler probe can select the explicitly consented
            # bootstrap. Timeouts, cancellation and unknown errors retain
            # their original failure rather than starting a second compiler.
            if (-not $_.Exception.Data.Contains('DsrExitCode') -or $_.Exception.Data['DsrExitCode'] -ne 3) { throw }
        }
        if ($identity -cmatch '^go version go([1-9][0-9]*\.[0-9]+(?:\.[0-9]+)?) [a-z0-9]+/[a-z0-9]+$') {
            if ((ConvertTo-DsrGoNumericVersion $Matches[1]) -ge $required) {
                return @{ executable = $Installed; environment = $environment; receipt = $null }
            }
        }
    }
    if (-not $InstallToolchain) {
        Stop-DsrInstall 'Installed Go cannot satisfy the committed go.mod or go.work requirements; use -InstallToolchain to permit a private compiler' 3
    }
    $private = New-DsrPrivateDirectory ([IO.Path]::Combine($Work, 'toolchain'))
    $metadata = [IO.Path]::Combine($private, 'go-releases.json')
    Write-DsrInstallLog ('Preparing a private Windows Go compiler for ' + $Requirement.requested_version)
    Invoke-DsrToolchainDownload 'go' 'https://go.dev/dl/?mode=json&include=all' $metadata 8388608 $Timeout
    $distribution = Select-DsrGoBootstrapDistribution (ConvertFrom-DsrJson (Read-DsrTextFile $metadata)) $Requirement.requested_version $Platform
    $archive = [IO.Path]::Combine($private, $distribution.filename)
    Invoke-DsrToolchainDownload 'go' $distribution.url $archive $distribution.size_bytes $Timeout
    $compiler = Expand-DsrToolchainArchive $archive $private $Timeout $distribution.sha256 $distribution.size_bytes 'go' 'bin/go.exe'
    Assert-DsrPeMachine $compiler $Platform
    $environment.GOROOT = Get-DsrPlainPath ([IO.Path]::Combine($private, 'go')) -Directory
    $environment.GOPATH = New-DsrPrivateDirectory ([IO.Path]::Combine($private, 'go-work'))
    $environment.GOCACHE = New-DsrPrivateDirectory ([IO.Path]::Combine($private, 'go-cache'))
    $identity = (Invoke-DsrSourceCommand $compiler @('version') $Work ([IO.Path]::Combine($Logs, 'go-bootstrap')) `
        $Timeout $environment -Capture).Trim()
    if ($identity -cne ('go version ' + $distribution.version + ' ' + $Platform)) {
        Stop-DsrInstall 'Verified Go distribution returned an unexpected compiler identity' 7
    }
    $receipt = @{ schema_version = 1; method = 'isolated-bootstrap'; language = 'go'; platform = $Platform;
        version = $distribution.version; observed_version = $identity; requirements = $Requirement;
        url = $distribution.url; sha256 = $distribution.sha256; size_bytes = $distribution.size_bytes;
        executable_sha256 = (Get-DsrFileEvidence $compiler).sha256 }
    return @{ executable = $compiler; environment = $environment; receipt = $receipt }
}

function Test-DsrBunReleaseVersion {
    param($Value)
    return $Value -is [string] -and $Value -cmatch '^(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})$'
}

function Test-DsrBunEngineRange {
    param($Value)
    if ($Value -isnot [string] -or $Value.Length -gt 1024 -or $Value -match '[\x00-\x1f\x7f]') { return $false }
    if (-not $Value) { return $true }
    # Bun treats some malformed ranges as '*'. Admit an explicit stable
    # numeric grammar before delegating semantic matching to its predicate.
    $number = '(?:0|[1-9][0-9]{0,8})'
    $numeric = $number + '(?:\.' + $number + '){0,2}'
    $wildcard = '(?:[xX*]|' + $number + '\.[xX*]|' + $number + '\.' + $number + '\.[xX*])'
    $term = '(?:[<>]=?|[=~^])?(?:' + $numeric + '|' + $wildcard + ')'
    foreach ($clause in ($Value.Trim() -split '\s*\|\|\s*')) {
        if ($clause -cmatch ('^' + $numeric + ' - ' + $numeric + '$')) { continue }
        if ($clause -cnotmatch ('^' + $term + '(?: +' + $term + ')*$')) { return $false }
    }
    return $true
}

function Get-DsrBunRangeEndpoint {
    param([string]$Value)
    $components = [int[]]@(0, 0, 0)
    $specified = 0
    foreach ($part in $Value.Split('.')) {
        if ($part -cin @('x', 'X', '*')) { break }
        $components[$specified] = [int]$part
        $specified++
    }
    $lower = [version]::new($components[0], $components[1], $components[2])
    $upper = if ($specified -eq 1) { [version]::new($components[0] + 1, 0, 0) }
        elseif ($specified -eq 2) { [version]::new($components[0], $components[1] + 1, 0) }
        else { $null }
    return @{ lower = $lower; upper = $upper; specified = $specified }
}

function Test-DsrBunVersionRange {
    param([string]$Version, [string]$Range)
    if (-not (Test-DsrBunReleaseVersion $Version) -or -not (Test-DsrBunEngineRange $Range)) {
        Stop-DsrInstall 'Invalid released Bun version or stable numeric engine range' 4
    }
    if (-not $Range) { return $true }
    $candidate = [version]$Version
    # This bounded stable-version matcher can select a compiler before Bun
    # exists. The downloaded compiler still checks its own semver predicate
    # before any project dependencies or source are executed.
    foreach ($clause in ($Range.Trim() -split '\s*\|\|\s*')) {
        if ($clause.Contains(' - ', [StringComparison]::Ordinal)) {
            $bounds = $clause -split ' - '
            $minimum = Get-DsrBunRangeEndpoint $bounds[0]
            $maximum = Get-DsrBunRangeEndpoint $bounds[1]
            if ($candidate -ge $minimum.lower -and
                (($maximum.specified -eq 3 -and $candidate -le $maximum.lower) -or
                 ($maximum.specified -lt 3 -and $candidate -lt $maximum.upper))) { return $true }
            continue
        }
        $satisfied = $true
        foreach ($term in ($clause -split ' +')) {
            $selection = [regex]::Match($term, '^(<=|>=|<|>|=|~|\^)?(.*)$')
            $operator = $selection.Groups[1].Value
            $endpoint = Get-DsrBunRangeEndpoint $selection.Groups[2].Value
            $count = $endpoint.specified
            $lower = $endpoint.lower
            $upper = $endpoint.upper
            $matchesTerm = switch ($operator) {
                '<' { $count -gt 0 -and $candidate -lt $lower }
                '>' { if ($count -eq 3) { $candidate -gt $lower } else { $count -gt 0 -and $candidate -ge $upper } }
                '<=' { if ($count -eq 3) { $candidate -le $lower } else { $count -eq 0 -or $candidate -lt $upper } }
                '>=' { $count -eq 0 -or $candidate -ge $lower }
                '~' {
                    if ($count -eq 0) { $true } else {
                        if ($count -gt 1) { $upper = [version]::new($lower.Major, $lower.Minor + 1, 0) }
                        $candidate -ge $lower -and $candidate -lt $upper
                    }
                }
                '^' {
                    if ($count -eq 0) { $true } else {
                        $upper = if ($lower.Major -gt 0 -or $count -eq 1) { [version]::new($lower.Major + 1, 0, 0) }
                            elseif ($lower.Minor -gt 0 -or $count -eq 2) { [version]::new(0, $lower.Minor + 1, 0) }
                            else { [version]::new(0, 0, $lower.Build + 1) }
                        $candidate -ge $lower -and $candidate -lt $upper
                    }
                }
                default {
                    if ($count -eq 3) { $candidate -eq $lower }
                    else { $count -eq 0 -or ($candidate -ge $lower -and $candidate -lt $upper) }
                }
            }
            if (-not $matchesTerm) { $satisfied = $false; break }
        }
        if ($satisfied) { return $true }
    }
    return $false
}

function Select-DsrBunCompatibleRelease {
    param([string]$Engine, [string]$Directory, [int]$Timeout)
    if (-not $Engine -or -not (Test-DsrBunEngineRange $Engine)) {
        Stop-DsrInstall 'Compatible Bun selection requires a stable numeric engines.bun range' 4
    }
    $versions = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $selected = ''
    $selectedVersion = $null
    for ($page = 1; $page -le 10; $page++) {
        $metadata = [IO.Path]::Combine($Directory, ('bun-releases-' + $page + '.json'))
        $url = 'https://api.github.com/repos/oven-sh/bun/releases?per_page=100&page=' + $page
        Invoke-DsrToolchainDownload 'bun' $url $metadata 8388608 $Timeout
        $releases = ConvertFrom-DsrJson (Read-DsrTextFile $metadata)
        if ($releases -isnot [array] -or $releases.Count -gt 100) {
            Stop-DsrInstall 'Official Bun releases must be a bounded release inventory' 7
        }
        foreach ($release in $releases) {
            if ($release -isnot [Collections.IDictionary] -or -not $release.Contains('tag_name') -or
                $release.tag_name -isnot [string] -or $release.tag_name.Length -lt 1 -or $release.tag_name.Length -gt 256 -or
                $release.tag_name -match '[\x00-\x1f\x7f]' -or
                -not $release.Contains('draft') -or $release.draft -isnot [bool] -or
                -not $release.Contains('prerelease') -or $release.prerelease -isnot [bool]) {
                Stop-DsrInstall 'Malformed official Bun release metadata' 7
            }
            if ($release.draft -or $release.prerelease -or
                -not $release.tag_name.StartsWith('bun-v', [StringComparison]::Ordinal)) { continue }
            $version = $release.tag_name.Substring(5)
            if (-not (Test-DsrBunReleaseVersion $version)) { continue }
            if (-not $versions.Add($version)) { Stop-DsrInstall 'Duplicate official Bun release version' 7 }
            $numeric = [version]$version
            if ((Test-DsrBunVersionRange $version $Engine) -and
                ($null -eq $selectedVersion -or $numeric -gt $selectedVersion)) {
                $selected = $version
                $selectedVersion = $numeric
            }
        }
        # GitHub orders releases by creation, not numeric compiler version.
        # Finish the bounded inventory before accepting its greatest match.
        if ($releases.Count -lt 100) {
            if (-not $selected) { Stop-DsrInstall 'No published stable Bun release satisfies engines.bun; commit a compatible packageManager bun@X.Y.Z pin' 7 }
            return $selected
        }
    }
    Stop-DsrInstall 'Bun release inventory did not finish within 10 pages; commit an exact compatible packageManager bun@X.Y.Z pin' 7
}

function Get-DsrBunBootstrapRequirement {
    param([string]$Source, [string]$DependencyRoot, [string[]]$Files)
    $manifest = Get-DsrPlainPath ([IO.Path]::Combine($DependencyRoot, 'package.json')) -File
    $relative = [IO.Path]::GetRelativePath($Source, $manifest).Replace('\', '/')
    if (-not (Test-DsrSourceRelativePath $relative) -or $relative -cnotin $Files) {
        Stop-DsrInstall 'Bun toolchain requirements must come from the committed dependency root' 4
    }
    $document = ConvertFrom-DsrJson (Read-DsrTextFile $manifest)
    if ($document -isnot [Collections.IDictionary]) { Stop-DsrInstall 'Bun package.json must be an object' 4 }
    $manager = if ($document.Contains('packageManager') -and $null -ne $document.packageManager) { $document.packageManager } else { '' }
    $engine = ''
    if ($document.Contains('engines') -and $null -ne $document.engines) {
        if ($document.engines -isnot [Collections.IDictionary]) { Stop-DsrInstall 'Bun package.json engines must be an object' 4 }
        if ($document.engines.Contains('bun') -and $null -ne $document.engines.bun) { $engine = $document.engines.bun }
    }
    if ($manager -isnot [string] -or $manager.Length -gt 256 -or $manager -match '[\x00-\x1f\x7f]' -or
        -not (Test-DsrBunEngineRange $engine)) {
        Stop-DsrInstall 'Unsupported Bun compiler requirements; use a numeric packageManager pin and a stable numeric engines.bun range' 4
    }
    $version = ''
    if ($manager.StartsWith('bun@', [StringComparison]::Ordinal)) {
        $version = $manager.Substring(4)
        if (-not (Test-DsrBunReleaseVersion $version)) { Stop-DsrInstall 'Bun packageManager must pin one released numeric version' 4 }
    } elseif (Test-DsrBunReleaseVersion $engine) { $version = $engine }
    return @{ path = $relative; sha256 = (Get-DsrFileEvidence $manifest).sha256;
        requested_version = $version; engine = $engine }
}

function Test-DsrBunCompilerEngine {
    param([string]$Executable, [string]$Engine, [string]$Directory, [string]$Log,
        [int]$Timeout, $Environment, [int]$FailureCode = 3)
    if (-not $Engine) { return $true }
    $probeEnvironment = @{}
    foreach ($name in $Environment.Keys) { $probeEnvironment[$name] = $Environment[$name] }
    $probeEnvironment.DSR_INSTALLER_BUN_ENGINE = $Engine
    # The manifest contributes only environment data, never JavaScript source.
    $program = 'if (typeof Bun.semver?.satisfies !== "function") console.log("unsupported"); else console.log(Bun.semver.satisfies(Bun.version, process.env.DSR_INSTALLER_BUN_ENGINE) ? "true" : "false");'
    $answer = (Invoke-DsrSourceCommand $Executable @('--eval', $program) $Directory $Log $Timeout $probeEnvironment -FailureCode $FailureCode -Capture).Trim()
    if ($answer -cnotin @('true', 'false')) {
        Stop-DsrInstall 'Bun cannot validate engines.bun; select a supported exact packageManager pin' $FailureCode
    }
    return $answer -ceq 'true'
}

function Select-DsrBunBootstrapDistribution {
    param([string]$Checksums, [string]$Version, [string]$Platform)
    if (-not (Test-DsrBunReleaseVersion $Version) -or $Platform -cnotin @('windows/amd64', 'windows/arm64')) {
        Stop-DsrInstall 'Unsupported private Bun version or Windows platform' 4
    }
    $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $inventory = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
    foreach ($line in $Checksums.Split([char]10)) {
        $row = $line.TrimEnd([char]13)
        if (-not $row) { continue }
        if ($inventory.Count -ge 1024 -or $row -cnotmatch '^([0-9a-fA-F]{64}) [ *]([A-Za-z0-9][A-Za-z0-9._+\-]{0,239})$') {
            Stop-DsrInstall 'Malformed official Bun checksum inventory' 7
        }
        $hash = $Matches[1].ToLowerInvariant()
        $name = $Matches[2]
        if (-not $names.Add($name)) { Stop-DsrInstall 'Duplicate official Bun checksum entry' 7 }
        $inventory.Add($name, $hash)
    }
    $root = if ($Platform -ceq 'windows/arm64') { 'bun-windows-aarch64' } else { 'bun-windows-x64' }
    if ($Platform -ceq 'windows/amd64' -and $inventory.ContainsKey($root + '-baseline.zip')) { $root += '-baseline' }
    $filename = $root + '.zip'
    if (-not $inventory.ContainsKey($filename)) { Stop-DsrInstall 'Official Bun checksums do not select this Windows distribution' 7 }
    return @{ version = $Version; filename = $filename; archive_root = $root; sha256 = $inventory[$filename];
        url = 'https://github.com/oven-sh/bun/releases/download/bun-v' + $Version + '/' + $filename }
}

function Select-DsrBunSourceCompiler {
    param([string]$Installed, $Requirement, [string]$Platform, [string]$Work, [string]$Logs, [int]$Timeout,
        [switch]$InstallToolchain)
    if ($Platform -cnotin @('windows/amd64', 'windows/arm64')) { Stop-DsrInstall 'Private Bun supports Windows x64 and ARM64' 4 }
    $environment = @{ NODE_OPTIONS = $null; BUN_OPTIONS = $null }
    if ($Installed) {
        try {
            $observed = (Invoke-DsrSourceCommand $Installed @('--version') $Work ([IO.Path]::Combine($Logs, 'bun-installed')) `
                $Timeout $environment -FailureCode 3 -Capture).Trim()
            if ((Test-DsrBunReleaseVersion $observed) -and
                (-not $Requirement.requested_version -or $observed -ceq $Requirement.requested_version) -and
                (Test-DsrBunCompilerEngine $Installed $Requirement.engine $Work ([IO.Path]::Combine($Logs, 'bun-installed-engine')) $Timeout $environment)) {
                return @{ executable = $Installed; environment = $environment; receipt = $null }
            }
        } catch {
            if (-not $_.Exception.Data.Contains('DsrExitCode') -or $_.Exception.Data['DsrExitCode'] -ne 3) { throw }
        }
    }
    if (-not $InstallToolchain) {
        Stop-DsrInstall 'Installed Bun cannot satisfy the committed packageManager or engines.bun requirements; use -InstallToolchain to permit a private compiler' 3
    }
    $private = New-DsrPrivateDirectory ([IO.Path]::Combine($Work, 'toolchain'))
    $version = $Requirement.requested_version
    if (-not $version -and $Requirement.engine) {
        $version = Select-DsrBunCompatibleRelease $Requirement.engine $private $Timeout
    } elseif (-not $version) {
        $metadata = [IO.Path]::Combine($private, 'bun-release.json')
        Invoke-DsrToolchainDownload 'bun' 'https://api.github.com/repos/oven-sh/bun/releases/latest' $metadata 8388608 $Timeout
        $release = ConvertFrom-DsrJson (Read-DsrTextFile $metadata)
        if ($release -isnot [Collections.IDictionary] -or -not $release.Contains('tag_name') -or $release.tag_name -isnot [string] -or
            -not $release.tag_name.StartsWith('bun-v', [StringComparison]::Ordinal) -or
            -not (Test-DsrBunReleaseVersion ($release.tag_name.Substring(5))) -or
            -not $release.Contains('draft') -or $release.draft -isnot [bool] -or $release.draft -or
            -not $release.Contains('prerelease') -or $release.prerelease -isnot [bool] -or $release.prerelease) {
            Stop-DsrInstall 'Latest Bun metadata must identify one published stable release' 7
        }
        $version = $release.tag_name.Substring(5)
    }
    Write-DsrInstallLog ('Preparing a private Windows Bun compiler for ' + $version)
    $checksumsUrl = 'https://github.com/oven-sh/bun/releases/download/bun-v' + $version + '/SHASUMS256.txt'
    $checksums = [IO.Path]::Combine($private, 'SHASUMS256.txt')
    Invoke-DsrToolchainDownload 'bun' $checksumsUrl $checksums 1048576 $Timeout
    $distribution = Select-DsrBunBootstrapDistribution (Read-DsrTextFile $checksums 1048576) $version $Platform
    $archive = [IO.Path]::Combine($private, $distribution.filename)
    Invoke-DsrToolchainDownload 'bun' $distribution.url $archive 268435456 $Timeout
    $archiveSize = [IO.FileInfo]::new((Get-DsrPlainPath $archive -File)).Length
    $compiler = Expand-DsrToolchainArchive $archive $private $Timeout $distribution.sha256 $archiveSize $distribution.archive_root 'bun.exe'
    Assert-DsrPeMachine $compiler $Platform
    $environment.BUN_INSTALL = New-DsrPrivateDirectory ([IO.Path]::Combine($private, 'bun'))
    $environment.BUN_INSTALL_CACHE_DIR = New-DsrPrivateDirectory ([IO.Path]::Combine($environment.BUN_INSTALL, 'cache'))
    $environment.PATH = [IO.Path]::GetDirectoryName($compiler) + [IO.Path]::PathSeparator + [Environment]::GetEnvironmentVariable('PATH')
    $observed = (Invoke-DsrSourceCommand $compiler @('--version') $Work ([IO.Path]::Combine($Logs, 'bun-bootstrap')) `
        $Timeout $environment -Capture).Trim()
    if ($observed -cne $version) { Stop-DsrInstall 'Verified Bun distribution returned an unexpected compiler identity' 7 }
    if (-not (Test-DsrBunCompilerEngine $compiler $Requirement.engine $Work ([IO.Path]::Combine($Logs, 'bun-bootstrap-engine')) `
        $Timeout $environment -FailureCode 7)) {
        Stop-DsrInstall 'Selected Bun does not satisfy engines.bun; commit an exact compatible packageManager bun@X.Y.Z pin' 7
    }
    $receipt = @{ schema_version = 1; method = 'isolated-bootstrap'; language = 'bun'; platform = $Platform;
        version = $version; observed_version = $observed; requirements = $Requirement;
        url = $distribution.url; sha256 = $distribution.sha256; size_bytes = $archiveSize;
        checksums_url = $checksumsUrl; checksums_sha256 = (Get-DsrFileEvidence $checksums).sha256;
        executable_sha256 = (Get-DsrFileEvidence $compiler).sha256 }
    return @{ executable = $compiler; environment = $environment; receipt = $receipt }
}

function Build-DsrSourceFamily {
    param($Policy, $Selection, [string]$Platform, [string]$Reference, [string]$Work, [int]$Timeout, [switch]$InstallToolchain)
    Assert-DsrSourcePolicy $Policy.source
    if ($InstallToolchain -and $Policy.source.language -cnotin @('rust', 'go', 'bun', 'typescript')) {
        Stop-DsrInstall '-InstallToolchain supports Rust, Go, Bun and TypeScript source builds only' 4
    }
    if ($Reference -cnotmatch '^(HEAD|[0-9a-fA-F]{40}|[0-9a-fA-F]{64}|refs/(heads|tags)/[A-Za-z0-9][A-Za-z0-9._/+\-]*)$' -or
        $Reference.Contains('..') -or $Reference.EndsWith('/') -or $Reference.EndsWith('.')) {
        Stop-DsrInstall 'Use HEAD, a full commit SHA, refs/heads/BRANCH or refs/tags/TAG for -SourceRef'
    }
    $git = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $compilerName = switch ($Policy.source.language) {
        'rust' { 'cargo' }
        'go' { 'go' }
        default { 'bun' }
    }
    $compilerTool = Get-Command $compilerName -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $rustc = if ($Policy.source.language -ceq 'rust') { Get-Command rustc -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1 } else { $null }
    if ($null -eq $git -or (-not $InstallToolchain -and
        ($null -eq $compilerTool -or ($Policy.source.language -ceq 'rust' -and $null -eq $rustc)))) {
        Stop-DsrInstall ('Source installation requires existing Git and ' + $compilerName + ' tools; no toolchain is installed automatically') 3
    }
    $logs = New-DsrPrivateDirectory ([IO.Path]::Combine($Work, 'logs'))
    $source = New-DsrPrivateDirectory ([IO.Path]::Combine($Work, 'source'))
    $output = New-DsrPrivateDirectory ([IO.Path]::Combine($Work, 'output'))
    $graph = @{ git = $git.Source; root = $source; logs = $logs; timeout = $Timeout; clock = [Diagnostics.Stopwatch]::StartNew();
        nodes = [Collections.Generic.List[object]]::new(); files = [Collections.Generic.List[string]]::new(); entry_count = 0;
        materializations = [Collections.Generic.List[object]]::new() }
    $rootRepository = Add-DsrSourceRepository $graph $Policy.repo $Reference $source
    $commit = $rootRepository.source_commit
    $graph.files.Sort([StringComparer]::Ordinal)
    $files = $graph.files.ToArray()
    Assert-DsrSourceMaterializations $graph
    Assert-DsrSourceGraph $graph 'initial'
    $sourceEvidence = Get-DsrSourceTreeEvidence $source $files $graph.materializations.ToArray()
    $buildRoot = if ($Policy.source.subdir -ceq '.') { $source } else { [IO.Path]::Combine($source, $Policy.source.subdir) }
    $buildRoot = Get-DsrPlainPath $buildRoot -Directory
    $primary = $Policy.binary_name
    if (-not $primary.EndsWith('.exe', [StringComparison]::OrdinalIgnoreCase)) { $primary += '.exe' }
    if ($Policy.source.language -ceq 'go') {
        [string[]]$goTags = @()
        if ($Policy.source.Contains('go_tags')) { $goTags = @($Policy.source.go_tags) }
        [string[]]$goTagArguments = @()
        if ($goTags.Count -gt 0) { $goTagArguments = @('-tags', [string]::Join(',', $goTags)) }
        [string[]]$goLinkerFlags = @()
        if ($Policy.source.Contains('go_ldflags')) { $goLinkerFlags = @($Policy.source.go_ldflags) }
        [string[]]$resolvedLinkerFlags = @(Resolve-DsrGoLinkerFlags $goLinkerFlags $Reference $commit)
        [string[]]$goLinkerArguments = @()
        if ($resolvedLinkerFlags.Count -gt 0) { $goLinkerArguments = @('-ldflags', [string]::Join(' ', $resolvedLinkerFlags)) }
        $entries = @()
        foreach ($name in $Selection.binaries) {
            $entry = ''
            $isPrimary = $name.Equals($primary, [StringComparison]::OrdinalIgnoreCase)
            if ($isPrimary) { $entry = $Policy.source.entry }
            if (-not $entry -and $Policy.source.Contains('go_packages')) {
                $key = $name.Substring(0, $name.Length - 4)
                $mapped = $Policy.source.go_packages.packages[$key]
                if (-not $mapped -and $isPrimary) { $mapped = $Policy.source.go_packages.main }
                if ($mapped) {
                    $entry = if ($mapped -ceq '.') { '.' } else { $mapped.Substring(2) }
                    $subdir = $Policy.source.subdir
                    if ($subdir -cne '.') {
                        if ($entry -ceq $subdir) { $entry = '.' }
                        elseif ($entry.StartsWith($subdir + '/', [StringComparison]::Ordinal)) { $entry = $entry.Substring($subdir.Length + 1) }
                        else { Stop-DsrInstall ('Go package is outside source_subdir: ' + $mapped) 4 }
                    }
                }
            }
            if (-not $entry) {
                $entry = 'cmd/' + $name.Substring(0, $name.Length - 4)
                $candidate = Get-DsrPlainPath ([IO.Path]::Combine($buildRoot, $entry))
                if ($isPrimary -and -not [IO.Directory]::Exists($candidate) -and -not [IO.File]::Exists($candidate)) { $entry = '.' }
            }
            if (-not (Test-DsrSourceRelativePath $entry -Root)) { Stop-DsrInstall 'Unsafe Go source entry selection' }
            $entryPath = if ($entry -ceq '.') { $buildRoot } else { [IO.Path]::Combine($buildRoot, $entry) }
            $null = Get-DsrPlainPath $entryPath -Directory
            $entries += $entry
        }
        $environment = Get-DsrSourceGitEnvironment $Policy.repo
        $environment.GOENV = 'off'
        $environment.GOWORK = 'off'
        $environment.GOTOOLCHAIN = 'local'
        $environment.GOFLAGS = ''
        $environment.GO111MODULE = 'on'
        $environment.GOOS = 'windows'
        $environment.GOARCH = $Platform.Substring('windows/'.Length)
        $compilerPath = if ($null -ne $compilerTool) { $compilerTool.Source } else { '' }
        # GOTOOLCHAIN=local blocks implicit compiler downloads. Admit the
        # controlling committed module/workspace requirements explicitly on
        # every build; consent only permits a private replacement.
        $requirement = Get-DsrGoBootstrapRequirement $source $buildRoot $files
        $toolchain = Select-DsrGoSourceCompiler $compilerPath $requirement $Platform $Work $logs $Timeout `
            -InstallToolchain:$InstallToolchain
        $compilerPath = $toolchain.executable
        foreach ($name in $toolchain.environment.Keys) { $environment[$name] = $toolchain.environment[$name] }
        $goBase = @{ Executable = $compilerPath; Directory = $buildRoot; Timeout = $Timeout; Environment = $environment }
        $compiler = (Invoke-DsrSourceCommand $compilerPath @('version') $buildRoot ([IO.Path]::Combine($logs, 'compiler')) $Timeout $environment -Capture).Trim()
        if (-not $compiler -or $compiler.Length -gt 4096) { Stop-DsrInstall 'Invalid installed Go compiler identity' 6 }
        $goContext = Get-DsrGoSourceContext $source $buildRoot $files $goBase $logs
        $environment.GOWORK = $goContext.workspace
        $moduleMode = $goContext.module_mode
        for ($index = 0; $index -lt $entries.Count; $index++) {
            $goArguments = @('list', ('-mod=' + $moduleMode)) + $goTagArguments + @('-f', '{{.Name}}', ('./' + $entries[$index]))
            $provider = (Invoke-DsrSourceCommand @goBase -Arguments $goArguments -Log ([IO.Path]::Combine($logs, ('package-' + $index))) -Capture).Trim()
            if ($provider -cne 'main') { Stop-DsrInstall ('Requested Go package is not one executable: ' + $Selection.binaries[$index]) 6 }
        }
        for ($index = 0; $index -lt $entries.Count; $index++) {
            $target = [IO.Path]::Combine($output, $Selection.binaries[$index])
            $goArguments = @('build', ('-mod=' + $moduleMode)) + $goTagArguments + $goLinkerArguments + @('-trimpath', '-o', $target, ('./' + $entries[$index]))
            $null = Invoke-DsrSourceCommand @goBase -Arguments $goArguments -Log ([IO.Path]::Combine($logs, ('build-' + $index)))
        }
        $sourceEntries = @()
        for ($index = 0; $index -lt $Selection.binaries.Count; $index++) {
            $sourceEntries += @{ name = $Selection.binaries[$index]; entry = $entries[$index] }
        }
        $compilerDetails = @{ compiler = $compiler; go_tags = @($goTags); go_target = @{ os = 'windows'; arch = $environment.GOARCH };
            source_entry = $Policy.source.entry; source_entries = @($sourceEntries) }
        if ($goLinkerFlags.Count -gt 0) {
            $compilerDetails.go_ldflags = @($goLinkerFlags)
            $compilerDetails.go_resolved_ldflags = @($resolvedLinkerFlags)
        }
        if ($null -ne $toolchain -and $null -ne $toolchain.receipt) { $compilerDetails.toolchain = $toolchain.receipt }
        if ($null -ne $goContext.receipt) { $compilerDetails.go_workspace = $goContext.receipt }
        if ($goContext.Contains('module_receipt')) { $compilerDetails.go_module = $goContext.module_receipt }
    } elseif ($Policy.source.language -ceq 'rust') {
        $cargoPath = if ($null -ne $compilerTool) { $compilerTool.Source } else { '' }
        $rustcPath = if ($null -ne $rustc) { $rustc.Source } else { '' }
        $compilerDetails = Build-DsrRustSourceOutputs $Policy $Selection $Platform $source $files $buildRoot $output $logs $Work $Timeout $cargoPath $rustcPath -InstallToolchain:$InstallToolchain
    } else {
        $compilerPath = if ($null -ne $compilerTool) { $compilerTool.Source } else { '' }
        $compilerDetails = Build-DsrBunSourceOutputs $Policy $Selection $Platform $source $files $buildRoot $output $logs $Timeout $compilerPath $Work -InstallToolchain:$InstallToolchain
    }
    Assert-DsrSourceGraph $graph 'final'
    Assert-DsrSourceMaterializations $graph
    if ((Get-DsrSourceTreeEvidence $source $files $graph.materializations.ToArray()) -cne $sourceEvidence) {
        Stop-DsrInstall 'Source compilation changed the pinned tracked inputs' 7
    }
    $rows = @()
    $expected = @{}
    foreach ($name in $Selection.binaries) {
        $path = Get-DsrPlainPath ([IO.Path]::Combine($output, $name)) -File
        Assert-DsrPeMachine $path $Platform
        $evidence = Get-DsrFileEvidence $path
        $expected[$name] = $evidence
        $rows += @{ name = $name; sha256 = $evidence.sha256; size_bytes = $evidence.size_bytes }
    }
    $primaryRow = @($rows | Where-Object { $_.name.Equals($primary, [StringComparison]::OrdinalIgnoreCase) })[0]
    $receipt = @{ schema_version = 1; method = 'source'; repository = $Policy.repo; requested_ref = $Reference;
        source_commit = $commit; source_tree_sha256 = $sourceEvidence; language = $Policy.source.language;
        platform = $Platform;
        release_target_triple = $Selection.target_triple; source_subdir = $Policy.source.subdir;
        binaries = @($rows); sha256 = $primaryRow.sha256; size_bytes = $primaryRow.size_bytes; signed_release = $false }
    if ($graph.nodes.Count -gt 1) {
        $receipt.submodules = @($graph.nodes | Where-Object { $_.path } | ForEach-Object {
            @{ path = $_.path; repository = $_.repository; source_commit = $_.source_commit }
        })
    }
    if ($graph.materializations.Count -gt 0) {
        $receipt.materialized_symlinks = @($graph.materializations | ForEach-Object {
            @{ path = $_.path; git_blob = $_.git_blob; link_target = $_.link_target;
                referent_path = $_.referent_path; referent_git_blob = $_.referent_git_blob;
                sha256 = $_.sha256; size_bytes = $_.size_bytes }
        })
    }
    foreach ($key in $compilerDetails.Keys) { $receipt[$key] = $compilerDetails[$key] }
    Write-DsrNewTextFile ([IO.Path]::Combine($Work, 'source-receipt.json')) ($receipt | ConvertTo-Json -Depth 8 -Compress)
    return @{ directory = $output; receipt = $receipt; expected = $expected }
}
