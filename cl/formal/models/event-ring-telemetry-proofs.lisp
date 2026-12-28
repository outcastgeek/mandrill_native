;;;; cl/formal/models/event-ring-telemetry-proofs.lisp
;;;;
;;;; Domain 15 Inductive Proofs over `cl/formal/kernels/event-ring-telemetry-kernel.lisp`
;;;; (extending Domain 7 `ffi-runtime-kernel.lisp`):
;;;; - Universal in-flight registration & removal across ALL 13 subsystem kinds
;;;;   (`:runtime :tokio :rayon :sql :sql-tx :identity :cms :html :otel
;;;;     :http-live :http-synth :ws :cache`)
;;;; - `ert-shutdown` guarantees `inflight == nil`, `ring-depth == 0`, and 0 resource leaks
;;;; - Exact `ring-depth == len(ring-queue)` conservation across submit/enqueue/dequeue/
;;;;   cancel/shutdown and arbitrary inductive traces
;;;; - End-to-end W3C `(trace-hi, trace-lo, span-id)` preservation with zero cross-op leakage
;;;; - Cancel/orphan audit logging + exact Domain 7 `orphan-event-cleanup-action` linearity
;;;; - Pre-cancel & post-shutdown non-mutation
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

(include-book "../kernels/event-ring-telemetry-kernel")

;; Disable multi-branch enum/predicate definitions globally in this proof book
;; so ACL2 reasons abstractly over predicates in < 1s without N-way case-splits.
(local
 (in-theory (disable mandrill-formal-kernels::ert-subsystem-p
                     mandrill-formal-kernels::resource-kind-p
                     mandrill-formal-kernels::ert-event-p
                     mandrill-formal-kernels::ert-inflight-rec-p
                     mandrill-formal-kernels::ert-audit-entry-p
                     mandrill-formal-kernels::ert-trace-ctx-p
                     mandrill-formal-kernels::orphan-event-cleanup-action
                     mandrill-formal-kernels::resource-kind->release-action)))

;;; Local inductive lemmas ----------------------------------------------------

(local
 (defthm len-of-ert-queue-push-back
   (equal (len (mandrill-formal-kernels::ert-queue-push-back q ev))
          (+ 1 (len q)))))

(local
 (defthm ert-queue-p-of-push-back-model
   (implies (and (mandrill-formal-kernels::ert-queue-p q)
                 (mandrill-formal-kernels::ert-event-p ev))
            (mandrill-formal-kernels::ert-queue-p
             (mandrill-formal-kernels::ert-queue-push-back q ev)))))

(local
 (defthm ert-inflight-map-p-of-remove-model
   (implies (and (posp op-id) (mandrill-formal-kernels::ert-inflight-map-p m))
            (mandrill-formal-kernels::ert-inflight-map-p
             (mandrill-formal-kernels::ert-inflight-remove op-id m)))))

(local
 (defthm ert-pos-list-p-of-add-unique-model
   (implies (and (posp op-id) (mandrill-formal-kernels::ert-pos-list-p xs))
            (mandrill-formal-kernels::ert-pos-list-p
             (mandrill-formal-kernels::ert-pos-add-unique op-id xs)))))

(local
 (defthm ert-pos-list-p-of-remove-all-model
   (implies (and (posp op-id) (mandrill-formal-kernels::ert-pos-list-p xs))
            (mandrill-formal-kernels::ert-pos-list-p
             (mandrill-formal-kernels::ert-pos-remove-all op-id xs)))))

(local
 (defthm ert-resource-key-list-p-of-add-unique-model
   (implies (and (mandrill-formal-kernels::resource-key-p k)
                 (mandrill-formal-kernels::resource-key-list-p xs))
            (mandrill-formal-kernels::resource-key-list-p
             (mandrill-formal-kernels::add-resource-unique k xs)))))

(local
 (defthm ert-resource-key-list-p-of-remove-all-model
   (implies (and (mandrill-formal-kernels::resource-key-p k)
                 (mandrill-formal-kernels::resource-key-list-p xs))
            (mandrill-formal-kernels::resource-key-list-p
             (mandrill-formal-kernels::remove-resource-all k xs)))))

(local
 (defthm ert-remove-resource-all-of-add-unique-when-absent
   (implies (and (true-listp xs)
                 (not (member-equal k xs)))
            (equal (mandrill-formal-kernels::remove-resource-all
                    k
                    (mandrill-formal-kernels::add-resource-unique k xs))
                   xs))))

