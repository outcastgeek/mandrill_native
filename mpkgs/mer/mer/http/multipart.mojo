"""Ergonomic `@mpkgs/mer` forms, structured request fields, streaming multipart, and file-range
helpers delegating 100% of parsing, strict cardinality validation, backpressure, and unread-part
draining directly to `asgi.input` and `asgi.file_range` inside the consumer's `R` memory budget.

Zero hand-rolled URL-encoded/multipart parsers, zero magic limits, zero silent clamps.
"""

from std.ffi import c_size_t
from effect import (
    Effect,
    EffectConstruction,
    RegionAllocation,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture
from asgi import (
    ASGI_FIELD_FLAG,
    ASGI_FIELD_MANY,
    ASGI_FIELD_NONEMPTY,
    ASGI_FIELD_OPTIONAL,
    ASGI_FIELD_REQUIRED,
    ASGI_FIELD_SOURCE_COOKIE,
    ASGI_FIELD_SOURCE_HEADER,
    ASGI_FIELD_SOURCE_QUERY,
    ASGI_TEXT_UNIT_BYTES,
    ASGI_TEXT_UNIT_SCALARS,
    AccountedMultipartPolicy,
    AsgiBytes,
    AsgiError,
    AsgiScope,
    FieldBounds,
    FieldValueList,
    FileRangeRequest,
    FormData,
    FormPairView,
    FormPolicy,
    HTTP_DONE,
    HTTP_UNSTARTED,
    HasAsgiRequest,
    HttpResponseHandle,
    MultipartPartInfo,
    MultipartPolicy,
    MultipartReader,
    asgi_cookie_optional,
    asgi_cookie_required,
    asgi_decode_url_encoded,
    asgi_decode_url_encoded_static,
    asgi_extract_field_flag,
    asgi_extract_field_many,
    asgi_extract_field_nonempty,
    asgi_extract_field_optional,
    asgi_extract_field_required,
    asgi_header_optional,
    asgi_header_required,
    asgi_multipart_finish_part,
    asgi_multipart_next_part,
    asgi_multipart_open,
    asgi_multipart_read_chunk,
    asgi_query_flag,
    asgi_query_optional,
    asgi_query_required,
    asgi_read_accounted_multipart_fields,
    asgi_read_form,
    asgi_send_file_range,
    query_form_prepared_storage_bytes,
)
from effect_server_identity import SecretBytes


# ---------------------------------------------------------------------------
# 1. Consumer-Region-Backed Form Parameters (`MerFormParams`)
# ---------------------------------------------------------------------------


def _wrap_form_params(cap: NoneType, var data: FormData) -> MerFormParams:
    return MerFormParams(data^)


struct MerFormParams(Movable, Sized, UnsafeAuditedCapture):
    """Ergonomic form parameter view over `asgi.FormData` backed strictly by consumer `R` memory.

    Delegates 100% of URL-encoded and accounted multipart field decoding to `asgi.input` and
    provides zero-heap single, optional-unique, multi-value, and flag lookups with strict
    cardinality validation (never silently drops duplicate fields).
    """

    var _data: FormData

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var data: FormData):
        self._data = data^

    @staticmethod
    def from_form_data(var data: FormData) -> Self:
        """Adopt an already-decoded `asgi.FormData` without copying."""
        return Self(data^)

    @staticmethod
    def decode_url_encoded(
        encoded: Span[UInt8, _],
        allocator: RegionAllocator,
        reject_raw_semicolons: Bool = False,
    ) raises AsgiError -> Self:
        """Decode `application/x-www-form-urlencoded` bytes into `allocator` via `asgi.input`.
        """
        return Self(
            asgi_decode_url_encoded(encoded, allocator, reject_raw_semicolons)
        )

    @staticmethod
    def decode_url_encoded_static(
        encoded: StaticString,
        allocator: RegionAllocator,
        reject_raw_semicolons: Bool = False,
    ) raises AsgiError -> Self:
        """Decode a static `application/x-www-form-urlencoded` string into `allocator`.
        """
        return Self(
            asgi_decode_url_encoded_static(
                encoded, allocator, reject_raw_semicolons
            )
        )

    @staticmethod
    def read_form[
        Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
    ](
        construction: EffectConstruction[Err, R],
        native_error: def(AsgiError) thin -> Err,
        policy: FormPolicy,
        var allocator: RegionAllocator,
    ) -> Effect[MerFormParams, Err, R]:
        """Read and parse a URL-encoded HTTP body into `allocator` via `asgi.asgi_read_form`.
        """
        return asgi_read_form[Err, R](
            construction, native_error, policy, allocator^
        ).map_with_storage[NoneType, MerFormParams, _wrap_form_params](
            construction, NoneType()
        )

    @staticmethod
    def read_accounted_multipart[
        Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
    ](
        construction: EffectConstruction[Err, R],
        native_error: def(AsgiError) thin -> Err,
        policy: AccountedMultipartPolicy,
        var allocator: RegionAllocator,
    ) -> Effect[MerFormParams, Err, R]:
        """Collect accounted non-file multipart fields into `allocator` via `asgi.input`.
        """
        return asgi_read_accounted_multipart_fields[Err, R](
            construction, native_error, policy, allocator^
        ).map_with_storage[NoneType, MerFormParams, _wrap_form_params](
            construction, NoneType()
        )

    def __len__(self) -> Int:
        return self._data.pair_count()

    def is_empty(self) -> Bool:
        return self._data.pair_count() == 0

    def pair_count(self) -> Int:
        return self._data.pair_count()

    def pair_at(self, idx: Int) -> Optional[FormPairView]:
        return self._data.pair_at(idx)

    def contains(self, name: StaticString) -> Bool:
        return self._data.count_for(name) > 0

    def count_for(self, name: StaticString) -> Int:
        return self._data.count_for(name)

    def get_first(self, name: StaticString) -> Optional[FormPairView]:
        """Return the first `(key, value)` view matching `name`, if present."""
        return self._data.find_first(name)

    def get_first_string(self, name: StaticString) -> Optional[String]:
        """Return the first UTF-8 string value matching `name`, if present."""
        return self._data.find_first_string(name)

    def get_one(self, name: StaticString) raises AsgiError -> FormPairView:
        """Return the sole `(key, value)` view for `name`; raises `AsgiError.invalid()` if missing or duplicated.
        """
        var found: Optional[FormPairView] = None
        var matches = 0
        var n = self._data.pair_count()
        for i in range(n):
            var maybe = self._data.pair_at(i)
            if case .some(pair) = maybe:
                if pair.key_equals(name):
                    matches += 1
                    if matches == 1:
                        found = pair
                    else:
                        raise AsgiError.invalid()
        if case .some(result) = found:
            return result
        raise AsgiError.invalid()

    def get_one_string(self, name: StaticString) raises AsgiError -> String:
        """Return the sole UTF-8 string value for `name`; raises `AsgiError.invalid()` if missing or duplicated.
        """
        var pair = self.get_one(name)
        return pair.value_string()

    def get_string(self, name: StaticString) -> Optional[String]:
        """Return the first UTF-8 string value matching `name`, if present (alias for `get_first_string`).
        """
        return self.get_first_string(name)

    def require_string(self, name: StaticString) raises AsgiError -> String:
        """Return the sole UTF-8 string value matching `name`; raises `AsgiError.invalid()` if missing or duplicated (alias for `get_one_string`).
        """
        return self.get_one_string(name)

    def extract_secret(
        self, name: StaticString, secret_alloc: RegionAllocator
    ) raises AsgiError -> SecretBytes:
        """Extract the sole field value for `name` from decoded `asgi.FormData` bytes directly
        into volatile-zeroed `SecretBytes` inside `secret_alloc` (zero heap `String` intermediate).
        """
        var pair = self.get_one(name)
        try:
            return SecretBytes.from_region(secret_alloc, pair.value_bytes())
        except mem_err:
            raise AsgiError.from_memory(mem_err)

    def get_optional_unique(
        self, name: StaticString
    ) raises AsgiError -> Optional[FormPairView]:
        """Return the optional sole `(key, value)` view for `name`; raises `AsgiError.invalid()` if duplicated.
        """
        var found: Optional[FormPairView] = None
        var matches = 0
        var n = self._data.pair_count()
        for i in range(n):
            var maybe = self._data.pair_at(i)
            if case .some(pair) = maybe:
                if pair.key_equals(name):
                    matches += 1
                    if matches == 1:
                        found = pair
                    else:
                        raise AsgiError.invalid()
        return found^

    def get_optional_unique_string(
        self, name: StaticString
    ) raises AsgiError -> Optional[String]:
        """Return the optional sole UTF-8 string value for `name`; raises `AsgiError.invalid()` if duplicated.
        """
        var maybe = self.get_optional_unique(name)
        if case .some(pair) = maybe:
            return pair.value_string()
        return None

    def nth_for(
        self, name: StaticString, match_idx: Int
    ) -> Optional[FormPairView]:
        """Return the `match_idx`-th `(key, value)` view matching `name` (zero-allocation scan).
        """
        if match_idx < 0:
            return None
        var seen = 0
        var n = self._data.pair_count()
        for i in range(n):
            var maybe = self._data.pair_at(i)
            if case .some(pair) = maybe:
                if pair.key_equals(name):
                    if seen == match_idx:
                        return pair
                    seen += 1
        return None

    def nth_string_for(
        self, name: StaticString, match_idx: Int
    ) -> Optional[String]:
        """Return the `match_idx`-th UTF-8 string value matching `name`."""
        var maybe = self.nth_for(name, match_idx)
        if case .some(pair) = maybe:
            return pair.value_string()
        return None

    def flag(self, name: StaticString) raises AsgiError -> Bool:
        """Return `True` if `name` appears once, `False` if absent; raises `AsgiError.invalid()` if duplicated.
        """
        var c = self._data.count_for(name)
        if c == 0:
            return False
        if c == 1:
            return True
        raise AsgiError.invalid()

    def raw_form_data(ref self) -> ref[self] FormData:
        """Borrow the underlying `asgi.FormData` zero-copy."""
        return self._data

    def into_form_data(deinit self) -> FormData:
        """Unwrap the underlying `asgi.FormData` without copying."""
        return self._data^


