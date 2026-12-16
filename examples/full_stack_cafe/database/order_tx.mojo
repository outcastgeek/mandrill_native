"""Linear `SqlTransaction` coffee order lifecycle workflows (`place`, `cancel`, `advance`, `collect`)."""

from effect import Effect, EffectConstruction, HasMemory
from effect.core.capture import UnsafeAuditedCapture
from effect_sql import OneShotStatement, SqlClient, SqlError, SqlRowSet, SqlSession, SqlTransaction
from .models import OrderCustomization, OrderTxOutcome, PickupOrder
from .pricing import compute_order_pricing
from .queries import (
    build_find_menu_price_stmt,
    build_get_order_by_id_stmt,
    build_insert_full_order_stmt,
    build_update_order_status_stmt,
    decode_pickup_orders,
    fail_sql_effect,
)
from .tx_steps import execute_and_commit, execute_insert_rowid_and_commit, query_in_tx, rollback_and_close

comptime _MODE_CANCEL: UInt8 = UInt8(1)
comptime _MODE_COLLECT: UInt8 = UInt8(2)
comptime _MODE_ADVANCE: UInt8 = UInt8(3)


@fieldwise_init
struct _PlaceInputCap(Movable, UnsafeAuditedCapture):
    var username: String
    var item_slug: String
    var custom: OrderCustomization

    @staticmethod
    def audit_capture():
        pass

    def into_parts(deinit self) -> Tuple[String, String, OrderCustomization]:
        return (self.username^, self.item_slug^, self.custom^)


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

    def into_parts(deinit self) -> Tuple[String, String, OrderCustomization, Int64, Int64]:
        return (self.username^, self.item_slug^, self.custom^, self.unit_price_cents, self.total_price_cents)


def _make_price_stmt(cap: _PlaceInputCap) raises SqlError -> OneShotStatement:
    return build_find_menu_price_stmt(cap.item_slug)


def _build_placed_outcome(var meta: _PlacedOrderMeta, row_id: Int64) -> OrderTxOutcome:
    var uname, slug, custom, unit_c, total_c = meta^.into_parts()
    return OrderTxOutcome.created(
        PickupOrder(
            row_id, uname^, slug^, String("placed"), custom.note.copy(), custom.size.copy(),
            custom.temperature.copy(), custom.milk.copy(), custom.extra_shot, custom.quantity, unit_c, total_c,
        )
    )


def _place_after_price[R: HasMemory & Deinitable](
    var cap: _PlaceInputCap, var session: SqlSession, var tx: SqlTransaction, var rows: SqlRowSet, c: EffectConstruction[SqlError, R]
) -> Effect[OrderTxOutcome, SqlError, R]:
    var uname, slug, custom = cap^.into_parts()
    if rows.len() == 0:
        return rollback_and_close[OrderTxOutcome, R](
            c, tx^, session^, OrderTxOutcome.rejected(UInt16(404), "unknown_menu_item")
        )
    var base_price: Int64
    try:
        base_price = rows.row(0).get_i64(0)
    except err:
        return fail_sql_effect[OrderTxOutcome, R](c, err)
    var pricing = compute_order_pricing(base_price, custom)
    var stmt: OneShotStatement
    try:
        stmt = build_insert_full_order_stmt(
            uname, slug, String("placed"), custom, pricing.unit_price_cents, pricing.total_price_cents
        )
    except err:
        return fail_sql_effect[OrderTxOutcome, R](c, err)
    return execute_insert_rowid_and_commit[_PlacedOrderMeta, OrderTxOutcome, R, _build_placed_outcome](
        c, session^, tx^, stmt^, _PlacedOrderMeta(uname^, slug^, custom^, pricing.unit_price_cents, pricing.total_price_cents)
    )


def place_coffee_order[R: HasMemory & Deinitable](
    sql_client: SqlClient, sql_c: EffectConstruction[SqlError, R], username: String, item_slug: String, custom: OrderCustomization
) -> Effect[OrderTxOutcome, SqlError, R]:
    """Price and persist a new customer coffee order (`status='placed'`) inside one linear `SqlTransaction`."""
    return query_in_tx[_PlaceInputCap, OrderTxOutcome, R, _make_price_stmt, _place_after_price[R]](
        sql_client, sql_c, _PlaceInputCap(username.copy(), item_slug.copy(), custom.copy())
    )


