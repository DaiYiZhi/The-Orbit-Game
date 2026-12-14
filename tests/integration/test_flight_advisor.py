"""Recommendations are private estimates. Only the usual preview can authorize a plan."""
from contextlib import closing
import math
import time

import numpy as np
import pytest

from the_orbit_game.game.flight_advisor import Preference, suggest
from the_orbit_game.game.flight_planner import FlightPlanner
from the_orbit_game.game.flight_world import FlightWorld
from tests.integration.test_flight_planner import command, preview


def finish(search):
    for _ in range(4):
        try:
            assert next(search) is None
        except StopIteration as done:
            return done.value
    pytest.fail("Search exceeded its work budget")


def test_refinement_finds_better_intermediate_times_without_mutating_the_grid():
    def row(xs, y):
        return [dict(departure_s=x, arrival_s=y, status="estimate", constraint={},
                     fuel_kg=10.+(x-3.)**2+(y-13.)**2) for x in xs]

    grid = [row([0., 8.], y) for y in (10., 18.)]
    best = finish(suggest(Preference(0., 85.), 100., grid, row))
    candidate = best["candidate"]
    # Even if every coarse estimate is too expensive, search for a feasible one.
    assert (candidate["departure_s"], candidate["arrival_s"]) == (3., 13.)
    assert best["remaining_kg"] == 90. and best["refinements"] <= 3*3*8
    assert all(c["constraint"] == {} for r in grid for c in r)
    assert candidate["constraint"] == {"reserve_kg": 85.}
    locked = finish(suggest(Preference(1., 0.), 100., [[grid[0][1]]], row))
    assert locked["candidate"]["departure_s"] == 8. and locked["refinements"] == 0
    assert not grid[0][1]["constraint"]


@pytest.mark.parametrize("weight,arrival", [(0., 18.), (.5, 14.), (1., 10.)])
def test_distinct_preferences_and_locked_departure(weight, arrival):
    def row(xs, t):
        assert xs == [7.]
        return [dict(departure_s=7., arrival_s=t, constraint={}, fuel_kg={10.: 10., 14.: 4., 18.: 2.}.get(t, 1.),
                     status="estimate" if t in (10., 14., 18.) else "surface")]

    grid = [row([7.], t) for t in [18., 14., 10., 10.]]
    result = finish(suggest(Preference(weight, 90.), 100., grid, row))
    assert result["candidate"]["arrival_s"] == arrival
    assert result["feasible"] == 3 and result["frontier_count"] == 3
    assert result["saved_vs_earliest_kg"] == 10.-result["candidate"]["fuel_kg"]
    assert result["earlier_vs_cheapest_s"] == 18.-arrival


def test_no_estimates_and_oversized_reserve_never_suggest_a_plan():
    cell = dict(departure_s=0., arrival_s=30., constraint={}, fuel_kg=2.)
    for status in ("estimate", "coverage", "order", "budget", "surface", "surface_review", "failed", "no_solution"):
        grid = [[dict(cell, status=status)]]
        result = finish(suggest(Preference(.5, 99.), 100., grid, None))
        assert result["status"] == "no_feasible" and result["candidate"] is None
        assert result["reason"] == ("reserve" if status == "estimate" else "window")
        assert result["feasible"] == result["refinements"] == 0


def test_shortlist_keeps_distinct_times_and_never_relaxes_reserve():
    def row(xs, at):
        return [dict(departure_s=x, arrival_s=at, constraint={}, status="estimate",
                     fuel_kg=30.-at+x/10.) for x in xs]

    grid = [row(range(10), y) for y in range(10, 21)]
    result = finish(suggest(Preference(0., 85.), 100., grid, row))
    picks = [result["candidate"], *(entry["candidate"] for entry in result["alternatives"])]
    assert 2 <= len(picks) <= 4
    for i, c in enumerate(picks):
        assert c["constraint"]["reserve_kg"] == 85. and c["fuel_kg"] <= 15.
        assert all(abs(c["arrival_s"]-b["arrival_s"]) >= 2. or
                   abs(c["departure_s"]-b["departure_s"]) >= 1.8 for b in picks[:i])
    assert not any(c["constraint"] for r in grid for c in r)


