"""100% pure-Mojo `OutputCache` backed by `effect.concurrent.SynchronizedRef`, `effect.concurrent.AtomicRef`,
and `effect.data.primary_key.StableKey` (0 FFI hops, 0 raw spinlocks, 0 `MutUnsafeUntrackedOrigin` casts).

Enforces EVERY security invariant from `crates/effect_server_web/src/output_cache.rs`:
1. `StaticFiniteOutputPolicy[MaxEntryBytes, MaxEntries, TtlSeconds]` rejects zero/negative bounds at compile time.
2. Application gate is evaluated on EVERY access (including cache hits!).
3. ONLY `GET` or `HEAD` methods are eligible.
4. Unauthenticated only: strictly refuses any request carrying `Authorization` or `Cookie` headers
   (NEVER caches responses for them and NEVER serves cached entries to them).
5. Refuses caching any response containing `Set-Cookie`, `Cache-Control: no-store`, `private`,
   `no-cache`, or `Vary: *`.
6. Collision-proof canonical binary key encoding via `effect.data.primary_key`
   (`StableKey` / `KeyDomain` / `KeyNamespace` / `PreparedKeySegments`), reading zero-copy
   `AsgiScope.{path_bytes, query_bytes}` and `AsgiHeaderView.{name_bytes, value_bytes}`.
7. Memory-sound immutable snapshot generations via `effect.concurrent.SynchronizedRef[_OutputTableSnapshot]`
   with public `SynchronizedSnapshot.with_now(...)` reads:
   - `lookup_fast_sync` preserves and emits the entry's actual stored `status`, `content_type`,
     and stored response headers inside one pinned `RegionAllocation` transferred to Rust `Bytes::from_owner`.
"""

