"""Reusable Cafe SQL statement builders, Effect queries, and row decoders."""

from effect import Effect, EffectConstruction, HasMemory
from effect_sql import (
    OneShotStatement,
    SqlClient,
    SqlError,
    SqlParamValue,
    SqlRowSet,
    StatementBuilder,
    StaticCol,
    StaticInsert,
)
from .models import MenuItem, OrderCustomization, PickupOrder, on_sql_mem

comptime INSERT_PICKUP_ORDER = StaticInsert[
    "cafe_pickup_orders",
    Tuple[
        StaticCol["username"], StaticCol["item_slug"], StaticCol["status"], StaticCol["note"],
        StaticCol["size"], StaticCol["temperature"], StaticCol["milk"], StaticCol["extra_shot"],
        StaticCol["quantity"], StaticCol["unit_price_cents"], StaticCol["total_price_cents"],
    ],
]

comptime _SELECT_ORDER_COLS: StaticString = (
    "SELECT id, username, item_slug, status, note, size, temperature, milk,"
    " extra_shot, quantity, unit_price_cents, total_price_cents FROM cafe_pickup_orders "
)
comptime _LIST_MENU_SQL: StaticString = (
    "SELECT id, slug, name_en, name_fr, description_en, description_fr, price_cents"
    " FROM cafe_menu_items ORDER BY id ASC"
)
comptime _LIST_ACTIVE_SQL: StaticString = (
    "SELECT id, username, item_slug, status, note, size, temperature, milk,"
    " extra_shot, quantity, unit_price_cents, total_price_cents FROM cafe_pickup_orders"
    " WHERE status IN ('placed', 'preparing', 'ready') ORDER BY id ASC"
)


def fail_sql_effect[A: Movable & Deinitable, R: HasMemory & Deinitable](
    sql_c: EffectConstruction[SqlError, R], err: SqlError
) -> Effect[A, SqlError, R]:
    """Lift a synchronous `SqlError` into an `Effect` backed by `sql_c`'s regional memory."""
    try:
        var mem = sql_c.memory().try_clone()
        return Effect[A, SqlError, R].fail_once[on_sql_mem](err, mem)
    except mem_err:
        return Effect[A, SqlError, R].refused(mem_err^, on_sql_mem)


def build_list_menu_stmt() raises SqlError -> OneShotStatement:
    return OneShotStatement.static_sql(_LIST_MENU_SQL)


def build_find_menu_price_stmt(slug: String) raises SqlError -> OneShotStatement:
    var sb = StatementBuilder()
    sb.text("SELECT price_cents FROM cafe_menu_items WHERE slug = ")
    sb.param_text(slug.copy())
    sb.text(" LIMIT 1")
    return sb^.finish()


def build_list_pickup_orders_stmt(username: String) raises SqlError -> OneShotStatement:
    var sb = StatementBuilder()
    sb.text(_SELECT_ORDER_COLS)
    sb.text("WHERE username = ")
    sb.param_text(username.copy())
    sb.text(" ORDER BY id DESC")
    return sb^.finish()


def build_list_active_orders_stmt() raises SqlError -> OneShotStatement:
    return OneShotStatement.static_sql(_LIST_ACTIVE_SQL)


def build_get_order_by_id_stmt(order_id: Int64) raises SqlError -> OneShotStatement:
    var sb = StatementBuilder()
    sb.text(_SELECT_ORDER_COLS)
    sb.text("WHERE id = ")
    sb.param_i64(order_id)
    sb.text(" LIMIT 1")
    return sb^.finish()


def build_update_order_status_stmt(order_id: Int64, new_status: String) raises SqlError -> OneShotStatement:
    var sb = StatementBuilder()
    sb.text("UPDATE cafe_pickup_orders SET status = ")
    sb.param_text(new_status.copy())
    sb.text(" WHERE id = ")
    sb.param_i64(order_id)
    return sb^.finish()


def build_insert_full_order_stmt(
    username: String, item_slug: String, status: String, custom: OrderCustomization, unit_price_cents: Int64, total_price_cents: Int64
) raises SqlError -> OneShotStatement:
    var params = List[SqlParamValue](capacity=11)
    params.append(SqlParamValue.text(username.copy()))
    params.append(SqlParamValue.text(item_slug.copy()))
    params.append(SqlParamValue.text(status.copy()))
    params.append(SqlParamValue.text(custom.note.copy()))
    params.append(SqlParamValue.text(custom.size.copy()))
    params.append(SqlParamValue.text(custom.temperature.copy()))
    params.append(SqlParamValue.text(custom.milk.copy()))
    params.append(SqlParamValue.int64(Int64(1) if custom.extra_shot else Int64(0)))
    params.append(SqlParamValue.int64(custom.quantity))
    params.append(SqlParamValue.int64(unit_price_cents))
    params.append(SqlParamValue.int64(total_price_cents))
    return INSERT_PICKUP_ORDER().build(params^)


