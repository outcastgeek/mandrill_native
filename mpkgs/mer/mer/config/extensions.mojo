"""Compile-time opt-in extension bitmasks (`MER_EXT_*`) and inter-extension invariants.

Consumers pay zero memory and zero compilation cost for extensions they do not `include`.
Inter-extension dependencies (for example, `MER_EXT_IDENTITY_SQL` requiring `MER_EXT_SQL`
and `MER_EXT_IDENTITY`) are enforced at compile time via `comptime assert`.
"""

comptime MER_EXT_NONE: UInt32 = 0
comptime MER_EXT_TRACING: UInt32 = 1 << 0
comptime MER_EXT_OTEL: UInt32 = 1 << 1
comptime MER_EXT_SQL: UInt32 = 1 << 2
comptime MER_EXT_IDENTITY: UInt32 = 1 << 3
comptime MER_EXT_IDENTITY_SQL: UInt32 = 1 << 4
comptime MER_EXT_IDENTITY_ENDPOINTS: UInt32 = 1 << 5
comptime MER_EXT_WEB_SECURITY: UInt32 = 1 << 6
comptime MER_EXT_OUTPUT_CACHE: UInt32 = 1 << 7
comptime MER_EXT_AVAILABILITY: UInt32 = 1 << 8
comptime MER_EXT_PROMETHEUS: UInt32 = 1 << 9
comptime MER_EXT_RATE_LIMIT: UInt32 = 1 << 10
comptime MER_EXT_DASHBOARD: UInt32 = 1 << 11
comptime MER_EXT_MAX_TASKS: UInt32 = 1 << 12
comptime MER_EXT_LOCALE: UInt32 = 1 << 13
comptime MER_EXT_CACHE: UInt32 = 1 << 14

comptime MER_EXT_ALL_KNOWN: UInt32 = (
    MER_EXT_TRACING
    | MER_EXT_OTEL
    | MER_EXT_SQL
    | MER_EXT_IDENTITY
    | MER_EXT_IDENTITY_SQL
    | MER_EXT_IDENTITY_ENDPOINTS
    | MER_EXT_WEB_SECURITY
    | MER_EXT_OUTPUT_CACHE
    | MER_EXT_AVAILABILITY
    | MER_EXT_PROMETHEUS
    | MER_EXT_RATE_LIMIT
    | MER_EXT_DASHBOARD
    | MER_EXT_MAX_TASKS
    | MER_EXT_LOCALE
    | MER_EXT_CACHE
)

comptime MER_CORE_SEGMENT_COUNT: Int = 5

comptime MER_WEB_SEG_MASK: UInt32 = MER_EXT_WEB_SECURITY | MER_EXT_PROMETHEUS

comptime MER_CACHE_SEG_MASK: UInt32 = (
    MER_EXT_OUTPUT_CACHE
    | MER_EXT_CACHE
    | MER_EXT_RATE_LIMIT
    | MER_EXT_AVAILABILITY
    | MER_EXT_DASHBOARD
    | MER_EXT_LOCALE
)


def ext_has(mask: UInt32, flag: UInt32) -> Bool:
    """Return True when every bit in `flag` is enabled in `mask`."""
    return (mask & flag) == flag


def ext_needs_tracing_seg(mask: UInt32) -> Bool:
    return (mask & MER_EXT_TRACING) != 0


def ext_needs_otel_seg(mask: UInt32) -> Bool:
    return (mask & MER_EXT_OTEL) != 0


def ext_needs_sql_seg(mask: UInt32) -> Bool:
    return (mask & MER_EXT_SQL) != 0


def ext_needs_identity_seg(mask: UInt32) -> Bool:
    return (mask & MER_EXT_IDENTITY) != 0


def ext_needs_web_seg(mask: UInt32) -> Bool:
    return (mask & MER_WEB_SEG_MASK) != 0


def ext_needs_cache_seg(mask: UInt32) -> Bool:
    return (mask & MER_CACHE_SEG_MASK) != 0