# ---------------------------------------------------------------------------
# 2. Streaming Backpressure Multipart Wrapper (`MerMultipartStream`)
# ---------------------------------------------------------------------------


def _wrap_multipart_stream(
    policy: MultipartPolicy, var reader: MultipartReader
) -> MerMultipartStream:
    return MerMultipartStream(reader^, policy)


struct MerMultipartStream(Movable, UnsafeAuditedCapture):
    """Streaming multipart reader wrapping `asgi.MultipartReader` + consumer `MultipartPolicy`.

    Delegates 100% of multipart framing, 1-slot channel backpressure, zero-copy `AsgiBytes`
    chunk leases, and unread-part draining under `policy.max_part_bytes` directly to
    `asgi.input` inside the consumer's `R` memory budget. Reclaims the underlying scoped
    Rust multipart task automatically on `__deinit__` or explicitly via `close()`.
    """

    var _reader: MultipartReader
    var _policy: MultipartPolicy

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self, var reader: MultipartReader, policy: MultipartPolicy
    ):
        self._reader = reader^
        self._policy = policy

    @staticmethod
    def from_reader(
        var reader: MultipartReader, policy: MultipartPolicy
    ) -> Self:
        """Adopt an already-opened `asgi.MultipartReader` alongside its `MultipartPolicy`.
        """
        return Self(reader^, policy)

    @staticmethod
    def open[
        Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
    ](
        construction: EffectConstruction[Err, R],
        native_error: def(AsgiError) thin -> Err,
        policy: MultipartPolicy,
    ) -> Effect[MerMultipartStream, Err, R]:
        """Open a streaming multipart reader with consumer-explicit `MultipartPolicy` limits.
        """
        return asgi_multipart_open[Err, R](
            construction, native_error, policy
        ).map_with_storage[
            MultipartPolicy, MerMultipartStream, _wrap_multipart_stream
        ](
            construction, policy
        )

    def policy(self) -> MultipartPolicy:
        return self._policy

    def raw_handle(self) -> c_size_t:
        return self._reader.raw_handle()

    def is_open(self) -> Bool:
        return self._reader.is_open()

    def into_reader(deinit self) -> MultipartReader:
        """Unwrap the underlying `asgi.MultipartReader`."""
        return self._reader^

    def close(deinit self):
        """Deterministically cancel and reclaim the underlying scoped Rust multipart task.
        """
        self._reader^.close()

    def next_part[
        Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
    ](
        self,
        construction: EffectConstruction[Err, R],
        native_error: def(AsgiError) thin -> Err,
    ) -> Effect[Optional[MultipartPartInfo], Err, R]:
        """Advance to the next multipart part (automatically drains any unread previous part tail).
        """
        return self._reader.next_part[Err, R](construction, native_error)

    def read_chunk[
        Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
    ](
        self,
        construction: EffectConstruction[Err, R],
        native_error: def(AsgiError) thin -> Err,
    ) -> Effect[Optional[AsgiBytes], Err, R]:
        """Read the next zero-copy `AsgiBytes` chunk from the active part (`None` at end-of-part).
        """
        return self._reader.read_chunk[Err, R](construction, native_error)

    def finish_part[
        Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
    ](
        self,
        construction: EffectConstruction[Err, R],
        native_error: def(AsgiError) thin -> Err,
    ) -> Effect[NoneType, Err, R]:
        """Explicitly drain any unread remainder of the active part under `policy.max_part_bytes`.
        """
        return self._reader.finish_part[Err, R](construction, native_error)


