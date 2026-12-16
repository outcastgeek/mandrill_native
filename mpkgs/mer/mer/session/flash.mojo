"""Pyramid-compatible flash message queues (`MerFlashQueue`, `MerFlashBucket`) for `@mpkgs/mer`
(`mer.session.flash`).

Supports both the default `""` queue and arbitrary named queues with exact Pyramid
`ISession` semantics (`flash`, `pop_flash`, `peek_flash`, `has_flash`, `clear`, `clear_all`).
"""

from effect.core.capture import UnsafeAuditedCapture
from ..security.policy import _str_list_contains, _str_list_eq


struct MerFlashBucket(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """One named flash message queue (`queue`, `messages`)."""

    var queue: String
    var messages: List[String]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        queue: String = String(""),
        var messages: List[String] = List[String](),
    ):
        self.queue = queue.copy()
        self.messages = messages^

    def __init__(out self, *, copy: Self):
        self.queue = copy.queue.copy()
        self.messages = copy.messages.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.queue == other.queue and _str_list_eq(
            self.messages, other.messages
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "MerFlashBucket(queue=",
            self.queue,
            ", count=",
            len(self.messages),
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


struct MerFlashQueue(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Pyramid flash message container supporting the default `""` queue and named queues.
    """

    var _buckets: List[MerFlashBucket]

    @staticmethod
    @inline(.always)
    def audit_capture():
        MerFlashBucket.audit_capture()

    def __init__(out self):
        self._buckets = List[MerFlashBucket]()

    def __init__(out self, *, var buckets: List[MerFlashBucket]):
        self._buckets = buckets^

    def __init__(out self, *, copy: Self):
        self._buckets = copy._buckets.copy()

    def _find_bucket(self, queue: String) -> Int:
        for i in range(len(self._buckets)):
            if self._buckets[i].queue == queue:
                return i
        return -1

    def flash(
        mut self,
        msg: String,
        queue: String = String(""),
        allow_duplicate: Bool = True,
    ):
        """Append `msg` to flash `queue` (skipping duplicates when `allow_duplicate == False`).
        """
        var idx = self._find_bucket(queue)
        if idx >= 0:
            if allow_duplicate or not _str_list_contains(
                self._buckets[idx].messages, msg
            ):
                self._buckets[idx].messages.append(msg.copy())
            return

        var msgs = List[String]()
        msgs.append(msg.copy())
        self._buckets.append(MerFlashBucket(queue, msgs^))

    def pop_flash(mut self, queue: String = String("")) -> List[String]:
        """Return and remove all queued flash messages for `queue`."""
        var idx = self._find_bucket(queue)
        if idx < 0:
            return List[String]()

        var out = self._buckets[idx].messages.copy()
        var kept = List[MerFlashBucket]()
        for i in range(len(self._buckets)):
            if i != idx:
                kept.append(self._buckets[i].copy())
        self._buckets = kept^
        return out^

    def peek_flash(self, queue: String = String("")) -> List[String]:
        """Inspect queued flash messages for `queue` without removing them."""
        var idx = self._find_bucket(queue)
        if idx < 0:
            return List[String]()
        return self._buckets[idx].messages.copy()

    def has_flash(self, queue: String = String("")) -> Bool:
        """Return `True` iff `queue` contains at least one flash message."""
        var idx = self._find_bucket(queue)
        if idx < 0:
            return False
        return len(self._buckets[idx].messages) > 0

    def clear(mut self, queue: String = String("")):
        """Remove all flash messages from the specified `queue`."""
        var idx = self._find_bucket(queue)
        if idx < 0:
            return
        var kept = List[MerFlashBucket]()
        for i in range(len(self._buckets)):
            if i != idx:
                kept.append(self._buckets[i].copy())
        self._buckets = kept^

    def clear_all(mut self):
        """Remove all flash messages across every queue."""
        self._buckets = List[MerFlashBucket]()

    def queue_names(self) -> List[String]:
        """Return all active non-empty flash queue names in deterministic order.
        """
        var names = List[String]()
        for i in range(len(self._buckets)):
            if len(self._buckets[i].messages) > 0:
                names.append(self._buckets[i].queue.copy())
        return names^

    def buckets(self) -> List[MerFlashBucket]:
        """Return a snapshot of all flash buckets for deterministic serialization.
        """
        return self._buckets.copy()

    def is_empty(self) -> Bool:
        for i in range(len(self._buckets)):
            if len(self._buckets[i].messages) > 0:
                return False
        return True

    def total_count(self) -> Int:
        var total = 0
        for i in range(len(self._buckets)):
            total += len(self._buckets[i].messages)
        return total

    def __eq__(self, other: Self) -> Bool:
        if len(self._buckets) != len(other._buckets):
            return False
        for i in range(len(self._buckets)):
            if self._buckets[i] != other._buckets[i]:
                return False
        return True

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "MerFlashQueue(queues=",
            len(self._buckets),
            ", total_messages=",
            self.total_count(),
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)
