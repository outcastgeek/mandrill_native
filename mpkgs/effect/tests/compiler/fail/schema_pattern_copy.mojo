"""Checked pattern ownership cannot bypass its explicit fallible retention API."""
from effect.schema.constraints.checked_pattern import CheckedPattern


def unchecked_copy(pattern: CheckedPattern) -> CheckedPattern:
    # expected-error: 'CheckedPattern' value has no attribute 'copy'
    return pattern.copy()


def main():
    pass
