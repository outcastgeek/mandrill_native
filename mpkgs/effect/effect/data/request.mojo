"""Stable typed request identities and owning application payloads."""
from ..core.identity import StableIdentity
from ..core.capture import require_owned_capture, UnsafeAuditedCapture
from std.collections import Array, List
from ..memory.buffer import PreparedValues
from ..memory.storage import PreparedMemory, MemoryError


struct _RequestKeyRole:
    pass


struct _RequestGroupRole:
    pass


comptime RequestKey = StableIdentity[_RequestKeyRole]
comptime RequestGroup = StableIdentity[_RequestGroupRole]


struct Request[
    Q: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    """Q is transferred only by a newly admitted request load; A/E are roles.

    Within one RequestScope, equal keys must identify semantically equivalent
    requests with the same success/error contract. A key is not a payload hash.
    Group identity partitions compatible loads under that resolver and scope.
    Duplicate observers share the result without copying Q, A or E.
    """

    var _key: RequestKey
    var _group: RequestGroup
    var _payload: Self.Q

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Q]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        var key: RequestKey,
        var group: RequestGroup,
        var payload: Self.Q,
    ):
        Self.audit_capture()
        self._key = key^
        self._group = group^
        self._payload = payload^

    def key(self) -> ref[self] RequestKey:
        return self._key

    def group(self) -> ref[self] RequestGroup:
        return self._group

    def payload(self) -> ref[self] Self.Q:
        return self._payload

    def into_parts(deinit self) -> Tuple[RequestKey, RequestGroup, Self.Q]:
        return (self._key^, self._group^, self._payload^)


struct RequestBatchInput[
    Q: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, Sized, UnsafeAuditedCapture):
    """Owned ordered requests; inspection and transfer use the same positions.

    Constructors admit the entire destination before moving any input. Payloads
    and result roles need no Copyable conformance. The resolver consumes this
    input once; duplicate observers retain results rather than copying requests.
    """

    comptime _InteriorOrigin[origin: Origin] = origin._get_owned_interior[
        "element"
    ]
    var _values: PreparedValues[Request[Self.Q, Self.A, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        Request[Self.Q, Self.A, Self.E].audit_capture()

    def __init__(
        out self, var requests: PreparedValues[Request[Self.Q, Self.A, Self.E]]
    ):
        Self.audit_capture()
        self._values = requests^

    @staticmethod
    def from_prepared(
        var requests: PreparedValues[Request[Self.Q, Self.A, Self.E]]
    ) -> Self:
        """Transfer existing selected storage without another allocation."""
        return Self(requests^)

    @staticmethod
    def from_array[
        count: Int, //
    ](
        var requests: Array[Request[Self.Q, Self.A, Self.E], count],
        memory: PreparedMemory,
    ) raises MemoryError -> Self:
        var values = PreparedValues[Request[Self.Q, Self.A, Self.E]](
            memory, count
        )
        for request in requests^:
            values._unsafe_append_reserved(request^)
        return Self(values^)

    @staticmethod
    def from_list(
        var requests: List[Request[Self.Q, Self.A, Self.E]],
        memory: PreparedMemory,
    ) raises MemoryError -> Self:
        var values = PreparedValues[Request[Self.Q, Self.A, Self.E]](
            memory, len(requests)
        )
        for request in requests^:
            values._unsafe_append_reserved(request^)
        return Self(values^)

    def __len__(self) -> Int:
        return len(self._values)

    def is_empty(self) -> Bool:
        return len(self) == 0

    def as_span(
        self,
    ) -> Span[
        mut=False,
        Request[Self.Q, Self.A, Self.E],
        Self._InteriorOrigin[origin_of(self._values)],
    ]:
        """Borrow the ordered requests while this input retains their storage.
        """
        return self._values.as_span()

    def into_values(
        deinit self,
    ) -> PreparedValues[Request[Self.Q, Self.A, Self.E]]:
        return self._values^
