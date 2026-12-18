"""Opt-in `mer.includes.sql` module: regional Turso SQL (`mpkgs/effect_sql`), Pyramid
`mer_retry` (`pyramid_retry`), Pyramid `mer_tm` (`pyramid_tm`), and Pyramid/Alembic CLI helpers.

Provides:
- `mer_sql()` / `MerSqlInclude`: compile-time `Configurator` include enabling `MER_EXT_SQL`
  (unlocking `HasSqlClient`, `HasSqlMemory`, `HasSqlTokioRuntime`, and `MerSqlSeg`).
- `MerRetryPolicy`, `MerRetryTween`, `mer_retry[Policy, R]()`: effectful `pyramid_retry` tween
  anchored `over="mer.tm"`, `under=TWEEN_INGRESS` — retries Turso MVCC concurrent write/snapshot
  conflicts and retryable errors up to explicit `Policy.ATTEMPTS`, and NEVER retries
  `CommitOutcomeUnknown`.
- `MerTmPolicy`, `MerTmTween`, `mer_tm[Policy, E, R]()`: effectful `pyramid_tm` tween anchored
  `over=TWEEN_EXCVIEW`, `under="mer.retry, INGRESS"` — manages per-request `MerDbSession` over
  `effect_sql.with_managed_transaction_effect` with explicit `Policy.TX_MODE` (e.g. Turso MVCC
  `SqlTransactionMode.concurrent`), `activate_hook`, `commit_veto`, `.doom()`, and guaranteed
  async `tx.rollback()` + `session.close()` on every exit path.
- `validate_mer_sql_budget`, `prepare_mer_sql`, `prepare_mer_sql_with_shared_tokio`,
  `shutdown_mer_sql`, `run_mer_sql_migrations`, `run_mer_sql_migrate_down` (two-phase
  `plan_down -> down`), `run_mer_sql_migrate_status`, `run_mer_sql_migrate_recover`,
  `run_mer_sql_migrate_verify`, `mer_ensure_migrated_for_serve`, and `MerCliCommand` /
  `MerCliArgs` / `parse_mer_cli_args`.
"""

from effect import (
    Defect,
    Effect,
    EffectConstruction,
    Exit,
    Finalization,
    HasMemory,
    MemoryError,
    PreparedMemory,
    ProviderFailure,
    Refusal,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from asgi import AsgiTokioRuntime
from effect_sql import (
    DirtyMigrationInfo,
    DownPlan,
    DownPlanLease,
    HasSqlClient,
    HasSqlMemory,
    HasSqlTokioRuntime,
    MigrationStep,
    RecoveryDecision,
    SharedTokioRuntime,
    SqlCapacities,
    SqlClient,
    SqlConnectOptions,
    SqlDemand,
    SqlError,
    SqlMemorySnapshot,
    SqlMigrator,
    SqlRecoveryAssessor,
    SqlSegmentBudget,
    SqlTransaction,
    SqlTransactionMode,
    SqlVerificationQuery,
    SqlVerificationReport,
    run_sql_effect_exit,
    verify_catalog_and_queries_effect,
    with_managed_transaction_effect,
    with_recovery_effect,
)
from ..config import (
    ActionAppend,
    ActionEmpty,
    HasMerRequest,
    MER_EXT_SQL,
    MerBudgetError,
    MerDbSession,
    MerSegmentPlan,
    TWEEN_EXCVIEW,
    TWEEN_INGRESS,
    TweenAction,
    env_effect_construction,
    env_fail,
    validate_sql_demand,
)
from ..configurator import Configurator
from ..http import MerError, MerRequest, MerResponse, MerResponseDraft
from ..views import MerCallableTween, MerEnvHandler


# ---------------------------------------------------------------------------
# 1. Compile-Time `Configurator` Includes (`mer_sql`, `mer_retry`, `mer_tm`)
# ---------------------------------------------------------------------------

comptime MER_RETRY_TWEEN_NAME: StaticString = StaticString("mer.retry")
comptime MER_TM_TWEEN_NAME: StaticString = StaticString("mer.tm")

comptime MerSqlInclude = Configurator[ActionEmpty, MER_EXT_SQL]


def mer_sql() -> MerSqlInclude:
    """Return the opt-in `Configurator` include enabling `MER_EXT_SQL` (`HasSqlClient`).
    """
    return MerSqlInclude()


# ---------------------------------------------------------------------------
# 2. Pyramid `pyramid_retry` (`MerRetryPolicy`, `MerRetryTween`, `mer_retry`)
# ---------------------------------------------------------------------------


trait MerRetryPolicy:
    """Consumer-defined Pyramid `pyramid_retry` policy with explicit `ATTEMPTS` (0 hidden defaults).
    """

    comptime Err: Movable & Deinitable
    comptime ATTEMPTS: Int

    @staticmethod
    def is_retryable(err: MerError[Self.Err]) -> Bool: ...


comptime _MerRetryStepFn[
    Policy: MerRetryPolicy,
    R: HasMerRequest & Deinitable,
] = def(
    mut R, MerEnvHandler[Policy.Err, R], Int
) thin -> Effect[MerResponse, MerError[Policy.Err], R]


struct _MerRetryAttemptCap[
    Policy: MerRetryPolicy,
    R: HasMerRequest & Deinitable,
](Movable, UnsafeAuditedCapture):
    var next: MerEnvHandler[Self.Policy.Err, Self.R]
    var retry_step: _MerRetryStepFn[Self.Policy, Self.R]
    var remaining: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        next: MerEnvHandler[Self.Policy.Err, Self.R],
        retry_step: _MerRetryStepFn[Self.Policy, Self.R],
        remaining: Int,
    ):
        self.next = next
        self.retry_step = retry_step
        self.remaining = remaining


