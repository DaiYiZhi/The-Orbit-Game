"""Numeric bounds for gameplay values, including integers from JSON."""

from sys import float_info


def nonnegative(name: str, value: float) -> None:
    if type(value) not in (int, float) or not 0 <= value <= float_info.max:
        raise ValueError(f"Expected finite, nonnegative {name}")
