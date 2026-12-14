"""Validate local tutorial parameters against the controls exposed in Godot."""
from the_orbit_game.maneuvers.model import number, vec


def validate_practice(scene):
    p = scene.get("practice")
    if (not isinstance(p, dict) or scene["count"] != 2 or scene["reference"] not in ("moon", "earth")
            or scene["focus"] not in ("moon", "earth")):
        raise ValueError("Expected a two-ship lunar practice configuration")
    if (not isinstance(p.get("names"), list) or len(p["names"]) != 2
            or not all(isinstance(s, str) and s.strip() for s in (*p["names"], p.get("port_id")))):
        raise ValueError("Expected two vessel names and a practice port ID")
    if not (0 <= number(p.get("node_s"), "node_s") <= 3600
            and 0 <= number(p.get("delta_v_m_s"), "delta_v_m_s") <= 245):
        raise ValueError("Practice maneuver exceeds the editor range")
    for key, size in (("burn_deg", 2), ("attitude_deg", 3), ("angles_deg", 3)):
        angles = p.get(key)
        if not isinstance(angles, list) or len(angles) != size or any(
                abs(number(angle, key)) > limit for angle, limit in zip(angles, (180, 90, 180))):
            raise ValueError(f"Invalid practice.{key}")
    if (vec(p.get("center_m"), "center_m")[2] < 5.5
            or number(p.get("step_m"), "step_m") not in (1., .1, .01, .001)
            or vec(p.get("velocity_m_s"), "velocity_m_s")[2] not in (.02, 0., -.002, -.01, -.05, -.25)):
        raise ValueError("Invalid practice position, step or closing rate")
