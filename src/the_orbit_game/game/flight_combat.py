"""Per-session combat settings and health. Only the feedback port touches live state."""

from dataclasses import dataclass
from sys import float_info

from the_orbit_game.combat import Laser, LaserHit, PartHealth
from the_orbit_game.ship_feedback import Condition, FeedbackPort
from .flight_feedback import part_catalog


TURRET_LASERS = "orbit.turret_lasers"


@dataclass(frozen=True, slots=True)
class TurretLasers:
    """The v1 ship extension binds lasers to catalog IDs independently of optional HP."""

    half_distance_m: float
    entries: tuple[tuple[str, bool, Laser], ...]

    @classmethod
    def compile(cls, config: dict, ids: frozenset[str]):
        if (not isinstance(config, dict) or config.keys() != {"version", "half_distance_m", "turrets"}
                or type(config["version"]) is not int or config["version"] != 1
                or not isinstance(config["turrets"], dict)):
            raise ValueError(f"Invalid {TURRET_LASERS} v1 settings")
        distance = config["half_distance_m"]
        if type(distance) not in (int, float) or not 0 < distance <= float_info.max:
            raise ValueError(f"Invalid {TURRET_LASERS} half_distance_m")
        entries = []
        for key, row in config["turrets"].items():
            if not isinstance(key, str) or not key.startswith("part.") or key not in ids:
                raise ValueError(f"Unknown turret component {key}")
            if (not isinstance(row, dict) or row.keys() != {"enabled", "strength"}
                    or type(row["enabled"]) is not bool):
                raise ValueError(f"Invalid turret settings for {key}")
            laser = Laser(strength=row["strength"], half_distance_m=distance)
            entries.append((key, row["enabled"], laser))
        return cls(distance, tuple(entries))

    def to_dict(self) -> dict:
        return dict(version=1, half_distance_m=self.half_distance_m,
                    turrets={key: dict(enabled=on, strength=laser.strength)
                             for key, on, laser in self.entries})


@dataclass(frozen=True, slots=True)
class CombatProfile:
    """One immutable ship.json template, shared by all deployments of that type."""

    parts: tuple[tuple[str, PartHealth], ...]
    turret_lasers: TurretLasers | None

    @classmethod
    def compile(cls, config: dict | None, hardware: dict, turret_lasers: dict | None = None):
        if (not isinstance(config, dict) or config.keys() - {"parts", "laser"}
                or not isinstance(config.get("parts"), dict) or not config["parts"]):
            raise ValueError("Expected ship combat.parts and optional combat.laser")
        ids = part_catalog(hardware, "port" in hardware).ids
        unknown = config["parts"].keys() - ids
        if unknown:
            raise ValueError(f"Unknown ship combat part {min(unknown)}")
        try:
            parts = tuple((key, PartHealth.full(**values)) for key, values in config["parts"].items())
            # Check legacy documents, but never bind their summary to any component.
            if turret_lasers is None and "laser" in config:
                Laser(**config["laser"])
            turrets = TurretLasers.compile(turret_lasers, ids) if turret_lasers is not None else None
        except (TypeError, ValueError) as exc:
            raise ValueError(f"Invalid ship combat settings: {exc}") from exc
        return cls(parts, turrets)

    def to_dict(self) -> dict:
        return {"parts": {key: dict(max_hp=p.max_hp, threshold=p.threshold) for key, p in self.parts}}


@dataclass(frozen=True, slots=True)
class AttackTarget:
    body_id: str
    part_id: str


@dataclass(slots=True)
class _Ship:
    parts: dict[str, PartHealth]
    lasers: dict[str, Laser]
    default_target: AttackTarget | None


def _check_target(ships: dict[str, _Ship], source: str, target: AttackTarget) -> None:
    if (not isinstance(target, AttackTarget) or not isinstance(target.body_id, str)
            or not isinstance(target.part_id, str) or target.body_id == source
            or target.body_id not in ships or target.part_id not in ships[target.body_id].parts):
        raise ValueError(f"Invalid attack target for {source}")


