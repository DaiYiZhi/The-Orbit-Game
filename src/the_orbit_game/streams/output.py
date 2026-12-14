"""JSONL telemetry destinations. TCP delivery also supports binary frames."""
from __future__ import annotations

import argparse
from contextlib import AbstractContextManager
import json
from pathlib import Path
import socket
from typing import Any

from the_orbit_game.runtime.delivery import TCPSink


SCHEMA = "rebound.jolt.kinematic.v1"


class Sink(AbstractContextManager):
    def write(self, packet: dict[str, Any]) -> None:
        raise NotImplementedError

    def write_future(self, packet: dict[str, Any] | bytes, args: argparse.Namespace) -> None:
        self.write(packet)

    def pop_commands(self) -> list[dict[str, Any]]:
        return []

    def close(self) -> None:
        pass

    def __exit__(self, exc_type, exc, tb) -> None:
        self.close()


class StdoutSink(Sink):
    def write(self, packet: dict[str, Any]) -> None:
        print(json.dumps(packet, separators=(",", ":")), flush=True)


class FileSink(Sink):
    def __init__(self, path: Path) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        self._file = path.open("w", encoding="utf-8", newline="\n")

    def write(self, packet: dict[str, Any]) -> None:
        self._file.write(json.dumps(packet, separators=(",", ":")) + "\n")
        self._file.flush()

    def close(self) -> None:
        self._file.close()


class UDPSink(Sink):
    def __init__(self, host: str, port: int) -> None:
        self._socket = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self._address = (host, port)

    def write(self, packet: dict[str, Any]) -> None:
        payload = json.dumps(packet, separators=(",", ":")).encode("utf-8")
        if len(payload) > 65000:
            raise RuntimeError("UDP packet is too large; use tcp or file")
        self._socket.sendto(payload, self._address)

    def close(self) -> None:
        self._socket.close()


def make_sink(args: argparse.Namespace) -> Sink | TCPSink:
    if args.mode == "stdout":
        return StdoutSink()
    if args.mode == "file":
        return FileSink(Path(args.output))
    if args.mode == "tcp":
        return TCPSink(args.host, args.port, display=args.tcp_delivery == "display")
    if args.mode == "udp":
        return UDPSink(args.host, args.port)
    raise ValueError(f"Unknown sink mode: {args.mode}")
