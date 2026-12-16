"""Zero-vtable `thin` lifecycle event subscribers, predicate filtering, FIFO notification
registry (`MerSubscriberRegistry[R]`), and zero-cost `comptime if` skip helpers for
`@mpkgs/mer` (`mer.events.subscribers`).

Apps that register zero subscribers for a given lifecycle event pay ZERO runtime cost
through `has_configured_subscribers` and `notify_*_if_configured` gated over
`mer.config.introspector.has_active_subscribers_for_event`.
"""

from effect import HasMemory
from effect.core.capture import UnsafeAuditedCapture
from ..config import (
    ACTION_SUBSCRIBER,
    MerActionSpec,
    MerConfigSpec,
    has_active_subscribers_for_event,
    resolve_conflicts,
)
from ..http import MerRequest, MerResponse
from .lifecycle import (
    ApplicationCreatedEvent,
    BeforeRenderEvent,
    BeforeTraversalEvent,
    ContextFoundEvent,
    EVENT_APPLICATION_CREATED,
    EVENT_BEFORE_RENDER,
    EVENT_BEFORE_TRAVERSAL,
    EVENT_CONTEXT_FOUND,
    EVENT_NEW_REQUEST,
    EVENT_NEW_RESPONSE,
    NewRequestEvent,
    NewResponseEvent,
)


# ---------------------------------------------------------------------------
# 1. Zero-Vtable `thin` Subscriber & Predicate Function Types
# ---------------------------------------------------------------------------

comptime AppCreatedSubscriberFn = def(ApplicationCreatedEvent) thin -> None

comptime NewRequestSubscriberFn[R: HasMemory & Deinitable] = def(
    mut NewRequestEvent, mut MerRequest[R]
) thin -> None

comptime BeforeTraversalSubscriberFn[R: HasMemory & Deinitable] = def(
    mut BeforeTraversalEvent, mut MerRequest[R]
) thin -> None

comptime ContextFoundSubscriberFn[R: HasMemory & Deinitable] = def(
    mut ContextFoundEvent, mut MerRequest[R]
) thin -> None

comptime BeforeRenderSubscriberFn = def(mut BeforeRenderEvent) thin -> None

comptime NewResponseSubscriberFn = def(
    NewResponseEvent, mut MerResponse
) thin -> None

# Predicate receiving `(event_kind, subject)` where `subject` is:
# - `EVENT_APPLICATION_CREATED`: `""`
# - `EVENT_NEW_REQUEST`: `event.path`
# - `EVENT_BEFORE_TRAVERSAL`: `event.route_name` (if non-empty) else `event.path`
# - `EVENT_CONTEXT_FOUND`: `event.route_name` (if non-empty) else `event.context_kind`
# - `EVENT_BEFORE_RENDER`: `event.renderer_name`
# - `EVENT_NEW_RESPONSE`: `event.route_name` (if non-empty) else `event.content_type`
comptime SubscriberPredicateFn = def(Int, String) thin -> Bool


# ---------------------------------------------------------------------------
# 2. Internal Typed Subscriber Entries (Zero Vtables, Audited Thin Pointers)
# ---------------------------------------------------------------------------


def _copy_optional_predicate(
    pred: Optional[SubscriberPredicateFn],
) -> Optional[SubscriberPredicateFn]:
    var out: Optional[SubscriberPredicateFn] = None
    if case .some(fn_ptr) = pred:
        out = fn_ptr
    return out^


struct _AppCreatedEntry(Copyable, Movable, UnsafeAuditedCapture):
    var subscriber: AppCreatedSubscriberFn
    var predicate: Optional[SubscriberPredicateFn]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        subscriber: AppCreatedSubscriberFn,
        predicate: Optional[SubscriberPredicateFn] = None,
    ):
        self.subscriber = subscriber
        self.predicate = _copy_optional_predicate(predicate)

    def __init__(out self, *, copy: Self):
        self.subscriber = copy.subscriber
        self.predicate = _copy_optional_predicate(copy.predicate)


