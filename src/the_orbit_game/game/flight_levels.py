"""Read-only flight level descriptions and deterministic, SI deployment."""
from __future__ import annotations

from copy import deepcopy
from functools import lru_cache
import json
import logging
import math
from pathlib import Path
from random import Random
import re

import numpy as np

from the_orbit_game.runtime.paths import runtime_paths
from the_orbit_game.streams.rail_gravity import source_gravity_constant
from the_orbit_game.streams.rail_table import read_rail_header
from .flight_attitude import Attitude, pointing, product, rotation
from .flight_performance import performance, turn_limits
from .flight_ship import compile_ship, ship_visual


def _filename(name):
    if (not isinstance(name, str) or name in {"", ".", ".."} or name != Path(name).name
            or any(c in name for c in ("\\", ":", "\x00")) or not name.isprintable()):
        raise ValueError("Invalid flight fixture name")
    return name


def level_file(name):
    return runtime_paths().examples_root / "levels" / _filename(name)


def _unique_fields(fields):
    result = {}
    for key, value in fields:
        if key in result:
            raise ValueError(f"Duplicate JSON field {key!r}")
        result[key] = value
    return result


def _load(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"Expected a regular file for {path.name}")
    document = json.loads(path.read_text(encoding="utf-8-sig"), object_pairs_hook=_unique_fields)
    if not isinstance(document, dict):
        raise ValueError(f"Expected a JSON object in {path.name}")
    # Prevent nonfinite JSON extensions or unpaired surrogates from poisoning
    # the UTF-8 menu payload, including in extension fields.
    json.dumps(document, allow_nan=False, ensure_ascii=False).encode("utf-8")
    return document


def _text(value):
    return isinstance(value, str) and bool(value.strip())


def _finite(value):
    return type(value) in (float, int) and math.isfinite(value)


def _range(value, *, inclination=False):
    if not isinstance(value, list) or len(value) != 2 or not all(map(_finite, value)):
        raise ValueError("Expected two finite orbit limits")
    low, high = value
    if not (0 <= low <= high <= 180 if inclination else 0 < low <= high):
        raise ValueError("Invalid orbit limits")
    return low, high


def _slots(scene, members, rng):
    """Assign distinct circular shells within each populated region."""
    if "regions" not in scene:
        # Original single-primary scenes draw altitude, inclination and both
        # angles together for each ordinary ship. Keep their seeded sequence.
        for _ in range(scene["count"]):
            yield scene["primary"], None
        return
    seen = set()
    start = 1
    for region in scene["regions"]:
        primary, count = region["primary"], region["count"]
        low, high = _range(region["altitude_range_km"])
        if (not _text(primary) or not _text(region.get("label", primary))
                or primary in seen or type(count) is not int or count <= 0
                or start+count-1 > scene["count"] or low == high):
            raise ValueError("Invalid orbital region")
        seen.add(primary)
        indices = range(start, start+count)
        paired = sum(i in indices for i in members)
        if paired and (paired != len(members) or primary != scene["primary"]):
            raise ValueError("Both docking ships must orbit the deployment primary")
        # Reserve one common orbit for the docking pair. Other ships have
        # evenly spaced radii and independently seeded orientations and phases.
        n = count-paired
        heights = [low + (high-low)*i/max(1, n-1) for i in range(n)]
        rng.shuffle(heights)
        for i in indices:
            yield primary, None if i in members else heights.pop()
        start += count
    if start-1 != scene["count"] or scene["primary"] not in seen:
        raise ValueError("Orbital regions do not cover the declared deployment")


def _orbits(scene):
    rng = Random(scene["seed"])
    pair = scene.get("pair", {})
    members = pair.get("indices", ())
    if "pair" in scene:
        if (not isinstance(members, list) or len(members) != 2
                or any(type(i) is not int or not 1 <= i <= scene["count"] for i in members)
                or members[0] == members[1] or not isinstance(pair["names"], list)
                or len(pair["names"]) != 2 or not all(map(_text, pair["names"]))
                or not _finite(pair["tilt_deg"])
                or any(not _finite(pair[k]) or pair[k] <= 0 for k in ("altitude_km", "separation_m"))):
            raise ValueError("Invalid deployment pair")
    for index, (primary, altitude) in enumerate(_slots(scene, members, rng), 1):
        body_id = scene["prefix"] + f"{index:02}"
        if index in members:
            side = members.index(index)
            yield body_id, pair["names"][side], pair["altitude_km"], 0., 0., 0., primary, side
        else:
            if altitude is None:
                altitude = rng.uniform(*scene["altitude_range_km"])
            inclination = math.radians(rng.uniform(*scene["inclination_range_deg"]))
            yield body_id, body_id, altitude, inclination, rng.random()*math.tau, rng.random()*math.tau, primary, None


