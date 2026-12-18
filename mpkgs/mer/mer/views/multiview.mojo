"""Pyramid `MultiView` specificity dispatch and RFC 9110 `Accept` content negotiation
for `@mpkgs/mer` (`mer.views.multiview`).

Maintains deterministic Pyramid candidate ordering by `(predicate_order, registration_order)`:
- Filters by `(route_name, context_kind, view_name)` with real `ContextType` resolution
  (never hardcoding `"*"` when a concrete `ContextType` is registered!) and optional
  custom `PredType` (`ViewPredicate`) filtering.
- Tracks aggregated `allow_mask` across all method-mismatched candidates to emit exact
  RFC 9110 `405 Method Not Allowed` with `Allow` header (including `HEAD`-to-`GET` fallback).
- Delegates 100% of `Accept` / `Accept-Language` content negotiation directly to Phase 0A
  `asgi.negotiation.{MediaOffer, negotiate_accept, negotiate_accept_headers}` using consumer
  `req.payload_allocator()` staging — emitting `406 Not Acceptable` when no offer matches
  and no wildcard fallback view exists.
"""

from std.collections.string import StringSpan
from std.reflection import reflect
from std.sys import align_of, size_of
from effect import MemoryError, RegionAllocation
from effect.core.capture import UnsafeAuditedCapture
from asgi import (
    ASGI_METHOD_ALL_STANDARD_MASK,
    AsgiError,
    CAsgiMediaOffer,
    MediaOffer,
)
from ..config import (
    ACTION_VIEW,
    AnyContext,
    MerActionSpec,
    MerConfigSpec,
    resolve_conflicts,
    validate_committed_config,
)
from ..http import HttpError, MerRequest
from ..routing import (
    effective_route_method_mask,
    format_allow_header,
    method_to_bit,
)
from .predicates import (
    MAX_PREDICATE_ORDER,
    PRED_BIT_ACCEPT,
    PRED_BIT_METHOD,
    PRED_BIT_ROUTE,
    compute_predicate_order_from_mask,
    negotiate_request_accept,
    predicate_bit_mask,
)


# ---------------------------------------------------------------------------
# 0. Context Kind Name Resolution (`MerNamedContext` + `get_type_name`)
# ---------------------------------------------------------------------------


trait MerNamedContext:
    """Optional trait for traversal context types supplying an explicit short kind name."""

    @staticmethod
    def context_kind_name() -> StaticString:
        ...


def mer_context_kind_name[T: AnyType]() -> String:
    """Resolve `ContextType` from `ViewAction` into its canonical Pyramid context kind string."""
    comptime if T == AnyContext:
        return String("*")
    elif conforms_to(T, MerNamedContext):
        return String(T.context_kind_name())
    else:
        return String(reflect[T].base_name())


def _unqualified_type_tail(name: String) -> String:
    var b = name.as_bytes()
    var last_dot = -1
    for i in range(len(b)):
        if b[i] == UInt8(ord(".")):
            last_dot = i
    if last_dot < 0:
        return name.copy()
    return String(StringSpan(unsafe_from_utf8=b[last_dot + 1 :]))


def context_kind_matches(registered: String, actual: String) -> Bool:
    """Return True iff `registered` context kind matches `actual` (`"*"` is wildcard,
    and qualified `mod.Type` matches unqualified `Type`).
    """
    if registered.byte_length() == 0 or registered == "*":
        return True
    if registered == actual:
        return True
    return _unqualified_type_tail(registered) == _unqualified_type_tail(actual)


# ---------------------------------------------------------------------------
# 1. View Candidate Descriptor (`MerViewCandidate`)
# ---------------------------------------------------------------------------


