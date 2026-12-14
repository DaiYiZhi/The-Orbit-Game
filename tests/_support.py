"""Shared paths for tests that inspect repository-owned files."""

from __future__ import annotations

from pathlib import Path


def find_repository_root(start: Path | None = None) -> Path:
    current = (start or Path(__file__)).resolve()
    for candidate in (current.parent, *current.parents):
        if (candidate / "pyproject.toml").is_file() and (candidate / "src" / "the_orbit_game").is_dir():
            return candidate
    raise RuntimeError(f"could not locate The Orbit Game repository from {current}")


REPO_ROOT = find_repository_root()

