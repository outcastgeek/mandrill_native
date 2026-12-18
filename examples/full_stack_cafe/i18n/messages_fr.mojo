"""Pure-Mojo `.rodata` French translations (`fr`, parent=`en-US`) for `CAFE_I18N`.

Locale-invariant technical badges (`EN`, `FR`, `FR-CA`, `zstd + gzip`, `Prometheus /metrics`,
`HTTP/1.1 + HTTP/2 h2c`, `JSON {path}`) intentionally inherit from `en-US` via the BCP-47 DAG.
"""

from mer import static_locale_bundle
from .catalog import CAFE_I18N

comptime _FR_THEME = (
    static_locale_bundle(CAFE_I18N)
    .add["fr", "brand_name", "Café Mandrill"]()
    .add["fr", "nav_primary_aria", "Navigation principale"]()
    .add["fr", "nav_home", "Accueil"]()
    .add["fr", "nav_menu", "Menu"]()
    .add["fr", "nav_login", "Connexion"]()
    .add["fr", "nav_pickup", "Comptoir de retrait"]()
    .add["fr", "nav_stream", "SSR en continu"]()
    .add["fr", "nav_dashboard", "Tableau de bord"]()
    .add["fr", "nav_admin_roles", "Rôles RBAC"]()
    .add["fr", "nav_admin_accounts", "Comptes RBAC"]()
    .add["fr", "nav_health", "Santé"]()
    .add[
        "fr",
        "footer_meta",
        (
            "Café Mandrill · 8 paquets Mojo Effect · 11 segments disjoints"
            " (MemoryPlan racine {mb} Mio · métriques :{port})"
        ),
    ]()
    .add["fr", "confirm_action_title", "Confirmer l'action"]()
    .add[
        "fr",
        "confirm_action_desc",
        "Confirmez l'action demandée avant de continuer.",
    ]()
    .add["fr", "btn_cancel", "Annuler"]()
    .add["fr", "btn_confirm", "Confirmer"]()
    .add["fr", "btn_close", "Fermer"]()
    .add["fr", "btn_sign_out", "Déconnexion"]()
    .add[
        "fr",
        "confirm_sign_out",
        "Se déconnecter de votre session Café Mandrill ?",
    ]()
    .add["fr", "bag_title", "Panier de commande"]()
    .add[
        "fr",
        "bag_desc",
        (
            "Vérifiez vos boissons personnalisées avant de les envoyer au"
            " comptoir barista."
        ),
    ]()
    .add[
        "fr",
        "bag_empty",
        (
            "Votre panier est vide. Choisissez une boisson à personnaliser"
            " pour l'ajouter ici."
        ),
    ]()
    .add["fr", "bag_estimated_total", "Total estimé"]()
    .add["fr", "bag_clear_btn", "Vider le panier"]()
    .add["fr", "bag_checkout_btn", "Commander le panier"]()
    .add[
        "fr",
        "bag_checkout_confirm",
        "Envoyer toutes les boissons du panier au bar barista ?",
    ]()
    .add["fr", "customizer_aria", "Personnalisation de boisson"]()
    .add["fr", "customizer_title", "Personnaliser la boisson"]()
    .add[
        "fr",
        "customizer_desc",
        "Choisissez la taille, la température, le lait et vos notes barista.",
    ]()
    .add["fr", "field_size", "Taille"]()
    .add["fr", "field_temperature", "Température"]()
    .add["fr", "field_milk", "Lait"]()
    .add["fr", "field_extra_shot", "Dose d'expresso supplémentaire (+1,25 $)"]()
    .add["fr", "field_quantity", "Quantité"]()
    .add["fr", "aria_dec_qty", "Diminuer la quantité"]()
    .add["fr", "aria_inc_qty", "Augmenter la quantité"]()
    .add["fr", "field_barista_note", "Note barista"]()
    .add[
        "fr",
        "placeholder_barista_note",
        "ex. peu de glaçons, mousse supplémentaire",
    ]()
    .add["fr", "price_preview_default", "4,25 $ l'unité · Total 4,25 $"]()
    .add["fr", "customizer_add_btn", "Ajouter au panier"]()
    .add["fr", "customizer_order_now_btn", "Commander maintenant"]()
    .add[
        "fr",
        "customizer_order_now_confirm",
        "Passer cette commande de café maintenant ?",
    ]()
    .add["fr", "size_small", "Petit"]()
    .add["fr", "size_medium", "Moyen +0,75 $"]()
    .add["fr", "size_large", "Grand +1,50 $"]()
    .add["fr", "temp_hot", "Chaud"]()
    .add["fr", "temp_iced", "Glacé"]()
    .add["fr", "milk_whole", "Lait entier"]()
    .add["fr", "milk_oat", "Lait d'avoine (+0,75 $)"]()
    .add["fr", "milk_almond", "Lait d'amande (+0,75 $)"]()
    .add["fr", "milk_none", "Sans lait"]()
    .add["fr", "status_idle", "Inactif"]()
    .add["fr", "btn_order_drink", "Commander {drink}"]()
)

