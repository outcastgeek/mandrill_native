;;;; examples_cl/mer_hello/app.lisp
;;;; Minimal Pyramid Hello World on `cl/mer` (~26 LOC total, zero ceremony).

(mer:def-app-package #:mer-hello)

(cl:in-package #:mer-hello)

(def-app *hello-app*
  (:budget :memory (bytes 104 mb) :process-bytes (bytes 8 mb)
           :workers 2 :max-concurrency 16 :panic-message-bytes (bytes 256 b)
           :server-pct 68 :html-pct 16 :otel-pct 8 :tracing-pct 8)
  (:telemetry
    :service-name     "mer-hello"
    :log-filter       "warn,effect_server=info,mandrill_runtime=info"
    :trace-event-ring False
    :exporter         :ring-only)
  (:route :home  "/"             :get home  :public True)
  (:route :hello "/hello/{name}" :get hello :public True))

(def-html hello-page ((greeting :string) (hello-href :string))
  (:html :lang :en
    (:head (:meta :charset :utf-8) (:title "Hello MER"))
    (:body
      (:main
        (:h1 greeting)
        (:p "Zero-overhead MER on SBCL + Coalton + Rust regional memory.")
        (:p (:a :href hello-href "Say hello to world"))))))

(def-handler home (req)
  (hello-href <- (url-path req :hello :name "world"))
  (:status 200
   :headers (:x-greet-link hello-href)
   :html (hello-page "Hello from MER on SBCL + Coalton!" hello-href)))

(def-handler hello (req)
  (:status 200
   :body (cat "Hello, " (get-in req (:path-params :name) "world") "!")))
