"""Pure-Mojo `.rodata` root fallback translations (`en-US`) for `CAFE_I18N`."""

from mer import static_locale_bundle
from .catalog import CAFE_I18N

comptime _EN_THEME = (
    static_locale_bundle(CAFE_I18N)
    .add["en-US", "brand_name", "Mandrill Cafe"]()
    .add["en-US", "nav_primary_aria", "Primary"]()
    .add["en-US", "nav_home", "Home"]()
    .add["en-US", "nav_menu", "Menu"]()
    .add["en-US", "nav_login", "Sign In"]()
    .add["en-US", "nav_pickup", "Pickup Counter"]()
    .add["en-US", "nav_stream", "Streaming SSR"]()
    .add["en-US", "nav_dashboard", "Dashboard"]()
    .add["en-US", "nav_admin_roles", "RBAC Roles"]()
    .add["en-US", "nav_admin_accounts", "RBAC Accounts"]()
    .add["en-US", "nav_health", "Health"]()
    .add["en-US", "lang_en_short", "EN"]()
    .add["en-US", "lang_fr_short", "FR"]()
    .add["en-US", "lang_fr_ca_short", "FR-CA"]()
    .add["en-US", "lang_en_label", "English (en-US)"]()
    .add["en-US", "lang_fr_label", "Français (fr)"]()
    .add["en-US", "lang_fr_ca_label", "Français (fr-CA)"]()
    .add[
        "en-US",
        "footer_meta",
        (
            "Mandrill Cafe · 8 Mojo Effect Packages · 11 Disjoint Segments"
            " ({mb} MiB root MemoryPlan · metrics :{port})"
        ),
    ]()
    .add["en-US", "footer_prometheus_link", "Prometheus /metrics"]()
    .add["en-US", "confirm_action_title", "Confirm Action"]()
    .add[
        "en-US",
        "confirm_action_desc",
        "Confirm this requested action before continuing.",
    ]()
    .add["en-US", "btn_cancel", "Cancel"]()
    .add["en-US", "btn_confirm", "Confirm"]()
    .add["en-US", "btn_close", "Close"]()
    .add["en-US", "btn_sign_out", "Sign Out"]()
    .add[
        "en-US",
        "confirm_sign_out",
        "Sign out of your Mandrill Cafe session?",
    ]()
    .add["en-US", "bag_title", "Order Bag"]()
    .add[
        "en-US",
        "bag_desc",
        (
            "Review your customized drinks before submitting them to the"
            " barista queue."
        ),
    ]()
    .add[
        "en-US",
        "bag_empty",
        (
            "Your order bag is empty. Choose any drink to customize and add it"
            " here."
        ),
    ]()
    .add["en-US", "bag_estimated_total", "Estimated Total"]()
    .add["en-US", "bag_clear_btn", "Clear Bag"]()
    .add["en-US", "bag_checkout_btn", "Checkout Bag"]()
    .add[
        "en-US",
        "bag_checkout_confirm",
        "Submit all drinks in your Order Bag to the barista bar?",
    ]()
    .add["en-US", "customizer_aria", "Drink Customizer"]()
    .add["en-US", "customizer_title", "Customize Drink"]()
    .add[
        "en-US",
        "customizer_desc",
        "Choose size, temperature, milk, and barista notes.",
    ]()
    .add["en-US", "field_size", "Size"]()
    .add["en-US", "field_temperature", "Temperature"]()
    .add["en-US", "field_milk", "Milk"]()
    .add["en-US", "field_extra_shot", "Extra Espresso Shot (+$1.25)"]()
    .add["en-US", "field_quantity", "Quantity"]()
    .add["en-US", "aria_dec_qty", "Decrease quantity"]()
    .add["en-US", "aria_inc_qty", "Increase quantity"]()
    .add["en-US", "field_barista_note", "Barista Note"]()
    .add["en-US", "placeholder_barista_note", "e.g. light ice, extra foam"]()
    .add["en-US", "price_preview_default", "$4.25 each · Total $4.25"]()
    .add["en-US", "customizer_add_btn", "Add to Order Bag"]()
    .add["en-US", "customizer_order_now_btn", "Place Order Now"]()
    .add[
        "en-US",
        "customizer_order_now_confirm",
        "Place this coffee order now?",
    ]()
    .add["en-US", "size_small", "Small"]()
    .add["en-US", "size_medium", "Medium +$0.75"]()
    .add["en-US", "size_large", "Large +$1.50"]()
    .add["en-US", "temp_hot", "Hot"]()
    .add["en-US", "temp_iced", "Iced"]()
    .add["en-US", "milk_whole", "Whole Milk"]()
    .add["en-US", "milk_oat", "Oat Milk (+$0.75)"]()
    .add["en-US", "milk_almond", "Almond Milk (+$0.75)"]()
    .add["en-US", "milk_none", "No Milk"]()
    .add["en-US", "status_idle", "Idle"]()
    .add["en-US", "btn_order_drink", "Order {drink}"]()
)

