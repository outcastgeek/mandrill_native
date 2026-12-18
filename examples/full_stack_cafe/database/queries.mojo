"""Comptime Turso-verified Cafe SQL statement builders, `RowDecoder`s, and `SqlClient`/`MerDbSession` queries."""

from effect import Effect, EffectConstruction, HasMemory
from effect_sql import (
    BorrowedSqlRow,
    CellCodec,
    OneShotStatement,
    RowDecoder,
    SqlClient,
    SqlError,
    SqlRowSet,
    StaticChoices,
)
from mer import MerDbSession
from .models import MenuItem, OrderCustomization, PickupOrder, on_sql_mem
from .schema import (
    Q_COUNT_OPEN_BARISTA_ORDERS,
    Q_COUNT_PICKUP_ORDERS,
    Q_DAILY_REVENUE_CTE,
    Q_LAST_INSERT_ROWID,
    Q_LIST_ACTIVE_ORDERS,
    SCHEMA_Q_FEATURED_MENU_ITEM,
    SCHEMA_Q_FIND_MENU_PRICE,
    SCHEMA_Q_GET_ORDER_BY_ID,
    SCHEMA_Q_INSERT_FULL_ORDER,
    SCHEMA_Q_LIST_MENU,
    SCHEMA_Q_LIST_PICKUP_ORDERS,
    SCHEMA_Q_UPDATE_ORDER_STATUS,
)


# ---------------------------------------------------------------------------
# 1. Typed `RowDecoder` Implementations over `effect_sql.CellCodec`
# ---------------------------------------------------------------------------


struct MenuItemDecoder(RowDecoder):
    """Validated zero-copy `RowDecoder` for `cafe_menu_items` rows."""

    comptime Output = MenuItem

    @staticmethod
    def decode[o: ImmOrigin](row: BorrowedSqlRow[o]) raises SqlError -> MenuItem:
        return MenuItem(
            CellCodec.i64_positive(row, "id"),
            CellCodec.non_empty_text(row, "slug"),
            CellCodec.non_empty_text(row, "name_en"),
            CellCodec.non_empty_text(row, "name_fr"),
            CellCodec.text(row, "description_en"),
            CellCodec.text(row, "description_fr"),
            CellCodec.i64_non_negative(row, "price_cents"),
        )


struct PickupOrderDecoder(RowDecoder):
    """Validated zero-copy `RowDecoder` for `cafe_pickup_orders` rows."""

    comptime Output = PickupOrder

    @staticmethod
    def decode[
        o: ImmOrigin
    ](row: BorrowedSqlRow[o]) raises SqlError -> PickupOrder:
        return PickupOrder(
            CellCodec.i64_positive(row, "id"),
            CellCodec.non_empty_text(row, "username"),
            CellCodec.non_empty_text(row, "item_slug"),
            CellCodec.choice_text(
                row,
                "status",
                StaticChoices[
                    "placed", "preparing", "ready", "collected", "cancelled"
                ](),
            ),
            CellCodec.text(row, "note"),
            CellCodec.text(row, "size"),
            CellCodec.text(row, "temperature"),
            CellCodec.text(row, "milk"),
            CellCodec.bool_strict(row, "extra_shot"),
            CellCodec.i64_positive(row, "quantity"),
            CellCodec.i64_non_negative(row, "unit_price_cents"),
            CellCodec.i64_non_negative(row, "total_price_cents"),
        )


def decode_menu_items(rows: SqlRowSet) raises SqlError -> List[MenuItem]:
    """Decode all rows in `rows` via `MenuItemDecoder` (`CellCodec`)."""
    return rows.decode_all[MenuItemDecoder]()


def decode_pickup_orders(rows: SqlRowSet) raises SqlError -> List[PickupOrder]:
    """Decode all rows in `rows` via `PickupOrderDecoder` (`CellCodec`)."""
    return rows.decode_all[PickupOrderDecoder]()


# ---------------------------------------------------------------------------
# 2. Regional `Effect[A, SqlError, R]` Value/Error Lifts
# ---------------------------------------------------------------------------


