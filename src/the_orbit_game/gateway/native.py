"""Native JSON encoding for clients that consume full state records."""
from __future__ import annotations

import ctypes as ct
import json
import numpy as np

from the_orbit_game.maneuvers.native import DisplayBody, DisplayJson, DisplayThrust, NativeContext, library


def _number(value):
    try:
        return float(value)
    except (TypeError, ValueError):
        return 0.


def _object_prefix(metadata, exclude):
    """Leave an escaped JSON object open for the native numeric fields."""
    static = {key: value for key, value in metadata.items() if key not in exclude}
    encoded = json.dumps(static, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode(
        "utf-8", errors="backslashreplace")
    return encoded[:-1] + (b"," if static else b"")


class LegacyKinematicCatalog:
    """Prepared metadata shared by successive legacy conversions of one catalog."""

    def __init__(self, metadata, dynamic_keys):
        self.bodies = (DisplayBody * len(metadata))()
        self.slots = {}
        order = sorted(range(len(metadata)), key=lambda i: metadata[i]["idx"])
        ids = [int(body["idx"]) for body in metadata]
        last = {ids[i]: sorted_row for sorted_row, i in enumerate(order)}
        # Public IDs remain in the JSON metadata with their full precision.
        # The kernel only needs equality groups plus the last gravity row per ID.
        groups = {key: i for i, key in enumerate(last)}
        for sorted_row, i in enumerate(order):
            body = metadata[i]
            self.bodies[i] = DisplayBody(sorted_row, last[ids[i]], groups[ids[i]], _number(body.get("m")),
                                         _object_prefix(body, dynamic_keys))
            self.slots.setdefault(body["body_id"], []).append(i)

    def encode(self, frame, gravity_constant):
        rows = np.ascontiguousarray(frame.rows, dtype=np.float64)
        if rows.shape != (len(self.bodies), 6):
            raise ValueError("Kinematic frame does not match its catalog")
        prefix = _object_prefix(frame.header, {"bodies"}) + b'"bodies":['
        thrust = None
        for key, acceleration in frame.header.get("thrust_acceleration", {}).items():
            slots = self.slots.get(key)
            if not slots:
                continue
            x, y, z = acceleration
            # Keep supplied JSON number types, including integral values larger
            # than 2**53. Only the force calculation needs a double conversion.
            fields = json.dumps(dict(ngax=x, ngay=y, ngaz=z), allow_nan=False, separators=(",", ":"))
            entry = DisplayThrust((ct.c_double * 3)(x, y, z), ("," + fields[1:-1]).encode("ascii"))
            if thrust is None:
                thrust = (DisplayThrust * len(self.bodies))()
            for slot in slots:
                thrust[slot] = entry

        lib = library()
        result = DisplayJson()
        status = lib.the_orbit_game_fc_display_json(self.bodies, rows.ctypes.data_as(ct.POINTER(ct.c_double)),
                                          len(self.bodies), _number(gravity_constant), thrust, prefix,
                                          ct.byref(result))
        if status == 9:
            raise ValueError("Non-finite kinematic JSON value")
        NativeContext.check(status)
        try:
            return ct.string_at(result.data, result.size).decode("utf-8")
        finally:
            lib.the_orbit_game_fc_display_json_free(result.owner)