comptime _EN_HOME = (
    static_locale_bundle(CAFE_I18N)
    .add[
        "en-US", "home_title", "Mandrill Cafe · Full-Stack Mojo Reference App"
    ]()
    .add["en-US", "home_hero_heading", "Mandrill Full-Stack Cafe"]()
    .add[
        "en-US",
        "home_hero_desc",
        (
            "A real native coffeehouse web application built in Mojo 1.3 +"
            " Rust ASGI, composing all 8 Mojo Effect packages across 11"
            " physically disjoint regional memory segments — with live coffee"
            " ordering, transactional SQL, cookie + CSRF identity, zero-JS"
            " Declarative Shadow DOM Suspense, Datastar SSE telemetry, and"
            " WebSockets."
        ),
    ]()
    .add["en-US", "home_cta_menu", "Browse Menu"]()
    .add["en-US", "home_cta_login", "Sign In / Register"]()
    .add["en-US", "home_cta_pickup", "Customer Pickup Counter"]()
    .add["en-US", "home_cta_dashboard", "Operator Dashboard"]()
    .add["en-US", "stat_memory_label", "Root MemoryPlan"]()
    .add["en-US", "stat_memory_sub", "11 disjoint segments"]()
    .add["en-US", "stat_requests_label", "HTTP Requests"]()
    .add["en-US", "stat_requests_sub", "HTTP/1.1 + HTTP/2 h2c"]()
    .add["en-US", "stat_pickup_label", "Pickup Orders"]()
    .add["en-US", "stat_pickup_sub", "Linear SqlTransaction"]()
    .add["en-US", "stat_cache_ws_label", "Cache Hits / WS"]()
    .add["en-US", "stat_cache_ws_sub", "Tier-1 SeqLock + RFC 6455"]()
    .add["en-US", "home_drinks_heading", "Featured Drinks (Live from SQL)"]()
    .add[
        "en-US",
        "home_drinks_desc",
        (
            "Queried from cafe_menu_items inside Region[SqlSeg]. Customize any"
            " drink to order."
        ),
    ]()
    .add["en-US", "home_drinks_full_menu_btn", "Full Localized Menu"]()
    .add["en-US", "home_ws_heading", "Live WebSocket Order Console ({path})"]()
    .add[
        "en-US",
        "home_ws_desc",
        (
            "Send a real RFC 6455 WebSocket frame through AsgiServer and"
            " inspect the live JSON status reply."
        ),
    ]()
    .add["en-US", "home_ws_input_label", "WebSocket Order Ping"]()
    .add["en-US", "home_ws_send_btn", "Send Live Order Ping"]()
    .add["en-US", "home_ws_reconnect_btn", "Reconnect WebSocket"]()
    .add["en-US", "home_ws_waiting", "Waiting for WebSocket connection..."]()
    .add[
        "en-US",
        "home_tour_heading",
        "Explore the Full Stack (8 Mojo Effect Packages)",
    ]()
    .add[
        "en-US",
        "home_tour_desc",
        (
            "Every route exercises real native capabilities backed by one"
            " sealed root MemoryPlan carved into 11 disjoint segments."
        ),
    ]()
    .add["en-US", "home_tour_aria", "Full Stack Architecture Tour"]()
    .add[
        "en-US",
        "home_tour_effect_asgi_body",
        (
            "11 disjoint Region segments, MAXCPUProvider fibers, effect.schema"
            " JSON, HTTP/1.1 + HTTP/2 h2c, Lifespan, and RFC 6455 WebSockets."
        ),
    ]()
    .add[
        "en-US",
        "home_tour_effect_sql_body",
        (
            "Unified _sqlx_migrations, menu queries, server-authoritative"
            " order pricing, and linear SqlTransaction commits/rollbacks."
        ),
    ]()
    .add[
        "en-US",
        "home_tour_effect_identity_body",
        (
            "Volatile-zeroed SecretBytes, AES-256-CBC Data Protection keyring,"
            " dual Set-Cookie auth + CSRF verification, and role-based route"
            " guards."
        ),
    ]()
    .add[
        "en-US",
        "home_tour_effect_html_web_body",
        (
            "CSP-nonced HTML5, single-tree Declarative Shadow DOM Suspense"
            " SSR, Tier-1 OutputCache, Vite .rodata assets, pure-Mojo i18n,"
            " zstd, Datastar SSE, and @ui-sdk/web agent-ready controls."
        ),
    ]()
)

