"""Actual region bytes and logical demand for one prepared matcher service.

The region charge covers the regional pool header, records and concrete Mojo
cache-owner cells. Native regex cache buffers and startup warmup allocations
are reported separately; their allocator-rounded bytes are not inferred here.
"""


@fieldwise_init
struct PreparedPatternCacheDemand(ImplicitlyCopyable, Writable):
    var region_bytes: Int
    var caches: UInt
    var stack_entries_per_cache: UInt
    var active_state_ids_per_cache: UInt
    var capture_slots_per_cache: UInt
    var warmup_fanout: UInt
    var warmup_states: UInt
    var native_vec_buffers_per_cache: UInt
    var startup_arc_controls: UInt


@fieldwise_init
struct PatternCacheWorkDemand(ImplicitlyCopyable):
    """Actual topology and native-buffer counts returned by the backend ABI."""

    var stack_entries_per_cache: UInt
    var active_state_ids_per_cache: UInt
    var capture_slots_per_cache: UInt
    var warmup_fanout: UInt
    var warmup_states: UInt
    var native_vec_buffers_per_cache: UInt