@pytest.mark.parametrize("locked", [False, True])
def test_alternative_departure_keeps_selected_arrival_within_refinement_budget(locked):
    visited = set()

    def row(xs, t):
        assert len(xs) <= 21 and not visited.intersection((x, t) for x in xs)
        visited.update((x, t) for x in xs)
        return [dict(departure_s=x, arrival_s=t, constraint={}, status="estimate",
                     fuel_kg=10.+(t-14.)**2+x/10.) for x in xs]

    grid = [row([0., 2., 4., 6., 8.], at) for at in ([14.] if locked else [10., 18.])]
    previous = len(visited)
    it = suggest(Preference(0., 85.), 100., grid, row)
    for _ in range(4):
        try:
            next(it)
        except StopIteration as done:
            result = done.value
            break
        assert 0 < len(visited)-previous <= 24
        previous = len(visited)
    else:
        pytest.fail("Exceeded three rounds")
    assert result["considered"] == len(visited)
    assert result["candidate"]["departure_s"] == 0. and result["candidate"]["arrival_s"] == 14.
    alt = next(item["candidate"] for item in result["alternatives"] if item["candidate"]["arrival_s"] == 14.)
    assert alt["departure_s"] == 8.
    assert alt["constraint"]["reserve_kg"] == 85.
    if locked:
        assert {y for _, y in visited} == {14.}


def window_args():
    return dict(target_body_id="SC-64", reference_body_id="earth", clearance_m=1000.,
                relative_velocity_m_s=[0., 0., 0.], departures_s=[60.+120.*i for i in range(11)],
                arrivals_s=[1560.+300.*i for i in range(11)])


def scan(planner, key, **fields):
    args = dict(window_args(), **fields)
    ack = command(planner, key, "flight.window", **args)
    assert ack.get("queued"), ack
    deadline = time.monotonic()+20.
    rows = []
    while time.monotonic() < deadline:
        for result in planner.poll():
            if result.get("request_id") != key:
                continue
            assert result["ok"] and "preview_token" not in result
            if result.get("progress"):
                assert "optimization" not in result
                rows.append(result["cells"])
            else:
                assert result["complete"] and len(rows) == len(args["arrivals_s"])
                return rows, result.get("optimization")
        time.sleep(.001)
    pytest.fail("window timed out")


def test_real_window_preserves_manual_rows_and_full_review_enforces_reserve():
    with closing(FlightWorld()) as world, closing(FlightPlanner(world)) as planner:
        initial = world.state_rows()
        original, none = scan(planner, "manual")
        assert none is None
        rows, result = scan(planner, "assist", optimizer=dict(time_weight=0., reserve_kg=100.))
        assert rows == original and not planner.ready and not planner.service.previews
        cell = result["candidate"]
        assert result["status"] == "recommended" and result["refinements"] > 0
        assert cell["fuel_kg"] <= min(c["fuel_kg"] for r in rows for c in r if c["status"] == "estimate")
        assert result["remaining_kg"] >= 100. and cell["constraint"]["reserve_kg"] == 100.
        assert not any("reserve_kg" in c.get("constraint", {}) for r in rows for c in r)
        args = dict(target_body_id="SC-64", horizon_s=cell["arrival_s"]+120.,
                    burn_fit=dict(mode="auto", thrust_n=120000.))
        invalid = dict(cell["constraint"], reserve_kg=world.flight.crafts["SC-37"].fuel_mass_kg)
        blocked = preview(planner, cell["segments"], key="reserve", constraint=invalid, **args)
        assert not blocked.get("preview_token")
        assert any("保留量" in item for item in blocked["review"]["failures"])
        assert not planner.ready and not planner.service.previews
        accepted = preview(planner, cell["segments"], key="confirm", constraint=cell["constraint"], **args)
        assert accepted.get("preview_token"), accepted["review"]
        report = accepted["review"]
        assert report["remaining_kg"] >= report["reserve_kg"] == 100.
        assert report["remaining_kg"]+report["fuel_kg"] == pytest.approx(world.flight.crafts["SC-37"].fuel_mass_kg)
        assert not world.flight.executions and not world.events and world.time_s == 0.
        np.testing.assert_array_equal(initial, world.state_rows())


