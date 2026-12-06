"""Provider-boundary consumer only; no protection algorithm is implemented."""
from std.testing import assert_true, assert_equal
from effect.eventlog.replica_protection import (
    ReplicaProtection,
    HasReplicaProtection,
    ReplicaSessionId,
    ProtectionMetadata,
    ProtectedReplicaPayload,
    replica_bytes,
    seal_program,
)
from effect.core.computation import HasMemory, Exit
from effect.core.outcome import Outcome, FailureReason, Defect
from effect.core.defect import LibraryDefect
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.core.encoded import EncodedBytes
from effect.schema.strings import SchemaString
from effect.data.primary_key import KeyDomain, KeyNamespace, StableKey
from effect.runtime.poll import PendingOperation, RunContext


struct Domain(KeyDomain):
    comptime TAG = "protection-consumer"


@fieldwise_init
struct ProviderError(Movable):
    var code: Int


@fieldwise_init
struct Seal(PendingOperation):
    comptime A = ProtectedReplicaPayload
    comptime E = FailureReason[ProviderError]
    var payload: Optional[ProtectedReplicaPayload]

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, ProviderError]]:
        if self.payload:
            return Exit[Self.A, ProviderError].success(self.payload.take())
        return None

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))


@fieldwise_init
struct Open(PendingOperation):
    comptime A = EncodedBytes
    comptime E = FailureReason[ProviderError]
    var bytes: Optional[EncodedBytes]

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, ProviderError]]:
        if self.bytes:
            return Exit[Self.A, ProviderError].success(self.bytes.take())
        return None

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))


@fieldwise_init
struct Protection(ReplicaProtection):
    comptime Error = ProviderError
    comptime Seal = Seal
    comptime Open = Open
    var metadata: ProtectionMetadata

    def seal(
        self,
        var session: ReplicaSessionId,
        var plaintext: EncodedBytes,
        controls: PreparedMemory,
    ) raises MemoryError -> Self.Seal:
        # A scripted provider returns the supplied bytes. This fixture makes
        # no authentication or encryption claim about that provider.
        return Self.Seal(
            ProtectedReplicaPayload(
                session^, self.metadata.try_clone(), plaintext^
            )
        )

    def open(
        self, var payload: ProtectedReplicaPayload, controls: PreparedMemory
    ) raises MemoryError -> Self.Open:
        var session, metadata, bytes = payload^.into_parts()
        return Self.Open(bytes^)


@fieldwise_init
struct Environment(HasMemory, HasReplicaProtection):
    comptime Protection = Protection
    var controls: PreparedMemory
    var protection: Self.Protection

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.controls

    def replica_protection(ref self) -> ref[self] Self.Protection:
        return self.protection


def main() raises:
    var controls = PreparedMemory(128, 65536)
    var namespace: KeyNamespace[Domain]
    try:
        namespace = KeyNamespace[Domain]("session", controls)
    except:
        raise Error("namespace")
    var key: StableKey[Domain]
    try:
        key = StableKey[Domain].new(namespace, UInt64(1), controls)
    except:
        raise Error("session")
    var session = ReplicaSessionId.from_stable(key^)
    var metadata = ProtectionMetadata(
        SchemaString.from_text("fixture", controls),
        replica_bytes("key".as_bytes(), controls),
        replica_bytes("nonce".as_bytes(), controls),
    )
    var env = Environment(controls.try_clone(), Protection(metadata^))
    var expected = replica_bytes("bounded payload".as_bytes(), controls)
    var recipe = seal_program[Environment](
        session.try_clone(), expected.try_clone(), controls
    )
    var outcome = recipe._unsafe_run_exit(env)
    var payload: ProtectedReplicaPayload
    try:
        payload = outcome^.take()
    except:
        raise Error("seal provider")
    assert_true(payload.session == session)
    assert_true(payload.ciphertext.equals(expected))
    assert_equal(payload.metadata.scheme.as_str(), "fixture")
