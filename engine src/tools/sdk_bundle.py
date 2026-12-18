"""Bundle the native SDK from an isolated install. No client or game is required."""
import argparse
from pathlib import Path
import os
import shutil
import subprocess
import sys

sys.dont_write_bytecode = True
from archive_support import package, put, copy_files

ROOT = Path(__file__).resolve().parents[1]

def linux_deps(stage, sdk, compiler_root):
    runtime = stage/"lib"
    if not runtime.exists():
        for name in ("liborbit_engine.so.3", "liborbit_host.so.3", "liborbit_rebound.so"):
            put(sdk/"lib"/name, runtime/name)
    for name in ("libstdc++.so.6", "libgcc_s.so.1"):
        put(compiler_root/"lib"/name, runtime/name)
    # Pair the system OpenSSL runtime with its own redistribution notices.
    put(Path("/usr/lib/x86_64-linux-gnu/libcrypto.so.3"),runtime/"libcrypto.so.3")
    # Remove build-time Conda prefixes from the loader search path. Patch
    # only the staging copies, never the source installation or toolchain.
    for f in [*(stage/"bin").iterdir(), *runtime.glob("*.so*"),
              *(stage/"mods").rglob("*.so")]:
        if not f.is_file() or f.is_symlink():
            continue
        runpath = "$ORIGIN/"+os.path.relpath(runtime, f.parent)
        subprocess.run(["patchelf", "--set-rpath", runpath, f], check=True)
        actual = subprocess.check_output(["patchelf", "--print-rpath", f], text=True).strip()
        if actual != runpath:
            raise RuntimeError(f"Unexpected shared library search path for {f.name}")
    put(compiler_root/"share/licenses/libstdc++/RUNTIME.LIBRARY.EXCEPTION",
        stage/"licenses/gcc/runtime-exception.txt")
    put(Path("/usr/share/common-licenses/Apache-2.0"), stage/"licenses/openssl/Apache-2.0.txt")
    put(Path("/usr/share/doc/libssl3t64/copyright"), stage/"licenses/openssl/copyright.txt")
    put(Path("/usr/share/doc/libstdc++6/copyright"), stage/"licenses/gcc/copyright.txt")


def native_files(stage, args, sdk_only):
    sdk = args.sdk.resolve(strict=True)
    windows = args.target == "windows"
    suffix = ".exe" if windows else ""
    if sdk_only:
        if any((sdk/p).exists() for p in ("frontend","mods/orbit_game","share/orbit_viewer")):
            raise ValueError("Build a clean, native-only installation first")
        for tree in ("include","lib","manual"):
            source = sdk/tree
            for item in source.rglob("*"):
                if item.is_symlink() and (item.readlink().is_absolute() or
                        not item.resolve(strict=True).is_relative_to(source)):
                    raise RuntimeError(f"Non-relocatable SDK link: {item}")
            shutil.copytree(source,stage/tree,symlinks=True)
        for name in ("orbit_nbody","orbit_mod_check"):
            put(sdk/"bin"/(name+suffix),stage/"bin"/(name+suffix))
        put(ROOT/"docs/sdk.md",stage/"SDK.md")
        put(ROOT/"platform/mingw-x86_64.cmake",stage/"platform/mingw-x86_64.cmake")
    for name in ("orbit_server","JoltConsumer"):
        put(sdk/"bin"/(name+suffix), stage/"bin"/(name+suffix))
    exclude=("orbit_game",) if getattr(args, "viewer_only", False) else ()
    copy_files(sdk/"mods",stage/"mods",exclude=exclude)
    for name in ("rebound","jolt"):
        copy_files(sdk/"share/orbit_engine"/name,stage/"share/orbit_engine"/name)
    if sdk_only:
        for name in ("sdk","sdk_check"):
            copy_files(sdk/"share/orbit_engine"/name,stage/"share/orbit_engine"/name)
    put(Path("/usr/share/common-licenses/GPL-3"),stage/"licenses/gcc/GPL-3.txt")
    if windows:
        for name in ("liborbit_engine.dll","liborbit_host.dll","liborbit_rebound.dll",
                     "libstdc++-6.dll","libwinpthread-1.dll","libgcc_s_seh-1.dll"):
            put(sdk/"bin"/name,stage/"bin"/name)
        for pkg in ("gcc-mingw-w64-base","mingw-w64-common"):
            put(args.toolroot/"share/doc"/pkg/"copyright",stage/"licenses"/pkg/"copyright.txt")
    else:
        linux_deps(stage,sdk,args.toolroot)
    for doc in ("server/README.md","docs/host.md","docs/mod-validation.md"):
        put(ROOT/doc,stage/"manual"/Path(doc).name)
    if sdk_only and any(p.suffix in {".gd",".gdshader",".godot",".tscn",".pck"} for p in stage.rglob("*")):
        raise RuntimeError("Unexpected client resource in native SDK")


def bundle(args):
    name="OrbitEngine-SDK-1.0.2.0-"+args.target+"-x86_64"
    package(name,args.target,args.output,lambda stage: native_files(stage,args,True),
            ROOT,args.sdk,args.toolroot)


if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--target",choices=("linux","windows"),required=True)
    for key in ("sdk","toolroot","output"):
        parser.add_argument("--"+key,type=Path,required=True)
    bundle(parser.parse_args())
