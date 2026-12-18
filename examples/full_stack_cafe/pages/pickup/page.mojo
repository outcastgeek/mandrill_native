"""Asset entry for `GET /{lang}/pickup` (composed directly via `frag[pickup_header, pickup_order_form, pickup_orders_card]`)."""

from ..theme import CAFE_VITE_ASSETS


@inline(.always)
def pickup_js_src() -> StaticString:
    """Resolve the hashed Vite pickup page script URL zero-copy from `.rodata`.
    """
    return CAFE_VITE_ASSETS.asset_url["assets/js/pickup.js"]()
