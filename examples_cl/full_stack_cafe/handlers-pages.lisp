;;;; examples_cl/full_stack_cafe/handlers-pages.lisp
;;;;
;;;; Localized SSR Page Handlers for Mandrill Cafe on `cl/effect_ring`:
;;;; - Locale validation enforced declaratively by MER `(:i18n :route-param :lang ...)`
;;;; - `:renderer :html` renders typed pages directly with zero `(eff:eff-succeed ...)` wrapper
;;;; - Bare `(:suspense ...)` streams balanced HTML5 DSD on live HTTP & zero-port `TestApp`.

(cl:in-package #:full-stack-cafe)

(def-fn %pop-flash-text ((req (MerRequest CafeRootResource)) -> (Effect MerEnv MerError :string))
  (eff:eff-catch-all
   (eff:eff-map (fn (opt) (opt-or "" opt)) (pop-flash req))
   (fn (_) (eff:eff-succeed ""))))

(def-handler home-page-view (req)
  (drinks     <- (cafe-list-menu-items req))
  (open-count <- (db-query-one req count-open-barista-orders))
  (price-tpl  <- (cafe-price-template req))
  (nav        <- (cafe-nav-state req))
  (links      <- (locale-links req "home"))
  (cafe-home-page req drinks open-count price-tpl nav links))

(def-handler menu-page-view (req)
  (drinks     <- (cafe-list-menu-items req))
  (open-count <- (db-query-one req count-open-barista-orders))
  (price-tpl  <- (cafe-price-template req))
  (nav        <- (cafe-nav-state req))
  (links      <- (locale-links req "menu"))
  (let user = (.user nav))
  (let anon-cacheable? = (and (str-empty? user) (str-empty? (get req :query-string ""))))
  (let effective-nonce = (if anon-cacheable? "" (get req :csp-nonce)))
  (prev-hits <- (cafe-menu-cache-hits))
  (_ <- (eff:eff-when anon-cacheable? (eff:eff-void (cafe-inc-cache-hits!))))
  (let cache-hdr = (cond ((not anon-cacheable?) "bypass")
                         ((> prev-hits 0)       "hit")
                         (True                  "miss")))
  (_ <- (eff:eff-sync (fn () (mer:add-response-callback req (fn (_r resp) (assoc-in resp (:headers :x-cafe-cache) cache-hdr))))))
  (cafe-menu-page req drinks open-count price-tpl nav effective-nonce links))

(def-handler login-page-view (req)
  (nav   <- (cafe-nav-state req))
  (flash <- (%pop-flash-text req))
  (links <- (locale-links req "login-page"))
  (cafe-login-page req nav flash links))

(def-handler pickup-page-view (req)
  (username     <- (require-username req))
  (drinks       <- (cafe-list-menu-items req))
  (orders       <- (db-query req list-user-pickup-orders :username username))
  (open-count   <- (db-query-one req count-open-barista-orders))
  (nav          <- (cafe-nav-state req))
  (can-place?   <- (cafe-can? req "orders.place"))
  (can-collect? <- (cafe-can? req "orders.collect"))
  (can-cancel?  <- (cafe-can? req "orders.cancel"))
  (flash        <- (%pop-flash-text req))
  (links        <- (locale-links req "pickup-page"))
  (stream-href  <- (url-path req :pickup-stream))
  (cafe-pickup-page req username drinks orders open-count
                    can-place? can-collect? can-cancel?
                    nav links stream-href flash))

(def-handler pickup-stream-view (req)
  (username   <- (require-username req))
  (orders     <- (db-query req list-user-pickup-orders :username username))
  (drinks     <- (cafe-list-menu-items req))
  (open-count <- (db-query-one req count-open-barista-orders))
  (nav        <- (cafe-nav-state req))
  (links      <- (locale-links req "pickup-stream"))
  (:suspense (build-pickup-stream-doc req username nav links orders drinks open-count)))

(def-handler dashboard-page-view (req)
  (username      <- (require-username req))
  (nav           <- (cafe-nav-state req))
  (active-orders <- (db-query req list-active-barista-orders))
  (drinks        <- (cafe-list-menu-items req))
  (col-cnt       <- (db-query-one req count-collected-orders))
  (links         <- (locale-links req "dashboard-page"))
  (cafe-dashboard-page req username active-orders drinks col-cnt nav links))

(def-handler admin-roles-page-view (req)
  (username <- (require-username req))
  (roles    <- (id:identity-list-roles))
  (nav      <- (cafe-nav-state req))
  (flash    <- (%pop-flash-text req))
  (links    <- (locale-links req "admin-roles-page"))
  (cafe-admin-roles-page req username roles flash nav links))

(def-handler admin-accounts-page-view (req)
  (username <- (require-username req))
  (accounts <- (id:identity-list-users))
  (roles    <- (id:identity-list-roles))
  (nav      <- (cafe-nav-state req))
  (flash    <- (%pop-flash-text req))
  (links    <- (locale-links req "admin-accounts-page"))
  (cafe-admin-accounts-page req username accounts roles flash nav links))
