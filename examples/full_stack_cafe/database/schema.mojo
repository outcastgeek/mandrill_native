"""Unified `_sqlx_migrations` catalog, pure-Mojo `SqlSchema`, comptime Turso verification, and menu seed."""

from effect_sql import (
    Cols,
    MigrationStep,
    OneShotStatement,
    SQL_BOOL,
    SQL_INT64,
    SQL_TEXT,
    SqlBatch,
    SqlCol,
    SqlError,
    SqlSchema,
    SqlVerificationQuery,
    StaticMigrationCatalog,
    StaticMigrationStep,
    checked_raw_sql,
    verify_migrations_comptime,
    verify_schema_query_comptime,
)
from effect_server_identity import identity_migration_step

# Canonical SQLx migration journal table shared between `effect_server_identity` and Cafe tables.
comptime CAFE_MIGRATION_JOURNAL: StaticString = "_sqlx_migrations"

# ---------------------------------------------------------------------------
# 1. Pure-Mojo Compile-Time Relational Schema (`CAFE_DB_SCHEMA`)
# ---------------------------------------------------------------------------

comptime CAFE_DB_SCHEMA = (
    SqlSchema()
    .table[
        "cafe_menu_items",
        SqlCol["id", SQL_INT64, pk=True],
        SqlCol["slug", SQL_TEXT],
        SqlCol["name_en", SQL_TEXT],
        SqlCol["name_fr", SQL_TEXT],
        SqlCol["description_en", SQL_TEXT],
        SqlCol["description_fr", SQL_TEXT],
        SqlCol["price_cents", SQL_INT64],
    ]()
    .table[
        "cafe_pickup_orders",
        SqlCol["id", SQL_INT64, pk=True],
        SqlCol["username", SQL_TEXT],
        SqlCol[
            "item_slug",
            SQL_TEXT,
            fk_table="cafe_menu_items",
            fk_col="slug",
        ],
        SqlCol["status", SQL_TEXT],
        SqlCol["note", SQL_TEXT],
        SqlCol["size", SQL_TEXT],
        SqlCol["temperature", SQL_TEXT],
        SqlCol["milk", SQL_TEXT],
        SqlCol["extra_shot", SQL_BOOL],
        SqlCol["quantity", SQL_INT64],
        SqlCol["unit_price_cents", SQL_INT64],
        SqlCol["total_price_cents", SQL_INT64],
    ]()
)

comptime CAFE_MENU_COLS = Cols[
    "id",
    "slug",
    "name_en",
    "name_fr",
    "description_en",
    "description_fr",
    "price_cents",
]

comptime CAFE_ORDER_COLS = Cols[
    "id",
    "username",
    "item_slug",
    "status",
    "note",
    "size",
    "temperature",
    "milk",
    "extra_shot",
    "quantity",
    "unit_price_cents",
    "total_price_cents",
]

comptime CAFE_ORDER_INSERT_COLS = Cols[
    "username",
    "item_slug",
    "status",
    "note",
    "size",
    "temperature",
    "milk",
    "extra_shot",
    "quantity",
    "unit_price_cents",
    "total_price_cents",
]

# ---------------------------------------------------------------------------
# 2. Strictly Ascending Reversible Turso Migration Catalog (`CAFE_MIGRATIONS`)
# ---------------------------------------------------------------------------
# Versions 202_610_090_002..202_610_090_004 strictly follow `identity_migration_step()`
# (`202_610_090_001`). Step 4 uses native Turso `ALTER TABLE ... DROP COLUMN` reversibility.

