"""Styled, CSP-nonced pure `effect_html` + `@ui-sdk/web` pages and composable layouts for Full-Stack Cafe."""

from .auth import AUTH_JS_SRC, AuthPageView
from .dashboard import DASHBOARD_JS_SRC, DASHBOARD_TITLE, DashboardPageView
from .home import HOME_JS_SRC, HomePageView
from .menu import MENU_JS_SRC, MenuPageView
from .pickup import (
    CafeStreamBaristaSlotNode,
    CafeStreamOrdersSlotNode,
    CafeStreamSlotFallbackNode,
    CafeStreamSpecialsSlotNode,
    PICKUP_JS_SRC,
    PICKUP_STREAM_JS_SRC,
    PickupStreamView,
    pickup_header,
    pickup_order_form,
    pickup_orders_card,
)
from .theme import (
    CafeContainerWrap,
    CafeDocHead,
    CafeDocWrap,
    CafeFooterNode,
    CafeFooterWrap,
    CafeHeadNode,
    CafeMainWrap,
    CafeNavWrap,
    CafeNavbarNode,
    CafeOrderOverlaysNode,
    CafeOverlaysWrap,
    StandardGroupWrap,
    StorefrontGroupWrap,
    StreamGroupWrap,
    cafe_container,
    cafe_document,
    cafe_footer,
    cafe_main,
    cafe_navbar,
    cafe_overlays,
    standard_group,
    storefront_group,
    stream_group,
)
