"""Coffee order lifecycle workflows operating strictly on a `mer_tm`-managed `MerDbSession`.

ZERO manual `open_session`, `begin_transaction`, `commit`, `rollback`, or `close` calls:
`mer_tm` owns the linear Turso MVCC `SqlTransaction` (`SqlTransactionMode.concurrent`) and
guarantees async rollback + session close on any SQL error, `dbsession.doom()`, or HTTP status >= 400.
"""

from effect import Effect, EffectConstruction, HasMemory
from effect.core.capture import UnsafeAuditedCapture
from effect_sql import SqlError, SqlRowSet
from mer import MerDbSession
from .models import OrderCustomization, OrderTxOutcome, PickupOrder, on_sql_mem
from .pricing import compute_order_pricing
from .queries import (
    build_find_menu_price_stmt,
    build_get_order_by_id_stmt,
    build_insert_full_order_stmt,
    build_last_insert_rowid_stmt,
    build_update_order_status_stmt,
    decode_pickup_orders,
    fail_sql_effect,
)

comptime _MODE_CANCEL: UInt8 = UInt8(1)
comptime _MODE_COLLECT: UInt8 = UInt8(2)
comptime _MODE_ADVANCE: UInt8 = UInt8(3)


@fieldwise_init
struct _PlaceSessionCap(Movable, UnsafeAuditedCapture):
    var dbsession: MerDbSession
    var username: String
    var item_slug: String
    var custom: OrderCustomization

    @staticmethod
    def audit_capture():
        MerDbSession.audit_capture()

    def into_parts(
        deinit self,
    ) -> Tuple[MerDbSession, String, String, OrderCustomization]:
        return (
            self.dbsession^,
            self.username^,
            self.item_slug^,
            self.custom^,
        )


@fieldwise_init
struct _PlacedOrderSessionCap(Movable, UnsafeAuditedCapture):
    var dbsession: MerDbSession
    var username: String
    var item_slug: String
    var custom: OrderCustomization
    var unit_price_cents: Int64
    var total_price_cents: Int64

    @staticmethod
    def audit_capture():
        MerDbSession.audit_capture()

    def into_parts(
        deinit self,
    ) -> Tuple[
        MerDbSession, String, String, OrderCustomization, Int64, Int64
    ]:
        return (
            self.dbsession^,
            self.username^,
            self.item_slug^,
            self.custom^,
            self.unit_price_cents,
            self.total_price_cents,
        )


@fieldwise_init
struct _PlacedOrderMeta(Movable, UnsafeAuditedCapture):
    var username: String
    var item_slug: String
    var custom: OrderCustomization
    var unit_price_cents: Int64
    var total_price_cents: Int64

    @staticmethod
    def audit_capture():
        pass


def _build_placed_outcome(
    meta: _PlacedOrderMeta, var row_id: Int64
) -> OrderTxOutcome:
    return OrderTxOutcome.created(
        PickupOrder(
            row_id,
            meta.username.copy(),
            meta.item_slug.copy(),
            String("placed"),
            meta.custom.note.copy(),
            meta.custom.size.copy(),
            meta.custom.temperature.copy(),
            meta.custom.milk.copy(),
            meta.custom.extra_shot,
            meta.custom.quantity,
            meta.unit_price_cents,
            meta.total_price_cents,
        )
    )


def _place_after_insert[
    R: HasMemory & Deinitable
](
    var cap: _PlacedOrderSessionCap, var affected: UInt64, mut env: R
) -> Effect[OrderTxOutcome, SqlError, R]:
    _ = affected
    var dbsession, uname, slug, custom, unit_c, total_c = cap^.into_parts()
    var c: EffectConstruction[SqlError, R]
    try:
        c = EffectConstruction[SqlError, R](
            env.memory().try_clone(), on_sql_mem
        )
    except mem_err:
        return Effect[OrderTxOutcome, SqlError, R].refused(mem_err^, on_sql_mem)
    return dbsession.scalar_i64[R](
        c, build_last_insert_rowid_stmt()
    ).map_with_storage[
        _PlacedOrderMeta, OrderTxOutcome, _build_placed_outcome
    ](
        c, _PlacedOrderMeta(uname^, slug^, custom^, unit_c, total_c)
    )