comptime CAFE_MIGRATIONS = StaticMigrationCatalog[
    StaticMigrationStep[
        Int64(202_610_090_002),
        "create_cafe_menu_items",
        (
            "CREATE TABLE IF NOT EXISTS cafe_menu_items ("
            "id INTEGER PRIMARY KEY AUTOINCREMENT, "
            "slug TEXT NOT NULL UNIQUE, "
            "name_en TEXT NOT NULL, "
            "name_fr TEXT NOT NULL, "
            "description_en TEXT NOT NULL, "
            "description_fr TEXT NOT NULL, "
            "price_cents INTEGER NOT NULL"
            ");"
        ),
        "DROP TABLE IF EXISTS cafe_menu_items;",
    ],
    StaticMigrationStep[
        Int64(202_610_090_003),
        "create_cafe_pickup_orders",
        (
            "CREATE TABLE IF NOT EXISTS cafe_pickup_orders ("
            "id INTEGER PRIMARY KEY AUTOINCREMENT, "
            "username TEXT NOT NULL, "
            "item_slug TEXT NOT NULL, "
            "status TEXT NOT NULL, "
            "note TEXT NOT NULL DEFAULT ''"
            ");"
        ),
        "DROP TABLE IF EXISTS cafe_pickup_orders;",
    ],
    StaticMigrationStep[
        Int64(202_610_090_004),
        "extend_cafe_pickup_orders_customization",
        (
            "ALTER TABLE cafe_pickup_orders ADD COLUMN size TEXT NOT NULL"
            " DEFAULT 'medium'; "
            "ALTER TABLE cafe_pickup_orders ADD COLUMN temperature TEXT NOT"
            " NULL DEFAULT 'hot'; "
            "ALTER TABLE cafe_pickup_orders ADD COLUMN milk TEXT NOT NULL"
            " DEFAULT 'whole'; "
            "ALTER TABLE cafe_pickup_orders ADD COLUMN extra_shot INTEGER"
            " NOT NULL DEFAULT 0; "
            "ALTER TABLE cafe_pickup_orders ADD COLUMN quantity INTEGER NOT"
            " NULL DEFAULT 1; "
            "ALTER TABLE cafe_pickup_orders ADD COLUMN unit_price_cents"
            " INTEGER NOT NULL DEFAULT 0; "
            "ALTER TABLE cafe_pickup_orders ADD COLUMN total_price_cents"
            " INTEGER NOT NULL DEFAULT 0;"
        ),
        (
            "ALTER TABLE cafe_pickup_orders DROP COLUMN total_price_cents; "
            "ALTER TABLE cafe_pickup_orders DROP COLUMN unit_price_cents; "
            "ALTER TABLE cafe_pickup_orders DROP COLUMN quantity; "
            "ALTER TABLE cafe_pickup_orders DROP COLUMN extra_shot; "
            "ALTER TABLE cafe_pickup_orders DROP COLUMN milk; "
            "ALTER TABLE cafe_pickup_orders DROP COLUMN temperature; "
            "ALTER TABLE cafe_pickup_orders DROP COLUMN size;"
        ),
    ],
]

comptime _CAFE_MIGRATIONS_VERIFIED = verify_migrations_comptime[
    CAFE_MIGRATIONS, verify_reversibility=True
]()

# ---------------------------------------------------------------------------
# 3. Compile-Time Schema Queries & Turso `describe()`-Verified `CheckedSqlQuery`
# ---------------------------------------------------------------------------

comptime SCHEMA_Q_LIST_MENU = (
    CAFE_DB_SCHEMA.select["cafe_menu_items", CAFE_MENU_COLS]()
    .order_by["id"]()
)

comptime SCHEMA_Q_FIND_MENU_PRICE = (
    CAFE_DB_SCHEMA.select["cafe_menu_items", Cols["price_cents"]]()
    .where_eq["slug"]()
    .limit[1]()
)

comptime SCHEMA_Q_LIST_PICKUP_ORDERS = (
    CAFE_DB_SCHEMA.select["cafe_pickup_orders", CAFE_ORDER_COLS]()
    .where_eq["username"]()
    .order_by["id", desc=True]()
)

comptime SCHEMA_Q_GET_ORDER_BY_ID = (
    CAFE_DB_SCHEMA.select["cafe_pickup_orders", CAFE_ORDER_COLS]()
    .where_eq["id"]()
    .limit[1]()
)

comptime SCHEMA_Q_UPDATE_ORDER_STATUS = (
    CAFE_DB_SCHEMA.update["cafe_pickup_orders", Cols["status"]]()
    .where_eq["id"]()
)

comptime SCHEMA_Q_INSERT_FULL_ORDER = (
    CAFE_DB_SCHEMA.insert["cafe_pickup_orders", CAFE_ORDER_INSERT_COLS]()
)