# ---------------------------------------------------------------------------
# 3. Structured Request Field Extractors (Query / Header / Cookie via `asgi.input`)
# ---------------------------------------------------------------------------


def allocation_to_string(alloc: RegionAllocation) -> String:
    """Decode a regional UTF-8 byte allocation into an owned Mojo `String`."""
    if len(alloc) == 0:
        return String("")
    return String(StringSpan(unsafe_from_utf8=alloc.as_span()))


def mer_query_required(
    scope: AsgiScope,
    name: StaticString,
    bounds: FieldBounds,
    allocator: RegionAllocator,
) raises AsgiError -> RegionAllocation:
    return asgi_query_required(scope, name, bounds, allocator)


def mer_query_optional(
    scope: AsgiScope,
    name: StaticString,
    bounds: FieldBounds,
    allocator: RegionAllocator,
) raises AsgiError -> Optional[RegionAllocation]:
    return asgi_query_optional(scope, name, bounds, allocator)


def mer_query_many(
    scope: AsgiScope,
    name: StaticString,
    bounds: FieldBounds,
    allocator: RegionAllocator,
) raises AsgiError -> FieldValueList:
    return asgi_extract_field_many(
        scope, ASGI_FIELD_SOURCE_QUERY, name, bounds, allocator
    )


def mer_query_nonempty(
    scope: AsgiScope,
    name: StaticString,
    bounds: FieldBounds,
    allocator: RegionAllocator,
) raises AsgiError -> FieldValueList:
    return asgi_extract_field_nonempty(
        scope, ASGI_FIELD_SOURCE_QUERY, name, bounds, allocator
    )