def _place_after_price[
    R: HasMemory & Deinitable
](
    var cap: _PlaceSessionCap, var rows: SqlRowSet, mut env: R
) -> Effect[OrderTxOutcome, SqlError, R]:
    var dbsession, uname, slug, custom = cap^.into_parts()
    if rows.len() == 0:
        return Effect[OrderTxOutcome, SqlError, R].succeed_once[on_sql_mem](
            OrderTxOutcome.rejected(UInt16(404), "unknown_menu_item"),
            env.memory(),
        )
    var c: EffectConstruction[SqlError, R]
    try:
        c = EffectConstruction[SqlError, R](
            env.memory().try_clone(), on_sql_mem
        )
    except mem_err:
        return Effect[OrderTxOutcome, SqlError, R].refused(mem_err^, on_sql_mem)
    var base_price: Int64
    try:
        base_price = rows.row(0).get_i64(0)
    except err:
        return fail_sql_effect[OrderTxOutcome, R](c, err)
    var pricing = compute_order_pricing(base_price, custom)
    var stmt = build_insert_full_order_stmt(
        uname,
        slug,
        String("placed"),
        custom,
        pricing.unit_price_cents,
        pricing.total_price_cents,
    )
    var next_cap = _PlacedOrderSessionCap(
        dbsession.copy(),
        uname^,
        slug^,
        custom^,
        pricing.unit_price_cents,
        pricing.total_price_cents,
    )
    return dbsession.execute[R](c, stmt^).flat_map_once_with_storage[
        _PlacedOrderSessionCap, OrderTxOutcome, _place_after_insert[R]
    ](c, next_cap^)


def place_coffee_order_in_session[
    R: HasMemory & Deinitable
](
    dbsession: MerDbSession,
    sql_c: EffectConstruction[SqlError, R],
    username: String,
    item_slug: String,
    custom: OrderCustomization,
) -> Effect[OrderTxOutcome, SqlError, R]:
    """Price and persist a new customer coffee order (`status='placed'`) inside `mer_tm`'s `dbsession`."""
    var stmt = build_find_menu_price_stmt(item_slug)
    return dbsession.query_rows[R](sql_c, stmt^).flat_map_once_with_storage[
        _PlaceSessionCap, OrderTxOutcome, _place_after_price[R]
    ](
        sql_c,
        _PlaceSessionCap(
            dbsession.copy(), username.copy(), item_slug.copy(), custom.copy()
        ),
    )


@fieldwise_init
struct _TransitionSessionCap(Movable, UnsafeAuditedCapture):
    var dbsession: MerDbSession
    var order_id: Int64
    var actor_username: String
    var require_owner: Bool
    var mode: UInt8

    @staticmethod
    def audit_capture():
        MerDbSession.audit_capture()

    def into_parts(
        deinit self,
    ) -> Tuple[MerDbSession, Int64, String, Bool, UInt8]:
        return (
            self.dbsession^,
            self.order_id,
            self.actor_username^,
            self.require_owner,
            self.mode,
        )


def _resolve_target_status(order: PickupOrder, mode: UInt8) -> String:
    if mode == _MODE_CANCEL:
        return String("cancelled") if order.status == "placed" else String("")
    if mode == _MODE_COLLECT:
        return String("collected") if order.status == "ready" else String("")
    if mode == _MODE_ADVANCE:
        return order.next_barista_status()
    return String("")


def _return_committed_outcome(
    outcome: OrderTxOutcome, var affected: UInt64
) -> OrderTxOutcome:
    _ = affected
    return outcome.copy()