def _mer_retry_on_error[
    Policy: MerRetryPolicy,
    R: HasMerRequest & Deinitable,
](
    cap: _MerRetryAttemptCap[Policy, R],
    var err: MerError[Policy.Err],
    mut env: R,
) -> Effect[MerResponse, MerError[Policy.Err], R]:
    # Hard safety invariant: NEVER blindly retry `CommitOutcomeUnknown`!
    if err.is_commit_outcome_unknown():
        return env_fail[MerResponse, Policy.Err, R](env, err^)
    if cap.remaining > 1 and Policy.is_retryable(err):
        if env.has_request_state():
            env.mer_request().response = MerResponseDraft()
        return cap.retry_step(env, cap.next, cap.remaining - 1)
    return env_fail[MerResponse, Policy.Err, R](env, err^)


def _run_mer_retry_attempt[
    Policy: MerRetryPolicy,
    R: HasMerRequest & Deinitable,
](
    mut env: R,
    next: MerEnvHandler[Policy.Err, R],
    remaining: Int,
) -> Effect[MerResponse, MerError[Policy.Err], R]:
    if remaining <= 1:
        return next(env)
    var c: EffectConstruction[MerError[Policy.Err], R]
    try:
        c = env_effect_construction[Policy.Err, R](env)
    except mem_err:
        return Effect[MerResponse, MerError[Policy.Err], R].refused(
            mem_err^, _tm_on_memory_err[Policy.Err]
        )
    return next(env).catch_all_with_storage[
        _MerRetryAttemptCap[Policy, R],
        _mer_retry_on_error[Policy, R],
    ](
        c,
        _MerRetryAttemptCap[Policy, R](
            next, _run_mer_retry_attempt[Policy, R], remaining
        ),
    )


