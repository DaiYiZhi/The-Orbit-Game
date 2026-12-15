"""Per-window appearance snapshots. The physics world never reads the live cache."""
from __future__ import annotations

import asyncio
import hashlib
import json
import logging
import math
import os
from pathlib import Path
import re
import stat
import struct
import tempfile
import threading

from the_orbit_game.runtime.paths import runtime_paths
from .flight_glb import image_pixels, validate_glb
from .flight_levels import _unique_fields
from .flight_ship import asset_parts, ship_visual

_ERRORS = (ValueError, KeyError, TypeError, IndexError, AttributeError, OSError, ArithmeticError, RecursionError, struct.error)


def _rotation_limits(doc):
    """Publish visual stops by stable instance ID, never as physics data."""
    catalog = doc.get("extensions", {}).get("orbit.rotation_constraints")
    if catalog is None:
        return {}
    if (not isinstance(catalog, dict) or type(catalog.get("version")) is not int
            or catalog["version"] != 1 or catalog.get("frame") != "body"
            or not isinstance(catalog.get("joints"), dict) or len(catalog["joints"]) > 64):
        raise ValueError("无效旋转约束目录")
    result = {}
    for key, entry in catalog["joints"].items():
        lo, hi, rest = entry["min_deg"], entry["max_deg"], entry["rest_deg"]
        angles = [rest] + [v for v in (lo, hi) if v is not None]
        if (not re.fullmatch(r"[a-z][a-z0-9_-]{0,62}", key) or type(entry["enabled"]) is not bool
                or any(type(v) not in (int, float) or not -360 <= v <= 360 for v in angles)
                or lo is not None and lo > rest or hi is not None and rest > hi
                or lo is not None and hi is not None and hi-lo > 360):
            raise ValueError("无效旋转限位或静止角")
        result[key] = dict(minDeg=lo, maxDeg=hi, restDeg=rest, enabled=entry["enabled"])
    return result


def _file(directory, name, limit):
    path = directory
    for part in asset_parts(name):
        path /= part
        if path.is_symlink():
            raise ValueError("资源不允许使用链接")
    info = path.stat()
    if not stat.S_ISREG(info.st_mode) or info.st_size > limit:
        raise ValueError("文件类型或大小超限")
    return path, (info.st_ino, info.st_mtime_ns, info.st_ctime_ns, info.st_size)


