;;;; examples_cl/full_stack_cafe/views-ops.lisp
;;;;
;;;; Customer Pickup, Live SQL DSD Suspense Stream, Operator Telemetry Dashboard,
;;;; and Live `identity_rs` RBAC Admin Pages (100% 1:1 DOM Parity, zero manual i18n
;;;; attribute loaders, zero manual `:lang` threading).

(cl:in-package #:full-stack-cafe)

;;; 4. Pickup Counter Page (`GET /{lang}/pickup`) -----------------------------

(def-fn %first-drink-slug ((drinks (:list MenuItemRow)) -> :string)
  (match drinks
    ((Cons first-d _) (.slug first-d))
    ((Nil)            "espresso")))

(def-html pickup-order-card
    ((req (MerRequest :ctx)) (ord PickupOrderRow) (show-actions? :bool) (extra-cls :string))
  :capabilities (:i18n)
  (:li :class (if (non-empty? extra-cls) (cat "order-card " extra-cls) "order-card")
    (:div :class "order-head"
      (:div :class "actions"
        (:span :class "badge" (cat "#" (i64->string (.id ord))))
        (:strong (cat (.item-slug ord) " x" (i64->string (.quantity ord))))
        (:span :class "price-pill" (format-cents-usd (.total-price-cents ord))))
      (:span :class (cat "status-pill status-" (.status ord)) (.status ord)))
    (:p :class "muted"
      (order-summary-specs (.size ord) (.temperature ord) (.milk ord) (order-extra-shot? ord) (.quantity ord))
      (when-html (non-empty? (.note ord))
        (cat " · " (.note ord))))
    (:ui-progress :value (i64->string (order-progress-percent (.status ord)))
      (:ui-progress-label (t! req :pickup_order_status_label :id (.id ord)))
      (:ui-progress-value)
      (:ui-progress-track (:ui-progress-indicator)))
    (when-html (and show-actions? (or (== (.status ord) "ready") (== (.status ord) "placed")))
      (:div :class "actions mt-2"
        (when-html (== (.status ord) "ready")
          (:ui-button :data-collect-order-id (i64->string (.id ord))
            (:button :type "button" :data-variant "solid"
              (t! req :pickup_mark_collected_btn :id (.id ord)))))
        (when-html (== (.status ord) "placed")
          (:ui-button :data-cancel-order-id (i64->string (.id ord))
                      :data-cancel-order-label (cat "#" (i64->string (.id ord)) " (" (.item-slug ord) ")")
                      :data-agent-confirm (t! req :pickup_cancel_order_confirm :id (.id ord))
            (:button :type "button" :data-variant "destructive"
              (t! req :pickup_cancel_order_btn :id (.id ord)))))))))

(def-page cafe-pickup-page
    (req (username :string) (drinks (:list MenuItemRow)) (orders (:list PickupOrderRow))
         (loc-links (:list HreflangLink)) (stream-href :string))
  :capabilities (:runtime :i18n)
  (:html :lang (effective-locale req)
    (:head
      (:title (t! req :pickup_title))
      (cafe-page-head-base (req-csp-nonce req) loc-links
                           (PageBootstrapJson "pickup" (effective-locale req) username (count-i64 orders)))
      (cafe-menu-json-script (menu-items->catalog-json drinks (effective-locale req)) (req-csp-nonce req))
      (web:vite-script "assets/js/pickup.js" :nonce (req-csp-nonce req)))
    (:body
      (cafe-navbar req "pickup" False loc-links)
      (:main :id "pickup-page" :class "cafe-container"
        (:header :class "hero-compact"
          (:div :class "section-head mb-0"
            (:div
              (:span :class "badge badge-ok" (t! req :pickup_signed_in_badge :user username))
              (:h1 (t! req :pickup_heading :user username))
              (:p :class "muted mb-0" (t! req :pickup_header_desc)))
            (:div :class "actions"
              (:ui-button
                (:a :href stream-href
                  (t! req :pickup_stream_link :path stream-href)))
              (:ui-button :id "pickup-logout-btn" :data-agent-confirm (t! req :confirm_sign_out)
                (:button :type "button" :data-variant "destructive" (t! req :btn_sign_out))))))

        (:section :class "card"
          (:h2 (t! req :pickup_form_heading))
          (:p :class "muted" (t! req :pickup_form_desc
                                 :orders_path  (mer:route-pattern :orders)
                                 :collect_path (mer:route-pattern :pickup-collect)))
          (:ui-tabs :id "pickup-form-tabs" :default-value "order"
            (:ui-tabs-list :aria-label (t! req :pickup_modes_aria)
              (:ui-tabs-tab :value "order"   (t! req :pickup_tab_order))
              (:ui-tabs-tab :value "collect" (t! req :pickup_tab_collect)))

            (:ui-tabs-panel :value "order"
              (:form :id "place-order-form" :class "form-stack"
                (:div :class "grid-2"
                  (:ui-field
                    (:ui-field-label (t! req :pickup_field_drink))
                    (:ui-select :id "pickup-order-item" :default-value (%first-drink-slug drinks)
                      (:ui-select-trigger (:button :type "button" (:ui-select-value)))
                      (:ui-select-content :hidden True
                        (each (d drinks)
                          (:ui-select-item :value (.slug d)
                            (cat (drink-name-for-locale d (effective-locale req)) " (" (format-cents-usd (.price-cents d)) ")"))))))
                  (:ui-field
                    (:ui-field-label (t! req :pickup_field_cup_size))
                    (:ui-segmented-control :id "pickup-order-size" :default-value "medium"
                      (:ui-segmented-control-indicator)
                      (:ui-segmented-control-item :value "small"  (t! req :size_small))
                      (:ui-segmented-control-item :value "medium" (t! req :size_medium))
                      (:ui-segmented-control-item :value "large"  (t! req :size_large)))))
                (:div :class "grid-2"
                  (:ui-field
                    (:ui-field-label (t! req :field_temperature))
                    (:ui-radio-group :id "pickup-order-temp" :default-value "hot" :class "radio-row"
                      (:label :class "radio-label" (:ui-radio :value "hot"  (:ui-radio-indicator)) (t! req :temp_hot))
                      (:label :class "radio-label" (:ui-radio :value "iced" (:ui-radio-indicator)) (t! req :temp_iced))))
                  (:ui-field
                    (:ui-field-label (t! req :pickup_field_milk))
                    (:ui-select :id "pickup-order-milk" :default-value "whole"
                      (:ui-select-trigger (:button :type "button" (:ui-select-value)))
                      (:ui-select-content :hidden True
                        (:ui-select-item :value "whole"  (t! req :milk_whole))
                        (:ui-select-item :value "oat"    (t! req :milk_oat))
                        (:ui-select-item :value "almond" (t! req :milk_almond))
                        (:ui-select-item :value "none"   (t! req :milk_none))))))
                (:div :class "grid-2"
                  (:ui-field :class "switch-field"
                    (:ui-field-label (t! req :field_extra_shot))
                    (:ui-switch :id "pickup-order-extra-shot" (:ui-switch-thumb)))
                  (:ui-field
                    (:ui-number-input :id "pickup-order-qty" :default-value "1" :min "1" :max "10"
                      (:ui-field-label (t! req :pickup_field_qty))
                      (:ui-number-input-group
                        (:ui-number-input-decrement
                          (:button :type "button" :aria-label (t! req :pickup_aria_dec_qty) "-"))
                        (:ui-number-input-control (:input :aria-label "Order Quantity"))
                        (:ui-number-input-increment
                          (:button :type "button" :aria-label (t! req :pickup_aria_inc_qty) "+"))))))
                (:ui-field
                  (:ui-field-label (t! req :field_barista_note))
                  (:ui-textarea :id "pickup-order-note"
                    (:textarea :maxlength "200" :rows "2" :placeholder (t! req :pickup_placeholder_note))))
                (:div :class "section-head mb-0"
                  (:strong :id "pickup-price-preview" (t! req :price_preview_default))
                  (:ui-button :id "place-order-submit-btn" :focusable-when-disabled True
                              :data-agent-confirm (t! req :pickup_submit_order_confirm)
                    (:button :type "submit" :data-variant "solid" (t! req :pickup_submit_order_btn))))
                (:div :id "place-order-status" :class "status-msg")))

            (:ui-tabs-panel :value "collect" :hidden True
              (:form :id "collect-form" :class "form-stack"
                (:div :class "grid-2"
                  (:ui-field
                    (:ui-field-label (t! req :pickup_field_counter_drink))
                    (:ui-select :id "collect-item" :default-value (%first-drink-slug drinks)
                      (:ui-select-trigger (:button :type "button" (:ui-select-value)))
                      (:ui-select-content :hidden True
                        (each (d drinks)
                          (:ui-select-item :value (.slug d) (drink-name-for-locale d (effective-locale req)))))))
                  (:ui-field
                    (:ui-field-label (t! req :pickup_field_counter_note))
                    (:ui-input :id "collect-note"
                      (:input :type "text" :name "note" :placeholder (t! req :pickup_placeholder_counter_note)))))
                (:div :class "actions"
                  (:ui-button :id "collect-submit-btn" :focusable-when-disabled True
                              :data-agent-confirm (t! req :pickup_submit_collect_confirm)
                    (:button :type "submit" :data-variant "solid" (t! req :pickup_submit_collect_btn))))
                (:div :id "collect-status" :class "status-msg")))))

        (:section :id "pickup-orders" :class "card"
          (:div :class "section-head"
            (:h2 (t! req :pickup_orders_heading))
            (:span :class "badge"
              (if (== (count-i64 orders) 1)
                  (t! req :pickup_rows_one :count 1)
                  (t! req :pickup_rows_other :count (count-i64 orders)))))
          (if (== (count orders) 0)
              (:p :class "muted empty" (t! req :pickup_empty))
              (:ul :id "orders-list" :class "order-list"
                (each (ord orders)
                  (pickup-order-card req ord True ""))))
          (:ui-alert-dialog :id "cancel-order-dialog" :aria-label (t! req :pickup_cancel_dialog_aria)
            (:ui-alert-dialog-backdrop :hidden True)
            (:ui-alert-dialog-content :hidden True
              (:ui-alert-dialog-title (t! req :pickup_cancel_dialog_title))
              (:ui-alert-dialog-description :id "cancel-order-description"
                (t! req :pickup_cancel_dialog_desc))
              (:div :class "actions mt-2"
                (:ui-alert-dialog-close (:button :type "button" (t! req :pickup_keep_order_btn)))
                (:ui-alert-dialog-close :value "confirm"
                  (:button :type "button" :data-variant "destructive" (t! req :pickup_cancel_confirm_btn)))))))

        (cafe-footer-block req)))))

;;; 5. Pickup DSD Suspense Stream Document (`GET /{lang}/pickup/stream`) ------

(def-html pickup-stream-head
    ((req (MerRequest :ctx)) (username :string) (loc-links (:list HreflangLink)))
  :capabilities (:runtime :i18n)
  (:head
    (:title (t! req :pickup_stream_title))
    (cafe-page-head-base (req-csp-nonce req) loc-links
                         (PageBootstrapJson "pickup_stream" (effective-locale req) username 0))
    (web:vite-script "assets/js/pickup_stream.js" :nonce (req-csp-nonce req))))

(def-html pickup-stream-hero ((req (MerRequest :ctx)) (username :string))
  :capabilities (:runtime :i18n)
  (:header :id "pickup-stream-shell" :class "hero-compact"
    (:div :class "section-head mb-0"
      (:div
        (:span :class "badge badge-ok" (t! req :stream_badge :user username))
        (:h1 (t! req :pickup_stream_title))
        (:p :class "muted mb-0" (t! req :stream_header_desc)))
      (:ui-button
        (:a :href (url-path req :pickup-page) (t! req :stream_back_btn))))))

(def-html pickup-stream-orders-slot ((req (MerRequest :ctx)) (orders (:list PickupOrderRow)))
  :capabilities (:i18n)
  (:section :id "pickup-stream-orders" :class "card"
    (:div :class "section-head"
      (:h2 (t! req :stream_orders_heading))
      (:span :class "badge badge-ok" (t! req :stream_orders_badge)))
    (if (== (count orders) 0)
        (:p :class "muted empty" (t! req :pickup_empty))
        (:ul :id "stream-orders-list" :class "order-list"
          (each (ord orders)
            (pickup-order-card req ord False "stream-order-row"))))))

(def-html pickup-stream-specials-slot ((req (MerRequest :ctx)) (drinks (:list MenuItemRow)))
  :capabilities (:i18n)
  (:section :id "pickup-stream-specials" :class "card"
    (:div :class "section-head"
      (:h2 (t! req :stream_specials_heading))
      (:span :class "badge badge-ok" (t! req :stream_specials_badge)))
    (:ul :class "order-list"
      (each (d drinks)
        (:li :class "order-row"
          (:strong (drink-name-for-locale d (effective-locale req)))
          (:span :class "price-pill" (format-cents-usd (.price-cents d))))))))

(def-html pickup-stream-barista-slot ((req (MerRequest :ctx)) (open-count :i64))
  :capabilities (:i18n)
  (:section :id "pickup-stream-barista" :class "card"
    (:div :class "section-head"
      (:h2 (t! req :stream_barista_heading))
      (:span :class "badge badge-ok" (t! req :stream_barista_badge)))
    (:div :class "stat-value" (i64->string open-count))
    (:p :class "muted mb-0"
      (let ((wait-min (+ (* open-count 2) 2)))
        (if (== open-count 1)
            (t! req :stream_barista_one :count open-count :wait_min wait-min)
            (t! req :stream_barista_other :count open-count :wait_min wait-min))))))

(def-html pickup-stream-tail-block ((req (MerRequest :ctx)))
  :capabilities (:runtime :i18n)
  (:footer :id "pickup-stream-tail" :class "card mt-4"
    (:div :class "section-head mb-0"
      (:span :class "badge badge-ok" (t! req :stream_tail_complete))
      (:div :class "actions"
        (:a :href (url-path req :pickup-page)    (t! req :nav_pickup))
        (:a :href (url-path req :menu)           (t! req :nav_menu))
        (:a :href (url-path req :dashboard-page) (t! req :nav_dashboard)))))
  (cafe-footer-block req))

(def-fn build-pickup-stream-doc
    (:constraints ((HasRuntime :r) (HasI18n :r) (HasHtml :r))
     (req (MerRequest :ctx)) (username :string) (loc-links (:list HreflangLink))
     (orders (:list PickupOrderRow)) (drinks (:list MenuItemRow)) (open-count :i64)
     -> (html:SuspenseDocument :r))
  "Declarative balanced HTML5 DSD Suspense document for `/{lang}/pickup/stream`."
  (html-suspense
    (:html :lang (effective-locale req)
      (pickup-stream-head req username loc-links)
      (:body
        (cafe-navbar req "pickup_stream" False loc-links)
        (:div :class "cafe-container"
          (pickup-stream-hero req username)
          (:main :id "pickup-suspense-host" :class "suspense-host"
            (:template :shadowrootmode "open"
              (web:vite-stylesheet "assets/styles/cafe.css")
              (:div :class "suspense-grid"
                (:slot :name "active-orders"
                  (:section :class "card skeleton-card"
                    (:h2 (t! req :stream_skel_orders_heading))
                    (:p :class "muted" (t! req :stream_skel_orders_desc))
                    (:ui-progress (:ui-progress-track (:ui-progress-indicator)))))
                (:slot :name "menu-specials"
                  (:section :class "card skeleton-card"
                    (:h2 (t! req :stream_skel_specials_heading))
                    (:p :class "muted" (t! req :stream_skel_specials_desc))
                    (:ui-progress (:ui-progress-track (:ui-progress-indicator)))))
                (:slot :name "barista-queue"
                  (:section :class "card skeleton-card"
                    (:h2 (t! req :stream_skel_barista_heading))
                    (:p :class "muted" (t! req :stream_skel_barista_desc))
                    (:ui-progress (:ui-progress-track (:ui-progress-indicator)))))))
            (:suspense-slots
              (:slot "active-orders" (pickup-stream-orders-slot req orders))
              (:slot "menu-specials" (pickup-stream-specials-slot req drinks))
              (:slot "barista-queue" (pickup-stream-barista-slot req open-count))))
          (pickup-stream-tail-block req))))))

;;; 6. Operator Dashboard (`GET /{lang}/dashboard`) ---------------------------

(eff:def-enum %OpsStatKind (:sql cl:nil :html cl:nil :json cl:nil)
  (OsPid       :pid)
  (OsRss       :rss)
  (OsCpu       :cpu)
  (OsOps       :ops)
  (OsReqs      :reqs)
  (OsCache     :cache)
  (OsCollected :collected)
  (OsWs        :ws))

(def-record %OpsStatCard (:accessors False)
  (:kind  %OpsStatKind)
  (:id    :string)
  (:value :string))

(def-html %emit-ops-stat-card ((req (MerRequest :ctx)) (card %OpsStatCard))
  :capabilities (:i18n)
  (:article :class "stat-card"
    (:div :class "stat-label"
      (match (.kind card)
        ((OsPid)       (t! req :snapshot_stat_pid))
        ((OsRss)       (t! req :snapshot_stat_rss))
        ((OsCpu)       (t! req :snapshot_stat_cpu))
        ((OsOps)       (t! req :snapshot_stat_ops))
        ((OsReqs)      (t! req :stat_requests_label))
        ((OsCache)     (t! req :snapshot_stat_cache_hits))
        ((OsCollected) (t! req :snapshot_stat_collected))
        ((OsWs)        (t! req :snapshot_stat_ws))))
    (if (non-empty? (.id card))
        (:div :class "stat-value" :id (.id card) (.value card))
        (:div :class "stat-value" (.value card)))))

(def-page cafe-dashboard-page
    (req (username :string) (active-orders (:list PickupOrderRow))
         (pstats eff:ProcessStats) (requests-served :i64) (cache-hits :i64)
         (orders-collected :i64) (ws-msgs :i64) (sse-ver :i64)
         (loc-links (:list HreflangLink)))
  :capabilities (:runtime :i18n)
  (:html :lang (effective-locale req)
    (:head
      (:title (t! req :dashboard_title))
      (cafe-page-head-base (req-csp-nonce req) loc-links
                           (PageBootstrapJson "dashboard" (effective-locale req) username (count-i64 active-orders)))
      (web:vite-script "assets/js/dashboard.js" :nonce (req-csp-nonce req)))
    (:body :data-init "@get('/dashboard/stream')"
      (cafe-navbar req "dashboard" False loc-links)
      (:main :id "operator-dashboard" :class "cafe-container"
        (:header :class "hero-compact"
          (:div :class "section-head mb-0"
            (:div
              (:span :class "badge badge-ok" (t! req :dashboard_operator_badge :user username))
              (:h1 (t! req :dashboard_heading))
              (:p :class "muted mb-0" (t! req :dashboard_desc)))
            (:div :class "actions"
              (:ui-button
                (:a :href (url-path req :metrics) :target "_blank" :rel "noopener" :data-variant "solid"
                  (t! req :dashboard_prometheus_btn)))
              (:ui-button :id "dash-logout-btn" :data-agent-confirm (t! req :dashboard_sign_out_confirm)
                (:button :type "button" :data-variant "destructive" (t! req :btn_sign_out))))))

        (:ui-tabs :id "dashboard-tabs" :default-value "barista"
          (:ui-tabs-list :aria-label (t! req :dashboard_tabs_aria)
            (:ui-tabs-tab :value "barista"  (t! req :dashboard_tab_barista))
            (:ui-tabs-tab :value "runtime"  (t! req :dashboard_tab_runtime))
            (:ui-tabs-tab :value "consoles" (t! req :dashboard_tab_consoles)))

          (:ui-tabs-panel :value "barista"
            (:section :id "barista-queue" :class "card"
              (:div :class "section-head"
                (:div
                  (:h2 (t! req :barista_queue_title_prefix)
                       " (" (:span :id "barista-open-count" (i64->string (count-i64 active-orders)))
                       (t! req :barista_queue_active_suffix) ")")
                  (:p :class "muted mb-0" (t! req :barista_queue_desc)))
                (:ui-button :id "barista-refresh-btn"
                  (:button :type "button" (t! req :barista_refresh_btn))))
              (:div :id "barista-queue-status" :class "status-msg")
              (:div :id "barista-queue-list" :class "order-list"
                (if (== (count active-orders) 0)
                    (:p :class "muted" (t! req :barista_queue_empty))
                    (each (ord active-orders)
                      (:article :class "order-card"
                        (:div :class "order-head"
                          (:strong (cat "#" (i64->string (.id ord)) " · " (.item-slug ord) " x" (i64->string (.quantity ord))))
                          (:span :class (cat "status-pill status-" (.status ord)) (.status ord)))
                        (:p :class "muted"
                          (.username ord) " · "
                          (order-summary-specs (.size ord) (.temperature ord) (.milk ord) (order-extra-shot? ord) (.quantity ord))
                          " · " (format-cents-usd (.total-price-cents ord))
                          (when-html (non-empty? (.note ord)) (cat " · \"" (.note ord) "\"")))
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
                                    (t! req :barista_mark_ready :id (.id ord)))))))))))))

          (:ui-tabs-panel :value "runtime" :hidden True
            (:section :id "runtime-snapshot" :class "card"
                      :data-init "@get('/dashboard/stream')" :data-version (i64->string sse-ver)
              (:div :class "section-head"
                (:div
                  (:h2 (t! req :snapshot_heading :service cafe-service-name))
                  (:p :class "muted mb-0"
                    (t! req :snapshot_meta :role "readiness" :endpoint (mer:route-pattern :dashboard-stream))))
                (:span :class "badge badge-ok" "ok"))
              (:div :class "grid-2 mb-4"
                (:ui-meter :id "meter-rss" :min "0" :max (u64->string cafe-memory-mb)
                           :value (u64->string (quot (eff:process-stats-rss-bytes pstats) (bytes 1 mb)))
                  (:ui-meter-label (t! req :snapshot_meter_rss))
                  (:ui-meter-value)
                  (:ui-meter-track (:ui-meter-indicator)))
                (:ui-meter :id "meter-active-ops" :min "0" :max "64"
                           :value (i64->string cafe-active-ops-count)
                  (:ui-meter-label (t! req :snapshot_meter_ops))
                  (:ui-meter-value)
                  (:ui-meter-track (:ui-meter-indicator))))
              (:div :class "grid-4"
                (each (card (make-list
                             (%OpsStatCard OsPid       "metric-pid"        (u64->string (into (eff:process-stats-pid pstats))))
                             (%OpsStatCard OsRss       "metric-rss"        (u64->string (eff:process-stats-rss-bytes pstats)))
                             (%OpsStatCard OsCpu       ""                  (u64->string (eff:process-stats-cpu-us pstats)))
                             (%OpsStatCard OsOps       "metric-active-ops" (cat (i64->string cafe-active-ops-count) " / " (i64->string requests-served)))
                             (%OpsStatCard OsReqs      ""                  (i64->string requests-served))
                             (%OpsStatCard OsCache     ""                  (i64->string cache-hits))
                             (%OpsStatCard OsCollected ""                  (i64->string orders-collected))
                             (%OpsStatCard OsWs        ""                  (i64->string ws-msgs))))
                  (%emit-ops-stat-card req card))))
            (:section :class "card"
              (:div :class "section-head"
                (:h2 (t! req :probes_heading))
                (:div :class "actions"
                  (:a :href (url-path req :health) (t! req :probes_json_link :path (mer:route-pattern :health)))
                  (:a :href (url-path req :ready)  (t! req :probes_json_link :path (mer:route-pattern :ready)))
                  (:a :href (url-path req :live)   (t! req :probes_json_link :path (mer:route-pattern :live)))))
              (:ul :class "order-list"
                (:li :class "order-row" (:strong "request-loop")    (:span :class "badge badge-ok" "available"))
                (:li :class "order-row" (:strong "orders-database") (:span :class "badge badge-ok" "available")))))

          (:ui-tabs-panel :value "consoles" :hidden True
            (:section :class "grid-2"
              (:article :class "card"
                (:div :class "section-head"
                  (:h2 (t! req :console_sse_heading))
                  (:span :id "sse-status" :class "badge" (t! req :status_idle)))
                (:div :class "actions mb-2"
                  (:ui-button :id "sse-refresh-btn"
                    (:button :type "button" :data-variant "solid"
                      (t! req :console_sse_refresh_btn :path (mer:route-pattern :dashboard-stream)))))
                (:pre :id "sse-log" :class "console-box"
                  (t! req :console_sse_connecting :path (mer:route-pattern :dashboard-stream))))
              (:article :class "card"
                (:h2 (t! req :console_ws_heading :path "/ws/orders"))
                (:p :class "muted" (t! req :console_ws_desc))
                (:div :class "actions mb-2"
                  (:ui-button :id "dash-ws-send"
                    (:button :type "button" (t! req :console_ws_send_btn))))
                (:pre :id "dash-ws-log" :class "console-box"
                  (t! req :console_ws_click_prompt :path "/ws/orders"))))))

        (cafe-footer-block req)))))

