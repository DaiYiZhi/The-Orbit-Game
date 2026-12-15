"""Compile a local ship type once. The maneuver ledger owns all mutable mass."""
from __future__ import annotations

from bisect import bisect_left
from dataclasses import dataclass, field
import math
import re

from the_orbit_game.runtime.paths import runtime_paths
from .flight_combat import CombatProfile, TURRET_LASERS
from .ship_native import Mass


SCHEMA = "the_orbit_game.ship-type.v2"


@dataclass(frozen=True, slots=True)
class Tank:
    key: str
    initial: float
    center: tuple
    inertia: tuple  # diagonal inertia per kg around this tank's own center


@dataclass(frozen=True, slots=True)
class _Stage:
    """Dry hull plus all still-full tanks downstream of this outlet."""
    fuel: float
    mass: float
    center: tuple
    inertia: tuple  # xx yy zz xy xz yz
    tank: Tank

    def at(self, fuel):
        m = fuel - self.fuel
        if m <= 0.:
            return self.center, self.inertia
        ratio = m / (self.mass + m)
        x, y, z = (r - c for r, c in zip(self.tank.center, self.center))
        parallel = (y*y+z*z, x*x+z*z, x*x+y*y, -x*y, -x*z, -y*z)
        # Merge about the new COM directly. Subtracting large origin moments
        # would lose the small intrinsic inertia of a distant compact tank.
        center = tuple(c + ratio*d for c, d in zip(self.center, (x, y, z)))
        inertia = tuple(i + self.mass*ratio*p + m*j for i, p, j in
                        zip(self.inertia, parallel, (*self.tank.inertia, 0., 0., 0.)))
        return center, inertia


@dataclass(frozen=True, slots=True)
class MassProfile:
    """For sequential feed, there is at most one partially filled tank.

    Stage lookup is logarithmic. Only a detailed readout enumerates tanks.
    No independent mutable cursor can drift on rewind or plan replacement.
    """
    dry: float
    limits: tuple
    stages: tuple
    centers: tuple
    native: Mass = field(init=False, repr=False, compare=False)

    def __post_init__(self):
        object.__setattr__(self, "native", Mass.pack(self))

    def __reduce__(self):
        # Never serialize the stage pointer into a worker request.
        return type(self), (self.dry, self.limits, self.stages, self.centers)

    def __deepcopy__(self, memo):
        return self

    @classmethod
    def compile(cls, dry, center, inertia, tanks):
        fuel = 0.
        limits, stages, centers = [], [], [center]
        inertia = (*inertia, 0., 0., 0.)
        for tank in reversed(tanks):
            stage = _Stage(fuel, dry+fuel, center, inertia, tank)
            fuel += tank.initial
            if tank.initial and fuel == stage.fuel:
                raise ValueError("Ship tank balance below mass resolution")
            center, inertia = stage.at(fuel)
            if not all(map(math.isfinite, (dry+fuel, *center, *inertia))):
                raise ValueError("Non-finite ship mass properties")
            limits.append(fuel)
            stages.append(stage)
            centers.append(center)
        return cls(dry, tuple(limits), tuple(stages), tuple(centers))

    @property
    def initial(self):
        return self.limits[-1]

    def stage(self, fuel):
        return self.stages[min(bisect_left(self.limits, fuel), len(self.stages)-1)]

    def at(self, fuel):
        sample, _ = self.native.sample(fuel)
        return tuple(sample[:3]), tuple(sample[3:9])

    def center(self, fuel):
        if fuel == self.initial:
            return self.centers[-1]
        if fuel == 0.:
            return self.centers[0]
        return self.native.center(fuel)

    def balances(self, fuel):
        _, amounts = self.native.sample(fuel, tanks=True)
        return self.tank_map(amounts)

    def tank_map(self, amounts):
        return {s.tank.key: amount for s, amount in zip(reversed(self.stages), reversed(amounts))
                if s.tank.key}


def _object(value, path, required=(), optional=()):
    if not isinstance(value, dict):
        raise ValueError(f"{path} must be an object")
    missing = set(required).difference(value)
    if missing:
        raise ValueError(f"Missing {path}.{min(missing)}")
    if required or optional:
        extra = value.keys() - set(required) - set(optional)
        if extra:
            raise ValueError(f"Unknown {path}.{min(extra)}")
    return value


def _id(key):
    if not isinstance(key, str) or not re.fullmatch(r"[a-z][a-z0-9_-]*", key):
        raise ValueError(f"Invalid ship ID {key!r}")
    return key


def _number(value, path, *, zero=False):
    if (type(value) not in (int, float) or not math.isfinite(value) or
            (value < 0 if zero else value <= 0)):
        raise ValueError(f"Invalid ship {path}")
    return float(value)


def _vector(item, key, *, n=3, positive=False, inertia=False):
    values = item[key]
    if (not isinstance(values, list) or len(values) != n or
            any(type(v) not in (int, float) or not math.isfinite(v) for v in values)
            or positive and min(values) <= 0.
            or inertia and (min(values) < 0. or max(values) > sum(sorted(values)[:2]))):
        raise ValueError(f"Invalid ship {key}")
    return tuple(map(float, values))


