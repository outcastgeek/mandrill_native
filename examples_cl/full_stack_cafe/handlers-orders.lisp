;;;; examples_cl/full_stack_cafe/handlers-orders.lisp
;;;;
;;;; Orders, pickup collection, barista queue, & live Datastar SSE updates on `cl/effect_ring`:
;;;; - `GET  /orders`                   — customer's orders or `?scope=barista` queue (`dashboard.view`)
;;;; - `POST /orders`                   — strict validation, exact pricing, MVCC insert
;;;; - `POST /orders/cancel`            — owner-only `placed -> cancelled`
;;;; - `POST /pickup/collect`           — Mode A (`order_id`: owner `ready -> collected`) / Mode B (bar direct)
;;;; - `POST /dashboard/orders/advance` — barista `placed -> preparing -> ready`
;;;; - `GET  /{lang}/pickup/orders/stream` — Ring `(:sse ...)` Datastar v1 live customer order status/actions
;;;; - `GET  /{lang}/pickup/board/stream`  — Ring `(:sse ...)` Datastar v1 live pickup board slots
;;;; - `GET  /dashboard/stream`         — Ring `(:sse ...)` Datastar v1 live barista queue updates

(cl:in-package #:full-stack-cafe)

;;; Malli Order Input Schemas (ONE Univocal Decode per Endpoint) --------------

(def-schema PlaceOrderInput
  (:map
    (:item        (:string :trim t :default ""))
    (:size        (:string :trim t :downcase t :default "medium"))
    (:temperature (:string :trim t :downcase t :default "hot"))
    (:milk        (:string :trim t :downcase t :default "whole"))
    (:extra-shot  (:bool   :default False))
    (:quantity    (:i64    :default 1))
    (:note        (:string :trim t :default ""))))

(def-schema OrderIdInput
  (:map
    (:order-id (:i64 :min 1 :error "invalid_order_id"))))

(def-schema CollectOrderInput
  (:map
    (:order-id (:i64    :optional t))
    (:item     (:string :trim t :default ""))
    (:note     (:string :trim t :default ""))))

;;; Localized JSON Projection Helpers -----------------------------------------

(def-fn %order-json ((req (MerRequest :ctx)) (ord PickupOrderRow)
                     -> (Effect MerEnv MerError OrderRecordJson))
  (do
    (price-tpl <- (cafe-price-template req))
    (labels    <- (cafe-order-labels req))
    (eff:eff-succeed (order-row->json ord price-tpl labels))))

(def-fn %orders-json ((req (MerRequest :ctx)) (rows (:list PickupOrderRow))
                      -> (Effect MerEnv MerError OrderListJson))
  (do
    (price-tpl <- (cafe-price-template req))
    (labels    <- (cafe-order-labels req))
    (eff:eff-succeed
     (OrderListJson (count-i64 rows)
                    (map (fn (row) (order-row->json row price-tpl labels)) rows)))))

;;; 1. GET /orders (Customer History or `?scope=barista` Queue) ---------------

(def-handler list-orders-view (req)
  (username <- (require-username req))
  (if (== (str:downcase (str-trim (get-in req (:query-params :scope) ""))) "barista")
      (do
        (dec <- (req-has-permission req "dashboard.view"))
        (require (acl-allowed? dec) (mer:HttpForbidden "operator_required"))
        (rows <- (db-query req list-active-barista-orders))
        (%orders-json req rows))
      (do
        (rows <- (db-query req list-user-pickup-orders :username username))
        (%orders-json req rows))))

;;; 2. POST /orders (Strict Validation, Exact Pricing, Turso MVCC Insert) -----

(def-handler place-order-view ((:body (inp PlaceOrderInput-schema) :as req))
  (let html? = (%html-form-request? req))
  (username <- (require-username req))
  (let item-slug = (.item inp))
  (let size      = (.size inp))
  (let temp      = (.temperature inp))
  (let milk      = (.milk inp))
  (let extra?    = (.extra-shot inp))
  (let qty       = (.quantity inp))
  (let note      = (.note inp))
  (require (and (non-empty? item-slug) (<= (str:length item-slug) cafe-max-slug-bytes))
           (mer:HttpBadRequest "invalid_item"))
  (require (valid-size? size)        (mer:HttpBadRequest "invalid_size"))
  (require (valid-temperature? temp) (mer:HttpBadRequest "invalid_temperature"))
  (require (valid-milk? milk)        (mer:HttpBadRequest "invalid_milk"))
  (require (<= (str:length note) cafe-max-note-bytes)
           (mer:HttpBadRequest "note_too_long"))
  (require (and (>= qty cafe-min-order-qty) (<= qty cafe-max-order-qty))
           (mer:HttpBadRequest "invalid_quantity"))
  (menu-item <- (db-find-or-404 req find-menu-item-by-slug :slug item-slug :not-found "unknown_menu_item"))
  (let unit-cents  = (compute-unit-price-cents (.price-cents menu-item) size milk extra?))
  (let total-cents = (* unit-cents qty))
  (created <- (db-query-one req insert-pickup-order-returning
                :username username :item-slug (.slug menu-item) :status "placed" :note note
                :size size :temperature temp :milk milk :extra-shot (if extra? 1 0)
                :quantity qty :unit-price-cents unit-cents :total-price-cents total-cents))
  (if html?
      (do
        (pickup-url <- (url-path req :pickup-page))
        (msg <- (t! req :pickup_flash_order_placed :id (.id created)))
        (flash-redirect! req pickup-url msg))
      (do
        (payload <- (%order-json req created))
        (:status 201 :json payload))))

;;; 3. POST /orders/cancel (Owner-Only `placed -> cancelled`) -----------------

(def-handler cancel-order-view ((:body (inp OrderIdInput-schema) :as req))
  (username <- (require-username req))
  (let oid = (.order-id inp))
  (ord      <- (db-find-or-404 req get-pickup-order-by-id :id oid :not-found "order_not_found"))
  (require (== (.username ord) username) (mer:HttpForbidden "order_forbidden"))
  (require (== (.status ord) "placed")   (mer:HttpConflict "invalid_order_transition"))
  (db-exec req update-pickup-order-status :status "cancelled" :id oid)
  (updated <- (db-query-one req get-pickup-order-by-id :id oid))
  (%order-json req updated))

;;; 4. POST /pickup/collect (Mode A: Owner `ready -> collected`, Mode B: Bar) -

(def-handler collect-order-view ((:body (inp CollectOrderInput-schema) :as req))
  (let html? = (%html-form-request? req))
  (username <- (require-username req))
  (match (.order-id inp)
    ((Some oid)
     (do
       (require (> oid 0) (mer:HttpBadRequest "invalid_order_id"))
       (ord <- (db-find-or-404 req get-pickup-order-by-id :id oid :not-found "order_not_found"))
       (require (== (.username ord) username) (mer:HttpForbidden "order_forbidden"))
       (require (== (.status ord) "ready")    (mer:HttpConflict "invalid_order_transition"))
       (db-exec req update-pickup-order-status :status "collected" :id oid)
       (_ <- (cafe-inc-orders-collected!))
       (updated <- (db-query-one req get-pickup-order-by-id :id oid))
       (if html?
           (do
             (pickup-url <- (url-path req :pickup-page))
             (msg <- (t! req :pickup_flash_collected :id oid))
             (flash-redirect! req pickup-url msg))
           (do
             (payload <- (%order-json req updated))
             (:status 200 :json payload)))))
    ((None)
     (do
       (let item-slug = (.item inp))
       (let note      = (.note inp))
       (require (and (non-empty? item-slug) (<= (str:length item-slug) cafe-max-slug-bytes))
                (mer:HttpBadRequest "invalid_item"))
       (require (<= (str:length note) cafe-max-note-bytes)
                (mer:HttpBadRequest "note_too_long"))
       (menu-item <- (db-find-or-404 req find-menu-item-by-slug :slug item-slug :not-found "unknown_menu_item"))
       (let unit-cents = (compute-unit-price-cents (.price-cents menu-item) "medium" "whole" False))
       (created <- (db-query-one req insert-pickup-order-returning
                     :username username :item-slug (.slug menu-item) :status "collected" :note note
                     :size "medium" :temperature "hot" :milk "whole" :extra-shot 0 :quantity 1
                     :unit-price-cents unit-cents :total-price-cents unit-cents))
       (_ <- (cafe-inc-orders-collected!))
       (if html?
           (do
             (pickup-url <- (url-path req :pickup-page))
             (msg <- (t! req :pickup_flash_collected :id (.id created)))
             (flash-redirect! req pickup-url msg))
           (:status 200
            :json (CollectOrderJson "collected" (.id created) (.username created)
                                    (.item-slug created) (.note created))))))))

;;; 5. POST /dashboard/orders/advance (Barista `placed -> preparing -> ready`)

(def-handler advance-order-view ((:body (inp OrderIdInput-schema) :as req))
  (let oid = (.order-id inp))
  (ord <- (db-find-or-404 req get-pickup-order-by-id :id oid :not-found "order_not_found"))
  (next-st <- (eff:eff-from-optional (fn () (mer:HttpConflict "invalid_order_transition"))
                                     (next-barista-status (.status ord))))
  (db-exec req update-pickup-order-status :status next-st :id oid)
  (updated <- (db-query-one req get-pickup-order-by-id :id oid))
  (%order-json req updated))

;;; 6. Ring `(:sse ...)` Datastar v1 Live Streams -----------------------------
;;;
;;; Built directly on `cl/effect_ring`'s `BodySse` (`SseWriter`, `sse-send-retry`,
;;; `sse-patch-elements`, `sse-patch-signals`, `sse-send-comment`). `?once=1`
;;; emits a single snapshot frame and closes cleanly for smoke tests & curl;
;;; live browsers stay open and receive Datastar patches whenever snapshots change.

