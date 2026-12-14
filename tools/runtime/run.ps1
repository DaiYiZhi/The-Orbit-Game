[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("doctor", "start", "stop", "version")]
    [string]$Action,

    [Parameter(Mandatory = $true)]
    [string]$InstallRoot,

    [Parameter(Mandatory = $true)]
    [string]$InstallationRecord,

    [string]$Distro = "",
    [string]$WslUser = "",
    [string]$DataRoot = "",
    [string]$TempRoot = "",
    [string]$EphemerisRoot = "",
    [string]$StateRoot = "",
    [switch]$NoBrowser
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = "Stop"

function Assert-TheOrbitGameInstallationChecksums {
    param([Parameter(Mandatory = $true)][string]$RecordPath)

    $root = (Resolve-Path -LiteralPath (Split-Path -Parent $RecordPath) -ErrorAction Stop).ProviderPath.TrimEnd('\')
    $manifestPath = Join-Path $root "SHA256SUMS"
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
        throw "The installed runtime checksum manifest is missing: $manifestPath"
    }
    $expected = @{}
    foreach ($line in [IO.File]::ReadAllLines($manifestPath, [Text.Encoding]::UTF8)) {
        if ($line -notmatch '^([0-9a-fA-F]{64})  (.+)$') {
            throw "The installed runtime checksum manifest is invalid: $manifestPath"
        }
        $relative = $Matches[2].Replace('/', '\')
        if (
            [IO.Path]::IsPathRooted($relative) `
            -or @($relative -split '[\\/]' | Where-Object { $_ -eq ".." }).Count -ne 0
        ) {
            throw "The installed runtime checksum manifest contains an unsafe path: $relative"
        }
        $candidate = [IO.Path]::GetFullPath((Join-Path $root $relative))
        $prefix = $root + [IO.Path]::DirectorySeparatorChar
        if (-not $candidate.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
            throw "The installed runtime checksum path escapes the installation: $relative"
        }
        $item = Get-Item -LiteralPath $candidate -Force -ErrorAction Stop
        if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "The installed runtime checksum target is unsafe: $candidate"
        }
        $key = $candidate.Substring($root.Length).TrimStart('\').Replace('\', '/')
        if ($expected.ContainsKey($key)) { throw "Duplicate installed runtime checksum path: $key" }
        $expected[$key] = $Matches[1].ToLowerInvariant()
    }
    $actual = @(Get-ChildItem -LiteralPath $root -File -Recurse -Force | Where-Object { $_.FullName -ne $manifestPath })
    if ($actual.Count -ne $expected.Count) { throw "The installed runtime has unmanifested or missing files: $root" }
    foreach ($item in $actual) {
        $key = $item.FullName.Substring($root.Length).TrimStart('\').Replace('\', '/')
        if (-not $expected.ContainsKey($key)) { throw "The installed runtime has an unmanifested file: $key" }
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "The installed runtime contains an unsafe reparse-point file: $key"
        }
        $actualHash = (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actualHash -ne [string]$expected[$key]) { throw "Installed runtime checksum mismatch: $key" }
    }
}

Assert-TheOrbitGameInstallationChecksums -RecordPath $InstallationRecord

$record = Get-Content -LiteralPath $InstallationRecord -Raw -Encoding UTF8 | ConvertFrom-Json
if ($record.schema -ne "the_orbit_game.windows-installation.v2") {
    throw "Unsupported The Orbit Game installation record: $InstallationRecord"
}
$runtimeDigest = [string]$record.runtimeDigest
if ($runtimeDigest -notmatch '^[0-9a-f]{64}$') {
    throw "The installation record has an invalid runtime digest."
}
$configuration = [string]$record.config
if ($configuration -notin @("Debug", "Release", "Distribution")) {
    throw "The installation record has an invalid build configuration."
}
if ([string]::IsNullOrWhiteSpace($Distro)) { $Distro = [string]$record.wsl.distro }
if ([string]::IsNullOrWhiteSpace($WslUser)) { $WslUser = [string]$record.wsl.user }
if ([string]::IsNullOrWhiteSpace($DataRoot)) { $DataRoot = [string]$record.dataRoot }
if ([string]::IsNullOrWhiteSpace($DataRoot)) { $DataRoot = Join-Path $InstallRoot "data" }
if ([string]::IsNullOrWhiteSpace($TempRoot)) { $TempRoot = [string]$record.tempRoot }
if ([string]::IsNullOrWhiteSpace($TempRoot)) { $TempRoot = Join-Path $InstallRoot "temp" }
if ([string]::IsNullOrWhiteSpace($EphemerisRoot)) { $EphemerisRoot = [string]$record.ephemerisRoot }
if ([string]::IsNullOrWhiteSpace($EphemerisRoot)) {
    throw "The installed runtime has no ephemeris root binding. Rebuild it from the source checkout."
}
foreach ($rootSpec in @(
    @{ Name="DataRoot"; Value=$DataRoot },
    @{ Name="TempRoot"; Value=$TempRoot },
    @{ Name="EphemerisRoot"; Value=$EphemerisRoot }
)) {
    if (-not [IO.Path]::IsPathRooted([string]$rootSpec.Value)) {
        throw "The Orbit Game $($rootSpec.Name) must be an absolute Windows path: $($rootSpec.Value)"
    }
}
$DataRoot = [IO.Path]::GetFullPath($DataRoot)
$TempRoot = [IO.Path]::GetFullPath($TempRoot)
$EphemerisRoot = [IO.Path]::GetFullPath($EphemerisRoot)
$payloadRoot = [string]$record.wsl.payloadRoot
if ([string]::IsNullOrWhiteSpace($StateRoot)) { $StateRoot = [string]$record.wsl.stateRoot }
if (-not $StateRoot.StartsWith('/') -or $StateRoot.StartsWith('/mnt/', [StringComparison]::Ordinal)) {
    throw "The Orbit Game StateRoot must be an absolute WSL-native path outside /mnt: $StateRoot"
}
$condaBase = [string]$record.wsl.condaBase
$condaPrefix = [string]$record.wsl.condaPrefix
$runtimeScript = "$payloadRoot/tools/runtime.sh"

function ConvertTo-TheOrbitGameNativeArgument {
    param([AllowEmptyString()][string]$Value)

    if ($null -eq $Value) { $Value = "" }
    if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') { return $Value }
    $builder = [Text.StringBuilder]::new()
    [void]$builder.Append('"')
    $backslashes = 0
    foreach ($character in $Value.ToCharArray()) {
        if ($character -eq '\') {
            $backslashes += 1
            continue
        }
        if ($character -eq '"') {
            [void]$builder.Append(('\' * (($backslashes * 2) + 1)))
            [void]$builder.Append('"')
        }
        else {
            if ($backslashes -gt 0) { [void]$builder.Append(('\' * $backslashes)) }
            [void]$builder.Append($character)
        }
        $backslashes = 0
    }
    if ($backslashes -gt 0) { [void]$builder.Append(('\' * ($backslashes * 2))) }
    [void]$builder.Append('"')
    return $builder.ToString()
}

function ConvertTo-TheOrbitGameEncodedArgument {
    param([AllowEmptyString()][string]$Value)
    if ($null -eq $Value) { $Value = "" }
    return "b$([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Value)))"
}

function Get-TheOrbitGameWslPrefix {
    $arguments = @()
    if (-not [string]::IsNullOrWhiteSpace($Distro)) { $arguments += @("-d", $Distro) }
    if (-not [string]::IsNullOrWhiteSpace($WslUser)) { $arguments += @("-u", $WslUser) }
    return $arguments
}

function ConvertTo-TheOrbitGameWslPath {
    param(
        [Parameter(Mandatory = $true)][string]$WindowsPath,
        [Parameter(Mandatory = $true)][string]$Subject
    )

    $inputPath = ([IO.Path]::GetFullPath($WindowsPath)).Replace('\', '/')
    $arguments = @(Get-TheOrbitGameWslPrefix) + @("--", "wslpath", "-a", "-u", $inputPath)
    $output = @(& wsl.exe @arguments)
    if ($LASTEXITCODE -ne 0 -or $output.Count -ne 1) {
        throw "The selected WSL instance could not translate $Subject '$WindowsPath'."
    }
    $result = ([string]$output[0]).Trim()
    if (-not $result.StartsWith('/')) { throw "WSL returned an invalid $Subject path: $result" }
    return $result
}

function Get-TheOrbitGameRuntimeArguments {
    param(
        [Parameter(Mandatory = $true)][ValidateSet("start", "stop", "doctor")][string]$RuntimeAction,
        [string]$RunId = ""
    )

    $dataRootWsl = ConvertTo-TheOrbitGameWslPath -WindowsPath $DataRoot -Subject "DataRoot"
    $tempRootWsl = ConvertTo-TheOrbitGameWslPath -WindowsPath $TempRoot -Subject "TempRoot"
    $ephemerisRootWsl = ConvertTo-TheOrbitGameWslPath -WindowsPath $EphemerisRoot -Subject "EphemerisRoot"
    return @(Get-TheOrbitGameWslPrefix) + @(
        "--", "bash", $runtimeScript,
        (ConvertTo-TheOrbitGameEncodedArgument $RuntimeAction),
        (ConvertTo-TheOrbitGameEncodedArgument $configuration),
        (ConvertTo-TheOrbitGameEncodedArgument $dataRootWsl),
        (ConvertTo-TheOrbitGameEncodedArgument $tempRootWsl),
        (ConvertTo-TheOrbitGameEncodedArgument $ephemerisRootWsl),
        (ConvertTo-TheOrbitGameEncodedArgument $stateRoot),
        (ConvertTo-TheOrbitGameEncodedArgument $condaBase),
        (ConvertTo-TheOrbitGameEncodedArgument $condaPrefix),
        (ConvertTo-TheOrbitGameEncodedArgument $RunId),
        (ConvertTo-TheOrbitGameEncodedArgument $runtimeDigest)
    )
}

function Invoke-TheOrbitGameRuntimeWsl {
    param(
        [Parameter(Mandatory = $true)][ValidateSet("start", "stop", "doctor")][string]$RuntimeAction,
        [string]$RunId = ""
    )

    $arguments = Get-TheOrbitGameRuntimeArguments -RuntimeAction $RuntimeAction -RunId $RunId
    & wsl.exe @arguments
    if ($LASTEXITCODE -ne 0) {
        throw "The Orbit Game WSL runtime '$RuntimeAction' failed with exit code $LASTEXITCODE."
    }
}

function Read-TheOrbitGameLog {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return "" }
    try {
        $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try {
            $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::UTF8, $true)
            try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
        }
        finally { $stream.Dispose() }
    }
    catch { return "" }
}

function Test-TheOrbitGamePort {
    param([Parameter(Mandatory = $true)][int]$Port)
    $client = [Net.Sockets.TcpClient]::new()
    try {
        $task = $client.ConnectAsync("127.0.0.1", $Port)
        return $task.Wait(150) -and $client.Connected
    }
    catch { return $false }
    finally { $client.Dispose() }
}

function Invoke-TheOrbitGameInstalledDoctor {
    Write-Host "The Orbit Game installed runtime doctor"
    Write-Host "  installation: $InstallationRecord"
    Write-Host "  runtime:      $runtimeDigest"
    Write-Host "  configuration: $configuration"
    Write-Host "  payload:      $payloadRoot"
    Write-Host "  data:         $DataRoot"
    Write-Host "  temp:         $TempRoot"
    Write-Host "  ephemeris:    $EphemerisRoot"
    if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) { throw "WSL is unavailable." }
    New-Item -ItemType Directory -Force -Path $DataRoot, $TempRoot, $EphemerisRoot, (Join-Path $EphemerisRoot "kernels") | Out-Null
    Invoke-TheOrbitGameRuntimeWsl -RuntimeAction "doctor"
    Write-Host "[doctor] installed runtime is ready" -ForegroundColor Green
}

function Open-TheOrbitGameOperator {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$DiagnosticPath
    )
    try {
        Start-Process -FilePath $Url -Verb Open -ErrorAction Stop
    }
    catch {
        $message = "[start] The launcher is running. Open the Operator URL printed above. Windows could not open the default browser."
        Write-Warning $message
        try { [IO.File]::WriteAllText($DiagnosticPath, $message) }
        catch { Write-Warning "[start] Could not write the browser diagnostic to $DiagnosticPath." }
    }
}

function Invoke-TheOrbitGameInstalledStart {
    New-Item -ItemType Directory -Force -Path $DataRoot, $TempRoot, $EphemerisRoot, (Join-Path $EphemerisRoot "kernels") | Out-Null
    $process = $null
    $runId = [Guid]::NewGuid().ToString("N")
    $logRoot = Join-Path $env:LOCALAPPDATA "The Orbit Game\logs\runtime"
    New-Item -ItemType Directory -Force -Path $logRoot | Out-Null
    $stdoutPath = Join-Path $logRoot "$runtimeDigest-$runId.stdout.log"
    $stderrPath = Join-Path $logRoot "$runtimeDigest-$runId.stderr.log"
    $removeLogs = $false
    try {
        $wslArguments = Get-TheOrbitGameRuntimeArguments -RuntimeAction "start" -RunId $runId
        $commandLine = ($wslArguments | ForEach-Object { ConvertTo-TheOrbitGameNativeArgument ([string]$_) }) -join ' '
        $process = Start-Process `
            -FilePath (Get-Command wsl.exe -ErrorAction Stop).Source `
            -ArgumentList $commandLine `
            -RedirectStandardOutput $stdoutPath `
            -RedirectStandardError $stderrPath `
            -WindowStyle Hidden `
            -PassThru
        $null = $process.Handle
        $deadline = [DateTime]::UtcNow.AddMinutes(3)
        $ready = $false
        while ($true) {
            $stdout = Read-TheOrbitGameLog -Path $stdoutPath
            if (-not $ready -and $stdout.Contains("[operator] launcher ready")) {
                $ready = $true
                $operatorMatch = [Regex]::Match($stdout, 'http://127\.0\.0\.1:8787/#token=[A-Za-z0-9_-]+')
                if (-not $operatorMatch.Success) { throw "The Operator did not return an authenticated launcher URL." }
                $operatorUrl = $operatorMatch.Value
                Write-Host "[start] Operator: $operatorUrl" -ForegroundColor Green
                Write-Host "[start] Runtime:  $runtimeDigest"
                if (-not $NoBrowser) {
                    $browserLog = Join-Path $logRoot "$runtimeDigest-$runId.browser.log"
                    Open-TheOrbitGameOperator -Url $operatorUrl -DiagnosticPath $browserLog
                }
                Write-Host "[start] Press Ctrl+C to stop components owned by this run."
            }
            $process.Refresh()
            if ($process.HasExited) { break }
            if (-not $ready -and [DateTime]::UtcNow -ge $deadline) {
                throw "The Orbit Game launcher did not become ready within 180 seconds."
            }
            Start-Sleep -Milliseconds 250
        }
        $process.WaitForExit()
        $exitCode = $process.ExitCode
        if ($null -eq $exitCode) { throw "The installed WSL runtime exited without an available exit code." }
        if ($exitCode -ne 0) {
            $detail = (Read-TheOrbitGameLog -Path $stderrPath).Trim()
            if ([string]::IsNullOrWhiteSpace($detail)) { $detail = "no stderr detail" }
            throw "The installed WSL runtime exited with code ${exitCode}: $detail"
        }
        if (-not $ready) { throw "The installed WSL runtime exited before reporting readiness." }
        $removeLogs = $true
    }
    finally {
        if ($process -and -not $process.HasExited) {
            try { Invoke-TheOrbitGameRuntimeWsl -RuntimeAction "stop" -RunId $runId } catch { Write-Warning $_ }
            try { Wait-Process -Id $process.Id -Timeout 20 -ErrorAction Stop }
            catch {
                $process.Refresh()
                if (-not $process.HasExited) { Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue }
            }
        }
        if ($removeLogs) {
            Remove-Item -LiteralPath $stdoutPath, $stderrPath -Force -ErrorAction SilentlyContinue
        }
        else {
            Write-Warning "Runtime logs were retained for diagnosis: $stdoutPath ; $stderrPath"
        }
        if ($process) { $process.Dispose() }
    }
}

function Invoke-TheOrbitGameInstalledStop {
    $failures = New-Object System.Collections.Generic.List[string]
    try { Invoke-TheOrbitGameRuntimeWsl -RuntimeAction "stop" } catch { $failures.Add($_.Exception.Message) }
    if ($failures.Count -ne 0) {
        throw "One or more components of The Orbit Game could not be stopped:`n  $($failures -join "`n  ")"
    }
    Write-Host "[stop] components owned by runtime $runtimeDigest are stopped"
}

switch ($Action) {
    "doctor" { Invoke-TheOrbitGameInstalledDoctor }
    "start" { Invoke-TheOrbitGameInstalledStart }
    "stop" { Invoke-TheOrbitGameInstalledStop }
    "version" {
        Write-Host "The Orbit Game installed runtime"
        Write-Host "  runtime: $runtimeDigest"
        Write-Host "  source:  $($record.sourceDigest)"
        Write-Host "  config:  $configuration"
        Write-Host "  created: $($record.createdUtc)"
        Write-Host "  payload: $payloadRoot"
        Write-Host "  data:    $DataRoot"
        Write-Host "  temp:    $TempRoot"
        Write-Host "  ephemeris: $EphemerisRoot"
    }
}
