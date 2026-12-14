"""Cumulative propulsion accounting through the isolated flight review."""
import math

import pytest

from the_orbit_game.game.flight_window import impulse
from the_orbit_game.maneuvers.model import G0
from tests.integration.test_flight_burn_fit import BODY, commit, draft, lab, review


def _burn(name="curve", start=0., isp=1200.):
    return dict(id=name, kind="burn", start_s=start, duration_s=6., isp_s=isp,
                thrust_curve=[dict(t_s=0., thrust_n=0.), dict(t_s=2., thrust_n=12000.),
                              dict(t_s=6., thrust_n=6000.)],
                direction=dict(mode="curve", keys=[dict(t_s=0., vector=[1., 0., 0.]),
                                                   dict(t_s=6., vector=[0., 1., 0.])]))


def _explicit(world, key, nodes):
    request = draft(world, request_id=key, nodes=nodes)
    request.pop("burn_fit")
    return request


def test_explicit_thrust_curve_budget_is_checked_on_each_preview():
    with lab() as (world, planner):
        craft = world.flight.crafts[BODY]
        mass = craft.dry_mass_kg + craft.fuel_mass_kg
        # The two trapezoids contribute 12000 + 36000 N s, independently of steering.
        expected = -1200.*G0*math.log1p(-48000./(1200.*G0)/mass)
        for key, limit, accept in (("low", expected-.01, False), ("high", expected+.01, True)):
            request = _explicit(world, key, [_burn()])
            # Keep the terminal tolerances wide to isolate the propulsion budget.
            request.update(target_body_id="SC-04", constraint=dict(target_body_id="SC-04", epoch_s=0.,
                context_revision=world.service.context_revision, departure_s=0., arrival_s=30.,
                clearance_m=1000., offset_m=[1000., 0., 0.], relative_velocity_m_s=[0., 0., 0.],
                position_tolerance_m=1.e12, speed_tolerance_m_s=1.e6, budget_m_s=limit))
            result = review(planner, request)
            assert result["review"]["delta_v_m_s"] == pytest.approx(expected, rel=1.e-12)
            assert result["review"]["failures"] == ([] if accept else ["Δv 超预算"])
            assert bool(result.get("preview_token")) == accept
            assert not world.flight.executions and world.time_s == 0.


def test_mixed_specific_impulses_ignore_burn_delta_v_fields_and_advance_mass_in_order():
    with lab() as (world, planner):
        nodes = [dict(_burn(), delta_v_m_s=99999.), impulse("kick", 6., [0., 3., 0.], 300.),
                 _burn("next", 6., 600.)]
        result = review(planner, _explicit(world, "mixed", nodes))
        assert result.get("preview_token"), result
        start = 12000.
        first = start-48000./(1200.*G0)
        second = first*math.exp(-3./(300.*G0))
        end = second-48000./(600.*G0)
        expected = 1200.*G0*math.log(start/first) + 3. + 600.*G0*math.log(second/end)
        assert result["review"]["delta_v_m_s"] == pytest.approx(expected, abs=1.e-9)
        assert result["review"]["fuel_kg"] == pytest.approx(start-end, abs=1.e-9)


@pytest.mark.parametrize("boundary", [2., 6.])
def test_revision_uses_remaining_mass_before_replaced_impulse_or_cutoff(boundary):
    with lab() as (world, planner):
        original = [_burn(), impulse("old", 6., [0., 80., 0.], 300.)]
        first = review(planner, _explicit(world, "first", original))
        assert commit(world, planner, first)["ok"]
        world.step(1.)
        request = _explicit(world, "change", [_burn(isp=600.)])
        request["plan"]["revision"] = 2
        request.update(replace_active=True, effective_time_s=boundary,
                       _flight={"_replacement_fuel_kg": 1.})
        changed = review(planner, request)
        assert changed.get("preview_token"), changed
        # The old impulse exactly at the replacement boundary must never fire.
        activation = 12000.-(12000. if boundary == 2. else 48000.)/(1200.*G0)
        end = activation-48000./(600.*G0)
        assert changed["review"]["delta_v_m_s"] == pytest.approx(600.*G0*math.log(activation/end), abs=1.e-9)
        # Fuel covers the entire preview, including the old burn up to the boundary.
        assert changed["review"]["fuel_kg"] == pytest.approx(12000.-3000./(1200.*G0)-end, abs=1.e-9)
        assert "_replacement_fuel_kg" not in changed["preview"]
        assert world.flight.executions[BODY].plan.revision == 1 and not world.flight.replacements


def test_identical_auto_and_explicit_burn_plans_have_the_same_budget_cost():
    with lab() as (world, planner):
        fitted = review(planner, draft(world))
        fit = fitted["preview"]["burn_fit"]
        explicit = review(planner, _explicit(world, "explicit", fit["plan"]["segments"]))
        assert fitted.get("preview_token") and explicit.get("preview_token")
        assert fitted["review"]["delta_v_m_s"] == fit["delivered_delta_v_m_s"]
        assert explicit["review"]["delta_v_m_s"] == fitted["review"]["delta_v_m_s"]