struct MerViewCandidate(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Registered view candidate managed by `MerMultiView` in Pyramid specificity order.
    """

    var view_id: Int
    var action_index: Int
    var route_name: String
    var context_kind: String
    var view_name: String
    var method_mask: UInt32
    var accept: String
    var predicate_order: Int
    var registration_order: Int
    var renderer: String
    var permission: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        view_id: Int,
        route_name: String = String(""),
        context_kind: String = String("*"),
        view_name: String = String(""),
        method_mask: UInt32 = ASGI_METHOD_ALL_STANDARD_MASK,
        accept: String = String(""),
        predicate_order: Int = MAX_PREDICATE_ORDER,
        registration_order: Int = 0,
        renderer: String = String(""),
        permission: String = String(""),
        action_index: Int = -1,
    ):
        self.view_id = view_id
        self.action_index = action_index
        self.route_name = route_name.copy()
        self.context_kind = context_kind.copy()
        self.view_name = view_name.copy()
        self.method_mask = method_mask
        self.accept = accept.copy()
        self.predicate_order = predicate_order
        self.registration_order = registration_order
        self.renderer = renderer.copy()
        self.permission = permission.copy()

    def __init__(out self, *, copy: Self):
        self.view_id = copy.view_id
        self.action_index = copy.action_index
        self.route_name = copy.route_name.copy()
        self.context_kind = copy.context_kind.copy()
        self.view_name = copy.view_name.copy()
        self.method_mask = copy.method_mask
        self.accept = copy.accept.copy()
        self.predicate_order = copy.predicate_order
        self.registration_order = copy.registration_order
        self.renderer = copy.renderer.copy()
        self.permission = copy.permission.copy()

    def matches_triad(
        self, route_name: String, context_kind: String, view_name: String
    ) -> Bool:
        """Return True iff this candidate matches `(route_name, context_kind, view_name)`.
        """
        if self.route_name.byte_length() > 0 and self.route_name != route_name:
            return False
        if not context_kind_matches(self.context_kind, context_kind):
            return False
        return self.view_name == view_name

    def sorts_before(self, other: Self) -> Bool:
        """Exact Pyramid MultiView ordering: `(predicate_order, registration_order)` ascending.
        """
        if self.predicate_order != other.predicate_order:
            return self.predicate_order < other.predicate_order
        return self.registration_order < other.registration_order

    def __eq__(self, other: Self) -> Bool:
        return (
            self.view_id == other.view_id
            and self.action_index == other.action_index
            and self.route_name == other.route_name
            and self.context_kind == other.context_kind
            and self.view_name == other.view_name
            and self.method_mask == other.method_mask
            and self.accept == other.accept
            and self.predicate_order == other.predicate_order
            and self.registration_order == other.registration_order
            and self.renderer == other.renderer
            and self.permission == other.permission
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "MerViewCandidate(id=",
            self.view_id,
            ", route=",
            self.route_name,
            ", context=",
            self.context_kind,
            ", view=",
            self.view_name,
            ", order=",
            self.predicate_order,
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


# ---------------------------------------------------------------------------
# 2. MultiView Selection Result (`MerMultiViewSelection`)
# ---------------------------------------------------------------------------


struct MerMultiViewSelection(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Outcome of `MerMultiView.select_view`: selected view ID, negotiated media type, or
    exact HTTP `404` / `405` (+ `allow_mask`) / `406` rejection status.
    """

    var matched: Bool
    var view_id: Int
    var action_index: Int
    var selected_media_type: String
    var status_code: UInt16
    var allow_mask: UInt32

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        matched: Bool,
        view_id: Int,
        selected_media_type: String,
        status_code: UInt16,
        allow_mask: UInt32,
        action_index: Int = -1,
    ):
        self.matched = matched
        self.view_id = view_id
        self.action_index = action_index
        self.selected_media_type = selected_media_type.copy()
        self.status_code = status_code
        self.allow_mask = allow_mask

    def __init__(out self, *, copy: Self):
        self.matched = copy.matched
        self.view_id = copy.view_id
        self.action_index = copy.action_index
        self.selected_media_type = copy.selected_media_type.copy()
        self.status_code = copy.status_code
        self.allow_mask = copy.allow_mask

    @staticmethod
    def hit(
        view_id: Int,
        selected_media_type: String = String(""),
        action_index: Int = -1,
    ) -> Self:
        return Self(
            True,
            view_id,
            selected_media_type,
            UInt16(200),
            UInt32(0),
            action_index,
        )

    @staticmethod
    def not_found() -> Self:
        return Self(False, -1, String(""), UInt16(404), UInt32(0), -1)

    @staticmethod
    def method_not_allowed(allow_mask: UInt32) -> Self:
        return Self(False, -1, String(""), UInt16(405), allow_mask, -1)

    @staticmethod
    def not_acceptable() -> Self:
        return Self(False, -1, String(""), UInt16(406), UInt32(0), -1)

    def allow_header(self) -> String:
        """Format `self.allow_mask` as a canonical RFC 9110 `Allow` header value.
        """
        return format_allow_header(self.allow_mask)

    def to_http_error(self) -> HttpError:
        """Convert an unmatched selection into its exact RFC 9110 `HttpError` (`404`/`405`/`406`).
        """
        if self.status_code == UInt16(405):
            return HttpError.method_not_allowed(allow=self.allow_header())
        if self.status_code == UInt16(406):
            return HttpError.not_acceptable()
        return HttpError.not_found()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.matched == other.matched
            and self.view_id == other.view_id
            and self.action_index == other.action_index
            and self.selected_media_type == other.selected_media_type
            and self.status_code == other.status_code
            and self.allow_mask == other.allow_mask
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "MerMultiViewSelection(matched=",
            self.matched,
            ", view_id=",
            self.view_id,
            ", media=",
            self.selected_media_type,
            ", status=",
            self.status_code,
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