(def-record PickupOrdersSnapshot (:derive (:eq) :accessors False)
  (:orders      (:list PickupOrderRow))
  (:drinks      (:list MenuItemRow))
  (:open-count  :i64)
  (:can-cancel  :bool)
  (:can-collect :bool))

(def-record PickupBoardSnapshot (:derive (:eq) :accessors False)
  (:orders     (:list PickupOrderRow))
  (:drinks     (:list MenuItemRow))
  (:open-count :i64))

(def-record DashboardSnapshot (:derive (:eq) :accessors False)
  (:active-orders   (:list PickupOrderRow))
  (:drinks          (:list MenuItemRow))
  (:collected-count :i64))

(def-fn %sse-once-request? ((req (MerRequest :ctx)) -> :bool)
  (== (get-in req (:query-params :once) "") "1"))

(def-fn %sse-pool (-> (Effect MerEnv MerError sql:SqlPool))
  (do
    (env <- (eff:eff-ask))
    (match (mer:mer-env-sql-pool env)
      ((Some pool) (eff:eff-succeed pool))
      ((None)      (eff:eff-fail (mer:HttpServiceUnavailable "database unavailable"))))))

(def-fn %sse-menu-items
    ((req (MerRequest :ctx)) (pool sql:SqlPool)
     -> (Effect MerEnv MerError (:list MenuItemRow)))
  (eff:eff-map-error into-mer-error
                     (sql:pool-query pool list-menu-items
                       :locale (effective-locale req)
                       :default-locale cafe-default-locale)))