def _validate_hardware(specs):
    """Check SI hardware at load time, including optional steering capabilities."""
    if not isinstance(specs, dict):
        raise ValueError("Expected ship hardware")

    def positive(field, *, zero=False):
        value = specs.get(field)
        if not _finite(value) or value < 0 or (not zero and value == 0):
            raise ValueError(f"Invalid ship {field}")
        return value

    for field in ("dry_mass_kg", "fuel_mass_kg", "isp_s", "thrust_n", "turn_deg_s", "radius_m"):
        positive(field)
    if "turn_delay_s" in specs:
        positive("turn_delay_s", zero=True)
    if "gimbal_deg" in specs and positive("gimbal_deg", zero=True) >= 90.:
        raise ValueError("Invalid ship gimbal_deg")
    if specs.get("gimbal_deg") or "gimbal_rate_deg_s" in specs:
        positive("gimbal_rate_deg_s")
    if any(key in specs for key in ("torque_nm", "dry_inertia_kg_m2", "fuel_inertia_m2")):
        positive("torque_nm")
        positive("dry_inertia_kg_m2")
        positive("fuel_inertia_m2", zero=True)
    # Check both ends of the fuel ledger. Finite JSON scalars can still
    # overflow derived telemetry or underflow the rate used for steering.
    dry = specs["dry_mass_kg"]
    for fuel in (specs["fuel_mass_kg"], 0.):
        values = performance(specs, dry, fuel)
        if (any(v is not None and not _finite(v) for v in values.values())
                or values["angular_acceleration_rad_s2"] == 0.
                or (fuel and not values["mass_flow_kg_s"])):
            raise ValueError("Invalid derived ship performance")
    if not _finite(specs["thrust_n"]/dry) or not math.radians(specs["turn_deg_s"]):
        raise ValueError("Invalid ship acceleration or turning rate")
    if "docking_radius_m" in specs:
        positive("docking_radius_m")
    if "port" not in specs:
        return
    port = specs["port"]
    if not isinstance(port, dict) or not _text(port.get("id")):
        raise ValueError("Invalid ship port")
    for field in ("position_m", "normal", "up"):
        v = port.get(field)
        if not isinstance(v, list) or len(v) != 3 or not all(map(_finite, v)):
            raise ValueError(f"Invalid ship port {field}")
    if (port["normal"] != [0, 0, -1] or port["up"] != [0, 1, 0] or port["position_m"][:2] != [0, 0]
            or -port["position_m"][2] <= positive("docking_radius_m")
            or not _finite(port.get("radius_m")) or port["radius_m"] <= 0):
        raise ValueError("Invalid ship port geometry")


