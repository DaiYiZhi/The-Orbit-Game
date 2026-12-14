"""Admission checks for static, self-contained glTF 2.0 models before Godot sees them."""
from __future__ import annotations

import json
import struct

import numpy as np

from .flight_levels import _unique_fields


def _require(ok, message="GLB 格式无效"):
    if not ok:
        raise ValueError(message)


def image_pixels(raw, kind):
    """Bound allocation before decoding even a very small compressed file."""
    if kind == "png" and raw.startswith(b"\x89PNG\r\n\x1a\n") and raw[12:16] == b"IHDR":
        w, h = struct.unpack_from(">II", raw, 16)
    elif kind in ("jpg", "jpeg") and raw.startswith(b"\xff\xd8"):
        pos = 2
        while pos+9 <= len(raw):
            _require(raw[pos] == 255, "JPEG 标记无效")
            tag = raw[pos+1]
            if tag == 255:
                pos += 1
                continue
            if tag in (192, 193, 194):
                h, w = struct.unpack_from(">HH", raw, pos+5)
                break
            count = struct.unpack_from(">H", raw, pos+2)[0]
            _require(count >= 2 and tag != 218, "JPEG 帧头无效")
            pos += 2+count
        else:
            raise ValueError("JPEG 帧头缺失")
    else:
        raise ValueError("需要 PNG 或 JPEG 贴图")
    _require(0 < w <= 8192 and 0 < h <= 8192 and w*h <= 33554432, "贴图尺寸超限")
    return w*h


def _at(items, i):
    _require(type(i) is int and 0 <= i < len(items), "GLB 引用越界")
    return items[i]


def _integer(item, key, *, default=None):
    value = item.get(key, default)
    _require(type(value) is int and value >= 0)
    return value


def validate_glb(raw):
    """One static mesh instance with multiple triangle surfaces and baked materials."""
    _require(len(raw) >= 28 and struct.unpack_from("<4sII", raw) == (b"glTF", 2, len(raw)))
    size, tag = struct.unpack_from("<I4s", raw, 12)
    _require(tag == b"JSON" and size % 4 == 0 and size <= min(4 << 20, len(raw)-28))
    doc = json.loads(raw[20:20+size].decode("utf-8"), object_pairs_hook=_unique_fields)
    json.dumps(doc, allow_nan=False)
    data = memoryview(raw)[28+size:]
    _require(struct.unpack_from("<I4s", raw, 20+size) == (len(data), b"BIN\0") and len(data) % 4 == 0)
    _require(doc["asset"]["version"] == "2.0" and len(doc["buffers"]) == 1)
    _require(doc.get("scene", 0) == 0)
    buffer = doc["buffers"][0]
    length = _integer(buffer, "byteLength")
    _require("uri" not in buffer and 0 <= len(data)-length <= 3, "GLB 必须内嵌全部数据")
    _require(not any(doc.get(k) for k in ("skins", "animations", "cameras")),
             "仅支持未压缩的静态 GLB，请移除动画、骨骼、相机和必需扩展")
    extensions = set(doc.get("extensionsUsed", [])) | set(doc.get("extensionsRequired", []))
    _require(extensions <= {"KHR_materials_unlit", "KHR_texture_transform"}, "不支持此 GLB 扩展")
    nodes = doc["nodes"]
    _require(len(doc["scenes"]) == len(doc["meshes"]) == 1 and 0 < len(nodes) <= 64,
             "请合并成单个静态网格，可保留多个材质")
    pending = list(doc["scenes"][0]["nodes"])
    visited = set()
    instances = 0
    while pending:
        index = pending.pop()
        node = _at(nodes, index)
        _require(index not in visited and not any(k in node for k in ("skin", "camera", "extensions")))
        for field, size in (("translation", 3), ("rotation", 4), ("scale", 3), ("matrix", 16)):
            if field in node:
                values = node[field]
                _require(isinstance(values, list) and len(values) == size and
                         all(type(n) in (float, int) and abs(n) <= 1e12 for n in values))
        visited.add(index)
        pending.extend(node.get("children", []))
        if "mesh" in node:
            _require(node["mesh"] == 0)
            instances += 1
    _require(instances == 1 and len(visited) == len(nodes), "GLB 需要一个静态网格实例")
    views = doc["bufferViews"]
    accessors = doc["accessors"]
    _require(len(views) <= 2048 and len(accessors) <= 2048)
    for view in views:
        _require(view["buffer"] == 0 and not view.get("extensions"))
        _require(_integer(view, "byteOffset", default=0)+_integer(view, "byteLength") <= length)
    components = {5120: 1, 5121: 1, 5122: 2, 5123: 2, 5125: 4, 5126: 4}
    allocation = 0
    for attr in accessors:
        view = _at(views, attr["bufferView"])
        count = _integer(attr, "count")
        width = components[attr["componentType"]]*{"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4}[attr["type"]]
        stride = _integer(view, "byteStride", default=width)
        _require("sparse" not in attr and count and width <= stride <= 252)
        _require(_integer(attr, "byteOffset", default=0)+(count-1)*stride+width <= view["byteLength"])
        allocation += count*width
    _require(allocation <= 96 << 20, "网格过大")

    def array(attr, dtype, size):
        view = views[attr["bufferView"]]
        offset = view.get("byteOffset", 0)+attr.get("byteOffset", 0)
        width = np.dtype(dtype).itemsize
        return np.ndarray((attr["count"], size), dtype, data, offset,
                          strides=(view.get("byteStride", width*size), width))

    primitives = doc["meshes"][0]["primitives"]
    _require(0 < len(primitives) <= 64)
    vertices = indices = 0
    for prim in primitives:
        _require(prim.get("mode", 4) == 4 and not prim.get("targets") and not prim.get("extensions"))
        pos = _at(accessors, prim["attributes"]["POSITION"])
        _require(pos["type"] == "VEC3" and pos["componentType"] == 5126)
        vertices += pos["count"]
        _require(vertices <= 1000000 and np.isfinite(array(pos, "<f4", 3)).all(), "顶点无效或超限")
        for key in prim["attributes"].values():
            _require(_at(accessors, key)["count"] == pos["count"])
        count = pos["count"]
        if "indices" in prim:
            idx = _at(accessors, prim["indices"])
            _require(idx["type"] == "SCALAR" and idx["componentType"] in (5121, 5123, 5125))
            count = idx["count"]
            dtype = {5121: "u1", 5123: "<u2", 5125: "<u4"}[idx["componentType"]]
            _require(indices+count <= 3000000 and array(idx, dtype, 1).max() < pos["count"], "顶点索引越界")
        if "material" in prim:
            _at(doc["materials"], prim["material"])
        _require(count % 3 == 0)
        indices += count
        _require(indices <= 3000000, "三角网格超限")
    pixels = 0
    _require(len(doc.get("images", [])) <= 64)
    for image in doc.get("images", []):
        _require("uri" not in image, "贴图必须内嵌在 GLB 中")
        view = _at(views, image["bufferView"])
        start = view.get("byteOffset", 0)
        kind = {"image/png": "png", "image/jpeg": "jpeg"}[image["mimeType"]]
        pixels += image_pixels(bytes(data[start:start+min(view["byteLength"], 1 << 20)]), kind)
        _require(pixels <= 33554432, "GLB 贴图总像素超限")