(def-fn %load-pickup-orders-snapshot
    ((req (MerRequest :ctx)) (pool sql:SqlPool) (username :string)
     (can-cancel? :bool) (can-collect? :bool)
     -> (Effect MerEnv MerError PickupOrdersSnapshot))
  (do
    (drinks     <- (%sse-menu-items req pool))
    (orders     <- (eff:eff-map-error into-mer-error
                                      (sql:pool-query pool list-user-pickup-orders :username username)))
    (open-count <- (eff:eff-map-error into-mer-error
                                      (sql:pool-query-one pool count-open-barista-orders)))
    (eff:eff-succeed (PickupOrdersSnapshot orders drinks open-count can-cancel? can-collect?))))

(def-fn %load-pickup-board-snapshot
    ((req (MerRequest :ctx)) (pool sql:SqlPool) (username :string)
     -> (Effect MerEnv MerError PickupBoardSnapshot))
  (do
    (drinks     <- (%sse-menu-items req pool))
    (orders     <- (eff:eff-map-error into-mer-error
                                      (sql:pool-query pool list-user-pickup-orders :username username)))
    (open-count <- (eff:eff-map-error into-mer-error
                                      (sql:pool-query-one pool count-open-barista-orders)))
    (eff:eff-succeed (PickupBoardSnapshot orders drinks open-count))))

