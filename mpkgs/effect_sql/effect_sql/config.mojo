"""Explicit consumer-owned SQL capacities, 7-partition segment budget, and native Turso options.

ZERO hardcoded library default capacities or hidden budgets exist here: every capacity,
segment partition cap, and native-memory honesty acknowledgement is supplied explicitly
by the consumer executable. Native Turso MVCC (`journal_mode = 'mvcc'`, `BEGIN CONCURRENT`),
local encryption, remote/partial sync, and all 9 experimental feature flags are exposed cleanly.
"""

from effect.core.capture import UnsafeAuditedCapture
from .errors import SqlError


enum SqlTransactionMode(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Typed Turso transaction begin mode matching `effect_sql::SqlTransactionMode`.

    `concurrent` executes Turso's native MVCC `BEGIN CONCURRENT` for optimistic
    concurrent writers when opened with `SqlConnectOptions(..., mvcc=True)`.
    """

    case deferred
    case immediate
    case exclusive
    case concurrent

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @inline(.always)
    def wire_code(self) -> UInt8:
        match self:
            case .deferred:
                return UInt8(0)
            case .immediate:
                return UInt8(1)
            case .exclusive:
                return UInt8(2)
            case .concurrent:
                return UInt8(3)

    @inline(.always)
    def __eq__(self, other: Self) -> Bool:
        return self.wire_code() == other.wire_code()

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .deferred:
                writer.write("SqlTransactionMode.deferred")
            case .immediate:
                writer.write("SqlTransactionMode.immediate")
            case .exclusive:
                writer.write("SqlTransactionMode.exclusive")
            case .concurrent:
                writer.write("SqlTransactionMode.concurrent")


enum RecoveryDecision(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Operator recovery decision settled inside an exclusive migration recovery transaction."""

    case abort
    case step_applied
    case step_not_applied

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @inline(.always)
    def wire_code(self) -> UInt8:
        match self:
            case .abort:
                return UInt8(0)
            case .step_applied:
                return UInt8(1)
            case .step_not_applied:
                return UInt8(2)

    @inline(.always)
    def __eq__(self, other: Self) -> Bool:
        return self.wire_code() == other.wire_code()

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .abort:
                writer.write("RecoveryDecision.abort")
            case .step_applied:
                writer.write("RecoveryDecision.step_applied")
            case .step_not_applied:
                writer.write("RecoveryDecision.step_not_applied")


enum SqlColType(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Compile-time SQL column type for `SqlSchema` tables, foreign keys, and typed queries."""

    case null
    case integer
    case real
    case text
    case blob
    case boolean

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @inline(.always)
    def _discriminant(self) -> UInt8:
        match self:
            case .null:
                return UInt8(0)
            case .integer:
                return UInt8(1)
            case .real:
                return UInt8(2)
            case .text:
                return UInt8(3)
            case .blob:
                return UInt8(4)
            case .boolean:
                return UInt8(5)

    @inline(.always)
    def __eq__(self, other: Self) -> Bool:
        return self._discriminant() == other._discriminant()

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .null:
                writer.write("NULL")
            case .integer:
                writer.write("INTEGER")
            case .real:
                writer.write("REAL")
            case .text:
                writer.write("TEXT")
            case .blob:
                writer.write("BLOB")
            case .boolean:
                writer.write("BOOLEAN")


enum TursoExperimentalFeature(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Native Turso experimental engine feature flags matching `SQL_EXP_*`."""

    case attach
    case custom_types
    case generated_columns
    case index_method
    case materialized_views
    case multiprocess_wal
    case mvcc_passive_checkpoint
    case vacuum
    case without_rowid

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @inline(.always)
    def bit(self) -> UInt32:
        match self:
            case .attach:
                return UInt32(1) << UInt32(0)
            case .custom_types:
                return UInt32(1) << UInt32(1)
            case .generated_columns:
                return UInt32(1) << UInt32(2)
            case .index_method:
                return UInt32(1) << UInt32(3)
            case .materialized_views:
                return UInt32(1) << UInt32(4)
            case .multiprocess_wal:
                return UInt32(1) << UInt32(5)
            case .mvcc_passive_checkpoint:
                return UInt32(1) << UInt32(6)
            case .vacuum:
                return UInt32(1) << UInt32(7)
            case .without_rowid:
                return UInt32(1) << UInt32(8)

    @inline(.always)
    def __eq__(self, other: Self) -> Bool:
        return self.bit() == other.bit()

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .attach:
                writer.write("TursoExperimentalFeature.attach")
            case .custom_types:
                writer.write("TursoExperimentalFeature.custom_types")
            case .generated_columns:
                writer.write("TursoExperimentalFeature.generated_columns")
            case .index_method:
                writer.write("TursoExperimentalFeature.index_method")
            case .materialized_views:
                writer.write("TursoExperimentalFeature.materialized_views")
            case .multiprocess_wal:
                writer.write("TursoExperimentalFeature.multiprocess_wal")
            case .mvcc_passive_checkpoint:
                writer.write("TursoExperimentalFeature.mvcc_passive_checkpoint")
            case .vacuum:
                writer.write("TursoExperimentalFeature.vacuum")
            case .without_rowid:
                writer.write("TursoExperimentalFeature.without_rowid")


enum SqlOperationKind(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Redacted SQL telemetry operation kind matching `effect_sql::SqlOperation`."""

    case execute
    case query
    case first
    case scalar
    case fold
    case batch
    case transaction
    case savepoint
    case migration

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @inline(.always)
    def wire_code(self) -> UInt8:
        match self:
            case .execute:
                return UInt8(0)
            case .query:
                return UInt8(1)
            case .first:
                return UInt8(2)
            case .scalar:
                return UInt8(3)
            case .fold:
                return UInt8(4)
            case .batch:
                return UInt8(5)
            case .transaction:
                return UInt8(6)
            case .savepoint:
                return UInt8(7)
            case .migration:
                return UInt8(8)

    @staticmethod
    @inline(.always)
    def from_wire(code: UInt8) -> Self:
        match code:
            case == UInt8(0):
                return .execute
            case == UInt8(1):
                return .query
            case == UInt8(2):
                return .first
            case == UInt8(3):
                return .scalar
            case == UInt8(4):
                return .fold
            case == UInt8(5):
                return .batch
            case == UInt8(6):
                return .transaction
            case == UInt8(7):
                return .savepoint
            case _:
                return .migration

    @inline(.always)
    def __eq__(self, other: Self) -> Bool:
        return self.wire_code() == other.wire_code()

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .execute:
                writer.write("SqlOperationKind.execute")
            case .query:
                writer.write("SqlOperationKind.query")
            case .first:
                writer.write("SqlOperationKind.first")
            case .scalar:
                writer.write("SqlOperationKind.scalar")
            case .fold:
                writer.write("SqlOperationKind.fold")
            case .batch:
                writer.write("SqlOperationKind.batch")
            case .transaction:
                writer.write("SqlOperationKind.transaction")
            case .savepoint:
                writer.write("SqlOperationKind.savepoint")
            case .migration:
                writer.write("SqlOperationKind.migration")


@fieldwise_init
struct SqlTokioConfig(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Explicit configuration for a standalone regional `effect_tokio` runtime.

    Matches `mojo_effect_bridge::abi::MojoTokioConfig` (40 bytes, align 4). Every
    admission limit and prepared diagnostic bound is required explicitly from the consumer.
    """

    # Authoritative floor matching `mojo_effect_bridge::tokio_runtime::MIN_WORKER_THREADS`
    # (multi-thread Tokio requires >= 2 workers so `block_in_place` never starves I/O).
    comptime MIN_WORKER_THREADS = UInt32(2)

    var worker_threads: UInt32
    var max_blocking_threads: UInt32
    var task_admission_limit: UInt32
    var blocking_admission_limit: UInt32
    var prepared_timers: UInt32
    var install_os_signal_cancel: Bool
    var diag_entries: UInt32
    var diag_messages: UInt32
    var diag_bytes_per_message: UInt32
    var diag_snapshots: UInt32

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def validate(self) raises SqlError:
        """Validate all required non-zero Tokio worker, admission, and diagnostic bounds.
        """
        if (
            self.worker_threads < Self.MIN_WORKER_THREADS
            or self.max_blocking_threads == UInt32(0)
            or self.task_admission_limit == UInt32(0)
            or self.blocking_admission_limit == UInt32(0)
            or self.diag_entries == UInt32(0)
            or self.diag_messages == UInt32(0)
            or self.diag_bytes_per_message == UInt32(0)
            or self.diag_snapshots == UInt32(0)
        ):
            raise SqlError.config()


@fieldwise_init
struct SqlCapacities(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Explicit physical capacities for every prepared SQL subsystem (zero defaults).
    """

    var max_connections: UInt32
    var sessions: UInt32
    var frames_per_session: UInt32
    var row_lanes: UInt32
    var rows_per_lane: UInt32
    var max_columns_per_row: UInt32
    var bytes_per_row: UInt32
    var column_name_bytes: UInt32
    var column_type_bytes: UInt32
    var prepared_statements: UInt32
    var statement_sql_bytes: UInt32
    var statement_bindings: UInt32
    var statement_binding_bytes: UInt32
    var prepared_batches: UInt32
    var statements_per_batch: UInt32
    var result_outputs: UInt32
    var rows_per_output: UInt32
    var cleanup_buffers: UInt32
    var cleanup_retained_entries: UInt32
    var panic_slots: UInt32
    var panic_bytes_per_message: UInt32
    var recipe_frames: UInt32

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def validate(self) raises SqlError:
        """Verify required non-zero SQL capacities matching `effect_sql_bridge::demand`.
        """
        if (
            self.max_connections == UInt32(0)
            or self.sessions == UInt32(0)
            or self.frames_per_session == UInt32(0)
            or self.row_lanes == UInt32(0)
            or self.rows_per_lane == UInt32(0)
            or self.max_columns_per_row == UInt32(0)
            or self.prepared_statements == UInt32(0)
            or self.statement_sql_bytes == UInt32(0)
            or self.prepared_batches == UInt32(0)
            or self.statements_per_batch == UInt32(0)
            or self.result_outputs == UInt32(0)
            or self.rows_per_output == UInt32(0)
            or self.cleanup_buffers == UInt32(0)
            or self.recipe_frames == UInt32(0)
            or (
                self.panic_slots > UInt32(0)
                and self.panic_bytes_per_message == UInt32(0)
            )
        ):
            raise SqlError.invalid()


@fieldwise_init
struct SqlSegmentBudget(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Consumer-assigned fixed byte budget across the 7 physically disjoint SQL partitions.

    Every byte is carved inside consumer's dedicated `Region[SqlSegment]`:
    `sql.meta`, `sql.sessions`, `sql.row_lanes`, `sql.statements`,
    `sql.batches`, `sql.rows`, and `sql.cleanup`.
    """

    var total_segment_bytes: Int
    var alignment: Int
    var meta_bytes: Int
    var sessions_bytes: Int
    var row_lanes_bytes: Int
    var statements_bytes: Int
    var batches_bytes: Int
    var rows_bytes: Int
    var cleanup_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def sub_partition_sum(self) -> Int:
        return (
            self.meta_bytes
            + self.sessions_bytes
            + self.row_lanes_bytes
            + self.statements_bytes
            + self.batches_bytes
            + self.rows_bytes
            + self.cleanup_bytes
        )


struct SqlConnectOptions(Copyable, Movable, UnsafeAuditedCapture):
    """Explicit native Turso connection options preserving `validate_native_memory` honesty.

    `acknowledge_native_turso_memory` MUST be set to `True` explicitly by the consumer to
    acknowledge that Turso's native VDBE/parser/page-cache/SDK allocations live outside the
    regional SQL pools (passing `False` triggers `SqlError.NativeMemoryUnacknowledged`).
    Set `mvcc=True` for file-backed Turso databases to enable `journal_mode = 'mvcc'` and
    optimistic concurrent writers via `SqlTransactionMode.concurrent` (`BEGIN CONCURRENT`).
    """

    var url_or_path: String
    var statement_cache_capacity: UInt32
    var busy_timeout_ms: UInt32
    var foreign_keys: Bool
    var create_if_missing: Bool
    var read_only: Bool
    var experimental_fts: Bool
    var acknowledge_native_turso_memory: Bool
    var in_memory: Bool
    var sync_remote_url: String
    var sync_auth_token: String
    var mvcc: Bool
    var encryption_cipher: String
    var encryption_hexkey: String
    var sync_client_name: String
    var sync_long_poll_timeout_ms: UInt64
    var sync_bootstrap_if_empty: Bool
    var sync_logical_mvcc_pull: Int8
    var experimental_features_mask: UInt32

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var url_or_path: String,
        statement_cache_capacity: UInt32,
        busy_timeout_ms: UInt32,
        foreign_keys: Bool,
        create_if_missing: Bool,
        read_only: Bool,
        experimental_fts: Bool,
        acknowledge_native_turso_memory: Bool,
        in_memory: Bool,
        var sync_remote_url: String,
        var sync_auth_token: String,
        mvcc: Bool = False,
        var encryption_cipher: String = String(""),
        var encryption_hexkey: String = String(""),
        var sync_client_name: String = String(""),
        sync_long_poll_timeout_ms: UInt64 = UInt64(0),
        sync_bootstrap_if_empty: Bool = True,
        sync_logical_mvcc_pull: Int8 = Int8(-1),
        experimental_features_mask: UInt32 = UInt32(0),
    ):
        self.url_or_path = url_or_path^
        self.statement_cache_capacity = statement_cache_capacity
        self.busy_timeout_ms = busy_timeout_ms
        self.foreign_keys = foreign_keys
        self.create_if_missing = create_if_missing
        self.read_only = read_only
        self.experimental_fts = experimental_fts
        self.acknowledge_native_turso_memory = acknowledge_native_turso_memory
        self.in_memory = in_memory
        self.sync_remote_url = sync_remote_url^
        self.sync_auth_token = sync_auth_token^
        self.mvcc = mvcc
        self.encryption_cipher = encryption_cipher^
        self.encryption_hexkey = encryption_hexkey^
        self.sync_client_name = sync_client_name^
        self.sync_long_poll_timeout_ms = sync_long_poll_timeout_ms
        self.sync_bootstrap_if_empty = sync_bootstrap_if_empty
        self.sync_logical_mvcc_pull = sync_logical_mvcc_pull
        self.experimental_features_mask = experimental_features_mask

    def __init__(out self, *, copy: Self):
        self.url_or_path = copy.url_or_path.copy()
        self.statement_cache_capacity = copy.statement_cache_capacity
        self.busy_timeout_ms = copy.busy_timeout_ms
        self.foreign_keys = copy.foreign_keys
        self.create_if_missing = copy.create_if_missing
        self.read_only = copy.read_only
        self.experimental_fts = copy.experimental_fts
        self.acknowledge_native_turso_memory = (
            copy.acknowledge_native_turso_memory
        )
        self.in_memory = copy.in_memory
        self.sync_remote_url = copy.sync_remote_url.copy()
        self.sync_auth_token = copy.sync_auth_token.copy()
        self.mvcc = copy.mvcc
        self.encryption_cipher = copy.encryption_cipher.copy()
        self.encryption_hexkey = copy.encryption_hexkey.copy()
        self.sync_client_name = copy.sync_client_name.copy()
        self.sync_long_poll_timeout_ms = copy.sync_long_poll_timeout_ms
        self.sync_bootstrap_if_empty = copy.sync_bootstrap_if_empty
        self.sync_logical_mvcc_pull = copy.sync_logical_mvcc_pull
        self.experimental_features_mask = copy.experimental_features_mask

    def with_experimental(
        mut self, feature: TursoExperimentalFeature
    ) -> None:
        self.experimental_features_mask |= feature.bit()
