"""Pure-Mojo `.rodata` Quebec French regional overrides (`fr-CA`, parent=`fr`) for `CAFE_I18N`.

Demonstrates authentic 3-level BCP-47 fallback (`fr-CA -> fr -> en-US`): Quebec French
regional vocabulary (`cueillette`, `sac`, `format`, `lait homogénéisé`, `Montréal`, `Québec`)
overrides `fr`, while all other French copy inherits from `fr` and locale-invariant badges
inherit from `en-US`.
"""

from mer import static_locale_bundle
from .catalog import CAFE_I18N

comptime FR_CA_BUNDLE = (
    static_locale_bundle(CAFE_I18N)
    .add["fr-CA", "nav_pickup", "Comptoir de cueillette"]()
    .add[
        "fr-CA",
        "footer_meta",
        (
            "Café Mandrill Montréal · 8 paquets Mojo Effect · 11 segments"
            " mémoire disjoints (MemoryPlan {mb} Mio · métriques :{port})"
        ),
    ]()
    .add["fr-CA", "bag_title", "Sac de commande"]()
    .add[
        "fr-CA",
        "bag_empty",
        (
            "Votre sac de commande est vide. Choisissez une boisson à"
            " personnaliser pour l'ajouter ici."
        ),
    ]()
    .add["fr-CA", "bag_clear_btn", "Vider le sac"]()
    .add["fr-CA", "bag_checkout_btn", "Passer la commande"]()
    .add[
        "fr-CA",
        "bag_checkout_confirm",
        "Envoyer toutes les boissons de votre sac au comptoir barista ?",
    ]()
    .add["fr-CA", "field_size", "Format"]()
    .add[
        "fr-CA",
        "field_extra_shot",
        "Shot d'espresso supplémentaire (+1,25 $)",
    ]()
    .add[
        "fr-CA",
        "placeholder_barista_note",
        "ex. peu de glace, extra mousse",
    ]()
    .add["fr-CA", "price_preview_default", "4,25 $ chacun · Total 4,25 $"]()
    .add["fr-CA", "customizer_add_btn", "Ajouter au sac"]()
    .add["fr-CA", "milk_whole", "Lait homogénéisé"]()
    .add[
        "fr-CA",
        "home_title",
        "Café Mandrill Montréal · Application Mojo pleine pile",
    ]()
    .add["fr-CA", "home_hero_heading", "Café Mandrill Montréal"]()
    .add[
        "fr-CA",
        "home_hero_desc",
        (
            "Une vraie application web de café de quartier écrite en Mojo 1.3"
            " + Rust ASGI, composant les 8 paquets Mojo Effect dans 11"
            " segments mémoire disjoints avec commande en direct, SQL"
            " transactionnel, identité sécurisée, Suspense DSD sans JS, SSE"
            " Datastar et WebSockets."
        ),
    ]()
    .add["fr-CA", "home_cta_pickup", "Comptoir de cueillette client"]()
    .add["fr-CA", "stat_pickup_label", "Commandes cueillies"]()
    .add["fr-CA", "menu_title", "Menu du Café Montréal"]()
    .add["fr-CA", "menu_heading", "Menu du Café de Quartier"]()
    .add[
        "fr-CA",
        "menu_tagline",
        (
            "Expresso fraîchement moulu, cortados à l'avoine et infusions à"
            " l'érable du Québec servis dans 11 segments mémoire disjoints."
        ),
    ]()
    .add["fr-CA", "menu_cta_heading", "Prêt à passer votre commande ?"]()
    .add[
        "fr-CA",
        "menu_cta_desc",
        (
            "Personnalisez vos boissons dans votre sac ou connectez-vous pour"
            " suivre la préparation au comptoir de cueillette."
        ),
    ]()
    .add["fr-CA", "menu_cta_pickup_btn", "Ouvrir le comptoir de cueillette"]()
    .add[
        "fr-CA",
        "auth_signin_password_placeholder",
        "Entrez votre mot de passe",
    ]()
    .add["fr-CA", "auth_reg_username_placeholder", "ex. fan_espresso"]()
    .add["fr-CA", "pickup_title", "Comptoir de cueillette"]()
    .add["fr-CA", "pickup_heading", "Comptoir de cueillette pour {user}"]()
    .add[
        "fr-CA",
        "pickup_form_desc",
        (
            "Personnalisez une commande pour le comptoir barista (POST"
            " {orders_path}) ou enregistrez une cueillette directe (POST"
            " {collect_path})."
        ),
    ]()
    .add["fr-CA", "pickup_tab_collect", "Cueillette directe au comptoir"]()
    .add["fr-CA", "pickup_field_cup_size", "Format du verre"]()
    .add[
        "fr-CA",
        "pickup_placeholder_note",
        "ex. extra mousse d'avoine, peu de glace",
    ]()
    .add[
        "fr-CA",
        "pickup_field_counter_note",
        "Note de cueillette au comptoir",
    ]()
    .add["fr-CA", "pickup_submit_collect_btn", "Commander et cueillir"]()
    .add[
        "fr-CA",
        "pickup_submit_collect_confirm",
        "Enregistrer une cueillette directe au comptoir ?",
    ]()
    .add["fr-CA", "pickup_mark_collected_btn", "Marquer cueillie #{id}"]()
    .add["fr-CA", "stream_back_btn", "Retour au comptoir de cueillette"]()
    .add["fr-CA", "snapshot_stat_collected", "Commandes cueillies"]()
    .add[
        "fr-CA",
        "admin_placeholder_stepup_password",
        "Entrez à nouveau votre mot de passe",
    ]()
)