comptime _EN_MENU = (
    static_locale_bundle(CAFE_I18N)
    .add["en-US", "menu_title", "Full-Stack Cafe Menu"]()
    .add["en-US", "menu_heading", "Neighborhood Cafe Menu"]()
    .add[
        "en-US",
        "menu_tagline",
        (
            "Freshly brewed single-origin espresso, oat cortados, and seasonal"
            " pours served from 11 disjoint regional memory segments."
        ),
    ]()
    .add["en-US", "menu_badge_cache", "Tier-1 OutputCache"]()
    .add["en-US", "menu_badge_compression", "zstd + gzip"]()
    .add["en-US", "menu_cta_heading", "Ready to order?"]()
    .add[
        "en-US",
        "menu_cta_desc",
        (
            "Customize drinks into your Order Bag or sign in to track live"
            " barista progress on the Pickup Counter."
        ),
    ]()
    .add["en-US", "menu_cta_signin_btn", "Sign In to Checkout"]()
    .add["en-US", "menu_cta_pickup_btn", "Open Pickup Counter"]()
)

comptime _EN_AUTH = (
    static_locale_bundle(CAFE_I18N)
    .add["en-US", "login_title", "Mandrill Cafe · Sign In & Register"]()
    .add["en-US", "login_heading", "Sign In & Account Registration"]()
    .add[
        "en-US",
        "auth_hero_desc",
        (
            "Backed by effect_server_identity (AES-256-CBC Data Protection"
            " keyring, volatile-zeroed SecretBytes, dual Set-Cookie session +"
            " antiforgery tokens, and role-based route protection)."
        ),
    ]()
    .add["en-US", "auth_tabs_aria", "Account Access"]()
    .add["en-US", "auth_tab_register", "Register Customer"]()
    .add["en-US", "auth_active_session_badge", "Active Session"]()
    .add["en-US", "auth_signed_in_as", "Currently signed in as {user}"]()
    .add[
        "en-US",
        "auth_signin_desc",
        (
            "Authenticate via POST {path} to receive both session and"
            " antiforgery Set-Cookie headers."
        ),
    ]()
    .add["en-US", "auth_signin_username_label", "Sign-In Username"]()
    .add["en-US", "auth_signin_password_label", "Sign-In Password"]()
    .add["en-US", "auth_signin_password_placeholder", "Enter password"]()
    .add[
        "en-US",
        "auth_signin_password_toggle_aria",
        "Show sign-in password",
    ]()
    .add["en-US", "auth_fill_demo_btn", "Fill Demo Operator"]()
    .add["en-US", "auth_demo_callout_heading", "Demo Operator Account"]()
    .add["en-US", "auth_demo_callout_prefix", "Seeded at startup with "]()
    .add["en-US", "auth_demo_callout_roles_suffix", " roles: "]()
    .add["en-US", "auth_register_heading", "Register Customer Account"]()
    .add[
        "en-US",
        "auth_register_desc",
        (
            "Create a new customer account via POST {path} with PBKDF2 hashing"
            " and customer pickup access (operator accounts are provisioned"
            " server-side)."
        ),
    ]()
    .add["en-US", "auth_reg_username_label", "New Customer Username"]()
    .add["en-US", "auth_reg_username_placeholder", "e.g. espresso_fan"]()
    .add["en-US", "auth_reg_password_label", "New Customer Password"]()
    .add[
        "en-US",
        "auth_reg_password_placeholder",
        "Choose a strong password",
    ]()
    .add[
        "en-US",
        "auth_reg_password_toggle_aria",
        "Show registration password",
    ]()
    .add["en-US", "auth_reg_submit_btn", "Create Customer Account"]()
)