def _ship_hardware(name, data_root=None):
    """Resolve an installed type or explicitly selected personal package."""
    directory = runtime_paths().app_root / "resources" / "ships"
    personal = isinstance(name, str) and name.startswith("personal:")
    if personal:
        name = name.removeprefix("personal:")
        if data_root is None or not re.fullmatch(r"[a-z][a-z0-9_-]*", name):
            raise ValueError("Invalid personal ship ID")
        directory = Path(data_root) / "ships"
    if directory.parent.is_symlink() or directory.is_symlink():
        raise ValueError("Invalid ship resources directory")
    package = directory / _filename(name)
    flat = directory / (name+".json")
    if package.is_symlink():
        raise ValueError("Invalid ship directory link")
    if package.exists() or personal:
        if flat.exists() or flat.is_symlink():
            raise ValueError(f"Duplicate ship type {name!r}")
        specs = _load(package / "ship.json")
        if "visual" in specs and (personal or "schema" not in specs):
            visual = specs["visual"]
            if not isinstance(visual, dict) or not str(visual.get("model_path", "")).endswith(".glb"):
                raise ValueError("Expected relative GLB asset")
            if "schema" not in specs:
                # Legacy hardware stays identical to the inline catalogue.
                ship_visual(specs.pop("visual"))
    elif flat.is_symlink() or flat.exists():
        specs = _load(flat)
    elif name == "flight":
        # Older installations bundled the default type inline. A present but
        # malformed stand-alone file must never silently select the old data.
        catalog = _load(directory / "catalog.json")
        if catalog.get("schema") not in ("the_orbit_game.ship-types.v1", "cde2.ship-types.v1"):
            raise ValueError("Invalid ship catalog")
        specs = catalog.get("flight")
    else:
        raise ValueError(f"Unknown ship type {name!r}")
    try:
        if isinstance(specs, dict) and "schema" in specs:
            hw = compile_ship(name, specs)
            if hw.get("visual") and hw["visual"]["model_path"].endswith(".glb") and not package.is_dir():
                raise ValueError("GLB assets require a ship directory")
            for fuel in (0., hw["fuel_mass_kg"]):
                sample = performance(hw, hw["dry_mass_kg"], fuel)
                if hw["max_torque_nm"]:
                    rate, accel = turn_limits(hw, fuel)
                    if min(rate, accel, *sample["max_angular_acceleration_rad_s2"]) <= 0.:
                        raise ValueError("Invalid ship control limits")
                if hw["thrust_n"] and (not math.isfinite(hw["thrust_n"]/hw["dry_mass_kg"])
                                       or fuel and not sample["mass_flow_kg_s"]):
                    raise ValueError("Invalid ship engine")
                json.dumps([sample, hw["extent"], hw["display_radius_m"], hw.get("port_extent")],
                           allow_nan=False)
            return hw
        if isinstance(specs, dict) and "profile" in specs:
            raise ValueError("Reserved ship field profile")
        _validate_hardware(specs)
    except ArithmeticError as exc:
        raise ValueError(f"Invalid hardware for ship type {name!r}") from exc
    return specs


def _ship_templates(scene, orbits, templates=None, data_root=None):
    """Reuse validated templates within one menu read. Recheck at deployment."""
    default = scene.get("ship_type", "flight")
    overrides = scene.get("ship_types", {})
    if not isinstance(overrides, dict) or not overrides.keys() <= {row[0] for row in orbits}:
        raise ValueError("ship_types must map deployed ship IDs to ship types")
    if templates is None:
        templates = {}
    for name in (default, *overrides.values()):
        if not _text(name):
            raise ValueError("Expected ship type name")
        if name not in templates:
            templates[name] = _ship_hardware(name, data_root)
    for row in orbits:
        if row[-1] is not None and "port" not in templates[overrides.get(row[0], default)]:
            raise ValueError(f"Docking ship {row[0]} requires a port")
    return templates


