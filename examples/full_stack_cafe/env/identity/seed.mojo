"""Pure `Effect` idempotent seeding of Cafe roles (`customer`, `barista`, `operator`), claims, and demo operator."""

from effect import (
    Effect,
    EffectConstruction,
    MemoryError,
    PreparedMemory,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture
from effect_server_identity import (
    IdentityError,
    LoginResult,
    PERM_OP_MEMBERSHIP_ADD,
    PERM_OP_ROLE_CREATE,
    PERM_TARGET_ACCOUNT,
    PERM_TARGET_ROLES,
    PermissionGrant,
    RegisteredAccount,
    RoleView,
    SecretBytes,
    SelfGrant,
    SplitGrants,
    Uuid16,
)
from mer import MerError, mer_on_memory_error
from ..state import CafeEnv
from .config import CAFE_SEED_OPERATOR_PASS, CAFE_SEED_OPERATOR_USER


struct _SeedActorCap(Movable, UnsafeAuditedCapture):
    """Owned startup operator `SelfGrant` and `Uuid16` carried across role/claim seeding steps.
    """

    var actor: SelfGrant
    var uid: Uuid16

    @staticmethod
    def audit_capture():
        SelfGrant.audit_capture()

    def __init__(out self, var actor: SelfGrant, uid: Uuid16):
        self.actor = actor^
        self.uid = uid.copy()

    def drop_actor(deinit self):
        _ = self.actor^


def _on_id_mem(err: MemoryError) -> IdentityError:
    return IdentityError.from_memory(err)


def _id_err_to_mer[
    E: Movable & Deinitable
](cap: NoneType, var err: IdentityError) -> MerError[E]:
    _ = cap
    return MerError[E].config(
        String("Cafe identity startup seed failed: ") + String(err)
    )


def _discard_val[
    A: Movable & Deinitable
](cap: NoneType, var value: A) -> NoneType:
    _ = cap
    _ = value
    return NoneType()


def _ignore_id_err(
    cap: NoneType, var err: IdentityError, mut env: CafeEnv
) -> Effect[NoneType, IdentityError, CafeEnv]:
    _ = cap
    _ = err
    var mem: PreparedMemory
    try:
        mem = env.memory().try_clone()
    except mem_err:
        return Effect[NoneType, IdentityError, CafeEnv].refused(
            mem_err^, _on_id_mem
        )
    return Effect[NoneType, IdentityError, CafeEnv].succeed[_on_id_mem](
        NoneType(), mem
    )


def _idempotent_id_effect[
    E: Movable & Deinitable, A: Movable & Deinitable
](
    var eff: Effect[A, IdentityError, CafeEnv],
    id_c: EffectConstruction[IdentityError, CafeEnv],
    mer_c: EffectConstruction[MerError[E], CafeEnv],
) -> Effect[NoneType, MerError[E], CafeEnv]:
    """Run an Identity `Effect` treating expected conflicts as idempotent success while preserving defects.
    """
    return eff^.map_with_storage[NoneType, NoneType, _discard_val[A]](
        id_c, NoneType()
    ).catch_all_with_storage[NoneType, _ignore_id_err](
        id_c, NoneType()
    ).map_error_with_storage[
        NoneType, MerError[E], _id_err_to_mer[E]
    ](
        mer_c, NoneType()
    )


def _seed_role_name[RoleIdx: Int]() -> StaticString:
    comptime if RoleIdx == 0:
        return StaticString("customer")
    elif RoleIdx == 1:
        return StaticString("barista")
    else:
        return StaticString("operator")


def _seed_finish_drop_actor[
    E: Movable & Deinitable
](var cap: _SeedActorCap, var ignored: NoneType, mut env: CafeEnv) -> Effect[
    NoneType, MerError[E], CafeEnv
]:
    _ = ignored
    cap^.drop_actor()
    var mem: PreparedMemory
    try:
        mem = env.memory().try_clone()
    except mem_err:
        return Effect[NoneType, MerError[E], CafeEnv].refused(
            mem_err^, mer_on_memory_error[E]
        )
    return Effect[NoneType, MerError[E], CafeEnv].succeed[
        mer_on_memory_error[E]
    ](NoneType(), mem)


def _seed_do_assign_role[
    E: Movable & Deinitable, RoleIdx: Int
](
    var cap: _SeedActorCap, var perm: PermissionGrant, mut env: CafeEnv
) -> Effect[NoneType, MerError[E], CafeEnv]:
    var mer_c: EffectConstruction[MerError[E], CafeEnv]
    var id_c: EffectConstruction[IdentityError, CafeEnv]
    try:
        mer_c = EffectConstruction[MerError[E], CafeEnv](
            env.memory().try_clone(), mer_on_memory_error[E]
        )
        id_c = EffectConstruction[IdentityError, CafeEnv](
            env.memory().try_clone(), _on_id_mem
        )
    except mem_err:
        _ = perm^
        cap^.drop_actor()
        return Effect[NoneType, MerError[E], CafeEnv].refused(
            mem_err^, mer_on_memory_error[E]
        )
    var uid = cap.uid.copy()
    var assign_eff = env.identity().admin_assign_role(
        id_c, perm^, uid, String(_seed_role_name[RoleIdx]())
    )
    return _idempotent_id_effect[E, NoneType](
        assign_eff^, id_c, mer_c
    ).flat_map_once_with_storage[
        _SeedActorCap, NoneType, _seed_role_step[E, RoleIdx + 1]
    ](
        mer_c, cap^
    )


def _seed_auth_assign[
    E: Movable & Deinitable, RoleIdx: Int
](var cap: _SeedActorCap, var ignored: NoneType, mut env: CafeEnv) -> Effect[
    NoneType, MerError[E], CafeEnv
]:
    _ = ignored
    var mer_c: EffectConstruction[MerError[E], CafeEnv]
    var id_c: EffectConstruction[IdentityError, CafeEnv]
    try:
        mer_c = EffectConstruction[MerError[E], CafeEnv](
            env.memory().try_clone(), mer_on_memory_error[E]
        )
        id_c = EffectConstruction[IdentityError, CafeEnv](
            env.memory().try_clone(), _on_id_mem
        )
    except mem_err:
        cap^.drop_actor()
        return Effect[NoneType, MerError[E], CafeEnv].refused(
            mem_err^, mer_on_memory_error[E]
        )
    var uid = cap.uid.copy()
    var auth_eff = env.identity().authorize_once_permission(
        id_c,
        cap.actor,
        String("membership.add"),
        String("accounts"),
        PERM_TARGET_ACCOUNT,
        uid,
        PERM_OP_MEMBERSHIP_ADD,
    )
    return auth_eff^.map_error_with_storage[
        NoneType, MerError[E], _id_err_to_mer[E]
    ](mer_c, NoneType()).flat_map_once_with_storage[
        _SeedActorCap, NoneType, _seed_do_assign_role[E, RoleIdx]
    ](
        mer_c, cap^
    )


def _seed_do_create_role[
    E: Movable & Deinitable, RoleIdx: Int
](
    var cap: _SeedActorCap, var perm: PermissionGrant, mut env: CafeEnv
) -> Effect[NoneType, MerError[E], CafeEnv]:
    var mer_c: EffectConstruction[MerError[E], CafeEnv]
    var id_c: EffectConstruction[IdentityError, CafeEnv]
    try:
        mer_c = EffectConstruction[MerError[E], CafeEnv](
            env.memory().try_clone(), mer_on_memory_error[E]
        )
        id_c = EffectConstruction[IdentityError, CafeEnv](
            env.memory().try_clone(), _on_id_mem
        )
    except mem_err:
        _ = perm^
        cap^.drop_actor()
        return Effect[NoneType, MerError[E], CafeEnv].refused(
            mem_err^, mer_on_memory_error[E]
        )
    var create_eff = env.identity().create_role(
        id_c, perm^, String(_seed_role_name[RoleIdx]())
    )
    return _idempotent_id_effect[E, RoleView](
        create_eff^, id_c, mer_c
    ).flat_map_once_with_storage[
        _SeedActorCap, NoneType, _seed_auth_assign[E, RoleIdx]
    ](
        mer_c, cap^
    )


def _seed_role_step[
    E: Movable & Deinitable, RoleIdx: Int
](var cap: _SeedActorCap, var ignored: NoneType, mut env: CafeEnv) -> Effect[
    NoneType, MerError[E], CafeEnv
]:
    _ = ignored
    var mer_c: EffectConstruction[MerError[E], CafeEnv]
    var id_c: EffectConstruction[IdentityError, CafeEnv]
    try:
        mer_c = EffectConstruction[MerError[E], CafeEnv](
            env.memory().try_clone(), mer_on_memory_error[E]
        )
        id_c = EffectConstruction[IdentityError, CafeEnv](
            env.memory().try_clone(), _on_id_mem
        )
    except mem_err:
        cap^.drop_actor()
        return Effect[NoneType, MerError[E], CafeEnv].refused(
            mem_err^, mer_on_memory_error[E]
        )
    comptime if RoleIdx >= 3:
        var uid = cap.uid.copy()
        var claim_eff = env.identity().admin_add_user_claim(
            id_c,
            cap.actor,
            uid,
            String("permission"),
            String("orders.write"),
        )
        return _idempotent_id_effect[E, NoneType](
            claim_eff^, id_c, mer_c
        ).flat_map_once_with_storage[
            _SeedActorCap, NoneType, _seed_finish_drop_actor[E]
        ](
            mer_c, cap^
        )
    else:
        var auth_eff = env.identity().authorize_once_permission(
            id_c,
            cap.actor,
            String("roles.create"),
            String("roles"),
            PERM_TARGET_ROLES,
            Uuid16.nil(),
            PERM_OP_ROLE_CREATE,
        )
        return auth_eff^.map_error_with_storage[
            NoneType, MerError[E], _id_err_to_mer[E]
        ](mer_c, NoneType()).flat_map_once_with_storage[
            _SeedActorCap, NoneType, _seed_do_create_role[E, RoleIdx]
        ](
            mer_c, cap^
        )


def _seed_after_login[
    E: Movable & Deinitable
](var cap: NoneType, var login_res: LoginResult, mut env: CafeEnv) -> Effect[
    NoneType, MerError[E], CafeEnv
]:
    _ = cap
    var mem: PreparedMemory
    try:
        mem = env.memory().try_clone()
    except mem_err:
        _ = login_res^
        return Effect[NoneType, MerError[E], CafeEnv].refused(
            mem_err^, mer_on_memory_error[E]
        )
    if not login_res.is_completed():
        _ = login_res^
        return Effect[NoneType, MerError[E], CafeEnv].succeed[
            mer_on_memory_error[E]
        ](NoneType(), mem)
    var completed = login_res.take_completed()
    _ = login_res^
    var split: SplitGrants
    try:
        split = env.identity().split_completed_login(completed^)
    except id_err:
        return Effect[NoneType, MerError[E], CafeEnv].fail_once[
            mer_on_memory_error[E]
        ](_id_err_to_mer[E](NoneType(), id_err), mem)
    _ = mem^
    var actor, recent = split^.into_parts()
    _ = recent^
    var uid = actor.user_id()
    return _seed_role_step[E, 0](_SeedActorCap(actor^, uid), NoneType(), env)


def _seed_after_register[
    E: Movable & Deinitable
](var cap: NoneType, var ignored: NoneType, mut env: CafeEnv) -> Effect[
    NoneType, MerError[E], CafeEnv
]:
    _ = cap
    _ = ignored
    var mer_c: EffectConstruction[MerError[E], CafeEnv]
    var id_c: EffectConstruction[IdentityError, CafeEnv]
    var login_pw: SecretBytes
    try:
        mer_c = EffectConstruction[MerError[E], CafeEnv](
            env.memory().try_clone(), mer_on_memory_error[E]
        )
        id_c = EffectConstruction[IdentityError, CafeEnv](
            env.memory().try_clone(), _on_id_mem
        )
        var ctrl_alloc = RegionAllocator(env.control_memory())
        login_pw = SecretBytes.from_region_static(
            ctrl_alloc, CAFE_SEED_OPERATOR_PASS
        )
        _ = ctrl_alloc^
    except mem_err:
        return Effect[NoneType, MerError[E], CafeEnv].refused(
            mem_err^, mer_on_memory_error[E]
        )
    var login_eff = env.identity().login(
        id_c,
        String(CAFE_SEED_OPERATOR_USER),
        login_pw^,
        persistent=False,
        lockout_on_failure=False,
    )
    return login_eff^.map_error_with_storage[
        NoneType, MerError[E], _id_err_to_mer[E]
    ](mer_c, NoneType()).flat_map_once_with_storage[
        NoneType, NoneType, _seed_after_login[E]
    ](
        mer_c, NoneType()
    )


def seed_cafe_identity_effect[
    E: Movable & Deinitable = NoneType
](mut env: CafeEnv) -> Effect[NoneType, MerError[E], CafeEnv]:
    """Idempotently seed `cafe_operator`, roles (`customer`, `barista`, `operator`), and `orders.write` claim.
    """
    var mer_c: EffectConstruction[MerError[E], CafeEnv]
    var id_c: EffectConstruction[IdentityError, CafeEnv]
    var seed_pw: SecretBytes
    try:
        mer_c = EffectConstruction[MerError[E], CafeEnv](
            env.memory().try_clone(), mer_on_memory_error[E]
        )
        id_c = EffectConstruction[IdentityError, CafeEnv](
            env.memory().try_clone(), _on_id_mem
        )
        var ctrl_alloc = RegionAllocator(env.control_memory())
        seed_pw = SecretBytes.from_region_static(
            ctrl_alloc, CAFE_SEED_OPERATOR_PASS
        )
        _ = ctrl_alloc^
    except mem_err:
        return Effect[NoneType, MerError[E], CafeEnv].refused(
            mem_err^, mer_on_memory_error[E]
        )
    var reg_eff = env.identity().register(
        id_c, String(CAFE_SEED_OPERATOR_USER), seed_pw^
    )
    return _idempotent_id_effect[E, RegisteredAccount](
        reg_eff^, id_c, mer_c
    ).flat_map_once_with_storage[NoneType, NoneType, _seed_after_register[E]](
        mer_c, NoneType()
    )
