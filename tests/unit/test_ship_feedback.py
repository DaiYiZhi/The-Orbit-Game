"""The component feedback contract works without a world, renderer or socket."""
import ast
from dataclasses import FrozenInstanceError, replace
from pathlib import Path
import pickle
import sys

import pytest

from the_orbit_game import ship_feedback
from the_orbit_game.ship_feedback import Catalog, Condition, FeedbackStore, Frame, Part


def sample(store, frame=3, key="SC-01"):
    return store.capture(Frame("demo", frame, frame*.05, 2, 0, 1), key, "test",
                         Catalog((Part("part.panel", "面板"), Part("hull", "船体"))))


def test_value_boundary_and_catalog_identity():
    store = FeedbackStore("demo")
    before = sample(store)
    assert not store._states and before.conditions == ()
    assert pickle.loads(pickle.dumps(before)) == before
    with pytest.raises(FrozenInstanceError):
        before.sequence = 42
    assert Catalog(before.catalog.parts[::-1]) == before.catalog
    assert Catalog((Part("hull","更名"),)).revision != Catalog((Part("hull","船体"),)).revision
    with pytest.raises(ValueError):
        Catalog((Part("hull","重复"), Part("hull","船体")))
    with pytest.raises(ValueError):
        replace(before.frame, t=float("nan"))


def test_transaction_replay_gap_and_body_isolation():
    store = FeedbackStore("demo", history_limit=2)
    before = sample(store)
    one = Condition("part.panel", "intact", 1.)
    two = Condition("part.panel", "damaged", .25)
    bad = Condition("missing","offline")
    for changes in ((one, bad), (one, one), (one, "bad")):
        with pytest.raises(ValueError):
            store.publish(before, changes)
    assert store.since(before,0) == () and not store._states
    assert store.publish(before, (one,)) == 1
    assert store.publish(sample(store), (one,)) == 1
    with pytest.raises(ValueError, match="sequence"):
        store.publish(before, (two,))
    assert store.publish(sample(store,4), (two,Condition("hull","offline",0.))) == 3
    current = sample(store,5)
    assert store.since(current,0) is None
    assert store.since(current,4) is None
    assert store.since(current,3) == ()
    assert [e.sequence for e in store.since(current,1)] == [2,3]
    assert all(e.frame.frame_sequence==4 for e in store.since(current,1))
    assert current.conditions == (two,Condition("hull","offline",0.))
    assert sample(store,key="SC-02").sequence == 0
    with pytest.raises(ValueError,match="frame"):
        store.publish(sample(store,2), (one,))
    with pytest.raises(ValueError,match="session"):
        FeedbackStore("other").publish(before,(one,))
    with pytest.raises(ValueError,match="catalog"):
        store.capture(current.frame,current.body_id,"changed",current.catalog)
    with pytest.raises(ValueError):
        store.since(current,True)


@pytest.mark.parametrize("status,value", [
    ("broken",None), ("unknown",0), ("damaged",True), ("damaged",-1), ("damaged",1.1),
    ("damaged",float("nan")), ("offline",float("inf"))
])
def test_bad_conditions(status,value):
    with pytest.raises(ValueError):
        Condition("part.panel",status,value)


def test_domain_has_no_game_transport_or_renderer_imports():
    directory = Path(ship_feedback.__file__).parent
    for path in directory.glob("*.py"):
        for node in ast.walk(ast.parse(path.read_text(encoding="utf-8"))):
            if isinstance(node, ast.ImportFrom):
                assert node.level == 1 or (not node.level and node.module.split(".")[0] in sys.stdlib_module_names)
            if isinstance(node, ast.Import):
                assert {alias.name.split(".")[0] for alias in node.names} <= sys.stdlib_module_names
