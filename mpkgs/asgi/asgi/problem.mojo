"""RFC 9457 JSON problem and validation problem rendering over `effect_server::HttpProblem` / `ValidationProblem`."""

from std.ffi import c_size_t
from effect import MemoryError, RegionAllocation, RegionAllocator
from effect.core.capture import UnsafeAuditedCapture
from .bytes import AsgiBytes
from .errors import AsgiError
from .ffi import (
    ASGI_ERR_MEMORY_TOO_LARGE,
    ASGI_OK,
    CAsgiProblemSpec,
    CAsgiSlice,
    CAsgiValidationErrorEntry,
    CAsgiValidationProblemSpec,
    ffi_bridge_render_problem,
    ffi_bridge_render_validation_problem,
)

comptime PROBLEM_JSON_CONTENT_TYPE = StaticString("application/problem+json")


@fieldwise_init
struct HttpProblem(Copyable, Movable, UnsafeAuditedCapture):
    """RFC 9457 problem specification validated via `ProblemStatus::new` (4xx/5xx only).
    """

    var status: UInt16
    var type_uri: String
    var title: String
    var has_detail: Bool
    var detail: String
    var has_instance: Bool
    var instance: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def create(
        status: UInt16,
        type_uri: StaticString,
        title: StaticString,
    ) -> Self:
        return Self(
            status,
            String(type_uri),
            String(title),
            False,
            String(""),
            False,
            String(""),
        )

    def with_detail(self, detail: StaticString) -> Self:
        var next = self.copy()
        next.has_detail = True
        next.detail = String(detail)
        return next^

    def with_instance(self, instance: StaticString) -> Self:
        var next = self.copy()
        next.has_instance = True
        next.instance = String(instance)
        return next^

    def to_c(self) -> CAsgiProblemSpec:
        return CAsgiProblemSpec(
            self.status,
            UInt8(1) if self.has_detail else UInt8(0),
            UInt8(1) if self.has_instance else UInt8(0),
            UInt32(0),
            CAsgiSlice.from_span(self.type_uri.as_bytes()),
            CAsgiSlice.from_span(self.title.as_bytes()),
            CAsgiSlice.from_span(self.detail.as_bytes()),
            CAsgiSlice.from_span(self.instance.as_bytes()),
        )


struct ValidationErrorEntry:
    """Ergonomic constructors for C-ABI `CAsgiValidationErrorEntry` `(field, message)` pairs.
    """

    @staticmethod
    def from_static(
        field: StaticString, message: StaticString
    ) -> CAsgiValidationErrorEntry:
        return CAsgiValidationErrorEntry(
            CAsgiSlice.from_static(field), CAsgiSlice.from_static(message)
        )

    @staticmethod
    def from_spans(
        field: Span[UInt8, _], message: Span[UInt8, _]
    ) -> CAsgiValidationErrorEntry:
        return CAsgiValidationErrorEntry(
            CAsgiSlice.from_span(field), CAsgiSlice.from_span(message)
        )


def render_problem(
    problem: HttpProblem, allocator: RegionAllocator
) raises AsgiError -> RegionAllocation:
    """Serialize `HttpProblem` into `allocator` via `HttpProblem::write_json` (exact 2-phase sizing).
    """
    var raw = problem.to_c()
    var needed = c_size_t(0)
    var probe = ffi_bridge_render_problem(raw, c_size_t(0), c_size_t(0), needed)
    if probe != ASGI_OK and probe != ASGI_ERR_MEMORY_TOO_LARGE:
        raise AsgiError.from_status(probe)
    var out_len = Int(needed)
    var alloc: RegionAllocation
    try:
        alloc = allocator.allocate_bytes(out_len, 1)
    except err:
        raise AsgiError.from_memory(err)
    if out_len > 0:
        var written = c_size_t(0)
        var st = ffi_bridge_render_problem(
            raw,
            c_size_t(Int(alloc.mutable_span().unsafe_ptr())),
            c_size_t(out_len),
            written,
        )
        if st != ASGI_OK:
            raise AsgiError.from_status(st)
    return alloc^


def render_problem_bytes(
    problem: HttpProblem, allocator: RegionAllocator
) raises AsgiError -> AsgiBytes:
    var alloc = render_problem(problem, allocator)
    try:
        return AsgiBytes.from_allocation(allocator, alloc^)
    except err:
        raise AsgiError.from_memory(err)


def render_problem_string(
    problem: HttpProblem, allocator: RegionAllocator
) raises AsgiError -> String:
    var alloc = render_problem(problem, allocator)
    return String(StringSpan(unsafe_from_utf8=alloc.as_span()))


def render_validation_problem(
    status: UInt16,
    title: StaticString,
    entries: Span[CAsgiValidationErrorEntry, _],
    allocator: RegionAllocator,
) raises AsgiError -> RegionAllocation:
    """Serialize an RFC 9457 `ValidationProblem` into `allocator` via `ValidationProblem::write_json`.
    """
    var entries_ptr = c_size_t(0)
    if len(entries) > 0:
        entries_ptr = c_size_t(Int(entries.unsafe_ptr()))
    var raw = CAsgiValidationProblemSpec(
        status,
        UInt16(0),
        UInt16(0),
        UInt16(0),
        CAsgiSlice.from_static(title),
        entries_ptr,
        c_size_t(len(entries)),
    )
    var needed = c_size_t(0)
    var probe = ffi_bridge_render_validation_problem(
        raw, c_size_t(0), c_size_t(0), needed
    )
    if probe != ASGI_OK and probe != ASGI_ERR_MEMORY_TOO_LARGE:
        raise AsgiError.from_status(probe)
    var out_len = Int(needed)
    var alloc: RegionAllocation
    try:
        alloc = allocator.allocate_bytes(out_len, 1)
    except err:
        raise AsgiError.from_memory(err)
    if out_len > 0:
        var written = c_size_t(0)
        var st = ffi_bridge_render_validation_problem(
            raw,
            c_size_t(Int(alloc.mutable_span().unsafe_ptr())),
            c_size_t(out_len),
            written,
        )
        if st != ASGI_OK:
            raise AsgiError.from_status(st)
    return alloc^


def render_validation_problem_bytes(
    status: UInt16,
    title: StaticString,
    entries: Span[CAsgiValidationErrorEntry, _],
    allocator: RegionAllocator,
) raises AsgiError -> AsgiBytes:
    var alloc = render_validation_problem(status, title, entries, allocator)
    try:
        return AsgiBytes.from_allocation(allocator, alloc^)
    except err:
        raise AsgiError.from_memory(err)


def render_validation_problem_string(
    status: UInt16,
    title: StaticString,
    entries: Span[CAsgiValidationErrorEntry, _],
    allocator: RegionAllocator,
) raises AsgiError -> String:
    var alloc = render_validation_problem(status, title, entries, allocator)
    return String(StringSpan(unsafe_from_utf8=alloc.as_span()))