def _read(directory, name, limit, stamp):
    # Walk from the package root without following a swapped subdirectory.
    fd = os.open(directory, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        parts = asset_parts(name)
        for part in parts[:-1]:
            child = os.open(part, os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
            os.close(fd)
            fd = child
        with os.fdopen(os.open(parts[-1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd), "rb") as f:
            if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
                raise ValueError("需要普通文件")
            raw = f.read(limit+1)
    finally:
        os.close(fd)
    if len(raw) != stamp[-1] or _file(directory, name, limit)[1] != stamp:
        raise ValueError("文件仍在写入")
    return raw


def _packages(root):
    if not root or root.is_symlink() or not root.is_dir():
        return {}
    return {p.name: p for p in root.iterdir() if re.fullmatch(r"[a-z0-9][a-z0-9_-]*", p.name)
            and not p.is_symlink() and p.is_dir()}


class FlightAssets:
    """One writer, immutable blobs, atomic catalogue. No external paths on the wire."""

    def __init__(self, data_root):
        self.builtin = runtime_paths().app_root / "resources"
        self.user = Path(data_root) if data_root else None
        self.active = frozenset()
        self._stop = threading.Event()
        self._thread = None
        self._cache = {}
        self._previous = {}
        self._bad = {}
        self._index = None

    def start(self):
        self._temp = tempfile.TemporaryDirectory(prefix="orbit-art-")
        self.directory = Path(self._temp.name)
        self._thread = threading.Thread(target=self._watch, name="flight-art", daemon=True)
        self._thread.start()
        return str(self.directory)

    async def close(self):
        if self._thread:
            self._stop.set()
            await asyncio.to_thread(self._thread.join)
            self._thread = None
            self._temp.cleanup()

    def _watch(self):
        while not self._stop.is_set():
            try:
                self.scan()
            except _ERRORS:
                logging.exception("Cannot refresh flight appearances")
            self._stop.wait(.25)

    def _publish(self, name, raw):
        scratch = self.directory / "writing.tmp"
        scratch.write_bytes(raw)
        scratch.replace(self.directory / name)

    def _asset(self, key, folder, ident, ship):
        entry = "ship.json" if ship else "visual.json"
        _, stamp = _file(folder, entry, 1 << 20)
        cached = self._cache.get(key)
        if cached and cached[0] == (folder, stamp):
            spec = cached[1]
        else:
            doc = json.loads(_read(folder, entry, 1 << 20, stamp).decode("utf-8-sig"),
                             object_pairs_hook=_unique_fields)
            if ship:
                if doc.get("id", ident if "schema" not in doc else None) != ident:
                    raise ValueError("船型 ID 与目录不符")
                visual = doc.get("visual")
                if "visual" not in doc:
                    return None
                if str(visual.get("model_path", "")).startswith("res://"):
                    if key.startswith("ship/personal:"):
                        raise ValueError("个人船型需要相对 GLB 路径")
                    return None
                spec = dict(ship_visual(visual), mode="mesh")
                stops = _rotation_limits(doc)
                if stops:
                    spec["rotation_limits"] = stops
            elif doc["mode"] == "globe":
                spec = dict(mode="globe", model_path=doc["albedo"])
            elif doc["mode"] == "mesh":
                radius = doc.get("reference_radius", 1.)
                if type(radius) not in (int, float) or not math.isfinite(radius) or not 1e-12 <= radius <= 1e12:
                    raise ValueError("参考半径无效")
                spec = dict(ship_visual({k: v for k, v in doc.items() if k not in ("mode", "reference_radius")}),
                            mode="mesh", reference_radius=radius)
            else:
                raise ValueError("未知天体外观模式")
            cached = None
        name = spec["model_path"]
        suffix = Path(name).suffix
        mesh = spec["mode"] == "mesh"
        if suffix not in ((".glb",) if mesh else (".png", ".jpg", ".jpeg")):
            raise ValueError("外观文件扩展名无效")
        _, file_stamp = _file(folder, name, 64 << 20)
        if cached and file_stamp == cached[2]:
            return cached[3]
        version = (folder, stamp, file_stamp)
        if key in self._bad and self._bad[key][0] == version:
            raise ValueError(self._bad[key][1])
        raw = _read(folder, name, 64 << 20, file_stamp)
        digest = hashlib.sha256(raw).hexdigest()+suffix
        if not (self.directory / digest).exists():
            try:
                if mesh:
                    validate_glb(raw)
                else:
                    image_pixels(raw, suffix[1:])
            except _ERRORS as exc:
                self._bad[key] = (version, str(exc))
                raise
            self._publish(digest, raw)
        if _file(folder, entry, 1 << 20)[1] != stamp:
            raise ValueError("外观定义仍在写入")
        result = dict(spec, file=digest)
        self._cache[key] = ((folder, stamp), spec, file_stamp, result)
        return result

    def scan(self):
        refresh = self.directory / "rescan"
        if refresh.exists():
            refresh.unlink(missing_ok=True)
            self._cache.clear()
            self._bad.clear()
        personal = _packages(self.user / "ships") if self.user else {}
        choices = sorted("personal:"+name for name, folder in personal.items()
                         if name[0].isalpha() and (folder / "ship.json").is_file()
                         and not (folder / "ship.json").is_symlink())
        installed = _packages(self.builtin / "ships")
        bodies = _packages(self.builtin / "bodies")
        if self.user:
            bodies.update(_packages(self.user / "bodies"))
        sources = {"body/"+k: (v, k, False) for k, v in bodies.items()}
        for kind in sorted(self.active):
            ident = kind.removeprefix("personal:")
            folder = (personal if ident != kind else installed).get(ident)
            if folder:
                sources["ship/"+kind] = (folder, ident, True)
        assets, errors = {}, {}
        for key, args in sources.items():
            try:
                item = self._asset(key, *args)
                if item:
                    assets[key] = item
            except _ERRORS as exc:
                errors[key] = str(exc)[:200]
                if key in self._previous:
                    assets[key] = self._previous[key]
        index = dict(choices=choices, assets=assets, errors=errors)
        if index != self._index:
            self._publish("index.json", json.dumps(index, ensure_ascii=False, allow_nan=False).encode())
            self._index = index
            self._previous = assets
        self._cache = {k: v for k, v in self._cache.items() if k in assets}
        self._bad = {k: v for k, v in self._bad.items() if k in errors}
        used = {row["file"] for row in assets.values()}
        for blob in self.directory.iterdir():
            if blob.name not in used and blob.name not in ("index.json", "rescan"):
                blob.unlink(missing_ok=True)