comptime _FR_HOME = (
    static_locale_bundle(CAFE_I18N)
    .add["fr", "home_title", "Café Mandrill · Application Mojo pleine pile"]()
    .add["fr", "home_hero_heading", "Café Mandrill Pleine Pile"]()
    .add[
        "fr",
        "home_hero_desc",
        (
            "Une véritable application web de café native écrite en Mojo 1.3 +"
            " Rust ASGI, composant les 8 paquets Mojo Effect dans 11 segments"
            " mémoire disjoints avec commande en direct, SQL transactionnel,"
            " identité sécurisée, Suspense DSD sans JS, SSE Datastar et"
            " WebSockets."
        ),
    ]()
    .add["fr", "home_cta_menu", "Parcourir le menu"]()
    .add["fr", "home_cta_login", "Connexion / Inscription"]()
    .add["fr", "home_cta_pickup", "Comptoir de retrait client"]()
    .add["fr", "home_cta_dashboard", "Tableau de bord opérateur"]()
    .add["fr", "stat_memory_label", "MemoryPlan racine"]()
    .add["fr", "stat_memory_sub", "11 segments disjoints"]()
    .add["fr", "stat_requests_label", "Requêtes HTTP"]()
    .add["fr", "stat_pickup_label", "Commandes retirées"]()
    .add["fr", "stat_pickup_sub", "SqlTransaction linéaire"]()
    .add["fr", "stat_cache_ws_label", "Cache / WebSockets"]()
    .add["fr", "stat_cache_ws_sub", "SeqLock niveau 1 + RFC 6455"]()
    .add["fr", "home_drinks_heading", "Boissons en vedette (SQL en direct)"]()
    .add[
        "fr",
        "home_drinks_desc",
        (
            "Interrogées depuis cafe_menu_items dans Region[SqlSeg]."
            " Personnalisez n'importe quelle boisson pour commander."
        ),
    ]()
    .add["fr", "home_drinks_full_menu_btn", "Menu complet localisé"]()
    .add[
        "fr",
        "home_ws_heading",
        "Console WebSocket de commandes en direct ({path})",
    ]()
    .add[
        "fr",
        "home_ws_desc",
        (
            "Envoyez une véritable trame WebSocket RFC 6455 via AsgiServer et"
            " inspectez la réponse JSON en direct."
        ),
    ]()
    .add["fr", "home_ws_input_label", "Ping WebSocket de commande"]()
    .add["fr", "home_ws_send_btn", "Envoyer un ping en direct"]()
    .add["fr", "home_ws_reconnect_btn", "Reconnecter WebSocket"]()
    .add["fr", "home_ws_waiting", "En attente de la connexion WebSocket..."]()
    .add[
        "fr",
        "home_tour_heading",
        "Explorer la pile complète (8 paquets Mojo Effect)",
    ]()
    .add[
        "fr",
        "home_tour_desc",
        (
            "Chaque route exploite de vraies capacités natives appuyées sur un"
            " seul MemoryPlan racine scellé découpé en 11 segments disjoints."
        ),
    ]()
    .add["fr", "home_tour_aria", "Visite de l'architecture pleine pile"]()
    .add[
        "fr",
        "home_tour_effect_asgi_body",
        (
            "11 segments Region disjoints, fibres MAXCPUProvider, JSON"
            " effect.schema, HTTP/1.1 + HTTP/2 h2c, Lifespan et WebSockets"
            " RFC 6455."
        ),
    ]()
    .add[
        "fr",
        "home_tour_effect_sql_body",
        (
            "Migrations _sqlx_migrations unifiées, requêtes de menu,"
            " tarification serveur autoritaire et validations/annulations"
            " SqlTransaction linéaires."
        ),
    ]()
    .add[
        "fr",
        "home_tour_effect_identity_body",
        (
            "SecretBytes effacés en mémoire volatile, trousseau Data"
            " Protection AES-256-CBC, double authentification Set-Cookie +"
            " vérification CSRF et gardes de routes par rôle."
        ),
    ]()
    .add[
        "fr",
        "home_tour_effect_html_web_body",
        (
            "HTML5 avec nonce CSP, Suspense SSR Declarative Shadow DOM à arbre"
            " unique, OutputCache niveau 1, actifs Vite .rodata, i18n 100 %"
            " Mojo, zstd, SSE Datastar et contrôles @ui-sdk/web prêts pour"
            " agents."
        ),
    ]()
)

