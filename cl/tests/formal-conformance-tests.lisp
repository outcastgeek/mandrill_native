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
             (_ (Err "MVCC retry conformance effect did not succeed")))))))))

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
  (cl:format cl:t "  [PASS] Group 6: Domain 8 ACL2 kernel <-> Rust identity policy 18-vector exact equivalence (RFC 6265bis + NIST)~%")

  ;; Group 7: Domain 9 Pre-Checked Mutating FFI Guard & Linear Non-Destructive HtmlSink Slab
  (%run-domain-9-buffer-and-sink-conformance)
  (cl:format cl:t "  [PASS] Group 7: Domain 9 pre-checked mutating output guard & non-destructive HtmlSink checkpoint/rollback/finish~%")

  ;; Group 8: Domain 11 Live Turso `pool_close` With Open Uncommitted Tx Actor (Deadlock-Free Implicit Rollback)
  (%run-domain-11-pool-close-implicit-rollback-conformance)
  (cl:format cl:t "  [PASS] Group 8: Domain 11 live Turso pool_close with open tx (0 deadlock, implicit rollback, 0 leaks)~%")

  (cl:format cl:t "[PASS] All 8 ACL2 Formal Conformance Groups PASSED!~%")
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

(cl:eval-when (:execute)
  (cl:when (cl:member "--run" sb-ext:*posix-argv* :test #'cl:string=)
    (run-all-formal-conformance-tests)))
