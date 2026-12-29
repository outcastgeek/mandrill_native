;;;; examples_cl/full_stack_cafe/smoke-test.lisp
;;;;
;;;; Comprehensive zero-port in-process smoke suite for `examples_cl/full_stack_cafe/`
;;;; (`full-stack-cafe-smoke:run-all-cafe-smoke-tests`):
;;;;   - Reversible Turso MVCC migrations (`up` / `down` / `up`, native `DROP COLUMN`) & idempotent seed
;;;;   - Root `302` locale negotiation (`en-US`, `fr`, `fr-CA`) + `Vary: Accept-Language`
;;;;   - 3-locale SSR HTML + Vite assets (`ETag` / `304`) + `/i18n/{file}` (`fr-CA` Quebec overrides + `304`)
;;;;   - Availability probes (`/live`, `/ready`, `/health`) + Prometheus `/metrics`
;;;;   - `identity_rs` register / login / method+URI CSRF / logout + strict `401`/`403` RBAC isolation
;;;;   - Order customization, exact pricing math (`$16.50`), strict `400`/`404`/`415` validation, cancel, advance, collect
;;;;   - Live 3-slot SQL HTML5 DSD Suspense (`/en-US/pickup/stream`) & Datastar v1 SSE (`/dashboard/stream`)
;;;;   - Live `identity_rs` RBAC Admin API (roles CRUD + step-up + `ConcurrencyStamp` conflict + accounts/claims)
;;;;   - Guaranteed 0-leak teardown (`MandrillShutdownReport`)

