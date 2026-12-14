"""Session-scoped condition snapshots and bounded change history."""
from __future__ import annotations

from collections import deque
from dataclasses import dataclass, field

from .model import Catalog, Change, Condition, Frame, ShipSample


@dataclass(slots=True)
class _State:
    ship_type: str
    revision: str
    history: deque[Change]
    current: dict[str, Condition] = field(default_factory=dict)
    sequence: int = 0


class FeedbackStore:
    """Single writer. Only bodies with reported changes allocate persistent state."""

    def __init__(self, session_id: str, history_limit: int = 64):
        if type(history_limit) is not int or history_limit < 1:
            raise ValueError("Invalid feedback history limit")
        self.session_id = session_id
        self.history_limit = history_limit
        self._states: dict[str, _State] = {}

    def _state(self, frame: Frame, body_id: str, ship_type: str, catalog: Catalog):
        if frame.stream_instance_id != self.session_id:
            raise ValueError("Stale feedback session")
        state = self._states.get(body_id)
        if state and (ship_type != state.ship_type or catalog.revision != state.revision):
            raise ValueError("Stale feedback catalog")
        return state

    def capture(self, frame: Frame, body_id: str, ship_type: str, catalog: Catalog) -> ShipSample:
        state = self._state(frame, body_id, ship_type, catalog)
        return ShipSample(frame, body_id, ship_type, catalog, state.sequence if state else 0,
                          tuple(state.current.values()) if state else ())

    def publish(self, sample: ShipSample, changes: tuple[Condition, ...]) -> int:
        state = self._state(sample.frame, sample.body_id, sample.ship_type, sample.catalog)
        if sample.sequence != (state.sequence if state else 0):
            raise ValueError("Stale feedback sequence")
        if state and (sample.frame.frame_sequence < state.history[-1].frame.frame_sequence
                      or sample.frame.t < state.history[-1].frame.t):
            raise ValueError("Stale feedback frame")
        if not isinstance(changes, tuple) or len(changes) > len(sample.catalog.parts):
            raise ValueError("Invalid component batch")
        # Validate the whole result before advancing any cursor.
        seen = set()
        for row in changes:
            if not isinstance(row, Condition) or row.part_id not in sample.catalog.ids or row.part_id in seen:
                raise ValueError("Unknown or duplicate part")
            seen.add(row.part_id)
        for row in changes:
            if state is None:
                state = _State(sample.ship_type, sample.catalog.revision, deque(maxlen=self.history_limit))
                self._states[sample.body_id] = state
            if state.current.get(row.part_id) != row:
                state.sequence += 1
                state.current[row.part_id] = row
                state.history.append(Change(state.sequence, sample.frame, row))
        return state.sequence if state else 0

    def since(self, sample: ShipSample, after: int) -> tuple[Change, ...] | None:
        """None means the reader must replace its baseline. Empty means up to date."""
        if type(after) is not int or after < 0:
            raise ValueError("Invalid feedback cursor")
        state = self._state(sample.frame, sample.body_id, sample.ship_type, sample.catalog)
        if sample.sequence != (state.sequence if state else 0):
            raise ValueError("Stale feedback sequence")
        if not state:
            return () if after == 0 else None
        if after < state.history[0].sequence-1 or after > state.sequence:
            return None
        return tuple(event for event in state.history if event.sequence > after)