comptime _EN_PICKUP = (
    static_locale_bundle(CAFE_I18N)
    .add["en-US", "pickup_title", "Pickup Counter"]()
    .add["en-US", "pickup_heading", "Pickup Counter for {user}"]()
    .add["en-US", "pickup_empty", "No pickup orders recorded yet."]()
    .add["en-US", "pickup_stream_title", "Live Pickup Order Stream"]()
    .add["en-US", "pickup_signed_in_badge", "Signed in as {user}"]()
    .add[
        "en-US",
        "pickup_header_desc",
        (
            "Protected by Pyramid IdentitySecurityPolicy + Turso MVCC"
            " mer_tm (BEGIN CONCURRENT) + mer_retry + CSRF verification."
        ),
    ]()
    .add["en-US", "pickup_stream_link", "Streaming Suspense SSR ({path})"]()
    .add[
        "en-US",
        "pickup_form_heading",
        "Order Coffee (CSRF + Linear SqlTransaction)",
    ]()
    .add[
        "en-US",
        "pickup_form_desc",
        (
            "Customize a coffee order for the barista queue (POST"
            " {orders_path}) or record a direct counter pickup (POST"
            " {collect_path})."
        ),
    ]()
    .add["en-US", "pickup_modes_aria", "Order Modes"]()
    .add["en-US", "pickup_tab_order", "Custom Coffee Order"]()
    .add["en-US", "pickup_tab_collect", "Direct Counter Pickup"]()
    .add["en-US", "pickup_field_drink", "Coffee Drink"]()
    .add["en-US", "pickup_field_cup_size", "Cup Size"]()
    .add["en-US", "pickup_field_milk", "Milk Choice"]()
    .add["en-US", "pickup_field_qty", "Order Quantity"]()
    .add["en-US", "pickup_aria_dec_qty", "Decrease order quantity"]()
    .add["en-US", "pickup_aria_inc_qty", "Increase order quantity"]()
    .add[
        "en-US",
        "pickup_placeholder_note",
        "e.g. extra oat foam, light ice",
    ]()
    .add["en-US", "pickup_submit_order_btn", "Place Coffee Order"]()
    .add[
        "en-US",
        "pickup_submit_order_confirm",
        "Submit this coffee order to the barista queue?",
    ]()
    .add["en-US", "pickup_field_counter_drink", "Counter Drink"]()
    .add["en-US", "pickup_field_counter_note", "Counter Pickup Note"]()
    .add[
        "en-US",
        "pickup_placeholder_counter_note",
        "e.g. freshly poured at bar",
    ]()
    .add["en-US", "pickup_submit_collect_btn", "Place & Collect Order"]()
    .add[
        "en-US",
        "pickup_submit_collect_confirm",
        "Record direct bar pickup?",
    ]()
    .add["en-US", "pickup_orders_heading", "Persisted Pickup Orders"]()
    .add["en-US", "pickup_rows_one", "{count} persisted SQL row"]()
    .add["en-US", "pickup_rows_other", "{count} persisted SQL rows"]()
    .add["en-US", "pickup_order_status_label", "Order #{id} status"]()
    .add["en-US", "pickup_mark_collected_btn", "Mark Collected #{id}"]()
    .add["en-US", "pickup_cancel_order_btn", "Cancel Order #{id}"]()
    .add["en-US", "pickup_cancel_order_confirm", "Cancel order #{id}?"]()
    .add["en-US", "pickup_cancel_dialog_aria", "Cancel Coffee Order"]()
    .add["en-US", "pickup_cancel_dialog_title", "Cancel Coffee Order?"]()
    .add[
        "en-US",
        "pickup_cancel_dialog_desc",
        "Cancel this order before the barista starts preparing it?",
    ]()
    .add["en-US", "pickup_keep_order_btn", "Keep Order"]()
    .add["en-US", "pickup_cancel_confirm_btn", "Cancel Order"]()
    .add[
        "en-US",
        "stream_badge",
        "Streaming for {user} · Zero-JS DSD Suspense",
    ]()
    .add[
        "en-US",
        "stream_header_desc",
        (
            "One complete HTML5 tree streamed via"
            " effect_html.asgi.stream_html_suspense with 3 concurrent SQL"
            " fibers projected into standard Declarative Shadow DOM <slot>s."
        ),
    ]()
    .add["en-US", "stream_back_btn", "Back to Pickup Counter"]()
    .add[
        "en-US",
        "stream_skel_orders_heading",
        "Loading active orders...",
    ]()
    .add[
        "en-US",
        "stream_skel_orders_desc",
        "Querying cafe_pickup_orders in Region[SqlSeg].",
    ]()
    .add[
        "en-US",
        "stream_skel_specials_heading",
        "Loading menu specials...",
    ]()
    .add[
        "en-US",
        "stream_skel_specials_desc",
        "Querying cafe_menu_items concurrently.",
    ]()
    .add[
        "en-US",
        "stream_skel_barista_heading",
        "Checking barista queue...",
    ]()
    .add[
        "en-US",
        "stream_skel_barista_desc",
        "Counting open barista drinks with 1500ms deadline.",
    ]()
    .add[
        "en-US",
        "stream_tail_complete",
        "Concurrent DSD Suspense Complete · Zero client streaming JS",
    ]()
    .add["en-US", "stream_orders_heading", "Active Customer Orders"]()
    .add["en-US", "stream_orders_badge", "Boundary 1 · SqlSeg"]()
    .add["en-US", "stream_specials_heading", "Today's Roaster Specials"]()
    .add["en-US", "stream_specials_badge", "Boundary 2 · Concurrent SQL"]()
    .add["en-US", "stream_barista_heading", "Barista Queue Depth"]()
    .add["en-US", "stream_barista_badge", "Boundary 3 · 1500ms Deadline"]()
    .add[
        "en-US",
        "stream_barista_one",
        "{count} open drink in queue · estimated wait {wait_min} min",
    ]()
    .add[
        "en-US",
        "stream_barista_other",
        "{count} open drinks in queue · estimated wait {wait_min} min",
    ]()
    .add["en-US", "stream_fallback_badge", "Fallback"]()
)

