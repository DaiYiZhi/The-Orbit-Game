"""Read one published SI sample. Never mix predicted and current data."""

from __future__ import annotations

from dataclasses import dataclass, field
import math

from the_orbit_game.runtime.orbital import compute_orbital_elements
from the_orbit_game.maneuvers.model import cross, dot, norm, orbital_basis, unit, vec
from the_orbit_game.runtime.time_basis import time_basis_from_epoch

FIELDS = ("state", "elements", "energy", "attitude", "mass")
ELEMENTS = {
    "a_m": "a", "e": "e", "i_rad": "inc", "node_longitude_rad": "Omega",
    "argp_rad": "omega", "true_anomaly_rad": "f", "periapsis_radius_m": "r_peri",
    "apoapsis_radius_m": "r_apo", "period_s": "P",
}


def _quaternion(value):
    if value is None or len(value) != 4 or not math.isclose(math.hypot(*value), 1, abs_tol=1e-6):
        return None
    return list(map(float, value))


def _attitude(att, axes, paused, issue):
    if not att or (current := _quaternion(att.get("q"))) is None:
        issue("attitude", "attitude_unavailable")
        return None
    goal = _quaternion(att.get("goal"))
    angle = 2 * math.acos(min(1, abs(dot(current, goal)))) if goal else None
    omega = att.get("omega")
    if omega is None or len(omega) != 3 or not all(map(math.isfinite, omega)):
        omega = None
        issue("attitude.angular_velocity_body_rad_s", "missing_sample")
    if not goal:
        issue("attitude.target_q_xyzw", "missing_sample")
        issue("attitude.remaining_angle_rad", "missing_sample")
    status = att.get("status")
    if not status and goal:
        status = "reached" if angle <= 1e-7 else "accepted"
        if angle > 1e-7 and not paused and omega is not None and norm(omega) > 0:
            status = "turning"
    return {"from": "body", "to": axes, "q_xyzw": current, "target_q_xyzw": goal,
            "remaining_angle_rad": angle, "angular_velocity_body_rad_s": list(omega) if omega is not None else None,
            "last_request_id": att.get("last_request_id"), "status": status}


def _elements(r, v, mu, issue):
    # Give the display evaluator the exact requested mu, independent of physical dry/fuel mass.
    if norm(cross(r, v)) <= 1e-14 * norm(r) * norm(v):
        issue("elements", "radial_orbit")
        return None
    relative = dict(zip(("x", "y", "z", "vx", "vy", "vz"), (*r, *v)))
    orbit = compute_orbital_elements(mu, [{"idx": 0, "m": 1}, {"idx": 1, "m": 0, **relative}], 0)[1]
    result = {"kind": "osculating"}
    undefined = {}
    if orbit["inc"] is not None and abs(math.sin(orbit["inc"])) < 1e-10:
        undefined.update(Omega="equatorial_orbit", omega="equatorial_orbit")
    if orbit["e"] is not None and orbit["e"] < 1e-10:
        undefined.update(omega="circular_orbit", f="circular_orbit")
    if orbit["a"] is None or orbit["a"] <= 0:
        undefined.update(P="unbound_orbit", r_apo="unbound_orbit")
    for key, short in ELEMENTS.items():
        value = orbit[short]
        if short in undefined or value is None or not math.isfinite(value):
            issue("elements." + key, undefined.get(short, "undefined_element"))
            value = None
        result[key] = value
    return result


