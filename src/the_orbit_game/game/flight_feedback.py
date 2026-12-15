"""Local session adapter. No callbacks into calculators from the orbital tick."""
from __future__ import annotations

from dataclasses import asdict

from the_orbit_game.ship_feedback import Catalog, Condition, FeedbackStore, Frame, Part, ShipSample


SCHEMA = "the_orbit_game.ship-feedback.v1"
COMMAND = "flight.feedback"
_REQUEST_FIELDS = {"type", "target", "stream_instance_id", "request_id", "command",
                   "body_id", "after", "catalog_revision"}


def part_catalog(hardware: dict, has_port: bool) -> Catalog:
    """Use the same deployed IDs for level validation and session feedback."""
    parts = [Part("hull", "船体")]
    if "profile" in hardware:
        parts.extend(Part(*item) for item in hardware["part_names"])
    if has_port:
        parts.append(Part("port."+hardware.get("port_key", "main"), "对接口"))
    return Catalog(tuple(parts))


class FlightFeedback:
    """One owner per live session. A preview has no reference to this adapter."""

    def __init__(self, world):
        self._world = world
        self._catalogs = {}
        self._store = FeedbackStore(world.session_id)

    def capabilities(self):
        return dict(schema=SCHEMA, command=COMMAND, history_limit=self._store.history_limit)

    def close(self):
        self._world = None
        self._catalogs.clear()
        self._store = None

    def capture(self, body_id: str) -> ShipSample:
        w = self._world
        if w is None:
            raise ValueError("Feedback session closed")
        if not isinstance(body_id, str) or body_id not in w.flight.crafts:
            raise ValueError("请选择本局的动态航天器")
        body = w.bodies[body_id]
        kind = body["ship_type"]
        key = kind, bool(body["port"])
        if key not in self._catalogs:
            self._catalogs[key] = part_catalog(body["hardware"], bool(body["port"]))
        frame = Frame(w.session_id, w.frame, w.time_s, w.origin_revision,
                      w.motion_revision, w.service.context_revision)
        return self._store.capture(frame, body_id, kind, self._catalogs[key])

    def report_conditions(self, sample: ShipSample, changes: tuple[Condition, ...]) -> int:
        # Validate the worker's snapshot against the current deployment. An
        # older result cannot overwrite either a newer frame or a same-frame edit.
        current = self.capture(sample.body_id)
        if current != sample:
            raise ValueError("Stale ship feedback")
        return self._store.publish(current, changes)

    def read(self, packet: dict, pilot: str) -> dict:
        if packet.keys() - _REQUEST_FIELDS:
            raise ValueError("部件反馈仅支持只读查询")
        sample = self.capture(packet.get("body_id", pilot))
        catalog = sample.catalog
        data = dict(schema=SCHEMA, **asdict(sample.frame), body_id=sample.body_id,
                    ship_type=sample.ship_type, catalog_revision=catalog.revision, sequence=sample.sequence)
        if ("after" in packet) != ("catalog_revision" in packet):
            raise ValueError("补读时请同时提供序号和部件目录版本")
        if "after" in packet:
            if not isinstance(packet["catalog_revision"], str):
                raise ValueError("无效的部件目录版本")
            events = self._store.since(sample, packet["after"])
            if catalog.revision == packet["catalog_revision"] and events is not None:
                return dict(data, mode="delta", after=packet["after"], changes=[asdict(e) for e in events])
        states = {row.part_id: row for row in sample.conditions}
        parts = []
        for part in catalog.parts:
            row = states.get(part.part_id)
            parts.append(dict(part_id=part.part_id, name=part.name,
                              status=row.status if row else "unknown", integrity=row.integrity if row else None))
        return dict(data, mode="snapshot", reset="after" in packet, parts=parts)
