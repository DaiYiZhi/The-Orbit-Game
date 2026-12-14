"""Regression tests for typed operator config and command construction."""

from __future__ import annotations

import dataclasses
import json
import sys
from pathlib import Path

import pytest

from the_orbit_game.operator.commands import (
    DEMO_GATEWAY_STREAM_PORT,
    DEMO_GATEWAY_PORT,
    DEMO_INPUT_PATH,
    DEMO_JOLT_STREAM_PORT,
    DEMO_JSONL_CONTROL_PORT,
    CommandFactory,
)
from the_orbit_game.operator.models import default_config, parse_config, portable_config
from the_orbit_game.operator.persistence import ConfigStore
from the_orbit_game.operator.__main__ import DEFAULT_OPERATOR_PORT, build_parser
from tests._support import REPO_ROOT


ROOT = REPO_ROOT


def option(argv: tuple[str, ...], name: str) -> str:
    return argv[argv.index(name) + 1]


def test_launcher_cli_contract_supports_launcher_and_verified_stop() -> None:
    start = build_parser().parse_args([])
    assert start.stop is False
    assert start.port is None
    stop = build_parser().parse_args(["--stop", "--port", str(DEFAULT_OPERATOR_PORT)])
    assert stop.stop is True
    assert stop.port == DEFAULT_OPERATOR_PORT
    with pytest.raises(SystemExit):
        build_parser().parse_args(["--port", "0"])


def test_default_config_round_trips_as_frontend_strings() -> None:
    config = default_config(ROOT)
    payload = config.to_dict()
    assert payload["runtimeProfile"] == "wsl"
    assert isinstance(payload["gateway"]["port"], str)
    assert isinstance(payload["streamer"]["future"]["workers"], str)
    assert payload["jolt"]["threads"] == ""
    assert payload["streamer"]["railsPath"] == "data/rails/solar_system_de440.trk"
    assert payload["jolt"]["railsPath"] == "data/rails/solar_system_de440.trk"
    assert payload["ephemeris"]["bspPaths"]
    assert all(
        path.startswith("third_party/ephemeris/kernels/")
        for path in payload["ephemeris"]["bspPaths"]
    )
    assert payload["ephemeris"]["tlsPath"] == (
        "third_party/ephemeris/kernels/naif0012.tls"
    )
    assert payload["ephemeris"]["railsOutputPath"] == "temp/ephemeris/rails/solar_system_de440.trk"
    assert Path(payload["jolt"]["binary"]).stem == "JoltConsumer"
    assert "exePath" not in payload["jolt"]
    parsed, issues = parse_config(payload, ROOT)
    assert not issues
    assert parsed == config


