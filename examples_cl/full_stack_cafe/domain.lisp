;;;; examples_cl/full_stack_cafe/domain.lisp
;;;;
;;;; First-Imposition Coalton 0.2 domain model for Full-Stack Cafe:
;;;; - Pure pricing rules, strict validation (zero silent clamps), & order lifecycle
;;;; - Typed SQL rows & compile-time verified Turso queries (`with-migrations`)
;;;; - Typed Rust `JsonWriter` payloads (zero hand-built JSON)
;;;; - Starter seed (`seed-cafe-data!`: 4 drinks + 3 RBAC roles + claims + `cafe_operator`)
;;;; - Pyramid ACL root resource (`CafeRootResource`), reified `cafe-signed-in-user`,
;;;;   readiness check (`cafe-db-ready?`), & API exception predicate (`cafe-api-request?`).

(cl:in-package #:full-stack-cafe)

;;; Domain Constants & Pricing Rules (Exact Match with `order_bag.js`) --------

(eff:def-const cafe-service-name        :string "full-stack-cafe")
(eff:def-const cafe-memory-mb           :u64    64)
(eff:def-const cafe-demo-operator-user  :string "cafe_operator")
(eff:def-const cafe-demo-operator-pass  :string "CafeOperator-2026!")
(eff:def-const cafe-min-order-qty       :i64    1)
(eff:def-const cafe-max-order-qty       :i64    10)
(eff:def-const cafe-max-note-bytes      :ufix   200)
(eff:def-const cafe-max-slug-bytes      :ufix   64)
(eff:def-const cafe-extra-shot-cents    :i64    125)
(eff:def-const +progress-placed-pct+    :i64    25)
(eff:def-const +progress-preparing-pct+ :i64    60)
(eff:def-const +progress-ready-pct+     :i64    90)
(eff:def-const +progress-collected-pct+ :i64    100)
(eff:def-const cafe-active-ops-count    :i64    1)

;;; Pure Domain Pricing, Formatting, & Order Lifecycle Rules ------------------

(def-fn format-cents-usd ((cents :i64) -> :string)
  (let* ((sign (if (< cents 0) "-" ""))
         (mag  (if (< cents 0) (- 0 cents) cents))
         (dol  (quot mag 100))
         (remc (rem mag 100)))
    (cat sign "$" (i64->string dol) "." (if (< remc 10) "0" "") (i64->string remc))))

(def-fn french-locale? ((lang :string) -> :bool)
  (or (== lang "fr") (== lang "fr-CA")))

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

(def-fn order-summary-specs ((sz :string) (temp :string) (mlk :string) (extra-shot? :bool) (qty :i64) -> :string)
  (cat sz " · " temp " · " mlk " milk"
       (if extra-shot? " · +shot" "")
       (if (> qty 1) (cat " · x" (i64->string qty)) "")))

(def-fn next-barista-status ((status :string) -> (:opt :string))
  (cond
    ((== status "placed")    (Some "preparing"))
    ((== status "preparing") (Some "ready"))
    (True                    None)))

;;; Typed Database Rows (`cafe_menu_items`, `cafe_pickup_orders`) -------------

(def-record MenuItemRow (:prefix menu-item :derive (:eq :sql))
  (:id             :i64)
  (:slug           :string)
  (:name-en        :string)
  (:name-fr        :string)
  (:description-en :string)
  (:description-fr :string)
  (:price-cents    :i64))

(def-fn drink-name-for-locale ((item MenuItemRow) (lang :string) -> :string)
  (if (french-locale? lang) (.name-fr item) (.name-en item)))

(def-fn drink-desc-for-locale ((item MenuItemRow) (lang :string) -> :string)
  (if (french-locale? lang) (.description-fr item) (.description-en item)))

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

;;; Typed Rust `JsonWriter` Domain Payloads (ZERO Hand-Built JSON!) -----------

(def-record AuthRegisterJson (:derive (:eq :json) :accessors False)
  (:registered :bool)
  (:username   :string)
  (:role       :string))

(def-record AuthLoginJson (:derive (:eq :json) :accessors False)
  (:authenticated :bool)
  (:username      :string)
  (:csrf-token    :string))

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

(def-fn order-row->json ((ord PickupOrderRow) -> OrderRecordJson)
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
     (format-cents-usd (.unit-price-cents ord))
     (format-cents-usd (.total-price-cents ord))
     (order-summary-specs (.size ord) (.temperature ord) (.milk ord) shot? (.quantity ord))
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

(def-fn menu-items->catalog-json ((items (:list MenuItemRow)) (lang :string) -> (:list MenuCatalogItemJson))
  (map (fn (it)
         (MenuCatalogItemJson
          (.slug it)
          (drink-name-for-locale it lang)
          (drink-desc-for-locale it lang)
          (.price-cents it)
          (format-cents-usd (.price-cents it))))
       items))

(def-record WsStatusJson (:derive (:eq :json) :accessors False)
  (:type             :string)
  (:service          :string)
  (:echo             :string)
  (:ws-messages      :i64)
  (:orders-collected :i64)
  (:requests-served  :i64))

(def-record SseSignalsJson (:derive (:eq :json) :accessors False)
  (:version           :i64)
  (:pid               :u32)
  (:rss-bytes         :u64)
  (:active-ops        :i64)
  (:accepting-traffic :bool))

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
    :row      MenuItemRow
    :from     :cafe-menu-items
    :order-by (:id :asc))

  (def-turso-query find-menu-item-by-slug
    :params ((:slug :string))
    :row    MenuItemRow
    :from   :cafe-menu-items
    :where  (:= :slug :$slug))

  (def-turso-query list-user-pickup-orders
    :params   ((:username :string))
    :row      PickupOrderRow
    :from     :cafe-pickup-orders
    :where    (:= :username :$username)
    :order-by (:id :desc))

  (def-turso-query list-active-barista-orders
    :row PickupOrderRow
    "SELECT id, username, item_slug, status, note, size, temperature, milk, extra_shot, quantity, unit_price_cents, total_price_cents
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
    "SELECT COUNT(*) FROM cafe_pickup_orders")

  (def-turso-query count-collected-orders
    :row :i64
    "SELECT COUNT(*) FROM cafe_pickup_orders WHERE status = 'collected'")

  (def-turso-query count-open-barista-orders
    :row :i64
    "SELECT COUNT(*) FROM cafe_pickup_orders WHERE status IN ('placed', 'preparing', 'ready')")

  (def-turso-query insert-pickup-order-returning
    :params ((:username :string) (:item-slug :string) (:status :string) (:note :string)
             (:size :string) (:temperature :string) (:milk :string)
             (:extra-shot :i64) (:quantity :i64)
             (:unit-price-cents :i64) (:total-price-cents :i64))
    :row    PickupOrderRow
    "INSERT INTO cafe_pickup_orders
       (username, item_slug, status, note, size, temperature, milk, extra_shot, quantity, unit_price_cents, total_price_cents)
     VALUES (:username, :item_slug, :status, :note, :size, :temperature, :milk, :extra_shot, :quantity, :unit_price_cents, :total_price_cents)
     RETURNING id, username, item_slug, status, note, size, temperature, milk, extra_shot, quantity, unit_price_cents, total_price_cents")

  (sql:def-update update-pickup-order-status
    :table :cafe-pickup-orders
    :set   ((:status :string))
    :where ((:id :i64)))

  (def-turso-query upsert-seed-drink
    :params ((:slug :string) (:name-en :string) (:name-fr :string)
             (:description-en :string) (:description-fr :string) (:price-cents :i64))
    "INSERT OR IGNORE INTO cafe_menu_items
       (slug, name_en, name_fr, description_en, description_fr, price_cents)
     VALUES (:slug, :name_en, :name_fr, :description_en, :description_fr, :price_cents)"))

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

(def-fn seed-cafe-data! ((pool sql:SqlPool) -> (Effect MerEnv :string Unit))
  "Explicit CLI-only idempotent seed: 4 starter drinks, 3 RBAC roles + permission claims, and `cafe_operator`."
  (do
    (%ensure-identity-initialized! pool)
    (eff:err->string
      (sql:with-tx pool
        (fn (tx)
          (do
            (sql:exec-statement tx upsert-seed-drink
              (sql:sql-params "espresso" "Espresso" "Expresso"
                          "Rich double-shot seasonal house roast."
                          "Double expresso riche de notre torrefaction maison." 350))
            (sql:exec-statement tx upsert-seed-drink
              (sql:sql-params "oat-cortado" "Oat Cortado" "Cortado a l avoine"
                          "Equal parts espresso and velvety steamed oat milk."
                          "Parts egales d expresso et de lait d avoine veloute." 475))
            (sql:exec-statement tx upsert-seed-drink
              (sql:sql-params "matcha-latte" "Matcha Latte" "Latte au matcha"
                          "Ceremonial Uji matcha whisked over steamed milk."
                          "Matcha ceremoniel d Uji fouette sur lait chaud." 550))
            (sql:exec-statement tx upsert-seed-drink
              (sql:sql-params "maple-cold-brew" "Seasonal Maple Cold Brew" "Infusion froide a l erable"
                          "Slow-steeped cold brew kissed with Quebec maple syrup."
                          "Infusion lente a froid relevee de sirop d erable du Quebec." 525))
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
      (make-list "operator" "barista" "customer"))))
