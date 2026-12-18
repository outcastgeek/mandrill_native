"""Linear `IdentityBootstrapHandle` + `BootstrapPlan` startup seeding for Cafe roles, role claims, and operator."""

from effect import Effect, EffectConstruction, MemoryError
from effect_server_identity import (
    BootstrapPlan,
    HasIdentity,
    IdentityBootstrapHandle,
    IdentityError,
)
from mer import MerError, mer_on_memory_error
from ..state import CafeEnv
from .config import CAFE_SEED_OPERATOR_PASS, CAFE_SEED_OPERATOR_USER


def _on_id_mem(err: MemoryError) -> IdentityError:
    return IdentityError.from_memory(err)


def _id_err_to_mer[
    E: Movable & Deinitable
](cap: NoneType, var err: IdentityError) -> MerError[E]:
    _ = cap
    return MerError[E].config(
        String("Cafe identity startup bootstrap failed: ") + String(err)
    )


def build_cafe_bootstrap_plan() -> BootstrapPlan:
    """Build the idempotent startup RBAC `BootstrapPlan` for roles, `effect_identity_role_claims`, and operator."""
    var plan = BootstrapPlan()

    # Roles
    plan.add_role(String("customer"))
    plan.add_role(String("barista"))
    plan.add_role(String("operator"))

    # Customer role permission claims (`effect_identity_role_claims`)
    plan.add_role_permission(String("customer"), String("orders.read"))
    plan.add_role_permission(String("customer"), String("orders.place"))
    plan.add_role_permission(String("customer"), String("orders.cancel"))
    plan.add_role_permission(String("customer"), String("orders.collect"))

    # Barista role permission claims (`effect_identity_role_claims`)
    plan.add_role_permission(String("barista"), String("orders.read"))
    plan.add_role_permission(String("barista"), String("dashboard.view"))
    plan.add_role_permission(String("barista"), String("orders.advance"))

    # Operator role permission claims (`effect_identity_role_claims`)
    plan.add_role_permission(String("operator"), String("orders.read"))
    plan.add_role_permission(String("operator"), String("orders.place"))
    plan.add_role_permission(String("operator"), String("orders.cancel"))
    plan.add_role_permission(String("operator"), String("orders.collect"))
    plan.add_role_permission(String("operator"), String("dashboard.view"))
    plan.add_role_permission(String("operator"), String("orders.advance"))
    plan.add_role_permission(String("operator"), String("admin.roles.manage"))
    plan.add_role_permission(
        String("operator"), String("admin.accounts.manage")
    )

    # Seeded initial operator account carrying all three roles
    plan.add_account(
        String(CAFE_SEED_OPERATOR_USER),
        String(CAFE_SEED_OPERATOR_PASS),
        String("operator,barista,customer"),
    )
    return plan^


def seed_cafe_identity_in_env[
    E: Movable & Deinitable, R: HasIdentity & Deinitable
](mut env: R) -> Effect[NoneType, MerError[E], R]:
    """Acquire linear `IdentityBootstrapHandle`, run `build_cafe_bootstrap_plan()`, and seal bootstrap."""
    var mer_c: EffectConstruction[MerError[E], R]
    var id_c: EffectConstruction[IdentityError, R]
    try:
        mer_c = EffectConstruction[MerError[E], R](
            env.memory().try_clone(), mer_on_memory_error[E]
        )
        id_c = EffectConstruction[IdentityError, R](
            env.memory().try_clone(), _on_id_mem
        )
    except mem_err:
        return Effect[NoneType, MerError[E], R].refused(
            mem_err^, mer_on_memory_error[E]
        )
    var boot: IdentityBootstrapHandle
    try:
        boot = env.identity().take_bootstrap_handle()
    except id_err:
        env.identity().seal_bootstrap()
        return Effect[NoneType, MerError[E], R].fail_once[
            mer_on_memory_error[E]
        ](_id_err_to_mer[E](NoneType(), id_err), env.memory())
    var plan = build_cafe_bootstrap_plan()
    var apply_eff = env.identity().apply_bootstrap[R](id_c, boot^, plan)
    env.identity().seal_bootstrap()
    return apply_eff^.map_error_with_storage[
        NoneType, MerError[E], _id_err_to_mer[E]
    ](mer_c, NoneType())


def seed_cafe_identity_effect[
    E: Movable & Deinitable = NoneType
](mut env: CafeEnv) -> Effect[NoneType, MerError[E], CafeEnv]:
    """Idempotently seed Cafe roles, role permission claims, and `cafe_operator` via linear `IdentityBootstrapHandle`."""
    return seed_cafe_identity_in_env[E, CafeEnv](env)
