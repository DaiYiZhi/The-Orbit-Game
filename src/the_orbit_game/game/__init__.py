"""Godot Flight launcher and local simulation sessions."""

import os
from pathlib import Path
import shutil
import sysconfig


def godot_binary():
    override = os.environ.get("THE_ORBIT_GAME_GODOT")
    candidates = [override] if override else [shutil.which("godot"), Path.home() / ".local/bin/godot"]
    return next((str(p) for p in candidates if p and Path(p).is_file() and os.access(p, os.X_OK)), None)


def _wslg_drivers():
    """Check the system Mesa used by the Godot executable, outside Conda."""
    if not os.access("/dev/dxg", os.R_OK | os.W_OK):
        return {}
    wsl = Path("/usr/lib/wsl/lib")
    if not all((wsl / name).is_file() for name in ("libd3d12.so", "libdxcore.so")):
        return {}
    multiarch = sysconfig.get_config_var("MULTIARCH")
    roots = [Path("/usr/lib"), Path("/usr/lib64")]
    if multiarch:
        roots.append(Path("/usr/lib") / multiarch)
    if not any((root / "dri/d3d12_dri.so").is_file() for root in roots):
        return {}
    options = {"GALLIUM_DRIVER": "d3d12"}
    # WSL exposes the NVIDIA driver here even without nvidia-smi on PATH.
    # Leave adapter selection to Mesa on other hosts.
    if (wsl / "libcuda.so.1").is_file():
        options["MESA_D3D12_DEFAULT_ADAPTER_NAME"] = "NVIDIA"
    return options


def godot_environment():
    """Select hardware rendering only for the graphical Godot child."""
    env = os.environ.copy()
    if (env.get("WSL_DISTRO_NAME") and (env.get("DISPLAY") or env.get("WAYLAND_DISPLAY"))
            and not any(env.get(k) for k in ("GALLIUM_DRIVER", "MESA_LOADER_DRIVER_OVERRIDE",
                                            "LIBGL_ALWAYS_SOFTWARE", "LIBGL_DRIVERS_PATH", "DRI_PRIME"))):
        for key, value in _wslg_drivers().items():
            env.setdefault(key, value)
    return env
