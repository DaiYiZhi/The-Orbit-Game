"""Common offline archive primitives. The programs in the package require no Python."""
import hashlib
import os
from pathlib import Path
import shutil
import tarfile
import tempfile
import zipfile

def digest(path, algorithm="sha256"):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, algorithm).hexdigest()


def put(source: Path, target: Path):
    target.parent.mkdir(parents=True, exist_ok=True)
    if not source.is_file():
        raise RuntimeError(f"Required input missing: {source}")
    shutil.copyfile(source, target)
    target.chmod(0o755 if os.access(source, os.X_OK) else 0o644)


def copy_files(source, target, *, exclude=()):
    if source.is_symlink() or not source.is_dir():
        raise RuntimeError(f"Invalid package directory {source}")
    for item in source.rglob("*"):
        if any(item.is_relative_to(source/key) for key in exclude):
            continue
        if item.is_symlink():
            raise RuntimeError(f"Symlink in package: {item}")
        if item.is_file() and ".godot" not in item.parts and "__pycache__" not in item.parts:
            put(item, target/item.relative_to(source))


def checksums(stage):
    with (stage/"SHA256SUMS").open("x",encoding="utf-8") as manifest:
        for p in sorted(stage.rglob("*")):
            if p.is_file() and p != stage/"SHA256SUMS":
                manifest.write(digest(p)+"  "+p.relative_to(stage).as_posix()+"\n")


def package(name,target,output,prepare,*inputs):
    out=output.resolve()
    if any(out.is_relative_to(p.resolve()) for p in inputs):
        raise ValueError("Select an output directory outside the sources and inputs")
    out.mkdir(parents=True,exist_ok=True)
    dest=out/(name+(".zip" if target=="windows" else ".tar.gz"))
    if dest.exists():
        raise FileExistsError(dest)
    with tempfile.TemporaryDirectory(prefix="orbit-bundle-") as tmp:
        stage=Path(tmp)/name
        stage.mkdir()
        prepare(stage)
        checksums(stage)
        if target=="windows":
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
