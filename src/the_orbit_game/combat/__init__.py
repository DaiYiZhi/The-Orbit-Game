"""Value-only gameplay rules. The caller owns time, targeting and per-part state."""

from .health import PartHealth
from .laser import Laser, LaserHit

__all__ = ["Laser", "LaserHit", "PartHealth"]
