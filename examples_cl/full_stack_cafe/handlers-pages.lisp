;;;; examples_cl/full_stack_cafe/handlers-pages.lisp
;;;;
;;;; All 8 Localized `@ui-sdk/web` SSR Page Handlers for Full-Stack Cafe:
;;;; - Locale validation enforced declaratively by MER `(:i18n :route-param :lang ...)`
;;;; - `:renderer :html` fires `BeforeRender` (injecting `:roast-batch`) & renders typed pages
;;;; - Unified `stream-suspense-response` handles live chunked DSD + in-process `TestApp`

(cl:in-package #:full-stack-cafe)

(def-handler home-page-view ((req (MerRequest CafeRootResource)))
  (drinks     <- (db-query req list-menu-items))
  (orders-cnt <- (db-query-one req count-pickup-orders))
  (col-cnt    <- (db-query-one req count-collected-orders))
  (req-cnt    <- (cafe-requests-served))
  (cache-hits <- (cafe-menu-cache-hits))
  (ws-cnt     <- (cafe-ws-messages))
  (user       <- (cafe-signed-in-user req))
  (links      <- (locale-links req "home"))
  (eff:eff-succeed
   (cafe-home-page req drinks orders-cnt col-cnt req-cnt cache-hits ws-cnt user links)))

(def-handler menu-page-view ((req (MerRequest CafeRootResource)))
  (drinks     <- (db-query req list-menu-items))
  (orders-cnt <- (db-query-one req count-pickup-orders))
  (user       <- (cafe-signed-in-user req))
  (links      <- (locale-links req "menu"))
  (let anon-cacheable? = (and (str-empty? user) (str-empty? (mer:request-query req))))
  (let effective-nonce = (if anon-cacheable? "" (req-csp-nonce req)))
  (prev-hits <- (cafe-menu-cache-hits))
  (_ <- (eff:eff-when anon-cacheable? (eff:eff-void (cafe-inc-cache-hits!))))
  (let cache-hdr = (cond ((not anon-cacheable?) "bypass")
                         ((> prev-hits 0)       "hit")
                         (True                  "miss")))
  (_ <- (eff:eff-sync (fn () (mer:add-response-callback req (fn (_r resp) (with-header resp :x-cafe-cache cache-hdr))))))
  (eff:eff-succeed (cafe-menu-page req drinks orders-cnt user effective-nonce links)))

(def-handler login-page-view ((req (MerRequest CafeRootResource)))
  (user  <- (cafe-signed-in-user req))
  (links <- (locale-links req "login-page"))
  (eff:eff-succeed (cafe-login-page req user links)))

(def-handler pickup-page-view ((req (MerRequest CafeRootResource)))
  (username    <- (require-username req))
  (drinks      <- (db-query req list-menu-items))
  (orders      <- (db-query req list-user-pickup-orders :username username))
  (links       <- (locale-links req "pickup-page"))
  (stream-href <- (url-path req :pickup-stream))
  (eff:eff-succeed (cafe-pickup-page req username drinks orders links stream-href)))

(def-handler pickup-stream-view ((req (MerRequest CafeRootResource)))
  (username   <- (require-username req))
  (orders     <- (db-query req list-user-pickup-orders :username username))
  (drinks     <- (db-query req list-menu-items))
  (open-count <- (db-query-one req count-open-barista-orders))
  (links      <- (locale-links req "pickup-stream"))
  (stream-suspense-response
   req (build-pickup-stream-doc req username links orders drinks open-count)))

(def-handler dashboard-page-view ((req (MerRequest CafeRootResource)))
  (username      <- (require-username req))
  (active-orders <- (db-query req list-active-barista-orders))
  (col-cnt       <- (db-query-one req count-collected-orders))
  (pstats        <- (mer-lift (eff:runtime-process-stats)))
  (req-cnt       <- (cafe-requests-served))
  (cache-hits    <- (cafe-menu-cache-hits))
  (ws-cnt        <- (cafe-ws-messages))
  (links         <- (locale-links req "dashboard-page"))
  (eff:eff-succeed
   (cafe-dashboard-page req username active-orders pstats
                        req-cnt cache-hits col-cnt ws-cnt 0 links)))

(def-handler admin-roles-page-view ((req (MerRequest CafeRootResource)))
  (username <- (require-username req))
  (roles    <- (mer-lift (id:identity-list-roles)))
  (links    <- (locale-links req "admin-roles-page"))
  (eff:eff-succeed (cafe-admin-roles-page req username roles links)))

(def-handler admin-accounts-page-view ((req (MerRequest CafeRootResource)))
  (username <- (require-username req))
  (accounts <- (mer-lift (id:identity-list-users)))
  (links    <- (locale-links req "admin-accounts-page"))
  (eff:eff-succeed (cafe-admin-accounts-page req username accounts links)))
