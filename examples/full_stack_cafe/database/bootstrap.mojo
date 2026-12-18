"""Startup and CLI `Effect` workflows running unified `_sqlx_migrations` and atomic menu seeding."""

from effect import Effect, EffectConstruction
from effect.core.capture import UnsafeAuditedCapture
from effect_sql import HasSqlClient, MigrationStep, SqlBatch, SqlError, SqlMigrator
from mer import HttpError, MerError, mer_on_memory_error
from .models import on_sql_mem
from .schema import build_cafe_migration_steps, build_seed_menu_batch


struct _MigratorKeepalive(Movable, UnsafeAuditedCapture):
    var migrator: SqlMigrator

    @staticmethod
    def audit_capture():
        SqlMigrator.audit_capture()

    def __init__(out self, var migrator: SqlMigrator):
        self.migrator = migrator^


def _sql_err_to_mer[
    E: Movable & Deinitable
](cap: NoneType, var err: SqlError) -> MerError[E]:
    _ = cap
    return MerError[E].http(
        HttpError.internal_server_error(
            String("Cafe SQL startup error: ") + String(err)
        )
    )


def _drop_u64_to_unit(cap: NoneType, var val: UInt64) -> NoneType:
    _ = cap
    _ = val
    return NoneType()


def seed_cafe_menu_only_effect[
    E: Movable & Deinitable, R: HasSqlClient & Deinitable
](mut env: R) -> Effect[NoneType, MerError[E], R]:
    """Idempotently seed `cafe_menu_items` in one atomic `SqlBatch` without running migrations."""
    var mer_c: EffectConstruction[MerError[E], R]
    var sql_c: EffectConstruction[SqlError, R]
    try:
        mer_c = EffectConstruction[MerError[E], R](
            env.memory().try_clone(), mer_on_memory_error[E]
        )
        sql_c = EffectConstruction[SqlError, R](
            env.memory().try_clone(), on_sql_mem
        )
    except mem_err:
        return Effect[NoneType, MerError[E], R].refused(
            mem_err^, mer_on_memory_error[E]
        )
    var batch: SqlBatch
    try:
        batch = build_seed_menu_batch()
    except sql_err:
        return Effect[NoneType, MerError[E], R].fail_once[
            mer_on_memory_error[E]
        ](_sql_err_to_mer[E](NoneType(), sql_err), env.memory())
    return (
        env.sql_client()
        .batch(sql_c, batch^)
        .map_error_with_storage[NoneType, MerError[E], _sql_err_to_mer[E]](
            mer_c, NoneType()
        )
        .map_with_storage[NoneType, NoneType, _drop_u64_to_unit](
            mer_c, NoneType()
        )
    )


def _seed_menu_after_migrate[
    E: Movable & Deinitable, R: HasSqlClient & Deinitable
](
    var cap: _MigratorKeepalive, var applied: UInt64, mut env: R
) -> Effect[NoneType, MerError[E], R]:
    _ = applied
    _ = cap^
    return seed_cafe_menu_only_effect[E, R](env)


def migrate_and_seed_cafe_db_effect[
    E: Movable & Deinitable, R: HasSqlClient & Deinitable
](mut env: R) -> Effect[NoneType, MerError[E], R]:
    """Run unified `_sqlx_migrations` and idempotently seed `cafe_menu_items` in an atomic batch."""
    var mer_c: EffectConstruction[MerError[E], R]
    var sql_c: EffectConstruction[SqlError, R]
    try:
        mer_c = EffectConstruction[MerError[E], R](
            env.memory().try_clone(), mer_on_memory_error[E]
        )
        sql_c = EffectConstruction[SqlError, R](
            env.memory().try_clone(), on_sql_mem
        )
    except mem_err:
        return Effect[NoneType, MerError[E], R].refused(
            mem_err^, mer_on_memory_error[E]
        )
    var steps: List[MigrationStep]
    try:
        steps = build_cafe_migration_steps()
    except err:
        return Effect[NoneType, MerError[E], R].fail_once[
            mer_on_memory_error[E]
        ](
            MerError[E].http(
                HttpError.internal_server_error(
                    String("Cafe SQL migration steps error: ") + String(err)
                )
            ),
            env.memory(),
        )
    var migrator: SqlMigrator
    try:
        migrator = SqlMigrator.create(
            env.sql_client(), "_sqlx_migrations", steps
        )
    except sql_err:
        return Effect[NoneType, MerError[E], R].fail_once[
            mer_on_memory_error[E]
        ](_sql_err_to_mer[E](NoneType(), sql_err), env.memory())
    var mig_eff = migrator.migrate_up(sql_c).map_error_with_storage[
        NoneType, MerError[E], _sql_err_to_mer[E]
    ](mer_c, NoneType())
    return mig_eff^.flat_map_once_with_storage[
        _MigratorKeepalive, NoneType, _seed_menu_after_migrate[E, R]
    ](mer_c, _MigratorKeepalive(migrator^))