def _transition_after_fetch[
    R: HasMemory & Deinitable
](
    var cap: _TransitionSessionCap, var rows: SqlRowSet, mut env: R
) -> Effect[OrderTxOutcome, SqlError, R]:
    var dbsession, order_id, actor, require_owner, mode = cap^.into_parts()
    var c: EffectConstruction[SqlError, R]
    try:
        c = EffectConstruction[SqlError, R](
            env.memory().try_clone(), on_sql_mem
        )
    except mem_err:
        return Effect[OrderTxOutcome, SqlError, R].refused(mem_err^, on_sql_mem)
    var decoded: List[PickupOrder]
    try:
        decoded = decode_pickup_orders(rows)
    except err:
        return fail_sql_effect[OrderTxOutcome, R](c, err)
    if len(decoded) == 0:
        return Effect[OrderTxOutcome, SqlError, R].succeed_once[on_sql_mem](
            OrderTxOutcome.rejected(UInt16(404), "order_not_found"),
            env.memory(),
        )
    var order = decoded.pop(0)
    if require_owner and order.username != actor:
        return Effect[OrderTxOutcome, SqlError, R].succeed_once[on_sql_mem](
            OrderTxOutcome.rejected(UInt16(403), "order_forbidden"),
            env.memory(),
        )
    var target_status = _resolve_target_status(order, mode)
    if len(target_status.as_bytes()) == 0:
        return Effect[OrderTxOutcome, SqlError, R].succeed_once[on_sql_mem](
            OrderTxOutcome.rejected(UInt16(409), "invalid_order_transition"),
            env.memory(),
        )
    order.status = target_status.copy()
    var stmt = build_update_order_status_stmt(order_id, target_status)
    return dbsession.execute[R](c, stmt^).map_with_storage[
        OrderTxOutcome, OrderTxOutcome, _return_committed_outcome
    ](c, OrderTxOutcome.committed(order^))


def _transition_order_in_session[
    R: HasMemory & Deinitable
](
    dbsession: MerDbSession,
    sql_c: EffectConstruction[SqlError, R],
    order_id: Int64,
    actor_username: String,
    require_owner: Bool,
    mode: UInt8,
) -> Effect[OrderTxOutcome, SqlError, R]:
    var stmt = build_get_order_by_id_stmt(order_id)
    return dbsession.query_rows[R](sql_c, stmt^).flat_map_once_with_storage[
        _TransitionSessionCap, OrderTxOutcome, _transition_after_fetch[R]
    ](
        sql_c,
        _TransitionSessionCap(
            dbsession.copy(),
            order_id,
            actor_username.copy(),
            require_owner,
            mode,
        ),
    )


def cancel_customer_order_in_session[
    R: HasMemory & Deinitable
](
    dbsession: MerDbSession,
    sql_c: EffectConstruction[SqlError, R],
    order_id: Int64,
    username: String,
) -> Effect[OrderTxOutcome, SqlError, R]:
    """Cancel an order owned by `username` inside `mer_tm`'s `dbsession` iff status is `'placed'`."""
    return _transition_order_in_session(
        dbsession, sql_c, order_id, username, True, _MODE_CANCEL
    )


def collect_existing_order_in_session[
    R: HasMemory & Deinitable
](
    dbsession: MerDbSession,
    sql_c: EffectConstruction[SqlError, R],
    order_id: Int64,
    username: String,
) -> Effect[OrderTxOutcome, SqlError, R]:
    """Mark an existing `'ready'` order owned by `username` as `'collected'` inside `mer_tm`'s `dbsession`."""
    return _transition_order_in_session(
        dbsession, sql_c, order_id, username, True, _MODE_COLLECT
    )


def advance_barista_order_in_session[
    R: HasMemory & Deinitable
](
    dbsession: MerDbSession,
    sql_c: EffectConstruction[SqlError, R],
    order_id: Int64,
) -> Effect[OrderTxOutcome, SqlError, R]:
    """Advance an active barista order (`placed -> preparing -> ready`) inside `mer_tm`'s `dbsession`."""
    return _transition_order_in_session(
        dbsession, sql_c, order_id, String(""), False, _MODE_ADVANCE
    )
