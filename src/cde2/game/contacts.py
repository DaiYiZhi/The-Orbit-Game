"""Frame-level bridge to Jolt's authoritative swept-sphere queries."""

from __future__ import annotations

import math
import os
from pathlib import Path
import select
import struct
import subprocess
from threading import Lock

import numpy as np

from cde2.runtime.paths import runtime_paths


_MAGIC = b"CDE2FLT1"
_INTERVAL = struct.Struct("<dd")
_COUNT = struct.Struct("<I")
_HIT = struct.Struct("<IIdI")
_TOTAL = struct.Struct("<Q")
_MARKER = 0xffffffff
_MAX_BODIES = 65536


class JoltContacts:
    def __init__(self, executable: Path | None = None):
        program = executable or os.environ.get("CDE2_JOLT_EXECUTABLE") or runtime_paths().app_root / "bin/JoltConsumer"
        self._lock = Lock()
        self.process = subprocess.Popen([str(program), "--flight-frames"], bufsize=0,
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.last_candidate_count = 0
        try:
            os.set_blocking(self.process.stdin.fileno(), False)
            if self._read_exact(len(_MAGIC)) != _MAGIC:
                raise RuntimeError("Unexpected Jolt Flight protocol")
        except BaseException:
            self.close()
            raise

    def _read(self, size):
        if not select.select([self.process.stdout], [], [], 5)[0]:
            raise RuntimeError("Jolt Flight query timed out")
        data = os.read(self.process.stdout.fileno(), size)
        if not data:
            raise RuntimeError("Jolt Flight process exited before completing a frame")
        return data

    def _read_exact(self, size):
        data = bytearray()
        while len(data) < size:
            data.extend(self._read(size - len(data)))
        return data

    def _write(self, data):
        fd = self.process.stdin.fileno()
        remaining = memoryview(data).cast("B")
        while remaining:
            if not select.select([], [fd], [], 5)[1]:
                raise RuntimeError("Jolt Flight input timed out")
            sent = os.write(fd, remaining)
            remaining = remaining[sent:]

    def _hits(self, body_count, payload, *, interval, owners):
        """Drain one reply completely before allowing another frame onto the pipe."""
        try:
            self._write(_COUNT.pack(body_count))
            self._write(interval)
            self._write(owners)
            self._write(payload)
            if self._read_exact(_INTERVAL.size) != interval:
                raise RuntimeError("Jolt reply belongs to a different interval")
            tail = b""
            while True:
                data = tail + self._read(64 * 1024)
                offset = 0
                while len(data) - offset >= _HIT.size:
                    a, b, fraction, touching = _HIT.unpack_from(data, offset)
                    offset += _HIT.size
                    if a == _MARKER:
                        if b == 0:  # Progress during a long search without hits.
                            continue
                        if b != _MARKER:
                            raise RuntimeError("Invalid Jolt Flight control record")
                        footer = data[offset:]
                        if len(footer) > _TOTAL.size:
                            raise RuntimeError("Trailing bytes in Jolt Flight reply")
                        footer += self._read_exact(_TOTAL.size - len(footer))
                        self.last_candidate_count, = _TOTAL.unpack(footer)
                        return
                    if not (a < b < body_count and 0.0 <= fraction <= 1.0 and touching in (0, 1)):
                        raise RuntimeError("Invalid Jolt Flight contact")
                    yield a, b, fraction, bool(touching)
                tail = data[offset:]
        except BaseException:
            # A partially written request or partially consumed reply cannot be retried.
            self.close()
            raise

    def shapes(self, keys, owners, rows, start_s, end_s):
        """Run a stateless Jolt sweep. Keys are (stable body ID, shape ID)."""
        n = len(keys)
        if (n > _MAX_BODIES or rows.shape != (n, 7) or rows.dtype != np.dtype("<f8")
                or not rows.flags.c_contiguous or owners.shape != (n,) or owners.dtype != np.dtype("<u4")
                or not owners.flags.c_contiguous or not np.isfinite(rows).all() or np.any(rows[:, 0] <= 0)
                or not math.isfinite(start_s) or not math.isfinite(end_s) or end_s < start_s):
            raise ValueError("Invalid flight shape frame")
        interval = _INTERVAL.pack(start_s, end_s)
        with self._lock:
            hits = list(self._hits(n, rows, interval=interval, owners=owners))
        results = [
            dict(time_s=start_s + fraction * (end_s - start_s), bodies=[keys[a][0], keys[b][0]],
                 shapes=[keys[a][1], keys[b][1]], touching=touching)
            for a, b, fraction, touching in hits
        ]
        # Never prefer capture over a simultaneous hull strike.
        results.sort(key=lambda hit: (hit["time_s"], "hull" not in hit["shapes"], hit["bodies"]))
        return results

    def close(self):
        self.process.stdin.close()
        try:
            self.process.wait(timeout=2)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()
        finally:
            self.process.stdout.close()
