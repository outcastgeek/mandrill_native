"""Pyramid `2.2.dev0` lifecycle event kinds, renderer globals map (`MerRenderGlobals`),
and all 6 typed lifecycle event payloads for `@mpkgs/mer` (`mer.events.lifecycle`).

Mirrors `pyramid.events`:
- `ApplicationCreatedEvent` (`EVENT_APPLICATION_CREATED = 1`)
- `NewRequestEvent` (`EVENT_NEW_REQUEST = 2`)
- `BeforeTraversalEvent` (`EVENT_BEFORE_TRAVERSAL = 3`)
- `ContextFoundEvent` / `AfterTraversalEvent` (`EVENT_CONTEXT_FOUND = 4`)
- `BeforeRenderEvent` (`EVENT_BEFORE_RENDER = 5`) with mutable `globals: MerRenderGlobals`
- `NewResponseEvent` (`EVENT_NEW_RESPONSE = 6`)
"""

from effect import HasMemory
from effect.core.capture import UnsafeAuditedCapture
from ..config import MerConfigSpec, MerIntrospector
from ..http import MerRequest, MerResponse


# ---------------------------------------------------------------------------
# 1. Pyramid Lifecycle Event Kind Constants & Introspection Helpers
# ---------------------------------------------------------------------------

comptime EVENT_APPLICATION_CREATED: Int = 1
comptime EVENT_NEW_REQUEST: Int = 2
comptime EVENT_BEFORE_TRAVERSAL: Int = 3
comptime EVENT_CONTEXT_FOUND: Int = 4
comptime EVENT_BEFORE_RENDER: Int = 5
comptime EVENT_NEW_RESPONSE: Int = 6

# Pyramid 1.0+ backwards-compatibility alias (`pyramid.events.AfterTraversal`).
comptime EVENT_AFTER_TRAVERSAL: Int = EVENT_CONTEXT_FOUND


def event_kind_name(kind: Int) -> StaticString:
    """Return the canonical Pyramid event name for `kind`, or `"Unknown"`."""
    if kind == EVENT_APPLICATION_CREATED:
        return StaticString("ApplicationCreated")
    if kind == EVENT_NEW_REQUEST:
        return StaticString("NewRequest")
    if kind == EVENT_BEFORE_TRAVERSAL:
        return StaticString("BeforeTraversal")
    if kind == EVENT_CONTEXT_FOUND:
        return StaticString("ContextFound")
    if kind == EVENT_BEFORE_RENDER:
        return StaticString("BeforeRender")
    if kind == EVENT_NEW_RESPONSE:
        return StaticString("NewResponse")
    return StaticString("Unknown")


def is_valid_event_kind(kind: Int) -> Bool:
    """Return True iff `kind` is one of the 6 standard Pyramid lifecycle event kinds.
    """
    return kind >= EVENT_APPLICATION_CREATED and kind <= EVENT_NEW_RESPONSE