(local
 (defthm ert-true-listp-of-resource-key-list-p-model
   (implies (mandrill-formal-kernels::resource-key-list-p xs)
            (true-listp xs))))

(local
 (defthm ert-inflight-remove-when-absent
   (implies (and (mandrill-formal-kernels::ert-inflight-map-p m)
                 (not (mandrill-formal-kernels::ert-inflight-get op-id m)))
            (equal (mandrill-formal-kernels::ert-inflight-remove op-id m) m))))

(local
 (defthm ert-inflight-rec-properties-model
   (implies (and (posp op-id)
                 (mandrill-formal-kernels::ert-inflight-map-p m)
                 (mandrill-formal-kernels::ert-inflight-get op-id m))
            (and (consp (mandrill-formal-kernels::ert-inflight-get op-id m))
                 (true-listp (mandrill-formal-kernels::ert-inflight-get op-id m))
                 (mandrill-formal-kernels::ert-inflight-rec-p
                  (mandrill-formal-kernels::ert-inflight-get op-id m))
                 (mandrill-formal-kernels::ert-subsystem-p
                  (car (mandrill-formal-kernels::ert-inflight-get op-id m)))
                 (mandrill-formal-kernels::ert-trace-ctx-p
                  (nth 2 (mandrill-formal-kernels::ert-inflight-get op-id m)))))
   :hints (("Goal" :in-theory (enable mandrill-formal-kernels::ert-inflight-rec-p)))))

(local
 (defthm ert-queue-find-trace-properties-model
   (implies (and (posp op-id)
                 (mandrill-formal-kernels::ert-queue-p q)
                 (mandrill-formal-kernels::ert-queue-find-trace op-id q))
            (mandrill-formal-kernels::ert-trace-ctx-p
             (mandrill-formal-kernels::ert-queue-find-trace op-id q)))
   :hints (("Goal" :in-theory (enable mandrill-formal-kernels::ert-event-p)))))

(local
 (defthm ert-event-p-accessors-model
   (implies (mandrill-formal-kernels::ert-event-p ev)
            (and (consp ev)
                 (true-listp ev)
                 (posp (mandrill-formal-kernels::ert-event-op-id ev))
                 (posp (car ev))
                 (natp (car ev))
                 (mandrill-formal-kernels::ert-subsystem-p
                  (mandrill-formal-kernels::ert-event-subsystem ev))
                 (natp (mandrill-formal-kernels::ert-event-kind ev))
                 (natp (mandrill-formal-kernels::ert-event-flags ev))
                 (natp (mandrill-formal-kernels::ert-event-resource-id ev))
                 (natp (mandrill-formal-kernels::ert-event-payload-len ev))
                 (implies (mandrill-formal-kernels::ert-event-rkind ev)
                          (mandrill-formal-kernels::resource-kind-p
                           (mandrill-formal-kernels::ert-event-rkind ev)))
                 (implies (nth 6 ev)
                          (mandrill-formal-kernels::resource-kind-p (nth 6 ev)))
                 (mandrill-formal-kernels::ert-trace-ctx-p
                  (mandrill-formal-kernels::ert-event-trace-ctx ev))
                 (mandrill-formal-kernels::ert-trace-ctx-p (nth 7 ev))))
   :hints (("Goal" :in-theory (enable mandrill-formal-kernels::ert-event-p)))))