struct MerRetryTween[
    Policy: MerRetryPolicy,
    R: HasMerRequest & Deinitable,
](MerCallableTween):
    """Effectful Pyramid `pyramid_retry` tween (`over="mer.tm"`, `under=TWEEN_INGRESS`).

    Retries Turso MVCC concurrent write/snapshot conflicts and consumer-designated retryable
    errors up to explicit `Policy.ATTEMPTS`, resetting staged response drafts between attempts
    and unconditionally refusing to retry `CommitOutcomeUnknown`.
    """

    comptime Err = Self.Policy.Err
    comptime Env = Self.R

    @staticmethod
    def apply(
        mut env: Self.Env,
        next: MerEnvHandler[Self.Err, Self.Env],
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        comptime assert (
            Self.Policy.ATTEMPTS >= 1
        ), "MerRetryPolicy.ATTEMPTS must be >= 1 (zero silent clamps)"
        comptime if Self.Policy.ATTEMPTS == 1:
            return next(env)
        return _run_mer_retry_attempt[Self.Policy, Self.R](
            env, next, Self.Policy.ATTEMPTS
        )


comptime MerRetryInclude[
    Policy: MerRetryPolicy,
    R: HasMerRequest & Deinitable,
] = Configurator[
    ActionAppend[
        ActionEmpty,
        TweenAction[
            MER_RETRY_TWEEN_NAME,
            MerRetryTween[Policy, R],
            MER_TM_TWEEN_NAME,
            TWEEN_INGRESS,
        ],
    ],
    MER_EXT_SQL,
]


def mer_retry[
    Policy: MerRetryPolicy,
    R: HasMerRequest & Deinitable,
]() -> MerRetryInclude[Policy, R]:
    """Return the Pyramid `pyramid_retry` include anchored `over="mer.tm"`, `under=TWEEN_INGRESS`.
    """
    comptime assert (
        Policy.ATTEMPTS >= 1
    ), "mer_retry requires MerRetryPolicy.ATTEMPTS >= 1"
    return MerRetryInclude[Policy, R]()


# ---------------------------------------------------------------------------
# 3. Pyramid `pyramid_tm` (`MerTmPolicy`, `MerTmTween`, `mer_tm`)
# ---------------------------------------------------------------------------


trait MerTmPolicy:
    """Consumer-defined Pyramid `pyramid_tm` policy with explicit Turso transaction mode.

    - `TX_MODE`: explicit `effect_sql.SqlTransactionMode` (e.g. `.concurrent` for native Turso
      MVCC `BEGIN CONCURRENT`, `.deferred`, `.immediate`, or `.exclusive`).
    - `activate_hook(req)`: return `False` to skip opening a transaction for static/SSE/read-only
      routes (mirrors `pyramid_tm`'s `tm.activate_hook`).
    - `commit_veto(req, resp)`: return `True` to roll back the transaction while still returning
      `resp` to the client (mirrors `pyramid_tm`'s `tm.commit_veto`).
    """

    comptime TX_MODE: SqlTransactionMode

    @staticmethod
    def activate_hook(req: MerRequest) -> Bool: ...

    @staticmethod
    def commit_veto(req: MerRequest, resp: MerResponse) -> Bool: ...


struct _MerTmNextCap[
    E: Movable & Deinitable,
    R: HasMerRequest & HasSqlClient & Deinitable,
](Movable, UnsafeAuditedCapture):
    var next: MerEnvHandler[Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, next: MerEnvHandler[Self.E, Self.R]):
        self.next = next


def _tm_map_sql_err[E: Movable & Deinitable](err: SqlError) -> MerError[E]:
    return MerError[E].from_sql(err)


def _tm_on_memory_err[
    E: Movable & Deinitable
](err: MemoryError) -> MerError[E]:
    return MerError[E].from_memory(err)


def _tm_run_body[
    E: Movable & Deinitable,
    R: HasMerRequest & HasSqlClient & Deinitable,
](
    var cap: _MerTmNextCap[E, R],
    ref tx: SqlTransaction,
    mut env: R,
) -> Effect[MerResponse, MerError[E], R]:
    if env.has_request_state():
        env.mer_request_state().bind_db_session(
            MerDbSession.from_transaction(tx)
        )
    return cap.next(env)


def _tm_check_veto[
    Policy: MerTmPolicy,
    R: HasMerRequest & HasSqlClient & Deinitable,
](ref resp: MerResponse, mut env: R) -> Bool:
    if not env.has_request_state():
        return True
    if env.mer_request_state().is_db_session_doomed():
        return True
    return Policy.commit_veto(env.mer_request(), resp)


def _tm_clear_session[
    R: HasMerRequest & HasSqlClient & Deinitable,
](mut env: R):
    if env.has_request_state():
        env.mer_request_state().clear_db_session()


struct MerTmTween[
    Policy: MerTmPolicy,
    E: Movable & Deinitable,
    R: HasMerRequest & HasSqlClient & Deinitable,
](MerCallableTween):
    """Effectful Pyramid `pyramid_tm` tween (`over=TWEEN_EXCVIEW`, `under="mer.retry, INGRESS"`).

    Delegates 100% of session acquisition, typed Turso `begin_transaction(Policy.TX_MODE)`,
    vetoable commit/rollback (`CommitOutcomeUnknown`-preserving), and unconditional async
    rollback + `session.close()` finalization directly to `effect_sql.with_managed_transaction_effect`.
    """

    comptime Err = Self.E
    comptime Env = Self.R

    @staticmethod
    def apply(
        mut env: Self.Env,
        next: MerEnvHandler[Self.Err, Self.Env],
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        if env.has_request_state() and not Self.Policy.activate_hook(
            env.mer_request()
        ):
            return next(env)
        var c: EffectConstruction[MerError[Self.Err], Self.Env]
        try:
            c = env_effect_construction[Self.Err, Self.Env](env)
        except mem_err:
            return Effect[MerResponse, MerError[Self.Err], Self.Env].refused(
                mem_err^, _tm_on_memory_err[Self.Err]
            )
        return with_managed_transaction_effect[
            _MerTmNextCap[Self.Err, Self.Env],
            MerResponse,
            MerError[Self.Err],
            Self.Env,
            _tm_map_sql_err[Self.Err],
            _tm_on_memory_err[Self.Err],
            _tm_run_body[Self.Err, Self.Env],
            _tm_check_veto[Self.Policy, Self.Env],
            _tm_clear_session[Self.Env],
        ](
            c,
            env.sql_client(),
            Self.Policy.TX_MODE,
            _MerTmNextCap[Self.Err, Self.Env](next),
        )


comptime MerTmInclude[
    Policy: MerTmPolicy,
    E: Movable & Deinitable,
    R: HasMerRequest & HasSqlClient & Deinitable,
] = Configurator[
    ActionAppend[
        ActionEmpty,
        TweenAction[
            MER_TM_TWEEN_NAME,
            MerTmTween[Policy, E, R],
            TWEEN_EXCVIEW,
            StaticString("mer.retry, INGRESS"),
        ],
    ],
    MER_EXT_SQL,
]


def mer_tm[
    Policy: MerTmPolicy,
    E: Movable & Deinitable,
    R: HasMerRequest & HasSqlClient & Deinitable,
]() -> MerTmInclude[Policy, E, R]:
    """Return the Pyramid `pyramid_tm` include anchored `over=TWEEN_EXCVIEW`, `under="mer.retry, INGRESS"`.
    """
    return MerTmInclude[Policy, E, R]()


# ---------------------------------------------------------------------------
# 4. Internal Zero-Leak Migration Runner Environment & Error Visitors
# ---------------------------------------------------------------------------


def _mer_sql_on_memory(err: MemoryError) -> SqlError:
    return SqlError.from_memory(err)


def _mer_sql_from_expected(err: SqlError) -> SqlError:
    return err


def _mer_sql_from_refusal(r: Refusal) -> SqlError:
    return SqlError.from_refusal(r)


def _mer_sql_from_interrupted() -> SqlError:
    return SqlError.cancelled()


def _mer_sql_from_provider(p: ProviderFailure) -> SqlError:
    _ = p
    return SqlError.from_status(SqlError.Provider)


def _mer_sql_from_defect(d: Defect) -> SqlError:
    _ = d
    return SqlError.defect()


def _mer_sql_from_finalized(f: Finalization[SqlError]) -> SqlError:
    _ = f
    return SqlError.from_status(SqlError.Cleanup)


def _unwrap_sql_exit[
    A: Movable & Deinitable
](var exit: Exit[A, SqlError]) raises SqlError -> A:
    try:
        return exit^.take()
    except reason:
        raise reason.visit[SqlError](
            _mer_sql_from_expected,
            _mer_sql_from_refusal,
            _mer_sql_from_interrupted,
            _mer_sql_from_provider,
            _mer_sql_from_defect,
            _mer_sql_from_finalized,
        )


struct _MerMigrationSqlEnv(
    HasSqlMemory, HasSqlTokioRuntime, UnsafeAuditedCapture
):
    """Minimal consumer-backed Effect environment for executing CLI/startup `SqlMigrator` ops.
    """

    var control_mem: PreparedMemory
    var sql_alloc: RegionAllocator
    var tokio_rt: SharedTokioRuntime

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var control_mem: PreparedMemory,
        var sql_alloc: RegionAllocator,
        var tokio_rt: SharedTokioRuntime,
    ):
        self.control_mem = control_mem^
        self.sql_alloc = sql_alloc^
        self.tokio_rt = tokio_rt^

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.control_mem

    def sql_control_memory(ref self) -> ref[self] PreparedMemory:
        return self.control_mem

    def sql_segment_allocator(ref self) -> ref[self] RegionAllocator:
        return self.sql_alloc

    def sql_tokio_runtime(ref self) -> ref[self] SharedTokioRuntime:
        return self.tokio_rt


# ---------------------------------------------------------------------------
# 5. Runtime Bundle & Prepare / Migrate / CLI Helpers
# ---------------------------------------------------------------------------


struct MerSqlRuntime(Movable, UnsafeAuditedCapture):
    """Owned SQL runtime pairing the shared `SharedTokioRuntime` handle with `SqlClient`.

    Guarantees zero duplicate Tokio thread pools when prepared from an `AsgiTokioRuntime`.
    """

    var shared_tokio: SharedTokioRuntime
    var client: SqlClient

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var shared_tokio: SharedTokioRuntime,
        var client: SqlClient,
    ):
        self.shared_tokio = shared_tokio^
        self.client = client^

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.shared_tokio.try_clone(), self.client.try_clone())

    def close(self):
        """Close the underlying `SqlClient` pool explicitly (idempotent)."""
        self.client.close()

    def memory_report(self) raises SqlError -> SqlMemorySnapshot:
        """Snapshot exact active/peak usage across all 7 SQL partitions."""
        return self.client.memory_report()

    def into_parts(deinit self) -> Tuple[SharedTokioRuntime, SqlClient]:
        return (self.shared_tokio^, self.client^)