def _roster(config: dict, deployments: dict) -> dict[str, _Ship]:
    """Only participation and target selection belong to the level."""
    if (not isinstance(config, dict) or config.keys() != {"ships"}
            or not isinstance(config["ships"], dict) or not config["ships"]):
        raise ValueError("Expected nonempty combat.ships")
    ships = {}
    for key, entry in config["ships"].items():
        if not isinstance(entry, dict) or entry.keys() - {"default_target"}:
            raise ValueError(f"Expected only default_target for {key}. Combat stats belong in ship.json")
        if key not in deployments:
            raise ValueError(f"Unknown combat ship {key}")
        hardware, has_port = deployments[key]
        profile = hardware.get("combat")
        if not isinstance(profile, CombatProfile):
            raise ValueError(f"Missing ship.json combat settings for {key}")
        parts = {k: p for k, p in profile.parts if has_port or not k.startswith("port.")}
        if not parts:
            raise ValueError(f"No configured combat parts installed on {key}")
        try:
            target = AttackTarget(**entry["default_target"]) if "default_target" in entry else None
        except TypeError as exc:
            raise ValueError(f"Invalid default_target for {key}") from exc
        entries = profile.turret_lasers.entries if profile.turret_lasers is not None else ()
        ships[key] = _Ship(parts, {k: laser for k, enabled, laser in entries if enabled}, target)
    for key, ship in ships.items():
        if ship.default_target is not None:
            _check_target(ships, key, ship.default_target)
    return ships


def validate_combat(level: dict, orbits: list, templates: dict) -> None:
    """Validate the actual deployment, including optional ports and ship type overrides."""
    default = level.get("ship_type", "flight")
    overrides = level.get("ship_types", {})
    _roster(level["combat"], {row[0]: (templates[overrides.get(row[0], default)], row[-1] is not None)
                              for row in orbits})


def _condition(part_id: str, health: PartHealth) -> Condition:
    if health.hp == 0:
        return Condition(part_id, "offline", 0.0)
    if health.hp == health.max_hp:
        return Condition(part_id, "intact", 1.0)
    return Condition(part_id, "damaged", health.integrity)


class FlightCombat:
    """The session owner supplies confirmed intervals. No automatic attacks or targeting."""

    def __init__(self, config: dict, bodies: dict, feedback: FeedbackPort):
        self._ships = _roster(config, {key: (body["hardware"], bool(body["port"]))
                                       for key, body in bodies.items() if body["ship"]})
        self._feedback = feedback
        for key, ship in self._ships.items():
            sample = feedback.capture(key)
            feedback.report_conditions(sample, tuple(_condition(k, v) for k, v in ship.parts.items()))

    def available_turrets(self, source: str) -> tuple[str, ...]:
        """A turret without a health gauge is usable unless explicitly reported offline."""
        ship = self._ships.get(source)
        if ship is None or not ship.lasers:
            return ()
        offline = {row.part_id for row in self._feedback.capture(source).conditions if row.status == "offline"}
        return tuple(key for key in ship.lasers if key not in offline
                     and (key not in ship.parts or ship.parts[key].hp > 0))

    def hit(self, source: str, *, distance_m: float, duration_s: float,
            turret_id: str | None = None, target: AttackTarget | None = None) -> LaserHit:
        """Resolve one confirmed turret hit. Never pool intensities across emitters."""
        available = self.available_turrets(source)
        if not available:
            raise ValueError(f"No laser available for {source}")
        if turret_id is None:
            if len(available) != 1:
                raise ValueError(f"Specify turret_id for {source}")
            turret_id = available[0]
        elif turret_id not in available:
            raise ValueError(f"Unavailable laser turret {turret_id} on {source}")
        ship = self._ships[source]
        if target is None:
            target = ship.default_target
        if target is None:
            raise ValueError(f"No attack target for {source}")
        _check_target(self._ships, source, target)
        parts = self._ships[target.body_id].parts
        before = parts[target.part_id]
        hit = ship.lasers[turret_id].hit(before, distance_m=distance_m, duration_s=duration_s)
        if hit.damage:
            sample = self._feedback.capture(target.body_id)
            if _condition(target.part_id, before) not in sample.conditions:
                raise ValueError("Part condition changed outside combat")
            self._feedback.report_conditions(sample, (_condition(target.part_id, hit.after),))
            parts[target.part_id] = hit.after
        return hit
