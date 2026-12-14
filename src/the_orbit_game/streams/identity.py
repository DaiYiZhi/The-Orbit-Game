"""Shared stream body lookup and creation rules."""
from __future__ import annotations

from collections.abc import Callable, Iterable, Sequence
import sys

from the_orbit_game.streams.options import command_number
from the_orbit_game.streams.visual import normalize_visual


def normalize_id(value):
    return str(value or "").strip().lower().replace(" ", "_")


def sanitize_body_id(value, fallback):
    raw = str(value or "").strip() or fallback
    cleaned = ("_" if char.isspace() else char for char in raw
               if char.isalnum() or char in "_.-" or char.isspace())
    return "".join(cleaned).strip("._-") or fallback


class BodyCatalog:
    """Resolve IDs against the current source indices at a command boundary."""

    def __init__(self, entries: Iterable[tuple[int, str, str | None]]):
        self.ids = {}
        self._exact = {}
        self._aliases = {}
        self._names = set()
        for index, body_id, display_name in entries:
            self.ids[index] = body_id
            self._exact.setdefault(body_id, index)
            self._names.add(normalize_id(body_id))
            for name in (body_id, display_name):
                if name:
                    self._aliases.setdefault(normalize_id(name), index)

    def _lookup(self, name: str) -> int:
        if not isinstance(name, str) or not name.strip():
            return -1
        if name in self._exact:
            return self._exact[name]
        return self._aliases.get(normalize_id(name), -1)

    def _index(self, command: dict, *keys: str) -> int:
        for key in keys:
            index = int(command_number(command, key, -1))
            if index in self.ids:
                return index
        return -1

    def visual_index(self, command: dict) -> int:
        # An explicit ID must never recolor an unrelated row after a reconnect.
        if command.get("body_id"):
            return self._lookup(command["body_id"])
        return self._index(command, "idx", "source_index", "frame_idx")

    def _unique_id(self, requested: str, fallback: str) -> str:
        base = candidate = sanitize_body_id(requested, fallback)
        suffix = 1
        while normalize_id(candidate) in self._names:
            suffix += 1
            candidate = f"{base}_{suffix}"
        return candidate

    def spawn(self, args, command: dict, index: int,
              frame_state: Callable[[int], Sequence[float]]) -> tuple[dict, tuple[float, ...]] | None:
        group = str(command.get("group") or "probe").strip().lower()
        if group not in {"ship", "probe", "debris"}:
            group = "probe"
        body_id = self._unique_id(command.get("body_id"), f"{group}_{index}")
        mode = str(command.get("frame_mode") or "inertial").strip().lower() or "inertial"
        frame = self._lookup(command.get("frame_body_id"))
        if frame < 0:
            frame = self._index(command, "frame_idx")
        if frame < 0 and mode != "inertial":
            print(f"[stream] rejected add_body {body_id!r}: missing {mode} frame "
                  f"{command.get('frame_body_id')!r}/{command.get('frame_idx')!r}", file=sys.stderr)
            return None
        base = frame_state(frame) if frame >= 0 else (0.0,) * 6
        scale = float(args.position_scale or 1.0)
        state = tuple(float(origin) + command_number(command, key) / scale
                      for origin, key in zip(base, ("x", "y", "z", "vx", "vy", "vz"), strict=True))
        radius = max(0.0, command_number(command, "radius", args.default_radius * args.radius_scale))
        radius /= float(args.radius_scale or 1.0)
        metadata = {
            "body_id": body_id,
            "display_name": str(command.get("display_name") or body_id).strip() or body_id,
            "radius": radius,
            "visual": normalize_visual(command.get("visual"), radius),
            "tags": {
                "group": group,
                "source": "runtime",
                "dynamic": True,
                "frame_mode": mode,
                "frame_idx": frame if frame >= 0 else None,
                "frame_body_id": command.get("frame_body_id"),
                "maneuver_dry_mass_kg": max(1.0, command_number(command, "dry_mass_kg", 850.0)),
                "maneuver_fuel_mass_kg": max(0.0, command_number(command, "fuel_mass_kg", 100.0)),
            },
        }
        return metadata, state