(def-fn %load-dashboard-snapshot
    ((req (MerRequest :ctx)) (pool sql:SqlPool)
     -> (Effect MerEnv MerError DashboardSnapshot))
  (do
    (active-orders   <- (eff:eff-map-error into-mer-error
                                           (sql:pool-query pool list-active-barista-orders)))
    (drinks          <- (%sse-menu-items req pool))
    (collected-count <- (eff:eff-map-error into-mer-error
                                           (sql:pool-query-one pool count-collected-orders)))
    (eff:eff-succeed (DashboardSnapshot active-orders drinks collected-count))))

(def-fn %emit-datastar-patches
    ((sse (SseWriter MerEnv))
     (patches (:list (:tuple :string (html:HtmlSink -> (Effect MerEnv html:HtmlError Unit)))))
     -> (Effect MerEnv ring:RingError Unit))
  (match patches
    ((Nil) (eff:eff-unit))
    ((Cons (Tuple selector render-fn) rest)
     (do
       (sse-patch-elements sse html:DatastarOuter selector render-fn)
       (%emit-datastar-patches sse rest)))))

(def-fn %emit-pickup-orders-frame
    ((req (MerRequest :ctx)) (sse (SseWriter MerEnv)) (snap PickupOrdersSnapshot) (ver :i64)
     -> (Effect MerEnv ring:RingError Unit))
  (do
    (%emit-datastar-patches
     sse
     (make-list
      (Tuple "#pickup-orders-body"
             (pickup-orders-body-fragment req
               (.drinks snap) (.orders snap)
               (.can-cancel snap) (.can-collect snap)))
      (Tuple "#live-queue-status"
             (cafe-queue-status-value req (.open-count snap)))))
    (sse-patch-signals sse (PickupOrdersSignalsJson ver (count-i64 (.orders snap))))))

(def-fn %emit-pickup-board-frame
    ((req (MerRequest :ctx)) (sse (SseWriter MerEnv)) (snap PickupBoardSnapshot) (ver :i64)
     -> (Effect MerEnv ring:RingError Unit))
  (do
    (%emit-datastar-patches
     sse
     (make-list
      (Tuple "#pickup-stream-orders"   (pickup-stream-orders-slot req (.orders snap) (.drinks snap)))
      (Tuple "#pickup-stream-specials" (pickup-stream-specials-slot req (.drinks snap)))
      (Tuple "#pickup-stream-barista"  (pickup-stream-barista-slot req (.open-count snap)))))
    (sse-patch-signals sse (PickupBoardSignalsJson ver (.open-count snap)))))

(def-fn %emit-dashboard-frame
    ((req (MerRequest :ctx)) (sse (SseWriter MerEnv)) (snap DashboardSnapshot) (ver :i64)
     -> (Effect MerEnv ring:RingError Unit))
  (let ((open-count (count-i64 (.active-orders snap))))
    (do
      (%emit-datastar-patches
       sse
       (make-list
        (Tuple "#barista-queue-list"      (barista-queue-list-fragment req (.active-orders snap) (.drinks snap)))
        (Tuple "#barista-open-count"      (barista-open-count-fragment req open-count))
        (Tuple "#barista-collected-count" (barista-collected-count-fragment req (.collected-count snap)))))
      (sse-patch-signals sse (DashboardSignalsJson ver open-count)))))