def validate_mer_sql_budget(
    plan: MerSegmentPlan,
    sql_caps: SqlCapacities,
) raises MerBudgetError -> SqlDemand:
    """Validate `plan`'s `MerSqlSeg` bytes & alignment against exact `query_sql_demand`.
    """
    return validate_sql_demand(plan, sql_caps)


def prepare_mer_sql(
    asgi_rt: AsgiTokioRuntime,
    sql_alloc: RegionAllocator,
    control_mem: PreparedMemory,
    sql_budget: SqlSegmentBudget,
    sql_caps: SqlCapacities,
    connect_opts: SqlConnectOptions,
) raises SqlError -> MerSqlRuntime:
    """Prepare `SqlClient` inside `sql_alloc` sharing `asgi_rt`'s Tokio pool (zero duplicate pools).
    """
    var shared_tokio = SharedTokioRuntime.from_owned_raw(
        asgi_rt.shared_tokio_handle(), control_mem
    )
    var client = SqlClient.open(
        sql_alloc,
        control_mem,
        shared_tokio,
        sql_caps,
        sql_budget,
        connect_opts,
    )
    return MerSqlRuntime(shared_tokio^, client^)


def prepare_mer_sql_with_shared_tokio(
    shared_tokio: SharedTokioRuntime,
    sql_alloc: RegionAllocator,
    control_mem: PreparedMemory,
    sql_budget: SqlSegmentBudget,
    sql_caps: SqlCapacities,
    connect_opts: SqlConnectOptions,
) raises SqlError -> SqlClient:
    """Open `SqlClient` inside `sql_alloc` over an already-attached `SharedTokioRuntime`.
    """
    return SqlClient.open(
        sql_alloc,
        control_mem,
        shared_tokio,
        sql_caps,
        sql_budget,
        connect_opts,
    )