struct _NewRequestEntry[R: HasMemory & Deinitable](
    Copyable, Movable, UnsafeAuditedCapture
):
    var subscriber: NewRequestSubscriberFn[Self.R]
    var predicate: Optional[SubscriberPredicateFn]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Thin function addresses only; Self.R is a static role and not stored.
        pass

    def __init__(
        out self,
        subscriber: NewRequestSubscriberFn[Self.R],
        predicate: Optional[SubscriberPredicateFn] = None,
    ):
        self.subscriber = subscriber
        self.predicate = _copy_optional_predicate(predicate)

    def __init__(out self, *, copy: Self):
        self.subscriber = copy.subscriber
        self.predicate = _copy_optional_predicate(copy.predicate)


struct _BeforeTraversalEntry[R: HasMemory & Deinitable](
    Copyable, Movable, UnsafeAuditedCapture
):
    var subscriber: BeforeTraversalSubscriberFn[Self.R]
    var predicate: Optional[SubscriberPredicateFn]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        subscriber: BeforeTraversalSubscriberFn[Self.R],
        predicate: Optional[SubscriberPredicateFn] = None,
    ):
        self.subscriber = subscriber
        self.predicate = _copy_optional_predicate(predicate)

    def __init__(out self, *, copy: Self):
        self.subscriber = copy.subscriber
        self.predicate = _copy_optional_predicate(copy.predicate)


struct _ContextFoundEntry[R: HasMemory & Deinitable](
    Copyable, Movable, UnsafeAuditedCapture
):
    var subscriber: ContextFoundSubscriberFn[Self.R]
    var predicate: Optional[SubscriberPredicateFn]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        subscriber: ContextFoundSubscriberFn[Self.R],
        predicate: Optional[SubscriberPredicateFn] = None,
    ):
        self.subscriber = subscriber
        self.predicate = _copy_optional_predicate(predicate)

    def __init__(out self, *, copy: Self):
        self.subscriber = copy.subscriber
        self.predicate = _copy_optional_predicate(copy.predicate)


struct _BeforeRenderEntry(Copyable, Movable, UnsafeAuditedCapture):
    var subscriber: BeforeRenderSubscriberFn
    var predicate: Optional[SubscriberPredicateFn]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        subscriber: BeforeRenderSubscriberFn,
        predicate: Optional[SubscriberPredicateFn] = None,
    ):
        self.subscriber = subscriber
        self.predicate = _copy_optional_predicate(predicate)

    def __init__(out self, *, copy: Self):
        self.subscriber = copy.subscriber
        self.predicate = _copy_optional_predicate(copy.predicate)


struct _NewResponseEntry(Copyable, Movable, UnsafeAuditedCapture):
    var subscriber: NewResponseSubscriberFn
    var predicate: Optional[SubscriberPredicateFn]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        subscriber: NewResponseSubscriberFn,
        predicate: Optional[SubscriberPredicateFn] = None,
    ):
        self.subscriber = subscriber
        self.predicate = _copy_optional_predicate(predicate)

    def __init__(out self, *, copy: Self):
        self.subscriber = copy.subscriber
        self.predicate = _copy_optional_predicate(copy.predicate)


# ---------------------------------------------------------------------------
# 3. Runtime Lifecycle Subscriber Registry (`MerSubscriberRegistry[R]`)
# ---------------------------------------------------------------------------


