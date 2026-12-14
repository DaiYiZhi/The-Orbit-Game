"""Run live commands at a simulation boundary shared by REBOUND and Rail."""
from __future__ import annotations

from dataclasses import dataclass
from typing import Callable

from the_orbit_game.maneuvers.state_stream import ManeuverStateStream
from the_orbit_game.runtime.delivery import TCPSink
from the_orbit_game.runtime.timing import (
    RealtimePacer, RuntimeControlServer, RuntimeSeek, RuntimeTimingState,
    apply_runtime_timing_command, resolve_runtime_seek_command, runtime_seek_packet,
)
from the_orbit_game.streams.prediction import apply_future_settings


@dataclass(slots=True)
class StreamChanges:
    timing: bool = False
    seek: bool = False
    topology: bool = False
    prediction: bool = False
    maneuver: bool = False


class StreamControl:
    """The simulation owns state changes. This class orders commands and replies."""

    def __init__(self, args, service, sink, *, name: str, start: float, end: float):
        self.args = args
        self.service = service
        self.sink = sink
        self.end = end
        self.timing = RuntimeTimingState(time_scale=args.time_scale, dt_out=args.dt_out)
        self.pacer = RealtimePacer()
        self.pacer.reset(start, self.timing.snapshot())
        self.server = RuntimeControlServer(args.control_host, args.control_port, self.timing, name=name)
        self.status = ManeuverStateStream(service, sink)
        service.activity = self.timing.activity

    def start(self, topology: Callable[[], dict], snapshot: Callable[[], dict]) -> None:
        if isinstance(self.sink, TCPSink):
            self.sink.activity = self.timing.activity
            self.sink.set_baseline(lambda: [
                {**topology(), **self.service.capabilities()}, snapshot(),
                self.status.reconnect_state(), self.timing.snapshot().packet(ok=True),
            ])
        self.server.start()
        self._timing_status(self.timing.snapshot().packet(ok=True))

    def _timing_status(self, packet: dict) -> bool:
        self.sink.write(packet)
        if not packet.get("ok"):
            return False
        self.args.time_scale = float(packet.get("time_scale", self.args.time_scale))
        self.args.dt_out = float(packet.get("dt_out", self.args.dt_out))
        return True

    def flush_statuses(self) -> bool:
        changed = False
        for packet in self.server.pop_statuses():
            changed |= self._timing_status(packet)
        return changed

    def _seek(self, command: dict, now: float, seek_to: Callable[[RuntimeSeek], dict]) -> dict:
        try:
            seek = resolve_runtime_seek_command(command, current_time=now, t_end=self.end)
        except (TypeError, ValueError, OverflowError) as exc:
            result = runtime_seek_packet(ok=False, previous_time=now, paused=self.timing.snapshot().paused,
                                         error=str(exc))
            self.sink.write(result)
            return result
        if seek is None:
            return runtime_seek_packet(ok=False, error="unsupported runtime command")

        snapshot = seek_to(seek)
        reached = float(snapshot["time"])
        self.service.invalidate()
        clock = self.timing.set_paused(True) if seek.pause_after else self.timing.snapshot()
        result = runtime_seek_packet(ok=True, previous_time=now, target_time=reached,
                                     delta_seconds=reached - now, paused=clock.paused)
        self.sink.write({**snapshot, "trajectory_break": now != reached})
        self.sink.write(result)
        self.status.baseline_after_cut()
        self.pacer.reset(reached, clock)
        return result

    def drain(self, now: float, *, seek_to: Callable[[RuntimeSeek], dict],
              add_body: Callable[[dict], bool], set_visual: Callable[[dict], dict | None],
              on_maneuver: Callable[[], None] | None = None) -> StreamChanges:
        changes = StreamChanges(timing=self.flush_statuses())
        for completed in self.service.poll():
            self.sink.write(completed)
            if completed.get("type") == "maneuver_event":
                changes.maneuver = True

        # The direct listener handles timing itself and only queues seeks.
        # Both sources must observe the same simulation time after each seek.
        peer_commands = self.sink.pop_commands()
        requests = self.server.pop_commands()
        for command in peer_commands:
            if command.get("type") != "command":
                continue
            name = command.get("command")
            if name == "runtime_seek":
                response = self._seek(command, now, seek_to)
                if response["ok"]:
                    now = response["target_time"]
                    changes.seek = True
            elif name == "runtime_timing":
                changes.timing |= self._timing_status(apply_runtime_timing_command(self.timing, command))
            elif name == "future_settings":
                changes.prediction |= apply_future_settings(self.args, command)
            elif name == "add_body":
                if add_body(command):
                    changes.topology = True
                    self.service.invalidate()
            elif name == "set_visual":
                self.sink.write(set_visual(command))
            else:
                response = self.service.handle(command, now)
                if response is None:
                    continue
                self.status.write_result(command, response, from_peer=True)
                if response.get("ok") and name in {"maneuver.commit", "maneuver.update", "maneuver.abort"}:
                    changes.maneuver = True
                    if on_maneuver is not None:
                        on_maneuver()

        for request in requests:
            response = self._seek(request.command, now, seek_to)
            request.respond(response)
            if response["ok"]:
                now = response["target_time"]
                changes.seek = True
        return changes