comptime _FR_MENU = (
    static_locale_bundle(CAFE_I18N)
    .add["fr", "menu_title", "Menu du Café Pleine Pile"]()
    .add["fr", "menu_heading", "Menu du Café du Quartier"]()
    .add[
        "fr",
        "menu_tagline",
        (
            "Expresso fraîchement moulu d'origine unique, cortados à l'avoine"
            " et infusions de saison servis depuis 11 segments mémoire"
            " disjoints."
        ),
    ]()
    .add["fr", "menu_badge_cache", "OutputCache niveau 1"]()
    .add["fr", "menu_cta_heading", "Prêt à commander ?"]()
    .add[
        "fr",
        "menu_cta_desc",
        (
            "Personnalisez vos boissons dans votre panier ou connectez-vous"
            " pour suivre la préparation en direct au comptoir de retrait."
        ),
    ]()
    .add["fr", "menu_cta_signin_btn", "Se connecter pour commander"]()
    .add["fr", "menu_cta_pickup_btn", "Ouvrir le comptoir de retrait"]()
)

comptime _FR_AUTH = (
    static_locale_bundle(CAFE_I18N)
    .add["fr", "login_title", "Café Mandrill · Connexion et inscription"]()
    .add["fr", "login_heading", "Connexion et inscription"]()
    .add[
        "fr",
        "auth_hero_desc",
        (
            "Appuyé sur effect_server_identity (trousseau Data Protection"
            " AES-256-CBC, SecretBytes effacés en mémoire volatile, double"
            " session Set-Cookie + jetons anti-falsification et protection de"
            " routes par rôle)."
        ),
    ]()
    .add["fr", "auth_tabs_aria", "Accès au compte"]()
    .add["fr", "auth_tab_register", "Inscrire un client"]()
    .add["fr", "auth_active_session_badge", "Session active"]()
    .add[
        "fr", "auth_signed_in_as", "Actuellement connecté en tant que {user}"
    ]()
    .add[
        "fr",
        "auth_signin_desc",
        (
            "Authentifiez-vous via POST {path} pour recevoir les en-têtes"
            " Set-Cookie de session et anti-falsification."
        ),
    ]()
    .add["fr", "auth_signin_username_label", "Nom d'utilisateur"]()
    .add["fr", "auth_signin_password_label", "Mot de passe"]()
    .add[
        "fr",
        "auth_signin_password_placeholder",
        "Saisissez votre mot de passe",
    ]()
    .add[
        "fr",
        "auth_signin_password_toggle_aria",
        "Afficher le mot de passe de connexion",
    ]()
    .add["fr", "auth_fill_demo_btn", "Remplir l'opérateur démo"]()
    .add[
        "fr", "auth_demo_callout_heading", "Compte opérateur de démonstration"
    ]()
    .add[
        "fr",
        "auth_demo_callout_prefix",
        "Prérempli au démarrage avec les rôles ",
    ]()
    .add["fr", "auth_demo_callout_roles_suffix", " : "]()
    .add["fr", "auth_register_heading", "Créer un compte client"]()
    .add[
        "fr",
        "auth_register_desc",
        (
            "Créez un nouveau compte client via POST {path} avec hachage"
            " PBKDF2 et accès au comptoir client (les comptes opérateur sont"
            " approvisionnés côté serveur)."
        ),
    ]()
    .add["fr", "auth_reg_username_label", "Nouveau nom d'utilisateur client"]()
    .add["fr", "auth_reg_username_placeholder", "ex. amateur_expresso"]()
    .add["fr", "auth_reg_password_label", "Nouveau mot de passe client"]()
    .add[
        "fr",
        "auth_reg_password_placeholder",
        "Choisissez un mot de passe robuste",
    ]()
    .add[
        "fr",
        "auth_reg_password_toggle_aria",
        "Afficher le mot de passe d'inscription",
    ]()
    .add["fr", "auth_reg_submit_btn", "Créer un compte client"]()
)