def test_factory_maps_raw_ephemeris_cache_and_durable_data_roots(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    ephemeris_root = tmp_path / "source with spaces" / "third_party" / "ephemeris"
    temp_root = tmp_path / "runtime temp"
    data_root = tmp_path / "durable data"
    monkeypatch.setenv("THE_ORBIT_GAME_EPHEMERIS_ROOT", str(ephemeris_root))
    monkeypatch.setenv("THE_ORBIT_GAME_TEMP_ROOT", str(temp_root))
    monkeypatch.setenv("THE_ORBIT_GAME_DATA_ROOT", str(data_root))

    factory = CommandFactory(ROOT, python=Path(sys.executable))
    config = default_config(ROOT)
    ephemeris = factory.ephemeris(config).argv
    rails_streamer = factory.streamer(
        dataclasses.replace(config, streamer=dataclasses.replace(config.streamer, source="rails"))
    ).argv
    assert int(option(rails_streamer, "--future-workers")) == config.streamer.future.workers
    rails_jolt = factory.jolt(config).argv

    assert factory.path("third_party/ephemeris/kernels/de440.bsp") == str(
        (ephemeris_root / "kernels" / "de440.bsp").resolve()
    )
    assert factory.path("temp/ephemeris/rails/solar_system_de440.trk") == str(
        (temp_root / "ephemeris" / "rails" / "solar_system_de440.trk").resolve()
    )
    assert factory.path("data/rails/solar_system_de440.trk") == str(
        (data_root / "rails" / "solar_system_de440.trk").resolve()
    )
    assert factory.path("data/results/reviewed.json") == str(
        (data_root / "results" / "reviewed.json").resolve()
    )
    assert option(ephemeris, "--tls") == str(
        (ephemeris_root / "kernels" / "naif0012.tls").resolve()
    )
    assert option(ephemeris, "--snapshot-json") == str(
        (temp_root / "ephemeris" / "outputs" / "solar_system_de440.json").resolve()
    )
    assert option(ephemeris, "--rebound-output") == str(
        (temp_root / "ephemeris" / "outputs" / "solar_system_de440.bin").resolve()
    )
    assert option(ephemeris, "--rails-output") == str(
        (temp_root / "ephemeris" / "rails" / "solar_system_de440.trk").resolve()
    )
    expected_rail = str((data_root / "rails" / "solar_system_de440.trk").resolve())
    assert option(rails_streamer, "--input") == expected_rail
    assert option(rails_jolt, "--rails") == expected_rail


def test_command_factory_preserves_launcher_semantics_and_precision() -> None:
    factory = CommandFactory(ROOT, python=Path(sys.executable))
    base = default_config(ROOT)
    high_precision = 0.12345678901234568
    config = dataclasses.replace(
        base,
        streamer=dataclasses.replace(base.streamer, dt=high_precision),
        jolt=dataclasses.replace(base.jolt, physics_dt=high_precision),
    )
    gateway = factory.gateway(config).argv
    streamer = factory.streamer(config).argv
    jolt = factory.jolt(config).argv
    assert gateway[:3] == (str(Path(sys.executable).resolve()), "-m", "the_orbit_game.gateway")
    assert option(gateway, "--listen") == "127.0.0.1:7777"
    assert option(gateway, "--gravity-constant") == "1.0"
    assert option(streamer, "--snapshot") == "-1"
    assert option(streamer, "--position-scale") == "1.0"
    assert "--future-backend" not in streamer
    assert option(streamer, "--dt") == repr(high_precision)
    assert "--include-static-source" in streamer and "--realtime" in streamer
    assert option(jolt, "--physics-dt") == repr(high_precision)


def test_rails_and_ephemeris_mode_specific_arguments() -> None:
    factory = CommandFactory(ROOT)
    base = default_config(ROOT)
    rails_config = dataclasses.replace(
        base,
        streamer=dataclasses.replace(base.streamer, source="rails", mode="file", realtime=False),
        ephemeris=dataclasses.replace(
            base.ephemeris, write_rebound=False, write_rails=False, move_to_com=True
        ),
    )
    streamer = factory.streamer(rails_config).argv
    ephemeris = factory.ephemeris(rails_config).argv
    assert streamer[1:3] == ("-m", "the_orbit_game.streams.rails")
    assert "--future-backend" not in streamer
    assert "--include-static-source" not in streamer
    assert "--realtime" not in streamer
    assert "--output" in streamer and "--host" not in streamer
    assert option(ephemeris, "--rebound-output") == ""
    assert "--rails-output" not in ephemeris
    assert "--move-to-com" in ephemeris


def test_workflow_preview_is_explicit_and_connectable() -> None:
    factory = CommandFactory(ROOT)
    base = default_config(ROOT)
    config = dataclasses.replace(
        base,
        gateway=dataclasses.replace(base.gateway, source="replay", listen_host="0.0.0.0"),
        streamer=dataclasses.replace(base.streamer, mode="file", control_port=0, time_scale=12.0),
        jolt=dataclasses.replace(base.jolt, control_port=0),
        runtime=dataclasses.replace(base.runtime, time_scale=42.0),
    )
    preview = factory.preview(config)
    gateway = preview.commands["workflow.gateway"].argv
    streamer = preview.commands["workflow.streamer"].argv
    assert option(gateway, "--listen") == "127.0.0.1:7777"
    assert "--stream-only" not in gateway
    assert "--control-target" not in gateway
    assert option(streamer, "--mode") == "tcp"
    assert option(streamer, "--host") == "127.0.0.1"
    assert option(streamer, "--time-scale") == "42.0"
    # The Gateway is a display consumer: bounded coalescing and reconnect.
    assert option(streamer, "--tcp-delivery") == "display"
    kinds = [item["kind"] for item in preview.to_dict()["commands"]]
    assert [kind for kind in kinds if kind.startswith("workflow.")] == [
        "workflow.gateway",
        "workflow.streamer",
        "workflow.demo.jolt",
        "workflow.demo.gateway",
        "workflow.demo.streamer",
    ]


def test_complete_demo_uses_one_live_producer_at_fixed_endpoints() -> None:
    factory = CommandFactory(ROOT, python=Path(sys.executable))
    base = default_config(ROOT)
    config = dataclasses.replace(
        base,
        gateway=dataclasses.replace(base.gateway, source="replay", port=9999),
        streamer=dataclasses.replace(
            base.streamer,
            source="rails",
            input_path="temp/ephemeris/outputs/not-generated.bin",
            mode="file",
            control_port=9001,
        ),
        jolt=dataclasses.replace(base.jolt, mode="rails", stream_port=9002),
    )

    demo, specs = factory.workflow(config, demo=True)
    gateway = specs["gateway"].argv
    jsonl = specs["streamer"].argv
    jolt = specs["jolt"].argv
    _, realtime = factory.workflow(
        dataclasses.replace(config, streamer=dataclasses.replace(config.streamer, source="rebound")),
        demo=False,
    )
    user_rebound = realtime["streamer"].argv
    assert "--future-workers" not in user_rebound
    assert "--stream-only" not in gateway
    assert specs["gateway"] == factory.preview(config).commands["workflow.demo.gateway"]

    assert demo.streamer.source == "rebound"
    assert demo.streamer.input_path == DEMO_INPUT_PATH
    assert demo.gateway.port == DEMO_GATEWAY_PORT
    assert option(gateway, "--listen") == f"127.0.0.1:{DEMO_GATEWAY_STREAM_PORT}"
    assert option(gateway, "--port") == str(DEMO_GATEWAY_PORT)
    assert [
        gateway[index + 1]
        for index, value in enumerate(gateway)
        if value == "--control-target"
    ] == [
        f"127.0.0.1:{DEMO_JSONL_CONTROL_PORT}",
    ]
    assert jsonl[1:3] == ("-m", "the_orbit_game.streams.rebound")
    assert option(jsonl, "--input") == factory.path(DEMO_INPUT_PATH)
    assert option(jsonl, "--port") == str(DEMO_GATEWAY_STREAM_PORT)
    assert option(jsonl, "--control-port") == str(DEMO_JSONL_CONTROL_PORT)
    assert option(jsonl, "--tcp-delivery") == "display"
    assert option(jsonl, "--jolt-port") == str(DEMO_JOLT_STREAM_PORT)
    assert float(option(jsonl, "--jolt-dt")) == config.jolt.physics_dt
    assert Path(jolt[0]).stem == "JoltConsumer"
    assert option(jolt, "--port") == str(DEMO_JOLT_STREAM_PORT)
    assert "--jolt-port" not in user_rebound
    assert option(user_rebound, "--input") == factory.path(
        "temp/ephemeris/outputs/not-generated.bin"
    )


def test_tcp_streamer_outside_the_gateway_listener_stays_reliable() -> None:
    factory = CommandFactory(ROOT, python=Path(sys.executable))
    base = default_config(ROOT)
    config = dataclasses.replace(
        base,
        gateway=dataclasses.replace(base.gateway, source="listen", listen_port=7777),
        streamer=dataclasses.replace(base.streamer, mode="tcp", host="127.0.0.1", port=7790),
    )
    assert "--tcp-delivery" not in factory.streamer(config).argv


def test_validation_rejects_non_finite_and_boolean_numbers() -> None:
    payload = default_config(ROOT).to_dict()
    payload["gateway"]["port"] = True
    payload["streamer"]["dtOut"] = "nan"
    payload["jolt"]["physicsDt"] = "inf"
    payload["jolt"]["positionScale"] = 0
    payload["jolt"]["radiusScale"] = -1
    _, issues = parse_config(payload, ROOT)
    paths = {issue.path for issue in issues}
    assert {"gateway.port", "streamer.dtOut", "jolt.physicsDt", "jolt.positionScale", "jolt.radiusScale"} <= paths


def test_validation_keeps_runtime_network_endpoints_on_loopback() -> None:
    payload = default_config(ROOT).to_dict()
    payload["gateway"]["listenHost"] = "0.0.0.0"
    payload["gateway"]["controlTargets"] = ["192.0.2.10:7778"]
    payload["streamer"]["host"] = "192.0.2.11"
    payload["streamer"]["controlHost"] = "0.0.0.0"
    _, issues = parse_config(payload, ROOT)
    paths = {issue.path for issue in issues if issue.code == "loopback"}
    assert {
        "gateway.listenHost",
        "gateway.controlTargets[0]",
        "streamer.host",
        "streamer.controlHost",
    } <= paths


def test_wsl_profile_rejects_absolute_and_relative_windows_paths() -> None:
    payload = default_config(ROOT).to_dict()
    payload["streamer"]["inputPath"] = r"temp\\inputs\\many_body.bin"
    payload["jolt"]["binary"] = r"C:\\Users\\example\\legacy-checkout\\JoltConsumer.exe"
    _, issues = parse_config(payload, ROOT)
    path_style = {issue.path for issue in issues if issue.code == "path_style"}
    assert {"streamer.inputPath", "jolt.binary"} <= path_style


def test_persistence_is_atomic_portable_and_quarantines_bad_files(tmp_path: Path) -> None:
    root = tmp_path / "checkout"
    root.mkdir()
    store = ConfigStore(root)
    config = default_config(root)
    replay = root / "examples" / "replays" / "custom.jsonl"
    external = portable_config(
        dataclasses.replace(
            config,
            gateway=dataclasses.replace(config.gateway, replay_path=str(replay)),
        ),
        root,
    )
    assert external.gateway.replay_path == "examples/replays/custom.jsonl"
    saved = store.save(external, 3)
    assert saved.revision == 3
    document = json.loads(store.path.read_text(encoding="utf-8"))
    assert document["schemaVersion"] == 4
    assert document["revision"] == 3
    loaded = store.load()
    assert loaded.config == external
    store.path.write_text("{ definitely not json", encoding="utf-8")
    recovered = store.load()
    assert recovered.revision == 0 and recovered.diagnostic
    assert list(store.path.parent.glob("config-v4.wsl.corrupt-*.json"))


def test_v3_known_generated_bundle_moves_to_temp_without_changing_rail_inputs(
    tmp_path: Path,
) -> None:
    root = tmp_path / "checkout"
    root.mkdir()
    store = ConfigStore(root)
    defaults = default_config(root)
    legacy = dataclasses.replace(
        defaults,
        streamer=dataclasses.replace(
            defaults.streamer,
            input_path="data/outputs/solar_system_de440.bin",
            rails_path="data/rails/solar_system_de440.trk",
            output_path="data/outputs/rebound_jolt.jsonl",
        ),
        jolt=dataclasses.replace(
            defaults.jolt,
            rails_path="data/rails/solar_system_de440.trk",
        ),
        ephemeris=dataclasses.replace(
            defaults.ephemeris,
            snapshot_json_path="data/outputs/solar_system_de440.json",
            rebound_output_path="data/outputs/solar_system_de440.bin",
            rails_output_path="data/rails/solar_system_de440.trk",
        ),
    )
    store.save(legacy, 9)

    loaded = store.load()

    assert loaded.revision == 9
    assert loaded.diagnostic and "generated outputs" in loaded.diagnostic
    assert loaded.config.streamer.rails_path == "data/rails/solar_system_de440.trk"
    assert loaded.config.jolt.rails_path == "data/rails/solar_system_de440.trk"
    assert loaded.config.streamer.input_path == defaults.ephemeris.rebound_output_path
    assert loaded.config.streamer.output_path == defaults.streamer.output_path
    assert loaded.config.ephemeris.snapshot_json_path == defaults.ephemeris.snapshot_json_path
    assert loaded.config.ephemeris.rebound_output_path == defaults.ephemeris.rebound_output_path
    assert loaded.config.ephemeris.rails_output_path == defaults.ephemeris.rails_output_path
    rewritten = json.loads(store.path.read_text(encoding="utf-8"))
    assert rewritten["revision"] == 9
    assert rewritten["config"]["ephemeris"]["railsOutputPath"] == defaults.ephemeris.rails_output_path


def test_v3_layout_migration_finishes_a_partially_migrated_rebound_input(
    tmp_path: Path,
) -> None:
    root = tmp_path / "checkout"
    root.mkdir()
    store = ConfigStore(root)
    defaults = default_config(root)
    partial = dataclasses.replace(
        defaults,
        streamer=dataclasses.replace(
            defaults.streamer,
            source="rails",
            input_path="data/outputs/solar_system_de440.bin",
        ),
    )
    store.save(partial, 9)

    loaded = store.load()

    assert loaded.revision == 9
    assert loaded.diagnostic and "REBOUND input" in loaded.diagnostic
    assert loaded.config.streamer.source == "rails"
    assert loaded.config.streamer.input_path == defaults.ephemeris.rebound_output_path
    assert loaded.config.streamer.rails_path == defaults.streamer.rails_path
    rewritten = json.loads(store.path.read_text(encoding="utf-8"))
    assert rewritten["config"]["streamer"]["inputPath"] == (
        defaults.ephemeris.rebound_output_path
    )


def test_v3_layout_migration_preserves_custom_durable_output_bundle(tmp_path: Path) -> None:
    root = tmp_path / "checkout"
    root.mkdir()
    store = ConfigStore(root)
    defaults = default_config(root)
    custom = dataclasses.replace(
        defaults,
        ephemeris=dataclasses.replace(
            defaults.ephemeris,
            snapshot_json_path="data/results/reviewed-snapshot.json",
            rebound_output_path="data/results/reviewed-rebound.bin",
            rails_output_path="data/rails/reviewed-system.trk",
        ),
    )
    store.save(custom, 4)

    loaded = store.load()

    assert loaded.revision == 4
    assert loaded.diagnostic is None
    assert loaded.config == portable_config(custom, root)


def test_v3_kernel_migration_repairs_known_spice_paths_and_preserves_custom_inputs(
    tmp_path: Path,
) -> None:
    root = tmp_path / "checkout"
    root.mkdir()
    store = ConfigStore(root)
    defaults = default_config(root)
    legacy = dataclasses.replace(
        defaults,
        ephemeris=dataclasses.replace(
            defaults.ephemeris,
            bsp_paths=(
                "data/spice/mar099s.bsp",
                "data/ephemeris/jup365.bsp",
                "data/spice/custom-local.bsp",
                "/srv/the_orbit_game/custom-external.bsp",
            ),
            tls_path="data/spice/naif0012.tls",
        ),
    )
    store.save(legacy, 11)

    loaded = store.load()

    assert loaded.revision == 11
    assert loaded.diagnostic is not None
    assert loaded.config.ephemeris.bsp_paths == (
        "third_party/ephemeris/kernels/mar099s.bsp",
        "third_party/ephemeris/kernels/jup365.bsp",
        "data/spice/custom-local.bsp",
        "/srv/the_orbit_game/custom-external.bsp",
    )
    assert loaded.config.ephemeris.tls_path == (
        "third_party/ephemeris/kernels/naif0012.tls"
    )
    rewritten = json.loads(store.path.read_text(encoding="utf-8"))
    assert rewritten["revision"] == 11
    assert rewritten["config"]["ephemeris"]["bspPaths"] == list(
        loaded.config.ephemeris.bsp_paths
    )
    assert rewritten["config"]["ephemeris"]["tlsPath"] == (
        "third_party/ephemeris/kernels/naif0012.tls"
    )

    reloaded = store.load()
    assert reloaded.revision == 11
    assert reloaded.config == loaded.config
    assert reloaded.diagnostic is None


def test_v3_kernel_migration_repairs_the_historical_data_ephemeris_bundle(
    tmp_path: Path,
) -> None:
    root = tmp_path / "checkout"
    root.mkdir()
    store = ConfigStore(root)
    defaults = default_config(root)
    filenames = tuple(Path(path).name for path in defaults.ephemeris.bsp_paths)
    legacy = dataclasses.replace(
        defaults,
        ephemeris=dataclasses.replace(
            defaults.ephemeris,
            bsp_paths=tuple(f"data/ephemeris/{name}" for name in filenames),
            tls_path="data/ephemeris/naif0012.tls",
            body_config_path="data/ephemeris/body_constants.json",
        ),
    )
    store.save(legacy, 6)

    loaded = store.load()

    assert loaded.revision == 6
    assert loaded.diagnostic is not None
    assert loaded.config.ephemeris.bsp_paths == tuple(
        f"third_party/ephemeris/kernels/{name}" for name in filenames
    )
    assert loaded.config.ephemeris.tls_path == (
        "third_party/ephemeris/kernels/naif0012.tls"
    )
    assert loaded.config.ephemeris.body_config_path == (
        "resources/ephemeris/body_constants.json"
    )


def test_v1_migration_preserves_legacy_file_but_drops_windows_paths(tmp_path: Path) -> None:
    root = tmp_path / "checkout"
    legacy_path = root / "temp/operator/config-v1.json"
    legacy_path.parent.mkdir(parents=True)
    defaults = default_config(root).to_dict()
    legacy = {
        **defaults,
        "jolt": {
            **defaults["jolt"],
            "exePath": r"C:\\Users\\legacy\\old-checkout\\JoltConsumer.exe",
            "railsPath": r"C:\\Users\\legacy\\old-checkout\\temp\\rails\\old.trk",
        },
        "gmat": {
            "rootPath": r"C:\\Users\\legacy\\old-checkout\\third_party\\gmat\\R2026a",
            "version": "R2026a",
        },
        "streamer": {
            **defaults["streamer"],
            "inputPath": r"C:\\Users\\legacy\\old-checkout\\temp\\inputs\\old.bin",
        },
    }
    legacy_path.write_text(
        json.dumps({"schemaVersion": 1, "revision": 7, "config": legacy}),
        encoding="utf-8",
    )

    store = ConfigStore(root)
    loaded = store.load()

    assert legacy_path.is_file()
    assert loaded.revision == 7
    assert loaded.diagnostic and "migrated read-only schema v1 config" in loaded.diagnostic
    assert Path(loaded.config.jolt.binary).stem == "JoltConsumer"
    assert "old-checkout" not in json.dumps(loaded.config.to_dict())
    assert store.path.is_file()


def test_v3_migration_keeps_user_paths_and_explicit_units_without_touching_source(tmp_path: Path) -> None:
    root = tmp_path / "checkout"
    legacy_path = root / "temp/operator/config-v3.wsl.json"
    legacy_path.parent.mkdir(parents=True)
    legacy = default_config(root).to_dict()
    legacy["streamer"]["inputPath"] = "/user/scenarios/orbit.bin"
    legacy["streamer"].pop("inputUnits")
    legacy["streamer"]["future"].update(backend="gmat", gmatUnits="km", gmatTimeout=20)
    legacy["gmat"] = {"rootPath": "C:/legacy/gmat", "version": "R2026a"}
    legacy["ephemeris"]["tlsPath"] = "data/ephemeris/naif0012.tls"
    original = json.dumps({"schemaVersion": 3, "revision": 12, "config": legacy}).encode()
    legacy_path.write_bytes(original)
    legacy_path.chmod(0o444)
    try:
        store = ConfigStore(root)
        loaded = store.load()
        assert loaded.revision == 12
        assert loaded.config.streamer.input_path == "/user/scenarios/orbit.bin"
        assert loaded.config.streamer.input_units == "km"
        assert "backend" not in loaded.config.to_dict()["streamer"]["future"]
        assert loaded.config.ephemeris.tls_path == "third_party/ephemeris/kernels/naif0012.tls"
        assert legacy_path.read_bytes() == original
        saved = json.loads(store.path.read_text())
        assert saved["schemaVersion"] == 4
        assert "gmat" not in json.dumps(saved).lower()
        assert store.load().config == loaded.config
    finally:
        legacy_path.chmod(0o644)


if __name__ == "__main__":
    raise SystemExit(pytest.main([__file__, "-q"]))


def test_old_dashboard_config_is_read_only_until_next_explicit_save(tmp_path: Path) -> None:
    store = ConfigStore(ROOT, tmp_path / "config-v4.wsl.json")
    old = default_config(ROOT).to_dict()
    old["dashboard"] = old.pop("gateway")
    old["dashboard"].pop("port")
    old["dashboard"].update(webPort="9212", controlTargets="127.0.0.1:7778;127.0.0.1:7779",
                            replayPath="examples/replays/dashboard_sample.jsonl")
    old["ephemeris"]["bodies"] = "Sun\nEarth"
    original = json.dumps({"schemaVersion": 4, "revision": 5, "config": old}).encode()
    store.path.write_bytes(original)
    loaded = store.load()
    assert loaded.revision == 5 and loaded.config.gateway.port == 9212
    assert loaded.config.gateway.control_targets == ("127.0.0.1:7778", "127.0.0.1:7779")
    assert loaded.config.gateway.replay_path == "examples/replays/gateway_sample.jsonl"
    assert loaded.config.ephemeris.bodies == ("Sun", "Earth")
    assert store.path.read_bytes() == original
    _, issues = parse_config(old, ROOT)
    assert {"dashboard", "ephemeris.bodies"} <= {issue.path for issue in issues}
    store.save(loaded.config, 6)
    saved = json.loads(store.path.read_bytes())["config"]
    assert "dashboard" not in saved and "webPort" not in saved["gateway"]
    assert saved["gateway"]["port"] == "9212"
    assert store.load().config == loaded.config
