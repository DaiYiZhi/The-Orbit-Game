# Build the standalone source tree using Git objects. No secondary workspace,
# no checkout switch, no changes to the developer's index and no network I/O.
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$OutputDirectory,
    [ValidateSet('OrbitEngine','OrbitViewer','OrbitCombat')][string]$Project='OrbitEngine',
    [switch]$WorkingTree,
    [string]$CommitSubject,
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
    $inputs=@('engine src','third_party/rebound/src','third_party/rebound/LICENSE',
        'third_party/jolt/Jolt','third_party/jolt/LICENSE','src/native/jolt_consumer','.gitattributes')
    if ($Project -eq 'OrbitCombat') {
        $inputs=@('engine src/mods/orbit_combat')
    } elseif ($Project -eq 'OrbitEngine') {
        # Mirror the game source package's sibling data directory. Export only
        # the reviewed one-day example and the assets the application installs.
        $assets=@('examples/levels/flight-day1.trk','resources/bodies/earth/albedo.jpg',
            'resources/bodies/moon/albedo.jpg')
        $catalog=(Invoke-EngineGit @('show',($inputTree+':engine src/mods/orbit_game/ships.json'))) -join "`n" | ConvertFrom-Json
        foreach ($ship in $catalog.shared_models) {
            if ($ship -cnotmatch '^[a-zA-Z0-9_-]+$') {throw "Unexpected model ID: $ship"}
            $assets+="resources/ships/$ship/model.glb"
        }
        $inputs+=$assets
    }
    $entries=Invoke-EngineGit (@('-c','core.quotePath=false','ls-tree','-r',$inputTree,'--')+$inputs)
    $paths=@{}
    foreach($entry in $entries) {
        if ($entry -notmatch '^([0-9]+) blob ([0-9a-f]+)\t(.+)$') { throw "Unexpected tree entry $entry" }
        $mode,$hash,$name=$Matches[1],$Matches[2],$Matches[3]
        if ($Project -eq 'OrbitCombat') {
            if ($name -cnotmatch '^engine src/mods/orbit_combat/(CMakeLists\.txt|package\.cmake|README(?:\.en)?\.md|interfaces\.md|(?:mod|sdk\.lock)\.json|(?:backend|tests)/[a-z_]+\.(?:cpp|hpp|cmake)|frontend/(?:[a-z_]+\.gd|mod\.json)|assets/(?:catalog|ship\.schema|ships/[a-z][a-z0-9_-]*)\.json)$') {
                throw "Unexpected OrbitCombat source: $name"
            }
            $dest=$Matches[1]
        } elseif ($Project -eq 'OrbitViewer') {
            if ($name -match '^engine src/viewer/(CMakeLists\.txt|README\.md|START-HERE\.txt|\.gitignore|(?:sandbox|viewer)\.json|(?:launcher|examples|frontend|tests)/.+)$') {
                $dest=$Matches[1]
            } elseif ($name -match '^engine src/(tools/(?:archive_support|viewer_bundle)\.py|platform/mingw-x86_64\.cmake)$') {
                $dest=$Matches[1]
            } elseif ($name -eq '.gitattributes') {
                $dest=$name
            } else { continue }
        } elseif ($name -match '^engine src/distribution/(.+)$') {
            $dest=$Matches[1]
        } elseif ($name -match '^engine src/viewer/frontend/(mods/(?:workbench|sunlight|attitude|propulsion)/frontend/.+)$') {
            $dest=$Matches[1]
        } elseif ($name -match '^engine src/viewer/examples/breeze/(frontend/.+)$') {
            $dest='sdk/template/'+$Matches[1]
        } elseif ($name -match '^engine src/(mods/(?:README\.md|(?:orbit_game|orbit_constraints|orbit_planner)/.+)|docs/game\.md)$') {
            $dest=$Matches[1]
        } elseif ($name -cin $assets) {
            $dest='mods/data/'+$name
        } elseif ($name -match '^engine src/(.+)$') {
            $dest=$Matches[1]
            if ($dest -notmatch '^(CMakeLists\.txt|(?:examples|extensions|host|include|native|platform|server|sdk|sdk_check|science)/.+|mods/(?:example\.hpp|(?:sunlight|attitude|propulsion)/(?:mod\.json|mod\.cpp))|docs/(?:host|sdk)\.md|tools/(?:archive_support|sdk_bundle)\.py|benchmarks/(?:replay|mod_fleet)\.cpp|tests/(?:geometry|host|loader|nbody|platform|propulsion|protocol|rotation|world)\.cpp)$') { continue }
        } elseif ($name -match '^src/native/jolt_consumer/(JoltConsumer\.cpp|(?:rail_contact_sweep|encounter_sweep|rail_metadata|rail_interpolation)\.h|flight_core/(?:inertial_frame|rail|rail_gravity|trajectory)\.h)$') {
            $dest='native/support/'+$Matches[1]
        } elseif ($name -match '^(third_party/(?:rebound|jolt)/|\.gitattributes$)') {
            $dest=$name
        } else {continue}
        if ($Project -eq 'OrbitEngine' -and $dest -match '(^|/)orbit_combat(/|$)') {
            throw "External add-on cannot be included in OrbitEngine: $dest"
        }
        if ($Project -eq 'OrbitEngine' -and $dest -match '(^|/)(frontend|viewer|launcher)/|\.(gd|gdshader|tscn|godot|pck)$' -and
            $dest -notmatch '^(mods/(orbit_game|workbench|sunlight|attitude|propulsion)|sdk/template)/frontend/([^:]+\.(gd|gdshader|tscn|json)|i18n/[a-z]{2,3}(_[A-Z][a-z]{3})?(_[A-Z]{2}|_[0-9]{3})?\.po)$') {
            throw "Client file outside a Mod: $dest"
        }
        if ($mode -notin @('100644','100755') -or $dest -match '[\x00-\x1f\\:]|(^|/)\.{1,2}(/|$)|(^|/)\.git(/|$)' -or
            ($dest -match '\.trk$' -and $dest -cne 'mods/data/examples/levels/flight-day1.trk') -or
            $dest -match '\.(dll|exe|so|zip|bsp|pyc|o|obj|part)$|(^|/)(\.godot|CMakeFiles|node_modules|__pycache__)/' -or
            $paths.ContainsKey($dest)) { throw "Unsupported, unsafe or duplicate export entry: $dest" }
        $paths[$dest]="$mode $hash" + [char]9 + $dest
    }
    $required=@('CMakeLists.txt','README.md','standalone.json','native/support/JoltConsumer.cpp',
            'native/support/rail_metadata.h','third_party/rebound/src/rebound.c','third_party/rebound/LICENSE',
            'third_party/jolt/Jolt/Jolt.cmake','third_party/jolt/LICENSE','science/nbody.cpp',
            'sdk/sdk.cmake','sdk_check/CMakeLists.txt','docs/sdk.md','tools/sdk_bundle.py')
    if ($Project -eq 'OrbitCombat') {
        $required=@('CMakeLists.txt','package.cmake','mod.json','sdk.lock.json','README.md','README.en.md','interfaces.md',
            'backend/application.cpp','backend/battle.cpp','backend/forecast.cpp','backend/fire.cpp','backend/shell.cpp',
            'frontend/main.gd','frontend/mod.json','frontend/rounds.gd','frontend/test_combat.gd',
            'assets/catalog.json','assets/ship.schema.json','tests/battle.cpp','tests/desktop.cmake','tests/installed.cmake')
        $catalog=(Invoke-EngineGit @('show',($inputTree+':engine src/mods/orbit_combat/assets/catalog.json'))) -join "`n" | ConvertFrom-Json
        foreach ($id in $catalog.classes) { $required+="assets/ships/$id.json" }
    } elseif ($Project -eq 'OrbitViewer') {
        $required=@('CMakeLists.txt','README.md','viewer.json','launcher/main.cpp','launcher/json.hpp',
            'frontend/project.godot','frontend/host.gd','frontend/kinematics.gd','frontend/view/viewport.gd',
            'frontend/localization.gd','frontend/i18n/en.po',
            'examples/breeze/frontend/main.gd','tools/viewer_bundle.py','tests/codec.gd')
    } else {
        $required+=@('mods/README.md','docs/game.md','mods/orbit_game/mod.json','mods/orbit_game/sdk.lock.json',
            'mods/orbit_game/CMakeLists.txt','mods/orbit_game/backend/application.cpp',
            'mods/orbit_constraints/CMakeLists.txt','mods/orbit_planner/CMakeLists.txt',
            'mods/orbit_constraints/orbit_constraints.cpp','mods/orbit_constraints/orbit_constraints.hpp',
            'mods/orbit_planner/planner.cpp','mods/orbit_planner/torch.cpp','mods/orbit_planner/mission.hpp',
            'mods/orbit_planner/lambert.cpp','mods/orbit_planner/relative.cpp','mods/orbit_planner/relative.hpp',
            'mods/orbit_game/frontend/search_options.gd',
            'mods/orbit_game/frontend/i18n/en.po','mods/orbit_game/frontend/text.gd',
            'mods/orbit_game/backend/sketch.cpp','mods/orbit_game/backend/sketch.hpp',
            'mods/orbit_game/frontend/classic/node_handles.gd','mods/orbit_game/frontend/classic/node_sketch.gd',
            'mods/orbit_game/frontend/classic/sky_paths.gd','mods/orbit_game/frontend/classic/sky_dialog.gd',
            'mods/orbit_game/frontend/plan_limits.gd','mods/orbit_game/frontend/journey.gd',
            'mods/orbit_game/levels.json','mods/orbit_game/ships.json',
            'mods/data/resources/bodies/README.md','sdk/template/mod.json','sdk/template/mod.cpp',
            'sdk/template/frontend/mod.json','sdk/template/frontend/main.gd')
        foreach ($id in @('sunlight','attitude','propulsion','workbench','orbit_game')) {
            $required+=@("mods/$id/frontend/mod.json","mods/$id/frontend/main.gd")
            if ($id -notin @('workbench','orbit_game')) { $required+=@("mods/$id/mod.json","mods/$id/mod.cpp") }
        }
        foreach ($asset in $assets) { $required+='mods/data/'+$asset }
        $scenes=(Invoke-EngineGit @('show',($inputTree+':engine src/mods/orbit_game/levels.json'))) -join "`n" | ConvertFrom-Json
        foreach($level in $scenes.scenes) { $required+="mods/orbit_game/levels/$level" }
        foreach($kind in $catalog.types) { $required+="mods/orbit_game/ships/$kind/ship.json" }
    }
    foreach ($key in $required) {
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
    if ($Project -eq 'OrbitCombat' -and $tree -cne (Invoke-EngineGit @('rev-parse',($inputTree+':engine src/mods/orbit_combat')))) {
        throw 'OrbitCombat export must exactly match its source package'
    }
} finally {
    $OutputEncoding=$priorEncoding
    Remove-Item Env:GIT_INDEX_FILE -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $index -PathType Leaf) { Remove-Item -LiteralPath $index }
}
if ($PublishVerifiedTree -and $tree -cne $PublishVerifiedTree) {throw 'Snapshot changed after verification'}
$zip=Join-Path $out "$Project-source.zip"
Invoke-EngineGit @('archive','--format=zip',"--prefix=$Project/",'--output',$zip,$tree)
$record=[ordered]@{tree=$tree;files=$paths.Count;sha256=(Get-FileHash -LiteralPath $zip).Hash.ToLowerInvariant()}
if ($PublishVerifiedTree) {
    # Only the dedicated branch is advanced. Its history has no game parent.
    $ref='refs/heads/orbit-engine'
    $marker='standalone.json'
    $subject=if ($CommitSubject) { $CommitSubject } else { "Sync $Project sources from the verified export" }
    if ($Project -eq 'OrbitViewer') {
        $ref='refs/heads/orbit-viewer'
        $marker='viewer.json'
    } elseif ($Project -eq 'OrbitCombat') {
        $ref='refs/heads/orbit-combat'
        $marker='mod.json'
    }
    if (@(Invoke-EngineGit @('worktree','list','--porcelain')) -contains "branch $ref") {
        throw 'Do not advance a checked-out export branch'
    }
    $old=& git.exe rev-parse --verify --quiet $ref
    $base=@()
    if ($old) {
        & git.exe cat-file -e ($old+':'+$marker)
        if ($LASTEXITCODE -ne 0) {throw "Existing branch does not match $Project"}
        if ($Project -eq 'OrbitCombat') {
            $oldMod=(Invoke-EngineGit @('show',($old+':mod.json'))) -join "`n" | ConvertFrom-Json
            if ($oldMod.id -cne 'orbit_combat') {throw 'Wrong add-on branch'}
        }
        $base=@('-p',$old)
    }
    if ($old -and (Invoke-EngineGit @('rev-parse',($old+'^{tree}'))) -eq $tree) {
        $commit=$old
    } else {
        $commit=Invoke-EngineGit (@('commit-tree',$tree)+$base+@('-m',$subject))
        if (!$old) { $old='0'*$tree.Length }
        Invoke-EngineGit @('update-ref',$ref,$commit,$old)
    }
    $bundle=Join-Path $out "$Project.bundle"
    Invoke-EngineGit @('bundle','create',$bundle,$ref)
    Invoke-EngineGit @('bundle','verify',$bundle)
    $record.commit=$commit
}
[IO.File]::WriteAllText((Join-Path $out 'export.json'),($record|ConvertTo-Json),[Text.UTF8Encoding]::new($false))
$record|ConvertTo-Json
