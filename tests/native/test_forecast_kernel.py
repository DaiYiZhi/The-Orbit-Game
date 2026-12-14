"""Display grids never select physical stops and use the original Rail descriptor."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
import gc
import math
from threading import Event
from types import SimpleNamespace

import numpy as np
import pytest

from the_orbit_game.streams.rail_future_sampling import forecast_rows, refine_columns, refined_prediction_times, refined_times
from the_orbit_game.streams.rail_table import RailTable
from tests.native.test_flight_core import rail_fixture
from tests.unit.test_orbital_p4 import fixture


def test_hermite_tracks_and_partial_final_interval(tmp_path):
    base = 1.e9
    with closing(RailTable(fixture(tmp_path/"orbit.trk", start=base))) as table:
        t = base + np.array([17., 12., 0., 10., 2., 10., .25])
        expected = np.array([table.sample_selected(at, [0]) for at in t])
        with ThreadPoolExecutor(max_workers=4) as pool:
            parts = list(pool.map(lambda _: forecast_rows(table, t, [0], .125, tracks=True), range(8)))
        for block in parts:
            np.testing.assert_array_equal(block[0, :, 0], t)
            np.testing.assert_array_equal(block[0, :, 1:], expected[:, 0]*.125)
        assert not np.shares_memory(parts[0], parts[1])
        assert forecast_rows(table, [], [0], tracks=True).shape == (1, 0, 7)
        for wrong in (base-1, base+17.001, math.inf, math.nan):
            with pytest.raises(ValueError):
                forecast_rows(table, [base, wrong], [0])
        with pytest.raises(ValueError):
            forecast_rows(table, t, [1])


def test_forecast_reader_reuse_and_close_during_read(tmp_path):
    with closing(rail_fixture(tmp_path)) as table:
        initial = forecast_rows(table, [1.], [0])
        finalizer = table._forecast_reader._finalizer
        np.testing.assert_array_equal(forecast_rows(table, [1.], [0]), initial)
        assert table._forecast_reader._finalizer is finalizer
        sample = table._forecast_reader.sample
        entered, proceed = Event(), Event()

        def suspended(*args):
            entered.set()
            assert proceed.wait(5.)
            return sample(*args)

        table._forecast_reader.sample = suspended
        with ThreadPoolExecutor(max_workers=1) as pool:
            worker = pool.submit(forecast_rows, table, [1.], [0])
            assert entered.wait(5.)
            table.close()
            assert finalizer.alive
            proceed.set()
            np.testing.assert_array_equal(worker.result(), initial)
        gc.collect()
        assert not finalizer.alive
        with pytest.raises(ValueError):
            forecast_rows(table, [1.], [0])


def test_forecast_rechecks_identity_on_reuse(tmp_path):
    with closing(rail_fixture(tmp_path)) as table:
        forecast_rows(table, [1.], [0])
        with table.path.open("ab") as stream:
            stream.write(b"x")
        with pytest.raises(ValueError, match="changed"):
            forecast_rows(table, [2.], [0])


def test_legacy_unsorted_duplicated_columns_and_omitted_primary(tmp_path, monkeypatch):
    with closing(rail_fixture(tmp_path)) as table:
        grid = np.linspace(0., 20., 13)
        raw = forecast_rows(table, grid, [1, 0, 1])
        np.testing.assert_array_equal(raw, [table.sample_selected(t, [1, 0, 1]) for t in grid])
        np.testing.assert_array_equal(forecast_rows(table, [-1., 22.], [0]), raw[[0, -1], 1:2])
        states = np.random.default_rng(17).normal(size=(len(grid), 3, 6))
        states[:, 0] += raw[:, 0]
        states[:, 2] = raw[:, 1]
        prediction = {"_trajectory": (["craft", "other", "earth"], (), states),
                      "times_s": grid.tolist(), "trajectory_events": []}
        initial = dict(units=SimpleNamespace(meters_per_unit=1.))
        frames = dict(craft="moon", other="earth")
        expect = refined_times(grid, [states[:, 0]-raw[:, 0], states[:, 1]-raw[:, 1]], 17)
        assert refined_prediction_times(prediction, frames, initial, table, 51) == expect
        with pytest.raises(ValueError, match="Translated"):
            refined_prediction_times(prediction, frames, dict(initial, rail=dict(inertial_origin="earth")), table, 51)
        monkeypatch.setenv("THE_ORBIT_GAME_FLIGHT_BACKEND", "python")
        assert refined_prediction_times(prediction, frames, initial, table, 51) == expect


@pytest.mark.parametrize("count", [1, 16, 128])
def test_adaptive_selection_matches_reference(count):
    rng = np.random.default_rng(109)
    t = np.cumsum(rng.uniform(.1, 2., size=137))
    data = rng.normal(size=(len(t), count+1, 6))
    pairs = [(i, count) for i in range(count)]
    for limit in (138, 173, 300):
        expected = refined_times(t, (data[:, i]-data[:, count] for i in range(count)), limit)
        assert refine_columns(t, data, data, pairs, limit) == expected


def test_hidden_revolutions_stable_ties_and_invalid_input():
    data = np.zeros((4, 2, 6))
    data[:, 0, 0], data[:, 0, 4] = 1., 2*math.pi
    t = [0., 1., 2., 3.]
    assert refine_columns(t, data, data, [(0, 1)], 5) == [0., .5, 1., 2., 3.]
    assert refine_columns(t, data, data, [(0, 0)], 8) is None
    assert refine_columns(t, data, data, [(0, 1)], 4) is None
    with pytest.raises(ValueError):
        refine_columns(t, data, data, [(2, 0)], 8)
    for epoch, component in [(-1, 0), (0, 3), (2, 4)]:
        invalid = data.copy()
        invalid[epoch, 0, component] = math.nan
        with pytest.raises(ValueError):
            refine_columns(t, invalid, invalid, [(0, 1)], 8)