comptime SCHEMA_Q_FEATURED_MENU_ITEM = (
    CAFE_DB_SCHEMA.select["cafe_menu_items", Cols["name_en", "name_fr"]]()
    .order_by["price_cents", desc=True]()
    .limit[1]()
)

comptime Q_LIST_ACTIVE_ORDERS = checked_raw_sql[
    CAFE_MIGRATIONS,
    (
        "SELECT id, username, item_slug, status, note, size, temperature,"
        " milk, extra_shot, quantity, unit_price_cents, total_price_cents"
        " FROM cafe_pickup_orders WHERE status IN ('placed', 'preparing',"
        " 'ready') ORDER BY id ASC"
    ),
    expected_params=0,
]()

comptime Q_COUNT_PICKUP_ORDERS = checked_raw_sql[
    CAFE_MIGRATIONS,
    "SELECT COUNT(*) FROM cafe_pickup_orders",
    expected_params=0,
]()

comptime Q_COUNT_OPEN_BARISTA_ORDERS = checked_raw_sql[
    CAFE_MIGRATIONS,
    (
        "SELECT COUNT(*) FROM cafe_pickup_orders WHERE status IN ('placed',"
        " 'preparing', 'ready')"
    ),
    expected_params=0,
]()

comptime Q_LAST_INSERT_ROWID = checked_raw_sql[
    CAFE_MIGRATIONS,
    "SELECT last_insert_rowid()",
    expected_params=0,
]()

comptime Q_DAILY_REVENUE_CTE = checked_raw_sql[
    CAFE_MIGRATIONS,
    (
        "WITH non_cancelled AS ("
        "SELECT id, quantity, total_price_cents FROM cafe_pickup_orders"
        " WHERE status IN ('placed', 'preparing', 'ready', 'collected')"
        ") "
        "SELECT COUNT(*) AS order_count,"
        " COALESCE(SUM(quantity), 0) AS cups_sold,"
        " COALESCE(SUM(total_price_cents), 0) AS revenue_cents"
        " FROM non_cancelled"
    ),
    expected_params=0,
]()


def verify_cafe_sql_comptime():
    """Verify `CAFE_MIGRATIONS` reversibility and all 12 Cafe queries via real Turso at `mojo build`."""
    comptime assert (
        _CAFE_MIGRATIONS_VERIFIED.step_count == 3
        and _CAFE_MIGRATIONS_VERIFIED.reversibility_verified
    ), "CAFE_MIGRATIONS failed compile-time Turso reversibility verification"

    comptime sc_list_menu = verify_schema_query_comptime[
        CAFE_MIGRATIONS, type_of(SCHEMA_Q_LIST_MENU)
    ]()
    comptime assert (
        sc_list_menu == 7
    ), "SCHEMA_Q_LIST_MENU must describe exactly 7 columns"
    comptime sc_find_price = verify_schema_query_comptime[
        CAFE_MIGRATIONS, type_of(SCHEMA_Q_FIND_MENU_PRICE)
    ]()
    comptime assert (
        sc_find_price == 1
    ), "SCHEMA_Q_FIND_MENU_PRICE must describe exactly 1 column"
    comptime sc_list_orders = verify_schema_query_comptime[
        CAFE_MIGRATIONS, type_of(SCHEMA_Q_LIST_PICKUP_ORDERS)
    ]()
    comptime assert (
        sc_list_orders == 12
    ), "SCHEMA_Q_LIST_PICKUP_ORDERS must describe exactly 12 columns"
    comptime sc_get_order = verify_schema_query_comptime[
        CAFE_MIGRATIONS, type_of(SCHEMA_Q_GET_ORDER_BY_ID)
    ]()
    comptime assert (
        sc_get_order == 12
    ), "SCHEMA_Q_GET_ORDER_BY_ID must describe exactly 12 columns"
    comptime sc_upd_status = verify_schema_query_comptime[
        CAFE_MIGRATIONS, type_of(SCHEMA_Q_UPDATE_ORDER_STATUS)
    ]()
    comptime assert (
        sc_upd_status == 0
    ), "SCHEMA_Q_UPDATE_ORDER_STATUS must describe 0 result columns"
    comptime sc_ins_order = verify_schema_query_comptime[
        CAFE_MIGRATIONS, type_of(SCHEMA_Q_INSERT_FULL_ORDER)
    ]()
    comptime assert (
        sc_ins_order == 0
    ), "SCHEMA_Q_INSERT_FULL_ORDER must describe 0 result columns"
    comptime sc_featured = verify_schema_query_comptime[
        CAFE_MIGRATIONS, type_of(SCHEMA_Q_FEATURED_MENU_ITEM)
    ]()
    comptime assert (
        sc_featured == 2
    ), "SCHEMA_Q_FEATURED_MENU_ITEM must describe exactly 2 columns"

    comptime assert (
        type_of(Q_LIST_ACTIVE_ORDERS).param_count == 0
        and type_of(Q_LIST_ACTIVE_ORDERS).col_count == 12
    ), "Q_LIST_ACTIVE_ORDERS must describe 0 params and 12 columns"
    comptime assert (
        type_of(Q_COUNT_PICKUP_ORDERS).param_count == 0
        and type_of(Q_COUNT_PICKUP_ORDERS).col_count == 1
    ), "Q_COUNT_PICKUP_ORDERS must describe 0 params and 1 column"
    comptime assert (
        type_of(Q_COUNT_OPEN_BARISTA_ORDERS).param_count == 0
        and type_of(Q_COUNT_OPEN_BARISTA_ORDERS).col_count == 1
    ), "Q_COUNT_OPEN_BARISTA_ORDERS must describe 0 params and 1 column"
    comptime assert (
        type_of(Q_LAST_INSERT_ROWID).param_count == 0
        and type_of(Q_LAST_INSERT_ROWID).col_count == 1
    ), "Q_LAST_INSERT_ROWID must describe 0 params and 1 column"
    comptime assert (
        type_of(Q_DAILY_REVENUE_CTE).param_count == 0
        and type_of(Q_DAILY_REVENUE_CTE).col_count == 3
    ), "Q_DAILY_REVENUE_CTE must describe 0 params and 3 aggregate columns"