;;; Datastar SSE Telemetry Snapshot Fragment (`#runtime-snapshot`) ------------

(def-html runtime-snapshot-sse-fragment
    ((pstats eff:ProcessStats) (requests-served :i64) (sse-ver :i64))
  (:section :id "runtime-snapshot" :data-version (i64->string sse-ver)
    (:h2 cafe-service-name)
    (:p :class "status"
      "Role: " (:span "readiness") " | Status: " (:span "ok"))
    (:ul :class "metrics"
      (:li "PID: " (:span (u64->string (into (eff:process-stats-pid pstats)))))
      (:li "CPU (us): " (:span (u64->string (eff:process-stats-cpu-us pstats))))
      (:li "Peak RSS (bytes): " (:span (u64->string (eff:process-stats-rss-bytes pstats))))
      (:li "Active Ops: " (:span (i64->string cafe-active-ops-count)))
      (:li "Completed Ops: " (:span (i64->string requests-served))))))

;;; 7. RBAC Admin Roles Page (`GET /{lang}/admin/roles`) ----------------------

(def-page cafe-admin-roles-page
    (req (username :string) (roles (:list id:IdentityRoleRecord)) (loc-links (:list HreflangLink)))
  :capabilities (:runtime :i18n :identity)
  (:html :lang (effective-locale req)
    (:head
      (:title (t! req :admin_roles_title))
      (cafe-page-head-base (req-csp-nonce req) loc-links
                           (PageBootstrapJson "admin_roles" (effective-locale req) username (count-i64 roles))))
    (:body
      (cafe-navbar req "admin_roles" False loc-links)
      (:main :id "admin-roles-page" :class "cafe-container"
        (:header :class "hero-compact"
          (:div :class "section-head mb-0"
            (:div
              (:span :class "badge badge-ok" (t! req :admin_badge :user username))
              (:h1 (t! req :admin_roles_heading))
              (:p :class "muted mb-0" (t! req :admin_roles_desc)))
            (:ui-button
              (:a :href (url-path req :admin-accounts-page) :data-variant "solid"
                (t! req :admin_nav_accounts_btn)))))

        (:section :id "admin-roles-list" :class "card"
          (:h2 (t! req :admin_roles_list_heading))
          (if (== (count roles) 0)
              (:p :class "muted" (t! req :admin_roles_empty))
              (:ul :class "order-list"
                (each (r roles)
                  (:li :class "order-card"
                    (:div :class "order-head"
                      (:strong (id:role-record-name r))
                      (:span :class "badge" (t! req :admin_role_id_label) ": " (id:role-record-id r)))
                    (:p :class "muted mb-0"
                      (t! req :admin_role_stamp_label) ": " (:code (id:role-record-stamp r))))))))

        (:div :class "grid-2"
          (:section :class "card"
            (:h2 (t! req :admin_create_role_heading))
            (:p :class "muted" (t! req :admin_create_role_desc :path (mer:route-pattern :admin-roles)))
            (:form :id "admin-create-role-form" :method "post" :csrf-req req
                   :action (url-path req :admin-roles) :class "form-stack"
              (:label (t! req :admin_field_role_name)
                (:input :type "text" :name "name" :placeholder (t! req :admin_placeholder_role_name) :required True))
              (:label (t! req :admin_field_stepup_password)
                (:input :type "password" :name "password" :placeholder (t! req :admin_placeholder_stepup_password) :required True))
              (:button :id "admin-create-role-btn" :type "submit" :data-variant "solid"
                (t! req :admin_create_role_btn))))

          (:section :class "card"
            (:h2 (t! req :admin_rename_role_heading))
            (:p :class "muted" (t! req :admin_rename_role_desc :path (mer:route-pattern :admin-roles-rename)))
            (:form :id "admin-rename-role-form" :method "post" :csrf-req req
                   :action (url-path req :admin-roles-rename) :class "form-stack"
              (:label (t! req :admin_field_role_id)           (:input :type "text" :name "role_id" :required True))
              (:label (t! req :admin_field_new_role_name)     (:input :type "text" :name "new_name" :required True))
              (:label (t! req :admin_field_concurrency_stamp) (:input :type "text" :name "concurrency_stamp"))
              (:label (t! req :admin_field_stepup_password)   (:input :type "password" :name "password" :required True))
              (:button :id "admin-rename-role-btn" :type "submit" :data-variant "solid"
                (t! req :admin_rename_role_btn)))))

        (:div :class "grid-2"
          (:section :class "card"
            (:h2 (t! req :admin_delete_role_heading))
            (:p :class "muted" (t! req :admin_delete_role_desc :path (mer:route-pattern :admin-roles-delete)))
            (:form :id "admin-delete-role-form" :method "post" :csrf-req req
                   :action (url-path req :admin-roles-delete) :class "form-stack"
              (:label (t! req :admin_field_role_id)           (:input :type "text" :name "role_id" :required True))
              (:label (t! req :admin_field_concurrency_stamp) (:input :type "text" :name "concurrency_stamp"))
              (:label (t! req :admin_field_stepup_password)   (:input :type "password" :name "password" :required True))
              (:button :id "admin-delete-role-btn" :type "submit" :data-variant "destructive"
                (t! req :admin_delete_role_btn))))

          (:section :class "card"
            (:h2 (t! req :admin_role_claims_heading))
            (:p :class "muted"
              (t! req :admin_role_claims_desc
                  :add_path    (mer:route-pattern :admin-roles-claims-add)
                  :remove_path (mer:route-pattern :admin-roles-claims-remove)))
            (:form :id "admin-add-role-claim-form" :method "post" :csrf-req req
                   :action (url-path req :admin-roles-claims-add) :class "form-stack"
              (:label (t! req :admin_field_role_id)           (:input :type "text" :name "role_id" :required True))
              (:label (t! req :admin_field_claim_type)        (:input :type "text" :name "claim_type" :value "permission" :required True))
              (:label (t! req :admin_field_claim_value)       (:input :type "text" :name "claim_value" :required True))
              (:label (t! req :admin_field_concurrency_stamp) (:input :type "text" :name "concurrency_stamp"))
              (:button :id "admin-add-role-claim-btn" :type "submit" :data-variant "solid"
                (t! req :admin_add_claim_btn)))
            (:form :id "admin-remove-role-claim-form" :method "post" :csrf-req req
                   :action (url-path req :admin-roles-claims-remove) :class "form-stack mt-2"
              (:label (t! req :admin_field_role_id)           (:input :type "text" :name "role_id" :required True))
              (:label (t! req :admin_field_claim_type)        (:input :type "text" :name "claim_type" :value "permission" :required True))
              (:label (t! req :admin_field_claim_value)       (:input :type "text" :name "claim_value" :required True))
              (:label (t! req :admin_field_concurrency_stamp) (:input :type "text" :name "concurrency_stamp"))
              (:button :id "admin-remove-role-claim-btn" :type "submit" :data-variant "destructive"
                (t! req :admin_remove_claim_btn)))))

        (cafe-footer-block req)))))

