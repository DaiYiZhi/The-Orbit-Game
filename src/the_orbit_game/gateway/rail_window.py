"""One bounded ephemeris ring per track, shared by all Gateway subscribers."""
from __future__ import annotations

import json
import math
import struct

from the_orbit_game.runtime.future_wire import FUTURE_MAGIC_V2, HEADER_PREFIX, RAIL_WINDOW_MAGIC, pack_future_rows

ROW = 7 * 8
MAX_POINTS = 262144


class RailWindowCache:
    def __init__(self):
        self.header = None
        self.rings = {}
        self.moving = {}
        self.full = None

    def apply(self, payload: bytes) -> bool:
        """Validate the entire cut before changing any resident row. Return True on reset."""
        magic, size, offset = HEADER_PREFIX.unpack_from(payload)
        if (magic != RAIL_WINDOW_MAGIC or size <= 0 or offset != ((HEADER_PREFIX.size+size+7) & ~7)
                or offset > len(payload) or (len(payload)-offset) % ROW):
            raise ValueError("Invalid Rail window framing")
        h = json.loads(payload[HEADER_PREFIX.size:HEADER_PREFIX.size+size])
        w = h["rail_window"]
        first, append, stop, cap = (w[k] for k in ("first", "append", "stop", "capacity"))
        if (not all(type(i) is int for i in (first, append, stop, cap))
                or not 0 <= first <= append <= stop < 2**52 or not 2 <= stop-first <= cap <= 8192
                or not isinstance(w["generation"], str) or not 1 <= len(w["generation"]) <= 64
                or not all(math.isfinite(v) for v in (h["dt"], w["limit"], h["t0"], h["horizon"]))
                or h["dt"] <= 0 or h["horizon"] <= 0 or h.get("trajectory_events")
                or not first*h["dt"] <= h["t0"] <= min(w["limit"], (stop-1)*h["dt"])):
            raise ValueError("Invalid Rail window range")
        reset = first == append
        if not reset:
            old = self.header and self.header["rail_window"]
            if (not old or w["generation"] != old["generation"] or append != old["stop"]
                    or first < old["first"] or cap != old["capacity"] or w["limit"] != old["limit"]
                    or h["dt"] != self.header["dt"] or h["t0"] <= self.header["t0"]):
                raise ValueError("Rail window baseline missing")
        data = memoryview(payload)[offset:]
        fixed, moving, seen = {}, {}, set()
        cursor = 0
        for trail in h["trails"]:
            key = (trail["idx"], trail["id"])
            n = trail["count"]
            if (type(key[0]) is not int or key[0] < 0 or key[0] in seen or not isinstance(key[1], str)
                    or not key[1] or type(n) is not int or not 0 <= n <= 8192
                    or trail["offset"] != cursor or (cursor+n)*ROW > len(data)):
                raise ValueError("Invalid Rail window track")
            seen.add(key[0])
            rows = data[cursor*ROW:(cursor+n)*ROW]
            cursor += n
            if trail["kind"] == "rail":
                if (n != stop-append or n and (
                        struct.unpack_from("<d", rows)[0] != min(w["limit"], append*h["dt"]) or
                        struct.unpack_from("<d", rows, (n-1)*ROW)[0] != min(w["limit"], (stop-1)*h["dt"]))):
                    raise ValueError("Invalid Rail tail")
                fixed[key] = rows
            elif trail["kind"] == "native" and n >= 2:
                moving[key] = bytes(rows)
            else:
                raise ValueError("Invalid Rail window track kind")
        if (not fixed or cursor*ROW != len(data) or len(fixed)*cap+sum(map(len, moving.values()))//ROW > MAX_POINTS
                or not reset and (fixed.keys() != self.rings.keys() or moving.keys() != self.moving.keys())):
            raise ValueError("Invalid Rail window roster or budget")
        if reset:
            self.rings = {key: bytearray(cap*ROW) for key in fixed}
        for key, rows in fixed.items():
            ring = self.rings[key]
            pos = append % cap * ROW
            split = min(len(rows), len(ring)-pos)
            ring[pos:pos+split] = rows[:split]
            ring[:len(rows)-split] = rows[split:]
        self.header, self.moving, self.full = h, moving, None
        if reset:
            # Full FT3 and FT2 share a row layout. Earlier clients ignore the extra metadata.
            self.full = FUTURE_MAGIC_V2 + payload[len(FUTURE_MAGIC_V2):]
        return reset

    def snapshot(self) -> bytes:
        """Materialize only for a late join, a skipped delta, or a legacy subscriber."""
        if self.full is None:
            w = self.header["rail_window"]
            first, stop, cap = w["first"], w["stop"], w["capacity"]
            data, trails = bytearray(), []
            for track in self.header["trails"]:
                key = (track["idx"], track["id"])
                offset = len(data)//ROW
                if key in self.rings:
                    ring = memoryview(self.rings[key])
                    pos, length = first % cap * ROW, (stop-first)*ROW
                    data.extend(ring[pos:pos+length])
                    if pos+length > len(ring):
                        data.extend(ring[:pos+length-len(ring)])
                else:
                    data.extend(self.moving[key])
                trails.append({**track, "offset": offset, "count": len(data)//ROW-offset})
            self.full = pack_future_rows({**self.header, "trails": trails,
                                         "rail_window": {**w, "append": first}}, data)
        return self.full
