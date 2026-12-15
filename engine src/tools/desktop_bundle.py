"""Assemble a local desktop test bundle from a clean CMake installation.

Only the maintainer uses this tool. The extracted C++ and Godot programs
require no Python. Vendored libraries and Godot are never fetched at runtime.
"""
from __future__ import annotations

import argparse
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import zipfile

GODOT = {
    "windows": ("Godot_v4.6.1-stable_win64.exe", "67c63291115c66ebe7145415b5aac235e1667e417d6cd3d1975848670a1d31cbfad111c8231cb53195bb62e6e4fde951d97aaca227736a94f93dcbf8f23b1fbb"),
    "linux": ("Godot_v4.6.1-stable_linux.x86_64", "a76fd0fe1d44a2dd6c065b6f7b434ad75f5593c07bda3d3017f8304f2d069acbcf0f39cb5d0976f0434b56e9ea852032ddbcbdb7e0ce1c75a47e1dacb6794bd7"),
}
ENGINE = Path(__file__).resolve().parents[1]


def digest(path, algorithm="sha256"):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, algorithm).hexdigest()


def put(source: Path, target: Path):
    target.parent.mkdir(parents=True, exist_ok=True)
    if not source.is_file():
        raise RuntimeError(f"Required input missing: {source}")
    shutil.copyfile(source, target)
    target.chmod(0o755 if os.access(source, os.X_OK) else 0o644)


def linux_deps(stage, sdk, compiler_root):
    runtime = stage/"lib"
    for name in ("liborbit_engine.so.1", "liborbit_host.so.1", "liborbit_rebound.so"):
        put(sdk/"lib"/name, runtime/name)
    for name in ("libstdc++.so.6", "libgcc_s.so.1", "libcrypto.so.3"):
        put(compiler_root/"lib"/name, runtime/name)
    # Remove build-time Conda prefixes from the loader search path. Patch
    # only the staging copies, never the source installation or toolchain.
    for f in [stage/"orbit", *(stage/"bin").iterdir(), *runtime.iterdir(),
              *(stage/"mods").rglob("*.so")]:
        if not f.is_file() or f.name == "godot":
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


def prepare(stage, args):
    sdk=args.sdk.resolve(strict=True)
    windows=args.target=="windows"
    suffix=".exe" if windows else ""
    godot, sha512=GODOT[args.target]
    archive=args.resources/(godot+".zip")
    if digest(archive, "sha512")!=sha512:
        raise RuntimeError("Godot archive SHA512 mismatch")
    for name in ("orbit", "bin/orbit_server", "bin/JoltConsumer"):
        put(sdk/(name+suffix), stage/(name+suffix))
    for tree in ("frontend","mods","share"):
        for file in (sdk/tree).rglob("*"):
            if file.is_symlink():
                raise RuntimeError(f"No symlink allowed in {tree}")
            if file.is_file() and ".godot" not in file.parts:
                put(file, stage/file.relative_to(sdk))
    put(sdk/"profile.json",stage/"profile.json")
    put(sdk/"sandbox.json",stage/"sandbox.json")
    for name in ("LICENSE.txt","COPYRIGHT.txt"):
        put(args.resources/name,stage/"licenses/godot"/name)
    put(Path("/usr/share/common-licenses/GPL-3"),stage/"licenses/gcc/GPL-3.txt")
    put(Path("/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc"),
        stage/"frontend/styles/NotoSansCJK-Regular.ttc")
    put(Path("/usr/share/doc/fonts-noto-cjk/copyright"),stage/"licenses/noto/copyright.txt")
    if windows:
        for name in ("liborbit_engine.dll","liborbit_host.dll","liborbit_rebound.dll",
                     "libstdc++-6.dll","libwinpthread-1.dll","libgcc_s_seh-1.dll"):
            put(sdk/"bin"/name,stage/"bin"/name)
        for pkg in ("gcc-mingw-w64-base","mingw-w64-common"):
            put(args.toolroot/"share/doc"/pkg/"copyright", stage/"licenses"/pkg/"copyright.txt")
    else:
        linux_deps(stage,sdk,args.toolroot)
    with zipfile.ZipFile(archive) as z, z.open(godot) as src:
        dest=stage/"bin"/("godot"+suffix)
        with dest.open("xb") as stream:
            shutil.copyfileobj(src,stream)
        dest.chmod(0o755)
    put(ENGINE/"docs/quickstart.txt",stage/"START-HERE.txt")
    for doc in ("server/README.md","docs/host.md","docs/mod-validation.md","docs/game.md"):
        put(ENGINE/doc,stage/"manual"/Path(doc).name)
    # Leave discovery and dependencies in the same layout on both targets.
    entries=sorted(f for f in stage.rglob("*") if f.is_file())
    with (stage/"SHA256SUMS").open("x",encoding="utf-8") as out:
        for path in entries:
            out.write(digest(path)+"  "+path.relative_to(stage).as_posix()+"\n")


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--target", choices=GODOT, required=True)
    for key in ("sdk","resources","toolroot","output"):
        parser.add_argument("--"+key,type=Path,required=True)
    args=parser.parse_args()
    out=args.output.resolve()
    if any(out.is_relative_to(p) for p in (ENGINE.parent,args.sdk.resolve(),args.toolroot.resolve())):
        parser.error("Use a fresh path outside the source, SDK and toolchain")
    out.mkdir(parents=True,exist_ok=True)
    name="Orbit-0.4.0-"+args.target+"-x86_64"
    dest=out/(name+(".zip" if args.target=="windows" else ".tar.gz"))
    if dest.exists():
        parser.error(f"File already exists: {dest}")
    with tempfile.TemporaryDirectory(prefix="orbit-bundle-") as tmp:
        stage=Path(tmp)/name
        prepare(stage,args)
        if args.target=="windows":
            with zipfile.ZipFile(dest,"x",zipfile.ZIP_DEFLATED,compresslevel=5) as z:
                for path in sorted(stage.rglob("*")):
                    if path.is_file():
                        z.write(path, path.relative_to(tmp).as_posix())
        else:
            with tarfile.open(dest,"x:gz",compresslevel=5) as tgz:
                def metadata(info):
                    info.uid=info.gid=0
                    info.uname=info.gname=""
                    return info
                tgz.add(stage,arcname=name,filter=metadata)
    print(digest(dest),dest.name)


if __name__=="__main__":
    main()
