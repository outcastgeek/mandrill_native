"""Typed SQL error domain preserving every distinct `effect_sql::SqlError` contract.

Preserves `CommitOutcomeUnknown`, `ReplicaNotAuthoritative`, `RowAbsent`, `Memory`,
`Migration` (phase + version + uncertainty), `Constraint`, `Consumed`, `RowLimit`,
and `NativeMemoryUnacknowledged` without collapsing durable uncertainty into ordinary rollback.
"""

from effect import MemoryError, Refusal
from effect.core.capture import UnsafeAuditedCapture


@fieldwise_init
struct SqlError(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Typed SQL failure preserving exact C-ABI status, memory error, and migration facts.
    """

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

    # Shared `mojo_effect_bridge::abi::BridgeStatus` discriminants for codes that differ from `SqlStatus`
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
        """Translate a `mojo_effect_bridge::abi::BridgeStatus` code into `SqlError`.

        Codes `2..=7` (`Invalid`, `Memory*`) share identical discriminants with `SqlStatus`,
        while `Cancelled` (`11`), `Defect` (`12`), and `Config` (`13`) map to `SqlError` codes
        `27`, `28`, and `22` respectively.
        """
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
    def commit_outcome_unknown() -> Self:
        return Self.from_status(Self.CommitOutcomeUnknown)

    @staticmethod
    def replica_not_authoritative() -> Self:
        return Self.from_status(Self.ReplicaNotAuthoritative)

    @staticmethod
    def consumed() -> Self:
        return Self.from_status(Self.Consumed)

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
        match self.code:
            case == Self.Invalid:
                writer.write("SqlError.Invalid")
            case == Self.MemoryNoSlot:
                writer.write("SqlError.MemoryNoSlot")
            case == Self.MemoryTooLarge:
                writer.write("SqlError.MemoryTooLarge")
            case == Self.MemoryBudget:
                writer.write("SqlError.MemoryBudget")
            case == Self.MemoryClosed:
                writer.write("SqlError.MemoryClosed")
            case == Self.MemoryBusy:
                writer.write("SqlError.MemoryBusy")
            case == Self.RowAbsent:
                writer.write("SqlError.RowAbsent")
            case == Self.Constraint:
                writer.write("SqlError.Constraint")
            case == Self.Provider:
                writer.write("SqlError.Provider")
            case == Self.Decode:
                writer.write("SqlError.Decode")
            case == Self.CommitOutcomeUnknown:
                writer.write("SqlError.CommitOutcomeUnknown")
            case == Self.ReplicaNotAuthoritative:
                writer.write("SqlError.ReplicaNotAuthoritative")
            case == Self.MaintenanceRequired:
                writer.write("SqlError.MaintenanceRequired")
            case == Self.InactiveSession:
                writer.write("SqlError.InactiveSession")
            case == Self.Consumed:
                writer.write("SqlError.Consumed")
            case == Self.RowLimit:
                writer.write("SqlError.RowLimit")
            case == Self.Migration:
                writer.write("SqlError.Migration")
            case == Self.Cleanup:
                writer.write("SqlError.Cleanup")
            case == Self.Identifier:
                writer.write("SqlError.Identifier")
            case == Self.Binding:
                writer.write("SqlError.Binding")
            case == Self.Config:
                writer.write("SqlError.Config")
            case == Self.NativeMemoryUnacknowledged:
                writer.write("SqlError.NativeMemoryUnacknowledged")
            case == Self.PreparedRowNoSlot:
                writer.write("SqlError.PreparedRowNoSlot")
            case == Self.PreparedRowCapacity:
                writer.write("SqlError.PreparedRowCapacity")
            case == Self.UnsupportedFeature:
                writer.write("SqlError.UnsupportedFeature")
            case == Self.Cancelled:
                writer.write("SqlError.Cancelled")
            case _:
                writer.write("SqlError.Defect")
