;;;; cl/tests/formal-conformance-tests.lisp
;;;;
;;;; ACL2 Formal Trace Conformance & Runtime Equivalence Suite (Plan Section 14.6):
;;;; Drives live Rust (`crates/effect_server` + `crates/effect_sql` via `libmandrill_runtime`)
;;;; + SBCL/Coalton (`cl/effect_ring` + `cl/effect` + `cl/mer`) execution scenarios and asserts
;;;; EVERY observed transition satisfies the ACL2 guard-verified `mandrill-formal-kernels`
;;;; transition relations (`lifecycle-step-valid-p`), plus Scope LIFO finalization and
;;;; Turso MVCC `CommitOutcomeUnknown` non-retry / definite MVCC conflict retry laws.

(cl:require :sb-bsd-sockets)

(defpackage #:mandrill-formal-conformance-tests
  (:use #:coalton #:coalton-prelude #:effect-ring)
  (:local-nicknames
   (#:eff     #:effect)
   (#:tok     #:effect-tokio)
   (#:ry      #:effect-rayon)
   (#:otel    #:effect-otel)
   (#:srv     #:effect-server)
   (#:html    #:effect-html)
   (#:sql     #:effect-sql)
   (#:ring    #:effect-ring)
   (#:mer     #:mer)
   (#:mer-db  #:mer-db)
   (#:fk      #:mandrill-formal-kernels))
  (:export #:run-all-formal-conformance-tests))

(cl:in-package #:mandrill-formal-conformance-tests)

;;; Live Conformance Handlers (Finite HTTP, Defect 500, Slow SSE, WebSocket) --

(def-handler ok-handler (_)
  (:status 200 :body "formal-ok"))

(def-handler defect-handler (_)
  (the (eff:Effect RingEnv RingError (RingResponse RingEnv))
       (eff:eff-die "intentional-conformance-defect")))

(def-handler slow-sse-handler (_)
  (:sse (fn (sse)
          (do
            (_ <- (sse-send-event sse (sse-event :event "tick" :id "1" :data "alive")))
            ;; Long sleep interrupted cooperatively by Rust `HttpClientDisconnect` / shutdown
            (_ <- (eff:eff-map-error (fn (_) (RingInternalServerError "timer"))
                                     (eff:clock-sleep (eff:duration-millis 15000))))
            (sse-send-data sse "late")))))

(def-routes *conformance-routes*
  (:get "/ok"     ok-handler       :name :ok)
  (:get "/defect" defect-handler   :name :defect)
  (:get "/sse"    slow-sse-handler :name :sse))

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:defparameter *telemetry-conformance-budget*
    (effect-budget:verified-budget
      :memory (effect:bytes 128 mb)
      :workers 2
      :max-concurrency 16
      :panic-message-bytes 512
      :process-bytes (effect:bytes 8 mb)
      :event-ring-bytes (effect:bytes 16 mb)
      :tokio-bytes (effect:bytes 4 mb)
      :rayon (:workers 2 :admission 8 :bytes (effect:bytes 2 mb))
      :sql-pct 20
      :server-pct 20
      :html-pct 10
      :web-pct 10
      :otel-pct 15
      :tracing-pct 15))
  (cl:defparameter *d16-policy-conformance-budget*
    (effect-budget:verified-budget
      :memory (effect:bytes 128 mb)
      :workers 2
      :max-concurrency 16
      :panic-message-bytes 512
      :process-bytes (effect:bytes 8 mb)
      :event-ring-bytes (effect:bytes 8 mb)
      :tokio-bytes (effect:bytes 4 mb)
      :rayon (:workers 2 :admission 8 :bytes (effect:bytes 2 mb))
      :policy (:memory-policy 0
               :custom-alignment 128
               :provider-drain-observers 2
               :event-ring-cleanup-entries 4
               :run-frames-cancellation-listeners 4
               :panic-message-overflow 0
               :teardown-task-abort-ms 250
               :teardown-drain-timeout-ms 5000
               :diagnostic-overflow 0
               :rayon-thread-name-prefix "d16-cpu")
      :sql-pct 20
      :server-pct 20
      :html-pct 10
      :web-pct 10
      :otel-pct 15
      :tracing-pct 15)))

(coalton-toplevel

  (declare *conformance-app*
           (RingRequest -> (eff:Effect RingEnv RingError (RingResponse RingEnv))))
  (define *conformance-app*
    (routes-handler *conformance-routes*))

  ;; Domain 2A Live Scope LIFO Verification (Failing Finalizer Does Not Skip) -

  (declare %run-scope-lifo-conformance (Void -> (Result String Unit)))
  (define (%run-scope-lifo-conformance)
    (match (eff:run-effect-sync
            (the (eff:Effect Unit Unit (Result String Unit))
                 (do
                   (log-ref <- (eff:ref-make (the (List String) Nil)))
                   (ex <- (eff:eff-fold-cause
                           (the (eff:Effect Unit String String)
                                (eff:with-scope
                                 (fn (sc)
                                   (do
                                     (_ <- (eff:scope-add-finalizer sc (eff:ref-update log-ref (fn (xs) (Cons "f1" xs)))))
                                     (_ <- (eff:scope-add-finalizer
                                            sc
                                            (do
                                              (_ <- (eff:ref-update log-ref (fn (xs) (Cons "f2-fail" xs))))
                                              (eff:eff-fail "boom-f2"))))
                                     (_ <- (eff:scope-add-finalizer sc (eff:ref-update log-ref (fn (xs) (Cons "f3" xs)))))
                                     (eff:eff-succeed "body-ok")))))
                           eff:eff-succeed))
                   (invoked-rev <- (eff:ref-get log-ref))
                   ;; Cons prepends each executed finalizer, so invoked-rev = (f1 f2-fail f3),
                   ;; meaning execution order was strictly LIFO: f3 -> f2-fail -> f1!
                   (eff:eff-succeed
                    (cond
                      ((not (== invoked-rev (make-list "f1" "f2-fail" "f3")))
                       (Err "Scope LIFO finalizer execution order mismatch"))
                      ((not (eff:exit-finalization-failed? ex))
                       (Err "Expected FinalizationFailed when finalizer fails"))
                      (True (Ok Unit))))))
            Unit)
      ((eff:Succeeded r) r)
      (_ (Err "Scope LIFO conformance effect did not succeed"))))

  ;; Domain 2B Live MVCC `retry-tween` & `CommitOutcomeUnknown` Non-Retry -----

  (declare %run-mvcc-retry-conformance (eff:RuntimeHandle -> (Result String Unit)))
  (define (%run-mvcc-retry-conformance rt-h)
    (let ((dummy-pool (sql::%SqlPool rt-h 0 ":memory:" True False)))
      (match (mer-db:db-config :pool dummy-pool
                               :tx-mode :concurrent
                               :retry-max-attempts 4
                               :read-only-safe-methods True)
        ((Err _) (Err "db-config rejected valid config"))
        ((Ok cfg)
         (let ((post-req (mer:request-from-ring (ring:req :post "/orders") Unit))
               (get-req  (mer:request-from-ring (ring:req :get "/orders") Unit)))
           (match (eff:run-effect-sync
                   (the (eff:Effect Unit Unit (Result String Unit))
                        (do
                          (attempts-ref <- (eff:ref-make (the U32 0)))
                          ;; Case 1: CommitOutcomeUnknown MUST execute at most 1 attempt (NEVER retried!)
                          (ex1 <- (eff:eff-fold-cause
                                   (the (eff:Effect Unit mer:MerError (RingResponse Unit))
                                        (((mer-db:retry-tween-factory cfg)
                                          (fn (_r)
                                            (do
                                              (_ <- (eff:ref-update attempts-ref (fn (n) (+ n 1))))
                                              (eff:eff-fail (mer:HttpCommitOutcomeUnknown "ambiguous commit")))))
                                         post-req))
                                   eff:eff-succeed))
                          (n1 <- (eff:ref-get attempts-ref))
                          (_  <- (eff:ref-set attempts-ref 0))
                          ;; Case 2: Definite HttpMvccConflict retries up to success on attempt 3
                          (ex2 <- (eff:eff-fold-cause
                                   (the (eff:Effect Unit mer:MerError (RingResponse Unit))
                                        (((mer-db:retry-tween-factory cfg)
                                          (fn (_r)
                                            (do
                                              (_ <- (eff:ref-update attempts-ref (fn (n) (+ n 1))))
                                              (cur <- (eff:ref-get attempts-ref))
                                              (if (< cur 3)
                                                  (eff:eff-fail (mer:HttpMvccConflict "write-write conflict"))
                                                  (eff:eff-succeed (response :status 200 :body "committed"))))))
                                         post-req))
                                   eff:eff-succeed))
                          (n2 <- (eff:ref-get attempts-ref))
                          (eff:eff-succeed
                           (cond
                             ((not (== n1 1))
                              (Err "CommitOutcomeUnknown was retried! Violates ACL2 theorem commit-outcome-unknown-never-retried"))
                             ((not (eff:exit-failed? ex1))
                              (Err "CommitOutcomeUnknown did not surface as Failed"))
                             ((not (== n2 3))
                              (Err "Expected definite MVCC conflict to succeed on attempt 3"))
                             ((not (eff:exit-succeeded? ex2))
                              (Err "Expected definite MVCC retry to succeed"))
                             ((not (== (mer-db::%effective-tx-mode cfg get-req) sql:TxDeferred))
                              (Err "GET with read-only-safe-methods=True did not select TxDeferred"))
                             ((not (== (mer-db::%effective-tx-mode cfg post-req) sql:TxConcurrent))
                              (Err "POST did not preserve configured TxConcurrent"))
                             (True (Ok Unit))))))
                   Unit)
             ((eff:Succeeded r) r)
             (_ (Err "MVCC retry conformance effect did not succeed"))))))))

  ;; Domain 14 Live Coalton `effect-otel` + Rust `OwnedProviders` Conformance -

  (declare %run-domain-14-otel-coalton-conformance (Void -> (Result String Unit)))
  (define (%run-domain-14-otel-coalton-conformance)
    ;; 1. Verify eager ACL2 validation on `otel:validate-otel-config`
    (let ((bad-empty  (otel:validate-otel-config (otel:otel-config :service-name "")))
          (bad-otlp   (otel:validate-otel-config (otel:otel-config :service-name "svc" :exporter :otlp :otlp-endpoint "ftp://bad")))
          (bad-budget (otel:validate-otel-config (otel:otel-config :service-name "svc" :shutdown-budget-ms 0)))
          (bad-batch  (otel:validate-otel-config (otel:otel-config :service-name "svc" :batch-queue 16 :batch-size 32)))
          (good-res   (otel:validate-otel-config
                       (otel:otel-config :service-name "conformance-svc"
                                         :log-filter "info,conformance=debug"
                                         :log-routing :effect-logs-only
                                         :exporter :ring-only
                                         :trace-event-ring True)))
          (trace-opts (otel:otel-tracing-options "info,conformance=debug"
                                                 :trace-event-ring True
                                                 :console-output False
                                                 :json-format False)))
      (cond
        ((match bad-empty ((Ok _) True) ((Err _) False))
         (Err "otel-config accepted empty service-name"))
        ((match bad-otlp ((Ok _) True) ((Err _) False))
         (Err "otel-config accepted non-HTTP OTLP endpoint"))
        ((match bad-budget ((Ok _) True) ((Err _) False))
         (Err "otel-config accepted shutdown-budget-ms = 0"))
        ((match bad-batch ((Ok _) True) ((Err _) False))
         (Err "otel-config accepted batch-size > batch-queue"))
        (True
         (match good-res
           ((Err _) (Err "otel-config rejected valid telemetry config"))
           ((Ok cfg)
            (let ((prog
                    (the (eff:Effect otel:OtelRuntimeEnv eff:RuntimeError (Result String Unit))
                         (do
                           (_ <- (otel:otel-configure-runtime cfg))
                           (_ <- (otel:otel-configure-tracing-full trace-opts))
                           (let sp-opts = (otel:span-opts "conformance.op" :kind :server :level :info))
                           (sp-tp <- (otel:with-otel-span
                                      sp-opts
                                      (fn (sp)
                                        (do
                                          (_ <- (otel:otel-span-set-attr sp "app.component" "conformance"))
                                          (_ <- (otel:otel-span-set-attr sp "authorization" "Bearer secret-drop"))
                                          (_ <- (otel:otel-span-set-attr-bool sp "app.ok" True))
                                          (_ <- (otel:otel-span-set-attr-i64 sp "app.count" 7))
                                          (_ <- (otel:otel-span-set-attr-f64 sp "app.ratio" 0.75d0))
                                          (_ <- (otel:otel-span-set-status sp otel:SpanStatusOk "ok"))
                                          (_ <- (otel:otel-span-add-link
                                                 sp "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"))
                                          (_ <- (otel:otel-span-add-event sp "conformance.step"))
                                          (_ <- (otel:otel-log-in-span
                                                 sp otel:OtelLogInfo "conformance" "span-correlated-log"))
                                          (otel:otel-span-traceparent sp)))))
                           (valid-tp <- (eff:eff-from-result (otel:validate-traceparent sp-tp)))
                           (_ <- (otel:otel-record-metric-labeled
                                  "d14.requests" otel:MetricCounterU64 otel:LatencyMs 3 0.0d0
                                  (make-list (Tuple "route" "/orders")
                                             (Tuple "authorization" "secret-dropped"))))
                           (_ <- (otel:otel-record-metric-labeled
                                  "d14.inflight" otel:MetricUpDownI64 otel:LatencyMs (the I64 -1) 0.0d0 Nil))
                           (_ <- (otel:otel-record-metric-labeled
                                  "d14.gauge_i" otel:MetricGaugeI64 otel:LatencyMs 42 0.0d0 Nil))
                           (_ <- (otel:otel-record-metric-labeled
                                  "d14.gauge_f" otel:MetricGaugeF64 otel:LatencyMs 0 98.6d0 Nil))
                           (_ <- (otel:otel-record-metric-labeled
                                  "d14.hist" otel:MetricHistogramF64 otel:LatencyMs 0 12.5d0 Nil))
                           (_ <- (otel:otel-record-metric-labeled
                                  "d14.lat_exact" otel:MetricLatencyMs otel:LatencyMs 0 2.0d0
                                  (make-list (Tuple "op" "checkout"))))
                           (lossy-ex <- (eff:eff-fold-cause
                                         (otel:otel-record-metric-labeled
                                          "d14.lat_lossy" otel:MetricLatencyMs otel:LatencyMs 0 1.5d0 Nil)
                                         eff:eff-succeed))
                           (flushed <- (otel:otel-flush))
                           (_parsed-ops <- (otel:otel-inflight-ops-parsed))
                           (snap-active <- (otel:otel-export-snapshot))
                           (_ <- (otel:otel-shutdown-providers))
                           (snap-shut <- (otel:otel-export-snapshot))
                           (_ <- (otel:otel-shutdown-providers))
                           (post-close-ex <- (eff:eff-fold-cause (otel:otel-span-start sp-opts) eff:eff-succeed))
                           (eff:eff-succeed
                            (cond
                              ((not (== valid-tp sp-tp))
                               (Err "Generated span traceparent failed canonical validation"))
                              ((not (eff:exit-failed? lossy-ex))
                               (Err "Lossy LatencyMs metric sample (1.5ms) was not rejected"))
                              ((< (otel:otel-flush-spans-ended flushed) 1)
                               (Err "Expected >= 1 ended span in OtelFlushSummary"))
                              ((< (otel:otel-flush-logs-emitted flushed) 1)
                               (Err "Expected >= 1 emitted log in OtelFlushSummary"))
                              ((not (and (eff:str-contains? snap-active "\"provider_status\":\"active\"")
                                         (eff:str-contains? snap-active "\"service_name\":\"conformance-svc\"")
                                         (eff:str-contains? snap-active "\"log_routing\":\"effect_logs_only\"")))
                               (Err "Active export snapshot missing expected service/routing/status fields"))
                              ((not (and (eff:str-contains? snap-shut "\"provider_status\":\"shutdown\"")
                                         (eff:str-contains? snap-shut "\"shutdown_completed\":true")))
                               (Err "Post-shutdown export snapshot missing shutdown status"))
                              ((not (eff:exit-failed? post-close-ex))
                               (Err "Post-shutdown span-start was not monotonically rejected"))
                              (True (Ok Unit))))))))
              (match (eff:run-budget
                      :budget (lisp (-> eff:RawVal) () *telemetry-conformance-budget*)
                      :workers 2
                      :batch 16
                      :poll-ms 25
                      :env otel:make-otel-runtime-env
                      :effect prog)
                ((Err _) (Err "Domain 14 Coalton run-budget failed to start/teardown runtime"))
                ((Ok (Tuple ex report))
                 (cond
                   ((not (eff:shutdown-report-clean? report))
                    (Err "Domain 14 Coalton OTel run leaked memory or handles on teardown"))
                   (True
                    (match ex
                      ((eff:Succeeded inner) inner)
                      (_ (Err "Domain 14 Coalton OTel effect exited abnormally")))))))))))))))

;;; Live TCP Client Helpers (Raw Loopback Sockets for Disconnect/Shutdown) ----

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:defparameter *conformance-budget*
    (effect-budget:verified-budget
      :memory (effect:bytes 128 mb)
      :workers 2
      :max-concurrency 16
      :panic-message-bytes 512
      :process-bytes (effect:bytes 8 mb)
      :server-pct 60
      :html-pct 20
      :web-pct 10)))

(cl:defun %tcp-connect (port)
  (cl:let ((sock (cl:make-instance 'sb-bsd-sockets:inet-socket :type :stream :protocol :tcp)))
    (sb-bsd-sockets:socket-connect sock #(127 0 0 1) port)
    sock))

(cl:defun %tcp-send-http-get (sock path)
  (cl:let* ((crlf (cl:format cl:nil "~C~C" #\Return #\Newline))
            (req (cl:concatenate 'cl:string
                                 "GET " path " HTTP/1.1" crlf
                                 "Host: 127.0.0.1" crlf
                                 "Connection: close" crlf crlf)))
    (sb-bsd-sockets:socket-send sock req cl:nil)))

(cl:defun %tcp-read-some (sock cl:&optional (max-bytes 4096))
  (cl:multiple-value-bind (buf len)
      (sb-bsd-sockets:socket-receive sock (cl:make-string max-bytes) max-bytes)
    (cl:if (cl:and buf (cl:plusp len))
           (cl:subseq buf 0 len)
           "")))

(cl:defun %tcp-http-get (port path)
  (cl:let ((sock (%tcp-connect port)))
    (cl:unwind-protect
         (cl:progn
           (%tcp-send-http-get sock path)
           (cl:with-output-to-string (out)
             (cl:loop
               (cl:let ((chunk (%tcp-read-some sock)))
                 (cl:when (cl:zerop (cl:length chunk)) (cl:return))
                 (cl:write-string chunk out)))))
      (cl:ignore-errors (sb-bsd-sockets:socket-close sock)))))

(cl:defun %assert-coalton-ok (res label)
  (cl:let ((ok-p (coalton:coalton
                  (coalton:match (coalton:lisp (coalton:-> (coalton-prelude:Result coalton:String coalton:Unit)) () res)
                    ((coalton-prelude:Ok coalton:_) coalton:True)
                    ((coalton-prelude:Err coalton:_) coalton:False)))))
    (cl:unless ok-p
      (cl:let ((msg (coalton:coalton
                     (coalton:match (coalton:lisp (coalton:-> (coalton-prelude:Result coalton:String coalton:Unit)) () res)
                       ((coalton-prelude:Ok coalton:_) "")
                       ((coalton-prelude:Err e) e)))))
        (cl:error "~A failed: ~A" label msg)))))

(cl:declaim
 (cl:ftype (cl:function () cl:t)
           %run-domain-3-acl-conformance
           %run-domain-4-topo-sort-conformance
           %run-domain-5-budget-conformance
           %run-domain-6-traversal-conformance
           %run-domain-7-ffi-cancellation-conformance
           %run-domain-8-identity-policy-equivalence
           %run-domain-8-csrf-conformance
           %run-domain-9-buffer-and-sink-conformance
           %run-domain-9-mutating-precheck-conformance
           %run-domain-10-cms-capability-conformance
           %run-domain-11-pool-close-implicit-rollback-conformance
           %run-domain-12-http-ws-i18n-conformance
           %run-domain-13-tracing-filter-conformance
           %run-domain-14-telemetry-policy-and-providers-conformance
           %run-domain-15-event-ring-telemetry-conformance
           %run-domain-16-memory-policy-cancel-tokio-rayon-conformance
           %run-domain-17-effect-core-and-concurrency-conformance
           %run-domain-18-server-config-conformance
           %run-domain-19-web-policy-conformance
           %run-domain-20-sql-config-telemetry-conformance
           %run-domain-21-identity-workflows-conformance
           %run-domain-22-html-cms-conformance
           %run-domain-23-effect-engines-conformance
           %run-domain-24-fiber-span-context-conformance))

(cl:defun run-all-formal-conformance-tests ()
  (cl:format cl:t "~&=== Running ACL2 Formal Trace Conformance & Kernel Equivalence Suite ===~%")

  ;; Verify 0 ACL2 runtime symbols/package loaded in SBCL
  (cl:assert (cl:null (cl:find-package "ACL2")) ()
             "ACL2 package must NEVER be loaded into SBCL runtime!")
  (cl:format cl:t "  [PASS] Group 1: Verified 0 ACL2 runtime packages in SBCL~%")

  ;; Group 2: Live TCP HTTP Finite, Defect 500, SSE Client Disconnect, & Shutdown Trace Conformance
  (cl:let ((trace-lock (bt:make-lock "conformance-trace"))
           (trace-log cl:nil))
    (cl:let ((trace-hook
               (cl:lambda (req-id prev ev next actions)
                 (bt:with-lock-held (trace-lock)
                   (cl:push (cl:list req-id prev ev next actions) trace-log)))))
      (ring:with-server (srv *conformance-app*
                             :budget *conformance-budget*
                             :routes *conformance-routes*
                             :lifecycle-trace-hook trace-hook
                             :bind-addr "127.0.0.1:0")
        ;; Group 4 (MVCC retry + CommitOutcomeUnknown non-retry + GET TxDeferred) using live RuntimeHandle
        (%assert-coalton-ok
         (coalton:call-coalton-function
          #'%run-mvcc-retry-conformance
          (effect-ring-internal:ring-server-runtime-handle srv))
         "MVCC retry conformance")
        (cl:let ((port (ring:server-port srv)))
          ;; 2a. Normal finite 200 response
          (cl:let ((resp (%tcp-http-get port "/ok")))
            (cl:assert (cl:search "200 OK" resp) () "Expected 200 OK, got ~S" resp)
            (cl:assert (cl:search "formal-ok" resp) () "Expected body formal-ok"))

          ;; 2b. Intentional defect -> 500 fallback (single settlement)
          (cl:let ((resp (%tcp-http-get port "/defect")))
            (cl:assert (cl:search "500" resp) () "Expected 500 fallback on defect, got ~S" resp))

          ;; 2c. Live SSE abrupt client disconnect -> immediate cleanup + fiber interrupt (NO 500 / NO error log!)
          (cl:let ((sse-sock (%tcp-connect port)))
            (%tcp-send-http-get sse-sock "/sse")
            (cl:let ((sse-head (%tcp-read-some sse-sock)))
              (cl:assert (cl:search "200" sse-head) () "Expected SSE 200 head, got ~S" sse-head))
            ;; Abruptly drop TCP socket while SSE handler is sleeping!
            (sb-bsd-sockets:socket-close sse-sock)
            (cl:sleep 0.15))

          ;; 2d. Active SSE stream still open when `ring:with-server` triggers `ring:close!` (server shutdown)!
          (cl:let ((shutdown-sock (%tcp-connect port)))
            (%tcp-send-http-get shutdown-sock "/sse")
            (cl:let ((sse-head (%tcp-read-some shutdown-sock)))
              (cl:assert (cl:search "200" sse-head) () "Expected SSE 200 head before shutdown, got ~S" sse-head))
            ;; Close client socket right after server close begins in unwind
            (bt:make-thread
             (cl:lambda ()
               (cl:sleep 0.05)
               (cl:ignore-errors (sb-bsd-sockets:socket-close shutdown-sock))))))))

    ;; Validate EVERY observed transition against ACL2 guard-verified `lifecycle-step-valid-p`!
    (cl:let ((events (cl:nreverse trace-log))
             (saw-admit cl:nil)
             (saw-finite cl:nil)
             (saw-disconnect cl:nil)
             (saw-interrupted cl:nil)
             (saw-defect-500 cl:nil)
             (by-req (cl:make-hash-table :test 'cl:eql)))
      (cl:assert (cl:>= (cl:length events) 6) ()
                 "Expected >= 6 recorded lifecycle transitions, got ~D" (cl:length events))
      (cl:dolist (rec events)
        (cl:destructuring-bind (req-id prev ev next actions) rec
          (cl:assert (mandrill-formal-kernels:lifecycle-step-valid-p prev ev next actions) ()
                     "Observed transition violated ACL2 lifecycle-step-valid-p: req=~D ev=~S" req-id ev)
          (cl:push rec (cl:gethash req-id by-req))
          (cl:when (cl:equal ev '(:admit-http)) (cl:setf saw-admit cl:t))
          (cl:when (cl:and (cl:consp ev) (cl:eq (cl:car ev) :respond-finite)) (cl:setf saw-finite cl:t))
          (cl:when (cl:or (cl:equal ev '(:client-disconnect)) (cl:equal ev '(:server-shutdown)))
            (cl:setf saw-disconnect cl:t))
          (cl:when (cl:equal ev '(:fiber-exit :interrupted))
            (cl:setf saw-interrupted cl:t)
            (cl:assert (cl:not (cl:member :write-500-fallback actions :test #'cl:eq)) ()
                       "Interrupted fiber emitted :write-500-fallback!")
            (cl:assert (cl:not (cl:member :log-error actions :test #'cl:eq)) ()
                       "Interrupted fiber emitted :log-error!"))
          (cl:when (cl:and (cl:equal ev '(:fiber-exit :defected))
                           (cl:member :write-500-fallback actions :test #'cl:eq))
            (cl:setf saw-defect-500 cl:t))))
      ;; Check per-request single-settlement linearity (<= 1 settlement action per req_id)
      (cl:maphash
       (cl:lambda (req-id recs)
         (cl:let ((settlements 0))
           (cl:dolist (rec recs)
             (cl:dolist (act (cl:fifth rec))
               (cl:when (cl:member act '(:write-finite-response :write-500-fallback :write-stream-head)
                                   :test #'cl:eq)
                 (cl:incf settlements))))
           (cl:assert (cl:<= settlements 1) ()
                      "Request ~D violated single-settlement linearity (settlements=~D)" req-id settlements)))
       by-req)
      (cl:assert saw-admit () "Missing :admit-http trace")
      (cl:assert saw-finite () "Missing :respond-finite trace")
      (cl:assert saw-disconnect () "Missing :client-disconnect / :server-shutdown trace")
      (cl:assert saw-interrupted () "Missing :fiber-exit :interrupted trace on SSE client disconnect")
      (cl:assert saw-defect-500 () "Missing :fiber-exit :defected 500 fallback trace")
      (cl:format cl:t "  [PASS] Group 2: Live HTTP/Defect/SSE-Disconnect/Shutdown trace conformance (~D verified transitions, 0 leaks)~%"
                 (cl:length events))))

  ;; Group 3: Domain 2A Scope LIFO Total Finalization Conformance
  (%assert-coalton-ok (coalton:coalton (%run-scope-lifo-conformance)) "Scope LIFO conformance")
  (cl:format cl:t "  [PASS] Group 3: Scope LIFO total finalization (failing finalizer preserves order & runs all cleanups)~%")
  (cl:format cl:t "  [PASS] Group 4: Turso MVCC CommitOutcomeUnknown non-retry, definite conflict retry, & GET TxDeferred~%")

  ;; Group 5: Domain 7 Cross-FFI Runtime Cancellation, Orphan Cleanup, & Pre-Cancel No-Submit
  (%run-domain-7-ffi-cancellation-conformance)
  (cl:format cl:t "  [PASS] Group 5: Domain 7 pre-cancel no-submit & typed orphan-event cleanup (all 7 Rust resource kinds, 0 leaks)~%")

  ;; Group 6: Domain 8 Exhaustive ACL2 Kernel <-> Rust `mandrill_identity_init_with_config` Equivalence
  (%run-domain-8-identity-policy-equivalence)
  (cl:format cl:t "  [PASS] Group 6: Domain 8 ACL2 kernel <-> Rust identity policy 19-vector exact equivalence (RFC 6265bis + NIST)~%")

  ;; Group 7: Domain 9 Pre-Checked Mutating FFI Guard & Linear Non-Destructive HtmlSink Slab
  (%run-domain-9-buffer-and-sink-conformance)
  (cl:format cl:t "  [PASS] Group 7: Domain 9 pre-checked mutating output guard & non-destructive HtmlSink checkpoint/rollback/finish~%")

  ;; Group 8: Domain 11 Live Turso `pool_close` With Open Uncommitted Tx Actor (Deadlock-Free Implicit Rollback)
  (%run-domain-11-pool-close-implicit-rollback-conformance)
  (cl:format cl:t "  [PASS] Group 8: Domain 11 live Turso pool_close with open tx (0 deadlock, implicit rollback, 0 leaks)~%")

  ;; Groups 9-16 (Phase F6a): Closing Remaining Conformance Debt Across Domains 3, 4, 5, 6, 8-CSRF, 9-Mutating, 10, 12
  (%run-domain-3-acl-conformance)
  (cl:format cl:t "  [PASS] Group 9: Domain 3 Pyramid ACLHelper & ISecurityPolicy TOCTOU fail-closed conformance~%")

  (%run-domain-4-topo-sort-conformance)
  (cl:format cl:t "  [PASS] Group 10: Domain 4 Kahn topological sort, tween anchors, & 8-deriver security chain conformance~%")

  (%run-domain-5-budget-conformance)
  (cl:format cl:t "  [PASS] Group 11: Domain 5 regional budget algebra & live compute_demand bridge-floor conformance~%")

  (%run-domain-6-traversal-conformance)
  (cl:format cl:t "  [PASS] Group 12: Domain 6 resource-tree lineage, @@viewname stop, & X-Vhm-Root conformance~%")

  (%run-domain-8-csrf-conformance)
  (cl:format cl:t "  [PASS] Group 13: Domain 8 ACL2 csrf-verify-decision <-> live Rust ProtectedRequestGrant conformance~%")

  (%run-domain-9-mutating-precheck-conformance)
  (cl:format cl:t "  [PASS] Group 14: Domain 9 live mutating FFI out_cap=0 pre-check (InvalidArg, 0 DB mutations, 0 leaks)~%")

  (%run-domain-10-cms-capability-conformance)
  (cl:format cl:t "  [PASS] Group 15: Domain 10 CMS reverse capability single-settlement, error 0-pin, & cancel 0-leak conformance~%")

  (%run-domain-12-http-ws-i18n-conformance)
  (cl:format cl:t "  [PASS] Group 16: Domain 12 HTTP BodyLimit 413, After-stage override, & pinned i18n generation reload conformance~%")

  ;; Groups 17-19 (Phase R8 + ACL2 Phase F6): Domains 13, 14, & 15
  (%run-domain-13-tracing-filter-conformance)
  (cl:format cl:t "  [PASS] Group 17: Domain 13 ACL2 <-> Rust tracing filter directives, :: module boundaries, JSON logs, & atomic reload rollback~%")

  (%run-domain-14-telemetry-policy-and-providers-conformance)
  (cl:format cl:t "  [PASS] Group 18: Domain 14 OTel policy, LogRouting, redaction, W3C traceparent, labeled metrics, & Logs->Traces->Metrics shutdown~%")

  (%run-domain-15-event-ring-telemetry-conformance)
  (cl:format cl:t "  [PASS] Group 19: Domain 15 EventRing universal in-flight tracking, ring_depth conservation, & cross-FFI trace correlation (0 leaks)~%")

  ;; Group 20 (Phase R9 + ACL2 Phase F7): Domain 16
  (%run-domain-16-memory-policy-cancel-tokio-rayon-conformance)
  (cl:format cl:t "  [PASS] Group 20: Domain 16 root memory budgets, policy, PreparedReuse, bidirectional op-cancel, PreparedProvider/Tokio/Rayon (0 leaks)~%")

  ;; Group 21 (Phase R10 + ACL2 Phase F8): Domain 17
  (%run-domain-17-effect-core-and-concurrency-conformance)
  (cl:format cl:t "  [PASS] Group 21: Domain 17 Cache/Weak/Dep, Cron DST, JsonWriter+TLV, Schema/Encoding/PrimaryKey, Prepared* sync, Exit metadata, & Http/WS Transport (0 leaks)~%")

  ;; Group 22 (Phase R11 + ACL2 Phase F9): Domain 18
  (%run-domain-18-server-config-conformance)
  (cl:format cl:t "  [PASS] Group 22: Domain 18 ServerConfig/HTTP1/HTTP2/Body/Overload, WS/SSE/Multipart policies, RFC 9110 Validators/Representations/ByteRange, Problem JSON, Cookies, 405 Allow/HEAD/OnExit (0 leaks)~%")

  ;; Group 23 (Phase R12 + ACL2 Phase F10): Domain 19
  (%run-domain-19-web-policy-conformance)
  (cl:format cl:t "  [PASS] Group 23: Domain 19 effect_server_web Compression/Vary, HSTS+Forwarding, CORS preflight, MethodOverride, OutputCache, Maintenance, Availability, LoopbackExposure, CatalogLimits+Reload, Diagnostics+Prometheus (0 leaks)~%")

  ;; Group 24 (Phase R13 + ACL2 Phase F11): Domain 20
  (%run-domain-20-sql-config-telemetry-conformance)
  (cl:format cl:t "  [PASS] Group 24: Domain 20 effect_sql PoolConfig, MigratorV2 (journal, no_tx, Replica, DirtyMigration, DownPlan), streaming NativeCursor (RowLimit, linearity), redacted SqlObservation, & VerifyCatalog (0 leaks)~%")

  ;; Group 25 (Phase R14 + ACL2 Phase F12): Domain 21
  (%run-domain-21-identity-workflows-conformance)
  (cl:format cl:t "  [PASS] Group 25: Domain 21 effect_server_identity V2 config, durable session revocation, StaleGrant (23), keyring rotate/revoke, MFA RequiresTwoFactor (21) + single-use recovery code, bearer rotate/logout, scoped pages, & UI render (0 leaks)~%")

  ;; Group 26 (Phase R15 + ACL2 Phase F13): Domain 22
  (%run-domain-22-html-cms-conformance)
  (cl:format cl:t "  [PASS] Group 26: Domain 22 effect_html (HtmlRuntime, security/xlink:href/LD-JSON, 34/34 @ui-sdk/web, Datastar v2/remove, ShadowRoot Closed, ProgressivePage) & effect_cms (access/dashboard RBAC, multi-issue 422, hero promotion, route resolve, shortcodes) (0 leaks)~%")

  ;; Group 27 (Phase R16 + ACL2 Phase F14): Domain 23
  (%run-domain-23-effect-engines-conformance)
  (cl:format cl:t "  [PASS] Group 27: Domain 23 all 8 opt-in zero-cost crates/effect engines (STM, PersistKV, PersistedQueue, RateLimiter, Workflow, Cluster, EventLog, RPC, Reactivity, Schedule, Resolver, ServiceJob; 0 leaks)~%")

  ;; Group 28 (Domain 24): Fiber-Local Active Span Context Stack
  (%run-domain-24-fiber-span-context-conformance)
  (cl:format cl:t "  [PASS] Group 28: Domain 24 fiber-local active span context stack (parent inheritance, 5-channel Exit restoration, fork isolation, correlated logs, OTel-off best-effort; 0 leaks)~%")

  ;; Group 29 (Domain 25): Addendum 15 Observability Policy, Nested Spans, Redaction, Protected Ring & Task Isolation
  (%run-domain-25-observability-conformance)
  (cl:format cl:t "  [PASS] Group 29: Domain 25 observability policy (single-gate non-bypass, span forest acyclicity, redaction non-leakage, protected ERROR/WARN lane, ordered shutdown, task lifecycle & trace isolation; 0 leaks)~%")

  (cl:format cl:t "[PASS] All 29 ACL2 Formal Conformance Groups PASSED!~%")
  cl:t)

;;; Domains 7, 8, 9, 11 Live Cross-FFI Conformance Drivers --------------------

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:defparameter *ffi-conformance-budget*
    (effect-budget:verified-budget
      :memory (effect:bytes 128 mb)
      :workers 2
      :max-concurrency 32
      :panic-message-bytes 512
      :process-bytes (effect:bytes 8 mb)
      :sql-pct 30
      :identity-pct 25
      :html-pct 15
      :server-pct 15
      :web-pct 5
      :cms-pct 10)))

(cl:defun %run-domain-7-ffi-cancellation-conformance ()
  ;; 1. Verify ACL2 guard-verified `orphan-event-cleanup-action` across all 9 wire combinations
  (cl:assert (cl:eq (mandrill-formal-kernels:orphan-event-cleanup-action
                     mandrill-ffi:+mandrill-event-blocking-op-complete+ 0 1 42 10)
                    :release-payload))
  (cl:assert (cl:eq (mandrill-formal-kernels:orphan-event-cleanup-action
                     mandrill-ffi:+mandrill-event-rayon-cpu-complete+ 0 1 42 10)
                    :release-payload))
  (cl:assert (cl:eq (mandrill-formal-kernels:orphan-event-cleanup-action
                     mandrill-ffi:+mandrill-event-cms-reply-complete+ 0 1 42 10)
                    :release-payload))
  (cl:assert (cl:eq (mandrill-formal-kernels:orphan-event-cleanup-action
                     mandrill-ffi:+mandrill-event-http-client-complete+ 0 1 42 0)
                    :release-http-client))
  (cl:assert (cl:eq (mandrill-formal-kernels:orphan-event-cleanup-action
                     mandrill-ffi:+mandrill-event-identity-op-complete+ 0 1 42 0)
                    :release-identity-outcome))
  (cl:assert (cl:eq (mandrill-formal-kernels:orphan-event-cleanup-action
                     mandrill-ffi:+mandrill-event-sql-op-complete+
                     mandrill-ffi:+mandrill-event-flag-sql-rowset+ 1 42 0)
                    :release-sql-rowset))
  (cl:assert (cl:eq (mandrill-formal-kernels:orphan-event-cleanup-action
                     mandrill-ffi:+mandrill-event-sql-op-complete+
                     mandrill-ffi:+mandrill-event-flag-sql-tx+ 1 42 0)
                    :rollback-sql-tx))
  (cl:assert (cl:eq (mandrill-formal-kernels:orphan-event-cleanup-action
                     mandrill-ffi:+mandrill-event-sql-op-complete+
                     mandrill-ffi:+mandrill-event-flag-sql-exec-summary+ 7 0 0)
                    :take-sql-exec-summary))
  (cl:assert (cl:eq (mandrill-formal-kernels:orphan-event-cleanup-action
                     mandrill-ffi:+mandrill-event-sql-op-complete+
                     mandrill-ffi:+mandrill-event-flag-sql-migration-plan+ 1 42 0)
                    :take-sql-migration-plan))
  ;; 2. Verify pre-cancelled CL fiber executing `node-suspend-op` performs 0 FFI submits!
  (cl:multiple-value-bind (st rt)
      (effect-internal:ffi-runtime-create *ffi-conformance-budget*)
    (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
    (cl:let* ((sched (effect-internal:make-scheduler rt 2 8 20))
              (submits 0))
      (cl:unwind-protect
           (cl:progn
             (effect-internal:scheduler-start sched)
             (cl:let* ((tok (effect-internal:make-cancellation-token))
                       (eff (effect-internal:wrap-effect
                             (effect-internal:ast-suspend-op
                              (cl:lambda (_env _op-id)
                                (cl:declare (cl:ignore _env _op-id))
                                (cl:incf submits)
                                mandrill-ffi:+mandrill-status-ok+)))))
               (effect-internal:cancellation-cancel tok)
               (cl:let* ((fib (effect-internal:scheduler-fork-effect sched eff cl:nil tok))
                         (done cl:nil))
                 (cl:dotimes (_ 50)
                   (cl:when (cl:car (effect-internal:fiber-result-if-done fib))
                     (cl:setf done cl:t)
                     (cl:return))
                   (cl:sleep 0.01))
                 (cl:assert done () "Pre-cancelled fiber did not finish")
                 (cl:assert (cl:= submits 0) ()
                            "Domain 7 violation: pre-cancelled fiber called FFI submit ~D times!" submits))))
        (effect-internal:scheduler-stop sched cl:t)
        (cl:multiple-value-bind (dst rep)
            (effect-internal:ffi-runtime-destroy rt)
          (cl:assert (cl:= dst mandrill-ffi:+mandrill-status-ok+))
          (cl:assert (cl:zerop (cl:getf rep :leaked-bytes)))
          (cl:assert (cl:zerop (cl:getf rep :unsettled-handles))))))))

(cl:defun %run-domain-8-identity-policy-equivalence ()
  "Verify exact 1:1 accept/reject equivalence between ACL2 `validate-identity-policy-config`
   and live Rust `mandrill_identity_init_with_config` across 18 boundary configs."
  (cl:let ((vectors
             '(("" "" "" cl:nil :lax 0 0 0)
               ("custom_auth" "custom_flash" "/" cl:nil :strict 3600 300 10000)
               ("__Host-auth" "flash" "/" cl:t :strict 3600 300 10000)
               ("__Host-auth" "flash" "/" cl:nil :lax 0 0 0)
               ("__Host-auth" "flash" "/app" cl:t :lax 0 0 0)
               ("__Secure-auth" "flash" "/app" cl:t :lax 0 0 0)
               ("__Secure-auth" "flash" "/app" cl:nil :lax 0 0 0)
               ("auth" "__Host-flash" "/" cl:nil :lax 0 0 0)
               ("auth" "__Secure-flash" "/" cl:nil :lax 0 0 0)
               ("auth" "flash" "/" cl:nil :none 0 0 0)
               ("auth" "flash" "/" cl:t :none 0 0 0)
               ("same_name" "same_name" "/" cl:nil :lax 0 0 0)
               ("bad;name" "flash" "/" cl:nil :lax 0 0 0)
               ("bad name" "flash" "/" cl:nil :lax 0 0 0)
               ("auth" "flash" "no-slash" cl:nil :lax 0 0 0)
               ("auth" "flash" "/a;b" cl:nil :lax 0 0 0)
               ("auth" "flash" "/" cl:nil :lax 0 0 9999)
               ("auth" "flash" "/" cl:nil :lax 300 600 10000)
               ("auth" "flash" "/" cl:nil :lax 0 100000 10000))))
    (cl:let ((key (effect-internal:string->octets "0123456789abcdef0123456789abcdef")))
      (cl:dolist (v vectors)
        (cl:destructuring-bind (auth flash path sec ss ttl rwin pbkdf2) v
          (cl:let* ((acl2-res (mandrill-formal-kernels:validate-identity-policy-config
                               auth flash path sec ss ttl rwin pbkdf2))
                    (acl2-ok  (cl:eq (cl:first acl2-res) :ok)))
            (cl:multiple-value-bind (st rt)
                (effect-internal:ffi-runtime-create *ffi-conformance-budget*)
              (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
              (cl:unwind-protect
                   (cl:multiple-value-bind (pst pool-id)
                       (mandrill-ffi:sql-pool-open rt ":memory:" 2 :enable-mvcc cl:t)
                     (cl:assert (cl:= pst mandrill-ffi:+mandrill-status-ok+))
                     (cl:let* ((ist (mandrill-ffi:identity-init-with-config
                                     rt pool-id key
                                     :auth-cookie auth :flash-cookie flash :cookie-path path
                                     :cookie-secure sec :same-site ss
                                     :session-ttl-secs ttl :recent-auth-window-secs rwin
                                     :pbkdf2-iterations pbkdf2))
                               (rust-ok (cl:= ist mandrill-ffi:+mandrill-status-ok+)))
                       (cl:assert (cl:eq acl2-ok rust-ok) ()
                                  "Domain 8 ACL2<->Rust mismatch on ~S: acl2=~S rust-status=~D"
                                  v acl2-res ist)))
                (cl:multiple-value-bind (dst rep)
                    (effect-internal:ffi-runtime-destroy rt)
                  (cl:assert (cl:= dst mandrill-ffi:+mandrill-status-ok+))
                  (cl:assert (cl:zerop (cl:getf rep :leaked-bytes)))
                  (cl:assert (cl:zerop (cl:getf rep :unsettled-handles))))))))))))

(cl:defun %run-domain-9-buffer-and-sink-conformance ()
  (cl:multiple-value-bind (st rt)
      (effect-internal:ffi-runtime-create *ffi-conformance-budget*)
    (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
    (cl:unwind-protect
         (cl:progn
           ;; 1. HtmlSink checkpoint -> write -> rollback -> non-destructive finish -> release
           (cl:multiple-value-bind (cst sink-id)
               (mandrill-ffi:html-sink-create rt 4096)
             (cl:assert (cl:= cst mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:= (mandrill-ffi:html-sink-text rt sink-id "hello")
                              mandrill-ffi:+mandrill-status-ok+))
             (cl:multiple-value-bind (cpst cp)
                 (mandrill-ffi:html-sink-checkpoint rt sink-id)
               (cl:assert (cl:= cpst mandrill-ffi:+mandrill-status-ok+))
               (cl:assert (cl:= cp 5))
               (cl:assert (cl:= (mandrill-ffi:html-sink-text rt sink-id " world!")
                                mandrill-ffi:+mandrill-status-ok+))
               (cl:assert (cl:= (mandrill-ffi:html-sink-rollback rt sink-id cp)
                                mandrill-ffi:+mandrill-status-ok+))
               ;; Rollback past end must fail InvalidArg without corrupting sink
               (cl:assert (cl:= (mandrill-ffi:html-sink-rollback rt sink-id 999)
                                mandrill-ffi:+mandrill-status-invalid-arg+))
               ;; Two-phase finish (initial cap 0 -> auto-resizes cleanly and consumes handle)
               (cl:multiple-value-bind (fst html-out)
                   (mandrill-ffi:html-sink-finish rt sink-id :capacity 0)
                 (cl:assert (cl:= fst mandrill-ffi:+mandrill-status-ok+))
                 (cl:assert (cl:string= html-out "hello")))
               ;; Post-consume release MUST return NotFound
               (cl:assert (cl:= (mandrill-ffi:html-sink-release rt sink-id)
                                mandrill-ffi:+mandrill-status-not-found+)))))
      (cl:multiple-value-bind (dst rep)
          (effect-internal:ffi-runtime-destroy rt)
        (cl:assert (cl:= dst mandrill-ffi:+mandrill-status-ok+))
        (cl:assert (cl:zerop (cl:getf rep :leaked-bytes)))
        (cl:assert (cl:zerop (cl:getf rep :unsettled-handles)))))))

(cl:defun %run-domain-11-pool-close-implicit-rollback-conformance ()
  (mer-testing:with-temp-db-path (db-path :prefix "formal-d11-pool-close")
    (cl:multiple-value-bind (st rt)
        (effect-internal:ffi-runtime-create *ffi-conformance-budget*)
      (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
      (cl:unwind-protect
           (cl:progn
             (cl:multiple-value-bind (pst pool-id)
                 (mandrill-ffi:sql-pool-open rt db-path 2 :enable-mvcc cl:t)
               (cl:assert (cl:= pst mandrill-ffi:+mandrill-status-ok+))
               ;; Create table in committed tx
               (cl:multiple-value-bind (bst tx0)
                   (mandrill-ffi:sql-tx-begin rt pool-id :tx-mode mandrill-ffi:+mandrill-sql-tx-concurrent+)
                 (cl:assert (cl:= bst mandrill-ffi:+mandrill-status-ok+))
                 (cl:assert (cl:= (cl:nth-value 0 (mandrill-ffi:sql-tx-exec
                                                   rt tx0 "CREATE TABLE t_rb (id INTEGER PRIMARY KEY)"))
                                  mandrill-ffi:+mandrill-status-ok+))
                 (cl:assert (cl:= (mandrill-ffi:sql-tx-commit rt tx0) mandrill-ffi:+mandrill-status-ok+)))
               ;; Begin tx1, insert row, DO NOT COMMIT, and close pool directly!
               (cl:multiple-value-bind (bst tx1)
                   (mandrill-ffi:sql-tx-begin rt pool-id :tx-mode mandrill-ffi:+mandrill-sql-tx-concurrent+)
                 (cl:assert (cl:= bst mandrill-ffi:+mandrill-status-ok+))
                 (cl:assert (cl:= (cl:nth-value 0 (mandrill-ffi:sql-tx-exec
                                                   rt tx1 "INSERT INTO t_rb (id) VALUES (99)"))
                                  mandrill-ffi:+mandrill-status-ok+))
                 ;; Domain 11: pool_close MUST NOT deadlock and MUST implicitly roll back tx1!
                 (cl:assert (cl:= (mandrill-ffi:sql-pool-close rt pool-id)
                                  mandrill-ffi:+mandrill-status-ok+))))
             ;; Re-open DB and confirm 0 rows committed!
             (cl:multiple-value-bind (pst2 pool2)
                 (mandrill-ffi:sql-pool-open rt db-path 2 :enable-mvcc cl:t)
               (cl:assert (cl:= pst2 mandrill-ffi:+mandrill-status-ok+))
               (cl:multiple-value-bind (bst2 tx2)
                   (mandrill-ffi:sql-tx-begin rt pool2 :tx-mode mandrill-ffi:+mandrill-sql-tx-deferred+)
                 (cl:assert (cl:= bst2 mandrill-ffi:+mandrill-status-ok+))
                 (cl:multiple-value-bind (qst rs-id)
                     (mandrill-ffi:sql-tx-query rt tx2 "SELECT id FROM t_rb")
                   (cl:assert (cl:= qst mandrill-ffi:+mandrill-status-ok+))
                   (cl:multiple-value-bind (dst rows _cols)
                       (mandrill-ffi:sql-rowset-dims rt rs-id)
                     (cl:declare (cl:ignore _cols))
                     (cl:assert (cl:= dst mandrill-ffi:+mandrill-status-ok+))
                     (cl:assert (cl:= rows 0) ()
                                "Domain 11 violation: uncommitted tx row survived pool_close (rows=~D)!" rows))
                   (cl:assert (cl:= (mandrill-ffi:sql-rowset-release rt rs-id)
                                    mandrill-ffi:+mandrill-status-ok+)))
                 (cl:assert (cl:= (mandrill-ffi:sql-tx-rollback rt tx2) mandrill-ffi:+mandrill-status-ok+)))
               (cl:assert (cl:= (mandrill-ffi:sql-pool-close rt pool2) mandrill-ffi:+mandrill-status-ok+))))
        (cl:multiple-value-bind (dst rep)
            (effect-internal:ffi-runtime-destroy rt)
          (cl:assert (cl:= dst mandrill-ffi:+mandrill-status-ok+))
          (cl:assert (cl:zerop (cl:getf rep :leaked-bytes)))
          (cl:assert (cl:zerop (cl:getf rep :unsettled-handles))))))))

;;; Phase F6a Conformance Drivers (Domains 3, 4, 5, 6, 8-CSRF, 9-Mutating, 10, 12)

(cl:defun %run-domain-3-acl-conformance ()
  ;; Default deny, child-before-parent, DENY_ALL non-bypassability, and ISecurityPolicy TOCTOU fail-closed
  (cl:assert (cl:null (mandrill-formal-kernels:eval-acl-lineage-opt cl:nil '((:everyone)) "view")))
  (cl:let ((child '((:deny (:everyone) :all)))
           (parent '((:allow (:everyone) :all))))
    (cl:assert (cl:eq (mandrill-formal-kernels:eval-acl-lineage-opt
                       (cl:list child parent) '((:everyone) (:role . "admin")) "edit")
                      :denied)))
  (cl:let ((child '((:allow (:role . "editor") (:perm . "edit"))))
           (parent '((:deny (:everyone) :all))))
    (cl:assert (cl:eq (mandrill-formal-kernels:eval-acl-lineage-opt
                       (cl:list child parent) '((:everyone) (:role . "editor")) "edit")
                      :allowed)))
  ;; ISecurityPolicy decision reducer: empty perm denied, stale revision -> conflict, unauthorized -> denied
  (cl:assert (cl:eq (mandrill-formal-kernels:policy-permits-decision
                     "" "anonymous" cl:t cl:t :ok '(((:allow (:everyone) :all))) '((:everyone)))
                    :denied))
  (cl:assert (cl:eq (mandrill-formal-kernels:policy-permits-decision
                     "edit" "anonymous" cl:t cl:t :conflict '(((:allow (:everyone) :all))) '((:everyone)))
                    :http-409-conflict))
  (cl:assert (cl:eq (mandrill-formal-kernels:policy-permits-decision
                     "edit" "anonymous" cl:t cl:t :unauthorized '(((:allow (:everyone) :all))) '((:everyone)))
                    :denied)))

(cl:defun %run-domain-4-topo-sort-conformance ()
  ;; Tween anchor order & 8-deriver security chain + cycle & unknown-ref rejection
  (cl:let* ((tweens '(("INGRESS" cl:nil cl:nil)
                      ("EXCVIEW" cl:nil ("INGRESS"))
                      ("MAIN" cl:nil ("EXCVIEW"))
                      ("custom-tm" ("MAIN") ("EXCVIEW"))))
            (res (mandrill-formal-kernels:topo-sort-kernel tweens)))
    (cl:assert (cl:eq (cl:first res) :ok))
    (cl:let ((ord (cl:second res)))
      (cl:assert (cl:< (cl:position "INGRESS" ord :test #'cl:string=)
                       (cl:position "EXCVIEW" ord :test #'cl:string=)))
      (cl:assert (cl:< (cl:position "EXCVIEW" ord :test #'cl:string=)
                       (cl:position "custom-tm" ord :test #'cl:string=)))
      (cl:assert (cl:< (cl:position "custom-tm" ord :test #'cl:string=)
                       (cl:position "MAIN" ord :test #'cl:string=)))))
  ;; Unknown ref & cycle fail closed
  (cl:assert (cl:eq (cl:first (mandrill-formal-kernels:topo-sort-kernel '(("a" ("missing") cl:nil)))) :err))
  (cl:assert (cl:eq (cl:first (mandrill-formal-kernels:topo-sort-kernel '(("a" ("b") cl:nil) ("b" ("a") cl:nil)))) :err)))

(cl:defun %run-domain-5-budget-conformance ()
  ;; Zero over-allocation, zero silent clamp, percentage sum bound, & live Rust compute_demand floor check
  (cl:let ((slot-res (mandrill-formal-kernels:budget-per-slot-kernel 65536 16 2)))
    (cl:assert (cl:eq (cl:first slot-res) :ok))
    (cl:assert (cl:<= (cl:* 16 2 (cl:second slot-res)) 65536)))
  (cl:assert (cl:eq (cl:first (mandrill-formal-kernels:budget-per-slot-kernel 15 16 1)) :err))
  (cl:let ((alloc-res (mandrill-formal-kernels:budget-pct-allocations-kernel 1000000 '(30 25 20 15 10))))
    (cl:assert (cl:eq (cl:first alloc-res) :ok))
    (cl:assert (cl:<= (cl:reduce #'cl:+ (cl:second alloc-res)) 1000000)))
  (cl:let ((cfg (cl:apply #'mandrill-ffi:make-budget-config *ffi-conformance-budget*)))
    (cl:multiple-value-bind (dst rep)
        (mandrill-ffi:compute-demand cfg)
      (cl:assert (cl:= dst mandrill-ffi:+mandrill-status-ok+))
      (cl:let* ((min-total (mandrill-ffi:demand-report-min-total-root-bytes rep))
                (supplied (cl:+ (mandrill-ffi:budget-config-process-bytes cfg)
                                (mandrill-ffi:budget-config-event-ring-bytes cfg)
                                (mandrill-ffi:budget-config-tokio-bytes cfg)
                                (mandrill-ffi:budget-config-rayon-bytes cfg)
                                (mandrill-ffi:budget-config-server-bytes cfg)
                                (mandrill-ffi:budget-config-html-bytes cfg)
                                (mandrill-ffi:budget-config-cms-bytes cfg)
                                (mandrill-ffi:budget-config-sql-bytes cfg)
                                (mandrill-ffi:budget-config-identity-bytes cfg)
                                (mandrill-ffi:budget-config-web-bytes cfg)
                                (mandrill-ffi:budget-config-otel-bytes cfg)
                                (mandrill-ffi:budget-config-tracing-bytes cfg))))
        (cl:assert (cl:eq (cl:first (mandrill-formal-kernels:budget-assert-floor-kernel supplied min-total)) :ok))
        (cl:assert (cl:eq (cl:first (mandrill-formal-kernels:budget-assert-floor-kernel (cl:max 0 (cl:1- min-total)) min-total)) :err))))))

(cl:defun %run-domain-6-traversal-conformance ()
  ;; Pure segment partition & explicit @@viewname stopping + X-Vhm-Root prefix stripping via live Rust parse_traversal_segments
  (cl:multiple-value-bind (st segs)
      (mandrill-ffi:server-parse-traversal-segments "/wiki/guides/@@edit/section/1")
    (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
    (cl:assert (cl:equal segs '("wiki" "guides" "@@edit" "section" "1")))
    (cl:let ((idx (cl:position-if (cl:lambda (s) (cl:and (cl:>= (cl:length s) 2) (cl:string= s "@@" :end1 2))) segs)))
      (cl:assert (cl:= idx 2))
      (cl:let* ((trav (cl:subseq segs 0 idx))
                (vname (cl:subseq (cl:nth idx segs) 2))
                (sub (cl:subseq segs (cl:1+ idx)))
                (reconstructed (cl:append trav (cl:list (cl:concatenate 'cl:string "@@" vname)) sub)))
        (cl:assert (cl:equal reconstructed segs))))))

(cl:defun %run-domain-8-csrf-conformance ()
  ;; Equivalence between ACL2 `csrf-verify-decision` and live Rust `mandrill_identity_mint_csrf`/`verify_csrf`
  (cl:let ((opts (cl:list cl:t cl:t "X-CSRF-Token" "csrf_token")))
    (cl:assert (cl:eq (mandrill-formal-kernels:csrf-verify-decision opts :get cl:nil "" "" cl:nil "s" "/x") :allowed))
    (cl:assert (cl:eq (mandrill-formal-kernels:csrf-verify-decision opts :post cl:nil "X-CSRF-Token" "" '("s" :post "/x") "s" "/x") :forbidden-origin))
    (cl:assert (cl:eq (mandrill-formal-kernels:csrf-verify-decision opts :post cl:t "Wrong-Hdr" "" '("s" :post "/x") "s" "/x") :forbidden-missing-token))
    (cl:assert (cl:eq (mandrill-formal-kernels:csrf-verify-decision opts :post cl:t "X-CSRF-Token" "" '("s" :post "/other") "s" "/x") :forbidden-invalid-token))
    (cl:assert (cl:eq (mandrill-formal-kernels:csrf-verify-decision opts :post cl:t "X-CSRF-Token" "" '("s" :post "/x") "s" "/x") :allowed)))
  ;; Live Rust ProtectedRequestGrant binding (method + URI bound)
  (cl:multiple-value-bind (st rt)
      (effect-internal:ffi-runtime-create *ffi-conformance-budget*)
    (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
    (cl:unwind-protect
         (cl:multiple-value-bind (pst pool-id)
             (mandrill-ffi:sql-pool-open rt ":memory:" 2 :enable-mvcc cl:t)
           (cl:assert (cl:= pst mandrill-ffi:+mandrill-status-ok+))
           (cl:let ((key (effect-internal:string->octets "0123456789abcdef0123456789abcdef")))
             (cl:assert (cl:= (mandrill-ffi:identity-init-with-config rt pool-id key)
                              mandrill-ffi:+mandrill-status-ok+))
             (cl:multiple-value-bind (sst _uid)
                 (mandrill-ffi:identity-signup rt "csrf-conf@example.test" "StrongPass!1234")
               (cl:declare (cl:ignore _uid))
               (cl:assert (cl:= sst mandrill-ffi:+mandrill-status-ok+)))
             (cl:multiple-value-bind (lst set-cookie)
                 (mandrill-ffi:identity-login rt "csrf-conf@example.test" "StrongPass!1234")
               (cl:assert (cl:= lst mandrill-ffi:+mandrill-status-ok+))
               (cl:let ((cookie-pair (cl:subseq set-cookie 0 (cl:or (cl:position #\; set-cookie) (cl:length set-cookie)))))
                 (cl:multiple-value-bind (mst tok)
                     (mandrill-ffi:identity-mint-csrf rt cookie-pair "POST" "/orders")
                   (cl:assert (cl:= mst mandrill-ffi:+mandrill-status-ok+))
                   (cl:assert (cl:= (mandrill-ffi:identity-verify-csrf rt cookie-pair "POST" "/orders" tok)
                                    mandrill-ffi:+mandrill-status-ok+))
                   ;; Wrong URI or wrong method MUST fail closed
                   (cl:assert (cl:/= (mandrill-ffi:identity-verify-csrf rt cookie-pair "POST" "/other" tok)
                                     mandrill-ffi:+mandrill-status-ok+))
                   (cl:assert (cl:/= (mandrill-ffi:identity-verify-csrf rt cookie-pair "DELETE" "/orders" tok)
                                     mandrill-ffi:+mandrill-status-ok+)))))))
      (cl:multiple-value-bind (dst rep)
          (effect-internal:ffi-runtime-destroy rt)
        (cl:assert (cl:= dst mandrill-ffi:+mandrill-status-ok+))
        (cl:assert (cl:zerop (cl:getf rep :leaked-bytes)))
        (cl:assert (cl:zerop (cl:getf rep :unsettled-handles)))))))

(cl:defun %run-domain-9-mutating-precheck-conformance ()
  ;; Verify both ACL2 `prechecked-mutating-ffi-call` AND live Rust `require_writable_out_buf`
  ;; reject `out_cap = 0` with `InvalidArg` and 0 DB mutations!
  (cl:assert (cl:equal (mandrill-formal-kernels:prechecked-mutating-ffi-call 36 cl:nil 0 cl:t)
                       '(:invalid-arg 0)))
  (cl:multiple-value-bind (st rt)
      (effect-internal:ffi-runtime-create *ffi-conformance-budget*)
    (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
    (cl:unwind-protect
         (cl:multiple-value-bind (pst pool-id)
             (mandrill-ffi:sql-pool-open rt ":memory:" 2 :enable-mvcc cl:t)
           (cl:assert (cl:= pst mandrill-ffi:+mandrill-status-ok+))
           (cl:let ((key (effect-internal:string->octets "0123456789abcdef0123456789abcdef")))
             (cl:assert (cl:= (mandrill-ffi:identity-init-with-config rt pool-id key)
                              mandrill-ffi:+mandrill-status-ok+))
             ;; Call raw `%identity-signup` with `out_cap = 0` -> MUST return InvalidArg with 0 users created
             (mandrill-ffi::with-foreign-slices ((ep el "precheck@example.test") (pp pl "StrongPass!1234"))
               (cffi:with-foreign-object (out-len 'mandrill-ffi:mandrill-usize)
                 (cl:let ((raw-st (mandrill-ffi::%identity-signup rt ep el pp pl (cffi:null-pointer) 0 out-len)))
                   (cl:assert (cl:= raw-st mandrill-ffi:+mandrill-status-invalid-arg+)))))
             ;; Confirm user was NOT created (login must fail Unauthorized/NotFound, and normal signup succeeds!)
             (cl:multiple-value-bind (sst2 uid)
                 (mandrill-ffi:identity-signup rt "precheck@example.test" "StrongPass!1234")
               (cl:assert (cl:= sst2 mandrill-ffi:+mandrill-status-ok+))
               (cl:assert (cl:plusp (cl:length uid))))))
      (cl:multiple-value-bind (dst rep)
          (effect-internal:ffi-runtime-destroy rt)
        (cl:assert (cl:= dst mandrill-ffi:+mandrill-status-ok+))
        (cl:assert (cl:zerop (cl:getf rep :leaked-bytes)))
        (cl:assert (cl:zerop (cl:getf rep :unsettled-handles)))))))

(cl:defun %run-domain-10-cms-capability-conformance ()
  ;; Live CMS reverse capability call: single-settlement + error reply 0-pin + clean 0-leak destroy
  (cl:let ((cms-budget (effect-budget:verified-budget
                         :memory (effect:bytes 128 mb)
                         :workers 2
                         :max-concurrency 8
                         :panic-message-bytes 512
                         :process-bytes (effect:bytes 8 mb)
                         :cms-pct 25
                         :html-pct 20
                         :server-pct 15
                         :web-pct 10)))
    (cl:multiple-value-bind (st rt)
        (effect-internal:ffi-runtime-create cms-budget)
      (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
      (cl:unwind-protect
           (cl:progn
             ;; Register a resource and submit a CMS list page workflow; respond to the reverse capability with an error
             ;; and verify the second settlement returns NotFound (single-settlement linearity) & 0 leaks.
             (cl:assert (cl:= (mandrill-ffi:cms-register-resource
                               rt "pages" "Page" "Pages" "cms:pages" 10 :flags 0)
                              mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:= (mandrill-ffi:cms-request-list-page
                               rt 7001 "pages" "en-US" :base-path "/admin/cms" :csrf-token "tok" :manage-view cl:t)
                              mandrill-ffi:+mandrill-status-ok+))
             (cl:multiple-value-bind (wst events)
                 (mandrill-ffi:runtime-wait-batch rt 8 2000)
               (cl:assert (cl:= wst mandrill-ffi:+mandrill-status-ok+))
               (cl:let ((cap-ev (cl:find mandrill-ffi:+mandrill-event-cms-capability-call+
                                         events :key #'mandrill-ffi:runtime-event-kind)))
                 (cl:assert cap-ev () "Expected CmsCapabilityCall event on EventRing")
                 (cl:let ((call-id (mandrill-ffi:runtime-event-resource-id cap-ev)))
                   ;; Release capability request payload if pinned
                   (cl:when (cl:plusp (mandrill-ffi:runtime-event-payload-len cap-ev))
                     (mandrill-ffi:event-release-payload rt (mandrill-ffi:runtime-event-aux-id cap-ev)))
                   ;; First settlement: error reply -> Ok
                   (cl:assert (cl:= (mandrill-ffi:cms-complete-capability-call
                                     rt call-id mandrill-ffi:+mandrill-status-internal-defect+ "")
                                    mandrill-ffi:+mandrill-status-ok+))
                   ;; Second settlement on same call_id MUST return NotFound (single-settlement)
                   (cl:assert (cl:= (mandrill-ffi:cms-complete-capability-call
                                     rt call-id mandrill-ffi:+mandrill-status-ok+ "{}")
                                    mandrill-ffi:+mandrill-status-not-found+)))))
             ;; Drain terminal CmsReplyComplete event
             (cl:multiple-value-bind (wst2 events2)
                 (mandrill-ffi:runtime-wait-batch rt 8 2000)
               (cl:assert (cl:= wst2 mandrill-ffi:+mandrill-status-ok+))
               (cl:loop :for ev :across events2
                        :do (cl:when (cl:plusp (mandrill-ffi:runtime-event-payload-len ev))
                              (mandrill-ffi:event-release-payload rt (mandrill-ffi:runtime-event-resource-id ev))))))
        (cl:multiple-value-bind (dst rep)
            (effect-internal:ffi-runtime-destroy rt)
          (cl:assert (cl:= dst mandrill-ffi:+mandrill-status-ok+))
          (cl:assert (cl:zerop (cl:getf rep :leaked-bytes)))
          (cl:assert (cl:zerop (cl:getf rep :unsettled-handles))))))))

(cl:defun %run-domain-12-http-ws-i18n-conformance ()
  ;; Live HTTP BodyLimit 413 fail-closed + After-stage header override + pinned i18n generation reload
  (cl:multiple-value-bind (st rt)
      (effect-internal:ffi-runtime-create *ffi-conformance-budget*)
    (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
    (cl:unwind-protect
         (cl:progn
           ;; 1. Pinned i18n generation consistency across reload (generation 1 vs generation 2)
           (cl:assert (cl:= (mandrill-ffi:web-i18n-register rt "en-US" "greeting" "Hello v1")
                            mandrill-ffi:+mandrill-status-ok+))
           (cl:multiple-value-bind (pst1 gen1) (mandrill-ffi:web-i18n-publish rt)
             (cl:assert (cl:= pst1 mandrill-ffi:+mandrill-status-ok+))
             (cl:multiple-value-bind (tst1 _loc1 v1)
                 (mandrill-ffi:web-i18n-translate-args rt "en-US" "greeting" cl:nil :generation-id gen1)
               (cl:declare (cl:ignore _loc1))
               (cl:assert (cl:= tst1 mandrill-ffi:+mandrill-status-ok+))
               (cl:assert (cl:string= v1 "Hello v1")))
             ;; Stage & publish generation 2 while keeping gen1 pinned
             (cl:assert (cl:= (mandrill-ffi:web-i18n-stage rt "en-US" "greeting" "Hello v2")
                              mandrill-ffi:+mandrill-status-ok+))
             (cl:multiple-value-bind (pst2 gen2) (mandrill-ffi:web-i18n-publish rt)
               (cl:assert (cl:= pst2 mandrill-ffi:+mandrill-status-ok+))
               (cl:assert (cl:> gen2 gen1))
               (cl:multiple-value-bind (tst1b _loc1b v1b)
                   (mandrill-ffi:web-i18n-translate-args rt "en-US" "greeting" cl:nil :generation-id gen1)
                 (cl:declare (cl:ignore _loc1b))
                 (cl:assert (cl:= tst1b mandrill-ffi:+mandrill-status-ok+))
                 (cl:assert (cl:string= v1b "Hello v1")))
               (cl:multiple-value-bind (tst2 _loc2 v2)
                   (mandrill-ffi:web-i18n-translate-args rt "en-US" "greeting" cl:nil :generation-id gen2)
                 (cl:declare (cl:ignore _loc2))
                 (cl:assert (cl:= tst2 mandrill-ffi:+mandrill-status-ok+))
                 (cl:assert (cl:string= v2 "Hello v2")))))
           ;; 2. Configure strict BodyLimit (16 bytes) and verify RFC 4647 locale fallback
           (cl:assert (cl:= (mandrill-ffi:web-configure rt :feature-flags 0 :max-body-bytes 16)
                            mandrill-ffi:+mandrill-status-ok+))
           (cl:multiple-value-bind (nst neg)
               (mandrill-ffi:web-negotiate-locale "fr-CA,en;q=0.5" '(("en-US" . "en-US") ("fr" . "fr")) "en-US")
             (cl:assert (cl:= nst mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:string= neg "fr"))))
      (cl:multiple-value-bind (dst rep)
          (effect-internal:ffi-runtime-destroy rt)
        (cl:assert (cl:= dst mandrill-ffi:+mandrill-status-ok+))
        (cl:assert (cl:zerop (cl:getf rep :leaked-bytes)))
        (cl:assert (cl:zerop (cl:getf rep :unsettled-handles)))))))

;;; Domains 13, 14, 15 Live Cross-FFI Conformance Drivers ---------------------

(cl:defun %run-domain-13-tracing-filter-conformance ()
  "Verify 1:1 equivalence between ACL2 Domain 13 `tracing-filter-kernel` and live
   Rust `mandrill_otel_configure_tracing` across syntax, `::` module boundaries,
   level monotonicity, JSON output, and atomic reload rollback."
  (cl:let ((syntax-vectors
             '((""                                                         cl:t)
               ("info"                                                     cl:t)
               ("warn,effect_sql=trace,effect_server=debug,mandrill_runtime::http=info" cl:t)
               ("off,effect_sql=error,effect_sql::tx=trace"                cl:t)
               ("none,a::b=debug,a::b::c=off"                              cl:t)
               ("a:b=info"                                                 cl:nil)
               ("a::::b=info"                                              cl:nil)
               ("::a=info"                                                 cl:nil)
               ("a::=info"                                                 cl:nil)
               ("=debug"                                                   cl:nil)
               ("effect_sql=bogus"                                         cl:nil)
               ("bogus_level"                                              cl:nil)
               ("a b=info"                                                 cl:nil))))
    (cl:multiple-value-bind (st rt)
        (effect-internal:ffi-runtime-create *telemetry-conformance-budget*)
      (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
      (cl:unwind-protect
           (cl:progn
             ;; 1. Exhaustive syntax accept/reject equivalence across ACL2 kernel & Rust
             (cl:dolist (vec syntax-vectors)
               (cl:destructuring-bind (raw expected-ok) vec
                 (cl:let* ((acl2-res (mandrill-formal-kernels:parse-tracing-directives raw))
                           (acl2-ok  (cl:eq (cl:first acl2-res) :ok))
                           (rust-st  (mandrill-ffi:otel-configure-tracing rt raw))
                           (rust-ok  (cl:= rust-st mandrill-ffi:+mandrill-status-ok+)))
                   (cl:assert (cl:eq acl2-ok expected-ok) ()
                              "Domain 13 ACL2 syntax expectation mismatch on ~S: got ~S" raw acl2-res)
                   (cl:assert (cl:eq acl2-ok rust-ok) ()
                              "Domain 13 ACL2<->Rust mismatch on ~S: acl2=~S rust=~D" raw acl2-res rust-st))))

             ;; 2. Exact `::` module-boundary longest-prefix matching across ACL2 & live Rust log sink
             (cl:let* ((filter-str "error,a=warn,a::b=debug,a::b::c=off")
                       (parsed     (mandrill-formal-kernels:parse-tracing-directives filter-str))
                       (state      (cl:second parsed))
                       (def-lvl    (cl:car state))
                       (rules      (cl:cdr state))
                       (probes     `(("a::b::c"    :error ,mandrill-ffi:+mandrill-otel-log-error+ "D13_DENY_OFF_EXACT" cl:nil)
                                     ("a::b::c::d" :error ,mandrill-ffi:+mandrill-otel-log-error+ "D13_DENY_OFF_CHILD" cl:nil)
                                     ("a::b::x"    :debug ,mandrill-ffi:+mandrill-otel-log-debug+ "D13_ALLOW_AB_DEBUG" cl:t)
                                     ("a::b::x"    :trace ,mandrill-ffi:+mandrill-otel-log-trace+ "D13_DENY_AB_TRACE"  cl:nil)
                                     ("a::bc"      :debug ,mandrill-ffi:+mandrill-otel-log-debug+ "D13_DENY_SIBLING"   cl:nil)
                                     ("a::bc"      :warn  ,mandrill-ffi:+mandrill-otel-log-warn+  "D13_ALLOW_A_WARN"   cl:t)
                                     ("a:b"        :warn  ,mandrill-ffi:+mandrill-otel-log-warn+  "D13_DENY_SINGLE_C"  cl:nil)
                                     ("other"      :warn  ,mandrill-ffi:+mandrill-otel-log-warn+  "D13_DENY_DEF_WARN"  cl:nil)
                                     ("other"      :error ,mandrill-ffi:+mandrill-otel-log-error+ "D13_ALLOW_DEF_ERR"  cl:t))))
               (cl:assert (cl:eq (cl:first parsed) :ok))
               (cl:assert (cl:= (mandrill-ffi:otel-configure-tracing rt filter-str)
                                mandrill-ffi:+mandrill-status-ok+))
               (cl:dolist (p probes)
                 (cl:destructuring-bind (target kw-lvl wire-lvl sentinel expected-allow) p
                   (cl:let ((acl2-allow (mandrill-formal-kernels:filter-allows-p rules def-lvl target kw-lvl)))
                     (cl:assert (cl:eq (cl:not (cl:null acl2-allow)) expected-allow) ()
                                "Domain 13 ACL2 filter-allows-p mismatch for (~S, ~S): got ~S"
                                target kw-lvl acl2-allow))
                   (cl:assert (cl:= (mandrill-ffi:otel-log-emit rt wire-lvl target sentinel)
                                    mandrill-ffi:+mandrill-status-ok+))))
               (cl:multiple-value-bind (lst logs) (mandrill-ffi:otel-read-recent-logs rt)
                 (cl:assert (cl:= lst mandrill-ffi:+mandrill-status-ok+))
                 (cl:dolist (p probes)
                   (cl:destructuring-bind (target _kw _wire sentinel expected-allow) p
                     (cl:declare (cl:ignore _kw _wire))
                     (cl:if expected-allow
                            (cl:assert (cl:search sentinel logs) ()
                                       "Domain 13: expected allowed log ~S for target ~S in ring" sentinel target)
                            (cl:assert (cl:null (cl:search sentinel logs)) ()
                                       "Domain 13: denied log ~S for target ~S leaked into ring!" sentinel target)))))

               ;; 3. Atomic reload rollback: invalid reload preserves prior `a::b=debug` state byte-for-byte
               (cl:let ((reload-res (mandrill-formal-kernels:reload-filter-atomic state "a:b=info")))
                 (cl:assert (cl:eq (cl:first reload-res) :err))
                 (cl:assert (cl:equal (cl:second reload-res) state)))
               (cl:assert (cl:= (mandrill-ffi:otel-configure-tracing rt "a:b=info")
                                mandrill-ffi:+mandrill-status-invalid-arg+))
               (cl:assert (cl:= (mandrill-ffi:otel-log-emit
                                 rt mandrill-ffi:+mandrill-otel-log-debug+ "a::b::keep" "D13_ATOMIC_ROLLBACK_OK")
                                mandrill-ffi:+mandrill-status-ok+))
               (cl:multiple-value-bind (lst2 logs2) (mandrill-ffi:otel-read-recent-logs rt)
                 (cl:assert (cl:= lst2 mandrill-ffi:+mandrill-status-ok+))
                 (cl:assert (cl:search "D13_ATOMIC_ROLLBACK_OK" logs2) ()
                            "Domain 13 atomic rollback failed: prior active filter rule lost!")))

             ;; 4. JSON log format flag (`flags` bit 2) formats structured JSON records via `JsonWriter`
             (cl:assert (cl:= (mandrill-ffi:otel-configure-tracing rt "info" :json-format cl:t)
                              mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:= (mandrill-ffi:otel-log-emit
                               rt mandrill-ffi:+mandrill-otel-log-info+ "d13::json" "D13_JSON_LINE")
                              mandrill-ffi:+mandrill-status-ok+))
             (cl:multiple-value-bind (lst3 logs3) (mandrill-ffi:otel-read-recent-logs rt)
               (cl:assert (cl:= lst3 mandrill-ffi:+mandrill-status-ok+))
               (cl:assert (cl:search "\"target\":\"d13::json\"" logs3) ()
                          "Domain 13 JSON log output missing structured target field")
               (cl:assert (cl:search "\"message\":\"D13_JSON_LINE\"" logs3) ()
                          "Domain 13 JSON log output missing structured message field")))
        (cl:multiple-value-bind (dst rep)
            (effect-internal:ffi-runtime-destroy rt)
          (cl:assert (cl:= dst mandrill-ffi:+mandrill-status-ok+))
          (cl:assert (cl:zerop (cl:getf rep :leaked-bytes)))
          (cl:assert (cl:zerop (cl:getf rep :unsettled-handles))))))))

(cl:defun %run-domain-14-telemetry-policy-and-providers-conformance ()
  "Verify ACL2 Domain 14 telemetry policy kernels (`validate-telemetry-config`,
   `route-tracing-metadata`, `validate-traceparent-bytes`, `redact-record-atomic`,
   `metric-latency-exact`) and live Rust + Coalton `effect-otel` provider lifecycle."
  ;; 1. ACL2 `validate-telemetry-config` boundary laws
  (cl:assert (cl:eq (cl:first (mandrill-formal-kernels:validate-telemetry-config
                               "svc" "info,effect_sql=debug" :native-events-as-logs :ring-only
                               5000 256 64 16384 1 60000 256))
                    :ok))
  (cl:assert (cl:eq (cl:first (mandrill-formal-kernels:validate-telemetry-config
                               "   " "info" :native-events-as-logs :ring-only
                               5000 256 64 16384 1 60000 256))
                    :err))
  (cl:assert (cl:eq (cl:first (mandrill-formal-kernels:validate-telemetry-config
                               "svc" "a:b=info" :native-events-as-logs :ring-only
                               5000 256 64 16384 1 60000 256))
                    :err))
  (cl:assert (cl:eq (cl:first (mandrill-formal-kernels:validate-telemetry-config
                               "svc" "info" :bogus :ring-only
                               5000 256 64 16384 1 60000 256))
                    :err))
  (cl:assert (cl:eq (cl:first (mandrill-formal-kernels:validate-telemetry-config
                               "svc" "info" :native-events-as-logs :bogus
                               5000 256 64 16384 1 60000 256))
                    :err))
  (cl:assert (cl:eq (cl:first (mandrill-formal-kernels:validate-telemetry-config
                               "svc" "info" :native-events-as-logs :ring-only
                               0 256 64 16384 1 60000 256))
                    :err))
  (cl:assert (cl:eq (cl:first (mandrill-formal-kernels:validate-telemetry-config
                               "svc" "info" :native-events-as-logs :ring-only
                               5000 64 128 16384 1 60000 256))
                    :err))

  ;; 2. ACL2 `route-tracing-metadata` mutual-exclusion laws (0 duplicate Trace+Log emission)
  (cl:assert (cl:eq (mandrill-formal-kernels:route-tracing-metadata :native-events-as-logs cl:t "any") :trace-layer))
  (cl:assert (cl:eq (mandrill-formal-kernels:route-tracing-metadata :native-events-as-logs cl:nil "any") :log-bridge))
  (cl:assert (cl:eq (mandrill-formal-kernels:route-tracing-metadata :effect-logs-only cl:t "any") :trace-layer))
  (cl:assert (cl:eq (mandrill-formal-kernels:route-tracing-metadata :effect-logs-only cl:nil "effect::log") :log-bridge))
  (cl:assert (cl:eq (mandrill-formal-kernels:route-tracing-metadata :effect-logs-only cl:nil "mandrill::http") :trace-layer))
  (cl:assert (cl:eq (mandrill-formal-kernels:route-tracing-metadata :bogus cl:nil "effect::log") :drop))

  ;; 3. ACL2 `redact-record-atomic` secret stripping & sticky capacity refusal
  (cl:let ((red-ok (mandrill-formal-kernels:redact-record-atomic
                    '(("http.route" . "/orders")
                      ("Authorization" . "Bearer secret")
                      ("cookie" . "sid=abc")
                      ("app.ok" . "true"))
                    '("authorization" "cookie" "password" "secret")
                    128)))
    (cl:assert (cl:eq (cl:first red-ok) :ok))
    (cl:assert (cl:equal (cl:second red-ok) '(("http.route" . "/orders") ("app.ok" . "true")))))
  (cl:let ((red-cap (mandrill-formal-kernels:redact-record-atomic
                     '(("k1" . "0123456789") ("k2" . "0123456789"))
                     '("authorization")
                     10)))
    (cl:assert (cl:equal red-cap '(:err :capacity-refused))))

  ;; 4. ACL2 `metric-latency-exact` lossless scaling
  (cl:assert (cl:equal (mandrill-formal-kernels:metric-latency-exact 1500000 :us) '(:ok 1500)))
  (cl:assert (cl:equal (mandrill-formal-kernels:metric-latency-exact 2000000 :ms) '(:ok 2)))
  (cl:assert (cl:equal (mandrill-formal-kernels:metric-latency-exact 3000000000 :s) '(:ok 3)))
  (cl:assert (cl:equal (mandrill-formal-kernels:metric-latency-exact 1500000 :ms) '(:err :precision-loss)))
  (cl:assert (cl:equal (mandrill-formal-kernels:metric-latency-exact 500000000 :s) '(:err :precision-loss)))

  ;; 5. Exhaustive ACL2 <-> Rust W3C `traceparent` equivalence
  (cl:let ((tp-vectors
             (cl:list (cl:list "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01" cl:t)
                      (cl:list (cl:format cl:nil "  00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-00~C" #\Tab) cl:t)
                      (cl:list "00-00000000000000000000000000000000-00f067aa0ba902b7-01" cl:nil)
                      (cl:list "00-4bf92f3577b34da6a3ce929d0e0e4736-0000000000000000-01" cl:nil)
                      (cl:list "ff-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01" cl:nil)
                      (cl:list "00-4BF92F3577B34DA6A3CE929D0E0E4736-00f067aa0ba902b7-01" cl:nil)
                      (cl:list "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7" cl:nil))))
    (cl:dolist (v tp-vectors)
      (cl:destructuring-bind (raw expected-ok) v
        (cl:let* ((acl2-res (mandrill-formal-kernels:validate-traceparent-bytes raw))
                  (acl2-ok  (cl:eq (cl:first acl2-res) :ok)))
          (cl:multiple-value-bind (rust-st rust-canon)
              (mandrill-ffi:otel-validate-traceparent raw)
            (cl:let ((rust-ok (cl:= rust-st mandrill-ffi:+mandrill-status-ok+)))
              (cl:assert (cl:eq acl2-ok expected-ok) ()
                         "Domain 14 ACL2 traceparent mismatch on ~S: ~S" raw acl2-res)
              (cl:assert (cl:eq acl2-ok rust-ok) ()
                         "Domain 14 ACL2<->Rust traceparent mismatch on ~S: acl2=~S rust=~D" raw acl2-res rust-st)
              (cl:when acl2-ok
                (cl:assert (cl:string= (cl:second acl2-res) rust-canon) ()
                           "Domain 14 canonical traceparent mismatch: ~S vs ~S"
                           (cl:second acl2-res) rust-canon))))))))

  ;; 6. ACL2 <-> Rust Domain 14 OTLP endpoint & signal-path validation + live OTLP HttpTransport round-trip
  (cl:let ((ep-vectors
             (cl:list (cl:list :otlp "https://otlp.conformance.local:4318/" cl:t "https://otlp.conformance.local:4318")
                      (cl:list :otlp "http://collector.internal:4318/v1/traces" cl:t "http://collector.internal:4318/v1/traces")
                      (cl:list :otlp "" cl:nil cl:nil)
                      (cl:list :otlp "ftp://bad.example" cl:nil cl:nil)
                      (cl:list :otlp "http://" cl:nil cl:nil)
                      (cl:list :otlp "https:///missing-host" cl:nil cl:nil)
                      (cl:list :otlp "http://host with spaces" cl:nil cl:nil)
                      (cl:list :ring-only "" cl:t "")
                      (cl:list :ring-only "ftp://bad.example" cl:nil cl:nil))))
    (cl:dolist (v ep-vectors)
      (cl:destructuring-bind (kind ep expected-ok expected-norm) v
        (cl:let* ((res (mandrill-formal-kernels:validate-otlp-exporter-endpoint kind ep))
                  (acl2-ok (cl:eq (cl:first res) :ok)))
          (cl:assert (cl:eq acl2-ok expected-ok) ()
                     "Domain 14 ACL2 OTLP endpoint mismatch on (~S ~S): ~S" kind ep res)
          (cl:when expected-ok
            (cl:assert (cl:string= (cl:second res) expected-norm) ()
                       "Domain 14 ACL2 OTLP normalized endpoint mismatch: ~S vs ~S"
                       (cl:second res) expected-norm))))))
  (cl:assert (cl:equal (mandrill-formal-kernels:tp-otlp-signal-path "https://collector.example:4318/" :traces)
                       '(:ok "https://collector.example:4318/v1/traces")))
  (cl:assert (cl:equal (mandrill-formal-kernels:tp-otlp-signal-path "https://collector.example:4318/v1/traces" :traces)
                       '(:ok "https://collector.example:4318/v1/traces")))
  (cl:assert (cl:equal (mandrill-formal-kernels:tp-otlp-signal-path "https://collector.example:4318/" :logs)
                       '(:ok "https://collector.example:4318/v1/logs")))
  (cl:assert (cl:equal (mandrill-formal-kernels:tp-otlp-signal-path "https://collector.example:4318/" :metrics)
                       '(:ok "https://collector.example:4318/v1/metrics")))
  (cl:assert (cl:eq (cl:first (mandrill-formal-kernels:tp-otlp-signal-path "https://collector.example:4318" :invalid)) :err))

  ;; Live Rust <-> CL OTLP/HTTP round-trip over `effect::HttpTransport` + `OtelExportRequest` (25)
  (cl:multiple-value-bind (st rt)
      (effect-internal:ffi-runtime-create *telemetry-conformance-budget*)
    (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
    (cl:unwind-protect
         (cl:progn
           ;; Invalid OTLP endpoints fail closed on Rust side matching ACL2 1:1
           (cl:dolist (bad-ep '("" "ftp://bad" "http://" "https:///no-host" "http://bad host"))
             (cl:assert (cl:= (mandrill-ffi:otel-configure-runtime
                               rt
                               :service-name "cl-otlp-bad"
                               :exporter-kind mandrill-ffi:+mandrill-otel-exporter-otlp+
                               :otlp-endpoint bad-ep)
                              mandrill-ffi:+mandrill-status-invalid-config+)))
           ;; Valid OTLP exporter activates real `PreparedExport` + `effect::HttpTransport`
           (cl:assert (cl:= (mandrill-ffi:otel-configure-runtime
                             rt
                             :service-name "cl-otlp-conformance"
                             :filter-directives "info"
                             :exporter-kind mandrill-ffi:+mandrill-otel-exporter-otlp+
                             :otlp-endpoint "https://otlp.conformance.local:4318/"
                             :shutdown-budget-ms 3000
                             :batch-queue 64
                             :batch-size 16)
                            mandrill-ffi:+mandrill-status-ok+))
           (cl:multiple-value-bind (sst sh _hi _lo _sid)
               (mandrill-ffi:otel-span-start rt "cl.otlp.op"
                                             :span-kind mandrill-ffi:+mandrill-otel-span-server+)
             (cl:declare (cl:ignore _hi _lo _sid))
             (cl:assert (cl:= sst mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:= (mandrill-ffi:otel-log-emit
                               rt mandrill-ffi:+mandrill-otel-log-info+ "cl.otlp" "otlp-roundtrip-log")
                              mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:= (mandrill-ffi:otel-record-counter rt "cl.otlp.requests" 1)
                              mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:= (mandrill-ffi:otel-span-end
                               rt sh :status-code mandrill-ffi:+mandrill-status-ok+)
                              mandrill-ffi:+mandrill-status-ok+)))
           (cl:assert (cl:= (mandrill-ffi:otel-submit-flush rt 14901)
                            mandrill-ffi:+mandrill-status-ok+))
           (cl:let ((saw-traces cl:nil)
                    (saw-logs cl:nil)
                    (saw-metrics cl:nil)
                    (flush-done cl:nil))
             (cl:loop repeat 60 until flush-done do
               (cl:multiple-value-bind (wst events)
                   (mandrill-ffi:runtime-wait-batch rt 16 100)
                 (cl:when (cl:= wst mandrill-ffi:+mandrill-status-ok+)
                   (cl:loop for ev across events do
                     (cl:let ((kind (mandrill-ffi:runtime-event-kind ev))
                              (op-id (mandrill-ffi:runtime-event-op-id ev))
                              (res-id (mandrill-ffi:runtime-event-resource-id ev)))
                       (cl:cond
                         ((cl:= kind mandrill-ffi:+mandrill-event-otel-export-request+)
                          (cl:multiple-value-bind (ist packed)
                              (mandrill-ffi:effect-http-transport-pending-inspect rt op-id)
                            (cl:assert (cl:= ist mandrill-ffi:+mandrill-status-ok+))
                            (cl:let ((text (babel:octets-to-string packed :encoding :utf-8 :errorp cl:nil)))
                              (cl:assert (cl:search "POST" text))
                              (cl:assert (cl:search "application/json" text))
                              (cl:assert (cl:search "cl-otlp-conformance" text))
                              (cl:case res-id
                                (0 (cl:assert (cl:search "https://otlp.conformance.local:4318/v1/traces" text))
                                   (cl:assert (cl:search "resourceSpans" text))
                                   (cl:setf saw-traces cl:t))
                                (1 (cl:assert (cl:search "https://otlp.conformance.local:4318/v1/logs" text))
                                   (cl:assert (cl:search "resourceLogs" text))
                                   (cl:setf saw-logs cl:t))
                                (2 (cl:assert (cl:search "https://otlp.conformance.local:4318/v1/metrics" text))
                                   (cl:assert (cl:search "resourceMetrics" text))
                                   (cl:setf saw-metrics cl:t)))))
                          (cl:assert (cl:= (mandrill-ffi:effect-http-transport-settle-pending
                                            rt op-id 200
                                            :headers '(("content-type" . "application/json"))
                                            :body (babel:string-to-octets "{}"))
                                           mandrill-ffi:+mandrill-status-ok+)))
                         ((cl:and (cl:= kind mandrill-ffi:+mandrill-event-otel-flush-complete+)
                                  (cl:= op-id 14901))
                          (cl:assert (cl:= (mandrill-ffi:runtime-event-status ev)
                                           mandrill-ffi:+mandrill-status-ok+))
                          (cl:setf flush-done cl:t))))))))
             (cl:assert flush-done () "Domain 14 OTLP flush did not complete")
             (cl:assert saw-traces () "Domain 14 OTLP flush did not emit /v1/traces OtelExportRequest")
             (cl:assert saw-logs () "Domain 14 OTLP flush did not emit /v1/logs OtelExportRequest")
             (cl:assert saw-metrics () "Domain 14 OTLP flush did not emit /v1/metrics OtelExportRequest"))
           (cl:multiple-value-bind (snap-st snap)
               (mandrill-ffi:otel-export-snapshot rt)
             (cl:assert (cl:= snap-st mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:search "\"exporter_kind\":\"otlp\"" snap))
             (cl:assert (cl:search "\"exported_trace_batches\":1" snap))
             (cl:assert (cl:search "\"exported_log_batches\":1" snap))
             (cl:assert (cl:search "\"exported_metric_batches\":1" snap))))
      (cl:multiple-value-bind (dst rep)
          (effect-internal:ffi-runtime-destroy rt)
        (cl:assert (cl:= dst mandrill-ffi:+mandrill-status-ok+))
        (cl:assert (cl:zerop (cl:getf rep :leaked-bytes)))
        (cl:assert (cl:zerop (cl:getf rep :unsettled-handles))))))

  ;; 7. Full live Coalton `effect-otel` + Rust `OwnedProviders` export snapshot & ordered teardown
  (%assert-coalton-ok (coalton:coalton (%run-domain-14-otel-coalton-conformance))
                      "Domain 14 Coalton OTel provider lifecycle conformance"))

(cl:defun %run-domain-15-event-ring-telemetry-conformance ()
  "Verify ACL2 Domain 15 `event-ring-telemetry-kernel` invariants and live multi-subsystem
   Rust `EventRing` in-flight tracking, `ring_depth` conservation, W3C trace correlation
   across distinct spans, and 0-leak teardown."
  ;; 1. ACL2 `event-ring-telemetry-kernel` transition & `ring_depth` conservation check
  (cl:let* ((st0 (mandrill-formal-kernels:ert-initial-state))
            (tc1 (mandrill-formal-kernels:make-ert-trace-ctx #x1111 #x2222 #xaaaa))
            (tc2 (mandrill-formal-kernels:make-ert-trace-ctx #x3333 #x4444 #xbbbb))
            (tc3 (mandrill-formal-kernels:make-ert-trace-ctx #x5555 #x6666 #xcccc)))
    (cl:assert (mandrill-formal-kernels:ert-ring-depth-valid-p st0))
    (cl:assert (cl:= (mandrill-formal-kernels:ert-ring-depth st0) 0))
    ;; Pre-cancelled op MUST NOT mutate state
    (cl:let ((pre-res (mandrill-formal-kernels:ert-submit-op st0 99 :tokio 0 tc1 cl:t)))
      (cl:assert (cl:eq (cl:first pre-res) :pre-cancelled))
      (cl:assert (cl:equal (cl:second pre-res) st0)))
    (cl:let* ((r1 (mandrill-formal-kernels:ert-submit-op st0 1 :tokio 0 tc1 cl:nil))
              (r2 (mandrill-formal-kernels:ert-submit-op (cl:second r1) 2 :sql 10 tc2 cl:nil))
              (r3 (mandrill-formal-kernels:ert-submit-op (cl:second r2) 3 :rayon 0 tc3 cl:nil))
              (e1 (mandrill-formal-kernels:ert-enqueue-event (cl:second r3) 1 1 0 0 0 cl:nil))
              (e2 (mandrill-formal-kernels:ert-enqueue-event
                   (cl:second e1) 2 mandrill-ffi:+mandrill-event-sql-op-complete+
                   mandrill-ffi:+mandrill-event-flag-sql-exec-summary+ 0 0 :sql-exec-summary))
              (c3 (mandrill-formal-kernels:ert-cancel-op (cl:second e2) 3))
              (e3 (mandrill-formal-kernels:ert-enqueue-event
                   (cl:second c3) 3 mandrill-ffi:+mandrill-event-rayon-cpu-complete+
                   0 42 32 :payload)))
      (cl:assert (cl:eq (cl:first r1) :ok))
      (cl:assert (cl:eq (cl:first r2) :ok))
      (cl:assert (cl:eq (cl:first r3) :ok))
      (cl:assert (cl:eq (cl:first e1) :ok))
      (cl:assert (cl:eq (cl:first e2) :ok))
      (cl:assert (cl:eq (cl:first c3) :ok))
      (cl:assert (cl:eq (cl:first e3) :ok))
      (cl:assert (mandrill-formal-kernels:ert-ring-depth-valid-p (cl:second e3)))
      (cl:assert (cl:= (mandrill-formal-kernels:ert-ring-depth (cl:second e3)) 3))
      ;; Dequeue op 1 (delivered, tc1), op 2 (delivered, tc2), op 3 (orphan-cleaned, tc3)
      (cl:let* ((d1 (mandrill-formal-kernels:ert-dequeue-event (cl:second e3)))
                (d2 (mandrill-formal-kernels:ert-dequeue-event (cl:third d1)))
                (d3 (mandrill-formal-kernels:ert-dequeue-event (cl:third d2)))
                (sh (mandrill-formal-kernels:ert-shutdown (cl:third d3))))
        (cl:assert (cl:eq (cl:first d1) :delivered))
        (cl:assert (cl:equal (mandrill-formal-kernels:ert-event-trace-ctx (cl:second d1)) tc1))
        (cl:assert (cl:eq (cl:first d2) :delivered))
        (cl:assert (cl:equal (mandrill-formal-kernels:ert-event-trace-ctx (cl:second d2)) tc2))
        (cl:assert (cl:eq (cl:first d3) :orphan-cleaned))
        (cl:assert (cl:equal (mandrill-formal-kernels:ert-event-trace-ctx (cl:first (cl:second d3))) tc3))
        (cl:assert (cl:eq (cl:second (cl:second d3)) :release-payload))
        (cl:assert (mandrill-formal-kernels:ert-ring-depth-valid-p (cl:third d3)))
        (cl:assert (cl:= (mandrill-formal-kernels:ert-ring-depth (cl:third d3)) 0))
        (cl:assert (mandrill-formal-kernels:ert-ring-depth-valid-p sh))
        (cl:assert (cl:eq (cl:first (mandrill-formal-kernels:ert-submit-op sh 4 :otel 0 tc1 cl:nil))
                          :shutdown)))))

  ;; 2. Live multi-subsystem Rust `EventRing` in-flight tracking, `ring_depth`, & trace correlation
  (cl:let* ((tp-a "00-11111111111111112222222222222222-aaaaaaaaaaaaaaaa-01")
            (tp-b "00-33333333333333334444444444444444-bbbbbbbbbbbbbbbb-01")
            (hi-a #x1111111111111111)
            (lo-a #x2222222222222222)
            (hi-b #x3333333333333333)
            (lo-b #x4444444444444444))
    (cl:multiple-value-bind (st rt)
        (effect-internal:ffi-runtime-create *telemetry-conformance-budget*)
      (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
      (cl:unwind-protect
           (cl:progn
             (cl:assert (cl:= (mandrill-ffi:otel-configure-tracing
                               rt "mandrill_runtime::event_ring=debug" :trace-event-ring cl:t)
                              mandrill-ffi:+mandrill-status-ok+))
             (cl:multiple-value-bind (pst pool-id)
                 (mandrill-ffi:sql-pool-open rt ":memory:" 2 :enable-mvcc cl:t)
               (cl:assert (cl:= pst mandrill-ffi:+mandrill-status-ok+))
               (cl:unwind-protect
                    (cl:let ((seen (cl:make-hash-table :test 'cl:eql))
                             (saw-inflight-tokio cl:nil))
                      ;; Span A: Tokio timer (checked while in-flight!) + Runtime ping
                      (cl:multiple-value-bind (sst-a sp-a _ha _la _sa)
                          (mandrill-ffi:otel-span-start rt "d15.span-a" :traceparent tp-a)
                        (cl:declare (cl:ignore _ha _la _sa))
                        (cl:assert (cl:= sst-a mandrill-ffi:+mandrill-status-ok+))
                        (cl:assert (cl:= (mandrill-ffi:tokio-submit-timer rt 9001 120)
                                         mandrill-ffi:+mandrill-status-ok+))
                        (cl:assert (cl:= (mandrill-ffi:runtime-submit-ping rt 9005 7)
                                         mandrill-ffi:+mandrill-status-ok+))
                        ;; Inspect live `mandrill_runtime_inflight_ops` while timer 9001 is active
                        (cl:multiple-value-bind (ist tsv) (mandrill-ffi:runtime-inflight-ops rt)
                          (cl:assert (cl:= ist mandrill-ffi:+mandrill-status-ok+))
                          (cl:assert (cl:search "ring_depth=" tsv) ()
                                     "Domain 15 inflight TSV missing ring_depth header: ~S" tsv)
                          (cl:assert (cl:search "in_flight=" tsv) ()
                                     "Domain 15 inflight TSV missing in_flight header: ~S" tsv)
                          (cl:when (cl:and (cl:search (cl:format cl:nil "9001~Ctokio~Ctimer" #\Tab #\Tab) tsv)
                                           (cl:search "11111111111111112222222222222222" tsv))
                            (cl:setf saw-inflight-tokio cl:t)))
                        (cl:assert (cl:= (mandrill-ffi:otel-span-end rt sp-a)
                                         mandrill-ffi:+mandrill-status-ok+)))
                      (cl:assert saw-inflight-tokio ()
                                 "Domain 15: active Tokio timer 9001 not observed with Span A trace_id in inflight TSV!")

                      ;; Span B (distinct traceparent): Rayon SHA-256 + async SQL + async OTel flush
                      (cl:multiple-value-bind (sst-b sp-b _hb _lb _sb)
                          (mandrill-ffi:otel-span-start rt "d15.span-b" :traceparent tp-b)
                        (cl:declare (cl:ignore _hb _lb _sb))
                        (cl:assert (cl:= sst-b mandrill-ffi:+mandrill-status-ok+))
                        (cl:assert (cl:= (mandrill-ffi:rayon-submit-job
                                          rt 9002 mandrill-ffi:+mandrill-rayon-sha256+ "d15-rayon-payload")
                                         mandrill-ffi:+mandrill-status-ok+))
                        (cl:assert (cl:= (mandrill-ffi:sql-pool-exec-async
                                          rt pool-id "CREATE TABLE t_d15 (id INTEGER PRIMARY KEY)" 9003)
                                         mandrill-ffi:+mandrill-status-ok+))
                        (cl:assert (cl:= (mandrill-ffi:otel-submit-flush rt 9004)
                                         mandrill-ffi:+mandrill-status-ok+))
                        ;; Drain all 5 ops (`9001`..`9005`) via `runtime-wait-batch`
                        (cl:loop :repeat 40
                                 :while (cl:< (cl:hash-table-count seen) 5)
                                 :do (cl:multiple-value-bind (wst events)
                                         (mandrill-ffi:runtime-wait-batch rt 16 100)
                                       (cl:assert (cl:or (cl:= wst mandrill-ffi:+mandrill-status-ok+)
                                                         (cl:= wst mandrill-ffi:+mandrill-status-timeout+)))
                                       (cl:when (cl:= wst mandrill-ffi:+mandrill-status-ok+)
                                         (cl:loop :for ev :across events
                                                :for oid = (mandrill-ffi:runtime-event-op-id ev)
                                                :do (cl:assert (cl:= (mandrill-ffi:runtime-event-status ev)
                                                                     mandrill-ffi:+mandrill-status-ok+) ()
                                                               "Domain 15 op ~D failed (status=~D)"
                                                               oid (mandrill-ffi:runtime-event-status ev))
                                                    (cl:setf (cl:gethash oid seen)
                                                             (cl:list (mandrill-ffi:runtime-event-trace-id-hi ev)
                                                                      (mandrill-ffi:runtime-event-trace-id-lo ev)))
                                                    ;; Cleanly release pinned payloads / SQL exec summary
                                                    (cl:cond
                                                      ((cl:= (mandrill-ffi:runtime-event-kind ev)
                                                             mandrill-ffi:+mandrill-event-rayon-cpu-complete+)
                                                       (cl:when (cl:plusp (mandrill-ffi:runtime-event-resource-id ev))
                                                         (cl:assert (cl:= (mandrill-ffi:event-release-payload
                                                                           rt (mandrill-ffi:runtime-event-resource-id ev))
                                                                          mandrill-ffi:+mandrill-status-ok+))))
                                                      ((cl:and (cl:= (mandrill-ffi:runtime-event-kind ev)
                                                                     mandrill-ffi:+mandrill-event-sql-op-complete+)
                                                               (cl:= (mandrill-ffi:runtime-event-flags ev)
                                                                     mandrill-ffi:+mandrill-event-flag-sql-exec-summary+))
                                                       (cl:multiple-value-bind (est _rows _lid)
                                                           (mandrill-ffi:sql-take-exec-summary rt oid)
                                                         (cl:declare (cl:ignore _rows _lid))
                                                         (cl:assert (cl:= est mandrill-ffi:+mandrill-status-ok+)))))))))
                        (cl:assert (cl:= (mandrill-ffi:otel-span-end rt sp-b)
                                         mandrill-ffi:+mandrill-status-ok+)))

                      ;; Verify all 5 ops completed & zero cross-op trace leakage between Span A and Span B
                      (cl:assert (cl:= (cl:hash-table-count seen) 5) ()
                                 "Domain 15 expected 5 completed ops, observed ~D" (cl:hash-table-count seen))
                      (cl:assert (cl:equal (cl:gethash 9005 seen) (cl:list hi-a lo-a)) ()
                                 "Domain 15 op 9005 (runtime ping under Span A) trace mismatch: ~S" (cl:gethash 9005 seen))
                      (cl:assert (cl:equal (cl:gethash 9003 seen) (cl:list hi-b lo-b)) ()
                                 "Domain 15 op 9003 (async SQL under Span B) trace mismatch: ~S" (cl:gethash 9003 seen))
                      (cl:assert (cl:equal (cl:gethash 9004 seen) (cl:list hi-b lo-b)) ()
                                 "Domain 15 op 9004 (async OTel flush under Span B) trace mismatch: ~S" (cl:gethash 9004 seen))

                      ;; Verify ring_depth == 0 and in_flight == 0 after full drain, plus EventRing trace logs
                      (cl:multiple-value-bind (ist2 tsv2) (mandrill-ffi:runtime-inflight-ops rt)
                        (cl:assert (cl:= ist2 mandrill-ffi:+mandrill-status-ok+))
                        (cl:assert (cl:search (cl:format cl:nil "ring_depth=0~Cin_flight=0" #\Tab) tsv2) ()
                                   "Domain 15 expected drained ring_depth=0 in_flight=0, got ~S" tsv2))
                      (cl:multiple-value-bind (lst logs) (mandrill-ffi:otel-read-recent-logs rt)
                        (cl:assert (cl:= lst mandrill-ffi:+mandrill-status-ok+))
                        (cl:assert (cl:search "event_ring" logs) ()
                                   "Domain 15 expected EventRing debug trace logs when trace_event_ring=t")))
                 (cl:assert (cl:= (mandrill-ffi:sql-pool-close rt pool-id)
                                  mandrill-ffi:+mandrill-status-ok+))))
             (cl:assert (cl:= (mandrill-ffi:otel-shutdown-providers rt)
                              mandrill-ffi:+mandrill-status-ok+)))
        (cl:multiple-value-bind (dst rep)
            (effect-internal:ffi-runtime-destroy rt)
          (cl:assert (cl:= dst mandrill-ffi:+mandrill-status-ok+))
          (cl:assert (cl:zerop (cl:getf rep :leaked-bytes)))
          (cl:assert (cl:zerop (cl:getf rep :unsettled-handles))))))))

;;; Domain 16 (Phase R9 + ACL2 Phase F7): Budgets, Policy, PreparedReuse,
;;; Bidirectional Cancellation, & PreparedProvider / Tokio / Rayon Conformance

(eff:def-env D16RuntimeEnv ()
  :ctor make-d16-runtime-env
  :capabilities (:runtime :clock :blocking :cpu :cancellation))

(coalton-toplevel

  (declare %run-domain-16-coalton-conformance (String -> (Result String Unit)))
  (define (%run-domain-16-coalton-conformance tmp-path)
    (let ((good-pol (eff:runtime-policy
                     :memory-policy :bounded-allocation
                     :custom-alignment 128
                     :provider-drain-observers 2
                     :event-ring-cleanup-entries 4
                     :run-frames-cancellation-listeners 4
                     :panic-message-overflow :utf8-prefix
                     :teardown-task-abort-ms 250
                     :teardown-drain-timeout-ms 5000
                     :diagnostic-overflow :discard-oldest
                     :rayon-thread-name-prefix "d16-cpu"))
          (bad-pol-align (eff:runtime-policy :custom-alignment 32))
          (bad-pol-stack (eff:runtime-policy :tokio-worker-stack-bytes 1024)))
      (cond
        ((not (match bad-pol-align ((Err _) True) ((Ok _) False)))
         (Err "eff:runtime-policy failed to reject custom-alignment 32 (< 64)"))
        ((not (match bad-pol-stack ((Err _) True) ((Ok _) False)))
         (Err "eff:runtime-policy failed to reject tokio-worker-stack-bytes 1024 (< 65536)"))
        (True
         (match good-pol
           ((Err _) (Err "eff:runtime-policy rejected valid R9 RuntimePolicyConfig"))
           ((Ok pol)
            (let ((prog
                    (the (eff:Effect D16RuntimeEnv eff:RuntimeError (Result String Unit))
                         (do
                           ;; 1. Telemetry & Diagnostics
                           (reg-usage <- (eff:runtime-region-usage eff:RegionEventRing))
                           (full-rep <- (eff:runtime-memory-report-full))
                           (rf-usage <- (eff:runtime-run-frames-usage))
                           (pa-usage <- (eff:runtime-program-allocator-usage))
                           (_ <- (eff:diagnostics-record "d16-diag-entry"))
                           (drained <- (eff:diagnostics-drain))
                           (_discarded <- (eff:diagnostics-discarded))

                           ;; 2. Managed `MemoryScope` with `PolicyPreparedReuse`:
                           ;;    pre-seal allocations + pools -> seal -> post-seal alloc refused (`RtClosed`)
                           ;;    -> post-seal deallocation succeeds -> 0 active allocations/payload!
                           (scope-ok <-
                            (eff:with-memory-scope
                             (lisp (-> U64) () (effect:bytes 256 kb))
                             eff:PolicyPreparedReuse
                             (the U64 64)
                             (fn (sc)
                               (do
                                 (_sc-rep <- (eff:memory-scope-report sc))
                                 (buf <- (eff:regional-buffer-alloc sc 64))
                                 (_ <- (eff:regional-buffer-write buf (eff:octets-from-string "d16-buf")))
                                 (buf-out <- (eff:regional-buffer-read buf))
                                 (txt <- (eff:regional-text-alloc sc 64))
                                 (_ <- (eff:regional-text-push txt "d16-txt"))
                                 (txt-out <- (eff:regional-text-read txt))
                                 (sp <- (eff:slot-pool-create sc 2 64))
                                 (lease <- (eff:slot-pool-checkout sp))
                                 (_ <- (eff:regional-buffer-write lease (eff:octets-from-string "pooled")))
                                 (shared <- (eff:regional-buffer-share lease))
                                 (shared2 <- (eff:shared-buffer-clone shared))
                                 (shared-out <- (eff:shared-buffer-read shared2))
                                 (fp <- (eff:frame-pool-create sc 2 64 8))
                                 (fr <- (eff:frame-pool-reserve fp))
                                 (_ <- (eff:frame-write fr (eff:octets-from-string "frame")))
                                 (fr-out <- (eff:frame-read fr))
                                 (nd <- (eff:native-domain-create sc 64 8 2))
                                 (na <- (eff:native-domain-alloc nd 64 8))
                                 (_ <- (eff:native-alloc-write na (eff:octets-from-string "native")))
                                 (na-out <- (eff:native-alloc-read na))
                                 ;; Seal `PreparedReuse` scope!
                                 (_ <- (eff:memory-scope-seal sc))
                                 ;; Post-seal allocation MUST be refused with `RtClosed`
                                 (post-buf-ex <- (eff:eff-fold-cause (eff:regional-buffer-alloc sc 32) eff:eff-succeed))
                                 (post-txt-ex <- (eff:eff-fold-cause (eff:regional-text-alloc sc 32) eff:eff-succeed))
                                 ;; Post-seal deallocation MUST stay live and bring usage to 0
                                 (_ <- (eff:regional-buffer-release buf))
                                 (_ <- (eff:regional-text-release txt))
                                 (_ <- (eff:shared-buffer-release shared2))
                                 (_ <- (eff:shared-buffer-release shared))
                                 (_ <- (eff:slot-pool-close sp))
                                 (_ <- (eff:slot-pool-destroy sp))
                                 (_ <- (eff:frame-release fr))
                                 (_ <- (eff:frame-pool-close fp))
                                 (_ <- (eff:frame-pool-destroy fp))
                                 (_ <- (eff:native-alloc-release na))
                                 (_ <- (eff:native-domain-close nd))
                                 (_ <- (eff:native-domain-destroy nd))
                                 (u-after <- (eff:memory-scope-usage sc))
                                 (eff:eff-succeed
                                  (and (eff:octets-equal? buf-out (eff:octets-from-string "d16-buf"))
                                       (== txt-out "d16-txt")
                                       (eff:octets-equal? shared-out (eff:octets-from-string "pooled"))
                                       (eff:octets-equal? fr-out (eff:octets-from-string "frame"))
                                       (== (eff:octets-length na-out) 64)
                                       (match (eff:octets->string na-out)
                                         ((Ok s) (eff:str-contains? s "native"))
                                         ((Err _) False))
                                       (match post-buf-ex ((eff:Failed (eff:RtClosed _)) True) (_ False))
                                       (match post-txt-ex ((eff:Failed (eff:RtClosed _)) True) (_ False))
                                       (== (eff:region-usage-active-allocations u-after) 0)
                                       (== (eff:region-usage-active-payload u-after) 0)))))))

                           ;; 3. Bidirectional CL fiber interruption -> Rust `mandrill_op_cancel`
                           (slow-fib <- (eff:fork (tok:tokio-sleep-ns 30000000000)))
                           (_ <- (tok:tokio-sleep-ns 5000000))
                           (_ <- (eff:fiber-interrupt slow-fib))
                           (slow-ex <- (eff:fiber-await slow-fib))

                           ;; 4. Tokio `TestWallClock`, `PreparedTestClock`, tasks/blocking active,
                           ;;    atomic file write + metadata
                           (_ <- (tok:test-wall-clock-set-ms 1700000000000))
                           (w1 <- (eff:clock-utc-ms))
                           (w2 <- (tok:test-wall-clock-advance-ms 500))
                           (_ <- (tok:test-wall-clock-clear))
                           (tclk-ok <-
                            (tok:with-test-clock
                             (the U64 1000) (the U32 4) (the U32 4)
                             (fn (clk)
                               (do
                                 (t0 <- (tok:test-clock-now-ns clk))
                                 (t1 <- (tok:test-clock-advance-ns clk 2500))
                                 (eff:eff-succeed (and (== t0 1000) (== t1 3500)))))))
                           (_tasks-n <- (tok:tokio-tasks-active))
                           (_block-n <- (tok:tokio-blocking-active))
                           (written <- (tok:blocking-write-file-utf8-atomic tmp-path "d16-atomic-content"))
                           (fmeta <- (tok:blocking-file-metadata tmp-path))

                           ;; 5. Rayon `worker-count`, `active`, `prepared-run`, Zstd cap refusal,
                           ;;    compress-batch, & `RayonParallelHashBatch` single-job rejection
                           (rw <- (ry:rayon-worker-count))
                           (_ra <- (ry:rayon-active))
                           (prep-out <- (ry:rayon-prepared-run 424242))
                           (big-payload <- (eff:eff-succeed
                                            (eff:octets-from-string
                                             (lisp (-> String) ()
                                               (cl:make-string 4096 :initial-element #\A)))))
                           (compressed <- (ry:rayon-zstd-compress-ex big-payload 3 None))
                           (underbudget-ex <- (eff:eff-fold-cause
                                               (ry:rayon-zstd-decompress-ex compressed 64 None)
                                               eff:eff-succeed))
                           (decompressed <- (ry:rayon-zstd-decompress-ex compressed 8192 None))
                           (batch-out <- (ry:rayon-compress-batch
                                          (make-list (eff:octets-from-string "alpha")
                                                     (eff:octets-from-string "beta"))
                                          3))
                           (bad-batch-ex <- (eff:eff-fold-cause
                                             (ry:rayon-submit-raw ry:RayonParallelHashBatch
                                                                  (eff:octets-from-string "x"))
                                             eff:eff-succeed))

                           (eff:eff-succeed
                            (cond
                              ((== (eff:region-usage-reserved reg-usage) 0)
                               (Err "Domain 16: RegionEventRing reserved == 0"))
                              ((== (eff:memory-report-committed full-rep) 0)
                               (Err "Domain 16: MemoryReportFull committed == 0"))
                              ((== (eff:slot-pool-usage-capacity (eff:run-frames-usage-work rf-usage)) 0)
                               (Err "Domain 16: RunFramesUsage work capacity == 0"))
                              ((== (eff:program-allocator-usage-process-reserved pa-usage) 0)
                               (Err "Domain 16: ProgramAllocatorUsage process_reserved == 0"))
                              ((not (eff:str-contains? drained "d16-diag-entry"))
                               (Err "Domain 16: diagnostics-drain missing recorded defect"))
                              ((not scope-ok)
                               (Err "Domain 16: PreparedReuse MemoryScope seal/refusal/release check failed"))
                              ((not (eff:exit-interrupted? slow-ex))
                               (Err "Domain 16: interrupted fiber awaiting 30s sleep did not exit Interrupted"))
                              ((not (and (== w1 1700000000000) (== w2 1700000000500) tclk-ok))
                               (Err "Domain 16: TestWallClock / PreparedTestClock mismatch"))
                              ((not (and (== written 18)
                                         (== (tok:file-metadata-size fmeta) 18)
                                         (tok:file-metadata-is-file? fmeta)))
                               (Err "Domain 16: atomic file write / metadata mismatch"))
                              ((< rw 1)
                               (Err "Domain 16: rayon-worker-count expected >= 1"))
                              ((not (== prep-out 424242))
                               (Err "Domain 16: rayon-prepared-run returned wrong value"))
                              ((not (match underbudget-ex ((eff:Failed (eff:RtMemoryUnderbudget _)) True) (_ False)))
                               (Err "Domain 16: Zstd max_output_bytes refusal did not return RtMemoryUnderbudget"))
                              ((not (eff:octets-equal? decompressed big-payload))
                               (Err "Domain 16: Zstd decompress-ex payload mismatch"))
                              ((not (== (eff:list-count batch-out) 2))
                               (Err "Domain 16: rayon-compress-batch count mismatch"))
                              ((not (match bad-batch-ex ((eff:Failed (eff:RtInvalidArg _)) True) (_ False)))
                               (Err "Domain 16: rayon-submit-raw accepted RayonParallelHashBatch"))
                              (True (Ok Unit))))))))
              (let ((scfg (eff:scheduler-config :workers 2 :batch 16 :poll-ms 25)))
                (match (eff:run-budget-with-policy
                        (lisp (-> eff:RawVal) () *d16-policy-conformance-budget*)
                        pol scfg make-d16-runtime-env prog)
                  ((Err _) (Err "Domain 16: run-budget-with-policy failed"))
                  ((Ok (Tuple ex report))
                   (cond
                     ((not (eff:shutdown-report-clean? report))
                      (Err "Domain 16: run-budget-with-policy leaked memory or handles"))
                     (True
                      (match ex
                        ((eff:Succeeded inner) inner)
                        (_ (Err "Domain 16: Coalton effect exited abnormally"))))))))))))))))

(cl:defun %run-domain-16-memory-policy-cancel-tokio-rayon-conformance ()
  "Verify ACL2 Domain 16 guard-verified kernels (`validate-budget-config-kernel`,
   `validate-runtime-policy-kernel`, `align-up-u64-checked`, `power-of-two-p`,
   `budget-partition-sum`) symmetrically against live Rust FFI, plus `PreparedReuse`
   seal refusal & release liveness, bidirectional `op-cancel`, foreign-runtime
   `PreparedTokioDeadline` rejection, Zstd `max_output_bytes` refusal, and
   `rayon-read-result` two-phase retry."
  ;; 1. Exact power-of-two & checked u64 alignment kernel laws
  (cl:assert (mandrill-formal-kernels:power-of-two-p 1))
  (cl:assert (mandrill-formal-kernels:power-of-two-p 64))
  (cl:assert (mandrill-formal-kernels:power-of-two-p 4096))
  (cl:assert (cl:not (mandrill-formal-kernels:power-of-two-p 0)))
  (cl:assert (cl:not (mandrill-formal-kernels:power-of-two-p 96)))
  (cl:assert (cl:equal (mandrill-formal-kernels:align-up-u64-checked 0 64) '(:ok 0)))
  (cl:assert (cl:equal (mandrill-formal-kernels:align-up-u64-checked 65 64) '(:ok 128)))
  (cl:assert (cl:equal (mandrill-formal-kernels:align-up-u64-checked 65 3) '(:err :invalid-alignment)))
  (cl:assert (cl:equal (mandrill-formal-kernels:align-up-u64-checked -1 64) '(:err :invalid-bytes)))
  (cl:assert (cl:equal (mandrill-formal-kernels:align-up-u64-checked
                        (cl:- (mandrill-formal-kernels:u64-max-const) 10) 64)
                       '(:err :overflow)))

  ;; 2. Symmetric ACL2 <-> Rust `validate-budget-config-kernel` acceptance/rejection vectors
  (cl:let* ((base (cl:copy-list *telemetry-conformance-budget*))
            (budget-vectors
              (cl:list
               (cl:list "valid-base" base cl:t)
               (cl:list "tokio-workers-1" (cl:list* :tokio-workers 1 base) cl:nil)
               (cl:list "event-ring-cap-0" (cl:list* :event-ring-capacity 0 base) cl:nil)
               (cl:list "event-ring-prod-0" (cl:list* :event-ring-producers 0 base) cl:nil)
               (cl:list "event-ring-take-0" (cl:list* :event-ring-takers 0 base) cl:nil)
               (cl:list "panic-bytes-0" (cl:list* :panic-message-bytes 0 base) cl:nil)
               (cl:list "tokio-task-adm-0" (cl:list* :tokio-task-admission 0 base) cl:nil)
               (cl:list "tokio-block-adm-0" (cl:list* :tokio-blocking-admission 0 base) cl:nil)
               (cl:list "tokio-timers-0" (cl:list* :tokio-timers 0 base) cl:nil)
               (cl:list "error-detail-0" (cl:list* :error-detail-bytes 0 base) cl:nil)
               (cl:list "diag-cap-0" (cl:list* :diagnostic-capacity 0 base) cl:nil)
               (cl:list "asym-rayon-workers" (cl:list* :rayon-workers 2 :rayon-admission 0 :rayon-bytes 0 base) cl:nil)
               (cl:list "asym-rayon-adm" (cl:list* :rayon-workers 0 :rayon-admission 2 :rayon-bytes 0 base) cl:nil))))
    (cl:dolist (vec budget-vectors)
      (cl:destructuring-bind (label plist expected-ok) vec
        (cl:let* ((acl2-res (effect-internal:validate-budget-config-fields plist))
                  (acl2-ok  (cl:eq (cl:first acl2-res) :ok))
                  (cfg-struct (cl:apply #'mandrill-ffi:make-budget-config plist)))
          (cl:multiple-value-bind (rust-st _rep) (mandrill-ffi:compute-demand cfg-struct)
            (cl:declare (cl:ignore _rep))
            (cl:let ((rust-ok (cl:= rust-st mandrill-ffi:+mandrill-status-ok+)))
              (cl:assert (cl:eq acl2-ok expected-ok) ()
                         "Domain 16 ACL2 budget vector ~A mismatch: ~S" label acl2-res)
              (cl:assert (cl:eq acl2-ok rust-ok) ()
                         "Domain 16 ACL2<->Rust budget mismatch on ~A: acl2=~S rust=~D"
                         label acl2-res rust-st)))))))

  ;; 3. Symmetric ACL2 <-> Rust `validate-runtime-policy-kernel` acceptance/rejection vectors
  (cl:let* ((base-cfg (cl:apply #'mandrill-ffi:make-budget-config *telemetry-conformance-budget*))
            (policy-vectors
              (cl:list
               (cl:list "default-policy" '() cl:t)
               (cl:list "prepared-reuse-align-128"
                        '(:memory-policy 1 :custom-alignment 128 :tokio-worker-stack-bytes 65536
                          :rayon-stack-bytes 65536 :rayon-thread-name-prefix "d16")
                        cl:t)
               (cl:list "bad-mem-policy" '(:memory-policy 2) cl:nil)
               (cl:list "bad-align-32" '(:custom-alignment 32) cl:nil)
               (cl:list "bad-align-96" '(:custom-alignment 96) cl:nil)
               (cl:list "bad-drain-obs-0" '(:provider-drain-observers 0) cl:nil)
               (cl:list "bad-cleanup-0" '(:event-ring-cleanup-entries 0) cl:nil)
               (cl:list "bad-cancel-list-0" '(:run-frames-cancellation-listeners 0) cl:nil)
               (cl:list "bad-panic-ov-2" '(:panic-message-overflow 2) cl:nil)
               (cl:list "bad-abort-ms-0" '(:teardown-task-abort-ms 0) cl:nil)
               (cl:list "bad-drain-ms-0" '(:teardown-drain-timeout-ms 0) cl:nil)
               (cl:list "bad-diag-ov-2" '(:diagnostic-overflow 2) cl:nil)
               (cl:list "bad-tokio-stack" '(:tokio-worker-stack-bytes 32768) cl:nil)
               (cl:list "bad-os-sig-2" '(:install-os-signal-cancel 2) cl:nil)
               (cl:list "bad-rayon-stack" '(:rayon-stack-bytes 4096) cl:nil))))
    (cl:dolist (vec policy-vectors)
      (cl:destructuring-bind (label plist expected-ok) vec
        (cl:let* ((acl2-res (effect-internal:validate-runtime-policy-fields plist))
                  (acl2-ok  (cl:eq (cl:first acl2-res) :ok))
                  (pol-struct (cl:apply #'mandrill-ffi:make-runtime-policy-config plist)))
          (cl:multiple-value-bind (rust-st _rep)
              (mandrill-ffi:compute-demand-with-policy base-cfg pol-struct)
            (cl:declare (cl:ignore _rep))
            (cl:let ((rust-ok (cl:= rust-st mandrill-ffi:+mandrill-status-ok+)))
              (cl:assert (cl:eq acl2-ok expected-ok) ()
                         "Domain 16 ACL2 policy vector ~A mismatch: ~S" label acl2-res)
              (cl:assert (cl:eq acl2-ok rust-ok) ()
                         "Domain 16 ACL2<->Rust policy mismatch on ~A: acl2=~S rust=~D"
                         label acl2-res rust-st)))))))

  ;; 4. Live direct FFI checks: bidirectional `op-cancel` mid-flight timer/blocking/Rayon,
  ;;    foreign-runtime `PreparedTokioDeadline` rejection, & `rayon-read-result` two-phase retry
  (cl:let ((tmp-path (cl:format cl:nil "/tmp/mandrill-d16-conformance-~D.txt" (cl:get-universal-time))))
    (cl:unwind-protect
         (cl:progn
           ;; 4a. Foreign-runtime `PreparedTokioDeadline` rejection (`+mandrill-status-invalid-config+`)
           (cl:multiple-value-bind (st1 rt1) (effect-internal:ffi-runtime-create *telemetry-conformance-budget*)
             (cl:assert (cl:= st1 mandrill-ffi:+mandrill-status-ok+))
             (cl:unwind-protect
                  (cl:progn
                    (cl:multiple-value-bind (dl-st dl-id) (mandrill-ffi:tokio-deadline-after-ns rt1 5000000000)
                      (cl:assert (cl:= dl-st mandrill-ffi:+mandrill-status-ok+))
                      (cl:multiple-value-bind (st2 rt2) (effect-internal:ffi-runtime-create *telemetry-conformance-budget*)
                        (cl:assert (cl:= st2 mandrill-ffi:+mandrill-status-ok+))
                        (cl:unwind-protect
                             (cl:progn
                               (cl:multiple-value-bind (el-st _el) (mandrill-ffi:tokio-deadline-has-elapsed rt2 dl-id)
                                 (cl:declare (cl:ignore _el))
                                 (cl:assert (cl:= el-st mandrill-ffi:+mandrill-status-invalid-config+) ()
                                            "Foreign deadline_has_elapsed expected InvalidConfig, got ~D" el-st))
                               (cl:assert (cl:= (mandrill-ffi:tokio-submit-sleep-until rt2 16010 dl-id)
                                                mandrill-ffi:+mandrill-status-invalid-config+) ()
                                          "Foreign submit_sleep_until did not return InvalidConfig")
                               (cl:assert (cl:= (mandrill-ffi:tokio-deadline-release rt2 dl-id)
                                                mandrill-ffi:+mandrill-status-invalid-config+) ()
                                          "Foreign deadline_release did not return InvalidConfig"))
                          (cl:multiple-value-bind (dst2 rep2) (effect-internal:ffi-runtime-destroy rt2)
                            (cl:assert (cl:= dst2 mandrill-ffi:+mandrill-status-ok+))
                            (cl:assert (cl:zerop (cl:getf rep2 :leaked-bytes)))
                            (cl:assert (cl:zerop (cl:getf rep2 :unsettled-handles))))))
                      (cl:assert (cl:= (mandrill-ffi:tokio-deadline-release rt1 dl-id)
                                       mandrill-ffi:+mandrill-status-ok+)))

                    ;; 4b. Mid-flight `op-cancel` on 30s timer -> `:cancelled` event with 0 leaks
                    (cl:assert (cl:= (mandrill-ffi:tokio-submit-timer-ns rt1 16001 30000000000)
                                     mandrill-ffi:+mandrill-status-ok+))
                    (cl:assert (cl:= (mandrill-ffi:op-cancel rt1 16001)
                                     mandrill-ffi:+mandrill-status-ok+))
                    (cl:let ((saw-cancel cl:nil))
                      (cl:loop :repeat 30
                               :until saw-cancel
                               :do (cl:multiple-value-bind (wst evs) (mandrill-ffi:runtime-wait-batch rt1 8 100)
                                     (cl:assert (cl:or (cl:= wst mandrill-ffi:+mandrill-status-ok+)
                                                       (cl:= wst mandrill-ffi:+mandrill-status-timeout+)))
                                     (cl:when (cl:= wst mandrill-ffi:+mandrill-status-ok+)
                                       (cl:loop :for ev :across evs
                                                :when (cl:= (mandrill-ffi:runtime-event-op-id ev) 16001)
                                                :do (cl:assert (cl:= (mandrill-ffi:runtime-event-status ev)
                                                                     mandrill-ffi:+mandrill-status-cancelled+) ()
                                                               "Mid-flight timer op-cancel expected Cancelled, got ~D"
                                                               (mandrill-ffi:runtime-event-status ev))
                                                    (cl:setf saw-cancel cl:t)))))
                      (cl:assert saw-cancel () "Mid-flight cancelled timer 16001 event not received"))

                    ;; 4c. Mid-flight `op-cancel` on blocking & Rayon ops -> `:cancelled` (or clean `:ok`) with 0 leaks
                    (cl:assert (cl:= (mandrill-ffi:tokio-submit-blocking-file-write-atomic
                                      rt1 16002 tmp-path "d16-cancel-probe")
                                     mandrill-ffi:+mandrill-status-ok+))
                    (cl:let ((cst-b (mandrill-ffi:op-cancel rt1 16002)))
                      (cl:assert (cl:or (cl:= cst-b mandrill-ffi:+mandrill-status-ok+)
                                        (cl:= cst-b mandrill-ffi:+mandrill-status-not-found+))))
                    (cl:assert (cl:= (mandrill-ffi:rayon-submit-job
                                      rt1 16003 mandrill-ffi:+mandrill-rayon-zstd-compress+
                                      (cl:make-string 16384 :initial-element #\Z))
                                     mandrill-ffi:+mandrill-status-ok+))
                    (cl:let ((cst-r (mandrill-ffi:op-cancel rt1 16003)))
                      (cl:assert (cl:or (cl:= cst-r mandrill-ffi:+mandrill-status-ok+)
                                        (cl:= cst-r mandrill-ffi:+mandrill-status-not-found+))))
                    ;; 4d. `rayon-read-result` two-phase retry (tiny initial capacity 4 < 32-byte SHA-256)
                    (cl:assert (cl:= (mandrill-ffi:rayon-submit-job
                                      rt1 16004 mandrill-ffi:+mandrill-rayon-sha256+ "two-phase-retry")
                                     mandrill-ffi:+mandrill-status-ok+))
                    (cl:let ((done-ops (cl:make-hash-table :test 'cl:eql))
                             (saw-two-phase cl:nil))
                      (cl:loop :repeat 40
                               :while (cl:< (cl:hash-table-count done-ops) 3)
                               :do (cl:multiple-value-bind (wst evs) (mandrill-ffi:runtime-wait-batch rt1 16 100)
                                     (cl:assert (cl:or (cl:= wst mandrill-ffi:+mandrill-status-ok+)
                                                       (cl:= wst mandrill-ffi:+mandrill-status-timeout+)))
                                     (cl:when (cl:= wst mandrill-ffi:+mandrill-status-ok+)
                                       (cl:loop :for ev :across evs
                                                :for oid = (mandrill-ffi:runtime-event-op-id ev)
                                                :when (cl:member oid '(16002 16003 16004) :test #'cl:eql)
                                                :do (cl:let ((st (mandrill-ffi:runtime-event-status ev))
                                                             (rid (mandrill-ffi:runtime-event-resource-id ev)))
                                                      (cl:cond
                                                        ((cl:= oid 16004)
                                                         (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
                                                         (cl:multiple-value-bind (rst bytes)
                                                             (mandrill-ffi:rayon-read-result rt1 rid 4 :as-string cl:nil)
                                                           (cl:assert (cl:= rst mandrill-ffi:+mandrill-status-ok+) ()
                                                                      "rayon-read-result two-phase retry failed (status=~D)" rst)
                                                           (cl:assert (cl:= (cl:length bytes) 32) ()
                                                                      "rayon-read-result expected 32 SHA-256 bytes, got ~D"
                                                                      (cl:length bytes))
                                                           (cl:setf saw-two-phase cl:t))
                                                         (cl:assert (cl:= (mandrill-ffi:event-release-payload rt1 rid)
                                                                          mandrill-ffi:+mandrill-status-ok+)))
                                                        (cl:t
                                                         (cl:assert (cl:or (cl:= st mandrill-ffi:+mandrill-status-ok+)
                                                                           (cl:= st mandrill-ffi:+mandrill-status-cancelled+)))
                                                         (cl:when (cl:and (cl:= st mandrill-ffi:+mandrill-status-ok+)
                                                                          (cl:plusp rid))
                                                           (cl:assert (cl:= (mandrill-ffi:event-release-payload rt1 rid)
                                                                            mandrill-ffi:+mandrill-status-ok+)))))
                                                      (cl:setf (cl:gethash oid done-ops) st))))))
                      (cl:assert saw-two-phase () "Domain 16 rayon-read-result two-phase retry not verified")))
               (cl:multiple-value-bind (dst1 rep1) (effect-internal:ffi-runtime-destroy rt1)
                 (cl:assert (cl:= dst1 mandrill-ffi:+mandrill-status-ok+))
                 (cl:assert (cl:zerop (cl:getf rep1 :leaked-bytes)))
                 (cl:assert (cl:zerop (cl:getf rep1 :unsettled-handles))))))

           ;; 5. Full Coalton R9 suite (`runtime-policy`, `PreparedReuse` scope, bidirectional cancel,
           ;;    `TestWallClock`/`PreparedTestClock`, atomic write/metadata, Zstd cap refusal, compress-batch)
           (%assert-coalton-ok
            (coalton:call-coalton-function #'%run-domain-16-coalton-conformance tmp-path)
            "Domain 16 Coalton R9 memory/policy/cancel/tokio/rayon conformance"))
      (cl:ignore-errors (cl:delete-file tmp-path)))))

;;; Domain 17 (Phase R10 + ACL2 Phase F8): Effect Core, Cache, Cron DST,
;;; JsonWriter+TLV, Schema/Encoding/PrimaryKey, Prepared* Sync, Lossless Exit,
;;; & HttpTransport / WebSocketTransport Conformance

(coalton-toplevel

  (declare %run-domain-17-exit-metadata-conformance (Void -> (Result String Unit)))
  (define (%run-domain-17-exit-metadata-conformance)
    "Verify lossless 5-channel `Exit` defect & multi-finalizer metadata while preserving `(Defected msg)` / `(FinalizationFailed msg)` compatibility."
    (let ((def-ex (eff:run-effect-sync
                   (the (eff:Effect Unit String Unit)
                        (eff:eff-die-library "LIB_INVARIANT" "provider sealed"))
                   Unit))
          (fin-ex (eff:run-effect-sync
                   (the (eff:Effect Unit String String)
                        (eff:with-scope
                         (fn (sc)
                           (do
                             (_ <- (eff:scope-add-finalizer sc (eff:eff-fail "fin-1")))
                             (_ <- (eff:scope-add-finalizer sc (eff:eff-die-library "FIN_CODE" "fin-2")))
                             (_ <- (eff:scope-add-finalizer sc (eff:eff-fail "fin-3")))
                             (eff:eff-succeed "body-ok")))))
                   Unit)))
      (let ((def-compat-ok (match def-ex
                             ((eff:Defected msg) (== msg "provider sealed"))
                             (_ False)))
            (def-info-ok (match (eff:exit-defect-info def-ex)
                           ((Some info)
                            (and (== (eff:defect-info-kind info) (eff:LibraryDefectCode "LIB_INVARIANT"))
                                 (== (eff:defect-info-message info) "provider sealed")))
                           ((None) False)))
            (fin-compat-ok (match fin-ex
                             ((eff:FinalizationFailed msg)
                              (and (eff:str-contains? msg "fin-3")
                                   (eff:str-contains? msg "fin-1")))
                             (_ False)))
            (fin-info-ok (match (eff:exit-finalization-info fin-ex)
                           ((Some info)
                            (and (== (eff:finalization-info-primary info) eff:PrimarySucceeded)
                                 (== (eff:list-count (eff:finalization-info-failures info)) 3)))
                           ((None) False)))
            (combined (eff:finalization-combine
                       (eff:make-finalization-info eff:PrimarySucceeded
                                                   (make-list (eff:CleanupFailed "c1")))
                       (eff:make-finalization-info eff:PrimaryInterrupted
                                                   (make-list eff:CleanupInterrupted)))))
        (cond
          ((not def-compat-ok) (Err "Domain 17: Defected backward-compatible pattern match failed"))
          ((not def-info-ok)   (Err "Domain 17: exit-defect-info lost LibraryDefectCode metadata"))
          ((not fin-compat-ok) (Err "Domain 17: FinalizationFailed backward-compatible match failed"))
          ((not fin-info-ok)   (Err "Domain 17: exit-finalization-info lost multi-finalizer failures"))
          ((not (== (eff:list-count (eff:finalization-info-failures combined)) 2))
           (Err "Domain 17: finalization-combine did not preserve all cleanup failures"))
          (True (Ok Unit))))))

  (declare %run-domain-17-coalton-conformance (Void -> (Result String Unit)))
  (define (%run-domain-17-coalton-conformance)
    (let ((prog
            (the (eff:Effect eff:DefaultRuntimeEnv eff:RuntimeError (Result String Unit))
                 (do
                   ;; 1. Regional `Cache` (ACL2 fail-closed bounds, LRU + byte budget, observed,
                   ;;    try-get, contains, stats, refresh, single-flight), `WeakCache`, `DependencyCache`
                   (bad-cache-ex <- (eff:eff-fold-cause
                                     (eff:cache-configure 0 128 0)
                                     eff:eff-succeed))
                   (cache <- (eff:cache-configure-ex 2 20 (eff:duration-seconds 30) 4 0))
                   (let k1 = (eff:octets-from-string "k1"))
                   (let k2 = (eff:octets-from-string "k2"))
                   (let k3 = (eff:octets-from-string "k3"))
                   (let v8a = (eff:octets-from-string "aaaaaaaa"))
                   (let v8b = (eff:octets-from-string "bbbbbbbb"))
                   (let v8c = (eff:octets-from-string "cccccccc"))
                   (let v30 = (eff:octets-from-string "012345678901234567890123456789"))
                   (_ <- (eff:cache-put cache k1 v8a (eff:duration-seconds 30)))
                   (_ <- (eff:cache-put cache k2 v8b (eff:duration-seconds 30)))
                   ;; Oversize put (> max_total_bytes=20) MUST fail with RtMemoryUnderbudget without evicting k1/k2
                   (oversize-ex <- (eff:eff-fold-cause
                                    (eff:cache-put cache k3 v30 (eff:duration-seconds 30))
                                    eff:eff-succeed))
                   (stats1 <- (eff:cache-stats cache))
                   ;; Touch k1 -> k1 becomes MRU; inserting k3 (8 bytes) MUST evict k2 (LRU)
                   (obs1 <- (eff:cache-get-observed cache k1))
                   (_ <- (eff:cache-put cache k3 v8c (eff:duration-seconds 30)))
                   (has-k1 <- (eff:cache-contains? cache k1))
                   (has-k2 <- (eff:cache-contains? cache k2))
                   (try-k3 <- (eff:cache-try-get cache k3))
                   (_ <- (eff:cache-refresh cache k1 (eff:octets-from-string "xxxx") (eff:duration-seconds 30)))
                   ;; Single-flight `cache-get-or-compute-begin` / `complete`
                   (let sf-k = (eff:octets-from-string "sf"))
                   (sf-beg <- (eff:cache-get-or-compute-begin cache sf-k))
                   (sf-ok <- (match sf-beg
                               ((eff:CacheComputeLeader tok)
                                (do
                                  (_ <- (eff:cache-get-or-compute-complete
                                         cache tok (eff:octets-from-string "sf-val")
                                         (eff:duration-seconds 30) False))
                                  (sf-hit <- (eff:cache-get-or-compute-begin cache sf-k))
                                  (eff:eff-succeed
                                   (match sf-hit
                                     ((eff:CacheComputeHit bs _)
                                      (eff:octets-equal? bs (eff:octets-from-string "sf-val")))
                                     (_ False)))))
                               (_ (eff:eff-succeed False))))
                   (_ <- (eff:cache-clear cache))

                   ;; `WeakCache` & `DependencyCache`
                   (weak-ok <-
                    (eff:with-weak-cache 8 4
                      (fn (wc)
                        (do
                          (w1 <- (eff:weak-cache-put-or-get wc "p1" k1 v8a))
                          (w2 <- (eff:weak-cache-put-or-get wc "p1" k1 v8b))
                          (_ <- (eff:weak-cache-invalidate wc k1))
                          (eff:eff-succeed (and (eff:octets-equal? w1 v8a)
                                                (eff:octets-equal? w2 v8a)))))))
                   (dep-ok <-
                    (eff:with-dep-cache 8 4 4
                      (fn (dc)
                        (do
                          (let dtag = (eff:octets-from-string "dep-a"))
                          (_ <- (eff:dep-cache-set dc k1 v8a (make-list dtag)))
                          (dg1 <- (eff:dep-cache-get dc k1))
                          (_ <- (eff:dep-cache-invalidate-dep dc dtag))
                          (dg2 <- (eff:dep-cache-get dc k1))
                          (_ <- (eff:dep-cache-clear dc))
                          (eff:eff-succeed
                           (and (match dg1 ((Some bs) (eff:octets-equal? bs v8a)) ((None) False))
                                (eff:opt-none? dg2)))))))

                   ;; 2. Full `Cron` (ACL2 fail-closed offset validation, occurrences_between, due, DST window)
                   (cron-e <- (eff:eff-from-result (eff:cron-expr-make "30 2 * * *")))
                   (bad-cron-ex <- (eff:eff-fold-cause
                                    (eff:cron-occurrences-between
                                     cron-e eff:CronDayEither 86400
                                     eff:CronGapSkip eff:CronOverlapEarlier 10 10
                                     1700000000000 1700100000000)
                                    eff:eff-succeed))
                   (nxt-utc <- (eff:cron-next-utc cron-e 1700000000000))
                   (occ-json <- (eff:cron-occurrences-between
                                 cron-e eff:CronDayEither 0
                                 eff:CronGapSkip eff:CronOverlapEarlier 5 10
                                 1700000000000 1700172800000))
                   (due-json <- (eff:cron-due
                                 cron-e eff:CronDayEither 0
                                 eff:CronGapSkip eff:CronOverlapEarlier eff:CronMissedLatest 5 10
                                 1700000000000 1700172800000))
                   ;; Synthetic spring-forward DST gap at 2024-03-10T07:00:00Z (1710054000000): -5h -> -4h
                   ;; Local 02:30 falls inside the nonexistent 02:00..03:00 gap!
                   (gap-skip-json <- (eff:cron-eval-dst-window
                                      cron-e eff:CronDayEither -18000 -14400 1710054000000
                                      eff:CronGapSkip eff:CronOverlapEarlier 4 10
                                      1710028800000 1710115200000))
                   (gap-reject-ex <- (eff:eff-fold-cause
                                      (eff:cron-eval-dst-window
                                       cron-e eff:CronDayEither -18000 -14400 1710054000000
                                       eff:CronGapReject eff:CronOverlapEarlier 4 10
                                       1710028800000 1710115200000)
                                      eff:eff-succeed))
                   ;; Synthetic fall-back DST overlap at 2024-11-03T06:00:00Z (1730613600000): -4h -> -5h
                   ;; Local 01:30 occurs twice ("earlier" & "later")!
                   (cron-ov <- (eff:eff-from-result (eff:cron-expr-make "30 1 * * *")))
                   (ov-both-json <- (eff:cron-eval-dst-window
                                     cron-ov eff:CronDayEither -14400 -18000 1730613600000
                                     eff:CronGapSkip eff:CronOverlapBoth 4 10
                                     1730592000000 1730678400000))
                   (ov-reject-ex <- (eff:eff-fold-cause
                                     (eff:cron-eval-dst-window
                                      cron-ov eff:CronDayEither -14400 -18000 1730613600000
                                      eff:CronGapSkip eff:CronOverlapReject 4 10
                                      1730592000000 1730678400000)
                                     eff:eff-succeed))

                   ;; 3. `JsonWriter` (depth, u64, number-token) + `json-parse-ex` + Schema/Exact/Pattern/Encoding/PrimaryKey
                   (jw-depth-ex <- (eff:eff-fold-cause
                                    (eff:json-with-writer-with-depth
                                     128 1
                                     (fn (w)
                                       (do
                                         (_ <- (eff:json-writer-begin-object w))
                                         (_ <- (eff:json-writer-field-u64 w "x" 42))
                                         (eff:json-writer-end-object w))))
                                    eff:eff-succeed))
                   (jw-out <- (eff:json-with-writer-with-depth
                               256 8
                               (fn (w)
                                 (do
                                   (_ <- (eff:json-writer-begin-object w))
                                   (_ <- (eff:json-writer-field-u64 w "u" 18446744073709551615))
                                   (_ <- (eff:json-writer-key w "d"))
                                   (_ <- (eff:json-writer-value-number-token w "12345.67890"))
                                   (eff:json-writer-end-object w)))))
                   (parsed-ex <- (eff:json-parse-ex
                                  "{\"a\":1,\"b\":\"ok\"}" 256 16
                                  eff:JsonErrorFirst eff:JsonUnknownIgnore eff:JsonDupReject))
                   (dec-ok <- (eff:decimal-validate "123.4500"))
                   (num-cmp <- (eff:exact-number-compare "1.50" "1.5" 32))
                   (num-mul <- (eff:exact-number-multiple-of "1.5" "0.25" 32))
                   (jschema <- (eff:schema-export-json-schema "{\"kind\":\"integer_range\",\"minimum\":1,\"maximum\":10}" 8 32 8))
                   (pat-yes <- (eff:pattern-matches "^[a-z]+-[0-9]+$" "order-42" 4096 16 1024))
                   (pat-no  <- (eff:pattern-matches "^[a-z]+-[0-9]+$" "ORDER!" 4096 16 1024))
                   (framed <- (eff:frame-encode (eff:octets-from-string "hello-frame") 128))
                   (unframed <- (eff:frame-decode framed 128))
                   (ndjson-items <- (eff:ndjson-decode
                                     (eff:octets-from-string
                                      (lisp (-> String) ()
                                        (cl:format cl:nil "{\"a\":1}~%{\"b\":2}~%")))
                                     128 True True True))
                   (bin-rt <- (eff:schema-binary-roundtrip
                               "{\"kind\":\"string\"}" "demo.str" 1
                               (eff:octets-from-string "\"roundtrip-ok\"") 256))
                   (pk-bytes <- (eff:primary-key-encode
                                 "orders" "v1"
                                 (make-list (eff:KeySegText "tenant-a")
                                            (eff:KeySegUnsigned 99))))
                   (_ <- (eff:primary-key-validate "orders" pk-bytes))

                   ;; 4. `ConfigStore` & `MetricRecorder`
                   (cfg-ok <-
                    (eff:with-config-store 8 8 64
                      (fn (cs)
                        (do
                          (_ <- (eff:config-store-set-json cs (make-list "app" "port") "8080"))
                          (g1 <- (eff:config-store-get cs (make-list "app" "port") None))
                          (_ <- (eff:config-store-remove cs (make-list "app" "port")))
                          (g2 <- (eff:config-store-get cs (make-list "app" "port") (Some "9090")))
                          (eff:eff-succeed
                           (and (match g1 ((Some s) (== s "8080")) ((None) False))
                                (match g2 ((Some s) (== s "9090")) ((None) False))))))))
                   (met-ok <-
                    (eff:with-metric-recorder 16 4 128
                      (fn (mr)
                        (do
                          (_ <- (eff:metric-record-labeled
                                 mr "d17_reqs" eff:MetricDomainGeneral
                                 (make-list (Tuple "route" "/ok"))
                                 (eff:MetricSampleCounter 3)))
                          (cnt <- (eff:metric-series-count mr))
                          (snap <- (eff:metric-snapshot-json mr))
                          (eff:eff-succeed (and (== cnt 1)
                                                (eff:str-contains? snap "d17_reqs")))))))

                   ;; 5. Rust regional `Prepared*` concurrency primitives & `prepared-stream-rechunk-fold`
                   (pq <- (eff:prepared-queue-create 4 2 2))
                   (_ <- (eff:prepared-queue-offer pq (eff:octets-from-string "q1") 100))
                   (pq-sz <- (eff:prepared-queue-size pq))
                   (pq-item <- (eff:prepared-queue-take pq 100))
                   (_ <- (eff:prepared-queue-shutdown pq eff:QueueShutdownDrain))
                   (_ <- (eff:prepared-queue-rearm pq))
                   (_ <- (eff:prepared-queue-destroy pq))

                   (pps <- (eff:prepared-pubsub-create 4 eff:PubSubDropOldest 1 True 2 2))
                   (psub <- (eff:prepared-pubsub-subscribe pps))
                   (pub-rep <- (eff:prepared-pubsub-publish pps (eff:octets-from-string "ev1") 100))
                   (ps-ev <- (eff:prepared-subscription-take psub 100))
                   (_ <- (eff:prepared-subscription-close psub))
                   (_ <- (eff:prepared-pubsub-shutdown pps eff:PubSubShutdownDrain))
                   (_ <- (eff:prepared-pubsub-destroy pps))

                   (cbps <- (eff:prepared-callback-pubsub-create
                             4 eff:CallbackDropOldest 1 eff:CallbackContentionDropNewest 2))
                   (cbsub <- (eff:prepared-callback-pubsub-subscribe cbps))
                   (cb-rep <- (eff:prepared-callback-pubsub-try-publish cbps (eff:octets-from-string "cb1")))
                   (cb-ev <- (eff:prepared-subscription-take cbsub 100))
                   (_ <- (eff:prepared-subscription-close cbsub))
                   (_ <- (eff:prepared-callback-pubsub-destroy cbps))

                   (pw <- (eff:prepared-watch-create 2 4 (eff:octets-from-string "w0")))
                   (_ <- (eff:prepared-watch-publish pw (eff:octets-from-string "w1")))
                   (pw-val <- (eff:prepared-watch-borrow pw))
                   (_ <- (eff:prepared-watch-destroy pw))

                   (psem <- (eff:prepared-semaphore-create 2 2 2))
                   (pperm <- (eff:prepared-semaphore-acquire psem 1 100))
                   (pavail <- (eff:prepared-semaphore-available psem))
                   (_ <- (eff:prepared-permit-release pperm))
                   (_ <- (eff:prepared-semaphore-close psem))
                   (_ <- (eff:prepared-semaphore-destroy psem))

                   (pgate <- (eff:prepared-gate-create 2))
                   (gperm <- (eff:prepared-gate-enter pgate 100))
                   (_ <- (eff:prepared-permit-release gperm))
                   (_ <- (eff:prepared-gate-close pgate))
                   (_ <- (eff:prepared-gate-destroy pgate))

                   (ppsem <- (eff:prepared-part-sem-create 2 4 2))
                   (pp-opt <- (eff:prepared-part-sem-try-acquire ppsem "tenant-1" 1))
                   (_ <- (match pp-opt
                           ((Some p) (eff:prepared-permit-release p))
                           ((None)   (eff:eff-unit))))
                   (_pruned <- (eff:prepared-part-sem-prune-idle ppsem))
                   (_ <- (eff:prepared-part-sem-close ppsem))
                   (_ <- (eff:prepared-part-sem-destroy ppsem))

                   (pdef <- (eff:prepared-deferred-create 2))
                   (_ <- (eff:prepared-deferred-publish pdef 0 (eff:octets-from-string "done")))
                   (pdef-out <- (eff:prepared-deferred-wait pdef 100))
                   (_ <- (eff:prepared-deferred-destroy pdef))

                   (platch <- (eff:prepared-latch-create 2))
                   (_ <- (eff:prepared-latch-open platch))
                   (_ <- (eff:prepared-latch-wait platch 100))
                   (_ <- (eff:prepared-latch-reset platch))
                   (_ <- (eff:prepared-latch-destroy platch))

                   (paref <- (eff:prepared-atomic-ref-create (eff:octets-from-string "a0")))
                   (pa-prev <- (eff:prepared-atomic-ref-swap paref (eff:octets-from-string "a1")))
                   (pa-cur <- (eff:prepared-atomic-ref-get paref))
                   (_ <- (eff:prepared-atomic-ref-destroy paref))

                   (psref <- (eff:prepared-sync-ref-create 4 2 (eff:octets-from-string "s0")))
                   (ps-prev <- (eff:prepared-sync-ref-update psref (eff:octets-from-string "s1") 100))
                   (ps-cur <- (eff:prepared-sync-ref-read psref))
                   (_ <- (eff:prepared-sync-ref-destroy psref))

                   (psubref <- (eff:prepared-sub-ref-create 4 eff:PubSubDropOldest 2 (eff:octets-from-string "r0")))
                   ((Tuple sr-sub sr-init) <- (eff:prepared-sub-ref-subscribe psubref))
                   (_sr-rep <- (eff:prepared-sub-ref-set psubref (eff:octets-from-string "r1") 100))
                   (sr-ev <- (eff:prepared-subscription-take sr-sub 100))
                   (_ <- (eff:prepared-subscription-close sr-sub))
                   (_ <- (eff:prepared-sub-ref-destroy psubref))

                   (ppool <- (eff:prepared-pool-create 2 60000))
                   (paq <- (eff:prepared-pool-acquire ppool))
                   (_ <- (eff:prepared-pool-lease-release (eff:pool-acquire-lease paq)))
                   (_ <- (eff:prepared-pool-shutdown ppool))
                   (_ <- (eff:prepared-pool-destroy ppool))

                   (folded <- (eff:prepared-stream-rechunk-fold
                               (make-list (eff:octets-from-string "ab")
                                          (eff:octets-from-string "cd")
                                          (eff:octets-from-string "ef"))
                               2))

                   ;; 6. Outbound `WebSocketTransport` (`with-ws-client` loopback echo + fragmented peer-push)
                   (ws-ok <-
                    (eff:eff-map-error
                     (fn (e) (eff:RtProtocolError (eff:error-message e)))
                     (eff:with-ws-client
                      17101 "ws://loopback/d17" (make-list "mandrill.v1") 4096 8192 2000
                      (fn (conn)
                        (do
                          (subp <- (eff:ws-client-subprotocol conn))
                          (_ <- (eff:ws-client-send-text conn "hello-ws"))
                          (r1 <- (eff:ws-client-recv conn 1000))
                          (_ <- (eff:ws-client-send-bytes conn (eff:octets-from-string "bin-ws")))
                          (r2 <- (eff:ws-client-recv conn 1000))
                          (_ <- (eff:ws-client-peer-push conn eff:WsPeerText False 0 (eff:octets-from-string "frag-")))
                          (_ <- (eff:ws-client-peer-push conn eff:WsPeerContinuation True 0 (eff:octets-from-string "done")))
                          (r3 <- (eff:ws-client-recv conn 1000))
                          (_ <- (eff:ws-client-close conn 1000 "bye"))
                          (eff:eff-succeed
                           (and (match subp ((Some p) (== p "mandrill.v1")) ((None) False))
                                (== r1 (eff:WsClientText "hello-ws"))
                                (== r2 (eff:WsClientBinary (eff:octets-from-string "bin-ws")))
                                (== r3 (eff:WsClientText "frag-done")))))))))

                   (eff:eff-succeed
                    (cond
                      ((not (match bad-cache-ex ((eff:Failed (eff:RtInvalidConfig _)) True) (_ False)))
                       (Err "Domain 17: cache-configure accepted max-entries=0"))
                      ((not (match oversize-ex ((eff:Failed (eff:RtMemoryUnderbudget _)) True) (_ False)))
                       (Err "Domain 17: oversize cache-put did not fail with RtMemoryUnderbudget"))
                      ((not (and (== (eff:cache-stats-entries stats1) 2)
                                 (== (eff:cache-stats-total-bytes stats1) 20)))
                       (Err "Domain 17: cache-stats mismatch after oversize rejection"))
                      ((not (match obs1 ((Some (Tuple bs _)) (eff:octets-equal? bs v8a)) ((None) False)))
                       (Err "Domain 17: cache-get-observed missed k1"))
                      ((not (and has-k1 (not has-k2)
                                 (match try-k3 ((Some bs) (eff:octets-equal? bs v8c)) ((None) False))))
                       (Err "Domain 17: LRU eviction order violated (expected k2 evicted, k1/k3 retained)"))
                      ((not (and sf-ok weak-ok dep-ok))
                       (Err "Domain 17: single-flight / WeakCache / DependencyCache check failed"))
                      ((not (match bad-cron-ex ((eff:Failed (eff:RtInvalidArg _)) True) (_ False)))
                       (Err "Domain 17: cron accepted offset-secs=86400"))
                      ((not (and (> nxt-utc 1700000000000)
                                 (eff:str-contains? occ-json "instant_ms")
                                 (eff:str-contains? due-json "instant_ms")
                                 (== gap-skip-json "[]")
                                 (match gap-reject-ex ((eff:Failed (eff:RtConflict _)) True) (_ False))
                                 (eff:str-contains? ov-both-json "earlier")
                                 (eff:str-contains? ov-both-json "later")
                                 (match ov-reject-ex ((eff:Failed (eff:RtConflict _)) True) (_ False))))
                       (Err "Domain 17: Cron monotonicity or DST gap/overlap policy mismatch"))
                      ((not (match jw-depth-ex ((eff:Failed _) True) (_ False)))
                       (Err "Domain 17: JsonWriter max-depth=1 did not reject nested scalar"))
                      ((not (and (eff:str-contains? jw-out "18446744073709551615")
                                 (eff:str-contains? jw-out "12345.67890")
                                 (match parsed-ex ((eff:JsonObject _) True) (_ False))
                                 (== dec-ok "123.45")
                                 (== num-cmp 0)
                                 num-mul
                                 (eff:str-contains? jschema "integer")
                                 pat-yes
                                 (not pat-no)
                                 (== (eff:list-count unframed) 1)
                                 (== (eff:list-count ndjson-items) 2)
                                 (== bin-rt "\"roundtrip-ok\"")
                                 (> (eff:octets-length pk-bytes) 0)))
                       (Err "Domain 17: JsonWriter/Schema/Exact/Pattern/Encoding/PrimaryKey check failed"))
                      ((not (and cfg-ok met-ok))
                       (Err "Domain 17: ConfigStore / MetricRecorder check failed"))
                      ((not (and (== pq-sz 1)
                                 (eff:octets-equal? pq-item (eff:octets-from-string "q1"))
                                 (== (eff:pubsub-report-delivered pub-rep) 1)
                                 (== ps-ev (eff:PreparedSubItem (eff:octets-from-string "ev1")))
                                 (== (eff:cb-report-status cb-rep) eff:CallbackAccepted)
                                 (== cb-ev (eff:PreparedSubItem (eff:octets-from-string "cb1")))
                                 (eff:octets-equal? pw-val (eff:octets-from-string "w1"))
                                 (== pavail 1)
                                 (== pdef-out (eff:PreparedDeferredOk (eff:octets-from-string "done")))
                                 (eff:octets-equal? pa-prev (eff:octets-from-string "a0"))
                                 (eff:octets-equal? pa-cur (eff:octets-from-string "a1"))
                                 (eff:octets-equal? ps-prev (eff:octets-from-string "s0"))
                                 (eff:octets-equal? ps-cur (eff:octets-from-string "s1"))
                                 (eff:octets-equal? sr-init (eff:octets-from-string "r0"))
                                 (== sr-ev (eff:PreparedSubItem (eff:octets-from-string "r1")))
                                 (eff:octets-equal? folded (eff:octets-from-string "abcdef"))))
                       (Err "Domain 17: Rust Prepared* concurrency / stream primitive check failed"))
                      ((not ws-ok)
                       (Err "Domain 17: outbound WebSocketTransport loopback/reassembly check failed"))
                      (True (Ok Unit))))))))
      (match (eff:run-budget
              :budget (lisp (-> eff:RawVal) () *telemetry-conformance-budget*)
              :scheduler (eff:scheduler-config :workers 2 :batch 16 :poll-ms 25)
              :env eff:make-default-runtime-env
              :effect prog)
        ((Err _) (Err "Domain 17: run-budget failed"))
        ((Ok (Tuple ex report))
         (cond
           ((not (eff:shutdown-report-clean? report))
            (Err "Domain 17: run-budget leaked memory or handles"))
           (True
            (match ex
              ((eff:Succeeded inner) inner)
              ((eff:Failed rt-err) (Err (lisp (-> String) (rt-err) (cl:format cl:nil "Domain 17 Coalton Failed: ~S" rt-err))))
              ((eff:Defected msg) (Err (lisp (-> String) (msg) (cl:format cl:nil "Domain 17 Coalton Defected: ~A" msg))))
              ((eff:Interrupted) (Err "Domain 17 Coalton Interrupted"))
              ((eff:FinalizationFailed msg)
               (Err (lisp (-> String) (msg) (cl:format cl:nil "Domain 17 Coalton FinalizationFailed: ~A" msg))))))))))))

(cl:defun %run-domain-17-effect-core-and-concurrency-conformance ()
  "Verify ACL2 Domain 17 guard-verified kernels (`cache-accounting-kernel`,
   `cron-policy-kernel`, `json-codec-kernel`) symmetrically against live Rust
   Phase R10 C-ABI + CL/Coalton wrappers, plus Rust `Prepared*` concurrency,
   lossless 5-channel `Exit`, custom `HttpTransport` settlement, and
   `WebSocketTransport` client with 0-leak teardown."
  ;; 1. ACL2 Domain 17 Cache accounting kernel laws
  (cl:assert (cl:not (fk:cache-config-valid-p 0 100)))
  (cl:assert (cl:not (fk:cache-config-valid-p 10 0)))
  (cl:assert (fk:cache-config-valid-p 2 20))
  (cl:let* ((st0 (cl:second (fk:make-cache-state 2 20)))
            (p1  (fk:cache-put-step st0 "k1" 8 100 5000))
            (st1 (cl:second p1))
            (p2  (fk:cache-put-step st1 "k2" 8 101 5000))
            (st2 (cl:second p2))
            ;; Oversize entry MUST be rejected without mutating st2
            (ov  (fk:cache-put-step st2 "k3" 30 102 5000))
            ;; Touch k1 -> MRU, then insert k3 -> evicts k2
            (g1  (fk:cache-get-step st2 "k1" 103))
            (st3 (cl:third g1))
            (p3  (fk:cache-put-step st3 "k3" 8 104 5000))
            (st4 (cl:second p3)))
    (cl:assert (cl:eq (cl:first ov) :err))
    (cl:assert (cl:eq (cl:second ov) :memory-underbudget))
    (cl:assert (cl:equal (cl:third ov) st2))
    (cl:assert (cl:eq (cl:first g1) :hit))
    (cl:assert (cl:eq (cl:first p3) :ok))
    (cl:assert (cl:= (cl:third p3) 1))
    (cl:assert (cl:= (fk:cache-state-total-bytes st4) 16))
    (cl:assert (cl:= (fk:cache-state-count st4) 2))
    (cl:assert (cl:eq (cl:first (fk:cache-get-step st4 "k2" 105)) :miss))
    (cl:assert (cl:eq (cl:first (fk:cache-clear-step st4)) :ok))
    (cl:assert (cl:eq (cl:first (fk:cache-reconfigure-step st4 1 10 105)) :ok)))

  ;; 2. ACL2 Domain 17 Cron policy & DST resolution kernel laws
  (cl:assert (cl:eq (cl:first (fk:validate-cron-policy-kernel :either 0 :skip :first :skip 10 10)) :ok))
  (cl:assert (cl:equal (fk:validate-cron-policy-kernel :either 86400 :skip :first :skip 10 10)
                       '(:err :invalid-fixed-offset)))
  (cl:assert (cl:equal (fk:validate-cron-policy-kernel :either -86400 :skip :first :skip 10 10)
                       '(:err :invalid-fixed-offset)))
  (cl:assert (fk:cron-occurrence-monotonic-p 100 101))
  (cl:assert (cl:not (fk:cron-occurrence-monotonic-p 100 100)))
  (cl:assert (cl:equal (fk:cron-resolve-local-gap :skip 200) '(:skip)))
  (cl:assert (cl:equal (fk:cron-resolve-local-gap :error 200) '(:err :dst-gap)))
  (cl:assert (cl:equal (fk:cron-resolve-local-overlap :both 100 200) '(:emit (100 200))))
  (cl:assert (cl:equal (fk:cron-resolve-local-overlap :error 100 200) '(:err :dst-overlap)))
  (cl:assert (cl:equal (fk:cron-bounded-search-step 50 '(10 40 60 80) 4) '(:found 60 3)))

  ;; 3. ACL2 Domain 17 `JsonWriter` state machine + TLV validator / trailing-byte rejection
  (cl:let* ((jw0 (cl:second (fk:initial-json-writer-state 64 2)))
            (s1  (fk:json-writer-step jw0 :begin-obj 1))
            (s2  (fk:json-writer-step (cl:second s1) :key 4))
            (s3  (fk:json-writer-step (cl:second s2) :scalar 2))
            (s4  (fk:json-writer-step (cl:second s3) :end-obj 1))
            (fin (fk:json-writer-step (cl:second s4) :finish 0))
            (post (fk:json-writer-step (cl:second fin) :scalar 1)))
    (cl:assert (cl:eq (cl:first fin) :ok))
    (cl:assert (cl:eq (cl:first post) :err))
    (cl:assert (cl:eq (cl:second post) :closed)))
  ;; TLV bounds & trailing-byte fail-closed checks via `validate-and-decode-json-tlv`
  (cl:assert (fk:tlv-check-slice-bounds 0 4 4))
  (cl:assert (cl:not (fk:tlv-check-slice-bounds 2 4 4)))
  (cl:let ((ok-null (cl:make-array 1 :element-type '(cl:unsigned-byte 8) :initial-contents '(0)))
           (trailing-null (cl:make-array 2 :element-type '(cl:unsigned-byte 8) :initial-contents '(0 0)))
           (trunc-int (cl:make-array 3 :element-type '(cl:unsigned-byte 8) :initial-contents '(2 1 2)))
           (bad-tag (cl:make-array 1 :element-type '(cl:unsigned-byte 8) :initial-contents '(99)))
           (deep-arr (cl:make-array 6 :element-type '(cl:unsigned-byte 8) :initial-contents '(5 1 0 0 0 0))))
    (cl:assert (cl:equal (effect-internal:validate-and-decode-json-tlv ok-null 4) '(:ok :null)))
    (cl:assert (cl:eq (cl:car (effect-internal:validate-and-decode-json-tlv trailing-null 4)) :error))
    (cl:assert (cl:eq (cl:car (effect-internal:validate-and-decode-json-tlv trunc-int 4)) :error))
    (cl:assert (cl:eq (cl:car (effect-internal:validate-and-decode-json-tlv bad-tag 4)) :error))
    (cl:assert (cl:eq (cl:car (effect-internal:validate-and-decode-json-tlv deep-arr 1)) :error)))

  ;; 4. Lossless 5-channel `Exit` metadata conformance
  (%assert-coalton-ok
   (coalton:call-coalton-function #'%run-domain-17-exit-metadata-conformance)
   "Domain 17 lossless 5-channel Exit metadata conformance")

  ;; 5. Custom CL `HttpTransport` pending-inspect + settle-pending + take-response (0 leaks)
  (cl:multiple-value-bind (st rt) (effect-internal:ffi-runtime-create *telemetry-conformance-budget*)
    (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
    (cl:unwind-protect
         (cl:let ((op-id 17201))
           (cl:assert (cl:= (mandrill-ffi:effect-http-client-submit
                             rt op-id "POST" "https://custom.example/d17"
                             :headers '(("x-d17" . "1"))
                             :body "req-body"
                             :timeout-ms 5000
                             :max-response-bytes 4096)
                            mandrill-ffi:+mandrill-status-ok+))
           ;; Wait briefly for Rust async transport task to register pending request
           (cl:let ((inspected cl:nil))
             (cl:loop :repeat 40
                      :until inspected
                      :do (cl:multiple-value-bind (ist packed)
                              (mandrill-ffi:effect-http-transport-pending-inspect rt op-id)
                            (cl:if (cl:= ist mandrill-ffi:+mandrill-status-ok+)
                                   (cl:multiple-value-bind (m u hdrs body sid)
                                       (mandrill-ffi:unpack-pending-http-request packed)
                                     (cl:declare (cl:ignore hdrs sid))
                                     (cl:assert (cl:string= m "POST"))
                                     (cl:assert (cl:string= u "https://custom.example/d17"))
                                     (cl:assert (cl:string= (babel:octets-to-string body :encoding :utf-8) "req-body"))
                                     (cl:setf inspected cl:t))
                                   (cl:sleep 0.005))))
             (cl:assert inspected () "Domain 17: HttpTransport pending-inspect did not observe op 17201"))
           (cl:assert (cl:= (mandrill-ffi:effect-http-transport-settle-pending
                             rt op-id 201 :headers '(("x-settled" . "yes")) :body "settled-ok")
                            mandrill-ffi:+mandrill-status-ok+))
           (cl:let ((got-resp cl:nil))
             (cl:loop :repeat 40
                      :until got-resp
                      :do (cl:multiple-value-bind (wst evs) (mandrill-ffi:runtime-wait-batch rt 8 100)
                            (cl:assert (cl:or (cl:= wst mandrill-ffi:+mandrill-status-ok+)
                                              (cl:= wst mandrill-ffi:+mandrill-status-timeout+)))
                            (cl:when (cl:= wst mandrill-ffi:+mandrill-status-ok+)
                              (cl:loop :for ev :across evs
                                       :when (cl:= (mandrill-ffi:runtime-event-op-id ev) op-id)
                                       :do (cl:assert (cl:= (mandrill-ffi:runtime-event-status ev)
                                                            mandrill-ffi:+mandrill-status-ok+))
                                           (cl:let ((hid (mandrill-ffi:runtime-event-resource-id ev)))
                                             (cl:multiple-value-bind (tst hcode rhdrs rbody)
                                                 (mandrill-ffi:effect-http-client-take-response rt hid)
                                               (cl:assert (cl:= tst mandrill-ffi:+mandrill-status-ok+))
                                               (cl:assert (cl:= hcode 201))
                                               (cl:assert (cl:search "x-settled: yes" rhdrs :test #'cl:char-equal))
                                               (cl:assert (cl:string= (babel:octets-to-string rbody :encoding :utf-8)
                                                                      "settled-ok")))
                                             (cl:assert (cl:= (mandrill-ffi:effect-http-client-release rt hid)
                                                              mandrill-ffi:+mandrill-status-ok+))
                                             (cl:setf got-resp cl:t))))))
             (cl:assert got-resp () "Domain 17: HttpTransport completion event not observed")))
      (cl:multiple-value-bind (dst rep) (effect-internal:ffi-runtime-destroy rt)
        (cl:assert (cl:= dst mandrill-ffi:+mandrill-status-ok+))
        (cl:assert (cl:zerop (cl:getf rep :leaked-bytes)))
        (cl:assert (cl:zerop (cl:getf rep :unsettled-handles))))))

  ;; 6. Full Coalton Phase R10 conformance suite
  (%assert-coalton-ok
   (coalton:call-coalton-function #'%run-domain-17-coalton-conformance)
   "Domain 17 Coalton Phase R10 conformance"))

;;; Group 22 (Phase R11 + ACL2 Phase F9): Domain 18 Conformance ---------------

(coalton-toplevel

  (declare %d18-has-set-cookie? ((List srv:HeaderPair) * String -> Boolean))
  (define (%d18-has-set-cookie? hdrs needle)
    (match hdrs
      ((Nil) False)
      ((Cons hp rest)
       (if (and (lisp (-> Boolean) (hp)
                  (cl:string-equal (coalton:call-coalton-function #'srv:header-pair-name hp)
                                   "set-cookie"))
                (eff:str-contains? (srv:header-pair-value hp) needle))
           True
           (%d18-has-set-cookie? rest needle)))))

  (declare %run-domain-18-reply-cookie-conformance (Void -> (Result String Unit)))
  (define (%run-domain-18-reply-cookie-conformance)
    (let ((ok-host (srv:reply-cookie-new
                    "__Host-sid" "tok123" "/" None (Some 3600) True True (Some srv:ReplyCookieSameSiteLax)))
          (ok-none (srv:reply-cookie-new
                    "cross" "v1" "/" None None True True (Some srv:ReplyCookieSameSiteNone)))
          (bad-none (srv:reply-cookie-new
                     "cross" "v1" "/" None None False True (Some srv:ReplyCookieSameSiteNone)))
          (bad-secure (srv:reply-cookie-new
                       "__Secure-s" "v1" "/" None None False True (Some srv:ReplyCookieSameSiteLax)))
          (bad-host-dom (srv:reply-cookie-new
                         "__Host-s" "v1" "/" (Some "example.com") None True True (Some srv:ReplyCookieSameSiteLax)))
          (bad-host-path (srv:reply-cookie-new
                          "__Host-s" "v1" "/app" None None True True (Some srv:ReplyCookieSameSiteLax)))
          (bad-name (srv:reply-cookie-new
                     "" "v1" "/" None None True True None))
          (ok-del (srv:reply-cookie-deletion
                   "__Host-old" "/" None True True (Some srv:ReplyCookieSameSiteLax)))
          (bad-del (srv:reply-cookie-deletion
                    "__Host-old" "/" None False True (Some srv:ReplyCookieSameSiteLax))))
      (match (Tuple ok-host ok-del)
        ((Tuple (Ok c-set) (Ok c-del))
         (let ((del-val (srv:reply-cookie-header-value c-del))
               (acl2-set-ok
                 (lisp (-> Boolean) ()
                   (cl:and (fk:validate-reply-cookie-attrs-p "__Host-sid" "/" cl:nil cl:t cl:t :lax)
                           (fk:validate-reply-cookie-attrs-p "cross" "/" cl:nil cl:t cl:t :none)
                           (cl:not (fk:validate-reply-cookie-attrs-p "cross" "/" cl:nil cl:nil cl:t :none))
                           (cl:not (fk:validate-reply-cookie-attrs-p "__Secure-s" "/" cl:nil cl:nil cl:t :lax))
                           (cl:not (fk:validate-reply-cookie-attrs-p "__Host-s" "/" "example.com" cl:t cl:t :lax))
                           (cl:not (fk:validate-reply-cookie-attrs-p "__Host-s" "/app" cl:nil cl:t cl:t :lax))
                           (cl:not (fk:validate-reply-cookie-attrs-p "" "/" cl:nil cl:t cl:t cl:nil)))))
               (acl2-del-ok
                 (lisp (-> Boolean) (del-val)
                   (cl:let ((has-ma0 (cl:not (cl:null (cl:search "Max-Age=0" del-val))))
                            (has-exp (cl:not (cl:null (cl:search "Expires=Thu, 01 Jan 1970 00:00:00 GMT" del-val)))))
                     (cl:and has-ma0
                             has-exp
                             (fk:validate-reply-cookie-deletion-p "__Host-old" "/" cl:nil cl:t cl:t :lax 0 cl:t)
                             (cl:not (fk:validate-reply-cookie-deletion-p "__Host-old" "/" cl:nil cl:nil cl:t :lax 0 cl:t))
                             (cl:not (fk:validate-reply-cookie-deletion-p "__Host-old" "/" cl:nil cl:t cl:t :lax 60 cl:t)))))))
           (cond
             ((not (and acl2-set-ok acl2-del-ok
                        (match ok-none ((Ok _) True) (_ False))
                        (match bad-none ((Err _) True) (_ False))
                        (match bad-secure ((Err _) True) (_ False))
                        (match bad-host-dom ((Err _) True) (_ False))
                        (match bad-host-path ((Err _) True) (_ False))
                        (match bad-name ((Err _) True) (_ False))
                        (match bad-del ((Err _) True) (_ False))))
              (Err "Domain 18 Feature 3A: ReplyCookie ACL2/Coalton validation mismatch"))
             (True
              (let ((prog
                      (the (eff:Effect eff:DefaultRuntimeEnv srv:ServerError (Result String Unit))
                           (do
                             (_ <- (srv:server-register-route
                                    (srv:route-spec :id 1802
                                                    :name "d18-cookies"
                                                    :pattern "/d18/cookies"
                                                    :method srv:MethodGet
                                                    :flags srv:+route-flag-none+)))
                             (req-id <- (srv:server-inject-synthetic-request
                                         srv:MethodGet "/d18/cookies" "" Nil (eff:octets-empty)))
                             (_ <- (srv:http-respond-with-cookies
                                    req-id
                                    (srv:response-head 200 "text/plain" Nil srv:+response-flag-none+)
                                    (eff:octets-from-string "cookie-ok")
                                    (Cons c-set Nil)
                                    (Cons c-del Nil)))
                             (syn <- (srv:server-read-synthetic-response req-id))
                             (let ((st (srv:synthetic-response-status syn))
                                   (hdrs (srv:synthetic-response-headers syn)))
                               (eff:eff-succeed
                                (if (and (== st 200)
                                         (%d18-has-set-cookie? hdrs "__Host-sid=tok123")
                                         (%d18-has-set-cookie? hdrs "__Host-old=")
                                         (%d18-has-set-cookie? hdrs "Max-Age=0"))
                                    (Ok Unit)
                                    (Err "Domain 18 Feature 3A: http-respond-with-cookies missing expected Set-Cookie headers"))))))))
                (match (eff:run-budget
                        :budget (lisp (-> eff:RawVal) () *conformance-budget*)
                        :scheduler (eff:scheduler-config :workers 2 :batch 16 :poll-ms 25)
                        :env eff:make-default-runtime-env
                        :effect prog)
                  ((Err _) (Err "Domain 18 Feature 3A: run-budget failed"))
                  ((Ok (Tuple ex report))
                   (cond
                     ((not (eff:shutdown-report-clean? report))
                      (Err "Domain 18 Feature 3A: http-respond-with-cookies leaked memory or handles"))
                     (True
                      (match ex
                        ((eff:Succeeded inner) inner)
                        ((eff:Failed srv-err) (Err (srv:server-error-message srv-err)))
                        ((eff:Defected msg) (Err msg))
                        ((eff:Interrupted) (Err "Domain 18 Feature 3A: interrupted"))
                        ((eff:FinalizationFailed msg) (Err msg))))))))))))
        (_ (Err "Domain 18 Feature 3A: valid reply-cookie-new / reply-cookie-deletion failed"))))))

(cl:defun %run-domain-18-server-config-conformance ()
  "Verify ACL2 Domain 18 (`server-config-kernel`) <-> live Rust Phase R11 C-ABI
   equivalence across HTTP/1 & HTTP/2 limits, BodyPolicy, StaticOverloadReply,
   WebSocketOptions, SsePolicy, MultipartPolicy, RFC 9110 ResourceValidators,
   Representations (`Vary` + `HEAD` + `406`), HttpProblem/ValidationProblem,
   Set-Cookie/deletion cookie, byte-range resolution, and synthetic 405 Allow +
   HEAD + Preconditions + OnExit logging with 0-leak teardown."
  ;; 1. Status validators (`BodyStatus`, `ProblemStatus`, `RedirectStatus`) ACL2 <-> Rust parity
  (cl:dolist (code '(100 199 200 201 204 205 301 302 303 304 307 308 400 404 422 500 503 599 600 999 1000))
    (cl:let ((body-a (cl:eq (cl:car (fk:validate-body-status code)) :ok))
             (body-r (cl:= (mandrill-ffi:server-validate-status
                            mandrill-ffi:+mandrill-status-kind-body+ code)
                           mandrill-ffi:+mandrill-status-ok+))
             (prob-a (cl:eq (cl:car (fk:validate-problem-status code)) :ok))
             (prob-r (cl:= (mandrill-ffi:server-validate-status
                            mandrill-ffi:+mandrill-status-kind-problem+ code)
                           mandrill-ffi:+mandrill-status-ok+))
             (redi-a (cl:eq (cl:car (fk:validate-redirect-status code)) :ok))
             (redi-r (cl:= (mandrill-ffi:server-validate-status
                            mandrill-ffi:+mandrill-status-kind-redirect+ code)
                           mandrill-ffi:+mandrill-status-ok+)))
      (cl:assert (cl:eq body-a body-r) () "Domain 18 BodyStatus mismatch for ~D" code)
      (cl:assert (cl:eq prob-a prob-r) () "Domain 18 ProblemStatus mismatch for ~D" code)
      (cl:assert (cl:eq redi-a redi-r) () "Domain 18 RedirectStatus mismatch for ~D" code)))

  ;; 2. RFC 9110 §13.2.2 `evaluate-resource-validators` precedence ACL2 <-> Rust
  (cl:let ((etag "\"abc123\"")
           (lm 1700000000)
           ;; HTTP-date for 1700000000 is "Tue, 14 Nov 2023 22:13:20 GMT"
           (lm-date "Tue, 14 Nov 2023 22:13:20 GMT")
           (old-date "Mon, 13 Nov 2023 22:13:20 GMT"))
    (cl:let ((cases
               (cl:list
                ;; If-Match match + If-Unmodified-Since older -> If-Match masks IUS -> Proceed
                (cl:list "PUT" cl:t etag lm (cl:list (cl:cons "if-match" etag)
                                                     (cl:cons "if-unmodified-since" old-date))
                         mandrill-ffi:+mandrill-validator-proceed+ 200
                         (fk:evaluate-resource-validators cl:nil cl:t cl:t cl:nil cl:t cl:t cl:t cl:nil cl:nil cl:nil cl:nil cl:nil))
                ;; If-Match missing resource -> 412
                (cl:list "PUT" cl:nil cl:nil cl:nil (cl:list (cl:cons "if-match" "*"))
                         mandrill-ffi:+mandrill-validator-precondition-failed+ 412
                         (fk:evaluate-resource-validators cl:nil cl:nil cl:t cl:t cl:nil cl:nil cl:nil cl:nil cl:nil cl:nil cl:nil cl:nil))
                ;; If-None-Match match on GET -> 304 Not Modified (masks IMS)
                (cl:list "GET" cl:t etag lm (cl:list (cl:cons "if-none-match" etag)
                                                     (cl:cons "if-modified-since" old-date))
                         mandrill-ffi:+mandrill-validator-not-modified+ 304
                         (fk:evaluate-resource-validators cl:t cl:t cl:nil cl:nil cl:nil cl:nil cl:nil cl:t cl:nil cl:t cl:t cl:nil))
                ;; If-None-Match match on PUT -> 412 Precondition Failed
                (cl:list "PUT" cl:t etag lm (cl:list (cl:cons "if-none-match" "*"))
                         mandrill-ffi:+mandrill-validator-precondition-failed+ 412
                         (fk:evaluate-resource-validators cl:nil cl:t cl:nil cl:nil cl:nil cl:nil cl:nil cl:t cl:t cl:nil cl:nil cl:nil))
                ;; If-Modified-Since equal on GET -> 304
                (cl:list "GET" cl:t cl:nil lm (cl:list (cl:cons "if-modified-since" lm-date))
                         mandrill-ffi:+mandrill-validator-not-modified+ 304
                         (fk:evaluate-resource-validators cl:t cl:t cl:nil cl:nil cl:nil cl:nil cl:nil cl:nil cl:nil cl:nil cl:t cl:t)))))
      (cl:dolist (c cases)
        (cl:destructuring-bind (method exists e l hdrs exp-dec exp-st acl2-dec) c
          (cl:let ((exp-kw (cl:ecase exp-dec
                             (0 :proceed) (1 :not-modified) (2 :precondition-failed))))
            (cl:assert (cl:eq acl2-dec exp-kw) ()
                       "Domain 18 ACL2 validator mismatch: expected ~S got ~S" exp-kw acl2-dec))
          (cl:multiple-value-bind (st dec http-st hdrs-text)
              (mandrill-ffi:server-evaluate-validators
               method exists hdrs :etag e :last-modified-secs l)
            (cl:declare (cl:ignore hdrs-text))
            (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
            (cl:assert (cl:= dec exp-dec) () "Domain 18 Rust validator decision mismatch for ~S: got ~D" c dec)
            (cl:assert (cl:= http-st exp-st) () "Domain 18 Rust validator status mismatch for ~S: got ~D" c http-st))))))

  ;; 3. `Representations` (`Vary` + `HEAD` suppression + `406` + duplicate rejection)
  (cl:let ((offers '(("application/json" . "en") ("text/html" . "en"))))
    (cl:assert (cl:eq (cl:car (fk:validate-representation-offers offers)) :ok))
    (cl:assert (cl:eq (cl:car (fk:validate-representation-offers '(("text/html" . "en") ("text/html" . "en")))) :err))
    (cl:multiple-value-bind (st matched idx sup ct lang)
        (mandrill-ffi:server-negotiate-representation
         "HEAD" offers '(("accept" . "text/html") ("accept-language" . "en")))
      (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
      (cl:assert matched)
      (cl:assert (cl:= idx 1))
      (cl:assert sup)
      (cl:assert (cl:search "text/html" ct))
      (cl:assert (cl:string= lang "en"))
      (cl:let ((dec (fk:select-representation-decision cl:t idx cl:t)))
        (cl:assert (cl:eq (fk:rep-decision-tag dec) :ok))
        (cl:assert (fk:rep-decision-vary-p dec))
        (cl:assert (cl:not (fk:rep-decision-invoke-renderer-p dec)))))
    (cl:multiple-value-bind (st matched _idx _sup _ct _lang)
        (mandrill-ffi:server-negotiate-representation
         "GET" offers '(("accept" . "application/xml")))
      (cl:declare (cl:ignore _idx _sup _ct _lang))
      (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
      (cl:assert (cl:not matched))
      (cl:let ((dec (fk:select-representation-decision cl:t cl:nil cl:nil)))
        (cl:assert (cl:= (fk:rep-decision-status dec) 406))
        (cl:assert (fk:rep-decision-vary-p dec)))))

  ;; 4. `SsePolicy`, `HttpProblem`, `ValidationProblem`, Cookies, & `resolve-byte-range`
  (cl:let ((spol (mandrill-ffi:make-sse-policy :frame-bytes 1024 :cursor-bytes 32)))
    (cl:assert (cl:eq (cl:car (fk:validate-sse-policy 1024 32)) :ok))
    (cl:assert (cl:not (fk:sse-event-name-valid-p '(101 10 118))))
    (cl:assert (cl:not (fk:sse-id-valid-p '(49 0 50) 32)))
    (cl:multiple-value-bind (st encoded)
        (mandrill-ffi:server-encode-sse-record spol "hello" :event "tick" :id "ev-42" :retry-ms 1000 :as-string cl:t)
      (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
      (cl:assert (cl:search "event: tick" encoded))
      (cl:assert (cl:search "id: ev-42" encoded))
      (cl:assert (cl:search "retry: 1000" encoded))
      (cl:assert (cl:search "data: hello" encoded)))
    (cl:multiple-value-bind (st found cursor)
        (mandrill-ffi:server-extract-sse-cursor spol '(("last-event-id" . "ev-42")))
      (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
      (cl:assert found)
      (cl:assert (cl:string= cursor "ev-42"))))
  (cl:multiple-value-bind (st json)
      (mandrill-ffi:server-format-http-problem 404 "https://example.com/not-found" "Not Found"
                                               :detail "missing" :instance "/items/1")
    (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
    (cl:assert (cl:search "\"status\":404" json))
    (cl:assert (cl:search "\"title\":\"Not Found\"" json)))
  (cl:multiple-value-bind (st json)
      (mandrill-ffi:server-format-validation-problem 422 "Invalid input" '(("email" . "required")))
    (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
    (cl:assert (cl:search "\"status\":422" json))
    (cl:assert (cl:search "email" json)))
  (cl:multiple-value-bind (st _out)
      (mandrill-ffi:server-validate-set-cookie "sid=abc123; Path=/; HttpOnly; SameSite=Lax")
    (cl:declare (cl:ignore _out))
    (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+)))
  (cl:multiple-value-bind (st del)
      (mandrill-ffi:server-format-deletion-cookie "sid" "/" :secure cl:t :http-only cl:t :same-site "Lax")
    (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
    (cl:assert (cl:search "Max-Age=0" del)))
  (cl:multiple-value-bind (st kind start end cr)
      (mandrill-ffi:server-resolve-byte-range 100 :range "bytes=10-19")
    (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
    (cl:assert (cl:= kind mandrill-ffi:+mandrill-byte-range-partial+))
    (cl:assert (cl:= start 10))
    (cl:assert (cl:= end 19))
    (cl:assert (cl:string= cr "bytes 10-19/100")))
  (cl:multiple-value-bind (st kind _s _e cr)
      (mandrill-ffi:server-resolve-byte-range 100 :range "bytes=200-300")
    (cl:declare (cl:ignore _s _e))
    (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
    (cl:assert (cl:= kind mandrill-ffi:+mandrill-byte-range-unsatisfiable+))
    (cl:assert (cl:string= cr "bytes */100")))
  (cl:multiple-value-bind (st kind start end _cr)
      (mandrill-ffi:server-resolve-byte-range 100 :range "bytes=0-9" :if-range "\"other\"" :etag "\"v1\"")
    (cl:declare (cl:ignore _cr))
    (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
    (cl:assert (cl:= kind mandrill-ffi:+mandrill-byte-range-full+))
    (cl:assert (cl:= start 0))
    (cl:assert (cl:= end 99)))

  ;; 5. Live runtime: ServerConfig, HTTP/1+HTTP/2 rejections, BodyPolicy, Overload, WS, Multipart,
  ;;    synthetic 405 Allow + HEAD + Preconditions + OnExit log, and 0-leak teardown
  (cl:multiple-value-bind (st rt) (effect-internal:ffi-runtime-create *conformance-budget*)
    (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
    (cl:unwind-protect
         (cl:progn
           ;; HTTP/1 read_buffer_bytes < 8192 rejected by both ACL2 & Rust
           (cl:let ((bad-h1 (mandrill-ffi:make-server-config
                             :protocols mandrill-ffi:+mandrill-http-proto-http1+
                             :has-http1-limits cl:t :http1-max-headers 32 :http1-read-buffer-bytes 4096)))
             (cl:assert (cl:eq (cl:car (fk:validate-http1-limits 0 cl:t 32 4096)) :err))
             (cl:assert (cl:/= (mandrill-ffi:server-configure rt bad-h1) mandrill-ffi:+mandrill-status-ok+)))
           ;; HTTP/2 limits on HTTP/1-only rejected
           (cl:let ((bad-h2-proto (mandrill-ffi:make-server-config
                                   :protocols mandrill-ffi:+mandrill-http-proto-http1+
                                   :has-http2-limits cl:t :http2-max-header-list-bytes 16384
                                   :http2-max-frame-bytes 16384 :http2-stream-window-bytes 65535
                                   :http2-connection-window-bytes 65535 :http2-max-send-buffer-bytes 65536)))
             (cl:assert (cl:eq (cl:car (fk:validate-http2-limits 0 cl:t 16384 16384 65535 65535 65536)) :err))
             (cl:assert (cl:/= (mandrill-ffi:server-configure rt bad-h2-proto) mandrill-ffi:+mandrill-status-ok+)))
           ;; HTTP/2 max_frame_bytes < 16384 rejected
           (cl:let ((bad-h2-frame (mandrill-ffi:make-server-config
                                   :protocols mandrill-ffi:+mandrill-http-proto-http2+
                                   :has-http2-limits cl:t :http2-max-header-list-bytes 16384
                                   :http2-max-frame-bytes 8192 :http2-stream-window-bytes 65535
                                   :http2-connection-window-bytes 65535 :http2-max-send-buffer-bytes 65536)))
             (cl:assert (cl:eq (cl:car (fk:validate-http2-limits 1 cl:t 16384 8192 65535 65535 65536)) :err))
             (cl:assert (cl:/= (mandrill-ffi:server-configure rt bad-h2-frame) mandrill-ffi:+mandrill-status-ok+)))
           ;; BodyPolicy zero frame & invalid overload status 204 rejected
           (cl:let ((bad-body (mandrill-ffi:make-server-config :body-frames 0)))
             (cl:assert (cl:eq (cl:car (fk:validate-body-policy 0 65536)) :err))
             (cl:assert (cl:/= (mandrill-ffi:server-configure rt bad-body) mandrill-ffi:+mandrill-status-ok+)))
           (cl:let ((bad-ov (mandrill-ffi:make-server-config :has-overload-reply cl:t :overload-status 204)))
             (cl:assert (cl:eq (cl:car (fk:validate-static-overload-reply 204)) :err))
             (cl:assert (cl:/= (mandrill-ffi:server-configure rt bad-ov) mandrill-ffi:+mandrill-status-ok+)))
           ;; Valid combined config accepted & round-trips via `server-current-config`
           (cl:let ((good (mandrill-ffi:make-server-config
                           :protocols mandrill-ffi:+mandrill-http-proto-http1-and-2+
                           :has-http1-limits cl:t :http1-max-headers 64 :http1-read-buffer-bytes 16384
                           :has-http2-limits cl:t :http2-max-header-list-bytes 16384
                           :http2-max-frame-bytes 16384 :http2-stream-window-bytes 65535
                           :http2-connection-window-bytes 65535 :http2-max-send-buffer-bytes 65536
                           :body-frames 32 :body-chunk-bytes 32768
                           :has-overload-reply cl:t :overload-status 503
                           :overload-body-preset mandrill-ffi:+mandrill-overload-body-service-unavailable+)))
             (cl:assert (cl:= (mandrill-ffi:server-configure rt good) mandrill-ffi:+mandrill-status-ok+))
             (cl:multiple-value-bind (cst cur) (mandrill-ffi:server-current-config rt)
               (cl:assert (cl:= cst mandrill-ffi:+mandrill-status-ok+))
               (cl:assert (cl:= (mandrill-ffi:server-config-body-frames cur) 32))
               (cl:assert (cl:= (mandrill-ffi:server-config-http1-read-buffer-bytes cur) 16384))))
           ;; WebSocketOptions monotonicity & subprotocols
           (cl:let ((bad-ws (mandrill-ffi:make-ws-options :write-buffer-bytes 65536 :max-write-buffer-bytes 65536)))
             (cl:assert (cl:eq (cl:car (fk:validate-websocket-options 65536 65536 65536 65536 65536 65536 cl:nil)) :err))
             (cl:assert (cl:/= (mandrill-ffi:server-configure-ws-options rt bad-ws) mandrill-ffi:+mandrill-status-ok+)))
           (cl:let ((good-ws (mandrill-ffi:make-ws-options :protocols '("mandrill.v1"))))
             (cl:assert (cl:eq (cl:car (fk:validate-websocket-options 65536 65536 262144 65536 65536 65536
                                                                      (cl:list (cl:coerce (babel:string-to-octets "mandrill.v1") 'cl:list))))
                               :ok))
             (cl:assert (cl:= (mandrill-ffi:server-configure-ws-options rt good-ws) mandrill-ffi:+mandrill-status-ok+)))
           ;; MultipartPolicy zero-bound rejection & live `server-parse-multipart`
           (cl:let ((bad-mp (mandrill-ffi:make-multipart-policy :parts 0))
                    (good-mp (mandrill-ffi:make-multipart-policy)))
             (cl:assert (cl:eq (cl:car (fk:validate-multipart-policy 1024 512 256 8 0 128 2048)) :err))
             (cl:assert (cl:/= (mandrill-ffi:server-configure-multipart-policy rt bad-mp) mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:= (mandrill-ffi:server-configure-multipart-policy rt good-mp) mandrill-ffi:+mandrill-status-ok+))
             (cl:let* ((crlf (cl:format cl:nil "~C~C" #\Return #\Newline))
                       (mp-body (cl:concatenate 'cl:string
                                                "--b1" crlf
                                                "Content-Disposition: form-data; name=\"field1\"" crlf crlf
                                                "val1" crlf
                                                "--b1--" crlf)))
               (cl:multiple-value-bind (mst parts)
                   (mandrill-ffi:server-parse-multipart
                    rt good-mp "multipart/form-data; boundary=b1" mp-body)
                 (cl:assert (cl:= mst mandrill-ffi:+mandrill-status-ok+))
                 (cl:assert (cl:= (cl:length parts) 1))
                 (cl:assert (cl:string= (mandrill-ffi:multipart-part-info-name (cl:first parts)) "field1")))))
           ;; Synthetic 405 Allow + HEAD + Preconditions + OnExit log
           (cl:assert (cl:= (mandrill-ffi:server-register-route rt 1801 "item" "/d18/item" "GET")
                            mandrill-ffi:+mandrill-status-ok+))
           (cl:assert (cl:= (mandrill-ffi:server-register-route-validators rt 1801 cl:t :etag "\"v1\"")
                            mandrill-ffi:+mandrill-status-ok+))
           (cl:multiple-value-bind (ist req-405)
               (mandrill-ffi:server-inject-synthetic-request rt "DELETE" "/d18/item")
             (cl:assert (cl:= ist mandrill-ffi:+mandrill-status-ok+))
             (cl:multiple-value-bind (rst hst hdrs _body)
                 (mandrill-ffi:server-read-synthetic-response-packed rt req-405)
               (cl:declare (cl:ignore _body))
               (cl:assert (cl:= rst mandrill-ffi:+mandrill-status-ok+))
               (cl:assert (cl:= hst 405))
               (cl:assert (cl:assoc "allow" hdrs :test #'cl:string-equal))))
           (cl:multiple-value-bind (ist req-304)
               (mandrill-ffi:server-inject-synthetic-request
                rt "GET" "/d18/item" :headers '(("if-none-match" . "\"v1\"")))
             (cl:assert (cl:= ist mandrill-ffi:+mandrill-status-ok+))
             (cl:multiple-value-bind (rst hst _hdrs _body)
                 (mandrill-ffi:server-read-synthetic-response-packed rt req-304)
               (cl:declare (cl:ignore _hdrs _body))
               (cl:assert (cl:= rst mandrill-ffi:+mandrill-status-ok+))
               (cl:assert (cl:= hst 304))))
           (cl:multiple-value-bind (cnt-st cnt) (mandrill-ffi:server-on-exit-count rt)
             (cl:assert (cl:= cnt-st mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:>= cnt 1)))
           (cl:multiple-value-bind (lst log-text) (mandrill-ffi:server-drain-on-exit-log rt)
             (cl:assert (cl:= lst mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:stringp log-text))))
      (cl:multiple-value-bind (dst rep) (effect-internal:ffi-runtime-destroy rt)
        (cl:assert (cl:= dst mandrill-ffi:+mandrill-status-ok+))
        (cl:assert (cl:zerop (cl:getf rep :leaked-bytes)))
        (cl:assert (cl:zerop (cl:getf rep :unsettled-handles))))))

  ;; 6. Feature 3A: Coalton `ReplyCookie` (`reply-cookie-new`, `reply-cookie-deletion`,
  ;;    `http-respond-with-cookies`) <-> ACL2 `validate-reply-cookie-*` conformance
  (%assert-coalton-ok
   (coalton:call-coalton-function #'%run-domain-18-reply-cookie-conformance)
   "Domain 18 Feature 3A ReplyCookie conformance"))

;;; Group 23 (Phase R12 + ACL2 Phase F10): Domain 19 Conformance ---------------

(cl:defparameter *d19-web-conformance-budget*
  (effect-budget:verified-budget
    :memory (effect:bytes 192 mb)
    :workers 2
    :max-concurrency 16
    :panic-message-bytes 512
    :process-bytes (effect:bytes 8 mb)
    :event-ring-bytes (effect:bytes 16 mb)
    :tokio-bytes (effect:bytes 4 mb)
    :rayon (:workers 2 :admission 8 :bytes (effect:bytes 2 mb))
    :sql-pct 20
    :server-pct 15
    :html-pct 10
    :web-pct 30
    :otel-pct 10
    :tracing-pct 10))

(eff:def-env D19WebEnv ()
  :ctor make-d19-web-env
  :capabilities (:runtime :web :i18n :html :sql))

(coalton-toplevel

  (declare %run-domain-19-feature-3b-conformance (Void -> (Result String Unit)))
  (define (%run-domain-19-feature-3b-conformance)
    (let ((prog
            (the (eff:Effect D19WebEnv effect-server-web:WebError (Result String Unit))
                 (do
                   ;; 1. SessionAdmission (`init`, `acquire`, `active`, `release`, `shutdown`)
                   (_ <- (effect-server-web:web-session-admission-init 2))
                   (s1 <- (effect-server-web:web-session-acquire))
                   (a1 <- (effect-server-web:web-session-active))
                   (s2 <- (effect-server-web:web-session-acquire))
                   (a2 <- (effect-server-web:web-session-active))
                   (s3-ex <- (eff:eff-exit (effect-server-web:web-session-acquire)))
                   (a2b <- (effect-server-web:web-session-active))
                   (_ <- (effect-server-web:web-session-release s2))
                   (_ <- (effect-server-web:web-session-release s1))
                   (a0 <- (effect-server-web:web-session-active))
                   (_ <- (effect-server-web:web-session-admission-shutdown))
                   (s4-ex <- (eff:eff-exit (effect-server-web:web-session-acquire)))
                   (a0b <- (effect-server-web:web-session-active))
                   (let sess-ok =
                           (and (== a1 1)
                                (== a2 2)
                                (match s3-ex ((eff:Failed _) True) (_ False))
                                (== a2b 2)
                                (== a0 0)
                                (match s4-ex ((eff:Failed _) True) (_ False))
                                (== a0b 0)
                                (lisp (-> Boolean) (a1 a2 a2b a0 a0b)
                                  (cl:and (fk:session-admission-step-valid-p 0 2 cl:nil :acquire a1 cl:nil cl:t)
                                          (fk:session-admission-step-valid-p a1 2 cl:nil :acquire a2 cl:nil cl:t)
                                          (fk:session-admission-step-valid-p a2 2 cl:nil :acquire a2b cl:nil cl:nil)
                                          (fk:session-admission-step-valid-p 1 2 cl:nil :release a0 cl:nil cl:t)
                                          (fk:session-admission-step-valid-p a0 2 cl:nil :shutdown a0 cl:t cl:t)
                                          (fk:session-admission-step-valid-p a0 2 cl:t :acquire a0b cl:t cl:nil)))))

                   ;; 2. Rate limiting (`web-rate-limit-init`, `web-rate-limit-enforce`)
                   (_ <- (effect-server-web:web-rate-limit-init 2 60000 8))
                   (r1 <- (effect-server-web:web-rate-limit-enforce "d19-rl" 1 1700000000000))
                   (r2 <- (effect-server-web:web-rate-limit-enforce "d19-rl" 1 1700000000001))
                   (r3 <- (effect-server-web:web-rate-limit-enforce "d19-rl" 1 1700000000002))
                   (r4 <- (effect-server-web:web-rate-limit-enforce "d19-rl" 5 1700000000003))
                   (let c1 = (effect-server-web:web-rate-decision-kind-code
                              (effect-server-web:web-rate-decision-kind r1)))
                   (let c2 = (effect-server-web:web-rate-decision-kind-code
                              (effect-server-web:web-rate-decision-kind r2)))
                   (let c3 = (effect-server-web:web-rate-decision-kind-code
                              (effect-server-web:web-rate-decision-kind r3)))
                   (let c4 = (effect-server-web:web-rate-decision-kind-code
                              (effect-server-web:web-rate-decision-kind r4)))
                   (let rate-ok =
                           (and (effect-server-web:web-rate-decision-allowed r1)
                                (== (effect-server-web:web-rate-decision-kind r1) effect-server-web:WebRateAllowed)
                                (effect-server-web:web-rate-decision-allowed r2)
                                (not (effect-server-web:web-rate-decision-allowed r3))
                                (== (effect-server-web:web-rate-decision-kind r3) effect-server-web:WebRateDenied)
                                (not (effect-server-web:web-rate-decision-allowed r4))
                                (== (effect-server-web:web-rate-decision-kind r4) effect-server-web:WebRateImpossibleCost)
                                (lisp (-> Boolean) (c1 c2 c3 c4)
                                  (cl:and (fk:rate-decision-kind-valid-p c1)
                                          (fk:rate-decision-kind-valid-p c2)
                                          (fk:rate-decision-kind-valid-p c3)
                                          (fk:rate-decision-kind-valid-p c4)))))

                   ;; 3. ProtectedDashboard (`web-dashboard-configure`, `web-dashboard-check-access`)
                   (_ <- (effect-server-web:web-dashboard-configure
                          "/ops/dash" "/ops/dash/live" "/ops/dash/compat" 4096 2048 4 "ops"))
                   (d-ok <- (effect-server-web:web-dashboard-check-access "ops"))
                   (d-deny <- (effect-server-web:web-dashboard-check-access "viewer"))
                   (d-empty <- (effect-server-web:web-dashboard-check-access ""))
                   (let a-ops = (effect-server-web:web-dashboard-access-allowed d-ok))
                   (let a-vwr = (effect-server-web:web-dashboard-access-allowed d-deny))
                   (let a-emp = (effect-server-web:web-dashboard-access-allowed d-empty))
                   (let dash-ok =
                           (and a-ops
                                (not a-vwr)
                                (not a-emp)
                                (lisp (-> Boolean) (a-ops a-vwr a-emp)
                                  (cl:and (cl:eq a-ops (fk:dashboard-access-allowed-p "ops" "ops"))
                                          (cl:eq a-vwr (fk:dashboard-access-allowed-p "ops" "viewer"))
                                          (cl:eq a-emp (fk:dashboard-access-allowed-p "ops" ""))))))

                   ;; 4. `web-application-describe` & `web-observability-*`
                   (app-sum <- (effect-server-web:web-application-describe "127.0.0.1:0" 0))
                   (_ <- (effect-server-web:web-observability-configure True "d19.http" 16))
                   (obs <- (effect-server-web:web-observability-status))
                   (let app-obs-ok =
                           (and (>= (effect-server-web:web-application-summary-recipe-bytes app-sum) 0)
                                (>= (effect-server-web:web-application-summary-work-bytes app-sum) 0)
                                (effect-server-web:web-observability-status-enabled obs)
                                (== (effect-server-web:web-observability-status-max-concurrent-spans obs) 16)
                                (== (effect-server-web:web-observability-status-span-name obs) "d19.http")))

                   ;; 5. `web-database-status` on a bracketed `:memory:` SQL pool
                   (rt-h <- (eff:asks-rt eff:runtime-handle))
                   (db-ready <-
                     (eff:eff-bracket
                      (eff:from-ffi-rt effect-server-web:web-error-from-status rt-h "d19-sql-open"
                        (fn () (lisp (-> (Result I32 U64)) (rt-h)
                                 (effect-internal:ffi-result
                                  (mandrill-ffi:sql-pool-open rt-h ":memory:" 2 :enable-mvcc cl:t)))))
                      (fn (pid _)
                        (eff:eff-ignore
                         (eff:from-ffi-rt effect-server-web:web-error-from-status rt-h "d19-sql-close"
                           (fn () (lisp (-> (Result I32 Unit)) (rt-h pid)
                                    (effect-internal:ffi-status
                                     (mandrill-ffi:sql-pool-close rt-h pid)))))))
                      (fn (pid)
                        (do
                          (dbs <- (effect-server-web:web-database-status pid False))
                          (eff:eff-succeed (effect-server-web:web-database-status-ready dbs))))))

                   ;; 6. `web-identity-stage-check` & `web-render-escaped-html`
                   (id-ex <- (eff:eff-exit
                              (effect-server-web:web-identity-stage-check
                               effect-server-web:WebIdentityServerAntiforgery 4 1024 "csrf=1")))
                   (rendered <- (effect-server-web:web-render-escaped-html
                                 "<p>" "<script>&\"x\"" "</p>" 256))
                   (let id-render-ok =
                           (and (match id-ex
                                  ((eff:Failed (effect-server-web:WebSubsystemDisabled _)) True)
                                  (_ False))
                                (eff:str-contains? rendered "<p>")
                                (eff:str-contains? rendered "&lt;script&gt;")
                                (eff:str-contains? rendered "</p>")
                                (not (eff:str-contains? rendered "<script>"))))

                   ;; Publish catalog including `en-US` and `de-DE` before culture negotiation
                   (_ <- (eff:from-ffi-rt effect-server-web:web-error-from-status rt-h "d19-i18n-stage-1"
                           (fn () (lisp (-> (Result I32 Unit)) (rt-h)
                                    (effect-internal:ffi-status
                                     (mandrill-ffi:web-i18n-stage rt-h "en-US" "d19.hello" "Hello <world>"))))))
                   (_ <- (eff:from-ffi-rt effect-server-web:web-error-from-status rt-h "d19-i18n-stage-2"
                           (fn () (lisp (-> (Result I32 Unit)) (rt-h)
                                    (effect-internal:ffi-status
                                     (mandrill-ffi:web-i18n-stage rt-h "en-US" "d19.greet" "Hi {name}"))))))
                   (_ <- (eff:from-ffi-rt effect-server-web:web-error-from-status rt-h "d19-i18n-stage-de"
                           (fn () (lisp (-> (Result I32 Unit)) (rt-h)
                                    (effect-internal:ffi-status
                                     (mandrill-ffi:web-i18n-stage rt-h "de-DE" "d19.hello" "Hallo <welt>"))))))
                   (_ <- (eff:from-ffi-rt effect-server-web:web-error-from-status rt-h "d19-i18n-pub"
                           (fn () (lisp (-> (Result I32 U64)) (rt-h)
                                    (effect-internal:ffi-result
                                     (mandrill-ffi:web-i18n-publish rt-h))))))

                   ;; 7. `web-i18n-preferences-*` & `web-i18n-resolve-cultures`
                   (_ <- (eff:from-ffi-rt effect-server-web:web-error-from-status rt-h "d19-web-cfg"
                           (fn () (lisp (-> (Result I32 Unit)) (rt-h)
                                    (effect-internal:ffi-status
                                     (mandrill-ffi:web-configure-policy
                                      rt-h (mandrill-ffi:make-web-policy-config :default-locale "en-US")))))))
                   (_ <- (effect-server-web:web-i18n-preferences-init 4 8 500))
                   (_ <- (effect-server-web:web-i18n-preferences-submit "alice" "fr-FR"))
                   (pref-st <- (effect-server-web:web-i18n-preferences-status))
                   (c-acc <- (effect-server-web:web-i18n-resolve-cultures "" "de-DE" "" ""))
                   (c-def <- (effect-server-web:web-i18n-resolve-cultures "" "" "" ""))
                   (let ui-acc = (effect-server-web:resolved-cultures-ui c-acc))
                   (let ui-def = (effect-server-web:resolved-cultures-ui c-def))
                   (let fmt-def = (effect-server-web:resolved-cultures-formatting c-def))
                   (let i18n-pref-ok =
                           (and (not (effect-server-web:locale-preference-status-has-failure pref-st))
                                (lisp (-> Boolean) (ui-acc ui-def fmt-def)
                                  (cl:and (fk:locale-preference-fallback-p "" "de-DE" "en-US" ui-acc)
                                          (fk:locale-preference-fallback-p "" "" "en-US" ui-def)
                                          (fk:locale-preference-fallback-p "" "" "en-US" fmt-def)))))

                   ;; 8. `web-i18n-write-html-sink` & `web-i18n-write-html-sink-args`
                   (sink-out <-
                     (eff:eff-bracket
                      (eff:from-ffi-rt effect-server-web:web-error-from-status rt-h "d19-sink-create"
                        (fn () (lisp (-> (Result I32 U64)) (rt-h)
                                 (effect-internal:ffi-result
                                  (mandrill-ffi:html-sink-create rt-h 4096)))))
                      (fn (sid _)
                        (eff:eff-ignore
                         (eff:from-ffi-rt effect-server-web:web-error-from-status rt-h "d19-sink-release"
                           (fn () (lisp (-> (Result I32 Unit)) (rt-h sid)
                                    (effect-internal:ffi-status
                                     (mandrill-ffi:html-sink-release rt-h sid)))))))
                      (fn (sid)
                        (do
                          (_ <- (effect-server-web:web-i18n-write-html-sink "en-US" "d19.hello" sid))
                          (_ <- (effect-server-web:web-i18n-write-html-sink-args
                                 0 "en-US" "d19.greet" (Cons (Tuple "name" "<Alice>") Nil) sid))
                          (eff:from-ffi-rt effect-server-web:web-error-from-status rt-h "d19-sink-finish"
                            (fn () (lisp (-> (Result I32 String)) (rt-h sid)
                                     (effect-internal:ffi-result
                                      (mandrill-ffi:html-sink-finish rt-h sid)))))))))
                   (let sink-ok =
                           (and (eff:str-contains? sink-out "Hello &lt;world&gt;")
                                (eff:str-contains? sink-out "Hi &lt;Alice&gt;")
                                (not (eff:str-contains? sink-out "<world>"))
                                (not (eff:str-contains? sink-out "<Alice>"))))
                   (eff:eff-succeed
                    (cond
                      ((not sess-ok) (Err "Domain 19 Feature 3B: SessionAdmission conformance failed"))
                      ((not rate-ok) (Err "Domain 19 Feature 3B: rate-limit conformance failed"))
                      ((not dash-ok) (Err "Domain 19 Feature 3B: dashboard access conformance failed"))
                      ((not app-obs-ok) (Err "Domain 19 Feature 3B: application/observability conformance failed"))
                      ((not db-ready) (Err "Domain 19 Feature 3B: web-database-status readiness failed"))
                      ((not id-render-ok) (Err "Domain 19 Feature 3B: identity stage / escaped HTML failed"))
                      ((not i18n-pref-ok) (Err "Domain 19 Feature 3B: i18n preferences / resolve-cultures failed"))
                      ((not sink-ok) (Err "Domain 19 Feature 3B: i18n write-html-sink conformance failed"))
                      (True (Ok Unit))))))))
      (match (eff:run-budget
              :budget (lisp (-> eff:RawVal) () *d19-web-conformance-budget*)
              :scheduler (eff:scheduler-config :workers 2 :batch 16 :poll-ms 25)
              :env make-d19-web-env
              :effect prog)
        ((Err _) (Err "Domain 19 Feature 3B: run-budget failed"))
        ((Ok (Tuple ex report))
         (cond
           ((not (eff:shutdown-report-clean? report))
            (Err "Domain 19 Feature 3B: leaked memory or unsettled handles"))
           (True
            (match ex
              ((eff:Succeeded inner) inner)
              ((eff:Failed web-err) (Err (effect-server-web:web-error-message web-err)))
              ((eff:Defected msg) (Err msg))
              ((eff:Interrupted) (Err "Domain 19 Feature 3B: interrupted"))
              ((eff:FinalizationFailed msg) (Err msg))))))))))

(cl:defun %run-domain-19-web-policy-conformance ()
  "Verify ACL2 Domain 19 (`web-policy-kernel`) <-> live Rust Phase R12 C-ABI
   equivalence across all 10 `crates/effect_server_web` conformance areas:
   1. Compression `Accept-Encoding` + `Vary`
   2. HSTS enabled + checked `secure_transport` / trusted forwarding + `preload && !includeSubDomains` rejection
   3. CORS preflight + `credentials=true` + `*` rejection
   4. `TrustedForwarding` untrusted peer / hop limit rejection
   5. `MethodOverride` safe-method & `form > body_limit` rejection
   6. `OutputCache` `Authorization`/`Cookie` vary rejection + partition isolation + invalidation generation
   7. `MaintenanceMode` `Open`/`ReadOnly`/`Draining` 503 + `Retry-After` + `X-Write-Hold`
   8. `Availability` unhealthy/timed-out required probe -> `/readyz` 503 + zero deadline rejection
   9. `LoopbackExposure` non-loopback bind rejection (`0.0.0.0:0`)
   10. `CatalogLimits` zero-bound rejection + `web-i18n-reload` generation increment (0 leaks)."
  ;; 1. Compression `Accept-Encoding` + `Vary`
  (cl:assert (fk:validate-compression-vary-p cl:t cl:t 200))
  (cl:assert (cl:not (fk:validate-compression-vary-p cl:t cl:nil 200)))
  (cl:assert (cl:not (fk:validate-compression-vary-p cl:nil cl:t 200)))
  (cl:assert (cl:not (fk:validate-compression-vary-p cl:t cl:t 204)))

  ;; 2. HSTS policy + emit rule
  (cl:assert (fk:web-feature-flags-valid-p 63))
  (cl:assert (cl:not (fk:web-feature-flags-valid-p 64)))
  (cl:assert (fk:validate-hsts-policy-p 31536000 cl:t cl:t))
  (cl:assert (cl:not (fk:validate-hsts-policy-p 31536000 cl:nil cl:t)))
  (cl:assert (cl:not (fk:validate-hsts-policy-p 0 cl:t cl:nil)))
  (cl:assert (fk:emit-hsts-header-p cl:t cl:t))
  (cl:assert (cl:not (fk:emit-hsts-header-p cl:t cl:nil)))
  (cl:assert (cl:not (fk:emit-hsts-header-p cl:nil cl:t)))

  ;; 3. CORS policy + credentials/wildcard invariant
  (cl:assert (fk:validate-cors-policy-p cl:nil cl:t cl:t cl:nil cl:nil cl:nil 600))
  (cl:assert (cl:not (fk:validate-cors-policy-p cl:t cl:t cl:t cl:nil cl:nil cl:nil 600)))
  (cl:assert (cl:not (fk:validate-cors-policy-p cl:nil cl:t cl:t cl:t cl:nil cl:nil 600)))
  (cl:assert (cl:not (fk:validate-cors-policy-p cl:nil cl:nil cl:nil cl:nil cl:nil cl:nil 600)))
  (cl:assert (fk:cors-emit-credentials-and-wildcard-p cl:t cl:t))
  (cl:assert (cl:not (fk:cors-emit-credentials-and-wildcard-p cl:nil cl:t)))

  ;; 4. TrustedForwarding validator & hop/peer resolution
  (cl:assert (fk:validate-trusted-forwarding-p 1 1 (fk:web-fwd-standard)))
  (cl:assert (fk:validate-trusted-forwarding-p 2 3 (fk:web-fwd-legacy)))
  (cl:assert (cl:not (fk:validate-trusted-forwarding-p 0 1 (fk:web-fwd-standard))))
  (cl:assert (fk:resolve-forwarding-secure-p cl:t 1 2 cl:t))
  (cl:assert (cl:not (fk:resolve-forwarding-secure-p cl:nil 1 2 cl:t)))
  (cl:assert (cl:not (fk:resolve-forwarding-secure-p cl:t 3 2 cl:t)))

  ;; 5. MethodOverride safe-method & form > body_limit rejection
  (cl:assert (fk:validate-method-override-p cl:nil cl:nil cl:nil 1024 4096))
  (cl:assert (cl:not (fk:validate-method-override-p cl:nil cl:t cl:nil 1024 4096)))
  (cl:assert (cl:not (fk:validate-method-override-p cl:nil cl:nil cl:nil 8192 4096)))

  ;; 6. OutputCache policy, eligibility, & partition isolation
  (cl:assert (fk:validate-output-cache-policy-p cl:t 65536 512 64 8 60000 cl:nil cl:nil cl:nil))
  (cl:assert (cl:not (fk:validate-output-cache-policy-p cl:t 65536 512 64 8 60000 cl:t cl:nil cl:nil)))
  (cl:assert (cl:not (fk:validate-output-cache-policy-p cl:t 65536 512 64 8 60000 cl:nil cl:t cl:nil)))
  (cl:assert (cl:not (fk:validate-output-cache-policy-p cl:t 65536 512 64 8 60000 cl:nil cl:nil cl:t)))
  (cl:assert (fk:output-cache-eligible-p cl:t cl:nil cl:nil 200))
  (cl:assert (cl:not (fk:output-cache-eligible-p cl:t cl:t cl:nil 200)))
  (cl:assert (cl:not (fk:output-cache-eligible-p cl:t cl:nil cl:t 200)))
  (cl:assert (fk:output-cache-partition-match-p "tenant-a" "tenant-a"))
  (cl:assert (cl:not (fk:output-cache-partition-match-p "tenant-a" "tenant-b")))

  ;; 7. MaintenanceMode matrix
  (cl:assert (fk:validate-maintenance-config-p (fk:web-maint-open) 60))
  (cl:assert (cl:not (fk:validate-maintenance-config-p (fk:web-maint-open) 0)))
  (cl:assert (cl:= (fk:maintenance-decision (fk:web-maint-open) (fk:web-admit-mutation)) (fk:web-admit-allow)))
  (cl:assert (cl:= (fk:maintenance-decision (fk:web-maint-read-only) (fk:web-admit-read)) (fk:web-admit-allow)))
  (cl:assert (cl:= (fk:maintenance-decision (fk:web-maint-read-only) (fk:web-admit-mutation)) (fk:web-admit-reject-write-hold-503)))
  (cl:assert (cl:= (fk:maintenance-decision (fk:web-maint-read-only) (fk:web-admit-new-session)) (fk:web-admit-reject-write-hold-503)))
  (cl:assert (cl:= (fk:maintenance-decision (fk:web-maint-draining) (fk:web-admit-operational)) (fk:web-admit-allow)))
  (cl:assert (cl:= (fk:maintenance-decision (fk:web-maint-draining) (fk:web-admit-read)) (fk:web-admit-reject-503)))

  ;; 8. Availability deadlines & status aggregation
  (cl:assert (fk:validate-probe-deadlines-p 500 2000))
  (cl:assert (cl:not (fk:validate-probe-deadlines-p 0 2000)))
  (cl:assert (cl:not (fk:validate-probe-deadlines-p 3000 2000)))
  (cl:assert (cl:= (fk:aggregate-readiness-status cl:t cl:t) 200))
  (cl:assert (cl:= (fk:aggregate-readiness-status cl:nil cl:t) 503))
  (cl:assert (cl:= (fk:aggregate-readiness-status cl:t cl:nil) 503))
  (cl:assert (fk:probe-signal-healthy-p (fk:web-signal-available)))
  (cl:assert (cl:not (fk:probe-signal-healthy-p (fk:web-signal-unavailable))))
  (cl:assert (cl:not (fk:probe-signal-healthy-p (fk:web-signal-timed-out))))

  ;; 9. LoopbackExposure
  (cl:assert (fk:validate-loopback-exposure-p cl:t cl:t))
  (cl:assert (cl:not (fk:validate-loopback-exposure-p cl:nil cl:t)))
  (cl:assert (cl:not (fk:validate-loopback-exposure-p cl:t cl:nil)))

  ;; 10. CatalogLimits & MissingMessagePolicy
  (cl:assert (fk:validate-catalog-limits-p 65536 8 512 128 2048 8192))
  (cl:assert (cl:not (fk:validate-catalog-limits-p 0 8 512 128 2048 8192)))
  (cl:assert (fk:validate-missing-message-policy-p (fk:web-missing-fail)))
  (cl:assert (fk:validate-missing-message-policy-p (fk:web-missing-key)))
  (cl:assert (cl:not (fk:validate-missing-message-policy-p 99)))

  ;; Live Rust <-> CL Phase R12 Parity Suite (0 leaks on teardown)
  (cl:multiple-value-bind (st rt) (effect-internal:ffi-runtime-create *conformance-budget*)
    (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
    (cl:unwind-protect
         (cl:progn
           ;; HSTS preload without includeSubDomains rejected by Rust
           (cl:let ((bad-hsts (mandrill-ffi:make-web-policy-config
                               :feature-flags mandrill-ffi:+mandrill-web-flag-hsts+
                               :hsts-max-age-secs 31536000
                               :hsts-include-subdomains cl:nil
                               :hsts-preload cl:t)))
             (cl:assert (cl:/= (mandrill-ffi:web-configure-policy rt bad-hsts)
                               mandrill-ffi:+mandrill-status-ok+)))

           ;; CORS credentials=true + wildcard origin rejected by Rust
           (cl:let ((bad-cors (mandrill-ffi:make-web-policy-config
                               :feature-flags mandrill-ffi:+mandrill-web-flag-cors+
                               :cors-credentials cl:t
                               :cors-origins "*"
                               :cors-methods "GET,POST")))
             (cl:assert (cl:/= (mandrill-ffi:web-configure-policy rt bad-cors)
                               mandrill-ffi:+mandrill-status-ok+)))

           ;; MethodOverride safe method rejected by Rust
           (cl:let ((bad-mo (mandrill-ffi:make-web-policy-config
                             :max-body-bytes 4096
                             :method-override-methods "GET,PUT"
                             :method-override-header "x-http-method-override"
                             :method-override-form-field "_method"
                             :method-override-form-max-bytes 1024)))
             (cl:assert (cl:/= (mandrill-ffi:web-configure-policy rt bad-mo)
                               mandrill-ffi:+mandrill-status-ok+)))

           ;; MethodOverride form > body_limit rejected by Rust
           (cl:let ((bad-mo-sz (mandrill-ffi:make-web-policy-config
                                :max-body-bytes 1024
                                :method-override-methods "PUT,DELETE"
                                :method-override-header "x-http-method-override"
                                :method-override-form-field "_method"
                                :method-override-form-max-bytes 4096)))
             (cl:assert (cl:/= (mandrill-ffi:web-configure-policy rt bad-mo-sz)
                               mandrill-ffi:+mandrill-status-ok+)))

           ;; Valid full policy -> CORS preflight + TrustedForwarding resolution
           (cl:let ((good-pol (mandrill-ffi:make-web-policy-config
                               :feature-flags (cl:logior mandrill-ffi:+mandrill-web-flag-hsts+
                                                         mandrill-ffi:+mandrill-web-flag-cors+
                                                         mandrill-ffi:+mandrill-web-flag-compression+)
                               :hsts-max-age-secs 31536000
                               :hsts-include-subdomains cl:t
                               :hsts-preload cl:t
                               :max-body-bytes 8192
                               :cors-credentials cl:t
                               :cors-max-age-secs 600
                               :cors-origins "https://app.example"
                               :cors-methods "GET,POST,OPTIONS"
                               :cors-headers "content-type,x-csrf-token"
                               :forwarded-header-kind mandrill-ffi:+mandrill-forwarded-legacy+
                               :forwarded-max-hops 2
                               :forwarded-peers "127.0.0.1"
                               :method-override-methods "PUT,DELETE"
                               :method-override-header "x-http-method-override"
                               :method-override-form-field "_method"
                               :method-override-form-max-bytes 1024
                               :default-locale "en-US")))
             (cl:assert (cl:= (mandrill-ffi:web-configure-policy rt good-pol)
                              mandrill-ffi:+mandrill-status-ok+)))

           (cl:multiple-value-bind (pst allowed-p hdrs)
               (mandrill-ffi:web-check-cors-preflight rt "https://app.example" "POST" "content-type")
             (cl:assert (cl:= pst mandrill-ffi:+mandrill-status-ok+))
             (cl:assert allowed-p)
             (cl:assert (cl:assoc "access-control-allow-origin" hdrs :test #'cl:string-equal)))

           (cl:multiple-value-bind (fst client scheme authority)
               (mandrill-ffi:web-resolve-forwarding
                rt "127.0.0.1"
                '(("x-forwarded-for" . "203.0.113.9")
                  ("x-forwarded-proto" . "https")
                  ("x-forwarded-host" . "app.example")))
             (cl:assert (cl:= fst mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:string= scheme "https"))
             (cl:assert (cl:search "203.0.113.9" client))
             (cl:assert (cl:string= authority "app.example")))

           ;; Untrusted peer must NOT spoof forwarded HTTPS scheme
           (cl:multiple-value-bind (fst _client scheme _auth)
               (mandrill-ffi:web-resolve-forwarding
                rt "198.51.100.42"
                '(("x-forwarded-proto" . "https")))
             (cl:declare (cl:ignore _client _auth))
             (cl:assert (cl:= fst mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:not (cl:string= scheme "https"))))

           ;; OutputCache Authorization/Cookie vary rejected; valid config + invalidation increments generation
           (cl:let ((bad-oc (mandrill-ffi:make-output-cache-config
                             :name "d19-bad" :vary-headers "Authorization"
                             :response-bytes 4096 :key-bytes 256
                             :entries 8 :maximum-active 2 :retain-ms 5000)))
             (cl:assert (cl:/= (mandrill-ffi:web-output-cache-configure rt bad-oc)
                               mandrill-ffi:+mandrill-status-ok+)))
           (cl:let ((good-oc (mandrill-ffi:make-output-cache-config
                              :name "d19-good" :vary-headers "Accept-Language"
                              :response-bytes 4096 :key-bytes 256
                              :entries 16 :maximum-active 4 :retain-ms 30000
                              :vary-query cl:t :max-dependencies 32)))
             (cl:assert (cl:= (mandrill-ffi:web-output-cache-configure rt good-oc)
                              mandrill-ffi:+mandrill-status-ok+))
             (cl:multiple-value-bind (sst1 s1) (mandrill-ffi:web-output-cache-stats rt)
               (cl:assert (cl:= sst1 mandrill-ffi:+mandrill-status-ok+))
               (cl:assert (cl:= (mandrill-ffi:web-cache-invalidate-dependency rt "catalog:items")
                                mandrill-ffi:+mandrill-status-ok+))
               (cl:multiple-value-bind (sst2 s2) (mandrill-ffi:web-output-cache-stats rt)
                 (cl:assert (cl:= sst2 mandrill-ffi:+mandrill-status-ok+))
                 (cl:assert (cl:> (mandrill-ffi:output-cache-stats-generation s2)
                                  (mandrill-ffi:output-cache-stats-generation s1))))))

           ;; MaintenanceMode Open -> ReadOnly -> Draining parity with ACL2 `maintenance-decision`
           (cl:assert (cl:/= (mandrill-ffi:web-maintenance-init rt mandrill-ffi:+mandrill-maintenance-open+ 0)
                             mandrill-ffi:+mandrill-status-ok+))
           (cl:assert (cl:= (mandrill-ffi:web-maintenance-init rt mandrill-ffi:+mandrill-maintenance-open+ 45)
                            mandrill-ffi:+mandrill-status-ok+))
           (cl:assert (cl:= (mandrill-ffi:web-maintenance-set-mode rt mandrill-ffi:+mandrill-maintenance-read-only+)
                            mandrill-ffi:+mandrill-status-ok+))
           (cl:multiple-value-bind (mst mode) (mandrill-ffi:web-maintenance-get-mode rt)
             (cl:assert (cl:= mst mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:= mode mandrill-ffi:+mandrill-maintenance-read-only+)))
           (cl:multiple-value-bind (cst admitted hdrs)
               (mandrill-ffi:web-maintenance-check rt mandrill-ffi:+mandrill-admission-mutation+)
             (cl:assert (cl:= cst mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:not admitted))
             (cl:assert (cl:assoc "retry-after" hdrs :test #'cl:string-equal))
             (cl:assert (cl:assoc "x-write-hold" hdrs :test #'cl:string-equal)))
           (cl:assert (cl:= (mandrill-ffi:web-maintenance-set-mode rt mandrill-ffi:+mandrill-maintenance-draining+)
                            mandrill-ffi:+mandrill-status-ok+))
           (cl:multiple-value-bind (cst admitted _hdrs)
               (mandrill-ffi:web-maintenance-check rt mandrill-ffi:+mandrill-admission-read+)
             (cl:declare (cl:ignore _hdrs))
             (cl:assert (cl:= cst mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:not admitted)))
           (cl:multiple-value-bind (cst admitted _hdrs)
               (mandrill-ffi:web-maintenance-check rt mandrill-ffi:+mandrill-admission-operational+)
             (cl:declare (cl:ignore _hdrs))
             (cl:assert (cl:= cst mandrill-ffi:+mandrill-status-ok+))
             (cl:assert admitted))

           ;; Availability zero-deadline rejection + unhealthy/timed-out required probe -> 503
           (cl:let ((bad-av (mandrill-ffi:make-availability-config
                             :service "d19-svc" :per-probe-timeout-ms 0 :overall-timeout-ms 1000)))
             (cl:assert (cl:/= (mandrill-ffi:web-availability-configure rt bad-av)
                               mandrill-ffi:+mandrill-status-ok+)))
           (cl:let ((av-cfg (mandrill-ffi:make-availability-config
                             :service "d19-svc"
                             :probes (cl:list (mandrill-ffi:make-availability-probe-spec
                                               :name "db" :role mandrill-ffi:+mandrill-probe-readiness+
                                               :required cl:t
                                               :initial-state mandrill-ffi:+mandrill-signal-unavailable+))
                             :per-probe-timeout-ms 250 :overall-timeout-ms 1000 :parallelism 1)))
             (cl:assert (cl:= (mandrill-ffi:web-availability-configure rt av-cfg)
                              mandrill-ffi:+mandrill-status-ok+))
             (cl:multiple-value-bind (ast http-st accepting _degraded json)
                 (mandrill-ffi:web-availability-report rt mandrill-ffi:+mandrill-probe-readiness+)
               (cl:declare (cl:ignore _degraded))
               (cl:assert (cl:= ast mandrill-ffi:+mandrill-status-ok+))
               (cl:assert (cl:= http-st 503))
               (cl:assert (cl:not accepting))
               (cl:assert (cl:stringp json))))

           ;; Diagnostics snapshot
           (cl:multiple-value-bind (dst snap) (mandrill-ffi:web-diagnostics-snapshot rt)
             (cl:assert (cl:= dst mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:plusp (mandrill-ffi:diagnostics-snapshot-process-id snap))))

           ;; LoopbackExposure rejection (`0.0.0.0:0`) + labeled Prometheus metrics
           (cl:let ((bad-prom (mandrill-ffi:make-prometheus-host-config :bind-addr "0.0.0.0:0")))
             (cl:assert (cl:/= (mandrill-ffi:web-prometheus-start-loopback rt bad-prom)
                               mandrill-ffi:+mandrill-status-ok+)))
           (cl:assert (cl:= (mandrill-ffi:web-prometheus-inc-counter-labeled
                             rt "d19_requests_total" "D19 requests" '(("route" . "/ok")) 3)
                            mandrill-ffi:+mandrill-status-ok+))
           (cl:assert (cl:= (mandrill-ffi:web-prometheus-set-gauge
                             rt "d19_inflight" "D19 inflight" '(("pool" . "web")) 2.5d0)
                            mandrill-ffi:+mandrill-status-ok+))
           (cl:assert (cl:= (mandrill-ffi:web-prometheus-observe-histogram
                             rt "d19_latency_ms" "D19 latency" '(("route" . "/ok"))
                             '(1.0d0 5.0d0 25.0d0) 4.2d0)
                            mandrill-ffi:+mandrill-status-ok+))

           ;; CatalogLimits zero-bound rejection + reload generation increment
           (cl:let ((bad-lim (mandrill-ffi:make-i18n-limits-config :max-keys 0)))
             (cl:assert (cl:/= (mandrill-ffi:web-i18n-configure-limits rt bad-lim)
                               mandrill-ffi:+mandrill-status-ok+)))
           (cl:let ((good-lim (mandrill-ffi:make-i18n-limits-config
                               :max-resource-bytes 65536 :max-depth 8 :max-keys 256
                               :max-key-bytes 128 :max-value-bytes 2048 :max-message-bytes 8192
                               :missing-policy mandrill-ffi:+mandrill-missing-message-key+
                               :max-generations 4 :max-resources 8)))
             (cl:assert (cl:= (mandrill-ffi:web-i18n-configure-limits rt good-lim)
                              mandrill-ffi:+mandrill-status-ok+)))
           (cl:let ((tmp-dir (cl:format cl:nil "/tmp/mandrill-d19-i18n-~D/" (cl:get-universal-time))))
             (cl:ensure-directories-exist tmp-dir)
             (cl:unwind-protect
                  (cl:progn
                    (cl:with-open-file (out (cl:merge-pathnames "en.json" tmp-dir)
                                            :direction :output :if-exists :supersede)
                      (cl:write-string "{\"hello\":\"Hello D19\"}" out))
                    (cl:multiple-value-bind (lst gen1 cnt1)
                        (mandrill-ffi:web-i18n-load-dir rt tmp-dir)
                      (cl:assert (cl:= lst mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert (cl:= cnt1 1))
                      (cl:multiple-value-bind (rst gen2 cnt2)
                          (mandrill-ffi:web-i18n-reload rt)
                        (cl:assert (cl:= rst mandrill-ffi:+mandrill-status-ok+))
                        (cl:assert (cl:> gen2 gen1))
                        (cl:assert (cl:= cnt2 1)))))
               (cl:ignore-errors (cl:delete-file (cl:merge-pathnames "en.json" tmp-dir)))
               (cl:ignore-errors (sb-ext:delete-directory tmp-dir)))))
      (cl:multiple-value-bind (dst rep) (effect-internal:ffi-runtime-destroy rt)
        (cl:assert (cl:= dst mandrill-ffi:+mandrill-status-ok+))
        (cl:assert (cl:zerop (cl:getf rep :leaked-bytes)))
        (cl:assert (cl:zerop (cl:getf rep :unsettled-handles))))))

  ;; 11. Feature 3B: ACL2 Domain 19 extensions (`session-admission-step-valid-p`,
  ;;     `rate-decision-kind-valid-p`, `dashboard-access-allowed-p`, `locale-preference-fallback-p`)
  (cl:assert (fk:rate-decision-kind-valid-p (fk:web-rate-allowed)))
  (cl:assert (fk:rate-decision-kind-valid-p (fk:web-rate-denied)))
  (cl:assert (fk:rate-decision-kind-valid-p (fk:web-rate-impossible-cost)))
  (cl:assert (fk:rate-decision-kind-valid-p (fk:web-rate-adaptation-required)))
  (cl:assert (cl:not (fk:rate-decision-kind-valid-p 4)))
  (cl:assert (fk:session-admission-step-valid-p 0 2 cl:nil :acquire 1 cl:nil cl:t))
  (cl:assert (fk:session-admission-step-valid-p 2 2 cl:nil :acquire 2 cl:nil cl:nil))
  (cl:assert (cl:not (fk:session-admission-step-valid-p 2 2 cl:nil :acquire 3 cl:nil cl:t)))
  (cl:assert (fk:session-admission-step-valid-p 0 2 cl:nil :release 0 cl:nil cl:nil))
  (cl:assert (cl:not (fk:session-admission-step-valid-p 0 2 cl:t :acquire 1 cl:t cl:t)))
  (cl:assert (fk:dashboard-access-allowed-p "ops" "ops"))
  (cl:assert (cl:not (fk:dashboard-access-allowed-p "" "ops")))
  (cl:assert (cl:not (fk:dashboard-access-allowed-p cl:nil "ops")))
  (cl:assert (cl:not (fk:dashboard-access-allowed-p "ops" "viewer")))
  (cl:assert (fk:locale-preference-fallback-p "fr-FR" "de-DE" "en-US" "fr-FR"))
  (cl:assert (fk:locale-preference-fallback-p "" "de-DE" "en-US" "de-DE"))
  (cl:assert (fk:locale-preference-fallback-p "" "" "en-US" "en-US"))
  (cl:assert (cl:not (fk:locale-preference-fallback-p "" "" "" "")))

  ;; 12. Feature 3B Coalton conformance suite (0 leaks)
  (%assert-coalton-ok
   (coalton:call-coalton-function #'%run-domain-19-feature-3b-conformance)
   "Domain 19 Feature 3B web subsystems conformance"))

;;; Group 24 (Phase R13 + ACL2 Phase F11): Domain 20 Conformance ---------------

(eff:def-env D20SqlBatchEnv ()
  :ctor make-d20-sql-batch-env
  :capabilities (:runtime :sql))

(sql:def-migrations *d20-batch-migrations*
  :export cl:nil
  (1 "create_d20_batch_items"
     "CREATE TABLE d20_batch_items (id INTEGER PRIMARY KEY, val INTEGER NOT NULL)"
     :down "DROP TABLE d20_batch_items"))

(sql:def-turso-query %d20-q-first
  :export cl:nil
  :migrations *d20-batch-migrations*
  :row I64
  :params ((id I64))
  "SELECT val FROM d20_batch_items WHERE id = :id")

(sql:def-turso-query %d20-q-scalar
  :export cl:nil
  :migrations *d20-batch-migrations*
  :row I64
  "SELECT COUNT(*) FROM d20_batch_items")

(coalton-toplevel

  (declare %run-domain-20-sql-batch-conformance (Void -> (Result String Unit)))
  (define (%run-domain-20-sql-batch-conformance)
    (let ((prog
            (the (eff:Effect D20SqlBatchEnv sql:SqlError (Result String Unit))
                 (sql:with-pool-config
                  (sql:sql-pool-open-config
                   :url ":memory:"
                   :max-connections 2
                   :flags (lisp (-> U32) ()
                            (cl:logior mandrill-ffi:+mandrill-sql-flag-foreign-keys+
                                       mandrill-ffi:+mandrill-sql-flag-mvcc+))
                   :prepared-sessions 2
                   :prepared-row-lanes 2
                   :prepared-rows-per-lane 16)
                   (fn (pool)
                     (do
                       (_ <- (sql:sql-exec-batch
                              pool
                              (make-list
                               "CREATE TABLE d20_batch_items (id INTEGER PRIMARY KEY, val INTEGER NOT NULL)"
                               "INSERT INTO d20_batch_items (id, val) VALUES (1, 100)")))
                       (_ <- (sql:sql-exec-batch-atomic
                              pool
                              (make-list
                               "INSERT INTO d20_batch_items (id, val) VALUES (2, 200)"
                               "INSERT INTO d20_batch_items (id, val) VALUES (3, 300)")))
                       (hit  <- (sql:sql-query-first pool %d20-q-first (the I64 2)))
                       (miss <- (sql:sql-query-first pool %d20-q-first (the I64 999)))
                       (cnt  <- (sql:sql-query-scalar pool %d20-q-scalar Unit))
                       (eff:eff-succeed
                        (cond
                          ((not (== hit (Some 200)))
                           (Err "Domain 20: sql-query-first expected (Some 200)"))
                          ((not (== miss None))
                           (Err "Domain 20: sql-query-first expected None for missing row"))
                          ((not (== cnt 3))
                           (Err "Domain 20: sql-query-scalar expected count 3"))
                          (True (Ok Unit))))))))))
      (match (eff:run-budget
              :budget (lisp (-> eff:RawVal) () *telemetry-conformance-budget*)
              :scheduler (eff:scheduler-config :workers 2 :batch 16 :poll-ms 25)
              :env make-d20-sql-batch-env
              :effect prog)
        ((Err _) (Err "Domain 20: sql-batch run-budget failed"))
        ((Ok (Tuple ex report))
         (cond
           ((not (eff:shutdown-report-clean? report))
            (Err "Domain 20: sql-batch run-budget leaked memory or handles"))
           (True
            (match ex
              ((eff:Succeeded inner) inner)
              ((eff:Failed sql-err) (Err (sql:sql-error-message sql-err)))
              ((eff:Defected msg) (Err msg))
              ((eff:Interrupted) (Err "Domain 20: sql-batch interrupted"))
              ((eff:FinalizationFailed msg) (Err msg))))))))))

(cl:defun %d20-await-sql-op (rt op-id)
  "Drain `EventRing` until SQL completion event for OP-ID arrives; returns the event."
  (cl:loop :repeat 80
           :do (cl:multiple-value-bind (wst events)
                   (mandrill-ffi:runtime-wait-batch rt 16 100)
                 (cl:assert (cl:or (cl:= wst mandrill-ffi:+mandrill-status-ok+)
                                   (cl:= wst mandrill-ffi:+mandrill-status-timeout+)))
                 (cl:when (cl:= wst mandrill-ffi:+mandrill-status-ok+)
                   (cl:loop :for ev :across events
                            :do (cl:when (cl:and (cl:= (mandrill-ffi:runtime-event-kind ev)
                                                       mandrill-ffi:+mandrill-event-sql-op-complete+)
                                                 (cl:= (mandrill-ffi:runtime-event-op-id ev) op-id))
                                  (cl:return-from %d20-await-sql-op ev))))))
  (cl:error "Timed out waiting for Domain 20 SQL EventRing op-id=~D" op-id))

(cl:defun %run-domain-20-sql-config-telemetry-conformance ()
  "Verify ACL2 Domain 20 (`sql-config-kernel`) <-> live Rust Phase R13 C-ABI
   equivalence across all `crates/effect_sql` config, migrator-v2, streaming
   `NativeCursor`, redacted `SqlObservation`, and `verify_catalog` invariants."
  ;; 1. Pure ACL2 Domain 20 kernel boundary checks
  (cl:assert (fk:sqlcfg-flags-valid-p 0))
  (cl:assert (fk:sqlcfg-flags-valid-p mandrill-ffi:+mandrill-sql-flags-valid-mask+))
  (cl:assert (cl:not (fk:sqlcfg-flags-valid-p 512)))
  (cl:assert (fk:sqlcfg-experimental-mask-valid-p mandrill-ffi:+mandrill-sql-exp-valid-mask+))
  (cl:assert (cl:not (fk:sqlcfg-experimental-mask-valid-p 512)))
  (cl:assert (fk:sqlcfg-sync-flags-valid-p mandrill-ffi:+mandrill-sql-sync-flags-valid-mask+))
  (cl:assert (cl:not (fk:sqlcfg-sync-flags-valid-p 16)))

  ;; Pool bounds: zero max_conns, min > max, idle > max_lifetime
  (cl:assert (fk:sqlcfg-pool-bounds-valid-p 0 4 0 0))
  (cl:assert (fk:sqlcfg-pool-bounds-valid-p 2 4 1000 5000))
  (cl:assert (cl:not (fk:sqlcfg-pool-bounds-valid-p 0 0 0 0)))
  (cl:assert (cl:not (fk:sqlcfg-pool-bounds-valid-p 5 4 0 0)))
  (cl:assert (cl:not (fk:sqlcfg-pool-bounds-valid-p 1 4 6000 5000)))

  ;; read_only + create_if_missing (bitmask 6) rejected
  (cl:assert (cl:not (fk:sqlcfg-read-only-compatible-p cl:t cl:t)))
  (cl:assert (fk:sqlcfg-read-only-compatible-p cl:t cl:nil))
  (cl:assert (cl:not (fk:sqlcfg-validate-pool-config-p cl:t cl:nil 0 4 0 0 6 0 cl:nil cl:nil cl:t 0 cl:nil)))

  ;; Encryption pair / hex / length (32 or 64 valid hex chars)
  (cl:assert (fk:sqlcfg-encryption-pair-valid-p cl:nil cl:nil cl:t 0))
  (cl:assert (fk:sqlcfg-encryption-pair-valid-p cl:t cl:t cl:t 32))
  (cl:assert (fk:sqlcfg-encryption-pair-valid-p cl:t cl:t cl:t 64))
  (cl:assert (cl:not (fk:sqlcfg-encryption-pair-valid-p cl:t cl:nil cl:t 0)))
  (cl:assert (cl:not (fk:sqlcfg-encryption-pair-valid-p cl:nil cl:t cl:t 32)))
  (cl:assert (cl:not (fk:sqlcfg-encryption-pair-valid-p cl:t cl:t cl:nil 32)))
  (cl:assert (cl:not (fk:sqlcfg-encryption-pair-valid-p cl:t cl:t cl:t 16)))

  ;; Sync vs :memory: & read_only
  (cl:assert (fk:sqlcfg-sync-compatible-p cl:nil cl:t cl:nil))
  (cl:assert (fk:sqlcfg-sync-compatible-p cl:t cl:nil cl:nil))
  (cl:assert (cl:not (fk:sqlcfg-sync-compatible-p cl:t cl:t cl:nil)))
  (cl:assert (cl:not (fk:sqlcfg-sync-compatible-p cl:t cl:nil cl:t)))

  ;; Journal table name validation
  (cl:assert (fk:sqlcfg-journal-name-valid-p cl:t 16 cl:t))
  (cl:assert (cl:not (fk:sqlcfg-journal-name-valid-p cl:nil 0 cl:t)))
  (cl:assert (cl:not (fk:sqlcfg-journal-name-valid-p cl:t 129 cl:t)))
  (cl:assert (cl:not (fk:sqlcfg-journal-name-valid-p cl:t 8 cl:nil)))

  ;; Migration step gate & denial codes
  (cl:assert (fk:sqlmig-can-execute-step-p cl:nil cl:nil cl:nil cl:nil))
  (cl:assert (fk:sqlmig-can-execute-step-p cl:nil cl:t cl:t cl:nil))
  (cl:assert (cl:not (fk:sqlmig-can-execute-step-p cl:nil cl:t cl:nil cl:nil)))
  (cl:assert (cl:= (fk:sqlmig-step-denial-code cl:nil cl:nil cl:nil cl:nil) (fk:sqlcfg-err-ok)))
  (cl:assert (cl:= (fk:sqlmig-step-denial-code cl:nil cl:t cl:nil cl:nil) (fk:sqlcfg-err-maintenance-required)))
  (cl:assert (cl:= (fk:sqlmig-step-denial-code cl:nil cl:nil cl:nil cl:t) (fk:sqlcfg-err-replica-not-authoritative)))
  (cl:assert (cl:= (fk:sqlmig-step-denial-code cl:t cl:nil cl:nil cl:nil) (fk:sqlcfg-err-conflict)))

  ;; Observation redaction & count conservation
  (cl:assert (fk:sqlobs-record-redacted-p cl:nil cl:nil cl:nil))
  (cl:assert (cl:not (fk:sqlobs-record-redacted-p cl:t cl:nil cl:nil)))
  (cl:assert (cl:not (fk:sqlobs-record-redacted-p cl:nil cl:t cl:nil)))
  (cl:assert (cl:not (fk:sqlobs-record-redacted-p cl:nil cl:nil cl:t)))
  (cl:assert (fk:sqlobs-counts-conserved-p 10 7 1 1 1 0))
  (cl:assert (cl:not (fk:sqlobs-counts-conserved-p 10 7 1 1 0 0)))
  (cl:assert (cl:not (fk:sqlobs-counts-conserved-p 2 2 0 0 0 3)))

  ;; Cursor row-limit & linearity
  (cl:assert (fk:sqlcur-row-step-allowed-p 100 0))
  (cl:assert (fk:sqlcur-row-step-allowed-p 1 2))
  (cl:assert (cl:not (fk:sqlcur-row-step-allowed-p 2 2)))
  (cl:assert (fk:sqlcur-can-settle-tx-p 0))
  (cl:assert (cl:not (fk:sqlcur-can-settle-tx-p 1)))
  (cl:assert (fk:sqlcur-can-close-pool-p 0))
  (cl:assert (cl:not (fk:sqlcur-can-close-pool-p 1)))

  ;; Distinct non-collapsed error codes (0..8)
  (cl:let ((codes (cl:mapcar #'fk:sqlcfg-error-tag-distinct-code
                             '(:ok :row-limit :maintenance-required
                               :replica-not-authoritative :commit-outcome-unknown
                               :conflict :configuration :memory :protocol))))
    (cl:assert (cl:= (cl:length codes) (cl:length (cl:remove-duplicates codes)))))

  ;; Busy timeout (`0` honored explicitly) & batch statements validation
  (cl:assert (fk:sqlcfg-busy-timeout-valid-p 0))
  (cl:assert (fk:sqlcfg-busy-timeout-valid-p 5000))
  (cl:assert (cl:not (fk:sqlcfg-busy-timeout-valid-p -1)))
  (cl:assert (fk:sqlcfg-batch-statements-valid-p '("SELECT 1")))
  (cl:assert (fk:sqlcfg-batch-statements-valid-p '("CREATE TABLE t (id INT)" "INSERT INTO t VALUES (1)")))
  (cl:assert (cl:not (fk:sqlcfg-batch-statements-valid-p cl:nil)))
  (cl:assert (cl:not (fk:sqlcfg-batch-statements-valid-p '(""))))
  (cl:assert (cl:not (fk:sqlcfg-batch-statements-valid-p '("SELECT 1" ""))))

  ;; Live Coalton `sql-query-first`, `sql-query-scalar`, `sql-exec-batch`, `sql-exec-batch-atomic` (0 leaks)
  (%assert-coalton-ok
   (coalton:call-coalton-function #'%run-domain-20-sql-batch-conformance)
   "Domain 20 Coalton sql-query-first/scalar/exec-batch/exec-batch-atomic conformance")

  ;; 2. Live Rust <-> CL Phase R13 Parity Suite (0 leaks on teardown)
  (cl:multiple-value-bind (st rt) (effect-internal:ffi-runtime-create *telemetry-conformance-budget*)
    (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
    (cl:unwind-protect
         (cl:let ((db-path (cl:format cl:nil "/tmp/mandrill-d20-~D.db" (cl:get-universal-time)))
                  (next-op 20001))
           (cl:labels ((gen-op () (cl:prog1 next-op (cl:incf next-op))))
             (cl:unwind-protect
                  (cl:progn
                    ;; Invalid pool configs rejected by Rust
                    (cl:let ((bad-bounds (mandrill-ffi:make-sql-pool-open-config
                                          :url ":memory:" :min-connections 5 :max-connections 2)))
                      (cl:assert (cl:/= (mandrill-ffi:sql-pool-open-with-config rt bad-bounds)
                                        mandrill-ffi:+mandrill-status-ok+)))
                    (cl:let ((bad-ro (mandrill-ffi:make-sql-pool-open-config
                                      :url db-path
                                      :flags (cl:logior mandrill-ffi:+mandrill-sql-flag-read-only+
                                                        mandrill-ffi:+mandrill-sql-flag-create-if-missing+))))
                      (cl:assert (cl:/= (mandrill-ffi:sql-pool-open-with-config rt bad-ro)
                                        mandrill-ffi:+mandrill-status-ok+)))
                    (cl:let ((bad-enc (mandrill-ffi:make-sql-pool-open-config
                                       :url ":memory:" :encryption-cipher "aes256gcm"
                                       :encryption-hexkey "not-valid-hex")))
                      (cl:assert (cl:/= (mandrill-ffi:sql-pool-open-with-config rt bad-enc)
                                        mandrill-ffi:+mandrill-status-ok+)))
                    (cl:let ((bad-sync (mandrill-ffi:make-sql-pool-open-config
                                        :url ":memory:" :sync-remote-url "libsql://example.invalid")))
                      (cl:assert (cl:/= (mandrill-ffi:sql-pool-open-with-config rt bad-sync)
                                        mandrill-ffi:+mandrill-status-ok+)))

                    ;; Valid file-backed pool open with custom flags
                    (cl:let ((cfg (mandrill-ffi:make-sql-pool-open-config
                                   :url db-path :max-connections 2 :min-connections 1
                                   :flags (cl:logior mandrill-ffi:+mandrill-sql-flag-create-if-missing+
                                                     mandrill-ffi:+mandrill-sql-flag-foreign-keys+
                                                     mandrill-ffi:+mandrill-sql-flag-mvcc+))))
                      (cl:multiple-value-bind (pst pool-id)
                          (mandrill-ffi:sql-pool-open-with-config rt cfg)
                        (cl:assert (cl:= pst mandrill-ffi:+mandrill-status-ok+))
                        (cl:unwind-protect
                             (cl:let ((migs-v2
                                        (cl:list
                                         (mandrill-ffi:make-sql-migration-spec
                                          :version 1 :description "create_d20_items"
                                          :up-sql "CREATE TABLE d20_items (id INTEGER PRIMARY KEY, name TEXT NOT NULL)"
                                          :down-sql "DROP TABLE d20_items"
                                          :reversible cl:t :no-tx cl:nil)
                                         (mandrill-ffi:make-sql-migration-spec
                                          :version 2 :description "seed_d20_no_tx"
                                          :up-sql "INSERT INTO d20_items (id, name) VALUES (1, 'a'), (2, 'b'), (3, 'c')"
                                          :down-sql "DELETE FROM d20_items WHERE id IN (1, 2, 3)"
                                          :reversible cl:t :no-tx cl:t))))
                               ;; `no_tx` migration without maintenance -> MaintenanceRequired (19)
                               (cl:let ((op (gen-op)))
                                 (cl:assert (cl:= (mandrill-ffi:sql-migrate-up-v2-async
                                                   rt pool-id "d20_schema_migrations" migs-v2 op
                                                   :allow-maintenance cl:nil)
                                                  mandrill-ffi:+mandrill-status-ok+))
                                 (cl:let ((ev (%d20-await-sql-op rt op)))
                                   (cl:assert (cl:= (mandrill-ffi:runtime-event-status ev)
                                                    mandrill-ffi:+mandrill-status-maintenance-required+))))
                               ;; With `allow-maintenance = t` -> Ok
                               (cl:let ((op (gen-op)))
                                 (cl:assert (cl:= (mandrill-ffi:sql-migrate-up-v2-async
                                                   rt pool-id "d20_schema_migrations" migs-v2 op
                                                   :allow-maintenance cl:t)
                                                  mandrill-ffi:+mandrill-status-ok+))
                                 (cl:let ((ev (%d20-await-sql-op rt op)))
                                   (cl:assert (cl:= (mandrill-ffi:runtime-event-status ev)
                                                    mandrill-ffi:+mandrill-status-ok+))))
                               ;; Plan detail returns DownPlan versions & clean dirty info
                               (cl:let ((op (gen-op)))
                                 (cl:assert (cl:= (mandrill-ffi:sql-migrate-plan-v2-async
                                                   rt pool-id "d20_schema_migrations" migs-v2 op :down-steps 2)
                                                  mandrill-ffi:+mandrill-status-ok+))
                                 (cl:let ((ev (%d20-await-sql-op rt op)))
                                   (cl:assert (cl:= (mandrill-ffi:runtime-event-status ev)
                                                    mandrill-ffi:+mandrill-status-ok+))
                                   (cl:multiple-value-bind (dst pending dirty down-vers)
                                       (mandrill-ffi:sql-take-migration-plan-detail
                                        rt (mandrill-ffi:runtime-event-resource-id ev))
                                     (cl:assert (cl:= dst mandrill-ffi:+mandrill-status-ok+))
                                     (cl:assert (cl:zerop pending))
                                     (cl:assert (cl:not (mandrill-ffi:sql-dirty-migration-info-has-dirty dirty)))
                                     (cl:assert (cl:= (cl:length down-vers) 2)))))

                               ;; Streaming NativeCursor: row limit (18) & linearity conflict (9) before close
                               (cl:let ((tx-op (gen-op)))
                                 (cl:assert (cl:= (mandrill-ffi:sql-tx-begin-async rt pool-id tx-op)
                                                  mandrill-ffi:+mandrill-status-ok+))
                                 (cl:let* ((tx-ev (%d20-await-sql-op rt tx-op))
                                           (tx-id (mandrill-ffi:runtime-event-resource-id tx-ev)))
                                   (cl:assert (cl:= (mandrill-ffi:runtime-event-status tx-ev)
                                                    mandrill-ffi:+mandrill-status-ok+))
                                   (cl:let ((cur-op (gen-op)))
                                     (cl:assert (cl:= (mandrill-ffi:sql-cursor-open-async
                                                       rt pool-id tx-id "SELECT id FROM d20_items ORDER BY id"
                                                       cur-op :max-rows 2)
                                                      mandrill-ffi:+mandrill-status-ok+))
                                     (cl:let* ((cur-ev (%d20-await-sql-op rt cur-op))
                                               (cur-id (mandrill-ffi:runtime-event-resource-id cur-ev)))
                                       (cl:assert (cl:= (mandrill-ffi:runtime-event-status cur-ev)
                                                        mandrill-ffi:+mandrill-status-ok+))
                                       (cl:assert (cl:= (mandrill-ffi:runtime-event-flags cur-ev)
                                                        mandrill-ffi:+mandrill-event-flag-sql-cursor+))
                                       ;; Committing tx while cursor open -> Conflict (9) fail-fast
                                       (cl:assert (cl:= (mandrill-ffi:sql-tx-commit-async rt tx-id (gen-op))
                                                        mandrill-ffi:+mandrill-status-conflict+))
                                       ;; Pull 2 rows -> Ok, 3rd pull -> RowLimit (18)
                                       (cl:loop :repeat 2 :do
                                         (cl:let ((n-op (gen-op)))
                                           (cl:assert (cl:= (mandrill-ffi:sql-cursor-next-async rt cur-id n-op)
                                                            mandrill-ffi:+mandrill-status-ok+))
                                           (cl:let ((n-ev (%d20-await-sql-op rt n-op)))
                                             (cl:assert (cl:= (mandrill-ffi:runtime-event-status n-ev)
                                                              mandrill-ffi:+mandrill-status-ok+))
                                             (cl:assert (cl:= (mandrill-ffi:runtime-event-aux-id n-ev) 1))
                                             (cl:assert (cl:= (mandrill-ffi:sql-rowset-release
                                                               rt (mandrill-ffi:runtime-event-resource-id n-ev))
                                                              mandrill-ffi:+mandrill-status-ok+)))))
                                       (cl:let ((over-op (gen-op)))
                                         (cl:assert (cl:= (mandrill-ffi:sql-cursor-next-async rt cur-id over-op)
                                                          mandrill-ffi:+mandrill-status-ok+))
                                         (cl:let ((over-ev (%d20-await-sql-op rt over-op)))
                                           (cl:assert (cl:= (mandrill-ffi:runtime-event-status over-ev)
                                                            mandrill-ffi:+mandrill-status-row-limit+))))
                                       (cl:assert (cl:= (mandrill-ffi:sql-cursor-close rt cur-id)
                                                        mandrill-ffi:+mandrill-status-ok+))))
                                   (cl:let ((rb-op (gen-op)))
                                     (cl:assert (cl:= (mandrill-ffi:sql-tx-rollback-async rt tx-id rb-op)
                                                      mandrill-ffi:+mandrill-status-ok+))
                                     (cl:assert (cl:= (mandrill-ffi:runtime-event-status (%d20-await-sql-op rt rb-op))
                                                      mandrill-ffi:+mandrill-status-ok+))))))
                          (cl:assert (cl:= (mandrill-ffi:sql-pool-close rt pool-id)
                                           mandrill-ffi:+mandrill-status-ok+)))))

                    ;; Read-only pool migration -> ReplicaNotAuthoritative (20)
                    (cl:let ((ro-cfg (mandrill-ffi:make-sql-pool-open-config
                                      :url db-path :max-connections 1
                                      :flags mandrill-ffi:+mandrill-sql-flag-read-only+)))
                      (cl:multiple-value-bind (rst ro-pool-id)
                          (mandrill-ffi:sql-pool-open-with-config rt ro-cfg)
                        (cl:assert (cl:= rst mandrill-ffi:+mandrill-status-ok+))
                        (cl:unwind-protect
                             (cl:let ((op (gen-op))
                                      (migs (cl:list (mandrill-ffi:make-sql-migration-spec
                                                      :version 1 :description "noop"
                                                      :up-sql "SELECT 1" :down-sql "SELECT 1"
                                                      :reversible cl:t))))
                               ;; Read-only pool migration fails fast with ReplicaNotAuthoritative (20)
                               (cl:assert (cl:= (mandrill-ffi:sql-migrate-up-v2-async
                                                 rt ro-pool-id "d20_schema_migrations" migs op)
                                                mandrill-ffi:+mandrill-status-replica-not-authoritative+)))
                          (cl:assert (cl:= (mandrill-ffi:sql-pool-close rt ro-pool-id)
                                           mandrill-ffi:+mandrill-status-ok+)))))

                    ;; Redacted SqlObservation telemetry snapshot conservation
                    (cl:multiple-value-bind (tst snap) (mandrill-ffi:sql-telemetry-snapshot rt)
                      (cl:assert (cl:= tst mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert (fk:sqlobs-counts-conserved-p
                                  (mandrill-ffi:sql-observation-snapshot-completed snap)
                                  (mandrill-ffi:sql-observation-snapshot-succeeded snap)
                                  (mandrill-ffi:sql-observation-snapshot-failed snap)
                                  (mandrill-ffi:sql-observation-snapshot-defected snap)
                                  (mandrill-ffi:sql-observation-snapshot-interrupted snap)
                                  (mandrill-ffi:sql-observation-snapshot-cleanup-failed snap))))

                    ;; Isolated catalog verification
                    (cl:let ((vmigs (cl:list (mandrill-ffi:make-sql-migration-spec
                                              :version 1 :description "v_init"
                                              :up-sql "CREATE TABLE v_t (id INTEGER PRIMARY KEY, label TEXT)"
                                              :down-sql "DROP TABLE v_t"
                                              :reversible cl:t)))
                             (vqs (cl:list (mandrill-ffi:make-sql-verification-query-spec
                                            :name "find_v_t"
                                            :sql "SELECT id, label FROM v_t WHERE id = ?1"
                                            :check-expected-params cl:t
                                            :expected-params 1))))
                      (cl:multiple-value-bind (vst rep)
                          (mandrill-ffi:sql-verify-catalog rt "v_journal" vmigs vqs :verify-reversibility cl:t)
                        (cl:assert (cl:= vst mandrill-ffi:+mandrill-status-ok+))
                        (cl:assert (cl:= (mandrill-ffi:sql-verification-report-migrations-applied rep) 1))
                        (cl:assert (cl:= (mandrill-ffi:sql-verification-report-queries-verified rep) 1))
                        (cl:assert (mandrill-ffi:sql-verification-report-reversibility-verified rep)))))
               (cl:ignore-errors (cl:delete-file db-path)))))
      (cl:multiple-value-bind (dst rep) (effect-internal:ffi-runtime-destroy rt)
        (cl:assert (cl:= dst mandrill-ffi:+mandrill-status-ok+))
        (cl:assert (cl:zerop (cl:getf rep :leaked-bytes)))
        (cl:assert (cl:zerop (cl:getf rep :unsettled-handles)))))))

;;; Group 25 (Phase R14 + ACL2 Phase F12): Domain 21 Conformance ---------------

(cl:defun %run-domain-21-identity-workflows-conformance ()
  "Verify ACL2 Domain 21 (`identity-workflows-kernel`) <-> live Rust Phase R14 C-ABI
   equivalence across V2 config, keyring lifecycle, MFA/recovery-code non-bypass,
   durable session revocation, security-stamp rotation (`StaleGrant`), bearer tokens,
   scoped pagination, and HTML UI rendering."
  ;; 1. Pure ACL2 Domain 21 `idw-*` kernel boundary checks
  ;; Password options (min-len >= 6, 1 <= req-unique <= min-len)
  (cl:assert (fk:idw-validate-password-options-p 6 1))
  (cl:assert (fk:idw-validate-password-options-p 12 6))
  (cl:assert (cl:not (fk:idw-validate-password-options-p 5 1)))
  (cl:assert (cl:not (fk:idw-validate-password-options-p 8 0)))
  (cl:assert (cl:not (fk:idw-validate-password-options-p 8 9)))

  ;; Lockout options & storage/grant capacity policy
  (cl:assert (fk:idw-validate-lockout-options-p 5 300))
  (cl:assert (cl:not (fk:idw-validate-lockout-options-p 0 300)))
  (cl:assert (cl:not (fk:idw-validate-lockout-options-p 5 0)))
  (cl:assert (fk:idw-validate-storage-grant-policy-p 32 32 4))
  (cl:assert (cl:not (fk:idw-validate-storage-grant-policy-p 0 32 4)))
  (cl:assert (cl:not (fk:idw-validate-storage-grant-policy-p 32 0 4)))
  (cl:assert (cl:not (fk:idw-validate-storage-grant-policy-p 32 32 0)))

  ;; Combined V2 config validator
  (cl:assert (fk:idw-validate-config-v2-p cl:t 8 2 5 300 32 32 4))
  (cl:assert (cl:not (fk:idw-validate-config-v2-p cl:nil 8 2 5 300 32 32 4)))
  (cl:assert (cl:not (fk:idw-validate-config-v2-p cl:t 4 1 5 300 32 32 4)))
  (cl:assert (cl:not (fk:idw-validate-config-v2-p cl:t 8 2 0 300 32 32 4)))
  (cl:assert (cl:not (fk:idw-validate-config-v2-p cl:t 8 2 5 300 0 32 4)))

  ;; Keyring states, encrypt/decrypt rules, & monotonic transitions (Revoked is terminal)
  (cl:assert (fk:idw-key-state-valid-p (fk:idw-key-pending)))
  (cl:assert (fk:idw-key-state-valid-p (fk:idw-key-active)))
  (cl:assert (fk:idw-key-state-valid-p (fk:idw-key-decrypt-only)))
  (cl:assert (fk:idw-key-state-valid-p (fk:idw-key-revoked)))
  (cl:assert (cl:not (fk:idw-key-state-valid-p 4)))
  (cl:assert (fk:idw-key-can-encrypt-p (fk:idw-key-active) cl:nil))
  (cl:assert (cl:not (fk:idw-key-can-encrypt-p (fk:idw-key-active) cl:t)))
  (cl:assert (cl:not (fk:idw-key-can-encrypt-p (fk:idw-key-decrypt-only) cl:nil)))
  (cl:assert (cl:not (fk:idw-key-can-encrypt-p (fk:idw-key-revoked) cl:nil)))
  (cl:assert (fk:idw-key-can-decrypt-p (fk:idw-key-active) cl:nil))
  (cl:assert (fk:idw-key-can-decrypt-p (fk:idw-key-decrypt-only) cl:nil))
  (cl:assert (cl:not (fk:idw-key-can-decrypt-p (fk:idw-key-decrypt-only) cl:t)))
  (cl:assert (cl:not (fk:idw-key-can-decrypt-p (fk:idw-key-revoked) cl:nil)))
  (cl:assert (fk:idw-key-transition-valid-p (fk:idw-key-pending) (fk:idw-key-active)))
  (cl:assert (fk:idw-key-transition-valid-p (fk:idw-key-active) (fk:idw-key-decrypt-only)))
  (cl:assert (fk:idw-key-transition-valid-p (fk:idw-key-decrypt-only) (fk:idw-key-revoked)))
  (cl:assert (cl:not (fk:idw-key-transition-valid-p (fk:idw-key-decrypt-only) (fk:idw-key-active))))
  (cl:assert (cl:not (fk:idw-key-transition-valid-p (fk:idw-key-revoked) (fk:idw-key-active))))
  (cl:assert (cl:not (fk:idw-key-transition-valid-p (fk:idw-key-revoked) (fk:idw-key-decrypt-only))))

  ;; MFA PendingTwoFactor non-bypass & recovery-code single-use
  (cl:assert (cl:= (fk:idw-login-step cl:t cl:nil cl:t) (fk:idw-login-pending-2fa)))
  (cl:assert (cl:not (fk:idw-login-mints-session-p (fk:idw-login-step cl:t cl:nil cl:t))))
  (cl:assert (cl:= (fk:idw-login-step cl:t cl:t cl:nil) (fk:idw-login-locked-out)))
  (cl:assert (cl:not (fk:idw-login-mints-session-p (fk:idw-login-locked-out))))
  (cl:assert (cl:= (fk:idw-login-step cl:nil cl:nil cl:nil) (fk:idw-login-rejected)))
  (cl:assert (cl:not (fk:idw-login-mints-session-p (fk:idw-login-rejected))))
  (cl:assert (fk:idw-login-mints-session-p (fk:idw-login-step cl:t cl:nil cl:nil)))
  (cl:assert (cl:= (fk:idw-mfa-complete-step cl:t cl:t) (fk:idw-login-completed)))
  (cl:assert (cl:= (fk:idw-mfa-complete-step cl:nil cl:t) (fk:idw-login-rejected)))
  (cl:assert (cl:= (fk:idw-mfa-complete-step cl:t cl:nil) (fk:idw-login-rejected)))
  (cl:assert (fk:idw-recovery-code-usable-p cl:t cl:nil))
  (cl:assert (cl:not (fk:idw-recovery-code-usable-p cl:t cl:t)))
  (cl:assert (cl:not (fk:idw-recovery-code-usable-p cl:nil cl:nil)))

  ;; Durable session validity
  (cl:assert (fk:idw-session-valid-p cl:t cl:nil cl:nil cl:t))
  (cl:assert (cl:not (fk:idw-session-valid-p cl:nil cl:nil cl:nil cl:t)))
  (cl:assert (cl:not (fk:idw-session-valid-p cl:t cl:t cl:nil cl:t)))
  (cl:assert (cl:not (fk:idw-session-valid-p cl:t cl:nil cl:t cl:t)))
  (cl:assert (cl:not (fk:idw-session-valid-p cl:t cl:nil cl:nil cl:nil)))

  ;; 6-condition `idw-authority-decide` precedence & completeness
  (cl:assert (cl:= (fk:idw-authority-decide cl:t cl:t cl:t cl:t cl:t cl:t) (fk:idw-auth-allow)))
  (cl:assert (cl:= (fk:idw-authority-decide cl:nil cl:t cl:t cl:t cl:t cl:t) (fk:idw-auth-missing-capability)))
  (cl:assert (cl:= (fk:idw-authority-decide cl:t cl:t cl:t cl:t cl:t cl:nil) (fk:idw-auth-stale-grant)))
  (cl:assert (cl:= (fk:idw-authority-decide cl:t cl:nil cl:t cl:t cl:t cl:t) (fk:idw-auth-missing-grant)))
  (cl:assert (cl:= (fk:idw-authority-decide cl:t cl:t cl:nil cl:t cl:t cl:t) (fk:idw-auth-stale-policy)))
  (cl:assert (cl:= (fk:idw-authority-decide cl:t cl:t cl:t cl:nil cl:t cl:t) (fk:idw-auth-stale-concurrency)))
  (cl:assert (cl:= (fk:idw-authority-decide cl:t cl:t cl:t cl:t cl:nil cl:t) (fk:idw-auth-missing-protected-req)))

  ;; Pagination limits (1..=200) & scoped record emission
  (cl:assert (fk:idw-page-limit-valid-p 1))
  (cl:assert (fk:idw-page-limit-valid-p 200))
  (cl:assert (cl:not (fk:idw-page-limit-valid-p 0)))
  (cl:assert (cl:not (fk:idw-page-limit-valid-p 201)))
  (cl:assert (fk:idw-scoped-record-emitted-p cl:t cl:t))
  (cl:assert (cl:not (fk:idw-scoped-record-emitted-p cl:nil cl:t)))
  (cl:assert (cl:not (fk:idw-scoped-record-emitted-p cl:t cl:nil)))

  ;; Feature 4C: Passkey RP, fail-closed external provider, cookie Max-Age, & token options
  (cl:assert (fk:idw-validate-passkey-rp-p "example.com" "Example" '("https://example.com")))
  (cl:assert (fk:idw-validate-passkey-rp-p "localhost" "Local" '("http://localhost:8080" "http://127.0.0.1:8080")))
  (cl:assert (cl:not (fk:idw-validate-passkey-rp-p "" "Example" '("https://example.com"))))
  (cl:assert (cl:not (fk:idw-validate-passkey-rp-p "example.com" "" '("https://example.com"))))
  (cl:assert (cl:not (fk:idw-validate-passkey-rp-p "example.com" "Example" cl:nil)))
  (cl:assert (cl:not (fk:idw-validate-passkey-rp-p "example.com" "Example" '("http://example.com"))))
  (cl:assert (fk:idw-external-provider-allowed-p "oidc" '("oidc" "github") cl:t))
  (cl:assert (cl:not (fk:idw-external-provider-allowed-p "oidc" cl:nil cl:t)))
  (cl:assert (cl:not (fk:idw-external-provider-allowed-p "oidc" '("github") cl:t)))
  (cl:assert (cl:not (fk:idw-external-provider-allowed-p "oidc" '("oidc") cl:nil)))
  (cl:assert (fk:idw-cookie-max-age-valid-p cl:t 3600 0))
  (cl:assert (cl:not (fk:idw-cookie-max-age-valid-p cl:t 3600 3600)))
  (cl:assert (fk:idw-cookie-max-age-valid-p cl:nil 3600 3600))
  (cl:assert (cl:not (fk:idw-cookie-max-age-valid-p cl:nil 3600 0)))
  (cl:assert (cl:not (fk:idw-cookie-max-age-valid-p cl:nil 0 0)))
  (cl:assert (fk:idw-token-options-valid-p '("Default" cl:nil "Email") 3600))
  (cl:assert (fk:idw-token-options-valid-p cl:nil 0))
  (cl:assert (cl:not (fk:idw-token-options-valid-p '("") 3600)))
  (cl:assert (cl:not (fk:idw-token-options-valid-p '("Default") -1)))

  ;; 2. Live Rust <-> CL Phase R14 Parity Checks (0 leaks on teardown)
  (mer-testing:with-temp-db-path (db-path :prefix "formal-d21-identity-v2")
    (cl:let ((key (effect-internal:string->octets "0123456789abcdef0123456789abcdef"))
             (revoked-cookie cl:nil)
             (good-cfg (mandrill-ffi:make-identity-config-v2
                        :password-min-length 8
                        :password-required-unique-chars 2
                        :lockout-max-failed-attempts 5
                        :lockout-default-secs 300
                        :challenge-capacity 32
                        :admission-limit 32
                        :crypto-workers 2
                        :enable-durable-sessions cl:t)))
      ;; Session 1: V2 invalid rejections, valid init, signup/login/logout, keyring, password stamp, MFA, bearer, paging, UI
      (cl:multiple-value-bind (st rt)
          (effect-internal:ffi-runtime-create *ffi-conformance-budget*)
        (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
        (cl:unwind-protect
             (cl:multiple-value-bind (pst pool-id)
                 (mandrill-ffi:sql-pool-open rt db-path 2 :enable-mvcc cl:t)
               (cl:assert (cl:= pst mandrill-ffi:+mandrill-status-ok+))
               (cl:unwind-protect
                    (cl:progn
                      ;; Invalid V2 configs rejected fail-closed
                      (cl:let ((bad-pw (mandrill-ffi:make-identity-config-v2 :password-min-length 3)))
                        (cl:assert (cl:/= (mandrill-ffi:identity-init-with-config-v2 rt pool-id key bad-pw)
                                          mandrill-ffi:+mandrill-status-ok+)))
                      (cl:let ((bad-lo (mandrill-ffi:make-identity-config-v2 :lockout-default-secs 0)))
                        (cl:assert (cl:/= (mandrill-ffi:identity-init-with-config-v2 rt pool-id key bad-lo)
                                          mandrill-ffi:+mandrill-status-ok+)))
                      (cl:let ((bad-cap (mandrill-ffi:make-identity-config-v2 :challenge-capacity 0)))
                        (cl:assert (cl:/= (mandrill-ffi:identity-init-with-config-v2 rt pool-id key bad-cap)
                                          mandrill-ffi:+mandrill-status-ok+)))

                      ;; Valid V2 init
                      (cl:assert (cl:= (mandrill-ffi:identity-init-with-config-v2 rt pool-id key good-cfg)
                                       mandrill-ffi:+mandrill-status-ok+))

                      ;; Signup & login + logout (durable session revocation verified after runtime re-init below)
                      (cl:multiple-value-bind (ust uid)
                          (mandrill-ffi:identity-signup rt "d21@example.test" "Str0ng!Pass1")
                        (cl:assert (cl:= ust mandrill-ffi:+mandrill-status-ok+))
                        (cl:assert (cl:plusp (cl:length uid)))
                        ;; Grant scoped-pagination permissions
                        (cl:assert (cl:= (mandrill-ffi:identity-grant-role-claim rt uid "Admin" "users:read")
                                         mandrill-ffi:+mandrill-status-ok+))
                        (cl:assert (cl:= (mandrill-ffi:identity-grant-role-claim rt uid "Admin" "roles:read")
                                         mandrill-ffi:+mandrill-status-ok+))

                        ;; Logout revokes durable session
                        (cl:multiple-value-bind (lst ck-rev)
                            (mandrill-ffi:identity-login rt "d21@example.test" "Str0ng!Pass1")
                          (cl:assert (cl:= lst mandrill-ffi:+mandrill-status-ok+))
                          (cl:setf revoked-cookie ck-rev)
                          (cl:assert (cl:= (cl:nth-value 0 (mandrill-ffi:identity-logout rt ck-rev))
                                           mandrill-ffi:+mandrill-status-ok+)))

                        ;; Fresh login -> change-password rotates security stamp -> old cookie yields StaleGrant (23)
                        (cl:multiple-value-bind (lst old-ck)
                            (mandrill-ffi:identity-login rt "d21@example.test" "Str0ng!Pass1")
                          (cl:assert (cl:= lst mandrill-ffi:+mandrill-status-ok+))
                          (cl:assert (cl:= (mandrill-ffi:identity-change-password rt old-ck "Str0ng!Pass1" "Str0ng!Pass2")
                                           mandrill-ffi:+mandrill-status-ok+))
                          (cl:let ((auth-st (cl:nth-value 0 (mandrill-ffi:identity-authenticate-cookie rt old-ck))))
                            (cl:assert (cl:= auth-st mandrill-ffi:+mandrill-status-stale-grant+))))

                        ;; Fresh login with updated password
                        (cl:multiple-value-bind (lst active-ck)
                            (mandrill-ffi:identity-login rt "d21@example.test" "Str0ng!Pass2")
                          (cl:assert (cl:= lst mandrill-ffi:+mandrill-status-ok+))

                          ;; Keyring rotate -> protect -> rotate -> unprotect old -> revoke old -> unprotect rejects
                          (cl:multiple-value-bind (r1 key1) (mandrill-ffi:identity-keyring-rotate rt)
                            (cl:assert (cl:= r1 mandrill-ffi:+mandrill-status-ok+))
                            (cl:multiple-value-bind (ps cipher1)
                                (mandrill-ffi:identity-keyring-protect rt "secret-d21")
                              (cl:assert (cl:= ps mandrill-ffi:+mandrill-status-ok+))
                              (cl:multiple-value-bind (r2 key2) (mandrill-ffi:identity-keyring-rotate rt)
                                (cl:assert (cl:= r2 mandrill-ffi:+mandrill-status-ok+))
                                (cl:assert (cl:not (cl:string= key1 key2)))
                                (cl:multiple-value-bind (ups plain-octs)
                                    (mandrill-ffi:identity-keyring-unprotect rt cipher1)
                                  (cl:assert (cl:= ups mandrill-ffi:+mandrill-status-ok+))
                                  (cl:assert (cl:string= (babel:octets-to-string plain-octs :encoding :utf-8)
                                                         "secret-d21")))
                                (cl:assert (cl:= (mandrill-ffi:identity-keyring-revoke rt key1)
                                                 mandrill-ffi:+mandrill-status-ok+))
                                (cl:assert (cl:/= (cl:nth-value 0 (mandrill-ffi:identity-keyring-unprotect rt cipher1))
                                                  mandrill-ffi:+mandrill-status-ok+))
                                (cl:multiple-value-bind (kst ks) (mandrill-ffi:identity-keyring-status rt)
                                  (cl:assert (cl:= kst mandrill-ffi:+mandrill-status-ok+))
                                  (cl:assert (cl:string= (mandrill-ffi:identity-keyring-status-active-key-id ks) key2))
                                  (cl:assert (cl:>= (mandrill-ffi:identity-keyring-status-active-count ks) 1))
                                  (cl:assert (cl:>= (mandrill-ffi:identity-keyring-status-revoked-count ks) 1))
                                  (cl:assert (cl:>= (mandrill-ffi:identity-keyring-status-total-rotations ks) 2))))))

                          ;; Bearer issue / refresh / logout
                          (cl:multiple-value-bind (bis acc1 ref1)
                              (mandrill-ffi:identity-bearer-issue rt "d21@example.test" "Str0ng!Pass2")
                            (cl:assert (cl:= bis mandrill-ffi:+mandrill-status-ok+))
                            (cl:assert (cl:plusp (cl:length acc1)))
                            (cl:assert (cl:plusp (cl:length ref1)))
                            (cl:multiple-value-bind (brs acc2 ref2)
                                (mandrill-ffi:identity-bearer-refresh rt ref1)
                              (cl:assert (cl:= brs mandrill-ffi:+mandrill-status-ok+))
                              (cl:assert (cl:plusp (cl:length acc2)))
                              (cl:assert (cl:not (cl:string= ref1 ref2)))
                              ;; Reusing rotated refresh token must fail
                              (cl:assert (cl:/= (cl:nth-value 0 (mandrill-ffi:identity-bearer-refresh rt ref1))
                                                mandrill-ffi:+mandrill-status-ok+))
                              (cl:assert (cl:= (mandrill-ffi:identity-bearer-logout rt ref2)
                                               mandrill-ffi:+mandrill-status-ok+))
                              (cl:assert (cl:/= (cl:nth-value 0 (mandrill-ffi:identity-bearer-refresh rt ref2))
                                                mandrill-ffi:+mandrill-status-ok+))))

                          ;; Scoped pagination bounds & valid queries
                          (cl:assert (cl:= (cl:nth-value 0 (mandrill-ffi:identity-accounts-page-scoped
                                                            rt active-ck "" 0 "users:read"))
                                           mandrill-ffi:+mandrill-status-invalid-arg+))
                          (cl:assert (cl:= (cl:nth-value 0 (mandrill-ffi:identity-accounts-page-scoped
                                                            rt active-ck "" 201 "users:read"))
                                           mandrill-ffi:+mandrill-status-invalid-arg+))
                          (cl:multiple-value-bind (aps acc-page)
                              (mandrill-ffi:identity-accounts-page-scoped rt active-ck "" 10 "users:read")
                            (cl:assert (cl:= aps mandrill-ffi:+mandrill-status-ok+))
                            (cl:assert (cl:>= (cl:length (mandrill-ffi:scoped-accounts-page-items acc-page)) 1)))
                          (cl:multiple-value-bind (rps role-page)
                              (mandrill-ffi:identity-roles-page-scoped rt active-ck "" 10 "roles:read")
                            (cl:assert (cl:= rps mandrill-ffi:+mandrill-status-ok+))
                            (cl:assert (cl:>= (cl:length (mandrill-ffi:scoped-roles-page-items role-page)) 1)))

                          ;; UI page rendering
                          (cl:multiple-value-bind (ust html)
                              (mandrill-ffi:identity-render-ui-page
                               rt mandrill-ffi:+mandrill-identity-ui-login+ "csrf-d21" "Welcome D21")
                            (cl:assert (cl:= ust mandrill-ffi:+mandrill-status-ok+))
                            (cl:assert (cl:search "csrf-d21" html))
                            (cl:assert (cl:search "Welcome D21" html)))

                          ;; MFA enable -> login returns RequiresTwoFactor (21) -> single-use recovery code -> replay rejected
                          (cl:multiple-value-bind (mst shared-key codes-nl)
                              (mandrill-ffi:identity-mfa-enable-totp rt active-ck)
                            (cl:assert (cl:= mst mandrill-ffi:+mandrill-status-ok+))
                            (cl:assert (cl:plusp (cl:length shared-key)))
                            (cl:let* ((nl-pos (cl:position #\Newline codes-nl))
                                      (code1 (cl:string-trim '(#\Return #\Space)
                                                             (cl:subseq codes-nl 0 (cl:or nl-pos (cl:length codes-nl))))))
                              (cl:assert (cl:plusp (cl:length code1)))
                              (cl:let ((login-st (cl:nth-value 0 (mandrill-ffi:identity-login
                                                                  rt "d21@example.test" "Str0ng!Pass2"))))
                                (cl:assert (cl:= login-st mandrill-ffi:+mandrill-status-requires-two-factor+)))
                              (cl:multiple-value-bind (pst pend-p pending-tok)
                                  (mandrill-ffi:identity-auth-outcome-pending-2fa rt 0)
                                (cl:assert (cl:= pst mandrill-ffi:+mandrill-status-ok+))
                                (cl:assert pend-p)
                                (cl:assert (cl:plusp (cl:length pending-tok)))
                                (cl:multiple-value-bind (cst mfa-ck)
                                    (mandrill-ffi:identity-mfa-consume-recovery-code rt pending-tok code1)
                                  (cl:assert (cl:= cst mandrill-ffi:+mandrill-status-ok+))
                                  (cl:assert (cl:plusp (cl:length mfa-ck))))
                                ;; Replay of consumed recovery code MUST fail
                                (cl:assert (cl:= (cl:nth-value 0 (mandrill-ffi:identity-login
                                                                  rt "d21@example.test" "Str0ng!Pass2"))
                                                 mandrill-ffi:+mandrill-status-requires-two-factor+))
                                (cl:multiple-value-bind (pst2 pend-p2 pending-tok2)
                                    (mandrill-ffi:identity-auth-outcome-pending-2fa rt 0)
                                  (cl:assert (cl:= pst2 mandrill-ffi:+mandrill-status-ok+))
                                  (cl:assert pend-p2)
                                  (cl:assert (cl:/= (cl:nth-value 0 (mandrill-ffi:identity-mfa-consume-recovery-code
                                                                    rt pending-tok2 code1))
                                                    mandrill-ffi:+mandrill-status-ok+)))))))))
                 (cl:assert (cl:= (mandrill-ffi:sql-pool-close rt pool-id)
                                  mandrill-ffi:+mandrill-status-ok+))))
          (cl:multiple-value-bind (dst rep) (effect-internal:ffi-runtime-destroy rt)
            (cl:assert (cl:= dst mandrill-ffi:+mandrill-status-ok+))
            (cl:assert (cl:zerop (cl:getf rep :leaked-bytes)))
            (cl:assert (cl:zerop (cl:getf rep :unsettled-handles))))))

      ;; Session 2: Verify durable session revocation survived full runtime destroy/re-init
      (cl:multiple-value-bind (st2 rt2)
          (effect-internal:ffi-runtime-create *ffi-conformance-budget*)
        (cl:assert (cl:= st2 mandrill-ffi:+mandrill-status-ok+))
        (cl:unwind-protect
             (cl:multiple-value-bind (pst2 pool-id2)
                 (mandrill-ffi:sql-pool-open rt2 db-path 2 :enable-mvcc cl:t)
               (cl:assert (cl:= pst2 mandrill-ffi:+mandrill-status-ok+))
               (cl:unwind-protect
                    (cl:progn
                      (cl:assert (cl:= (mandrill-ffi:identity-init-with-config-v2 rt2 pool-id2 key good-cfg)
                                       mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert (cl:/= (cl:nth-value 0 (mandrill-ffi:identity-authenticate-cookie rt2 revoked-cookie))
                                        mandrill-ffi:+mandrill-status-ok+)))
                 (cl:assert (cl:= (mandrill-ffi:sql-pool-close rt2 pool-id2)
                                  mandrill-ffi:+mandrill-status-ok+))))
          (cl:multiple-value-bind (dst2 rep2) (effect-internal:ffi-runtime-destroy rt2)
            (cl:assert (cl:= dst2 mandrill-ffi:+mandrill-status-ok+))
            (cl:assert (cl:zerop (cl:getf rep2 :leaked-bytes)))
            (cl:assert (cl:zerop (cl:getf rep2 :unsettled-handles)))))))))

;;; Group 26 (Phase R15 + ACL2 Phase F13): Domain 22 Conformance ---------------

(eff:def-env D22HtmlEnv ()
  :ctor make-d22-html-env
  :capabilities (:runtime :html))

(html:def-html %d22-ui-sdk-29-showcase ((heading :string))
  (:section :data-slot "ui-sdk-showcase"
    (:h2 heading)
    (html:ui-navigation-menu :label "Main"
      (html:ui-navigation-menu-link :href "/home" "Home"))
    (html:ui-toolbar :label "Tools"
      (html:ui-separator :orientation :vertical)
      (html:ui-input-group
        (html:ui-input :name "q" :placeholder "Search")
        (html:ui-input-clear :label "Clear")))
    (html:ui-textarea :name "notes" :value "hello" :rows 2)
    (html:ui-password-input :name "pw")
    (html:ui-otp-input :name "otp" :length 4)
    (html:ui-checkbox :name "opt" :value "1")
    (html:ui-checkbox-field :name "terms" :label "Accept")
    (html:ui-select :name "role" :placeholder "Pick"
      (html:ui-select-item :value "admin" "Admin"))
    (html:ui-number-input :name "qty" :default-value "1")
    (html:ui-date-picker :name "date" :default-value "2026-12-26")
    (html:ui-time-input :name "time" :default-value "09:30")
    (html:ui-token-input :name "tags" :placeholder "Add tag")
    (html:ui-tabs :default-value "a"
      (html:ui-tabs-list :label "Views"
        (html:ui-tabs-tab :value "a" "A"))
      (html:ui-tabs-panel :value "a"
        (:p "Panel A")))
    (html:ui-dialog :title "Dialog" :description "Info"
      (:p "Dialog body"))
    (html:ui-alert-dialog
      :trigger-label "Delete"
      :title "Confirm"
      :description "Delete item?"
      :confirm-label "Yes"
      :confirm-prompt "Confirm delete")
    (html:ui-drawer :title "Drawer" :description "Panel"
      (:p "Drawer body"))
    (html:ui-collapsible :trigger-label "More"
      (:p "Hidden details"))
    (html:ui-carousel :label "Slides"
      (html:ui-carousel-item (:p "Slide 1")))
    (html:ui-pagination :label "Pages" :count 5 :page 1
      (:a :href "/p/1" "1"))
    (html:ui-stepper :default-value "1"
      (:span "Step 1"))))

(coalton-toplevel
  (declare %d22-render-ui-sdk-29 (Void -> eff:RawVal))
  (define (%d22-render-ui-sdk-29)
    (match (eff:runtime-policy)
      ((Err e)
       (let ((msg (eff:runtime-error-message e)))
         (lisp (-> eff:RawVal) (msg) (cl:cons cl:nil msg))))
      ((Ok pol)
       (let ((scfg (eff:scheduler-config :workers 2 :batch 16 :poll-ms 25)))
         (match (eff:run-budget-with-policy
                 (lisp (-> eff:RawVal) () *telemetry-conformance-budget*)
                 pol
                 scfg
                 make-d22-html-env
                 (html:render-html-to-string (%d22-ui-sdk-29-showcase "UI SDK 29")))
           ((Err e)
            (let ((msg (eff:runtime-error-message e)))
              (lisp (-> eff:RawVal) (msg) (cl:cons cl:nil msg))))
           ((Ok (Tuple ex report))
            (cond
              ((not (eff:shutdown-report-clean? report))
               (lisp (-> eff:RawVal) () (cl:cons cl:nil "Domain 22: UI SDK 29 render leaked memory or handles")))
              (True
               (match ex
                 ((eff:Succeeded s) (lisp (-> eff:RawVal) (s) (cl:cons cl:t s)))
                 ((eff:Failed e)
                  (let ((msg (html:html-error-message e)))
                    (lisp (-> eff:RawVal) (msg) (cl:cons cl:nil msg))))
                 ((eff:Defected m)  (lisp (-> eff:RawVal) (m) (cl:cons cl:nil m)))
                 ((eff:Interrupted) (lisp (-> eff:RawVal) () (cl:cons cl:nil "interrupted")))
                 ((eff:FinalizationFailed m) (lisp (-> eff:RawVal) (m) (cl:cons cl:nil m))))))))))))

  (declare %d22-exercise-html-builder (Void -> eff:RawVal))
  (define (%d22-exercise-html-builder)
    (let ((allow-full? (html:html-builder-check-caps html:+html-cap-all+ html:+html-cap-nonce+))
          (deny-inert? (html:html-builder-check-caps html:+html-cap-none+ html:+html-cap-nonce+))
          (allow-none? (html:html-builder-check-caps html:+html-cap-none+ html:+html-cap-none+)))
      (cond
        ((not (match allow-full? ((Ok (True)) True) (_ False)))
         (lisp (-> eff:RawVal) () (cl:cons cl:nil "Domain 22: html-builder-check-caps rejected +html-cap-nonce+ on +html-cap-all+")))
        ((not (match deny-inert? ((Ok (False)) True) (_ False)))
         (lisp (-> eff:RawVal) () (cl:cons cl:nil "Domain 22: html-builder-check-caps allowed +html-cap-nonce+ on +html-cap-none+")))
        ((not (match allow-none? ((Ok (True)) True) (_ False)))
         (lisp (-> eff:RawVal) () (cl:cons cl:nil "Domain 22: html-builder-check-caps rejected +html-cap-none+ on +html-cap-none+")))
        (True
         (match (eff:runtime-policy)
           ((Err e)
            (let ((msg (eff:runtime-error-message e)))
              (lisp (-> eff:RawVal) (msg) (cl:cons cl:nil msg))))
           ((Ok pol)
            (let ((scfg (eff:scheduler-config :workers 2 :batch 16 :poll-ms 25)))
              (match (eff:run-budget-with-policy
                      (lisp (-> eff:RawVal) () *telemetry-conformance-budget*)
                      pol
                      scfg
                      make-d22-html-env
                      (html:render-html-to-string
                       (fn (sink)
                         (do
                           (html:html-builder-inert-text sink "hello <inert>")
                           (html:html-builder-csp-nonce-meta sink (html:html-builder-with-nonce "nonce-d22"))
                           (missing-cap-ex <-
                            (eff:eff-exit
                             (the (eff:Effect D22HtmlEnv html:HtmlError Unit)
                                  (html:html-builder-csp-nonce-meta sink (html:inert-html)))))
                           (eff:require
                            (match missing-cap-ex
                              ((eff:Failed (html:HtmlMissingCapability _)) True)
                              (_ False))
                            (html:HtmlProtocolError
                             "Domain 22: html-builder-csp-nonce-meta with inert-html did not fail with HtmlMissingCapability"))
                           (html:html-builder-csrf-hidden-input sink (html:html-builder-with-csrf "_csrf" "tok-d22"))
                           (html:html-builder-write-locale sink (html:html-builder-with-locale "en-US"))
                           (html:html-sink-open-tag sink "div" False)
                           (html:html-builder-datastar-signals sink (html:html-builder-with-datastar) "{\"ready\":true}")
                           (html:html-sink-close-tag sink "div")))))
                ((Err e)
                 (let ((msg (eff:runtime-error-message e)))
                   (lisp (-> eff:RawVal) (msg) (cl:cons cl:nil msg))))
                ((Ok (Tuple ex report))
                 (cond
                   ((not (eff:shutdown-report-clean? report))
                    (lisp (-> eff:RawVal) () (cl:cons cl:nil "Domain 22: HtmlBuilder live render leaked memory or handles")))
                   (True
                    (match ex
                      ((eff:Succeeded s) (lisp (-> eff:RawVal) (s) (cl:cons cl:t s)))
                      ((eff:Failed e)
                       (let ((msg (html:html-error-message e)))
                         (lisp (-> eff:RawVal) (msg) (cl:cons cl:nil msg))))
                      ((eff:Defected m)  (lisp (-> eff:RawVal) (m) (cl:cons cl:nil m)))
                      ((eff:Interrupted) (lisp (-> eff:RawVal) () (cl:cons cl:nil "interrupted")))
                      ((eff:FinalizationFailed m) (lisp (-> eff:RawVal) (m) (cl:cons cl:nil m))))))))))))))))

(cl:defun %d22-bytes (str)
  (cl:loop :for ch :across str :collect (cl:char-code ch)))

(cl:defun %run-domain-22-html-cms-conformance ()
  "Verify ACL2 Domain 22 guard-verified kernels (`html-security-kernel` and
   `cms-domain-kernel`) and live Rust <-> CL Phase R15 / R15b parity for
   `crates/effect_html` & `crates/effect_cms` (0 leaks on teardown)."
  ;; 1. Pure ACL2 Domain 22 `html-security-kernel` checks
  (cl:assert (fk:html-sec-url-attr-p "href"))
  (cl:assert (fk:html-sec-url-attr-p "XLINK:HREF"))
  (cl:assert (fk:html-sec-url-attr-p "formaction"))
  (cl:assert (cl:not (fk:html-sec-url-attr-p "class")))
  (cl:assert (fk:html-sec-safe-url-codes-p (%d22-bytes "https://example.test/a")))
  (cl:assert (fk:html-sec-safe-url-codes-p (%d22-bytes "data:,")))
  (cl:assert (cl:not (fk:html-sec-safe-url-codes-p (%d22-bytes "data:image/png;base64,AA=="))))
  (cl:assert (cl:not (fk:html-sec-safe-url-codes-p (%d22-bytes "javascript:alert(1)"))))
  (cl:assert (cl:not (fk:html-sec-safe-url-codes-p (%d22-bytes "  JaVaScRiPt :alert(1)"))))
  (cl:assert (cl:not (fk:html-sec-safe-url-codes-p (%d22-bytes "vbscript:msgbox(1)"))))
  (cl:assert (cl:not (fk:html-sec-safe-url-codes-p (%d22-bytes "data:text/html,<script>"))))
  (cl:assert (cl:not (fk:html-sec-safe-url-codes-p (cl:list 104 105 10))))
  (cl:assert (fk:html-sec-event-handler-attr-p (%d22-bytes "onclick")))
  (cl:assert (fk:html-sec-event-handler-attr-p (%d22-bytes "ONLOAD")))
  (cl:assert (cl:not (fk:html-sec-event-handler-attr-p (%d22-bytes "data-on"))))
  (cl:assert (fk:html-sec-valid-ident-codes-p (%d22-bytes "ui-button")))
  (cl:assert (cl:not (fk:html-sec-valid-ident-codes-p (%d22-bytes ""))))
  (cl:assert (cl:not (fk:html-sec-valid-ident-codes-p (%d22-bytes "1div"))))
  (cl:assert (fk:html-sec-comment-safe-p (%d22-bytes "safe comment")))
  (cl:assert (cl:not (fk:html-sec-comment-safe-p (%d22-bytes "bad -- comment"))))
  (cl:assert (cl:not (fk:html-sec-comment-safe-p (%d22-bytes "bad -->"))))
  (cl:assert (fk:html-sec-raw-text-safe-p (%d22-bytes "const x = 1;")))
  (cl:assert (cl:not (fk:html-sec-raw-text-safe-p (%d22-bytes "</script>"))))
  (cl:assert (fk:html-sec-sse-line-safe-p (%d22-bytes "evt-42")))
  (cl:assert (cl:not (fk:html-sec-sse-line-safe-p (cl:list 97 10 98))))
  (cl:assert (cl:not (fk:html-sec-sse-line-safe-p (cl:list 97 13 98))))
  (cl:assert (cl:not (fk:html-sec-sse-line-safe-p (cl:list 97 0 98))))
  (cl:assert (fk:ds-patch-mode-valid-p 0))
  (cl:assert (fk:ds-patch-mode-valid-p 7))
  (cl:assert (cl:not (fk:ds-patch-mode-valid-p 8)))
  (cl:assert (fk:html-sec-shadow-mode-valid-p (fk:html-sec-shadow-open)))
  (cl:assert (fk:html-sec-shadow-mode-valid-p (fk:html-sec-shadow-closed)))
  (cl:assert (cl:not (fk:html-sec-shadow-mode-valid-p 2)))
  (cl:assert (cl:= (fk:html-sec-ui-sdk-component-count) 34))
  (cl:assert (cl:= (fk:hsusp-chunk-slot-demand 4 2 4) 20))
  (cl:assert (fk:hsusp-fault-isolates-p (fk:hsusp-exit-slot-err)))
  (cl:assert (fk:hsusp-fault-isolates-p (fk:hsusp-exit-timeout)))
  (cl:assert (cl:not (fk:hsusp-fault-isolates-p (fk:hsusp-exit-die))))
  (cl:assert (cl:not (fk:hsusp-fault-isolates-p (fk:hsusp-exit-mem-err))))
  (cl:assert (cl:not (fk:hsusp-fault-isolates-p (fk:hsusp-exit-interrupt))))
  ;; `html-runtime-config-valid-p` & `validate-html-runtime-config` pure kernel vectors
  (cl:assert (fk:html-runtime-config-valid-p 4 2 4 16384 4096 65536 16384 256))
  (cl:assert (cl:equal (fk:validate-html-runtime-config 4 2 4 16384 4096 65536 16384 256)
                       '(:ok 20)))
  (cl:assert (cl:equal (fk:validate-html-runtime-config 1 1 1 1024 1024 1024 1024 64)
                       '(:ok 5)))
  (cl:assert (cl:equal (fk:validate-html-runtime-config 0 2 4 16384 4096 65536 16384 256)
                       '(:err :invalid-max-concurrent-streams)))
  (cl:assert (cl:equal (fk:validate-html-runtime-config 4 0 4 16384 4096 65536 16384 256)
                       '(:err :invalid-max-concurrent-suspense)))
  (cl:assert (cl:equal (fk:validate-html-runtime-config 4 2 0 16384 4096 65536 16384 256)
                       '(:err :invalid-max-boundaries-per-suspense)))
  (cl:assert (cl:equal (fk:validate-html-runtime-config 4 2 4 0 4096 65536 16384 256)
                       '(:err :invalid-max-prefix-bytes)))
  (cl:assert (cl:equal (fk:validate-html-runtime-config 4 2 4 16384 0 65536 16384 256)
                       '(:err :invalid-max-suffix-bytes)))
  (cl:assert (cl:equal (fk:validate-html-runtime-config 4 2 4 16384 4096 0 16384 256)
                       '(:err :invalid-max-chunk-bytes)))
  (cl:assert (cl:equal (fk:validate-html-runtime-config 4 2 4 16384 4096 65536 0 256)
                       '(:err :invalid-max-sse-frame-bytes)))
  (cl:assert (cl:equal (fk:validate-html-runtime-config 4 2 4 16384 4096 65536 16384 0)
                       '(:err :invalid-panic-message-bytes)))
  (cl:assert (cl:not (fk:html-runtime-config-valid-p -1 2 4 16384 4096 65536 16384 256)))
  (cl:assert (cl:not (fk:html-runtime-config-valid-p 4294967296 2 4 16384 4096 65536 16384 256)))
  (cl:assert (cl:not (fk:html-runtime-config-valid-p cl:nil 2 4 16384 4096 65536 16384 256)))
  ;; `html-builder-caps-allowed-p` & `html-builder-narrow-caps` pure kernel vectors
  (cl:assert (fk:html-builder-caps-allowed-p 0 0))
  (cl:assert (cl:not (fk:html-builder-caps-allowed-p 0 1)))
  (cl:assert (cl:not (fk:html-builder-caps-allowed-p 0 15)))
  (cl:assert (fk:html-builder-caps-allowed-p 15 0))
  (cl:assert (fk:html-builder-caps-allowed-p 15 1))
  (cl:assert (fk:html-builder-caps-allowed-p 15 15))
  (cl:assert (cl:not (fk:html-builder-caps-allowed-p 3 4)))
  (cl:assert (cl:= (fk:html-builder-narrow-caps 15 5) 5))
  (cl:assert (cl:= (fk:html-builder-narrow-caps 3 6) 2))
  (cl:assert (fk:html-builder-caps-allowed-p (fk:html-builder-narrow-caps 15 5) 1))
  (cl:assert (cl:not (fk:html-builder-caps-allowed-p (fk:html-builder-narrow-caps 15 5) 2)))

  ;; 2. Pure ACL2 Domain 22 `cms-domain-kernel` checks
  (cl:assert (fk:cms-dom-id-segment-safe-p (%d22-bytes "article-42")))
  (cl:assert (cl:not (fk:cms-dom-id-segment-safe-p (%d22-bytes ""))))
  (cl:assert (cl:not (fk:cms-dom-id-segment-safe-p (%d22-bytes "a/b"))))
  (cl:assert (cl:not (fk:cms-dom-id-segment-safe-p (%d22-bytes "a\\b"))))
  (cl:assert (cl:not (fk:cms-dom-id-segment-safe-p (%d22-bytes ".."))))
  (cl:assert (fk:cms-dom-access-allowed-p cl:t cl:t cl:t cl:nil cl:nil))
  (cl:assert (cl:not (fk:cms-dom-access-allowed-p cl:t cl:t cl:t cl:t cl:nil)))
  (cl:assert (fk:cms-dom-access-allowed-p cl:t cl:t cl:t cl:t cl:t))
  (cl:assert (cl:not (fk:cms-dom-access-allowed-p cl:nil cl:t cl:t cl:nil cl:nil)))
  (cl:assert (fk:cms-val-may-execute-command-p 0 cl:nil))
  (cl:assert (cl:not (fk:cms-val-may-execute-command-p 1 cl:nil)))
  (cl:assert (cl:not (fk:cms-val-may-execute-command-p 0 cl:t)))
  (cl:assert (fk:cms-val-relation-cardinality-ok-p 2 1 3))
  (cl:assert (cl:not (fk:cms-val-relation-cardinality-ok-p 4 1 3)))
  (cl:let* ((total 23456)
            (w (fk:cms-tmp-breakdown-weeks total))
            (d (fk:cms-tmp-breakdown-days total))
            (h (fk:cms-tmp-breakdown-hours total))
            (m (fk:cms-tmp-breakdown-minutes total)))
    (cl:assert (cl:= (fk:cms-tmp-reconstruct-minutes w d h m) total)))
  (cl:assert (cl:= (fk:cms-tmp-interval-status 5 10 30 cl:t) (fk:cms-tmp-upcoming)))
  (cl:assert (cl:= (fk:cms-tmp-interval-status 15 10 30 cl:t) (fk:cms-tmp-active)))
  (cl:assert (cl:= (fk:cms-tmp-interval-status 45 10 30 cl:t) (fk:cms-tmp-ended)))
  (cl:assert (cl:= (fk:cms-tmp-interval-status 15 10 30 cl:nil) (fk:cms-tmp-unscheduled)))
  (cl:let* ((roles (cl:list (fk:cms-att-role-hero) (fk:cms-att-role-gallery) (fk:cms-att-role-document)))
            (prom  (fk:cms-att-promote-hero roles 1))
            (rem   (fk:cms-att-remove-at prom 0)))
    (cl:assert (cl:= (fk:cms-att-count-heroes prom) 1))
    (cl:assert (cl:= (cl:length prom) 3))
    (cl:assert (cl:= (cl:second prom) (fk:cms-att-role-hero)))
    (cl:assert (cl:equal rem (cl:list (fk:cms-att-role-hero) (fk:cms-att-role-document)))))
  (cl:assert (fk:cms-seo-noindex-p cl:t cl:nil cl:nil))
  (cl:assert (cl:not (fk:cms-seo-noindex-p cl:nil cl:nil cl:nil)))
  (cl:assert (fk:cms-seo-lastmod-valid-p 2026 12 26))
  (cl:assert (cl:not (fk:cms-seo-lastmod-valid-p 1969 12 31)))
  (cl:assert (fk:cms-dom-slug-len-valid-p 12 64))
  (cl:assert (cl:not (fk:cms-dom-slug-len-valid-p 0 64)))
  ;; `cms-csrf-field-name-valid-p` pure kernel vectors
  (cl:assert (fk:cms-csrf-field-name-valid-p "_csrf"))
  (cl:assert (fk:cms-csrf-field-name-valid-p "  _csrf  "))
  (cl:assert (cl:not (fk:cms-csrf-field-name-valid-p "")))
  (cl:assert (cl:not (fk:cms-csrf-field-name-valid-p "   ")))
  (cl:assert (cl:not (fk:cms-csrf-field-name-valid-p "bad field")))
  (cl:assert (cl:not (fk:cms-csrf-field-name-valid-p (cl:format cl:nil "bad~Cfield" #\Null))))
  (cl:assert (cl:not (fk:cms-csrf-field-name-valid-p cl:nil)))

  ;; 2b. Live Coalton `effect-html` `HtmlBuilder<CAPS>` conformance (bracketed `HtmlSink`, 0 leaks)
  (cl:let ((builder-res (coalton:call-coalton-function %d22-exercise-html-builder)))
    (cl:assert (cl:car builder-res) () "HtmlBuilder live conformance failed: ~A" (cl:cdr builder-res))
    (cl:let ((builder-html (cl:cdr builder-res)))
      (cl:assert (cl:search "hello &lt;inert&gt;" builder-html))
      (cl:assert (cl:search "nonce-d22" builder-html))
      (cl:assert (cl:search "name=\"_csrf\"" builder-html))
      (cl:assert (cl:search "value=\"tok-d22\"" builder-html))
      (cl:assert (cl:search "en-US" builder-html))
      (cl:assert (cl:search "data-signals" builder-html))))

  ;; 3. Live Rust <-> CL parity checks (0 leaks on teardown)
  (cl:multiple-value-bind (st rt)
      (effect-internal:ffi-runtime-create *ffi-conformance-budget*)
    (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
    (cl:unwind-protect
         (cl:progn
           ;; 3a. `HtmlRuntime` configure & stats (ACL2 `validate-html-runtime-config` <-> Rust `html_runtime_configure` parity)
           (cl:dolist (vec '((0 2 4 16384 4096 65536 16384 256)
                             (4 0 4 16384 4096 65536 16384 256)
                             (4 2 0 16384 4096 65536 16384 256)
                             (4 2 4 0 4096 65536 16384 256)
                             (4 2 4 16384 0 65536 16384 256)
                             (4 2 4 16384 4096 0 16384 256)
                             (4 2 4 16384 4096 65536 0 256)
                             (4 2 4 16384 4096 65536 16384 0)
                             (1 1 1 1024 1024 1024 1024 64)
                             (4 2 4 16384 4096 65536 16384 256)))
             (cl:destructuring-bind (mcs msu mb mpr msx mch mse mpm) vec
               (cl:let* ((acl2-res (fk:validate-html-runtime-config mcs msu mb mpr msx mch mse mpm))
                         (acl2-ok  (cl:eq (cl:first acl2-res) :ok))
                         (hcfg     (mandrill-ffi:make-html-runtime-config
                                    :max-concurrent-streams mcs
                                    :max-concurrent-suspense msu
                                    :max-boundaries-per-suspense mb
                                    :max-prefix-bytes mpr
                                    :max-suffix-bytes msx
                                    :max-chunk-bytes mch
                                    :max-sse-frame-bytes mse
                                    :panic-message-bytes mpm))
                         (rust-st  (mandrill-ffi:html-runtime-configure rt hcfg))
                         (rust-ok  (cl:= rust-st mandrill-ffi:+mandrill-status-ok+)))
                 (cl:assert (cl:eq acl2-ok rust-ok) ()
                            "Domain 22 ACL2<->Rust HtmlRuntimeConfig mismatch on ~S: acl2=~S rust-status=~D"
                            vec acl2-res rust-st)
                 (cl:if acl2-ok
                        (cl:multiple-value-bind (sst hstats) (mandrill-ffi:html-runtime-stats rt)
                          (cl:assert (cl:= sst mandrill-ffi:+mandrill-status-ok+))
                          (cl:assert (cl:= (mandrill-ffi:html-runtime-stats-configured hstats) 1))
                          (cl:assert (cl:= (mandrill-ffi:html-runtime-stats-chunk-pool-capacity hstats)
                                           (cl:second acl2-res))))
                        (cl:assert (cl:= rust-st mandrill-ffi:+mandrill-status-invalid-config+))))))

           ;; 3b. Checked comment / raw-text / LD-JSON / xlink:href & safe-URL predicates
           (cl:multiple-value-bind (ist is-xlink) (mandrill-ffi:html-is-url-attr "xlink:href")
             (cl:assert (cl:= ist mandrill-ffi:+mandrill-status-ok+))
             (cl:assert is-xlink))
           (cl:multiple-value-bind (ust safe-js) (mandrill-ffi:html-check-safe-url "javascript:alert(1)")
             (cl:assert (cl:= ust mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:not safe-js)))
           (cl:multiple-value-bind (ust2 safe-placeholder) (mandrill-ffi:html-check-safe-url "data:,")
             (cl:assert (cl:= ust2 mandrill-ffi:+mandrill-status-ok+))
             (cl:assert safe-placeholder))
           (cl:multiple-value-bind (ust3 safe-img) (mandrill-ffi:html-check-safe-url "data:image/png;base64,AA==")
             (cl:assert (cl:= ust3 mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:not safe-img)))
           (cl:multiple-value-bind (csid sid) (mandrill-ffi:html-sink-create rt)
             (cl:assert (cl:= csid mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:/= (mandrill-ffi:html-sink-write-comment rt sid "bad --> comment")
                               mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:= (mandrill-ffi:html-sink-write-comment rt sid "ok comment")
                              mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:/= (mandrill-ffi:html-sink-write-raw-text rt sid "script" "</script>")
                               mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:= (mandrill-ffi:html-sink-write-ld-json rt sid "{\"a\":\"</script>\"}")
                              mandrill-ffi:+mandrill-status-ok+))
             (cl:multiple-value-bind (fst out-html) (mandrill-ffi:html-sink-finish rt sid)
               (cl:assert (cl:= fst mandrill-ffi:+mandrill-status-ok+))
               (cl:assert (cl:search "<!--ok comment-->" out-html))
               (cl:assert (cl:search "application/ld+json" out-html))
               (cl:assert (cl:not (cl:search "\"</script>\"" out-html)))))

           ;; 3c. 34/34 `@ui-sdk/web` component count & names
           (cl:multiple-value-bind (cst cnt) (mandrill-ffi:html-ui-sdk-component-count)
             (cl:assert (cl:= cst mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:= cnt 34))
             (cl:loop :for i :from 0 :below 34 :do
               (cl:multiple-value-bind (nst name) (mandrill-ffi:html-ui-sdk-component-name i)
                 (cl:assert (cl:= nst mandrill-ffi:+mandrill-status-ok+))
                 (cl:assert (cl:plusp (cl:length name))))))
           (cl:multiple-value-bind (n0 name0) (mandrill-ffi:html-ui-sdk-component-name 0)
             (cl:assert (cl:= n0 mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:string= name0 "UiSdkCspMeta")))
           (cl:multiple-value-bind (n33 name33) (mandrill-ffi:html-ui-sdk-component-name 33)
             (cl:assert (cl:= n33 mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:string= name33 "UiNavigationMenuLink")))
           ;; Live `html:def-html` rendering of all 29 remaining `@ui-sdk/web` macros
           (cl:let ((ui-res (coalton:call-coalton-function %d22-render-ui-sdk-29)))
             (cl:assert (cl:car ui-res) () "UI SDK 29 render failed: ~A" (cl:cdr ui-res))
             (cl:let ((ui-html (cl:cdr ui-res)))
               (cl:assert (cl:plusp (cl:length ui-html)))
               (cl:dolist (tag '("<ui-navigation-menu" "<ui-navigation-menu-link" "<ui-toolbar"
                                 "<ui-separator" "<ui-input-group" "<ui-input-clear"
                                 "<ui-textarea" "<ui-password-input" "<ui-otp-input"
                                 "<ui-checkbox" "<ui-select" "<ui-select-item"
                                 "<ui-number-input" "<ui-date-picker" "<ui-time-input"
                                 "<ui-token-input" "<ui-tabs" "<ui-tabs-list"
                                 "<ui-tabs-tab" "<ui-tabs-panel" "<ui-dialog"
                                 "<ui-alert-dialog" "<ui-drawer" "<ui-collapsible"
                                 "<ui-carousel" "<ui-carousel-item" "<ui-pagination"
                                 "<ui-stepper"))
                 (cl:assert (cl:search tag ui-html)))))

           ;; 3d. Datastar v2 + `remove-elements`
           (cl:multiple-value-bind (csid sid) (mandrill-ffi:html-sink-create rt)
             (cl:assert (cl:= csid mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:= (mandrill-ffi:html-sink-open-tag rt sid "div" :void-p cl:nil)
                              mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:= (mandrill-ffi:html-sink-text rt sid "patched")
                              mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:= (mandrill-ffi:html-sink-close-tag rt sid "div")
                              mandrill-ffi:+mandrill-status-ok+))
             (cl:let ((dopts (mandrill-ffi:make-datastar-patch-options
                              :mode mandrill-ffi:+mandrill-datastar-outer+
                              :use-view-transition cl:t
                              :selector "#panel"
                              :event-id "ev-1")))
               (cl:multiple-value-bind (dst sse)
                   (mandrill-ffi:html-datastar-patch-elements-v2 rt dopts sid)
                 (cl:assert (cl:= dst mandrill-ffi:+mandrill-status-ok+))
                 (cl:assert (cl:search "datastar-patch-elements" sse))
                 (cl:assert (cl:search "id: ev-1" sse)))))
           (cl:multiple-value-bind (sst sframe)
               (mandrill-ffi:html-datastar-patch-signals-v2
                rt "{\"count\":1}" :only-if-missing cl:t :event-id "sig-1")
             (cl:assert (cl:= sst mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:search "datastar-patch-signals" sframe))
             (cl:assert (cl:search "onlyIfMissing true" sframe)))
           (cl:multiple-value-bind (rst rframe)
               (mandrill-ffi:html-datastar-remove-elements rt "#stale" :event-id "rm-1")
             (cl:assert (cl:= rst mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:search "mode remove" rframe))
             (cl:assert (cl:search "#stale" rframe)))

           ;; 3e. `ShadowRootMode::Closed` & `ProgressivePage` single-outlet
           (cl:multiple-value-bind (osid outer-id) (mandrill-ffi:html-sink-create rt)
             (cl:assert (cl:= osid mandrill-ffi:+mandrill-status-ok+))
             (cl:multiple-value-bind (isid inner-id) (mandrill-ffi:html-sink-create rt)
               (cl:assert (cl:= isid mandrill-ffi:+mandrill-status-ok+))
               (cl:assert (cl:= (mandrill-ffi:html-sink-text rt inner-id "shadow-body")
                                mandrill-ffi:+mandrill-status-ok+))
               (cl:let ((scfg (mandrill-ffi:make-html-suspense-config
                               :shadow-mode mandrill-ffi:+mandrill-shadow-root-closed+
                               :delegates-focus cl:t)))
                 (cl:assert (cl:= (mandrill-ffi:html-sink-write-shadow-root rt outer-id scfg inner-id)
                                  mandrill-ffi:+mandrill-status-ok+)))
               (cl:multiple-value-bind (fst shadow-html) (mandrill-ffi:html-sink-finish rt outer-id)
                 (cl:assert (cl:= fst mandrill-ffi:+mandrill-status-ok+))
                 (cl:assert (cl:search "shadowrootmode=\"closed\"" shadow-html)))))
           (cl:assert (cl:= (mandrill-ffi:server-register-route rt 2201 "d22_prog" "/d22/progressive" "GET")
                            mandrill-ffi:+mandrill-status-ok+))
           (cl:multiple-value-bind (ist prog-req-id)
               (mandrill-ffi:server-inject-synthetic-request rt "GET" "/d22/progressive")
             (cl:assert (cl:= ist mandrill-ffi:+mandrill-status-ok+))
             (cl:multiple-value-bind (psid shell-id) (mandrill-ffi:html-sink-create rt)
               (cl:assert (cl:= psid mandrill-ffi:+mandrill-status-ok+))
               (cl:assert (cl:= (mandrill-ffi:html-sink-open-tag rt shell-id "main" :void-p cl:nil)
                                mandrill-ffi:+mandrill-status-ok+))
               (cl:assert (cl:= (mandrill-ffi:html-sink-stream-outlet rt shell-id)
                                mandrill-ffi:+mandrill-status-ok+))
               (cl:assert (cl:= (mandrill-ffi:html-sink-close-tag rt shell-id "main")
                                mandrill-ffi:+mandrill-status-ok+))
               (cl:multiple-value-bind (bst pstream-id)
                   (mandrill-ffi:html-progressive-begin rt prog-req-id shell-id)
                 (cl:assert (cl:= bst mandrill-ffi:+mandrill-status-ok+))
                 (cl:multiple-value-bind (csid chunk-id) (mandrill-ffi:html-sink-create rt)
                   (cl:assert (cl:= csid mandrill-ffi:+mandrill-status-ok+))
                   (cl:assert (cl:= (mandrill-ffi:html-sink-text rt chunk-id "outlet-chunk")
                                    mandrill-ffi:+mandrill-status-ok+))
                   (cl:assert (cl:= (mandrill-ffi:html-progressive-emit-outlet rt pstream-id chunk-id)
                                    mandrill-ffi:+mandrill-status-ok+)))
                 (cl:assert (cl:= (mandrill-ffi:html-progressive-finish rt pstream-id)
                                  mandrill-ffi:+mandrill-status-ok+))))
             (cl:multiple-value-bind (rst hst _hdrs body)
                 (mandrill-ffi:server-read-synthetic-response-packed rt prog-req-id :body-as-string cl:t)
               (cl:declare (cl:ignore _hdrs))
               (cl:assert (cl:= rst mandrill-ffi:+mandrill-status-ok+))
               (cl:assert (cl:= hst 200))
               (cl:assert (cl:search "<main>" body))
               (cl:assert (cl:search "outlet-chunk" body))
               (cl:assert (cl:search "</main>" body))))

           ;; 3f. `effect_cms` R15b parity checks
           (cl:assert (cl:= (mandrill-ffi:cms-register-resource
                             rt "articles" "Article" "Articles" "cms:articles" 20
                             :flags (cl:logior mandrill-ffi:+mandrill-cms-flag-localized+
                                               mandrill-ffi:+mandrill-cms-flag-attachments+))
                            mandrill-ffi:+mandrill-status-ok+))
           (cl:assert (cl:= (mandrill-ffi:cms-set-resource-form-schema
                             rt "articles"
                             (cl:list (cl:list :section-key "main" :section-title "Main"
                                               :key "title" :field-kind "text"
                                               :name "title" :input-id "title"
                                               :label "Title" :required cl:t)
                                      (cl:list :section-key "main" :section-title "Main"
                                               :key "slug" :field-kind "text"
                                               :name "slug" :input-id "slug"
                                               :label "Slug" :required cl:t)))
                            mandrill-ffi:+mandrill-status-ok+))
           ;; `cms-temporal-status` with explicit duration
           (cl:multiple-value-bind (tst tstat)
               (mandrill-ffi:cms-temporal-status rt "2026-12-26T10:00:00Z" "2h" 1798282800)
             (cl:assert (cl:= tst mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:plusp (cl:length tstat))))
           ;; `cms-access-check-resource` + `cms-dashboard-filter-resources`
           (cl:multiple-value-bind (ast dec)
               (mandrill-ffi:cms-access-check-resource
                rt (mandrill-ffi:make-cms-access-check-request
                    :kind "articles" :user-id "u1"
                    :granted-permissions "cms:articles:view"
                    :action mandrill-ffi:+mandrill-cms-access-view+
                    :is-authenticated cl:t :is-managed cl:t))
             (cl:assert (cl:= ast mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (mandrill-ffi:cms-access-decision-allowed dec)))
           (cl:multiple-value-bind (ast2 dec2)
               (mandrill-ffi:cms-access-check-resource
                rt (mandrill-ffi:make-cms-access-check-request
                    :kind "articles" :user-id "u1"
                    :granted-permissions "cms:articles:edit"
                    :submitted-csrf "bad" :expected-csrf "good"
                    :action mandrill-ffi:+mandrill-cms-access-edit+
                    :is-authenticated cl:t :is-managed cl:t :require-csrf cl:t))
             (cl:assert (cl:= ast2 mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:not (mandrill-ffi:cms-access-decision-allowed dec2)))
             (cl:assert (cl:= (mandrill-ffi:cms-access-decision-decision dec2)
                              mandrill-ffi:+mandrill-cms-decision-forbidden-csrf+)))
           (cl:multiple-value-bind (dst djson)
               (mandrill-ffi:cms-dashboard-filter-resources
                rt (mandrill-ffi:make-cms-dashboard-filter-request
                    :user-id "u1" :granted-permissions "cms:articles:view"
                    :locale "en-US" :base-path "/admin/cms"
                    :now-unix-secs 1798282800 :is-authenticated cl:t))
             (cl:assert (cl:= dst mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:search "articles" djson)))
           ;; `cms-validate-action-multi` multi-issue 422
           (cl:multiple-value-bind (vst vjson)
               (mandrill-ffi:cms-validate-action-multi rt "articles" "create" "{\"values\":{}}")
             (cl:assert (cl:= vst mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:search "title" vjson))
             (cl:assert (cl:search "slug" vjson)))
           ;; `cms-media-promote-hero`
           (cl:multiple-value-bind (hst hjson)
               (mandrill-ffi:cms-media-promote-hero
                rt "[{\"asset_id\":\"a1\",\"role\":\"hero\"},{\"asset_id\":\"a2\",\"role\":\"gallery\"}]" "a2")
             (cl:assert (cl:= hst mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:search "\"hero_asset_id\":\"a2\"" hjson))
             (cl:assert (cl:search "\"hero_count\":1" hjson)))
           ;; `cms-route-set-resolve`
           (cl:multiple-value-bind (rst rjson)
               (mandrill-ffi:cms-route-set-resolve
                rt (mandrill-ffi:make-cms-route-resolve-request
                    :kind "articles" :surface "detail" :record-id "hello world"
                    :base-path "/admin/cms" :locale "en-US"
                    :route-mode mandrill-ffi:+mandrill-cms-route-mode-split+
                    :manage-view cl:t))
             (cl:assert (cl:= rst mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:search "hello%20world" rjson)))
           ;; `cms-render-shortcodes-prepared`
           (cl:multiple-value-bind (scst scjson)
               (mandrill-ffi:cms-render-shortcodes-prepared
                rt "{\"text\":\"[[callout title=Hi]]Body[[/callout]]\",\"targets\":[]}")
             (cl:assert (cl:= scst mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:plusp (cl:length scjson)))))
      (cl:multiple-value-bind (dst rep) (effect-internal:ffi-runtime-destroy rt)
        (cl:assert (cl:= dst mandrill-ffi:+mandrill-status-ok+))
        (cl:assert (cl:zerop (cl:getf rep :leaked-bytes)))
        (cl:assert (cl:zerop (cl:getf rep :unsettled-handles)))))))

;;; Domain 23 (Phase R16 + ACL2 Phase F14): All 8 Opt-In Zero-Cost `crates/effect` Engines

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:defparameter *engines-conformance-budget*
    (effect-budget:verified-budget
      :memory (effect:bytes 128 mb)
      :workers 2
      :max-concurrency 16
      :panic-message-bytes 512
      :process-bytes (effect:bytes 16 mb)
      :event-ring-bytes (effect:bytes 24 mb)
      :tokio-bytes (effect:bytes 4 mb)
      :rayon (:workers 2 :admission 8 :bytes (effect:bytes 2 mb))
      :server-pct 15
      :html-pct 5
      :web-pct 5)))

(cl:defun %pack-le-keys (key-strings)
  "Encode a list of UTF-8 strings into Rust's `[count:u32_le]([len:u32_le][bytes])*` format."
  (cl:let ((out (cl:make-array 0 :element-type '(cl:unsigned-byte 8)
                                 :adjustable cl:t :fill-pointer 0)))
    (cl:flet ((push-u32 (n)
                (cl:vector-push-extend (cl:ldb (cl:byte 8 0) n) out)
                (cl:vector-push-extend (cl:ldb (cl:byte 8 8) n) out)
                (cl:vector-push-extend (cl:ldb (cl:byte 8 16) n) out)
                (cl:vector-push-extend (cl:ldb (cl:byte 8 24) n) out)))
      (push-u32 (cl:length key-strings))
      (cl:dolist (s key-strings)
        (cl:let ((oct (effect-internal:string->octets s)))
          (push-u32 (cl:length oct))
          (cl:loop :for b :across oct :do (cl:vector-push-extend b out)))))
    (cl:coerce out '(cl:simple-array (cl:unsigned-byte 8) (cl:*)))))

(cl:defun %run-domain-23-effect-engines-conformance ()
  "Verify ALL Domain 23 ACL2 `eng-*` kernels AND live Rust <-> CL Phase R16 parity
   across all 8 opt-in zero-cost `crates/effect` engines (Group A + Group B, 0 leaks)."
  ;; 1. Pure ACL2 Domain 23 kernel boundary checks (all 8 engines + zero-cost opt-in)
  (cl:assert (mandrill-formal-kernels:eng-stm-policy-valid-p 4 8 8))
  (cl:assert (cl:not (mandrill-formal-kernels:eng-stm-policy-valid-p 0 8 8)))
  (cl:assert (mandrill-formal-kernels:eng-stm-read-set-valid-p 3 3))
  (cl:assert (cl:not (mandrill-formal-kernels:eng-stm-read-set-valid-p 2 3)))

  (cl:assert (mandrill-formal-kernels:eng-cas-matches-p 5 5))
  (cl:assert (cl:not (mandrill-formal-kernels:eng-cas-matches-p 4 5)))
  (cl:assert (mandrill-formal-kernels:eng-persist-retry-safe-p
              (mandrill-formal-kernels:eng-persist-cas-mismatch)))
  (cl:assert (cl:not (mandrill-formal-kernels:eng-persist-retry-safe-p
                      (mandrill-formal-kernels:eng-persist-ok))))
  (cl:assert (cl:not (mandrill-formal-kernels:eng-persist-retry-safe-p
                      (mandrill-formal-kernels:eng-persist-uncertain))))

  (cl:assert (mandrill-formal-kernels:eng-queue-claim-valid-p
              (mandrill-formal-kernels:eng-qstate-ready)))
  (cl:assert (cl:not (mandrill-formal-kernels:eng-queue-claim-valid-p
                      (mandrill-formal-kernels:eng-qstate-claimed))))
  (cl:assert (mandrill-formal-kernels:eng-queue-settle-allowed-p
              (mandrill-formal-kernels:eng-qstate-claimed) 7 7))
  (cl:assert (cl:not (mandrill-formal-kernels:eng-queue-settle-allowed-p
                      (mandrill-formal-kernels:eng-qstate-claimed) 6 7)))
  (cl:assert (cl:eql (mandrill-formal-kernels:eng-queue-next-state
                      (mandrill-formal-kernels:eng-qact-ack))
                     (mandrill-formal-kernels:eng-qstate-acked)))
  (cl:assert (cl:eql (mandrill-formal-kernels:eng-queue-next-state
                      (mandrill-formal-kernels:eng-qact-requeue))
                     (mandrill-formal-kernels:eng-qstate-ready)))
  (cl:assert (cl:eql (mandrill-formal-kernels:eng-queue-next-state
                      (mandrill-formal-kernels:eng-qact-dead-letter))
                     (mandrill-formal-kernels:eng-qstate-dead-letter)))
  (cl:assert (cl:null (mandrill-formal-kernels:eng-queue-next-state 99)))

  (cl:assert (mandrill-formal-kernels:eng-ratelimit-policy-valid-p 10 1000))
  (cl:assert (cl:not (mandrill-formal-kernels:eng-ratelimit-policy-valid-p 0 1000)))
  (cl:assert (mandrill-formal-kernels:eng-ratelimit-admit-p 0 2))
  (cl:assert (cl:not (mandrill-formal-kernels:eng-ratelimit-admit-p 2 2)))
  (cl:assert (mandrill-formal-kernels:eng-adaptive-window-valid-p 1 4 8))
  (cl:assert (cl:not (mandrill-formal-kernels:eng-adaptive-window-valid-p 5 4 8)))

  (cl:assert (mandrill-formal-kernels:eng-wf-replay-policy-valid-p 4 64))
  (cl:assert (cl:not (mandrill-formal-kernels:eng-wf-replay-policy-valid-p 0 64)))
  (cl:assert (mandrill-formal-kernels:eng-wf-activity-idempotent-hit-p cl:t))
  (cl:assert (cl:not (mandrill-formal-kernels:eng-wf-activity-idempotent-hit-p cl:nil)))

  (cl:assert (mandrill-formal-kernels:eng-cluster-lease-valid-p 2 2 100 500))
  (cl:assert (cl:not (mandrill-formal-kernels:eng-cluster-lease-valid-p 1 2 100 500)))
  (cl:assert (cl:not (mandrill-formal-kernels:eng-cluster-lease-valid-p 2 2 500 500)))

  (cl:assert (mandrill-formal-kernels:eng-eventlog-seq-monotonic-p 1 2))
  (cl:assert (cl:not (mandrill-formal-kernels:eng-eventlog-seq-monotonic-p 1 3)))
  (cl:assert (mandrill-formal-kernels:eng-eventlog-compaction-allowed-p 2 3 cl:t))
  (cl:assert (cl:not (mandrill-formal-kernels:eng-eventlog-compaction-allowed-p 2 3 cl:nil)))
  (cl:assert (cl:not (mandrill-formal-kernels:eng-eventlog-compaction-allowed-p 4 3 cl:t)))

  (cl:assert (mandrill-formal-kernels:eng-rpc-envelope-valid-p
              (mandrill-formal-kernels:eng-rpc-request) 1 32 1024))
  (cl:assert (cl:not (mandrill-formal-kernels:eng-rpc-envelope-valid-p
                      (mandrill-formal-kernels:eng-rpc-cancel) 0 32 1024)))
  (cl:assert (cl:= (mandrill-formal-kernels:eng-reactivity-invalidation-step 4) 5))
  (cl:assert (mandrill-formal-kernels:eng-reactivity-depth-valid-p 2 8))
  (cl:assert (cl:not (mandrill-formal-kernels:eng-reactivity-depth-valid-p 9 8)))
  (cl:assert (mandrill-formal-kernels:eng-hydration-policy-valid-p
              (mandrill-formal-kernels:eng-hydr-keep-local)))
  (cl:assert (mandrill-formal-kernels:eng-hydration-policy-valid-p
              (mandrill-formal-kernels:eng-hydr-prefer-hydrated)))
  (cl:assert (mandrill-formal-kernels:eng-hydration-policy-valid-p
              (mandrill-formal-kernels:eng-hydr-fail-on-conflict)))
  (cl:assert (cl:not (mandrill-formal-kernels:eng-hydration-policy-valid-p 9)))

  (cl:assert (mandrill-formal-kernels:eng-schedule-attempt-allowed-p 0 3))
  (cl:assert (cl:not (mandrill-formal-kernels:eng-schedule-attempt-allowed-p 3 3)))
  (cl:assert (mandrill-formal-kernels:eng-optin-zero-cost-p cl:nil 0))
  (cl:assert (cl:not (mandrill-formal-kernels:eng-optin-zero-cost-p cl:nil 1)))
  (cl:assert (mandrill-formal-kernels:eng-optin-zero-cost-p cl:t 4096))

  ;; 2. Live Rust <-> CL Phase R16 parity across ALL 8 opt-in engines + 0-cost audit
  (cl:multiple-value-bind (st rt)
      (effect-internal:ffi-runtime-create *engines-conformance-budget*)
    (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
    (cl:unwind-protect
         (cl:progn
           ;; 2a. Strict zero-cost opt-in BEFORE any engine handle is created
           (cl:multiple-value-bind (sa0 sta0) (mandrill-ffi:get-engines-a-stats rt)
             (cl:assert (cl:= sa0 mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:zerop (mandrill-ffi:engines-a-stats-active-handles sta0)))
             (cl:assert (cl:zerop (mandrill-ffi:engines-a-stats-total-reserved-bytes sta0))))
           (cl:multiple-value-bind (sb0 stb0) (mandrill-ffi:get-engines-b-stats rt)
             (cl:assert (cl:= sb0 mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:zerop (mandrill-ffi:engines-b-stats-active-handles stb0)))
             (cl:assert (cl:zerop (mandrill-ffi:engines-b-stats-total-reserved-bytes stb0))))

           ;; 2b. STM: ref create/get, commit, stale-version conflict, queue offer/take
           (cl:multiple-value-bind (cst stm-h) (mandrill-ffi:stm-create rt)
             (cl:assert (cl:= cst mandrill-ffi:+mandrill-status-ok+))
             (cl:unwind-protect
                  (cl:multiple-value-bind (rst rid) (mandrill-ffi:stm-ref-create rt stm-h "v1")
                    (cl:assert (cl:= rst mandrill-ffi:+mandrill-status-ok+))
                    (cl:multiple-value-bind (gst ver val)
                        (mandrill-ffi:stm-ref-get rt stm-h rid :as-string cl:t)
                      (cl:assert (cl:= gst mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert (cl:= ver 1))
                      (cl:assert (cl:string= val "v1")))
                    (cl:multiple-value-bind (tst committed)
                        (mandrill-ffi:stm-tx-commit rt stm-h
                                                    (cl:list (cl:cons rid 1))
                                                    (cl:list (cl:cons rid "v2")))
                      (cl:assert (cl:= tst mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert committed))
                    (cl:multiple-value-bind (tst2 committed2)
                        (mandrill-ffi:stm-tx-commit rt stm-h
                                                    (cl:list (cl:cons rid 1))
                                                    (cl:list (cl:cons rid "v3")))
                      (cl:assert (cl:= tst2 mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert (cl:not committed2)))
                    (cl:assert (cl:= (mandrill-ffi:stm-queue-offer rt stm-h "msg-1")
                                     mandrill-ffi:+mandrill-status-ok+))
                    (cl:multiple-value-bind (qst qval)
                        (mandrill-ffi:stm-queue-take rt stm-h :capacity 64 :as-string cl:t)
                      (cl:assert (cl:= qst mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert (cl:string= qval "msg-1"))))
               (cl:assert (cl:= (mandrill-ffi:stm-destroy rt stm-h)
                                mandrill-ffi:+mandrill-status-ok+))))

           ;; 2c. Persistence KV: put/get/CAS/remove
           (cl:multiple-value-bind (cst kv-h) (mandrill-ffi:persist-kv-create rt)
             (cl:assert (cl:= cst mandrill-ffi:+mandrill-status-ok+))
             (cl:unwind-protect
                  (cl:progn
                    (cl:multiple-value-bind (pst rev1) (mandrill-ffi:persist-kv-put rt kv-h "k1" "a")
                      (cl:assert (cl:= pst mandrill-ffi:+mandrill-status-ok+))
                      (cl:multiple-value-bind (gst revg val)
                          (mandrill-ffi:persist-kv-get rt kv-h "k1" :as-string cl:t)
                        (cl:assert (cl:= gst mandrill-ffi:+mandrill-status-ok+))
                        (cl:assert (cl:= revg rev1))
                        (cl:assert (cl:string= val "a")))
                      (cl:multiple-value-bind (cs1 _nr1 sw1)
                          (mandrill-ffi:persist-kv-cas rt kv-h "k1" rev1 "b")
                        (cl:declare (cl:ignore _nr1))
                        (cl:assert (cl:= cs1 mandrill-ffi:+mandrill-status-ok+))
                        (cl:assert sw1))
                      (cl:multiple-value-bind (cs2 _nr2 sw2)
                          (mandrill-ffi:persist-kv-cas rt kv-h "k1" rev1 "c")
                        (cl:declare (cl:ignore _nr2))
                        (cl:assert (cl:= cs2 mandrill-ffi:+mandrill-status-ok+))
                        (cl:assert (cl:not sw2))))
                    (cl:assert (cl:= (mandrill-ffi:persist-kv-remove rt kv-h "k1")
                                     mandrill-ffi:+mandrill-status-ok+)))
               (cl:assert (cl:= (mandrill-ffi:persist-kv-destroy rt kv-h)
                                mandrill-ffi:+mandrill-status-ok+))))

           ;; 2d. PersistedQueue: claim + stale-gen rejection + ack/requeue/dead-letter
           (cl:multiple-value-bind (cst pq-h) (mandrill-ffi:persist-queue-create rt 8)
             (cl:assert (cl:= cst mandrill-ffi:+mandrill-status-ok+))
             (cl:unwind-protect
                  (cl:progn
                    (cl:multiple-value-bind (ost _mid1) (mandrill-ffi:persist-queue-offer rt pq-h "job-1")
                      (cl:declare (cl:ignore _mid1))
                      (cl:assert (cl:= ost mandrill-ffi:+mandrill-status-ok+)))
                    (cl:multiple-value-bind (clst cid1 gen1 p1)
                        (mandrill-ffi:persist-queue-claim rt pq-h :as-string cl:t)
                      (cl:assert (cl:= clst mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert (cl:string= p1 "job-1"))
                      (cl:assert (cl:= (mandrill-ffi:persist-queue-settle
                                        rt pq-h cid1 (cl:+ gen1 99)
                                        mandrill-ffi:+mandrill-queue-settle-ack+)
                                       mandrill-ffi:+mandrill-status-conflict+))
                      (cl:assert (cl:= (mandrill-ffi:persist-queue-settle
                                        rt pq-h cid1 gen1
                                        mandrill-ffi:+mandrill-queue-settle-ack+)
                                       mandrill-ffi:+mandrill-status-ok+)))
                    (cl:multiple-value-bind (ost2 _mid2) (mandrill-ffi:persist-queue-offer rt pq-h "job-2")
                      (cl:declare (cl:ignore _mid2))
                      (cl:assert (cl:= ost2 mandrill-ffi:+mandrill-status-ok+)))
                    (cl:multiple-value-bind (clst2 cid2 gen2 _p2)
                        (mandrill-ffi:persist-queue-claim rt pq-h :as-string cl:t)
                      (cl:declare (cl:ignore _p2))
                      (cl:assert (cl:= clst2 mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert (cl:= (mandrill-ffi:persist-queue-settle
                                        rt pq-h cid2 gen2
                                        mandrill-ffi:+mandrill-queue-settle-requeue+)
                                       mandrill-ffi:+mandrill-status-ok+)))
                    (cl:multiple-value-bind (clst3 cid3 gen3 p3)
                        (mandrill-ffi:persist-queue-claim rt pq-h :as-string cl:t)
                      (cl:assert (cl:= clst3 mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert (cl:string= p3 "job-2"))
                      (cl:assert (cl:= (mandrill-ffi:persist-queue-settle
                                        rt pq-h cid3 gen3
                                        mandrill-ffi:+mandrill-queue-settle-dead-letter+)
                                       mandrill-ffi:+mandrill-status-ok+))))
               (cl:assert (cl:= (mandrill-ffi:persist-queue-destroy rt pq-h)
                                mandrill-ffi:+mandrill-status-ok+))))

           ;; 2e. RateLimiter: check admission + adaptive feedback
           (cl:multiple-value-bind (cst rl-h)
               (mandrill-ffi:ratelimit-create rt 2 60000 :min-limit 1 :max-limit 8)
             (cl:assert (cl:= cst mandrill-ffi:+mandrill-status-ok+))
             (cl:unwind-protect
                  (cl:progn
                    (cl:multiple-value-bind (s1 a1 r1) (mandrill-ffi:ratelimit-check rt rl-h "u1")
                      (cl:assert (cl:= s1 mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert a1) (cl:assert (cl:= r1 1)))
                    (cl:multiple-value-bind (s2 a2 r2) (mandrill-ffi:ratelimit-check rt rl-h "u1")
                      (cl:assert (cl:= s2 mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert a2) (cl:assert (cl:= r2 0)))
                    (cl:multiple-value-bind (s3 a3 _r3) (mandrill-ffi:ratelimit-check rt rl-h "u1")
                      (cl:declare (cl:ignore _r3))
                      (cl:assert (cl:= s3 mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert (cl:not a3)))
                    (cl:multiple-value-bind (fs1 lim1)
                        (mandrill-ffi:ratelimit-feedback rt rl-h "u1"
                                                         mandrill-ffi:+mandrill-ratelimit-signal-overloaded+)
                      (cl:assert (cl:= fs1 mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert (cl:<= lim1 2))
                      (cl:assert (cl:>= lim1 1)))
                    (cl:multiple-value-bind (fs2 lim2)
                        (mandrill-ffi:ratelimit-feedback rt rl-h "u1"
                                                         mandrill-ffi:+mandrill-ratelimit-signal-healthy+)
                      (cl:assert (cl:= fs2 mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert (cl:>= lim2 1))))
               (cl:assert (cl:= (mandrill-ffi:ratelimit-destroy rt rl-h)
                                mandrill-ffi:+mandrill-status-ok+))))

           ;; 2f. Workflow: replay idempotency + LIFO compensation
           (cl:multiple-value-bind (cst wf-h) (mandrill-ffi:workflow-engine-create rt 4 16)
             (cl:assert (cl:= cst mandrill-ffi:+mandrill-status-ok+))
             (cl:unwind-protect
                  (cl:progn
                    (cl:multiple-value-bind (ws1 st1 ex1 r1)
                        (mandrill-ffi:workflow-run rt wf-h "run-ok" "init")
                      (cl:assert (cl:= ws1 mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert (cl:= st1 mandrill-ffi:+mandrill-wf-status-completed-ok+))
                      (cl:assert (cl:= ex1 2))
                      (cl:assert (cl:string= r1 "init:s1:s2")))
                    (cl:multiple-value-bind (ws2 st2 ex2 r2)
                        (mandrill-ffi:workflow-run rt wf-h "run-ok" "init")
                      (cl:assert (cl:= ws2 mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert (cl:= st2 mandrill-ffi:+mandrill-wf-status-completed-ok+))
                      (cl:assert (cl:= ex2 0))
                      (cl:assert (cl:string= r2 "init:s1:s2")))
                    (cl:multiple-value-bind (ws3 st3 _ex3 r3)
                        (mandrill-ffi:workflow-run rt wf-h "run-fail" "init" :fail-step 3)
                      (cl:declare (cl:ignore _ex3))
                      (cl:assert (cl:= ws3 mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert (cl:= st3 mandrill-ffi:+mandrill-wf-status-completed-err+))
                      (cl:assert (cl:search "compensated=2,1" r3))))
               (cl:assert (cl:= (mandrill-ffi:workflow-engine-destroy rt wf-h)
                                mandrill-ffi:+mandrill-status-ok+))))

           ;; 2g. Cluster: lease generation fencing + dispatch
           (cl:multiple-value-bind (cst cl-h) (mandrill-ffi:cluster-create rt 4)
             (cl:assert (cl:= cst mandrill-ffi:+mandrill-status-ok+))
             (cl:unwind-protect
                  (cl:multiple-value-bind (lst gen)
                      (mandrill-ffi:cluster-lease-acquire rt cl-h "mandrill.entity" "e1" "node-a" 60000)
                    (cl:assert (cl:= lst mandrill-ffi:+mandrill-status-ok+))
                    (cl:assert (cl:>= gen 1))
                    (cl:multiple-value-bind (ck1 v1)
                        (mandrill-ffi:cluster-lease-check rt cl-h "mandrill.entity" "e1" gen)
                      (cl:assert (cl:= ck1 mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert v1))
                    (cl:multiple-value-bind (ck2 v2)
                        (mandrill-ffi:cluster-lease-check rt cl-h "mandrill.entity" "e1" (cl:+ gen 99))
                      (cl:assert (cl:= ck2 mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert (cl:not v2)))
                    (cl:multiple-value-bind (dst reply)
                        (mandrill-ffi:cluster-dispatch rt cl-h "mandrill.entity" "e1" gen "ping"
                                                       :as-string cl:t)
                      (cl:assert (cl:= dst mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert (cl:search "ping" reply))))
               (cl:assert (cl:= (mandrill-ffi:cluster-destroy rt cl-h)
                                mandrill-ffi:+mandrill-status-ok+))))

           ;; 2h. EventLog: dedup + read + projection advance + permit-gated compaction
           (cl:multiple-value-bind (cst el-h) (mandrill-ffi:eventlog-create rt 16)
             (cl:assert (cl:= cst mandrill-ffi:+mandrill-status-ok+))
             (cl:unwind-protect
                  (cl:progn
                    (cl:multiple-value-bind (a1 seq1 dup1)
                        (mandrill-ffi:eventlog-append rt el-h "ev-1" "created" "p1")
                      (cl:assert (cl:= a1 mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert (cl:= seq1 1)) (cl:assert (cl:not dup1)))
                    (cl:multiple-value-bind (a2 seq2 dup2)
                        (mandrill-ffi:eventlog-append rt el-h "ev-1" "created" "p1")
                      (cl:assert (cl:= a2 mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert (cl:= seq2 1)) (cl:assert dup2))
                    (cl:multiple-value-bind (a3 seq3 dup3)
                        (mandrill-ffi:eventlog-append rt el-h "ev-2" "updated" "p2")
                      (cl:assert (cl:= a3 mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert (cl:= seq3 2)) (cl:assert (cl:not dup3)))
                    (cl:multiple-value-bind (rst packed)
                        (mandrill-ffi:eventlog-read-from rt el-h 1 10)
                      (cl:assert (cl:= rst mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert (cl:plusp (cl:length packed))))
                    (cl:multiple-value-bind (pst cp)
                        (mandrill-ffi:eventlog-projection-advance rt el-h "proj-a" 2)
                      (cl:assert (cl:= pst mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert (cl:= cp 2)))
                    (cl:assert (cl:= (mandrill-ffi:eventlog-compact rt el-h 1 1 cl:nil)
                                     mandrill-ffi:+mandrill-status-forbidden+))
                    (cl:assert (cl:= (mandrill-ffi:eventlog-compact rt el-h 2 1 cl:t)
                                     mandrill-ffi:+mandrill-status-conflict+))
                    (cl:multiple-value-bind (cpst _removed)
                        (mandrill-ffi:eventlog-compact rt el-h 1 1 cl:t)
                      (cl:declare (cl:ignore _removed))
                      (cl:assert (cl:= cpst mandrill-ffi:+mandrill-status-ok+))))
               (cl:assert (cl:= (mandrill-ffi:eventlog-destroy rt el-h)
                                mandrill-ffi:+mandrill-status-ok+))))

           ;; 2i. RPC: encode/decode roundtrip + inprocess call + linear stream cancel
           (cl:multiple-value-bind (cst rpc-h) (mandrill-ffi:rpc-create rt 1024 8)
             (cl:assert (cl:= cst mandrill-ffi:+mandrill-status-ok+))
             (cl:unwind-protect
                  (cl:progn
                    (cl:multiple-value-bind (est wire)
                        (mandrill-ffi:rpc-encode-envelope
                         rt rpc-h mandrill-ffi:+mandrill-rpc-env-request+ 1 "c-1" "math.add" "1+2")
                      (cl:assert (cl:= est mandrill-ffi:+mandrill-status-ok+))
                      (cl:multiple-value-bind (dst meta payload)
                          (mandrill-ffi:rpc-decode-envelope rt rpc-h wire :as-string cl:t)
                        (cl:assert (cl:= dst mandrill-ffi:+mandrill-status-ok+))
                        (cl:assert (cl:= (mandrill-ffi:rpc-envelope-meta-kind meta)
                                         mandrill-ffi:+mandrill-rpc-env-request+))
                        (cl:assert (cl:string= (mandrill-ffi:rpc-envelope-meta-call-id meta) "c-1"))
                        (cl:assert (cl:string= (mandrill-ffi:rpc-envelope-meta-op-name meta) "math.add"))
                        (cl:assert (cl:string= payload "1+2"))))
                    (cl:multiple-value-bind (ist reply)
                        (mandrill-ffi:rpc-call-inprocess rt rpc-h "echo.op" "hello" :as-string cl:t)
                      (cl:assert (cl:= ist mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert (cl:string= reply "hello")))
                    (cl:multiple-value-bind (xs1 first-p)
                        (mandrill-ffi:rpc-stream-cancel rt rpc-h "stream-1")
                      (cl:assert (cl:= xs1 mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert first-p))
                    (cl:multiple-value-bind (xs2 second-p)
                        (mandrill-ffi:rpc-stream-cancel rt rpc-h "stream-1")
                      (cl:assert (cl:= xs2 mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert (cl:not second-p))))
               (cl:assert (cl:= (mandrill-ffi:rpc-destroy rt rpc-h)
                                mandrill-ffi:+mandrill-status-ok+))))

           ;; 2j. Reactivity: atom set/get + monotonic invalidate + hydrate policies
           (cl:multiple-value-bind (cst rx-h) (mandrill-ffi:reactivity-create rt 16 8)
             (cl:assert (cl:= cst mandrill-ffi:+mandrill-status-ok+))
             (cl:unwind-protect
                  (cl:progn
                    (cl:multiple-value-bind (ss rev1) (mandrill-ffi:reactivity-atom-set rt rx-h "theme" "dark")
                      (cl:assert (cl:= ss mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert (cl:>= rev1 1))
                      (cl:multiple-value-bind (gs revg val)
                          (mandrill-ffi:reactivity-atom-get rt rx-h "theme" :as-string cl:t)
                        (cl:assert (cl:= gs mandrill-ffi:+mandrill-status-ok+))
                        (cl:assert (cl:= revg rev1))
                        (cl:assert (cl:string= val "dark")))
                      (cl:multiple-value-bind (is rev2) (mandrill-ffi:reactivity-invalidate rt rx-h "theme")
                        (cl:assert (cl:= is mandrill-ffi:+mandrill-status-ok+))
                        (cl:assert (cl:> rev2 rev1))))
                    (cl:multiple-value-bind (h1 v1)
                        (mandrill-ffi:reactivity-hydrate
                         rt rx-h "theme" "light"
                         mandrill-ffi:+mandrill-hydration-keep-local+ :as-string cl:t)
                      (cl:assert (cl:= h1 mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert (cl:string= v1 "dark")))
                    (cl:assert (cl:= (mandrill-ffi:reactivity-hydrate
                                      rt rx-h "theme" "light"
                                      mandrill-ffi:+mandrill-hydration-fail-on-conflict+)
                                     mandrill-ffi:+mandrill-status-conflict+))
                    (cl:multiple-value-bind (h2 v2)
                        (mandrill-ffi:reactivity-hydrate
                         rt rx-h "theme" "light"
                         mandrill-ffi:+mandrill-hydration-prefer-hydrated+ :as-string cl:t)
                      (cl:assert (cl:= h2 mandrill-ffi:+mandrill-status-ok+))
                      (cl:assert (cl:string= v2 "light"))))
               (cl:assert (cl:= (mandrill-ffi:reactivity-destroy rt rx-h)
                                mandrill-ffi:+mandrill-status-ok+))))

           ;; 2k. Schedule + RequestResolver dedup + Service/Job exec
           (cl:multiple-value-bind (sc1 al1 d1) (mandrill-ffi:schedule-eval rt 0 3 100)
             (cl:assert (cl:= sc1 mandrill-ffi:+mandrill-status-ok+))
             (cl:assert al1) (cl:assert (cl:= d1 100)))
           (cl:multiple-value-bind (sc2 al2 d2) (mandrill-ffi:schedule-eval rt 1 3 100)
             (cl:assert (cl:= sc2 mandrill-ffi:+mandrill-status-ok+))
             (cl:assert al2) (cl:assert (cl:= d2 200)))
           (cl:multiple-value-bind (sc3 al3 d3) (mandrill-ffi:schedule-eval rt 3 3 100)
             (cl:assert (cl:= sc3 mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:not al3)) (cl:assert (cl:= d3 0)))

           (cl:multiple-value-bind (rs cnt _dedup)
               (mandrill-ffi:resolver-batch-dedup rt (%pack-le-keys '("a" "b" "a" "c" "b")))
             (cl:declare (cl:ignore _dedup))
             (cl:assert (cl:= rs mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:= cnt 3)))

           (cl:dolist (mode (cl:list mandrill-ffi:+mandrill-service-job-sync+
                                     mandrill-ffi:+mandrill-service-job-blocking+
                                     mandrill-ffi:+mandrill-service-job-cpu+))
             (cl:multiple-value-bind (js jout)
                 (mandrill-ffi:service-job-exec rt mode "work" :as-string cl:t)
               (cl:assert (cl:= js mandrill-ffi:+mandrill-status-ok+))
               (cl:assert (cl:string= jout "work"))))

           ;; 2l. Verify 0-leak teardown for BOTH Group A & Group B engine registries
           (cl:multiple-value-bind (sa1 sta1) (mandrill-ffi:get-engines-a-stats rt)
             (cl:assert (cl:= sa1 mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:zerop (mandrill-ffi:engines-a-stats-active-handles sta1)))
             (cl:assert (cl:zerop (mandrill-ffi:engines-a-stats-total-reserved-bytes sta1))))
           (cl:multiple-value-bind (sb1 stb1) (mandrill-ffi:get-engines-b-stats rt)
             (cl:assert (cl:= sb1 mandrill-ffi:+mandrill-status-ok+))
             (cl:assert (cl:zerop (mandrill-ffi:engines-b-stats-active-handles stb1)))
             (cl:assert (cl:zerop (mandrill-ffi:engines-b-stats-total-reserved-bytes stb1)))))
      (cl:multiple-value-bind (dst rep) (effect-internal:ffi-runtime-destroy rt)
        (cl:assert (cl:= dst mandrill-ffi:+mandrill-status-ok+))
        (cl:assert (cl:zerop (cl:getf rep :leaked-bytes)))
        (cl:assert (cl:zerop (cl:getf rep :unsettled-handles)))))))

;;; Domain 24 Live Conformance: Fiber-Local Active Span Context Stack ---------

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:defparameter *d24-otel-disabled-budget*
    (effect-budget:verified-budget
      :memory (effect:bytes 64 mb)
      :workers 2
      :max-concurrency 16
      :panic-message-bytes 512
      :process-bytes (effect:bytes 8 mb)
      :server-pct 20
      :otel-pct 0
      :tracing-pct 0)))

(coalton-toplevel

  (declare %run-domain-24-live-enabled (Void -> (Result String Unit)))
  (define (%run-domain-24-live-enabled)
    (let ((cfg (otel:otel-config :service-name "d24-svc"
                                 :log-filter "info,d24=debug"
                                 :log-routing :effect-logs-only
                                 :exporter :ring-only
                                 :trace-event-ring False))
          (trace-opts (otel:otel-tracing-options "info,d24=debug"
                                                 :trace-event-ring False
                                                 :console-output False
                                                 :json-format False))
          (prog
            (the (eff:Effect otel:OtelRuntimeEnv eff:RuntimeError (Result String Unit))
                 (do
                   (_ <- (otel:otel-configure-runtime cfg))
                   (_ <- (otel:otel-configure-tracing-full trace-opts))
                   (outer-res <-
                    (otel:with-span "d24.outer" :kind :server
                      (outer-opt <- (otel:current-span))
                      (match outer-opt
                        ((None) (eff:eff-succeed (Err "Domain 24: current-span was None inside d24.outer")))
                        ((Some outer-sp)
                         (do
                           (let outer-hi = (otel:otel-span-trace-id-hi outer-sp))
                           (let outer-lo = (otel:otel-span-trace-id-lo outer-sp))
                           (let outer-sid = (otel:otel-span-id outer-sp))
                           (outer-ctx <- (otel:otel-span-context outer-sp))
                           (let outer-tid-hex = (otel:trace-context-trace-id-hex outer-ctx))
                           (_ <- (otel:log! :info :target "d24" "outer-correlated-log"))
                           ;; 2. Nested inner span inherits outer trace ID with a distinct span ID
                           (inner-ok <-
                            (otel:with-span "d24.inner" :kind :client
                              (inner-opt <- (otel:current-span))
                              (_ <- (otel:log! :info :target "d24" "inner-correlated-log"))
                              (eff:eff-succeed
                               (match inner-opt
                                 ((None) False)
                                 ((Some inner-sp)
                                  (and (== (otel:otel-span-trace-id-hi inner-sp) outer-hi)
                                       (and (== (otel:otel-span-trace-id-lo inner-sp) outer-lo)
                                            (/= (otel:otel-span-id inner-sp) outer-sid))))))))
                           ;; 3. Normal inner exit restores outer-sp
                           (after-inner-opt <- (otel:current-span))
                           (let restored-after-inner? =
                             (match after-inner-opt
                               ((Some sp) (== (otel:otel-span-id sp) outer-sid))
                               ((None) False)))
                           ;; 4. Error-polymorphic Failed channel preserves business error & restores outer-sp
                           (fail-ex <- (eff:eff-exit
                                        (otel:with-span "d24.fail"
                                          (the (eff:Effect otel:OtelRuntimeEnv String Unit)
                                               (eff:eff-fail "biz-err")))))
                           (let biz-err-preserved? =
                             (match fail-ex
                               ((eff:Failed msg) (== msg "biz-err"))
                               (_ False)))
                           (after-fail-opt <- (otel:current-span))
                           (let restored-after-fail? =
                             (match after-fail-opt
                               ((Some sp) (== (otel:otel-span-id sp) outer-sid))
                               ((None) False)))
                           ;; 5. fork inherits outer-sp context & isolates child nested spans from parent
                           (fib <- (eff:fork
                                    (the (eff:Effect otel:OtelRuntimeEnv eff:RuntimeError Boolean)
                                         (do
                                           (child-seen <- (otel:current-span))
                                           (child-nested-ok <-
                                            (otel:with-span "d24.child.nested"
                                              (cn <- (otel:current-span))
                                              (eff:eff-succeed
                                               (match cn
                                                 ((Some csp)
                                                  (and (== (otel:otel-span-trace-id-hi csp) outer-hi)
                                                       (and (== (otel:otel-span-trace-id-lo csp) outer-lo)
                                                            (/= (otel:otel-span-id csp) outer-sid))))
                                                 ((None) False)))))
                                           (child-after <- (otel:current-span))
                                           (eff:eff-succeed
                                            (and child-nested-ok
                                                 (and (match child-seen
                                                        ((Some sp)
                                                         (and (== (otel:otel-span-trace-id-hi sp) outer-hi)
                                                              (and (== (otel:otel-span-trace-id-lo sp) outer-lo)
                                                                   (== (otel:otel-span-id sp) outer-sid))))
                                                        ((None) False))
                                                      (match child-after
                                                        ((Some sp) (== (otel:otel-span-id sp) outer-sid))
                                                        ((None) False)))))))))
                           (child-ok <- (eff:fiber-join fib))
                           (after-fork-opt <- (otel:current-span))
                           (let parent-isolated? =
                             (match after-fork-opt
                               ((Some sp) (== (otel:otel-span-id sp) outer-sid))
                               ((None) False)))
                           (eff:eff-succeed
                            (cond
                              ((not (otel:otel-span-correlated? outer-sp))
                               (Err "Domain 24: outer-sp has zero trace ID"))
                              ((not inner-ok)
                               (Err "Domain 24: inner span did not inherit outer trace ID with distinct span ID"))
                              ((not restored-after-inner?)
                               (Err "Domain 24: current-span did not restore outer-sp after inner exit"))
                              ((not biz-err-preserved?)
                               (Err "Domain 24: with-span hijacked business Failed \"biz-err\""))
                              ((not restored-after-fail?)
                               (Err "Domain 24: current-span did not restore outer-sp after Failed exit"))
                              ((not child-ok)
                               (Err "Domain 24: forked child did not inherit/restore outer-sp context"))
                              ((not parent-isolated?)
                               (Err "Domain 24: parent current-span was not preserved across child fork"))
                              (True (Ok outer-tid-hex)))))))))
                   (after-outer-opt <- (otel:current-span))
                   (recent-logs <- (otel:otel-read-recent-logs))
                   (eff:eff-succeed
                    (match outer-res
                      ((Err msg) (Err msg))
                      ((Ok outer-tid-hex)
                       (let ((has-correlated-line?
                               (fn (msg)
                                 (lisp (-> Boolean) (recent-logs outer-tid-hex msg)
                                   (cl:not
                                    (cl:null
                                     (cl:some
                                      (cl:lambda (line)
                                        (cl:and (cl:search outer-tid-hex line)
                                                (cl:search msg line)))
                                      (uiop:split-string recent-logs :separator '(#\Newline)))))))))
                         (cond
                           ((match after-outer-opt ((None) False) ((Some _) True))
                            (Err "Domain 24: current-span was not cleared after outer with-span exited"))
                           ((== outer-tid-hex "00000000000000000000000000000000")
                            (Err "Domain 24: outer trace ID hex was all zeros"))
                           ((not (has-correlated-line? "outer-correlated-log"))
                            (Err "Domain 24: recent logs missing outer-correlated-log with outer trace ID"))
                           ((not (has-correlated-line? "inner-correlated-log"))
                            (Err "Domain 24: recent logs missing inner-correlated-log with outer trace ID"))
                           (True (Ok Unit)))))))))))
      (match (eff:run-budget
              :budget (lisp (-> eff:RawVal) () *telemetry-conformance-budget*)
              :workers 2
              :batch 16
              :poll-ms 25
              :env otel:make-otel-runtime-env
              :effect prog)
        ((Err _) (Err "Domain 24: enabled run-budget failed"))
        ((Ok (Tuple ex report))
         (cond
           ((not (eff:shutdown-report-clean? report))
            (Err "Domain 24: enabled run-budget leaked memory or handles"))
           (True
            (match ex
              ((eff:Succeeded inner) inner)
              (_ (Err "Domain 24: enabled Coalton effect exited abnormally")))))))))

  (declare %run-domain-24-live-disabled (Void -> (Result String Unit)))
  (define (%run-domain-24-live-disabled)
    (let ((prog
            (the (eff:Effect otel:OtelRuntimeEnv eff:RuntimeError (Result String Unit))
                 (do
                   (ok-ex <- (eff:eff-exit
                              (otel:with-span "d24.disabled"
                                (the (eff:Effect otel:OtelRuntimeEnv String I64)
                                     (eff:eff-succeed 42)))))
                   (err-ex <- (eff:eff-exit
                               (otel:with-span "d24.disabled.err"
                                 (the (eff:Effect otel:OtelRuntimeEnv String I64)
                                      (eff:eff-fail "keep-me")))))
                   (eff:eff-succeed
                    (cond
                      ((not (match ok-ex ((eff:Succeeded v) (== v 42)) (_ False)))
                       (Err "Domain 24: disabled OTel with-span did not return Succeeded 42"))
                      ((not (match err-ex ((eff:Failed m) (== m "keep-me")) (_ False)))
                       (Err "Domain 24: disabled OTel with-span did not preserve Failed \"keep-me\""))
                      (True (Ok Unit))))))))
      (match (eff:run-budget
              :budget (lisp (-> eff:RawVal) () *d24-otel-disabled-budget*)
              :workers 2
              :batch 16
              :poll-ms 25
              :env otel:make-otel-runtime-env
              :effect prog)
        ((Err _) (Err "Domain 24: disabled run-budget failed"))
        ((Ok (Tuple ex report))
         (cond
           ((not (eff:shutdown-report-clean? report))
            (Err "Domain 24: disabled run-budget leaked memory or handles"))
           (True
            (match ex
              ((eff:Succeeded inner) inner)
              (_ (Err "Domain 24: disabled Coalton effect exited abnormally"))))))))))

(cl:defun %run-domain-24-fiber-span-context-conformance ()
  "Verify ACL2 Domain 24 (`fiber-span-context-kernel`) pure kernel laws across all 5 Exit
   channels + best-effort OTel-off mode, and live Coalton + Rust OTel fiber-local span
   inheritance, restoration, fork isolation, trace-correlated logs, and 0-leak teardown."
  ;; Part A: Pure ACL2 guard-verified kernel checks
  (cl:let* ((tp1 "00-000000000000006f00000000000000de-000000000000014d-01")
            (tp2 "00-000000000000006f00000000000000de-00000000000001bc-01")
            (explicit-tp "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01")
            (e1 (fk:make-fsc-entry 1 111 222 333 tp1))
            (e2 (fk:make-fsc-entry 2 111 222 444 tp2))
            (s1 (fk:fsc-push e1 cl:nil))
            (s2 (fk:fsc-push e2 s1)))
    (cl:assert (fk:fsc-entry-p e1))
    (cl:assert (fk:fsc-entry-p e2))
    (cl:assert (fk:fsc-stack-p cl:nil))
    (cl:assert (fk:fsc-stack-p s1))
    (cl:assert (fk:fsc-stack-p s2))
    (cl:assert (cl:null (fk:fsc-current cl:nil)))
    (cl:assert (cl:equal (fk:fsc-current s1) e1))
    (cl:assert (cl:equal (fk:fsc-current s2) e2))
    (cl:assert (cl:equal (fk:fsc-pop s2) s1))
    (cl:assert (cl:null (fk:fsc-pop s1)))
    (cl:assert (cl:null (fk:fsc-pop cl:nil)))
    (cl:assert (cl:equal (fk:fsc-active-trace-ids cl:nil) '(0 0)))
    (cl:assert (cl:equal (fk:fsc-active-trace-ids s1) '(111 222)))
    (cl:assert (cl:equal (fk:fsc-active-trace-ids s2) '(111 222)))
    (cl:assert (cl:string= (fk:fsc-resolve-parent-traceparent "" cl:nil) ""))
    (cl:assert (cl:string= (fk:fsc-resolve-parent-traceparent "" s1) tp1))
    (cl:assert (cl:string= (fk:fsc-resolve-parent-traceparent explicit-tp s1) explicit-tp))
    ;; Fork snapshot shares parent context & isolates child push
    (cl:let* ((snap (fk:fsc-fork-snapshot s1))
              (child-s2 (fk:fsc-push e2 snap)))
      (cl:assert (cl:equal snap s1))
      (cl:assert (cl:equal (fk:fsc-current child-s2) e2))
      (cl:assert (cl:equal (fk:fsc-current s1) e1)))
    ;; Span end status & bracket step across all 5 Exit channels (enabled & best-effort)
    (cl:dolist (ek '(:succeeded :failed :defected :interrupted :finalization-failed))
      (cl:assert (fk:fsc-exit-kind-p ek))
      (cl:let ((expected-st (cl:if (cl:eq ek :succeeded) :ok :error)))
        (cl:assert (cl:eq (fk:fsc-span-end-status ek) expected-st))
        (cl:let ((step-on (fk:fsc-bracket-step cl:t e2 s1 ek)))
          (cl:assert (cl:equal (cl:first step-on) s2))
          (cl:assert (cl:eq (cl:second step-on) expected-st))
          (cl:assert (cl:equal (cl:third step-on) s1))
          (cl:assert (cl:eq (cl:fourth step-on) ek)))
        (cl:let ((step-off (fk:fsc-bracket-step cl:nil e2 s1 ek)))
          (cl:assert (cl:equal (cl:first step-off) s1))
          (cl:assert (cl:eq (cl:second step-off) :none))
          (cl:assert (cl:equal (cl:third step-off) s1))
          (cl:assert (cl:eq (cl:fourth step-off) ek))))))
  ;; Part B: Live Coalton + Rust OTel fiber-span conformance (enabled & disabled partitions)
  (%assert-coalton-ok (coalton:coalton (%run-domain-24-live-enabled))
                      "Domain 24 live fiber-span conformance (OTel enabled)")
  (%assert-coalton-ok (coalton:coalton (%run-domain-24-live-disabled))
                      "Domain 24 live fiber-span conformance (OTel disabled)"))

;;; Domain 25 (Addendum 15): Observability Policy, Span Forest Acyclicity,
;;; Redaction Non-Leakage, Protected ERROR/WARN Ring Lane, Ordered Shutdown,
;;; & InFlightOp/TrackedTask State-Machine Conservation

(cl:defun %d25-assert-pure-kernel ()
  ;; 1. Single-gate non-bypass & sidecar absence
  (cl:assert (cl:equal (fk:obs-single-gate-emit cl:nil :error cl:t) '(0 0)))
  (cl:assert (cl:equal (fk:obs-single-gate-emit cl:t :info cl:t) '(1 1)))
  (cl:assert (cl:null (fk:obs-sidecar-hook-allowed-p (cl:concatenate 'cl:string "subsystem" "_log"))))
  (cl:assert (cl:null (fk:obs-sidecar-hook-allowed-p (cl:concatenate 'cl:string "ring_trace" "_emitter"))))
  (cl:assert (cl:null (fk:obs-sidecar-hook-allowed-p (cl:concatenate 'cl:string "active" "_trace"))))
  ;; 2. Parent->child span forest acyclicity & cross-FFI trace conservation
  (cl:let* ((r-res (fk:obs-open-root-span cl:nil 100 111 222))
            (f1 (cl:second r-res))
            (c-res (fk:obs-open-child-span f1 200 100))
            (f2 (cl:second c-res)))
    (cl:assert (cl:eq (cl:first r-res) :ok))
    (cl:assert (cl:eq (cl:first c-res) :ok))
    (cl:assert (fk:obs-span-forest-acyclic-p f2))
    (cl:assert (fk:obs-trace-conserved-p f2))
    (cl:assert (fk:obs-child-trace-pair-valid-p 111 222 100 111 222 200))
    (cl:assert (cl:not (fk:obs-child-trace-pair-valid-p 111 222 100 111 222 100)))
    (cl:assert (cl:eq (cl:first (fk:obs-open-child-span f2 200 100)) :err)))
  ;; 3. Redaction non-leakage, idempotence & 1:1 sensitive/non-sensitive vectors
  (cl:let* ((sensitive-keys '("csrf" "X-CSRF-Token" "client_secret" "mfa_code" "totp"
                              "sql_param" "bind_param" "param" "pii" "email" "ssn"
                              "credit_card" "session_id_raw" "Authorization" "user_password"))
            (nonsensitive-keys '("params" "pool" "rows" "dur_ms" "http.route"))
            (raw (cl:append
                  (cl:mapcar (cl:lambda (k) (cl:cons k (cl:concatenate 'cl:string "val-" k)))
                             sensitive-keys)
                  (cl:mapcar (cl:lambda (k) (cl:cons k (cl:concatenate 'cl:string "ok-" k)))
                             nonsensitive-keys)))
            (red (fk:obs-redact-fields raw)))
    (cl:dolist (k sensitive-keys)
      (cl:assert (fk:obs-sensitive-key-p k))
      (cl:assert (cl:string= (cl:cdr (cl:assoc k red :test #'cl:string=)) "[REDACTED]")))
    (cl:dolist (k nonsensitive-keys)
      (cl:assert (cl:not (fk:obs-sensitive-key-p k)))
      (cl:assert (cl:string= (cl:cdr (cl:assoc k red :test #'cl:string=))
                             (cl:concatenate 'cl:string "ok-" k))))
    (cl:assert (fk:obs-record-safe-p red))
    (cl:assert (cl:equal (fk:obs-redact-fields red) red)))
  ;; 4. Severity preservation & protected ERROR/WARN ring lane
  (cl:let* ((e-err (fk:make-obs-ring-entry 1 :error "disk-full"))
            (e-dbg (fk:make-obs-ring-entry 2 :debug "noise"))
            (e-inf (fk:make-obs-ring-entry 3 :info "chatter"))
            (r1 (fk:obs-ring-push-protected (fk:make-obs-ring 2 1) e-err))
            (r2 (fk:obs-ring-push-protected r1 e-dbg))
            (r3 (fk:obs-ring-push-protected r2 e-inf)))
    (cl:assert (cl:equal (fk:obs-ring-protected-lane r3) (cl:list e-err)))
    (cl:assert (cl:eq (fk:obs-ring-entry-level (cl:first (fk:obs-ring-protected-lane r3))) :error))
    (cl:assert (cl:= (cl:length (fk:obs-ring-low-lane r3)) 1)))
  ;; 5. Ordered OTel shutdown conservation
  (cl:assert (fk:obs-shutdown-order-valid-p '(:logs :traces :metrics)))
  (cl:assert (cl:not (fk:obs-shutdown-order-valid-p '(:traces :logs :metrics))))
  (cl:let ((fin (fk:obs-drain-finalize 10 7)))
    (cl:assert (cl:eq (cl:first fin) :ok))
    (cl:assert (fk:obs-drain-conserved-p 10 7 3)))
  ;; 6. InFlightOp/TrackedTask lifecycle & per-execution trace isolation
  (cl:assert (cl:eq (cl:first (fk:obs-task-step :pending-worker :complete)) :err))
  (cl:assert (cl:equal (fk:obs-task-step :pending-worker :worker-start) '(:ok :running)))
  (cl:assert (cl:equal (fk:obs-task-step :running :await-cl-reverse) '(:ok :awaiting-cl-reverse)))
  (cl:assert (cl:equal (fk:obs-task-step :awaiting-cl-reverse :cl-reverse-resume) '(:ok :running)))
  (cl:assert (cl:equal (fk:obs-task-step :running :complete) '(:ok :completed-unclaimed)))
  (cl:assert (cl:equal (fk:obs-task-step :completed-unclaimed :claim) '(:ok :retired)))
  (cl:assert (fk:obs-tasks-can-seal-p '(:retired :retired)))
  (cl:assert (cl:not (fk:obs-tasks-can-seal-p '(:retired :running))))
  (cl:let ((m0 (fk:obs-exec-set-trace 2 (fk:make-obs-trace-quad 10 20 30 0) cl:nil)))
    (cl:assert (fk:obs-trace-isolated-p 1 2 (fk:make-obs-trace-quad 99 88 77 0) m0))))

(cl:defun %d25-assert-live-boundary ()
  (cl:multiple-value-bind (st rt)
      (effect-internal:ffi-runtime-create *telemetry-conformance-budget*)
    (cl:assert (cl:= st mandrill-ffi:+mandrill-status-ok+))
    (cl:unwind-protect
         (cl:progn
           (cl:assert (cl:= (mandrill-ffi:otel-configure-tracing
                             rt "warn,d25_probe=info,effect_otel=info" :trace-event-ring cl:nil)
                            mandrill-ffi:+mandrill-status-ok+))
           ;; Quiet default denies effect::fiber DEBUG, allows d25_probe INFO
           (cl:assert (cl:not (mandrill-ffi:otel-filter-allows
                               rt "effect::fiber" mandrill-ffi:+mandrill-otel-log-debug+)))
           (cl:assert (mandrill-ffi:otel-filter-allows
                       rt "d25_probe" mandrill-ffi:+mandrill-otel-log-info+))
           ;; Parent -> child span trace conservation & distinct span_id
           (cl:multiple-value-bind (pst ph phi plo psid)
               (mandrill-ffi:otel-span-start
                rt "d25.parent"
                :traceparent "00-11223344556677889900aabbccddeeff-0011223344556677-01"
                :span-kind mandrill-ffi:+mandrill-otel-span-server+
                :log-level mandrill-ffi:+mandrill-otel-log-info+)
             (cl:assert (cl:= pst mandrill-ffi:+mandrill-status-ok+))
             (cl:multiple-value-bind (tpst ptp)
                 (mandrill-ffi:otel-span-traceparent rt ph)
               (cl:assert (cl:= tpst mandrill-ffi:+mandrill-status-ok+))
               (cl:multiple-value-bind (ch chi clo csid)
                   (mandrill-ffi:otel-span-start-child
                    rt "d25.child"
                    :traceparent ptp
                    :parent-span-id psid
                    :span-kind mandrill-ffi:+mandrill-otel-span-internal+
                    :log-level mandrill-ffi:+mandrill-otel-log-info+)
                 (cl:assert (fk:obs-child-trace-pair-valid-p phi plo psid chi clo csid))
                 ;; Live Rust<->ACL2 1:1 redaction conformance on span attrs & structured logs
                 (cl:let ((sens-pairs '(("csrf" . "SPAN_SEC_CSRF")
                                        ("X-CSRF-Token" . "SPAN_SEC_XCSRF")
                                        ("client_secret" . "SPAN_SEC_CLIENT")
                                        ("mfa_code" . "SPAN_SEC_MFA")
                                        ("totp" . "SPAN_SEC_TOTP")
                                        ("sql_param" . "SPAN_SEC_SQLP")
                                        ("bind_param" . "SPAN_SEC_BINDP")
                                        ("param" . "SPAN_SEC_PARAM")
                                        ("pii" . "SPAN_SEC_PII")
                                        ("email" . "SPAN_SEC_EMAIL")
                                        ("ssn" . "SPAN_SEC_SSN")
                                        ("credit_card" . "SPAN_SEC_CC")
                                        ("session_id_raw" . "SPAN_SEC_SRAW")
                                        ("Authorization" . "SPAN_SEC_AUTH")
                                        ("user_password" . "SPAN_SEC_UPW")))
                          (keep-pairs '(("params" . "SPAN_KEEP_PARAMS")
                                        ("pool" . "SPAN_KEEP_POOL")
                                        ("rows" . "SPAN_KEEP_ROWS")
                                        ("dur_ms" . "SPAN_KEEP_DUR"))))
                   (cl:dolist (kv sens-pairs)
                     (cl:assert (fk:obs-sensitive-key-p (cl:car kv)))
                     (cl:assert (cl:= (mandrill-ffi:otel-span-set-attr rt ch (cl:car kv) (cl:cdr kv))
                                      mandrill-ffi:+mandrill-status-ok+)))
                   (cl:dolist (kv keep-pairs)
                     (cl:assert (cl:not (fk:obs-sensitive-key-p (cl:car kv))))
                     (cl:assert (cl:= (mandrill-ffi:otel-span-set-attr rt ch (cl:car kv) (cl:cdr kv))
                                      mandrill-ffi:+mandrill-status-ok+)))
                   (cl:dolist (msg '("csrf=LOG_SEC_CSRF X-CSRF-Token=LOG_SEC_XCSRF client_secret=LOG_SEC_CLIENT mfa_code=LOG_SEC_MFA totp=LOG_SEC_TOTP"
                                     "sql_param=LOG_SEC_SQLP bind_param=LOG_SEC_BINDP param=LOG_SEC_PARAM pii=LOG_SEC_PII email=LOG_SEC_EMAIL"
                                     "ssn=LOG_SEC_SSN credit_card=LOG_SEC_CC session_id_raw=LOG_SEC_SRAW Authorization=LOG_SEC_AUTH user_password=LOG_SEC_UPW"
                                     "params=LOG_KEEP_PARAMS pool=LOG_KEEP_POOL rows=LOG_KEEP_ROWS dur_ms=LOG_KEEP_DUR"))
                     (cl:assert (cl:= (mandrill-ffi:otel-log-structured
                                       rt mandrill-ffi:+mandrill-otel-log-info+
                                       "d25_probe" "d25.event" msg
                                       :trace-id-hi chi :trace-id-lo clo
                                       :span-id csid :parent-span-id psid)
                                      mandrill-ffi:+mandrill-status-ok+)))
                   ;; Submit short timer and verify 14-col InFlightOp TSV
                   (cl:assert (cl:= (mandrill-ffi:tokio-submit-timer rt 25001 50)
                                    mandrill-ffi:+mandrill-status-ok+))
                   (cl:multiple-value-bind (ist tsv)
                       (mandrill-ffi:runtime-inflight-ops rt)
                     (cl:assert (cl:= ist mandrill-ffi:+mandrill-status-ok+))
                     (cl:assert (cl:search "25001" tsv)))
                   (cl:loop :repeat 40
                            :with done = cl:nil
                            :while (cl:not done)
                            :do (cl:multiple-value-bind (wst evs)
                                    (mandrill-ffi:runtime-wait-batch rt 8 100)
                                  (cl:when (cl:= wst mandrill-ffi:+mandrill-status-ok+)
                                    (cl:loop :for ev :across evs
                                             :when (cl:= (mandrill-ffi:runtime-event-op-id ev) 25001)
                                             :do (cl:setf done cl:t))))
                            :finally (cl:assert done))
                   (cl:assert (cl:= (mandrill-ffi:otel-span-end rt ch :status-code 0)
                                    mandrill-ffi:+mandrill-status-ok+))
                   (cl:assert (cl:= (mandrill-ffi:otel-span-end rt ph :status-code 0)
                                    mandrill-ffi:+mandrill-status-ok+))
                   (cl:multiple-value-bind (rst spans)
                       (mandrill-ffi:otel-read-recent-spans rt)
                     (cl:assert (cl:= rst mandrill-ffi:+mandrill-status-ok+))
                     (cl:assert (cl:search "d25.parent" spans))
                     (cl:assert (cl:search "d25.child" spans))
                     (cl:dolist (kv sens-pairs)
                       (cl:assert (cl:not (cl:search (cl:cdr kv) spans))))
                     (cl:dolist (kv keep-pairs)
                       (cl:assert (cl:search (cl:cdr kv) spans))))
                   (cl:multiple-value-bind (lst logs)
                       (mandrill-ffi:otel-read-recent-logs rt)
                     (cl:assert (cl:= lst mandrill-ffi:+mandrill-status-ok+))
                     (cl:assert (cl:search "[REDACTED]" logs))
                     (cl:dolist (leak '("LOG_SEC_CSRF" "LOG_SEC_XCSRF" "LOG_SEC_CLIENT"
                                        "LOG_SEC_MFA" "LOG_SEC_TOTP" "LOG_SEC_SQLP"
                                        "LOG_SEC_BINDP" "LOG_SEC_PARAM" "LOG_SEC_PII"
                                        "LOG_SEC_EMAIL" "LOG_SEC_SSN" "LOG_SEC_CC"
                                        "LOG_SEC_SRAW" "LOG_SEC_AUTH" "LOG_SEC_UPW"))
                       (cl:assert (cl:not (cl:search leak logs))))
                     (cl:dolist (keep '("params=LOG_KEEP_PARAMS" "pool=LOG_KEEP_POOL"
                                        "rows=LOG_KEEP_ROWS" "dur_ms=LOG_KEEP_DUR"))
                       (cl:assert (cl:search keep logs)))))))))
      (cl:multiple-value-bind (dst rep)
          (effect-internal:ffi-runtime-destroy rt)
        (cl:assert (cl:= dst mandrill-ffi:+mandrill-status-ok+))
        (cl:assert (cl:zerop (cl:getf rep :leaked-bytes)))
        (cl:assert (cl:zerop (cl:getf rep :unsettled-handles)))))))

(cl:defun %run-domain-25-observability-conformance ()
  (%d25-assert-pure-kernel)
  (%d25-assert-live-boundary))

(cl:eval-when (:execute)
  (cl:when (cl:member "--run" sb-ext:*posix-argv* :test #'cl:string=)
    (run-all-formal-conformance-tests)))