def succeed_sql_effect[A: Movable & Deinitable, R: HasMemory & Deinitable](
    sql_c: EffectConstruction[SqlError, R], var value: A
) -> Effect[A, SqlError, R]:
    """Lift a synchronous value into a regional `Effect[A, SqlError, R]`."""
    try:
        var mem = sql_c.memory().try_clone()
        return Effect[A, SqlError, R].succeed_once[on_sql_mem](value^, mem)
    except mem_err:
        return Effect[A, SqlError, R].refused(mem_err^, on_sql_mem)


def fail_sql_effect[A: Movable & Deinitable, R: HasMemory & Deinitable](
    sql_c: EffectConstruction[SqlError, R], err: SqlError
) -> Effect[A, SqlError, R]:
    """Lift a synchronous `SqlError` into an `Effect` backed by `sql_c`'s regional memory."""
    try:
        var mem = sql_c.memory().try_clone()
        return Effect[A, SqlError, R].fail_once[on_sql_mem](err, mem)
    except mem_err:
        return Effect[A, SqlError, R].refused(mem_err^, on_sql_mem)


# ---------------------------------------------------------------------------
# 3. Infallible Comptime-Verified Statement Builders (`SCHEMA_Q_*` / `Q_*`)
# ---------------------------------------------------------------------------


def build_list_menu_stmt() -> OneShotStatement:
    return SCHEMA_Q_LIST_MENU.bind()


def build_find_menu_price_stmt(slug: String) -> OneShotStatement:
    return SCHEMA_Q_FIND_MENU_PRICE.bind(slug)


def build_list_pickup_orders_stmt(username: String) -> OneShotStatement:
    return SCHEMA_Q_LIST_PICKUP_ORDERS.bind(username)


def build_list_active_orders_stmt() -> OneShotStatement:
    return Q_LIST_ACTIVE_ORDERS.bind()


def build_get_order_by_id_stmt(order_id: Int64) -> OneShotStatement:
    return SCHEMA_Q_GET_ORDER_BY_ID.bind(order_id)


def build_update_order_status_stmt(
    order_id: Int64, new_status: String
) -> OneShotStatement:
    return SCHEMA_Q_UPDATE_ORDER_STATUS.bind(new_status, order_id)


def build_insert_full_order_stmt(
    username: String,
    item_slug: String,
    status: String,
    custom: OrderCustomization,
    unit_price_cents: Int64,
    total_price_cents: Int64,
) -> OneShotStatement:
    return SCHEMA_Q_INSERT_FULL_ORDER.bind(
        username,
        item_slug,
        status,
        custom.note,
        custom.size,
        custom.temperature,
        custom.milk,
        custom.extra_shot,
        custom.quantity,
        unit_price_cents,
        total_price_cents,
    )


def build_insert_pickup_order_stmt(
    username: String, item_slug: String, status: String, note: String
) -> OneShotStatement:
    return build_insert_full_order_stmt(
        username,
        item_slug,
        status,
        OrderCustomization.standard(note.copy()),
        Int64(0),
        Int64(0),
    )


def build_count_pickup_orders_stmt() -> OneShotStatement:
    return Q_COUNT_PICKUP_ORDERS.bind()


def build_count_open_barista_orders_stmt() -> OneShotStatement:
    return Q_COUNT_OPEN_BARISTA_ORDERS.bind()


def build_featured_menu_item_stmt() -> OneShotStatement:
    return SCHEMA_Q_FEATURED_MENU_ITEM.bind()


def build_last_insert_rowid_stmt() -> OneShotStatement:
    return Q_LAST_INSERT_ROWID.bind()


def build_daily_revenue_cte_stmt() -> OneShotStatement:
    """Bind the compile-time Turso-verified daily revenue CTE (`Q_DAILY_REVENUE_CTE`)."""
    return Q_DAILY_REVENUE_CTE.bind()


# ---------------------------------------------------------------------------
# 4. `SqlClient` Query Effects (Background Cache Loaders, SSE/WS, Startup)
# ---------------------------------------------------------------------------


def list_menu_items[
    R: HasMemory & Deinitable
](
    sql_client: SqlClient, sql_c: EffectConstruction[SqlError, R]
) -> Effect[SqlRowSet, SqlError, R]:
    """Return a lazy `Effect` querying all cafe menu items from `cafe_menu_items`."""
    return sql_client.query_rows(sql_c, build_list_menu_stmt())


