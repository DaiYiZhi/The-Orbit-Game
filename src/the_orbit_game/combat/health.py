"""Immutable health of one component, independent of its ship and damage source."""

from dataclasses import dataclass, replace
from typing import Self

from ._validation import nonnegative


@dataclass(frozen=True, slots=True, kw_only=True)
class PartHealth:
    max_hp: float
    threshold: float
    hp: float

    def __post_init__(self):
        nonnegative("max_hp", self.max_hp)
        nonnegative("threshold", self.threshold)
        nonnegative("hp", self.hp)
        if self.max_hp == 0 or self.hp > self.max_hp:
            raise ValueError("Expected positive capacity and HP within capacity")

    @classmethod
    def full(cls, *, max_hp: float, threshold: float) -> Self:
        return cls(max_hp=max_hp, threshold=threshold, hp=max_hp)

    @property
    def integrity(self) -> float:
        return self.hp / self.max_hp

    def take_damage(self, amount: float) -> Self:
        nonnegative("damage", amount)
        if not amount or not self.hp:
            return self
        remaining = self.hp - amount
        # A final fractional tick can leave a rounding residue at zero HP.
        if remaining <= self.max_hp * 1e-12 and remaining < amount:
            remaining = 0.0
        return replace(self, hp=remaining)