struct MerSubscriberRegistry[R: HasMemory & Deinitable](
    Copyable, Movable, UnsafeAuditedCapture
):
    """FIFO registry of zero-vtable `thin` subscribers across all 6 Pyramid lifecycle events.

    Empty by default; supports optional `SubscriberPredicateFn` filters per registration.
    """

    var _app_created: List[_AppCreatedEntry]
    var _new_request: List[_NewRequestEntry[Self.R]]
    var _before_traversal: List[_BeforeTraversalEntry[Self.R]]
    var _context_found: List[_ContextFoundEntry[Self.R]]
    var _before_render: List[_BeforeRenderEntry]
    var _new_response: List[_NewResponseEntry]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Holds only owned lists of stateless thin function pointers.
        pass

    def __init__(out self):
        self._app_created = List[_AppCreatedEntry]()
        self._new_request = List[_NewRequestEntry[Self.R]]()
        self._before_traversal = List[_BeforeTraversalEntry[Self.R]]()
        self._context_found = List[_ContextFoundEntry[Self.R]]()
        self._before_render = List[_BeforeRenderEntry]()
        self._new_response = List[_NewResponseEntry]()

    def __init__(out self, *, copy: Self):
        self._app_created = copy._app_created.copy()
        self._new_request = copy._new_request.copy()
        self._before_traversal = copy._before_traversal.copy()
        self._context_found = copy._context_found.copy()
        self._before_render = copy._before_render.copy()
        self._new_response = copy._new_response.copy()

    # -----------------------------------------------------------------------
    # Registration (FIFO Order)
    # -----------------------------------------------------------------------

    def add_application_created(
        mut self,
        subscriber: AppCreatedSubscriberFn,
        predicate: Optional[SubscriberPredicateFn] = None,
    ):
        """Register an `ApplicationCreatedEvent` subscriber in FIFO order."""
        self._app_created.append(_AppCreatedEntry(subscriber, predicate))

    def add_new_request(
        mut self,
        subscriber: NewRequestSubscriberFn[Self.R],
        predicate: Optional[SubscriberPredicateFn] = None,
    ):
        """Register a `NewRequestEvent` subscriber in FIFO order."""
        self._new_request.append(
            _NewRequestEntry[Self.R](subscriber, predicate)
        )

    def add_before_traversal(
        mut self,
        subscriber: BeforeTraversalSubscriberFn[Self.R],
        predicate: Optional[SubscriberPredicateFn] = None,
    ):
        """Register a `BeforeTraversalEvent` subscriber in FIFO order."""
        self._before_traversal.append(
            _BeforeTraversalEntry[Self.R](subscriber, predicate)
        )

    def add_context_found(
        mut self,
        subscriber: ContextFoundSubscriberFn[Self.R],
        predicate: Optional[SubscriberPredicateFn] = None,
    ):
        """Register a `ContextFoundEvent` subscriber in FIFO order."""
        self._context_found.append(
            _ContextFoundEntry[Self.R](subscriber, predicate)
        )

    def add_before_render(
        mut self,
        subscriber: BeforeRenderSubscriberFn,
        predicate: Optional[SubscriberPredicateFn] = None,
    ):
        """Register a `BeforeRenderEvent` subscriber in FIFO order."""
        self._before_render.append(_BeforeRenderEntry(subscriber, predicate))

    def add_new_response(
        mut self,
        subscriber: NewResponseSubscriberFn,
        predicate: Optional[SubscriberPredicateFn] = None,
    ):
        """Register a `NewResponseEvent` subscriber in FIFO order."""
        self._new_response.append(_NewResponseEntry(subscriber, predicate))

    # -----------------------------------------------------------------------
    # Inspection & Maintenance
    # -----------------------------------------------------------------------

    def subscriber_count(self, event_kind: Int) -> Int:
        """Return the number of registered subscribers for `event_kind`."""
        if event_kind == EVENT_APPLICATION_CREATED:
            return len(self._app_created)
        if event_kind == EVENT_NEW_REQUEST:
            return len(self._new_request)
        if event_kind == EVENT_BEFORE_TRAVERSAL:
            return len(self._before_traversal)
        if event_kind == EVENT_CONTEXT_FOUND:
            return len(self._context_found)
        if event_kind == EVENT_BEFORE_RENDER:
            return len(self._before_render)
        if event_kind == EVENT_NEW_RESPONSE:
            return len(self._new_response)
        return 0

    def total_subscriber_count(self) -> Int:
        """Return total number of registered subscribers across all 6 lifecycle events.
        """
        return (
            len(self._app_created)
            + len(self._new_request)
            + len(self._before_traversal)
            + len(self._context_found)
            + len(self._before_render)
            + len(self._new_response)
        )

    def has_subscribers(self, event_kind: Int) -> Bool:
        return self.subscriber_count(event_kind) > 0

    def is_empty(self) -> Bool:
        return self.total_subscriber_count() == 0

    def clear(mut self):
        """Remove all registered subscribers across every lifecycle event."""
        self._app_created = List[_AppCreatedEntry]()
        self._new_request = List[_NewRequestEntry[Self.R]]()
        self._before_traversal = List[_BeforeTraversalEntry[Self.R]]()
        self._context_found = List[_ContextFoundEntry[Self.R]]()
        self._before_render = List[_BeforeRenderEntry]()
        self._new_response = List[_NewResponseEntry]()

    # -----------------------------------------------------------------------
    # FIFO Event Dispatch (`notify_*`)
    # -----------------------------------------------------------------------

    def notify_application_created(self, event: ApplicationCreatedEvent):
        """Invoke matching `ApplicationCreatedEvent` subscribers in FIFO registration order.
        """
        for i in range(len(self._app_created)):
            ref entry = self._app_created[i]
            if case .some(pred) = entry.predicate:
                if not pred(EVENT_APPLICATION_CREATED, String("")):
                    continue
            entry.subscriber(event)

    def notify_new_request(
        self, mut event: NewRequestEvent, mut req: MerRequest[Self.R]
    ):
        """Invoke matching `NewRequestEvent` subscribers in FIFO registration order.
        """
        for i in range(len(self._new_request)):
            ref entry = self._new_request[i]
            if case .some(pred) = entry.predicate:
                if not pred(EVENT_NEW_REQUEST, event.path):
                    continue
            entry.subscriber(event, req)

    def notify_before_traversal(
        self, mut event: BeforeTraversalEvent, mut req: MerRequest[Self.R]
    ):
        """Invoke matching `BeforeTraversalEvent` subscribers in FIFO registration order.
        """
        for i in range(len(self._before_traversal)):
            ref entry = self._before_traversal[i]
            if case .some(pred) = entry.predicate:
                var subject = (
                    event.route_name.copy() if event.route_name.byte_length()
                    > 0 else event.path.copy()
                )
                if not pred(EVENT_BEFORE_TRAVERSAL, subject):
                    continue
            entry.subscriber(event, req)

    def notify_context_found(
        self, mut event: ContextFoundEvent, mut req: MerRequest[Self.R]
    ):
        """Invoke matching `ContextFoundEvent` subscribers in FIFO registration order.
        """
        for i in range(len(self._context_found)):
            ref entry = self._context_found[i]
            if case .some(pred) = entry.predicate:
                var subject = (
                    event.route_name.copy() if event.route_name.byte_length()
                    > 0 else event.context_kind.copy()
                )
                if not pred(EVENT_CONTEXT_FOUND, subject):
                    continue
            entry.subscriber(event, req)

    def notify_before_render(self, mut event: BeforeRenderEvent):
        """Invoke matching `BeforeRenderEvent` subscribers in FIFO registration order.
        """
        for i in range(len(self._before_render)):
            ref entry = self._before_render[i]
            if case .some(pred) = entry.predicate:
                if not pred(EVENT_BEFORE_RENDER, event.renderer_name):
                    continue
            entry.subscriber(event)

    def notify_new_response(
        self, event: NewResponseEvent, mut resp: MerResponse
    ):
        """Invoke matching `NewResponseEvent` subscribers in FIFO registration order.
        """
        for i in range(len(self._new_response)):
            ref entry = self._new_response[i]
            if case .some(pred) = entry.predicate:
                var subject = (
                    event.route_name.copy() if event.route_name.byte_length()
                    > 0 else event.content_type.copy()
                )
                if not pred(EVENT_NEW_RESPONSE, subject):
                    continue
            entry.subscriber(event, resp)