comptime _FR_PICKUP = (
    static_locale_bundle(CAFE_I18N)
    .add["fr", "pickup_title", "Comptoir de retrait"]()
    .add["fr", "pickup_heading", "Comptoir de retrait pour {user}"]()
    .add["fr", "pickup_empty", "Aucune commande enregistrée pour le moment."]()
    .add["fr", "pickup_stream_title", "Flux en direct des commandes"]()
    .add["fr", "pickup_signed_in_badge", "Connecté en tant que {user}"]()
    .add[
        "fr",
        "pickup_header_desc",
        (
            "Protégé par Pyramid IdentitySecurityPolicy + Turso MVCC"
            " mer_tm (BEGIN CONCURRENT) + mer_retry + vérification CSRF."
        ),
    ]()
    .add["fr", "pickup_stream_link", "SSR Suspense en continu ({path})"]()
    .add[
        "fr",
        "pickup_form_heading",
        "Commander un café (CSRF + SqlTransaction linéaire)",
    ]()
    .add[
        "fr",
        "pickup_form_desc",
        (
            "Personnalisez une commande de café pour la file barista (POST"
            " {orders_path}) ou enregistrez un retrait direct au comptoir"
            " (POST {collect_path})."
        ),
    ]()
    .add["fr", "pickup_modes_aria", "Modes de commande"]()
    .add["fr", "pickup_tab_order", "Commande de café personnalisée"]()
    .add["fr", "pickup_tab_collect", "Retrait direct au comptoir"]()
    .add["fr", "pickup_field_drink", "Boisson caféinée"]()
    .add["fr", "pickup_field_cup_size", "Taille du gobelet"]()
    .add["fr", "pickup_field_milk", "Choix du lait"]()
    .add["fr", "pickup_field_qty", "Quantité commandée"]()
    .add["fr", "pickup_aria_dec_qty", "Diminuer la quantité de commande"]()
    .add["fr", "pickup_aria_inc_qty", "Augmenter la quantité de commande"]()
    .add[
        "fr",
        "pickup_placeholder_note",
        "ex. mousse d'avoine supplémentaire, peu de glaçons",
    ]()
    .add["fr", "pickup_submit_order_btn", "Passer la commande de café"]()
    .add[
        "fr",
        "pickup_submit_order_confirm",
        "Envoyer cette commande de café à la file barista ?",
    ]()
    .add["fr", "pickup_field_counter_drink", "Boisson au comptoir"]()
    .add["fr", "pickup_field_counter_note", "Note de retrait au comptoir"]()
    .add[
        "fr",
        "pickup_placeholder_counter_note",
        "ex. fraîchement servi au comptoir",
    ]()
    .add["fr", "pickup_submit_collect_btn", "Commander et retirer"]()
    .add[
        "fr",
        "pickup_submit_collect_confirm",
        "Enregistrer un retrait direct au bar ?",
    ]()
    .add["fr", "pickup_orders_heading", "Commandes enregistrées"]()
    .add["fr", "pickup_rows_one", "{count} ligne SQL enregistrée"]()
    .add["fr", "pickup_rows_other", "{count} lignes SQL enregistrées"]()
    .add["fr", "pickup_order_status_label", "Statut de la commande #{id}"]()
    .add["fr", "pickup_mark_collected_btn", "Marquer retirée #{id}"]()
    .add["fr", "pickup_cancel_order_btn", "Annuler la commande #{id}"]()
    .add["fr", "pickup_cancel_order_confirm", "Annuler la commande #{id} ?"]()
    .add["fr", "pickup_cancel_dialog_aria", "Annuler la commande de café"]()
    .add["fr", "pickup_cancel_dialog_title", "Annuler la commande de café ?"]()
    .add[
        "fr",
        "pickup_cancel_dialog_desc",
        (
            "Annuler cette commande avant que le barista ne commence sa"
            " préparation ?"
        ),
    ]()
    .add["fr", "pickup_keep_order_btn", "Conserver la commande"]()
    .add["fr", "pickup_cancel_confirm_btn", "Annuler la commande"]()
    .add[
        "fr",
        "stream_badge",
        "Flux en direct pour {user} · Suspense DSD sans JS",
    ]()
    .add[
        "fr",
        "stream_header_desc",
        (
            "Un arbre HTML5 complet diffusé via"
            " effect_html.asgi.stream_html_suspense avec 3 fibres SQL"
            " concurrentes projetées dans des <slot> Declarative Shadow DOM"
            " standard."
        ),
    ]()
    .add["fr", "stream_back_btn", "Retour au comptoir de retrait"]()
    .add[
        "fr",
        "stream_skel_orders_heading",
        "Chargement des commandes actives...",
    ]()
    .add[
        "fr",
        "stream_skel_orders_desc",
        "Interrogation de cafe_pickup_orders dans Region[SqlSeg].",
    ]()
    .add[
        "fr",
        "stream_skel_specials_heading",
        "Chargement des spécialités du menu...",
    ]()
    .add[
        "fr",
        "stream_skel_specials_desc",
        "Interrogation concurrente de cafe_menu_items.",
    ]()
    .add[
        "fr",
        "stream_skel_barista_heading",
        "Vérification de la file barista...",
    ]()
    .add[
        "fr",
        "stream_skel_barista_desc",
        "Comptage des boissons en cours avec échéance de 1500 ms.",
    ]()
    .add[
        "fr",
        "stream_tail_complete",
        "Suspense DSD concurrent terminé · Zéro JS client",
    ]()
    .add["fr", "stream_orders_heading", "Vos commandes en direct"]()
    .add["fr", "stream_orders_badge", "Frontière 1 · SqlSeg"]()
    .add["fr", "stream_specials_heading", "Spécialités du jour"]()
    .add["fr", "stream_specials_badge", "Frontière 2 · SQL concurrent"]()
    .add["fr", "stream_barista_heading", "File du barista"]()
    .add["fr", "stream_barista_badge", "Frontière 3 · Échéance 1500 ms"]()
    .add[
        "fr",
        "stream_barista_one",
        "{count} commande ouverte en cuisine · attente estimée {wait_min} min",
    ]()
    .add[
        "fr",
        "stream_barista_other",
        (
            "{count} commandes ouvertes en cuisine · attente estimée"
            " {wait_min} min"
        ),
    ]()
    .add["fr", "stream_fallback_badge", "Repli"]()
)