def asset_parts(name):
    if (not isinstance(name, str) or not name.isprintable() or "\\" in name or ":" in name
            or any(part in ("", ".", "..") for part in name.split("/"))):
        raise ValueError("Invalid relative asset path")
    return name.split("/")


def ship_visual(data):
    item = _object(data, "visual", ("model_path",), ("rotation_xyzw", "scale", "offset_m"))
    name = item["model_path"]
    if "rotation_xyzw" in item and abs(math.hypot(*_vector(item, "rotation_xyzw", n=4))-1.) > 1e-8:
        raise ValueError("Invalid ship model rotation")
    if "offset_m" in item:
        _vector(item, "offset_m")
    scale = _number(item.get("scale", 1.), "visual.scale")
    if not 1e-12 <= scale <= 1e12 or any(abs(v) > 1e12 for v in item.get("offset_m", ())):
        raise ValueError("Visual transform out of range")
    if isinstance(name, str) and name.endswith(".glb"):
        # Relative assets may still be exporting. Only the appearance worker
        # opens them. Their availability never changes the hardware snapshot.
        asset_parts(name)
        return item
    if (not isinstance(name, str) or not name.isprintable()
            or not re.fullmatch(r"res://art/ships/([^/:\\.]+/)*[^/:\\.]+\.tres", name)):
        raise ValueError("Invalid ship visual.model_path")
    root = runtime_paths().app_root
    path = root/"godot"
    if not path.is_dir():
        path = root/"src/frontend/godot"
    for part in name.removeprefix("res://").split("/"):
        path /= part
        if path.is_symlink():
            raise ValueError("Invalid ship mesh link")
    if not path.is_file():
        raise ValueError(f"Missing ship mesh {name}")
    # Restrict the installed resource to self-contained declarative meshes.
    # Never accept a script, external dependency or arbitrary PackedScene.
    source = path.read_text(encoding="utf-8-sig")
    if (not re.match(r'^\[gd_resource type="(ArrayMesh|BoxMesh|PrismMesh|CylinderMesh|SphereMesh)"', source)
            or re.search(r'(?im)^\s*(\[ext_resource|script\s*=|\[sub_resource type="(?!StandardMaterial3D"))', source)):
        raise ValueError(f"Unsupported ship mesh {name}")
    return item


def _systems(doc):
    engine = control = None
    for key, system in _object(doc, "systems").items():
        path = "systems." + _id(key)
        kind = _object(system, path).get("kind")
        if kind == "main_engine.v1" and engine is None:
            engine = _object(system, path, ("kind", "thrust_n", "isp_s", "feed_order"))
            _number(engine["thrust_n"], "thrust_n")
            _number(engine["isp_s"], "isp_s")
            order = engine["feed_order"]
            if not isinstance(order, list) or not order or len({_id(k) for k in order}) != len(order):
                raise ValueError("Invalid ship feed_order")
        elif kind == "torque.v1" and control is None:
            control = _object(system, path, ("kind", "max_torque_nm", "max_rate_deg_s"), ("delay_s",))
            _vector(control, "max_torque_nm", positive=True)
            _vector(control, "max_rate_deg_s", positive=True)
            _number(control.get("delay_s", 0.), "delay_s", zero=True)
        else:
            raise ValueError(f"Unsupported or duplicate ship system {kind!r}")
    return engine, control


def _profile(data, engine, half):
    m = _object(data, "mass", ("model", "dry_mass_kg", "dry_com_m", "dry_inertia_kg_m2", "tanks"),
                ("initial_com_m",))
    dry = _number(m["dry_mass_kg"], "dry_mass_kg")
    center = _vector(m, "dry_com_m")
    inertia = _vector(m, "dry_inertia_kg_m2", positive=True, inertia=True)
    tanks = _object(m["tanks"], "mass.tanks")
    single = m["model"] == "endpoints.v1"
    if (m["model"] not in ("endpoints.v1", "tanks.v1") or single != ("initial_com_m" in m)
            or single and len(tanks) != 1):
        raise ValueError("Invalid ship mass model or initial_com_m")
    order = engine["feed_order"] if engine else list(tanks)
    if set(order) != tanks.keys():
        raise ValueError("feed_order must list each ship tank exactly once")
    rows = []
    for key in order:
        fields = ("capacity_kg", "initial_kg", "inertia_per_kg_m2")
        t = _object(tanks[key], "mass.tanks."+_id(key), fields if single else (*fields, "center_m"))
        fuel = _number(t["initial_kg"], "initial_kg", zero=not single)
        if fuel > _number(t["capacity_kg"], "capacity_kg"):
            raise ValueError("Ship tank exceeds capacity_kg")
        if single:
            position = tuple(x + dry/fuel*(x-y) for x, y in zip(_vector(m, "initial_com_m"), center))
        else:
            position = _vector(t, "center_m")
        rows.append(Tank(key, fuel, position, _vector(t, "inertia_per_kg_m2", inertia=True)))
    if any(not abs(x) <= limit for point in (center, *(r.center for r in rows))
           for x, limit in zip(point, half)):
        raise ValueError("Ship mass center outside hull")
    return MassProfile.compile(dry, center, inertia, rows or [Tank("", 0., center, (0.,)*3)])


