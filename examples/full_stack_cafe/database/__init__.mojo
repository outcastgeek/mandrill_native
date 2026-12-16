"""Shared `effect_sql` database setup, unified `_sqlx_migrations` catalog, and Cafe SQL Effects."""

from .bootstrap import migrate_and_seed_cafe_db_effect
from .models import (
    MenuItem,
    OrderCustomization,
    OrderPricingResult,
    OrderTxOutcome,
    PickupOrder,
    format_cents,
    on_sql_mem,
)
from .order_tx import (
    advance_barista_order,
    cancel_customer_order,
    collect_existing_order,
    place_coffee_order,
)
from .pricing import (
    EXTRA_SHOT_SURCHARGE_CENTS,
    MAX_ORDER_NOTE_BYTES,
    MAX_ORDER_QUANTITY,
    MILK_ALT_SURCHARGE_CENTS,
    MIN_ORDER_QUANTITY,
    SIZE_LARGE_SURCHARGE_CENTS,
    SIZE_MEDIUM_SURCHARGE_CENTS,
    SIZE_SMALL_SURCHARGE_CENTS,
    compute_order_pricing,
    validate_order_customization,
)
from .queries import (
    build_find_menu_price_stmt,
    build_get_order_by_id_stmt,
    build_insert_full_order_stmt,
    build_insert_pickup_order_stmt,
    build_list_active_orders_stmt,
    build_list_menu_stmt,
    build_list_pickup_orders_stmt,
    build_update_order_status_stmt,
    count_open_barista_orders,
    count_pickup_orders,
    decode_menu_items,
    decode_pickup_orders,
    list_active_orders_for_barista,
    list_menu_items,
    list_pickup_orders_for_user,
    query_featured_menu_item,
)
from .schema import (
    build_cafe_migration_steps,
    build_seed_menu_batch,
    build_seed_menu_statements,
)
from .tx_api import collect_pickup_order, create_pickup_order
