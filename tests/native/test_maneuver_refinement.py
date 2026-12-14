"""Same accepted windows for every display grid, including a right-side impulse."""
import math
from contextlib import closing

import numpy as np
import pytest

from the_orbit_game.maneuvers.model import parse_plan
from the_orbit_game.maneuvers.preview import PredictionCache, _adaptive_future, calculate
from the_orbit_game.maneuvers.groups import PACKED, packed_dependencies
from the_orbit_game.maneuvers.native import NativeSampler
from tests.native.test_orbital_p5 import kepler, scene
from tests.unit.test_native_maneuvers import definition


def test_incremental_refinement_reuses_accepted_windows(tmp_path):
    flight, table, source = scene(tmp_path, count=1, policy="single-v1")
    with closing(table), closing(PredictionCache()) as cache:
        plan = definition(kind="impulse")
        plan["segments"][0]["start_s"] = 300.
        flight.schedule(parse_plan(plan), 0.)
        snapshot = {**source, **flight.snapshot(), "rail_future_frames": {"ship": "earth"}}
        request = dict(samples=2, horizon_s=19200., required_body_ids=["ship"], _diagnostics=True, _max_points=2048)
        handles = flight.native.lib.the_orbit_game_fc_trajectory_handles
        before = handles()
        for rounds in range(7):
            value = _adaptive_future(snapshot, request, cache, lambda: None, rounds=rounds)
            diagnostic = value["diagnostics"]
            metrics = diagnostic["native"]
            work = metrics["accepted_steps"], metrics["checkpoints"]
            if not rounds:
                baseline = work
            assert work == baseline and diagnostic["restores"] == 1
            assert not diagnostic["reuse"]["recomputed_intervals"]
            exact = calculate(snapshot, request, cache=cache, future_times=value["times_s"], array_output=True)
            np.testing.assert_array_equal(value["_trajectory"][2], exact["_trajectory"][2])
            for key in ("nodes", "crafts", "final_states", "sample_kinds", "trajectory_events"):
                assert value[key] == exact[key]
            assert handles() == before
        assert diagnostic["refinement_rounds"] == 6 and len(value["times_s"]) > 3
        event, = value["trajectory_events"]
        assert not event["continuous"] and event["time_s"] == 300.
        j = value["times_s"].index(300.)
        assert value["sample_kinds"][j] == 2
        assert tuple(value["_trajectory"][2][j, list(value["_trajectory"][0]).index("ship"), 3:]) == event["right"]["ship"][1]
        print("rounds, grid, steps, checkpoints", diagnostic["refinement_rounds"], len(value["times_s"]), *work)
        with closing(PredictionCache(max_bytes=1)) as tiny:
            limited = _adaptive_future(snapshot, request, tiny, lambda: None)
            assert limited["diagnostics"]["restores"] > 1
            assert limited["diagnostics"]["reuse"]["recomputed_intervals"]
            np.testing.assert_array_equal(limited["_trajectory"][2], value["_trajectory"][2])
        assert handles() == before


@pytest.mark.parametrize("count", [255, 256, 257, 1024, 2000])
def test_packed_policy_does_not_collapse_or_split_dependencies(count):
    from tests.unit.test_orbital_p5 import plan
    ids = [str(i) for i in range(count)]
    groups = packed_dependencies(ids, [plan("0", "1"), plan("1", "2")])
    assert len(groups) == 8 and sorted(sum(groups, ())) == sorted(ids)
    assert any({"0", "1", "2"} <= set(group) for group in groups)
    assert max(map(len, groups)) <= math.ceil(count/8)
    assert packed_dependencies(ids, [plan("0", "missing")]) == (tuple(sorted(ids)),)