comptime _FR_DASHBOARD = (
    static_locale_bundle(CAFE_I18N)
    .add[
        "fr",
        "dashboard_title",
        "Café Mandrill · Tableau de bord opérateur",
    ]()
    .add["fr", "dashboard_operator_badge", "Opérateur : {user}"]()
    .add["fr", "dashboard_heading", "Tableau de bord opérateur du café"]()
    .add[
        "fr",
        "dashboard_desc",
        (
            "File de commandes barista, métriques système POSIX getrusage en"
            " direct, télémétrie SSE Datastar, sondes de disponibilité et"
            " Prometheus local."
        ),
    ]()
    .add["fr", "dashboard_prometheus_btn", "Ouvrir Prometheus /metrics"]()
    .add[
        "fr",
        "dashboard_sign_out_confirm",
        "Se déconnecter du tableau de bord opérateur ?",
    ]()
    .add[
        "fr",
        "dashboard_tabs_aria",
        "Sections du tableau de bord opérateur",
    ]()
    .add["fr", "dashboard_tab_barista", "File barista"]()
    .add["fr", "dashboard_tab_runtime", "Exécution et sondes"]()
    .add["fr", "dashboard_tab_consoles", "SSE et WebSocket en direct"]()
    .add["fr", "barista_queue_title_prefix", "File de commandes barista"]()
    .add["fr", "barista_queue_active_suffix", " actives"]()
    .add[
        "fr",
        "barista_queue_desc",
        (
            "Faites avancer les commandes client de placée -> en préparation"
            " -> prête dans une SqlTransaction linéaire."
        ),
    ]()
    .add["fr", "barista_refresh_btn", "Actualiser la file barista"]()
    .add[
        "fr",
        "barista_queue_empty",
        "Toutes les commandes clients sont à jour.",
    ]()
    .add["fr", "barista_order_progress", "Progression de la commande #{id}"]()
    .add["fr", "barista_start_preparing", "Commencer la préparation #{id}"]()
    .add["fr", "barista_mark_ready", "Marquer prête #{id}"]()
    .add[
        "fr",
        "barista_start_preparing_confirm",
        "Commencer la préparation de la commande #{id} ?",
    ]()
    .add[
        "fr",
        "barista_mark_ready_confirm",
        "Marquer la commande #{id} comme prête ?",
    ]()
    .add[
        "fr",
        "snapshot_heading",
        "Instantané de télémétrie d'exécution ({service})",
    ]()
    .add[
        "fr",
        "snapshot_meta",
        "Rôle de sonde : {role} · Point de terminaison SSE : {endpoint}",
    ]()
    .add["fr", "snapshot_meter_rss", "Pic RSS vs budget racine (Mio)"]()
    .add["fr", "snapshot_meter_ops", "Opérations actives en cours"]()
    .add["fr", "snapshot_stat_pid", "PID du processus"]()
    .add["fr", "snapshot_stat_rss", "Pic RSS (octets)"]()
    .add["fr", "snapshot_stat_cpu", "Temps CPU (us)"]()
    .add["fr", "snapshot_stat_ops", "Opérations actives / terminées"]()
    .add["fr", "snapshot_stat_cache_hits", "Succès cache menu"]()
    .add["fr", "snapshot_stat_collected", "Commandes retirées"]()
    .add["fr", "snapshot_stat_ws", "Messages WS"]()
    .add["fr", "probes_heading", "Signaux des sondes de disponibilité"]()
    .add["fr", "console_sse_heading", "Flux de télémétrie SSE Datastar"]()
    .add[
        "fr",
        "console_sse_refresh_btn",
        "Actualiser le SSE de télémétrie ({path})",
    ]()
    .add["fr", "console_sse_connecting", "Connexion à {path}..."]()
    .add["fr", "console_ws_heading", "Ping WebSocket de commande ({path})"]()
    .add[
        "fr",
        "console_ws_desc",
        "Envoyez une sonde WebSocket opérateur via RFC 6455.",
    ]()
    .add["fr", "console_ws_send_btn", "Envoyer un ping WS opérateur"]()
    .add[
        "fr",
        "console_ws_click_prompt",
        "Cliquez ci-dessus pour tester {path}...",
    ]()
)

