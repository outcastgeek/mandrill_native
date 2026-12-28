;;;; examples_cl/full_stack_cafe/handlers-core.lisp
;;;;
;;;; Core cross-cutting Pyramid handlers for Mandrill Cafe on `cl/effect_ring`:
;;;; - `BeforeRender` subscriber (`cafe-before-render`)
;;;; - Observability tween (`cafe-obs-tween`) incrementing Prometheus counter + `X-Cafe-Service`
;;;; - MultiView `EXCVIEW` exception handlers (API 401/403 distinction + localized HTML error pages)
;;;; - Root locale redirect (`/`) and RFC 6455 `/ws/pickup-queue` live queue-status feed.

(cl:in-package #:full-stack-cafe)

(def-fn %html-form-request? ((req (MerRequest CafeRootResource)) -> :bool)
  "True for a native browser form POST (urlencoded body or explicit `Accept: text/html`)."
  (let ((ct     (str:downcase (get-in req (:headers :content-type) "")))
        (accept (str:downcase (get-in req (:headers :accept) ""))))
    (or (str-starts-with? ct "application/x-www-form-urlencoded")
        (and (str-empty? ct) (str-contains? accept "text/html")))))

(mer:def-before-render cafe-before-render (req)
  (:locale (effective-locale req)))

(mer:def-tween cafe-obs-tween (next req)
  :over  :mer-db/retry-tween
  :under :ingress
  (cafe-inc-requests!)
  (web:web-prometheus-inc-counter
   "cafe_http_requests_total"
   "Total HTTP requests served by Mandrill Cafe"
   1)
  (with-span "full_stack_cafe::http" :kind :server
    (metric! :count :cafe_http_requests_total)
    (resp <- (next req))
    (log! :info "cafe-request " (get req :uri ""))
    (match (get resp :body)
      ((ring:BodyAlreadyStreamed) resp)
      (_ (assoc-in resp (:headers :x-cafe-service) cafe-service-name)))))

;;; Pyramid MultiView Exception Views (`EXCVIEW`) -----------------------------

(def-exception-handler cafe-api-forbidden (req _err)
  (authed? <- (eff:eff-catch-all (authenticated? req) (fn (_) (eff:eff-succeed False))))
  (json-error-exception-view
   req (if authed? (mer:HttpForbidden "forbidden") (mer:HttpUnauthorized "unauthorized"))))

(def-exception-handler cafe-html-not-found (req _err)
  (title  <- (t! req :error_not_found_title))
  (detail <- (t! req :error_not_found_desc :path (get req :uri)))
  (nav    <- (cafe-nav-state req))
  (links  <- (locale-links req "home"))
  (cafe-error-page req nav 404 title detail links))

(def-exception-handler cafe-html-unauthorized (req _err)
  (title  <- (t! req :error_unauthorized_title))
  (detail <- (t! req :error_unauthorized_desc))
  (nav    <- (cafe-nav-state req))
  (links  <- (locale-links req "home"))
  (cafe-error-page req nav 401 title detail links))

(def-exception-handler cafe-html-forbidden (req _err)
  (authed? <- (eff:eff-catch-all (authenticated? req) (fn (_) (eff:eff-succeed False))))
  (nav    <- (cafe-nav-state req))
  (links  <- (locale-links req "home"))
  (if authed?
      (do
        (title  <- (t! req :error_forbidden_title))
        (detail <- (t! req :error_forbidden_desc))
        (:status 403 :html (cafe-error-page req nav 403 title detail links)))
      (do
        (title  <- (t! req :error_unauthorized_title))
        (detail <- (t! req :error_unauthorized_desc))
        (:status 401 :html (cafe-error-page req nav 401 title detail links)))))

;;; Root Locale Redirect & Live Pickup Queue WebSocket ------------------------

(def-handler cafe-root-redirect (req)
  (dest <- (url-path req :home))
  (:status 302 :redirect dest :headers (:vary "Accept-Language")))

(def-fn ws-pickup-queue-message ((conn-id :u64) (text :string) -> (Effect MerEnv MerError Unit))
  "Answer a `queue-status` WebSocket frame with the live count of open drinks at the bar."
  (if (== text cafe-ws-queue-request-token)
      (do
        (_ <- (cafe-inc-ws-messages!))
        (env <- (eff:eff-ask))
        (match (mer:mer-env-sql-pool env)
          ((Some pool)
           (do
             (open-count <- (eff:eff-map-error into-mer-error (sql:pool-query-one pool count-open-barista-orders)))
             (encoded    <- (eff:eff-map-error into-mer-error
                                               (eff:json-encode (QueueStatusJson "queue_status" open-count))))
             (eff:eff-map-error into-mer-error (srv:server-ws-send-text conn-id encoded))))
          ((None)
           (eff:eff-fail (mer:HttpServiceUnavailable "database unavailable")))))
      (eff:eff-succeed Unit)))