from std.collections.string import StringSpan
from std.ffi import c_size_t
from std.memory import unsafe_memcpy
from effect import (
    AtomicRef,
    MemoryError,
    Outcome,
    PreparedMemory,
    PreparedValues,
    RegionAllocation,
    RegionAllocator,
    RegionalText,
    RunContext,
    SharedSlot,
    SynchronizedRef,
    SynchronizedRefAcquire,
    SynchronizedRefMemory,
    SynchronizedRefWrite,
    SynchronizedSnapshot,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.data import (
    KeyDomain,
    KeyNamespace,
    KeySegment,
    PreparedKeySegments,
    StableKey,
)
from effect.encoding.owned import EncodingBytes
from effect.memory.ffi_bridge import pin_in_memory
from asgi import (
    ASGI_BYTES_MOJO_OWNED,
    ASGI_DONE_QUICK_REPLY,
    ASGI_PROTOCOL_HTTP1_AND_HTTP2,
    AsgiBytes,
    AsgiScope,
    CAsgiQuickReply,
    CAsgiSlice,
    StaticHeader,
)
from asgi.ffi import (
    ASGI_QUICK_BODY_MOJO_OWNED,
    ASGI_QUICK_BODY_NONE,
    ASGI_QUICK_MAX_HEADERS,
    CAsgiHeaderPair,
)
from ._http_util import (
    ascii_lower_byte,
    ascii_lower_eq,
    ascii_lower_eq_spans,
    ascii_lower_utf8,
    span_eq,
)
from .errors import WebError


struct OutputCacheKeyDomain(KeyDomain):
    """Canonical `effect.data.primary_key.KeyDomain` for HTTP output cache keys.
    """

    comptime TAG = String("effect_server_web.output_cache")


struct StaticFiniteOutputPolicy[
    MaxEntryBytes: Int,
    MaxEntries: Int,
    TtlSeconds: Int,
](Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Compile-time validated finite HTTP output-cache bounds (zero defaults).
    """

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        comptime assert (
            Self.MaxEntryBytes > 0
        ), "StaticFiniteOutputPolicy requires MaxEntryBytes > 0"
        comptime assert (
            Self.MaxEntries > 0
        ), "StaticFiniteOutputPolicy requires MaxEntries > 0"
        comptime assert (
            Self.TtlSeconds > 0
        ), "StaticFiniteOutputPolicy requires TtlSeconds > 0"


struct OutputPartition(Copyable, Movable, UnsafeAuditedCapture):
    """Explicit public application partition (never carries credentials)."""

    var namespace: String
    var dimensions: List[String]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var namespace: String,
        var dimensions: List[String] = List[String](),
    ):
        self.namespace = namespace^
        self.dimensions = dimensions^

    def __init__(out self, *, copy: Self):
        self.namespace = copy.namespace.copy()
        self.dimensions = copy.dimensions.copy()


struct FiniteOutputPolicy(Copyable, Movable, UnsafeAuditedCapture):
    """Validated runtime output-cache policy rejecting `Authorization`/`Cookie` Vary dimensions.
    """

    var name: String
    var max_entry_bytes: Int
    var max_key_bytes: Int
    var max_entries: Int
    var ttl_ms: Int64
    var vary_headers: List[String]
    var vary_query: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var name: String,
        max_entry_bytes: Int,
        max_key_bytes: Int,
        max_entries: Int,
        ttl_ms: Int64,
        var vary_headers: List[String] = List[String](),
        vary_query: Bool = False,
    ) raises WebError:
        if len(name.as_bytes()) == 0:
            raise WebError.configuration(
                String("FiniteOutputPolicy name must be non-empty")
            )
        if (
            max_entry_bytes <= 0
            or max_key_bytes <= 0
            or max_entries <= 0
            or ttl_ms <= Int64(0)
        ):
            raise WebError.configuration(
                String(
                    "FiniteOutputPolicy requires positive entry/key/count/TTL"
                    " bounds"
                )
            )
        var norm_vary = List[String](capacity=len(vary_headers))
        for i in range(len(vary_headers)):
            var lower = ascii_lower_utf8(StringSpan(vary_headers[i]))
            if (
                lower == "authorization"
                or lower == "cookie"
                or len(lower.as_bytes()) == 0
            ):
                raise WebError.configuration(
                    String(
                        "FiniteOutputPolicy forbids Authorization, Cookie, or"
                        " empty Vary headers"
                    )
                )
            for j in range(len(norm_vary)):
                if norm_vary[j] == lower:
                    raise WebError.configuration(
                        String("FiniteOutputPolicy duplicate Vary header")
                    )
            norm_vary.append(lower^)
        self.name = name^
        self.max_entry_bytes = max_entry_bytes
        self.max_key_bytes = max_key_bytes
        self.max_entries = max_entries
        self.ttl_ms = ttl_ms
        self.vary_headers = norm_vary^
        self.vary_query = vary_query

    def __init__(out self, *, copy: Self):
        self.name = copy.name.copy()
        self.max_entry_bytes = copy.max_entry_bytes
        self.max_key_bytes = copy.max_key_bytes
        self.max_entries = copy.max_entries
        self.ttl_ms = copy.ttl_ms
        self.vary_headers = copy.vary_headers.copy()
        self.vary_query = copy.vary_query

    @staticmethod
    def from_static[
        MaxEntryBytes: Int, MaxEntries: Int, TtlSeconds: Int
    ](
        policy: StaticFiniteOutputPolicy[MaxEntryBytes, MaxEntries, TtlSeconds],
        var name: String,
        max_key_bytes: Int,
        var vary_headers: List[String] = List[String](),
        vary_query: Bool = False,
    ) raises WebError -> Self:
        _ = policy
        return Self(
            name^,
            MaxEntryBytes,
            max_key_bytes,
            MaxEntries,
            Int64(TtlSeconds) * Int64(1000),
            vary_headers^,
            vary_query,
        )


struct OutputHeader(Copyable, Equatable, Movable, UnsafeAuditedCapture):
    var name: String
    var value: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var name: String, var value: String):
        self.name = name^
        self.value = value^

    def __init__(out self, *, copy: Self):
        self.name = copy.name.copy()
        self.value = copy.value.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.value == other.value


def _push_text_seg(
    mut segments: PreparedKeySegments,
    text: String,
    memory: PreparedMemory,
) raises WebError:
    var seg: KeySegment
    try:
        seg = KeySegment.text(text, memory)
    except kerr:
        if case .some(mem_err) = kerr.memory:
            raise WebError.memory(mem_err)
        raise WebError.metadata(String("invalid text output cache key segment"))
    try:
        segments.append(seg^)
    except mem_err:
        raise WebError.memory(mem_err)


def _push_bin_seg(
    mut segments: PreparedKeySegments,
    data: Span[mut=False, UInt8, _],
    memory: PreparedMemory,
) raises WebError:
    var seg: KeySegment
    try:
        seg = KeySegment.binary(data, memory)
    except kerr:
        if case .some(mem_err) = kerr.memory:
            raise WebError.memory(mem_err)
        raise WebError.metadata(
            String("invalid binary output cache key segment")
        )
    try:
        segments.append(seg^)
    except mem_err:
        raise WebError.memory(mem_err)


def _push_u64_seg(
    mut segments: PreparedKeySegments, value: UInt64
) raises WebError:
    try:
        segments.append(KeySegment.unsigned(value))
    except mem_err:
        raise WebError.memory(mem_err)


def _encode_stable_key_from_headers(
    policy: FiniteOutputPolicy,
    namespace: KeyNamespace[OutputCacheKeyDomain],
    partition: OutputPartition,
    path_bytes: Span[mut=False, UInt8, _],
    query: Optional[String],
    vary_values: List[OutputHeader],
    memory: PreparedMemory,
) raises WebError -> StableKey[OutputCacheKeyDomain]:
    """Encode canonical collision-proof `effect.data.primary_key.StableKey` in `PreparedMemory`.
    """
    var vary_matches_total = 0
    for v_idx in range(len(policy.vary_headers)):
        var target = policy.vary_headers[v_idx].as_bytes()
        for h_idx in range(len(vary_values)):
            if ascii_lower_eq_spans(vary_values[h_idx].name.as_bytes(), target):
                vary_matches_total += 1
    var seg_cap = (
        6
        + len(partition.dimensions)
        + 2 * len(policy.vary_headers)
        + vary_matches_total
    )
    var segments: PreparedKeySegments
    try:
        segments = PreparedKeySegments(memory, seg_cap)
    except mem_err:
        raise WebError.memory(mem_err)
    _push_text_seg(segments, partition.namespace, memory)
    _push_u64_seg(segments, UInt64(len(partition.dimensions)))
    for i in range(len(partition.dimensions)):
        _push_text_seg(segments, partition.dimensions[i], memory)
    _push_bin_seg(segments, path_bytes, memory)
    if policy.vary_query:
        if case .some(ref q) = query:
            _push_u64_seg(segments, UInt64(2))
            _push_bin_seg(segments, q.as_bytes(), memory)
        else:
            _push_u64_seg(segments, UInt64(1))
    else:
        _push_u64_seg(segments, UInt64(0))
    _push_u64_seg(segments, UInt64(len(policy.vary_headers)))
    for v_idx in range(len(policy.vary_headers)):
        var target = policy.vary_headers[v_idx].as_bytes()
        _push_text_seg(segments, policy.vary_headers[v_idx], memory)
        var count = 0
        for h_idx in range(len(vary_values)):
            if ascii_lower_eq_spans(vary_values[h_idx].name.as_bytes(), target):
                count += 1
        _push_u64_seg(segments, UInt64(count))
        for h_idx in range(len(vary_values)):
            if ascii_lower_eq_spans(vary_values[h_idx].name.as_bytes(), target):
                _push_bin_seg(
                    segments, vary_values[h_idx].value.as_bytes(), memory
                )

    var stable: StableKey[OutputCacheKeyDomain]
    try:
        stable = StableKey[OutputCacheKeyDomain].new(
            namespace, segments, memory
        )
    except kerr:
        if case .some(mem_err) = kerr.memory:
            raise WebError.memory(mem_err)
        raise WebError.metadata(
            String("failed to encode output cache StableKey")
        )
    if stable.byte_length() > policy.max_key_bytes:
        raise WebError.response_limit(
            policy.max_key_bytes, stable.byte_length()
        )
    return stable^


def _encode_scope_cache_stable_key(
    policy: FiniteOutputPolicy,
    namespace: KeyNamespace[OutputCacheKeyDomain],
    partition: OutputPartition,
    scope: AsgiScope,
    memory: PreparedMemory,
) raises WebError -> StableKey[OutputCacheKeyDomain]:
    """Zero-copy `StableKey` encoder reading `AsgiScope.{path_bytes, query_bytes}` and `AsgiHeaderView` directly!
    """
    var path_bytes = scope.path_bytes()
    var query_bytes = scope.query_bytes()
    var h_count = scope.header_count()
    var vary_matches_total = 0
    for v_idx in range(len(policy.vary_headers)):
        var target = policy.vary_headers[v_idx].as_bytes()
        for h_idx in range(h_count):
            if case .some(h) = scope.header_at(h_idx):
                if ascii_lower_eq_spans(h.name_bytes(), target):
                    vary_matches_total += 1
    var seg_cap = (
        6
        + len(partition.dimensions)
        + 2 * len(policy.vary_headers)
        + vary_matches_total
    )
    var segments: PreparedKeySegments
    try:
        segments = PreparedKeySegments(memory, seg_cap)
    except mem_err:
        raise WebError.memory(mem_err)
    _push_text_seg(segments, partition.namespace, memory)
    _push_u64_seg(segments, UInt64(len(partition.dimensions)))
    for i in range(len(partition.dimensions)):
        _push_text_seg(segments, partition.dimensions[i], memory)
    _push_bin_seg(segments, path_bytes, memory)
    if policy.vary_query:
        if len(query_bytes) > 0:
            _push_u64_seg(segments, UInt64(2))
            _push_bin_seg(segments, query_bytes, memory)
        else:
            _push_u64_seg(segments, UInt64(1))
    else:
        _push_u64_seg(segments, UInt64(0))
    _push_u64_seg(segments, UInt64(len(policy.vary_headers)))
    for v_idx in range(len(policy.vary_headers)):
        var target = policy.vary_headers[v_idx].as_bytes()
        _push_text_seg(segments, policy.vary_headers[v_idx], memory)
        var count = 0
        for h_idx in range(h_count):
            if case .some(h) = scope.header_at(h_idx):
                if ascii_lower_eq_spans(h.name_bytes(), target):
                    count += 1
        _push_u64_seg(segments, UInt64(count))
        for h_idx in range(h_count):
            if case .some(h) = scope.header_at(h_idx):
                if ascii_lower_eq_spans(h.name_bytes(), target):
                    _push_bin_seg(segments, h.value_bytes(), memory)

    var stable: StableKey[OutputCacheKeyDomain]
    try:
        stable = StableKey[OutputCacheKeyDomain].new(
            namespace, segments, memory
        )
    except kerr:
        if case .some(mem_err) = kerr.memory:
            raise WebError.memory(mem_err)
        raise WebError.metadata(
            String("failed to encode scope output cache StableKey")
        )
    if stable.byte_length() > policy.max_key_bytes:
        raise WebError.response_limit(
            policy.max_key_bytes, stable.byte_length()
        )
    return stable^


def encode_output_cache_stable_key(
    policy: FiniteOutputPolicy,
    partition: OutputPartition,
    path: StringSpan,
    query: Optional[String],
    vary_values: List[OutputHeader],
    memory: PreparedMemory,
) raises WebError -> StableKey[OutputCacheKeyDomain]:
    """Encode a canonical `effect.data.primary_key.StableKey[OutputCacheKeyDomain]` in `PreparedMemory`.
    """
    var ns: KeyNamespace[OutputCacheKeyDomain]
    try:
        ns = KeyNamespace[OutputCacheKeyDomain](policy.name, memory)
    except kerr:
        if case .some(mem_err) = kerr.memory:
            raise WebError.memory(mem_err)
        raise WebError.configuration(
            String("invalid output cache policy namespace")
        )
    return _encode_stable_key_from_headers(
        policy, ns, partition, path.as_bytes(), query, vary_values, memory
    )


def _dec_digits(value: Int) -> Int:
    var n = value
    var d = 1
    while n >= 10:
        n //= 10
        d += 1
    return d


def _len_delimited_bytes(byte_len: Int) -> Int:
    return _dec_digits(byte_len) + 2 + byte_len


def _append_len_delimited(mut out: String, part: StringSpan):
    out += String(len(part.as_bytes()))
    out += ":"
    out += String(part)
    out += "|"


def encode_output_cache_key(
    policy: FiniteOutputPolicy,
    partition: OutputPartition,
    path: StringSpan,
    query: Optional[String],
    vary_values: List[OutputHeader],
) raises WebError -> String:
    """Collision-proof length-delimited cache key (`<len>:<part>|`) preventing smuggling.

    For `PreparedMemory`-backed binary canonical keys, prefer `encode_output_cache_stable_key`.
    """
    var exact_bytes = (
        _len_delimited_bytes(len(policy.name.as_bytes()))
        + _len_delimited_bytes(len(partition.namespace.as_bytes()))
        + _dec_digits(len(partition.dimensions))
        + 1
        + _len_delimited_bytes(len(path.as_bytes()))
        + _dec_digits(len(policy.vary_headers))
        + 1
    )
    for i in range(len(partition.dimensions)):
        exact_bytes += _len_delimited_bytes(
            len(partition.dimensions[i].as_bytes())
        )
    if policy.vary_query:
        if case .some(ref q) = query:
            exact_bytes += 3 + _len_delimited_bytes(len(q.as_bytes()))
        else:
            exact_bytes += 3
    else:
        exact_bytes += 3
    for v_idx in range(len(policy.vary_headers)):
        var target = policy.vary_headers[v_idx].as_bytes()
        exact_bytes += _len_delimited_bytes(len(target))
        var count = 0
        for h_idx in range(len(vary_values)):
            if ascii_lower_eq_spans(vary_values[h_idx].name.as_bytes(), target):
                count += 1
                exact_bytes += _len_delimited_bytes(
                    len(vary_values[h_idx].value.as_bytes())
                )
        exact_bytes += _dec_digits(count) + 2
    if exact_bytes > policy.max_key_bytes:
        raise WebError.response_limit(policy.max_key_bytes, exact_bytes)

    var out = String(capacity_bytes=exact_bytes)
    _append_len_delimited(out, StringSpan(policy.name))
    _append_len_delimited(out, StringSpan(partition.namespace))
    out += String(len(partition.dimensions))
    out += "#"
    for i in range(len(partition.dimensions)):
        _append_len_delimited(out, StringSpan(partition.dimensions[i]))
    _append_len_delimited(out, path)
    if policy.vary_query:
        if case .some(ref q) = query:
            out += "Q1:"
            _append_len_delimited(out, StringSpan(q))
        else:
            out += "Q0|"
    else:
        out += "QN|"
    out += String(len(policy.vary_headers))
    out += "V"
    for v_idx in range(len(policy.vary_headers)):
        var target = policy.vary_headers[v_idx].as_bytes()
        _append_len_delimited(out, StringSpan(policy.vary_headers[v_idx]))
        var count = 0
        for h_idx in range(len(vary_values)):
            if ascii_lower_eq_spans(vary_values[h_idx].name.as_bytes(), target):
                count += 1
        out += String(count)
        out += "["
        for h_idx in range(len(vary_values)):
            if ascii_lower_eq_spans(vary_values[h_idx].name.as_bytes(), target):
                _append_len_delimited(out, StringSpan(vary_values[h_idx].value))
        out += "]"
    if len(out.as_bytes()) > policy.max_key_bytes:
        raise WebError.response_limit(policy.max_key_bytes, len(out.as_bytes()))
    return out^


def is_request_cache_eligible(
    method: StringSpan,
    request_headers: List[OutputHeader],
    authenticated: Bool = False,
) -> Bool:
    """Enforce `GET`/`HEAD` only and strictly refuse `Authorization`, `Cookie`, or authenticated requests.
    """
    if authenticated:
        return False
    var m = method.as_bytes()
    if not (ascii_lower_eq(m, "get") or ascii_lower_eq(m, "head")):
        return False
    for i in range(len(request_headers)):
        var hb = request_headers[i].name.as_bytes()
        if ascii_lower_eq(hb, "authorization") or ascii_lower_eq(hb, "cookie"):
            return False
    return True


def is_scope_cache_eligible(
    scope: AsgiScope, authenticated: Bool = False
) -> Bool:
    """Check `AsgiScope` directly (zero-copy) for `GET`/`HEAD` and absence of `Authorization`/`Cookie`.
    """
    if authenticated:
        return False
    var m = scope.method_bytes()
    if not (ascii_lower_eq(m, "get") or ascii_lower_eq(m, "head")):
        return False
    if scope.find_header("authorization") or scope.find_header("cookie"):
        return False
    return True


def _cache_control_forbids_shared_cache(value: StringSpan) -> Bool:
    var b = value.as_bytes()
    var n = len(b)
    var pos = 0
    while pos < n:
        var start = pos
        while pos < n and b[pos] != UInt8(ord(",")):
            pos += 1
        var end = pos
        if pos < n and b[pos] == UInt8(ord(",")):
            pos += 1
        while start < end and (b[start] == UInt8(32) or b[start] == UInt8(9)):
            start += 1
        var eq = start
        while eq < end and b[eq] != UInt8(ord("=")):
            eq += 1
        while eq > start and (b[eq - 1] == UInt8(32) or b[eq - 1] == UInt8(9)):
            eq -= 1
        if (
            ascii_lower_eq(b[start:eq], "no-store")
            or ascii_lower_eq(b[start:eq], "private")
            or ascii_lower_eq(b[start:eq], "no-cache")
        ):
            return True
    return False


def _vary_contains_wildcard(value: StringSpan) -> Bool:
    var b = value.as_bytes()
    var n = len(b)
    var pos = 0
    while pos < n:
        var start = pos
        while pos < n and b[pos] != UInt8(ord(",")):
            pos += 1
        var end = pos
        if pos < n and b[pos] == UInt8(ord(",")):
            pos += 1
        while start < end and (b[start] == UInt8(32) or b[start] == UInt8(9)):
            start += 1
        while end > start and (
            b[end - 1] == UInt8(32) or b[end - 1] == UInt8(9)
        ):
            end -= 1
        if end - start == 1 and b[start] == UInt8(ord("*")):
            return True
    return False


def _is_heuristically_cacheable_status(status: Int) -> Bool:
    return (
        status == 200
        or status == 203
        or status == 204
        or status == 300
        or status == 301
        or status == 404
        or status == 410
    )


def is_response_cacheable(
    status: Int, response_headers: List[OutputHeader]
) -> Bool:
    """Refuse caching responses with `Set-Cookie`, `Cache-Control: no-store|private|no-cache`, `Vary: *`,
    or non-cacheable HTTP status codes (permits RFC 9110 default-cacheable statuses 200/203/204/300/301/404/410).
    """
    if not _is_heuristically_cacheable_status(status):
        return False
    for i in range(len(response_headers)):
        var nb = response_headers[i].name.as_bytes()
        if ascii_lower_eq(nb, "set-cookie"):
            return False
        if ascii_lower_eq(nb, "cache-control"):
            if _cache_control_forbids_shared_cache(
                StringSpan(response_headers[i].value)
            ):
                return False
        if ascii_lower_eq(nb, "vary"):
            if _vary_contains_wildcard(StringSpan(response_headers[i].value)):
                return False
    return True


struct _StoredOutputHeader(Movable, UnsafeAuditedCapture):
    """Immutable lowercase header name + value living strictly inside consumer `PreparedMemory`.
    """

    var name: RegionalText
    var value: RegionalText

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[RegionalText]()

    def __init__(out self, var name: RegionalText, var value: RegionalText):
        self.name = name^
        self.value = value^

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.name.try_clone(), self.value.try_clone())


struct _ImmutableOutputEntry(Movable, UnsafeAuditedCapture):
    """Immutable refcounted cached HTTP entry living 100% in consumer `PreparedMemory` & `RegionAllocator`.
    """

    var key: StableKey[OutputCacheKeyDomain]
    var status: Int
    var content_type: RegionalText
    var headers: SharedSlot[PreparedValues[_StoredOutputHeader]]
    var body: Optional[SharedSlot[RegionAllocation]]
    var body_len: Int
    var expires_at_ms: Int64
    var last_seq: UInt64

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[StableKey[OutputCacheKeyDomain]]()
        require_owned_capture[RegionalText]()
        require_owned_capture[SharedSlot[PreparedValues[_StoredOutputHeader]]]()
        require_owned_capture[Optional[SharedSlot[RegionAllocation]]]()

    def __init__(
        out self,
        var key: StableKey[OutputCacheKeyDomain],
        status: Int,
        var content_type: RegionalText,
        var headers: SharedSlot[PreparedValues[_StoredOutputHeader]],
        var body: Optional[SharedSlot[RegionAllocation]],
        body_len: Int,
        expires_at_ms: Int64,
        last_seq: UInt64,
    ):
        self.key = key^
        self.status = status
        self.content_type = content_type^
        self.headers = headers^
        self.body = body^
        self.body_len = body_len
        self.expires_at_ms = expires_at_ms
        self.last_seq = last_seq

    def try_clone(self) raises MemoryError -> Self:
        var cloned_body: Optional[SharedSlot[RegionAllocation]] = None
        if case .some(ref bslot) = self.body:
            cloned_body = Optional(bslot.try_clone())
        return Self(
            self.key.try_clone(),
            self.status,
            self.content_type.try_clone(),
            self.headers.try_clone(),
            cloned_body^,
            self.body_len,
            self.expires_at_ms,
            self.last_seq,
        )


struct _OutputTableSnapshot(Movable, UnsafeAuditedCapture):
    """Immutable generation of cached HTTP responses managed by `effect.SynchronizedRef`.
    """

    var entries: PreparedValues[_ImmutableOutputEntry]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedValues[_ImmutableOutputEntry]]()

    def __init__(out self, var entries: PreparedValues[_ImmutableOutputEntry]):
        self.entries = entries^


struct _OutputCacheConfig(Movable, UnsafeAuditedCapture):
    var control_memory: PreparedMemory
    var policy: FiniteOutputPolicy
    var namespace: KeyNamespace[OutputCacheKeyDomain]
    var allocator: RegionAllocator

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedMemory]()
        require_owned_capture[KeyNamespace[OutputCacheKeyDomain]]()
        require_owned_capture[RegionAllocator]()

    def __init__(
        out self,
        var control_memory: PreparedMemory,
        var policy: FiniteOutputPolicy,
        var namespace: KeyNamespace[OutputCacheKeyDomain],
        var allocator: RegionAllocator,
    ):
        self.control_memory = control_memory^
        self.policy = policy^
        self.namespace = namespace^
        self.allocator = allocator^


@fieldwise_init
struct _OutputCacheCounters(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var seq: UInt64
    var hits: UInt64
    var misses: UInt64
    var bypasses: UInt64

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        self.seq = UInt64(0)
        self.hits = UInt64(0)
        self.misses = UInt64(0)
        self.bypasses = UInt64(0)


def _next_seq(mut c: _OutputCacheCounters) -> UInt64:
    c.seq += UInt64(1)
    return c.seq


def _inc_hits(mut c: _OutputCacheCounters) -> NoneType:
    c.hits += UInt64(1)
    return None


def _inc_misses(mut c: _OutputCacheCounters) -> NoneType:
    c.misses += UInt64(1)
    return None


def _inc_bypasses(mut c: _OutputCacheCounters) -> NoneType:
    c.bypasses += UInt64(1)
    return None


def _read_hits(c: _OutputCacheCounters) -> UInt64:
    return c.hits


def _read_misses(c: _OutputCacheCounters) -> UInt64:
    return c.misses


def _read_bypasses(c: _OutputCacheCounters) -> UInt64:
    return c.bypasses


def _snapshot_entry_count(snap: _OutputTableSnapshot) -> Int:
    return len(snap.entries)


struct OutputCacheHit(Movable, UnsafeAuditedCapture):
    """Zero-copy cached HTTP response materialized into caller's `RegionAllocator` -> `AsgiBytes`.
    """

    var status: Int
    var content_type: String
    var body: AsgiBytes
    var headers: List[OutputHeader]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        status: Int,
        var content_type: String,
        var body: AsgiBytes,
        var headers: List[OutputHeader] = List[OutputHeader](),
    ):
        self.status = status
        self.content_type = content_type^
        self.body = body^
        self.headers = headers^


struct OutputCache(Movable, UnsafeAuditedCapture):
    """Pure-Mojo finite HTTP output cache backed by `effect.SynchronizedRef`, `effect.AtomicRef`,
    and `effect.data.primary_key.StableKey` (0 raw spinlocks, 0 `MutUnsafeUntrackedOrigin` casts, 0 UAF).
    """

    var _cfg: SharedSlot[_OutputCacheConfig]
    var _table: SynchronizedRef[_OutputTableSnapshot]
    var _counters: AtomicRef[_OutputCacheCounters]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedSlot[_OutputCacheConfig]]()
        require_owned_capture[SynchronizedRef[_OutputTableSnapshot]]()

    def __init__(
        out self,
        var cfg: SharedSlot[_OutputCacheConfig],
        var table: SynchronizedRef[_OutputTableSnapshot],
        var counters: AtomicRef[_OutputCacheCounters],
    ):
        self._cfg = cfg^
        self._table = table^
        self._counters = counters^

    @staticmethod
    def create(
        control_memory: PreparedMemory,
        payload_allocator: RegionAllocator,
        var policy: FiniteOutputPolicy,
        retained_versions: Int,
        write_waiters: Int,
    ) raises WebError -> Self:
        if retained_versions < 2 or write_waiters <= 0:
            raise WebError.configuration(
                String(
                    "OutputCache requires retained_versions >= 2 and"
                    " write_waiters > 0"
                )
            )
        var ns: KeyNamespace[OutputCacheKeyDomain]
        try:
            ns = KeyNamespace[OutputCacheKeyDomain](policy.name, control_memory)
        except kerr:
            if case .some(mem_err) = kerr.memory:
                raise WebError.memory(mem_err)
            raise WebError.configuration(
                String("invalid output cache policy namespace")
            )
        var empty_entries: PreparedValues[_ImmutableOutputEntry]
        var cloned_ctrl: PreparedMemory
        var cloned_alloc: RegionAllocator
        try:
            cloned_ctrl = control_memory.try_clone()
            cloned_alloc = payload_allocator.try_clone()
            empty_entries = PreparedValues[_ImmutableOutputEntry](
                control_memory, 0
            )
        except mem_err:
            raise WebError.memory(mem_err)
        var sync_mem: SynchronizedRefMemory[_OutputTableSnapshot]
        try:
            sync_mem = SynchronizedRefMemory[_OutputTableSnapshot].prepare(
                control_memory, 1, retained_versions, write_waiters
            )
        except sync_err:
            if case .some(mem_err) = sync_err.memory:
                raise WebError.memory(mem_err)
            raise WebError.configuration(
                String("failed to prepare SynchronizedRef for OutputCache")
            )
        var prepared = SynchronizedRef[_OutputTableSnapshot].prepare(
            sync_mem, _OutputTableSnapshot(empty_entries^)
        )
        var table: SynchronizedRef[_OutputTableSnapshot]
        try:
            table = prepared^.take()
        except refusal:
            if case .some(mem_err) = refusal.reason.memory:
                raise WebError.memory(mem_err)
            raise WebError.configuration(
                String("failed to initialize SynchronizedRef for OutputCache")
            )
        var counters_outcome = AtomicRef[_OutputCacheCounters].prepare(
            control_memory, _OutputCacheCounters()
        )
        var counters: AtomicRef[_OutputCacheCounters]
        try:
            counters = counters_outcome^.take()
        except refusal:
            raise WebError.memory(refusal.reason)
        try:
            var cfg_slot = (
                control_memory.reserve[_OutputCacheConfig]()
                .initialize(
                    _OutputCacheConfig(
                        cloned_ctrl^, policy^, ns^, cloned_alloc^
                    )
                )
                .share()
            )
            return Self(cfg_slot^, table^, counters^)
        except mem_err:
            raise WebError.memory(mem_err)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._cfg.try_clone(),
            self._table.try_clone(),
            self._counters.try_clone(),
        )

    def _begin_sync_write(
        self,
    ) raises WebError -> SynchronizedRefWrite[_OutputTableSnapshot]:
        var acq: SynchronizedRefAcquire[_OutputTableSnapshot]
        try:
            acq = self._table.begin_write()
        except sync_err:
            if case .some(mem_err) = sync_err.memory:
                raise WebError.memory(mem_err)
            raise WebError.memory_code_error(
                MemoryError.Busy,
                String("output cache failed to acquire writer slot"),
            )
        var ctx = RunContext()
        var ready = acq.poll(ctx)
        if not ready:
            raise WebError.memory_code_error(
                MemoryError.Busy,
                String("output cache write already in progress"),
            )
        try:
            return ready.take().take()
        except sync_err:
            if case .some(mem_err) = sync_err.memory:
                raise WebError.memory(mem_err)
            raise WebError.memory_code_error(
                MemoryError.Busy,
                String("output cache writer acquisition failed"),
            )

    def _lookup_entry(
        self,
        snap: SynchronizedSnapshot[_OutputTableSnapshot],
        key: StableKey[OutputCacheKeyDomain],
        now_ms: Int64,
    ) raises WebError -> Optional[_ImmutableOutputEntry]:
        def search(
            table: _OutputTableSnapshot,
        ) {key, now_ms} -> Outcome[
            Optional[_ImmutableOutputEntry], MemoryError
        ]:
            ref entries = table.entries
            for i in range(len(entries)):
                ref entry = entries._unsafe_at(i)
                if entry.key == key:
                    if now_ms >= entry.expires_at_ms:
                        return Outcome[
                            Optional[_ImmutableOutputEntry], MemoryError
                        ].success(None)
                    try:
                        return Outcome[
                            Optional[_ImmutableOutputEntry], MemoryError
                        ].success(Optional(entry.try_clone()))
                    except mem_err:
                        return Outcome[
                            Optional[_ImmutableOutputEntry], MemoryError
                        ].failure(mem_err^)
            return Outcome[
                Optional[_ImmutableOutputEntry], MemoryError
            ].success(None)

        var res = snap.with_now(search)
        try:
            return res^.take()
        except mem_err:
            raise WebError.memory(mem_err)

    def store(
        self,
        gate_allowed: Bool,
        method: StringSpan,
        request_headers: List[OutputHeader],
        authenticated: Bool,
        partition: OutputPartition,
        path: StringSpan,
        query: Optional[String],
        status: Int,
        content_type: StringSpan,
        response_headers: List[OutputHeader],
        body: Span[mut=False, UInt8, _],
        now_ms: Int64,
    ) raises WebError -> Bool:
        """Store a response by publishing a fresh immutable `_OutputTableSnapshot` via `SynchronizedRef`.
        """
        ref cfg = self._cfg.value()
        if not gate_allowed:
            raise WebError.rejected(String("output cache gate denied"))
        if not is_request_cache_eligible(
            method, request_headers, authenticated
        ):
            _ = self._counters.modify_in_place_now(_inc_bypasses)
            return False
        if not is_response_cacheable(status, response_headers):
            _ = self._counters.modify_in_place_now(_inc_bypasses)
            return False
        var body_len = len(body)
        if body_len > cfg.policy.max_entry_bytes:
            raise WebError.response_limit(cfg.policy.max_entry_bytes, body_len)

        var stable_key = _encode_stable_key_from_headers(
            cfg.policy,
            cfg.namespace,
            partition,
            path.as_bytes(),
            query,
            request_headers,
            cfg.control_memory,
        )
        var body_slot: Optional[SharedSlot[RegionAllocation]] = None
        var headers_slot: SharedSlot[PreparedValues[_StoredOutputHeader]]
        var ct_text: RegionalText
        try:
            if body_len > 0:
                var alloc = cfg.allocator.allocate_bytes(body_len, 1)
                unsafe_memcpy(
                    dest=alloc.mutable_span().unsafe_ptr(),
                    src=body.unsafe_ptr(),
                    count=body_len,
                )
                body_slot = Optional(
                    cfg.control_memory.reserve[RegionAllocation]()
                    .initialize(alloc^)
                    .share()
                )
            ct_text = RegionalText.from_text(content_type, cfg.control_memory)
            var keep_hdr_count = 0
            for i in range(len(response_headers)):
                if not ascii_lower_eq(
                    response_headers[i].name.as_bytes(), "content-type"
                ):
                    keep_hdr_count += 1
            var stored_hdrs = PreparedValues[_StoredOutputHeader](
                cfg.control_memory, keep_hdr_count
            )
            for i in range(len(response_headers)):
                if not ascii_lower_eq(
                    response_headers[i].name.as_bytes(), "content-type"
                ):
                    var raw_name = response_headers[i].name.as_bytes()
                    var lower_buf = EncodingBytes(cfg.control_memory)
                    lower_buf.reserve_exact(len(raw_name))
                    for b_idx in range(len(raw_name)):
                        lower_buf.append(ascii_lower_byte(raw_name[b_idx]))
                    stored_hdrs.append(
                        _StoredOutputHeader(
                            RegionalText.from_text(
                                StringSpan(
                                    unsafe_from_utf8=lower_buf.as_slice()
                                ),
                                cfg.control_memory,
                            ),
                            RegionalText.from_text(
                                StringSpan(response_headers[i].value),
                                cfg.control_memory,
                            ),
                        )
                    )
            headers_slot = (
                cfg.control_memory.reserve[
                    PreparedValues[_StoredOutputHeader]
                ]()
                .initialize(stored_hdrs^)
                .share()
            )
        except mem_err:
            raise WebError.memory(mem_err)

        var next_seq = self._counters.modify_in_place_now(_next_seq)
        var new_entry = _ImmutableOutputEntry(
            stable_key^,
            status,
            ct_text^,
            headers_slot^,
            body_slot^,
            body_len,
            now_ms + cfg.policy.ttl_ms,
            next_seq,
        )

        var write_guard = self._begin_sync_write()
        var prev_snap: SynchronizedSnapshot[_OutputTableSnapshot]
        try:
            prev_snap = write_guard.snapshot()
        except mem_err:
            try:
                write_guard^.abort()
            except abort_err:
                _ = abort_err^
            raise WebError.memory(mem_err)

        var max_n = cfg.policy.max_entries
        ref control_mem = cfg.control_memory

        def build_next_entries(
            old_table: _OutputTableSnapshot,
        ) {new_entry, max_n, control_mem} -> Outcome[
            PreparedValues[_ImmutableOutputEntry], MemoryError
        ]:
            ref old_entries = old_table.entries
            var old_n = len(old_entries)
            var drop_idx = -1
            var matched_existing = False
            for i in range(old_n):
                if old_entries._unsafe_at(i).key == new_entry.key:
                    drop_idx = i
                    matched_existing = True
                    break
            if not matched_existing and old_n >= max_n:
                var oldest_idx = 0
                var oldest_seq = old_entries._unsafe_at(0).last_seq
                for i in range(1, old_n):
                    if old_entries._unsafe_at(i).last_seq < oldest_seq:
                        oldest_seq = old_entries._unsafe_at(i).last_seq
                        oldest_idx = i
                drop_idx = oldest_idx
            var new_cap = old_n + (0 if drop_idx >= 0 else 1)
            try:
                var next_entries = PreparedValues[_ImmutableOutputEntry](
                    control_mem, new_cap
                )
                for i in range(old_n):
                    if i != drop_idx:
                        next_entries.append(
                            old_entries._unsafe_at(i).try_clone()
                        )
                next_entries.append(new_entry.try_clone())
                return Outcome[
                    PreparedValues[_ImmutableOutputEntry], MemoryError
                ].success(next_entries^)
            except mem_err:
                return Outcome[
                    PreparedValues[_ImmutableOutputEntry], MemoryError
                ].failure(mem_err^)

        var built_outcome = prev_snap.with_now(build_next_entries)
        _ = prev_snap^
        _ = new_entry^
        var next_entries: PreparedValues[_ImmutableOutputEntry]
        try:
            next_entries = built_outcome^.take()
        except mem_err:
            try:
                write_guard^.abort()
            except abort_err:
                _ = abort_err^
            raise WebError.memory(mem_err)

        var retired: SynchronizedSnapshot[_OutputTableSnapshot]
        try:
            retired = write_guard.commit(_OutputTableSnapshot(next_entries^))
        except sync_err:
            try:
                write_guard^.abort()
            except abort_err:
                _ = abort_err^
            if case .some(mem_err) = sync_err.memory:
                raise WebError.memory(mem_err)
            raise WebError.memory_code_error(
                MemoryError.Busy,
                String("output cache failed to commit snapshot"),
            )
        try:
            write_guard^.release()
        except rel_err:
            _ = retired^
            if case .some(mem_err) = rel_err.memory:
                raise WebError.memory(mem_err)
            raise WebError.memory_code_error(
                MemoryError.Busy,
                String("output cache failed to release writer permit"),
            )
        _ = retired^
        return True

    def lookup(
        self,
        gate_allowed: Bool,
        method: StringSpan,
        request_headers: List[OutputHeader],
        authenticated: Bool,
        partition: OutputPartition,
        path: StringSpan,
        query: Optional[String],
        payload_allocator: RegionAllocator,
        now_ms: Int64,
    ) raises WebError -> Optional[OutputCacheHit]:
        """Look up a cached entry in the immutable snapshot, returning zero-copy `AsgiBytes` + stored headers.
        """
        ref cfg = self._cfg.value()
        if not gate_allowed:
            raise WebError.rejected(String("output cache gate denied"))
        if not is_request_cache_eligible(
            method, request_headers, authenticated
        ):
            _ = self._counters.modify_in_place_now(_inc_bypasses)
            return None
        var stable_key = _encode_stable_key_from_headers(
            cfg.policy,
            cfg.namespace,
            partition,
            path.as_bytes(),
            query,
            request_headers,
            cfg.control_memory,
        )
        var snap: SynchronizedSnapshot[_OutputTableSnapshot]
        try:
            snap = self._table.read_now()
        except mem_err:
            raise WebError.memory(mem_err)
        var entry_opt = self._lookup_entry(snap, stable_key, now_ms)
        _ = snap^
        guard case .some(var entry) = entry_opt^ else:
            _ = self._counters.modify_in_place_now(_inc_misses)
            return None

        var n = entry.body_len
        var out_bytes: AsgiBytes
        if n == 0:
            out_bytes = AsgiBytes.empty()
        else:
            guard case .some(ref bslot) = entry.body else:
                raise WebError.defect(
                    String("cached output entry missing body")
                )
            try:
                out_bytes = AsgiBytes.copy_from_bytes(
                    payload_allocator,
                    bslot.value().as_span()[0:n],
                )
            except mem_err:
                raise WebError.memory(mem_err)
        ref stored_hdrs = entry.headers.value()
        var out_hdrs = List[OutputHeader](capacity=len(stored_hdrs))
        for i in range(len(stored_hdrs)):
            ref h = stored_hdrs._unsafe_at(i)
            out_hdrs.append(
                OutputHeader(String(h.name.as_str()), String(h.value.as_str()))
            )
        _ = self._counters.modify_in_place_now(_inc_hits)
        return OutputCacheHit(
            entry.status,
            String(entry.content_type.as_str()),
            out_bytes^,
            out_hdrs^,
        )

    def lookup_fast_sync[
        content_type: StaticString = "text/html; charset=utf-8",
        protocols: UInt8 = ASGI_PROTOCOL_HTTP1_AND_HTTP2,
    ](
        self,
        scope: AsgiScope,
        mut reply: CAsgiQuickReply,
        partition: OutputPartition,
        payload_allocator: RegionAllocator,
        gate_allowed: Bool,
        authenticated: Bool,
        now_ms: Int64,
    ) raises WebError -> Optional[Int32]:
        """Tier-1 `fast_sync` immutable-snapshot cache-hit lookup writing `CAsgiQuickReply`.

        Preserves and emits the entry's actual stored `status`, `content_type`, and stored response
        headers inside one pinned `RegionAllocation` (100% memory-safe under concurrent `store()`/`clear()`).
        """
        if not gate_allowed:
            raise WebError.rejected(String("output cache gate denied"))
        if not is_scope_cache_eligible(scope, authenticated):
            _ = self._counters.modify_in_place_now(_inc_bypasses)
            return None

        ref cfg = self._cfg.value()
        var snap: SynchronizedSnapshot[_OutputTableSnapshot]
        try:
            snap = self._table.read_now()
        except mem_err:
            raise WebError.memory(mem_err)
        if snap.with_now(_snapshot_entry_count) == 0:
            _ = snap^
            _ = self._counters.modify_in_place_now(_inc_misses)
            return None

        var stable_key = _encode_scope_cache_stable_key(
            cfg.policy, cfg.namespace, partition, scope, cfg.control_memory
        )
        var entry_opt = self._lookup_entry(snap, stable_key, now_ms)
        _ = snap^
        guard case .some(var entry) = entry_opt^ else:
            _ = self._counters.modify_in_place_now(_inc_misses)
            return None

        if entry.status < 100 or entry.status > 599:
            return None
        var ct_bytes = entry.content_type.as_str().as_bytes()
        var has_ct = len(ct_bytes) > 0
        ref stored_hdrs = entry.headers.value()
        var stored_count = len(stored_hdrs)
        var total_hdrs = (1 if has_ct else 0) + stored_count
        if total_hdrs > ASGI_QUICK_MAX_HEADERS:
            # Exceeds fixed CAsgiQuickReply header slots -> fall through to Tier-2 lookup().
            return None

        var body_len = entry.body_len
        if body_len == 0:
            # Rust `mojo_owned_to_bytes` immediately drops zero-length owners before parsing headers,
            # so empty bodies with dynamic headers cleanly fall through to Tier-2 `lookup()`.
            if stored_count > 0:
                return None
            if has_ct and not span_eq(ct_bytes, content_type.as_bytes()):
                return None
            reply.status = UInt16(entry.status)
            reply.body_kind = ASGI_QUICK_BODY_NONE
            if has_ct:
                reply.header_count = UInt8(1)
                reply.headers[0] = StaticHeader[
                    "content-type", content_type, protocols
                ].to_c_pair()
            else:
                reply.header_count = UInt8(0)
            _ = self._counters.modify_in_place_now(_inc_hits)
            return Optional(ASGI_DONE_QUICK_REPLY)

        # Allocate ONE contiguous `RegionAllocation` holding `[body | ct | stored headers...]`.
        # `reply.owned_body` exposes ONLY `[0 : body_len]` while keeping the entire allocation pinned
        # until Rust finishes `parse_and_validate_headers` AND drops the HTTP response body!
        var total_bytes = body_len
        if has_ct:
            total_bytes += len(ct_bytes)
        for i in range(stored_count):
            ref h = stored_hdrs._unsafe_at(i)
            total_bytes += len(h.name.as_str().as_bytes())
            total_bytes += len(h.value.as_str().as_bytes())

        guard case .some(ref bslot) = entry.body else:
            return None
        var alloc: RegionAllocation
        try:
            alloc = payload_allocator.allocate_bytes(total_bytes, 1)
        except mem_err:
            raise WebError.memory(mem_err)
        var dst = alloc.mutable_span()
        var base_ptr = dst.unsafe_ptr()
        var base_addr = Int(base_ptr)
        unsafe_memcpy(
            dest=base_ptr,
            src=bslot.value().as_span().unsafe_ptr(),
            count=body_len,
        )
        var cursor = body_len
        var hdr_idx = 0
        if has_ct:
            var ct_len = len(ct_bytes)
            unsafe_memcpy(
                dest=base_ptr.unsafe_offset(cursor),
                src=ct_bytes.unsafe_ptr(),
                count=ct_len,
            )
            reply.headers[hdr_idx] = CAsgiHeaderPair(
                CAsgiSlice.from_static("content-type"),
                CAsgiSlice(c_size_t(base_addr + cursor), c_size_t(ct_len)),
            )
            cursor += ct_len
            hdr_idx += 1
        for i in range(stored_count):
            ref h = stored_hdrs._unsafe_at(i)
            var nb = h.name.as_str().as_bytes()
            var vb = h.value.as_str().as_bytes()
            var n_len = len(nb)
            var v_len = len(vb)
            var name_off = cursor
            if n_len > 0:
                unsafe_memcpy(
                    dest=base_ptr.unsafe_offset(cursor),
                    src=nb.unsafe_ptr(),
                    count=n_len,
                )
                cursor += n_len
            var val_off = cursor
            if v_len > 0:
                unsafe_memcpy(
                    dest=base_ptr.unsafe_offset(cursor),
                    src=vb.unsafe_ptr(),
                    count=v_len,
                )
                cursor += v_len
            reply.headers[hdr_idx] = CAsgiHeaderPair(
                CAsgiSlice(c_size_t(base_addr + name_off), c_size_t(n_len)),
                CAsgiSlice(c_size_t(base_addr + val_off), c_size_t(v_len)),
            )
            hdr_idx += 1

        var handle: c_size_t
        try:
            handle = pin_in_memory[RegionAllocation](
                payload_allocator.memory(), alloc^
            )
        except mem_err:
            raise WebError.memory(mem_err)
        var out_bytes = AsgiBytes(
            kind=ASGI_BYTES_MOJO_OWNED,
            data=c_size_t(base_addr),
            length=body_len,
            handle=handle,
        )
        reply.status = UInt16(entry.status)
        reply.header_count = UInt8(hdr_idx)
        reply.body_kind = ASGI_QUICK_BODY_MOJO_OWNED
        reply.owned_body = out_bytes._peek_mojo_owned()
        out_bytes._commit_transferred()
        _ = self._counters.modify_in_place_now(_inc_hits)
        return Optional(ASGI_DONE_QUICK_REPLY)

    def clear(self) raises WebError:
        """Replace the active snapshot with an empty table via `SynchronizedRef`, propagating errors cleanly.
        """
        ref cfg = self._cfg.value()
        var empty_entries: PreparedValues[_ImmutableOutputEntry]
        try:
            empty_entries = PreparedValues[_ImmutableOutputEntry](
                cfg.control_memory, 0
            )
        except mem_err:
            raise WebError.memory(mem_err)
        var write_guard = self._begin_sync_write()
        var retired: SynchronizedSnapshot[_OutputTableSnapshot]
        try:
            retired = write_guard.commit(_OutputTableSnapshot(empty_entries^))
        except sync_err:
            try:
                write_guard^.abort()
            except abort_err:
                _ = abort_err^
            if case .some(mem_err) = sync_err.memory:
                raise WebError.memory(mem_err)
            raise WebError.memory_code_error(
                MemoryError.Busy,
                String("output cache failed to commit clear snapshot"),
            )
        try:
            write_guard^.release()
        except rel_err:
            _ = retired^
            if case .some(mem_err) = rel_err.memory:
                raise WebError.memory(mem_err)
            raise WebError.memory_code_error(
                MemoryError.Busy,
                String("output cache failed to release writer permit"),
            )
        _ = retired^

    def entry_count(self) raises WebError -> Int:
        try:
            var snap = self._table.read_now()
            return snap.with_now(_snapshot_entry_count)
        except mem_err:
            raise WebError.memory(mem_err)

    def hits(self) -> UInt64:
        return self._counters.with_now(_read_hits)

    def misses(self) -> UInt64:
        return self._counters.with_now(_read_misses)

    def bypasses(self) -> UInt64:
        return self._counters.with_now(_read_bypasses)