def _clone_migration_env(
    shared_tokio: SharedTokioRuntime,
    sql_alloc: RegionAllocator,
    control_mem: PreparedMemory,
) raises SqlError -> Tuple[
    EffectConstruction[SqlError, _MerMigrationSqlEnv], _MerMigrationSqlEnv
]:
    try:
        var ctrl_c = control_mem.try_clone()
        var ctrl_env = control_mem.try_clone()
        var alloc_env = sql_alloc.try_clone()
        var tokio_env = shared_tokio.try_clone()
        return (
            EffectConstruction[SqlError, _MerMigrationSqlEnv](
                ctrl_c^, _mer_sql_on_memory
            ),
            _MerMigrationSqlEnv(ctrl_env^, alloc_env^, tokio_env^),
        )
    except mem_err:
        raise SqlError.from_memory(mem_err)


def run_mer_sql_migrations(
    client: SqlClient,
    shared_tokio: SharedTokioRuntime,
    sql_alloc: RegionAllocator,
    control_mem: PreparedMemory,
    journal_name: StaticString,
    steps: List[MigrationStep],
) raises SqlError -> UInt64:
    """Execute checksummed forward `SqlMigrator.migrate_up` at 0% idle CPU on `shared_tokio`.

    Returns the exact number of newly applied migration steps.
    """
    var migrator = SqlMigrator.create(client, journal_name, steps)
    var sql_c, env = _clone_migration_env(shared_tokio, sql_alloc, control_mem)
    var eff = migrator.migrate_up(sql_c)
    var exit = run_sql_effect_exit(eff^, env^)
    _ = sql_c^
    _ = migrator^
    return _unwrap_sql_exit(exit^)


def run_mer_sql_migrate_down(
    client: SqlClient,
    shared_tokio: SharedTokioRuntime,
    sql_alloc: RegionAllocator,
    control_mem: PreparedMemory,
    journal_name: StaticString,
    steps: List[MigrationStep],
    count: Int,
) raises SqlError -> Tuple[List[Int64], UInt64]:
    """Execute two-phase reversible downgrade (`plan_down(count)` -> inspect versions -> `down(plan^)`).

    Fails fast before touching schema if any target step is `Irreversible` or `count < 0`.
    Returns `(rolled_back_versions, rolled_back_count)`.
    """
    if count < 0:
        raise SqlError.invalid()
    var migrator = SqlMigrator.create(client, journal_name, steps)
    var sql_c1, env1 = _clone_migration_env(
        shared_tokio, sql_alloc, control_mem
    )
    var plan_eff = migrator.plan_down(sql_c1, count)
    var plan_exit = run_sql_effect_exit(plan_eff^, env1^)
    _ = sql_c1^
    var plan_lease = _unwrap_sql_exit(plan_exit^)
    var plan = plan_lease^.take()
    var versions: List[Int64]
    try:
        versions = plan.versions()
    except v_err:
        plan^.discard()
        _ = migrator^
        raise v_err
    var sql_c2: EffectConstruction[SqlError, _MerMigrationSqlEnv]
    var env2: _MerMigrationSqlEnv
    try:
        sql_c2, env2 = _clone_migration_env(
            shared_tokio, sql_alloc, control_mem
        )
    except c_err:
        plan^.discard()
        _ = migrator^
        raise c_err
    var down_eff = migrator.down(sql_c2, plan^)
    var down_exit = run_sql_effect_exit(down_eff^, env2^)
    _ = sql_c2^
    _ = migrator^
    var applied = _unwrap_sql_exit(down_exit^)
    return (versions^, applied)