def _validate_rail(level, rails, templates, data_root):
    name = _filename(level["rail"])
    if (not name.endswith(".trk") or not re.fullmatch(r"[a-f0-9]{64}", level["sha256"])
            or level["units"] != {"length": "m", "time": "s", "mass": "kg"}
            or not _finite(level["coverage_s"]) or level["coverage_s"] <= 0
            or type(level["seed"]) is not int or not _text(level["axes"])
            or not _text(level["primary"]) or not re.fullmatch(r"[\w.:-]+", level["prefix"])
            or len(level["prefix"]+f"{level['count']:02}") > 128):
        raise ValueError("Invalid Rail scene settings")
    if "regions" in level:
        if not isinstance(level["regions"], list) or not level["regions"]:
            raise ValueError("Invalid orbital regions")
    else:
        _range(level["altitude_range_km"])
    _range(level["inclination_range_deg"], inclination=True)
    limits = level["capture"]
    if not isinstance(limits, dict) or set(limits) != {
            "offset_m", "angle_deg", "roll_deg", "closing_m_s", "drift_m_s"} or any(
                not _finite(v) or v <= 0 for v in limits.values()):
        raise ValueError("Invalid capture limits")
    if "pair" in level and not isinstance(level["pair"], dict):
        raise ValueError("Invalid deployment pair")
    orbits = list(_orbits(level))
    templates = _ship_templates(level, orbits, templates, data_root)
    roster = {row[0] for row in orbits}
    if "combat" in level:
        from .flight_combat import validate_combat
        validate_combat(level, orbits, templates)
    for role in ("pilot", "target"):
        ship = level.setdefault(role, "")
        if ship != "" and ship not in roster:
            raise ValueError(f"{role} must name a deployed ship")
    if level["pilot"] and level["pilot"] == level["target"]:
        raise ValueError("pilot and target must differ")
    if rails is not None:
        from .flight_ephemeris import RECIPES
        if any(name == recipe[0] for recipe in RECIPES.values()):
            raise ValueError("远航缓存仅供内置远航关卡使用")
        # Personal levels may use only the verified assets of the installation.
        # Check references against their metadata here; deploy() always verifies
        # the complete table, digest, units and coverage again before simulation.
        if name not in rails or rails[name]["sha256"] != level["sha256"]:
            raise ValueError("Expected a bundled Rail and its SHA-256")
        asset = rails[name]
        if "header" not in asset:
            with level_file(name).open("rb") as stream:
                asset["header"], _ = read_rail_header(stream)
        header = asset["header"]
        keys = {b["body_id"] for b in header["bodies"]}
        if (header["epoch"] != level["epoch"] or header["frame"] != level["axes"]
                or header["t_end_seconds"] < level["coverage_s"] or roster & keys
                or any(row[-2] not in keys for row in orbits)):
            raise ValueError("Invalid orbital primary, roster or Rail metadata")
        for role in ("focus", "reference"):
            if level[role] not in keys and level[role] not in roster:
                raise ValueError(f"Unknown {role} body")
    level["altitudes_km"] = [row[2] for row in orbits]
    if "benchmark" in level:
        from .flight_benchmark import validate_benchmark
        validate_benchmark(level)


def _validate_level(level, rails, templates, data_root=None):
    if level.get("schema") == "cde2.flight-level.v1":
        level["schema"] = "the_orbit_game.flight-level.v1"
    if (level["schema"] != "the_orbit_game.flight-level.v1" or level["id"] in {".", "..", "live"}
            or not re.fullmatch(r"[\w.-]{1,128}", level["id"])
            or type(level["count"]) is not int or not 1 <= level["count"] <= 10000
            or not all(_text(level[k]) for k in ("title", "summary", "epoch", "reference", "focus"))
            or any(not isinstance(level[k], list) or not all(map(_text, level[k]))
                   for k in ("goals", "capabilities"))):
        raise ValueError("Invalid flight scene")
    level["fleet"] = level["count"] > 128 or "benchmark" in level
    if level["source"] == "rail":
        if data_root is not None:
            # Bare IDs in personal levels may name an additional package. A
            # matching built-in always wins unless personal: was explicit.
            @lru_cache(maxsize=256)
            def qualify(kind):
                if not isinstance(kind, str) or not re.fullmatch(r"[a-z][a-z0-9_-]*", kind):
                    return kind
                installed = runtime_paths().app_root / "resources/ships"
                if (kind == "flight" or (installed/kind).exists() or (installed/(kind+".json")).exists()
                        or not (Path(data_root)/"ships"/kind).is_dir()):
                    return kind
                return "personal:"+kind

            if "ship_type" in level:
                if not _text(level["ship_type"]):
                    raise ValueError("Invalid ship type")
                level["ship_type"] = qualify(level["ship_type"])
            if isinstance(level.get("ship_types"), dict):
                level["ship_types"] = {k: qualify(v) if _text(v) else v for k, v in level["ship_types"].items()}
        _validate_rail(level, rails, templates, data_root)
    elif level["source"] == "tutorial" and not {"benchmark", "regions", "combat"}.intersection(level):
        from .flight_practice import validate_practice
        validate_practice(level)
        level["altitudes_km"] = []
    else:
        raise ValueError("Unsupported flight source")


_LEVEL_ERRORS = (ValueError, KeyError, TypeError, IndexError, OSError, ArithmeticError, RecursionError)


