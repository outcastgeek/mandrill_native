;;;; examples_cl/full_stack_cafe/views-storefront.lisp
;;;;
;;;; Customer storefront pages for Mandrill Cafe:
;;;;   1. Home (`GET /{lang}`) — neighbourhood cafe overview, hours, featured drinks, pickup steps
;;;;   2. Menu (`GET /{lang}/menu`) — localized menu from Turso with drink customizer
;;;;   3. Account (`GET /{lang}/login`) — sign in, create account, or manage your session
;;;;   4. Localized 401 / 403 / 404 error page

(cl:in-package #:full-stack-cafe)

;;; Pre-Seeded Demo Accounts -------------------------------------------------

(eff:def-enum %DemoRole (:sql cl:nil :html cl:nil :json cl:nil)
  (DemoOperator :operator)
  (DemoBarista  :barista)
  (DemoCustomer :customer))

(def-record DemoAccount (:accessors False)
  (:username    :string)
  (:password    :string)
  (:role        %DemoRole)
  (:permissions (:list %PermissionKey)))

(eff:def-const %cafe-demo-accounts (:list DemoAccount)
  (make-list
   (DemoAccount cafe-demo-operator-user cafe-demo-operator-pass DemoOperator
    (make-list PermOrdersRead PermOrdersPlace PermOrdersCancel PermOrdersCollect
               PermDashboardView PermOrdersAdvance PermAdminRolesManage PermAdminAccountsManage))
   (DemoAccount cafe-demo-barista-user cafe-demo-barista-pass DemoBarista
    (make-list PermOrdersRead PermDashboardView PermOrdersAdvance))
   (DemoAccount cafe-demo-customer-user cafe-demo-customer-pass DemoCustomer
    (make-list PermOrdersRead PermOrdersPlace PermOrdersCancel PermOrdersCollect))))

(def-html demo-role-label ((req (MerRequest :ctx)) (role %DemoRole))
  :capabilities (:i18n)
  (match role
    ((DemoOperator) (t! req :role_operator))
    ((DemoBarista)  (t! req :role_barista))
    ((DemoCustomer) (t! req :role_customer))))

(def-html cafe-demo-accounts ((req (MerRequest :ctx)))
  :capabilities (:runtime :i18n)
  (:section :class "card demo-accounts" :aria-labelledby "demo-accounts-heading"
    (:div :class "section-head"
      (:div
        (:h2 :id "demo-accounts-heading" (t! req :demo_accounts_heading))
        (:p :class "muted mb-0" (t! req :demo_accounts_desc))))
    (:div :class "demo-account-grid"
      (each (acct %cafe-demo-accounts)
        (:article :class "demo-account-card"
          (:div :class "order-head"
            (:strong (t! req :demo_username_label) ": " (:code (.username acct)))
            (:span :class "badge badge-ok" (demo-role-label req (.role acct))))
          (:p :class "demo-password"
            (t! req :demo_password_label) ": " (:code (.password acct)))
          (:h3 :class "demo-permissions-heading" (t! req :demo_permissions_label))
          (:ul :class "permission-list"
            (each (perm (.permissions acct))
              (:li (admin-permission-label req perm))))
          (:form :method "post" :action (mer:route-pattern :identity-login)
                 :class "demo-signin-form"
            (:input :type "hidden" :name "username" :value (.username acct))
            (:input :type "hidden" :name "password" :value (.password acct))
            (:ui-button :data-demo-account (.username acct)
              (:button :type "submit" :data-variant "solid"
                (t! req :demo_use_account_btn :user (.username acct))))))))))

;;; Shared Storefront Fragments ------------------------------------------------

(def-html price-text ((req (MerRequest :ctx)) (cents :i64))
  :capabilities (:i18n)
  (t! req :price_template
      :dollars (price-dollars-text cents)
      :cents (price-cents-text cents)))

(def-html drink-option-label ((req (MerRequest :ctx)) (kind :string) (value :string))
  :capabilities (:i18n)
  (match kind
    ("size"
     (match value
       ("small"  (t! req :size_small))
       ("medium" (t! req :size_medium))
       ("large"  (t! req :size_large))
       (_        value)))
    ("temp"
     (match value
       ("hot"  (t! req :temp_hot))
       ("iced" (t! req :temp_iced))
       (_      value)))
    ("milk"
     (match value
       ("whole"  (t! req :milk_whole))
       ("oat"    (t! req :milk_oat))
       ("almond" (t! req :milk_almond))
       ("none"   (t! req :milk_none))
       (_        value)))
    (_ value)))

(def-html order-specs-text ((req (MerRequest :ctx)) (ord PickupOrderRow))
  :capabilities (:i18n)
  (drink-option-label req "size" (.size ord)) " · "
  (drink-option-label req "temp" (.temperature ord)) " · "
  (drink-option-label req "milk" (.milk ord))
  (when-html (order-extra-shot? ord)
    " · " (t! req :summary_extra_shot))
  (when-html (> (.quantity ord) 1)
    " · " (t! req :summary_quantity :count (.quantity ord))))

(def-html cafe-queue-status-value ((req (MerRequest :ctx)) (open-count :i64))
  :capabilities (:runtime :i18n)
  (:strong :id "live-queue-status" :class "queue-status-value" :role "status" :aria-live "polite"
           :data-ws-url (mer:route-pattern :ws-pickup-queue)
           :data-ws-request cafe-ws-queue-request-token
           :data-refresh-ms (u64->string cafe-queue-refresh-ms)
    (if (== open-count 0)
        (t! req :queue_status_zero)
        (if (== open-count 1)
            (t! req :queue_status_one :count open-count)
            (t! req :queue_status_other :count open-count)))))

(def-html cafe-queue-status ((req (MerRequest :ctx)) (open-count :i64))
  :capabilities (:runtime :i18n)
  (:div :class "queue-widget"
    (:span :class "queue-label" (t! req :queue_heading))
    (cafe-queue-status-value req open-count)))

;;; 1. Home Page (`GET /{lang}`) ----------------------------------------------

(def-page cafe-home-page
    (req (drinks (:list MenuItemRow)) (open-count :i64) (price-template :string)
         (nav CafeNavState) (loc-links (:list HreflangLink)))
  :capabilities (:runtime :i18n)
  (:doctype)
  (:html :lang (effective-locale req)
    (:head
      (:title (t! req :home_title))
      (cafe-page-head-base (get req :csp-nonce) loc-links
                           (PageBootstrapJson "home" (effective-locale req) (.user nav) (count-i64 drinks)))
      (cafe-menu-json-script (menu-items->catalog-json drinks price-template)
                             (get req :csp-nonce))
      (web:vite-script "assets/js/home.js" :nonce (get req :csp-nonce)))
    (:body
      (cafe-navbar req "home" True nav loc-links)
      (:main :id "main-content" :data-page "cafe-home" :class "cafe-container"
             :data-rendered-locale (mer:renderer-global req :locale "")
        (:section :class "hero"
          (:p :class "hero-eyebrow" (t! req :home_hero_eyebrow))
          (:h1 (t! req :home_hero_heading))
          (:p (t! req :home_hero_desc))
          (:div :class "actions"
            (:ui-button
              (:a :href (url-path req :menu) :data-variant "solid" (t! req :home_cta_menu)))
            (if (str-empty? (.user nav))
                (:ui-button
                  (:a :href (url-path req :login-page) :class "btn-hero-ghost" (t! req :home_cta_login)))
                (:ui-button
                  (:a :href (url-path req :pickup-page) :class "btn-hero-ghost" (t! req :home_cta_orders))))
            (when-html (.can-dashboard nav)
              (:ui-button
                (:a :href (url-path req :dashboard-page) :class "btn-hero-ghost" (t! req :home_cta_staff))))))

        (:section :class "info-grid" :aria-label (t! req :home_hero_eyebrow)
          (:article :class "info-card"
            (:span :class "info-label" (t! req :cafe_hours_label))
            (:strong (t! req :cafe_hours_value)))
          (:article :class "info-card"
            (:span :class "info-label" (t! req :cafe_address_label))
            (:strong (t! req :cafe_address_value)))
          (:article :class "info-card"
            (:span :class "info-label" (t! req :cafe_pickup_label))
            (:strong (t! req :cafe_pickup_value))))

        (:div :class "mb-4"
          (cafe-queue-status req open-count))

        (:section :class "card"
          (:div :class "section-head"
            (:div
              (:h2 (t! req :home_menu_heading))
              (:p :class "muted" (t! req :home_menu_desc)))
            (:ui-button
              (:a :href (url-path req :menu) (t! req :home_menu_full_btn))))
          (if (== (count drinks) 0)
              (:p :class "muted" (t! req :menu_empty))
              (:ul :class "drink-grid"
                (each (d drinks)
                  (:li :class "drink-card"
                    (:div :class "drink-top"
                      (:h3 (.name d))
                      (:span :class "price-pill" (price-text req (.price-cents d))))
                    (:p :class "muted" (.description d))
                    (:div :class "actions"
                      (:ui-button :data-customize-slug (.slug d)
                        (:button :type "button" :data-variant "solid"
                          (t! req :btn_order_drink :drink (.name d))))))))))

        (:section :class "card"
          (:h2 (t! req :home_how_heading))
          (:p :class "muted" (t! req :home_how_desc))
          (:ol :class "steps"
            (:li
              (:h3 (t! req :home_how_step1_title))
              (:p :class "muted mb-0" (t! req :home_how_step1_body)))
            (:li
              (:h3 (t! req :home_how_step2_title))
              (:p :class "muted mb-0" (t! req :home_how_step2_body)))
            (:li
              (:h3 (t! req :home_how_step3_title))
              (:p :class "muted mb-0" (t! req :home_how_step3_body)))))

        (:section :class "card story-card"
          (:h2 (t! req :home_story_heading))
          (:p :class "mb-0" (t! req :home_story_body))))

      (cafe-footer-block req nav)
      (cafe-customizer-dialog req)
      (cafe-bag-drawer req))))

;;; 2. Menu Page (`GET /{lang}/menu`) -----------------------------------------

(def-page cafe-menu-page
    (req (drinks (:list MenuItemRow)) (open-count :i64) (price-template :string)
         (nav CafeNavState) (effective-nonce :string)
         (loc-links (:list HreflangLink)))
  :capabilities (:runtime :i18n)
  (:doctype)
  (:html :lang (effective-locale req)
    (:head
      (:title (t! req :menu_title))
      (cafe-page-head-base effective-nonce loc-links
                           (PageBootstrapJson "menu" (effective-locale req) (.user nav) (count-i64 drinks)))
      (cafe-menu-json-script (menu-items->catalog-json drinks price-template)
                            effective-nonce)
      (if (non-empty? effective-nonce)
          (web:vite-script "assets/js/menu.js" :nonce effective-nonce)
          (web:vite-script "assets/js/menu.js")))
    (:body
      (cafe-navbar req "menu" True nav loc-links)
      (:main :id "main-content" :data-page "cafe-menu" :class "cafe-container cafe-shell"
        (:header :class "hero-compact cafe-header"
          (:div :class "section-head mb-0"
            (:div
              (:h1 (t! req :menu_heading))
              (:p :class "muted tagline mb-0" (t! req :menu_tagline)))))

        (:div :class "menu-status-row"
          (cafe-queue-status req open-count)
          (:p :class "muted mb-0" (t! req :menu_order_note)))

        (:section :id "menu-board" :class "card"
          (:ul :id "menu-items" :class "drink-grid"
            (if (== (count drinks) 0)
                (:li :class "muted" (t! req :menu_empty))
                (each (d drinks)
                  (:li :class "drink-card menu-item" :data-slug (.slug d)
                    (:div
                      (:div :class "drink-top"
                        (:h2 (.name d))
                        (:span :class "price-pill price" (price-text req (.price-cents d))))
                      (:p :class "muted desc" (.description d)))
                    (:div :class "actions mt-2"
                      (:ui-button :data-customize-slug (.slug d)
                        (:button :type "button" :data-variant "solid"
                          (t! req :btn_order_drink :drink (.name d))))))))))

        (:section :class "card"
          (:div :class "section-head mb-0"
            (:div
              (:h2 (t! req :menu_cta_heading))
              (if (str-empty? (.user nav))
                  (:p :class "muted mb-0" (t! req :menu_cta_desc))
                  (:p :class "muted mb-0" (t! req :menu_cta_signed_desc))))
            (if (str-empty? (.user nav))
                (:ui-button
                  (:a :href (mer:url-for req :login-page :_query ((:next (get req :uri))))
                      :data-variant "solid"
                    (t! req :menu_cta_signin_btn)))
                (:ui-button
                  (:a :href (url-path req :pickup-page) :data-variant "solid"
                    (t! req :menu_cta_orders_btn)))))))

      (cafe-footer-block req nav)
      (cafe-customizer-dialog req)
      (cafe-bag-drawer req))))

;;; 3. Account / Sign In Page (`GET /{lang}/login`) ---------------------------

(def-html account-staff-link ((req (MerRequest :ctx)) (nav CafeNavState))
  :capabilities (:runtime :i18n)
  (if (.can-dashboard nav)
      (:ui-button (:a :href (url-path req :dashboard-page) (t! req :nav_staff)))
      (if (.can-admin-roles nav)
          (:ui-button (:a :href (url-path req :admin-roles-page) (t! req :nav_staff)))
          (when-html (.can-admin-accounts nav)
            (:ui-button (:a :href (url-path req :admin-accounts-page) (t! req :nav_staff)))))))

(def-page cafe-login-page
    (req (nav CafeNavState) (flash :string) (loc-links (:list HreflangLink)))
  :capabilities (:runtime :i18n)
  (:doctype)
  (:html :lang (effective-locale req)
    (:head
      (:title (t! req :login_title))
      (cafe-page-head-base (get req :csp-nonce) loc-links
                           (PageBootstrapJson "auth" (effective-locale req) (.user nav) 0))
      (web:vite-script "assets/js/auth.js" :nonce (get req :csp-nonce)))
    (:body
      (cafe-navbar req "auth" False nav loc-links)
      (:main :id "main-content" :data-page "cafe-auth" :class "cafe-container"
        (:header :class "hero-compact"
          (:h1 (t! req :login_heading))
          (:p :class "muted mb-0" (t! req :auth_hero_desc)))

        (when-html (non-empty? flash)
          (:div :id "auth-flash" :class "status-msg show ok" :role "status" :aria-live "polite" flash))

        (if (non-empty? (.user nav))
            (:section :class "card"
              (:div :class "section-head"
                (:div
                  (:span :class "badge badge-ok" (t! req :auth_active_session_badge))
                  (:h2 (t! req :auth_signed_in_as :user (.user nav))))
                (:div :class "actions"
                  (:ui-button (:a :href (url-path req :pickup-page) :data-variant "solid"
                                (t! req :nav_orders)))
                  (account-staff-link req nav)
                  (:ui-button :id "auth-logout-btn" :data-agent-confirm (t! req :confirm_sign_out)
                    (:button :type "button" :data-variant "destructive" (t! req :btn_sign_out))))))
            (:section :class "card"
              (:ui-tabs :id "auth-tabs" :default-value "signin"
                (:ui-tabs-list :aria-label (t! req :auth_tabs_aria)
                  (:ui-tabs-tab :value "signin"
                    (:button :type "button" (t! req :auth_tab_signin)))
                  (:ui-tabs-tab :value "register"
                    (:button :type "button" (t! req :auth_tab_register))))

                (:ui-tabs-panel :value "signin" :class "auth-panel"
                  (:h2 (t! req :auth_signin_heading))
                  (:form :id "login-form" :class "form-stack"
                         :method "post" :action (mer:route-pattern :identity-login)
                    (:ui-field :name "username"
                      (:ui-field-label (t! req :auth_signin_username_label))
                      (:ui-input :id "login-username-wrap"
                        (:input :type "text" :name "username" :id "login-username"
                                :autocomplete "username"
                                :placeholder (t! req :auth_signin_username_placeholder)
                                :required True)))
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
                        (:button :type "submit" :data-variant "solid" (t! req :auth_tab_signin)))))
                  (:div :id "login-status" :class "status-msg" :role "status" :aria-live "polite"))

                (:ui-tabs-panel :value "register" :class "auth-panel" :hidden True
                  (:h2 (t! req :auth_register_heading))
                  (:p :class "muted" (t! req :auth_register_desc))
                  (:form :id "register-form" :class "form-stack"
                         :method "post" :action (mer:route-pattern :identity-register)
                    (:ui-field :name "username"
                      (:ui-field-label (t! req :auth_reg_username_label))
                      (:ui-input :id "reg-username-wrap"
                        (:input :type "text" :name "username" :id "reg-username"
                                :autocomplete "username"
                                :placeholder (t! req :auth_reg_username_placeholder)
                                :required True)))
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
                  (:div :id "register-status" :class "status-msg" :role "status" :aria-live "polite")))))

        (when-html (str-empty? (.user nav))
          (cafe-demo-accounts req)))
      (cafe-footer-block req nav))))

;;; 4. Styled Error Page (401 / 403 / 404) ------------------------------------

(def-page cafe-error-page
    (req (nav CafeNavState) (status-code :u16) (heading :string) (detail :string)
         (loc-links (:list HreflangLink)))
  :capabilities (:runtime :i18n)
  (:doctype)
  (:html :lang (effective-locale req)
    (:head
      (:title (cat (u64->string (into status-code)) " · " heading))
      (cafe-page-head-base (get req :csp-nonce) loc-links
                           (PageBootstrapJson "error" (effective-locale req) (.user nav) 0)))
    (:body
      (cafe-navbar req "error" False nav loc-links)
      (:main :id "main-content" :data-page "cafe-error" :class "cafe-container"
        (:section :class "card"
          (:h1 (cat (u64->string (into status-code)) " · " heading))
          (:p :class "muted" detail)
          (:div :class "actions mt-2"
            (when-html (or (== status-code 401) (== status-code 403))
              (:ui-button (:a :href (url-path req :login-page) :data-variant "solid" (t! req :nav_login))))
            (:ui-button (:a :href (url-path req :home) (t! req :nav_home)))))))
      (cafe-footer-block req nav)))