struct MerSqlMigrationStatus(Copyable, Movable, UnsafeAuditedCapture):
    """Snapshot of dirty migration status and pending forward migration versions."""

    var dirty: DirtyMigrationInfo
    var pending_versions: List[Int64]

    @staticmethod
    @inline(.always)
    def audit_capture():
        DirtyMigrationInfo.audit_capture()

    def __init__(
        out self,
        dirty: DirtyMigrationInfo,
        var pending_versions: List[Int64],
    ):
        self.dirty = dirty.copy()
        self.pending_versions = pending_versions^

    def __init__(out self, *, copy: Self):
        self.dirty = copy.dirty.copy()
        self.pending_versions = copy.pending_versions.copy()

    def is_clean_and_current(self) -> Bool:
        return (not self.dirty.present) and len(self.pending_versions) == 0


def run_mer_sql_migrate_status(
    client: SqlClient,
    shared_tokio: SharedTokioRuntime,
    sql_alloc: RegionAllocator,
    control_mem: PreparedMemory,
    journal_name: StaticString,
    steps: List[MigrationStep],
) raises SqlError -> MerSqlMigrationStatus:
    """Inspect live dirty migration state (`inspect_dirty_effect`) and pending steps (`plan_up`).
    """
    var migrator = SqlMigrator.create(client, journal_name, steps)
    var sql_c1, env1 = _clone_migration_env(
        shared_tokio, sql_alloc, control_mem
    )
    var dirty_exit = run_sql_effect_exit(
        migrator.inspect_dirty_effect(sql_c1), env1^
    )
    _ = sql_c1^
    var dirty = _unwrap_sql_exit(dirty_exit^)
    var pending = List[Int64]()
    if not dirty.present:
        var sql_c2, env2 = _clone_migration_env(
            shared_tokio, sql_alloc, control_mem
        )
        var plan_exit = run_sql_effect_exit(migrator.plan_up(sql_c2), env2^)
        _ = sql_c2^
        pending = _unwrap_sql_exit(plan_exit^)
    _ = migrator^
    return MerSqlMigrationStatus(dirty, pending^)


def run_mer_sql_migrate_recover[
    Assessor: SqlRecoveryAssessor
](
    client: SqlClient,
    shared_tokio: SharedTokioRuntime,
    sql_alloc: RegionAllocator,
    control_mem: PreparedMemory,
    journal_name: StaticString,
    steps: List[MigrationStep],
    var ctx: Assessor.Ctx,
) raises SqlError:
    """Execute locked-transaction async recovery (`with_recovery_effect[Assessor]`) over `SqlMigrator`.
    """
    var migrator = SqlMigrator.create(client, journal_name, steps)
    var sql_c: EffectConstruction[SqlError, _MerMigrationSqlEnv]
    var env: _MerMigrationSqlEnv
    try:
        sql_c, env = _clone_migration_env(shared_tokio, sql_alloc, control_mem)
    except c_err:
        _ = ctx^
        _ = migrator^
        raise c_err
    var eff = with_recovery_effect[Assessor, _MerMigrationSqlEnv](
        sql_c, migrator, ctx^
    )
    var exit = run_sql_effect_exit(eff^, env^)
    _ = sql_c^
    _ = migrator^
    _ = _unwrap_sql_exit(exit^)


def run_mer_sql_migrate_recover_decision(
    client: SqlClient,
    shared_tokio: SharedTokioRuntime,
    sql_alloc: RegionAllocator,
    control_mem: PreparedMemory,
    journal_name: StaticString,
    steps: List[MigrationStep],
    decision: RecoveryDecision,
) raises SqlError:
    """Execute an explicit operator `RecoveryDecision` (`mark_applied`, `mark_rolled_back`, `abort`).
    """
    var migrator = SqlMigrator.create(client, journal_name, steps)
    var sql_c, env = _clone_migration_env(shared_tokio, sql_alloc, control_mem)
    var exit = run_sql_effect_exit(migrator.recover(sql_c, decision), env^)
    _ = sql_c^
    _ = migrator^
    _ = _unwrap_sql_exit(exit^)


