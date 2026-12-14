"""CLI options and numeric command values for local stream producers."""
from __future__ import annotations

import argparse
import math
from pathlib import Path


def command_number(command: dict, key: str, fallback: float = 0.0) -> float:
    try:
        value = float(command.get(key, fallback))
    except (TypeError, ValueError, OverflowError):
        return fallback
    return value if math.isfinite(value) else fallback


def add_runtime_options(parser: argparse.ArgumentParser) -> None:
    loopback = ("127.0.0.1", "localhost", "::1")
    parser.add_argument("--host", choices=loopback, default="127.0.0.1", help="Local stream receiver.")
    parser.add_argument("--port", type=int, default=7777)
    parser.add_argument("--control-host", choices=loopback, default="127.0.0.1")
    parser.add_argument("--control-port", type=int, default=0, help="Runtime control TCP port; 0 disables.")
    parser.add_argument("--position-scale", type=float, default=1.0, help="Output position/velocity scale.")
    parser.add_argument("--realtime", action="store_true", help="Pace output by wall clock.")
    parser.add_argument("--time-scale", type=float, default=1.0, help="Simulation seconds per wall-clock second.")


def add_rebound_options(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--input", help="REBOUND SimulationArchive or the_orbit_game.physical-scene.v1 input file.")
    parser.add_argument("--snapshot", type=int, default=-1, help="Archive snapshot index.")
    parser.add_argument("--integrator", help="Override the REBOUND integrator.")
    parser.add_argument("--dt", type=float, help="Internal step for fixed-step integrators such as whfast.")
    parser.add_argument("--t-end", type=float, default=20.0, help="Simulation end time.")
    parser.add_argument("--dt-out", type=float, default=1.0 / 60.0, help="Simulation time per output frame.")


def add_output_options(parser: argparse.ArgumentParser, output: Path, *, default_radius: float) -> None:
    add_runtime_options(parser)
    parser.add_argument("--radius-scale", type=float, default=1.0)
    parser.add_argument("--default-radius", type=float, default=default_radius, help="Fallback body radius.")
    parser.add_argument("--output", default=str(output), help="File output path.")


def add_telemetry_options(parser: argparse.ArgumentParser, *, future_every: float) -> None:
    parser.add_argument("--mode", choices=("stdout", "file", "tcp", "udp"), default="stdout")
    parser.add_argument("--tcp-delivery", choices=("reliable", "display"), default="reliable",
                        help="Display permits telemetry coalescing and reconnect. Reliable preserves every sample.")
    parser.add_argument("--object-layer", default="MOVING", help="Jolt object layer.")
    parser.add_argument("--epoch-utcgregorian", default="", help="Stream epoch override in UTCGregorian or UTC.")
    parser.add_argument("--input-units", choices=("auto", "cm", "m", "km"), default="auto",
                        help="Physical source units. Conflicts with metadata are rejected.")
    parser.add_argument("--future-horizon", type=float, default=0.0, help="Prediction horizon in seconds; 0 disables.")
    parser.add_argument("--future-samples", type=int, default=128, help="Samples per requested trail.")
    parser.add_argument("--future-every", type=float, default=future_every, help="Prediction cadence in seconds.")
    parser.add_argument("--future-max-points", type=int, default=6000, help="Point budget per packet; 0 disables the cap.")
    parser.add_argument("--future-priority-indices", default="", help="Comma-separated priority source indices.")
    parser.add_argument("--future-wire-format", choices=("auto", "json", "binary"), default="json",
                        help="Wire format for future_trails on TCP.")