def ext_active_segment_count(mask: UInt32) -> Int:
    """Return the exact number of active application segments carved for `mask`.

    Core segments (5): `MerAsgiRustSeg`, `MerAsgiDriverSeg`, `MerAsgiPayloadSeg`,
    `MerAsgiCleanupSeg`, `MerControlSeg`. Optional segments are added only when enabled.
    """
    var count = MER_CORE_SEGMENT_COUNT
    if ext_needs_tracing_seg(mask):
        count += 1
    if ext_needs_otel_seg(mask):
        count += 1
    if ext_needs_sql_seg(mask):
        count += 1
    if ext_needs_identity_seg(mask):
        count += 1
    if ext_needs_web_seg(mask):
        count += 1
    if ext_needs_cache_seg(mask):
        count += 1
    return count


def extension_dependencies_valid[Extensions: UInt32]() -> Bool:
    """Return True iff every extension bit is known and all inter-extension dependencies hold.
    """
    if (Extensions & ~MER_EXT_ALL_KNOWN) != 0:
        return False
    if (Extensions & MER_EXT_IDENTITY_SQL) != 0 and (
        Extensions & MER_EXT_IDENTITY
    ) == 0:
        return False
    if (Extensions & MER_EXT_IDENTITY_SQL) != 0 and (
        Extensions & MER_EXT_SQL
    ) == 0:
        return False
    if (Extensions & MER_EXT_IDENTITY_ENDPOINTS) != 0 and (
        Extensions & MER_EXT_IDENTITY
    ) == 0:
        return False
    return True


def validate_extension_dependencies[Extensions: UInt32]():
    """Fail compilation if any unknown extension bit or unsatisfied extension dependency exists.
    """
    comptime assert (
        Extensions & ~MER_EXT_ALL_KNOWN
    ) == 0, "Configurator contains unknown extension bit flags"
    comptime assert (Extensions & MER_EXT_IDENTITY_SQL) == 0 or (
        Extensions & MER_EXT_IDENTITY
    ) != 0, "MER_EXT_IDENTITY_SQL requires MER_EXT_IDENTITY to be included"
    comptime assert (Extensions & MER_EXT_IDENTITY_SQL) == 0 or (
        Extensions & MER_EXT_SQL
    ) != 0, (
        "mer_identity SQL persistence mode (MER_EXT_IDENTITY_SQL) requires"
        " mer_sql (MER_EXT_SQL)"
    )
    comptime assert (Extensions & MER_EXT_IDENTITY_ENDPOINTS) == 0 or (
        Extensions & MER_EXT_IDENTITY
    ) != 0, (
        "mer_identity_endpoints (MER_EXT_IDENTITY_ENDPOINTS) requires"
        " mer_identity (MER_EXT_IDENTITY)"
    )


def ext_flag_name(flag: UInt32) -> StaticString:
    """Return canonical human-readable name for a single `MER_EXT_*` flag."""
    if flag == MER_EXT_TRACING:
        return StaticString("mer_tracing")
    if flag == MER_EXT_OTEL:
        return StaticString("mer_otel")
    if flag == MER_EXT_SQL:
        return StaticString("mer_sql")
    if flag == MER_EXT_IDENTITY:
        return StaticString("mer_identity")
    if flag == MER_EXT_IDENTITY_SQL:
        return StaticString("mer_identity_sql")
    if flag == MER_EXT_IDENTITY_ENDPOINTS:
        return StaticString("mer_identity_endpoints")
    if flag == MER_EXT_WEB_SECURITY:
        return StaticString("mer_web_security")
    if flag == MER_EXT_OUTPUT_CACHE:
        return StaticString("mer_output_cache")
    if flag == MER_EXT_AVAILABILITY:
        return StaticString("mer_availability")
    if flag == MER_EXT_PROMETHEUS:
        return StaticString("mer_prometheus")
    if flag == MER_EXT_RATE_LIMIT:
        return StaticString("mer_rate_limit")
    if flag == MER_EXT_DASHBOARD:
        return StaticString("mer_dashboard")
    if flag == MER_EXT_MAX_TASKS:
        return StaticString("mer_max_tasks")
    if flag == MER_EXT_LOCALE:
        return StaticString("mer_locale")
    if flag == MER_EXT_CACHE:
        return StaticString("mer_cache")
    return StaticString("unknown")