def _catalog(directory, *, builtin=None, on_error=None):
    """Resolve declared files only. Keep the declaration order even for forward references."""
    def reject(name, error):
        message = f"levels/{name} — {error}"
        if builtin is None:
            raise ValueError(message) from error
        on_error(message)

    try:
        if directory.is_symlink():
            raise ValueError("Invalid levels directory")
        index = _load(directory / "index.json")
        if (index.get("schema") not in ("the_orbit_game.flight-levels.v1", "cde2.flight-levels.v1") or not isinstance(index.get("scenes"), list)
                or "deployments" in index or (builtin is None and not index["scenes"])):
            raise ValueError("Invalid flight level catalog")
    except _LEVEL_ERRORS as exc:
        reject("index.json", exc)
        return {}
    inherited = builtin or {}
    rails = None if builtin is None else {
        s["rail"]: {"sha256": s["sha256"]} for s in inherited.values() if s["source"] == "rail"}
    names = {name.casefold() for name in inherited} | {"index.json"}
    docs = {}
    for name in index["scenes"]:
        try:
            if not _filename(name).endswith(".json") or name.casefold() in names:
                raise ValueError("Invalid or duplicate scene filename")
            names.add(name.casefold())
            document = _load(directory / name)
            if not _text(document.get("id")):
                raise ValueError("Every scene must declare its own id")
            docs[name] = document
        except _LEVEL_ERRORS as exc:
            reject(name, exc)

    # Resolve before producing menu data. Values are replaced one top-level
    # field at a time; children never share mutable settings with their bases.
    resolved = dict(inherited)
    ids = {level["id"] for level in inherited.values()}
    levels = {}
    templates = {}
    for name in docs:
        try:
            parent, chain = name, {}
            while parent not in resolved:
                if parent not in docs or parent in chain:
                    raise ValueError(f"Unlisted or cyclic parent {parent!r}")
                document = docs[parent]
                chain[parent] = document
                if "extends" not in document:
                    parent = None
                    break
                parent = _filename(document["extends"])
            base = resolved.get(parent, {})
            for key, document in reversed(chain.items()):
                base = {**base, **document}
                base.pop("extends", None)
                if "extends" in document:
                    for optional in ("pair", "regions", "benchmark", "combat"):
                        if base.get(optional) is None:
                            base.pop(optional, None)
                resolved[key] = base
            level = deepcopy(resolved[name])
            _validate_level(level, rails, templates, directory.parent if builtin is not None else None)
            if level["id"] in ids:
                raise ValueError(f"Duplicate flight scene ID {level['id']!r}")
            ids.add(level["id"])
            levels[name] = level
        except _LEVEL_ERRORS as exc:
            reject(name, exc)
    return levels


def scene_index(*, data_root=None, on_error=None):
    """Load built-ins, optionally followed by this launch's personal levels."""
    builtin = _catalog(level_file("index.json").parent)
    scenes = list(builtin.values())
    if data_root is not None:
        directory = Path(data_root) / "levels"
        index = directory / "index.json"
        report = on_error or logging.warning
        try:
            if directory.is_symlink() or index.is_symlink() or index.exists():
                scenes.extend(_catalog(directory, builtin=builtin, on_error=report).values())
        except OSError as exc:
            report(f"levels/index.json — {exc}")
    return scenes