# ---------------------------------------------------------------------------
# 4. Runtime Unified Migration Steps, Verification Queries & Menu Seed
# ---------------------------------------------------------------------------


def build_cafe_migration_steps() raises -> List[MigrationStep]:
    """Prepend `identity_migration_step()` (`202_610_090_001`) before `CAFE_MIGRATIONS`."""
    verify_cafe_sql_comptime()
    var id_mig = identity_migration_step()
    var cafe_steps = CAFE_MIGRATIONS.to_migration_steps()
    if len(cafe_steps) > 0 and cafe_steps[0].version <= id_mig.version:
        raise Error(
            "CAFE_MIGRATIONS first version must strictly exceed"
            " identity_migration_step().version"
        )
    var steps = List[MigrationStep](capacity=1 + len(cafe_steps))
    steps.append(id_mig^)
    while len(cafe_steps) > 0:
        steps.append(cafe_steps.pop(0))
    return steps^


def build_cafe_verification_queries() -> List[SqlVerificationQuery]:
    """Return all 12 Cafe SQL queries for live `migrate verify` checking against Turso `describe()`."""
    var out = List[SqlVerificationQuery](capacity=12)
    out.append(
        SqlVerificationQuery(
            String("list_menu"), SCHEMA_Q_LIST_MENU.sql_string(), Int64(0)
        )
    )
    out.append(
        SqlVerificationQuery(
            String("find_menu_price"),
            SCHEMA_Q_FIND_MENU_PRICE.sql_string(),
            Int64(1),
        )
    )
    out.append(
        SqlVerificationQuery(
            String("list_pickup_orders"),
            SCHEMA_Q_LIST_PICKUP_ORDERS.sql_string(),
            Int64(1),
        )
    )
    out.append(
        SqlVerificationQuery.static_query(
            "list_active_orders",
            type_of(Q_LIST_ACTIVE_ORDERS).SQL,
            Int64(type_of(Q_LIST_ACTIVE_ORDERS).param_count),
        )
    )
    out.append(
        SqlVerificationQuery(
            String("get_order_by_id"),
            SCHEMA_Q_GET_ORDER_BY_ID.sql_string(),
            Int64(1),
        )
    )
    out.append(
        SqlVerificationQuery(
            String("update_order_status"),
            SCHEMA_Q_UPDATE_ORDER_STATUS.sql_string(),
            Int64(2),
        )
    )
    out.append(
        SqlVerificationQuery(
            String("insert_full_order"),
            SCHEMA_Q_INSERT_FULL_ORDER.sql_string(),
            Int64(11),
        )
    )
    out.append(
        SqlVerificationQuery.static_query(
            "count_pickup_orders",
            type_of(Q_COUNT_PICKUP_ORDERS).SQL,
            Int64(type_of(Q_COUNT_PICKUP_ORDERS).param_count),
        )
    )
    out.append(
        SqlVerificationQuery.static_query(
            "count_open_barista_orders",
            type_of(Q_COUNT_OPEN_BARISTA_ORDERS).SQL,
            Int64(type_of(Q_COUNT_OPEN_BARISTA_ORDERS).param_count),
        )
    )
    out.append(
        SqlVerificationQuery(
            String("featured_menu_item"),
            SCHEMA_Q_FEATURED_MENU_ITEM.sql_string(),
            Int64(0),
        )
    )
    out.append(
        SqlVerificationQuery.static_query(
            "last_insert_rowid",
            type_of(Q_LAST_INSERT_ROWID).SQL,
            Int64(type_of(Q_LAST_INSERT_ROWID).param_count),
        )
    )
    out.append(
        SqlVerificationQuery.static_query(
            "daily_revenue_cte",
            type_of(Q_DAILY_REVENUE_CTE).SQL,
            Int64(type_of(Q_DAILY_REVENUE_CTE).param_count),
        )
    )
    return out^


