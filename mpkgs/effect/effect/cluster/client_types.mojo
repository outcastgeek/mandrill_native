"""Closed typed unary client observations and original provider failures."""
from std.utils import Variant
from std.builtin.rebind import rebind_var
from .types import ClusterMessageStore
from ..core.outcome import Outcome
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..schema.issue import SchemaIssue
from ..rpc.wire import RpcWireError
from ..encoding.frame import FrameError
from ..memory.storage import MemoryError
from .identity import ClusterRequestId


@fieldwise_init
struct _RequestSchema(Movable):
    var issue: SchemaIssue


@fieldwise_init
struct _ReplySchema(Movable):
    var issue: SchemaIssue


@fieldwise_init
struct _Wire(Movable):
    var error: RpcWireError


@fieldwise_init
struct _Store[B: Movable & Deinitable](Movable):
    var error: Self.B


@fieldwise_init
struct _Uncertain[B: Movable & Deinitable](Movable):
    var request: ClusterRequestId
    var source: Self.B


@fieldwise_init
struct _Missing:
    pass


@fieldwise_init
struct _Extra:
    pass


@fieldwise_init
struct _Operation:
    pass


@fieldwise_init
struct _Correlation:
    pass


@fieldwise_init
struct _Kind:
    pass


@fieldwise_init
struct _Chunks:
    pass


@fieldwise_init
struct _Consumed:
    pass


struct ClusterClientError[Backend: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    comptime Arm = Variant[
        _RequestSchema,
        _ReplySchema,
        _Wire,
        _Uncertain[Self.Backend],
        _Store[Self.Backend],
        _Missing,
        _Extra,
        _Operation,
        _Correlation,
        _Kind,
        _Chunks,
        _Consumed,
    ]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Backend]()

    @staticmethod
    def request_schema(var issue: SchemaIssue) -> Self:
        return Self(_RequestSchema(issue^))

    @staticmethod
    def reply_schema(var issue: SchemaIssue) -> Self:
        return Self(_ReplySchema(issue^))

    @staticmethod
    def wire(var error: RpcWireError) -> Self:
        return Self(_Wire(error^))

    @staticmethod
    def store(var error: Self.Backend) -> Self:
        return Self(_Store[Self.Backend](error^))

    @staticmethod
    def uncertain(
        var request: ClusterRequestId, var source: Self.Backend
    ) -> Self:
        return Self(_Uncertain[Self.Backend](request^, source^))

    @staticmethod
    def store_for[S: ClusterMessageStore](var error: S.Error) -> Self:
        comptime assert (
            S.Error == Self.Backend
        ), "client and store errors must be identical"
        # Normalize the identical closed wrapper, never reinterpret Backend.
        var result = ClusterClientError[S.Error].store(error^)
        return rebind_var[Self](result^)

    @staticmethod
    def uncertain_for[
        S: ClusterMessageStore
    ](var request: ClusterRequestId, var source: S.Error) -> Self:
        comptime assert (
            S.Error == Self.Backend
        ), "client and store errors must be identical"
        var result = ClusterClientError[S.Error].uncertain(request^, source^)
        return rebind_var[Self](result^)

    @staticmethod
    def from_memory(error: MemoryError) -> Self:
        return Self.wire(RpcWireError.frame(FrameError.backing(error)))

    @staticmethod
    def missing_frame() -> Self:
        return Self(_Missing())

    @staticmethod
    def extra_frames() -> Self:
        return Self(_Extra())

    @staticmethod
    def operation_mismatch() -> Self:
        return Self(_Operation())

    @staticmethod
    def correlation_mismatch() -> Self:
        return Self(_Correlation())

    @staticmethod
    def kind_mismatch() -> Self:
        return Self(_Kind())

    @staticmethod
    def unexpected_chunks() -> Self:
        return Self(_Chunks())

    @staticmethod
    def input_consumed() -> Self:
        return Self(_Consumed())

    def is_store(self) -> Bool:
        return self._arm.isa[_Store[Self.Backend]]()

    def is_uncertain_acceptance(self) -> Bool:
        return self._arm.isa[_Uncertain[Self.Backend]]()


@fieldwise_init
struct _Pending(Movable):
    var disposition: Int


@fieldwise_init
struct _Completed[A: Movable & Deinitable, E: Movable & Deinitable](Movable):
    var outcome: Outcome[Self.A, Self.E]

    def take(deinit self) -> Outcome[Self.A, Self.E]:
        return self.outcome^


struct ClusterPoll[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _arm: Variant[_Pending, _Completed[Self.A, Self.E]]

    def __init__(
        out self, var arm: Variant[_Pending, _Completed[Self.A, Self.E]]
    ):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def pending(disposition: Int) -> Self:
        return Self(_Pending(disposition))

    @staticmethod
    def completed(var outcome: Outcome[Self.A, Self.E]) -> Self:
        return Self(_Completed[Self.A, Self.E](outcome^))

    def is_pending(self) -> Bool:
        return self._arm.isa[_Pending]()

    def take_completed(deinit self) raises Self -> Outcome[Self.A, Self.E]:
        if self.is_pending():
            raise self^
        var arm = self._arm^.unwrap[_Completed[Self.A, Self.E]]()
        return arm^.take()