def deploy(scene, table, *, data_root=None, templates=None):
    """Return display records, IAS15 rows (relative_to marks a pair) and attitudes."""
    meta = table.header
    if (not table.hermite or table.start != 0 or table.descriptor.to_dict()["sha256"] != scene["sha256"]
            or scene["units"] != {"length": "m", "time": "s", "mass": "kg"}
            or meta["units"]["position"] != "m" or meta["units"]["radius"] != "m"
            or meta["frame"] != scene["axes"] or meta["epoch"] != scene["epoch"]
            or meta["observer"] != "SSB" or meta["abcorr"] != "NONE"):
        raise ValueError("Incompatible flight ephemeris or invalid digest")
    table.require_coverage(0, scene["coverage_s"])
    if any(not _finite(n) or n <= 0 for n in scene["capture"].values()):
        raise ValueError("Invalid capture limits")
    bodies, ships, attitudes = {}, [], {}
    g = source_gravity_constant(table)
    targets = {int(body["spice_target"]) for body in table.bodies}
    for i, body in enumerate(table.bodies):
        key = body["body_id"]
        radius = body["radius"]
        if radius <= 0:
            raise ValueError("Invalid Rail radius")
        target = int(body["spice_target"])
        duplicate = 1 <= target <= 9 and target*100 + 99 in targets
        primary = body.get("parent_body_id", "sun" if key != "sun" else "")
        bodies[key] = dict(id=key, name=body["display_name"], radius=radius, primary=primary,
                           mu=body["mass_kg"]*g, ship=False, port=None, index=i,
                           extent=0 if duplicate else radius, barycenter=body["barycenter"])
    pair = scene.get("pair")
    orbits = list(_orbits(scene))
    templates = _ship_templates(scene, orbits, templates, data_root)
    default = scene.get("ship_type", "flight")
    overrides = scene.get("ship_types", {})
    origin = scene["primary"]
    primaries = list(dict.fromkeys([origin, *(row[-2] for row in orbits)]))
    if any(key not in bodies or bodies[key]["mu"] <= 0 for key in primaries):
        raise ValueError("Missing orbital primary")
    offsets = {}
    if len(primaries) > 1:
        # Subtract primary states once at the common epoch, before adding any
        # ship-scale offsets. Both position and velocity use the same frame.
        rows = table.sample_selected(0., [bodies[key]["index"] for key in primaries])
        offsets = {key: np.subtract(row, rows[0]) for key, row in zip(primaries, rows) if key != origin}
    members = {row[-1]: row[0] for row in orbits if row[-1] is not None}
    scene["altitudes_km"] = [row[2] for row in orbits]
    for key, name, height, inc, node, phase, primary, side in orbits:
        if not math.isfinite(height) or height <= 0 or not key or key in bodies:
            raise ValueError("Invalid initial orbit or duplicate body ID")
        center = bodies[primary]
        r = center["radius"] + 1000 * height
        if side is not None:
            phase = side * pair["separation_m"]/r
        u = np.array([math.cos(node), math.sin(node), 0.])
        v = np.array([-math.sin(node)*math.cos(inc), math.cos(node)*math.cos(inc), math.sin(inc)])
        radial = u * math.cos(phase) + v * math.sin(phase)
        along = v * math.cos(phase) - u * math.sin(phase)
        # At the initial knot the deployment primary is stationary at zero
        # in the local inertial frame. Never round a ship through SSB first.
        speed = math.sqrt(center["mu"]/r)
        if side == 0:
            # Relative to side 1 on the same circle. Directly subtracting
            # two orbital velocities would lose the tiny tangential term.
            angle = pair["separation_m"]/r
            s, c = math.sin(angle), 2*math.sin(angle/2)**2
            state = np.concatenate((r*(c*u-s*v), speed*(s*u+c*v)))
        else:
            state = np.concatenate((r*radial, speed*along))
            if primary != origin:
                state += offsets[primary]
        q = pointing(np.array([0., 0., 0., 1.]), along, up=radial)
        ship_type = overrides.get(key, default)
        template = templates[ship_type]
        # A compiled type has no mutable per-ship fields. Each craft owns only
        # its balance and pose. Preserve editable legacy hardware dictionaries.
        detailed = "profile" in template
        specs = template if detailed else deepcopy(template)
        ship_port = None
        radius = specs["radius_m"]
        extent = specs["extent"] if detailed else radius
        if side is not None:
            ship_port = specs["port"]
            extent = specs["port_extent"] if detailed else -ship_port["position_m"][2]
            if not detailed:
                radius = specs["docking_radius_m"]
            q = pointing(q, (0., 1. - 2*side, 0.), up=np.array([1., 0., 0.]))
            q = product(rotation([0., 0., 1.], math.radians(pair["tilt_deg"])), q)
        attitudes[key] = Attitude(q, max(specs["max_rate_deg_s"]) if detailed and specs["max_rate_deg_s"]
                                  else specs["turn_deg_s"] or 0.)
        bodies[key] = dict(id=key, name=name, radius=radius, extent=extent, primary=primary,
                           mu=0., ship=True, port=ship_port, index=len(bodies), isp_s=specs["isp_s"],
                           thrust_n=specs["thrust_n"], ship_type=ship_type, hardware=specs)
        ships.append(dict(body_id=key, source_index=bodies[key]["index"], state=state, t0=0,
                          tags=dict(maneuver_dry_mass_kg=specs["dry_mass_kg"],
                                    maneuver_fuel_mass_kg=specs["fuel_mass_kg"], primary=primary)))
        if side == 0:
            ships[-1]["relative_to"] = members[1]
    for role in ("focus", "reference", "pilot", "target"):
        if scene.get(role) and scene[role] not in bodies:
            raise ValueError("Missing body for " + role)
    return bodies, ships, attitudes