def build_seed_menu_statements() raises SqlError -> List[OneShotStatement]:
    """Return idempotent `INSERT OR IGNORE` statements for the 4 featured cafe drinks."""
    var stmts = List[OneShotStatement](capacity=4)
    stmts.append(
        OneShotStatement.static_sql(
            "INSERT OR IGNORE INTO cafe_menu_items (slug, name_en, name_fr,"
            " description_en, description_fr, price_cents) VALUES ('espresso',"
            " 'Espresso', 'Expresso', 'Rich double-shot seasonal house roast.',"
            " 'Double expresso riche de notre torrefaction maison.', 350)"
        )
    )
    stmts.append(
        OneShotStatement.static_sql(
            "INSERT OR IGNORE INTO cafe_menu_items (slug, name_en, name_fr,"
            " description_en, description_fr, price_cents) VALUES"
            " ('oat-cortado', 'Oat Cortado', 'Cortado a l avoine', 'Equal parts"
            " espresso and velvety steamed oat milk.', 'Parts egales d expresso"
            " et de lait d avoine veloute.', 475)"
        )
    )
    stmts.append(
        OneShotStatement.static_sql(
            "INSERT OR IGNORE INTO cafe_menu_items (slug, name_en, name_fr,"
            " description_en, description_fr, price_cents) VALUES"
            " ('matcha-latte', 'Matcha Latte', 'Latte au matcha', 'Ceremonial"
            " Uji matcha whisked over steamed milk.', 'Matcha ceremoniel d Uji"
            " fouette sur lait chaud.', 550)"
        )
    )
    stmts.append(
        OneShotStatement.static_sql(
            "INSERT OR IGNORE INTO cafe_menu_items (slug, name_en, name_fr,"
            " description_en, description_fr, price_cents) VALUES"
            " ('maple-cold-brew', 'Seasonal Maple Cold Brew', 'Infusion froide"
            " a l erable', 'Slow-steeped cold brew kissed with Quebec maple"
            " syrup.', 'Infusion lente a froid relevee de sirop d erable du"
            " Quebec.', 525)"
        )
    )
    return stmts^


def build_seed_menu_batch() raises SqlError -> SqlBatch:
    """Pack the idempotent menu seed statements into one atomic `SqlBatch`."""
    var stmts = build_seed_menu_statements()
    var batch = SqlBatch()
    while len(stmts) > 0:
        batch.push(stmts.pop(0))
    return batch^
