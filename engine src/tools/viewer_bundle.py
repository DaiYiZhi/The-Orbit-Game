"""Package the installed client with the verified Godot runtime, without a simulator."""
import argparse
from pathlib import Path
import shutil
import subprocess
import sys
import zipfile

sys.dont_write_bytecode = True
from archive_support import package, put, copy_files, digest

GODOT = {
    "windows": ("Godot_v4.6.1-stable_win64.exe", "67c63291115c66ebe7145415b5aac235e1667e417d6cd3d1975848670a1d31cbfad111c8231cb53195bb62e6e4fde951d97aaca227736a94f93dcbf8f23b1fbb"),
    "linux": ("Godot_v4.6.1-stable_linux.x86_64", "a76fd0fe1d44a2dd6c065b6f7b434ad75f5593c07bda3d3017f8304f2d069acbcf0f39cb5d0976f0434b56e9ea852032ddbcbdb7e0ce1c75a47e1dacb6794bd7"),
}



def viewer_files(stage, viewer, target, resources, *, exclude_game=False):
    viewer=viewer.resolve(strict=True)
    suffix=".exe" if target=="windows" else ""
    godot, sha512=GODOT[target]
    archive=resources/(godot+".zip")
    if digest(archive,"sha512")!=sha512:
        raise RuntimeError("Godot archive SHA512 mismatch")
    for name in ("LICENSE.txt","COPYRIGHT.txt"):
        put(resources/name,stage/"licenses/godot"/name)
    for name in ("orbit"+suffix,"viewer.json","sandbox.json"):
        put(viewer/name,stage/name)
    if target=="linux":
        # Some compilers inject the build environment even for a launcher
        # statically linked to the C++ runtime. Only rewrite the staged copy.
        launcher=stage/"orbit"
        subprocess.run(["patchelf","--set-rpath","$ORIGIN",launcher],check=True)
        if subprocess.check_output(["patchelf","--print-rpath",launcher],text=True).strip()!="$ORIGIN":
            raise RuntimeError("Non-relocatable client launcher")
    copy_files(viewer/"frontend",stage/"frontend",exclude=("mods/orbit_game",) if exclude_game else ())
    copy_files(viewer/"share/orbit_viewer",stage/"share/orbit_viewer")
    put(Path("/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc"),
        stage/"frontend/styles/NotoSansCJK-Regular.ttc")
    put(Path("/usr/share/doc/fonts-noto-cjk/copyright"),stage/"licenses/noto/copyright.txt")
    put(Path("/usr/share/common-licenses/GPL-3"),stage/"licenses/gcc/GPL-3.txt")
    put(Path("/usr/share/doc/libstdc++6/copyright"),stage/"licenses/gcc/copyright.txt")
    dest=stage/"bin"/("godot"+suffix)
    dest.parent.mkdir(parents=True,exist_ok=True)
    with zipfile.ZipFile(archive) as z, z.open(godot) as src, dest.open("xb") as stream:
        shutil.copyfileobj(src,stream)
    dest.chmod(0o755)


def bundle(args):
    root=Path(__file__).resolve().parents[1]
    def prepare(stage):
        if (args.viewer/"frontend/mods/orbit_game").exists():
            raise ValueError("Select a clean standalone viewer")
        viewer_files(stage,args.viewer,args.target,args.resources)
        put(args.viewer/"share/orbit_viewer/START-HERE.txt",stage/"START-HERE.txt")
    package("OrbitViewer-0.10.0-"+args.target+"-x86_64",args.target,args.output,
            prepare,root,args.viewer,args.resources)


if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--target",choices=GODOT,required=True)
    for key in ("viewer","resources","output"):
        parser.add_argument("--"+key,type=Path,required=True)
    bundle(parser.parse_args())