comptime _EN_DASHBOARD = (
    static_locale_bundle(CAFE_I18N)
    .add[
        "en-US",
        "dashboard_title",
        "Mandrill Cafe · Operator Telemetry Dashboard",
    ]()
    .add["en-US", "dashboard_operator_badge", "Operator: {user}"]()
    .add[
        "en-US",
        "dashboard_heading",
        "Full-Stack Cafe Operator Dashboard",
    ]()
    .add[
        "en-US",
        "dashboard_desc",
        (
            "Barista order queue, live POSIX getrusage process metrics,"
            " Datastar SSE telemetry, availability probes, and loopback"
            " Prometheus scrape."
        ),
    ]()
    .add["en-US", "dashboard_prometheus_btn", "Open Prometheus /metrics"]()
    .add[
        "en-US",
        "dashboard_sign_out_confirm",
        "Sign out of the operator dashboard?",
    ]()
    .add["en-US", "dashboard_tabs_aria", "Operator Dashboard Sections"]()
    .add["en-US", "dashboard_tab_barista", "Barista Queue"]()
    .add["en-US", "dashboard_tab_runtime", "Runtime & Probes"]()
    .add["en-US", "dashboard_tab_consoles", "Live SSE & WebSocket"]()
    .add["en-US", "barista_queue_title_prefix", "Barista Order Queue"]()
    .add["en-US", "barista_queue_active_suffix", " active"]()
    .add[
        "en-US",
        "barista_queue_desc",
        (
            "Advance customer coffee orders from placed -> preparing -> ready"
            " inside linear SqlTransaction."
        ),
    ]()
    .add["en-US", "barista_refresh_btn", "Refresh Barista Queue"]()
    .add[
        "en-US",
        "barista_queue_empty",
        "All customer orders are caught up.",
    ]()
    .add["en-US", "barista_order_progress", "Order #{id} progress"]()
    .add["en-US", "barista_start_preparing", "Start Preparing #{id}"]()
    .add["en-US", "barista_mark_ready", "Mark Ready #{id}"]()
    .add[
        "en-US",
        "barista_start_preparing_confirm",
        "Start Preparing for order #{id}?",
    ]()
    .add[
        "en-US",
        "barista_mark_ready_confirm",
        "Mark Ready for order #{id}?",
    ]()
    .add[
        "en-US",
        "snapshot_heading",
        "Runtime Telemetry Snapshot ({service})",
    ]()
    .add[
        "en-US",
        "snapshot_meta",
        "Probe Role: {role} · Live SSE Endpoint: {endpoint}",
    ]()
    .add["en-US", "snapshot_meter_rss", "Peak RSS vs Root Budget (MiB)"]()
    .add["en-US", "snapshot_meter_ops", "Active In-Flight Operations"]()
    .add["en-US", "snapshot_stat_pid", "Process PID"]()
    .add["en-US", "snapshot_stat_rss", "Peak RSS (bytes)"]()
    .add["en-US", "snapshot_stat_cpu", "CPU Time (us)"]()
    .add["en-US", "snapshot_stat_ops", "Active / Completed Ops"]()
    .add["en-US", "snapshot_stat_cache_hits", "Menu Cache Hits"]()
    .add["en-US", "snapshot_stat_collected", "Orders Collected"]()
    .add["en-US", "snapshot_stat_ws", "WS Messages"]()
    .add["en-US", "probes_heading", "Availability Probe Signals"]()
    .add["en-US", "probes_json_link", "JSON {path}"]()
    .add["en-US", "console_sse_heading", "Datastar SSE Telemetry Stream"]()
    .add[
        "en-US",
        "console_sse_refresh_btn",
        "Refresh Live Telemetry SSE ({path})",
    ]()
    .add["en-US", "console_sse_connecting", "Connecting to {path}..."]()
    .add["en-US", "console_ws_heading", "WebSocket Order Ping ({path})"]()
    .add[
        "en-US",
        "console_ws_desc",
        "Send an operator WebSocket probe over RFC 6455.",
    ]()
    .add["en-US", "console_ws_send_btn", "Send Operator WS Ping"]()
    .add[
        "en-US",
        "console_ws_click_prompt",
        "Click above to test {path}...",
    ]()
)