def run_mer_sql_migrate_verify(
    client: SqlClient,
    shared_tokio: SharedTokioRuntime,
    sql_alloc: RegionAllocator,
    control_mem: PreparedMemory,
    journal_name: String,
    var steps: List[MigrationStep],
    var queries: List[SqlVerificationQuery],
    verify_reversibility: Bool = True,
) raises SqlError -> SqlVerificationReport:
    """Verify full migration catalog (`up -> plan_down -> down -> up`) and live SQL queries via Turso.
    """
    var sql_c: EffectConstruction[SqlError, _MerMigrationSqlEnv]
    var env: _MerMigrationSqlEnv
    try:
        sql_c, env = _clone_migration_env(shared_tokio, sql_alloc, control_mem)
    except c_err:
        _ = steps^
        _ = queries^
        raise c_err
    var eff = verify_catalog_and_queries_effect[_MerMigrationSqlEnv](
        client,
        sql_c,
        journal_name.copy(),
        steps^,
        queries^,
        verify_reversibility=verify_reversibility,
    )
    var exit = run_sql_effect_exit(eff^, env^)
    _ = sql_c^
    return _unwrap_sql_exit(exit^)


def mer_ensure_migrated_for_serve(
    client: SqlClient,
    shared_tokio: SharedTokioRuntime,
    sql_alloc: RegionAllocator,
    control_mem: PreparedMemory,
    journal_name: StaticString,
    steps: List[MigrationStep],
    auto_migrate: Bool = False,
) raises SqlError -> UInt64:
    """Enforce Pyramid/Alembic startup safety for `serve`:
    - Always rejects a dirty migration journal (`SqlError.Migration`).
    - When `auto_migrate == False`, fails fast if any pending migrations exist.
    - When `auto_migrate == True`, executes `run_mer_sql_migrations` and returns applied count.
    """
    var status = run_mer_sql_migrate_status(
        client, shared_tokio, sql_alloc, control_mem, journal_name, steps
    )
    if status.dirty.present:
        raise SqlError.from_status(SqlError.Migration)
    if len(status.pending_versions) == 0:
        return UInt64(0)
    if not auto_migrate:
        raise SqlError.from_status(SqlError.Migration)
    return run_mer_sql_migrations(
        client, shared_tokio, sql_alloc, control_mem, journal_name, steps
    )


def inspect_mer_sql_dirty_migration(
    client: SqlClient,
    journal_name: StaticString,
    steps: List[MigrationStep],
) raises SqlError -> DirtyMigrationInfo:
    """Inspect whether the migration journal contains an incomplete/dirty entry.
    """
    var migrator = SqlMigrator.create(client, journal_name, steps)
    var info = migrator.inspect_dirty()
    _ = migrator^
    return info^


def shutdown_mer_sql(var runtime: MerSqlRuntime):
    """Close `SqlClient` and drop `client` strictly before `shared_tokio` (0-leak teardown).
    """
    var shared_tokio, client = runtime^.into_parts()
    client.close()
    _ = client^
    _ = shared_tokio^


# ---------------------------------------------------------------------------
# 6. Reusable Pyramid / Alembic-Style CLI Subcommand Parser
# ---------------------------------------------------------------------------


