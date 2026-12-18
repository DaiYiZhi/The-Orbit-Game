"""Compose previously installed components. Offline maintainer tool only."""
import argparse
import json
from pathlib import Path
import sys

sys.dont_write_bytecode = True
from archive_support import package, put
from sdk_bundle import bundle as bundle_sdk, native_files
from viewer_bundle import viewer_files

ROOT=Path(__file__).resolve().parents[1]
ENGINE=json.loads((ROOT/"distribution/standalone.json").read_text(encoding="utf-8"))["engine"]


def check_combat(game, interface, application, platform):
    backend=game/"assets/addons/orbit_combat"
    panel=interface/"addons/orbit_combat"
    source=ROOT/"mods/orbit_combat"
    for installed, original in ((backend/"mod.json",source/"mod.json"),
                                (backend/"sdk.lock.json",source/"sdk.lock.json"),
                                (panel/"mod.json",source/"frontend/mod.json")):
        if json.loads(installed.read_text(encoding="utf-8")) != json.loads(original.read_text(encoding="utf-8")):
            raise ValueError(f"Wrong combat release component {installed}")
    mod=json.loads((backend/"mod.json").read_text(encoding="utf-8"))
    ui=json.loads((panel/"mod.json").read_text(encoding="utf-8"))
    lock=json.loads((backend/"sdk.lock.json").read_text(encoding="utf-8"))
    contract=application["optional_addons"]["orbit_combat"]
    if (lock["engine"]!=ENGINE or mod["application_api"]!=application["application_api"] or
            any(x["id"]!="orbit_combat" or x["application"]!=application["id"] or
                any(x[key]!=value for key,value in contract.items()) for x in (mod,ui))):
        raise ValueError("Incompatible OrbitCombat extension")
    library=backend/mod["backend"][platform]
    if library.parent!=backend/"backend"/platform or not library.is_file():
        raise ValueError("Missing OrbitCombat binary")
    for folder, target in (("assets",backend/"assets"),("frontend",panel)):
        for f in (source/folder).rglob("*"):
            if f.is_file() and f.suffix in {".gd",".json"}:
                installed=target/f.relative_to(source/folder)
                if installed.read_bytes()!=f.read_bytes():
                    raise ValueError(f"Stale combat resource {installed}")


def prepare(stage, args):
    native_files(stage,args,False)
    viewer_files(stage,args.viewer,args.target,args.resources,exclude_game=args.viewer_only)
    if not args.viewer_only:
        game = stage/"mods/orbit_game"
        interface = stage/"frontend/mods/orbit_game/frontend"
        for required in ("localization.gd", "i18n/en.po"):
            if not (stage/"frontend"/required).is_file():
                raise ValueError(f"Missing Viewer localization component {required}")
        linked = json.loads((game/"linked-extensions.json").read_text(encoding="utf-8"))
        package = json.loads((game/"mod.json").read_text(encoding="utf-8"))
        if (linked.get("linkage") != "static" or
                set(linked.get("extensions", [])) != {"orbit_constraints", "orbit_planner"} or
                linked["backend"] != package["backend"][args.target+"-x86_64"] or
                not (game/linked["backend"]).is_file()):
            raise ValueError("Missing or incompatible OrbitGame backend and extensions")
        for part in ("orbit_constraints/orbit_constraints.cpp", "orbit_constraints/orbit_constraints.hpp",
                     "orbit_planner/planner.cpp", "orbit_planner/torch.cpp", "orbit_planner/mission.hpp", "orbit_planner/burn_interval.hpp",
                     "orbit_planner/lambert.cpp", "orbit_planner/relative.cpp", "orbit_planner/relative.hpp"):
            if not (game/"extensions"/part).is_file():
                raise ValueError(f"Missing static extension source {part}")
        for script in ("main.gd", "editor.gd", "journey.gd", "meeting_window.gd", "plan_limits.gd", "docking.gd",
                       "level_settings.gd", "classic/flight.gd", "search_options.gd",
                       "classic/node_handles.gd", "classic/node_gizmo.gd", "classic/node_sketch.gd",
                       "classic/sketch_query.gd", "test_handles.gd", "text.gd", "i18n/en.po",
                       "classic/sky_paths.gd", "classic/sky_dialog.gd", "classic/flight_forecast.gd",
                       "classic/fleet_selection.gd", "classic/attitude_commands.gd",
                       "classic/fleet_comparison.gd", "formation_review.gd", "test_formation.gd",
                       "test_forecast.gd", "classic/forecast_block.gd", "classic/forecast_lines.gd",
                       "local_json.gd", "plan_receipts.gd", "flight_addon.gd"):
            if not (interface/script).is_file():
                raise ValueError(f"Missing OrbitGame frontend file {script}")
        for table, key in (("levels", "scenes"), ("ships", "types")):
            directory = game/"assets"/table
            manifest = json.loads((directory/"index.json").read_text(encoding="utf-8"))
            for name in manifest[key]:
                source = directory/name if table == "levels" else directory/name/"ship.json"
                if not source.is_file():
                    raise ValueError(f"Missing game resource {name}")
                if table == "ships":
                    visual = json.loads(source.read_text(encoding="utf-8"))["visual"]
                    if not (interface/"ships"/visual.get("asset_id", name)/visual["model_path"]).is_file():
                        raise ValueError(f"Missing ship model {name}")
        lock=json.loads((args.sdk/"mods/orbit_game/sdk.lock.json").read_text(encoding="utf-8"))
        if (lock["engine"]!=ENGINE or package["release"]!=args.release or
                package["version"]!=args.release.rsplit(".",1)[0] or
                lock["application_api"]!=package["application_api"] or
                lock["viewer_protocol"]!=json.loads((stage/"viewer.json").read_text())["protocol"]):
            raise ValueError("Game SDK or viewer protocol mismatch")
        check_combat(game,interface,package,args.target+"-x86_64")
        put(ROOT/"profile.json",stage/"profile.json")
        put(ROOT/"docs/game.md",stage/"manual/game.md")
        put(ROOT/"docs/quickstart.txt",stage/"START-HERE.txt")
    else:
        if (stage/"mods/orbit_game").exists() or (stage/"frontend/mods/orbit_game").exists():
            raise ValueError("OrbitGame must not ship with the viewer-only desktop")
        put(args.viewer/"share/orbit_viewer/START-HERE.txt",stage/"START-HERE.txt")


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--target",choices=("linux","windows"),required=True)
    parser.add_argument("--sdk-only",action="store_true",help="Build just the native SDK")
    parser.add_argument("--viewer-only",action="store_true",help="Explicitly compose a desktop without OrbitGame")
    parser.add_argument("--resources",type=Path)
    parser.add_argument("--viewer",type=Path,help="Defaults to the same installation as --sdk")
    for key in ("sdk","toolroot","output"):
        parser.add_argument("--"+key,type=Path,required=True)
    args=parser.parse_args()
    if args.sdk_only:
        return bundle_sdk(args)
    if not args.resources:
        parser.error("Provide --resources for a desktop package")
    args.viewer=args.viewer or args.sdk
    args.release = ENGINE if args.viewer_only else json.loads(
        (ROOT/"mods/orbit_game/mod.json").read_text(encoding="utf-8"))["release"]
    package("Orbit-"+args.release+"-"+args.target+"-x86_64",args.target,args.output,
            lambda stage: prepare(stage,args),ROOT.parent,args.viewer,args.sdk,args.toolroot,args.resources)


if __name__=="__main__":
    main()
