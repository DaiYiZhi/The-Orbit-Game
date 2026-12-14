"""WSLg GPU selection is local to the graphical game process."""
from pathlib import Path
import os

import pytest

from the_orbit_game import game


@pytest.fixture
def wslg(monkeypatch):
    for key in ("GALLIUM_DRIVER", "MESA_D3D12_DEFAULT_ADAPTER_NAME", "MESA_LOADER_DRIVER_OVERRIDE",
                "LIBGL_ALWAYS_SOFTWARE", "LIBGL_DRIVERS_PATH", "DRI_PRIME", "WAYLAND_DISPLAY"):
        monkeypatch.delenv(key, raising=False)
    monkeypatch.setenv("DISPLAY", ":0")
    monkeypatch.setenv("WSL_DISTRO_NAME", "test")
    files = {"/usr/lib/wsl/lib/libd3d12.so", "/usr/lib/wsl/lib/libdxcore.so",
             "/usr/lib/wsl/lib/libcuda.so.1", "/usr/lib/test-linux-gnu/dri/d3d12_dri.so"}
    monkeypatch.setattr(game.sysconfig, "get_config_var", lambda key: "test-linux-gnu")
    monkeypatch.setattr(Path, "is_file", lambda path: str(path) in files)
    monkeypatch.setattr(os, "access", lambda path, mode: path == "/dev/dxg")
    return files


def test_wslg_gpu_selection_is_child_only(wslg, monkeypatch):
    env = game.godot_environment()
    assert env["GALLIUM_DRIVER"] == "d3d12"
    assert env["MESA_D3D12_DEFAULT_ADAPTER_NAME"] == "NVIDIA"
    assert "GALLIUM_DRIVER" not in os.environ and "MESA_D3D12_DEFAULT_ADAPTER_NAME" not in os.environ
    monkeypatch.setenv("MESA_D3D12_DEFAULT_ADAPTER_NAME", "Intel")
    assert game.godot_environment()["MESA_D3D12_DEFAULT_ADAPTER_NAME"] == "Intel"


def test_non_nvidia_wslg_uses_mesa_adapter(wslg):
    wslg.remove("/usr/lib/wsl/lib/libcuda.so.1")
    env = game.godot_environment()
    assert env["GALLIUM_DRIVER"] == "d3d12"
    assert "MESA_D3D12_DEFAULT_ADAPTER_NAME" not in env


@pytest.mark.parametrize("missing", ("DISPLAY", "WSL_DISTRO_NAME", "/dev/dxg", "/usr/lib/wsl/lib/libdxcore.so",
                                      "/usr/lib/test-linux-gnu/dri/d3d12_dri.so"))
def test_incomplete_gpu_support_keeps_system_defaults(wslg, monkeypatch, missing):
    if missing == "/dev/dxg":
        monkeypatch.setattr(os, "access", lambda path, mode: False)
    elif missing.startswith("/"):
        wslg.remove(missing)
    else:
        monkeypatch.delenv(missing)
    assert game.godot_environment() == os.environ


@pytest.mark.parametrize("key,value", [("GALLIUM_DRIVER", "llvmpipe"), ("LIBGL_ALWAYS_SOFTWARE", "1"),
                                       ("MESA_LOADER_DRIVER_OVERRIDE", "zink"), ("DRI_PRIME", "1")])
def test_explicit_driver_selection_wins(wslg, monkeypatch, key, value):
    monkeypatch.setenv(key, value)
    assert game.godot_environment() == os.environ