(in-package #:cl-user)

(unless (find-package '#:examples-bootstrap)
  (load (merge-pathnames #P"../bootstrap.lisp" (or *load-truename* *compile-file-truename*))))
(unless (find-package '#:full-stack-cafe)
  (examples-bootstrap:load-app :full-stack-cafe))

;;; Coalton Seed Verification Helper (`#:full-stack-cafe-smoke-ct`) -----------

(mer:def-app-package #:full-stack-cafe-smoke-ct
  (:local-nicknames (#:app #:full-stack-cafe)))

(cl:in-package #:full-stack-cafe-smoke-ct)

(mtest:def-effect-check verify-cafe-seed ((pool sql:SqlPool))
  ;; Run starter seed twice to prove idempotency
  (app:seed-cafe-data! pool)
  (app:seed-cafe-data! pool)
  (drinks <- (sql:pool-query pool app:list-menu-items :locale "en-US" :default-locale "en-US"))
  (assert-eq (count drinks) 4 "Expected 4 seeded drinks after idempotent seed-cafe-data!")
  (assert-true (== (app:menu-item-display-name drinks "oat-cortado") "Oat Cortado")
               "Expected English menu translation from cafe_menu_item_translations")
  (fr-drinks <- (sql:pool-query pool app:list-menu-items :locale "fr" :default-locale "en-US"))
  (assert-true (== (app:menu-item-display-name fr-drinks "oat-cortado") "Cortado à l'avoine")
               "Expected French menu translation from cafe_menu_item_translations")
  (roles <- (id:identity-list-roles))
  (assert-true (>= (count roles) 3) "Expected >= 3 seeded RBAC roles (customer, barista, operator)")
  (users <- (id:identity-list-users))
  (assert-true (>= (count users) 3) "Expected one seeded demo account per RBAC role"))

(def-fn encode-params-json ((p Params) -> (Effect MerEnv eff:RuntimeError :string))
  (eff:json-encode p))

;;; CL Smoke Test Runner (`#:full-stack-cafe-smoke`) --------------------------

(defpackage #:full-stack-cafe-smoke
  (:use #:cl)
  (:local-nicknames
   (#:cafe #:full-stack-cafe)
   (#:ct   #:full-stack-cafe-smoke-ct)
   (#:web  #:effect-server-web))
  (:import-from #:mer-testing
   #:def-smoke-suite #:def-smoke-check #:with-test-db
   #:test-get! #:test-post! #:test-call #:test-recent-logs #:test-inflight-ops
   #:test-inflight-fibers
   #:resp-status #:resp-header #:resp-header-alist #:resp-body
   #:assert-disabled-partitions #:assert-reversible-migrations! #:expect-http)
  (:export #:run-all-cafe-smoke-tests))

(in-package #:full-stack-cafe-smoke)

(defun %recent-spans (app)
  (effect-ring:test-run-effect
   app
   (coalton:coalton
    (coalton:the (effect:Effect mer:MerEnv effect:RuntimeError coalton:String)
                 (effect-otel:otel-recent-spans)))))

(defun %filter-allows-debug-p (app target)
  (effect-ring:test-run-effect
   app
   (coalton:coalton
    (coalton:the (effect:Effect mer:MerEnv effect:RuntimeError coalton:Boolean)
                 (effect-otel:otel-filter-allows?
                  (coalton:lisp (coalton:-> coalton:String) () target)
                  effect-otel:OtelLogDebug)))))

(defun %filter-allows-info-p (app target)
  (effect-ring:test-run-effect
   app
   (coalton:coalton
    (coalton:the (effect:Effect mer:MerEnv effect:RuntimeError coalton:Boolean)
                 (effect-otel:otel-filter-allows?
                  (coalton:lisp (coalton:-> coalton:String) () target)
                  effect-otel:OtelLogInfo)))))

(defun %configure-tracing! (app filter trace-ring-p)
  (effect-ring:test-run-effect
   app
   (coalton:coalton
    (coalton:the (effect:Effect mer:MerEnv effect:RuntimeError coalton:Unit)
                 (effect-otel:otel-configure-tracing
                  (coalton:lisp (coalton:-> coalton:String) () filter)
                  (coalton:lisp (coalton:-> coalton:Boolean) () trace-ring-p))))))

(defun %extract-cookie-header (resp)
  "Extract all `name=value` cookie pairs from `Set-Cookie` headers joined with `; `."
  (let ((pairs nil))
    (dolist (pair (resp-header-alist resp))
      (when (string-equal (car pair) "set-cookie")
        (let* ((raw (cdr pair))
               (semi (position #\; raw))
               (nv (string-trim '(#\Space #\Tab) (if semi (subseq raw 0 semi) raw))))
          (when (plusp (length nv))
            (push nv pairs)))))
    (format nil "~{~A~^; ~}" (nreverse pairs))))

(defun %parse-json-ast (body)
  "Parse JSON response BODY strictly via Rust RFC 8259 parser `effect-internal:parse-json-to-ast`."
  (let ((res (effect-internal:parse-json-to-ast body 16)))
    (assert (eq (car res) :ok) nil "Invalid JSON response: ~A (~A)" (cdr res) body)
    (cdr res)))

(defun %json-field (body key)
  "Read field KEY from parsed Rust JSON object AST."
  (let ((ast (%parse-json-ast body)))
    (when (eq (car ast) :object)
      (let ((pair (assoc key (cdr ast) :test #'string=)))
        (when pair (cdr (cdr pair)))))))

(defun %json-find-account-id (body target-username)
  "Find account `id` for TARGET-USERNAME from parsed Rust JSON accounts list AST."
  (let ((ast (%parse-json-ast body)))
    (when (eq (car ast) :object)
      (let ((accts (cdr (assoc "accounts" (cdr ast) :test #'string=))))
        (when (and accts (eq (car accts) :array))
          (dolist (obj (cdr accts))
            (when (eq (car obj) :object)
              (let ((u (cdr (assoc "username" (cdr obj) :test #'string=)))
                    (i (cdr (assoc "id" (cdr obj) :test #'string=))))
                (when (and u (string= (cdr u) target-username) i)
                  (return (cdr i)))))))))))

(defun %encode-json-payload (&rest kv-pairs)
  "Build a typed `effect:Params` payload preserving ints/bools/strings for Rust `JsonWriter` encoding."
  (let ((alist nil))
    (loop for (k v) on kv-pairs by #'cddr do
      (let ((kstr (if (keywordp k) (substitute #\_ #\- (string-downcase (symbol-name k))) (princ-to-string k))))
        (push (cons kstr v) alist)))
    (coalton:call-coalton-function effect:params-from-alist (nreverse alist))))

(defun %post-form (app uri body &key cookie)
  "Submit a native urlencoded browser form POST (Accept: text/html)."
  (let ((hdrs (list (cons "Host" "cafe.local")
                    (cons "Origin" "https://cafe.local")
                    (cons "Accept" "text/html")
                    (cons "Content-Type" "application/x-www-form-urlencoded"))))
    (when cookie (push (cons "Cookie" cookie) hdrs))
    (test-post! app uri :headers hdrs :body body)))

(defun %body-has? (resp needle)
  (not (null (search needle (resp-body resp)))))

(defun %fetch-csrf (app cookie uri &optional (method "POST"))
  (let* ((resp (test-get! app "/identity/csrf"
                          :query (format nil "method=~A&uri=~A" method uri)
                          :headers (list (cons "Cookie" cookie))))
         (tok  (%json-field (resp-body resp) "csrf_token")))
    (assert (= (resp-status resp) 200) nil "GET /identity/csrf failed: ~D ~A" (resp-status resp) (resp-body resp))
    (assert (and tok (plusp (length tok))) nil "Missing csrf_token in ~A" (resp-body resp))
    tok))

(defun %post-json (app uri json-body &key cookie csrf)
  (let ((hdrs (list (cons "Host" "cafe.local")
                    (cons "Origin" "https://cafe.local")
                    (cons "Content-Type" "application/json")))
        (payload (if (stringp json-body)
                     json-body
                     (mer-testing:test-run-effect
                      app (coalton:call-coalton-function #'ct:encode-params-json json-body)))))
    (when cookie (push (cons "Cookie" cookie) hdrs))
    (when csrf   (push (cons "X-CSRF-Token" csrf) hdrs))
    (test-post! app uri :headers hdrs :body payload)))

(def-smoke-suite run-all-cafe-smoke-tests (&key db-path)
  (assert-disabled-partitions cafe:*cafe-app* :rayon :cms)
  (assert (not (null (mer:mer-app-spec-server-config cafe:*cafe-app*))) nil
          "Expected :server config on *cafe-app*")
  (assert (not (null (mer:mer-app-spec-html-config cafe:*cafe-app*))) nil
          "Expected :html config on *cafe-app*")
  (let ((vite-css  (web:asset-url "assets/styles/cafe.css" cafe:*cafe-vite*))
        (vite-home (web:asset-url "assets/js/home.js" cafe:*cafe-vite*))
        (vite-menu (web:asset-url "assets/js/menu.js" cafe:*cafe-vite*)))
    (with-test-db (app pool cafe:*cafe-app*
                   :db-path db-path
                   :migrations cafe:*cafe-migrations*
                   :identity-signing-key "full-stack-cafe-smoke-signing-key-32b!")

      ;; 1. Reversible Turso MVCC migrations (up -> down -> up) + idempotent seed
      (def-smoke-check "Turso MVCC reversible migrations (native DROP COLUMN) & idempotent starter seed"
        (assert-reversible-migrations! app pool cafe:*cafe-migrations*)
        (test-call app #'ct:verify-cafe-seed pool))

      ;; 2. Root locale redirect (`en-US` default & `fr-CA` negotiation)
      (def-smoke-check "Root / 302 locale negotiation (en-US, fr, fr-CA)"
        (expect-http (test-get! app "/")
                     :status 302
                     :headers '(:location "/en-US" :vary "Accept-Language"))
        (expect-http (test-get! app "/" :headers '(("Accept-Language" . "fr-CA,fr;q=0.9,en;q=0.5")))
                     :status 302
                     :headers '(:location "/fr-CA" :vary "Accept-Language")))

      ;; 3. 3-locale SSR HTML, Menu cache miss->hit, Vite assets, & /i18n/fr-CA.json ETag/304
      (def-smoke-check "3-locale SSR Home/Menu, Vite assets (ETag/304), & /i18n/fr-CA.json"
        (let ((home (test-get! app "/en-US")))
          (expect-http home
                       :status 200
                       :headers '(:x-cafe-service "full-stack-cafe")
                       :body (list "Mandrill Cafe" "Oat Cortado" vite-css vite-home
                                   "drink-customizer-dialog" "order-bag-drawer"
                                   "Good coffee, ready when you are." "hreflang=\"fr\""
                                   "Français" "Every day · 7:00–18:00"))
          (assert (not (%body-has? home "MemoryPlan")) nil "Home exposed MemoryPlan telemetry")
          (assert (not (%body-has? home "WebSocket Order Console")) nil "Home exposed old WebSocket console")
          (assert (not (%body-has? home "Explore the Full Stack")) nil "Home exposed architecture tour"))
        (expect-http (test-get! app "/fr")
                     :status 200
                     :body (list "Cortado à l'avoine" "Commandez à" "Langue"))
        (expect-http (test-get! app "/fr-CA")
                     :status 200
                     :body (list "Café Mandrill Montréal" "Votre sac" "Aller au contenu principal"))
        (expect-http (test-get! app "/en-US/menu")
                     :status 200
                     :headers '(:x-cafe-cache "miss")
                     :body (list "menu-board" vite-menu "Seasonal Maple Cold Brew" "Live pickup queue"))
        (expect-http (test-get! app "/en-US/menu")
                     :status 200
                     :headers '(:x-cafe-cache "hit"))
        (let* ((css-r (test-get! app vite-css))
               (etag  (resp-header css-r "etag")))
          (expect-http css-r :status 200 :headers '(:content-type "text/css"))
          (assert (and etag (plusp (length etag))) nil "Missing ETag on Vite CSS")
          (expect-http (test-get! app vite-css :headers (list (cons "If-None-Match" etag)))
                       :status 304))
        (let* ((i18n-r (test-get! app "/i18n/fr-CA.json"))
               (etag   (resp-header i18n-r "etag")))
          (expect-http i18n-r :status 200 :body (list "Café Mandrill Montréal" "Votre sac" "Mes commandes"))
          (assert (and etag (plusp (length etag))) nil "Missing ETag on /i18n/fr-CA.json")
          (expect-http (test-get! app "/i18n/fr-CA.json" :headers (list (cons "If-None-Match" etag)))
                       :status 304))
        (expect-http (test-get! app "/i18n/unknown.json") :status 404))

      ;; 4. Availability probes & Prometheus /metrics
      (def-smoke-check "Availability probes (/live, /ready, /health) & Prometheus /metrics"
        (expect-http (test-get! app "/live")   :status 200 :body (list "\"role\":\"liveness\"" "\"status\":\"ok\""))
        (expect-http (test-get! app "/ready")  :status 200 :body (list "\"orders-database\"" "\"available\""))
        (expect-http (test-get! app "/health") :status 200 :body (list "\"accepting_traffic\":true"))
        (expect-http (test-get! app "/metrics") :status 200 :body (list "cafe_http_requests_total"))
        (assert (search "cafe-request " (test-recent-logs app)) () "Expected CL log in test-recent-logs"))

      ;; 5. Auth, strict RBAC isolation, pricing math, strict validation, & order lifecycle
      (let ((alice-cookie nil)
            (op-cookie nil)
            (placed-order-id nil)
            (cancel-order-id nil))
        (def-smoke-check "Unauthenticated 401 gates, customer register/login/CSRF, & 403 RBAC isolation"
          (expect-http (test-get! app "/en-US/pickup") :status 401 :body (list "Sign in required"))
          (expect-http (test-get! app "/en-US/pickup/orders/stream") :status 401)
          (expect-http (test-get! app "/en-US/pickup/board/stream") :status 401)
          (expect-http (%post-json app "/orders" "{\"item\":\"espresso\"}") :status 401)
          (expect-http (%post-json app "/identity/register"
                                   "{\"username\":\"alice\",\"password\":\"Alice-Pass-2026!\",\"role\":\"operator\"}")
                       :status 201
                       :body (list "\"registered\":true" "\"role\":\"customer\""))
          (expect-http (%post-json app "/identity/register"
                                   "{\"username\":\"alice\",\"password\":\"Alice-Pass-2026!\"}")
                       :status 409)
          (expect-http (%post-json app "/identity/login"
                                   "{\"username\":\"alice\",\"password\":\"WrongPass!\"}")
                       :status 401)
          (let ((lr (%post-json app "/identity/login"
                                "{\"username\":\"alice\",\"password\":\"Alice-Pass-2026!\"}")))
            (expect-http lr :status 200 :body (list "\"authenticated\":true" "\"username\":\"alice\""))
            (setf alice-cookie (%extract-cookie-header lr))
            (assert (plusp (length alice-cookie)) nil "Expected session Set-Cookie for alice"))
          ;; Customer cannot access operator dashboard, barista queue, or admin APIs
          (expect-http (test-get! app "/en-US/dashboard" :headers (list (cons "Cookie" alice-cookie))) :status 403)
          (expect-http (test-get! app "/orders" :query "scope=barista" :headers (list (cons "Cookie" alice-cookie)))
                       :status 403)
          (expect-http (test-get! app "/admin/roles" :headers (list (cons "Cookie" alice-cookie))) :status 403))

        (def-smoke-check "Order customization pricing ($16.50), strict 400/404/415/403 validation, & cancel"
          (let ((csrf (%fetch-csrf app alice-cookie "/orders")))
            ;; Missing / bad CSRF rejected
            (expect-http (%post-json app "/orders" "{\"item\":\"espresso\"}" :cookie alice-cookie) :status 403)
            ;; Unsupported Content-Type rejected 415
            (expect-http (test-post! app "/orders"
                                     :headers (list (cons "Host" "cafe.local")
                                                    (cons "Origin" "https://cafe.local")
                                                    (cons "Cookie" alice-cookie)
                                                    (cons "X-CSRF-Token" csrf)
                                                    (cons "Content-Type" "text/plain"))
                                     :body "espresso")
                         :status 415)
            ;; Strict validation (zero silent clamps)
            (expect-http (%post-json app "/orders"
                                     "{\"item\":\"espresso\",\"quantity\":99}"
                                     :cookie alice-cookie :csrf csrf)
                         :status 400 :body (list "invalid_quantity"))
            (expect-http (%post-json app "/orders"
                                     "{\"item\":\"espresso\",\"size\":\"venti\"}"
                                     :cookie alice-cookie :csrf csrf)
                         :status 400 :body (list "invalid_size"))
            (expect-http (%post-json app "/orders"
                                     "{\"item\":\"unicorn-latte\"}"
                                     :cookie alice-cookie :csrf csrf)
                         :status 404 :body (list "unknown_menu_item"))
            ;; Exact pricing: oat-cortado (475) + large (150) + oat (75) + extra_shot (125) = 825 * 2 = 1650 ($16.50)
            (let ((pr (%post-json app "/orders"
                                  "{\"item\":\"oat-cortado\",\"size\":\"large\",\"temperature\":\"iced\",\"milk\":\"oat\",\"extra_shot\":true,\"quantity\":2,\"note\":\"extra foam\"}"
                                  :cookie alice-cookie :csrf csrf)))
              (expect-http pr :status 201
                              :body (list "\"unit_price_cents\":825"
                                          "\"total_price_cents\":1650"
                                          "\"formatted_total\":\"$16.50\""
                                          "\"status\":\"placed\""))
              (setf placed-order-id (%json-field (resp-body pr) "order_id"))
              (assert (and placed-order-id (> placed-order-id 0)) nil "Missing order_id"))
            ;; Second order -> cancel
            (let ((pr2 (%post-json app "/orders" (%encode-json-payload :item "espresso") :cookie alice-cookie :csrf csrf)))
              (expect-http pr2 :status 201)
              (setf cancel-order-id (%json-field (resp-body pr2) "order_id")))
            (let ((cancel-csrf (%fetch-csrf app alice-cookie "/orders/cancel")))
              (expect-http (%post-json app "/orders/cancel"
                                       (%encode-json-payload :order-id cancel-order-id)
                                       :cookie alice-cookie :csrf cancel-csrf)
                           :status 200 :body (list "\"status\":\"cancelled\""))
              (expect-http (%post-json app "/orders/cancel"
                                       (%encode-json-payload :order-id cancel-order-id)
                                       :cookie alice-cookie :csrf cancel-csrf)
                           :status 409 :body (list "invalid_order_transition")))))

        (def-smoke-check "Barista advance lifecycle, live customer/board/dashboard Datastar SSE, & DSD Suspense"
          (let ((lr (%post-json app "/identity/login"
                                (%encode-json-payload :username "cafe_operator" :password "CafeOperator-2026!"))))
            (expect-http lr :status 200)
            (setf op-cookie (%extract-cookie-header lr)))
          ;; Barista queue sees alice's placed order
          (expect-http (test-get! app "/orders" :query "scope=barista"
                                  :headers (list (cons "Cookie" op-cookie)))
                       :status 200 :body (list "\"item\":\"oat-cortado\""))
          ;; Advance placed -> preparing -> ready -> 409
          (let ((adv-csrf (%fetch-csrf app op-cookie "/dashboard/orders/advance")))
            (expect-http (%post-json app "/dashboard/orders/advance"
                                     (%encode-json-payload :order-id placed-order-id)
                                     :cookie op-cookie :csrf adv-csrf)
                         :status 200 :body (list "\"status\":\"preparing\""))
            (expect-http (%post-json app "/dashboard/orders/advance"
                                     (%encode-json-payload :order-id placed-order-id)
                                     :cookie op-cookie :csrf adv-csrf)
                         :status 200 :body (list "\"status\":\"ready\""))
            (expect-http (%post-json app "/dashboard/orders/advance"
                                     (%encode-json-payload :order-id placed-order-id)
                                     :cookie op-cookie :csrf adv-csrf)
                         :status 409))
          ;; Customer order page and pickup board receive live Datastar SSE patches
          (let ((orders-sse (test-get! app "/en-US/pickup/orders/stream"
                                       :query "once=1"
                                       :headers (list (cons "Cookie" alice-cookie)))))
            (expect-http orders-sse
                         :status 200
                         :headers '(:content-type "text/event-stream")
                         :body (list "event: datastar-patch-elements"
                                     "event: datastar-patch-signals"
                                     "selector #pickup-orders-body"
                                     "selector #live-queue-status"
                                     "status-ready" "1 drink in the queue"
                                     "\"order_count\":2"))
            (assert (%body-has? orders-sse
                                (format nil "data-collect-order-id=\"~D\"" placed-order-id))
                    nil "Customer SSE did not include ready collect action"))
          (expect-http (test-get! app "/en-US/pickup/board/stream"
                                  :query "once=1"
                                  :headers (list (cons "Cookie" alice-cookie)))
                       :status 200
                       :headers '(:content-type "text/event-stream")
                       :body (list "event: datastar-patch-elements"
                                   "selector #pickup-stream-orders"
                                   "selector #pickup-stream-specials"
                                   "selector #pickup-stream-barista"
                                   "status-ready" "\"open_orders\":1"))
          ;; Alice collects ready order (Mode A) & direct counter collect (Mode B)
          (let ((col-csrf (%fetch-csrf app alice-cookie "/pickup/collect")))
            (expect-http (%post-json app "/pickup/collect"
                                     (%encode-json-payload :order-id placed-order-id)
                                     :cookie alice-cookie :csrf col-csrf)
                         :status 200 :body (list "\"status\":\"collected\""))
            (expect-http (%post-json app "/pickup/collect"
                                     (%encode-json-payload :item "matcha-latte" :note "at counter")
                                     :cookie alice-cookie :csrf col-csrf)
                         :status 200 :body (list "\"status\":\"collected\"" "\"item\":\"matcha-latte\"")))
          ;; Customer orders page & 3-slot HTML5 DSD pickup board
          (let ((pickup (test-get! app "/en-US/pickup" :headers (list (cons "Cookie" alice-cookie)))))
            (expect-http pickup :status 200
                         :body (list "pickup-orders" "orders-list" "Oat Cortado" "Live pickup queue"
                                     "Open live pickup board"
                                     "data-pickup-orders-stream=\"/en-US/pickup/orders/stream\""
                                     "pickup-live-status"))
            (assert (not (%body-has? pickup "place-order-form")) nil "Duplicate order form returned to My orders")
            (assert (not (%body-has? pickup "Direct Counter Pickup")) nil "Counter form leaked to My orders"))
          (expect-http (test-get! app "/en-US/pickup/orders/stream"
                                  :query "once=1"
                                  :headers (list (cons "Cookie" alice-cookie)))
                       :status 200
                       :headers '(:content-type "text/event-stream")
                       :body (list "selector #pickup-orders-body"
                                   "selector #live-queue-status"
                                   "status-collected" "No wait right now"
                                   "\"order_count\":3"))
          (expect-http (test-get! app "/en-US/pickup/stream" :headers (list (cons "Cookie" alice-cookie)))
                       :status 200
                       :body (list "shadowrootmode=\"open\""
                                   "name=\"active-orders\""
                                   "name=\"menu-specials\""
                                   "name=\"barista-queue\""
                                   "slot=\"active-orders\""
                                   "slot=\"menu-specials\""
                                   "slot=\"barista-queue\""
                                   "Oat Cortado" "Live pickup board"
                                   "data-pickup-board-stream=\"/en-US/pickup/board/stream\""
                                   "pickup-board-live-status"))
          ;; Barista counter & live Datastar SSE queue stream
          (let ((dash (test-get! app "/en-US/dashboard" :headers (list (cons "Cookie" op-cookie)))))
            (expect-http dash :status 200 :body (list "operator-dashboard" "barista-queue"
                                                      "barista-queue-list" "Barista counter"
                                                      "barista-collected-count"))
            (assert (not (%body-has? dash "runtime-snapshot")) nil "Dashboard exposed telemetry snapshot")
            (assert (not (%body-has? dash "Prometheus")) nil "Dashboard exposed Prometheus link"))
          (expect-http (test-get! app "/dashboard/stream" :query "once=1" :headers (list (cons "Cookie" op-cookie)))
                       :status 200
                       :headers '(:content-type "text/event-stream")
                       :body (list "event: datastar-patch-elements"
                                   "event: datastar-patch-signals"
                                   "#barista-queue-list"
                                   "#barista-open-count"
                                   "#barista-collected-count"
                                   "\"open_orders\":"))
          (assert (not (%body-has? (test-get! app "/dashboard/stream" :query "once=1" :headers (list (cons "Cookie" op-cookie)))
                                   "#runtime-snapshot"))
                  nil "SSE stream still patches telemetry snapshot"))

        (def-smoke-check "SSR doctype/accessibility markup, native HTML forms, role-aware login redirect, & SSE patches"
          ;; Anonymous home: doctype, skip link, aria-current, permission-aware nav (no staff/admin link)
          (let ((home (test-get! app "/en-US")))
            (expect-http home :status 200 :body (list "<!DOCTYPE html>" "skip-link" "aria-current=\"page\""
                                                      "hreflang=\"fr-CA\"" "Français (Canada)"))
            (assert (not (%body-has? home "href=\"/en-US/admin/roles\"")) nil "Anonymous home exposed admin nav")
            (assert (not (%body-has? home "href=\"/en-US/dashboard\"")) nil "Anonymous home exposed staff nav")
            (assert (%body-has? home "data-customize-slug=\"oat-cortado\"") nil "Missing customizer trigger"))
          ;; Login tabs must contain native buttons
          (let ((login-page (test-get! app "/en-US/login")))
            (expect-http login-page :status 200
                         :body (list "<ui-tabs-tab value=\"signin\"><button type=\"button\""
                                     "<ui-tabs-tab value=\"register\"><button type=\"button\"")))
          ;; Native form registration -> 303 to localized login page
          (let* ((reg ( %post-form app "/identity/register"
                                   "username=bob_form&password=Bob-Form-Pass-2026!"))
                 (reg-cookie (%extract-cookie-header reg)))
            (expect-http reg :status 303 :headers '(:location "/en-US/login"))
            (expect-http (test-get! app "/en-US/login" :headers (list (cons "Cookie" reg-cookie)))
                         :status 200 :body (list "Account bob_form created. Sign in to continue.")))
          ;; Native form login as customer -> 303 to localized pickup page + session cookie
          (let* ((lr (%post-form app "/identity/login"
                                 "username=bob_form&password=Bob-Form-Pass-2026!"))
                 (bob-cookie (%extract-cookie-header lr)))
            (expect-http lr :status 303 :headers '(:location "/en-US/pickup"))
            (assert (plusp (length bob-cookie)) nil "Missing Set-Cookie for native customer login")
            (let ((pickup (test-get! app "/en-US/pickup" :headers (list (cons "Cookie" bob-cookie)))))
              (expect-http pickup :status 200
                           :body (list "<!DOCTYPE html>" "pickup-orders"
                                       "You haven&#39;t placed any orders yet."))
              (let ((bob-sse (test-get! app "/en-US/pickup/orders/stream"
                                        :query "once=1"
                                        :headers (list (cons "Cookie" bob-cookie)))))
                (expect-http bob-sse :status 200
                             :body (list "selector #pickup-orders-body"
                                         "You haven&#39;t placed any orders yet."
                                         "\"order_count\":0"))
                (assert (not (%body-has? bob-sse "Oat Cortado"))
                        nil "Customer SSE leaked another customer's orders")))
            (let ((tok (%fetch-csrf app bob-cookie "/orders")))
              (let* ((placed (%post-form app "/orders"
                                         (format nil "csrf_token=~A&item=espresso&size=medium&temperature=hot&milk=whole&quantity=1&note=form-order" tok)
                                         :cookie bob-cookie))
                     (flash-cookie (%extract-cookie-header placed)))
                (expect-http placed :status 303 :headers '(:location "/en-US/pickup"))
                (expect-http (test-get! app "/en-US/pickup"
                                        :headers (list (cons "Cookie"  (concatenate 'string bob-cookie "; " flash-cookie))))
                             :status 200 :body (list "ready at the counter."))))
            (expect-http (test-get! app "/orders" :headers (list (cons "Cookie" bob-cookie)))
                         :status 200 :body (list "\"status\":\"placed\"" "form-order")))
          ;; Native form operator login -> 303 to dashboard (role-aware)
          (let* ((olr (%post-form app "/identity/login"
                                  "username=cafe_operator&password=CafeOperator-2026!"))
                 (form-op-cookie (%extract-cookie-header olr)))
            (expect-http olr :status 303 :headers '(:location "/en-US/dashboard"))
            (assert (plusp (length form-op-cookie)) nil "Missing Set-Cookie for native operator login")
            (let ((roles-page (test-get! app "/en-US/admin/roles" :headers (list (cons "Cookie" form-op-cookie)))))
              (expect-http roles-page :status 200
                           :body (list "<!DOCTYPE html>" "/static/js/admin." "admin-create-role-form"
                                       "<ui-field" "name=\"csrf_token\"")))
            (let ((admin-tok (%fetch-csrf app form-op-cookie "/admin/roles")))
              (let* ((created (%post-form app "/admin/roles"
                                          (format nil "csrf_token=~A&name=form_role&password=CafeOperator-2026!" admin-tok)
                                          :cookie form-op-cookie))
                     (flash-cookie (%extract-cookie-header created)))
                (expect-http created :status 303 :headers '(:location "/en-US/admin/roles"))
                (expect-http (test-get! app "/en-US/admin/roles"
                                        :headers (list (cons "Cookie"  (concatenate 'string form-op-cookie "; " flash-cookie))))
                             :status 200 :body (list "Role form_role created.")))
              (expect-http (test-get! app "/admin/roles" :headers (list (cons "Cookie" form-op-cookie)))
                           :status 200 :body (list "\"name\":\"form_role\""))))
          )

        (def-smoke-check "Pre-seeded role accounts and login-page demo account cards"
          (expect-http (test-get! app "/en-US/login")
                       :status 200
                       :body (list "demo-accounts" "cafe_operator" "cafe_barista" "cafe_customer"
                                   "Manage roles" "Use barista counter" "Place orders"))
          (let* ((br (%post-form app "/identity/login"
                                 "username=cafe_barista&password=CafeBarista-2026!"))
                 (br-cookie (%extract-cookie-header br)))
            (expect-http br :status 303 :headers '(:location "/en-US/dashboard"))
            (assert (plusp (length br-cookie)) nil "Missing Set-Cookie for seeded barista login")
            (expect-http (test-get! app "/en-US/dashboard" :headers (list (cons "Cookie" br-cookie)))
                         :status 200 :body (list "Barista counter"))
            (expect-http (test-get! app "/en-US/admin/roles" :headers (list (cons "Cookie" br-cookie)))
                         :status 403))
          (let* ((cu (%post-form app "/identity/login"
                                 "username=cafe_customer&password=CafeCustomer-2026!"))
                 (cu-cookie (%extract-cookie-header cu)))
            (expect-http cu :status 303 :headers '(:location "/en-US/pickup"))
            (assert (plusp (length cu-cookie)) nil "Missing Set-Cookie for seeded customer login")
            (expect-http (test-get! app "/en-US/pickup" :headers (list (cons "Cookie" cu-cookie)))
                         :status 200 :body (list "pickup-orders"))
            (expect-http (test-get! app "/en-US/dashboard" :headers (list (cons "Cookie" cu-cookie)))
                         :status 403)
            (expect-http (test-get! app "/en-US/admin/roles" :headers (list (cons "Cookie" cu-cookie)))
                         :status 403)))

        (def-smoke-check "Live identity_rs RBAC Admin API (roles CRUD, step-up, ConcurrencyStamp, accounts) & logout"
          (expect-http (test-get! app "/en-US/admin/roles" :headers (list (cons "Cookie" op-cookie)))
                       :status 200 :body (list "admin-create-role-form" "operator"))
          (expect-http (test-get! app "/en-US/admin/accounts" :headers (list (cons "Cookie" op-cookie)))
                       :status 200 :body (list "admin-assign-role-form" "cafe_operator" "alice"))
          (expect-http (test-get! app "/admin/roles" :headers (list (cons "Cookie" op-cookie)))
                       :status 200 :body (list "\"name\":\"operator\"" "\"name\":\"barista\"" "\"name\":\"customer\""))
          ;; Create role requires step-up password
          (let ((create-csrf (%fetch-csrf app op-cookie "/admin/roles")))
            (expect-http (%post-json app "/admin/roles" "{\"name\":\"roaster\"}"
                                     :cookie op-cookie :csrf create-csrf)
                         :status 401 :body (list "stepup_password_required"))
            (expect-http (%post-json app "/admin/roles"
                                     "{\"name\":\"roaster\",\"password\":\"wrong\"}"
                                     :cookie op-cookie :csrf create-csrf)
                         :status 401 :body (list "stepup_invalid_credentials"))
            (let* ((cr (%post-json app "/admin/roles"
                                   (%encode-json-payload :name "roaster" :password "CafeOperator-2026!")
                                   :cookie op-cookie :csrf create-csrf))
                   (rid   (%json-field (resp-body cr) "id"))
                   (stamp (%json-field (resp-body cr) "concurrency_stamp")))
              (expect-http cr :status 201 :body (list "\"name\":\"roaster\""))
              (assert (and rid stamp) nil "Missing id/stamp in ~A" (resp-body cr))
              ;; Stale ConcurrencyStamp rejected 409, valid stamp succeeds 200
              (let ((ren-csrf (%fetch-csrf app op-cookie "/admin/roles/rename")))
                (expect-http (%post-json app "/admin/roles/rename"
                                         (%encode-json-payload :role-id rid :new-name "head_roaster"
                                                               :concurrency-stamp "stale-stamp"
                                                               :password "CafeOperator-2026!")
                                         :cookie op-cookie :csrf ren-csrf)
                             :status 409)
                (let* ((rr (%post-json app "/admin/roles/rename"
                                       (%encode-json-payload :role-id rid :new-name "head_roaster"
                                                             :concurrency-stamp stamp
                                                             :password "CafeOperator-2026!")
                                       :cookie op-cookie :csrf ren-csrf))
                       (new-stamp (%json-field (resp-body rr) "concurrency_stamp")))
                  (expect-http rr :status 200 :body (list "\"name\":\"head_roaster\""))
                  ;; Role claim add/remove
                  (let ((ac-csrf (%fetch-csrf app op-cookie "/admin/roles/claims/add"))
                        (rc-csrf (%fetch-csrf app op-cookie "/admin/roles/claims/remove"))
                        (del-csrf (%fetch-csrf app op-cookie "/admin/roles/delete")))
                    (expect-http (%post-json app "/admin/roles/claims/add"
                                             (%encode-json-payload :role-id rid :claim-type "permission"
                                                                   :claim-value "roast.manage"
                                                                   :concurrency-stamp new-stamp)
                                             :cookie op-cookie :csrf ac-csrf)
                                 :status 200)
                    (expect-http (%post-json app "/admin/roles/claims/remove"
                                             (%encode-json-payload :role-id rid :claim-type "permission"
                                                                   :claim-value "roast.manage")
                                             :cookie op-cookie :csrf rc-csrf)
                                 :status 200)
                    ;; Account list + assign/revoke role + add/remove claim
                    (let* ((ar (test-get! app "/admin/accounts" :headers (list (cons "Cookie" op-cookie))))
                           (alice-id (%json-find-account-id (resp-body ar) "alice")))
                      (expect-http ar :status 200 :body (list "\"username\":\"alice\"" "\"username\":\"cafe_operator\""))
                      (assert alice-id nil "Could not locate alice user_id in ~A" (resp-body ar))
                      (let ((as-csrf (%fetch-csrf app op-cookie "/admin/accounts/roles/assign"))
                            (rv-csrf (%fetch-csrf app op-cookie "/admin/accounts/roles/revoke"))
                            (uc-add  (%fetch-csrf app op-cookie "/admin/accounts/claims/add"))
                            (uc-rem  (%fetch-csrf app op-cookie "/admin/accounts/claims/remove")))
                        (expect-http (%post-json app "/admin/accounts/roles/assign"
                                                 (%encode-json-payload :user-id alice-id :role-name "head_roaster")
                                                 :cookie op-cookie :csrf as-csrf)
                                     :status 200)
                        (expect-http (%post-json app "/admin/accounts/roles/revoke"
                                                 (%encode-json-payload :user-id alice-id :role-name "head_roaster")
                                                 :cookie op-cookie :csrf rv-csrf)
                                     :status 200)
                        (expect-http (%post-json app "/admin/accounts/claims/add"
                                                 (%encode-json-payload :user-id alice-id :claim-type "tier" :claim-value "vip")
                                                 :cookie op-cookie :csrf uc-add)
                                     :status 200)
                        (expect-http (%post-json app "/admin/accounts/claims/remove"
                                                 (%encode-json-payload :user-id alice-id :claim-type "tier" :claim-value "vip")
                                                 :cookie op-cookie :csrf uc-rem)
                                     :status 200)))
                    ;; Delete role with step-up
                    (expect-http (%post-json app "/admin/roles/delete"
                                             (%encode-json-payload :role-id rid :password "CafeOperator-2026!")
                                             :cookie op-cookie :csrf del-csrf)
                                 :status 200))))))
          ;; Logout revokes session
          (let ((lo-csrf (%fetch-csrf app op-cookie "/identity/logout")))
            (expect-http (%post-json app "/identity/logout" "{}" :cookie op-cookie :csrf lo-csrf)
                         :status 200 :body (list "\"logged_out\":true"))
            (expect-http (test-get! app "/admin/roles" :headers (list (cons "Cookie" op-cookie)))
                         :status 401)))

        (def-smoke-check "Quiet SRE logging defaults & EventRing in-flight snapshot"
          (expect-http (test-get! app "/ready") :status 200)
          (let ((logs (test-recent-logs app))
                (inflight (test-inflight-ops app))
                (fibers (test-inflight-fibers app)))
            (assert (search "cafe-request /ready" logs) nil
                    "Expected CL cafe-request log in Cafe logs, got: ~S" logs)
            (assert (not (search "mandrill_runtime::event_ring" logs)) nil
                    "Quiet default telemetry must not spam event_ring debug logs, got: ~S" logs)
            (assert (not (search "effect::fiber" logs)) nil
                    "Quiet default telemetry must not spam effect::fiber debug logs, got: ~S" logs)
            (assert (and (search "ring_depth=" inflight) (search "in_flight=" inflight)) nil
                    "Expected EventRing inflight TSV snapshot, got: ~S" inflight)
            (assert (and (listp fibers) (plusp (length fibers))) nil
                    "Expected active CL fiber task snapshot via test-inflight-fibers, got: ~S" fibers))
          (assert (not (%filter-allows-debug-p app "effect::fiber")) nil
                  "Quiet default must deny effect::fiber DEBUG")
          (assert (%filter-allows-info-p app "full_stack_cafe") nil
                  "Quiet default must allow full_stack_cafe INFO")
          (let ((spans (%recent-spans app)))
            (assert (and (stringp spans) (search "full_stack_cafe::http" spans)) nil
                    "Expected full_stack_cafe::http span in otel-recent-spans, got: ~S" spans))
          (%configure-tracing!
           app "warn,effect::fiber=debug,mandrill_runtime::event_ring=debug,effect_ring::access=info,full_stack_cafe=info" t)
          (assert (%filter-allows-debug-p app "effect::fiber") nil
                  "Opt-in verbose filter must allow effect::fiber DEBUG")
          (assert (%filter-allows-info-p app "effect_ring::access") nil
                  "Opt-in verbose filter must allow effect_ring::access INFO")
          (expect-http (test-get! app "/ready") :status 200)
          (let ((vlogs (test-recent-logs app)))
            (assert (search "ring.access" vlogs) nil
                    "Expected structured ring.access log under opt-in filter, got: ~S" vlogs)))))))

(when (member "--run" sb-ext:*posix-argv* :test #'string=)
  (run-all-cafe-smoke-tests))
