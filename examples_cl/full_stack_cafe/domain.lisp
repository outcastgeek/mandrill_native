;;;; examples_cl/full_stack_cafe/domain.lisp
;;;;
;;;; Domain model for the Mandrill Cafe storefront & barista counter:
;;;; - Locale-agnostic pricing rules, menu rows from locale-keyed translations, and order lifecycle
;;;; - Typed Rust `JsonWriter` payloads (zero hand-built JSON)
;;;; - Starter seed (`seed-cafe-data!`: 4 drinks with translations, 3 RBAC roles, `cafe_operator`)
;;;; - Pyramid ACL root resource, reified `cafe-signed-in-user`, readiness check, & API predicates.

(cl:in-package #:full-stack-cafe)

;;; Domain Constants & Locale-Neutral Policy -----------------------------------

(eff:def-const cafe-service-name     :string "full-stack-cafe")
(eff:def-const cafe-default-locale   :string "en-US")
(eff:def-const cafe-ws-queue-request-token :string "queue-status")
(eff:def-const cafe-queue-refresh-ms :u64 15000)
(eff:def-const cafe-sse-retry-ms :u64 3000)
(eff:def-const cafe-sse-poll-ms :u64 1000)
(eff:def-const cafe-sse-heartbeat-ticks :u64 15)
(eff:def-const cafe-sse-nl2 :string "

")
(eff:def-const cafe-demo-operator-user :string "cafe_operator")
(eff:def-const cafe-demo-operator-pass :string "CafeOperator-2026!")
(eff:def-const cafe-demo-barista-user  :string "cafe_barista")
(eff:def-const cafe-demo-barista-pass  :string "CafeBarista-2026!")
(eff:def-const cafe-demo-customer-user :string "cafe_customer")
(eff:def-const cafe-demo-customer-pass :string "CafeCustomer-2026!")
(eff:def-const cafe-min-order-qty    :i64    1)
(eff:def-const cafe-max-order-qty    :i64    10)
(eff:def-const cafe-max-note-bytes   :ufix   200)
(eff:def-const cafe-max-slug-bytes   :ufix   64)
(eff:def-const cafe-extra-shot-cents :i64    125)
(eff:def-const +progress-placed-pct+    :i64    25)
(eff:def-const +progress-preparing-pct+ :i64    60)
(eff:def-const +progress-ready-pct+     :i64    90)
(eff:def-const +progress-collected-pct+ :i64    100)

;;; Pure Domain Pricing, Formatting, & Order Lifecycle Rules ------------------

(def-fn replace-first-text ((needle :string) (replacement :string) (text :string) -> :string)
  (match (eff:str-split-once needle text)
    ((Some (Tuple before after)) (cat before replacement after))
    ((None) text)))

(def-fn format-price-with-template ((cents :i64) (template :string) -> :string)
  "Format integer cents using the localized template, substituting `__DOLLARS__` and `__CENTS__`."
  (let* ((sign   (if (< cents 0) "-" ""))
         (mag    (if (< cents 0) (- 0 cents) cents))
         (dollars (quot mag 100))
         (remc    (rem mag 100))
         (cents-text (if (< remc 10) (cat "0" (i64->string remc)) (i64->string remc))))
    (let ((with-sign (if (< cents 0) (cat sign template) template)))
      (replace-first-text "__CENTS__" cents-text
        (replace-first-text "__DOLLARS__" (i64->string dollars) with-sign)))))

(def-fn price-dollars-text ((cents :i64) -> :string)
  (let ((mag (if (< cents 0) (- 0 cents) cents)))
    (cat (if (< cents 0) "-" "") (i64->string (quot mag 100)))))

(def-fn price-cents-text ((cents :i64) -> :string)
  (let* ((mag  (if (< cents 0) (- 0 cents) cents))
         (remc (rem mag 100)))
    (if (< remc 10) (cat "0" (i64->string remc)) (i64->string remc))))

(def-fn valid-size? ((s :string) -> :bool)
  (or (== s "small") (== s "medium") (== s "large")))

(def-fn valid-temperature? ((s :string) -> :bool)
  (or (== s "hot") (== s "iced")))

(def-fn valid-milk? ((s :string) -> :bool)
  (or (== s "whole") (== s "oat") (== s "almond") (== s "none")))

(def-fn size-surcharge-cents ((sz :string) -> :i64)
  (cond
    ((== sz "small")  0)
    ((== sz "medium") 75)
    ((== sz "large")  150)
    (True             0)))

(def-fn milk-surcharge-cents ((mlk :string) -> :i64)
  (cond
    ((== mlk "oat")    75)
    ((== mlk "almond") 75)
    (True              0)))

(def-fn compute-unit-price-cents ((base-cents :i64) (sz :string) (mlk :string) (extra-shot? :bool) -> :i64)
  (+ base-cents
     (+ (size-surcharge-cents sz)
        (+ (milk-surcharge-cents mlk)
           (if extra-shot? cafe-extra-shot-cents 0)))))

(def-fn order-progress-percent ((status :string) -> :i64)
  (cond
    ((== status "placed")    +progress-placed-pct+)
    ((== status "preparing") +progress-preparing-pct+)
    ((== status "ready")     +progress-ready-pct+)
    ((== status "collected") +progress-collected-pct+)
    (True                    0)))

(def-record OrderTextLabels (:accessors False)
  (:size-small :string)
  (:size-medium :string)
  (:size-large :string)
  (:temp-hot :string)
  (:temp-iced :string)
  (:milk-whole :string)
  (:milk-oat :string)
  (:milk-almond :string)
  (:milk-none :string)
  (:extra-shot :string)
  (:quantity-template :string))

(def-fn size-label ((labels OrderTextLabels) (value :string) -> :string)
  (match value
    ("small"  (.size-small labels))
    ("medium" (.size-medium labels))
    ("large"  (.size-large labels))
    (_        value)))

(def-fn temp-label ((labels OrderTextLabels) (value :string) -> :string)
  (match value
    ("hot"  (.temp-hot labels))
    ("iced" (.temp-iced labels))
    (_      value)))

(def-fn milk-label ((labels OrderTextLabels) (value :string) -> :string)
  (match value
    ("whole"  (.milk-whole labels))
    ("oat"    (.milk-oat labels))
    ("almond" (.milk-almond labels))
    ("none"   (.milk-none labels))
    (_        value)))

(def-fn order-summary-specs ((sz :string) (temp :string) (mlk :string) (extra-shot? :bool) (qty :i64)
                             (labels OrderTextLabels) -> :string)
  (cat (size-label labels sz) " · "
       (temp-label labels temp) " · "
       (milk-label labels mlk)
       (if extra-shot? (cat " · " (.extra-shot labels)) "")
       (if (> qty 1)
           (cat " · " (replace-first-text "__COUNT__" (i64->string qty) (.quantity-template labels)))
           "")))

(def-fn next-barista-status ((status :string) -> (:opt :string))
  (cond
    ((== status "placed")    (Some "preparing"))
    ((== status "preparing") (Some "ready"))
    (True                    None)))

;;; Typed Database Rows (`cafe_menu_items` + `cafe_menu_item_translations`) --

(def-record MenuItemRow (:prefix menu-item :derive (:eq :sql))
  (:id          :i64)
  (:slug        :string)
  (:name        :string)
  (:description :string)
  (:price-cents :i64))

(def-record MenuItemBaseRow (:prefix menu-item-base :derive (:eq :sql))
  (:id          :i64)
  (:slug        :string)
  (:price-cents :i64))

(def-fn menu-item-display-name ((items (:list MenuItemRow)) (slug :string) -> :string)
  (match (find-by (fn (it) (== (.slug it) slug)) items)
    ((Some it) (.name it))
    ((None)    slug)))

(def-record PickupOrderRow (:prefix pickup-order :derive (:eq :sql))
  (:id                :i64)
  (:username          :string)
  (:item-slug         :string)
  (:status            :string)
  (:note              :string)
  (:size              :string)
  (:temperature       :string)
  (:milk              :string)
  (:extra-shot        :i64)
  (:quantity          :i64)
  (:unit-price-cents  :i64)
  (:total-price-cents :i64))

(def-fn order-extra-shot? ((ord PickupOrderRow) -> :bool)
  (/= (.extra-shot ord) 0))

;;; Request-bound i18n Helpers ------------------------------------------------

(def-fn cafe-price-template ((req (MerRequest :ctx)) -> (Effect MerEnv MerError :string))
  (t! req :price_template :dollars "__DOLLARS__" :cents "__CENTS__"))

(def-fn cafe-order-labels ((req (MerRequest :ctx)) -> (Effect MerEnv MerError OrderTextLabels))
  (do
    (size-small  <- (t! req :size_small))
    (size-medium <- (t! req :size_medium))
    (size-large  <- (t! req :size_large))
    (temp-hot    <- (t! req :temp_hot))
    (temp-iced   <- (t! req :temp_iced))
    (milk-whole  <- (t! req :milk_whole))
    (milk-oat    <- (t! req :milk_oat))
    (milk-almond <- (t! req :milk_almond))
    (milk-none   <- (t! req :milk_none))
    (extra-shot  <- (t! req :summary_extra_shot))
    (qty-tpl     <- (t! req :summary_quantity :count "__COUNT__"))
    (eff:eff-succeed
     (OrderTextLabels size-small size-medium size-large
                      temp-hot temp-iced
                      milk-whole milk-oat milk-almond milk-none
                      extra-shot qty-tpl))))

;;; Typed Rust `JsonWriter` Domain Payloads -----------------------------------

(def-record AuthRegisterJson (:derive (:eq :json) :accessors False)
  (:registered :bool)
  (:username   :string)
  (:role       :string))

(def-record AuthLoginJson (:derive (:eq :json) :accessors False)
  (:authenticated :bool)
  (:username      :string)
  (:csrf-token    :string)
  (:redirect      :string))

(def-record CsrfJson (:derive (:eq :json) :accessors False)
  (:csrf-token :string))

(def-record LogoutJson (:derive (:eq :json) :accessors False)
  (:logged-out :bool))

(def-record OrderRecordJson (:derive (:eq :json) :accessors False)
  (:id                :i64)
  (:order-id          :i64)
  (:username          :string)
  (:item              :string)
  (:status            :string)
  (:size              :string)
  (:temperature       :string)
  (:milk              :string)
  (:extra-shot        :bool)
  (:quantity          :i64)
  (:unit-price-cents  :i64)
  (:total-price-cents :i64)
  (:formatted-unit    :string)
  (:formatted-total   :string)
  (:summary-specs     :string)
  (:progress-percent  :i64)
  (:note              :string))

(def-fn order-row->json ((ord PickupOrderRow) (price-template :string) (labels OrderTextLabels) -> OrderRecordJson)
  (let ((shot? (order-extra-shot? ord)))
    (OrderRecordJson
     (.id ord)
     (.id ord)
     (.username ord)
     (.item-slug ord)
     (.status ord)
     (.size ord)
     (.temperature ord)
     (.milk ord)
     shot?
     (.quantity ord)
     (.unit-price-cents ord)
     (.total-price-cents ord)
     (format-price-with-template (.unit-price-cents ord) price-template)
     (format-price-with-template (.total-price-cents ord) price-template)
     (order-summary-specs (.size ord) (.temperature ord) (.milk ord)
                          shot? (.quantity ord) labels)
     (order-progress-percent (.status ord))
     (.note ord))))

(def-record OrderListJson (:derive (:eq :json) :accessors False)
  (:count  :i64)
  (:orders (:list OrderRecordJson)))

(def-record CollectOrderJson (:derive (:eq :json) :accessors False)
  (:status   :string)
  (:order-id :i64)
  (:username :string)
  (:item     :string)
  (:note     :string))

(def-record PageBootstrapJson (:derive (:eq :json) :accessors False)
  (:page       :string)
  (:locale     :string)
  (:user       :string)
  (:item-count :i64))

(def-record MenuCatalogItemJson (:derive (:eq :json) :accessors False)
  (:slug            :string)
  (:name            :string)
  (:description     :string)
  (:price-cents     :i64)
  (:formatted-price :string))

(def-fn menu-items->catalog-json ((items (:list MenuItemRow)) (price-template :string)
                                 -> (:list MenuCatalogItemJson))
  (map (fn (it)
         (MenuCatalogItemJson
          (.slug it)
          (.name it)
          (.description it)
          (.price-cents it)
          (format-price-with-template (.price-cents it) price-template)))
       items))

(def-record QueueStatusJson (:derive (:eq :json) :accessors False)
  (:type        :string)
  (:open-orders :i64))

(def-record DashboardSignalsJson (:derive (:eq :json) :accessors False)
  (:version     :i64)
  (:open-orders :i64))

(def-record PickupOrdersSignalsJson (:derive (:eq :json) :accessors False)
  (:version     :i64)
  (:order-count :i64))

(def-record PickupBoardSignalsJson (:derive (:eq :json) :accessors False)
  (:version     :i64)
  (:open-orders :i64))

(def-record AdminRoleItemJson (:derive (:eq :json) :accessors False)
  (:id                :string)
  (:name              :string)
  (:concurrency-stamp :string))

(def-record AdminRolesListJson (:derive (:eq :json) :accessors False)
  (:roles       (:list AdminRoleItemJson))
  (:next-cursor (:opt :string)))

(def-record AdminAccountItemJson (:derive (:eq :json) :accessors False)
  (:id                :string)
  (:username          :string)
  (:locked-out        :bool)
  (:concurrency-stamp :string))

(def-record AdminAccountsListJson (:derive (:eq :json) :accessors False)
  (:accounts    (:list AdminAccountItemJson))
  (:next-cursor (:opt :string)))

(def-record AdminActionJson (:derive (:eq :json) :accessors False)
  (:ok     :bool)
  (:action :string)
  (:target :string))

;;; Compile-Time Verified Turso SQL Queries (`with-migrations`) ---------------

(with-migrations *cafe-migrations*
  (def-turso-query list-menu-items
    :params ((:locale :string) (:default-locale :string))
    :row    MenuItemRow
    :sql    "SELECT m.id, m.slug,
                    COALESCE(t.name, d.name, m.slug) AS name,
                    COALESCE(t.description, d.description, '') AS description,
                    m.price_cents
             FROM cafe_menu_items m
             LEFT JOIN cafe_menu_item_translations t
               ON t.item_slug = m.slug AND t.locale = :locale
             LEFT JOIN cafe_menu_item_translations d
               ON d.item_slug = m.slug AND d.locale = :default_locale
             ORDER BY m.id ASC")

  (def-turso-query find-menu-item-by-slug
    :params ((:slug :string))
    :row    MenuItemBaseRow
    :sql    "SELECT id, slug, price_cents FROM cafe_menu_items WHERE slug = :slug LIMIT 1")

  (def-turso-query list-user-pickup-orders
    :params   ((:username :string))
    :row      PickupOrderRow
    :from     :cafe-pickup-orders
    :where    (:= :username :$username)
    :order-by (:id :desc))

  (def-turso-query list-active-barista-orders
    :row PickupOrderRow
    :sql "SELECT id, username, item_slug, status, note, size, temperature, milk, extra_shot, quantity, unit_price_cents, total_price_cents
          FROM cafe_pickup_orders
          WHERE status IN ('placed', 'preparing', 'ready')
          ORDER BY id ASC")

  (def-turso-query get-pickup-order-by-id
    :params ((:id :i64))
    :row    PickupOrderRow
    :from   :cafe-pickup-orders
    :where  (:= :id :$id))

  (def-turso-query count-pickup-orders
    :row :i64
    :sql "SELECT COUNT(*) FROM cafe_pickup_orders")

  (def-turso-query count-collected-orders
    :row :i64
    :sql "SELECT COUNT(*) FROM cafe_pickup_orders WHERE status = 'collected'")

  (def-turso-query count-open-barista-orders
    :row :i64
    :sql "SELECT COUNT(*) FROM cafe_pickup_orders WHERE status IN ('placed', 'preparing', 'ready')")

  (def-turso-query insert-pickup-order-returning
    :params ((:username :string) (:item-slug :string) (:status :string) (:note :string)
             (:size :string) (:temperature :string) (:milk :string)
             (:extra-shot :i64) (:quantity :i64)
             (:unit-price-cents :i64) (:total-price-cents :i64))
    :row    PickupOrderRow
    :sql    "INSERT INTO cafe_pickup_orders
               (username, item_slug, status, note, size, temperature, milk, extra_shot, quantity, unit_price_cents, total_price_cents)
             VALUES (:username, :item_slug, :status, :note, :size, :temperature, :milk, :extra_shot, :quantity, :unit_price_cents, :total_price_cents)
             RETURNING id, username, item_slug, status, note, size, temperature, milk, extra_shot, quantity, unit_price_cents, total_price_cents")

  (sql:def-update update-pickup-order-status
    :table :cafe-pickup-orders
    :set   ((:status :string))
    :where ((:id :i64)))

  (def-turso-query upsert-seed-drink
    :params ((:slug :string) (:price-cents :i64))
    :sql    "INSERT OR IGNORE INTO cafe_menu_items (slug, price_cents)
             VALUES (:slug, :price_cents)")

  (def-turso-query upsert-seed-menu-text
    :params ((:item-slug :string) (:locale :string) (:name :string) (:description :string))
    :sql    "INSERT OR IGNORE INTO cafe_menu_item_translations (item_slug, locale, name, description)
             VALUES (:item_slug, :locale, :name, :description)"))

(def-fn cafe-list-menu-items ((req (MerRequest :ctx)) -> (Effect MerEnv MerError (:list MenuItemRow)))
  "Load the active locale's menu rows with fallback to the catalog default locale."
  (db-query req list-menu-items :locale (effective-locale req) :default-locale cafe-default-locale))

;;; Effect-Owned Runtime Telemetry Counters (Scoped to `RuntimeHandle`) -------

(def-fn cafe-inc-requests! (-> (Effect MerEnv MerError :i64))
  (mer:runtime-counter-inc! "cafe.requests"))
(def-fn cafe-requests-served (-> (Effect MerEnv MerError :i64))
  (mer:runtime-counter-get "cafe.requests"))
(def-fn cafe-inc-cache-hits! (-> (Effect MerEnv MerError :i64))
  (mer:runtime-counter-inc! "cafe.cache_hits"))
(def-fn cafe-menu-cache-hits (-> (Effect MerEnv MerError :i64))
  (mer:runtime-counter-get "cafe.cache_hits"))
(def-fn cafe-inc-ws-messages! (-> (Effect MerEnv MerError :i64))
  (mer:runtime-counter-inc! "cafe.ws_messages"))
(def-fn cafe-ws-messages (-> (Effect MerEnv MerError :i64))
  (mer:runtime-counter-get "cafe.ws_messages"))
(def-fn cafe-next-sse-seq! (-> (Effect MerEnv MerError :i64))
  (mer:runtime-counter-inc! "cafe.sse_seq"))

(def-fn cafe-inc-orders-collected! (-> (Effect MerEnv MerError :i64))
  (mer:runtime-counter-inc! "cafe.orders_collected"))

(def-fn cafe-orders-collected (-> (Effect MerEnv MerError :i64))
  (mer:runtime-counter-get "cafe.orders_collected"))

;;; Pyramid Security Root, Request Method, & Readiness Check ------------------

(mer:def-acl-resource CafeRootResource ((:name :string))
  :name (.name self)
  :acl  ((:allow-perms :orders.read :orders.place :orders.cancel :orders.collect
                       :dashboard.view :orders.advance
                       :admin.roles.manage :admin.accounts.manage)
         (:allow (:role :operator) :all)
         (:deny  :everyone         :admin.roles.manage)
         (:deny  :everyone         :admin.accounts.manage)))

(def-fn cafe-root-context (-> CafeRootResource)
  (CafeRootResource "cafe"))

(mer:def-request-method cafe-signed-in-user ((req (MerRequest CafeRootResource)) -> :string)
  :name :signed-in-user :reify True
  (eff:eff-catch-all
   (eff:eff-map (fn (opt) (opt-or "" opt)) (authenticated-username req))
   (fn (_) (eff:eff-succeed ""))))

(def-fn cafe-list-member? ((needle :string) (haystack (:list :string)) -> :bool)
  (match haystack
    ((Nil) False)
    ((Cons head rest)
     (or (== needle head) (cafe-list-member? needle rest)))))

(def-record CafeNavState (:accessors False)
  (:user :string)
  (:can-dashboard :bool)
  (:can-admin-roles :bool)
  (:can-admin-accounts :bool))

(def-fn cafe-can? ((req (MerRequest CafeRootResource)) (permission :string) -> (Effect MerEnv MerError :bool))
  (eff:eff-catch-all
   (eff:eff-map mer:acl-allowed? (req-has-permission req permission))
   (fn (_) (eff:eff-succeed False))))

(def-fn cafe-nav-state ((req (MerRequest CafeRootResource)) -> (Effect MerEnv MerError CafeNavState))
  (do
    (user <- (cafe-signed-in-user req))
    (can-dash <- (cafe-can? req "dashboard.view"))
    (can-roles <- (cafe-can? req "admin.roles.manage"))
    (can-accounts <- (cafe-can? req "admin.accounts.manage"))
    (eff:eff-succeed (CafeNavState user can-dash can-roles can-accounts))))

(def-fn cafe-db-ready? ((req (MerRequest CafeRootResource)) -> (Effect MerEnv MerError :bool))
  "Database readiness signal wired directly into MER `(:probes :readiness-check ...)`."
  (eff:eff-catch-all
   (eff:eff-map (fn (_) True) (db-query-one req count-pickup-orders))
   (fn (_) (eff:eff-succeed False))))

;;; Explicit Idempotent CLI-Only Starter Seed (`seed-cafe-data!`) -------------

(def-fn %ignore-id-conflict ((eff-op (Effect :r id:IdentityError :a)) -> (Effect :r :string Unit))
  (eff:eff-catch-all
   (eff:eff-void eff-op)
   (fn (err)
     (match err
       ((id:IdentityConflict _) (eff:eff-unit))
       (_                       (eff:eff-fail (id:identity-error-message err)))))))

(def-fn %ensure-identity-initialized! ((pool sql:SqlPool) -> (Effect MerEnv :string Unit))
  (do
    (env-key <- (eff:err->string (eff:config-get "MER_IDENTITY_SIGNING_KEY")))
    (eff:err->string
     (id:identity-init-with-key-string
      pool (opt-or "full-stack-cafe-dev-signing-key-32bytes!!" env-key)))))

(def-fn %seed-role-claims-loop! ((role-id :string) (stamp :string) (perms (:list :string))
                                 -> (Effect MerEnv :string Unit))
  (match perms
    ((Nil) (eff:eff-unit))
    ((Cons perm rest)
     (do
       (res <- (eff:eff-fold (id:identity-add-role-claim role-id stamp "permission" perm) Err Ok))
       (match res
         ((Ok new-stamp)
          (%seed-role-claims-loop! role-id (id:concurrency-stamp-raw new-stamp) rest))
         ((Err (id:IdentityConflict _))
          (%seed-role-claims-loop! role-id stamp rest))
         ((Err ie)
          (eff:eff-fail (id:identity-error-message ie))))))))

(def-fn %seed-role-with-perms! ((role-name :string) (perms (:list :string)) -> (Effect MerEnv :string Unit))
  (do
    (_ <- (%ignore-id-conflict (id:identity-create-role role-name)))
    (roles <- (eff:err->string (id:identity-list-roles)))
    (match (find-by (fn (r) (== (str:downcase (id:role-record-name r)) (str:downcase role-name))) roles)
      ((None) (eff:eff-fail (cat "seed-cafe-data!: missing role after create: " role-name)))
      ((Some rec)
       (%seed-role-claims-loop!
        (id:role-record-id rec)
        (id:role-record-stamp rec)
        perms)))))

(def-fn %seed-user-with-roles! ((username :string) (password :string) (roles (:list :string)) -> (Effect MerEnv :string Unit))
  (do
    (_ <- (%ignore-id-conflict (id:identity-signup username password)))
    (users <- (eff:err->string (id:identity-list-users)))
    (match (find-by (fn (u) (== (str:downcase (id:account-record-username u)) (str:downcase username))) users)
      ((None) (eff:eff-fail (cat "seed-cafe-data!: missing user after signup: " username)))
      ((Some urec)
       (eff:eff-void
        (eff:eff-for-each roles
          (fn (role-name)
            (%ignore-id-conflict
             (id:identity-assign-user-role (id:account-record-id urec) role-name)))))))))

(def-fn %seed-translation! ((tx sql:SqlTx) (slug :string) (locale :string)
                           (name :string) (description :string)
                           -> (Effect MerEnv sql:SqlError Unit))
  (eff:eff-void
   (sql:exec-statement tx upsert-seed-menu-text
     (sql:sql-params slug locale name description))))

(def-fn seed-cafe-data! ((pool sql:SqlPool) -> (Effect MerEnv :string Unit))
  "Explicit CLI-only idempotent seed: 4 localized drinks, 3 RBAC roles, and one demo account per role."
  (do
    (%ensure-identity-initialized! pool)
    (eff:err->string
      (sql:with-tx pool
        (fn (tx)
          (do
            (sql:exec-statement tx upsert-seed-drink (sql:sql-params "espresso" 350))
            (%seed-translation! tx "espresso" "en-US" "Espresso"
              "Rich double-shot seasonal house roast with notes of cocoa and citrus.")
            (%seed-translation! tx "espresso" "fr" "Expresso"
              "Double expresso riche de notre torréfaction maison, notes de cacao et d'agrumes.")
            (%seed-translation! tx "espresso" "fr-CA" "Expresso"
              "Double expresso corsé de notre torréfaction maison, notes de cacao et d'agrumes.")
            (sql:exec-statement tx upsert-seed-drink (sql:sql-params "oat-cortado" 475))
            (%seed-translation! tx "oat-cortado" "en-US" "Oat Cortado"
              "Equal parts espresso and velvety steamed oat milk.")
            (%seed-translation! tx "oat-cortado" "fr" "Cortado à l'avoine"
              "Parts égales d'espresso et de lait d'avoine velouté.")
            (%seed-translation! tx "oat-cortado" "fr-CA" "Cortado à l'avoine"
              "Parts égales d'espresso et de lait d'avoine mousseux.")
            (sql:exec-statement tx upsert-seed-drink (sql:sql-params "matcha-latte" 550))
            (%seed-translation! tx "matcha-latte" "en-US" "Matcha Latte"
              "Ceremonial Uji matcha whisked over steamed milk.")
            (%seed-translation! tx "matcha-latte" "fr" "Latte au matcha"
              "Matcha cérémoniel d'Uji fouetté sur lait chaud.")
            (%seed-translation! tx "matcha-latte" "fr-CA" "Latte au matcha"
              "Matcha cérémoniel d'Uji fouetté sur lait chaud.")
            (sql:exec-statement tx upsert-seed-drink (sql:sql-params "maple-cold-brew" 525))
            (%seed-translation! tx "maple-cold-brew" "en-US" "Seasonal Maple Cold Brew"
              "Slow-steeped cold brew kissed with Quebec maple syrup.")
            (%seed-translation! tx "maple-cold-brew" "fr" "Infusion froide à l'érable"
              "Infusion lente à froid rehaussée de sirop d'érable du Québec.")
            (%seed-translation! tx "maple-cold-brew" "fr-CA" "Infusion froide à l'érable"
              "Infusion lente à froid rehaussée de sirop d'érable du Québec.")
            (eff:eff-unit)))))
    (%seed-role-with-perms! "customer"
      (make-list "orders.read" "orders.place" "orders.cancel" "orders.collect"))
    (%seed-role-with-perms! "barista"
      (make-list "orders.read" "dashboard.view" "orders.advance"))
    (%seed-role-with-perms! "operator"
      (make-list "orders.read" "orders.place" "orders.cancel" "orders.collect"
                 "dashboard.view" "orders.advance"
                 "admin.roles.manage" "admin.accounts.manage"))
    (%seed-user-with-roles! cafe-demo-operator-user cafe-demo-operator-pass
      (make-list "operator"))
    (%seed-user-with-roles! cafe-demo-barista-user cafe-demo-barista-pass
      (make-list "barista"))
    (%seed-user-with-roles! cafe-demo-customer-user cafe-demo-customer-pass
      (make-list "customer"))))