def test_one_revolution_can_rescue_a_locked_window_and_pass_powered_review():
    """Cooperative transfer between two circular orbits in the full local world."""
    with closing(FlightWorld()) as world, closing(FlightPlanner(world)) as planner:
        departure, arrival = 60., 8060.
        mu = world.bodies["earth"]["mu"]
        # At departure the first ship is approximately on +X. At arrival
        # the destination is on +Y. Actual endpoints include all Rail forces.
        for ship, radius, at, phase in (("SC-37", 7.e6, departure, 0.),
                                        ("SC-64", 8.e6, arrival, math.pi/2)):
            p = world.flight.sim.particles[world.flight.body_indices[ship]]
            v = math.sqrt(mu/radius)
            theta = phase-at*v/radius
            p.x, p.y, p.z = radius*math.cos(theta), radius*math.sin(theta), 0.
            p.vx, p.vy, p.vz = -v*math.sin(theta), v*math.cos(theta), 0.
        initial = world.state_rows()
        params = dict(departures_s=[departure], arrivals_s=[arrival], budget_m_s=2000.)
        grid, _ = scan(planner, "manual", **params)
        assert grid[0][0]["status"] == "surface"
        rows, result = scan(planner, "turn", optimizer=dict(reserve_kg=1000.), **params)
        assert rows == grid and not planner.ready
        assert result["considered"] == result["feasible"] == 1 and result["refinements"] == 0
        assert result["alternatives"] == []
        c = result["candidate"]
        assert c["revolutions"] == 1 and c["lambert_branch"] in (0, 1)
        assert c["delta_v_m_s"] < 2000. and c["periapsis_altitude_m"] > 0.
        assert [n["id"] for n in c["segments"]] == ["N01", "N02"]
        assert [n["start_s"] for n in c["segments"]] == [departure, arrival]
        assert c["constraint"]["mode"] == "match"
        denied = scan(planner, "insufficient", optimizer=dict(reserve_kg=7999.), **params)[1]
        assert denied["status"] == "no_feasible" and denied["reason"] == "reserve"
        assert not world.flight.executions and not world.events
        result = preview(planner, c["segments"], key="check", constraint=c["constraint"],
                         target_body_id="SC-64", horizon_s=arrival+120.,
                         burn_fit=dict(mode="auto", thrust_n=120000.))
        report = result["review"]
        assert result.get("preview_token"), report
        assert not report["failures"] and report["contact"] is None
        assert report["surface_clearance_m"] > 0. and report["remaining_kg"] >= 1000.
        assert report["position_error_m"] < 50. and report["speed_error_m_s"] < .1
        assert world.time_s == 0. and not world.flight.executions and not world.events
        np.testing.assert_array_equal(initial, world.state_rows())


def test_cancel_or_change_frame_while_refining():
    with closing(FlightWorld()) as world, closing(FlightPlanner(world)) as planner:
        scan(planner, "populate")
        for index in range(2):
            key = f"test{index}"
            assert command(planner, key, "flight.window", **window_args(), optimizer={})["queued"]
            for _ in range(11):
                assert planner.poll()[0]["progress"]
            assert not planner.poll() and planner.scan is not None
            if not index:
                assert command(planner, "cancel", "flight.cancel_window")["cancelled"]
            else:
                world.frame += 1
                failed, = planner.poll()
                assert failed["code"] == "stale_preview" and "optimization" not in failed
            assert not planner.poll() and planner.scan is None
            assert not planner.ready and not world.flight.executions


def test_optimizer_rejects_invalid_preferences_without_starting_work():
    with closing(FlightWorld()) as world, closing(FlightPlanner(world)) as planner:
        for bad in (False, None, [], {"extra": 1}, {"time_weight": True}, {"time_weight": 1.01},
                    {"time_weight": -1}, {"reserve_kg": -1}, {"reserve_kg": math.inf}):
            assert not command(planner, "bad", "flight.window", **window_args(), optimizer=bad)["ok"]
        for override in (dict(clearance_m=0.), dict(relative_velocity_m_s=None),
                         dict(relative_velocity_m_s=[0., 1., 0.])):
            args = dict(window_args(), optimizer={}, **override)
            assert not command(planner, "bad", "flight.window", **args)["ok"]
        assert planner.worker is None and planner.scan is None
