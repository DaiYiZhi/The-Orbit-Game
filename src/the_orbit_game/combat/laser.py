"""Continuous laser damage in game points for an already confirmed hit."""

from dataclasses import dataclass
import math

from ._validation import nonnegative
from .health import PartHealth


@dataclass(frozen=True, slots=True)
class LaserHit:
    density: float
    before: PartHealth
    after: PartHealth

    @property
    def damage(self) -> float:
        """Actual HP lost, capped at the part's remaining HP."""
        return self.before.hp - self.after.hp

    @property
    def went_offline(self) -> bool:
        return self.before.hp > 0 and self.after.hp == 0


@dataclass(frozen=True, slots=True, kw_only=True)
class Laser:
    strength: float
    half_distance_m: float

    def __post_init__(self):
        nonnegative("strength", self.strength)
        nonnegative("half_distance_m", self.half_distance_m)
        if self.half_distance_m == 0:
            raise ValueError("Half distance must be positive")

    def density_at(self, distance_m: float) -> float:
        nonnegative("distance_m", distance_m)
        return self.strength * math.exp2(-distance_m / self.half_distance_m)

    def hit(self, part: PartHealth, *, distance_m: float, duration_s: float) -> LaserHit:
        """Resolve one constant-distance interval in simulation seconds."""
        nonnegative("duration_s", duration_s)
        density = self.density_at(distance_m)
        rate = max(0.0, density - part.threshold)
        return LaserHit(density, part, part.take_damage(min(part.hp, rate * duration_s)))