comptime _EN_ADMIN = (
    static_locale_bundle(CAFE_I18N)
    .add["en-US", "admin_roles_title", "RBAC Role Management"]()
    .add["en-US", "admin_roles_heading", "Runtime RBAC Roles & Claims"]()
    .add[
        "en-US",
        "admin_roles_desc",
        (
            "Manage roles and role permission claims live through"
            " identity_rs RecentSelfGrant step-up verification,"
            " ConcurrencyStamp optimistic locking, and RoleGrant authority."
        ),
    ]()
    .add["en-US", "admin_badge", "RBAC Admin · {user}"]()
    .add["en-US", "admin_nav_accounts_btn", "Manage Accounts"]()
    .add["en-US", "admin_nav_roles_btn", "Manage Roles"]()
    .add["en-US", "admin_roles_list_heading", "Authorized Roles"]()
    .add["en-US", "admin_roles_empty", "No authorized roles visible."]()
    .add["en-US", "admin_role_id_label", "Role ID"]()
    .add["en-US", "admin_role_stamp_label", "Concurrency Stamp"]()
    .add["en-US", "admin_create_role_heading", "Create Role (Step-Up Auth)"]()
    .add[
        "en-US",
        "admin_create_role_desc",
        "POST {path} requires password step-up to mint a RecentSelfGrant.",
    ]()
    .add["en-US", "admin_field_role_name", "Role Name"]()
    .add["en-US", "admin_placeholder_role_name", "e.g. shift_lead"]()
    .add["en-US", "admin_field_stepup_password", "Admin Password (Step-Up)"]()
    .add[
        "en-US",
        "admin_placeholder_stepup_password",
        "Re-enter your password",
    ]()
    .add["en-US", "admin_create_role_btn", "Create Role"]()
    .add["en-US", "admin_rename_role_heading", "Rename Role (Step-Up + Stamp)"]()
    .add[
        "en-US",
        "admin_rename_role_desc",
        "POST {path} checks ConcurrencyStamp and RecentSelfGrant before rename.",
    ]()
    .add["en-US", "admin_field_role_id", "Role UUID"]()
    .add["en-US", "admin_field_new_role_name", "New Role Name"]()
    .add["en-US", "admin_field_concurrency_stamp", "Concurrency Stamp"]()
    .add["en-US", "admin_rename_role_btn", "Rename Role"]()
    .add["en-US", "admin_delete_role_heading", "Delete Role (Step-Up + Stamp)"]()
    .add[
        "en-US",
        "admin_delete_role_desc",
        "POST {path} verifies RecentSelfGrant and ConcurrencyStamp before deletion.",
    ]()
    .add["en-US", "admin_delete_role_btn", "Delete Role"]()
    .add["en-US", "admin_role_claims_heading", "Role Permission Claims"]()
    .add[
        "en-US",
        "admin_role_claims_desc",
        "Grant or revoke role claims via POST {add_path} or POST {remove_path}.",
    ]()
    .add["en-US", "admin_field_claim_type", "Claim Type"]()
    .add["en-US", "admin_field_claim_value", "Claim Value"]()
    .add["en-US", "admin_add_claim_btn", "Add Claim"]()
    .add["en-US", "admin_remove_claim_btn", "Remove Claim"]()
    .add["en-US", "admin_accounts_title", "RBAC Account Management"]()
    .add["en-US", "admin_accounts_heading", "Runtime RBAC Accounts & Grants"]()
    .add[
        "en-US",
        "admin_accounts_desc",
        (
            "Inspect authorized accounts and manage role assignments and user"
            " permission claims via PermissionGrant authority."
        ),
    ]()
    .add["en-US", "admin_accounts_list_heading", "Authorized Accounts"]()
    .add["en-US", "admin_accounts_empty", "No authorized accounts visible."]()
    .add["en-US", "admin_account_locked_badge", "Locked Out"]()
    .add["en-US", "admin_account_active_badge", "Active"]()
    .add["en-US", "admin_account_roles_heading", "Assign or Revoke User Role"]()
    .add[
        "en-US",
        "admin_account_roles_desc",
        "Update role memberships via POST {assign_path} or POST {revoke_path}.",
    ]()
    .add["en-US", "admin_field_user_id", "Account UUID"]()
    .add["en-US", "admin_assign_role_btn", "Assign Role"]()
    .add["en-US", "admin_revoke_role_btn", "Revoke Role"]()
    .add["en-US", "admin_account_claims_heading", "User Direct Claims"]()
    .add[
        "en-US",
        "admin_account_claims_desc",
        "Grant or revoke direct account claims via POST {add_path} or POST {remove_path}.",
    ]()
)

comptime EN_US_BUNDLE = (
    static_locale_bundle(CAFE_I18N)
    .include(_EN_THEME)
    .include(_EN_HOME)
    .include(_EN_MENU)
    .include(_EN_AUTH)
    .include(_EN_PICKUP)
    .include(_EN_DASHBOARD)
    .include(_EN_ADMIN)
)
