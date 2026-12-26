;;;; app.lisp
(cl:in-package #:roastlog)

(def-app *roastlog-app*
  ;; Regional memory budget verified at macroexpansion time by Rust:
  ;;   - :memory              total root reguinal arean size
  ;;   - :process-bytes       sub-budget for process/runtime overhead
  ;;   - :workers             Tokio worker threads
  ;;   - :max-concurrency     max concurrent in-flight requests/ops
  ;;   - :panic-message-bytes exact fixed buffer per panic diagnostic
  ;;   - :*-pct               disjoint partition percentages (MUST sum to 100!)
  
  (:budget
   :memory (bytes 64 mb)
   :process-bytes (bytes 16 mb)
   :workers 2
   :max-concurrency 32
   :panic-message-bytes (bytes 256 b)
   :server-pct 75
   :html-pct 25)

  (:security
   :policy  :from-budget ;; derives cookie & CSRF byte caps mathematically from :budget
   :session :from-budget ;; Encrypt-then-MAC session & flash cookie factory
   :csrf    (:require True :check-origin True))
  (:root-context roast-root-context)
  (:permissions
   :batches.read :batches.write :batches.score
   :ops.view :admin.roles :admin.accounts)

  ;; Routes: (:route :name "pattern" :method handler-fn [:public True | :permission :p] [:renderer :html|:json])
  (:route :home "/"              :get home-view :public True :renderer :html)
  (:route :batch "/batch/{slug}" :get batch-view :public True)
  
  (:exceptions
   ;; Trailing "/" matches any subpath (/api/batches, /api/batches/123); exact paths match exactly.
   ((:bad-request :unauthorized :forbidden :not-found :conflict :general)
    json-error-exception-view
    :paths ("/api/" "/health" "/live" "/ready" "/metrics"))
   (:not-found    roast-html-not-found :renderer :html)
   (:unauthorized roast-html-unauthorized :renderer :html)
   (:forbidden   roast-html-forbidden :renderer :html))
  (:route :api-batches "/api/batches"
    (:view :get list-batches-api  :accept "application/json" :public True :renderer :json)
    (:view :post create-batch-api :public True :csrf False))

  ;; Closing `def-app`
  )

;; Typed HTML5 component: tags & attributes are validated at macroexpansion time;
;; dynamic strings are escaped automatically in Rust's streaming HtmlSink.
(def-html home-page ((title :string) (featured-href :string))
  (:html :lang :en
    (:head
     (:meta :charset :utf-8)
     (:meta :name "viewport" :content "width=device-width, initial-scale=1")
     (:title title))
    (:body
     (:main
      (:h1 title)
      (:p "Regionally budgeted MER on SBCL + Coalton + libmandrill_runtime.")
      (:p (:a :href featured-href "Inspect Ethiopia Yirgacheffe"))))))

;; def-handler provides on implicit do block and automatically adapts its return value
;; to the :renderer declared on the route (:html streams home-page via HtmlSink).
(def-handler home-view (req)
  ;; Compile-time verified reverse URL:
  ;;   (url-path req :bacth ...)              -> COMPILE ERROR (unknown route)
  ;;   (url-path req :batch)                  -> COMPILE ERROR (missing :slug)
  ;;   (url-path req :batch :slug "x" :foo 1) -> COMPILE ERROR (unknown param :foo)
  (href <- (url-path req :batch :slug "ethiopia-yirgacheffe"))
  (pure (home-page "RoastLog" href)))

;; Route without :renderer returns a MerResponse directly (text-ok, html-ok, render-json, etc.)
(def-handler batch-view (req)
  (let slug = (opt-or "unknown" (match-param req "slug")))
  (resp <- (text-ok (cat "Roast batch: " slug)))
  (pure (with-header resp :x-roast-slug slug)))

(def-handler list-batches-api (req)
  (q <- (decode-query BatchQueryInput-schema req))
  (let _ = (.limit q))
  ;; Because :renderer :json is set on the :get view, returning BatchListJson
  ;; encodes it automatically through Rust's JsonWriter (zero string concatenation).
  (pure (BatchListJson Nil 0)))

(def-handler create-batch-api (req)
  ;; Automatically rejects non-JSON Content-Type (415) and schema violations (400 JSON error)
  (inp <- (decode-body CreateBatchInput-schema req))
  (item <- (pure (BatchJson 1 (.slug inp) (.origin inp) (.roast-level inp)
                            (.weight-grams inp) (.cupping-score inp) (.notes inp))))
  (resp <- (render-json req item))
  (pure (with-status resp 201)))

;;;; Testing in the REPL

;; (load "/path/to/cl/bootstrap.lisp")

;; (mer-bootstrap:load-app :roastlog :app-dir #P"/path/to/examples_cl/roastlog/")

;; (mer-testing:with-test-app (app roastlog:*roastlog-app*)
;;            (mer-testing:expect-http (mer-testing:test-get! app "/")
;;                                     :status 200
;;                                     :headers '(:content-type "text/html")
;;                                     :body (list "RoastLog" "/batch/ethiopia-yirgacheffe"))
;;            (mer-testing:expect-http (mer-testing:test-get! app "/batch/kenya-aa")
;;                                     :status 200
;;                                     :headers '(:x-roast-slug "kenya-aa")
;;                                     :body (list "Roast batch: kenya-aa"))
;;            ;; Unmatched routes cleanly produce 404
;;            (mer-testing:expect-http (mer-testing:test-get! app "/does-not-exist")
;;                                     :status 404))
