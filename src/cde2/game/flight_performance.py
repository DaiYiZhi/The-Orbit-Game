"""Instantaneous SI capabilities of one local craft at its current fuel balance."""
from __future__ import annotations

import math

from cde2.maneuvers.model import G0


def _rotation(hardware, fuel_kg):
    if not all(k in hardware for k in ("dry_inertia_kg_m2", "fuel_inertia_m2", "torque_nm")):
        return None, None
    inertia = hardware["dry_inertia_kg_m2"] + fuel_kg*hardware["fuel_inertia_m2"]
    return inertia, hardware["torque_nm"]/inertia


def _matrix(values):
    a, b, c, xy, xz, yz = values
    return ((a, xy, xz), (xy, b, yz), (xz, yz, c))


def _limits(hardware, inertia, axis):
    """Constrain a guided single-axis maneuver by the three actuator ratings.

    With ellipsoidal torque and rate budgets, a diagonal turn does not gain
    extra authority. For a prescribed unit axis n, torque = I n * alpha.
    """
    x, y, z = axis
    a, b, c, xy, xz, yz = inertia
    tx, ty, tz = hardware["max_torque_nm"]
    rx, ry, rz = hardware["max_rate_deg_s"]
    rate = math.radians(1./math.hypot(x/rx, y/ry, z/rz))
    accel = 1./math.hypot((a*x+xy*y+xz*z)/tx, (xy*x+b*y+yz*z)/ty, (xz*x+yz*y+c*z)/tz)
    return rate, accel


def turn_limits(hardware, fuel_kg, axis=None):
    profile = hardware.get("profile")
    if not profile:
        return math.radians(hardware["turn_deg_s"]), _rotation(hardware, fuel_kg)[1]
    inertia = profile.at(fuel_kg)[1]
    if axis is not None:
        return _limits(hardware, inertia, axis)
    # Direction-independent reserve for a nose turn. Use the largest
    # singular value of the two transverse torque columns.
    a, b, _, xy, xz, yz = inertia
    tx, ty, tz = hardware["max_torque_nm"]
    u, v = (a/tx, xy/ty, xz/tz), (xy/tx, b/ty, yz/tz)
    uu, vv, uv = sum(x*x for x in u), sum(y*y for y in v), sum(x*y for x,y in zip(u,v))
    return math.radians(hardware["turn_deg_s"]), 1./math.sqrt(.5*(uu+vv+math.hypot(uu-vv, 2.*uv)))


def angular_acceleration(hardware, fuel_kg):
    """Available angular acceleration in rad/s², or None for a rate-only model."""
    if "profile" not in hardware:
        return _rotation(hardware, fuel_kg)[1]
    return turn_limits(hardware, fuel_kg)[1] if hardware.get("turn_deg_s") else None


def performance(hardware, dry_mass_kg, fuel_mass_kg):
    """Full-thrust capacity, independent of the currently scheduled throttle.

    Hardware comes from the validated catalogue. Masses come from the same
    physical ledger as the maneuver scheduler, never from the Rail particle.
    """
    mass = dry_mass_kg + fuel_mass_kg
    result = dict(dry_mass_kg=dry_mass_kg, fuel_mass_kg=fuel_mass_kg, mass_kg=mass,
                  turn_deg_s=hardware["turn_deg_s"])
    if hardware["thrust_n"] is not None:
        exhaust = G0*hardware["isp_s"]
        thrust = hardware["thrust_n"] if fuel_mass_kg > 0. else 0.
        flow = thrust/exhaust
        result.update(max_acceleration_m_s2=thrust/mass, mass_flow_kg_s=flow,
                      full_thrust_duration_s=fuel_mass_kg/flow if flow else 0.,
                      remaining_delta_v_m_s=exhaust*math.log1p(fuel_mass_kg/dry_mass_kg))
    else:
        result.update(max_acceleration_m_s2=None, mass_flow_kg_s=None, full_thrust_duration_s=None,
                      remaining_delta_v_m_s=None)
    if profile := hardware.get("profile"):
        center, values = profile.at(fuel_mass_kg)
        accelerations = pitch = None
        if hardware["max_torque_nm"]:
            limits = [_limits(hardware, values, n) for n in ((1,0,0), (0,1,0), (0,0,1))]
            accelerations = [a for _, a in limits]
            rate, accel = limits[0]
            peak = min(rate, math.sqrt(math.pi/2*accel))
            pitch = hardware["turn_delay_s"] + math.pi/2/peak + peak/accel
        result.update(tank_mass_kg=profile.balances(fuel_mass_kg), com_body_m=list(center),
                      inertia_body_kg_m2=[list(row) for row in _matrix(values)],
                      max_angular_acceleration_rad_s2=accelerations, pitch_90_s=pitch,
                      inertia_kg_m2=values[0], angular_acceleration_rad_s2=accelerations[0] if accelerations else None)
    else:
        result["inertia_kg_m2"], result["angular_acceleration_rad_s2"] = _rotation(hardware, fuel_mass_kg)
    return result
