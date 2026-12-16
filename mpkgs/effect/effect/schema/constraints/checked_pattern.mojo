"""Checked full-engine patterns retain their source and selected cache owners."""
from std.collections.string import StringSpan
from .string import CheckedStringPattern
from .pattern_policy import PatternPolicy
from .pattern_backend import CompiledPattern, PatternCache
from ..pattern_cache import (
    PreparedPatternCaches,
    PreparedPatternCacheDemand,
    PreparedPatternWrapperDemand,
    prepared_pattern_cache_demand,
    prepared_pattern_wrapper_demand,
    prepare_pattern_caches,
)
from ..ast_text import SchemaText
from ..context import ParseContext
from ..issue import SchemaIssue
from ...memory.storage import PreparedMemory, MemoryPlan, MemoryError, PoolLease
from ...core.capture import UnsafeAuditedCapture, require_owned_capture


struct CheckedPattern(CheckedStringPattern, UnsafeAuditedCapture):
    var _source: SchemaText
    var _program: CompiledPattern
    var _policy: PatternPolicy
    var _controls: PreparedMemory
    var _prepared: Optional[PreparedPatternCaches[PatternCache]]

    def __init__(
        out self,
        *,
        var unsafe_source: SchemaText,
        var unsafe_program: CompiledPattern,
        policy: PatternPolicy,
        var unsafe_controls: PreparedMemory,
        var unsafe_prepared: Optional[PreparedPatternCaches[PatternCache]],
    ):
        """Unsafe: every prepared cache belongs to this exact compiled program.
        """
        self._source = unsafe_source^
        self._program = unsafe_program^
        self._policy = policy
        self._controls = unsafe_controls^
        self._prepared = unsafe_prepared^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SchemaText]()
        require_owned_capture[CompiledPattern]()
        require_owned_capture[PreparedMemory]()
        require_owned_capture[PreparedPatternCaches[PatternCache]]()

    @staticmethod
    def new(
        source: StringSpan, policy: PatternPolicy, controls: PreparedMemory
    ) raises SchemaIssue -> Self:
        _ = policy.checked_syntax_depth()
        var retained: SchemaText
        var memory: PreparedMemory
        try:
            retained = SchemaText.from_text(source, controls)
            memory = controls.try_clone()
        except error:
            raise SchemaIssue.backing(error)
        var program = CompiledPattern.compile(source, policy, controls)
        return Self(
            unsafe_source=retained^,
            unsafe_program=program^,
            policy=policy,
            unsafe_controls=memory^,
            unsafe_prepared=None,
        )

    def source(self) -> StringSpan[origin_of(self)]:
        return StringSpan(unsafe_from_utf8=self._source.as_span())

    def policy(self) -> PatternPolicy:
        return self._policy

    def try_clone(self) raises MemoryError -> Self:
        var prepared: Optional[PreparedPatternCaches[PatternCache]] = None
        if self._prepared:
            prepared = self._prepared.value().try_clone()
        return Self(
            unsafe_source=self._source.try_clone(),
            unsafe_program=self._program.try_clone(),
            policy=self._policy,
            unsafe_controls=self._controls.try_clone(),
            unsafe_prepared=prepared^,
        )

    def prepared_cache_demand(
        self, caches: UInt
    ) raises MemoryError -> PreparedPatternCacheDemand:
        return prepared_pattern_cache_demand(self._program, caches)

    def prepared_wrapper_demand(
        self, caches: UInt
    ) raises MemoryError -> PreparedPatternWrapperDemand:
        return prepared_pattern_wrapper_demand(self._program, caches)

    def with_prepared_caches(
        self, plan: MemoryPlan, caches: UInt
    ) raises MemoryError -> Self:
        return self.with_prepared_caches(plan, caches, self._controls)

    def with_prepared_caches(
        self, plan: MemoryPlan, caches: UInt, selected_controls: PreparedMemory
    ) raises MemoryError -> Self:
        # Metadata retention and actual cache construction happen at startup.
        # Runtime searches only check out one of these exact cache owners.
        var source = self._source.try_clone()
        var program = self._program.try_clone()
        var controls = selected_controls.try_clone()
        var prepared = prepare_pattern_caches(plan, program, caches, controls)
        return Self(
            unsafe_source=source^,
            unsafe_program=program^,
            policy=self._policy,
            unsafe_controls=controls^,
            unsafe_prepared=Optional(prepared^),
        )

    def has_prepared_cache(self) -> Bool:
        return Bool(self._prepared)

    def matches(
        self, text: Span[mut=False, UInt8, _]
    ) raises SchemaIssue -> Bool:
        _ = self._policy.search_demand(
            UInt(len(text)), self._program.state_count()
        )
        return self._search(text)

    def matches_in(
        self, text: Span[mut=False, UInt8, _], mut context: ParseContext
    ) raises SchemaIssue -> Bool:
        var demand = self._policy.search_demand(
            UInt(len(text)), self._program.state_count()
        )
        context.charge_pattern(demand)
        return self._search(text)

    def _search(
        self, text: Span[mut=False, UInt8, _]
    ) raises SchemaIssue -> Bool:
        if self._prepared:
            var cache: PoolLease[PatternCache]
            try:
                cache = self._prepared.value().checkout()
            except error:
                raise SchemaIssue.backing(error)
            return self._program.search_with(cache.value(), text)
        return self._program.search(text, self._controls)