@fieldwise_init
struct _TransitionCap(Movable, UnsafeAuditedCapture):
    var order_id: Int64
    var actor_username: String
    var require_owner: Bool
    var mode: UInt8

    @staticmethod
    def audit_capture():
        pass

    def into_parts(deinit self) -> Tuple[Int64, String, Bool, UInt8]:
        return (self.order_id, self.actor_username^, self.require_owner, self.mode)


def _make_order_fetch_stmt(cap: _TransitionCap) raises SqlError -> OneShotStatement:
    return build_get_order_by_id_stmt(cap.order_id)


def _resolve_target_status(order: PickupOrder, mode: UInt8) -> String:
    if mode == _MODE_CANCEL:
        return String("cancelled") if order.status == "placed" else String("")
    if mode == _MODE_COLLECT:
        return String("collected") if order.status == "ready" else String("")
    if mode == _MODE_ADVANCE:
        return order.next_barista_status()
    return String("")


def _transition_after_fetch[R: HasMemory & Deinitable](
    var cap: _TransitionCap, var session: SqlSession, var tx: SqlTransaction, var rows: SqlRowSet, c: EffectConstruction[SqlError, R]
) -> Effect[OrderTxOutcome, SqlError, R]:
    var order_id, actor, require_owner, mode = cap^.into_parts()
    var decoded: List[PickupOrder]
    try:
        decoded = decode_pickup_orders(rows)
    except err:
        return fail_sql_effect[OrderTxOutcome, R](c, err)
    if len(decoded) == 0:
        return rollback_and_close[OrderTxOutcome, R](
            c, tx^, session^, OrderTxOutcome.rejected(UInt16(404), "order_not_found")
        )
    var order = decoded.pop(0)
    if require_owner and order.username != actor:
        return rollback_and_close[OrderTxOutcome, R](
            c, tx^, session^, OrderTxOutcome.rejected(UInt16(403), "order_forbidden")
        )
    var target_status = _resolve_target_status(order, mode)
    if len(target_status.as_bytes()) == 0:
        return rollback_and_close[OrderTxOutcome, R](
            c, tx^, session^, OrderTxOutcome.rejected(UInt16(409), "invalid_order_transition")
        )
    order.status = target_status.copy()
    var stmt: OneShotStatement
    try:
        stmt = build_update_order_status_stmt(order_id, target_status)
    except err:
        return fail_sql_effect[OrderTxOutcome, R](c, err)
    return execute_and_commit[OrderTxOutcome, R](c, session^, tx^, stmt^, OrderTxOutcome.committed(order^))


def _transition_order[R: HasMemory & Deinitable](
    sql_client: SqlClient, sql_c: EffectConstruction[SqlError, R], order_id: Int64, actor_username: String, require_owner: Bool, mode: UInt8
) -> Effect[OrderTxOutcome, SqlError, R]:
    return query_in_tx[_TransitionCap, OrderTxOutcome, R, _make_order_fetch_stmt, _transition_after_fetch[R]](
        sql_client, sql_c, _TransitionCap(order_id, actor_username.copy(), require_owner, mode)
    )


def cancel_customer_order[R: HasMemory & Deinitable](
    sql_client: SqlClient, sql_c: EffectConstruction[SqlError, R], order_id: Int64, username: String
) -> Effect[OrderTxOutcome, SqlError, R]:
    """Cancel an order owned by `username` if and only if its status is `'placed'`."""
    return _transition_order(sql_client, sql_c, order_id, username, True, _MODE_CANCEL)


def collect_existing_order[R: HasMemory & Deinitable](
    sql_client: SqlClient, sql_c: EffectConstruction[SqlError, R], order_id: Int64, username: String
) -> Effect[OrderTxOutcome, SqlError, R]:
    """Mark an existing `'ready'` order owned by `username` as `'collected'`."""
    return _transition_order(sql_client, sql_c, order_id, username, True, _MODE_COLLECT)


def advance_barista_order[R: HasMemory & Deinitable](
    sql_client: SqlClient, sql_c: EffectConstruction[SqlError, R], order_id: Int64, operator_username: String
) -> Effect[OrderTxOutcome, SqlError, R]:
    """Advance an active barista order (`placed -> preparing -> ready`) inside a linear `SqlTransaction`."""
    return _transition_order(sql_client, sql_c, order_id, operator_username, False, _MODE_ADVANCE)