def list_menu_items_decoded[
    R: HasMemory & Deinitable
](
    sql_client: SqlClient, sql_c: EffectConstruction[SqlError, R]
) -> Effect[List[MenuItem], SqlError, R]:
    """Return a lazy `Effect` querying and decoding all cafe menu items."""
    return sql_client.query_decoded[MenuItemDecoder, R](
        sql_c, build_list_menu_stmt()
    )


def list_pickup_orders_for_user[
    R: HasMemory & Deinitable
](
    sql_client: SqlClient,
    sql_c: EffectConstruction[SqlError, R],
    username: String,
) -> Effect[SqlRowSet, SqlError, R]:
    """Return a lazy `Effect` querying persisted orders for `username`."""
    return sql_client.query_rows(sql_c, build_list_pickup_orders_stmt(username))


def list_pickup_orders_for_user_decoded[
    R: HasMemory & Deinitable
](
    sql_client: SqlClient,
    sql_c: EffectConstruction[SqlError, R],
    username: String,
) -> Effect[List[PickupOrder], SqlError, R]:
    """Return a lazy `Effect` querying and decoding persisted orders for `username`."""
    return sql_client.query_decoded[PickupOrderDecoder, R](
        sql_c, build_list_pickup_orders_stmt(username)
    )


def list_active_orders_for_barista[
    R: HasMemory & Deinitable
](
    sql_client: SqlClient, sql_c: EffectConstruction[SqlError, R]
) -> Effect[SqlRowSet, SqlError, R]:
    """Return a lazy `Effect` querying open barista queue orders (`placed`/`preparing`/`ready`)."""
    return sql_client.query_rows(sql_c, build_list_active_orders_stmt())


def list_active_orders_for_barista_decoded[
    R: HasMemory & Deinitable
](
    sql_client: SqlClient, sql_c: EffectConstruction[SqlError, R]
) -> Effect[List[PickupOrder], SqlError, R]:
    """Return a lazy `Effect` querying and decoding open barista queue orders."""
    return sql_client.query_decoded[PickupOrderDecoder, R](
        sql_c, build_list_active_orders_stmt()
    )


def count_pickup_orders[
    R: HasMemory & Deinitable
](
    sql_client: SqlClient, sql_c: EffectConstruction[SqlError, R]
) -> Effect[Int64, SqlError, R]:
    """Return a lazy `Effect` counting persisted orders in `cafe_pickup_orders`."""
    return sql_client.scalar_i64(sql_c, build_count_pickup_orders_stmt())


def count_open_barista_orders[
    R: HasMemory & Deinitable
](
    sql_client: SqlClient, sql_c: EffectConstruction[SqlError, R]
) -> Effect[Int64, SqlError, R]:
    """Return a lazy `Effect` counting active orders waiting on the barista bar."""
    return sql_client.scalar_i64(sql_c, build_count_open_barista_orders_stmt())


def query_featured_menu_item[
    R: HasMemory & Deinitable
](
    sql_client: SqlClient, sql_c: EffectConstruction[SqlError, R]
) -> Effect[SqlRowSet, SqlError, R]:
    """Return a lazy `Effect` loading the featured signature drink for `ReadThrough` cache."""
    return sql_client.query_rows(sql_c, build_featured_menu_item_stmt())


def query_daily_revenue[
    R: HasMemory & Deinitable
](
    sql_client: SqlClient, sql_c: EffectConstruction[SqlError, R]
) -> Effect[SqlRowSet, SqlError, R]:
    """Return a lazy `Effect` executing the comptime-verified daily revenue CTE."""
    return sql_client.query_rows(sql_c, build_daily_revenue_cte_stmt())


# ---------------------------------------------------------------------------
# 5. Pyramid `MerDbSession` Query Effects (Managed by `mer_tm` + `mer_retry`)
# ---------------------------------------------------------------------------


def list_menu_items_on_session[
    R: HasMemory & Deinitable
](
    dbsession: MerDbSession, sql_c: EffectConstruction[SqlError, R]
) -> Effect[List[MenuItem], SqlError, R]:
    """Query and decode all cafe menu items inside the active `mer_tm` transaction."""
    return dbsession.query_decoded[MenuItemDecoder, R](
        sql_c, build_list_menu_stmt()
    )