comptime _FR_ADMIN = (
    static_locale_bundle(CAFE_I18N)
    .add["fr", "admin_roles_title", "Gestion des rôles RBAC"]()
    .add["fr", "admin_roles_heading", "Rôles et revendications RBAC"]()
    .add[
        "fr",
        "admin_roles_desc",
        (
            "Gérez les rôles et revendications en direct via la vérification"
            " renforcée RecentSelfGrant, le verrouillage optimiste"
            " ConcurrencyStamp et RoleGrant."
        ),
    ]()
    .add["fr", "admin_badge", "Admin RBAC · {user}"]()
    .add["fr", "admin_nav_accounts_btn", "Gérer les comptes"]()
    .add["fr", "admin_nav_roles_btn", "Gérer les rôles"]()
    .add["fr", "admin_roles_list_heading", "Rôles autorisés"]()
    .add["fr", "admin_roles_empty", "Aucun rôle autorisé visible."]()
    .add["fr", "admin_role_id_label", "ID du rôle"]()
    .add["fr", "admin_role_stamp_label", "Jeton de concurrence"]()
    .add[
        "fr",
        "admin_create_role_heading",
        "Créer un rôle (Auth renforcée)",
    ]()
    .add[
        "fr",
        "admin_create_role_desc",
        "POST {path} exige votre mot de passe pour émettre un RecentSelfGrant.",
    ]()
    .add["fr", "admin_field_role_name", "Nom du rôle"]()
    .add["fr", "admin_placeholder_role_name", "ex. chef_equipe"]()
    .add[
        "fr",
        "admin_field_stepup_password",
        "Mot de passe administrateur (Vérification)",
    ]()
    .add[
        "fr",
        "admin_placeholder_stepup_password",
        "Saisissez à nouveau votre mot de passe",
    ]()
    .add["fr", "admin_create_role_btn", "Créer le rôle"]()
    .add[
        "fr",
        "admin_rename_role_heading",
        "Renommer un rôle (Vérification + Jeton)",
    ]()
    .add[
        "fr",
        "admin_rename_role_desc",
        "POST {path} vérifie ConcurrencyStamp et RecentSelfGrant avant renommage.",
    ]()
    .add["fr", "admin_field_role_id", "UUID du rôle"]()
    .add["fr", "admin_field_new_role_name", "Nouveau nom du rôle"]()
    .add["fr", "admin_field_concurrency_stamp", "Jeton de concurrence"]()
    .add["fr", "admin_rename_role_btn", "Renommer le rôle"]()
    .add[
        "fr",
        "admin_delete_role_heading",
        "Supprimer un rôle (Vérification + Jeton)",
    ]()
    .add[
        "fr",
        "admin_delete_role_desc",
        "POST {path} vérifie RecentSelfGrant et ConcurrencyStamp avant suppression.",
    ]()
    .add["fr", "admin_delete_role_btn", "Supprimer le rôle"]()
    .add[
        "fr",
        "admin_role_claims_heading",
        "Revendications de permission du rôle",
    ]()
    .add[
        "fr",
        "admin_role_claims_desc",
        "Ajoutez ou retirez des revendications via POST {add_path} ou POST {remove_path}.",
    ]()
    .add["fr", "admin_field_claim_type", "Type de revendication"]()
    .add["fr", "admin_field_claim_value", "Valeur de revendication"]()
    .add["fr", "admin_add_claim_btn", "Ajouter la revendication"]()
    .add["fr", "admin_remove_claim_btn", "Retirer la revendication"]()
    .add["fr", "admin_accounts_title", "Gestion des comptes RBAC"]()
    .add["fr", "admin_accounts_heading", "Comptes et droits RBAC"]()
    .add[
        "fr",
        "admin_accounts_desc",
        (
            "Inspectez les comptes autorisés et gérez les attributions de"
            " rôles et revendications utilisateur via PermissionGrant."
        ),
    ]()
    .add["fr", "admin_accounts_list_heading", "Comptes autorisés"]()
    .add["fr", "admin_accounts_empty", "Aucun compte autorisé visible."]()
    .add["fr", "admin_account_locked_badge", "Verrouillé"]()
    .add["fr", "admin_account_active_badge", "Actif"]()
    .add[
        "fr",
        "admin_account_roles_heading",
        "Attribuer ou révoquer un rôle utilisateur",
    ]()
    .add[
        "fr",
        "admin_account_roles_desc",
        "Mettez à jour les rôles via POST {assign_path} ou POST {revoke_path}.",
    ]()
    .add["fr", "admin_field_user_id", "UUID du compte"]()
    .add["fr", "admin_assign_role_btn", "Attribuer le rôle"]()
    .add["fr", "admin_revoke_role_btn", "Révoquer le rôle"]()
    .add["fr", "admin_account_claims_heading", "Revendications directes du compte"]()
    .add[
        "fr",
        "admin_account_claims_desc",
        "Ajoutez ou retirez des revendications de compte via POST {add_path} ou POST {remove_path}.",
    ]()
)

comptime FR_BUNDLE = (
    static_locale_bundle(CAFE_I18N)
    .include(_FR_THEME)
    .include(_FR_HOME)
    .include(_FR_MENU)
    .include(_FR_AUTH)
    .include(_FR_PICKUP)
    .include(_FR_DASHBOARD)
    .include(_FR_ADMIN)
)
