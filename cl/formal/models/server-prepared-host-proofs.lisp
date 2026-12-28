;;;; cl/formal/models/server-prepared-host-proofs.lisp
;;;;
;;;; Domain 18 Inductive Proofs over `cl/formal/kernels/server-config-kernel.lisp`
;;;; and full `effect_server` runtime semantics (`PreparedServer` limits, 4-phase
;;;; pipeline, RFC 9110 §13.2.2 preconditions, Representations `Vary`/`HEAD`,
;;;; bounded WebSocket backpressure & 1009 close, `StaticOverloadReply` &
;;;; `RequestControlPool` slot conservation, and synthetic-vs-live router parity).
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

(include-book "../kernels/server-config-kernel")
(include-book "arithmetic-3/bind-free/top" :dir :system)

;;; ===========================================================================
;;; Part 1: Protocol, Limit, Timeout, BodyPolicy, Capacity, WS & Status Proofs
;;; ===========================================================================

(defthm http1-limits-forbidden-on-http2
  (equal (mandrill-formal-kernels::validate-http1-limits
          (mandrill-formal-kernels::srv-http-proto-http2)
          t max-headers read-buffer-bytes)
         '(:err :http1-limits-require-http1)))

(defthm http1-header-timeout-forbidden-on-http2
  (equal (mandrill-formal-kernels::validate-http1-header-timeout
          (mandrill-formal-kernels::srv-http-proto-http2)
          t timeout-ms)
         '(:err :http1-header-timeout-requires-http1)))

(defthm http2-limits-forbidden-on-http1
  (equal (mandrill-formal-kernels::validate-http2-limits
          (mandrill-formal-kernels::srv-http-proto-http1)
          t max-hdr max-frame stream-win conn-win max-send)
         '(:err :http2-limits-require-http2)))

(defthm http2-reset-limits-forbidden-on-http1
  (equal (mandrill-formal-kernels::validate-http2-reset-limits
          (mandrill-formal-kernels::srv-http-proto-http1)
          t pending-resets local-resets)
         '(:err :http2-reset-limits-require-http2)))

(defthm http1-read-buffer-min-8192
  (implies (and (or (equal protocols (mandrill-formal-kernels::srv-http-proto-http1))
                    (equal protocols (mandrill-formal-kernels::srv-http-proto-http1-and-2)))
                (mandrill-formal-kernels::srv-u64-p max-headers)
                (mandrill-formal-kernels::srv-u64-p read-buffer-bytes))
           (and (implies (< read-buffer-bytes 8192)
                         (equal (mandrill-formal-kernels::validate-http1-limits
                                 protocols t max-headers read-buffer-bytes)
                                '(:err :http1-read-buffer-too-small)))
                (iff (equal (car (mandrill-formal-kernels::validate-http1-limits
                                  protocols t max-headers read-buffer-bytes))
                            :ok)
                     (>= read-buffer-bytes 8192)))))

(defthm http2-max-frame-range
  (implies (and (or (equal protocols (mandrill-formal-kernels::srv-http-proto-http2))
                    (equal protocols (mandrill-formal-kernels::srv-http-proto-http1-and-2)))
                (mandrill-formal-kernels::srv-u32-p max-hdr))
           (and (implies (or (not (natp max-frame))
                             (< max-frame 16384)
                             (> max-frame 16777215))
                         (equal (mandrill-formal-kernels::validate-http2-limits
                                 protocols t max-hdr max-frame stream-win conn-win max-send)
                                '(:err :http2-max-frame-out-of-range)))
                (implies (equal (car (mandrill-formal-kernels::validate-http2-limits
                                      protocols t max-hdr max-frame stream-win conn-win max-send))
                                :ok)
                         (and (natp max-frame)
                              (<= 16384 max-frame)
                              (<= max-frame 16777215)
                              (natp stream-win)
                              (<= stream-win 2147483647)
                              (natp conn-win)
                              (<= conn-win 2147483647)
                              (natp max-send)
                              (<= max-send 4294967295))))))

(defthm http2-windows-and-send-buffer-bounds
  (implies (and (or (equal protocols (mandrill-formal-kernels::srv-http-proto-http2))
                    (equal protocols (mandrill-formal-kernels::srv-http-proto-http1-and-2)))
                (mandrill-formal-kernels::srv-u32-p max-hdr)
                (natp max-frame)
                (<= 16384 max-frame)
                (<= max-frame 16777215))
           (and (implies (and (natp stream-win) (> stream-win 2147483647))
                         (equal (mandrill-formal-kernels::validate-http2-limits
                                 protocols t max-hdr max-frame stream-win conn-win max-send)
                                '(:err :http2-stream-window-out-of-range)))
                (implies (and (natp stream-win) (<= stream-win 2147483647)
                              (natp conn-win) (> conn-win 2147483647))
                         (equal (mandrill-formal-kernels::validate-http2-limits
                                 protocols t max-hdr max-frame stream-win conn-win max-send)
                                '(:err :http2-connection-window-out-of-range)))
                (implies (and (natp stream-win) (<= stream-win 2147483647)
                              (natp conn-win) (<= conn-win 2147483647)
                              (natp max-send) (> max-send 4294967295))
                         (equal (mandrill-formal-kernels::validate-http2-limits
                                 protocols t max-hdr max-frame stream-win conn-win max-send)
                                '(:err :http2-max-send-buffer-out-of-range))))))

(defthm http-timeouts-and-body-policy-soundness
  (and (iff (equal (car (mandrill-formal-kernels::validate-http-timeouts first-head idle))
                   :ok)
            (and (mandrill-formal-kernels::srv-opt-u64-p first-head)
                 (mandrill-formal-kernels::srv-opt-u64-p idle)))
       (iff (equal (car (mandrill-formal-kernels::validate-body-policy frames chunk-bytes))
                   :ok)
            (and (mandrill-formal-kernels::srv-pos-u64-p frames)
                 (mandrill-formal-kernels::srv-pos-u64-p chunk-bytes)))))

(defthm prepared-host-capacity-soundness
  (implies (equal (car (mandrill-formal-kernels::validate-prepared-host-capacity
                        protocols connections reqs-per-conn children-per-conn
                        terminal-origins req-storage-reqs req-storage-snaps))
                  :ok)
           (and (mandrill-formal-kernels::http-protocols-valid-p protocols)
                (<= (* connections reqs-per-conn)
                    (mandrill-formal-kernels::srv-u64-max))
                (implies (or (equal protocols (mandrill-formal-kernels::srv-http-proto-http2))
                             (equal protocols (mandrill-formal-kernels::srv-http-proto-http1-and-2)))
                         (<= reqs-per-conn 4294967295))
                (implies (and (> connections 0)
                              (> reqs-per-conn 0)
                              (> terminal-origins 0))
                         (and (>= req-storage-reqs 1)
                              (>= req-storage-snaps (* 4 req-storage-reqs)))))))

(defthm ws-max-write-strictly-gt-write
  (and (implies (and (mandrill-formal-kernels::srv-pos-u64-p read-buf)
                     (mandrill-formal-kernels::srv-pos-u64-p write-buf)
                     (mandrill-formal-kernels::srv-pos-u64-p max-write-buf)
                     (<= max-write-buf write-buf))
                (equal (mandrill-formal-kernels::validate-websocket-options
                        read-buf write-buf max-write-buf
                        max-frame max-msg recv-buf subprotos)
                       '(:err :ws-max-write-not-gt-write)))
       (implies (equal (car (mandrill-formal-kernels::validate-websocket-options
                             read-buf write-buf max-write-buf
                             max-frame max-msg recv-buf subprotos))
                       :ok)
                (and (> max-write-buf write-buf)
                     (posp read-buf)
                     (posp write-buf)
                     (posp max-write-buf)
                     (posp max-frame)
                     (posp max-msg)
                     (posp recv-buf)
                     (mandrill-formal-kernels::ws-subprotocol-list-valid-p subprotos)))))

(defthm body-status-rejects-bodyless
  (and (equal (mandrill-formal-kernels::validate-body-status 100) '(:err :invalid-body-status))
       (equal (mandrill-formal-kernels::validate-body-status 199) '(:err :invalid-body-status))
       (equal (mandrill-formal-kernels::validate-body-status 204) '(:err :invalid-body-status))
       (equal (mandrill-formal-kernels::validate-body-status 205) '(:err :invalid-body-status))
       (equal (mandrill-formal-kernels::validate-body-status 304) '(:err :invalid-body-status))
       (equal (mandrill-formal-kernels::validate-body-status 1000) '(:err :invalid-body-status))
       (iff (equal (car (mandrill-formal-kernels::validate-body-status code)) :ok)
            (and (integerp code)
                 (<= 200 code)
                 (<= code 999)
                 (not (equal code 204))
                 (not (equal code 205))
                 (not (equal code 304))))))

(defthm problem-status-4xx-5xx
  (iff (equal (car (mandrill-formal-kernels::validate-problem-status code)) :ok)
       (and (integerp code)
            (<= 400 code)
            (<= code 599))))

(defthm redirect-status-exact-set
  (iff (equal (car (mandrill-formal-kernels::validate-redirect-status code)) :ok)
       (if (member-equal code '(301 302 303 307 308)) t nil)))

(defthm queue-wait-positive-when-enabled
  (and (equal (mandrill-formal-kernels::validate-request-queue nil wait-ms)
              '(:ok :disabled))
       (equal (mandrill-formal-kernels::validate-request-queue t 0)
              '(:err :non-positive-queue-wait))
       (iff (equal (car (mandrill-formal-kernels::validate-request-queue t wait-ms)) :ok)
            (and (posp wait-ms)
                 (<= wait-ms (mandrill-formal-kernels::srv-u64-max))))))

(defthm static-overload-reply-valid-body-status
  (iff (equal (car (mandrill-formal-kernels::validate-static-overload-reply code)) :ok)
       (mandrill-formal-kernels::body-status-valid-p code)))

(defthm sse-policy-soundness
  (iff (equal (car (mandrill-formal-kernels::validate-sse-policy frame-bytes cursor-bytes))
              :ok)
       (and (mandrill-formal-kernels::srv-pos-u64-p frame-bytes)
            (mandrill-formal-kernels::srv-pos-u64-p cursor-bytes))))

(defthm sse-event-name-rejects-cr-lf
  (implies (and (mandrill-formal-kernels::sse-event-name-valid-p bs)
                (member-equal b bs))
           (and (not (equal b 13))
                (not (equal b 10)))))

(local
 (defthm srv-sse-id-bytes-clean-rejects-nul-cr-lf
   (implies (and (mandrill-formal-kernels::srv-sse-id-bytes-clean-p bs)
                 (member-equal b bs))
            (and (not (equal b 0))
                 (not (equal b 13))
                 (not (equal b 10))))))

(defthm sse-id-rejects-nul-cr-lf-and-oversize
  (implies (mandrill-formal-kernels::sse-id-valid-p bs cursor-bytes)
           (and (posp cursor-bytes)
                (<= (len bs) cursor-bytes)
                (not (member-equal 0 bs))
                (not (member-equal 13 bs))
                (not (member-equal 10 bs)))))

(defthm multipart-policy-soundness
  (iff (equal (car (mandrill-formal-kernels::validate-multipart-policy
                    b1 b2 b3 b4 b5 b6 b7))
              :ok)
       (and (mandrill-formal-kernels::srv-pos-u64-p b1)
            (mandrill-formal-kernels::srv-pos-u64-p b2)
            (mandrill-formal-kernels::srv-pos-u64-p b3)
            (mandrill-formal-kernels::srv-pos-u64-p b4)
            (mandrill-formal-kernels::srv-pos-u64-p b5)
            (mandrill-formal-kernels::srv-pos-u64-p b6)
            (mandrill-formal-kernels::srv-pos-u64-p b7))))

;;; ===========================================================================
;;; Part 2: 4-Phase Pipeline (`Before -> Preconditions -> Handler -> After -> OnExit`)
;;; ===========================================================================

(defun sph-hdr-alist-p (xs)
  (declare (xargs :guard t))
  (if (atom xs)
      (null xs)
    (and (consp (car xs))
         (stringp (caar xs))
         (stringp (cdar xs))
         (sph-hdr-alist-p (cdr xs)))))

(defun sph-hdr-get (name hdrs)
  (declare (xargs :guard (and (stringp name) (sph-hdr-alist-p hdrs))))
  (cond
    ((atom hdrs) nil)
    ((equal (caar hdrs) name) (cdar hdrs))
    (t (sph-hdr-get name (cdr hdrs)))))

(defun sph-hdr-set (name val hdrs)
  (declare (xargs :guard (and (stringp name) (stringp val) (sph-hdr-alist-p hdrs))))
  (cond
    ((atom hdrs) (list (cons name val)))
    ((equal (caar hdrs) name) (cons (cons name val) (cdr hdrs)))
    (t (cons (car hdrs) (sph-hdr-set name val (cdr hdrs))))))

(defun sph-hdr-apply (updates hdrs)
  (declare (xargs :guard (and (sph-hdr-alist-p updates) (sph-hdr-alist-p hdrs))))
  (if (atom updates)
      hdrs
    (sph-hdr-apply (cdr updates)
                   (sph-hdr-set (caar updates) (cdar updates) hdrs))))

(local
 (defthm sph-hdr-alist-p-of-set
   (implies (and (stringp k) (stringp v) (sph-hdr-alist-p hdrs))
            (sph-hdr-alist-p (sph-hdr-set k v hdrs)))))

(local
 (defthm sph-hdr-get-of-set-same
   (implies (and (stringp k) (stringp v) (sph-hdr-alist-p hdrs))
            (equal (sph-hdr-get k (sph-hdr-set k v hdrs)) v))))

(local
 (defthm sph-hdr-get-of-set-other
   (implies (and (stringp k) (stringp k2) (not (equal k k2)))
            (equal (sph-hdr-get k2 (sph-hdr-set k v hdrs))
                   (sph-hdr-get k2 hdrs)))))

(defun sph-commit-response (status hdrs body handler-calls after-calls trace)
  "Sealed committed HTTP response handed to the transport before `OnExit` runs.
6-tuple: `(list status hdrs body handler-calls after-calls trace)`."
  (declare (xargs :guard (and (natp status)
                              (sph-hdr-alist-p hdrs)
                              (natp handler-calls)
                              (natp after-calls)
                              (true-listp trace))))
  (list status hdrs body handler-calls after-calls (append trace (list :commit))))

(defun sph-run-on-exit (committed on-exit-obs)
  "Post-commit `OnExit` stage: observes the committed outcome and appends `:on-exit`
to the execution trace with `on-exit-obs`, without ever mutating committed status,
committed headers, committed body, or call counts.
7-tuple: `(list status hdrs body handler-calls after-calls trace on-exit-obs)`."
  (declare (xargs :guard (and (true-listp committed)
                              (equal (len committed) 6)
                              (true-listp (nth 5 committed)))))
  (list (nth 0 committed)
        (nth 1 committed)
        (nth 2 committed)
        (nth 3 committed)
        (nth 4 committed)
        (append (nth 5 committed) (list :on-exit))
        on-exit-obs))

(defun sph-pipeline-pre-on-exit
    (before-ok-p before-err-status
     cond-outcome validator-hdrs
     handler-status handler-hdrs handler-body
     after-hdrs)
  "Execute `Before -> Preconditions -> Handler -> After -> Commit` before `OnExit`."
  (declare (xargs :guard (and (booleanp before-ok-p)
                              (natp before-err-status)
                              (sph-hdr-alist-p validator-hdrs)
                              (natp handler-status)
                              (sph-hdr-alist-p handler-hdrs)
                              (sph-hdr-alist-p after-hdrs))))
  (if (not before-ok-p)
      (sph-commit-response before-err-status nil :empty 0 0 (list :before))
    (cond
      ((eq cond-outcome :not-modified)
       (sph-commit-response 304 validator-hdrs :empty 0 0
                            (list :before :preconditions)))
      ((eq cond-outcome :precondition-failed)
       (sph-commit-response 412 validator-hdrs :empty 0 0
                            (list :before :preconditions)))
      (t
       (let ((final-hdrs (sph-hdr-apply after-hdrs
                                        (sph-hdr-apply validator-hdrs handler-hdrs))))
         (sph-commit-response handler-status final-hdrs handler-body 1 1
                              (list :before :preconditions :handler :after)))))))

(defun sph-pipeline-execute
    (before-ok-p before-err-status
     cond-outcome validator-hdrs
     handler-status handler-hdrs handler-body
     after-hdrs on-exit-obs)
  "Full 4-phase pipeline execution: `Before -> Preconditions -> Handler -> After -> Commit -> OnExit`."
  (declare (xargs :guard (and (booleanp before-ok-p)
                              (natp before-err-status)
                              (sph-hdr-alist-p validator-hdrs)
                              (natp handler-status)
                              (sph-hdr-alist-p handler-hdrs)
                              (sph-hdr-alist-p after-hdrs))))
  (sph-run-on-exit
   (sph-pipeline-pre-on-exit before-ok-p before-err-status
                             cond-outcome validator-hdrs
                             handler-status handler-hdrs handler-body
                             after-hdrs)
   on-exit-obs))

(defthm preconditions-short-circuit-skips-handler
  (implies (and (natp before-err-status)
                (sph-hdr-alist-p validator-hdrs)
                (natp handler-status)
                (sph-hdr-alist-p handler-hdrs)
                (sph-hdr-alist-p after-hdrs)
                (or (eq cond-outcome :not-modified)
                    (eq cond-outcome :precondition-failed)))
           (let ((res (sph-pipeline-execute
                       t before-err-status
                       cond-outcome validator-hdrs
                       handler-status handler-hdrs handler-body
                       after-hdrs on-exit-obs)))
             (and (equal (nth 3 res) 0)
                  (equal (nth 4 res) 0)
                  (equal (nth 0 res)
                         (if (eq cond-outcome :not-modified) 304 412))
                  (equal (nth 1 res) validator-hdrs)
                  (equal (nth 2 res) :empty)
                  (equal (nth 5 res) '(:before :preconditions :commit :on-exit))))))

(defthm on-exit-post-commit-immutable
  (implies (and (booleanp before-ok-p)
                (natp before-err-status)
                (sph-hdr-alist-p validator-hdrs)
                (natp handler-status)
                (sph-hdr-alist-p handler-hdrs)
                (sph-hdr-alist-p after-hdrs))
           (let* ((committed (sph-pipeline-pre-on-exit
                              before-ok-p before-err-status
                              cond-outcome validator-hdrs
                              handler-status handler-hdrs handler-body
                              after-hdrs))
                  (final (sph-run-on-exit committed on-exit-obs)))
             (and (equal (nth 0 final) (nth 0 committed))
                  (equal (nth 1 final) (nth 1 committed))
                  (equal (nth 2 final) (nth 2 committed))
                  (equal (nth 3 final) (nth 3 committed))
                  (equal (nth 5 final) (append (nth 5 committed) (list :on-exit)))
                  (equal (car (last (nth 5 committed))) :commit)
                  (equal (car (last (nth 5 final))) :on-exit)))))

;;; ===========================================================================
;;; Part 3: RFC 9110 Section 13.2.2 Precedence Theorems
;;; ===========================================================================

(defthm if-match-masks-if-unmodified-since
  (equal (mandrill-formal-kernels::evaluate-resource-validators
          method-safe-p exists-p
          t if-match-wild if-match-strong
          has-ius-1 ius-newer-1
          has-if-none-match if-none-match-wild if-none-match-weak
          has-ims ims-not-modified)
         (mandrill-formal-kernels::evaluate-resource-validators
          method-safe-p exists-p
          t if-match-wild if-match-strong
          has-ius-2 ius-newer-2
          has-if-none-match if-none-match-wild if-none-match-weak
          has-ims ims-not-modified))
  :rule-classes nil)

(defthm if-none-match-masks-if-modified-since
  (equal (mandrill-formal-kernels::evaluate-resource-validators
          method-safe-p exists-p
          has-if-match if-match-wild if-match-strong
          has-ius ius-newer
          t if-none-match-wild if-none-match-weak
          has-ims-1 ims-not-modified-1)
         (mandrill-formal-kernels::evaluate-resource-validators
          method-safe-p exists-p
          has-if-match if-match-wild if-match-strong
          has-ius ius-newer
          t if-none-match-wild if-none-match-weak
          has-ims-2 ims-not-modified-2))
  :rule-classes nil)

(defthm if-none-match-unsafe-method-yields-412
  (implies (and (equal method-safe-p nil)
                exists-p
                (or if-none-match-wild if-none-match-weak))
           (equal (mandrill-formal-kernels::evaluate-resource-validators
                   method-safe-p exists-p
                   has-if-match if-match-wild if-match-strong
                   has-ius ius-newer
                   t if-none-match-wild if-none-match-weak
                   has-ims ims-not-modified)
                  :precondition-failed)))

(defthm missing-resource-with-if-match-yields-412
  (equal (mandrill-formal-kernels::evaluate-resource-validators
          method-safe-p nil
          t if-match-wild if-match-strong
          has-ius ius-newer
          has-if-none-match if-none-match-wild if-none-match-weak
          has-ims ims-not-modified)
         :precondition-failed))

(defthm safe-method-if-none-match-and-ims-yield-304
  (and (implies (and exists-p
                     (or if-none-match-wild if-none-match-weak))
                (equal (mandrill-formal-kernels::evaluate-resource-validators
                        t exists-p
                        nil nil nil
                        nil nil
                        t if-none-match-wild if-none-match-weak
                        has-ims ims-not-modified)
                       :not-modified))
       (equal (mandrill-formal-kernels::evaluate-resource-validators
               t t
               nil nil nil
               nil nil
               nil nil nil
               t t)
              :not-modified)
       (equal (mandrill-formal-kernels::evaluate-resource-validators
               nil t
               nil nil nil
               nil nil
               nil nil nil
               t t)
              :proceed)))

;;; ===========================================================================
;;; Part 4: `Representations` `Vary` & `HEAD` Law
;;; ===========================================================================

(defthm representation-always-sets-vary
  (implies (and (booleanp is-head-p)
                (or (null matched-index) (natp matched-index)))
           (equal (mandrill-formal-kernels::rep-decision-vary-p
                   (mandrill-formal-kernels::select-representation-decision
                    t matched-index is-head-p))
                  t)))

(defthm representation-head-never-invokes-renderer
  (implies (or (null matched-index) (natp matched-index))
           (equal (mandrill-formal-kernels::rep-decision-invoke-renderer-p
                   (mandrill-formal-kernels::select-representation-decision
                    t matched-index t))
                  nil)))

(defthm representation-no-match-returns-406
  (implies (booleanp is-head-p)
           (equal (mandrill-formal-kernels::select-representation-decision
                   t nil is-head-p)
                  '(:not-acceptable 406 t nil nil))))

(defthm representation-invalid-offers-rejected
  (equal (mandrill-formal-kernels::select-representation-decision
          nil matched-index is-head-p)
         '(:err :invalid-offers)))

;;; ===========================================================================
;;; Part 5: Bounded WebSocket Backpressure & Frame Limit Model
;;; ===========================================================================

(defun sph-ws-status-p (s)
  (declare (xargs :guard t))
  (if (or (eq s :open) (eq s :closed)) t nil))

(defun sph-ws-state-p (st)
  "8-tuple: `(list status assembled-bytes out-queued out-cap max-frame-bytes max-message-bytes delivered-count close-code)`."
  (declare (xargs :guard t))
  (and (true-listp st)
       (equal (len st) 8)
       (sph-ws-status-p (nth 0 st))
       (natp (nth 1 st))
       (natp (nth 2 st))
       (posp (nth 3 st))
       (posp (nth 4 st))
       (posp (nth 5 st))
       (natp (nth 6 st))
       (or (null (nth 7 st)) (natp (nth 7 st)))
       (<= (nth 2 st) (nth 3 st))
       (<= (nth 1 st) (nth 5 st))))

(defun sph-ws-make-initial (out-cap max-frame-bytes max-message-bytes)
  (declare (xargs :guard (and (posp out-cap) (posp max-frame-bytes) (posp max-message-bytes))))
  (list :open 0 0 out-cap max-frame-bytes max-message-bytes 0 nil))

(defun sph-ws-op-p (op)
  (declare (xargs :guard t))
  (and (true-listp op)
       (consp op)
       (cond
         ((eq (car op) :recv-frame)
          (and (equal (len op) 3)
               (natp (nth 1 op))
               (booleanp (nth 2 op))))
         ((eq (car op) :enqueue-outbound)
          (equal (len op) 1))
         ((eq (car op) :flush-outbound)
          (equal (len op) 1))
         ((eq (car op) :close)
          (and (equal (len op) 2)
               (natp (nth 1 op))))
         (t nil))))

(defun sph-ws-op-list-p (ops)
  (declare (xargs :guard t))
  (if (atom ops)
      (null ops)
    (and (sph-ws-op-p (car ops))
         (sph-ws-op-list-p (cdr ops)))))

(defun sph-ws-step (st op)
  "Bounded WebSocket session step returning `(list outcome next-state)`."
  (declare (xargs :guard (and (sph-ws-state-p st) (sph-ws-op-p op))))
  (let ((status   (nth 0 st))
        (asm      (nth 1 st))
        (queued   (nth 2 st))
        (cap      (nth 3 st))
        (max-fr   (nth 4 st))
        (max-msg  (nth 5 st))
        (deliv    (nth 6 st))
        (ccode    (nth 7 st))
        (kind     (car op)))
    (cond
      ((eq kind :recv-frame)
       (let ((frame-len (nth 1 op))
             (fin-p     (nth 2 op)))
         (cond
           ((not (eq status :open))
            (list :closed-ignored st))
           ((> frame-len max-fr)
            (list :close-1009
                  (list :closed 0 queued cap max-fr max-msg deliv
                        (mandrill-formal-kernels::srv-ws-close-message-too-big))))
           ((> (+ asm frame-len) max-msg)
            (list :close-1009
                  (list :closed 0 queued cap max-fr max-msg deliv
                        (mandrill-formal-kernels::srv-ws-close-message-too-big))))
           (fin-p
            (list :delivered
                  (list :open 0 queued cap max-fr max-msg (+ deliv 1) ccode)))
           (t
            (list :buffered
                  (list :open (+ asm frame-len) queued cap max-fr max-msg deliv ccode))))))
      ((eq kind :enqueue-outbound)
       (cond
         ((not (eq status :open))
          (list :closed-ignored st))
         ((>= queued cap)
          (list :no-slot st))
         (t
          (list :enqueued
                (list :open asm (+ queued 1) cap max-fr max-msg deliv ccode)))))
      ((eq kind :flush-outbound)
       (if (> queued 0)
           (list :flushed
                 (list status asm (- queued 1) cap max-fr max-msg deliv ccode))
         (list :empty st)))
      (t ;; :close
       (if (eq status :open)
           (list :closed
                 (list :closed 0 queued cap max-fr max-msg deliv (nth 1 op)))
         (list :closed-ignored st))))))

(defun sph-ws-run-trace (st ops)
  (declare (xargs :guard (and (sph-ws-state-p st) (sph-ws-op-list-p ops))))
  (if (atom ops)
      st
    (sph-ws-run-trace (nth 1 (sph-ws-step st (car ops))) (cdr ops))))

(defthm ws-frame-over-max-frame-closes-1009-zero-delivery
  (implies (and (sph-ws-state-p st)
                (eq (nth 0 st) :open)
                (natp frame-len)
                (booleanp fin-p)
                (> frame-len (nth 4 st)))
           (let* ((res  (sph-ws-step st (list :recv-frame frame-len fin-p)))
                  (next (nth 1 res)))
             (and (equal (nth 0 res) :close-1009)
                  (equal (nth 0 next) :closed)
                  (equal (nth 7 next) 1009)
                  (equal (nth 6 next) (nth 6 st))
                  (sph-ws-state-p next)))))

(defthm ws-assembled-message-over-max-message-closes-1009-zero-delivery
  (implies (and (sph-ws-state-p st)
                (eq (nth 0 st) :open)
                (natp frame-len)
                (booleanp fin-p)
                (> (+ (nth 1 st) frame-len) (nth 5 st)))
           (let* ((res  (sph-ws-step st (list :recv-frame frame-len fin-p)))
                  (next (nth 1 res)))
             (and (equal (nth 0 res) :close-1009)
                  (equal (nth 0 next) :closed)
                  (equal (nth 7 next) 1009)
                  (equal (nth 6 next) (nth 6 st))
                  (sph-ws-state-p next)))))

(defthm ws-saturated-outbound-returns-no-slot-bounded
  (implies (and (sph-ws-state-p st)
                (eq (nth 0 st) :open)
                (equal (nth 2 st) (nth 3 st)))
           (let* ((res  (sph-ws-step st '(:enqueue-outbound)))
                  (next (nth 1 res)))
             (and (equal (nth 0 res) :no-slot)
                  (equal next st)
                  (<= 0 (nth 2 next))
                  (<= (nth 2 next) (nth 3 next))))))

(local
 (defthm sph-ws-step-preserves-state
   (implies (and (sph-ws-state-p st)
                 (sph-ws-op-p op))
            (sph-ws-state-p (nth 1 (sph-ws-step st op))))))

(defthm ws-bounded-backpressure-invariant-trace
  (implies (and (sph-ws-state-p st)
                (sph-ws-op-list-p ops))
           (let ((end (sph-ws-run-trace st ops)))
             (and (sph-ws-state-p end)
                  (<= 0 (nth 2 end))
                  (<= (nth 2 end) (nth 3 end))
                  (<= (nth 1 end) (nth 5 end))))))

(defthm ws-closed-stays-closed-zero-delivery-trace
  (implies (and (sph-ws-state-p st)
                (eq (nth 0 st) :closed)
                (sph-ws-op-list-p ops))
           (let ((end (sph-ws-run-trace st ops)))
             (and (equal (nth 0 end) :closed)
                  (equal (nth 6 end) (nth 6 st))))))

;;; ===========================================================================
;;; Part 6: `StaticOverloadReply` & `RequestControlPool` Slot Conservation
;;; ===========================================================================

(defun sph-rcp-state-p (st)
  "6-tuple: `(list capacity admitted available overload-status handler-dispatches overload-replies)`."
  (declare (xargs :guard t))
  (and (true-listp st)
       (equal (len st) 6)
       (natp (nth 0 st))
       (natp (nth 1 st))
       (natp (nth 2 st))
       (equal (+ (nth 1 st) (nth 2 st)) (nth 0 st))
       (mandrill-formal-kernels::body-status-valid-p (nth 3 st))
       (natp (nth 4 st))
       (natp (nth 5 st))))

(defun sph-rcp-initial (capacity overload-status)
  (declare (xargs :guard (and (natp capacity)
                              (mandrill-formal-kernels::body-status-valid-p overload-status))))
  (list capacity 0 capacity overload-status 0 0))

(defun sph-rcp-op-p (op)
  (declare (xargs :guard t))
  (if (or (eq op :admit) (eq op :retire)) t nil))

(defun sph-rcp-op-list-p (ops)
  (declare (xargs :guard t))
  (if (atom ops)
      (null ops)
    (and (sph-rcp-op-p (car ops))
         (sph-rcp-op-list-p (cdr ops)))))

(defun sph-rcp-step (st op)
  "Execute one `RequestControlPool` transition (`:admit` or `:retire`).
Returns `(list outcome status-or-nil dispatched-delta next-state)`."
  (declare (xargs :guard (and (sph-rcp-state-p st) (sph-rcp-op-p op))))
  (let ((cap   (nth 0 st))
        (adm   (nth 1 st))
        (avail (nth 2 st))
        (ovst  (nth 3 st))
        (disp  (nth 4 st))
        (ovcnt (nth 5 st)))
    (cond
      ((eq op :admit)
       (if (> avail 0)
           (list :admitted nil 1
                 (list cap (+ adm 1) (- avail 1) ovst (+ disp 1) ovcnt))
         (list :overload ovst 0
               (list cap adm avail ovst disp (+ ovcnt 1)))))
      (t ;; :retire
       (if (> adm 0)
           (list :retired nil 0
                 (list cap (- adm 1) (+ avail 1) ovst disp ovcnt))
         (list :noop nil 0 st))))))

(defun sph-rcp-run-trace (st ops)
  (declare (xargs :guard (and (sph-rcp-state-p st) (sph-rcp-op-list-p ops))))
  (if (atom ops)
      st
    (sph-rcp-run-trace (nth 3 (sph-rcp-step st (car ops))) (cdr ops))))

(local
 (defthm sph-rcp-step-preserves-state
   (implies (and (sph-rcp-state-p st)
                 (sph-rcp-op-p op))
            (sph-rcp-state-p (nth 3 (sph-rcp-step st op))))))

(defthm request-control-pool-slot-conservation-trace
  (implies (and (sph-rcp-state-p st)
                (sph-rcp-op-list-p ops))
           (let ((end (sph-rcp-run-trace st ops)))
             (and (sph-rcp-state-p end)
                  (equal (+ (nth 1 end) (nth 2 end)) (nth 0 end))
                  (equal (nth 0 end) (nth 0 st))
                  (equal (nth 3 end) (nth 3 st))
                  (mandrill-formal-kernels::body-status-valid-p (nth 3 end))))))

(defthm static-overload-reply-zero-dispatch-on-saturation
  (implies (and (sph-rcp-state-p st)
                (equal (nth 2 st) 0))
           (let* ((res  (sph-rcp-step st :admit))
                  (next (nth 3 res)))
             (and (equal (nth 0 res) :overload)
                  (equal (nth 1 res) (nth 3 st))
                  (mandrill-formal-kernels::body-status-valid-p (nth 1 res))
                  (equal (nth 2 res) 0)
                  (equal (nth 4 next) (nth 4 st))
                  (equal (+ (nth 1 next) (nth 2 next)) (nth 0 next))))))

;;; ===========================================================================
;;; Part 7: Synthetic-vs-Live Router Parity
;;; ===========================================================================

(defun sph-http-method-p (m)
  (declare (xargs :guard t))
  (if (member-equal m '(:get :head :post :put :patch :delete :options)) t nil))

(defun sph-route-entry-p (e)
  "3-tuple `(list route-id path method)`."
  (declare (xargs :guard t))
  (and (true-listp e)
       (equal (len e) 3)
       (posp (nth 0 e))
       (stringp (nth 1 e))
       (sph-http-method-p (nth 2 e))))

(defun sph-route-table-p (rt)
  (declare (xargs :guard t))
  (if (atom rt)
      (null rt)
    (and (sph-route-entry-p (car rt))
         (sph-route-table-p (cdr rt)))))

(defun sph-filter-methods (order ms)
  (declare (xargs :guard (and (true-listp order) (true-listp ms))))
  (cond
    ((atom order) nil)
    ((member-equal (car order) ms)
     (cons (car order) (sph-filter-methods (cdr order) ms)))
    (t (sph-filter-methods (cdr order) ms))))

(defun sph-canonical-allow-order (ms)
  "Canonical deterministic `Allow` header list from raw method set `ms`
(with implicit `:head` whenever `:get` is registered on the path)."
  (declare (xargs :guard (true-listp ms)))
  (let ((ms1 (if (member-equal :get ms) (cons :head ms) ms)))
    (sph-filter-methods '(:get :head :post :put :patch :delete :options) ms1)))

;;; Live router dispatch: single-pass scan over full route table

(defun live-find-exact (routes method path)
  (declare (xargs :guard (and (sph-route-table-p routes)
                              (sph-http-method-p method)
                              (stringp path))))
  (cond
    ((atom routes) nil)
    ((and (equal (nth 1 (car routes)) path)
          (equal (nth 2 (car routes)) method))
     (nth 0 (car routes)))
    (t (live-find-exact (cdr routes) method path))))

(defun live-collect-path-methods (routes path)
  (declare (xargs :guard (and (sph-route-table-p routes) (stringp path))))
  (cond
    ((atom routes) nil)
    ((equal (nth 1 (car routes)) path)
     (cons (nth 2 (car routes)) (live-collect-path-methods (cdr routes) path)))
    (t (live-collect-path-methods (cdr routes) path))))

(defun live-router-dispatch (routes method path)
  "Live HTTP host router dispatch returning:
`(list route-id status-class allow-header head-body-suppressed-p)`."
  (declare (xargs :guard (and (sph-route-table-p routes)
                              (sph-http-method-p method)
                              (stringp path))))
  (let* ((head-p   (eq method :head))
         (exact-id (live-find-exact routes method path))
         (match-id (if exact-id
                       exact-id
                     (if head-p (live-find-exact routes :get path) nil))))
    (if match-id
        (list match-id :matched nil head-p)
      (let ((path-methods (live-collect-path-methods routes path)))
        (if (consp path-methods)
            (list nil :method-not-allowed (sph-canonical-allow-order path-methods) head-p)
          (list nil :not-found nil head-p))))))

;;; Synthetic router dispatch: filter path bucket first, then resolve over bucket

(defun synth-filter-path-bucket (routes path)
  (declare (xargs :guard (and (sph-route-table-p routes) (stringp path))))
  (cond
    ((atom routes) nil)
    ((equal (nth 1 (car routes)) path)
     (cons (car routes) (synth-filter-path-bucket (cdr routes) path)))
    (t (synth-filter-path-bucket (cdr routes) path))))

(defun synth-bucket-find-method (bucket method)
  (declare (xargs :guard (and (sph-route-table-p bucket) (sph-http-method-p method))))
  (cond
    ((atom bucket) nil)
    ((equal (nth 2 (car bucket)) method) (nth 0 (car bucket)))
    (t (synth-bucket-find-method (cdr bucket) method))))

(defun synth-bucket-methods (bucket)
  (declare (xargs :guard (sph-route-table-p bucket)))
  (if (atom bucket)
      nil
    (cons (nth 2 (car bucket)) (synth-bucket-methods (cdr bucket)))))

(defun synthetic-router-dispatch (routes method path)
  "Synthetic in-memory router dispatch returning:
`(list route-id status-class allow-header head-body-suppressed-p)`."
  (declare (xargs :guard (and (sph-route-table-p routes)
                              (sph-http-method-p method)
                              (stringp path))))
  (let* ((head-p (eq method :head))
         (bucket (synth-filter-path-bucket routes path)))
    (if (atom bucket)
        (list nil :not-found nil head-p)
      (let* ((exact-id (synth-bucket-find-method bucket method))
             (match-id (if exact-id
                           exact-id
                         (if head-p (synth-bucket-find-method bucket :get) nil))))
        (if match-id
            (list match-id :matched nil head-p)
          (list nil :method-not-allowed
                (sph-canonical-allow-order (synth-bucket-methods bucket))
                head-p))))))

(local
 (defthm synth-bucket-find-equals-live-find
   (equal (synth-bucket-find-method (synth-filter-path-bucket routes path) method)
          (live-find-exact routes method path))))

(local
 (defthm synth-bucket-methods-equals-live-methods
   (equal (synth-bucket-methods (synth-filter-path-bucket routes path))
          (live-collect-path-methods routes path))))

(local
 (defthm live-find-exact-implies-bucket-consp
   (implies (live-find-exact routes method path)
            (consp (synth-filter-path-bucket routes path)))))

(local
 (defthm live-find-exact-implies-method-collected
   (implies (live-find-exact routes method path)
            (member-equal method (live-collect-path-methods routes path)))))

(local
 (defthm method-collected-implies-live-find-exact
   (implies (and (sph-route-table-p routes)
                 (member-equal method (live-collect-path-methods routes path)))
            (live-find-exact routes method path))))

(local
 (defthm live-collect-methods-all-valid
   (implies (and (sph-route-table-p routes)
                 (member-equal m (live-collect-path-methods routes path)))
            (sph-http-method-p m))))

(local
 (defthm member-of-sph-filter-methods
   (iff (member-equal x (sph-filter-methods order ms))
        (and (member-equal x order)
             (member-equal x ms)))))

(local
 (defthm consp-of-sph-filter-methods
   (implies (and (member-equal x order)
                 (member-equal x ms))
            (consp (sph-filter-methods order ms)))))

(local
 (defthm canonical-allow-nonempty-when-valid-member
   (implies (and (consp ms)
                 (sph-http-method-p (car ms)))
            (consp (sph-canonical-allow-order ms)))))

(local
 (defthm member-of-canonical-allow-order
   (implies (sph-http-method-p m)
            (iff (member-equal m (sph-canonical-allow-order ms))
                 (or (member-equal m ms)
                     (and (equal m :head)
                          (member-equal :get ms)))))))

(local (in-theory (disable sph-canonical-allow-order)))

(defthm synthetic-vs-live-router-parity
  (implies (and (sph-route-table-p routes)
                (sph-http-method-p method)
                (stringp path))
           (equal (synthetic-router-dispatch routes method path)
                  (live-router-dispatch routes method path))))

(defthm router-head-always-suppresses-body
  (implies (and (sph-route-table-p routes)
                (stringp path))
           (and (equal (nth 3 (live-router-dispatch routes :head path)) t)
                (equal (nth 3 (synthetic-router-dispatch routes :head path)) t))))

(defthm router-405-allow-nonempty-and-excludes-request-method
  (implies (and (sph-route-table-p routes)
                (sph-http-method-p method)
                (stringp path)
                (equal (nth 1 (live-router-dispatch routes method path))
                       :method-not-allowed))
           (and (consp (nth 2 (live-router-dispatch routes method path)))
                (not (member-equal method
                                   (nth 2 (live-router-dispatch routes method path)))))))

(defthm router-get-route-serves-head-with-body-suppressed
  (implies (and (sph-route-table-p routes)
                (stringp path)
                (live-find-exact routes :get path))
           (and (equal (nth 1 (live-router-dispatch routes :head path)) :matched)
                (equal (nth 3 (live-router-dispatch routes :head path)) t)
                (equal (nth 1 (synthetic-router-dispatch routes :head path)) :matched)
                (equal (nth 3 (synthetic-router-dispatch routes :head path)) t))))

;;; ===========================================================================
;;; Part 8: Feature 3A `ReplyCookie` RFC 6265 / 6265bis Invariants
;;; ===========================================================================

(defthm samesite-none-requires-secure
  (implies (mandrill-formal-kernels::validate-reply-cookie-attrs-p
            name path domain secure http-only :none)
           (equal secure t))
  :rule-classes nil)

(defthm secure-prefix-requires-secure
  (implies (and (mandrill-formal-kernels::validate-reply-cookie-attrs-p
                 name path domain secure http-only same-site)
                (mandrill-formal-kernels::srv-cookie-starts-with-p name "__Secure-"))
           (equal secure t))
  :rule-classes nil)

(defthm host-prefix-requires-secure-root-path-no-domain
  (implies (and (mandrill-formal-kernels::validate-reply-cookie-attrs-p
                 name path domain secure http-only same-site)
                (mandrill-formal-kernels::srv-cookie-starts-with-p name "__Host-"))
           (and (equal secure t)
                (equal path "/")
                (equal domain nil)))
  :rule-classes nil)

(defthm deletion-cookie-always-expires
  (implies (mandrill-formal-kernels::validate-reply-cookie-deletion-p
            name path domain secure http-only same-site max-age-secs expires-epoch-p)
           (and (equal max-age-secs 0)
                (equal expires-epoch-p t)
                (mandrill-formal-kernels::validate-reply-cookie-attrs-p
                 name path domain secure http-only same-site)))
  :rule-classes nil)