# ---------------------------------------------------------------------------
# 3. Pyramid `MerMultiView` Dispatcher
# ---------------------------------------------------------------------------


struct MerMultiView(Movable, UnsafeAuditedCapture):
    """Deterministic Pyramid MultiView registry & selector with RFC 9110 `Accept` negotiation.
    """

    var candidates: List[MerViewCandidate]
    var _next_registration_order: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        MerViewCandidate.audit_capture()

    def __init__(out self):
        self.candidates = List[MerViewCandidate]()
        self._next_registration_order = 0

    def _insert_sorted(mut self, var candidate: MerViewCandidate):
        """Insert `candidate` maintaining deterministic `(predicate_order, registration_order)` sort.
        """
        var n = len(self.candidates)
        var insert_pos = n
        for i in range(n):
            if candidate.sorts_before(self.candidates[i]):
                insert_pos = i
                break
        if insert_pos == n:
            self.candidates.append(candidate^)
            return
        var next_list = List[MerViewCandidate](capacity=n + 1)
        for i in range(insert_pos):
            next_list.append(self.candidates[i].copy())
        next_list.append(candidate^)
        for i in range(insert_pos, n):
            next_list.append(self.candidates[i].copy())
        self.candidates = next_list^

    def register(mut self, var candidate: MerViewCandidate):
        """Register `candidate` assigning the next monotonic `registration_order`.
        """
        candidate.registration_order = self._next_registration_order
        self._next_registration_order += 1
        self._insert_sorted(candidate^)

    def register_with_order(mut self, var candidate: MerViewCandidate):
        """Register `candidate` preserving its caller-assigned `registration_order`.
        """
        if candidate.registration_order >= self._next_registration_order:
            self._next_registration_order = candidate.registration_order + 1
        self._insert_sorted(candidate^)

    def add_candidate(
        mut self,
        view_id: Int,
        route_name: String = String(""),
        context_kind: String = String("*"),
        view_name: String = String(""),
        method_mask: UInt32 = ASGI_METHOD_ALL_STANDARD_MASK,
        accept: String = String(""),
        predicate_order: Int = MAX_PREDICATE_ORDER,
        renderer: String = String(""),
        permission: String = String(""),
        action_index: Int = -1,
    ):
        """Construct and register a `MerViewCandidate` in sorted specificity order.
        """
        self.register(
            MerViewCandidate(
                view_id=view_id,
                route_name=route_name,
                context_kind=context_kind,
                view_name=view_name,
                method_mask=method_mask,
                accept=accept,
                predicate_order=predicate_order,
                renderer=renderer,
                permission=permission,
                action_index=action_index,
            )
        )

    @staticmethod
    def from_config[Cfg: MerConfigSpec]() -> Self:
        """Populate a `MerMultiView` from all active `ACTION_VIEW` actions in a validated `MerConfigSpec`
        with real `ContextType` resolution and exact action indices.
        """
        validate_committed_config[Cfg.ActionsType, Cfg.ExtensionsMask]()
        comptime flat = TypeList[
            Trait=MerActionSpec, Cfg.ActionsType.flat_types()
        ]()
        comptime resolved = resolve_conflicts[Cfg.ActionsType]()
        var mv = Self()
        var next_id = 0
        comptime for i in range(len(flat)):
            comptime if flat[i].Kind == ACTION_VIEW:
                comptime if resolved.is_active(i):
                    var rname = String(flat[i].RouteName)
                    var vname = String(flat[i].ViewName)
                    var accept_str = String(flat[i].Accept)
                    var mmask = flat[i].MethodMask
                    var ctx_kind = mer_context_kind_name[flat[i].ContextType]()
                    var order: Int
                    if flat[i].PredicateWeight > 0:
                        order = flat[i].PredicateWeight
                    else:
                        var bitmask = UInt32(0)
                        if rname.byte_length() > 0:
                            bitmask |= predicate_bit_mask(PRED_BIT_ROUTE)
                        if mmask != ASGI_METHOD_ALL_STANDARD_MASK:
                            bitmask |= predicate_bit_mask(PRED_BIT_METHOD)
                        if accept_str.byte_length() > 0:
                            bitmask |= predicate_bit_mask(PRED_BIT_ACCEPT)
                        order = compute_predicate_order_from_mask(bitmask)
                    mv.add_candidate(
                        view_id=next_id,
                        route_name=rname,
                        context_kind=ctx_kind,
                        view_name=vname,
                        method_mask=mmask,
                        accept=accept_str,
                        predicate_order=order,
                        renderer=String(flat[i].RendererName),
                        permission=String(flat[i].Permission),
                        action_index=i,
                    )
                    next_id += 1
        return mv^

    def candidate_count(self) -> Int:
        return len(self.candidates)

    def candidate_at(self, idx: Int) -> Optional[MerViewCandidate]:
        if idx < 0 or idx >= len(self.candidates):
            return None
        return self.candidates[idx].copy()

    def select_view_filtered[
        filter_fn: def(Int, MerRequest) thin -> Bool
    ](
        self,
        req: MerRequest,
        route_name: String,
        context_kind: String,
        view_name: String,
    ) raises AsgiError -> MerMultiViewSelection:
        """Select the winning view candidate, filtering custom `PredType` via `filter_fn(action_index, req)`."""
        var triad_indices = List[Int]()
        for i in range(len(self.candidates)):
            if self.candidates[i].matches_triad(
                route_name, context_kind, view_name
            ):
                if filter_fn(self.candidates[i].action_index, req):
                    triad_indices.append(i)

        if len(triad_indices) == 0:
            return MerMultiViewSelection.not_found()

        var req_bit = method_to_bit(req.method())
        var allowed_mask = UInt32(0)
        var accept_indices = List[Int]()
        var fallback_indices = List[Int]()

        for k in range(len(triad_indices)):
            var idx = triad_indices[k]
            ref cand = self.candidates[idx]
            var eff_mask = effective_route_method_mask(cand.method_mask)
            allowed_mask |= eff_mask
            if req_bit != UInt32(0) and (eff_mask & req_bit) != UInt32(0):
                if cand.accept.byte_length() > 0:
                    accept_indices.append(idx)
                else:
                    fallback_indices.append(idx)

        if len(accept_indices) == 0 and len(fallback_indices) == 0:
            return MerMultiViewSelection.method_not_allowed(allowed_mask)

        if len(accept_indices) == 0:
            ref winner = self.candidates[fallback_indices[0]]
            return MerMultiViewSelection.hit(
                winner.view_id, String(""), winner.action_index
            )

        # Stage `CAsgiMediaOffer` alternatives inside consumer `req.payload_allocator()`
        # and delegate 100% of RFC 9110 q-value/specificity negotiation to `asgi.negotiation`.
        var offer_count = len(accept_indices)
        comptime OFFER_SIZE = size_of[CAsgiMediaOffer]()
        comptime OFFER_ALIGN = align_of[CAsgiMediaOffer]()
        if offer_count > Int.max // OFFER_SIZE:
            raise AsgiError.from_memory(
                MemoryError(MemoryError.ArithmeticOverflow)
            )
        var offers_alloc: RegionAllocation
        try:
            offers_alloc = req.payload_allocator().allocate_bytes(
                offer_count * OFFER_SIZE, OFFER_ALIGN
            )
        except mem_err:
            raise AsgiError.from_memory(mem_err)

        var empty_lang = StaticString("").as_bytes()
        var mut_ptr = (
            offers_alloc.mutable_span()
            .unsafe_ptr()
            .unsafe_bitcast[CAsgiMediaOffer]()
        )
        for i in range(offer_count):
            ref cand = self.candidates[accept_indices[i]]
            mut_ptr.unsafe_offset(i).unsafe_write(
                MediaOffer.from_spans(cand.accept.as_bytes(), empty_lang)
            )

        var ro_ptr = (
            offers_alloc.as_span()
            .unsafe_ptr()
            .unsafe_bitcast[CAsgiMediaOffer]()
        )
        var offers_span = Span(unsafe_ptr=ro_ptr, length=offer_count)
        var selected_opt = negotiate_request_accept(req, offers_span)
        _ = offers_alloc^
        _ = len(self.candidates)

        if case .some(offer_idx) = selected_opt:
            ref winner = self.candidates[accept_indices[offer_idx]]
            return MerMultiViewSelection.hit(
                winner.view_id, winner.accept.copy(), winner.action_index
            )

        if len(fallback_indices) > 0:
            ref fallback = self.candidates[fallback_indices[0]]
            return MerMultiViewSelection.hit(
                fallback.view_id, String(""), fallback.action_index
            )

        return MerMultiViewSelection.not_acceptable()

    def select_view(
        self,
        req: MerRequest,
        route_name: String,
        context_kind: String,
        view_name: String,
    ) raises AsgiError -> MerMultiViewSelection:
        """Select the winning view candidate for `(route_name, context_kind, view_name)`."""
        return self.select_view_filtered[_accept_all_candidates](
            req, route_name, context_kind, view_name
        )


def _accept_all_candidates(action_index: Int, req: MerRequest) -> Bool:
    _ = action_index
    _ = req.is_live()
    return True
