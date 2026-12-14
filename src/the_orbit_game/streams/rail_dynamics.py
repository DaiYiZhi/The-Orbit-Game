"""Rail-driven IAS15 dynamics shared by interactive flight and the stream producer."""
from __future__ import annotations

import argparse
from typing import Any

from the_orbit_game.streams.native_maneuvers import attach_rail_flight
from the_orbit_game.streams.rail_gravity import RailForces, source_gravity_constant, gravity_sources
from the_orbit_game.streams.rail_table import RailTable


def dynamic_state_at(body: dict[str, Any], t: float) -> tuple[float, float, float, float, float, float]:
    x, y, z, vx, vy, vz = body["state"]
    dt = float(t) - float(body.get("t0", 0.0))
    return (x + vx * dt, y + vy * dt, z + vz * dt, vx, vy, vz)


class RailDrivenReboundRuntime:
    def __init__(self, table: RailTable, args: argparse.Namespace, dynamic_bodies: list[dict[str, Any]], t: float,
                 *, inertial_origin: str | dict | None = None) -> None:
        import rebound as rb
        self.table = table
        self.args = args
        self.sources = gravity_sources(table)
        self.G = source_gravity_constant(table)
        self.softening = float(getattr(args, "dynamic_softening", 0.0) or 0.0)
        self.body_ids = [int(body["source_index"]) for body in dynamic_bodies]
        self.sim = rb.Simulation()
        self.sim.G = 0.0
        self.sim.integrator = "ias15"
        self.sim.t = float(t)
        for body in dynamic_bodies:
            x, y, z, vx, vy, vz = dynamic_state_at(body, t)
            self.sim.add(m=0.0, x=x, y=y, z=z, vx=vx, vy=vy, vz=vz)
        from the_orbit_game.maneuvers.native import NativeContext, enabled
        self.native = NativeContext(self.sim) if enabled() else None
        if self.native is not None:
            self.native.configure_rail(table, self.G, self.sources, self.softening, inertial_origin)
        else:
            if inertial_origin is not None:
                raise RuntimeError("Inertial Rail origins require native IAS15")
            self.sim.gravity = "none"
            self._additional_forces = RailForces(table, self.G, self.sources, self.softening)
            self.sim.additional_forces = self._additional_forces
        self.flight = None
        attach_rail_flight(self, dynamic_bodies)

    def matches(self, dynamic_bodies: list[dict[str, Any]]) -> bool:
        return self.body_ids == [int(body["source_index"]) for body in dynamic_bodies]

    def integrate(self, t: float) -> None:
        target = float(t)
        if self.sim.N <= 0:
            self.sim.t = target
            return
        if self.flight is not None:
            self.flight.advance(target)
        elif target != float(self.sim.t):
            if self.native is not None:
                self.native.bind()
                self.native.error(clear=True)
            self.sim.integrate(target)
            if self.native is not None and self.native.error():
                raise ValueError("Non-finite Rail state or acceleration")

    def write_back(self, dynamic_bodies: list[dict[str, Any]], t: float) -> None:
        for body, p in zip(dynamic_bodies, self.sim.particles):
            body["state"] = (float(p.x), float(p.y), float(p.z), float(p.vx), float(p.vy), float(p.vz))
            body["t0"] = float(t)
            if self.flight is not None:
                craft = self.flight.crafts[str(body["body_id"])]
                body.setdefault("tags", {})["maneuver_fuel_mass_kg"] = craft.fuel_mass_kg

    def advance(self, dynamic_bodies: list[dict[str, Any]], t: float) -> None:
        self.integrate(t)
        self.write_back(dynamic_bodies, t)
