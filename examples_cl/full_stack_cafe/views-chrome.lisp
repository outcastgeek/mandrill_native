;;;; examples_cl/full_stack_cafe/views-chrome.lisp
;;;;
;;;; Shared `@ui-sdk/web` document chrome for Full-Stack Cafe:
;;;; - Zero manual i18n attribute structs (`(t! req :key)` works in text AND attributes!)
;;;; - Zero manual `:lang` threading (`(url-path req :menu)` uses Pyramid's auto `:pregenerator`!)
;;;; - Zero manual locale-switch tables (uses MER's `(locale-links req "home")` `HreflangLink`s!)
;;;; 100% 1:1 DOM, class, ID, & attribute parity with `examples/full_stack_cafe/pages/theme/*`.

(cl:in-package #:full-stack-cafe)

(def-fn nav-link-class ((active-page :string) (target-page :string) -> :string)
  (if (== active-page target-page) "nav-link active" "nav-link"))

(def-fn nav-pill-class ((lang :string) (target-lang :string) -> :string)
  (if (== lang target-lang) "nav-pill active" "nav-pill"))

(eff:def-enum %NavKey (:sql cl:nil :html cl:nil :json cl:nil)
  (NavHome          :home)
  (NavMenu          :menu)
  (NavAuth          :auth)
  (NavPickup        :pickup)
  (NavStream        :stream)
  (NavDashboard     :dashboard)
  (NavAdminRoles    :admin-roles)
  (NavAdminAccounts :admin-accounts))

(eff:def-const %cafe-nav-items (:list %NavKey)
  (make-list NavHome NavMenu NavAuth NavPickup NavStream
             NavDashboard NavAdminRoles NavAdminAccounts))

(def-html %emit-nav-link ((req (MerRequest :ctx)) (active-page :string) (item %NavKey))
  :capabilities (:runtime :i18n)
  (match item
    ((NavHome)          (:a :class (nav-link-class active-page "home")           :href (url-path req :home)                (t! req :nav_home)))
    ((NavMenu)          (:a :class (nav-link-class active-page "menu")           :href (url-path req :menu)                (t! req :nav_menu)))
    ((NavAuth)          (:a :class (nav-link-class active-page "auth")           :href (url-path req :login-page)          (t! req :nav_login)))
    ((NavPickup)        (:a :class (nav-link-class active-page "pickup")         :href (url-path req :pickup-page)         (t! req :nav_pickup)))
    ((NavStream)        (:a :class (nav-link-class active-page "pickup_stream")  :href (url-path req :pickup-stream)       (t! req :nav_stream)))
    ((NavDashboard)     (:a :class (nav-link-class active-page "dashboard")      :href (url-path req :dashboard-page)      (t! req :nav_dashboard)))
    ((NavAdminRoles)    (:a :class (nav-link-class active-page "admin_roles")    :href (url-path req :admin-roles-page)    (t! req :nav_admin_roles)))
    ((NavAdminAccounts) (:a :class (nav-link-class active-page "admin_accounts") :href (url-path req :admin-accounts-page) (t! req :nav_admin_accounts)))))

;;; Shared Navbar, Footer, Toast Region, & Confirm Dialog ---------------------

(def-html cafe-navbar ((req (MerRequest :ctx)) (active-page :string)
                       (show-bag? :bool) (loc-links (:list HreflangLink)))
  :capabilities (:runtime :i18n)
  (:nav :aria-label (t! req :nav_primary_aria) :class "cafe-nav"
    (:div :class "cafe-nav-inner"
      (:a :class "cafe-brand" :href (url-path req :home)
        (t! req :brand_name))
      (:div :class "nav-links"
        (each (item %cafe-nav-items)
          (%emit-nav-link req active-page item)))
      (:div :class "nav-tools"
        (when-html show-bag?
          (:ui-drawer-trigger :for "order-bag-drawer"
            (:button :type "button" :class "nav-bag-btn"
              (t! req :bag_title) " (" (:span :id "nav-bag-count" "0") ")")))
        (:a :class (nav-pill-class (effective-locale req) "en-US") :href (locale-href loc-links "en-US") (t! req :lang_en_short))
        (:a :class (nav-pill-class (effective-locale req) "fr")    :href (locale-href loc-links "fr")    (t! req :lang_fr_short))
        (:a :class (nav-pill-class (effective-locale req) "fr-CA") :href (locale-href loc-links "fr-CA") (t! req :lang_fr_ca_short))
        (:a :class "nav-pill" :href (url-path req :health) (t! req :nav_health))))))

(def-html cafe-footer-block ((req (MerRequest :ctx)))
  :capabilities (:runtime :i18n)
  (:ui-separator)
  (:footer :class "cafe-footer"
    (:span (t! req :footer_meta :mb cafe-memory-mb :port "live"))
    (:div :class "actions"
      (:a :href (url-path req :health)  (mer:route-pattern :health))
      (:a :href (url-path req :ready)   (mer:route-pattern :ready))
      (:a :href (url-path req :live)    (mer:route-pattern :live))
      (:a :href (url-path req :metrics) :target "_blank" :rel "noopener"
        (t! req :footer_prometheus_link))))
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
    (:ui-dialog-content :hidden True
      (:ui-dialog-title :id "customizer-title" (t! req :customizer_title))
      (:ui-dialog-description :id "customizer-desc" (t! req :customizer_desc))
      (:div :class "customizer-fields"
        (:ui-field
          (:ui-field-label (t! req :field_size))
          (:ui-segmented-control :id "customizer-size" :default-value "medium"
            (:ui-segmented-control-indicator)
            (:ui-segmented-control-item :value "small"  (t! req :size_small))
            (:ui-segmented-control-item :value "medium" (t! req :size_medium))
            (:ui-segmented-control-item :value "large"  (t! req :size_large))))
        (:ui-field
          (:ui-field-label (t! req :field_temperature))
          (:ui-radio-group :id "customizer-temp" :default-value "hot" :class "radio-row"
            (:label :class "radio-label"
              (:ui-radio :value "hot" (:ui-radio-indicator))
              (t! req :temp_hot))
            (:label :class "radio-label"
              (:ui-radio :value "iced" (:ui-radio-indicator))
              (t! req :temp_iced))))
        (:ui-field
          (:ui-field-label (t! req :field_milk))
          (:ui-select :id "customizer-milk" :default-value "whole"
            (:ui-select-trigger
              (:button :type "button" (:ui-select-value)))
            (:ui-select-content :hidden True
              (:ui-select-item :value "whole"  (t! req :milk_whole))
              (:ui-select-item :value "oat"    (t! req :milk_oat))
              (:ui-select-item :value "almond" (t! req :milk_almond))
              (:ui-select-item :value "none"   (t! req :milk_none)))))
        (:ui-field :class "switch-field"
          (:ui-field-label (t! req :field_extra_shot))
          (:ui-switch :id "customizer-extra-shot"
            (:ui-switch-thumb)))
        (:ui-field
          (:ui-number-input :id "customizer-qty" :default-value "1" :min "1" :max "10"
            (:ui-field-label (t! req :field_quantity))
            (:ui-number-input-group
              (:ui-number-input-decrement
                (:button :type "button" :aria-label (t! req :aria_dec_qty) "-"))
              (:ui-number-input-control
                (:input :aria-label "Quantity"))
              (:ui-number-input-increment
                (:button :type "button" :aria-label (t! req :aria_inc_qty) "+")))))
        (:ui-field
          (:ui-field-label (t! req :field_barista_note))
          (:ui-textarea :id "customizer-note"
            (:textarea :maxlength "200" :rows "2" :placeholder (t! req :placeholder_barista_note)))))
      (:div :class "price-preview-bar"
        (:strong :id "customizer-price-preview" (t! req :price_preview_default)))
      (:div :id "customizer-status" :class "status-msg")
      (:div :class "actions mt-2"
        (:ui-dialog-close
          (:button :type "button" (t! req :btn_cancel)))
        (:ui-button :id "customizer-add-btn"
          (:button :type "button" (t! req :customizer_add_btn)))
        (:ui-button :id "customizer-order-now-btn"
                    :data-agent-confirm (t! req :customizer_order_now_confirm)
          (:button :type "button" :data-variant "solid" (t! req :customizer_order_now_btn)))))))

(def-html cafe-bag-drawer ((req (MerRequest :ctx)))
  :capabilities (:i18n)
  (:ui-drawer :id "order-bag-drawer" :aria-label (t! req :bag_title)
    (:ui-drawer-backdrop :hidden True)
    (:ui-drawer-content :hidden True
      (:ui-drawer-title (t! req :bag_title))
      (:ui-drawer-description (t! req :bag_desc))
      (:p :id "bag-empty-msg" :class "muted" (t! req :bag_empty))
      (:ul :id "bag-items-list" :class "bag-list")
      (:div :class "bag-summary"
        (:span (t! req :bag_estimated_total))
        (:strong :id "bag-total-value" "$0.00"))
      (:div :id "bag-status" :class "status-msg")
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
  (if (non-empty? nonce)
      (ui-sdk-csp-meta :nonce nonce)
      (:meta :property "csp-nonce"))
  (each (lk loc-links)
    (:link :rel "alternate" :hreflang (hreflang-lang lk) :href (hreflang-href lk)))
  (:link :rel "alternate" :hreflang "x-default" :href (locale-href loc-links "en-US"))
  (:link :rel "icon" :href "data:,")
  (web:vite-stylesheet "assets/styles/cafe.css")
  (script-json bootstrap :id "cafe-page-data" :nonce nonce))

(def-html cafe-menu-json-script
    ((menu-json (:list MenuCatalogItemJson)) (nonce :string))
  :capabilities (:runtime)
  (script-json menu-json :id "cafe-menu-data" :nonce nonce))
