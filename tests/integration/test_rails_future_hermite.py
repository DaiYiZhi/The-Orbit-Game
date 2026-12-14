import json
import math
import struct

import numpy as np
import pytest

from the_orbit_game.streams.rail_dynamics import RailDrivenReboundRuntime
from the_orbit_game.streams import rails
from the_orbit_game.maneuvers.service import ManeuverService
from the_orbit_game.streams.rail_table import RailTable, hermite


def moving_earth_rail(path):
    duration = 86400
    body = {"body_id": "earth", "display_name": "Earth", "group": "planet",
            "mass_kg": 398600.4418 / 6.67430e-20, "radius": 6371}
    origin = np.array([1.5e8, 0., 0., 0., 30., 0.])
    header = {"frame_count": 2, "body_count": 1, "sample_dt_seconds": duration, "duration_seconds": duration,
              "units": {"position": "km", "velocity": "km/s", "time": "s", "mass": "kg"},
              "epoch_utcgregorian": "2026-01-01T00:00:00Z", "bodies": [body]}
    encoded = json.dumps(header).encode()
    rows = np.array([origin, origin + [0, 30*duration, 0, 0, 0, 0]], dtype="<f8")
    path.write_bytes(b"TOG_TRK1" + struct.pack("<I", len(encoded)) + encoded + rows.tobytes())
    return path


def decode_ft2(packet):
    magic, size, offset = struct.unpack_from("<8sII", packet)
    assert magic == b"TOG_FT2\0" and offset % 8 == 0
    header = json.loads(packet[16:16+size])
    rows = np.frombuffer(packet, "<f8", offset=offset).reshape(-1, 7)
    return header, {b["id"]: rows[b["offset"]:b["offset"]+b["count"]] for b in header["trails"]}


def ellipse(t, a=18000., e=.6):
    mean = math.sqrt(398600.4418/a**3)*t
    anomaly = mean
    for _ in range(10):
        anomaly -= (anomaly-e*math.sin(anomaly)-mean)/(1-e*math.cos(anomaly))
    return np.array([a*(math.cos(anomaly)-e), a*math.sqrt(1-e*e)*math.sin(anomaly), 0.])


def earth_probe(table, scale=1.):
    args = rails.parse_args(["--position-scale", str(scale), "--radius-scale", "1", "--future-samples", "32",
                             "--future-horizon", "86400", "--future-max-points", "1000"])
    bodies = []
    assert rails.apply_add_body_command(table, args, {"type":"command", "command":"add_body", "body_id":"probe_1",
        "frame_mode":"reference", "frame_body_id":"earth", "x":7200*scale,
        "vy":math.sqrt(398600.4418*1.6/7200)*scale}, 0, table.sample(0), bodies)
    return args, bodies


@pytest.mark.parametrize("has_craft", [False, True])
def test_negotiated_rail_worker_refreshes_only_craft_and_ephemeris_suffix(tmp_path, has_craft):
    from the_orbit_game.gateway.rail_window import RailWindowCache
    from the_orbit_game.runtime.future_wire import HEADER_PREFIX, RAIL_WINDOW_MAGIC

    table = RailTable(moving_earth_rail(tmp_path / "moving.trk"))
    args, bodies = earth_probe(table)
    if not has_craft:
        bodies.clear()
    args.mode, args.future_wire_format = "tcp", "auto"
    args.future_horizon, args.future_samples = 3600, 61
    args.dt_out, args.time_scale, args._rail_window_cadence = 10., 60., 300.
    service = ManeuverService(lambda: args._maneuver_flight, end_time=86400,
                              snapshot=lambda: rails.rail_snapshot(args, table, bodies))
    args._maneuver_service = service
    worker = rails.FutureTrailWorker(str(table.path))
    cache = RailWindowCache()
    try:
        runtime = RailDrivenReboundRuntime(table, args, bodies, 0.)
        for i in range(4):
            at = 300.*i
            runtime.advance(bodies, at)
            if i == 3:
                service.invalidate()
            assert worker.request(at, args, bodies)
            wire = worker.pop_ready(wait=True)
            magic, n, _ = HEADER_PREFIX.unpack_from(wire)
            assert magic == RAIL_WINDOW_MAGIC
            meta = json.loads(wire[16:16+n])
            assert cache.apply(wire) == (i in (0,3))
            if i in (1,2):
                assert meta["trails"][0]["count"] == 5
            header, tracks = decode_ft2(cache.snapshot())
            assert runtime.sim.t == at and header["t0"] == at
            assert tracks["earth"][-1,0] >= at+3900
            if has_craft:
                craft = tracks["probe_1"]
                assert craft[0,0] == at and craft[-1,0] == tracks["earth"][-1,0]
                np.testing.assert_allclose(craft[0,1:], bodies[0]["state"], rtol=1e-12, atol=1e-10)
                for row in craft[::8]:
                    relative = row[1:4]-table.sample(row[0])[0][:3]
                    np.testing.assert_allclose(relative, ellipse(row[0]), atol=.001)
    finally:
        worker.close()
        service.close()
        table.close()


@pytest.mark.parametrize("maneuver_worker", [False, True])
def test_earth_relative_periapsis_refines_real_rail_prediction(tmp_path, maneuver_worker):
    table = RailTable(moving_earth_rail(tmp_path / "orbit.trk"))
    try:
        args, bodies = earth_probe(table)
        if maneuver_worker:
            args.mode, args.future_wire_format = "tcp", "auto"
            service = ManeuverService(lambda: args._maneuver_flight, end_time=86400,
                                      snapshot=lambda: rails.rail_snapshot(args, table, bodies))
            args._maneuver_service = service
            worker = rails.FutureTrailWorker(str(table.path))
            try:
                runtime = RailDrivenReboundRuntime(table, args, bodies, 0.)
                assert worker.request(0, args, bodies)
                header, tracks = decode_ft2(worker.pop_ready(wait=True))
                assert runtime.sim.t == 0 and header["trajectory_id"]
                args.future_max_points = 50
                assert worker.request(0, args, bodies)
                _, limited = decode_ft2(worker.pop_ready(wait=True))
                assert set(limited) == {"probe_1"} and 32 < len(limited["probe_1"]) <= 50
            finally:
                worker.close()
                service.close()
        else:
            header, tracks = decode_ft2(rails.future_trails_binary_packet(table, 0, args, bodies))
            assert header["sampling_kind"] == "rail-hermite-v2"
        points = tracks["probe_1"].copy()
        for row in points:
            row[1:] -= table.sample_selected(row[0], [0])[0]
        assert len(points) > 32 and sum(map(len, tracks.values())) <= 1000
        assert points[-1, 0] == pytest.approx(86400)
        speed = points[:, 4:]
        angles = np.arctan2(np.linalg.norm(np.cross(speed[:-1], speed[1:]), axis=1),
                             np.einsum("ij,ij->i", speed[:-1], speed[1:]))
        errors = []
        for a, b in zip(points, points[1:]):
            for u in (.25, .5, .75):
                pos = hermite(a[1:], b[1:], u, b[0]-a[0])[:3]
                errors.append(np.linalg.norm(pos-ellipse(a[0]+(b[0]-a[0])*u)))
        print(f"{len(points)} knots, max velocity turn {angles.max():.5f} rad, max Hermite error {max(errors):.5f} km")
        assert angles.max() <= .48 and max(errors) < .001*7200
        assert bodies[0]["t0"] == 0
    finally:
        table.close()
