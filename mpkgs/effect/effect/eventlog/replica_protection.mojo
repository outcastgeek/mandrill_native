"""Session-bound protection provider roles; algorithms belong to the provider."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.sys import size_of
from .types import JournalCursor
from ..core.identity import StableIdentity
from ..core.encoded import EncodedBytes
from ..core.computation import Effect, HasMemory, Exit
from ..core.outcome import FailureReason, Refusal, Defect
from ..core.defect import LibraryDefect
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    MemoryPlan,
    Partition,
    _checked_add,
)
from ..encoding.bytes import ByteBuffer, PreparedBytePool
from ..schema.strings import SchemaString
from ..runtime.poll import PendingOperation, RunContext


struct _SessionRole:
    pass


comptime ReplicaSessionId = StableIdentity[_SessionRole]


@fieldwise_init
struct ProtectionMetadata(Movable, UnsafeAuditedCapture):
    var scheme: SchemaString
    var key_id: EncodedBytes
    var nonce: EncodedBytes

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SchemaString]()
        require_owned_capture[EncodedBytes]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.scheme.try_clone(),
            self.key_id.try_clone(),
            self.nonce.try_clone(),
        )

    def equals(self, other: Self) -> Bool:
        return (
            self.scheme.equals(other.scheme)
            and self.key_id.equals(other.key_id)
            and self.nonce.equals(other.nonce)
        )


@fieldwise_init
struct ProtectedReplicaPayload(Movable, UnsafeAuditedCapture):
    var session: ReplicaSessionId
    var metadata: ProtectionMetadata
    var ciphertext: EncodedBytes

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ReplicaSessionId]()
        require_owned_capture[ProtectionMetadata]()
        require_owned_capture[EncodedBytes]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.session.try_clone(),
            self.metadata.try_clone(),
            self.ciphertext.try_clone(),
        )

    def equals(self, other: Self) -> Bool:
        return (
            self.session == other.session
            and self.metadata.equals(other.metadata)
            and self.ciphertext.equals(other.ciphertext)
        )

    def into_parts(
        deinit self,
    ) -> Tuple[ReplicaSessionId, ProtectionMetadata, EncodedBytes]:
        return self.session^, self.metadata^, self.ciphertext^


trait ReplicaProtection(Movable):
    """Provider must authenticate session and metadata together with payload.

    An outer session equality check alone establishes no authentication.
    Seal/Open are native pending roles adapting the source's unit-R Effects.
    """

    comptime Error: Movable & Deinitable
    comptime Seal: PendingOperation
    comptime Open: PendingOperation

    def seal(
        self,
        var session: ReplicaSessionId,
        var plaintext: EncodedBytes,
        controls: PreparedMemory,
    ) raises MemoryError -> Self.Seal:
        ...

    def open(
        self, var payload: ProtectedReplicaPayload, controls: PreparedMemory
    ) raises MemoryError -> Self.Open:
        ...


trait HasReplicaProtection:
    comptime Protection: ReplicaProtection

    def replica_protection(ref self) -> ref[self] Self.Protection:
        ...


struct _ByteCells:
    pass


def replica_bytes(
    bytes: Span[mut=False, UInt8, _], controls: PreparedMemory
) raises MemoryError -> EncodedBytes:
    """Retain immutable bytes through the existing R-backed byte owner."""
    var shape = Partition[_ByteCells](1, size_of[ByteBuffer]())
    var plan = MemoryPlan(
        _checked_add(PreparedMemory.storage_bytes(0, 0), shape.storage_bytes()),
        backing=controls,
    )
    var pool = PreparedBytePool(
        plan.partition(shape), controls, controls, len(bytes)
    )
    var output = pool.checkout()
    output.extend(bytes)
    return EncodedBytes(output^.share(controls))


struct _SealInput(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var input: Optional[Tuple[ReplicaSessionId, EncodedBytes]]

    def __init__(
        out self, var session: ReplicaSessionId, var plaintext: EncodedBytes
    ):
        self.gate = BlockingSpinLock()
        self.input = (session^, plaintext^)

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ReplicaSessionId]()
        require_owned_capture[EncodedBytes]()


@fieldwise_init
struct _SealCall[P: ReplicaProtection](PendingOperation, UnsafeAuditedCapture):
    comptime A = ProtectedReplicaPayload
    comptime E = FailureReason[Self.P.Error]
    var operation: Optional[Self.P.Seal]
    var initial: Optional[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.P.Seal.A == ProtectedReplicaPayload
        ), "seal output must be a protected payload"
        comptime assert (
            Self.P.Seal.E == FailureReason[Self.P.Error]
        ), "seal must preserve the provider error and full cause"
        require_owned_capture[Self.P.Seal]()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if self.operation:
            self.operation.value().request_interrupt()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.P.Error]]:
        if self.initial:
            return Exit[Self.A, Self.P.Error].failure(self.initial.take())
        if self.operation:
            return rebind_var[Optional[Exit[Self.A, Self.P.Error]]](
                self.operation.value().poll(context)
            )
        return None

    def settle_driver_loss_outcome(mut self) -> Exit[Self.A, Self.P.Error]:
        if self.initial:
            return .failure(self.initial.take())
        if self.operation:
            return rebind_var[Exit[Self.A, Self.P.Error]](
                self.operation.value().settle_driver_loss_outcome()
            )
        return .failure(self.driver_lost())


def _start_seal[
    R: HasMemory & HasReplicaProtection
](
    input: SharedSlot[_SealInput], mut env: R, context: RunContext
) raises MemoryError -> _SealCall[R.Protection]:
    comptime Op = _SealCall[R.Protection]
    Op.audit_capture()
    var held: Optional[Tuple[ReplicaSessionId, EncodedBytes]] = None
    var pointer = input._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].input:
            held = pointer[].input.take()
    if not held:
        return Op(
            None,
            Optional(
                FailureReason[R.Protection.Error].defected(
                    Defect.library(LibraryDefect.SyncCallbackConsumed)
                )
            ),
        )
    var session, plaintext = held.take()
    return Op(
        Optional(
            env.replica_protection().seal(session^, plaintext^, env.memory())
        ),
        None,
    )


def seal_program[
    R: HasMemory & HasReplicaProtection
](
    var session: ReplicaSessionId,
    var plaintext: EncodedBytes,
    controls: PreparedMemory,
) -> Effect[ProtectedReplicaPayload, R.Protection.Error, R]:
    try:
        var capture = (
            controls.reserve[_SealInput]()
            .initialize(_SealInput(session^, plaintext^))
            .share()
        )
        return Effect[
            ProtectedReplicaPayload, R.Protection.Error, R
        ].pending_reason_unclassified[
            SharedSlot[_SealInput], _SealCall[R.Protection], _start_seal[R]
        ](
            capture^, controls
        )
    except error:
        var refused = Effect[ProtectedReplicaPayload, R.Protection.Error, R]()
        refused._refusal = error^
        return refused^


from std.builtin.rebind import rebind_var


struct _OpenInput(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var input: Optional[ProtectedReplicaPayload]

    def __init__(out self, var payload: ProtectedReplicaPayload):
        self.gate = BlockingSpinLock()
        self.input = payload^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ProtectedReplicaPayload]()


@fieldwise_init
struct _OpenCall[P: ReplicaProtection](PendingOperation, UnsafeAuditedCapture):
    comptime A = EncodedBytes
    comptime E = FailureReason[Self.P.Error]
    var operation: Optional[Self.P.Open]
    var initial: Optional[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.P.Open.A == EncodedBytes
        ), "open output must be encoded bytes"
        comptime assert (
            Self.P.Open.E == FailureReason[Self.P.Error]
        ), "open must preserve the provider error and full cause"
        require_owned_capture[Self.P.Open]()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if self.operation:
            self.operation.value().request_interrupt()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.P.Error]]:
        if self.initial:
            return Exit[Self.A, Self.P.Error].failure(self.initial.take())
        if self.operation:
            return rebind_var[Optional[Exit[Self.A, Self.P.Error]]](
                self.operation.value().poll(context)
            )
        return None

    def settle_driver_loss_outcome(mut self) -> Exit[Self.A, Self.P.Error]:
        if self.initial:
            return .failure(self.initial.take())
        if self.operation:
            return rebind_var[Exit[Self.A, Self.P.Error]](
                self.operation.value().settle_driver_loss_outcome()
            )
        return .failure(self.driver_lost())


def _start_open[
    R: HasMemory & HasReplicaProtection
](
    input: SharedSlot[_OpenInput], mut env: R, context: RunContext
) raises MemoryError -> _OpenCall[R.Protection]:
    comptime Op = _OpenCall[R.Protection]
    Op.audit_capture()
    var held: Optional[ProtectedReplicaPayload] = None
    var pointer = input._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].input:
            held = pointer[].input.take()
    if not held:
        return Op(
            None,
            Optional(
                FailureReason[R.Protection.Error].defected(
                    Defect.library(LibraryDefect.SyncCallbackConsumed)
                )
            ),
        )
    return Op(
        Optional(env.replica_protection().open(held.take(), env.memory())), None
    )


def open_program[
    R: HasMemory & HasReplicaProtection
](var payload: ProtectedReplicaPayload, controls: PreparedMemory) -> Effect[
    EncodedBytes, R.Protection.Error, R
]:
    try:
        var capture = (
            controls.reserve[_OpenInput]()
            .initialize(_OpenInput(payload^))
            .share()
        )
        return Effect[
            EncodedBytes, R.Protection.Error, R
        ].pending_reason_unclassified[
            SharedSlot[_OpenInput], _OpenCall[R.Protection], _start_open[R]
        ](
            capture^, controls
        )
    except error:
        var refused = Effect[EncodedBytes, R.Protection.Error, R]()
        refused._refusal = error^
        return refused^
