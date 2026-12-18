"""Typed SQL error domain preserving every distinct `effect_sql::SqlError` contract.

Preserves `CommitOutcomeUnknown`, `ReplicaNotAuthoritative`, `RowAbsent`, `Memory`,
`Migration` (phase + version + uncertainty), `Constraint`, `Consumed`, `RowLimit`,
and `NativeMemoryUnacknowledged` without collapsing durable uncertainty into ordinary rollback.
"""

from effect import MemoryError, Refusal
from effect.core.capture import UnsafeAuditedCapture


enum SqlErrorKind(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Native Mojo 1.3.0 discriminant for every `effect_sql::SqlError` variant."""

    case invalid
    case memory_no_slot
    case memory_too_large
    case memory_budget
    case memory_closed
    case memory_busy
    case row_absent
    case constraint
    case provider
    case decode
    case commit_outcome_unknown
    case replica_not_authoritative
    case maintenance_required
    case inactive_session
    case consumed
    case row_limit
    case migration
    case cleanup
    case identifier
    case binding
    case config
    case native_memory_unacknowledged
    case prepared_row_no_slot
    case prepared_row_capacity
    case unsupported_feature
    case cancelled
    case defect

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def to_status_code(self) -> Int32:
        match self:
            case .invalid:
                return Int32(2)
            case .memory_no_slot:
                return Int32(3)
            case .memory_too_large:
                return Int32(4)
            case .memory_budget:
                return Int32(5)
            case .memory_closed:
                return Int32(6)
            case .memory_busy:
                return Int32(7)
            case .row_absent:
                return Int32(8)
            case .constraint:
                return Int32(9)
            case .provider:
                return Int32(10)
            case .decode:
                return Int32(11)
            case .commit_outcome_unknown:
                return Int32(12)
            case .replica_not_authoritative:
                return Int32(13)
            case .maintenance_required:
                return Int32(14)
            case .inactive_session:
                return Int32(15)
            case .consumed:
                return Int32(16)
            case .row_limit:
                return Int32(17)
            case .migration:
                return Int32(18)
            case .cleanup:
                return Int32(19)
            case .identifier:
                return Int32(20)
            case .binding:
                return Int32(21)
            case .config:
                return Int32(22)
            case .native_memory_unacknowledged:
                return Int32(23)
            case .prepared_row_no_slot:
                return Int32(24)
            case .prepared_row_capacity:
                return Int32(25)
            case .unsupported_feature:
                return Int32(26)
            case .cancelled:
                return Int32(27)
            case .defect:
                return Int32(28)

    @staticmethod
    def from_status_code(code: Int32) -> Self:
        match code:
            case == Int32(2):
                return .invalid
            case == Int32(3):
                return .memory_no_slot
            case == Int32(4):
                return .memory_too_large
            case == Int32(5):
                return .memory_budget
            case == Int32(6):
                return .memory_closed
            case == Int32(7):
                return .memory_busy
            case == Int32(8):
                return .row_absent
            case == Int32(9):
                return .constraint
            case == Int32(10):
                return .provider
            case == Int32(11):
                return .decode
            case == Int32(12):
                return .commit_outcome_unknown
            case == Int32(13):
                return .replica_not_authoritative
            case == Int32(14):
                return .maintenance_required
            case == Int32(15):
                return .inactive_session
            case == Int32(16):
                return .consumed
            case == Int32(17):
                return .row_limit
            case == Int32(18):
                return .migration
            case == Int32(19):
                return .cleanup
            case == Int32(20):
                return .identifier
            case == Int32(21):
                return .binding
            case == Int32(22):
                return .config
            case == Int32(23):
                return .native_memory_unacknowledged
            case == Int32(24):
                return .prepared_row_no_slot
            case == Int32(25):
                return .prepared_row_capacity
            case == Int32(26):
                return .unsupported_feature
            case == Int32(27):
                return .cancelled
            case _:
                return .defect

    @inline(.always)
    def __eq__(self, other: Self) -> Bool:
        return self.to_status_code() == other.to_status_code()

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .invalid:
                writer.write("SqlError.Invalid")
            case .memory_no_slot:
                writer.write("SqlError.MemoryNoSlot")
            case .memory_too_large:
                writer.write("SqlError.MemoryTooLarge")
            case .memory_budget:
                writer.write("SqlError.MemoryBudget")
            case .memory_closed:
                writer.write("SqlError.MemoryClosed")
            case .memory_busy:
                writer.write("SqlError.MemoryBusy")
            case .row_absent:
                writer.write("SqlError.RowAbsent")
            case .constraint:
                writer.write("SqlError.Constraint")
            case .provider:
                writer.write("SqlError.Provider")
            case .decode:
                writer.write("SqlError.Decode")
            case .commit_outcome_unknown:
                writer.write("SqlError.CommitOutcomeUnknown")
            case .replica_not_authoritative:
                writer.write("SqlError.ReplicaNotAuthoritative")
            case .maintenance_required:
                writer.write("SqlError.MaintenanceRequired")
            case .inactive_session:
                writer.write("SqlError.InactiveSession")
            case .consumed:
                writer.write("SqlError.Consumed")
            case .row_limit:
                writer.write("SqlError.RowLimit")
            case .migration:
                writer.write("SqlError.Migration")
            case .cleanup:
                writer.write("SqlError.Cleanup")
            case .identifier:
                writer.write("SqlError.Identifier")
            case .binding:
                writer.write("SqlError.Binding")
            case .config:
                writer.write("SqlError.Config")
            case .native_memory_unacknowledged:
                writer.write("SqlError.NativeMemoryUnacknowledged")
            case .prepared_row_no_slot:
                writer.write("SqlError.PreparedRowNoSlot")
            case .prepared_row_capacity:
                writer.write("SqlError.PreparedRowCapacity")
            case .unsupported_feature:
                writer.write("SqlError.UnsupportedFeature")
            case .cancelled:
                writer.write("SqlError.Cancelled")
            case .defect:
                writer.write("SqlError.Defect")


@fieldwise_init
struct SqlError(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Typed SQL failure preserving exact C-ABI status, memory error, and migration facts."""

    comptime Invalid = Int32(2)
    comptime MemoryNoSlot = Int32(3)
    comptime MemoryTooLarge = Int32(4)
    comptime MemoryBudget = Int32(5)
    comptime MemoryClosed = Int32(6)
    comptime MemoryBusy = Int32(7)
    comptime RowAbsent = Int32(8)
    comptime Constraint = Int32(9)
    comptime Provider = Int32(10)
    comptime Decode = Int32(11)
    comptime CommitOutcomeUnknown = Int32(12)
    comptime ReplicaNotAuthoritative = Int32(13)
    comptime MaintenanceRequired = Int32(14)
    comptime InactiveSession = Int32(15)
    comptime Consumed = Int32(16)
    comptime RowLimit = Int32(17)
    comptime Migration = Int32(18)
    comptime Cleanup = Int32(19)
    comptime Identifier = Int32(20)
    comptime Binding = Int32(21)
    comptime Config = Int32(22)
    comptime NativeMemoryUnacknowledged = Int32(23)
    comptime PreparedRowNoSlot = Int32(24)
    comptime PreparedRowCapacity = Int32(25)
    comptime UnsupportedFeature = Int32(26)
    comptime Cancelled = Int32(27)
    comptime Defect = Int32(28)

    # Shared `mojo_effect_bridge::abi::BridgeStatus` discriminants for codes differing from `SqlStatus`
    comptime _BridgeCancelled = Int32(11)
    comptime _BridgeDefect = Int32(12)
    comptime _BridgeConfig = Int32(13)

    # Migration phases matching `effect_sql::MigrationPhase`
    comptime PhaseNone = UInt8(0)
    comptime PhaseValidate = UInt8(1)
    comptime PhaseLock = UInt8(2)
    comptime PhaseHistory = UInt8(3)
    comptime PhaseRecovery = UInt8(4)
    comptime PhaseApply = UInt8(5)
    comptime PhaseJournal = UInt8(6)
    comptime PhaseCommit = UInt8(7)
    comptime PhaseCleanup = UInt8(8)

    var code: Int32
    var memory_code: Int
    var migration_phase: UInt8
    var outcome_uncertain: Bool
    var migration_version: Optional[Int64]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @inline(.always)
    def kind(self) -> SqlErrorKind:
        return SqlErrorKind.from_status_code(self.code)

    @staticmethod
    def from_kind(kind: SqlErrorKind) -> Self:
        return Self.from_status(kind.to_status_code())

    @staticmethod
    def from_status(status: Int32) -> Self:
        return Self(
            status,
            0,
            Self.PhaseNone,
            status == Self.CommitOutcomeUnknown,
            None,
        )

    @staticmethod
    def from_bridge_status(status: Int32) -> Self:
        """Translate a `mojo_effect_bridge::abi::BridgeStatus` code into `SqlError`."""
        if status >= Self.Invalid and status <= Self.MemoryBusy:
            return Self.from_status(status)
        if status == Self._BridgeCancelled:
            return Self.cancelled()
        if status == Self._BridgeConfig:
            return Self.config()
        if status == Self._BridgeDefect:
            return Self.defect()
        return Self.defect()

    @staticmethod
    def from_outcome_fields(
        status: Int32,
        migration_phase: UInt8,
        outcome_uncertain: Bool,
        has_migration_version: Bool,
        migration_version: Int64,
    ) -> Self:
        var ver: Optional[Int64] = None
        if has_migration_version:
            ver = migration_version
        return Self(
            status,
            0,
            migration_phase,
            outcome_uncertain or (status == Self.CommitOutcomeUnknown),
            ver,
        )

    @staticmethod
    def from_memory(error: MemoryError) -> Self:
        var status = Self.MemoryBudget
        if (
            error.code == MemoryError.NoSlot
            or error.code == MemoryError.CapacityExceeded
        ):
            status = Self.MemoryNoSlot
        elif (
            error.code == MemoryError.ValueTooLarge
            or error.code == MemoryError.ArithmeticOverflow
        ):
            status = Self.MemoryTooLarge
        elif (
            error.code == MemoryError.Closed
            or error.code == MemoryError.Sealed
            or error.code == MemoryError.NotSealed
            or error.code == MemoryError.PreparedOnly
            or error.code == MemoryError.OwnerLimit
        ):
            status = Self.MemoryClosed
        elif error.code == MemoryError.Busy:
            status = Self.MemoryBusy
        elif error.code == MemoryError.InvalidLayout:
            status = Self.Invalid
        return Self(status, error.code, Self.PhaseNone, False, None)

    @staticmethod
    def from_refusal(refusal: Refusal) -> Self:
        return Self.from_memory(refusal.memory_error())

    @staticmethod
    def invalid() -> Self:
        return Self.from_status(Self.Invalid)

    @staticmethod
    def config() -> Self:
        return Self.from_status(Self.Config)

    @staticmethod
    def row_absent() -> Self:
        return Self.from_status(Self.RowAbsent)

    @staticmethod
    def constraint() -> Self:
        return Self.from_status(Self.Constraint)

    @staticmethod
    def decode() -> Self:
        return Self.from_status(Self.Decode)

    @staticmethod
    def commit_outcome_unknown() -> Self:
        return Self.from_status(Self.CommitOutcomeUnknown)

    @staticmethod
    def replica_not_authoritative() -> Self:
        return Self.from_status(Self.ReplicaNotAuthoritative)

    @staticmethod
    def consumed() -> Self:
        return Self.from_status(Self.Consumed)

    @staticmethod
    def cleanup() -> Self:
        return Self.from_status(Self.Cleanup)

    @staticmethod
    def cancelled() -> Self:
        return Self.from_status(Self.Cancelled)

    @staticmethod
    def defect() -> Self:
        return Self.from_status(Self.Defect)

    def is_memory(self) -> Bool:
        return (
            self.code >= Self.MemoryNoSlot and self.code <= Self.MemoryBusy
        ) or (
            self.code == Self.PreparedRowNoSlot
            or self.code == Self.PreparedRowCapacity
        )

    def is_commit_outcome_unknown(self) -> Bool:
        return self.code == Self.CommitOutcomeUnknown

    def is_outcome_uncertain(self) -> Bool:
        return self.outcome_uncertain or self.code == Self.CommitOutcomeUnknown

    def is_replica_not_authoritative(self) -> Bool:
        return self.code == Self.ReplicaNotAuthoritative

    def is_row_absent(self) -> Bool:
        return self.code == Self.RowAbsent

    def is_constraint(self) -> Bool:
        return self.code == Self.Constraint

    def is_migration(self) -> Bool:
        return self.code == Self.Migration

    def is_consumed(self) -> Bool:
        return self.code == Self.Consumed

    def is_row_limit(self) -> Bool:
        return self.code == Self.RowLimit

    def is_native_memory_unacknowledged(self) -> Bool:
        return self.code == Self.NativeMemoryUnacknowledged

    def is_decode(self) -> Bool:
        return self.code == Self.Decode

    def is_maintenance_required(self) -> Bool:
        return self.code == Self.MaintenanceRequired

    def is_inactive_session(self) -> Bool:
        return self.code == Self.InactiveSession

    def is_unsupported_feature(self) -> Bool:
        return self.code == Self.UnsupportedFeature

    def is_retryable_conflict(self) -> Bool:
        """True for Turso MVCC optimistic write/snapshot conflicts or transient provider busy
        failures where retrying the transaction is safe. NEVER returns `True` for
        `CommitOutcomeUnknown` (retrying an uncertain commit risks duplicate side effects!).
        """
        if self.is_outcome_uncertain():
            return False
        return self.code == Self.Provider or self.code == Self.MemoryBusy

    def __eq__(self, other: Self) -> Bool:
        var same_version: Bool
        if case .some(lv) = self.migration_version:
            if case .some(rv) = other.migration_version:
                same_version = lv == rv
            else:
                same_version = False
        else:
            same_version = not Bool(other.migration_version)
        return (
            self.code == other.code
            and self.memory_code == other.memory_code
            and self.migration_phase == other.migration_phase
            and self.outcome_uncertain == other.outcome_uncertain
            and same_version
        )

    def write_to(self, mut writer: Some[Writer]):
        self.kind().write_to(writer)
