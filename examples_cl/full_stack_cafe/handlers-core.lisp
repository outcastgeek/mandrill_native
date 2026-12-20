;;;; examples_cl/full_stack_cafe/handlers-core.lisp
;;;;
;;;; Core cross-cutting Pyramid handlers for Full-Stack Cafe:
;;;; - `BeforeRender` subscriber (`cafe-before-render`) injecting `:roast-batch` & `:locale`
;;;; - Observability tween (`cafe-obs-tween`) incrementing Prometheus counter + `X-Cafe-Service`
;;;; - MultiView `EXCVIEW` exception handlers (API 401/403 distinction + localized HTML error pages)
;;;; - Root locale redirect (`/`) and RFC 6455 `/ws/orders` echo handler.

(cl:in-package #:full-stack-cafe)

(eff:def-const cafe-roast-batch :string "2026-Q4-Single-Origin-Ethiopia")

;;; Pyramid `BeforeRender` Subscriber & Observability Tween -------------------

(mer:def-before-render cafe-before-render (req)
  (:roast-batch cafe-roast-batch)
  (:locale      (effective-locale req)))

(mer:def-tween cafe-obs-tween (next req)
  :over  :mer-db/retry-tween
  :under :ingress
  (_ <- (cafe-inc-requests!))
  (_ <- (eff:eff-ignore
         (web:web-prometheus-inc-counter
          "cafe_http_requests_total"
          "Total HTTP requests served by Full-Stack Cafe"
          1)))
  (resp <- (next req))
  (if (== (mer:response-flags resp) srv:+response-flag-streamed-handled+)
      (eff:eff-succeed resp)
      (eff:eff-succeed (with-header resp :x-cafe-service cafe-service-name))))

;;; Pyramid MultiView Exception Views (`EXCVIEW`) -----------------------------

(def-exception-handler cafe-api-forbidden ((req (MerRequest CafeRootResource)) _err)
  (authed? <- (eff:eff-catch-all (authenticated? req) (fn (_) (eff:eff-succeed False))))
  (json-error-exception-view
   req (if authed? (mer:HttpForbidden "forbidden") (mer:HttpUnauthorized "unauthorized"))))

(def-exception-handler cafe-html-not-found ((req (MerRequest CafeRootResource)) _err)
  (links <- (locale-links req "home"))
  (eff:eff-succeed
   (cafe-error-page req 404 "Not Found" (cat "No route matched " (req-path req)) links)))

(def-exception-handler cafe-html-unauthorized ((req (MerRequest CafeRootResource)) _err)
  (links <- (locale-links req "home"))
  (eff:eff-succeed
   (cafe-error-page req 401 "Sign In Required" "Please sign in to access this workspace." links)))

(def-exception-handler cafe-html-forbidden ((req (MerRequest CafeRootResource)) _err)
  (authed? <- (eff:eff-catch-all (authenticated? req) (fn (_) (eff:eff-succeed False))))
  (links   <- (locale-links req "home"))
  (if authed?
      (html-status req 403
        (cafe-error-page req 403 "Forbidden"
                         "Your account does not hold the required RBAC role or permission for this page."
                         links))
      (html-status req 401
        (cafe-error-page req 401 "Sign In Required"
                         "Please sign in to access this workspace."
                         links))))

;;; Root Locale Redirect & Full-Duplex RFC 6455 WebSocket (`/ws/orders`) ------

(def-handler cafe-root-redirect ((req (MerRequest CafeRootResource)))
  (dest <- (url-path req :home))
  (eff:eff-succeed (with-header (mer:response-redirect 302 dest) :vary "Accept-Language")))

(def-fn ws-orders-message ((conn-id :u64) (text :string) -> (Effect MerEnv MerError Unit))
  "Handle incoming RFC 6455 text frames on `/ws/orders`, echoing typed `WsStatusJson` via Rust `JsonWriter`."
  (do
    (ws-cnt  <- (cafe-inc-ws-messages!))
    (req-cnt <- (cafe-requests-served))
    (encoded <- (mer-lift (eff:json-encode
                           (WsStatusJson "ws_status" cafe-service-name text ws-cnt 0 req-cnt))))
    (mer-lift (srv:ws-send-text conn-id encoded))))
