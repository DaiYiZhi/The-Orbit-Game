# Build the standalone source tree using Git objects. No secondary workspace,
# no checkout switch, no changes to the developer's index and no network I/O.
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$OutputDirectory,
    [switch]$WorkingTree,
    [string]$PublishVerifiedTree
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
if ($env:GIT_INDEX_FILE) { throw 'Run outside any temporary Git index' }
function Invoke-EngineGit {
    param([string[]]$Arguments)
    $result=& git.exe @Arguments
    if ($LASTEXITCODE -ne 0) { throw ('Git failed: '+$Arguments[0]) }
    return $result
}
$root=(Resolve-Path -LiteralPath (Invoke-EngineGit @('rev-parse','--show-toplevel'))).Path
if ((Get-Location).Path -ne $root -or (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\..')).Path -ne $root) {
    throw 'Run from the source repository root'
}
$out=[IO.Path]::GetFullPath($OutputDirectory)
if ($out -eq $root -or $out.StartsWith($root+'\',[StringComparison]::OrdinalIgnoreCase) -or
    (Test-Path -LiteralPath $out)) { throw 'Use a new output directory outside the checkout' }
[IO.Directory]::CreateDirectory($out) | Out-Null
$index=Join-Path $out ('index-'+[guid]::NewGuid().ToString('N'))
$parent=Invoke-EngineGit @('rev-parse','HEAD')
$inputTree=$parent
$priorEncoding=$OutputEncoding
try {
    $env:GIT_INDEX_FILE=$index
    $OutputEncoding=[Text.UTF8Encoding]::new($false)
    if ($WorkingTree) {
        Invoke-EngineGit @('read-tree',$parent)
        Invoke-EngineGit @('add','--','engine src')
        $inputTree=Invoke-EngineGit @('write-tree')
    }
    $entries=Invoke-EngineGit @('-c','core.quotePath=false','ls-tree','-r',$inputTree,'--',
        'engine src','third_party/rebound/src','third_party/rebound/LICENSE',
        'third_party/jolt/Jolt','third_party/jolt/LICENSE','src/native/jolt_consumer','.gitattributes')
    $paths=@{}
    foreach($entry in $entries) {
        if ($entry -notmatch '^([0-9]+) blob ([0-9a-f]+)\t(.+)$') { throw "Unexpected tree entry $entry" }
        $mode,$hash,$name=$Matches[1],$Matches[2],$Matches[3]
        if ($name -match '^engine src/distribution/(.+)$') {
            $dest=$Matches[1]
        } elseif ($name -match '^engine src/(.+)$') {
            $dest=$Matches[1]
            if ($dest -notmatch '^(CMakeLists\.txt|sandbox\.json|(?:examples|extensions|frontend|host|include|launcher|native|platform|server|sdk|sdk_check|science)/.+|mods/(?:example\.hpp|(?:sunlight|attitude|propulsion|workbench)/.+)|docs/(?:host|sdk)\.md|tools/(?:desktop_bundle|sdk_bundle)\.py|benchmarks/(?:replay|mod_fleet)\.cpp|tests/(?:desktop\.cmake|(?:geometry|host|loader|nbody|platform|propulsion|protocol|rotation|world)\.cpp))$') { continue }
        } elseif ($name -match '^src/native/jolt_consumer/(JoltConsumer\.cpp|(?:rail_contact_sweep|encounter_sweep|rail_metadata|rail_interpolation)\.h|flight_core/(?:inertial_frame|rail|rail_gravity|trajectory)\.h)$') {
            $dest='native/support/'+$Matches[1]
        } elseif ($name -match '^(third_party/(?:rebound|jolt)/|\.gitattributes$)') {
            $dest=$name
        } else {continue}
        if ($mode -notin @('100644','100755') -or $dest -match '[\x00-\x1f\\:]|(^|/)\.{1,2}(/|$)|(^|/)\.git(/|$)' -or
            $dest -match '\.(dll|exe|so|zip|trk|bsp|pyc|o|obj)$|(^|/)(\.godot|CMakeFiles|node_modules|__pycache__)/' -or
            $paths.ContainsKey($dest)) { throw "Unsupported, unsafe or duplicate export entry: $dest" }
        $paths[$dest]="$mode $hash" + [char]9 + $dest
    }
    foreach ($key in @('CMakeLists.txt','README.md','standalone.json','native/support/JoltConsumer.cpp',
            'native/support/rail_metadata.h','third_party/rebound/src/rebound.c','third_party/rebound/LICENSE',
            'third_party/jolt/Jolt/Jolt.cmake','third_party/jolt/LICENSE','science/nbody.cpp',
            'sdk/sdk.cmake','sdk_check/CMakeLists.txt','docs/sdk.md')) {
        if (!$paths.ContainsKey($key)) {throw "Incomplete export: $key"}
    }
    Invoke-EngineGit @('read-tree','--empty')
    # A native PowerShell text pipeline would append CRLF to every path.
    $gitInfo=New-Object Diagnostics.ProcessStartInfo
    $gitInfo.FileName=(Get-Command git.exe).Source
    $gitInfo.Arguments='update-index -z --index-info'
    $gitInfo.WorkingDirectory=$root
    $gitInfo.UseShellExecute=$false
    $gitInfo.CreateNoWindow=$true
    $gitInfo.RedirectStandardInput=$true
    $gitProcess=[Diagnostics.Process]::Start($gitInfo)
    try {
        $bytes=$OutputEncoding.GetBytes(($paths.Values -join [char]0)+[char]0)
        $gitProcess.StandardInput.BaseStream.Write($bytes,0,$bytes.Length)
        $gitProcess.StandardInput.Close()
        $gitProcess.WaitForExit()
        if ($gitProcess.ExitCode -ne 0) {throw 'Unable to assemble isolated index'}
    } finally { $gitProcess.Dispose() }
    $tree=Invoke-EngineGit @('write-tree')
    $actual=@(Invoke-EngineGit @('-c','core.quotePath=false','ls-tree','--name-only','-r',$tree))
    if ($actual.Count -ne $paths.Count -or @(Compare-Object -CaseSensitive $actual @($paths.Keys)).Count) {
        throw 'The exported tree does not match the input manifest'
    }
} finally {
    $OutputEncoding=$priorEncoding
    Remove-Item Env:GIT_INDEX_FILE -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $index -PathType Leaf) { Remove-Item -LiteralPath $index }
}
if ($PublishVerifiedTree -and $tree -cne $PublishVerifiedTree) {throw 'Snapshot changed after verification'}
$zip=Join-Path $out 'OrbitEngine-source.zip'
Invoke-EngineGit @('archive','--format=zip','--prefix=OrbitEngine/','--output',$zip,$tree)
$record=[ordered]@{tree=$tree;files=$paths.Count;sha256=(Get-FileHash -LiteralPath $zip).Hash.ToLowerInvariant()}
if ($PublishVerifiedTree) {
    # Only the dedicated branch is advanced. Its history has no game parent.
    $ref='refs/heads/orbit-engine'
    if (@(Invoke-EngineGit @('worktree','list','--porcelain')) -contains "branch $ref") {
        throw 'Do not advance a checked-out export branch'
    }
    $old=& git.exe rev-parse --verify --quiet $ref
    $base=@()
    if ($old) {
        & git.exe cat-file -e ($old+':standalone.json')
        if ($LASTEXITCODE -ne 0) {throw 'Existing branch is not an OrbitEngine export'}
        $base=@('-p',$old)
    }
    if ($old -and (Invoke-EngineGit @('rev-parse',($old+'^{tree}'))) -eq $tree) {
        $commit=$old
    } else {
        $commit=Invoke-EngineGit (@('commit-tree',$tree)+$base+@('-m','Orbit Engine standalone SDK, native controllers and finite-mass experiments'))
        if (!$old) { $old='0'*$tree.Length }
        Invoke-EngineGit @('update-ref',$ref,$commit,$old)
    }
    $bundle=Join-Path $out 'OrbitEngine.bundle'
    Invoke-EngineGit @('bundle','create',$bundle,$ref)
    Invoke-EngineGit @('bundle','verify',$bundle)
    $record.commit=$commit
}
[IO.File]::WriteAllText((Join-Path $out 'export.json'),($record|ConvertTo-Json),[Text.UTF8Encoding]::new($false))
$record|ConvertTo-Json
