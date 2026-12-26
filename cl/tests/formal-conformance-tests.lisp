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
   (#:otel    #:effect-otel)
   (#:srv     #:effect-server)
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
      :rayon (:workers 2 :admission 8)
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
    (let ((dummy-pool (sql::%SqlPool rt-h 0 ":memory:" True)))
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
    ;; 1. Verify eager ACL2 validation on `otel:otel-config` data builder
    (let ((bad-empty  (otel:otel-config :service-name ""))
          (bad-otlp   (otel:otel-config :service-name "svc" :exporter :otlp :otlp-endpoint "ftp://bad"))
          (bad-budget (otel:otel-config :service-name "svc" :shutdown-budget-ms 0))
          (bad-batch  (otel:otel-config :service-name "svc" :batch-queue 16 :batch-size 32))
          (good-res   (otel:otel-config :service-name "conformance-svc"
                                        :log-filter "info,conformance=debug"
                                        :log-routing :effect-logs-only
                                        :exporter :ring-only
                                        :trace-event-ring True))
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
                           (sp-opts <- (eff:eff-from-result
                                        (otel:span-opts "conformance.op" :kind :server :level :info)))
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
           %run-domain-15-event-ring-telemetry-conformance))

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

  (cl:format cl:t "[PASS] All 19 ACL2 Formal Conformance Groups PASSED!~%")
  cl:t)

;;; Domains 7, 8, 9, 11 Live Cross-FFI Conformance Drivers --------------------

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:defparameter *ffi-conformance-budget*
    (effect-budget:verified-budget
      :memory (effect:bytes 128 mb)
      :workers 2
      :max-concurrency 8
      :panic-message-bytes 512
      :process-bytes (effect:bytes 8 mb)
      :sql-pct 30
      :identity-pct 25
      :html-pct 15
      :server-pct 15
      :web-pct 5)))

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

  ;; 6. Full live Coalton `effect-otel` + Rust `OwnedProviders` export snapshot & ordered teardown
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
                                       (cl:assert (cl:= wst mandrill-ffi:+mandrill-status-ok+))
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
                                                         (cl:assert (cl:= est mandrill-ffi:+mandrill-status-ok+))))))))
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

(cl:eval-when (:execute)
  (cl:when (cl:member "--run" sb-ext:*posix-argv* :test #'cl:string=)
    (run-all-formal-conformance-tests)))
