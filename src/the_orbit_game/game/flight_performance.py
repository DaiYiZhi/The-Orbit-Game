"""Instantaneous SI capabilities of one local craft at its current fuel balance."""
from __future__ import annotations

import math

from the_orbit_game.maneuvers.model import G0
from .ship_native import Control


def _rotation(hardware, fuel_kg):
    if not all(k in hardware for k in ("dry_inertia_kg_m2", "fuel_inertia_m2", "torque_nm")):
        return None, None
    inertia = hardware["dry_inertia_kg_m2"] + fuel_kg*hardware["fuel_inertia_m2"]
    return inertia, hardware["torque_nm"]/inertia


def _matrix(values):
    a, b, c, xy, xz, yz = values
    return ((a, xy, xz), (xy, b, yz), (xz, yz, c))


def turn_limits(hardware, fuel_kg, axis=None):
    profile = hardware.get("profile")
    if not profile:
        return math.radians(hardware["turn_deg_s"]), _rotation(hardware, fuel_kg)[1]
    return tuple(profile.native.turn(Control.from_hardware(hardware), fuel_kg, axis)[:2])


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
        control = Control.from_hardware(hardware)
        sample, amounts = profile.native.sample(fuel_mass_kg, control, tanks=True)
        accelerations = sample[9:12] if control else None
        pitch = hardware["turn_delay_s"] + sample[12] if control else None
        result.update(tank_mass_kg=profile.tank_map(amounts), com_body_m=sample[:3],
                      inertia_body_kg_m2=[list(row) for row in _matrix(sample[3:9])],
                      max_angular_acceleration_rad_s2=accelerations, pitch_90_s=pitch,
                      inertia_kg_m2=sample[3], angular_acceleration_rad_s2=accelerations[0] if accelerations else None)
    else:
        result["inertia_kg_m2"], result["angular_acceleration_rad_s2"] = _rotation(hardware, fuel_mass_kg)
    return result