@dataclass
class Sample:
    session_id: str
    frame_seq: int
    context_revision: int
    t_s: float
    paused: bool
    axes: str
    epoch: str | None
    rows: dict
    mus: dict
    masses: dict = field(default_factory=dict)
    attitudes: dict = field(default_factory=dict)
    source: str = "scenario"
    metric: bool = True
    pair_delta: dict | None = None

    @classmethod
    def current(cls, world):
        return cls(world.session_id, world.frame, world.service.context_revision, world.time_s,
                   world.paused, world.axes, world.epoch, dict(zip(world.bodies, world.state_rows())),
                   {key: body["mu"] for key, body in world.bodies.items() if body.get("mu")},
                   {key: (c.dry_mass_kg, c.fuel_mass_kg) for key, c in world.flight.crafts.items()},
                   world.attitudes(), pair_delta=world.pair_delta())

    def relative(self, body, origin):
        row, ref = self.rows.get(body), self.rows.get(origin)
        if row is None or ref is None or not self.metric:
            return None
        if self.pair_delta and [body, origin] == self.pair_delta["ids"]:
            result = list(self.pair_delta["state"])
        elif self.pair_delta and [origin, body] == self.pair_delta["ids"]:
            result = [-x for x in self.pair_delta["state"]]
        else:
            result = [float(a) - float(b) for a, b in zip(row, ref)]
        return result if len(result) >= 3 and all(map(math.isfinite, result)) else None

    def observe(self, ids, origin, primary, fields=FIELDS):
        if not fields or not set(fields).issubset(FIELDS):
            raise ValueError("unknown_fields")
        if not ids or not origin:
            raise ValueError("missing_body")
        mu = self.mus.get(primary) if self.metric else None
        if mu is not None and (mu <= 0 or not math.isfinite(mu)):
            mu = None
        rows = []
        for body in ids:
            issues = []
            row = {"body_id": body, "issues": issues}
            rows.append(row)

            def issue(path, code):
                issues.append({"field": path, "code": code})

            missing = "missing_sample" if self.metric else "units_unknown"
            if "state" in fields:
                rel = self.relative(body, origin)
                if rel:
                    row["state"] = {"position_m": rel[:3], "velocity_m_s": rel[3:] if len(rel) == 6 else None}
                    if len(rel) != 6:
                        issue("state.velocity_m_s", missing)
                else:
                    row["state"] = None
                    issue("state", missing)
            if "attitude" in fields:
                row["attitude"] = _attitude(self.attitudes.get(body), self.axes, self.paused, issue)
            mass = self.masses.get(body)
            if mass and not all(x is not None and math.isfinite(x) and x >= 0 for x in mass):
                mass = None
            if "mass" in fields:
                row["mass"] = {"dry_kg": mass[0], "fuel_kg": mass[1]} if mass else None
                if not mass:
                    issue("mass", "mass_unavailable")
            requested = [key for key in ("elements", "energy") if key in fields]
            if not requested:
                continue
            rel = self.relative(body, primary)
            if not mu or body == primary or not rel or len(rel) != 6 or not norm(rel[:3]):
                for key in requested:
                    row[key] = None
                    issue(key, "invalid_primary" if self.metric and (not mu or body == primary) else missing)
                continue
            r, v = rel[:3], rel[3:]
            if "elements" in requested:
                row["elements"] = _elements(r, v, mu, issue)
            if "energy" in requested:
                kinetic, potential = dot(v, v) / 2, -mu / norm(r)
                epsilon = kinetic + potential
                row["energy"] = {"specific_kinetic_j_kg": kinetic, "specific_potential_j_kg": potential,
                                 "specific_orbital_j_kg": epsilon, "orbital_j": sum(mass) * epsilon if mass else None}
                if not mass:
                    issue("energy.orbital_j", "mass_unavailable")
        basis = time_basis_from_epoch(self.epoch, strict=False) if self.epoch else None
        return dict(schema="the_orbit_game.flight.observation.v1", session_id=self.session_id, frame_seq=self.frame_seq,
                    context_revision=self.context_revision, t_s=self.t_s, paused=self.paused,
                    source=self.source, time_basis=basis, axes=self.axes,
                    origin_id=origin, primary_id=primary, mu_m3_s2=mu, bodies=rows)

    def direction(self, body, args):
        """Match geometry.gd: azimuth from +T toward +R, elevation toward +N."""
        frame = args.get("frame", "inertial")
        if frame not in ("RTN", "inertial"):
            raise ValueError("unknown_frame")
        angles = "az_rad" in args or "el_rad" in args
        if sum((angles, "vector" in args, "q_xyzw" in args)) != 1:
            raise ValueError("ambiguous_direction")
        if "q_xyzw" in args:
            q = args["q_xyzw"]
            if frame != "inertial" or "roll_rad" in args or len(q) != 4:
                raise ValueError("invalid_quaternion")
            return {"q": list(unit(tuple(finite(x) for x in q)))}
        if angles:
            az, el = finite(args["az_rad"]), finite(args["el_rad"])
            if abs(el) > math.pi / 2:
                raise ValueError("invalid_elevation")
            xyz = (math.sin(az) * math.cos(el), math.cos(az) * math.cos(el), math.sin(el))
        else:
            xyz = unit(vec(args["vector"]))
            az = math.atan2(xyz[0], xyz[1])
        basis = ((1, 0, 0), (0, 1, 0), (0, 0, 1))
        if frame == "RTN":
            rel = self.relative(body, args.get("reference_body_id"))
            if not rel or len(rel) != 6 or norm(cross(rel[:3], rel[3:])) <= 1e-7 * norm(rel[:3]) * norm(rel[3:]):
                raise ValueError("degenerate_rtn")
            basis = orbital_basis(tuple(rel[:3]), tuple(rel[3:]), frame)

        def rotate(local):
            return unit(tuple(dot(column, local) for column in zip(*basis)))

        nose = rotate(xyz)
        if "roll_rad" not in args:
            return {"direction": list(nose)}
        right = rotate((math.cos(az), -math.sin(az), 0))
        roll = finite(args["roll_rad"])
        right = tuple(x * math.cos(roll) + y * math.sin(roll) for x, y in zip(right, cross(nose, right)))
        return {"q": _basis_quaternion(right, cross(right, nose), tuple(-x for x in nose))}


def finite(value):
    if isinstance(value, bool) or not isinstance(value, (float, int)) or not math.isfinite(value):
        raise ValueError("invalid_number")
    return float(value)


def _basis_quaternion(x, y, z):
    """Hamilton xyzw from orthonormal columns, selecting the largest pivot."""
    diagonal = x[0], y[1], z[2]
    trace = sum(diagonal)
    if trace > 0:
        return list(unit((y[2] - z[1], z[0] - x[2], x[1] - y[0], 1 + trace)))
    rows = x, y, z
    i = diagonal.index(max(diagonal))
    j, k = (i + 1) % 3, (i + 2) % 3
    result = [0., 0., 0., rows[j][k] - rows[k][j]]
    result[i] = 1 + 2 * diagonal[i] - trace
    result[j] = rows[i][j] + rows[j][i]
    result[k] = rows[i][k] + rows[k][i]
    return list(unit(tuple(result)))