def build_insert_pickup_order_stmt(username: String, item_slug: String, status: String, note: String) raises SqlError -> OneShotStatement:
    return build_insert_full_order_stmt(username, item_slug, status, OrderCustomization.standard(note.copy()), Int64(0), Int64(0))


def _query_static_rows[R: HasMemory & Deinitable](
    sql_client: SqlClient, sql_c: EffectConstruction[SqlError, R], sql: StaticString
) -> Effect[SqlRowSet, SqlError, R]:
    try:
        return sql_client.query_rows(sql_c, OneShotStatement.static_sql(sql))
    except err:
        return fail_sql_effect[SqlRowSet, R](sql_c, err)


def _scalar_static_i64[R: HasMemory & Deinitable](
    sql_client: SqlClient, sql_c: EffectConstruction[SqlError, R], sql: StaticString
) -> Effect[Int64, SqlError, R]:
    try:
        return sql_client.scalar_i64(sql_c, OneShotStatement.static_sql(sql))
    except err:
        return fail_sql_effect[Int64, R](sql_c, err)


def list_menu_items[R: HasMemory & Deinitable](sql_client: SqlClient, sql_c: EffectConstruction[SqlError, R]) -> Effect[SqlRowSet, SqlError, R]:
    """Return a lazy `Effect` querying all cafe menu items from `cafe_menu_items`."""
    return _query_static_rows(sql_client, sql_c, _LIST_MENU_SQL)


def list_pickup_orders_for_user[R: HasMemory & Deinitable](
    sql_client: SqlClient, sql_c: EffectConstruction[SqlError, R], username: String
) -> Effect[SqlRowSet, SqlError, R]:
    """Return a lazy `Effect` querying persisted orders for `username`."""
    try:
        return sql_client.query_rows(sql_c, build_list_pickup_orders_stmt(username))
    except err:
        return fail_sql_effect[SqlRowSet, R](sql_c, err)


def list_active_orders_for_barista[R: HasMemory & Deinitable](sql_client: SqlClient, sql_c: EffectConstruction[SqlError, R]) -> Effect[SqlRowSet, SqlError, R]:
    """Return a lazy `Effect` querying open barista queue orders (`placed`/`preparing`/`ready`)."""
    return _query_static_rows(sql_client, sql_c, _LIST_ACTIVE_SQL)


def count_pickup_orders[R: HasMemory & Deinitable](sql_client: SqlClient, sql_c: EffectConstruction[SqlError, R]) -> Effect[Int64, SqlError, R]:
    """Return a lazy `Effect` counting persisted orders in `cafe_pickup_orders`."""
    return _scalar_static_i64(sql_client, sql_c, "SELECT COUNT(*) FROM cafe_pickup_orders")


def count_open_barista_orders[R: HasMemory & Deinitable](sql_client: SqlClient, sql_c: EffectConstruction[SqlError, R]) -> Effect[Int64, SqlError, R]:
    """Return a lazy `Effect` counting active orders waiting on the barista bar."""
    return _scalar_static_i64(
        sql_client, sql_c, "SELECT COUNT(*) FROM cafe_pickup_orders WHERE status IN ('placed', 'preparing', 'ready')"
    )


def query_featured_menu_item[R: HasMemory & Deinitable](sql_client: SqlClient, sql_c: EffectConstruction[SqlError, R]) -> Effect[SqlRowSet, SqlError, R]:
    """Return a lazy `Effect` loading the featured signature drink for `ReadThrough` cache."""
    return _query_static_rows(
        sql_client, sql_c, "SELECT name_en, name_fr FROM cafe_menu_items ORDER BY price_cents DESC LIMIT 1"
    )


def decode_menu_items(rows: SqlRowSet) raises SqlError -> List[MenuItem]:
    var n = rows.len()
    var out = List[MenuItem](capacity=n)
    for i in range(n):
        var r = rows.row(i)
        out.append(MenuItem(
            r.get_i64(0), String(r.get_text(1)), String(r.get_text(2)),
            String(r.get_text(3)), String(r.get_text(4)), String(r.get_text(5)), r.get_i64(6),
        ))
    return out^


def decode_pickup_orders(rows: SqlRowSet) raises SqlError -> List[PickupOrder]:
    var n = rows.len()
    var out = List[PickupOrder](capacity=n)
    for i in range(n):
        var r = rows.row(i)
        out.append(PickupOrder(
            r.get_i64(0), String(r.get_text(1)), String(r.get_text(2)), String(r.get_text(3)),
            String(r.get_text(4)), String(r.get_text(5)), String(r.get_text(6)), String(r.get_text(7)),
            r.get_i64(8) != Int64(0), r.get_i64(9), r.get_i64(10), r.get_i64(11),
        ))
    return out^