enum MerCliCommand(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Canonical Pyramid/Alembic CLI subcommands for `@mpkgs/mer` executables."""

    case serve
    case migrate_up
    case migrate_down
    case migrate_status
    case migrate_recover
    case migrate_verify
    case seed
    case help

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @inline(.always)
    def _disc(self) -> UInt8:
        match self:
            case .serve:
                return UInt8(0)
            case .migrate_up:
                return UInt8(1)
            case .migrate_down:
                return UInt8(2)
            case .migrate_status:
                return UInt8(3)
            case .migrate_recover:
                return UInt8(4)
            case .migrate_verify:
                return UInt8(5)
            case .seed:
                return UInt8(6)
            case .help:
                return UInt8(7)

    @inline(.always)
    def __eq__(self, other: Self) -> Bool:
        return self._disc() == other._disc()

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .serve:
                writer.write("serve")
            case .migrate_up:
                writer.write("migrate up")
            case .migrate_down:
                writer.write("migrate down")
            case .migrate_status:
                writer.write("migrate status")
            case .migrate_recover:
                writer.write("migrate recover")
            case .migrate_verify:
                writer.write("migrate verify")
            case .seed:
                writer.write("seed")
            case .help:
                writer.write("help")


struct MerCliArgs(Copyable, Movable, UnsafeAuditedCapture):
    """Parsed Pyramid/Alembic CLI subcommand and runtime flags."""

    var command: MerCliCommand
    var host: String
    var port: Int
    var db_path: String
    var steps: Int
    var auto_migrate: Bool
    var recovery_decision: RecoveryDecision

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        command: MerCliCommand,
        host: String,
        port: Int,
        db_path: String,
        steps: Int = 1,
        auto_migrate: Bool = False,
        recovery_decision: RecoveryDecision = RecoveryDecision.abort,
    ):
        self.command = command
        self.host = host.copy()
        self.port = port
        self.db_path = db_path.copy()
        self.steps = steps
        self.auto_migrate = auto_migrate
        self.recovery_decision = recovery_decision

    def __init__(out self, *, copy: Self):
        self.command = copy.command
        self.host = copy.host.copy()
        self.port = copy.port
        self.db_path = copy.db_path.copy()
        self.steps = copy.steps
        self.auto_migrate = copy.auto_migrate
        self.recovery_decision = copy.recovery_decision


def _parse_non_negative_int(raw: String, flag_name: StaticString) raises -> Int:
    var b = raw.as_bytes()
    if len(b) == 0:
        raise Error(String("CLI flag ") + String(flag_name) + " requires an integer value")
    var acc = 0
    for i in range(len(b)):
        var c = b[i]
        if c < UInt8(ord("0")) or c > UInt8(ord("9")):
            raise Error(String("CLI flag ") + String(flag_name) + " must be a non-negative integer")
        acc = acc * 10 + Int(c - UInt8(ord("0")))
    return acc


def parse_mer_cli_args(
    args: List[String],
    default_host: String = String("127.0.0.1"),
    default_port: Int = 8080,
    default_db_path: String = String(""),
) raises -> MerCliArgs:
    """Parse `serve`, `migrate up|down|status|recover|verify`, `seed`, and standard flags.

    Supports both explicit subcommands (`app migrate up --db-path ./app.db`,
    `app migrate down --steps 1`, `app seed`, `app serve --host 127.0.0.1 --port 8080`)
    and flag-only invocation (`app --host 127.0.0.1 --port 8080` -> `MerCliCommand.serve`).
    """
    var cmd = MerCliCommand.serve
    var host = default_host.copy()
    var port = default_port
    var db_path = default_db_path.copy()
    var steps = 1
    var auto_migrate = False
    var decision = RecoveryDecision.abort

    var i = 1
    var n = len(args)
    if i < n:
        var first = args[i]
        if first == "help" or first == "--help" or first == "-h":
            return MerCliArgs(MerCliCommand.help, host, port, db_path)
        elif first == "serve":
            cmd = MerCliCommand.serve
            i += 1
        elif first == "seed":
            cmd = MerCliCommand.seed
            i += 1
        elif first == "migrate":
            i += 1
            if i >= n:
                raise Error(
                    "CLI 'migrate' requires a subcommand: up | down | status |"
                    " recover | verify"
                )
            var sub = args[i]
            i += 1
            if sub == "up":
                cmd = MerCliCommand.migrate_up
            elif sub == "down":
                cmd = MerCliCommand.migrate_down
            elif sub == "status":
                cmd = MerCliCommand.migrate_status
            elif sub == "recover":
                cmd = MerCliCommand.migrate_recover
            elif sub == "verify":
                cmd = MerCliCommand.migrate_verify
            else:
                raise Error(
                    String("Unknown migrate subcommand '")
                    + sub
                    + "' (expected up | down | status | recover | verify)"
                )

    while i < n:
        var arg = args[i]
        if arg == "--help" or arg == "-h":
            return MerCliArgs(MerCliCommand.help, host, port, db_path)
        elif arg == "--host":
            if i + 1 >= n:
                raise Error("--host requires a value")
            host = args[i + 1].copy()
            i += 2
        elif arg == "--port":
            if i + 1 >= n:
                raise Error("--port requires a value")
            port = _parse_non_negative_int(args[i + 1], StaticString("--port"))
            i += 2
        elif arg == "--db-path":
            if i + 1 >= n:
                raise Error("--db-path requires a value")
            db_path = args[i + 1].copy()
            i += 2
        elif arg == "--steps":
            if i + 1 >= n:
                raise Error("--steps requires a value")
            steps = _parse_non_negative_int(args[i + 1], StaticString("--steps"))
            i += 2
        elif arg == "--auto-migrate":
            auto_migrate = True
            i += 1
        elif arg == "--mark-applied":
            decision = RecoveryDecision.step_applied
            i += 1
        elif arg == "--mark-rolled-back":
            decision = RecoveryDecision.step_not_applied
            i += 1
        elif arg == "--abort":
            decision = RecoveryDecision.abort
            i += 1
        else:
            raise Error(String("Unknown CLI argument: ") + arg)

    return MerCliArgs(
        command=cmd,
        host=host,
        port=port,
        db_path=db_path,
        steps=steps,
        auto_migrate=auto_migrate,
        recovery_decision=decision,
    )
