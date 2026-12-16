"""Asset entry for `GET /{lang}/pickup` (composed directly via `frag[pickup_header, pickup_order_form, pickup_orders_card]`)."""

from vite_manifest import asset_url
from ...routes import CAFE_ROUTES

comptime PICKUP_JS_SRC: StaticString = CAFE_ROUTES.static_path_const[
    "static", asset_url["assets/js/pickup.js"]()
]()