(def-fn %sse-watch-loop
    ((sse (SseWriter MerEnv))
     (load-snapshot (Void -> (Effect MerEnv MerError :snap)))
     (same-snapshot (:snap * :snap -> :bool))
     (emit-frame ((SseWriter MerEnv) * :snap * :i64 -> (Effect MerEnv ring:RingError Unit)))
     (last-snapshot :snap)
     (quiet-ticks :u64)
     -> (Effect MerEnv ring:RingError Unit))
  (do
    (eff:eff-map-error ring:into-ring-error (eff:clock-sleep (eff:duration-millis cafe-sse-poll-ms)))
    (latest <- (eff:eff-map-error mer:mer-error->ring-error (load-snapshot)))
    (if (same-snapshot latest last-snapshot)
        (if (== quiet-ticks cafe-sse-heartbeat-ticks)
            (do
              (sse-send-comment sse "")
              (%sse-watch-loop sse load-snapshot same-snapshot emit-frame last-snapshot 0))
            (%sse-watch-loop sse load-snapshot same-snapshot emit-frame last-snapshot (+ quiet-ticks 1)))
        (do
          (ver <- (eff:eff-map-error mer:mer-error->ring-error (cafe-next-sse-seq!)))
          (emit-frame sse latest ver)
          (%sse-watch-loop sse load-snapshot same-snapshot emit-frame latest 0)))))

(def-fn %make-datastar-sse-response
    ((once? :bool)
     (load-snapshot (Void -> (Effect MerEnv MerError :snap)))
     (same-snapshot (:snap * :snap -> :bool))
     (emit-frame ((SseWriter MerEnv) * :snap * :i64 -> (Effect MerEnv ring:RingError Unit)))
     -> (RingResponse MerEnv))
  (response :status 200
            :headers (:cache-control "no-cache" :x-accel-buffering "no")
            :sse (fn (sse)
                   (eff:eff-catch-all
                    (do
                      (initial <- (eff:eff-map-error mer:mer-error->ring-error (load-snapshot)))
                      (ver     <- (eff:eff-map-error mer:mer-error->ring-error (cafe-next-sse-seq!)))
                      (sse-send-retry sse cafe-sse-retry-ms)
                      (emit-frame sse initial ver)
                      (if once?
                          (eff:eff-unit)
                          (%sse-watch-loop sse load-snapshot same-snapshot emit-frame initial 0)))
                    (fn (_err) (eff:eff-unit))))))

;;; 7. GET /{lang}/pickup/orders/stream, /{lang}/pickup/board/stream, & /dashboard/stream

(def-handler pickup-orders-stream-view (req)
  (username     <- (require-username req))
  (pool         <- (%sse-pool))
  (can-cancel?  <- (cafe-can? req "orders.cancel"))
  (can-collect? <- (cafe-can? req "orders.collect"))
  (%make-datastar-sse-response
   (%sse-once-request? req)
   (fn () (%load-pickup-orders-snapshot req pool username can-cancel? can-collect?))
   (fn (a b) (== a b))
   (fn (sse snap ver) (%emit-pickup-orders-frame req sse snap ver))))

(def-handler pickup-board-stream-view (req)
  (username <- (require-username req))
  (pool     <- (%sse-pool))
  (%make-datastar-sse-response
   (%sse-once-request? req)
   (fn () (%load-pickup-board-snapshot req pool username))
   (fn (a b) (== a b))
   (fn (sse snap ver) (%emit-pickup-board-frame req sse snap ver))))

(def-handler dashboard-stream-view (req)
  (pool <- (%sse-pool))
  (%make-datastar-sse-response
   (%sse-once-request? req)
   (fn () (%load-dashboard-snapshot req pool))
   (fn (a b) (== a b))
   (fn (sse snap ver) (%emit-dashboard-frame req sse snap ver))))