;;; 8. RBAC Admin Accounts Page (`GET /{lang}/admin/accounts`) ----------------

(def-page cafe-admin-accounts-page
    (req (username :string) (accounts (:list id:IdentityAccountRecord)) (loc-links (:list HreflangLink)))
  :capabilities (:runtime :i18n :identity)
  (:html :lang (effective-locale req)
    (:head
      (:title (t! req :admin_accounts_title))
      (cafe-page-head-base (req-csp-nonce req) loc-links
                           (PageBootstrapJson "admin_accounts" (effective-locale req) username (count-i64 accounts))))
    (:body
      (cafe-navbar req "admin_accounts" False loc-links)
      (:main :id "admin-accounts-page" :class "cafe-container"
        (:header :class "hero-compact"
          (:div :class "section-head mb-0"
            (:div
              (:span :class "badge badge-ok" (t! req :admin_badge :user username))
              (:h1 (t! req :admin_accounts_heading))
              (:p :class "muted mb-0" (t! req :admin_accounts_desc)))
            (:ui-button
              (:a :href (url-path req :admin-roles-page) :data-variant "solid"
                (t! req :admin_nav_roles_btn)))))

        (:section :id "admin-accounts-list" :class "card"
          (:h2 (t! req :admin_accounts_list_heading))
          (if (== (count accounts) 0)
              (:p :class "muted" (t! req :admin_accounts_empty))
              (:ul :class "order-list"
                (each (acct accounts)
                  (:li :class "order-card"
                    (:div :class "order-head"
                      (:strong (id:account-record-username acct))
                      (if (id:account-record-locked-out? acct)
                          (:span :class "badge badge-warn" (t! req :admin_account_locked_badge))
                          (:span :class "badge badge-ok" (t! req :admin_account_active_badge))))
                    (:p :class "muted mb-0"
                      "ID: " (:code (id:account-record-id acct))
                      " · " (t! req :admin_role_stamp_label) ": " (:code (id:account-record-stamp acct))))))))

        (:div :class "grid-2"
          (:section :class "card"
            (:h2 (t! req :admin_account_roles_heading))
            (:p :class "muted"
              (t! req :admin_account_roles_desc
                  :assign_path (mer:route-pattern :admin-accounts-roles-assign)
                  :revoke_path (mer:route-pattern :admin-accounts-roles-revoke)))
            (:form :id "admin-assign-role-form" :method "post" :csrf-req req
                   :action (url-path req :admin-accounts-roles-assign) :class "form-stack"
              (:label (t! req :admin_field_user_id)   (:input :type "text" :name "user_id" :required True))
              (:label (t! req :admin_field_role_name) (:input :type "text" :name "role_name" :required True))
              (:button :id "admin-assign-role-btn" :type "submit" :data-variant "solid"
                (t! req :admin_assign_role_btn)))
            (:form :id "admin-revoke-role-form" :method "post" :csrf-req req
                   :action (url-path req :admin-accounts-roles-revoke) :class "form-stack mt-2"
              (:label (t! req :admin_field_user_id)   (:input :type "text" :name "user_id" :required True))
              (:label (t! req :admin_field_role_name) (:input :type "text" :name "role_name" :required True))
              (:button :id "admin-revoke-role-btn" :type "submit" :data-variant "destructive"
                (t! req :admin_revoke_role_btn))))

          (:section :class "card"
            (:h2 (t! req :admin_account_claims_heading))
            (:p :class "muted"
              (t! req :admin_account_claims_desc
                  :add_path    (mer:route-pattern :admin-accounts-claims-add)
                  :remove_path (mer:route-pattern :admin-accounts-claims-remove)))
            (:form :id "admin-add-account-claim-form" :method "post" :csrf-req req
                   :action (url-path req :admin-accounts-claims-add) :class "form-stack"
              (:label (t! req :admin_field_user_id)     (:input :type "text" :name "user_id" :required True))
              (:label (t! req :admin_field_claim_type)  (:input :type "text" :name "claim_type" :value "permission" :required True))
              (:label (t! req :admin_field_claim_value) (:input :type "text" :name "claim_value" :required True))
              (:button :id "admin-add-account-claim-btn" :type "submit" :data-variant "solid"
                (t! req :admin_add_claim_btn)))
            (:form :id "admin-remove-account-claim-form" :method "post" :csrf-req req
                   :action (url-path req :admin-accounts-claims-remove) :class "form-stack mt-2"
              (:label (t! req :admin_field_user_id)     (:input :type "text" :name "user_id" :required True))
              (:label (t! req :admin_field_claim_type)  (:input :type "text" :name "claim_type" :value "permission" :required True))
              (:label (t! req :admin_field_claim_value) (:input :type "text" :name "claim_value" :required True))
              (:button :id "admin-remove-account-claim-btn" :type "submit" :data-variant "destructive"
                (t! req :admin_remove_claim_btn)))))

        (cafe-footer-block req)))))
