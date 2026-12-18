"""Pyramid-compatible `ISession` value model (`MerSession`, `MerSessionEntry`) for `@mpkgs/mer`
(`mer.session.session`).

Provides the full Pyramid `ISession` contract (`get`, `set`, `delete`, `contains`, `keys`,
`clear`, `invalidate`, `changed`, `is_new`, `is_modified`, `is_invalidated`, `created_at_secs`,
`csrf_token`, `set_csrf_token`, `flash`, `pop_flash`, `peek_flash`) with deterministic
value semantics and secret-safe `Writable` diagnostics (never emits session values or CSRF
tokens into logs).
"""

from effect.core.capture import UnsafeAuditedCapture
from ..http import MerRequest, MerResponse
from ..identity_types import _opt_str_copy, _opt_str_eq
from .flash import MerFlashQueue


struct MerSessionEntry(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """One owned `(key, value)` entry stored inside a `MerSession`."""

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

    def __eq__(self, other: Self) -> Bool:
        return self.key == other.key and self.value == other.value

    def write_to(self, mut writer: Some[Writer]):
        # Never print session entry values to avoid leaking sensitive user state.
        writer.write("MerSessionEntry(key=", self.key, ")")

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


struct MerSession(Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable):
    """Owned Pyramid `ISession` state tracking entries, flash queues, CSRF token,
    principal binding, modification/invalidation flags, and timestamps.
    """

    var _entries: List[MerSessionEntry]
    var _flash: MerFlashQueue
    var _csrf_token: String
    var _principal_id: Optional[String]
    var _is_new: Bool
    var _is_modified: Bool
    var _is_invalidated: Bool
    var _created_at_secs: Int64
    var _accessed_at_secs: Int64

    @staticmethod
    @inline(.always)
    def audit_capture():
        MerSessionEntry.audit_capture()
        MerFlashQueue.audit_capture()

    def __init__(
        out self,
        created_at_secs: Int64 = Int64(0),
        is_new: Bool = True,
    ):
        self._entries = List[MerSessionEntry]()
        self._flash = MerFlashQueue()
        self._csrf_token = String("")
        self._principal_id = None
        self._is_new = is_new
        self._is_modified = False
        self._is_invalidated = False
        self._created_at_secs = created_at_secs
        self._accessed_at_secs = created_at_secs

    def __init__(out self, *, copy: Self):
        self._entries = copy._entries.copy()
        self._flash = copy._flash.copy()
        self._csrf_token = copy._csrf_token.copy()
        self._principal_id = _opt_str_copy(copy._principal_id)
        self._is_new = copy._is_new
        self._is_modified = copy._is_modified
        self._is_invalidated = copy._is_invalidated
        self._created_at_secs = copy._created_at_secs
        self._accessed_at_secs = copy._accessed_at_secs

    @staticmethod
    def empty(created_at_secs: Int64 = Int64(0)) -> Self:
        """Create a fresh new session anchored at `created_at_secs`."""
        return Self(created_at_secs=created_at_secs, is_new=True)

    @staticmethod
    def restored(
        var entries: List[MerSessionEntry],
        var flash: MerFlashQueue,
        csrf_token: String,
        created_at_secs: Int64,
        accessed_at_secs: Int64 = Int64(0),
        var principal_id: Optional[String] = None,
    ) -> Self:
        """Reconstruct a persisted session (`is_new=False`, `is_modified=False`).
        """
        var s = Self(created_at_secs=created_at_secs, is_new=False)
        s._entries = entries^
        s._flash = flash^
        s._csrf_token = csrf_token.copy()
        s._principal_id = principal_id^
        s._accessed_at_secs = (
            accessed_at_secs if accessed_at_secs
            != Int64(0) else created_at_secs
        )
        return s^

    # -----------------------------------------------------------------------
    # Key-Value Storage (`ISession` Dictionary API)
    # -----------------------------------------------------------------------

    def _find_entry(self, key: String) -> Int:
        for i in range(len(self._entries)):
            if self._entries[i].key == key:
                return i
        return -1

    def get(self, key: String) -> Optional[String]:
        """Look up `key` in this session, returning `None` if absent."""
        var idx = self._find_entry(key)
        if idx < 0:
            return None
        return self._entries[idx].value.copy()

    def get_or(self, key: String, default: String) -> String:
        """Look up `key`, returning `default` if absent."""
        var found = self.get(key)
        if case .some(ref val) = found:
            return val.copy()
        return default.copy()

    def set(mut self, key: String, value: String):
        """Insert or overwrite `(key, value)` and mark this session modified."""
        var idx = self._find_entry(key)
        if idx >= 0:
            self._entries[idx].value = value.copy()
        else:
            self._entries.append(MerSessionEntry(key, value))
        self.changed()

    def delete(mut self, key: String) -> Bool:
        """Delete `key` if present, marking this session modified when removed.
        """
        var idx = self._find_entry(key)
        if idx < 0:
            return False
        var kept = List[MerSessionEntry]()
        for i in range(len(self._entries)):
            if i != idx:
                kept.append(self._entries[i].copy())
        self._entries = kept^
        self.changed()
        return True

    def contains(self, key: String) -> Bool:
        """Return `True` iff `key` exists in this session."""
        return self._find_entry(key) >= 0

    def keys(self) -> List[String]:
        """Return all stored session keys in deterministic insertion order."""
        var out = List[String](capacity=len(self._entries))
        for i in range(len(self._entries)):
            out.append(self._entries[i].key.copy())
        return out^

    def entries(self) -> List[MerSessionEntry]:
        """Return a snapshot of all `(key, value)` entries."""
        return self._entries.copy()

    def entry_count(self) -> Int:
        return len(self._entries)

    def clear(mut self):
        """Remove all key-value entries and mark this session modified."""
        self._entries = List[MerSessionEntry]()
        self.changed()

    # -----------------------------------------------------------------------
    # Lifecycle, Dirty Tracking, Timestamps & Principal Binding
    # -----------------------------------------------------------------------

    def invalidate(mut self):
        """Invalidate the session: wipe all entries, flash queues, CSRF token, and principal.
        """
        self._entries = List[MerSessionEntry]()
        self._flash.clear_all()
        self._csrf_token = String("")
        self._principal_id = None
        self._is_invalidated = True
        self.changed()

    def changed(mut self):
        """Mark this session as modified so session codecs/middleware persist it.
        """
        self._is_modified = True

    def is_new(self) -> Bool:
        return self._is_new

    def is_modified(self) -> Bool:
        return self._is_modified

    def is_invalidated(self) -> Bool:
        return self._is_invalidated

    def created_at_secs(self) -> Int64:
        return self._created_at_secs

    def accessed_at_secs(self) -> Int64:
        return self._accessed_at_secs

    def touch(mut self, now_unix_secs: Int64):
        """Record the latest access timestamp without unnecessarily dirtying data.
        """
        self._accessed_at_secs = now_unix_secs

    def principal_id(self) -> Optional[String]:
        return _opt_str_copy(self._principal_id)

    def set_principal_id(mut self, principal_id: Optional[String]):
        self._principal_id = _opt_str_copy(principal_id)
        self.changed()

    # -----------------------------------------------------------------------
    # CSRF Token API
    # -----------------------------------------------------------------------

    def csrf_token(self) -> String:
        """Return the active CSRF token associated with this session (empty if unset).
        """
        return self._csrf_token.copy()

    def has_csrf_token(self) -> Bool:
        return self._csrf_token.byte_length() > 0

    def set_csrf_token(mut self, token: String):
        """Bind a new CSRF token to this session and mark it modified."""
        self._csrf_token = token.copy()
        self.changed()

    # -----------------------------------------------------------------------
    # Flash Queue API
    # -----------------------------------------------------------------------

    def flash(
        mut self,
        msg: String,
        queue: String = String(""),
        allow_duplicate: Bool = True,
    ):
        """Enqueue a flash message onto `queue` and mark this session modified.
        """
        self._flash.flash(msg, queue=queue, allow_duplicate=allow_duplicate)
        self.changed()

    def pop_flash(mut self, queue: String = String("")) -> List[String]:
        """Pop all messages from flash `queue`, marking modified if non-empty.
        """
        if not self._flash.has_flash(queue):
            return List[String]()
        var out = self._flash.pop_flash(queue)
        self.changed()
        return out^

    def peek_flash(self, queue: String = String("")) -> List[String]:
        """Peek at flash messages in `queue` without removing them or dirtying the session.
        """
        return self._flash.peek_flash(queue)

    def has_flash(self, queue: String = String("")) -> Bool:
        return self._flash.has_flash(queue)

    def flash_queues(self) -> MerFlashQueue:
        """Return a snapshot of all flash queues for serialization."""
        return self._flash.copy()

    # -----------------------------------------------------------------------
    # Equality & Secret-Safe Diagnostics
    # -----------------------------------------------------------------------

    def __eq__(self, other: Self) -> Bool:
        if (
            self._is_new != other._is_new
            or self._is_modified != other._is_modified
            or self._is_invalidated != other._is_invalidated
            or self._created_at_secs != other._created_at_secs
            or self._accessed_at_secs != other._accessed_at_secs
            or self._csrf_token != other._csrf_token
            or not _opt_str_eq(self._principal_id, other._principal_id)
            or self._flash != other._flash
            or len(self._entries) != len(other._entries)
        ):
            return False
        for i in range(len(self._entries)):
            if self._entries[i] != other._entries[i]:
                return False
        return True

    def write_to(self, mut writer: Some[Writer]):
        # Never log entry values or CSRF tokens.
        writer.write(
            "MerSession(entries=",
            len(self._entries),
            ", flash_messages=",
            self._flash.total_count(),
            ", has_csrf=",
            self.has_csrf_token(),
            ", is_new=",
            self._is_new,
            ", is_modified=",
            self._is_modified,
            ", is_invalidated=",
            self._is_invalidated,
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


trait MerSessionFactory:
    """Zero-vtable Pyramid `ISessionFactory` contract registered via `set_session_factory`."""

    @staticmethod
    def load_session(req: MerRequest) -> MerSession:
        ...

    @staticmethod
    def save_session(
        req: MerRequest, session: MerSession, mut resp: MerResponse
    ):
        ...
