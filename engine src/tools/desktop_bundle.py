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


def prepare(stage, args):
    native_files(stage,args,False)
    viewer_files(stage,args.viewer,args.target,args.resources)
    if (args.sdk/"mods/orbit_game/mod.json").exists():
        if not (stage/"frontend/mods/orbit_game/frontend/main.gd").is_file():
            raise ValueError("Install both sides of the game Mod before packaging")
        lock=json.loads((args.sdk/"mods/orbit_game/sdk.lock.json").read_text(encoding="utf-8"))
        if lock["engine"]!="0.7.0" or lock["viewer_protocol"]!=json.loads((stage/"viewer.json").read_text())["protocol"]:
            raise ValueError("Game SDK or viewer protocol mismatch")
        put(ROOT/"profile.json",stage/"profile.json")
        put(ROOT/"docs/game.md",stage/"manual/game.md")
        put(ROOT/"docs/quickstart.txt",stage/"START-HERE.txt")
    else:
        put(args.viewer/"share/orbit_viewer/START-HERE.txt",stage/"START-HERE.txt")


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--target",choices=("linux","windows"),required=True)
    parser.add_argument("--sdk-only",action="store_true",help="Build just the native SDK")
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
    package("Orbit-0.7.0-"+args.target+"-x86_64",args.target,args.output,
            lambda stage: prepare(stage,args),ROOT.parent,args.viewer,args.sdk,args.toolroot,args.resources)


if __name__=="__main__":
    main()
