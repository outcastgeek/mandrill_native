"""Server-authoritative coffee order validation and pricing rules (zero silent clamps)."""

from .models import OrderCustomization, OrderPricingResult

comptime SIZE_SMALL_SURCHARGE_CENTS: Int64 = Int64(0)
comptime SIZE_MEDIUM_SURCHARGE_CENTS: Int64 = Int64(75)
comptime SIZE_LARGE_SURCHARGE_CENTS: Int64 = Int64(150)
comptime MILK_ALT_SURCHARGE_CENTS: Int64 = Int64(75)
comptime EXTRA_SHOT_SURCHARGE_CENTS: Int64 = Int64(125)
comptime MIN_ORDER_QUANTITY: Int64 = Int64(1)
comptime MAX_ORDER_QUANTITY: Int64 = Int64(10)
comptime MAX_ORDER_NOTE_BYTES: Int = 200


def validate_order_customization(
    item_slug: String, custom: OrderCustomization
) -> StaticString:
    """Validate order customization strictly; returns `""` when valid or a typed error code.
    """
    if len(item_slug.as_bytes()) == 0 or len(item_slug.as_bytes()) > 64:
        return "invalid_item"
    if (
        custom.size != "small"
        and custom.size != "medium"
        and custom.size != "large"
    ):
        return "invalid_size"
    if custom.temperature != "hot" and custom.temperature != "iced":
        return "invalid_temperature"
    if (
        custom.milk != "whole"
        and custom.milk != "oat"
        and custom.milk != "almond"
        and custom.milk != "none"
    ):
        return "invalid_milk"
    if (
        custom.quantity < MIN_ORDER_QUANTITY
        or custom.quantity > MAX_ORDER_QUANTITY
    ):
        return "invalid_quantity"
    if len(custom.note.as_bytes()) > MAX_ORDER_NOTE_BYTES:
        return "note_too_long"
    return ""


def size_surcharge_cents(size: String) -> Int64:
    if size == "large":
        return SIZE_LARGE_SURCHARGE_CENTS
    if size == "medium":
        return SIZE_MEDIUM_SURCHARGE_CENTS
    return SIZE_SMALL_SURCHARGE_CENTS


def milk_surcharge_cents(milk: String) -> Int64:
    if milk == "oat" or milk == "almond":
        return MILK_ALT_SURCHARGE_CENTS
    return Int64(0)


def compute_order_pricing(
    base_price_cents: Int64, custom: OrderCustomization
) -> OrderPricingResult:
    """Compute server-authoritative unit and total prices in integer cents."""
    var unit = (
        base_price_cents
        + size_surcharge_cents(custom.size)
        + milk_surcharge_cents(custom.milk)
    )
    if custom.extra_shot:
        unit += EXTRA_SHOT_SURCHARGE_CENTS
    var total = unit * custom.quantity
    return OrderPricingResult(unit, total)