# ---------------------------------------------------------------------------
# 4. Zero-Cost Compile-Time Skip Helpers Over `Cfg: MerConfigSpec`
# ---------------------------------------------------------------------------


def has_configured_subscribers[
    Cfg: MerConfigSpec,
    EventKind: Int,
]() -> Bool:
    """Compile-time query delegating directly to `has_active_subscribers_for_event`.
    """
    return has_active_subscribers_for_event[Cfg.ActionsType, EventKind]()


def configured_subscriber_count[
    Cfg: MerConfigSpec,
    EventKind: Int,
]() -> Int:
    """Return the exact compile-time count of active configured subscribers for `EventKind`.
    """
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime resolved = resolve_conflicts[Cfg.ActionsType]()
    var count = 0
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_SUBSCRIBER and flat[
            i
        ].Flags == UInt32(EventKind):
            comptime if resolved.is_active(i):
                count += 1
    return count


def notify_application_created_if_configured[
    Cfg: MerConfigSpec,
    R: HasMemory & Deinitable,
](registry: MerSubscriberRegistry[R], event: ApplicationCreatedEvent):
    """Notify `ApplicationCreated` subscribers only if `Cfg` declared at least one (0 runtime cost otherwise).
    """
    comptime if has_active_subscribers_for_event[
        Cfg.ActionsType, EVENT_APPLICATION_CREATED
    ]():
        registry.notify_application_created(event)


