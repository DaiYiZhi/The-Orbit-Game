"""Instantaneous SI capabilities of one local craft at its current fuel balance."""
from __future__ import annotations

import math

from cde2.maneuvers.model import G0


def _rotation(hardware, fuel_kg):
    if not all(k in hardware for k in ("dry_inertia_kg_m2", "fuel_inertia_m2", "torque_nm")):
        return None, None
    inertia = hardware["dry_inertia_kg_m2"] + fuel_kg*hardware["fuel_inertia_m2"]
    return inertia, hardware["torque_nm"]/inertia


def angular_acceleration(hardware, fuel_kg):
    """Available angular acceleration in rad/s², or None for a rate-only model."""
    return _rotation(hardware, fuel_kg)[1]


def performance(hardware, dry_mass_kg, fuel_mass_kg):
    """Full-thrust capacity, independent of the currently scheduled throttle.

    Hardware comes from the validated catalogue. Masses come from the same
    physical ledger as the maneuver scheduler, never from the Rail particle.
    """
    mass = dry_mass_kg + fuel_mass_kg
    exhaust = G0*hardware["isp_s"]
    thrust = hardware["thrust_n"] if fuel_mass_kg > 0. else 0.
    flow = thrust/exhaust
    inertia, acceleration = _rotation(hardware, fuel_mass_kg)
    return dict(dry_mass_kg=dry_mass_kg, fuel_mass_kg=fuel_mass_kg, mass_kg=mass,
                max_acceleration_m_s2=thrust/mass, mass_flow_kg_s=flow,
                full_thrust_duration_s=fuel_mass_kg/flow if flow else 0.,
                remaining_delta_v_m_s=exhaust*math.log1p(fuel_mass_kg/dry_mass_kg),
                turn_deg_s=hardware["turn_deg_s"], inertia_kg_m2=inertia,
                angular_acceleration_rad_s2=acceleration)
