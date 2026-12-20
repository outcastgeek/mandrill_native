;;;; examples_cl/full_stack_cafe/views-storefront.lisp
;;;;
;;;; Storefront & Public `@ui-sdk/web` SSR Pages (100% 1:1 DOM Parity):
;;;;   1. Home (`GET /{lang}`) — reads `:roast-batch` from Pyramid `BeforeRender` globals!
;;;;   2. Menu (`GET /{lang}/menu`)
;;;;   3. Login / Register (`GET /{lang}/login`)
;;;;   4. Styled 401 / 403 / 404 Error Page

(cl:in-package #:full-stack-cafe)

;;; Data-Driven Rung-1 Home Stat Cards & Architecture Tour --------------------

(eff:def-enum %HomeStatKind (:sql cl:nil :html cl:nil :json cl:nil)
  (HsMemory   :memory)
  (HsRequests :requests)
  (HsPickup   :pickup)
  (HsCacheWs  :cache-ws))

(def-record %HomeStatCard (:accessors False)
  (:kind  %HomeStatKind)
  (:value :string))

(def-html %emit-home-stat-card ((req (MerRequest :ctx)) (card %HomeStatCard))
  :capabilities (:i18n)
  (:article :class "stat-card"
    (:div :class "stat-label"
      (match (.kind card)
        ((HsMemory)   (t! req :stat_memory_label))
        ((HsRequests) (t! req :stat_requests_label))
        ((HsPickup)   (t! req :stat_pickup_label))
        ((HsCacheWs)  (t! req :stat_cache_ws_label))))
    (:div :class "stat-value" (.value card))
    (:div :class "muted"
      (match (.kind card)
        ((HsMemory)   (t! req :stat_memory_sub))
        ((HsRequests) (t! req :stat_requests_sub))
        ((HsPickup)   (t! req :stat_pickup_sub))
        ((HsCacheWs)  (t! req :stat_cache_ws_sub))))))

(eff:def-enum %TourKey (:sql cl:nil :html cl:nil :json cl:nil)
  (TourAsgi    :asgi)
  (TourSql     :sql)
  (TourIdentity :identity)
  (TourHtmlWeb :html-web))

(def-record %TourSection (:accessors False)
  (:key       %TourKey)
  (:value     :string)
  (:heading   :string)
  (:expanded? :bool))

(eff:def-const %cafe-tour-sections (:list %TourSection)
  (make-list
   (%TourSection TourAsgi     "effect-asgi"     "Effect Core + Rust Server + WebSockets" True)
   (%TourSection TourSql      "effect-sql"      "Turso MVCC SQL (BEGIN CONCURRENT)" False)
   (%TourSection TourIdentity "effect-identity" "Hardened identity_rs RBAC & CSRF" False)
   (%TourSection TourHtmlWeb  "effect-html-web" "effect_html + DSD Suspense + Datastar SSE + @ui-sdk/web" False)))

(def-html %emit-tour-item ((req (MerRequest :ctx)) (sec %TourSection))
  :capabilities (:i18n)
  (:ui-accordion-item :value (.value sec)
    (:ui-accordion-header
      (:h3
        (:ui-accordion-trigger
          (:button :type "button" :aria-expanded (if (.expanded? sec) "true" "false") (.heading sec)))))
    (:ui-accordion-panel :hidden (not (.expanded? sec))
      (:p :class "muted mb-0"
        (match (.key sec)
          ((TourAsgi)     (t! req :home_tour_effect_asgi_body))
          ((TourSql)      (t! req :home_tour_effect_sql_body))
          ((TourIdentity) (t! req :home_tour_effect_identity_body))
          ((TourHtmlWeb)  (t! req :home_tour_effect_html_web_body)))))))

;;; 1. Home Page (`GET /{lang}`) ----------------------------------------------

(def-page cafe-home-page
    (req (drinks (:list MenuItemRow))
         (orders-total :i64) (orders-collected :i64) (requests-served :i64)
         (cache-hits :i64) (ws-msgs :i64) (signed-in-user :string)
         (loc-links (:list HreflangLink)))
  :capabilities (:runtime :i18n)
  (:html :lang (effective-locale req)
    (:head
      (:title (t! req :home_title))
      (cafe-page-head-base (req-csp-nonce req) loc-links
                           (PageBootstrapJson "home" (effective-locale req) signed-in-user (count-i64 drinks)))
      (cafe-menu-json-script (menu-items->catalog-json drinks (effective-locale req)) (req-csp-nonce req))
      (web:vite-script "assets/js/home.js" :nonce (req-csp-nonce req)))
    (:body
      (cafe-navbar req "home" True loc-links)
      (:main :id "cafe-home" :class "cafe-container"
        (:section :class "hero"
          (:span :class "badge badge-hero"
            (renderer-global req :roast-batch "") " · " (i64->string orders-total) " orders")
          (:h1 (t! req :home_hero_heading))
          (:p (t! req :home_hero_desc))
          (:div :class "actions"
            (:ui-button (:a :href (url-path req :menu)           :data-variant "solid"    (t! req :home_cta_menu)))
            (:ui-button (:a :href (url-path req :login-page)     :class "btn-hero-ghost"  (t! req :home_cta_login)))
            (:ui-button (:a :href (url-path req :pickup-page)    :class "btn-hero-ghost"  (t! req :home_cta_pickup)))
            (:ui-button (:a :href (url-path req :dashboard-page) :class "btn-hero-ghost"  (t! req :home_cta_dashboard)))))

        (:section :class "grid-4 mb-4"
          (each (card (make-list
                       (%HomeStatCard HsMemory   (cat (u64->string cafe-memory-mb) " MiB"))
                       (%HomeStatCard HsRequests (i64->string requests-served))
                       (%HomeStatCard HsPickup   (i64->string orders-collected))
                       (%HomeStatCard HsCacheWs  (cat (i64->string cache-hits) " / " (i64->string ws-msgs)))))
            (%emit-home-stat-card req card)))

        (:section :class "card"
          (:div :class "section-head"
            (:div
              (:h2 (t! req :home_drinks_heading))
              (:p :class "muted" (t! req :home_drinks_desc)))
            (:ui-button
              (:a :href (url-path req :menu) (t! req :home_drinks_full_menu_btn))))
          (:ul :class "drink-grid"
            (each (d drinks)
              (:li :class "drink-card"
                (:div :class "drink-top"
                  (:h3 (drink-name-for-locale d (effective-locale req)))
                  (:span :class "price-pill" (format-cents-usd (.price-cents d))))
                (:p :class "muted" (drink-desc-for-locale d (effective-locale req)))
                (:div :class "actions"
                  (:span :class "badge" (.slug d))
                  (:ui-button :data-customize-slug (.slug d)
                    (:button :type "button" :data-variant "solid"
                      (t! req :btn_order_drink :drink (drink-name-for-locale d (effective-locale req))))))))))

        (:section :class "card"
          (:div :class "section-head"
            (:div
              (:h2 (t! req :home_ws_heading :path "/ws/orders"))
              (:p :class "muted" (t! req :home_ws_desc)))
            (:span :id "ws-status" :class "badge" (t! req :status_idle)))
          (:div :class "ws-controls"
            (:ui-field :class "ws-field"
              (:ui-field-label (t! req :home_ws_input_label))
              (:ui-input :id "ws-msg"
                (:input :type "text" :value "ping-order-42" :id "ws-msg-input")))
            (:ui-button :id "ws-send"
              (:button :type "button" :data-variant "solid" (t! req :home_ws_send_btn)))
            (:ui-button :id "ws-reconnect"
              (:button :type "button" (t! req :home_ws_reconnect_btn))))
          (:pre :id "ws-log" :class "console-box" (t! req :home_ws_waiting)))

        (:section :class "card"
          (:h2 (t! req :home_tour_heading))
          (:p :class "muted" (t! req :home_tour_desc))
          (:ui-accordion :default-value "effect-asgi" :aria-label (t! req :home_tour_aria)
            (each (sec %cafe-tour-sections)
              (%emit-tour-item req sec))))

        (cafe-footer-block req))
      (cafe-customizer-dialog req)
      (cafe-bag-drawer req))))

;;; 2. Menu Page (`GET /{lang}/menu`) -----------------------------------------

(def-page cafe-menu-page
    (req (drinks (:list MenuItemRow)) (orders-total :i64)
         (signed-in-user :string) (effective-nonce :string)
         (loc-links (:list HreflangLink)))
  :capabilities (:runtime :i18n)
  (:html :lang (effective-locale req)
    (:head
      (:title (t! req :menu_title))
      (cafe-page-head-base effective-nonce loc-links
                           (PageBootstrapJson "menu" (effective-locale req) signed-in-user (count-i64 drinks)))
      (cafe-menu-json-script (menu-items->catalog-json drinks (effective-locale req)) effective-nonce)
      (if (non-empty? effective-nonce)
          (web:vite-script "assets/js/menu.js" :nonce effective-nonce)
          (web:vite-script "assets/js/menu.js")))
    (:body
      (cafe-navbar req "menu" True loc-links)
      (:main :id "cafe-menu" :class "cafe-container cafe-shell"
        (:header :class "hero-compact cafe-header"
          (:div :class "section-head"
            (:div
              (:h1 (t! req :menu_heading))
              (:p :class "muted tagline" (t! req :menu_tagline)))
            (:div :class "actions"
              (:ui-button
                (if (== (effective-locale req) "en-US")
                    (:a :href (locale-href loc-links "en-US") :data-variant "solid" (t! req :lang_en_label))
                    (:a :href (locale-href loc-links "en-US") (t! req :lang_en_label))))
              (:ui-button
                (if (== (effective-locale req) "fr")
                    (:a :href (locale-href loc-links "fr") :data-variant "solid" (t! req :lang_fr_label))
                    (:a :href (locale-href loc-links "fr") (t! req :lang_fr_label))))
              (:ui-button
                (if (== (effective-locale req) "fr-CA")
                    (:a :href (locale-href loc-links "fr-CA") :data-variant "solid" (t! req :lang_fr_ca_label))
                    (:a :href (locale-href loc-links "fr-CA") (t! req :lang_fr_ca_label))))))
          (:div :class "actions"
            (:span :class "badge badge-ok" (renderer-global req :roast-batch ""))
            (:span :class "badge" (cat (i64->string orders-total) " orders"))
            (:span :class "badge" (t! req :menu_badge_cache))
            (:span :class "badge" (t! req :menu_badge_compression))))

        (:section :id "menu-board"
          (:ul :id "menu-items" :class "drink-grid"
            (each (d drinks)
              (:li :class "drink-card menu-item" :data-slug (.slug d)
                (:div
                  (:div :class "drink-top"
                    (:h2 (drink-name-for-locale d (effective-locale req)))
                    (:span :class "price-pill price" (format-cents-usd (.price-cents d))))
                  (:p :class "muted desc" (drink-desc-for-locale d (effective-locale req))))
                (:div :class "section-head mb-0 mt-2"
                  (:span :class "badge" (.slug d))
                  (:ui-button :data-customize-slug (.slug d)
                    (:button :type "button" :data-variant "solid"
                      (t! req :btn_order_drink :drink (drink-name-for-locale d (effective-locale req))))))))))

        (:section :class "card mt-4"
          (:div :class "section-head mb-0"
            (:div
              (:h2 (t! req :menu_cta_heading))
              (:p :class "muted mb-0" (t! req :menu_cta_desc)))
            (:div :class "actions"
              (:ui-button
                (:a :href (url-for req :login-page :_query ((:next (req-path req))))
                    :data-variant "solid"
                  (t! req :menu_cta_signin_btn)))
              (:ui-button
                (:a :href (url-path req :pickup-page) (t! req :menu_cta_pickup_btn))))))

        (cafe-footer-block req))
      (cafe-customizer-dialog req)
      (cafe-bag-drawer req))))

;;; 3. Login / Register Page (`GET /{lang}/login`) ----------------------------

(def-page cafe-login-page (req (signed-in-user :string) (loc-links (:list HreflangLink)))
  :capabilities (:runtime :i18n)
  (:html :lang (effective-locale req)
    (:head
      (:title (t! req :login_title))
      (cafe-page-head-base (req-csp-nonce req) loc-links
                           (PageBootstrapJson "auth" (effective-locale req) signed-in-user 0))
      (web:vite-script "assets/js/auth.js" :nonce (req-csp-nonce req)))
    (:body
      (cafe-navbar req "auth" False loc-links)
      (:main :id "cafe-auth" :class "cafe-container"
        (:header :class "hero-compact"
          (:h1 (t! req :login_heading))
          (:p :class "muted mb-0" (t! req :auth_hero_desc)))

        (when-html (non-empty? signed-in-user)
          (:section :class "card"
            (:div :class "section-head mb-0"
              (:div
                (:span :class "badge badge-ok" (t! req :auth_active_session_badge))
                (:h2 (t! req :auth_signed_in_as :user signed-in-user)))
              (:div :class "actions"
                (:ui-button (:a :href (url-path req :pickup-page) :data-variant "solid" (t! req :nav_pickup)))
                (:ui-button (:a :href (url-path req :dashboard-page) (t! req :nav_dashboard)))
                (:ui-button :id "auth-logout-btn" :data-agent-confirm (t! req :confirm_sign_out)
                  (:button :type "button" :data-variant "destructive" (t! req :btn_sign_out)))))))

        (:section :class "card"
          (:ui-tabs :id "auth-tabs" :default-value "signin"
            (:ui-tabs-list :aria-label (t! req :auth_tabs_aria)
              (:ui-tabs-tab :value "signin"   (t! req :nav_login))
              (:ui-tabs-tab :value "register" (t! req :auth_tab_register)))

            (:ui-tabs-panel :value "signin" :class "auth-panel"
              (:p :class "muted" (t! req :auth_signin_desc :path (mer:route-pattern :identity-login)))
              (:form :id "login-form" :class "form-stack"
                (:ui-field :name "username"
                  (:ui-field-label (t! req :auth_signin_username_label))
                  (:ui-input :id "login-username-wrap"
                    (:input :type "text" :name "username" :id "login-username"
                            :autocomplete "username" :placeholder "cafe_operator" :required True)))
                (:ui-field :name "password"
                  (:ui-field-label (t! req :auth_signin_password_label))
                  (:ui-password-input :id "login-password-wrap" :name "password" :required True
                    (:input :type "password" :id "login-password"
                            :autocomplete "current-password"
                            :placeholder (t! req :auth_signin_password_placeholder))
                    (:ui-password-input-toggle
                      (:button :type "button" :aria-label (t! req :auth_signin_password_toggle_aria)))))
                (:div :class "actions"
                  (:ui-button :id "login-submit-btn" :focusable-when-disabled True
                    (:button :type "submit" :data-variant "solid" (t! req :nav_login)))
                  (:ui-button :id "fill-demo-btn"
                    (:button :type "button" (t! req :auth_fill_demo_btn)))))
              (:div :id "login-status" :class "status-msg")
              (:div :class "callout"
                (:strong (t! req :auth_demo_callout_heading))
                (:p :class "mb-0"
                  (t! req :auth_demo_callout_prefix)
                  (:code "operator, barista, customer")
                  (t! req :auth_demo_callout_roles_suffix)
                  (:code cafe-demo-operator-user) " / " (:code cafe-demo-operator-pass))))

            (:ui-tabs-panel :value "register" :class "auth-panel" :hidden True
              (:h2 (t! req :auth_register_heading))
              (:p :class "muted" (t! req :auth_register_desc :path (mer:route-pattern :identity-register)))
              (:form :id "register-form" :class "form-stack"
                (:ui-field :name "username"
                  (:ui-field-label (t! req :auth_reg_username_label))
                  (:ui-input :id "reg-username-wrap"
                    (:input :type "text" :name "username" :id "reg-username"
                            :autocomplete "username"
                            :placeholder (t! req :auth_reg_username_placeholder) :required True)))
                (:ui-field :name "password"
                  (:ui-field-label (t! req :auth_reg_password_label))
                  (:ui-password-input :id "reg-password-wrap" :name "password" :required True
                    (:input :type "password" :id "reg-password"
                            :autocomplete "new-password"
                            :placeholder (t! req :auth_reg_password_placeholder))
                    (:ui-password-input-toggle
                      (:button :type "button" :aria-label (t! req :auth_reg_password_toggle_aria)))))
                (:div :class "actions"
                  (:ui-button :id "reg-submit-btn" :focusable-when-disabled True
                    (:button :type "submit" :data-variant "solid" (t! req :auth_reg_submit_btn)))))
              (:div :id "register-status" :class "status-msg"))))

        (cafe-footer-block req)))))

;;; 4. Styled Error Page (401 / 403 / 404) ------------------------------------

(def-page cafe-error-page
    (req (status-code :u16) (heading :string) (detail :string) (loc-links (:list HreflangLink)))
  :capabilities (:runtime :i18n)
  (:html :lang (effective-locale req)
    (:head
      (:title (cat (u64->string (into status-code)) " " heading))
      (cafe-page-head-base (req-csp-nonce req) loc-links
                           (PageBootstrapJson "error" (effective-locale req) "" 0)))
    (:body
      (cafe-navbar req "error" False loc-links)
      (:main :id "cafe-error" :class "cafe-container"
        (:section :class "card"
          (:h1 (cat (u64->string (into status-code)) " · " heading))
          (:p :class "muted" detail)
          (:div :class "actions mt-2"
            (when-html (or (== status-code 401) (== status-code 403))
              (:ui-button (:a :href (url-path req :login-page) :data-variant "solid" (t! req :nav_login))))
            (:ui-button (:a :href (url-path req :home) (t! req :nav_home))))))
        (cafe-footer-block req))))