(local
 (defthm ert-make-audit-entry-valid-model
   (implies (and (member-equal tag '(:submit :enqueue :dequeue :cancel :orphan-cleanup :shutdown))
                 (integerp op-id)
                 (<= 0 op-id)
                 (mandrill-formal-kernels::ert-trace-ctx-p ctx))
            (mandrill-formal-kernels::ert-audit-entry-p (list tag op-id ctx detail)))
   :hints (("Goal" :in-theory (enable mandrill-formal-kernels::ert-audit-entry-p)))))

(local
 (defthm ert-make-records-valid-model
   (and (implies (and (mandrill-formal-kernels::ert-subsystem-p sub)
                      (natp res-id)
                      (mandrill-formal-kernels::ert-trace-ctx-p ctx))
                 (mandrill-formal-kernels::ert-inflight-rec-p (list sub res-id ctx)))
        (implies (and (posp op-id)
                      (mandrill-formal-kernels::ert-subsystem-p sub)
                      (natp kind) (natp flags) (natp res-id) (natp plen)
                      (or (null rkind) (mandrill-formal-kernels::resource-kind-p rkind))
                      (mandrill-formal-kernels::ert-trace-ctx-p ctx))
                 (mandrill-formal-kernels::ert-event-p
                  (list op-id sub kind flags res-id plen rkind ctx)))
        (implies (and (member-equal tag '(:submit :enqueue :dequeue :cancel :orphan-cleanup :shutdown))
                      (natp op-id)
                      (mandrill-formal-kernels::ert-trace-ctx-p ctx))
                 (mandrill-formal-kernels::ert-audit-entry-p (list tag op-id ctx detail)))
        (implies (and (natp hi) (natp lo) (natp span-id))
                 (mandrill-formal-kernels::ert-trace-ctx-p (list hi lo span-id))))
   :hints (("Goal" :in-theory (enable mandrill-formal-kernels::ert-inflight-rec-p
                                      mandrill-formal-kernels::ert-event-p
                                      mandrill-formal-kernels::ert-audit-entry-p
                                      mandrill-formal-kernels::ert-trace-ctx-p)))))

;;; Inductive trace driver over all EventRing actions -------------------------

(defun ert-step (st action)
  (let ((tag (car action)))
    (cond
      ((eq tag :submit)
       (cadr (mandrill-formal-kernels::ert-submit-op
              st (nth 1 action) (nth 2 action) (nth 3 action)
              (nth 4 action) (nth 5 action))))
      ((eq tag :enqueue)
       (cadr (mandrill-formal-kernels::ert-enqueue-event
              st (nth 1 action) (nth 2 action) (nth 3 action)
              (nth 4 action) (nth 5 action) (nth 6 action))))
      ((eq tag :dequeue)
       (nth 2 (mandrill-formal-kernels::ert-dequeue-event st)))
      ((eq tag :cancel)
       (cadr (mandrill-formal-kernels::ert-cancel-op st (nth 1 action))))
      ((eq tag :shutdown)
       (if (mandrill-formal-kernels::ert-state-p st)
           (mandrill-formal-kernels::ert-shutdown st)
         st))
      (t st))))

(defun ert-run-trace (st actions)
  (if (atom actions)
      st
    (ert-run-trace (ert-step st (car actions)) (cdr actions))))

;;; ===========================================================================
;;; Mandatory Domain 15 Theorems 1–9
;;; ===========================================================================

;; Theorem 1: All 17 runtime/FFI subsystem kinds are universally recognized by `ert-subsystem-p`.
(defthm ert-all-13-subsystems-recognized
  (and (mandrill-formal-kernels::ert-subsystem-p :runtime)
       (mandrill-formal-kernels::ert-subsystem-p :tokio)
       (mandrill-formal-kernels::ert-subsystem-p :rayon)
       (mandrill-formal-kernels::ert-subsystem-p :sql)
       (mandrill-formal-kernels::ert-subsystem-p :sql-tx)
       (mandrill-formal-kernels::ert-subsystem-p :identity)
       (mandrill-formal-kernels::ert-subsystem-p :cms)
       (mandrill-formal-kernels::ert-subsystem-p :html)
       (mandrill-formal-kernels::ert-subsystem-p :otel)
       (mandrill-formal-kernels::ert-subsystem-p :http-live)
       (mandrill-formal-kernels::ert-subsystem-p :http-synth)
       (mandrill-formal-kernels::ert-subsystem-p :ws)
       (mandrill-formal-kernels::ert-subsystem-p :cache))
  :hints (("Goal" :in-theory (enable mandrill-formal-kernels::ert-subsystem-p))))

(defthm ert-all-18-ffi-subsystems-recognized
  (and (mandrill-formal-kernels::ert-subsystem-p :runtime)
       (mandrill-formal-kernels::ert-subsystem-p :memory)
       (mandrill-formal-kernels::ert-subsystem-p :effect)
       (mandrill-formal-kernels::ert-subsystem-p :tokio)
       (mandrill-formal-kernels::ert-subsystem-p :rayon)
       (mandrill-formal-kernels::ert-subsystem-p :server)
       (mandrill-formal-kernels::ert-subsystem-p :sql)
       (mandrill-formal-kernels::ert-subsystem-p :sql-tx)
       (mandrill-formal-kernels::ert-subsystem-p :identity)
       (mandrill-formal-kernels::ert-subsystem-p :web)
       (mandrill-formal-kernels::ert-subsystem-p :cms)
       (mandrill-formal-kernels::ert-subsystem-p :html)
       (mandrill-formal-kernels::ert-subsystem-p :otel)
       (mandrill-formal-kernels::ert-subsystem-p :http-live)
       (mandrill-formal-kernels::ert-subsystem-p :http-synth)
       (mandrill-formal-kernels::ert-subsystem-p :http-client)
       (mandrill-formal-kernels::ert-subsystem-p :ws)
       (mandrill-formal-kernels::ert-subsystem-p :cache))
  :hints (("Goal" :in-theory (enable mandrill-formal-kernels::ert-subsystem-p))))

;; Theorem 2: Universal in-flight registration & removal across ALL 13 subsystem kinds.
(defthm ert-universal-inflight-register-and-remove
  (implies (and (mandrill-formal-kernels::ert-state-p st)
                (eq (mandrill-formal-kernels::ert-phase st) :open)
                (posp op-id)
                (mandrill-formal-kernels::ert-subsystem-p sub)
                (natp res-id)
                (mandrill-formal-kernels::ert-trace-ctx-p trace-ctx)
                (natp kind) (natp flags) (natp plen)
                (or (null rkind) (mandrill-formal-kernels::resource-kind-p rkind))
                (not (mandrill-formal-kernels::ert-inflight-get
                      op-id (mandrill-formal-kernels::ert-inflight st)))
                (not (member-equal op-id (mandrill-formal-kernels::ert-cancelled-ops st)))
                (not (mandrill-formal-kernels::ert-queue-find-trace
                      op-id (mandrill-formal-kernels::ert-ring-queue st))))
           (let* ((sub-res (mandrill-formal-kernels::ert-submit-op
                            st op-id sub res-id trace-ctx nil))
                  (st1     (cadr sub-res))
                  (enq-res (mandrill-formal-kernels::ert-enqueue-event
                            st1 op-id kind flags res-id plen rkind))
                  (st2     (cadr enq-res)))
             (and (equal (car sub-res) :ok)
                  (equal (mandrill-formal-kernels::ert-inflight-count st1)
                         (+ 1 (mandrill-formal-kernels::ert-inflight-count st)))
                  (equal (mandrill-formal-kernels::ert-inflight-get
                          op-id (mandrill-formal-kernels::ert-inflight st1))
                         (list sub res-id trace-ctx))
                  (equal (car enq-res) :ok)
                  (equal (mandrill-formal-kernels::ert-inflight st2)
                         (mandrill-formal-kernels::ert-inflight st))
                  (equal (mandrill-formal-kernels::ert-inflight-count st2)
                         (mandrill-formal-kernels::ert-inflight-count st))))))

;; Theorem 3: `ert-shutdown` drains `inflight == nil`, `ring-depth == 0`, `live-resources == nil`.
(defthm ert-shutdown-guarantees-empty-inflight-and-zero-leaks
  (implies (mandrill-formal-kernels::ert-state-p st)
           (let ((sd (mandrill-formal-kernels::ert-shutdown st)))
             (and (mandrill-formal-kernels::ert-ring-depth-valid-p sd)
                  (equal (mandrill-formal-kernels::ert-phase sd) :shutdown)
                  (equal (mandrill-formal-kernels::ert-inflight sd) nil)
                  (equal (mandrill-formal-kernels::ert-inflight-count sd) 0)
                  (equal (mandrill-formal-kernels::ert-ring-queue sd) nil)
                  (equal (mandrill-formal-kernels::ert-ring-depth sd) 0)
                  (equal (mandrill-formal-kernels::ert-live-resources sd) nil)))))

;; Theorem 4: Exact `ring-depth == len(ring-queue)` conservation across EVERY single transition
;; AND across arbitrary inductive traces `ert-run-trace`.
(defthm ert-ring-depth-conserved-by-submit
  (implies (mandrill-formal-kernels::ert-ring-depth-valid-p st)
           (mandrill-formal-kernels::ert-ring-depth-valid-p
            (cadr (mandrill-formal-kernels::ert-submit-op
                   st op-id sub res-id trace-ctx pre-cancelled-p)))))

(defthm ert-ring-depth-conserved-by-enqueue
  (implies (mandrill-formal-kernels::ert-ring-depth-valid-p st)
           (mandrill-formal-kernels::ert-ring-depth-valid-p
            (cadr (mandrill-formal-kernels::ert-enqueue-event
                   st op-id kind flags res-id plen rkind)))))

(defthm ert-ring-depth-conserved-by-dequeue
  (implies (mandrill-formal-kernels::ert-ring-depth-valid-p st)
           (mandrill-formal-kernels::ert-ring-depth-valid-p
            (nth 2 (mandrill-formal-kernels::ert-dequeue-event st)))))

(defthm ert-ring-depth-conserved-by-cancel
  (implies (mandrill-formal-kernels::ert-ring-depth-valid-p st)
           (mandrill-formal-kernels::ert-ring-depth-valid-p
            (cadr (mandrill-formal-kernels::ert-cancel-op st op-id)))))

(defthm ert-ring-depth-conserved-across-trace
  (implies (mandrill-formal-kernels::ert-ring-depth-valid-p st)
           (mandrill-formal-kernels::ert-ring-depth-valid-p (ert-run-trace st actions)))
  :hints (("Goal" :induct (ert-run-trace st actions)
                  :in-theory (disable mandrill-formal-kernels::ert-ring-depth-valid-p
                                      mandrill-formal-kernels::ert-submit-op
                                      mandrill-formal-kernels::ert-enqueue-event
                                      mandrill-formal-kernels::ert-dequeue-event
                                      mandrill-formal-kernels::ert-cancel-op
                                      mandrill-formal-kernels::ert-shutdown))))

;; Theorem 5: End-to-end W3C `(trace-hi, trace-lo, span-id)` preservation across submit -> enqueue -> dequeue.
(defthm ert-end-to-end-trace-correlation-preserved
  (implies (and (posp op-id)
                (mandrill-formal-kernels::ert-subsystem-p sub)
                (natp res-id)
                (natp trace-hi) (natp trace-lo) (natp span-id)
                (natp kind) (natp flags) (natp plen)
                (or (null rkind) (mandrill-formal-kernels::resource-kind-p rkind)))
           (let* ((ctx (mandrill-formal-kernels::make-ert-trace-ctx trace-hi trace-lo span-id))
                  (st0 (mandrill-formal-kernels::ert-initial-state))
                  (st1 (cadr (mandrill-formal-kernels::ert-submit-op st0 op-id sub res-id ctx nil)))
                  (st2 (cadr (mandrill-formal-kernels::ert-enqueue-event st1 op-id kind flags res-id plen rkind)))
                  (deq (mandrill-formal-kernels::ert-dequeue-event st2))
                  (ev  (cadr deq)))
             (and (equal (car deq) :delivered)
                  (equal (mandrill-formal-kernels::ert-event-op-id ev) op-id)
                  (equal (mandrill-formal-kernels::ert-event-subsystem ev) sub)
                  (equal (mandrill-formal-kernels::ert-event-trace-ctx ev) ctx)
                  (equal (mandrill-formal-kernels::ert-trace-hi
                          (mandrill-formal-kernels::ert-event-trace-ctx ev))
                         trace-hi)
                  (equal (mandrill-formal-kernels::ert-trace-lo
                          (mandrill-formal-kernels::ert-event-trace-ctx ev))
                         trace-lo)
                  (equal (mandrill-formal-kernels::ert-span-id
                          (mandrill-formal-kernels::ert-event-trace-ctx ev))
                         span-id)))))

;; Theorem 6: Zero cross-op trace leakage — two concurrent ops with distinct trace contexts
;; under any two of the 13 subsystems NEVER mix or overwrite each other's W3C trace context.
(defthm ert-zero-cross-op-trace-leakage
  (implies (and (posp op1) (posp op2) (not (equal op1 op2))
                (mandrill-formal-kernels::ert-subsystem-p sub1)
                (mandrill-formal-kernels::ert-subsystem-p sub2)
                (natp res1) (natp res2)
                (mandrill-formal-kernels::ert-trace-ctx-p ctx1)
                (mandrill-formal-kernels::ert-trace-ctx-p ctx2)
                (natp k1) (natp f1) (natp p1)
                (natp k2) (natp f2) (natp p2))
           (let* ((st0 (mandrill-formal-kernels::ert-initial-state))
                  (st1 (cadr (mandrill-formal-kernels::ert-submit-op st0 op1 sub1 res1 ctx1 nil)))
                  (st2 (cadr (mandrill-formal-kernels::ert-submit-op st1 op2 sub2 res2 ctx2 nil)))
                  (st3 (cadr (mandrill-formal-kernels::ert-enqueue-event st2 op1 k1 f1 res1 p1 nil)))
                  (st4 (cadr (mandrill-formal-kernels::ert-enqueue-event st3 op2 k2 f2 res2 p2 nil)))
                  (d1  (mandrill-formal-kernels::ert-dequeue-event st4))
                  (d2  (mandrill-formal-kernels::ert-dequeue-event (nth 2 d1))))
             (and (equal (car d1) :delivered)
                  (equal (mandrill-formal-kernels::ert-event-op-id (cadr d1)) op1)
                  (equal (mandrill-formal-kernels::ert-event-trace-ctx (cadr d1)) ctx1)
                  (equal (car d2) :delivered)
                  (equal (mandrill-formal-kernels::ert-event-op-id (cadr d2)) op2)
                  (equal (mandrill-formal-kernels::ert-event-trace-ctx (cadr d2)) ctx2)))))

;; Theorem 7: Cancel/orphan audit + exact Domain 7 `orphan-event-cleanup-action` resource linearity.
(defun ert-valid-domain7-event-p (kind flags op-id res-id rkind)
  (cond
    ((eq rkind :payload)
     (and (or (equal kind (mandrill-formal-kernels::ev-kind-blocking-complete))
              (equal kind (mandrill-formal-kernels::ev-kind-rayon-complete))
              (equal kind (mandrill-formal-kernels::ev-kind-cms-reply-complete)))
          (posp res-id)))
    ((eq rkind :http-client)
     (and (equal kind (mandrill-formal-kernels::ev-kind-http-client-complete))
          (posp res-id)))
    ((eq rkind :identity-outcome)
     (and (equal kind (mandrill-formal-kernels::ev-kind-identity-complete))
          (posp res-id)))
    ((eq rkind :sql-rowset)
     (and (equal kind (mandrill-formal-kernels::ev-kind-sql-complete))
          (equal flags (mandrill-formal-kernels::ev-flag-sql-rowset))
          (posp res-id)))
    ((eq rkind :sql-tx)
     (and (equal kind (mandrill-formal-kernels::ev-kind-sql-complete))
          (equal flags (mandrill-formal-kernels::ev-flag-sql-tx))
          (posp res-id)))
    ((eq rkind :sql-exec-summary)
     (and (equal kind (mandrill-formal-kernels::ev-kind-sql-complete))
          (equal flags (mandrill-formal-kernels::ev-flag-sql-exec-summary))
          (posp op-id)))
    ((eq rkind :sql-migration-plan)
     (and (equal kind (mandrill-formal-kernels::ev-kind-sql-complete))
          (equal flags (mandrill-formal-kernels::ev-flag-sql-migration-plan))
          (posp res-id)))
    (t nil)))

(local
 (defthm ert-domain7-cleanup-action-matches
   (implies (and (natp kind) (natp flags) (posp op-id) (natp res-id) (natp plen)
                 (mandrill-formal-kernels::resource-kind-p rkind)
                 (ert-valid-domain7-event-p kind flags op-id res-id rkind))
            (equal (mandrill-formal-kernels::orphan-event-cleanup-action
                    kind flags op-id res-id plen)
                   (mandrill-formal-kernels::resource-kind->release-action rkind)))
   :hints (("Goal" :in-theory (enable mandrill-formal-kernels::orphan-event-cleanup-action
                                      mandrill-formal-kernels::resource-kind->release-action
                                      mandrill-formal-kernels::resource-kind-p)))))

(defthm ert-cancel-orphan-audit-and-domain7-cleanup-linearity
  (implies (and (posp op-id)
                (mandrill-formal-kernels::ert-subsystem-p sub)
                (natp res-id)
                (mandrill-formal-kernels::ert-trace-ctx-p ctx)
                (natp kind) (natp flags) (natp plen)
                (mandrill-formal-kernels::resource-kind-p rkind)
                (ert-valid-domain7-event-p kind flags op-id res-id rkind))
           (let* ((st0  (mandrill-formal-kernels::ert-initial-state))
                  (st1  (cadr (mandrill-formal-kernels::ert-submit-op st0 op-id sub res-id ctx nil)))
                  (can  (mandrill-formal-kernels::ert-cancel-op st1 op-id))
                  (st2  (cadr can))
                  (st3  (cadr (mandrill-formal-kernels::ert-enqueue-event
                               st2 op-id kind flags res-id plen rkind)))
                  (deq  (mandrill-formal-kernels::ert-dequeue-event st3))
                  (st4  (nth 2 deq))
                  (act  (cadr (cadr deq))))
             (and (equal (car can) :ok)
                  (equal (car deq) :orphan-cleaned)
                  (equal act (mandrill-formal-kernels::resource-kind->release-action rkind))
                  ;; Zero resource leaks: exact restoration to empty live-resources
                  (equal (mandrill-formal-kernels::ert-live-resources st4) nil)
                  ;; Both `:cancel` and `:orphan-cleanup` audited with exact op-id & trace-ctx
                  (member-equal (list :cancel op-id ctx :inflight)
                                (mandrill-formal-kernels::ert-audit-log st4))
                  (member-equal (list :orphan-cleanup op-id ctx act)
                                (mandrill-formal-kernels::ert-audit-log st4)))))
  :hints (("Goal" :in-theory (enable mandrill-formal-kernels::orphan-event-cleanup-action
                                     mandrill-formal-kernels::resource-kind->release-action))))

;; Theorem 8: Pre-cancelled fiber NEVER mutates EventRing state or registers in-flight op.
(defthm ert-pre-cancel-non-mutation
  (implies (and (mandrill-formal-kernels::ert-state-p st)
                (eq (mandrill-formal-kernels::ert-phase st) :open))
           (let ((res (mandrill-formal-kernels::ert-submit-op
                       st op-id sub res-id ctx t)))
             (and (equal (car res) :pre-cancelled)
                  (equal (cadr res) st)))))

;; Theorem 9: Post-shutdown non-mutation — after `ert-shutdown`, submit, enqueue, and cancel
;; ALL fail closed without mutating state.
(defthm ert-post-shutdown-non-mutation
  (implies (mandrill-formal-kernels::ert-state-p st)
           (let* ((sd   (mandrill-formal-kernels::ert-shutdown st))
                  (subr (mandrill-formal-kernels::ert-submit-op sd op-id sub res-id ctx pre-c))
                  (enqr (mandrill-formal-kernels::ert-enqueue-event sd op-id kind flags res-id plen rkind))
                  (canr (mandrill-formal-kernels::ert-cancel-op sd op-id)))
             (and (equal (car subr) :shutdown)
                  (equal (cadr subr) sd)
                  (equal (car enqr) :closed)
                  (equal (cadr enqr) sd)
                  (equal (car canr) :closed)
                  (equal (cadr canr) sd)))))

;; Theorems 10–13: CL In-Flight Fiber/Task Table Lifecycle & Trace Preservation
(local
 (defthm ft-remove-when-absent
   (implies (and (mandrill-formal-kernels::ft-table-p tbl)
                 (posp fid)
                 (not (mandrill-formal-kernels::ft-find fid tbl)))
            (equal (mandrill-formal-kernels::ft-remove fid tbl) tbl))))

(defthm ft-register-then-complete-leaves-zero-orphans
  (implies (and (mandrill-formal-kernels::ft-table-p tbl)
                (posp fid)
                (mandrill-formal-kernels::ert-trace-ctx-p ctx)
                (not (mandrill-formal-kernels::ft-find fid tbl)))
           (equal (mandrill-formal-kernels::ft-complete
                   (mandrill-formal-kernels::ft-register tbl fid ctx)
                   fid)
                  tbl)))

(defthm ft-update-preserves-table-and-trace
  (implies (and (mandrill-formal-kernels::ft-table-p tbl)
                (posp fid)
                (mandrill-formal-kernels::ft-status-p st)
                (natp op-id))
           (and (mandrill-formal-kernels::ft-table-p
                 (mandrill-formal-kernels::ft-update tbl fid st op-id))
                (implies (mandrill-formal-kernels::ft-find fid tbl)
                         (equal (nth 3 (mandrill-formal-kernels::ft-find
                                        fid
                                        (mandrill-formal-kernels::ft-update tbl fid st op-id)))
                                (nth 3 (mandrill-formal-kernels::ft-find fid tbl)))))))

(defthm ft-shutdown-guarantees-empty-fibers
  (implies (mandrill-formal-kernels::ft-table-p tbl)
           (and (mandrill-formal-kernels::ft-table-p (mandrill-formal-kernels::ft-shutdown tbl))
                (equal (mandrill-formal-kernels::ft-shutdown tbl) nil))))
