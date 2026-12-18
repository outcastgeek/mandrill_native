"""Styled, CSP-nonced pure `effect_html` + `@ui-sdk/web` pages and composable layouts for Full-Stack Cafe."""

from .admin import AdminAccountsPageView, AdminRolesPageView
from .auth import AuthPageView, auth_js_src
from .dashboard import DASHBOARD_TITLE, DashboardPageView, dashboard_js_src
from .home import HomePageView, home_js_src
from .menu import MenuPageView, menu_js_src
from .pickup import (
    CafeStreamBaristaSlotNode,
    CafeStreamOrdersSlotNode,
    CafeStreamSlotFallbackNode,
    CafeStreamSpecialsSlotNode,
    PickupStreamView,
    pickup_header,
    pickup_js_src,
    pickup_order_form,
    pickup_orders_card,
    pickup_stream_js_src,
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