def mer_query_flag(
    scope: AsgiScope, name: StaticString, bounds: FieldBounds
) raises AsgiError -> Bool:
    return asgi_query_flag(scope, name, bounds)


def mer_header_required(
    scope: AsgiScope,
    name: StaticString,
    bounds: FieldBounds,
    allocator: RegionAllocator,
) raises AsgiError -> RegionAllocation:
    return asgi_header_required(scope, name, bounds, allocator)


def mer_header_optional(
    scope: AsgiScope,
    name: StaticString,
    bounds: FieldBounds,
    allocator: RegionAllocator,
) raises AsgiError -> Optional[RegionAllocation]:
    return asgi_header_optional(scope, name, bounds, allocator)


def mer_header_many(
    scope: AsgiScope,
    name: StaticString,
    bounds: FieldBounds,
    allocator: RegionAllocator,
) raises AsgiError -> FieldValueList:
    return asgi_extract_field_many(
        scope, ASGI_FIELD_SOURCE_HEADER, name, bounds, allocator
    )


def mer_header_nonempty(
    scope: AsgiScope,
    name: StaticString,
    bounds: FieldBounds,
    allocator: RegionAllocator,
) raises AsgiError -> FieldValueList:
    return asgi_extract_field_nonempty(
        scope, ASGI_FIELD_SOURCE_HEADER, name, bounds, allocator
    )


