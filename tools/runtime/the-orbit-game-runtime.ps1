[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateSet("doctor", "start", "stop", "version")]
    [string]$Action,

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

$installRoot = (Resolve-Path -LiteralPath $PSScriptRoot -ErrorAction Stop).ProviderPath
$currentPath = Join-Path $installRoot "current.json"
if (-not (Test-Path -LiteralPath $currentPath -PathType Leaf)) {
    throw "No runtime is selected under '$installRoot'. Build The Orbit Game from source first."
}

$current = Get-Content -LiteralPath $currentPath -Raw -Encoding UTF8 | ConvertFrom-Json
if ($current.schema -ne "the_orbit_game.current-installation.v1") {
    throw "Unsupported The Orbit Game current installation schema in '$currentPath'."
}
$dispatcherHash = (Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash.ToLowerInvariant()
if ($dispatcherHash -ne [string]$current.dispatcherSha256) {
    throw "The runtime dispatcher does not match current.json. Rebuild from the source checkout."
}
$relativeRecord = ([string]$current.installationRecord).Replace('/', '\')
if (
    [IO.Path]::IsPathRooted($relativeRecord) `
    -or @($relativeRecord -split '[\\/]' | Where-Object { $_ -eq ".." }).Count -ne 0
) {
    throw "current.json contains an unsafe installationRecord path."
}
$recordPath = (Resolve-Path -LiteralPath (Join-Path $installRoot $relativeRecord) -ErrorAction Stop).ProviderPath
$prefix = $installRoot.TrimEnd('\') + '\'
if (-not $recordPath.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
    throw "The selected installation record escapes The Orbit Game install root."
}
$launcher = Join-Path (Split-Path -Parent $recordPath) "launcher\run.ps1"
if (-not (Test-Path -LiteralPath $launcher -PathType Leaf)) {
    throw "The selected runtime launcher is missing: $launcher"
}

$powerShellExe = (Get-Process -Id $PID -ErrorAction Stop).Path
$arguments = @(
    "-NoLogo", "-NoProfile"
)
if ($powerShellExe.EndsWith("powershell.exe", [StringComparison]::OrdinalIgnoreCase)) {
    $arguments += @("-ExecutionPolicy", "Bypass")
}
$arguments += @(
    "-File", $launcher,
    "-Action", $Action,
    "-InstallRoot", $installRoot,
    "-InstallationRecord", $recordPath
)
if (-not [string]::IsNullOrWhiteSpace($Distro)) {
    $arguments += @("-Distro", $Distro)
}
if (-not [string]::IsNullOrWhiteSpace($WslUser)) {
    $arguments += @("-WslUser", $WslUser)
}
if (-not [string]::IsNullOrWhiteSpace($DataRoot)) {
    $arguments += @("-DataRoot", $DataRoot)
}
if (-not [string]::IsNullOrWhiteSpace($TempRoot)) {
    $arguments += @("-TempRoot", $TempRoot)
}
if (-not [string]::IsNullOrWhiteSpace($EphemerisRoot)) {
    $arguments += @("-EphemerisRoot", $EphemerisRoot)
}
if (-not [string]::IsNullOrWhiteSpace($StateRoot)) {
    $arguments += @("-StateRoot", $StateRoot)
}
if ($NoBrowser) {
    $arguments += "-NoBrowser"
}

& $powerShellExe @arguments
if ($LASTEXITCODE -ne 0) {
    exit $LASTEXITCODE
}
