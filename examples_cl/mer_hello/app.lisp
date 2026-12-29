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
    :log-filter       "warn,mer_hello=info"
    :console-output   True
    :trace-event-ring False
    :exporter         :ring-only)
  (:server :protocols :http1-and-2 :drain-timeout-ms (eff:ms 2 s))
  (:html :max-concurrent-streams 4 :max-chunk-bytes (eff:bytes 32 kb))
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
  (with-span "mer_hello::home" :kind :server
    (log! :info "home requested")
    (metric! :count :mer_hello_home_total)
    (hello-href <- (url-path req :hello :name "world"))
    (:status 200
     :headers (:x-greet-link hello-href)
     :html (hello-page "Hello from MER on SBCL + Coalton!" hello-href))))

(def-handler hello (req)
  (let name = (get-in req (:path-params :name) "world"))
  (with-span "mer_hello::hello" :kind :server
    (log! :info "hello requested for " name)
    (metric! :count :mer_hello_hellos_total)
    (:status 200
     :body (cat "Hello, " name "!"))))