def test_batch_call_count_and_mixed_burn_determinism(tmp_path):
    controls = []
    for workers in (1, 2, 4):
        flight, table, _ = scene(tmp_path, count=257, workers=workers, policy=PACKED)
        with closing(table):
            for body in flight.crafts:
                flight.schedule(parse_plan({**definition(duration=60.), "body_id": body}), 0.)
            flight.advance(0.)
            snapshot = flight.native.session_calls
            for t in (1., 2., 3.):
                assert flight.advance_to_boundary(t, event_body_ids=()) is None
            assert flight.native.session_calls-snapshot == 3
            assert len(flight.native.groups.sessions) == 8
            event = flight.advance_to_boundary(70., event_body_ids=["ship"])
            assert tuple(event["left"]) == ("ship",)
            assert flight.sim.t == 60.
            controls.append((NativeSampler(flight, flight.crafts).sample().tobytes(), flight.status(),
                             flight.events, flight.nodes, flight.native.trajectory_info()))
    assert controls[0] == controls[1] == controls[2]


def test_packed_257_one_hour_against_independent_ellipses(tmp_path):
    flight, table, _ = scene(tmp_path, count=257, workers=4, policy=PACKED)
    with closing(table):
        sampler = NativeSampler(flight, flight.body_indices)
        peak = np.zeros(2)
        for end in range(300, 3601, 300):
            flight.advance_to_boundary(end)
            assert flight.sim.t == end
            assert flight.native.trajectory_info()["cache_bytes"] <= 16*1024*1024
            for t, rows in zip((end-150., end), sampler.sample_trajectory([end-150., end]), strict=True):
                expected = [kepler(t, .7 if i == 0 else 0., 7.e6+i*1000) for i in range(257)]
                errors = np.linalg.norm(rows.reshape(-1, 2, 3)-expected, axis=2)
                peak = np.maximum(peak, errors.max(axis=0))
        print("packed 257 max m, m/s", *peak)
        assert peak[0] < .01 and peak[1] < 1.e-5


def test_single_rail_and_read_only_lanes_preserve_bits(tmp_path):
    from the_orbit_game.maneuvers.native import SealedTrajectory
    runs = []
    for workers in (1, 2, 4):
        flight, table, _ = scene(tmp_path, count=257, policy="single-v1")
        with closing(table):
            flight.native.force_lanes(workers)
            for body in list(flight.crafts)[::10]:
                flight.schedule(parse_plan({**definition(duration=60.), "body_id": body}), 0.)
            flight.advance_to_boundary(30.)
            with closing(SealedTrajectory(NativeSampler(flight, [*flight.crafts, "earth"]))) as window:
                rows, kinds = window.sample(np.linspace(30., 0., 257), workers=workers)
            runs.append((rows.tobytes(), kinds.tobytes(), flight.native.trajectory_info(), flight.status()))
    assert runs[0] == runs[1] == runs[2]


@pytest.mark.parametrize("samples", [2, 253, 8192])
def test_bounded_coast_windows_after_an_event_match_individual_stops(tmp_path, samples, monkeypatch):
    _, table, source = scene(tmp_path, count=2, policy="single-v1")
    with closing(table):
        request = dict(command="maneuver.preview", samples=samples, horizon_s=7200.,
                       required_body_ids=["ship", "earth"], plan=definition(duration=60.))
        expected = calculate(source, {**request, "_diagnostics": True}, array_output=True)
        batches = []
        coast = NativeSampler.predict_coast

        def observe(self, stops, *args):
            assert not self.flight.session.watched and self.flight.sim.t >= 60.
            assert 1 <= len(stops) <= 8
            batches.append(stops)
            return coast(self, stops, *args)

        monkeypatch.setattr(NativeSampler, "predict_coast", observe)
        result = calculate(source, request, array_output=True)
        assert batches and result["timings_ms"]["coast_batch"] > 0
        for field in ("times_s", "nodes", "trajectory_events", "sample_kinds", "crafts", "final_states"):
            assert result[field] == expected[field]
        np.testing.assert_array_equal(result["_trajectory"][2], expected["_trajectory"][2])
        batches.clear()

        def cancel():
            if batches:
                raise InterruptedError

        with pytest.raises(InterruptedError):
            calculate(source, request, array_output=True, check_active=cancel)
        assert len(batches) == 1