def list_menu_rows_on_session[
    R: HasMemory & Deinitable
](
    dbsession: MerDbSession, sql_c: EffectConstruction[SqlError, R]
) -> Effect[SqlRowSet, SqlError, R]:
    """Query raw `cafe_menu_items` rows inside the active `mer_tm` transaction."""
    return dbsession.query_rows(sql_c, build_list_menu_stmt())


def list_pickup_orders_on_session[
    R: HasMemory & Deinitable
](
    dbsession: MerDbSession,
    sql_c: EffectConstruction[SqlError, R],
    username: String,
) -> Effect[List[PickupOrder], SqlError, R]:
    """Query and decode persisted orders for `username` inside the active `mer_tm` transaction."""
    return dbsession.query_decoded[PickupOrderDecoder, R](
        sql_c, build_list_pickup_orders_stmt(username)
    )


def list_pickup_order_rows_on_session[
    R: HasMemory & Deinitable
](
    dbsession: MerDbSession,
    sql_c: EffectConstruction[SqlError, R],
    username: String,
) -> Effect[SqlRowSet, SqlError, R]:
    """Query raw persisted orders for `username` inside the active `mer_tm` transaction."""
    return dbsession.query_rows(sql_c, build_list_pickup_orders_stmt(username))


def list_active_orders_on_session[
    R: HasMemory & Deinitable
](
    dbsession: MerDbSession, sql_c: EffectConstruction[SqlError, R]
) -> Effect[List[PickupOrder], SqlError, R]:
    """Query and decode open barista orders inside the active `mer_tm` transaction."""
    return dbsession.query_decoded[PickupOrderDecoder, R](
        sql_c, build_list_active_orders_stmt()
    )


def list_active_order_rows_on_session[
    R: HasMemory & Deinitable
](
    dbsession: MerDbSession, sql_c: EffectConstruction[SqlError, R]
) -> Effect[SqlRowSet, SqlError, R]:
    """Query raw open barista orders inside the active `mer_tm` transaction."""
    return dbsession.query_rows(sql_c, build_list_active_orders_stmt())


def find_order_by_id_on_session[
    R: HasMemory & Deinitable
](
    dbsession: MerDbSession,
    sql_c: EffectConstruction[SqlError, R],
    order_id: Int64,
) -> Effect[Optional[PickupOrder], SqlError, R]:
    """Load and decode a single order by primary key inside the active `mer_tm` transaction."""
    return dbsession.first_decoded[PickupOrderDecoder, R](
        sql_c, build_get_order_by_id_stmt(order_id)
    )


def count_pickup_orders_on_session[
    R: HasMemory & Deinitable
](
    dbsession: MerDbSession, sql_c: EffectConstruction[SqlError, R]
) -> Effect[Int64, SqlError, R]:
    """Count all persisted orders inside the active `mer_tm` transaction."""
    return dbsession.scalar_i64(sql_c, build_count_pickup_orders_stmt())


def count_open_barista_orders_on_session[
    R: HasMemory & Deinitable
](
    dbsession: MerDbSession, sql_c: EffectConstruction[SqlError, R]
) -> Effect[Int64, SqlError, R]:
    """Count open barista orders inside the active `mer_tm` transaction."""
    return dbsession.scalar_i64(sql_c, build_count_open_barista_orders_stmt())


def query_featured_menu_item_on_session[
    R: HasMemory & Deinitable
](
    dbsession: MerDbSession, sql_c: EffectConstruction[SqlError, R]
) -> Effect[SqlRowSet, SqlError, R]:
    """Load the featured signature drink inside the active `mer_tm` transaction."""
    return dbsession.query_rows(sql_c, build_featured_menu_item_stmt())


def query_daily_revenue_on_session[
    R: HasMemory & Deinitable
](
    dbsession: MerDbSession, sql_c: EffectConstruction[SqlError, R]
) -> Effect[SqlRowSet, SqlError, R]:
    """Execute the comptime-verified daily revenue CTE inside the active `mer_tm` transaction."""
    return dbsession.query_rows(sql_c, build_daily_revenue_cte_stmt())