def mer_header_flag(
    scope: AsgiScope, name: StaticString, bounds: FieldBounds
) raises AsgiError -> Bool:
    return asgi_extract_field_flag(
        scope, ASGI_FIELD_SOURCE_HEADER, name, bounds
    )


def mer_cookie_required(
    scope: AsgiScope,
    name: StaticString,
    bounds: FieldBounds,
    allocator: RegionAllocator,
) raises AsgiError -> RegionAllocation:
    return asgi_cookie_required(scope, name, bounds, allocator)


def mer_cookie_optional(
    scope: AsgiScope,
    name: StaticString,
    bounds: FieldBounds,
    allocator: RegionAllocator,
) raises AsgiError -> Optional[RegionAllocation]:
    return asgi_cookie_optional(scope, name, bounds, allocator)


def mer_cookie_many(
    scope: AsgiScope,
    name: StaticString,
    bounds: FieldBounds,
    allocator: RegionAllocator,
) raises AsgiError -> FieldValueList:
    return asgi_extract_field_many(
        scope, ASGI_FIELD_SOURCE_COOKIE, name, bounds, allocator
    )


def mer_cookie_nonempty(
    scope: AsgiScope,
    name: StaticString,
    bounds: FieldBounds,
    allocator: RegionAllocator,
) raises AsgiError -> FieldValueList:
    return asgi_extract_field_nonempty(
        scope, ASGI_FIELD_SOURCE_COOKIE, name, bounds, allocator
    )


def mer_cookie_flag(
    scope: AsgiScope, name: StaticString, bounds: FieldBounds
) raises AsgiError -> Bool:
    return asgi_extract_field_flag(
        scope, ASGI_FIELD_SOURCE_COOKIE, name, bounds
    )


# ---------------------------------------------------------------------------
# 4. RFC 9110 File-Range Delivery Helpers (delegating to `asgi.file_range`)
# ---------------------------------------------------------------------------


def mer_send_file_range[
    Err: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    MaxHeaders: Int,
](
    construction: EffectConstruction[Err, R],
    native_error: def(AsgiError) thin -> Err,
    req: FileRangeRequest[MaxHeaders],
) -> Effect[NoneType, Err, R]:
    """Commit an RFC 9110 file-range response directly via `asgi.asgi_send_file_range`.
    """
    return asgi_send_file_range[Err, R, MaxHeaders](
        construction, native_error, req
    )


def mer_complete_file_range[
    Err: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    MaxHeaders: Int,
](
    var handle: HttpResponseHandle[HTTP_UNSTARTED, False, True],
    construction: EffectConstruction[Err, R],
    native_error: def(AsgiError) thin -> Err,
    req: FileRangeRequest[MaxHeaders],
) -> Effect[HttpResponseHandle[HTTP_DONE, False, True], Err, R]:
    """Commit an RFC 9110 file-range response (`200`/`206`/`416`/`304`/`412`/`HEAD`)
    through a linear `HttpResponseHandle`.
    """
    return handle^.complete_file_range[Err, R, MaxHeaders](
        construction, native_error, req
    )
