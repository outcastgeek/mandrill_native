;;;; examples_cl/full_stack_cafe/handlers-orders.lisp
;;;;
;;;; Orders, Pickup Counter, Barista Queue, & Live Datastar SSE Telemetry
;;;; (`:renderer :json` + Pyramid `EXCVIEW` + `req-body-params` + `render-datastar-sse`):
;;;; - `GET  /orders`                   — customer's orders or `?scope=barista` queue (`dashboard.view`)
;;;; - `POST /orders`                   — strict validation (zero silent clamps), exact pricing, MVCC insert
;;;; - `POST /orders/cancel`            — owner-only `placed -> cancelled`
;;;; - `POST /pickup/collect`           — Mode A (`order_id`: owner `ready -> collected`) / Mode B (bar direct)
;;;; - `POST /dashboard/orders/advance` — barista `placed -> preparing -> ready`
;;;; - `GET  /dashboard/stream`         — Datastar v1 SSE (`datastar-patch-elements` + `datastar-patch-signals`)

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
    (:note     (:string :trim t :default "freshly poured"))))

;;; 1. GET /orders (Customer History or `?scope=barista` Queue) ---------------

(def-handler list-orders-view ((req (MerRequest CafeRootResource)))
  (username <- (require-username req))
  (if (== (str:downcase (str-trim (opt-or "" (query-param req "scope")))) "barista")
      (do
        (dec <- (req-has-permission req "dashboard.view"))
        (require (acl-allowed? dec) (mer:HttpForbidden "operator_required"))
        (rows <- (db-query req list-active-barista-orders))
        (eff:eff-succeed (OrderListJson (count-i64 rows) (map order-row->json rows))))
      (do
        (rows <- (db-query req list-user-pickup-orders :username username))
        (eff:eff-succeed (OrderListJson (count-i64 rows) (map order-row->json rows))))))

;;; 2. POST /orders (Strict Validation, Exact Pricing, Turso MVCC Insert) -----

(def-handler place-order-view ((req (MerRequest CafeRootResource)))
  (username <- (require-username req))
  (inp      <- (decode-body PlaceOrderInput-schema req))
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
  (resp <- (render-json req (order-row->json created)))
  (eff:eff-succeed (with-status resp 201)))

;;; 3. POST /orders/cancel (Owner-Only `placed -> cancelled`) -----------------

(def-handler cancel-order-view ((req (MerRequest CafeRootResource)))
  (username <- (require-username req))
  (inp      <- (decode-body OrderIdInput-schema req))
  (let oid = (.order-id inp))
  (ord      <- (db-find-or-404 req get-pickup-order-by-id :id oid :not-found "order_not_found"))
  (require (== (.username ord) username) (mer:HttpForbidden "order_forbidden"))
  (require (== (.status ord) "placed")   (mer:HttpConflict "invalid_order_transition"))
  (db-exec req update-pickup-order-status :status "cancelled" :id oid)
  (updated <- (db-query-one req get-pickup-order-by-id :id oid))
  (eff:eff-succeed (order-row->json updated)))

;;; 4. POST /pickup/collect (Mode A: Owner `ready -> collected`, Mode B: Bar) -

(def-handler collect-order-view ((req (MerRequest CafeRootResource)))
  :renderer :response
  (username <- (require-username req))
  (inp      <- (decode-body CollectOrderInput-schema req))
  (match (.order-id inp)
    ((Some oid)
     (do
       (require (> oid 0) (mer:HttpBadRequest "invalid_order_id"))
       (ord <- (db-find-or-404 req get-pickup-order-by-id :id oid :not-found "order_not_found"))
       (require (== (.username ord) username) (mer:HttpForbidden "order_forbidden"))
       (require (== (.status ord) "ready")    (mer:HttpConflict "invalid_order_transition"))
       (db-exec req update-pickup-order-status :status "collected" :id oid)
       (updated <- (db-query-one req get-pickup-order-by-id :id oid))
       (render-json req (order-row->json updated))))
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
       (render-json req
         (CollectOrderJson "collected" (.id created) (.username created)
                           (.item-slug created) (.note created)))))))

;;; 5. POST /dashboard/orders/advance (Barista `placed -> preparing -> ready`)

(def-handler advance-order-view ((req (MerRequest CafeRootResource)))
  (inp <- (decode-body OrderIdInput-schema req))
  (let oid = (.order-id inp))
  (ord <- (db-find-or-404 req get-pickup-order-by-id :id oid :not-found "order_not_found"))
  (next-st <- (eff:eff-from-optional (fn () (mer:HttpConflict "invalid_order_transition"))
                                     (next-barista-status (.status ord))))
  (db-exec req update-pickup-order-status :status next-st :id oid)
  (updated <- (db-query-one req get-pickup-order-by-id :id oid))
  (eff:eff-succeed (order-row->json updated)))

;;; 6. GET /dashboard/stream (Live Datastar v1 SSE Telemetry Snapshot) --------

(def-handler dashboard-stream-view ((req (MerRequest CafeRootResource)))
  (pstats  <- (mer-lift (eff:runtime-process-stats)))
  (ver     <- (cafe-next-sse-seq!))
  (req-cnt <- (cafe-requests-served))
  (render-datastar-sse
   req (eff:ms 3000 ms)
   (singleton (Tuple "#runtime-snapshot"
                     (runtime-snapshot-sse-fragment pstats req-cnt ver)))
   (SseSignalsJson ver (eff:process-stats-pid pstats) (eff:process-stats-rss-bytes pstats)
                   cafe-active-ops-count True)))
