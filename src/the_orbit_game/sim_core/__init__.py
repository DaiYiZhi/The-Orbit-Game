"""Thin Python bindings and display bridge for the C++ sim_core engine."""

from .bindings import (
    AdaptivePredictionResult,
    GravitySourceDesc,
    MassiveBody,
    MassiveState,
    PredictionResult,
    ProximityHit,
    RailGravitySource,
    SalvoArcQuery,
    SalvoEncounter,
    SimConfig,
    SimEvent,
    SimCoreWorld,
    SpawnDesc,
    StepStats,
    load_sim_core,
)
from .display_bridge import DisplayBridge
from .maneuver_compiler import CompiledPlan, PlanPreview, compile_plan

__all__ = [
    "AdaptivePredictionResult",
    "CompiledPlan",
    "PlanPreview",
    "compile_plan",
    "GravitySourceDesc",
    "MassiveBody",
    "MassiveState",
    "PredictionResult",
    "ProximityHit",
    "RailGravitySource",
    "SalvoArcQuery",
    "SalvoEncounter",
    "SimConfig",
    "SimEvent",
    "SimCoreWorld",
    "SpawnDesc",
    "StepStats",
    "DisplayBridge",
    "load_sim_core",
]
