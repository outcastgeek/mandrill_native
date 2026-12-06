"""Prepared regional pattern cache owners and actual backend wrapper layouts."""
from .pattern_cache_demand import PreparedPatternCacheDemand
from .pattern_cache_pool import PreparedPatternCaches, _physical_count
from .constraints.pattern_backend import (
    CompiledPattern,
    PatternCache,
    PatternWarmup,
)
from ..memory.storage import (
    MemoryPlan,
    PreparedMemory,
    MemoryError,
    _checked_add,
    _checked_mul,
)
from ..memory.layout import MemoryLayout


@fieldwise_init
struct PreparedPatternWrapperDemand(ImplicitlyCopyable):
    """Requested R payload layouts, separate from region rows and native Vecs.

    One Program is already retained by the compiled description. One Warmup
    exists during preparation while the requested Cache wrappers are created.
    Selected R slab stride, free spans and alignment still govern admission;
    these payload bytes do not invent allocator-rounded backing totals.
    """

    var program: MemoryLayout
    var warmup: MemoryLayout
    var cache: MemoryLayout
    var caches: UInt
    var cache_payload_bytes: Int

    def peak_payload_bytes(self) raises MemoryError -> Int:
        return _checked_add(
            _checked_add(self.program.size(), self.warmup.size()),
            self.cache_payload_bytes,
        )


def prepared_pattern_wrapper_demand(
    program: CompiledPattern, caches: UInt
) raises MemoryError -> PreparedPatternWrapperDemand:
    var count = _physical_count(caches)
    var program_layout = MemoryLayout(
        _physical_count(CompiledPattern.native_storage_bytes()),
        _physical_count(CompiledPattern.native_storage_alignment()),
    )
    var warmup_layout = MemoryLayout(
        _physical_count(PatternWarmup.native_storage_bytes()),
        _physical_count(PatternWarmup.native_storage_alignment()),
    )
    var cache_layout = MemoryLayout(
        _physical_count(PatternCache.native_storage_bytes()),
        _physical_count(PatternCache.native_storage_alignment()),
    )
    return PreparedPatternWrapperDemand(
        program_layout,
        warmup_layout,
        cache_layout,
        caches,
        _checked_mul(count, cache_layout.size()),
    )


def prepared_pattern_cache_demand(
    program: CompiledPattern, caches: UInt
) raises MemoryError -> PreparedPatternCacheDemand:
    # The backend rejects non-single-pattern NFAs before count/layout work.
    var work = program.cache_work_demand()
    var region_bytes = PreparedPatternCaches[PatternCache].storage_bytes(caches)
    # The service shares its regional SlotPool root directly. It allocates no
    # separate Rust Arc service control, unlike the reference cache wrapper.
    return PreparedPatternCacheDemand(
        region_bytes,
        caches,
        work.stack_entries_per_cache,
        work.active_state_ids_per_cache,
        work.capture_slots_per_cache,
        work.warmup_fanout,
        work.warmup_states,
        work.native_vec_buffers_per_cache,
        0,
    )


def prepare_pattern_caches(
    plan: MemoryPlan,
    program: CompiledPattern,
    caches: UInt,
    controls: PreparedMemory,
) raises MemoryError -> PreparedPatternCaches[PatternCache]:
    _ = prepared_pattern_cache_demand(program, caches)
    _ = prepared_pattern_wrapper_demand(program, caches)
    var warmup = program.prepare_warmup(controls)

    def initialize(
        index: Int,
    ) raises MemoryError {program, warmup, controls} -> PatternCache:
        return program.create_native_cache(warmup, controls)

    return PreparedPatternCaches[PatternCache].prepare(plan, caches, initialize)
