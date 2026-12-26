;;;; examples_cl/full_stack_cafe/views-chrome.lisp
;;;;
;;;; Shared `@ui-sdk/web` document chrome for Mandrill Cafe:
;;;; - Permission-aware navbar, skip link, `aria-current`, and data-driven locale switcher
;;;; - Localized client-message dictionary for progressive JS enhancements
;;;; - 100% typed `eff:def-html` markup (zero raw HTML strings).

(cl:in-package #:full-stack-cafe)

(def-fn nav-link-class ((active-page :string) (target-page :string) -> :string)
  (if (== active-page target-page) "nav-link active" "nav-link"))

(def-fn nav-pill-class ((active-page :string) (target-page :string) -> :string)
  (if (== active-page target-page) "nav-pill active" "nav-pill"))

(def-fn staff-active-page? ((page :string) -> :bool)
  (or (== page "dashboard")
      (== page "admin_roles")
      (== page "admin_accounts")))

(def-fn nav-aria-current ((active? :bool) -> :string)
  (if active? "page" "false"))

(def-fn staff-visible? ((nav CafeNavState) -> :bool)
  (or (.can-dashboard nav) (.can-admin-roles nav) (.can-admin-accounts nav)))

;;; Skip Link, Locale Switcher, & Shared Navbar ------------------------------

(def-html cafe-skip-link ((req (MerRequest :ctx)))
  :capabilities (:i18n)
  (:a :class "skip-link" :href "#main-content" (t! req :skip_to_main)))

(def-html cafe-locale-switcher ((req (MerRequest :ctx)) (loc-links (:list HreflangLink)))
  :capabilities (:i18n)
  (:nav :class "locale-switcher" :aria-label (t! req :locale_switcher_aria)
    (:details :class "locale-menu"
      (:summary (t! req :locale_label))
      (:ul :class "locale-menu-list"
        (each (lk loc-links)
          (:li
            (:a :href (hreflang-href lk)
                :hreflang (hreflang-lang lk)
                :lang (hreflang-lang lk)
                :aria-current (nav-aria-current (== (hreflang-lang lk) (effective-locale req)))
                (t! (hreflang-lang lk) :locale_label))))))))

(def-html cafe-staff-nav-link ((req (MerRequest :ctx)) (active-page :string) (nav CafeNavState))
  :capabilities (:runtime :i18n)
  (if (.can-dashboard nav)
      (:a :class (nav-link-class active-page "dashboard")
          :href (url-path req :dashboard-page)
          :aria-current (nav-aria-current (staff-active-page? active-page))
          (t! req :nav_staff))
      (if (.can-admin-roles nav)
          (:a :class (nav-link-class active-page "admin_roles")
              :href (url-path req :admin-roles-page)
              :aria-current (nav-aria-current (staff-active-page? active-page))
              (t! req :nav_staff))
          (:a :class (nav-link-class active-page "admin_accounts")
              :href (url-path req :admin-accounts-page)
              :aria-current (nav-aria-current (staff-active-page? active-page))
              (t! req :nav_staff)))))

(def-html cafe-navbar ((req (MerRequest :ctx)) (active-page :string)
                       (show-bag? :bool) (nav CafeNavState)
                       (loc-links (:list HreflangLink)))
  :capabilities (:runtime :i18n)
  (cafe-skip-link req)
  (:nav :aria-label (t! req :nav_primary_aria) :class "cafe-nav"
    (:div :class "cafe-nav-inner"
      (:a :class "cafe-brand" :href (url-path req :home)
        (t! req :brand_name))
      (:div :class "nav-links"
        (:a :class (nav-link-class active-page "home")
            :href (url-path req :home)
            :aria-current (nav-aria-current (== active-page "home"))
            (t! req :nav_home))
        (:a :class (nav-link-class active-page "menu")
            :href (url-path req :menu)
            :aria-current (nav-aria-current (== active-page "menu"))
            (t! req :nav_menu))
        (when-html (non-empty? (.user nav))
          (:a :class (nav-link-class active-page "pickup")
              :href (url-path req :pickup-page)
              :aria-current (nav-aria-current (== active-page "pickup"))
              (t! req :nav_orders)))
        (when-html (staff-visible? nav)
          (cafe-staff-nav-link req active-page nav)))
      (:div :class "nav-tools"
        (when-html show-bag?
          (:ui-drawer-trigger :for "order-bag-drawer"
            (:button :type "button" :class "nav-bag-btn"
              (t! req :bag_title) " (" (:span :id "nav-bag-count" "0") ")")))
        (if (str-empty? (.user nav))
            (:a :class (nav-pill-class active-page "auth")
                :href (url-path req :login-page)
                :aria-current (nav-aria-current (== active-page "auth"))
                (t! req :nav_login))
            (:a :class (nav-pill-class active-page "auth")
                :href (url-path req :login-page)
                :aria-current (nav-aria-current (== active-page "auth"))
                (t! req :nav_account)))
        (cafe-locale-switcher req loc-links)))))

;;; Shared Footer, Client Message Dictionary, Toast Region, & Confirm Dialog ---

(def-html cafe-footer-block ((req (MerRequest :ctx)) (nav CafeNavState))
  :capabilities (:runtime :i18n)
  (:footer :class "cafe-footer"
    (:div :class "footer-info"
      (:p (:strong (t! req :brand_name)))
      (:p (t! req :cafe_address_value))
      (:p (t! req :cafe_hours_value)))
    (:nav :class "footer-links" :aria-label (t! req :nav_footer_aria)
      (:a :href (url-path req :home) (t! req :nav_home))
      (:a :href (url-path req :menu) (t! req :nav_menu))
      (when-html (non-empty? (.user nav))
        (:a :href (url-path req :pickup-page) (t! req :nav_orders)))
      (when-html (staff-visible? nav)
        (cafe-staff-nav-link req "footer" nav))
      (:a :href (url-path req :login-page)
          (if (str-empty? (.user nav)) (t! req :nav_login) (t! req :nav_account)))))
  (:div :id "cafe-client-i18n" :hidden True
    :data-msg-price-template (t! req :price_template :dollars "__DOLLARS__" :cents "__CENTS__")
    :data-msg-client-error (t! req :client_error)
    :data-msg-client-network-error (t! req :client_network_error)
    :data-msg-client-request-failed (t! req :client_request_failed :status "__STATUS__")
    :data-msg-error-missing-credentials (t! req :error_missing_credentials)
    :data-msg-error-account-exists (t! req :error_account_exists)
    :data-msg-error-invalid-credentials (t! req :error_invalid_credentials)
    :data-msg-error-invalid-item (t! req :error_invalid_item)
    :data-msg-error-invalid-size (t! req :error_invalid_size)
    :data-msg-error-invalid-temperature (t! req :error_invalid_temperature)
    :data-msg-error-invalid-milk (t! req :error_invalid_milk)
    :data-msg-error-note-too-long (t! req :error_note_too_long)
    :data-msg-error-invalid-quantity (t! req :error_invalid_quantity)
    :data-msg-error-unknown-menu-item (t! req :error_unknown_menu_item)
    :data-msg-error-invalid-order-id (t! req :error_invalid_order_id)
    :data-msg-error-invalid-order-transition (t! req :error_invalid_order_transition)
    :data-msg-error-order-not-found (t! req :error_order_not_found)
    :data-msg-error-order-forbidden (t! req :error_order_forbidden)
    :data-msg-error-unauthorized (t! req :error_unauthorized)
    :data-msg-error-forbidden (t! req :error_forbidden)
    :data-msg-error-conflict (t! req :error_conflict)
    :data-msg-error-bad-request (t! req :error_bad_request)
    :data-msg-client-auth-signing-in (t! req :client_auth_signing_in)
    :data-msg-client-auth-signin-failed (t! req :client_auth_signin_failed)
    :data-msg-client-auth-invalid-credentials (t! req :client_auth_invalid_credentials)
    :data-msg-client-auth-signed-in-redirect (t! req :client_auth_signed_in_redirect :user "__USER__" :dest "__DEST__")
    :data-msg-client-auth-welcome-back (t! req :client_auth_welcome_back :user "__USER__")
    :data-msg-client-auth-registering (t! req :client_auth_registering)
    :data-msg-client-auth-registration-failed (t! req :client_auth_registration_failed)
    :data-msg-client-auth-created-ready (t! req :client_auth_created_ready :user "__USER__")
    :data-msg-client-auth-account-created (t! req :client_auth_account_created)
    :data-msg-client-customizer-title-for (t! req :client_customizer_title_for :drink "__DRINK__")
    :data-msg-client-customizer-base-price (t! req :client_customizer_base_price :description "__DESCRIPTION__" :price "__PRICE__")
    :data-msg-client-price-each-total (t! req :client_price_each_total :unit "__UNIT__" :total "__TOTAL__")
    :data-msg-client-bag-remove-aria (t! req :client_bag_remove_aria :drink "__DRINK__")
    :data-msg-client-bag-meta (t! req :client_bag_meta :size "__SIZE__" :temp "__TEMP__" :milk "__MILK__" :shot "__SHOT__" :note "__NOTE__")
    :data-msg-client-bag-remove-btn (t! req :client_bag_remove_btn)
    :data-msg-client-bag-shot-suffix (t! req :client_bag_shot_suffix)
    :data-msg-client-bag-note-suffix (t! req :client_bag_note_suffix :note "__NOTE__")
    :data-msg-client-bag-ready-user (t! req :client_bag_ready_user :user "__USER__")
    :data-msg-client-bag-added-title (t! req :client_bag_added_title)
    :data-msg-client-order-sending (t! req :client_order_sending)
    :data-msg-client-order-saved-signin (t! req :client_order_saved_signin)
    :data-msg-client-order-rejected (t! req :client_order_rejected)
    :data-msg-client-order-placed-title (t! req :client_order_placed_title :id "__ID__")
    :data-msg-client-order-placed-desc (t! req :client_order_placed_desc :item "__ITEM__" :total "__TOTAL__")
    :data-msg-client-bag-placing (t! req :client_bag_placing :count "__COUNT__")
    :data-msg-client-bag-signin-needed (t! req :client_bag_signin_needed)
    :data-msg-client-bag-checkout-stopped (t! req :client_bag_checkout_stopped)
    :data-msg-client-bag-checkout-failed (t! req :client_bag_checkout_failed)
    :data-msg-client-bag-placed-title (t! req :client_bag_placed_title :count "__COUNT__")
    :data-msg-client-bag-placed-desc (t! req :client_bag_placed_desc :ids "__IDS__")
    :data-msg-client-bag-cleared (t! req :client_bag_cleared)
    :data-msg-client-pickup-collect-title (t! req :client_pickup_collect_title :id "__ID__")
    :data-msg-client-pickup-collect-desc (t! req :client_pickup_collect_desc)
    :data-msg-client-pickup-collect-failed (t! req :client_pickup_collect_failed)
    :data-msg-client-pickup-cancel-failed (t! req :client_pickup_cancel_failed)
    :data-msg-client-pickup-cancelled (t! req :client_pickup_cancelled :id "__ID__")
    :data-msg-client-pickup-cancel-desc (t! req :client_pickup_cancel_desc :label "__LABEL__")
    :data-msg-client-pickup-cancel-fallback (t! req :client_pickup_cancel_fallback :label "__LABEL__")
    :data-msg-client-dash-advance-failed (t! req :client_dash_advance_failed)
    :data-msg-client-dash-order-moved (t! req :client_dash_order_moved :id "__ID__" :status "__STATUS__")
    :data-msg-client-live-connecting (t! req :client_live_connecting)
    :data-msg-client-live-connected (t! req :client_live_connected)
    :data-msg-client-live-reconnecting (t! req :client_live_reconnecting)
    :data-msg-client-order-progress-label (t! req :client_order_progress_label :id "__ID__")
    :data-msg-client-queue-status-zero (t! req :queue_status_zero)
    :data-msg-client-queue-status-one (t! req :queue_status_one :count "__COUNT__")
    :data-msg-client-queue-status-other (t! req :queue_status_other :count "__COUNT__")
    :data-msg-client-queue-status-connecting (t! req :queue_status_connecting)
    :data-msg-client-queue-status-offline (t! req :queue_status_offline)
    :data-msg-status-placed (t! req :status_placed)
    :data-msg-status-preparing (t! req :status_preparing)
    :data-msg-status-ready (t! req :status_ready)
    :data-msg-status-collected (t! req :status_collected)
    :data-msg-status-cancelled (t! req :status_cancelled))
  (:ui-toast-region :data-agent-hidden True
    (:template
      (:ui-toast
        (:ui-toast-title)
        (:ui-toast-description))))
  (:ui-alert-dialog :id "agent-confirm-dialog" :aria-label (t! req :confirm_action_title)
    (:ui-alert-dialog-backdrop :hidden True)
    (:ui-alert-dialog-content :hidden True
      (:ui-alert-dialog-title (t! req :confirm_action_title))
      (:ui-alert-dialog-description :id "agent-confirm-description"
        (t! req :confirm_action_desc))
      (:div :class "actions mt-2"
        (:ui-alert-dialog-close
          (:button :type "button" (t! req :btn_cancel)))
        (:ui-alert-dialog-close :value "confirm"
          (:button :type "button" :data-variant "solid" (t! req :btn_confirm)))))))

;;; Storefront Drink Customizer Dialog & Order Bag Drawer ---------------------

(def-html cafe-customizer-dialog ((req (MerRequest :ctx)))
  :capabilities (:i18n)
  (:ui-dialog :id "drink-customizer-dialog" :aria-label (t! req :customizer_aria)
    (:ui-dialog-backdrop :hidden True)
    (:ui-dialog-content :hidden True :class "cafe-dialog-content"
      (:ui-dialog-title :id "customizer-title" (t! req :customizer_title))
      (:ui-dialog-description :id "customizer-desc" (t! req :customizer_desc))
      (:div :class "customizer-fields"
        (:ui-field :name "size"
          (:ui-field-label (t! req :field_size))
          (:ui-segmented-control :id "customizer-size" :name "size" :default-value "medium"
            (:ui-segmented-control-indicator)
            (:ui-segmented-control-item :value "small"  (t! req :size_small))
            (:ui-segmented-control-item :value "medium" (t! req :size_medium))
            (:ui-segmented-control-item :value "large"  (t! req :size_large))))
        (:ui-field :name "temperature"
          (:ui-field-label (t! req :field_temperature))
          (:ui-radio-group :id "customizer-temp" :name "temperature" :default-value "hot" :class "radio-row"
            (:label :class "radio-label"
              (:ui-radio :value "hot" (:ui-radio-indicator))
              (t! req :temp_hot))
            (:label :class "radio-label"
              (:ui-radio :value "iced" (:ui-radio-indicator))
              (t! req :temp_iced))))
        (:ui-field :name "milk"
          (:ui-field-label (t! req :field_milk))
          (:ui-select :id "customizer-milk" :name "milk" :default-value "whole"
            (:ui-select-trigger
              (:button :type "button" (:ui-select-value)))
            (:ui-select-content
              (:ui-select-item :value "whole"  (t! req :milk_whole))
              (:ui-select-item :value "oat"    (t! req :milk_oat))
              (:ui-select-item :value "almond" (t! req :milk_almond))
              (:ui-select-item :value "none"   (t! req :milk_none)))))
        (:ui-field :name "extra_shot" :class "switch-field"
          (:ui-field-label (t! req :field_extra_shot))
          (:ui-switch :id "customizer-extra-shot" :name "extra_shot"
            (:ui-switch-thumb)))
        (:ui-field :name "quantity"
          (:ui-field-label (t! req :field_quantity))
          (:ui-number-input :id "customizer-qty" :name "quantity" :default-value "1" :min "1" :max "10"
            (:ui-number-input-group
              (:ui-number-input-decrement
                (:button :type "button" :aria-label (t! req :aria_dec_qty) "−"))
              (:ui-number-input-control
                (:input))
              (:ui-number-input-increment
                (:button :type "button" :aria-label (t! req :aria_inc_qty) "+")))))
        (:ui-field :name "note"
          (:ui-field-label (t! req :field_barista_note))
          (:ui-textarea :id "customizer-note" :name "note"
            (:textarea :maxlength "200" :rows "2" :placeholder (t! req :placeholder_barista_note)))))
      (:div :class "price-preview-bar"
        (:strong :id "customizer-price-preview" :aria-live "polite" (t! req :price_preview_default)))
      (:div :id "customizer-status" :class "status-msg" :role "status" :aria-live "polite")
      (:div :class "actions mt-2"
        (:ui-dialog-close
          (:button :type "button" (t! req :btn_cancel)))
        (:ui-button :id "customizer-add-btn"
          (:button :type "button" (t! req :customizer_add_btn)))
        (:ui-button :id "customizer-order-now-btn"
                    :data-agent-confirm (t! req :customizer_order_now_confirm)
          (:button :type "button" :data-variant "solid" (t! req :customizer_order_now_btn)))))))

(def-html cafe-bag-drawer ((req (MerRequest :ctx)))
  :capabilities (:runtime :i18n)
  (:ui-drawer :id "order-bag-drawer" :aria-label (t! req :bag_title)
    (:ui-drawer-backdrop :hidden True)
    (:ui-drawer-content :hidden True :class "cafe-drawer-content"
      (:ui-drawer-title (t! req :bag_title))
      (:ui-drawer-description (t! req :bag_desc))
      (:p :id "bag-empty-msg" :class "muted" (t! req :bag_empty))
      (:ul :id "bag-items-list" :class "bag-list")
      (:div :class "bag-summary"
        (:span (t! req :bag_estimated_total))
        (:strong :id "bag-total-value"
          (t! req :price_template :dollars "0" :cents "00")))
      (:div :id "bag-status" :class "status-msg" :role "status" :aria-live "polite")
      (:div :class "actions mt-2"
        (:ui-drawer-close
          (:button :type "button" (t! req :btn_close)))
        (:ui-button :id "bag-clear-btn"
          (:button :type "button" (t! req :bag_clear_btn)))
        (:ui-button :id "bag-checkout-btn" :disabled True
                    :data-agent-confirm (t! req :bag_checkout_confirm)
          (:button :type "button" :data-variant "solid" (t! req :bag_checkout_btn)))))))

;;; Shared `<head>` Meta, SEO Hreflang Links, Vite CSS, & Typed JSON Bootstrap

(def-html cafe-page-head-base
    ((nonce :string) (loc-links (:list HreflangLink)) (bootstrap PageBootstrapJson))
  :capabilities (:runtime)
  (:meta :charset "utf-8")
  (:meta :name "viewport" :content "width=device-width, initial-scale=1")
  (:meta :name "color-scheme" :content "light")
  (if (non-empty? nonce)
      (ui-sdk-csp-meta :nonce nonce)
      (:meta :property "csp-nonce"))
  (each (lk loc-links)
    (:link :rel "alternate" :hreflang (hreflang-lang lk) :href (hreflang-href lk)))
  (:link :rel "alternate" :hreflang "x-default" :href (locale-href loc-links cafe-default-locale))
  (:link :rel "icon" :href "data:,")
  (web:vite-stylesheet "assets/styles/cafe.css")
  (script-json bootstrap :id "cafe-page-data" :nonce nonce))

(def-html cafe-menu-json-script
    ((menu-json (:list MenuCatalogItemJson)) (nonce :string))
  :capabilities (:runtime)
  (script-json menu-json :id "cafe-menu-data" :nonce nonce))

;;; Shared RBAC Permission Catalog -------------------------------------------

(eff:def-enum %PermissionKey (:sql cl:nil :html cl:nil :json cl:nil)
  (PermOrdersRead             :orders-read)
  (PermOrdersPlace            :orders-place)
  (PermOrdersCancel           :orders-cancel)
  (PermOrdersCollect          :orders-collect)
  (PermDashboardView          :dashboard-view)
  (PermOrdersAdvance          :orders-advance)
  (PermAdminRolesManage       :admin-roles-manage)
  (PermAdminAccountsManage    :admin-accounts-manage))

(def-record %PermissionOption (:accessors False)
  (:key   %PermissionKey)
  (:value :string))

(eff:def-const %cafe-permission-options (:list %PermissionOption)
  (make-list
   (%PermissionOption PermOrdersRead          "orders.read")
   (%PermissionOption PermOrdersPlace         "orders.place")
   (%PermissionOption PermOrdersCancel        "orders.cancel")
   (%PermissionOption PermOrdersCollect       "orders.collect")
   (%PermissionOption PermDashboardView       "dashboard.view")
   (%PermissionOption PermOrdersAdvance       "orders.advance")
   (%PermissionOption PermAdminRolesManage    "admin.roles.manage")
   (%PermissionOption PermAdminAccountsManage "admin.accounts.manage")))

(def-html admin-permission-label ((req (MerRequest :ctx)) (kind %PermissionKey))
  :capabilities (:i18n)
  (match kind
    ((PermOrdersRead)          (t! req :permission_orders_read))
    ((PermOrdersPlace)         (t! req :permission_orders_place))
    ((PermOrdersCancel)        (t! req :permission_orders_cancel))
    ((PermOrdersCollect)       (t! req :permission_orders_collect))
    ((PermDashboardView)       (t! req :permission_dashboard_view))
    ((PermOrdersAdvance)       (t! req :permission_orders_advance))
    ((PermAdminRolesManage)    (t! req :permission_admin_roles_manage))
    ((PermAdminAccountsManage) (t! req :permission_admin_accounts_manage))))
