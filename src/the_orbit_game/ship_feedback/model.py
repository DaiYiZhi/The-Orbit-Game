"""Immutable records exchanged between ship modules, independent of game engines."""
from __future__ import annotations

from dataclasses import dataclass, field
from hashlib import sha256
import json
import math
from typing import Literal, Protocol


def _name(value: str) -> bool:
    return isinstance(value, str) and bool(value.strip()) and value.isprintable()


@dataclass(frozen=True, slots=True)
class Part:
    part_id: str
    name: str

    def __post_init__(self):
        if not _name(self.part_id) or not _name(self.name):
            raise ValueError("Invalid part ID or name")


@dataclass(frozen=True, slots=True)
class Catalog:
    """Shared per type. A model reload never edits this deployment record."""
    parts: tuple[Part, ...]
    revision: str = field(init=False)
    ids: frozenset[str] = field(init=False, repr=False)

    def __post_init__(self):
        if not isinstance(self.parts, tuple) or not self.parts or not all(isinstance(p, Part) for p in self.parts):
            raise ValueError("Expected an immutable part catalog")
        parts = tuple(sorted(self.parts, key=lambda part: part.part_id))
        ids = frozenset(p.part_id for p in parts)
        if len(ids) != len(parts):
            raise ValueError("Duplicate part ID")
        packed = json.dumps([(p.part_id, p.name) for p in parts], ensure_ascii=False, separators=(",", ":"))
        object.__setattr__(self, "parts", parts)
        object.__setattr__(self, "ids", ids)
        object.__setattr__(self, "revision", sha256(packed.encode("utf-8")).hexdigest())


@dataclass(frozen=True, slots=True)
class Frame:
    stream_instance_id: str
    frame_sequence: int
    t: float
    origin_revision: int
    motion_revision: int
    context_revision: int

    def __post_init__(self):
        versions = (self.frame_sequence, self.origin_revision, self.motion_revision, self.context_revision)
        if (not _name(self.stream_instance_id) or any(type(v) is not int or v < 0 for v in versions)
                or type(self.t) not in (int, float) or not math.isfinite(self.t) or self.t < 0):
            raise ValueError("Invalid feedback frame")


@dataclass(frozen=True, slots=True)
class Condition:
    """Explicit reports only. Integrity is an optional fraction, never inferred."""
    part_id: str
    status: Literal["unknown", "intact", "damaged", "offline"]
    integrity: float | None = None

    def __post_init__(self):
        if not _name(self.part_id) or self.status not in ("unknown", "intact", "damaged", "offline"):
            raise ValueError("Invalid part condition")
        if self.integrity is not None and (type(self.integrity) not in (int, float)
                or not 0 <= self.integrity <= 1 or self.status == "unknown"):
            raise ValueError("Invalid part integrity")


@dataclass(frozen=True, slots=True)
class ShipSample:
    frame: Frame
    body_id: str
    ship_type: str
    catalog: Catalog
    sequence: int
    conditions: tuple[Condition, ...]


@dataclass(frozen=True, slots=True)
class Change:
    sequence: int
    frame: Frame
    condition: Condition


class FeedbackPort(Protocol):
    """Capture and report on the session owner. Workers get only value records."""

    def capture(self, body_id: str) -> ShipSample: ...

    def report_conditions(self, sample: ShipSample, changes: tuple[Condition, ...]) -> int: ...
