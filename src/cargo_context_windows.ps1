# One literal CMD context for strict native Windows Cargo metadata and builds.
# Functions only: the coordinator stages this beside cargo_cache_windows.ps1.
# The command and Cargo configuration grammars are deliberately bounded. Tool
# identities are measured in this context, never in the coordinator's shell.

function Split-DsrCargoLiteralCommand {
    param([Parameter(Mandatory=$true)][string]$Command)
    # Percent expansion happens even inside quotes. Disallow shell constructs
    # everywhere, including quoted values, rather than guess their CMD meaning.
    if (-not $Command.Trim() -or $Command -match '[\x00-\x1f\x7f%!^&|<>()]') {
        throw 'Strict Windows Cargo commands must contain only literal foreground arguments'
    }
    $tokens = New-Object 'System.Collections.Generic.List[object]'
    $position = 0
    while ($position -lt $Command.Length) {
        while ($position -lt $Command.Length -and $Command[$position] -eq ' ') { $position++ }
        if ($position -eq $Command.Length) { break }
        $start = $position
        if ($Command[$position] -eq '"') {
            $position++; $valueStart = $position
            while ($position -lt $Command.Length -and $Command[$position] -ne '"') { $position++ }
            if ($position -eq $Command.Length) { throw 'Unclosed quote in Windows Cargo command' }
            $value = $Command.Substring($valueStart, $position - $valueStart)
            # A backslash before a closing quote has CRT escape semantics; the
            # bounded grammar does not interpret CRT escape/concatenation rules.
            if (-not $value -or $value.EndsWith('\')) { throw 'Ambiguous quoted Windows Cargo argument' }
            $position++
            if ($position -lt $Command.Length -and $Command[$position] -ne ' ') {
                throw 'Windows Cargo quotes must enclose an entire argument'
            }
        } else {
            while ($position -lt $Command.Length -and $Command[$position] -ne ' ') {
                if ($Command[$position] -eq '"') { throw 'Windows Cargo quotes must enclose an entire argument' }
                $position++
            }
            $value = $Command.Substring($start, $position - $start)
        }
        $tokens.Add([pscustomobject]@{Value=$value; Raw=$Command.Substring($start, $position - $start)})
    }
    return $tokens.ToArray()
}

function ConvertTo-DsrCargoLiteralArgument {
    param([Parameter(Mandatory=$true)][string]$Value)
    if (-not $Value -or $Value -match '[\x00-\x1f\x7f"%!^&|<>()]' -or $Value.EndsWith('\')) {
        throw 'Value cannot be represented as a literal Windows Cargo argument'
    }
    return '"' + $Value + '"'
}

function Test-DsrCargoNativeEnvironmentName {
    param([string]$Name)
    # Parity with the coordinator's shared native-C list and Rust SDK family.
    # PowerShell/Windows environment names are case-insensitive; observations
    # use uppercase keys so a differently cased recipe cannot escape identity.
    return $Name -match '^(CPATH|C_INCLUDE_PATH|CPLUS_INCLUDE_PATH|OBJC_INCLUDE_PATH|LIBRARY_PATH|COMPILER_PATH|GCC_EXEC_PREFIX|DSR_RUST_ENV_POLICY)$' -or
        $Name -match '^(OPENSSL_|.+_OPENSSL_|PKG_CONFIG($|_)|(HOST|TARGET)_PKG_CONFIG($|_)|.+_NO_PKG_CONFIG$|LIBCLANG_PATH$)'
}

function Test-DsrCargoSanitizedEnvironmentName {
    param([string]$Name)
    return $Name -match '^(CARGO_|RUST|XWIN_|GIT_)' -or
        $Name -match '^DSR_RELEASE_GIT_(SHA|REF)$' -or
        $Name -match '^(LINK|_LINK_)$' -or
        $Name -match '^(CC|CXX|CPP|AR|RANLIB|LD|NM|OBJCOPY|STRIP|CFLAGS|CXXFLAGS|CPPFLAGS|LDFLAGS|BINDGEN_EXTRA_CLANG_ARGS|SDKROOT|MACOSX_DEPLOYMENT_TARGET|IPHONEOS_DEPLOYMENT_TARGET|INCLUDE|LIB|LIBPATH)(_|$)' -or
        $Name -match '_(CC|CXX|AR|RANLIB|CFLAGS|CXXFLAGS|LDFLAGS)$' -or
        (Test-DsrCargoNativeEnvironmentName $Name)
}

function Test-DsrCargoContextEnvironmentName {
    param([string]$Name)
    return (Test-DsrCargoSanitizedEnvironmentName $Name) -or
        $Name -match '^(PATH|PATHEXT|COMSPEC|SYSTEMROOT|WINDIR|USERPROFILE|HOMEDRIVE|HOMEPATH|TEMP|TMP|NoDefaultCurrentDirectoryInExePath|RCH_DISABLED|RCH_CARGO_WRAPPER_BYPASS|RCH_CARGO_WRAPPER_ORIGIN|PROCESSOR_ARCHITECTURE|PROCESSOR_ARCHITEW6432)$' -or
        $Name -match '^(VC|VS|WINDOWSSDK|UNIVERSALCRT|UCRT|FRAMEWORK|EXTENSIONSDK|VISUALSTUDIO|DEVENV|NETFXSDK|PROGRAMFILES)'
}

function Get-DsrCargoCmdPath {
    param($Environment)
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
        throw 'The Windows Cargo CMD launcher requires native Windows'
    }
    $cmdPath = Get-DsrCacheFullPath ([IO.Path]::Combine([Environment]::SystemDirectory, 'cmd.exe'))
    if ($Environment.ContainsKey('COMSPEC') -and $Environment['COMSPEC']) {
        $selected = Get-DsrCacheFullPath $Environment['COMSPEC']
        if (-not [StringComparer]::OrdinalIgnoreCase.Equals($selected, $cmdPath)) {
            throw 'Strict Windows Cargo requires the system cmd.exe as COMSPEC'
        }
    }
    return $cmdPath
}

function Get-DsrCargoContextSelection {
    param([string]$BuildCommand, [string]$SourceRoot, $Environment, [string]$ExpectedTarget='')
    $tokens = @(Split-DsrCargoLiteralCommand $BuildCommand)
    if ($tokens.Count -lt 2 -or $tokens[0].Value -notmatch '(?i)(^|[\\/])cargo(?:\.(?:exe|cmd|bat))?$') {
        throw 'Strict Windows Rust builds require a direct literal Cargo command'
    }
    $executable = $tokens[0].Value
    if ($executable.Contains(':') -and $executable -notmatch '^[A-Za-z]:[\\/][^:]+$') {
        throw 'Drive-relative, device, and alternate-stream Cargo selectors are forbidden'
    }
    if ($executable.StartsWith('\\') -or $executable.StartsWith('//')) {
        throw 'UNC and device Cargo selectors are forbidden'
    }
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -and
        [IO.Path]::IsPathRooted($executable) -and $executable -notmatch '^[A-Za-z]:[\\/]') {
        throw 'Rooted Cargo selectors must include their drive'
    }
    $prefix = $tokens[0].Raw; $toolchain = ''; $index = 1
    if ($tokens[$index].Value.StartsWith('+')) {
        if ($tokens[$index].Value -cnotmatch '^\+[A-Za-z0-9][A-Za-z0-9_.-]*$') {
            throw 'Cargo toolchain selection must be a literal rustup toolchain name'
        }
        $toolchain = $tokens[$index].Value.Substring(1)
        $prefix += ' ' + $tokens[$index].Raw; $index++
    }
    if ($index -ge $tokens.Count -or $tokens[$index].Value -cnotin @('build','rustc')) {
        throw 'Strict Windows Cargo supports built-in build and rustc commands only'
    }
    $index++; $target = ''; $manifest = Join-Path $SourceRoot 'Cargo.toml'
    $sawTarget = $false; $sawManifest = $false; $sawTargetDirectory = $false
    $buildTokens = @($tokens | ForEach-Object { $_.Raw })
    # These options consume a separate value. Recognizing them prevents values
    # such as --target from being misread as a selector in malformed commands.
    $valueOptions = @('--package','-p','--exclude','--bin','--example','--test','--bench',
        '--profile','--jobs','-j','--features','-F','--target-dir','--message-format','--color')
    $switchOptions = @('--lib','--bins','--examples','--tests','--benches','--all-targets',
        '--workspace','--all','--release','-r','--all-features','--no-default-features',
        '--locked','--offline','--frozen','--verbose','-v','-vv','--quiet','-q','--timings',
        '--keep-going','--ignore-rust-version','--future-incompat-report')
    while ($index -lt $tokens.Count) {
        $optionIndex = $index
        $argument = $tokens[$index].Value; $index++
        if ($argument -ceq '--' -or $argument -cmatch '^(-C|-Z|--config(?:=|$))') {
            throw 'Cargo context overrides and rustc argument tails are not supported by strict Windows builds'
        }
        $option = $argument; $value = $null
        if ($argument.Contains('=')) {
            $split = $argument.IndexOf('='); $option = $argument.Substring(0,$split); $value = $argument.Substring($split+1)
        }
        if ($option -cin @('--target','--manifest-path') -or $option -cin $valueOptions) {
            if ($null -eq $value) {
                if ($index -ge $tokens.Count -or $tokens[$index].Value.StartsWith('-')) {
                    throw 'Cargo build option is missing its literal value'
                }
                $value = $tokens[$index].Value; $index++
            }
            if (-not $value) { throw 'Cargo build option has an empty value' }
            if ($option -ceq '--target') {
                if ($sawTarget -or $value -cnotmatch '^[A-Za-z0-9_]+(?:-[A-Za-z0-9_]+){2,}$') {
                    throw 'Strict Windows Cargo requires one literal target triple'
                }
                $target = $value; $sawTarget = $true
            } elseif ($option -ceq '--target-dir') {
                if ($sawTargetDirectory) { throw 'Repeated Cargo target-directory selectors are forbidden' }
                if (-not $Environment.ContainsKey('CARGO_TARGET_DIR') -or
                    -not $Environment['CARGO_TARGET_DIR']) {
                    throw 'Cargo output redirection requires the admitted private target directory'
                }
                $directory = $Environment['CARGO_TARGET_DIR']
                if (-not [IO.Path]::IsPathRooted($directory) -or
                    ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -and
                        $directory -notmatch '^[A-Za-z]:[\\/][^:]+$')) {
                    throw 'The admitted Cargo target directory must be an absolute native path'
                }
                # CLI selection overrides CARGO_TARGET_DIR. Bind the actual
                # compiler argument to the allocated attempt, retaining the
                # original recipe separately in the context fingerprint.
                if ($argument.Contains('=')) {
                    $buildTokens[$optionIndex] = ConvertTo-DsrCargoLiteralArgument ('--target-dir=' + $directory)
                } else {
                    $buildTokens[$index - 1] = ConvertTo-DsrCargoLiteralArgument $directory
                }
                $sawTargetDirectory = $true
            } elseif ($option -ceq '--manifest-path') {
                if ($sawManifest) { throw 'Repeated Cargo manifest selectors are forbidden' }
                if ($value.Contains(':') -and $value -notmatch '^[A-Za-z]:[\\/][^:]+$') {
                    throw 'Ambiguous Cargo manifest path'
                }
                if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -and
                    [IO.Path]::IsPathRooted($value) -and $value -notmatch '^[A-Za-z]:[\\/]') {
                    throw 'Cargo manifest selectors must include their drive when rooted'
                }
                $candidate = if ([IO.Path]::IsPathRooted($value)) { $value } else { Join-Path $SourceRoot $value }
                if (-not [StringComparer]::OrdinalIgnoreCase.Equals([IO.Path]::GetFullPath($candidate), [IO.Path]::GetFullPath($manifest))) {
                    throw 'Strict Windows Cargo must use the admitted source root manifest'
                }
                if (-not [StringComparer]::Ordinal.Equals([IO.Path]::GetFullPath($candidate), [IO.Path]::GetFullPath($manifest))) {
                    # NTFS can enable case sensitivity per directory. A
                    # spelling alias must designate both the same directory
                    # and the same file; a hardlinked manifest elsewhere can
                    # still select different src files and relative crates.
                    $candidatePath=Get-DsrCacheFullPath ([IO.Path]::GetFullPath($candidate))
                    $manifestPath=Get-DsrCacheFullPath ([IO.Path]::GetFullPath($manifest))
                    $candidateGuards=@(); $manifestGuards=@(); $candidateEntry=$null; $manifestEntry=$null
                    try {
                        $candidateGuards=Open-DsrCachePathGuard (([IO.Path]::GetDirectoryName($candidatePath)).Replace('\','/'))
                        $manifestGuards=Open-DsrCachePathGuard (([IO.Path]::GetDirectoryName($manifestPath)).Replace('\','/'))
                        $candidateEntry=Open-DsrCacheEntry $candidatePath; $manifestEntry=Open-DsrCacheEntry $manifestPath
                        if ($candidateGuards[$candidateGuards.Count-1].FileId -cne $manifestGuards[$manifestGuards.Count-1].FileId -or
                            $candidateEntry.FileId -cne $manifestEntry.FileId) {
                            throw 'Strict Windows Cargo must use the admitted physical source root manifest'
                        }
                    } finally {
                        if ($null -ne $candidateEntry) { $candidateEntry.Dispose() }; if ($null -ne $manifestEntry) { $manifestEntry.Dispose() }
                        foreach ($guard in $candidateGuards) { $guard.Dispose() }; foreach ($guard in $manifestGuards) { $guard.Dispose() }
                    }
                }
                $sawManifest = $true
            }
        } elseif ($argument -cin $switchOptions) {
            continue
        } elseif ($argument -cmatch '^(-p|-j|-F)[^-].*$' -or $argument -cmatch '^--timings=(html|json)(,(html|json))*$') {
            continue
        } else {
            throw 'Unsupported Cargo build argument in strict Windows literal command'
        }
    }
    if (-not $target -and $Environment.ContainsKey('CARGO_BUILD_TARGET')) { $target = $Environment['CARGO_BUILD_TARGET'] }
    if ($target -and $target -cnotmatch '^[A-Za-z0-9_]+(?:-[A-Za-z0-9_]+){2,}$') {
        throw 'Strict Windows Cargo requires a literal environment target triple'
    }
    if ($ExpectedTarget -and $ExpectedTarget -cnotmatch '^[A-Za-z0-9_]+(?:-[A-Za-z0-9_]+){2,}$') { throw 'Invalid expected Cargo target' }
    if ($target -and $ExpectedTarget -and $target -cne $ExpectedTarget) { throw 'Cargo command target disagrees with the selected native variant' }
    if ($sawTargetDirectory -and $Environment.ContainsKey('CARGO_BUILD_TARGET') -and
        $Environment['CARGO_BUILD_TARGET'] -and $target -cne $Environment['CARGO_BUILD_TARGET']) {
        throw 'Redirected Cargo command target disagrees with the admitted output target'
    }
    # No explicit target means a conservative unfiltered metadata closure. Do
    # not invent a TOML parser or mistake the host triple for build.target.
    $metadata = $prefix + ' metadata --locked --offline --all-features --format-version 1'
    if ($target) { $metadata += ' --filter-platform ' + (ConvertTo-DsrCargoLiteralArgument $target) }
    $metadata += ' --manifest-path ' + (ConvertTo-DsrCargoLiteralArgument $manifest)
    $effectiveBuild = if ($sawTargetDirectory) { $buildTokens -join ' ' } else { $BuildCommand }
    return @{CargoPrefix=$prefix; CargoProgram=$executable; Toolchain=$toolchain; Target=$target;
        MetadataCommand=$metadata; EffectiveBuildCommand=$effectiveBuild}
}

function ConvertTo-DsrCargoIsolatedBuildCommand {
    param([string]$BuildCommand, [string]$SourceRoot, $Environment)
    # Ordinary reviewed scripts keep their existing semantics. Only a direct
    # Cargo producer with an explicit selector opts into this bounded grammar;
    # its entire command must be literal, with no later output consumers.
    if ($BuildCommand -cnotmatch '(?:^|[\s"])--target-dir(?:[\s="]|$)') { return $BuildCommand }
    $first = [regex]::Match($BuildCommand, '^\s*(?:"([^"]+)"|([^\s"]+))(?:\s|$)')
    if (-not $first.Success) { return $BuildCommand }
    $program = if ($first.Groups[1].Success) { $first.Groups[1].Value } else { $first.Groups[2].Value }
    if ($program -notmatch '(?i)(^|[\\/])cargo(?:\.(?:exe|cmd|bat))?$') { return $BuildCommand }
    $selection = Get-DsrCargoContextSelection -BuildCommand $BuildCommand -SourceRoot $SourceRoot -Environment $Environment
    return $selection.EffectiveBuildCommand
}

function ConvertFrom-DsrCargoConfigString {
    param([string]$Value)
    if ($Value -cmatch "^'([^'\x00-\x1f]*)'$") { return $Matches[1] }
    if ($Value -cnotmatch '^"(?:[^"\\\x00-\x1f]|\\["\\bfnrt]|\\u[0-9A-Fa-f]{4})*"$') {
        throw 'Unsupported Cargo configuration string; use a single-line literal string'
    }
    return ConvertFrom-Json -InputObject $Value -ErrorAction Stop
}

function Test-DsrCargoNumericEnvironmentValue {
    param([string]$Name, $Value)
    if ($Value -isnot [string]) { return $false }
    if ($Name -ceq 'CARGO_INCREMENTAL') { return [string]::Equals($Value,'0',[StringComparison]::Ordinal) }
    return $Name -cin @('RUST_MIN_STACK','RUST_TEST_THREADS') -and $Value -cmatch '^[1-9][0-9]*\z'
}

function ConvertFrom-DsrCargoNumericEnvironment {
    param([string]$Name, [string]$Text)
    # Only these bounded runtime settings are exempt from the compiler-input
    # prohibition. Incremental compilation may only be disabled. Consume the
    # whole inline table; never evaluate TOML values
    # or allow an unknown attribute to hide environment/path indirection.
    if ($Name -cnotin @('RUST_MIN_STACK','RUST_TEST_THREADS','CARGO_INCREMENTAL')) { throw 'Unsupported Cargo configuration environment name' }
    $value=$null; $force=$false
    if ($Text.StartsWith('{')) {
        if (-not $Text.EndsWith('}')) { throw 'Unfinished Cargo numeric environment table' }
        $rest=$Text.Substring(1,$Text.Length-2).Trim()
        $attributes=New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
        while ($rest) {
            if ($rest -cnotmatch '^(value|force|relative)\s*=\s*("(?:[^"\\\x00-\x1f]|\\["\\bfnrt]|\\u[0-9A-Fa-f]{4})*"|''[^''\x00-\x1f]*''|true|false)\s*(,|$)') {
                throw 'Unsupported Cargo numeric environment table attribute or value'
            }
            $matched=$Matches[0]; $key=$Matches[1]; $literal=$Matches[2]; $separator=$Matches[3]
            if (-not $attributes.Add($key)) { throw 'Repeated Cargo numeric environment table attribute' }
            $rest=$rest.Substring($matched.Length).Trim()
            if ($separator -eq ',' -and -not $rest) { throw 'Trailing comma in Cargo numeric environment table' }
            if ($key -ceq 'value') {
                $value=ConvertFrom-DsrCargoConfigString $literal
            } else {
                if ($literal -cnotin @('true','false')) { throw 'Cargo numeric environment flags must be boolean' }
                if ($key -ceq 'force') { $force=$literal -ceq 'true' }
                elseif ($literal -ceq 'true') { throw 'Cargo numeric environment requires relative=false' }
            }
        }
    } else { $value=ConvertFrom-DsrCargoConfigString $Text }
    if (-not (Test-DsrCargoNumericEnvironmentValue -Name $Name -Value $value)) {
        if ($Name -ceq 'CARGO_INCREMENTAL') { throw 'Cargo CARGO_INCREMENTAL requires the string "0"' }
        throw 'Cargo numeric environment requires a positive-integer string'
    }
    return @{name=$Name; value=$value; force=$force}
}

function Read-DsrCargoCfgToken {
    param($State, [string]$Expected='')
    if ($State.Position -ge $State.Tokens.Count -or
        ($Expected -and $State.Tokens[$State.Position] -cne $Expected)) {
        throw ('Malformed Cargo cfg expression: ' + $State.Text)
    }
    $token=$State.Tokens[$State.Position]; $State.Position++
    return $token
}

function Read-DsrCargoCfgNode {
    param($State, [int]$Depth=0)
    if ($Depth -gt 32) { throw 'Cargo cfg expression exceeds the nesting bound' }
    $name=Read-DsrCargoCfgToken $State
    if ($name -cin @('all','any','not')) {
        $null=Read-DsrCargoCfgToken $State '('
        $children=New-Object 'System.Collections.Generic.List[object]'
        if ($State.Position -lt $State.Tokens.Count -and $State.Tokens[$State.Position] -cne ')') {
            while ($true) {
                $children.Add((Read-DsrCargoCfgNode $State ($Depth+1)))
                if ($State.Position -ge $State.Tokens.Count -or $State.Tokens[$State.Position] -cne ',') { break }
                if ($name -ceq 'not') { throw 'Cargo cfg not() does not accept a comma' }
                $null=Read-DsrCargoCfgToken $State ','
                if ($State.Position -lt $State.Tokens.Count -and $State.Tokens[$State.Position] -ceq ')') { break }
            }
        }
        $null=Read-DsrCargoCfgToken $State ')'
        if ($name -ceq 'not' -and $children.Count -ne 1) { throw 'Cargo cfg not() requires exactly one predicate' }
        return @{kind=$name; children=$children.ToArray()}
    }
    if ($State.Position -lt $State.Tokens.Count -and $State.Tokens[$State.Position] -ceq '=') {
        $null=Read-DsrCargoCfgToken $State '='
        $value=Read-DsrCargoCfgToken $State
        if ($name -cnotin @('target_arch','target_os','target_env','target_vendor','target_family',
                'target_endian','target_pointer_width','target_abi') -or
            $value.Length -lt 2 -or -not $value.StartsWith('"') -or -not $value.EndsWith('"')) {
            throw ('Unsupported Cargo cfg key/value predicate: ' + $State.Text)
        }
        return @{kind='atom'; name=$name; value=$value.Substring(1,$value.Length-2)}
    }
    if ($name -cnotin @('unix','windows')) { throw ('Unsupported Cargo cfg name: ' + $name) }
    return @{kind='atom'; name=$name; value=$null}
}

function ConvertFrom-DsrCargoCfgExpression {
    param([string]$Text)
    # Match the Unix observer's bounded cargo-platform grammar. Parsing visits
    # every branch before evaluation; inactive predicates cannot hide selectors
    # whose meaning depends on features, custom flags, profiles or build scripts.
    if ($Text.Length -gt 4096 -or -not $Text.StartsWith('cfg(') -or -not $Text.EndsWith(')')) {
        throw 'Unsupported Cargo cfg expression'
    }
    $tokens=New-Object 'System.Collections.Generic.List[string]'; $offset=0
    $pattern=[regex]::new('\G *([A-Za-z_][A-Za-z0-9_]*|"[^"\\\x00-\x1f]*"|[(),=])')
    while ($offset -lt $Text.Length) {
        $match=$pattern.Match($Text,$offset)
        if (-not $match.Success) { throw ('Unsupported token in Cargo cfg expression: ' + $Text) }
        $tokens.Add($match.Groups[1].Value); $offset+=$match.Length
        if ($tokens.Count -gt 512) { throw 'Cargo cfg expression exceeds the token bound' }
    }
    $state=[pscustomobject]@{Tokens=$tokens; Position=0; Text=$Text}
    $null=Read-DsrCargoCfgToken $state 'cfg'; $null=Read-DsrCargoCfgToken $state '('
    $expression=Read-DsrCargoCfgNode $state
    $null=Read-DsrCargoCfgToken $state ')'
    if ($state.Position -ne $tokens.Count) { throw ('Trailing input in Cargo cfg expression: ' + $Text) }
    return $expression
}

function Test-DsrCargoCfgExpression {
    param($Expression, $Facts)
    if ($Expression.kind -ceq 'atom') {
        $fact=$Expression.name
        if ($null -ne $Expression.value) { $fact+='="' + $Expression.value + '"' }
        return $Facts.Contains($fact)
    }
    $values=@(foreach ($child in $Expression.children) { Test-DsrCargoCfgExpression $child $Facts })
    if ($Expression.kind -ceq 'not') { return -not $values[0] }
    if ($Expression.kind -ceq 'all') { return $values -notcontains $false }
    return $values -contains $true
}

function ConvertFrom-DsrCargoTargetCfg {
    param([string]$Text)
    if (-not $Text -or [Text.Encoding]::UTF8.GetByteCount($Text) -gt 65536) {
        throw 'Rustc target cfg output is missing or exceeds the size bound'
    }
    $facts=New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    $reader=[IO.StringReader]::new($Text)
    try {
        while ($null -ne ($line=$reader.ReadLine())) {
            if ($line -cnotmatch '\A[A-Za-z_][A-Za-z0-9_]*(?:="[^"\\\x00-\x1f]*")?\z') {
                throw 'Malformed rustc target cfg output'
            }
            if (-not $facts.Add($line)) { throw 'Duplicate rustc target cfg output' }
        }
    } finally { $reader.Dispose() }
    foreach ($key in @('target_arch','target_os','target_env','target_vendor','target_endian','target_pointer_width')) {
        $count=0
        foreach ($fact in $facts) { if ($fact.StartsWith($key+'=',[StringComparison]::Ordinal)) { $count++ } }
        if ($count -ne 1) { throw ('Missing or ambiguous rustc target cfg: ' + $key) }
    }
    return ,$facts
}

function ConvertTo-DsrCargoFlagWords {
    param([AllowNull()][object]$Value)
    $words=New-Object 'System.Collections.Generic.List[string]'
    if ($Value -is [string]) {
        if ($Value.Contains([char]0)) { throw 'Cargo rustflags contain a NUL byte' }
        if ($Value.Trim()) { foreach ($word in [regex]::Split($Value.Trim(),'\s+')) { $words.Add($word) } }
    } elseif ($Value -is [array]) {
        foreach ($word in $Value) {
            if ($word -isnot [string] -or $word.Contains([char]0)) { throw 'Cargo rustflags must be strings without NUL bytes' }
            $words.Add($word)
        }
    } else { throw 'Cargo rustflags must be a string or an array of strings' }
    return ,$words.ToArray()
}

function ConvertFrom-DsrCargoEnvironmentFlags {
    param([string]$Name, [string]$Value)
    if ($Name -ieq 'CARGO_ENCODED_RUSTFLAGS') {
        if (-not $Value) { return ,[string[]]@() }
        return ,$Value.Split([char]31,[StringSplitOptions]::None)
    }
    if ($Name -ieq 'RUSTFLAGS') {
        if ($Value -match '[\x1c-\x1f]') { throw 'Unsupported control separator in Cargo RUSTFLAGS' }
        $words=New-Object 'System.Collections.Generic.List[string]'
        foreach ($word in $Value.Split(' ')) { if ($word.Trim()) { $words.Add($word.Trim()) } }
        return ,$words.ToArray()
    }
    return ,(ConvertTo-DsrCargoFlagWords $Value)
}

function Assert-DsrCargoRustFlags {
    param([AllowEmptyCollection()][string[]]$Words, [switch]$CfgScoped)
    # Keep the existing Windows executable-selection boundary, then validate
    # actual argument boundaries as well as the final concatenated cfg argv.
    if (($Words -join ' ') -match '(?i)(linker|link-self-contained|codegen-backend|gcc-ld|sysroot|--target|@)') {
        if (($Words -join ' ') -cmatch '(?:^|\s)(?:-C(?:\s+|=)?|--codegen(?:\s+|=))linker(?:=|\s|$)') {
            throw 'Rustflags can change executable selection; move the linker option to [target.<triple>] linker'
        }
        throw 'Rustflags can change executable selection; configure an explicit Cargo target linker and compiler'
    }
    for ($index=0; $index -lt $Words.Count; $index++) {
        $word=$Words[$index]
        if ($word.Contains([char]0) -or $word.StartsWith('@') -or $word -cmatch '^-[gOvVh]+[CZ]') {
            throw 'Rustflags response files, NUL bytes and clustered compiler selectors are not statically attested'
        }
        foreach ($selector in @(@{Short='-C'; Long='--codegen'; Forbidden='linker'},
                @{Short='-Z'; Long='--unstable-options'; Forbidden='codegen-backend'})) {
            $option=$null
            if ($word -ceq $selector.Short -or $word -ceq $selector.Long) {
                $option=if ($index+1 -lt $Words.Count) { $Words[$index+1] } else { '' }
            } elseif ($word.StartsWith($selector.Short,[StringComparison]::Ordinal) -and $word.Length -gt $selector.Short.Length) {
                $option=$word.Substring($selector.Short.Length)
            } elseif ($word.StartsWith($selector.Long+'=',[StringComparison]::Ordinal)) {
                $option=$word.Substring($selector.Long.Length+1)
            }
            if ($null -ne $option) {
                $key=([regex]::Split($option.Trim().TrimStart('='),'[=\s]'))[0]
                if ($key.Replace('_','-') -ceq $selector.Forbidden) {
                    if ($selector.Forbidden -ceq 'linker') { throw 'Rustflags compiler/linker overrides require explicit attested configuration; move the linker option to [target.<triple>] linker' }
                    throw 'Rustflags compiler/linker overrides require explicit attested configuration'
                }
            }
        }
        if ($CfgScoped -and ($word -cin @('--cfg','--target') -or $word.StartsWith('--cfg=') -or $word.StartsWith('--target='))) {
            throw 'Cfg-scoped Cargo selection cannot be combined with rustflags --cfg or --target'
        }
    }
}

function Get-DsrCargoTargetSettings {
    param($Config, [string]$Triple, $Environment, $Facts)
    $exact=if ($Config.target.ContainsKey($Triple)) { $Config.target[$Triple] } else { @{} }
    $selectors=New-Object 'System.Collections.Generic.List[string]'
    foreach ($selector in $Config.target.Keys) { $selectors.Add($selector) }
    $selectors.Sort([StringComparer]::Ordinal)
    $decisions=New-Object 'System.Collections.Generic.List[object]'
    $matchingSelectors=New-Object 'System.Collections.Generic.List[string]'
    $cfgFlags=New-Object 'System.Collections.Generic.List[string]'
    $cfgLinkers=New-Object 'System.Collections.Generic.List[object]'
    foreach ($selector in $selectors) {
        if (-not $selector.StartsWith('cfg(',[StringComparison]::Ordinal)) { continue }
        $values=$Config.target[$selector]
        $matched=Test-DsrCargoCfgExpression (ConvertFrom-DsrCargoCfgExpression $selector) $Facts
        $row=@{expression=$selector; matched=$matched}
        if ($values.ContainsKey('rustflags')) { $row.rustflags=ConvertTo-DsrCargoFlagWords $values.rustflags }
        if ($values.ContainsKey('linker')) { $row.linker=$values.linker }
        $decisions.Add($row)
        if (-not $matched) { continue }
        $matchingSelectors.Add($selector)
        if ($row.ContainsKey('rustflags')) { $cfgFlags.AddRange([string[]]$row.rustflags) }
        if ($row.ContainsKey('linker')) { $cfgLinkers.Add(@{expression=$selector; linker=$row.linker}) }
    }
    $variable='CARGO_TARGET_' + ($Triple.ToUpperInvariant() -replace '[^A-Z0-9]','_') + '_LINKER'
    if ($Environment.ContainsKey($variable) -and -not $Environment[$variable]) { throw 'An empty Cargo target linker is not statically attested' }
    $linker=''; $linkerSource=$null
    if ($Environment.ContainsKey($variable)) { $linker=$Environment[$variable]; $linkerSource=$variable }
    elseif ($exact.ContainsKey('linker')) { $linker=$exact.linker; $linkerSource='target.'+$Triple }
    if (-not $linker) {
        if ($cfgLinkers.Count -gt 1) { throw 'Multiple Cargo cfg linkers match the build target' }
        if ($cfgLinkers.Count -eq 1) { $linker=$cfgLinkers[0].linker; $linkerSource=$cfgLinkers[0].expression }
    }
    $targetFlags=New-Object 'System.Collections.Generic.List[string]'
    if ($exact.ContainsKey('rustflags')) { $targetFlags.AddRange([string[]](ConvertTo-DsrCargoFlagWords $exact.rustflags)) }
    $targetVariable=$variable.Substring(0,$variable.Length-6)+'RUSTFLAGS'
    if ($Environment.ContainsKey($targetVariable)) { $targetFlags.AddRange([string[]](ConvertTo-DsrCargoFlagWords $Environment[$targetVariable])) }
    $targetFlags.AddRange($cfgFlags)
    if ($Environment.ContainsKey('CARGO_ENCODED_RUSTFLAGS')) {
        $flags=ConvertFrom-DsrCargoEnvironmentFlags 'CARGO_ENCODED_RUSTFLAGS' $Environment['CARGO_ENCODED_RUSTFLAGS']; $source='CARGO_ENCODED_RUSTFLAGS'
    } elseif ($Environment.ContainsKey('RUSTFLAGS')) {
        $flags=ConvertFrom-DsrCargoEnvironmentFlags 'RUSTFLAGS' $Environment['RUSTFLAGS']; $source='RUSTFLAGS'
    } elseif ($targetFlags.Count -gt 0) { $flags=$targetFlags.ToArray(); $source='target' }
    else {
        $buildFlags=New-Object 'System.Collections.Generic.List[string]'
        if ($Config.build.ContainsKey('rustflags')) { $buildFlags.AddRange([string[]](ConvertTo-DsrCargoFlagWords $Config.build.rustflags)) }
        if ($Environment.ContainsKey('CARGO_BUILD_RUSTFLAGS')) { $buildFlags.AddRange([string[]](ConvertTo-DsrCargoFlagWords $Environment['CARGO_BUILD_RUSTFLAGS'])) }
        $flags=$buildFlags.ToArray(); $source='build'
    }
    Assert-DsrCargoRustFlags -Words $flags -CfgScoped:($decisions.Count -gt 0)
    return @{Linker=$linker; Receipt=@{cfg_tables=$decisions.ToArray(); matched_cfg=$matchingSelectors.ToArray();
        linker=$(if ($linker) { $linker } else { $null }); linker_source=$linkerSource;
        rustflags=[string[]]$flags; rustflags_source=$source}}
}

function Get-DsrCargoTargetObservation {
    param($Config, [string]$Triple, $Environment, $Compiler, $Context)
    $cfgScoped=$false
    foreach ($selector in $Config.target.Keys) { if ($selector.StartsWith('cfg(',[StringComparison]::Ordinal)) { $cfgScoped=$true } }
    foreach ($name in $Environment.Keys) {
        if ($name.EndsWith('RUSTFLAGS',[StringComparison]::OrdinalIgnoreCase)) {
            Assert-DsrCargoRustFlags -Words (ConvertFrom-DsrCargoEnvironmentFlags $name $Environment[$name]) -CfgScoped:$cfgScoped
        }
        if ($cfgScoped -and $name -match '^CARGO_UNSTABLE_') { throw 'Unstable Cargo selector environments are outside cfg attestation' }
    }
    if ($Config.build.ContainsKey('rustflags')) { Assert-DsrCargoRustFlags -Words (ConvertTo-DsrCargoFlagWords $Config.build.rustflags) -CfgScoped:$cfgScoped }
    foreach ($targetConfig in $Config.target.Values) {
        if ($targetConfig.ContainsKey('rustflags')) { Assert-DsrCargoRustFlags -Words (ConvertTo-DsrCargoFlagWords $targetConfig.rustflags) -CfgScoped:$cfgScoped }
    }
    $facts=New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    if ($cfgScoped) {
        $path=if ($Compiler.ContainsKey('resolved_path')) { $Compiler.resolved_path } else { $Compiler.selected_path }
        $expected=if ($Compiler.ContainsKey('resolved_sha256')) { $Compiler.resolved_sha256 } else { $Compiler.selected_sha256 }
        if ((Get-DsrCargoToolFileHash $path) -cne $expected) { throw 'Rustc executable changed before probing target cfg' }
        $result=Invoke-DsrCargoToolProbe -Context $Context -Program $path -Arguments @('--print=cfg','--target',$Triple)
        $facts=ConvertFrom-DsrCargoTargetCfg $result.Stdout
        if ((Get-DsrCargoToolFileHash $path) -cne $expected) { throw 'Rustc executable changed while probing target cfg' }
    }
    $observation=Get-DsrCargoTargetSettings $Config $Triple $Environment $facts
    if ($cfgScoped) {
        $values=New-Object 'System.Collections.Generic.List[string]'
        foreach ($fact in $facts) { $values.Add($fact) }; $values.Sort([StringComparer]::Ordinal)
        $observation.Receipt.cfg_probe=@{compiler_path=$path; compiler_sha256=$expected; target_triple=$Triple;
            sha256=(Get-DsrCacheBytesHash ([Text.Encoding]::UTF8.GetBytes($result.Stdout))); values=$values.ToArray()}
    }
    return $observation
}

function Get-DsrCargoToolConfiguration {
    param($Context)
    # This is an admission grammar, not a general TOML parser. Every byte of
    # every admitted statement is consumed. Unsupported syntax fails before
    # Cargo runs, so dotted keys, unsupported cfg predicates, includes and
    # environment indirection cannot hide a compiler or linker override. Numeric [env]
    # tables are the one bounded inline-table exception.
    $config = @{build=@{}; env=@{}; target=(New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)); receipts=@()}
    $directories = New-Object 'System.Collections.Generic.List[string]'
    $current = [IO.DirectoryInfo]::new($Context.SourceRoot)
    while ($null -ne $current) { $directories.Insert(0,(Get-DsrCacheFullPath $current.FullName)); $current=$current.Parent }
    foreach ($directory in $directories) {
        $path = Join-Path $directory '.cargo/config'
        if (-not (Test-Path -LiteralPath $path)) { $path = Join-Path $directory '.cargo/config.toml' }
        if (-not (Test-Path -LiteralPath $path)) { continue }
        $path = Get-DsrCacheFullPath $path
        if (-not [StringComparer]::OrdinalIgnoreCase.Equals($directory,$Context.SourceRoot)) {
            throw 'Untracked ancestor Cargo config is forbidden'
        }
        $rawBytes = [IO.File]::ReadAllBytes($path)
        $raw = [Text.UTF8Encoding]::new($false,$true).GetString($rawBytes)
        if ($raw.Length -gt 1048576) { throw 'Cargo configuration exceeds the bounded attestation limit' }
        $section=''; $target=''; $pending=''; $keys=New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
        $envExemptions=New-Object 'System.Collections.Generic.List[object]'
        foreach ($line in ($raw -split '\r?\n')) {
            $quote=[char]0; $escape=$false; $end=$line.Length
            for ($i=0; $i -lt $line.Length; $i++) {
                $character=$line[$i]
                if ($escape) { $escape=$false; continue }
                if ($quote -eq '"' -and $character -eq '\') { $escape=$true; continue }
                if ($quote -ne [char]0) { if ($character -eq $quote) { $quote=[char]0 }; continue }
                if ($character -eq '"' -or $character -eq "'") { $quote=$character }
                elseif ($character -eq '#') { $end=$i; break }
            }
            if ($quote -ne [char]0) { throw 'Multiline Cargo configuration strings are not attested' }
            $statement=$line.Substring(0,$end).Trim()
            if (-not $statement) { continue }
            if ($pending) { $statement=$pending + ' ' + $statement; $pending='' }
            if ($statement -cmatch '^([A-Za-z0-9_-]+)\s*=\s*\[' -and -not $statement.EndsWith(']')) {
                $pending=$statement; continue
            }
            if ($statement -cmatch '^\[\s*(build|net|term|registry|env|unstable)\s*\]$') {
                $section=$Matches[1]; $target=''; continue
            }
            if ($statement -cmatch '^\[\s*(target|source|registries)\s*\.\s*("(?:[^"\\]|\\.)*"|''[^'']*''|[A-Za-z0-9_-]+)\s*\]$') {
                $section=$Matches[1]; $target=$Matches[2]
                if ($target.StartsWith('"') -or $target.StartsWith("'")) { $target=ConvertFrom-DsrCargoConfigString $target }
                if ($section -ceq 'target' -and $target.StartsWith('cfg(',[StringComparison]::Ordinal)) {
                    $null=ConvertFrom-DsrCargoCfgExpression $target
                } elseif ($target -cnotmatch '^[A-Za-z0-9_-]+$') { throw 'Dynamic Cargo configuration selectors are not attested' }
                if ($section -eq 'target' -and -not $config.target.ContainsKey($target)) { $config.target[$target]=@{} }
                continue
            }
            if ($statement -cnotmatch '^([A-Za-z0-9_-]+)\s*=\s*(.+)$' -or -not $section) {
                throw 'Unsupported Cargo configuration syntax in strict Windows toolchain attestation'
            }
            $key=$Matches[1]; $text=$Matches[2].Trim()
            if (-not $keys.Add($section + '.' + $target + '.' + $key)) { throw 'Repeated Cargo configuration key' }
            # The config receipt hashes these literals with the rest of the file.
            # Neither setting selects an executable. Admit only content freshness.
            if ($section -ceq 'build' -and $key -ceq 'fingerprint') {
                if ($text -cnotin @('"content"', "'content'")) { throw 'Strict Cargo requires content fingerprints' }
                continue
            }
            if ($section -ceq 'unstable') {
                if ($key -cne 'checksum-freshness' -or $text -cne 'true') { throw 'Unsupported unstable Cargo configuration' }
                continue
            }
            $allowed = switch ($section) {
                build { @('jobs','target','target-dir','incremental','rustc','rustc-wrapper','rustc-workspace-wrapper','rustflags') }
                target { @('linker','rustflags','runner') }
                source { @('registry','local-registry','directory','git','branch','tag','rev','replace-with') }
                registries { @('index','protocol') }
                net { @('offline','retry','git-fetch-with-cli') }
                term { @('color','verbose','quiet') }
                registry { @('default') }
                env { @('RUST_MIN_STACK','RUST_TEST_THREADS','CARGO_INCREMENTAL') }
            }
            if ($key -cnotin $allowed) { throw ('Unsupported Cargo configuration selector: ' + $section + '.' + $key) }
            if ($section -ceq 'env') {
                $row=ConvertFrom-DsrCargoNumericEnvironment -Name $key -Text $text
                $config.env[$key]=$row; $envExemptions.Add($row)
                continue
            }
            $value=$null
            if ($text.StartsWith('[')) {
                if ($key -cnotin @('rustflags','runner') -or -not $text.EndsWith(']')) { throw 'Unsupported Cargo configuration array' }
                $values=New-Object 'System.Collections.Generic.List[string]'; $rest=$text.Substring(1,$text.Length-2).Trim()
                while ($rest) {
                    if ($rest -cnotmatch '^("(?:[^"\\\x00-\x1f]|\\["\\bfnrt]|\\u[0-9A-Fa-f]{4})*"|''[^''\x00-\x1f]*'')\s*(,\s*|$)') { throw 'Cargo configuration arrays must contain literal strings only' }
                    $matched=$Matches[0]; $values.Add((ConvertFrom-DsrCargoConfigString $Matches[1])); $rest=$rest.Substring($matched.Length)
                }
                $value=$values.ToArray()
            } elseif ($text -cmatch '^-?[0-9]+$' -or $text -cin @('true','false')) {
                if ($key -cnotin @('jobs','incremental','offline','retry','git-fetch-with-cli','verbose','quiet')) { throw 'Cargo executable selectors require literal strings' }
                $value=$text
            } else { $value=ConvertFrom-DsrCargoConfigString $text }
            if (($section -eq 'build' -and $key -in @('rustc','rustc-wrapper','rustc-workspace-wrapper')) -or
                ($section -eq 'target' -and $key -eq 'linker')) {
                if ($value -isnot [string] -or -not $value) { throw 'Cargo executable selectors require nonempty literal strings' }
                if ($value -match '[\\/]' -and -not [IO.Path]::IsPathRooted($value)) { $value=[IO.Path]::GetFullPath((Join-Path $directory $value)) }
            }
            if ($section -eq 'build') { $config.build[$key]=$value }
            elseif ($section -eq 'target') { $config.target[$target][$key]=$value }
        }
        if ($pending) { throw 'Unfinished Cargo configuration array' }
        $configDigest=Get-DsrCacheBytesHash $rawBytes
        if ((Get-DsrCargoToolFileHash $path) -cne $configDigest) { throw 'Cargo configuration changed while parsing executable selection' }
        $receipt=@{path=$path; sha256=$configDigest}
        if ($envExemptions.Count -gt 0) { $receipt.env_exemptions=$envExemptions.ToArray() }
        $config.receipts += $receipt
    }
    return $config
}

function Resolve-DsrCargoPhysicalToolPath {
    param([string]$Path)
    # Tool installations legitimately contain rustup aliases and file links.
    # Resolve them explicitly; the cache handle guards then pin only the final
    # physical path while its bytes are read.
    $full=[IO.Path]::GetFullPath($Path); $root=[IO.Path]::GetPathRoot($full); $current=$root
    foreach ($part in $full.Substring($root.Length).Split([char[]]@('/','\'),[StringSplitOptions]::RemoveEmptyEntries)) {
        $current=Join-Path $current $part
        $item=Get-Item -LiteralPath $current -Force -ErrorAction Stop
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            $resolved=$item.ResolveLinkTarget($true)
            if ($null -eq $resolved) { throw 'Unable to resolve selected executable link' }
            $current=$resolved.FullName
        }
    }
    return Get-DsrCacheFullPath $current
}

function Get-DsrCargoToolFileHash {
    param([string]$Path)
    $physical=Resolve-DsrCargoPhysicalToolPath $Path
    $guards=Open-DsrCachePathGuard (([IO.Path]::GetDirectoryName($physical)).Replace('\','/')); $entry=$null; $stream=$null; $sha=$null
    try {
        $entry=Open-DsrCacheEntry $physical; $before=$entry.GetIdentity(); $stream=$entry.OpenRead(); $sha=[Security.Cryptography.SHA256]::Create()
        $digest=([BitConverter]::ToString($sha.ComputeHash($stream))).Replace('-','').ToLowerInvariant()
        if ($entry.GetIdentity() -cne $before -or (Resolve-DsrCargoPhysicalToolPath $Path) -cne $physical) { throw 'Selected executable changed while hashing' }
        return $digest
    } finally {
        if ($null -ne $sha) { $sha.Dispose() }; if ($null -ne $stream) { $stream.Dispose() }; if ($null -ne $entry) { $entry.Dispose() }
        foreach ($guard in $guards) { $guard.Dispose() }
    }
}

function Resolve-DsrCargoTool {
    param($Context,[string]$Program,[switch]$CargoLookup,[switch]$Optional)
    if (-not $Program -or $Program -match '[\x00-\x1f"%!*?<>|]' -or
        ($Program.Contains(':') -and $Program -notmatch '^[A-Za-z]:[\\/][^:]+$') -or $Program.StartsWith('\\')) {
        throw 'Ambiguous executable selector in Windows Cargo context'
    }
    $native=[Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT
    if ($native -and [IO.Path]::IsPathRooted($Program) -and $Program -notmatch '^[A-Za-z]:[\\/]') { throw 'Rooted executable selectors must include their drive' }
    $hasPath=$Program -match '[\\/]' -or [IO.Path]::IsPathRooted($Program)
    $directories=New-Object 'System.Collections.Generic.List[string]'
    if ($hasPath) { $directories.Add($Context.SourceRoot) }
    else {
        # CMD respects NoDefaultCurrentDirectoryInExePath by presence, even
        # when its value is zero. Rust does not use CMD's implicit cwd lookup.
        if ($CargoLookup -and $native -and -not $Context.Environment.ContainsKey('NoDefaultCurrentDirectoryInExePath')) { $directories.Add($Context.SourceRoot) }
        if ($Context.Environment.ContainsKey('PATH')) {
            foreach ($directory in $Context.Environment['PATH'].Split([IO.Path]::PathSeparator)) {
                if (-not $directory) {
                    if ($CargoLookup -and $native -and $Context.Environment.ContainsKey('NoDefaultCurrentDirectoryInExePath')) { throw 'Empty PATH entries with disabled CMD cwd lookup are ambiguous' }
                    continue
                }
                if ($directory.StartsWith('"') -and $directory.EndsWith('"')) { $directory=$directory.Substring(1,$directory.Length-2) }
                if ($directory.Contains('"') -or -not [IO.Path]::IsPathRooted($directory) -or
                    ($native -and $directory -notmatch '^[A-Za-z]:[\\/]')) {
                    throw 'Executable attestation requires literal absolute PATH entries'
                }
                $directories.Add($directory)
            }
        }
    }
    $extensions=@('')
    if ($native -and -not [IO.Path]::GetExtension($Program)) {
        if ($CargoLookup) {
            $pathExt=if ($Context.Environment.ContainsKey('PATHEXT')) { $Context.Environment['PATHEXT'] } else { '.COM;.EXE;.BAT;.CMD' }
            $extensions=@($pathExt.Split(';'))
            if ($extensions.Count -eq 0 -or @($extensions | Where-Object { $_ -notmatch '^\.[A-Za-z0-9]+$' }).Count) { throw 'Ambiguous PATHEXT in Windows Cargo context' }
        } else { $extensions=@('.exe') }
    }
    foreach ($directory in $directories) {
        foreach ($extension in $extensions) {
            $path=if ([IO.Path]::IsPathRooted($Program)) { $Program+$extension } else { Join-Path $directory ($Program+$extension) }
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
            $path=Get-DsrCacheFullPath ([IO.Path]::GetFullPath($path))
            if ([IO.Path]::GetExtension($path) -in @('.cmd','.bat','.ps1')) { throw 'Cargo and compiler script wrappers are outside executable attestation' }
            if ($native -and [IO.Path]::GetExtension($path) -notin @('.exe','.com')) { throw 'Windows file-association wrappers are outside executable attestation' }
            return $path
        }
    }
    if ($Optional) { return '' }
    throw ('Required toolchain executable was not found: ' + $Program)
}

function ConvertTo-DsrCargoProbeArgument {
    param([string]$Value)
    # Unlike user-supplied shell text these are single, already resolved probe
    # arguments. Quoted parentheses are needed for Program Files (x86).
    if (-not $Value -or $Value -match '[\x00-\x1f\x7f"%!^&|<>]' -or $Value.EndsWith('\')) { throw 'Unrepresentable executable probe argument' }
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -and $Value -notmatch '[ ()]') {
        return $Value
    }
    return '"' + $Value + '"'
}

function Invoke-DsrCargoToolProbe {
    param($Context,[string]$Program,[string[]]$Arguments,[switch]$AllowFailure)
    # Receipts use slash-normalized paths. Native tools receive Windows image
    # spelling, just as they do when rustc launches its discovered MSVC linker.
    $imagePath=if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) { $Program.Replace('/','\') } else { $Program }
    $words=@((ConvertTo-DsrCargoProbeArgument $imagePath))
    foreach ($argument in $Arguments) { $words+=ConvertTo-DsrCargoProbeArgument $argument }
    $bounded=[pscustomobject]@{SourceRoot=$Context.SourceRoot; CmdPath=$Context.CmdPath;
        Environment=$Context.Environment; ProbeTimeoutMilliseconds=60000}
    $result=Invoke-DsrCargoCommand -Context $bounded -Command ($words -join ' ') -CaptureOutput $true
    if ($result.ExitCode -ne 0 -and -not $AllowFailure) {
        # MSVC emits LNK errors on stdout. Keep the status and both streams so
        # a loader, invocation, or compiler failure cannot become an empty error.
        $diagnostic='Toolchain executable probe failed: ' + $Program + ' (exit ' + $result.ExitCode + ')'
        foreach ($name in @('Stdout','Stderr')) {
            $detail=([string]$result.$name).Trim()
            if ($detail.Length -gt 4096) { $detail=$detail.Substring(0,4096) + ' [truncated]' }
            if ($detail) { $diagnostic += "`n" + $name + ': ' + $detail }
        }
        throw $diagnostic
    }
    return $result
}

function Find-DsrCargoRustupReference {
    param([string]$SelectedSha256)
    # These are binary recognition references, never Cargo/rustc lookup or
    # toolchain selectors. A configured build PATH may hide the installed
    # manager while its byte-identical proxies remain usable.
    $native=[Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT
    $name=if ($native) { 'rustup.exe' } else { 'rustup' }
    $directories=New-Object 'System.Collections.Generic.List[string]'
    $launcherPath=[Environment]::GetEnvironmentVariable('PATH','Process')
    if ($launcherPath) {
        foreach ($directory in $launcherPath.Split([IO.Path]::PathSeparator)) {
            $directory=$directory.Trim('"')
            if ($directory -and [IO.Path]::IsPathRooted($directory) -and
                (-not $native -or $directory -match '^[A-Za-z]:[\\/]')) { $directories.Add($directory) }
        }
    }
    $userProfilePath=[Environment]::GetFolderPath('UserProfile')
    if ($userProfilePath) { $directories.Add((Join-Path $userProfilePath '.cargo/bin')) }
    $launcherCargoHome=[Environment]::GetEnvironmentVariable('CARGO_HOME','Process')
    if ($launcherCargoHome -and [IO.Path]::IsPathRooted($launcherCargoHome) -and
        (-not $native -or $launcherCargoHome -match '^[A-Za-z]:[\\/]')) { $directories.Add((Join-Path $launcherCargoHome 'bin')) }
    $seen=New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($directory in $directories) {
        $candidate=Join-Path $directory $name
        if (-not $seen.Add($candidate) -or -not (Test-Path -LiteralPath $candidate -PathType Leaf)) { continue }
        if ((Get-DsrCargoToolFileHash $candidate) -ceq $SelectedSha256) { return Get-DsrCacheFullPath ([IO.Path]::GetFullPath($candidate)) }
    }
    return ''
}

function Get-DsrCargoExecutableIdentity {
    param($Context,[string]$Program,[string[]]$VersionArguments,[string]$RustupPath='',
        [string]$RustupHash='', [string]$RustupTool='', [switch]$CargoLookup)
    $selected=Resolve-DsrCargoTool -Context $Context -Program $Program -CargoLookup:$CargoLookup
    $physical=Resolve-DsrCargoPhysicalToolPath $selected
    $sha=Get-DsrCargoToolFileHash $selected
    $magic=[IO.File]::OpenRead($physical)
    try {
        $first=$magic.ReadByte(); $second=$magic.ReadByte()
        if ($first -eq 35 -and $second -eq 33) { throw 'Unresolved executable script wrappers are not attested' }
        if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -and ($first -ne 77 -or $second -ne 90)) { throw 'Selected Windows tool is not a native executable' }
    } finally { $magic.Dispose() }
    $linkHelp=[IO.Path]::GetFileName($selected) -ieq 'link.exe' -and
        $VersionArguments.Count -eq 1 -and $VersionArguments[0] -ceq '/?'
    $versionResult=Invoke-DsrCargoToolProbe -Context $Context -Program $selected -Arguments $VersionArguments -AllowFailure:$linkHelp
    if ($linkHelp -and $versionResult.ExitCode -ne 0) {
        # With redirected handles MSVC LINK may print its banner and usage,
        # then exit 1100. Verify the same binary in noninteractive dump mode.
        if ($versionResult.ExitCode -ne 1100 -or $versionResult.Stdout -notmatch '(?m)^Microsoft \(R\) Incremental Linker Version ([0-9.]+)\s*$') {
            throw ('LINK version probe failed: '+$selected+' (exit '+$versionResult.ExitCode+')')
        }
        $linkVersion=$Matches[1]
        $dump=Invoke-DsrCargoToolProbe -Context $Context -Program $selected -Arguments @('/dump','/headers',$physical.Replace('/','\'))
        if ($dump.Stdout -notmatch '(?m)^Microsoft \(R\) COFF/PE Dumper Version ([0-9.]+)\s*$' -or
            $Matches[1] -cne $linkVersion -or $dump.Stdout -notmatch 'FILE HEADER VALUES') {
            throw 'LINK failed to identify its own PE image at the reported version'
        }
    }
    $version=($versionResult.Stdout+$versionResult.Stderr).Trim()
    if (-not $version) { throw ('Executable did not report a version: ' + $selected) }
    $record=@{program=$Program; selected_path=$selected; selected_sha256=$sha; selected_kind='executable'; version=$version}
    $resolved=$physical; $router=$RustupPath
    $isRustup=$RustupTool -and $RustupPath -and $sha -ceq $RustupHash
    if ($RustupTool -and -not $isRustup) {
        $router=Find-DsrCargoRustupReference -SelectedSha256 $sha
        $isRustup=[bool]$router
    }
    if ($RustupTool -and -not $isRustup) {
        # FORCE_ARG0 is only a conservative unresolved-dispatch detector.
        # Native forwarders can relay it, so its output never grants authority.
        # https://rust-lang.github.io/rustup/dev-guide/tips-and-tricks.html
        $routerEnvironment=New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::OrdinalIgnoreCase)
        foreach ($name in $Context.Environment.Keys) { $routerEnvironment[$name]=$Context.Environment[$name] }
        $routerEnvironment['RUSTUP_FORCE_ARG0']='rustup'
        $routerContext=[pscustomobject]@{SourceRoot=$Context.SourceRoot; CmdPath=$Context.CmdPath;
            Environment=$routerEnvironment; Toolchain=$Context.Toolchain}
        $routerVersion=Invoke-DsrCargoToolProbe -Context $routerContext -Program $selected -Arguments @('--version') -AllowFailure
        if ($routerVersion.ExitCode -eq 0 -and $routerVersion.Stdout.Trim() -cmatch '^rustup [0-9]+\.[0-9]+\.[0-9]+(?:[-+ ][^\r\n]*)?$') {
            throw 'Unresolved Rustup dispatch or opaque native wrapper: no byte-identical manager reference'
        }
    }
    if ($isRustup) {
        $arguments=@('which')
        if ($Context.Toolchain) { $arguments+=@('--toolchain',$Context.Toolchain) }
        $arguments+=$RustupTool
        $routerPhysical=Resolve-DsrCargoPhysicalToolPath $router
        if ([IO.Path]::GetFileName($routerPhysical) -inotmatch '^rustup(?:\.exe)?$') { throw 'Rustup manager reference must resolve to a directly named Rustup executable' }
        $routerGuards=Open-DsrCachePathGuard (([IO.Path]::GetDirectoryName($routerPhysical)).Replace('\','/')); $routerEntry=$null
        try {
            $routerEntry=Open-DsrCacheEntry $routerPhysical; $routerBefore=$routerEntry.GetIdentity()
            if ((Get-DsrCargoToolFileHash $routerPhysical) -cne $sha) { throw 'Rustup manager reference changed before dispatch resolution' }
            $which=Invoke-DsrCargoToolProbe -Context $Context -Program $routerPhysical -Arguments $arguments
            if ($routerEntry.GetIdentity() -cne $routerBefore -or (Get-DsrCargoToolFileHash $routerPhysical) -cne $sha) {
                throw 'Rustup manager reference changed during dispatch resolution'
            }
        } finally {
            if ($null -ne $routerEntry) { $routerEntry.Dispose() }; foreach ($guard in $routerGuards) { $guard.Dispose() }
        }
        $candidate=$which.Stdout.Trim()
        if (-not [IO.Path]::IsPathRooted($candidate) -or -not (Test-Path -LiteralPath $candidate -PathType Leaf)) { throw 'Rustup did not resolve the selected executable' }
        $resolved=Resolve-DsrCargoPhysicalToolPath $candidate
        if ($resolved -ceq $physical) { throw 'Rustup proxy resolved back to itself' }
    } elseif ($CargoLookup -and $Context.Toolchain) {
        throw 'An explicit +toolchain requires a proven rustup Cargo proxy'
    }
    if ($resolved -cne $selected) {
        $magic=[IO.File]::OpenRead($resolved)
        try {
            $first=$magic.ReadByte(); $second=$magic.ReadByte()
            if (($first -eq 35 -and $second -eq 33) -or
                ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -and ($first -ne 77 -or $second -ne 90))) {
                throw 'Rustup resolved an unsupported executable wrapper'
            }
        } finally { $magic.Dispose() }
        $record.resolved_path=$resolved; $record.resolved_sha256=Get-DsrCargoToolFileHash $resolved; $record.resolved_kind='executable'
    }
    if ((Get-DsrCargoToolFileHash $selected) -cne $sha) { throw 'Toolchain executable changed during its version probe' }
    return $record
}

function Get-DsrCargoPrintedLinker {
    param([string]$Output,$Context)
    # rustc --print link-args prints Rust's quoted Command representation.
    # Consume environment assignments, then exactly the program token. Never
    # evaluate this diagnostic text as CMD or PowerShell source.
    $remaining=$Output.Trim(); $quoted='"(?:[^"\\\x00-\x1f]|\\["\\bfnrt]|\\u[0-9A-Fa-f]{4})*"'
    $linkEnvironment=New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($name in $Context.Environment.Keys) { $linkEnvironment[$name]=$Context.Environment[$name] }
    while ($remaining -cmatch ('^([A-Za-z_][A-Za-z0-9_]*)=('+$quoted+')\s+')) {
        $matchText=$Matches[0]; $linkEnvironment[$Matches[1]]=ConvertFrom-Json $Matches[2]; $remaining=$remaining.Substring($matchText.Length)
    }
    if ($remaining -cnotmatch ('^('+$quoted+')\s+')) { throw 'Unable to attest rustc default linker command; configure an absolute target linker' }
    $program=ConvertFrom-Json $Matches[1]
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -and -not [IO.Path]::IsPathRooted($program)) {
        # Windows' Rust Command formatter does not include its child PATH.
        # An absolute MSVC discovery result is authoritative; a bare GNU/LLD
        # driver needs an explicit absolute target-linker configuration.
        throw 'Rustc did not report an absolute Windows linker; configure an absolute target linker'
    }
    $lookup=[pscustomobject]@{SourceRoot=$Context.SourceRoot; Environment=$linkEnvironment; CmdPath=$Context.CmdPath; Toolchain=$Context.Toolchain}
    return @{program=(Resolve-DsrCargoTool -Context $lookup -Program $program); context=$lookup}
}

function Get-DsrCargoToolchainIdentity {
    param($Context)
    $config=Get-DsrCargoToolConfiguration $Context
    if ($Context.Environment.ContainsKey('RUSTUP_FORCE_ARG0')) { throw 'Configured Rustup dispatch overrides are outside executable attestation' }
    foreach ($key in @('RUSTC_WRAPPER','RUSTC_WORKSPACE_WRAPPER','CARGO_BUILD_RUSTC_WRAPPER','CARGO_BUILD_RUSTC_WORKSPACE_WRAPPER')) {
        if ($Context.Environment.ContainsKey($key) -and $Context.Environment[$key]) { throw ('Unresolved compiler wrapper cannot be attested: ' + $key) }
    }
    foreach ($key in @('rustc-wrapper','rustc-workspace-wrapper')) {
        if ($config.build.ContainsKey($key) -and $config.build[$key]) { throw ('Unresolved Cargo compiler wrapper cannot be attested: ' + $key) }
    }
    foreach ($name in $Context.Environment.Keys) {
        if ($name -match '^CARGO_UNSTABLE_' -and $Context.Environment[$name]) { throw 'Unstable Cargo selector environments are outside Windows toolchain attestation' }
    }
    $effective=New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($name in $Context.Environment.Keys) { $effective[$name]=$Context.Environment[$name] }
    foreach ($name in $config.env.Keys) {
        $row=$config.env[$name]
        # Cargo reads this control before applying [env] to child processes.
        # A forced child value of zero cannot neutralize an incoming one.
        if ($name -ceq 'CARGO_INCREMENTAL' -and $effective.ContainsKey($name) -and
            -not (Test-DsrCargoNumericEnvironmentValue -Name $name -Value $effective[$name])) {
            throw 'Effective Cargo numeric environment is invalid: CARGO_INCREMENTAL; [env] force cannot disable an incoming incremental setting'
        }
        $inherited=$effective.ContainsKey($name) -and -not $row.force
        $value=if ($inherited) { $effective[$name] } else { $row.value }
        if (-not (Test-DsrCargoNumericEnvironmentValue -Name $name -Value $value)) {
            throw ('Effective Cargo numeric environment is invalid: ' + $name)
        }
        $row.effective_value=$value; $row.effective_force=$row.force
        $row.effective_source=if ($inherited) { 'environment' } else { 'configuration' }
        # Cargo applies [env] to its children. Probe those children with the
        # same effective values, while retaining the original context so Cargo
        # itself still applies its normal force/default precedence at launch.
        $effective[$name]=$value
    }
    if ($Context.Toolchain) { $effective['RUSTUP_TOOLCHAIN']=$Context.Toolchain }
    $probe=[pscustomobject]@{SourceRoot=$Context.SourceRoot; CargoHome=$Context.CargoHome; CmdPath=$Context.CmdPath; Environment=$effective; Toolchain=$Context.Toolchain}
    $rustupPath=Resolve-DsrCargoTool -Context $probe -Program rustup -Optional
    $rustupHash=if ($rustupPath) { Get-DsrCargoToolFileHash $rustupPath } else { '' }
    $cargoArgs=@(); if ($Context.Toolchain) { $cargoArgs+='+'+$Context.Toolchain }; $cargoArgs+='-vV'
    $cargo=Get-DsrCargoExecutableIdentity -Context $probe -Program $Context.CargoProgram -VersionArguments $cargoArgs -RustupPath $rustupPath -RustupHash $rustupHash -RustupTool cargo -CargoLookup
    if ($cargo.version -cnotmatch '^cargo [0-9]+\.') { throw 'Selected executable does not report a Cargo version' }
    $compiler='rustc'; $compilerConfigured=$false
    if ($config.build.ContainsKey('rustc')) { $compiler=$config.build.rustc; $compilerConfigured=$true }
    foreach ($name in @('CARGO_BUILD_RUSTC','RUSTC')) { if ($effective.ContainsKey($name) -and $effective[$name]) { $compiler=$effective[$name]; $compilerConfigured=$true } }
    if ($compilerConfigured -and [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -and -not [IO.Path]::IsPathRooted($compiler)) {
        throw 'Configured Windows rustc must use an absolute or config-relative executable path'
    }
    $rustc=Get-DsrCargoExecutableIdentity -Context $probe -Program $compiler -VersionArguments @('-vV') -RustupPath $rustupPath -RustupHash $rustupHash -RustupTool rustc
    if (-not $compilerConfigured -and [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        # Cargo versions may resolve rustc beside their own executable rather
        # than through a rustup PATH proxy. Both must identify the same actual
        # compiler; refuse differing installations instead of guessing.
        $cargoPhysical=if ($cargo.ContainsKey('resolved_path')) { $cargo.resolved_path } else { Resolve-DsrCargoPhysicalToolPath $cargo.selected_path }
        $rustcPhysical=if ($rustc.ContainsKey('resolved_path')) { $rustc.resolved_path } else { Resolve-DsrCargoPhysicalToolPath $rustc.selected_path }
        $rustcHash=Get-DsrCargoToolFileHash $rustcPhysical
        foreach ($directory in @($Context.SourceRoot,[IO.Path]::GetDirectoryName($cargoPhysical),[Environment]::SystemDirectory,[Environment]::GetFolderPath('Windows'))) {
            if (-not $directory) { continue }
            $candidate=Join-Path $directory 'rustc.exe'
            if ((Test-Path -LiteralPath $candidate -PathType Leaf) -and (Get-DsrCargoToolFileHash $candidate) -cne $rustcHash) {
                throw 'Ambiguous native Cargo compiler lookup; configure an absolute RUSTC executable'
            }
        }
    }
    if ($rustc.version -cnotmatch '(?m)^host: ([A-Za-z0-9_]+(?:-[A-Za-z0-9_]+){2,})\r?$') { throw 'Selected compiler did not report its host target' }
    $hostTriple=$Matches[1]; $triple=$Context.Target
    if (-not $triple -and $config.build.ContainsKey('target')) { $triple=$config.build.target }
    if (-not $triple) { $triple=$hostTriple }
    if ($triple -isnot [string] -or $triple -cnotmatch '^[A-Za-z0-9_]+(?:-[A-Za-z0-9_]+){2,}$') { throw 'Cargo target must be a literal target triple' }
    $linkerVariable='CARGO_TARGET_' + ($triple.ToUpperInvariant() -replace '[^A-Z0-9]','_') + '_LINKER'
    $targetObservation=Get-DsrCargoTargetObservation -Config $config -Triple $triple -Environment $effective -Compiler $rustc -Context $probe
    $linker=$targetObservation.Linker
    if ($linker -and [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -and -not [IO.Path]::IsPathRooted($linker)) {
        throw 'Configured Windows linker must use an absolute or config-relative executable path'
    }
    $tools=@{cargo=$cargo; rustc=$rustc}
    $linkerContext=$probe
    if (-not $linker) {
        # Ask the selected rustc to perform a real tiny link. On MSVC this
        # discovers Visual Studio's linker even when PATH contains another
        # link.exe. All generated bytes stay outside the source and cache.
        $parent=[IO.Path]::GetDirectoryName($Context.CargoHome)
        $probeRoot=Join-Path $parent ('.dsr-toolchain-probe-' + [Guid]::NewGuid().ToString('N'))
        if (Test-DsrCacheInside $probeRoot $Context.SourceRoot) { throw 'Toolchain probe storage must be outside the source snapshot' }
        $null=[IO.Directory]::CreateDirectory($probeRoot)
        $probeSource=Join-Path $probeRoot 'main.rs'
        [IO.File]::WriteAllText($probeSource,'fn main() {}',[Text.UTF8Encoding]::new($false))
        $arguments=@('--crate-name','dsr_toolchain_probe','--edition=2021','--crate-type=bin','--target',$triple,'--print=link-args',$probeSource,'-o',(Join-Path $probeRoot 'probe.exe'))
        $result=Invoke-DsrCargoToolProbe -Context $probe -Program $rustc.selected_path -Arguments $arguments
        $printed=Get-DsrCargoPrintedLinker -Output $result.Stdout -Context $probe
        $linker=$printed.program; $linkerContext=$printed.context
    }
    $linkerPath=Resolve-DsrCargoTool -Context $linkerContext -Program $linker
    $versionArgs=if ([IO.Path]::GetFileName($linkerPath) -ieq 'link.exe') { @('/?') } else { @('--version') }
    $tools.linker=Get-DsrCargoExecutableIdentity -Context $linkerContext -Program $linkerPath -VersionArguments $versionArgs
    $tools.linker.version=($tools.linker.version -split '\r?\n')[0]
    # Command plugins are excluded by the literal invocation parser. State
    # that boundary explicitly; an unused cargo-build.exe is not provenance.
    $nativeEnvironment=@{}
    foreach ($name in $effective.Keys) {
        if (Test-DsrCargoNativeEnvironmentName $name) { $nativeEnvironment[$name.ToUpperInvariant()]=$effective[$name] }
    }
    return @{schema_version=1; cwd=$Context.SourceRoot; target_triple=$triple;
        linker_variable=$(if ($effective.ContainsKey($linkerVariable)) { $linkerVariable } else { $null }); tools=$tools;
        selection=@{rustup_toolchain=$(if ($Context.Toolchain) { $Context.Toolchain } elseif ($effective.ContainsKey('RUSTUP_TOOLCHAIN')) { $effective['RUSTUP_TOOLCHAIN'] } else { $null });
            cargo_commands=@((@((Split-DsrCargoLiteralCommand $Context.BuildCommand) | Where-Object { $_.Value -cin @('build','rustc') })[0].Value));
            cargo_config=$config.receipts; cargo_target=$targetObservation.Receipt;
            native_environment=$nativeEnvironment}}
}

function New-DsrCargoContextEnvironment {
    param(
        [Parameter(Mandatory=$true)][string]$CargoHome,
        [AllowEmptyCollection()][string[]]$Environment=@())
    $effective = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in [Environment]::GetEnvironmentVariables().GetEnumerator()) {
        if (-not (Test-DsrCargoSanitizedEnvironmentName $entry.Key)) { $effective[$entry.Key] = [string]$entry.Value }
    }
    $configured = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($assignment in $Environment) {
        if ($assignment -notmatch '^([A-Za-z_][A-Za-z0-9_]*)=([^\x00\r\n]*)$') { throw 'Invalid configured Windows Cargo environment assignment' }
        $name = $Matches[1]; $value = $Matches[2]
        # Managed values win and are not additional configured influences.
        if ($name -in @('CARGO_HOME','RCH_DISABLED','RCH_CARGO_WRAPPER_BYPASS','RCH_CARGO_WRAPPER_ORIGIN') -or $name -match '^GIT_') { continue }
        $effective[$name] = $value; $null = $configured.Add($name.ToUpperInvariant())
    }
    $effective['CARGO_HOME'] = $CargoHome
    # Cargo's native Git checkout must agree with the source authenticator:
    # Windows links are inert locked-blob bytes, never followed reparse points.
    # Ignore ambient system/global Git policy without changing the host config.
    # GIT_ keys participate in the context fingerprint above.
    $effective['GIT_CONFIG_NOSYSTEM'] = '1'
    $effective['GIT_CONFIG_GLOBAL'] = 'NUL'
    $effective['GIT_CONFIG_COUNT'] = '1'
    $effective['GIT_CONFIG_KEY_0'] = 'core.symlinks'
    $effective['GIT_CONFIG_VALUE_0'] = 'false'
    $effective['RCH_DISABLED'] = '1'; $effective['RCH_CARGO_WRAPPER_BYPASS'] = '1'
    $effective['RCH_CARGO_WRAPPER_ORIGIN'] = 'rch'
    return @{Environment=$effective; ConfiguredNames=@($configured)}
}

function New-DsrCargoContext {
    param([Parameter(Mandatory=$true)][string]$BuildCommand,
        [Parameter(Mandatory=$true)][string]$SourceRoot,
        [Parameter(Mandatory=$true)][string]$CargoHome,
        [AllowEmptyCollection()][string[]]$Environment=@(), [string]$ExpectedTarget='')
    $source = Get-DsrCacheFullPath $SourceRoot
    $homePath = Get-DsrCacheFullPath $CargoHome
    $environmentContext = New-DsrCargoContextEnvironment -CargoHome $homePath -Environment $Environment
    $effective = $environmentContext.Environment
    $cmdPath = Get-DsrCargoCmdPath -Environment $effective
    $effective['COMSPEC'] = if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) { $cmdPath.Replace('/','\') } else { $cmdPath }
    $selection = Get-DsrCargoContextSelection -BuildCommand $BuildCommand -SourceRoot $source -Environment $effective -ExpectedTarget $ExpectedTarget
    $context = [pscustomobject]@{SourceRoot=$source; CargoHome=$homePath; CmdPath=$cmdPath;
        BuildCommand=$BuildCommand; EffectiveBuildCommand=$selection.EffectiveBuildCommand;
        MetadataCommand=$selection.MetadataCommand; CargoPrefix=$selection.CargoPrefix;
        CargoProgram=$selection.CargoProgram; Toolchain=$selection.Toolchain; Target=$selection.Target; Environment=$effective;
        ConfiguredNames=$environmentContext.ConfiguredNames; ToolchainIdentity=$null; Fingerprint=''}
    $context.ToolchainIdentity = Get-DsrCargoToolchainIdentity $context
    if ($ExpectedTarget -and $context.ToolchainIdentity.target_triple -cne $ExpectedTarget) { throw 'Cargo configuration target disagrees with the selected native variant' }
    $context.Fingerprint = Get-DsrCargoContextFingerprint $context -UseRecordedToolchain
    return $context
}

function Get-DsrCargoContextInputs {
    param($Context)
    $paths = New-Object 'System.Collections.Generic.SortedSet[string]' ([StringComparer]::Ordinal)
    $null = $paths.Add((Join-Path $Context.SourceRoot 'Cargo.toml'))
    $null = $paths.Add((Join-Path $Context.SourceRoot 'Cargo.lock'))
    $current = [IO.DirectoryInfo]::new($Context.SourceRoot)
    while ($null -ne $current) {
        foreach ($name in @('.cargo/config','.cargo/config.toml','rust-toolchain','rust-toolchain.toml')) {
            $null = $paths.Add((Join-Path $current.FullName $name))
        }
        $current = $current.Parent
    }
    foreach ($name in @('config','config.toml')) { $null = $paths.Add((Join-Path $Context.CargoHome $name)) }
    $rustupHome = if ($Context.Environment.ContainsKey('RUSTUP_HOME')) { $Context.Environment['RUSTUP_HOME'] }
        elseif ($Context.Environment.ContainsKey('USERPROFILE')) { Join-Path $Context.Environment['USERPROFILE'] '.rustup' }
        else { '' }
    if ($rustupHome) { $null = $paths.Add((Join-Path $rustupHome 'settings.toml')) }
    $inputs = New-Object 'System.Collections.Generic.List[object]'
    foreach ($path in $paths) {
        $normalized = Get-DsrCacheFullPath $path
        if (-not (Get-Item -LiteralPath $normalized -Force -ErrorAction SilentlyContinue)) {
            $inputs.Add(@{path=$normalized; sha256=$null}); continue
        }
        $guards = Open-DsrCachePathGuard (([IO.Path]::GetDirectoryName($normalized)).Replace('\','/'))
        $entry = $null; $stream = $null; $sha = $null
        try {
            $entry = Open-DsrCacheEntry $normalized
            $before = $entry.GetIdentity(); $stream = $entry.OpenRead()
            $sha = [Security.Cryptography.SHA256]::Create()
            $digest = ([BitConverter]::ToString($sha.ComputeHash($stream))).Replace('-','').ToLowerInvariant()
            if ($entry.GetIdentity() -cne $before) { throw 'Cargo context input changed while hashing' }
            $inputs.Add(@{path=$normalized; sha256=$digest})
        } finally {
            if ($null -ne $sha) { $sha.Dispose() }
            if ($null -ne $stream) { $stream.Dispose() }
            if ($null -ne $entry) { $entry.Dispose() }
            foreach ($guard in $guards) { $guard.Dispose() }
        }
    }
    return ,$inputs.ToArray()
}

function Get-DsrCargoContextDigests {
    param($Context,[switch]$UseRecordedToolchain)
    $influences = @{}
    foreach ($name in $Context.Environment.Keys) {
        if ((Test-DsrCargoContextEnvironmentName $name) -or $name -in $Context.ConfiguredNames) {
            $influences[$name.ToUpperInvariant()] = $Context.Environment[$name]
        }
    }
    $selection = @{source_root=$Context.SourceRoot; cargo_home=$Context.CargoHome; cmd_path=$Context.CmdPath;
        build_command=$Context.BuildCommand; metadata_command=$Context.MetadataCommand;
        cargo_prefix=$Context.CargoPrefix; toolchain=$Context.Toolchain; target=$Context.Target}
    if ($Context.EffectiveBuildCommand -cne $Context.BuildCommand) {
        $selection.effective_build_command = $Context.EffectiveBuildCommand
    }
    $digests = @{}
    foreach ($item in @(@('selection',$selection), @('environment',$influences), @('inputs',(Get-DsrCargoContextInputs $Context)))) {
        $bytes = [Text.UTF8Encoding]::new($false).GetBytes((ConvertTo-DsrCacheCanonicalJson $item[1]) + "`n")
        $digests[$item[0] + '_sha256'] = Get-DsrCacheBytesHash $bytes
    }
    $identity=if ($UseRecordedToolchain) { $Context.ToolchainIdentity } else { Get-DsrCargoToolchainIdentity $Context }
    $digests.toolchain_sha256=Get-DsrCacheBytesHash ([Text.UTF8Encoding]::new($false).GetBytes((ConvertTo-DsrCacheCanonicalJson $identity) + "`n"))
    return $digests
}

function Get-DsrCargoContextFingerprint {
    param([Parameter(Mandatory=$true)]$Context,[switch]$UseRecordedToolchain)
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes((ConvertTo-DsrCacheCanonicalJson (Get-DsrCargoContextDigests $Context -UseRecordedToolchain:$UseRecordedToolchain)) + "`n")
    return Get-DsrCacheBytesHash $bytes
}

function Write-DsrCargoContextReceipt {
    param([Parameter(Mandatory=$true)]$Context, [Parameter(Mandatory=$true)][string]$Path)
    $digests = Get-DsrCargoContextDigests $Context
    $fingerprint = Get-DsrCacheBytesHash ([Text.UTF8Encoding]::new($false).GetBytes((ConvertTo-DsrCacheCanonicalJson $digests) + "`n"))
    $recordedToolchainHash=Get-DsrCacheBytesHash ([Text.UTF8Encoding]::new($false).GetBytes((ConvertTo-DsrCacheCanonicalJson $Context.ToolchainIdentity) + "`n"))
    if ($fingerprint -cne $Context.Fingerprint -or $recordedToolchainHash -cne $digests.toolchain_sha256) { throw 'Cargo context changed during metadata preparation' }
    $receipt = @{schema_version=1; fingerprint=$fingerprint; selection_sha256=$digests.selection_sha256;
        environment_sha256=$digests.environment_sha256; inputs_sha256=$digests.inputs_sha256;
        toolchain_sha256=$digests.toolchain_sha256; toolchain=$Context.ToolchainIdentity}
    $digest = New-DsrCargoReceipt -Path (Get-DsrCacheFullPath $Path) -Value $receipt
    return @{schema_version=1; fingerprint=$fingerprint; receipt_sha256=$digest; toolchain=$Context.ToolchainIdentity}
}

function Assert-DsrCargoContextReceipt {
    param([Parameter(Mandatory=$true)]$Context, [Parameter(Mandatory=$true)][string]$Path,
        [Parameter(Mandatory=$true)][string]$Fingerprint, [Parameter(Mandatory=$true)][string]$ReceiptSha256)
    if ($Fingerprint -cnotmatch '^[0-9a-f]{64}$' -or $ReceiptSha256 -cnotmatch '^[0-9a-f]{64}$') { throw 'Invalid Cargo context admission digest' }
    $receipt = Read-DsrCargoReceipt -Path (Get-DsrCacheFullPath $Path)
    if ($receipt.sha256 -cne $ReceiptSha256 -or $receipt.value.schema_version -ne 1 -or
        $receipt.value.fingerprint -cne $Fingerprint -or $Context.Fingerprint -cne $Fingerprint -or
        (ConvertTo-DsrCacheCanonicalJson $receipt.value.toolchain) -cne (ConvertTo-DsrCacheCanonicalJson $Context.ToolchainIdentity) -or
        (Get-DsrCargoContextFingerprint $Context) -cne $Fingerprint) { throw 'Admitted Windows Cargo context changed' }
}

function Invoke-DsrCargoCommand {
    param([Parameter(Mandatory=$true)]$Context, [Parameter(Mandatory=$true)][string]$Command, [bool]$CaptureOutput=$false)
    # Both operations use native CMD lookup, including PATHEXT, current-directory
    # rules and batch selectors. PowerShell command precedence is never involved.
    $psi = New-Object Diagnostics.ProcessStartInfo
    # Keep slash-normalized paths in receipts, but launch CMD with its native
    # spelling. CMD also scans its own command-line image token for switches;
    # a /cmd.exe component can be interpreted as /c instead of the image name.
    $psi.FileName = if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        $Context.CmdPath.Replace('/','\')
    } else { $Context.CmdPath }
    $psi.WorkingDirectory = $Context.SourceRoot
    $psi.UseShellExecute = $false
    $psi.Arguments = '/d /v:off /s /c "' + $Command + '"'
    $psi.EnvironmentVariables.Clear()
    foreach ($name in $Context.Environment.Keys) { $psi.EnvironmentVariables[$name] = $Context.Environment[$name] }
    $psi.RedirectStandardOutput = $CaptureOutput; $psi.RedirectStandardError = $CaptureOutput
    if ($CaptureOutput) {
        $psi.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
        $psi.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
    }
    $process = New-Object Diagnostics.Process
    $process.StartInfo = $psi
    try {
        if (-not $process.Start()) { throw 'Failed to start native Cargo CMD launcher' }
        if ($CaptureOutput) {
            # Drain concurrently: Cargo can fill stderr while metadata fills stdout.
            $stdoutTask = $process.StandardOutput.ReadToEndAsync(); $stderrTask = $process.StandardError.ReadToEndAsync()
        }
        if ($Context.PSObject.Properties['ProbeTimeoutMilliseconds']) {
            if (-not $process.WaitForExit($Context.ProbeTimeoutMilliseconds)) {
                $process.Kill($true)
                throw 'Toolchain executable probe exceeded its bounded runtime'
            }
        } else { $process.WaitForExit() }
        $stdout = ''; $stderr = ''
        if ($CaptureOutput) { $stdout = $stdoutTask.GetAwaiter().GetResult(); $stderr = $stderrTask.GetAwaiter().GetResult() }
        return [pscustomobject]@{ExitCode=$process.ExitCode; Stdout=$stdout; Stderr=$stderr}
    } finally { $process.Dispose() }
}

function Invoke-DsrCargoContext {
    param([Parameter(Mandatory=$true)]$Context,
        [Parameter(Mandatory=$true)][ValidateSet('Metadata','Build')][string]$Operation, [switch]$CaptureOutput)
    if ((Get-DsrCargoContextFingerprint $Context) -cne $Context.Fingerprint) { throw 'Windows Cargo context changed before launch' }
    $command = if ($Operation -eq 'Metadata') { $Context.MetadataCommand } else { $Context.EffectiveBuildCommand }
    $result=Invoke-DsrCargoCommand -Context $Context -Command $command -CaptureOutput ($CaptureOutput.IsPresent -or $Operation -eq 'Metadata')
    if ((Get-DsrCargoContextFingerprint $Context) -cne $Context.Fingerprint) { throw 'Windows Cargo context changed during execution; refusing artifact collection' }
    return $result
}
