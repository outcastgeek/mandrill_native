"""Unified `_sqlx_migrations` schema steps and initial artisanal menu seed statements."""

from effect_sql import MigrationStep, OneShotStatement, SqlBatch, SqlError
from effect_server_identity import identity_migration_step


def build_cafe_migration_steps() raises -> List[MigrationStep]:
    """Combine `identity_migration_step()` with `cafe_menu_items` and `cafe_pickup_orders`.
    """
    var id_mig = identity_migration_step()
    var steps = List[MigrationStep](capacity=4)
    steps.append(id_mig.copy())
    steps.append(
        MigrationStep.static_step(
            id_mig.version + Int64(1),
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
        )
    )
    steps.append(
        MigrationStep.static_step(
            id_mig.version + Int64(2),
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
        )
    )
    steps.append(
        MigrationStep.static_step(
            id_mig.version + Int64(3),
            "extend_cafe_pickup_orders_customization",
            (
                "ALTER TABLE cafe_pickup_orders ADD COLUMN size TEXT NOT NULL"
                " DEFAULT 'medium';"
                "ALTER TABLE cafe_pickup_orders ADD COLUMN temperature TEXT NOT"
                " NULL DEFAULT 'hot';"
                "ALTER TABLE cafe_pickup_orders ADD COLUMN milk TEXT NOT NULL"
                " DEFAULT 'whole';"
                "ALTER TABLE cafe_pickup_orders ADD COLUMN extra_shot INTEGER"
                " NOT NULL DEFAULT 0;"
                "ALTER TABLE cafe_pickup_orders ADD COLUMN quantity INTEGER NOT"
                " NULL DEFAULT 1;"
                "ALTER TABLE cafe_pickup_orders ADD COLUMN unit_price_cents"
                " INTEGER NOT NULL DEFAULT 0;"
                "ALTER TABLE cafe_pickup_orders ADD COLUMN total_price_cents"
                " INTEGER NOT NULL DEFAULT 0;"
            ),
            "",
        )
    )
    return steps^


def build_seed_menu_statements() raises SqlError -> List[OneShotStatement]:
    """Return idempotent `INSERT OR IGNORE` statements for the 4 featured cafe drinks.
    """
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