def compile_ship(name, doc):
    """Translate the authoring schema to the local Rail hardware interface."""
    _object(doc, "ship", ("schema", "id", "name", "hull", "mass", "systems"),
            ("tags", "extensions", "visual", "components", "combat"))
    if doc["schema"] not in (SCHEMA, "cde2.ship-type.v2") or _id(doc["id"]) != name:
        raise ValueError(f"Unknown schema or mismatched ship ID {name}")
    tags = doc.get("tags", [])
    if (not isinstance(tags, list) or not all(isinstance(s, str) and s.strip()
            for s in [doc["name"], *tags]) or len(set(tags)) != len(tags)):
        raise ValueError("Invalid ship name or tags")
    extensions = _object(doc.get("extensions", {}), "extensions")
    for key, value in extensions.items():
        if not re.fullmatch(r"[a-z][a-z0-9_-]*(\.[a-z][a-z0-9_-]*)+", key) or not isinstance(value, dict):
            raise ValueError("Invalid ship extension")
    hull = _object(doc["hull"], "hull", ("dimensions_m", "collision"), ("ports",))
    size = _object(hull["dimensions_m"], "dimensions_m", ("width", "height", "length"))
    half = tuple(.5*_number(size[k], k) for k in ("width", "height", "length"))
    shape = _object(hull["collision"], "collision", ("kind", "center_m", "radius_m"))
    if shape["kind"] != "sphere.v1":
        raise ValueError("Unsupported ship collision shape")
    center = _vector(shape, "center_m")
    radius = _number(shape["radius_m"], "radius_m")
    engine, control = _systems(doc["systems"])
    profile = _profile(doc["mass"], engine, half)
    # Preserve the authoring IDs without attaching mutable condition data to
    # a template shared by all ships. Optional extra parts are descriptive.
    part_names = [("system."+key, "主机" if system is engine else "姿控")
                  for key, system in doc["systems"].items()]
    part_names.extend(("tank."+key, key) for key in doc["mass"]["tanks"])
    for key, component in _object(doc.get("components", {}), "components").items():
        _object(component, "components."+_id(key), ("name",))
        label = component["name"]
        if not isinstance(label, str) or not label.strip() or not label.isprintable() or len(label) > 128:
            raise ValueError("Invalid ship component name")
        part_names.append(("part."+key, label))
    rates = tuple(control["max_rate_deg_s"]) if control else None
    torque = tuple(control["max_torque_nm"]) if control else None
    extent = radius + max(math.dist(center, c) for c in profile.centers)
    specs = dict(schema=SCHEMA, name=doc["name"], tags=tags, dimensions_m=size, part_names=tuple(part_names),
                 radius_m=radius, collision_center_m=center, extent=extent,
                 visual=ship_visual(doc["visual"]) if "visual" in doc else None,
                 display_radius_m=math.hypot(*half)+max(math.hypot(*c) for c in profile.centers),
                 dry_mass_kg=profile.dry, fuel_mass_kg=profile.initial, profile=profile,
                 thrust_n=engine["thrust_n"] if engine else None, isp_s=engine["isp_s"] if engine else None,
                 turn_deg_s=min(rates[:2]) if rates else None, max_rate_deg_s=rates, max_torque_nm=torque,
                 turn_delay_s=control.get("delay_s", 0.) if control else 0.)
    ports = _object(hull.get("ports", {}), "ports")
    if len(ports) > 1:
        raise ValueError("Local docking supports one axial port per ship")
    for key, port in ports.items():
        _object(port, "ports."+_id(key), ("standard", "position_m", "normal", "up", "radius_m"))
        tip = _vector(port, "position_m")
        _number(port["radius_m"], "port.radius_m")
        if (not isinstance(port["standard"], str) or not port["standard"].strip()
                or port["standard"] in ("surface", "hull") or tip[:2] != (0., 0.)
                or tip[2] >= center[2]-radius or _vector(port, "normal") != (0., 0., -1.)
                or _vector(port, "up") != (0., 1., 0.)):
            raise ValueError("Invalid axial ship port")
        specs["port"] = dict(id=port["standard"], **port)
        specs["port_key"] = key
        arm = (tip[0], tip[1], tip[2]+port["radius_m"])
        specs["port_extent"] = max(extent, port["radius_m"] + max(math.dist(arm, c) for c in profile.centers))
        specs["display_radius_m"] = max(specs["display_radius_m"], specs["port_extent"])
    if "combat" in doc or TURRET_LASERS in extensions:
        specs["combat"] = CombatProfile.compile(doc.get("combat"), specs, extensions.get(TURRET_LASERS))
    return specs
