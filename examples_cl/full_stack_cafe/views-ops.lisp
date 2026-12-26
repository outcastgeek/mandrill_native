;;;; examples_cl/full_stack_cafe/views-ops.lisp
;;;;
;;;; Customer order history, pickup status board, barista counter, and RBAC admin pages.
;;;; All visible copy is localized through `t!`; all shared chrome is permission-aware.

(cl:in-package #:full-stack-cafe)

(def-html order-status-text ((req (MerRequest :ctx)) (status :string))
  :capabilities (:i18n)
  (match status
    ("placed"    (t! req :status_placed))
    ("preparing" (t! req :status_preparing))
    ("ready"     (t! req :status_ready))
    ("collected" (t! req :status_collected))
    ("cancelled" (t! req :status_cancelled))
    (_           status)))

;;; Customer Orders Page (`GET /{lang}/pickup`) --------------------------------

(def-html pickup-order-card
    ((req (MerRequest :ctx)) (ord PickupOrderRow) (drinks (:list MenuItemRow))
     (show-actions? :bool) (can-cancel? :bool) (can-collect? :bool) (extra-cls :string))
  :capabilities (:i18n)
  (:li :class (if (non-empty? extra-cls) (cat "order-card " extra-cls) "order-card")
       :data-order-id (i64->string (.id ord))
    (:div :class "order-head"
      (:div :class "actions"
        (:span :class "badge" (cat "#" (i64->string (.id ord))))
        (:strong (cat (menu-item-display-name drinks (.item-slug ord))
                      " ×" (i64->string (.quantity ord))))
        (:span :class "price-pill" (price-text req (.total-price-cents ord))))
      (:span :class (cat "status-pill status-" (.status ord))
        (order-status-text req (.status ord))))
    (:p :class "muted"
      (order-specs-text req ord)
      (when-html (non-empty? (.note ord))
        " · " (.note ord)))
    (:ui-progress :value (i64->string (order-progress-percent (.status ord)))
      (:ui-progress-label (t! req :pickup_order_status_label :id (.id ord)))
      (:ui-progress-value)
      (:ui-progress-track (:ui-progress-indicator)))
    (when-html (and show-actions?
                    (or (and can-collect? (== (.status ord) "ready"))
                        (and can-cancel?  (== (.status ord) "placed"))))
      (:div :class "actions mt-2"
        (when-html (and can-collect? (== (.status ord) "ready"))
          (:ui-button :data-collect-order-id (i64->string (.id ord))
            (:button :type "button" :data-variant "solid"
              (t! req :pickup_mark_collected_btn :id (.id ord)))))
        (when-html (and can-cancel? (== (.status ord) "placed"))
          (:ui-button :data-cancel-order-id (i64->string (.id ord))
                      :data-cancel-order-label (cat "#" (i64->string (.id ord)) " ("
                                                    (menu-item-display-name drinks (.item-slug ord)) ")")
                      :data-agent-confirm (t! req :pickup_cancel_order_confirm :id (.id ord))
            (:button :type "button" :data-variant "destructive"
              (t! req :pickup_cancel_order_btn :id (.id ord)))))))))

(def-html pickup-orders-body-fragment
    ((req (MerRequest :ctx)) (drinks (:list MenuItemRow)) (orders (:list PickupOrderRow))
     (can-cancel? :bool) (can-collect? :bool))
  :capabilities (:runtime :i18n)
  (:div :id "pickup-orders-body"
    (if (== (count orders) 0)
        (:div :class "empty-state"
          (:p :class "muted" (t! req :pickup_empty))
          (:div :class "actions"
            (:ui-button
              (:a :href (url-path req :menu) :data-variant "solid" (t! req :pickup_empty_cta)))))
        (:ul :id "orders-list" :class "order-list"
          (each (ord orders)
            (pickup-order-card req ord drinks True can-cancel? can-collect? ""))))))

(def-page cafe-pickup-page
    (req (username :string) (drinks (:list MenuItemRow)) (orders (:list PickupOrderRow))
         (open-count :i64) (can-place? :bool) (can-collect? :bool) (can-cancel? :bool)
         (nav CafeNavState) (loc-links (:list HreflangLink)) (stream-href :string) (flash :string))
  :capabilities (:runtime :i18n)
  (:doctype)
  (:html :lang (effective-locale req)
    (:head
      (:title (t! req :pickup_title))
      (cafe-page-head-base (get req :csp-nonce) loc-links
                           (PageBootstrapJson "pickup" (effective-locale req) username (count-i64 orders)))
      (web:vite-script "assets/js/pickup.js" :nonce (get req :csp-nonce)))
    (:body :data-pickup-orders-stream (url-path req :pickup-orders-stream)
           :data-pickup-retry-ms (u64->string cafe-sse-retry-ms)
      (cafe-navbar req "pickup" False nav loc-links)
      (:main :id "main-content" :data-page "pickup-page" :class "cafe-container"
        (:header :class "hero-compact"
          (:div :class "section-head mb-0"
            (:div
              (:div :class "badge-row"
                (:span :class "badge badge-ok" (t! req :auth_signed_in_as :user username))
                (:span :class "badge" :id "pickup-live-status" :role "status" :aria-live "polite"
                  (t! req :client_live_connecting)))
              (:h1 (t! req :pickup_heading))
              (:p :class "muted mb-0" (t! req :pickup_header_desc)))
            (:div :class "actions"
              (when-html can-place?
                (:ui-button
                  (:a :href (url-path req :menu) :data-variant "solid" (t! req :home_cta_menu))))
              (:ui-button
                (:a :href stream-href (t! req :pickup_stream_link)))
              (:ui-button :id "pickup-logout-btn" :data-agent-confirm (t! req :confirm_sign_out)
                (:button :type "button" :data-variant "destructive" (t! req :btn_sign_out))))))

        (when-html (non-empty? flash)
          (:div :id "pickup-flash" :class "status-msg show ok" :role "status" :aria-live "polite" flash))

        (:div :class "mb-4"
          (cafe-queue-status req open-count))

        (when-html (not can-place?)
          (:p :class "callout muted" (t! req :pickup_readonly_notice)))

        (:section :id "pickup-orders" :class "card" :tabindex "-1" :aria-label (t! req :pickup_heading)
          (pickup-orders-body-fragment req drinks orders can-cancel? can-collect?)
          (:ui-alert-dialog :id "cancel-order-dialog" :aria-label (t! req :pickup_cancel_dialog_aria)
            (:ui-alert-dialog-backdrop :hidden True)
            (:ui-alert-dialog-content :hidden True
              (:ui-alert-dialog-title (t! req :pickup_cancel_dialog_title))
              (:ui-alert-dialog-description :id "cancel-order-description"
                (t! req :pickup_cancel_dialog_desc))
              (:div :class "actions mt-2"
                (:ui-alert-dialog-close (:button :type "button" (t! req :pickup_keep_order_btn)))
                (:ui-alert-dialog-close :value "confirm"
                  (:button :type "button" :data-variant "destructive" (t! req :pickup_cancel_confirm_btn))))))))

      (cafe-footer-block req nav))))

;;; Pickup Board Stream (`GET /{lang}/pickup/stream`) -------------------------

(def-html pickup-stream-head
    ((req (MerRequest :ctx)) (username :string) (loc-links (:list HreflangLink)))
  :capabilities (:runtime :i18n)
  (:head
    (:title (t! req :pickup_stream_title))
    (cafe-page-head-base (get req :csp-nonce) loc-links
                         (PageBootstrapJson "pickup_stream" (effective-locale req) username 0))
    (web:vite-script "assets/js/pickup_stream.js" :nonce (get req :csp-nonce))))

(def-html pickup-stream-hero ((req (MerRequest :ctx)) (username :string))
  :capabilities (:runtime :i18n)
  (:header :id "pickup-stream-shell" :class "hero-compact"
    (:div :class "section-head mb-0"
      (:div
        (:div :class "badge-row"
          (:span :class "badge badge-ok" (t! req :auth_signed_in_as :user username))
          (:span :class "badge" :id "pickup-board-live-status" :role "status" :aria-live "polite"
            (t! req :client_live_connecting)))
        (:h1 (t! req :pickup_stream_title))
        (:p :class "muted mb-0" (t! req :stream_header_desc)))
      (:ui-button
        (:a :href (url-path req :pickup-page) (t! req :stream_back_btn))))))

(def-html pickup-stream-orders-slot
    ((req (MerRequest :ctx)) (orders (:list PickupOrderRow)) (drinks (:list MenuItemRow)))
  :capabilities (:i18n)
  (:section :id "pickup-stream-orders" :class "card"
    (:h2 (t! req :stream_orders_heading))
    (if (== (count orders) 0)
        (:p :class "muted empty" (t! req :pickup_empty))
        (:ul :id "stream-orders-list" :class "order-list"
          (each (ord orders)
            (pickup-order-card req ord drinks False False False "stream-order-row"))))))

(def-html pickup-stream-specials-slot ((req (MerRequest :ctx)) (drinks (:list MenuItemRow)))
  :capabilities (:i18n)
  (:section :id "pickup-stream-specials" :class "card"
    (:h2 (t! req :stream_specials_heading))
    (:ul :class "order-list compact-list"
      (each (d drinks)
        (:li :class "order-row"
          (:strong (.name d))
          (:span :class "price-pill" (price-text req (.price-cents d))))))))

(def-html pickup-stream-barista-slot ((req (MerRequest :ctx)) (open-count :i64))
  :capabilities (:i18n)
  (:section :id "pickup-stream-barista" :class "card"
    (:h2 (t! req :stream_barista_heading))
    (:div :class "stat-value" (i64->string open-count))
    (:p :class "muted mb-0"
      (if (== open-count 1)
          (t! req :stream_barista_one :count open-count)
          (t! req :stream_barista_other :count open-count)))))

(def-html pickup-stream-tail-block ((req (MerRequest :ctx)) (nav CafeNavState))
  :capabilities (:runtime :i18n)
  (cafe-footer-block req nav))

(def-fn build-pickup-stream-doc
    (:constraints ((HasRuntime :r) (HasI18n :r) (HasHtml :r))
     (req (MerRequest :ctx)) (username :string) (nav CafeNavState)
     (loc-links (:list HreflangLink))
     (orders (:list PickupOrderRow)) (drinks (:list MenuItemRow)) (open-count :i64)
     -> (html:SuspenseDocument :r))
  "Declarative balanced HTML5 DSD Suspense document for `/{lang}/pickup/stream`."
  (html-suspense
    (:doctype)
    (:html :lang (effective-locale req)
      (pickup-stream-head req username loc-links)
      (:body :data-pickup-board-stream (url-path req :pickup-board-stream)
             :data-pickup-retry-ms (u64->string cafe-sse-retry-ms)
        (cafe-navbar req "pickup" False nav loc-links)
        (:div :class "cafe-container"
          (pickup-stream-hero req username)
          (:main :id "main-content" :data-page "pickup-stream" :class "suspense-host"
            (:template :shadowrootmode "open"
              (web:vite-stylesheet "assets/styles/cafe.css")
              (:div :class "suspense-grid"
                (:slot :name "active-orders"
                  (:section :class "card skeleton-card"
                    (:h2 (t! req :stream_skel_orders_heading))
                    (:p :class "muted" (t! req :stream_skel_orders_desc))
                    (:ui-progress
                      (:ui-progress-label (t! req :stream_skel_progress_label))
                      (:ui-progress-track (:ui-progress-indicator)))))
                (:slot :name "menu-specials"
                  (:section :class "card skeleton-card"
                    (:h2 (t! req :stream_skel_specials_heading))
                    (:p :class "muted" (t! req :stream_skel_specials_desc))
                    (:ui-progress
                      (:ui-progress-label (t! req :stream_skel_progress_label))
                      (:ui-progress-track (:ui-progress-indicator)))))
                (:slot :name "barista-queue"
                  (:section :class "card skeleton-card"
                    (:h2 (t! req :stream_skel_barista_heading))
                    (:p :class "muted" (t! req :stream_skel_barista_desc))
                    (:ui-progress
                      (:ui-progress-label (t! req :stream_skel_progress_label))
                      (:ui-progress-track (:ui-progress-indicator)))))))
            (:suspense-slots
              (:slot "active-orders" (pickup-stream-orders-slot req orders drinks))
              (:slot "menu-specials" (pickup-stream-specials-slot req drinks))
              (:slot "barista-queue" (pickup-stream-barista-slot req open-count))))
          (pickup-stream-tail-block req nav))))))

;;; Barista Counter (`GET /{lang}/dashboard`) ----------------------------------

(def-html barista-open-count-fragment ((req (MerRequest :ctx)) (count :i64))
  :capabilities (:i18n)
  (:span :id "barista-open-count"
    (if (== count 1)
        (t! req :barista_open_orders_one :count count)
        (t! req :barista_open_orders_other :count count))))

(def-html barista-order-card
    ((req (MerRequest :ctx)) (ord PickupOrderRow) (drinks (:list MenuItemRow)))
  :capabilities (:i18n)
  (:article :class "order-card" :data-order-id (i64->string (.id ord))
    (:div :class "order-head"
      (:strong (cat "#" (i64->string (.id ord)) " · "
                    (menu-item-display-name drinks (.item-slug ord))
                    " ×" (i64->string (.quantity ord))))
      (:span :class (cat "status-pill status-" (.status ord))
        (order-status-text req (.status ord))))
    (:p :class "muted"
      (.username ord) " · "
      (order-specs-text req ord)
      " · " (price-text req (.total-price-cents ord))
      (when-html (non-empty? (.note ord))
        " · " (.note ord)))
    (:ui-progress :value (i64->string (order-progress-percent (.status ord)))
      (:ui-progress-label (t! req :barista_order_progress :id (.id ord)))
      (:ui-progress-value)
      (:ui-progress-track (:ui-progress-indicator)))
    (when-html (or (== (.status ord) "placed") (== (.status ord) "preparing"))
      (:div :class "actions mt-2"
        (if (== (.status ord) "placed")
            (:ui-button :data-advance-order-id (i64->string (.id ord))
                        :data-agent-confirm (t! req :barista_start_preparing_confirm :id (.id ord))
              (:button :type "button" :data-variant "solid"
                (t! req :barista_start_preparing :id (.id ord))))
            (:ui-button :data-advance-order-id (i64->string (.id ord))
                        :data-agent-confirm (t! req :barista_mark_ready_confirm :id (.id ord))
              (:button :type "button" :data-variant "solid"
                (t! req :barista_mark_ready :id (.id ord)))))))))

(def-html barista-queue-list-fragment
    ((req (MerRequest :ctx)) (orders (:list PickupOrderRow)) (drinks (:list MenuItemRow)))
  :capabilities (:i18n)
  (:div :id "barista-queue-list" :class "order-list"
    (if (== (count orders) 0)
        (:p :class "muted" (t! req :barista_queue_empty))
        (each (ord orders)
          (barista-order-card req ord drinks)))))

(def-html barista-collected-count-fragment ((req (MerRequest :ctx)) (count :i64))
  :capabilities (:i18n)
  (:span :class "muted" :id "barista-collected-count"
    (t! req :barista_collected_count :count count)))

(def-page cafe-dashboard-page
    (req (username :string) (active-orders (:list PickupOrderRow)) (drinks (:list MenuItemRow))
         (orders-collected :i64) (nav CafeNavState) (loc-links (:list HreflangLink)))
  :capabilities (:runtime :i18n)
  (:doctype)
  (:html :lang (effective-locale req)
    (:head
      (:title (t! req :dashboard_title))
      (cafe-page-head-base (get req :csp-nonce) loc-links
                           (PageBootstrapJson "dashboard" (effective-locale req) username (count-i64 active-orders)))
      (web:vite-script "assets/js/dashboard.js" :nonce (get req :csp-nonce)))
    (:body :data-dashboard-stream (mer:route-pattern :dashboard-stream)
           :data-dashboard-retry-ms (u64->string cafe-sse-retry-ms)
      (cafe-navbar req "dashboard" False nav loc-links)
      (:main :id "main-content" :data-page "operator-dashboard" :class "cafe-container"
        (:header :class "hero-compact"
          (:div :class "section-head mb-0"
            (:div
              (:span :class "badge badge-ok" (t! req :dashboard_operator_badge :user username))
              (:h1 (t! req :dashboard_heading))
              (:p :class "muted mb-0" (t! req :dashboard_desc)))
            (:div :class "actions"
              (:ui-button :id "dash-logout-btn" :data-agent-confirm (t! req :dashboard_sign_out_confirm)
                (:button :type "button" :data-variant "destructive" (t! req :btn_sign_out))))))

        (:div :class "dashboard-summary"
          (:span :class "badge badge-ok" :id "dash-live-status" :role "status" :aria-live "polite"
            (t! req :client_live_connecting))
          (barista-collected-count-fragment req orders-collected))

        (:section :id "barista-queue" :class "card"
          (:div :class "section-head"
            (:div
              (:h2 (t! req :barista_queue_title))
              (barista-open-count-fragment req (count-i64 active-orders))
              (:p :class "muted mb-0" (t! req :barista_queue_desc)))
            (:ui-button :id "barista-refresh-btn"
              (:button :type "button" (t! req :barista_refresh_btn))))
          (:div :id "barista-queue-status" :class "status-msg" :role "status" :aria-live "polite")
          (barista-queue-list-fragment req active-orders drinks)))

      (cafe-footer-block req nav))))

;;; RBAC Admin Shared Permission Select ---------------------------------------

(def-html admin-permission-select ((req (MerRequest :ctx)))
  :capabilities (:i18n)
  (:ui-select :name "claim_value" :required True :placeholder (t! req :admin_select_permission)
    (:ui-select-trigger (:button :type "button" (:ui-select-value)))
    (:ui-select-content
      (each (opt %cafe-permission-options)
        (:ui-select-item :value (.value opt)
          (admin-permission-label req (.key opt)))))))

;;; 7. RBAC Admin Roles Page (`GET /{lang}/admin/roles`) ----------------------

(eff:def-enum %AdminRoleAction (:sql cl:nil :html cl:nil :json cl:nil)
  (AraRename      :rename)
  (AraAddClaim    :add-claim)
  (AraRemoveClaim :remove-claim)
  (AraDelete      :delete))

(eff:def-const %admin-role-actions (:list %AdminRoleAction)
  (make-list AraAddClaim AraRemoveClaim))

(eff:def-const %admin-role-settings-actions (:list %AdminRoleAction)
  (make-list AraRename AraDelete))

(def-html %emit-admin-role-action
    ((req (MerRequest :ctx)) (r id:IdentityRoleRecord) (act %AdminRoleAction))
  :capabilities (:runtime :i18n :identity)
  (:section :class "admin-action-panel"
    (match act
      ((AraRename)
       (:h3 (t! req :admin_rename_role_heading))
       (:p :class "muted" (t! req :admin_rename_role_desc))
       (:form :id (cat "admin-rename-role-form-" (id:role-record-id r))
              :method "post" :action (mer:route-pattern :admin-roles-rename)
              :csrf-req req :class "form-stack"
         (:input :type "hidden" :name "role_id" :value (id:role-record-id r))
         (:input :type "hidden" :name "concurrency_stamp" :value (id:role-record-stamp r))
         (:ui-field :name "new_name"
           (:ui-field-label (t! req :admin_field_new_role_name))
           (:ui-input (:input :type "text" :name "new_name" :required True)))
         (:ui-field :name "password"
           (:ui-field-label (t! req :admin_field_stepup_password))
           (:ui-password-input :name "password" :required True
             (:input :type "password" :autocomplete "current-password")))
         (:ui-button (:button :type "submit" :data-variant "solid" (t! req :admin_rename_role_btn)))))
      ((AraAddClaim)
       (:h3 (t! req :admin_role_claims_heading))
       (:p :class "muted" (t! req :admin_role_claims_desc))
       (:form :id (cat "admin-add-role-claim-form-" (id:role-record-id r))
              :method "post" :action (mer:route-pattern :admin-roles-claims-add)
              :csrf-req req :class "form-stack"
         (:input :type "hidden" :name "role_id" :value (id:role-record-id r))
         (:input :type "hidden" :name "concurrency_stamp" :value (id:role-record-stamp r))
         (:input :type "hidden" :name "claim_type" :value "permission")
         (:ui-field :name "claim_value"
           (:ui-field-label (t! req :admin_field_permission))
           (admin-permission-select req))
         (:ui-button (:button :type "submit" :data-variant "solid" (t! req :admin_add_claim_btn)))))
      ((AraRemoveClaim)
       (:h3 (t! req :admin_remove_claim_btn))
       (:form :id (cat "admin-remove-role-claim-form-" (id:role-record-id r))
              :method "post" :action (mer:route-pattern :admin-roles-claims-remove)
              :csrf-req req :class "form-stack"
         (:input :type "hidden" :name "role_id" :value (id:role-record-id r))
         (:input :type "hidden" :name "concurrency_stamp" :value (id:role-record-stamp r))
         (:input :type "hidden" :name "claim_type" :value "permission")
         (:ui-field :name "claim_value"
           (:ui-field-label (t! req :admin_field_permission))
           (admin-permission-select req))
         (:ui-button (:button :type "submit" :data-variant "destructive" (t! req :admin_remove_claim_btn)))))
      ((AraDelete)
       (:h3 (t! req :admin_delete_role_heading))
       (:p :class "muted" (t! req :admin_delete_role_desc))
       (:form :id (cat "admin-delete-role-form-" (id:role-record-id r))
              :method "post" :action (mer:route-pattern :admin-roles-delete)
              :csrf-req req :class "form-stack"
         (:input :type "hidden" :name "role_id" :value (id:role-record-id r))
         (:input :type "hidden" :name "concurrency_stamp" :value (id:role-record-stamp r))
         (:ui-field :name "password"
           (:ui-field-label (t! req :admin_field_stepup_password))
           (:ui-password-input :name "password" :required True
             (:input :type "password" :autocomplete "current-password")))
         (:ui-button (:button :type "submit" :data-variant "destructive" (t! req :admin_delete_role_btn))))))))

(def-html admin-role-card
    ((req (MerRequest :ctx)) (r id:IdentityRoleRecord))
  :capabilities (:runtime :i18n :identity)
  (:article :class "order-card admin-card"
    (:div :class "order-head"
      (:strong (id:role-record-name r)))
    (:div :class "admin-action-grid"
      (each (act %admin-role-actions)
        (%emit-admin-role-action req r act)))
    (:details :class "advanced-details mt-2"
      (:summary (t! req :admin_role_settings_summary))
      (:div :class "admin-action-grid"
        (each (act %admin-role-settings-actions)
          (%emit-admin-role-action req r act))))))

(def-page cafe-admin-roles-page
    (req (username :string) (roles (:list id:IdentityRoleRecord))
         (flash :string) (nav CafeNavState) (loc-links (:list HreflangLink)))
  :capabilities (:runtime :i18n :identity)
  (:doctype)
  (:html :lang (effective-locale req)
    (:head
      (:title (t! req :admin_roles_title))
      (cafe-page-head-base (get req :csp-nonce) loc-links
                           (PageBootstrapJson "admin_roles" (effective-locale req) username (count-i64 roles)))
      (web:vite-script "assets/js/admin.js" :nonce (get req :csp-nonce)))
    (:body
      (cafe-navbar req "admin_roles" False nav loc-links)
      (:main :id "main-content" :data-page "admin-roles-page" :class "cafe-container"
        (:header :class "hero-compact"
          (:div :class "section-head mb-0"
            (:div
              (:span :class "badge badge-ok" (t! req :admin_badge :user username))
              (:h1 (t! req :admin_roles_heading))
              (:p :class "muted mb-0" (t! req :admin_roles_desc)))
            (:div :class "actions"
              (when-html (.can-admin-accounts nav)
                (:ui-button
                  (:a :href (url-path req :admin-accounts-page) :data-variant "solid"
                    (t! req :admin_nav_accounts_btn)))))))

        (when-html (non-empty? flash)
          (:div :id "admin-flash" :class "status-msg show ok" :role "status" :aria-live "polite" flash))

        (:section :id "admin-roles-create" :class "card"
          (:h2 (t! req :admin_create_role_heading))
          (:p :class "muted" (t! req :admin_create_role_desc))
          (:form :id "admin-create-role-form" :method "post" :csrf-req req
                 :action (mer:route-pattern :admin-roles) :class "form-stack"
            (:ui-field :name "name"
              (:ui-field-label (t! req :admin_field_role_name))
              (:ui-input (:input :type "text" :name "name"
                                 :placeholder (t! req :admin_placeholder_role_name) :required True)))
            (:ui-field :name "password"
              (:ui-field-label (t! req :admin_field_stepup_password))
              (:ui-password-input :name "password" :required True
                (:input :type "password" :autocomplete "current-password"
                        :placeholder (t! req :admin_placeholder_stepup_password))))
            (:ui-button :id "admin-create-role-btn"
              (:button :type "submit" :data-variant "solid" (t! req :admin_create_role_btn)))))

        (:section :id "admin-roles-list" :class "card"
          (:div :class "section-head"
            (:h2 (t! req :admin_roles_list_heading))
            (:span :class "badge" (i64->string (count-i64 roles))))
          (if (== (count roles) 0)
              (:p :class "muted" (t! req :admin_roles_empty))
              (:div :class "order-list"
                (each (r roles)
                  (admin-role-card req r))))))

      (cafe-footer-block req nav))))

;;; 8. RBAC Admin Accounts Page (`GET /{lang}/admin/accounts`) ----------------

(def-html admin-role-select
    ((req (MerRequest :ctx)) (roles (:list id:IdentityRoleRecord)))
  :capabilities (:i18n)
  (:ui-select :name "role_name" :required True :placeholder (t! req :admin_select_role)
    (:ui-select-trigger (:button :type "button" (:ui-select-value)))
    (:ui-select-content
      (each (r roles)
        (:ui-select-item :value (id:role-record-name r) (id:role-record-name r))))))

(eff:def-enum %AdminAccountAction (:sql cl:nil :html cl:nil :json cl:nil)
  (AaaAssignRole  :assign-role)
  (AaaRevokeRole  :revoke-role)
  (AaaAddClaim    :add-claim)
  (AaaRemoveClaim :remove-claim))

(eff:def-const %admin-account-actions (:list %AdminAccountAction)
  (make-list AaaAssignRole AaaRevokeRole AaaAddClaim AaaRemoveClaim))

(def-html %emit-admin-account-action
    ((req (MerRequest :ctx)) (acct id:IdentityAccountRecord)
     (roles (:list id:IdentityRoleRecord)) (act %AdminAccountAction))
  :capabilities (:runtime :i18n :identity)
  (:section :class "admin-action-panel"
    (match act
      ((AaaAssignRole)
       (:h3 (t! req :admin_assign_role_btn))
       (:form :id (cat "admin-assign-role-form-" (id:account-record-id acct))
              :method "post" :action (mer:route-pattern :admin-accounts-roles-assign)
              :csrf-req req :class "form-stack"
         (:input :type "hidden" :name "user_id" :value (id:account-record-id acct))
         (:ui-field :name "role_name"
           (:ui-field-label (t! req :admin_select_role))
           (admin-role-select req roles))
         (:ui-button (:button :type "submit" :data-variant "solid" (t! req :admin_assign_role_btn)))))
      ((AaaRevokeRole)
       (:h3 (t! req :admin_revoke_role_btn))
       (:form :id (cat "admin-revoke-role-form-" (id:account-record-id acct))
              :method "post" :action (mer:route-pattern :admin-accounts-roles-revoke)
              :csrf-req req :class "form-stack"
         (:input :type "hidden" :name "user_id" :value (id:account-record-id acct))
         (:ui-field :name "role_name"
           (:ui-field-label (t! req :admin_select_role))
           (admin-role-select req roles))
         (:ui-button (:button :type "submit" :data-variant "destructive" (t! req :admin_revoke_role_btn)))))
      ((AaaAddClaim)
       (:h3 (t! req :admin_account_claims_heading))
       (:p :class "muted" (t! req :admin_account_claims_desc))
       (:form :id (cat "admin-add-account-claim-form-" (id:account-record-id acct))
              :method "post" :action (mer:route-pattern :admin-accounts-claims-add)
              :csrf-req req :class "form-stack"
         (:input :type "hidden" :name "user_id" :value (id:account-record-id acct))
         (:input :type "hidden" :name "claim_type" :value "permission")
         (:ui-field :name "claim_value"
           (:ui-field-label (t! req :admin_field_permission))
           (admin-permission-select req))
         (:ui-button (:button :type "submit" :data-variant "solid" (t! req :admin_add_claim_btn)))))
      ((AaaRemoveClaim)
       (:h3 (t! req :admin_remove_claim_btn))
       (:form :id (cat "admin-remove-account-claim-form-" (id:account-record-id acct))
              :method "post" :action (mer:route-pattern :admin-accounts-claims-remove)
              :csrf-req req :class "form-stack"
         (:input :type "hidden" :name "user_id" :value (id:account-record-id acct))
         (:input :type "hidden" :name "claim_type" :value "permission")
         (:ui-field :name "claim_value"
           (:ui-field-label (t! req :admin_field_permission))
           (admin-permission-select req))
         (:ui-button (:button :type "submit" :data-variant "destructive" (t! req :admin_remove_claim_btn))))))))

(def-html admin-account-card
    ((req (MerRequest :ctx)) (acct id:IdentityAccountRecord) (roles (:list id:IdentityRoleRecord)))
  :capabilities (:runtime :i18n :identity)
  (:article :class "order-card admin-card"
    (:div :class "order-head"
      (:strong (id:account-record-username acct))
      (if (id:account-record-locked-out? acct)
          (:span :class "badge badge-warn" (t! req :admin_account_locked_badge))
          (:span :class "badge badge-ok" (t! req :admin_account_active_badge))))
    (:div :class "admin-action-grid"
      (each (act %admin-account-actions)
        (%emit-admin-account-action req acct roles act)))))

(def-page cafe-admin-accounts-page
    (req (username :string) (accounts (:list id:IdentityAccountRecord))
         (roles (:list id:IdentityRoleRecord)) (flash :string)
         (nav CafeNavState) (loc-links (:list HreflangLink)))
  :capabilities (:runtime :i18n :identity)
  (:doctype)
  (:html :lang (effective-locale req)
    (:head
      (:title (t! req :admin_accounts_title))
      (cafe-page-head-base (get req :csp-nonce) loc-links
                           (PageBootstrapJson "admin_accounts" (effective-locale req) username (count-i64 accounts)))
      (web:vite-script "assets/js/admin.js" :nonce (get req :csp-nonce)))
    (:body
      (cafe-navbar req "admin_accounts" False nav loc-links)
      (:main :id "main-content" :data-page "admin-accounts-page" :class "cafe-container"
        (:header :class "hero-compact"
          (:div :class "section-head mb-0"
            (:div
              (:span :class "badge badge-ok" (t! req :admin_badge :user username))
              (:h1 (t! req :admin_accounts_heading))
              (:p :class "muted mb-0" (t! req :admin_accounts_desc)))
            (:div :class "actions"
              (when-html (.can-admin-roles nav)
                (:ui-button
                  (:a :href (url-path req :admin-roles-page) :data-variant "solid"
                    (t! req :admin_nav_roles_btn)))))))

        (when-html (non-empty? flash)
          (:div :id "admin-flash" :class "status-msg show ok" :role "status" :aria-live "polite" flash))

        (:section :id "admin-accounts-list" :class "card"
          (:div :class "section-head"
            (:h2 (t! req :admin_accounts_list_heading))
            (:span :class "badge" (i64->string (count-i64 accounts))))
          (if (== (count accounts) 0)
              (:p :class "muted" (t! req :admin_accounts_empty))
              (:div :class "order-list"
                (each (acct accounts)
                  (admin-account-card req acct roles))))))

      (cafe-footer-block req nav))))
