"""Nonzero compile and search limits, independent of matcher storage."""
from ..issue import SchemaIssue, SchemaIssueKind


struct PatternPolicy(ImplicitlyCopyable, Writable):
    var _unsafe_compiled_bytes: UInt
    var _unsafe_syntax_depth: UInt
    var _unsafe_steps: UInt

    def __init__(
        out self, compiled_bytes: UInt, syntax_depth: UInt, steps: UInt
    ) raises SchemaIssue:
        if compiled_bytes == 0 or syntax_depth == 0 or steps == 0:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        self._unsafe_compiled_bytes = compiled_bytes
        self._unsafe_syntax_depth = syntax_depth
        self._unsafe_steps = steps

    def compiled_bytes(self) -> UInt:
        return self._unsafe_compiled_bytes

    def syntax_depth(self) -> UInt:
        return self._unsafe_syntax_depth

    def steps(self) -> UInt:
        return self._unsafe_steps

    def checked_syntax_depth(self) raises SchemaIssue -> UInt32:
        """Convert at pattern compilation, preserving the policy's usize role.
        """
        if self.syntax_depth() > UInt(UInt32.max):
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        return UInt32(self.syntax_depth())

    def search_demand(
        self, input_bytes: UInt, states: UInt
    ) raises SchemaIssue -> UInt:
        """Bound actual Thompson states times UTF-8 positions before search.

        The final input position accounts for end-of-input transitions. This
        checks only this pattern's budget; cumulative context charging and cache
        admission follow it at the caller, in that order.
        """
        if input_bytes == UInt.max:
            raise SchemaIssue(SchemaIssueKind.pattern_budget)
        var positions = input_bytes + 1
        if states != 0 and positions > UInt.max // states:
            raise SchemaIssue(SchemaIssueKind.pattern_budget)
        var demand = positions * states
        if demand > self.steps():
            raise SchemaIssue(SchemaIssueKind.pattern_budget)
        return demand