def _string_list_eq(a: List[String], b: List[String]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


# ---------------------------------------------------------------------------
# 2. Renderer Globals Map (`MerRenderGlobalEntry` & `MerRenderGlobals`)
# ---------------------------------------------------------------------------


struct MerRenderGlobalEntry(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Owned `(key, value)` entry stored inside `MerRenderGlobals`."""

    var key: String
    var value: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, key: String, value: String):
        self.key = key.copy()
        self.value = value.copy()

    def __init__(out self, *, copy: Self):
        self.key = copy.key.copy()
        self.value = copy.value.copy()

    @staticmethod
    def from_static(key: StaticString, value: StaticString) -> Self:
        return Self(String(key), String(value))

    def __eq__(self, other: Self) -> Bool:
        return self.key == other.key and self.value == other.value

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.key, "=", self.value)

    def write_repr_to(self, mut writer: Some[Writer]):
        writer.write(
            "MerRenderGlobalEntry(key=", self.key, ", value=", self.value, ")"
        )


struct MerRenderGlobals(
    Copyable, Equatable, Movable, Sized, UnsafeAuditedCapture, Writable
):
    """Typed key-value renderer globals map mutated by `BeforeRender` subscribers.

    Preserves deterministic insertion order and mirrors Pyramid's `BeforeRender`
    dictionary semantics (`set` overwrites existing keys in place; `set_if_absent`
    guards against clobbering keys injected by earlier subscribers).
    """

    var _entries: List[MerRenderGlobalEntry]

    @staticmethod
    @inline(.always)
    def audit_capture():
        MerRenderGlobalEntry.audit_capture()

    def __init__(out self):
        self._entries = List[MerRenderGlobalEntry]()

    def __init__(out self, *, copy: Self):
        self._entries = copy._entries.copy()

    def set(mut self, key: String, value: String):
        """Insert `(key, value)` or overwrite the existing entry for `key` in place.
        """
        for i in range(len(self._entries)):
            if self._entries[i].key == key:
                self._entries[i].value = value.copy()
                return
        self._entries.append(MerRenderGlobalEntry(key, value))

    def set_if_absent(mut self, key: String, value: String) -> Bool:
        """Insert `(key, value)` only if `key` is not already present; return True if inserted.
        """
        if self.contains(key):
            return False
        self._entries.append(MerRenderGlobalEntry(key, value))
        return True

    def get(self, key: String) -> Optional[String]:
        """Look up the value bound to `key`, or `None` if absent."""
        for i in range(len(self._entries)):
            if self._entries[i].key == key:
                return self._entries[i].value.copy()
        return None

    def contains(self, key: String) -> Bool:
        """Return True iff `key` is present in the renderer globals map."""
        for i in range(len(self._entries)):
            if self._entries[i].key == key:
                return True
        return False

    def remove(mut self, key: String) -> Bool:
        """Remove `key` preserving order of remaining entries; return True iff removed.
        """
        var removed = False
        var kept = List[MerRenderGlobalEntry]()
        for i in range(len(self._entries)):
            if self._entries[i].key == key:
                removed = True
            else:
                kept.append(self._entries[i].copy())
        if removed:
            self._entries = kept^
        return removed

    def pop(mut self, key: String) -> Optional[String]:
        """Remove and return the value associated with `key`, or `None` if absent.
        """
        var popped: Optional[String] = None
        var kept = List[MerRenderGlobalEntry]()
        for i in range(len(self._entries)):
            if self._entries[i].key == key and not Bool(popped):
                popped = self._entries[i].value.copy()
            else:
                kept.append(self._entries[i].copy())
        if popped:
            self._entries = kept^
        return popped^

    def clear(mut self):
        """Remove all entries from the renderer globals map."""
        self._entries = List[MerRenderGlobalEntry]()

    def len(self) -> Int:
        """Return the number of entries currently stored."""
        return len(self._entries)

    def __len__(self) -> Int:
        return len(self._entries)

    def is_empty(self) -> Bool:
        return len(self._entries) == 0

    def entry_at(self, index: Int) -> Optional[MerRenderGlobalEntry]:
        """Return a copy of the entry at `index`, or `None` when out of bounds.
        """
        if index < 0 or index >= len(self._entries):
            return None
        return self._entries[index].copy()

    def __eq__(self, other: Self) -> Bool:
        if len(self._entries) != len(other._entries):
            return False
        for i in range(len(self._entries)):
            if self._entries[i] != other._entries[i]:
                return False
        return True

    def write_to(self, mut writer: Some[Writer]):
        writer.write("MerRenderGlobals(")
        for i in range(len(self._entries)):
            if i > 0:
                writer.write(", ")
            self._entries[i].write_to(writer)
        writer.write(")")

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


# ---------------------------------------------------------------------------
# 3. Pyramid Lifecycle Event Structs (All 6 Standard Events)
# ---------------------------------------------------------------------------


struct ApplicationCreatedEvent(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Emitted once when a committed `@mpkgs/mer` application is constructed
    (mirrors `pyramid.events.ApplicationCreated`).
    """

    comptime EventKind: Int = EVENT_APPLICATION_CREATED

    var route_count: Int
    var view_count: Int
    var tween_count: Int
    var enabled_extensions_mask: UInt32

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        route_count: Int = 0,
        view_count: Int = 0,
        tween_count: Int = 0,
        enabled_extensions_mask: UInt32 = UInt32(0),
    ):
        self.route_count = route_count
        self.view_count = view_count
        self.tween_count = tween_count
        self.enabled_extensions_mask = enabled_extensions_mask

    def __init__(out self, *, copy: Self):
        self.route_count = copy.route_count
        self.view_count = copy.view_count
        self.tween_count = copy.tween_count
        self.enabled_extensions_mask = copy.enabled_extensions_mask

    @staticmethod
    def from_config[Cfg: MerConfigSpec]() -> Self:
        """Build an `ApplicationCreatedEvent` directly from a `MerConfigSpec` at compile time.
        """
        comptime Intro = MerIntrospector[Cfg.ActionsType, Cfg.ExtensionsMask]
        return Self(
            route_count=Intro.route_count(),
            view_count=Intro.view_count(),
            tween_count=Intro.tween_count(),
            enabled_extensions_mask=Cfg.ExtensionsMask,
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.route_count == other.route_count
            and self.view_count == other.view_count
            and self.tween_count == other.tween_count
            and self.enabled_extensions_mask == other.enabled_extensions_mask
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "ApplicationCreatedEvent(routes=",
            self.route_count,
            ", views=",
            self.view_count,
            ", tweens=",
            self.tween_count,
            ", extensions=",
            self.enabled_extensions_mask,
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


struct NewRequestEvent(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Emitted when `@mpkgs/mer` begins processing a new request
    (mirrors `pyramid.events.NewRequest`).
    """

    comptime EventKind: Int = EVENT_NEW_REQUEST

    var method: String
    var path: String
    var query_string: String
    var host: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        method: String = String(""),
        path: String = String(""),
        query_string: String = String(""),
        host: String = String(""),
    ):
        self.method = method.copy()
        self.path = path.copy()
        self.query_string = query_string.copy()
        self.host = host.copy()

    def __init__(out self, *, copy: Self):
        self.method = copy.method.copy()
        self.path = copy.path.copy()
        self.query_string = copy.query_string.copy()
        self.host = copy.host.copy()

    @staticmethod
    def from_request[R: HasMemory & Deinitable](req: MerRequest[R]) -> Self:
        """Build a `NewRequestEvent` snapshot from `req`."""
        return Self(
            method=req.method(),
            path=req.path(),
            query_string=req.query_string(),
            host=req.host(),
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.method == other.method
            and self.path == other.path
            and self.query_string == other.query_string
            and self.host == other.host
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "NewRequestEvent(method=",
            self.method,
            ", path=",
            self.path,
            ", query_string=",
            self.query_string,
            ", host=",
            self.host,
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


struct BeforeTraversalEvent(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Emitted after URL dispatch attempts route matching and before resource traversal
    or view execution (mirrors `pyramid.events.BeforeTraversal`).
    """

    comptime EventKind: Int = EVENT_BEFORE_TRAVERSAL

    var route_name: String
    var path: String
    var traverse_path: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        route_name: String = String(""),
        path: String = String(""),
        traverse_path: String = String(""),
    ):
        self.route_name = route_name.copy()
        self.path = path.copy()
        self.traverse_path = traverse_path.copy()

    def __init__(out self, *, copy: Self):
        self.route_name = copy.route_name.copy()
        self.path = copy.path.copy()
        self.traverse_path = copy.traverse_path.copy()

    @staticmethod
    def from_request[
        R: HasMemory & Deinitable
    ](req: MerRequest[R], traverse_path: String = String("")) -> Self:
        """Build a `BeforeTraversalEvent` from `req` and optional hybrid `traverse_path`.
        """
        return Self(
            route_name=req.matched_route_name(),
            path=req.path(),
            traverse_path=traverse_path,
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.route_name == other.route_name
            and self.path == other.path
            and self.traverse_path == other.traverse_path
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "BeforeTraversalEvent(route_name=",
            self.route_name,
            ", path=",
            self.path,
            ", traverse_path=",
            self.traverse_path,
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


struct ContextFoundEvent(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Emitted after traversal locates the target context resource and before view lookup
    and execution (mirrors `pyramid.events.ContextFound` / `AfterTraversal`).
    """

    comptime EventKind: Int = EVENT_CONTEXT_FOUND

    var route_name: String
    var context_kind: String
    var view_name: String
    var traversed: List[String]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        route_name: String = String(""),
        context_kind: String = String(""),
        view_name: String = String(""),
        traversed: List[String] = List[String](),
    ):
        self.route_name = route_name.copy()
        self.context_kind = context_kind.copy()
        self.view_name = view_name.copy()
        self.traversed = traversed.copy()

    def __init__(out self, *, copy: Self):
        self.route_name = copy.route_name.copy()
        self.context_kind = copy.context_kind.copy()
        self.view_name = copy.view_name.copy()
        self.traversed = copy.traversed.copy()

    @staticmethod
    def from_request[
        R: HasMemory & Deinitable
    ](req: MerRequest[R], context_kind: String = String("")) -> Self:
        """Build a `ContextFoundEvent` from `req`'s traversal metadata and `context_kind`.
        """
        return Self(
            route_name=req.matched_route_name(),
            context_kind=context_kind,
            view_name=req.view_name,
            traversed=req.traversed,
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.route_name == other.route_name
            and self.context_kind == other.context_kind
            and self.view_name == other.view_name
            and _string_list_eq(self.traversed, other.traversed)
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "ContextFoundEvent(route_name=",
            self.route_name,
            ", context_kind=",
            self.context_kind,
            ", view_name=",
            self.view_name,
            ", traversed_len=",
            len(self.traversed),
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


# Pyramid 1.0+ backwards-compatibility alias (`pyramid.events.AfterTraversal`).
comptime AfterTraversalEvent = ContextFoundEvent


struct BeforeRenderEvent(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Emitted immediately before invoking a renderer, allowing subscribers to inspect
    and inject `globals: MerRenderGlobals` (mirrors `pyramid.events.BeforeRender`).
    """

    comptime EventKind: Int = EVENT_BEFORE_RENDER

    var renderer_name: String
    var view_name: String
    var context_kind: String
    var route_name: String
    var globals: MerRenderGlobals

    @staticmethod
    @inline(.always)
    def audit_capture():
        MerRenderGlobals.audit_capture()

    def __init__(
        out self,
        renderer_name: String = String(""),
        view_name: String = String(""),
        context_kind: String = String(""),
        route_name: String = String(""),
        globals: MerRenderGlobals = MerRenderGlobals(),
    ):
        self.renderer_name = renderer_name.copy()
        self.view_name = view_name.copy()
        self.context_kind = context_kind.copy()
        self.route_name = route_name.copy()
        self.globals = globals.copy()

    def __init__(out self, *, copy: Self):
        self.renderer_name = copy.renderer_name.copy()
        self.view_name = copy.view_name.copy()
        self.context_kind = copy.context_kind.copy()
        self.route_name = copy.route_name.copy()
        self.globals = copy.globals.copy()

    def set(mut self, key: String, value: String):
        """Convenience forwarding to `self.globals.set(key, value)`."""
        self.globals.set(key, value)

    def set_if_absent(mut self, key: String, value: String) -> Bool:
        """Convenience forwarding to `self.globals.set_if_absent(key, value)`.
        """
        return self.globals.set_if_absent(key, value)

    def get(self, key: String) -> Optional[String]:
        """Convenience forwarding to `self.globals.get(key)`."""
        return self.globals.get(key)

    def contains(self, key: String) -> Bool:
        """Convenience forwarding to `self.globals.contains(key)`."""
        return self.globals.contains(key)

    def remove(mut self, key: String) -> Bool:
        """Convenience forwarding to `self.globals.remove(key)`."""
        return self.globals.remove(key)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.renderer_name == other.renderer_name
            and self.view_name == other.view_name
            and self.context_kind == other.context_kind
            and self.route_name == other.route_name
            and self.globals == other.globals
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "BeforeRenderEvent(renderer_name=",
            self.renderer_name,
            ", view_name=",
            self.view_name,
            ", context_kind=",
            self.context_kind,
            ", route_name=",
            self.route_name,
            ", globals_len=",
            self.globals.len(),
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


struct NewResponseEvent(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Emitted after a view or exception view produces a `MerResponse` and after
    request response callbacks have executed (mirrors `pyramid.events.NewResponse`).
    """

    comptime EventKind: Int = EVENT_NEW_RESPONSE

    var status_code: UInt16
    var content_type: String
    var route_name: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        status_code: UInt16 = UInt16(200),
        content_type: String = String(""),
        route_name: String = String(""),
    ):
        self.status_code = status_code
        self.content_type = content_type.copy()
        self.route_name = route_name.copy()

    def __init__(out self, *, copy: Self):
        self.status_code = copy.status_code
        self.content_type = copy.content_type.copy()
        self.route_name = copy.route_name.copy()

    @staticmethod
    def from_response(
        response: MerResponse, route_name: String = String("")
    ) -> Self:
        """Build a `NewResponseEvent` snapshot from `response` and matched `route_name`.
        """
        return Self(
            status_code=response.status_code,
            content_type=response.content_type,
            route_name=route_name,
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.status_code == other.status_code
            and self.content_type == other.content_type
            and self.route_name == other.route_name
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "NewResponseEvent(status_code=",
            self.status_code,
            ", content_type=",
            self.content_type,
            ", route_name=",
            self.route_name,
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)
