"""A committed append cannot be constructed from an integer without its entry."""
from effect.eventlog.types import AppendDecision


def main():
    # expected-error: Type does not exist in Variant.
    _ = AppendDecision(AppendDecision.Committed)
