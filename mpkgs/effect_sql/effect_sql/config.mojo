"""Explicit consumer-owned SQL capacities, 7-partition segment budget, and connect options.

ZERO hardcoded library default capacities or hidden budgets exist here: every capacity,
segment partition cap, and native-memory honesty acknowledgement is supplied explicitly
by the consumer executable.
"""

from effect.core.capture import UnsafeAuditedCapture
from .errors import SqlError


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


@fieldwise_init
struct SqlConnectOptions(Copyable, Movable, UnsafeAuditedCapture):
    """Explicit Turso/SQLx connection options preserving `validate_native_memory` honesty.

    `acknowledge_native_turso_memory` MUST be set to `True` explicitly by the consumer to
    acknowledge that Turso's native VDBE/parser/page-cache/SDK allocations live outside the
    regional SQL pools (passing `False` triggers `SqlError.NativeMemoryUnacknowledged`).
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

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass
