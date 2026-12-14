"""Frame-level bridge to Jolt's authoritative swept-sphere queries."""

from __future__ import annotations

from contextlib import contextmanager
import math
import os
from pathlib import Path
import select
import struct
import subprocess
from threading import Lock

import numpy as np

from the_orbit_game.runtime.paths import runtime_paths


_MAGIC = b"TOG_FLT1"
_INTERVAL = struct.Struct("<dd")
_COUNT = struct.Struct("<I")
_BATCH = struct.Struct("<III")
_HIT = struct.Struct("<IIdI")
_TOTAL = struct.Struct("<Q")
_MARKER = 0xffffffff
_MAX_BODIES = 65536
MAX_BATCH_FRAMES = 256
MAX_BATCH_ROWS = 65536


class JoltContacts:
    def __init__(self, executable: Path | None = None):
        program = executable or os.environ.get("THE_ORBIT_GAME_JOLT_EXECUTABLE") or runtime_paths().app_root / "bin/JoltConsumer"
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

    def _hits(self, body_count, payload, *, interval, owners, radii=None):
        """Drain one complete reply, including all intervals of a batch."""
        frames = len(interval) // _INTERVAL.size
        try:
            self._write(_COUNT.pack(body_count) if radii is None else _BATCH.pack(_MARKER, body_count, frames))
            self._write(interval)
            self._write(owners)
            if radii is not None:
                self._write(radii)
            self._write(payload)
            if self._read_exact(len(interval)) != interval:
                raise RuntimeError("Jolt reply belongs to a different interval")
            tail = b""
            previous = 0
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
                    frame = touching >> 1
                    if not (a < b < body_count and 0.0 <= fraction <= 1.0 and previous <= frame < frames):
                        raise RuntimeError("Invalid Jolt Flight contact")
                    previous = frame
                    yield frame, a, b, fraction, bool(touching & 1)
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
            hits = self._hits(n, rows, interval=interval, owners=owners)
            return next(self._groups(keys, [(start_s, end_s)], hits))

    @contextmanager
    def batch(self, keys, owners, intervals, rows):
        """Stream one chord at a time. Exit verifies the footer even on capture."""
        n, count = len(keys), len(intervals)
        times = np.asarray(intervals, dtype="<f8")
        if (not 0 < count <= MAX_BATCH_FRAMES or not 0 < n <= MAX_BATCH_ROWS // count
                or times.shape != (count, 2) or not np.isfinite(times).all()
                or np.any(times[:, 0] > times[:, 1]) or np.any(times[1:, 0] < times[:-1, 1])
                or owners.shape != (n,) or owners.dtype != np.dtype("<u4") or not owners.flags.c_contiguous
                or rows.shape != (count, n, 7) or rows.dtype != np.dtype("<f8")
                or not np.isfinite(rows).all() or np.any(rows[0, :, 0] <= 0)
                or not np.all(rows[:, :, 0] == rows[0, :, 0])):
            raise ValueError("Invalid flight shape batch")
        radii = np.ascontiguousarray(rows[0, :, 0])
        positions = np.ascontiguousarray(rows[:, :, 1:])
        with self._lock:
            hits = self._hits(n, positions, interval=times.tobytes(), owners=owners, radii=radii)
            try:
                yield self._groups(keys, intervals, hits)
            finally:
                # An authorized port hit can discard the rest of the batch.
                # Never rewind or release the pipe before validating the suffix.
                for _ in hits:
                    pass

    @staticmethod
    def _groups(keys, intervals, hits):
        # Even a bounded input can produce a quadratic number of contacts.
        # Retain a single interval and one record of lookahead.
        hit = next(hits, None)
        for frame, (start, end) in enumerate(intervals):
            group = []
            while hit is not None and hit[0] == frame:
                _, a, b, fraction, touching = hit
                group.append(dict(time_s=start + fraction * (end - start), bodies=[keys[a][0], keys[b][0]],
                                  shapes=[keys[a][1], keys[b][1]], touching=touching))
                hit = next(hits, None)
            group.sort(key=lambda hit: (hit["time_s"], "hull" not in hit["shapes"], hit["bodies"]))
            yield group

    def close(self):
        self.process.stdin.close()
        try:
            self.process.wait(timeout=2)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()
        finally:
            self.process.stdout.close()