def notify_new_request_if_configured[
    Cfg: MerConfigSpec,
    R: HasMemory & Deinitable,
](
    registry: MerSubscriberRegistry[R],
    mut event: NewRequestEvent,
    mut req: MerRequest[R],
):
    """Notify `NewRequest` subscribers only if `Cfg` declared at least one (0 runtime cost otherwise).
    """
    comptime if has_active_subscribers_for_event[
        Cfg.ActionsType, EVENT_NEW_REQUEST
    ]():
        registry.notify_new_request(event, req)


def notify_before_traversal_if_configured[
    Cfg: MerConfigSpec,
    R: HasMemory & Deinitable,
](
    registry: MerSubscriberRegistry[R],
    mut event: BeforeTraversalEvent,
    mut req: MerRequest[R],
):
    """Notify `BeforeTraversal` subscribers only if `Cfg` declared at least one (0 runtime cost otherwise).
    """
    comptime if has_active_subscribers_for_event[
        Cfg.ActionsType, EVENT_BEFORE_TRAVERSAL
    ]():
        registry.notify_before_traversal(event, req)


def notify_context_found_if_configured[
    Cfg: MerConfigSpec,
    R: HasMemory & Deinitable,
](
    registry: MerSubscriberRegistry[R],
    mut event: ContextFoundEvent,
    mut req: MerRequest[R],
):
    """Notify `ContextFound` subscribers only if `Cfg` declared at least one (0 runtime cost otherwise).
    """
    comptime if has_active_subscribers_for_event[
        Cfg.ActionsType, EVENT_CONTEXT_FOUND
    ]():
        registry.notify_context_found(event, req)


def notify_before_render_if_configured[
    Cfg: MerConfigSpec,
    R: HasMemory & Deinitable,
](registry: MerSubscriberRegistry[R], mut event: BeforeRenderEvent):
    """Notify `BeforeRender` subscribers only if `Cfg` declared at least one (0 runtime cost otherwise).
    """
    comptime if has_active_subscribers_for_event[
        Cfg.ActionsType, EVENT_BEFORE_RENDER
    ]():
        registry.notify_before_render(event)


def notify_new_response_if_configured[
    Cfg: MerConfigSpec,
    R: HasMemory & Deinitable,
](
    registry: MerSubscriberRegistry[R],
    event: NewResponseEvent,
    mut resp: MerResponse,
):
    """Notify `NewResponse` subscribers only if `Cfg` declared at least one (0 runtime cost otherwise).
    """
    comptime if has_active_subscribers_for_event[
        Cfg.ActionsType, EVENT_NEW_RESPONSE
    ]():
        registry.notify_new_response(event, resp)
